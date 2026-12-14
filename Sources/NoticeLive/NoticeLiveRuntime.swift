// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit
import UserNotifications

/// The paired notice wait passes its own timeout. Callers that omit one keep the short default.
nonisolated protocol NoticeLiveSourceFetching: Sendable {
    func sourceRequest(localPort: Int, path: String, timeout: Duration) async throws -> (Data, Int)
}

extension AuthenticatedHomeClient: NoticeLiveSourceFetching {}

nonisolated protocol NoticeLiveTunneling: Sendable {
    func noteTunnel(port: Int?, pairing: UInt64?, consent: NoticeLiveConsent)
}

nonisolated struct NoticeLiveSystemClock: NoticeLiveClock {
    func sleep(_ duration: Duration) async {
        try? await Task.sleep(for: duration)
    }
}

/// One paired transport. A cleared port or a replaced wait cancels in-flight calls directly.
nonisolated final class NoticeLivePairedTransport: NoticeLiveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var port: Int?
    private var tasks: [UUID: Task<NoticeLiveHTTP, Error>] = [:]
    private let client: any NoticeLiveSourceFetching

    init(client: any NoticeLiveSourceFetching = AuthenticatedHomeClient()) {
        self.client = client
    }

    func setPort(_ port: Int?) {
        self.lock.lock()
        self.port = port
        self.lock.unlock()
    }

    func get(path: String, timeout: Duration) async throws -> NoticeLiveHTTP {
        guard !Task.isCancelled else { throw CancellationError() }
        guard let port = self.currentPort() else { throw CancellationError() }
        let id = UUID()
        let client = self.client
        let requestTask = Task<NoticeLiveHTTP, Error> {
            let (data, status) = try await client.sourceRequest(
                localPort: port,
                path: path,
                timeout: timeout
            )
            try Task.checkCancellation()
            return NoticeLiveHTTP(status: status, body: data)
        }
        let parked = self.lock.withLock { () -> Bool in
            if Task.isCancelled { return false }
            self.tasks[id] = requestTask
            return true
        }
        if !parked {
            requestTask.cancel()
            throw CancellationError()
        }

        return try await withTaskCancellationHandler {
            defer { self.removeTask(id: id) }
            return try await requestTask.value
        } onCancel: {
            self.cancelTask(id: id)
        }
    }

    private func currentPort() -> Int? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.port
    }

    private func removeTask(id: UUID) {
        self.lock.lock()
        self.tasks.removeValue(forKey: id)
        self.lock.unlock()
    }

    private func cancelTask(id: UUID) {
        self.lock.lock()
        let task = self.tasks.removeValue(forKey: id)
        self.lock.unlock()
        task?.cancel()
    }

    func cancelWaiters() {
        self.lock.lock()
        let pending = Array(self.tasks.values)
        self.tasks.removeAll()
        self.lock.unlock()
        for task in pending {
            task.cancel()
        }
    }
}

nonisolated final class NoticeLiveCenterPoster: NoticeLivePosting, @unchecked Sendable {
    private let verify: @Sendable ([AnyHashable: Any]) -> String?

    init(verify: @escaping @Sendable ([AnyHashable: Any]) -> String?) {
        self.verify = verify
    }

    func post(_ post: NoticeLivePost) async -> Bool {
        let content = NoticeLivePresenter.content(identifier: post.identifier, title: post.title, body: post.body)
        let request = UNNotificationRequest(identifier: post.identifier, content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            return false
        }
    }

    func remove(_ identifiers: Set<String>) async {
        let ids = Array(identifiers)
        guard !ids.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    func snapshot() async -> [NoticeLiveOSItem] {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let delivered = await center.deliveredNotifications()
        return pending.map(self.item) + delivered.map { self.item($0.request) }
    }

    private func item(_ request: UNNotificationRequest) -> NoticeLiveOSItem {
        NoticeLiveOSItem(
            identifier: request.identifier,
            verifiedNoticeID: self.verify(request.content.userInfo),
            category: request.content.categoryIdentifier,
            liveActivity: false
        )
    }
}

/// The app's one live subscriber. It records a verified tap and does not open a screen.
nonisolated final class NoticeLiveRuntime: NoticeLiveTunneling, @unchecked Sendable {
    struct PairingSnapshot: Equatable, Sendable {
        var token: UInt64
        var pairingGeneration: UInt64
        var fingerprint: String?
    }

    static let shared = NoticeLiveRuntime()

    private final class ScopeSink: @unchecked Sendable {
        var handler: (@Sendable (UInt64, String) -> Void)?
    }

    private final class DeliverySink: @unchecked Sendable {
        var handler: (@Sendable (String) -> Void)?
    }

    private struct DesiredTunnel: Sendable {
        var port: Int?
        var pairing: UInt64?
        var consent: NoticeLiveConsent
    }

    private let lock = NSLock()
    private let store: any NoticeLiveStoring
    private let pairedTransport: NoticeLivePairedTransport?
    private let poster: any NoticeLivePosting
    let loop: NoticeLiveLoop
    private let opening: NoticeLiveOpening
    private let scope: ScopeSink
    private let delivery: DeliverySink
    private let key: @Sendable () -> Data?
    private let pairingProvider: @Sendable () -> PairingSnapshot
    private let authorizationProvider: @Sendable () async -> NoticeLiveAuthorization
    private let deliverNotice: @MainActor @Sendable (String, UInt64, String) -> Void
    private var consent = NoticeLiveConsent(ownerEnabled: false, authorization: .notDetermined)
    private var scopeToken: UInt64 = 0
    private var journal = ""
    private var pendingResolved: (id: String, token: UInt64)?
    private var desiredTunnel: DesiredTunnel?
    private var drainTask: Task<Void, Never>?

    init(
        store: any NoticeLiveStoring = NoticeLiveKeychainStore(),
        client: any NoticeLiveSourceFetching = AuthenticatedHomeClient(),
        transport: (any NoticeLiveTransport)? = nil,
        poster: (any NoticeLivePosting)? = nil,
        clock: any NoticeLiveClock = NoticeLiveSystemClock(),
        key: @escaping @Sendable () -> Data? = { try? PushKeyStore.production().load() },
        relevant: (@Sendable (String) async -> Bool)? = nil,
        suppress: (@Sendable (String) async -> Bool)? = nil,
        pairingProvider: @escaping @Sendable () -> PairingSnapshot = NoticeLiveRuntime.defaultPairingSnapshot,
        authorizationProvider: @escaping @Sendable () async -> NoticeLiveAuthorization = NoticeLiveRuntime.defaultAuthorization,
        deliverNotice: @escaping @MainActor @Sendable (String, UInt64, String) -> Void = { id, generation, fingerprint in
            (UIApplication.shared.delegate as? AppDelegate)?
                .acceptResolvedLiveNotice(id: id, pairingGeneration: generation, fingerprint: fingerprint)
        }
    ) {
        self.store = store
        self.key = key
        self.pairingProvider = pairingProvider
        self.authorizationProvider = authorizationProvider
        self.deliverNotice = deliverNotice
        let resolvedTransport: any NoticeLiveTransport
        if let transport {
            self.pairedTransport = nil
            resolvedTransport = transport
        } else {
            let paired = NoticeLivePairedTransport(client: client)
            self.pairedTransport = paired
            resolvedTransport = paired
        }
        let resolvedPoster: any NoticeLivePosting = poster ?? NoticeLiveCenterPoster { userInfo in
            Self.verifiedNoticeID(userInfo: userInfo, key: key)
        }
        self.poster = resolvedPoster
        let scope = ScopeSink()
        self.scope = scope
        let delivery = DeliverySink()
        self.delivery = delivery
        let relevantCheck: @Sendable (String) async -> Bool = relevant ?? { id in
            await NoticeJournalSurface.matched(id, budget: NoticeJournalSurface.foregroundBudget)
        }
        let suppressCheck: @Sendable (String) async -> Bool = suppress ?? { id in
            await NoticeJournalSurface.matched(id)
        }
        self.loop = NoticeLiveLoop(
            transport: resolvedTransport,
            poster: resolvedPoster,
            store: store,
            clock: clock,
            consent: NoticeLiveConsent(ownerEnabled: false, authorization: .notDetermined),
            relevant: relevantCheck,
            suppress: suppressCheck,
            onScope: { pairing, journal in
                scope.handler?(pairing, journal)
            }
        )
        self.opening = NoticeLiveOpening(store: store, pairing: 0, journal: "") { id in
            delivery.handler?(id)
        }
        scope.handler = { [weak self] pairing, journal in
            self?.adopt(pairing: pairing, journal: journal)
        }
        delivery.handler = { [weak self] id in
            self?.deliverResolved(id)
        }
    }

    static func defaultAuthorization() async -> NoticeLiveAuthorization {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .ephemeral:
            return .authorized
        case .provisional:
            return .provisional
        case .denied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .notDetermined
        }
    }

    static func defaultPairingSnapshot() -> PairingSnapshot {
        let snapshot = SPLRuntime.pairingStore.snapshot()
        let token: UInt64
        if let ownerID = snapshot.deviceOwnerID,
           let fingerprint = snapshot.pairing?.fingerprint,
           !fingerprint.isEmpty {
            token = NoticeLiveID.pairingToken(ownerID: ownerID, credentialCID: fingerprint)
        } else {
            token = 0
        }
        return PairingSnapshot(
            token: token,
            pairingGeneration: snapshot.pairingGeneration,
            fingerprint: snapshot.pairing?.fingerprint
        )
    }

    func noteTunnel(port: Int?, pairing: UInt64?, consent: NoticeLiveConsent) {
        self.pairedTransport?.setPort(port)
        self.lock.lock()
        self.consent = consent
        if let pairing, pairing != 0 {
            self.scopeToken = pairing
        }
        let journal = self.journal
        self.desiredTunnel = DesiredTunnel(port: port, pairing: pairing, consent: consent)
        let shouldStart = self.drainTask == nil
        if shouldStart {
            self.drainTask = Task { [weak self] in
                await self?.drainTunnelUpdates()
            }
        }
        self.lock.unlock()
        if let pairing, pairing != 0 {
            self.opening.noteScope(pairing: pairing, journal: journal)
            self.publishResolvedIfReady()
        }
    }

    private func flushTunnelUpdates() async {
        while let task = self.lock.withLock({ self.drainTask }) {
            await task.value
        }
    }

    private func drainTunnelUpdates() async {
        while let next = self.lock.withLock({ () -> DesiredTunnel? in
            guard let pending = self.desiredTunnel else {
                self.drainTask = nil
                return nil
            }
            self.desiredTunnel = nil
            return pending
        }) {
            await self.loop.notePort(port: next.port, pairing: next.pairing, consent: next.consent)
        }
    }

    func retainColdTap(identifier: String, userInfo: [AnyHashable: Any]) -> Bool {
        self.opening.retain(identifier: identifier, userInfo: userInfo)
    }

    func storeBecameReadable() {
        let current = self.pairingProvider()
        if case .readable(let blob) = self.store.load() {
            if current.token == 0 || blob.pairingGeneration == current.token {
                self.adopt(pairing: blob.pairingGeneration, journal: blob.journalGeneration)
            } else {
                self.adopt(pairing: current.token, journal: "")
            }
        }
        Task { [loop = self.loop] in
            await loop.storeBecameReadable()
        }
        self.opening.storeBecameReadable()
        self.publishResolvedIfReady()
    }

    func deliverResolved(_ id: String) {
        guard NoticeLiveID.isNotice(id) else { return }
        self.lock.lock()
        var token = self.scopeToken
        self.lock.unlock()
        if token == 0, case .readable(let blob) = self.store.load() {
            token = blob.pairingGeneration
        }
        self.lock.lock()
        self.pendingResolved = (id: id, token: token)
        self.lock.unlock()
        self.publishResolvedIfReady()
    }

    private func publishResolvedIfReady() {
        let current = self.pairingProvider()
        guard current.token != 0,
              let fingerprint = current.fingerprint,
              !fingerprint.isEmpty
        else { return }
        self.lock.lock()
        guard let resolved = self.pendingResolved else {
            self.lock.unlock()
            return
        }
        self.pendingResolved = nil
        self.lock.unlock()
        guard resolved.token == 0 || resolved.token == current.token else { return }
        let id = resolved.id
        let generation = current.pairingGeneration
        let deliver = self.deliverNotice
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                deliver(id, generation, fingerprint)
            }
        } else {
            Task { @MainActor in
                deliver(id, generation, fingerprint)
            }
        }
    }

    func presentationOptions(
        category: String,
        identifier: String,
        userInfo: [AnyHashable: Any]
    ) async -> UNNotificationPresentationOptions {
        if category == NoticeLivePresenter.sourcesCategory || category == NoticeLivePresenter.observerCategory {
            return NoticeLivePresenter.options(for: .banner)
        }
        if NoticeLiveID.isLocalIdentifier(identifier) {
            return NoticeLivePresenter.options(for: .banner)
        }
        var consent = self.currentConsent()
        if consent.authorization == .notDetermined {
            let resolved = await self.authorizationProvider()
            consent.authorization = resolved
            self.lock.withLock {
                if self.consent.authorization == .notDetermined {
                    self.consent.authorization = resolved
                }
            }
        }
        await self.flushTunnelUpdates()
        let authenticatedPairing = await self.loop.syncedPairingGeneration()
        guard let id = Self.verifiedNoticeID(userInfo: userInfo, key: self.key) else {
            return NoticeLivePresenter.options(for: .banner)
        }
        let currentPairing = await self.loop.pairingGeneration()
        if authenticatedPairing != currentPairing {
            return NoticeLivePresenter.options(for: .quiet)
        }
        let items = await self.poster.snapshot()
        let shown = await self.loop.presentSealed(
            id: id,
            osIdentifier: identifier,
            consent: consent,
            osItems: items,
            authenticatedPairing: authenticatedPairing
        )
        return NoticeLivePresenter.options(for: shown)
    }

    private func currentConsent() -> NoticeLiveConsent {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.consent
    }

    private func adopt(pairing: UInt64, journal: String) {
        self.lock.lock()
        if pairing != 0 {
            self.scopeToken = pairing
        }
        if NoticeLiveID.isNotice(journal) {
            self.journal = journal
        } else if journal.isEmpty {
            self.journal = ""
        }
        self.lock.unlock()
        self.opening.noteScope(pairing: pairing, journal: journal)
    }

    static func verifiedNoticeID(userInfo: [AnyHashable: Any], key: @Sendable () -> Data?) -> String? {
        guard let envelope = userInfo["e"] as? String, let key = key() else { return nil }
        guard let open = PushEnvelope.unseal(envelope: envelope, key: key)?.open else { return nil }
        return NoticeLiveID.noticeID(fromAuthenticatedPath: open)
    }
}
