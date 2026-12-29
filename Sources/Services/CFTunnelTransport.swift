// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os
import SolstoneSPL

nonisolated private let cfTunnelTransportLog = Logger(subsystem: "app.solstone.swift", category: "tunnel")

enum CFTunnelTransportError: Error, Sendable, Equatable {
    case missingPairing
}

private enum ConnectStartupRaceResult: Sendable {
    case port(Int)
    case terminal(SessionError)
    case windowClosed
}

private actor ConnectWindowTerminalSignal {
    private enum Phase: Equatable {
        case openUnarmed
        case openArmed
        case resolved
        case closed
    }

    private var phase: Phase = .openUnarmed
    private let stream: AsyncStream<SessionError>
    private let continuation: AsyncStream<SessionError>.Continuation

    init() {
        let terminal = AsyncStream<SessionError>.makeStream()
        self.stream = terminal.stream
        self.continuation = terminal.continuation
    }

    func observe(_ state: SolstoneSPL.TunnelState) -> Bool {
        switch phase {
        case .closed:
            return false
        case .resolved:
            return true
        case .openUnarmed:
            switch state {
            case .connecting, .tlsHandshaking, .awaitingBroker, .connected:
                phase = .openArmed
                return false
            case .disconnected, .failed:
                return true
            }
        case .openArmed:
            switch state {
            case .disconnected:
                resolve(.transportFailed(AppStrings.ios_services_observe()))
                return true
            case .failed(let error):
                resolve(error)
                return true
            case .connecting, .tlsHandshaking, .awaitingBroker, .connected:
                return false
            }
        }
    }

    func waitForTerminal() async -> SessionError? {
        for await error in stream {
            return error
        }
        return nil
    }

    func close() {
        guard phase != .closed else {
            return
        }
        phase = .closed
        continuation.finish()
    }

    private func resolve(_ error: SessionError) {
        guard phase != .resolved, phase != .closed else {
            return
        }
        phase = .resolved
        continuation.yield(error)
        continuation.finish()
    }
}

/// A session whose keepalive cadence can change while it is connected. `TunnelSession` has it and
/// `TunnelSessioning` doesn't ask for it, so the transport reaches it with a cast.
nonisolated protocol KeepaliveCadenceAdjusting: Sendable {
    func setKeepaliveInterval(_ interval: Duration) async
}

extension TunnelSession: KeepaliveCadenceAdjusting {}
extension KeyedTunnelSession: KeepaliveCadenceAdjusting {}

/// Runs `OrphanedIdentityPurge.purgeOrphanedIdentities()` once off the main thread at launch and
/// gates TLS session assembly until the purge finishes, so startup never blocks
/// `SolstoneSwiftApp.init()`.
nonisolated final class InnerTLSOrphanPurgeBarrier: @unchecked Sendable {
    static let shared = InnerTLSOrphanPurgeBarrier()

    private struct State {
        var started = false
        var finished = false
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// Strictly once-only idempotent. Subsequent calls are no-ops.
    func start(purge: @escaping @Sendable () -> Void = { OrphanedIdentityPurge.purgeOrphanedIdentities() }) {
        let shouldStart = self.state.withLock { state -> Bool in
            guard !state.started else { return false }
            state.started = true
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) { [weak self] in
            purge()
            self?.finish()
        }
    }

    /// Waits for an already-started purge to finish. Returns immediately if `start()` was
    /// never called or already finished. Throws `CancellationError` immediately if the
    /// caller task is cancelled while waiting, without cancelling the shared purge.
    func waitIfStarted() async throws {
        let fastReturn = self.state.withLock { state -> Bool in
            !state.started || state.finished
        }
        if fastReturn {
            try Task.checkCancellation()
            return
        }
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case resumeSuccess, resumeCancelled, queued }
                let action: Action = self.state.withLock { state in
                    if !state.started || state.finished {
                        return .resumeSuccess
                    }
                    if Task.isCancelled {
                        return .resumeCancelled
                    }
                    state.waiters.append((id: waiterID, continuation: continuation))
                    return .queued
                }
                switch action {
                case .resumeSuccess:
                    continuation.resume()
                case .resumeCancelled:
                    continuation.resume(throwing: CancellationError())
                case .queued:
                    break
                }
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(id: waiterID)
        }
    }

    private func finish() {
        let waiters = self.state.withLock { state -> [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] in
            state.finished = true
            let copy = state.waiters
            state.waiters.removeAll()
            return copy
        }
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    private func cancelWaiter(id: UUID) {
        let removed = self.state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiters.remove(at: index).continuation
        }
        removed?.resume(throwing: CancellationError())
    }
}

@MainActor
@Observable
final class CFTunnelTransport: Transporting {
    private static let defaultAttemptUpdatesDrainDeadline = Duration.seconds(2)
    /// The LAN keepalive pings this often in the foreground, so a path that goes dark is found
    /// within about a second and a half.
    nonisolated static let foregroundKeepaliveInterval: Duration = .milliseconds(500)
    /// In the background nothing shows the connection, and the liveness probe there runs about
    /// every 18 s too, so the keepalive stays inside the journal's 30 s active window.
    nonisolated static let backgroundKeepaliveInterval: Duration = .seconds(18)

    public private(set) var connectionMode: ConnectionMode?
    public private(set) var generationSnapshot = TransportGenerationSnapshot(
        currentGeneration: 0,
        activeGeneration: nil,
        lastClosedGeneration: nil
    )
    @ObservationIgnored
    private let appConfig: AppConfig?
    @ObservationIgnored
    private let diagnosticLog: DiagnosticLog?
    @ObservationIgnored
    private let loadPairing: @Sendable () throws -> StoredPairing?
    @ObservationIgnored
    private let makeSession: @Sendable (StoredPairing) -> any TunnelSessioning & LoopbackBridging

    @ObservationIgnored
    private var session: (any TunnelSessioning & LoopbackBridging)?
    @ObservationIgnored
    private var sessionEpoch: UInt64 = 0
    @ObservationIgnored
    private let loopback: LoopbackGuard
    /// The app's requests may use the bridge while this is set.
    @ObservationIgnored
    private var loopbackLink: LoopbackGuard.Link?
    @ObservationIgnored
    private var stateTask: Task<Void, Never>?
    @ObservationIgnored
    private var connectionModeTask: Task<Void, Never>?
    @ObservationIgnored
    private var attemptUpdatesTask: Task<Void, Never>?
    @ObservationIgnored
    private let attemptUpdatesDrainDeadline: Duration
    @ObservationIgnored
    private let origins: JournalWebOriginStore
    @ObservationIgnored
    private let orphanPurgeBarrier: InnerTLSOrphanPurgeBarrier
    /// Returns once no journal page can ask the loopback port for anything.
    @ObservationIgnored
    private let giveUpPort: @MainActor (JournalBoundPort) async -> Bool
    /// Told of each port the bridge binds, with what ends the link behind it.
    @ObservationIgnored
    private let portBound: @MainActor (JournalBoundPort) -> Void
    @ObservationIgnored
    private var boundPort: JournalBoundPort?
    @ObservationIgnored
    private var inBackground = false

    init(
        appConfig: AppConfig? = nil,
        diagnosticLog: DiagnosticLog? = nil,
        loadPairing: @escaping @Sendable () throws -> StoredPairing? = { try SPLRuntime.keychainStore.load() },
        makeSession: @escaping @Sendable (StoredPairing) -> any TunnelSessioning & LoopbackBridging = CFTunnelTransport.makeProductionSession,
        attemptUpdatesDrainDeadline: Duration = CFTunnelTransport.defaultAttemptUpdatesDrainDeadline,
        origins: JournalWebOriginStore = .shared,
        orphanPurgeBarrier: InnerTLSOrphanPurgeBarrier = .shared,
        giveUpPort: @escaping @MainActor (JournalBoundPort) async -> Bool = { await JournalPageFence.shared.giveUp($0) },
        portBound: @escaping @MainActor (JournalBoundPort) -> Void = { JournalPageFence.shared.bound($0) },
        loopback: LoopbackGuard = .shared
    ) {
        self.loopback = loopback
        self.appConfig = appConfig
        self.diagnosticLog = diagnosticLog
        self.loadPairing = loadPairing
        self.makeSession = makeSession
        self.attemptUpdatesDrainDeadline = attemptUpdatesDrainDeadline
        self.origins = origins
        self.orphanPurgeBarrier = orphanPurgeBarrier
        self.giveUpPort = giveUpPort
        self.portBound = portBound
    }

    public func connect(
        candidates: [TransportEndpoint],
        onDisconnect: @Sendable @escaping (Error?) -> Void,
        onStageChange: @Sendable @escaping (TransportStage) -> Void
    ) async throws -> Int {
        self.sessionEpoch &+= 1
        let epoch = self.sessionEpoch
        try await self.orphanPurgeBarrier.waitIfStarted()
        try self.checkCurrent(epoch)
        onStageChange(.preparingCandidates)
        guard let pairing = try loadPairing() else {
            onStageChange(.failed(AppStrings.ios_services_connect()))
            throw CFTunnelTransportError.missingPairing
        }

        let session = makeSession(pairing)
        self.session = session
        let connectWindow = ConnectWindowTerminalSignal()
        observe(
            session: session,
            onDisconnect: onDisconnect,
            onStageChange: onStageChange,
            connectWindow: connectWindow
        )
        observeConnectionModeUpdates(session.connectionModeUpdates)
        observeAttemptUpdates(session, onStageChange: onStageChange)
        observeUnknownJournalSightings(session, onStageChange: onStageChange)
        await applyKeepaliveInterval(to: session)

        do {
            let port = try await raceStartupAgainstConnectWindow(
                session: session,
                journalInstanceID: pairing.instanceID,
                candidates: candidates,
                onStageChange: onStageChange,
                connectWindow: connectWindow,
                epoch: epoch
            )
            await connectWindow.close()
            try self.checkCurrent(epoch)
            return port
        } catch {
            await connectWindow.close()
            // Unless a later connection has taken over, whose link this then is.
            if epoch == self.sessionEpoch, let link = self.loopbackLink {
                self.loopbackLink = nil
                await self.loopback.close(link)
            }
            await session.disconnect()
            throw error
        }
    }

    func setInBackground(_ inBackground: Bool) async {
        guard inBackground != self.inBackground else { return }
        self.inBackground = inBackground
        guard let session else { return }
        await applyKeepaliveInterval(to: session)
    }

    private var keepaliveInterval: Duration {
        inBackground ? Self.backgroundKeepaliveInterval : Self.foregroundKeepaliveInterval
    }

    /// Returns only once the session holds the interval for the current scene, even if the scene
    /// changed while the session was being told.
    private func applyKeepaliveInterval(to session: any TunnelSessioning) async {
        guard let adjusting = session as? any KeepaliveCadenceAdjusting else { return }
        var applied: Duration?
        while applied != keepaliveInterval {
            let interval = keepaliveInterval
            applied = interval
            await adjusting.setKeepaliveInterval(interval)
        }
    }

    private func checkCurrent(_ epoch: UInt64) throws {
        try Task.checkCancellation()
        guard self.sessionEpoch == epoch else { throw CancellationError() }
    }

    private func raceStartupAgainstConnectWindow(
        session: any TunnelSessioning & LoopbackBridging,
        journalInstanceID: String,
        candidates: [TransportEndpoint],
        onStageChange: @Sendable @escaping (TransportStage) -> Void,
        connectWindow: ConnectWindowTerminalSignal,
        epoch: UInt64
    ) async throws -> Int {
        let startupTask = Task { @MainActor in
            try await self.startSessionAndProxy(
                session: session,
                journalInstanceID: journalInstanceID,
                candidates: candidates,
                onStageChange: onStageChange,
                epoch: epoch
            )
        }
        let terminalTask = Task {
            await connectWindow.waitForTerminal()
        }
        defer {
            startupTask.cancel()
            terminalTask.cancel()
        }

        return try await withThrowingTaskGroup(of: ConnectStartupRaceResult.self) { group in
            group.addTask {
                .port(try await startupTask.value)
            }
            group.addTask {
                guard let error = await terminalTask.value else {
                    return .windowClosed
                }
                return .terminal(error)
            }

            do {
                while let result = try await group.next() {
                    switch result {
                    case .port(let port):
                        await connectWindow.close()
                        terminalTask.cancel()
                        group.cancelAll()
                        return port
                    case .terminal(let error):
                        startupTask.cancel()
                        await connectWindow.close()
                        group.cancelAll()
                        throw error
                    case .windowClosed:
                        continue
                    }
                }
            } catch {
                await connectWindow.close()
                throw error
            }
            throw CancellationError()
        }
    }

    private func startSessionAndProxy(
        session: any TunnelSessioning & LoopbackBridging,
        journalInstanceID: String,
        candidates: [TransportEndpoint],
        onStageChange: @Sendable @escaping (TransportStage) -> Void,
        epoch: UInt64
    ) async throws -> Int {
        try self.checkCurrent(epoch)
        onStageChange(.racing)
        _ = try await session.connect(endpoints: candidates)
        try self.checkCurrent(epoch)
        await self.drainAttemptUpdates()
        try self.checkCurrent(epoch)
        let mode = await session.connectionMode
        try self.checkCurrent(epoch)
        self.connectionMode = mode
        onStageChange(.tlsHandshaking)
        onStageChange(.muxReady)

        // The in-app journal's origin is the loopback bridge's port: asking for
        // the port the last bridge had keeps the page's cache and storage.
        let preferredPort = self.origins.preferredPort(for: journalInstanceID)
        let port: Int
        let key = LoopbackCapability.fresh()
        do {
            let binding = try await session.startLoopbackBridge(
                preferredPort: preferredPort,
                capability: key,
                onPeerStreamReset: { [diagnosticLog] reason in
                    let kind = JournalLinkEventKind(peerReset: reason)
                    let timestamp = Date()
                    Task { @MainActor in
                        diagnosticLog?.noteJournalLinkEvent(kind, at: timestamp)
                    }
                }
            )
            try self.checkCurrent(epoch)
            port = Int(binding.port)
            let bridge = JournalBoundPort(port: port, journal: journalInstanceID, key: key) { session.endLink() }
            self.boundPort = bridge
            self.portBound(bridge)
            self.loopbackLink = self.loopback.bound(port: port, key: key)
            self.origins.recordPort(binding.port, for: journalInstanceID)
            if preferredPort != nil, let fallback = binding.fallback {
                self.noteOriginChanged(fallback)
            }
        } catch {
            await session.stopLoopbackBridge()
            throw error
        }
        let nextGeneration = self.generationSnapshot.currentGeneration + 1
        self.generationSnapshot = TransportGenerationSnapshot(
            currentGeneration: nextGeneration,
            activeGeneration: nextGeneration,
            lastClosedGeneration: self.generationSnapshot.lastClosedGeneration
        )
        onStageChange(.loopbackReady(port: port))
        return port
    }

    private func noteOriginChanged(_ fallback: LoopbackBinding.Fallback) {
        let reason = switch fallback {
        case .preferredPortInUse: "port-in-use"
        case .preferredPortFailed: "bind-failed"
        }
        cfTunnelTransportLog.notice("journal page origin changed: \(reason, privacy: .public)")
        self.diagnosticLog?.append(
            category: .journal,
            severity: .info,
            message: AppStrings.ios_services_journalpagestartedfresh(),
            detail: "reason=\(reason)"
        )
    }

    private nonisolated static func endRequests(on link: LoopbackGuard.Link?, of loopback: LoopbackGuard) async {
        if let link { await loopback.close(link) }
    }

    public func disconnect() async {
        self.sessionEpoch &+= 1
        let closingGeneration = self.generationSnapshot.activeGeneration
        let closingSession = self.session
        let closingUpdates = self.attemptUpdatesTask
        self.stateTask?.cancel()
        self.stateTask = nil
        self.connectionModeTask?.cancel()
        self.connectionModeTask = nil
        self.attemptUpdatesTask = nil
        self.session = nil
        let closingPort = self.boundPort
        self.boundPort = nil
        self.connectionMode = nil
        if let closingGeneration {
            self.generationSnapshot = TransportGenerationSnapshot(
                currentGeneration: self.generationSnapshot.currentGeneration,
                activeGeneration: nil,
                lastClosedGeneration: closingGeneration
            )
        }
        // The app's own requests end side by side with the pages.
        let closingLink = self.loopbackLink
        self.loopbackLink = nil
        async let requestsEnded: Void = Self.endRequests(on: closingLink, of: self.loopback)
        if let closingSession {
            // The port is ours until this bridge stops, so nothing may be waiting for it then.
            let isGivenUp = if let closingPort { await self.giveUpPort(closingPort) } else { true }
            await requestsEnded
            if isGivenUp {
                await closingSession.stopLoopbackBridge()
                await closingSession.disconnect()
            } else if let closingPort {
                self.keep(closingSession, until: closingPort)
            }
        } else {
            await requestsEnded
        }
        await self.drainAttemptUpdates(task: closingUpdates)
    }

    /// Something may still be sent to this port, so nobody else may have it. Its link has been
    /// ended, so its bridge only refuses. The next connection takes another port meanwhile.
    private func keep(_ session: any TunnelSessioning & LoopbackBridging, until port: JournalBoundPort) {
        cfTunnelTransportLog.notice("a loopback port is kept until nothing is waiting for it")
        Task { [giveUpPort] in
            var pause: Duration = .seconds(1)
            repeat {
                try? await Task.sleep(for: pause)
                pause = min(pause * 2, .seconds(30))
            } while !(await giveUpPort(port))
            await session.stopLoopbackBridge()
            await session.disconnect()
        }
    }

    private func observe(
        session: any TunnelSessioning,
        onDisconnect: @Sendable @escaping (Error?) -> Void,
        onStageChange: @Sendable @escaping (TransportStage) -> Void,
        connectWindow: ConnectWindowTerminalSignal? = nil
    ) {
        stateTask?.cancel()
        let epoch = self.sessionEpoch
        stateTask = Task { @MainActor in
            for await state in session.stateUpdates {
                guard !Task.isCancelled, self.sessionEpoch == epoch else { return }
                if let connectWindow, await connectWindow.observe(state) {
                    continue
                }
                guard !Task.isCancelled, self.sessionEpoch == epoch else { return }
                switch state {
                case .disconnected:
                    if self.generationSnapshot.activeGeneration != nil {
                        self.diagnosticLog?.noteJournalLinkEvent(.transportClosed)
                    }
                    onDisconnect(nil)
                case .failed(let error):
                    if self.generationSnapshot.activeGeneration != nil {
                        self.diagnosticLog?.noteJournalLinkEvent(.transportClosed)
                    }
                    onDisconnect(error)
                case .awaitingBroker:
                    onStageChange(.awaitingBroker)
                case .connecting, .tlsHandshaking, .connected:
                    break
                }
            }
        }
    }

    public func inboundActivitySnapshot() async -> UInt64 {
        guard let session else {
            return 0
        }
        return await session.inboundActivitySnapshot()
    }

    public var retriesLoopbackPortCheck: Bool { true }

    public func servesLoopbackPort(_ port: Int) async -> Bool {
        await self.loopback.confirmPortHeld(port)
    }

    func observeConnectionModeUpdates(_ updates: AsyncStream<ConnectionMode?>) {
        connectionModeTask?.cancel()
        let epoch = self.sessionEpoch
        connectionModeTask = Task { @MainActor [weak self] in
            for await mode in updates {
                guard let self, !Task.isCancelled, self.sessionEpoch == epoch else { return }
                self.connectionMode = mode
            }
        }
    }

    private func observeAttemptUpdates(
        _ session: any TunnelSessioning,
        onStageChange: @Sendable @escaping (TransportStage) -> Void
    ) {
        guard let observing = session as? any TunnelAttemptObserving else {
            onStageChange(.attemptUpdatesUnavailable)
            return
        }
        attemptUpdatesTask?.cancel()
        let epoch = self.sessionEpoch
        attemptUpdatesTask = Task { @MainActor in
            for await event in observing.attemptUpdates {
                guard !Task.isCancelled, self.sessionEpoch == epoch else { return }
                onStageChange(.attemptEvent(event))
            }
            guard self.sessionEpoch == epoch else { return }
            if Task.isCancelled {
                onStageChange(.attemptUpdatesUnavailable)
            } else {
                onStageChange(.attemptUpdatesFinished)
            }
        }
    }

    /// Forwards a session's sightings until its stream finishes at `disconnect()`.
    private func observeUnknownJournalSightings(
        _ session: any TunnelSessioning,
        onStageChange: @Sendable @escaping (TransportStage) -> Void
    ) {
        guard let observing = session as? any UnknownJournalObserving else { return }
        // why: no epoch check and no cancel. A failed race disconnects at once, and a sighting
        // from that race is what explains the failure, so what the stream buffered still arrives.
        Task { @MainActor in
            for await sighting in observing.unknownJournalSightings {
                onStageChange(.unknownJournal(sighting))
            }
        }
    }

    private func drainAttemptUpdates() async {
        await self.drainAttemptUpdates(task: self.attemptUpdatesTask)
    }

    private func drainAttemptUpdates(task: Task<Void, Never>?) async {
        guard let task else { return }
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await task.value
                return true
            }
            group.addTask { [attemptUpdatesDrainDeadline] in
                do {
                    try await Task.sleep(for: attemptUpdatesDrainDeadline)
                    return false
                } catch {
                    return true
                }
            }
            let result = await group.next() ?? true
            if !result {
                task.cancel()
            }
            group.cancelAll()
            await group.waitForAll()
        }
    }

    nonisolated static func makeProductionSession(
        pairing: StoredPairing
    ) -> TunnelSession {
        let session = TunnelSession(
            pairing: pairing,
            clientInfo: SPLRuntime.clientInfo,
            policy: SessionPolicy(
                keepalive: KeepalivePolicy(
                    interval: foregroundKeepaliveInterval,
                    missedLimit: 3,
                    // why: false is KeepalivePolicy's default; macOS is the deviator. iOS runs no mux work while
                    // suspended, so relay keepalive would not have caught the reported case. Foreground validation
                    // is the fix, and its 3s probe timeout bounds a dead-mux hang on resume.
                    runsOnRelayPath: false
                )
            ),
            refusalStore: SPLRuntime.refusalStore
        )
        // Keep the runtime existential narrow while making an SDK conformance change a compile error.
        let _: any TunnelAttemptObserving = session
        let _: any UnknownJournalObserving = session
        let _: any LoopbackBridging = session
        let _: any ControlRequestSending = session
        return session
    }

    static func makeTransport(
        appConfig: AppConfig? = nil,
        store: PairingCredentialStore,
        diagnosticLog: DiagnosticLog? = nil,
        loopback: LoopbackGuard = .shared
    ) -> CFTunnelTransport {
        CFTunnelTransport(
            appConfig: appConfig,
            diagnosticLog: diagnosticLog,
            loadPairing: { try store.load() },
            makeSession: { pairing in
                if let keyed = pairing.keyed {
                    return KeyedTunnelSession(
                        pairing: pairing,
                        policy: SessionPolicy(
                            keepalive: KeepalivePolicy(
                                interval: foregroundKeepaliveInterval,
                                missedLimit: 3,
                                runsOnRelayPath: false
                            )
                        ),
                        makeCustody: {
                            guard let slot = store.keyedSlot else {
                                throw SessionError.notConnected
                            }
                            let snapshot = try slot.current()
                            guard snapshot.binding?.handle == keyed.handle else {
                                throw SessionError.notConnected
                            }
                            return try KeyedAdmission(
                                slot: slot,
                                expected: snapshot,
                                oneShot: true,
                                cacheInitialProof: true,
                                onConfirmed: { confirmed in
                                    store.refreshKeyedProjection(from: confirmed)
                                }
                            )
                        }
                    )
                }
                return makeProductionSession(pairing: pairing)
            },
            loopback: loopback
        )
    }
}
