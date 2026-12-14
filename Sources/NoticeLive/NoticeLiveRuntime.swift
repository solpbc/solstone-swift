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

/// One paired transport. A cleared port or a replaced wait resumes in flight calls as cancelled.
nonisolated final class NoticeLivePairedTransport: NoticeLiveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var port: Int?
    private var waiters: [UUID: CheckedContinuation<NoticeLiveHTTP, Error>] = [:]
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
        guard let port = self.currentPort() else { throw CancellationError() }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<NoticeLiveHTTP, Error>) in
                self.park(id: id, continuation: cont)
                Task {
                    let result: Result<NoticeLiveHTTP, Error>
                    do {
                        let (data, status) = try await self.client.sourceRequest(
                            localPort: port,
                            path: path,
                            timeout: timeout
                        )
                        result = .success(NoticeLiveHTTP(status: status, body: data))
                    } catch {
                        result = .failure(error)
                    }
                    self.finish(id: id, result: result)
                }
            }
        } onCancel: {
            self.finish(id: id, result: .failure(CancellationError()))
        }
    }

    private func currentPort() -> Int? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.port
    }

    private func park(id: UUID, continuation: CheckedContinuation<NoticeLiveHTTP, Error>) {
        self.lock.lock()
        self.waiters[id] = continuation
        self.lock.unlock()
    }

    func cancelWaiters() {
        self.lock.lock()
        let pending = self.waiters
        self.waiters.removeAll()
        self.lock.unlock()
        for (_, continuation) in pending {
            continuation.resume(throwing: CancellationError())
        }
    }

    private func finish(id: UUID, result: Result<NoticeLiveHTTP, Error>) {
        self.lock.lock()
        let continuation = self.waiters.removeValue(forKey: id)
        self.lock.unlock()
        continuation?.resume(with: result)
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
    static let shared = NoticeLiveRuntime()

    private final class ScopeSink: @unchecked Sendable {
        var handler: (@Sendable (UInt64, String) -> Void)?
    }

    private final class OpenedSink: @unchecked Sendable {
        private let lock = NSLock()
        private var id: String?
        func record(_ id: String) {
            self.lock.lock()
            self.id = id
            self.lock.unlock()
        }
        func current() -> String? {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.id
        }
    }

    private let lock = NSLock()
    private let store: NoticeLiveKeychainStore
    private let transport: NoticeLivePairedTransport
    private let poster: NoticeLiveCenterPoster
    private let loop: NoticeLiveLoop
    private let opening: NoticeLiveOpening
    private let opened: OpenedSink
    private let scope: ScopeSink
    private let key: @Sendable () -> Data?
    private var consent = NoticeLiveConsent(ownerEnabled: false, authorization: .notDetermined)
    private var journal = ""
    private var pendingResolvedID: String?

    init(
        store: NoticeLiveKeychainStore = NoticeLiveKeychainStore(),
        client: AuthenticatedHomeClient = AuthenticatedHomeClient(),
        key: @escaping @Sendable () -> Data? = { try? PushKeyStore.production().load() }
    ) {
        self.store = store
        self.key = key
        let transport = NoticeLivePairedTransport(client: client)
        self.transport = transport
        let poster = NoticeLiveCenterPoster { userInfo in
            Self.verifiedNoticeID(userInfo: userInfo, key: key)
        }
        self.poster = poster
        let scope = ScopeSink()
        self.scope = scope
        let opened = OpenedSink()
        self.opened = opened
        self.loop = NoticeLiveLoop(
            transport: transport,
            poster: poster,
            store: store,
            clock: NoticeLiveSystemClock(),
            consent: NoticeLiveConsent(ownerEnabled: false, authorization: .notDetermined),
            relevant: { id in
                await NoticeJournalSurface.matched(id, budget: NoticeJournalSurface.foregroundBudget)
            },
            suppress: { id in
                await NoticeJournalSurface.matched(id)
            },
            onScope: { pairing, journal in
                scope.handler?(pairing, journal)
            }
        )
        self.opening = NoticeLiveOpening(store: store, pairing: 0, journal: "") { id in
            opened.record(id)
            NoticeLiveRuntime.shared.deliverResolved(id)
        }
        scope.handler = { [weak self] pairing, journal in
            self?.adopt(pairing: pairing, journal: journal)
        }
    }

    func noteTunnel(port: Int?, pairing: UInt64?, consent: NoticeLiveConsent) {
        self.transport.setPort(port)
        self.lock.lock()
        self.consent = consent
        let journal = self.journal
        self.lock.unlock()
        if let pairing, pairing != 0 {
            self.opening.noteScope(pairing: pairing, journal: journal)
            self.publishResolvedIfReady()
        }
        Task {
            await self.loop.notePort(port: port, pairing: pairing, consent: consent)
        }
    }

    func retainColdTap(identifier: String, userInfo: [AnyHashable: Any]) -> Bool {
        self.opening.retain(identifier: identifier, userInfo: userInfo)
    }

    func storeBecameReadable() {
        if case .readable(let blob) = self.store.load() {
            self.adopt(pairing: blob.pairingGeneration, journal: blob.journalGeneration)
        }
        self.opening.storeBecameReadable()
        self.publishResolvedIfReady()
    }

    func deliverResolved(_ id: String) {
        guard NoticeLiveID.isNotice(id) else { return }
        self.lock.lock()
        self.pendingResolvedID = id
        self.lock.unlock()
        self.publishResolvedIfReady()
    }

    private func publishResolvedIfReady() {
        let snapshot = SPLRuntime.pairingStore.snapshot()
        guard snapshot.pairingGeneration != 0,
              let fingerprint = snapshot.pairing?.fingerprint,
              !fingerprint.isEmpty
        else { return }
        self.lock.lock()
        let id = self.pendingResolvedID
        self.pendingResolvedID = nil
        self.lock.unlock()
        guard let id else { return }
        let generation = snapshot.pairingGeneration
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                (UIApplication.shared.delegate as? AppDelegate)?
                    .acceptResolvedLiveNotice(id: id, pairingGeneration: generation, fingerprint: fingerprint)
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    (UIApplication.shared.delegate as? AppDelegate)?
                        .acceptResolvedLiveNotice(id: id, pairingGeneration: generation, fingerprint: fingerprint)
                }
            }
        }
    }

    func openedNoticeID() -> String? {
        self.opened.current()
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
        let authenticatedPairing = await self.loop.pairingGeneration()
        let consent = self.currentConsent()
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
        if NoticeLiveID.isNotice(journal) {
            self.journal = journal
        }
        self.lock.unlock()
        self.opening.noteScope(pairing: pairing, journal: journal)
    }

    private static func verifiedNoticeID(userInfo: [AnyHashable: Any], key: @Sendable () -> Data?) -> String? {
        guard let envelope = userInfo["e"] as? String, let key = key() else { return nil }
        guard let open = PushEnvelope.unseal(envelope: envelope, key: key)?.open else { return nil }
        return NoticeLiveID.noticeID(fromAuthenticatedPath: open)
    }
}
