// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneMobile
import UIKit
import UserNotifications
import os

nonisolated protocol NoticeLiveTunneling: Sendable {
    func noteTunnel(port: Int?, pairingScope: String, consent: NoticeLiveConsent, foregroundActive: Bool)
    func forgetJournal()
}

nonisolated struct NoticeLiveSystemClock: NoticeLiveClock {
    func sleep(_ duration: Duration) async {
        try? await Task.sleep(for: duration)
    }
}

/// One paired loopback transport reusing a single `URLSession` across requests.
/// Carries loopback capability, disables proxies, refuses redirects, enforces task-level timeouts,
/// and preserves HTTP status codes on bounded body truncation.
nonisolated final class NoticeLivePairedTransport: NoticeLiveTransport, Sendable {
    private struct State: Sendable {
        var port: Int?
        var session: URLSession?
        var tasks: [UUID: Task<NoticeLiveHTTP, Error>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let sessionFactory: @Sendable () -> URLSession

    init(sessionFactory: @escaping @Sendable () -> URLSession = AuthenticatedHomeClient.makeReusableLoopbackSession) {
        self.sessionFactory = sessionFactory
    }

    deinit {
        let session = self.state.withLock { state -> URLSession? in
            let current = state.session
            state.session = nil
            return current
        }
        session?.invalidateAndCancel()
    }

    func setPort(_ port: Int?) {
        self.state.withLock { $0.port = port }
    }

    func get(path: String, timeout: Duration, maxBytes: Int) async throws -> NoticeLiveHTTP {
        guard !Task.isCancelled else { throw CancellationError() }
        guard let (port, session) = self.acquireSession() else { throw CancellationError() }
        let id = UUID()
        let requestTask = Task<NoticeLiveHTTP, Error> {
            let (data, status, truncated) = try await AuthenticatedHomeClient.cappedLoopbackGET(
                in: session,
                localPort: port,
                path: path,
                timeout: timeout,
                maxBytes: maxBytes
            )
            try Task.checkCancellation()
            return NoticeLiveHTTP(status: status, body: data, bodyTruncated: truncated)
        }
        let parked = self.state.withLock { state -> Bool in
            if Task.isCancelled { return false }
            state.tasks[id] = requestTask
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

    func cancelWaiters() {
        let pending = self.state.withLock { state -> [Task<NoticeLiveHTTP, Error>] in
            let values = Array(state.tasks.values)
            state.tasks.removeAll()
            return values
        }
        for task in pending {
            task.cancel()
        }
    }

    private func acquireSession() -> (Int, URLSession)? {
        self.state.withLock { state in
            guard let port = state.port else { return nil }
            if let existing = state.session {
                return (port, existing)
            }
            let created = self.sessionFactory()
            state.session = created
            return (port, created)
        }
    }

    private func removeTask(id: UUID) {
        self.state.withLock { _ = $0.tasks.removeValue(forKey: id) }
    }

    private func cancelTask(id: UUID) {
        let task = self.state.withLock { $0.tasks.removeValue(forKey: id) }
        task?.cancel()
    }
}

/// Bridges `UNUserNotificationCenter` with O(1) push-key loading per snapshot pass.
nonisolated final class NoticeLiveCenterPoster: NoticeLivePosting, Sendable {
    private let loadKey: @Sendable () -> Data?

    init(loadKey: @escaping @Sendable () -> Data?) {
        self.loadKey = loadKey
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
        let requests = pending + delivered.map(\.request)
        return Self.items(from: requests, loadKey: self.loadKey)
    }

    /// Maps notification requests to `NoticeLiveOSItem`, loading the push key at most once
    /// across the entire batch (only if at least one request carries a sealed envelope).
    static func items(
        from requests: [UNNotificationRequest],
        loadKey: @Sendable () -> Data?
    ) -> [NoticeLiveOSItem] {
        let needsKey = requests.contains { request in
            let category = request.content.categoryIdentifier
            guard category != NoticeLivePresenter.sourcesCategory,
                  category != NoticeLivePresenter.observerCategory,
                  category != NoticeLivePresenter.screencastCategory,
                  !NoticeLiveID.isLocalIdentifier(request.identifier)
            else { return false }
            return request.content.userInfo["e"] is String
        }
        let keyData = needsKey ? loadKey() : nil
        return requests.map { request in
            let userInfo = request.content.userInfo
            let category = request.content.categoryIdentifier
            let isLocal = NoticeLiveID.isLocalIdentifier(request.identifier)
            let envelope = userInfo["e"] as? String
            let verifiedID: String?
            if let envelope, let keyData, !isLocal,
               category != NoticeLivePresenter.sourcesCategory,
               category != NoticeLivePresenter.observerCategory,
               category != NoticeLivePresenter.screencastCategory,
               let open = PushEnvelope.unseal(envelope: envelope, key: keyData)?.open
            {
                verifiedID = NoticeLiveID.noticeID(fromAuthenticatedPath: open)
            } else {
                verifiedID = nil
            }
            return NoticeLiveOSItem(
                identifier: request.identifier,
                verifiedNoticeID: verifiedID,
                category: category,
                liveActivity: false,
                hasSealedEnvelope: envelope != nil,
                isLocalNotice: isLocal
            )
        }
    }
}

/// The app's one live subscriber. Coordinates `NoticeLiveLoop`, `NoticeLiveOpening`, and
/// a lock-guarded in-memory shadow state so `willPresent` returns without Keychain or WebView I/O.
nonisolated final class NoticeLiveRuntime: NoticeLiveTunneling, Sendable {
    struct PairingSnapshot: Equatable, Sendable {
        var scope: String
        var pairingGeneration: UInt64
        var fingerprint: String?
    }

    static let shared = NoticeLiveRuntime()

    private struct DesiredState: Sendable {
        var port: Int?
        var pairingScope: String
        var consent: NoticeLiveConsent
        var foregroundActive: Bool
    }

    private enum PendingOp: Sendable {
        case noteState(DesiredState)
        case forgetJournal(UInt64)
        case storeBecameReadable(targetScope: String)
        case commitSealed(
            id: String,
            osIdentifier: String,
            targetScope: String,
            lens: NoticeEngine.Lens,
            shouldMarkPosted: Bool
        )
    }

    private struct ShadowState: Sendable {
        var consent = NoticeLiveConsent(ownerEnabled: false, authorization: .notDetermined)
        var foregroundActive = false
        var pairingScope = ""
        var journal = ""
        var book = NoticeEngine.NoticeBook.empty()
        var bookLoaded = false
        var bookToken: UInt64?
        var recentSealed: [String: (osID: String?, scope: String)] = [:]
        var pendingResolved: (id: String, scope: String)?
        var forgetEpoch: UInt64 = 0
        var completedForgetEpoch: UInt64 = 0
        var pendingOps: [PendingOp] = []
        var drainTask: Task<Void, Never>?

        var hasActiveForgetBarrier: Bool {
            self.forgetEpoch != self.completedForgetEpoch
        }
    }

    private final class SinkBox<T: Sendable>: Sendable {
        private let lock = OSAllocatedUnfairLock<T?>(initialState: nil)
        func set(_ value: T) { self.lock.withLock { $0 = value } }
        func get() -> T? { self.lock.withLock { $0 } }
    }

    private let shadow = OSAllocatedUnfairLock(initialState: ShadowState())
    private let store: any NoticeLiveStoring
    private let pairedTransport: NoticeLivePairedTransport?
    private let poster: any NoticeLivePosting
    let loop: NoticeLiveLoop
    private let opening: NoticeLiveOpening
    private let key: @Sendable () -> Data?
    private let visibleNoticeIDProvider: @MainActor @Sendable () -> String?
    private let pairingProvider: @Sendable () -> PairingSnapshot
    private let authorizationProvider: @Sendable () async -> NoticeLiveAuthorization
    private let deliverNotice: @MainActor @Sendable (String, UInt64, String) -> Void

    init(
        store: any NoticeLiveStoring = NoticeLiveKeychainStore(),
        transport: (any NoticeLiveTransport)? = nil,
        poster: (any NoticeLivePosting)? = nil,
        clock: any NoticeLiveClock = NoticeLiveSystemClock(),
        key: @escaping @Sendable () -> Data? = { try? PushKeyStore.production().load() },
        visibleNoticeIDProvider: @escaping @MainActor @Sendable () -> String? = { NoticeJournalSurface.cachedVisibleNoticeID() },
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
        self.visibleNoticeIDProvider = visibleNoticeIDProvider
        self.pairingProvider = pairingProvider
        self.authorizationProvider = authorizationProvider
        self.deliverNotice = deliverNotice

        let resolvedTransport: any NoticeLiveTransport
        if let transport {
            self.pairedTransport = nil
            resolvedTransport = transport
        } else {
            let paired = NoticeLivePairedTransport()
            self.pairedTransport = paired
            resolvedTransport = paired
        }
        let resolvedPoster: any NoticeLivePosting = poster ?? NoticeLiveCenterPoster(loadKey: key)
        self.poster = resolvedPoster

        let scopeBox = SinkBox<@Sendable (String, String) -> Void>()
        let bookBox = SinkBox<@Sendable (NoticeEngine.NoticeBook, Bool) -> Void>()
        let deliveryBox = SinkBox<@Sendable (String) -> Void>()
        let settledBox = SinkBox<@Sendable (String) -> Bool>()

        let suppressCheck: @Sendable (String) async -> Bool = suppress ?? { id in
            await NoticeJournalSurface.matched(id)
        }

        self.loop = NoticeLiveLoop(
            transport: resolvedTransport,
            poster: resolvedPoster,
            store: store,
            clock: clock,
            consent: NoticeLiveConsent(ownerEnabled: false, authorization: .notDetermined),
            foregroundActive: false,
            suppress: suppressCheck,
            isConcurrentlySettled: { id in settledBox.get()?(id) ?? false },
            onScope: { scope, journal in scopeBox.get()?(scope, journal) },
            onBookSync: { book, loaded in bookBox.get()?(book, loaded) }
        )
        self.opening = NoticeLiveOpening(store: store, pairingScope: "", journal: "") { id in
            deliveryBox.get()?(id)
        }

        scopeBox.set { [weak self] scope, journal in
            self?.adopt(pairingScope: scope, journal: journal)
        }
        bookBox.set { [weak self] book, loaded in
            self?.syncShadowBook(book, loaded: loaded)
        }
        deliveryBox.set { [weak self] id in
            self?.deliverResolved(id)
        }
        settledBox.set { [weak self] id in
            self?.isShadowSettled(id) ?? false
        }

        if case .readable(let initialBook) = store.load() {
            self.syncShadowBook(initialBook, loaded: true)
        }
    }

    static func defaultAuthorization() async -> NoticeLiveAuthorization {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .ephemeral: return .authorized
        case .provisional: return .provisional
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    static func defaultPairingSnapshot() -> PairingSnapshot {
        let snapshot = SPLRuntime.pairingStore.snapshot()
        let scope: String
        if let ownerID = snapshot.deviceOwnerID,
           let fingerprint = snapshot.pairing?.fingerprint,
           !fingerprint.isEmpty
        {
            scope = NoticeLiveID.pairingScope(ownerID: ownerID, credentialCID: fingerprint)
        } else {
            scope = ""
        }
        return PairingSnapshot(
            scope: scope,
            pairingGeneration: snapshot.pairingGeneration,
            fingerprint: snapshot.pairing?.fingerprint
        )
    }

    func noteTunnel(
        port: Int?,
        pairingScope: String,
        consent: NoticeLiveConsent,
        foregroundActive: Bool
    ) {
        self.pairedTransport?.setPort(port)
        let journal: String = self.shadow.withLock { state in
            state.consent = consent
            state.foregroundActive = foregroundActive
            if !pairingScope.isEmpty {
                if !state.pairingScope.isEmpty && state.pairingScope != pairingScope {
                    state.recentSealed.removeAll()
                    state.journal = ""
                }
                state.pairingScope = pairingScope
            }
            let desired = DesiredState(
                port: port,
                pairingScope: pairingScope,
                consent: consent,
                foregroundActive: foregroundActive
            )
            self.enqueueLocked(.noteState(desired), state: &state)
            return state.journal
        }
        if !pairingScope.isEmpty {
            self.opening.noteScope(pairingScope: pairingScope, journal: journal)
            self.publishResolvedIfReady()
        }
    }

    func forgetJournal() {
        self.pairedTransport?.setPort(nil)
        self.pairedTransport?.cancelWaiters()
        self.shadow.withLock { state in
            state.forgetEpoch &+= 1
            let epoch = state.forgetEpoch
            state.consent.ownerEnabled = false
            state.pairingScope = ""
            state.journal = ""
            state.book = .empty()
            state.bookToken = nil
            state.recentSealed.removeAll()
            state.pendingResolved = nil
            self.enqueueLocked(.forgetJournal(epoch), state: &state)
        }
        self.opening.resetForUnpair()
    }

    func flushUpdatesForTesting() async {
        while let task = self.shadow.withLock({ $0.drainTask }) {
            await task.value
        }
    }

    private func enqueueLocked(_ op: PendingOp, state: inout ShadowState) {
        switch op {
        case .noteState:
            if case .noteState = state.pendingOps.last {
                state.pendingOps[state.pendingOps.count - 1] = op
            } else {
                state.pendingOps.append(op)
            }
        case .forgetJournal(let epoch):
            state.pendingOps.removeAll { existing in
                switch existing {
                case .noteState, .commitSealed, .forgetJournal: return true
                case .storeBecameReadable: return false
                }
            }
            state.pendingOps.append(.forgetJournal(epoch))
        case .storeBecameReadable, .commitSealed:
            state.pendingOps.append(op)
        }
        if state.drainTask == nil {
            state.drainTask = Task { [weak self] in
                await self?.drainStateUpdates()
            }
        }
    }

    private func drainStateUpdates() async {
        while let next = self.shadow.withLock({ state -> PendingOp? in
            guard !state.pendingOps.isEmpty else {
                state.drainTask = nil
                return nil
            }
            return state.pendingOps.removeFirst()
        }) {
            switch next {
            case .noteState(let desired):
                await self.loop.noteState(
                    port: desired.port,
                    pairingScope: desired.pairingScope,
                    consent: desired.consent,
                    foregroundActive: desired.foregroundActive
                )
            case .forgetJournal(let epoch):
                await self.loop.forgetJournal()
                let shouldResetOpening: Bool = self.shadow.withLock { state in
                    guard state.forgetEpoch == epoch else { return false }
                    state.completedForgetEpoch = epoch
                    guard state.pairingScope.isEmpty else { return false }
                    state.journal = ""
                    state.book = .empty()
                    state.recentSealed.removeAll()
                    state.pendingResolved = nil
                    return true
                }
                if shouldResetOpening {
                    self.opening.resetForUnpair()
                }
            case .storeBecameReadable(let targetScope):
                await self.loop.storeBecameReadable(targetScope: targetScope)
            case .commitSealed(let id, let osIdentifier, let targetScope, let lens, let shouldMarkPosted):
                await self.loop.commitSealedPresentation(
                    id: id,
                    osIdentifier: osIdentifier,
                    targetScope: targetScope,
                    lens: lens,
                    shouldMarkPosted: shouldMarkPosted
                )
            }
        }
    }

    func retainColdTap(identifier: String, userInfo: [AnyHashable: Any]) -> Bool {
        self.opening.retain(identifier: identifier, userInfo: userInfo)
    }

    func storeBecameReadable() {
        let current = self.pairingProvider()
        if !current.scope.isEmpty {
            let tokenBeforeLoad = self.store.token()
            if case .readable(let book) = self.store.load() {
                self.syncShadowBook(book, loaded: true, token: tokenBeforeLoad, onlyIfNewer: true)
                if book.pairingScope == current.scope {
                    self.adopt(pairingScope: book.pairingScope, journal: book.generation)
                } else {
                    self.adopt(pairingScope: current.scope, journal: "")
                }
            }
        }
        self.shadow.withLock { state in
            self.enqueueLocked(.storeBecameReadable(targetScope: current.scope), state: &state)
        }
        self.opening.storeBecameReadable()
        self.publishResolvedIfReady()
    }

    func discardPendingTap() {
        self.opening.discardPendingTap()
        self.shadow.withLock { $0.pendingResolved = nil }
    }

    func deliverResolved(_ id: String) {
        guard NoticeLiveID.isNotice(id) else { return }
        var scope = self.shadow.withLock { $0.pairingScope }
        if scope.isEmpty, case .readable(let book) = self.store.load() {
            scope = book.pairingScope
        }
        let resolvedScope = scope
        self.shadow.withLock { $0.pendingResolved = (id: id, scope: resolvedScope) }
        self.publishResolvedIfReady()
    }

    private func publishResolvedIfReady() {
        // Leave the pending id cancellable until the main actor takes it.
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.deliverPendingTap() }
        } else if self.shadow.withLock({ $0.pendingResolved != nil }) {
            Task { @MainActor in self.deliverPendingTap() }
        }
    }

    @MainActor
    private func deliverPendingTap() {
        let current = self.pairingProvider()
        guard !current.scope.isEmpty,
              let fingerprint = current.fingerprint,
              !fingerprint.isEmpty
        else { return }
        let resolved: (id: String, scope: String)? = self.shadow.withLock { state in
            guard let pending = state.pendingResolved else { return nil }
            state.pendingResolved = nil
            return pending
        }
        guard let resolved, resolved.scope.isEmpty || resolved.scope == current.scope else { return }
        self.deliverNotice(resolved.id, current.pairingGeneration, fingerprint)
    }

    /// Fast, non-blocking foreground presentation decision for `UNUserNotificationCenterDelegate.willPresent`.
    /// Never calls `poster.snapshot()`, never evaluates WebView JS, and never blocks on Keychain writes.
    func presentationOptions(
        category: String,
        identifier: String,
        userInfo: [AnyHashable: Any]
    ) async -> UNNotificationPresentationOptions {
        if category == NoticeLivePresenter.screencastCategory {
            return NoticeLivePresenter.quietOptions
        }
        if category == NoticeLivePresenter.sourcesCategory || category == NoticeLivePresenter.observerCategory {
            return NoticeLivePresenter.bannerOptions
        }
        if NoticeLiveID.isLocalIdentifier(identifier) {
            return NoticeLivePresenter.bannerOptions
        }

        var consent = self.shadow.withLock { $0.consent }
        if !consent.ownerEnabled || consent.authorization == .denied {
            return NoticeLivePresenter.quietOptions
        }
        if consent.authorization == .notDetermined {
            let resolved = await self.authorizationProvider()
            consent = self.shadow.withLock { state in
                if state.consent.authorization == .notDetermined {
                    state.consent.authorization = resolved
                }
                return state.consent
            }
            if !consent.ownerEnabled || consent.authorization == .denied {
                return NoticeLivePresenter.quietOptions
            }
        }

        guard let id = Self.verifiedNoticeID(userInfo: userInfo, key: self.key) else {
            let latest = self.shadow.withLock { $0.consent }
            guard latest.ownerEnabled && latest.authorization != .denied else {
                return NoticeLivePresenter.quietOptions
            }
            return latest.authorization == .provisional
                ? NoticeLivePresenter.provisionalListOptions
                : NoticeLivePresenter.bannerOptions
        }

        let visibleNoticeID = await MainActor.run { self.visibleNoticeIDProvider() }

        enum ShadowDecision {
            case uninitialized(provisional: Bool)
            case staleScope
            case show(provisional: Bool)
            case suppress
        }

        let decision: ShadowDecision = self.shadow.withLock { state in
            let lockedConsent = state.consent
            if !lockedConsent.ownerEnabled || lockedConsent.authorization == .denied {
                return .suppress
            }
            let lockedProvisional = lockedConsent.authorization == .provisional
            let targetScope = state.pairingScope
            if targetScope.isEmpty {
                return .uninitialized(provisional: lockedProvisional)
            }
            if state.bookLoaded, !state.book.pairingScope.isEmpty, state.book.pairingScope != targetScope {
                return .staleScope
            }
            if state.recentSealed[id]?.scope == targetScope {
                return .suppress
            }
            let lens = NoticeEngine.Lens(
                permission: true,
                preference: lockedConsent.ownerEnabled,
                foregroundNoticeID: visibleNoticeID,
                historyVisible: false
            )
            guard case .success(let step) = NoticeEngine.bookStep(
                book: state.book,
                command: .applySealed(id: id, lens: lens)
            ), case .item(let effect, _, let shouldPost) = step.effect else {
                return .uninitialized(provisional: lockedProvisional)
            }
            if shouldPost || effect == .sealed {
                if case .success(let marked) = NoticeEngine.bookStep(
                    book: step.book,
                    command: .markPosted(id: id, osID: identifier, revision: nil)
                ) {
                    state.book = marked.book
                }
                state.recentSealed[id] = (osID: identifier, scope: targetScope)
                self.enqueueLocked(
                    .commitSealed(
                        id: id,
                        osIdentifier: identifier,
                        targetScope: targetScope,
                        lens: lens,
                        shouldMarkPosted: true
                    ),
                    state: &state
                )
                return .show(provisional: lockedProvisional)
            }
            state.book = step.book
            if step.dirty {
                state.recentSealed[id] = (osID: nil, scope: targetScope)
                self.enqueueLocked(
                    .commitSealed(
                        id: id,
                        osIdentifier: identifier,
                        targetScope: targetScope,
                        lens: lens,
                        shouldMarkPosted: false
                    ),
                    state: &state
                )
            }
            return .suppress
        }

        switch decision {
        case .uninitialized(let provisional):
            return provisional ? NoticeLivePresenter.provisionalListOptions : NoticeLivePresenter.bannerOptions
        case .staleScope, .suppress:
            return NoticeLivePresenter.quietOptions
        case .show(let provisional):
            return provisional ? NoticeLivePresenter.provisionalListOptions : NoticeLivePresenter.bannerOptions
        }
    }

    private func syncShadowBook(
        _ book: NoticeEngine.NoticeBook,
        loaded: Bool,
        token: UInt64? = nil,
        onlyIfNewer: Bool = false
    ) {
        let resolvedToken = token ?? (loaded ? self.store.token() : nil)
        self.shadow.withLock { state in
            guard !state.hasActiveForgetBarrier else { return }
            if onlyIfNewer,
               state.bookLoaded,
               state.book.pairingScope == book.pairingScope,
               let existingToken = state.bookToken,
               let resolvedToken,
               resolvedToken <= existingToken
            {
                return
            }
            state.book = book
            state.bookLoaded = loaded
            if let resolvedToken {
                state.bookToken = resolvedToken
            }
            // Prune recentSealed once persisted into book or when pairing scope changed to a different non-empty scope.
            for (id, entry) in state.recentSealed {
                if (!book.pairingScope.isEmpty && entry.scope != book.pairingScope)
                    || book.entries[id]?.settled == true
                {
                    state.recentSealed.removeValue(forKey: id)
                } else if let osID = entry.osID,
                          case .success(let merged) = NoticeEngine.bookStep(
                              book: state.book,
                              command: .markPosted(id: id, osID: osID, revision: nil)
                          )
                {
                    state.book = merged.book
                } else if entry.osID == nil,
                          case .success(let merged) = NoticeEngine.bookStep(
                              book: state.book,
                              command: .applySealed(
                                  id: id,
                                  lens: NoticeEngine.Lens(
                                      permission: true,
                                      preference: true,
                                      foregroundNoticeID: id,
                                      historyVisible: false
                                  )
                              )
                          )
                {
                    state.book = merged.book
                }
            }
        }
    }

    private func isShadowSettled(_ id: String) -> Bool {
        self.shadow.withLock { state in
            state.recentSealed[id]?.scope == state.pairingScope
                || state.book.entries[id]?.settled == true
        }
    }

    private func adopt(pairingScope: String, journal: String) {
        let applied: Bool = self.shadow.withLock { state in
            guard !state.hasActiveForgetBarrier else { return false }
            if !pairingScope.isEmpty {
                if !state.pairingScope.isEmpty && state.pairingScope != pairingScope {
                    state.journal = ""
                }
                state.pairingScope = pairingScope
            }
            if !journal.isEmpty {
                state.journal = journal
            } else if pairingScope.isEmpty {
                state.journal = ""
            }
            return true
        }
        if applied {
            self.opening.noteScope(pairingScope: pairingScope, journal: journal)
        }
    }

    static func verifiedNoticeID(userInfo: [AnyHashable: Any], key: @Sendable () -> Data?) -> String? {
        guard let envelope = userInfo["e"] as? String, let key = key() else { return nil }
        guard let open = PushEnvelope.unseal(envelope: envelope, key: key)?.open else { return nil }
        return NoticeLiveID.noticeID(fromAuthenticatedPath: open)
    }
}
