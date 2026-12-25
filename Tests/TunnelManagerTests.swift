// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
// Reaches SolstoneSPL package internals; relies on Xcode compiling SPM products with testability in Debug.
@testable import SolstoneSPL
import XCTest
import os

private final class MockPathSource: PathMonitoringSource, @unchecked Sendable {
    var handler: (@Sendable (NetworkPathStatus) -> Void)?
    var startCount = 0
    var stopCount = 0

    func start(onPathChange: @Sendable @escaping (NetworkPathStatus) -> Void) {
        startCount += 1
        handler = onPathChange
    }

    func stop() {
        stopCount += 1
        handler = nil
    }

    func trigger(_ status: NetworkPathStatus = .satisfiedWiFi) {
        handler?(status)
    }
}

private enum MigrationPreflightTestError: Error {
    case refused
}

@MainActor
private final class FailingMigrationControl: MigrationControlExchanging {
    private(set) var calls = 0
    var firstError: SessionError?
    private(set) var bodies: [Data] = []
    private(set) var candidates: [[TransportEndpoint]] = []
    private(set) var pairings: [StoredPairing] = []

    func postRekey(
        pairing: StoredPairing,
        candidates: [TransportEndpoint],
        body: Data,
        shouldContinue: @MainActor @Sendable () -> Bool,
        afterResponse: @MainActor @Sendable (Data) async throws -> Void
    ) async throws {
        self.calls += 1
        self.bodies.append(body)
        self.candidates.append(candidates)
        self.pairings.append(pairing)
        if self.calls == 1, let firstError { throw firstError }
        throw MigrationPreflightTestError.refused
    }
}

nonisolated final class TunnelManagerTests: XCTestCase {
    @MainActor
    func testPrivateMigrationUsesLearnedLANAndRefreshesRelayWithoutOrdinaryAdmission() async throws {
        let stale = LocalEndpoint(host: "192.0.2.11", port: 7657, scope: "lan")
        let learned = LocalEndpoint(host: "192.0.2.22", port: 7657, scope: "lan")
        let pairing = Self.fixturePairing(localEndpoints: [stale])
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: pairing)
        let confirmation = JournalSendConfirmationStore.memory()
        let migration = DeviceMigrationStore.memory()
        _ = try migration.adopt(pairing: pairing, includeFreshPairOffer: false)
        let store = PairingCredentialStore(confirmationStore: confirmation, migrationStore: migration,
            loadPairing: { holder.withLock { $0 } }, savePairing: { updated in holder.withLock { $0 = updated } })
        var moved = DeviceMigrationMarker.fresh()
        moved.adoption = .adopted(try DevicePairingIdentity.make(for: pairing))
        try migration.saveMarker(moved)
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [learned]))
        let control = FailingMigrationControl()
        control.firstError = .authRefreshRequired
        let coordinator = DeviceMigrationCoordinator(credentials: store, confirmation: confirmation, control: control)
        let transport = MockCFTunnelTransport()
        let freshToken = Self.makeDeviceToken(jti: "migration-refresh")
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(responseData: Self.tokenRefreshSuccessData(deviceToken: freshToken)),
            clientInfo: SPLRuntime.clientInfo)
        let manager = makeManager(transport: transport, endpointCache: cache, store: store,
            deviceTokenRefresher: refresher, migrationCoordinator: coordinator)
        await manager.connect()
        XCTAssertEqual(control.calls, 2)
        XCTAssertEqual(control.bodies.first, control.bodies.last)
        for candidates in control.candidates {
            XCTAssertTrue(candidates.contains { if case .lan(let host, _, _, _) = $0 { return host == learned.host }; return false })
        }
        XCTAssertEqual(Self.relayTokens(from: control.candidates.last ?? []), [freshToken])
        XCTAssertEqual(control.pairings.last?.relayEnrollment, store.snapshot().pairing?.relayEnrollment)
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs(), ["https://relay.example.com/token/refresh"])
        XCTAssertEqual(store.snapshot().pairing?.fingerprint, pairing.fingerprint)
        XCTAssertEqual(store.snapshot().pairingGeneration, 0)
        let pending = try XCTUnwrap(migration.loadPendingRekey(ownerID: XCTUnwrap(store.snapshot().deviceOwnerID)))
        XCTAssertEqual(pending.requestBytes, control.bodies.first)
        XCTAssertEqual(transport.connectCallCount, 0)
        XCTAssertNil(manager.activeConnection)
        await manager.disconnect(reason: .backgroundDrain)
        await cache.wipe()
    }

    // Falsified by reading the relay's refusal of a token as the journal's refusal of this device: the
    // pairing would go, and with it the move that a connection at home can still finish.
    @MainActor
    func testRelayRefusalDuringMigrationKeepsThePairingAndTheSameRequest() async throws {
        let (manager, control, store, stored) = try self.makeMovedDevice(firstError: .authRefreshRequired)

        await manager.connect()

        XCTAssertEqual(control.calls, 1)
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 1)
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertEqual(manager.migrationRecoveryState, .offline)
        XCTAssertNotNil(manager.reconnectCountdown)
        XCTAssertNotNil(stored.withLock { $0 })
        XCTAssertEqual(store.snapshot().pairing, stored.withLock { $0 })

        await manager.connect()

        XCTAssertEqual(control.calls, 2)
        XCTAssertEqual(control.bodies.first, control.bodies.last)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by asking the relay for new access when the journal refused this device: offline, or
    // with a relay that won't renew, the owner would read a retry instead of "pair again".
    @MainActor
    func testJournalRefusalDuringMigrationAsksForPairingWithoutTheRelay() async throws {
        let (manager, control, store, stored) = try self.makeMovedDevice(firstError: .revoked)

        await manager.connect()

        XCTAssertEqual(control.calls, 1)
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs(), [])
        XCTAssertEqual(manager.state, .error(.revoked))
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertNotNil(stored.withLock { $0 })
        XCTAssertEqual(store.snapshot().pairing, stored.withLock { $0 })
        await manager.disconnect(reason: .backgroundDrain)
    }

    /// A phone whose move to this device has not finished, with a relay that won't renew its access.
    @MainActor
    private func makeMovedDevice(firstError: SessionError) throws
        -> (TunnelManager, FailingMigrationControl, PairingCredentialStore, OSAllocatedUnfairLock<StoredPairing?>) {
        let pairing = Self.fixturePairing()
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: pairing)
        let confirmation = JournalSendConfirmationStore.memory()
        let migration = DeviceMigrationStore.memory()
        _ = try migration.adopt(pairing: pairing, includeFreshPairOffer: false)
        let store = PairingCredentialStore(confirmationStore: confirmation, migrationStore: migration,
            loadPairing: { holder.withLock { $0 } }, savePairing: { updated in holder.withLock { $0 = updated } },
            deletePairing: { holder.withLock { $0 = nil } })
        var moved = DeviceMigrationMarker.fresh()
        moved.adoption = .adopted(try DevicePairingIdentity.make(for: pairing))
        try migration.saveMarker(moved)
        let control = FailingMigrationControl()
        control.firstError = firstError
        let refresher = DeviceTokenRefresher(session: Self.tokenRefreshSession(
            responseData: Data(#"{"error":"instance revoked"}"#.utf8), statusCode: 403
        ), clientInfo: SPLRuntime.clientInfo)
        let manager = makeManager(transport: MockCFTunnelTransport(), store: store, deviceTokenRefresher: refresher,
            migrationCoordinator: DeviceMigrationCoordinator(
                credentials: store, confirmation: confirmation, control: control))
        return (manager, control, store, holder)
    }

    /// A process that finds a stopped or held launch check, foreground or not, never dials.
    @MainActor
    func testAStoppedOrHeldLaunchCheckKeepsTheTunnelFromDialling() async throws {
        let suite = "TunnelManagerTests.age.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let ageStore = AgeSignalStore(suiteName: suite)
        let pairing = Self.fixturePairing()
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: pairing)
        let store = PairingCredentialStore(loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } })
        for outcome in [AgeSignalOutcome.stopped, .held] {
            ageStore.saveOutcome(outcome)
            let transport = MockCFTunnelTransport()
            let manager = TunnelManager(transport: transport, endpointCache: EndpointCache(fileURL: Self.tempFileURL()),
                store: store, automaticallyReconnectOnCredentialReplacement: false,
                ageGate: AgeSignalGate(isEnabled: true, store: ageStore))
            await manager.connect()
            await manager.retryNow()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(transport.connectCallCount, 0)
            XCTAssertEqual(manager.state, .disconnected)
        }
        // The control: the same manager with the check settled dials.
        ageStore.saveOutcome(.run)
        let transport = MockCFTunnelTransport()
        let manager = TunnelManager(transport: transport, endpointCache: EndpointCache(fileURL: Self.tempFileURL()),
            store: store, automaticallyReconnectOnCredentialReplacement: false,
            ageGate: AgeSignalGate(isEnabled: true, store: ageStore))
        await manager.connect()
        for _ in 0..<200 where transport.connectCallCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(transport.connectCallCount, 1)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testFixtureReplacementClosesAdmissionWithoutStartingAutomaticReconnect() async throws {
        let pairing = Self.fixturePairing()
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: pairing)
        let store = PairingCredentialStore(loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } })
        let transport = MockCFTunnelTransport()
        let manager = TunnelManager(transport: transport, endpointCache: EndpointCache(fileURL: Self.tempFileURL()),
            store: store, automaticallyReconnectOnCredentialReplacement: false)
        manager.state = .connected(localPort: 7111, via: .lan)
        XCTAssertNotNil(manager.activeConnection)
        try store.applyPairing(Self.fixturePairing(instanceID: "new-journal"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(manager.state, .connected(localPort: 7111, via: .lan))
        XCTAssertNil(manager.activeConnection)
        XCTAssertEqual(transport.connectCallCount, 0)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor private func makeManager(
        transport: any Transporting,
        endpointCache: EndpointCache? = nil,
        pathMonitor: PathMonitor = PathMonitor(),
        pairing: StoredPairing? = fixturePairing(),
        loadPairing: (@Sendable () throws -> StoredPairing?)? = nil,
        savePairing: @escaping @Sendable (StoredPairing) throws -> Void = { _ in },
        didDeletePairing: OSAllocatedUnfairLock<Bool>? = nil,
        store: PairingCredentialStore? = nil,
        deviceTokenRefresher: DeviceTokenRefresher = DeviceTokenRefresher(clientInfo: SPLRuntime.clientInfo),
        connectDeadline: Duration = .seconds(15),
        clock: any TunnelClock = LiveTunnelClock(),
        probeSession: URLSession = AuthenticatedHomeClient.sharedEphemeralLoopbackSession,
        probeURLBuilder: @escaping @Sendable (Int) -> URL? = { localPort in
            URL(string: "http://127.0.0.1:\(localPort)/app/network/api/status")
        },
        probeInterval: Duration = .seconds(15),
        backgroundProbeInterval: Duration = .seconds(18),
        probeFailureThreshold: Int = 2,
        degradedInterval: Duration? = nil,
        activeInboundFailureLimit: Int? = nil,
        forcedReconnectDegradedIntervalCap: Duration? = nil,
        jitterRandom: @escaping @Sendable (ClosedRange<Double>) -> Double = { Double.random(in: $0) },
        activeLocalTransferCountProvider: @escaping @Sendable @MainActor () -> Int = { 0 },
        diagnosticLog: DiagnosticLog? = nil,
        migrationCoordinator: DeviceMigrationCoordinator? = nil,
        deriveClaimedMark: @escaping @Sendable (String) async -> JournalMark? = { _ in .uiTestSample }
    ) -> TunnelManager {
        let probeWatchdogPolicy = ProbeWatchdogPolicy(
            healthyInterval: probeInterval,
            degradedInterval: degradedInterval ?? .seconds(5),
            silentFailureLimit: probeFailureThreshold,
            activeInboundFailureLimit: activeInboundFailureLimit ?? 6,
            forcedReconnectDegradedIntervalCap: forcedReconnectDegradedIntervalCap ?? .seconds(120)
        )
        return TunnelManager(
            transport: transport,
            endpointCache: endpointCache ?? EndpointCache(fileURL: Self.tempFileURL()),
            pathMonitor: pathMonitor,
            loadPairing: loadPairing ?? { pairing },
            savePairing: savePairing,
            deletePairing: { didDeletePairing?.withLock { $0 = true } },
            store: store,
            deviceTokenRefresher: deviceTokenRefresher,
            connectDeadline: connectDeadline,
            clock: clock,
            probeSession: probeSession,
            probeURLBuilder: probeURLBuilder,
            probeWatchdogPolicy: probeWatchdogPolicy,
            backgroundProbeInterval: backgroundProbeInterval,
            random: jitterRandom,
            activeLocalTransferCountProvider: activeLocalTransferCountProvider,
            diagnosticLog: diagnosticLog,
            migrationCoordinator: migrationCoordinator,
            deriveClaimedMark: deriveClaimedMark
        )
    }

    // MARK: - Unknown journal notices

    private static let sightingA = "192.168.1.20:7657"
    private static let sightingB = "192.168.1.21:7657"
    private static let claimedJID = "0190f3a2-7c4e-7d21-9b3f-5e8a1c2d4f60"
    private static let otherClaimedJID = "0190f3a2-7c4e-7d21-9b3f-5e8a1c2d4f61"

    private static func twoAddressPairing() -> StoredPairing {
        Self.fixturePairing(localEndpoints: [
            LocalEndpoint(host: "192.168.1.20", port: 7657, scope: "lan"),
            LocalEndpoint(host: "192.168.1.21", port: 7657, scope: "lan"),
        ])
    }

    private static func sighting(_ host: String, jid: String? = claimedJID) -> TransportStage {
        .unknownJournal(UnknownJournalSighting(dialled: .lanDirect(host: host, port: 7657), claimedJournalID: jid))
    }

    private static func relaySighting(jid: String? = nil) -> TransportStage {
        .unknownJournal(UnknownJournalSighting(dialled: .relay(endpoint: URL(string: "wss://relay.example.com")!), claimedJournalID: jid))
    }

    // Falsified by collapsing places into one row, or by a sighting moving the connection's state.
    @MainActor
    func testSightingsAreOneRowPerPlaceWithAddressesFirstAndLeaveTheConnectionAlone() async {
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, pairing: Self.twoAddressPairing())
        await manager.connect()
        let connected = manager.state
        XCTAssertTrue(connected.isConnected)

        transport.emitStage(Self.relaySighting(), attempt: 1)
        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        transport.emitStage(Self.sighting("192.168.1.21", jid: nil), attempt: 1)
        await Self.settle()

        XCTAssertEqual(manager.unknownJournals.map(\.place), [
            .address(Self.sightingA),
            .address(Self.sightingB),
            .relay,
        ])
        XCTAssertEqual(manager.unknownJournals.map(\.claim), [.mark(.uiTestSample), .noIdentity, .noIdentity])
        XCTAssertEqual(manager.state, connected)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by deriving per sighting (argon2id on every re-dial), by keying the cache on the
    // jid alone (the second address shares the first's slot), or by not recomputing on a new jid.
    @MainActor
    func testClaimedMarkIsDerivedOncePerPlaceAndRecomputedOnlyWhenTheJidChanges() async {
        let derived = OSAllocatedUnfairLock(initialState: [String]())
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            pairing: Self.twoAddressPairing(),
            deriveClaimedMark: { jid in
                derived.withLock { $0.append(jid) }
                return .uiTestSample
            }
        )
        await manager.connect()

        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()
        XCTAssertEqual(derived.withLock { $0 }, [Self.claimedJID])

        transport.emitStage(Self.sighting("192.168.1.21"), attempt: 1)
        await Self.settle()
        XCTAssertEqual(derived.withLock { $0 }, [Self.claimedJID, Self.claimedJID])

        transport.emitStage(Self.sighting("192.168.1.20", jid: Self.otherClaimedJID), attempt: 1)
        await Self.settle()
        XCTAssertEqual(derived.withLock { $0 }, [Self.claimedJID, Self.claimedJID, Self.otherClaimedJID])
        XCTAssertEqual(manager.unknownJournals.first?.claimedJournalID, Self.otherClaimedJID)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by showing a claimed jid as if it presented no identity while its mark is computed,
    // or by a slow derivation for an old jid overwriting the newer jid's slot.
    @MainActor
    func testAnOlderDerivationNeverLandsOnANewerClaim() async {
        let gate = AsyncStream<Void>.makeStream()
        let otherMark = JournalMark(
            icon1: JournalMark.uiTestSample.icon2,
            icon2: JournalMark.uiTestSample.icon1,
            words: ["other", "mark"]
        )
        let transport = MockCFTunnelTransport()
        let firstJID = Self.claimedJID
        let manager = makeManager(
            transport: transport,
            pairing: Self.twoAddressPairing(),
            deriveClaimedMark: { jid in
                guard jid == firstJID else { return otherMark }
                for await _ in gate.stream { break }
                return .uiTestSample
            }
        )
        await manager.connect()

        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.first?.claim, .deriving)

        transport.emitStage(Self.sighting("192.168.1.20", jid: Self.otherClaimedJID), attempt: 1)
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.first?.claim, .mark(otherMark))

        gate.continuation.yield()
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.first?.claim, .mark(otherMark))
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by saying no identity was presented when one was and it only couldn't be drawn, or
    // by never trying again.
    @MainActor
    func testAClaimThatCannotBeDrawnIsUnavailableAndRetriedOnTheNextSighting() async {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            pairing: Self.twoAddressPairing(),
            deriveClaimedMark: { _ in
                attempts.withLock { $0 += 1 }
                return attempts.withLock { $0 } == 1 ? nil : .uiTestSample
            }
        )
        await manager.connect()

        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.map(\.place), [.address(Self.sightingA)])
        XCTAssertEqual(manager.unknownJournals.first?.claim, .unavailable)

        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        XCTAssertEqual(manager.unknownJournals.first?.claim, .mark(.uiTestSample))

        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by running Argon2 for each place while one is already running for that jid.
    @MainActor
    func testAJidSeenAtTwoPlacesSharesOneDerivationInFlight() async {
        let gate = AsyncStream<Void>.makeStream()
        let derived = OSAllocatedUnfairLock(initialState: 0)
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            pairing: Self.twoAddressPairing(),
            deriveClaimedMark: { _ in
                derived.withLock { $0 += 1 }
                for await _ in gate.stream { break }
                return .uiTestSample
            }
        )
        await manager.connect()

        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        transport.emitStage(Self.sighting("192.168.1.21"), attempt: 1)
        await Self.settle()
        XCTAssertEqual(derived.withLock { $0 }, 1)
        XCTAssertEqual(manager.unknownJournals.map(\.claim), [.deriving, .deriving])

        gate.continuation.yield()
        await Self.settle()
        XCTAssertEqual(derived.withLock { $0 }, 1)
        XCTAssertEqual(manager.unknownJournals.map(\.claim), [.mark(.uiTestSample), .mark(.uiTestSample)])
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by keeping a row for an address nothing dials any more: it could never clear.
    @MainActor
    func testAnAddressNoLongerACandidateLosesItsRowAndTheRelaysStays() async {
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: Self.twoAddressPairing())
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, loadPairing: { holder.withLock { $0 } })
        await manager.connect()
        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        transport.emitStage(Self.sighting("10.9.9.9"), attempt: 1)
        transport.emitStage(Self.relaySighting(), attempt: 1)
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.count, 3)

        await manager.reconnectAfterPairingChange()

        XCTAssertEqual(manager.unknownJournals.map(\.place), [.address(Self.sightingA), .relay])
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by adopting a new comparison while the pairing has no owner: the rows would go, and
    // a sighting would be recorded against a pairing that is on its way out.
    @MainActor
    func testADialWithNoActiveOwnerLeavesTheNoticesAlone() async throws {
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: Self.twoAddressPairing())
        let store = PairingCredentialStore(
            loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } },
            deletePairing: {}
        )
        let transport = MockCFTunnelTransport()
        let manager = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: Self.tempFileURL()),
            store: store,
            deriveClaimedMark: { _ in .uiTestSample }
        )
        _ = try store.beginPairingInvalidation()
        XCTAssertFalse(store.hasActiveOwner)
        await manager.connect()
        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()

        XCTAssertTrue(manager.unknownJournals.isEmpty)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by clearing everything on any connection, by requiring the address to win the race
    // (a loser that verified the CA still reached the paired journal), or by clearing on a failure.
    @MainActor
    func testANoticeClearsOnlyWhenThePairedJournalIsReachedAtThatPlace() async {
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, pairing: Self.twoAddressPairing())
        await manager.connect()

        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        transport.emitStage(Self.sighting("192.168.1.21"), attempt: 1)
        transport.emitStage(Self.relaySighting(), attempt: 1)
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.count, 3)

        // Sorted map: 0 A pinned, 1 B pinned, 2 A unpinned, 3 B unpinned, 4 relay.
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .unknownJournal, milliseconds: 5)
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.count, 3)

        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(route: .directPinned, ordinal: 0, phase: .transportReady(elapsedMilliseconds: 6))),
            attempt: 1
        )
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.map(\.place), [.address(Self.sightingB), .relay])

        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(route: .relay, ordinal: 4, phase: .selected(elapsedMilliseconds: 7))),
            attempt: 1
        )
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.map(\.place), [.address(Self.sightingB)])

        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(route: .directUnpinned, ordinal: 3, phase: .selected(elapsedMilliseconds: 8))),
            attempt: 1
        )
        await Self.settle()
        XCTAssertTrue(manager.unknownJournals.isEmpty)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by holding a sighting to the attempt that saw it, or by clearing notices when the
    // connection goes down: a notice has no such state.
    @MainActor
    func testASightingOutlivesItsAttemptAndADisconnect() async {
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, pairing: Self.twoAddressPairing())
        await manager.connect()

        manager.cancelConnect(reason: .backgroundDrain)
        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.map(\.place), [.address(Self.sightingA)])

        await manager.disconnect(reason: .backgroundDrain)
        XCTAssertEqual(manager.unknownJournals.map(\.place), [.address(Self.sightingA)])
    }

    // Falsified by comparing a sighting against a journal the device is no longer paired with, or
    // by a late sighting from the old pairing landing on the new one. A new key for the same
    // journal changes neither.
    @MainActor
    func testNoticesEndWithThePairingTheyWereSeenAgainstAndSurviveANewKey() async throws {
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: Self.twoAddressPairing())
        let store = PairingCredentialStore(
            loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } }
        )
        let transport = MockCFTunnelTransport()
        let manager = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: Self.tempFileURL()),
            store: store,
            automaticallyReconnectOnCredentialReplacement: false,
            deriveClaimedMark: { _ in .uiTestSample }
        )
        await manager.connect()
        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()

        let current = Self.twoAddressPairing()
        try store.applyPairing(StoredPairing(
            instanceID: current.instanceID,
            homeLabel: current.homeLabel,
            relayEndpoint: current.relayEndpoint,
            fingerprint: "sha256:\(String(repeating: "b", count: 64))",
            clientCertPEM: "new cert",
            clientKeyPEM: "new key",
            caChainPEM: current.caChainPEM,
            relayEnrollment: current.relayEnrollment,
            localEndpoints: current.localEndpoints,
            pairedAt: current.pairedAt
        ))
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.map(\.place), [.address(Self.sightingA)])

        try store.applyPairing(Self.fixturePairing(instanceID: "another-journal"))
        await Self.settle()
        XCTAssertTrue(manager.unknownJournals.isEmpty)

        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()
        XCTAssertTrue(manager.unknownJournals.isEmpty)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by leaving a notice standing once there is no journal to compare it with.
    @MainActor
    func testForgettingThePairingEndsItsNotices() async throws {
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: Self.twoAddressPairing())
        let store = PairingCredentialStore(
            loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } },
            deletePairing: { holder.withLock { $0 = nil } }
        )
        let transport = MockCFTunnelTransport()
        let manager = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: Self.tempFileURL()),
            store: store,
            deriveClaimedMark: { _ in .uiTestSample }
        )
        await manager.connect()
        transport.emitStage(Self.sighting("192.168.1.20"), attempt: 1)
        await Self.settle()
        XCTAssertEqual(manager.unknownJournals.count, 1)

        let lease = try store.beginPairingInvalidation()
        XCTAssertTrue(try store.clearPairing(invalidation: lease))
        await Self.settle()

        XCTAssertTrue(manager.unknownJournals.isEmpty)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testMigrationPreflightFailureNeverPublishesOrdinaryTransport() async throws {
        let pairing = StoredPairing(
            instanceID: "migration-preflight-test",
            homeLabel: "test",
            relayEndpoint: "https://relay.example.invalid",
            fingerprint: "sha256:" + String(repeating: "a", count: 64),
            clientCertPEM: CertlessTrustFixtures.leafPEM,
            clientKeyPEM: "old key",
            caChainPEM: CertlessTrustFixtures.caPEM,
            relayEnrollment: .unavailable,
            localEndpoints: [LocalEndpoint(host: "192.0.2.10", port: 7657, scope: "lan")],
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let confirmation = JournalSendConfirmationStore.memory()
        let migrationStore = DeviceMigrationStore.memory()
        _ = try migrationStore.adopt(pairing: pairing, includeFreshPairOffer: false)
        try migrationStore.saveMarker(.fresh())
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            migrationStore: migrationStore,
            loadPairing: { pairing },
            savePairing: { _ in }
        )
        let control = FailingMigrationControl()
        let coordinator = DeviceMigrationCoordinator(
            credentials: credentials,
            confirmation: confirmation,
            control: control
        )
        let transport = MockCFTunnelTransport()
        let manager = self.makeManager(
            transport: transport,
            pairing: pairing,
            store: credentials,
            migrationCoordinator: coordinator
        )

        await manager.connect()

        XCTAssertEqual(control.calls, 1)
        XCTAssertEqual(transport.connectCallCount, 0)
        if case .connected = manager.state {
            XCTFail("ordinary transport connected before migration admission")
        }
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testAwaitingBrokerReracesAtThirtySecondsButNotBefore() async {
        let clock = FakeTunnelClock()
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport, clock: clock)
        manager.receiveScenePhase(.active)

        let task = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)
        await Self.settle()
        await clock.advance(by: .milliseconds(29_999))
        XCTAssertEqual(transport.connectCallCount, 1)
        await clock.advance(by: .milliseconds(1))
        let didRerace = await Self.waitUntil { transport.connectCallCount == 2 }
        XCTAssertTrue(didRerace)
        await manager.disconnect(reason: .backgroundDrain)
        await task.value
    }

    @MainActor
    func testAwaitingBrokerSnapshotReportsExactAgeAndNextCadenceDeadline() async {
        let clock = FakeTunnelClock()
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport, clock: clock)

        let task = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)
        await clock.advance(by: .seconds(12))

        XCTAssertTrue(manager.diagnosticSnapshotLines().contains {
            $0 == "broker wait: active 12s, reraces 0, next in 18s"
        })
        await manager.disconnect(reason: .backgroundDrain)
        await task.value
    }

    @MainActor
    func testColdLaunchActiveSceneArmsWaitingCadenceWithoutTransition() async {
        let clock = FakeTunnelClock()
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport, clock: clock)

        manager.receiveScenePhase(.active)
        let task = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)
        await Self.settle()
        await clock.advance(by: .seconds(30))
        let didRerace = await Self.waitUntil { transport.connectCallCount == 2 }
        XCTAssertTrue(didRerace)
        await manager.disconnect(reason: .backgroundDrain)
        await task.value
    }

    @MainActor
    func testAwaitingBrokerLeavesRaceCandidatesStageActive() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let diagnostics = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnostics)

        let task = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)
        XCTAssertFalse(diagnostics.events.contains {
            $0.message.hasPrefix("stage: raceCandidates done")
        })
        await manager.disconnect(reason: .backgroundDrain)
        await task.value
    }

    @MainActor
    func testSceneIntakeCannotRedriveAnUnpairedManager() async {
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, pairing: nil)

        manager.receiveScenePhase(.active)
        await Self.settle()

        XCTAssertEqual(manager.state, .disconnected)
        XCTAssertEqual(transport.connectCallCount, 0)
    }

    @MainActor
    func testStaleAttemptDisconnectDoesNotAffectFreshConnectedAttempt() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport)
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        transport.emitAwaitingBrokerBeforeResult = false
        transport.suspendAfterAwaitingBroker = false
        transport.nextResult = .success(5656)
        await manager.redriveFromWaitingForHome(reason: .manual)
        await firstConnectTask.value
        XCTAssertEqual(manager.state, .connected(localPort: 5656, via: .remote))
        let disconnectsBeforeStaleCallback = transport.disconnectCallCount

        transport.simulateDisconnect(attempt: 1, error: SessionError.transportFailed("stale"))
        await Self.settle()

        XCTAssertEqual(manager.state, .connected(localPort: 5656, via: .remote))
        XCTAssertEqual(transport.connectCallCount, 2)
        XCTAssertEqual(transport.disconnectCallCount, disconnectsBeforeStaleCallback)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testWaitingRedriveDoesNotConstructReplacementAfterSceneBecomesInactive() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport)
        let connectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)
        transport.onDisconnectInvoked = {
            manager.receiveScenePhase(.inactive)
            transport.emitAwaitingBrokerBeforeResult = false
            transport.suspendAfterAwaitingBroker = false
            transport.nextResult = .success(5656)
        }

        await manager.redriveFromWaitingForHome(reason: .manual)

        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(manager.state, .waitingForHome)
        await manager.disconnect(reason: .backgroundDrain)
        await connectTask.value
    }

    @MainActor
    func testConcurrentWaitingRedrivesShareOneTeardownBeforeFreshRace() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport)
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        let redrives = [
            RedriveTrigger.cadence,
            .networkChanged,
            .foreground,
            .manual,
        ].map { reason in
            Task { @MainActor in
                await manager.redriveFromWaitingForHome(reason: reason)
            }
        }
        let didStartFreshRace = await Self.waitUntil {
            transport.connectCallCount == 2 && manager.state == .waitingForHome
        }
        XCTAssertTrue(didStartFreshRace)
        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertEqual(transport.operations, [
            .connect(1),
            .disconnect(1),
            .suspendedConnectFinished(1),
            .connect(2),
        ])

        await manager.disconnect(reason: .backgroundDrain)
        for redrive in redrives {
            await redrive.value
        }
        await firstConnectTask.value
    }

    @MainActor
    func testCandidateTerminalEventWithoutStartDoesNotCreateCandidateLine() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnosticLog)
        let connectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .relay,
                ordinal: 91,
                phase: .failed(.transport, elapsedMilliseconds: 7)
            )),
            attempt: 1
        )
        await Self.settle()

        XCTAssertFalse(diagnosticLog.events.contains { $0.message == "candidate 91: unavailable" })
        await manager.disconnect(reason: .backgroundDrain)
        await connectTask.value
    }

    @MainActor
    func testFinishedCandidateStreamWithNonterminalCandidateIsUnavailable() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let diagnostics = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnostics)
        let connectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(route: .relay, ordinal: 1, phase: .started)),
            attempt: 1
        )
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(route: .relay, ordinal: 1, phase: .waitingForBroker(elapsedMilliseconds: 7))),
            attempt: 1
        )
        transport.emitStage(.attemptUpdatesFinished, attempt: 1)
        await Self.settle()

        let snapshot = manager.diagnosticSnapshotLines()
        XCTAssertTrue(snapshot.contains("candidate telemetry: unavailable"))
        XCTAssertTrue(snapshot.contains { $0 == "candidate 1: relay unfinished (ended) 7ms → relay.example.com" })
        XCTAssertTrue(diagnostics.events.contains { $0.message == "candidate telemetry: unavailable" })
        await manager.disconnect(reason: .backgroundDrain)
        await connectTask.value
    }

    @MainActor
    func testFinishedCandidateStreamWithTerminalOutcomeIsComplete() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport)
        let connectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(route: .relay, ordinal: 1, phase: .started)),
            attempt: 1
        )
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(route: .relay, ordinal: 1, phase: .selected(elapsedMilliseconds: 9))),
            attempt: 1
        )
        transport.emitStage(.attemptUpdatesFinished, attempt: 1)
        await Self.settle()

        let snapshot = manager.diagnosticSnapshotLines()
        XCTAssertTrue(snapshot.contains("candidate telemetry: complete"))
        XCTAssertTrue(snapshot.contains { $0 == "candidate 1: relay selected 9ms → relay.example.com" })
        await manager.disconnect(reason: .backgroundDrain)
        await connectTask.value
    }

    @MainActor
    func testFinishedCandidateStreamWithOmittedCandidateIsUnavailable() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport)
        let connectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        for ordinal in 0...6 {
            transport.emitStage(
                .attemptEvent(TunnelAttemptEvent(route: .relay, ordinal: ordinal, phase: .started)),
                attempt: 1
            )
            transport.emitStage(
                .attemptEvent(TunnelAttemptEvent(
                    route: .relay,
                    ordinal: ordinal,
                    phase: .failed(.transport, elapsedMilliseconds: ordinal + 1)
                )),
                attempt: 1
            )
        }
        transport.emitStage(.attemptUpdatesFinished, attempt: 1)
        await Self.settle()

        let snapshot = manager.diagnosticSnapshotLines()
        XCTAssertTrue(snapshot.contains("candidate telemetry: unavailable"))
        XCTAssertTrue(snapshot.contains("candidate outcomes omitted: 1"))
        await manager.disconnect(reason: .backgroundDrain)
        await connectTask.value
    }

    // Falsified by naming an unknown journal "no answer" (it answered, as someone else) or by
    // naming a refusal from the paired journal as a journal it could not prove.
    @MainActor
    func testFailedRaceNamesAnUnknownJournalAsUnprovenAndARefusalAsNotConnected() async {
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        let manager = makeManager(
            transport: transport,
            pairing: Self.fixturePairing(localEndpoints: [
                LocalEndpoint(host: "192.168.1.20", port: 7657, scope: "lan"),
                LocalEndpoint(host: "192.168.1.21", port: 7657, scope: "lan"),
            ]),
            jitterRandom: { _ in 1.0 }
        )
        let connectTask = Task { @MainActor in await manager.connect() }
        let started = await Self.waitUntil { transport.connectCallCount == 1 }
        XCTAssertTrue(started)

        // Sorted map: 0 A pinned, 1 B pinned, 2 A unpinned, 3 B unpinned, 4 relay.
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .unknownJournal, milliseconds: 5)
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 1, failure: .refused, milliseconds: 6)
        Self.emitFailedCandidate(transport, route: .directUnpinned, ordinal: 2, failure: .unreachable, milliseconds: 7)
        Self.emitFailedCandidate(transport, route: .directUnpinned, ordinal: 3, failure: .certificateUnknown, milliseconds: 8)
        transport.emitStage(.attemptUpdatesFinished, attempt: 1)
        await Self.settle()
        transport.failSuspendedConnect(error: SessionError.unknownJournal)
        await connectTask.value

        XCTAssertEqual(manager.state, .error(.tlsHandshakeFailed))
        XCTAssertEqual(manager.lastFailedDial, TriedAddresses(
            entries: [
                TriedAddresses.Entry(address: "192.168.1.20:7657", outcome: .couldNotProveJournal),
                TriedAddresses.Entry(address: "192.168.1.21:7657", outcome: .couldNotConnect),
            ],
            omittedCount: 0
        ))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testFailedRaceNamesEachDirectAddressWithItsOutcome() async {
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        let diagnostics = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            pairing: Self.fixturePairing(localEndpoints: [
                LocalEndpoint(host: "192.168.1.20", port: 7657, scope: "lan"),
                LocalEndpoint(host: "192.168.1.21", port: 7657, scope: "lan"),
            ]),
            jitterRandom: { _ in 1.0 },
            diagnosticLog: diagnostics
        )
        let connectTask = Task { @MainActor in await manager.connect() }
        let started = await Self.waitUntil { transport.connectCallCount == 1 }
        XCTAssertTrue(started)

        // Sorted map: 0 A pinned, 1 B pinned, 2 A unpinned, 3 B unpinned, 4 relay.
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .tls, milliseconds: 5)
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 1, failure: .unreachable, milliseconds: 6)
        Self.emitFailedCandidate(transport, route: .directUnpinned, ordinal: 2, failure: .unreachable, milliseconds: 7)
        Self.emitFailedCandidate(transport, route: .directUnpinned, ordinal: 3, failure: .transport, milliseconds: 8)
        Self.emitFailedCandidate(transport, route: .relay, ordinal: 4, failure: .transport, milliseconds: 9)
        transport.emitStage(.attemptUpdatesFinished, attempt: 1)
        await Self.settle()
        transport.failSuspendedConnect(error: SessionError.unreachable)
        await connectTask.value

        XCTAssertEqual(manager.state, .error(.unreachable))
        let expectedLines = [
            "candidate 0: direct pinned failed tls 5ms → 192.168.1.20:7657",
            "candidate 1: direct pinned failed unreachable 6ms → 192.168.1.21:7657",
            "candidate 2: direct unpinned failed unreachable 7ms → 192.168.1.20:7657",
            "candidate 3: direct unpinned failed transport 8ms → 192.168.1.21:7657",
            "candidate 4: relay failed transport 9ms → relay.example.com",
        ]
        let messages = diagnostics.events.map(\.message)
        let snapshot = manager.diagnosticSnapshotLines()
        for line in expectedLines {
            XCTAssertTrue(messages.contains(line), "log missing \(line)")
            XCTAssertTrue(snapshot.contains(line), "snapshot missing \(line)")
        }
        XCTAssertTrue(snapshot.contains("journal addresses:"))
        XCTAssertTrue(snapshot.contains("  192.168.1.20:7657 (lan)"))
        XCTAssertTrue(snapshot.contains("  192.168.1.21:7657 (lan)"))
        XCTAssertTrue(snapshot.contains("relay: relay.example.com"))
        XCTAssertFalse(snapshot.contains { $0.hasPrefix("connected through:") })
        XCTAssertEqual(manager.lastFailedDial, TriedAddresses(
            entries: [
                TriedAddresses.Entry(address: "192.168.1.20:7657", outcome: .couldNotProveJournal),
                TriedAddresses.Entry(address: "192.168.1.21:7657", outcome: .noAnswer),
            ],
            omittedCount: 0
        ))
        XCTAssertEqual(
            manager.lastFailedDial?.entries.map { "\($0.address) · \($0.outcome.ownerText)" },
            [
                "192.168.1.20:7657 · answered, but couldn't prove it's your journal",
                "192.168.1.21:7657 · no answer",
            ]
        )
        await manager.disconnect(reason: .backgroundDrain)
        XCTAssertNil(manager.lastFailedDial)
    }

    @MainActor
    func testAuthRefreshRedialDropsFirstRaceEventsAndReportsSecondRaceOnly() async throws {
        let addressA = LocalEndpoint(host: "journal-a.example", port: 7657, scope: "lan")
        let addressB = LocalEndpoint(host: "journal-b.example", port: 7658, scope: "lan")
        let second = Self.fixturePairing(localEndpoints: [addressB], deviceToken: Self.validFutureDeviceToken)
        let holder = OSAllocatedUnfairLock<StoredPairing?>(
            initialState: Self.fixturePairing(localEndpoints: [addressA, addressB], deviceToken: Self.validFutureDeviceToken)
        )
        let store = PairingCredentialStore(
            loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } },
            deletePairing: { holder.withLock { $0 = nil } }
        )
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        // The first race's teardown drops address A from the pairing, so the re-dial races one fewer candidate.
        transport.onDisconnectInvoked = {
            transport.onDisconnectInvoked = nil
            try? store.applyPairing(second)
        }
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(
                responseData: Self.tokenRefreshSuccessData(deviceToken: Self.makeDeviceToken(jti: "redial-jti"))
            ),
            clientInfo: SPLRuntime.clientInfo
        )
        let diagnostics = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            store: store,
            deviceTokenRefresher: refresher,
            jitterRandom: { _ in 1.0 },
            diagnosticLog: diagnostics
        )
        let connectTask = Task { @MainActor in await manager.connect() }
        let firstRace = await Self.waitUntil { transport.connectCallCount == 1 }
        XCTAssertTrue(firstRace)

        // Race 1 map: 0 A, 1 B, 2 relay.
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .unreachable, milliseconds: 5, attempt: 1)
        await Self.settle()
        transport.failSuspendedConnect(attempt: 1, error: SessionError.authRefreshRequired)
        let secondRace = await Self.waitUntil { transport.connectCallCount == 2 }
        XCTAssertTrue(secondRace)

        // Race 2 map: 0 B, 1 relay. A late race-1 event on ordinal 0 must not be labelled B.
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .tls, milliseconds: 111, attempt: 1)
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .unreachable, milliseconds: 6, attempt: 2)
        Self.emitFailedCandidate(transport, route: .relay, ordinal: 1, failure: .transport, milliseconds: 7, attempt: 2)
        transport.emitStage(.attemptUpdatesFinished, attempt: 2)
        await Self.settle()
        transport.failSuspendedConnect(attempt: 2, error: SessionError.unreachable)
        await connectTask.value

        let messages = diagnostics.events.map(\.message)
        XCTAssertTrue(messages.contains("candidate 0: direct pinned failed unreachable 5ms → journal-a.example:7657"))
        XCTAssertTrue(messages.contains("candidate 0: direct pinned failed unreachable 6ms → journal-b.example:7658"))
        XCTAssertTrue(messages.contains("candidate 1: relay failed transport 7ms → relay.example.com"))
        XCTAssertFalse(messages.contains { $0.contains("111ms") })
        let snapshot = manager.diagnosticSnapshotLines()
        XCTAssertFalse(snapshot.contains { $0.contains("111ms") || $0.contains("journal-a.example") })
        XCTAssertTrue(snapshot.contains("candidate 0: direct pinned failed unreachable 6ms → journal-b.example:7658"))
        XCTAssertEqual(manager.lastFailedDial, TriedAddresses(
            entries: [TriedAddresses.Entry(address: "journal-b.example:7658", outcome: .noAnswer)],
            omittedCount: 0
        ))
        // One attempt, one record, and it describes the second dial.
        XCTAssertEqual(manager.archivedAttemptsForTesting.count, 1)
        XCTAssertEqual(manager.lastFailedAttempt?.dialCount, 2)
        XCTAssertEqual(manager.lastFailedAttempt?.dialedCount, 2)
        XCTAssertEqual(manager.lastFailedAttempt?.reportedCount, 2)
        XCTAssertEqual(
            manager.lastFailedAttempt?.candidates.map(\.address),
            ["journal-b.example:7658", "relay.example.com"]
        )
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by taking the routes from the live telemetry, which a re-dial clears before it has
    // dialed anything: the record would then count two routes dialed and none reported.
    @MainActor
    func testACancelWhileARedialBuildsItsCandidatesRecordsWhatTheFirstDialHeard() async throws {
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        let diagnostics = DiagnosticLog()
        let pairing = Self.fixturePairing(
            localEndpoints: [LocalEndpoint(host: "journal-a.example", port: 7657, scope: "lan")]
        )
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: pairing,
            deviceTokenRefresher: DeviceTokenRefresher(
                session: Self.tokenRefreshSession(
                    responseData: Self.tokenRefreshSuccessData(deviceToken: Self.makeDeviceToken(jti: "redial-window"))
                ),
                clientInfo: SPLRuntime.clientInfo
            ),
            diagnosticLog: diagnostics
        )
        let connectTask = Task { @MainActor in await manager.connect() }
        let dialed = await Self.waitUntil({ transport.connectCallCount == 1 }, timeout: .seconds(5))
        XCTAssertTrue(dialed)
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .refused, milliseconds: 5, attempt: 1)
        Self.emitFailedCandidate(transport, route: .relay, ordinal: 1, failure: .authRefreshRequired, milliseconds: 6, attempt: 1)
        await Self.settle()

        // The re-dial reads the address cache after clearing the telemetry, so a busy cache holds
        // it in exactly that window.
        let cacheHeld = DispatchSemaphore(value: 0)
        let releaseCache = DispatchSemaphore(value: 0)
        let hold = Task.detached { await cache.holdForTesting(entered: cacheHeld, until: releaseCache) }
        let held = await TestSemaphore.wait(cacheHeld, timeout: .now() + 5)
        XCTAssertEqual(held, .success)
        transport.failSuspendedConnect(attempt: 1, error: SessionError.authRefreshRequired)
        let preparing = await Self.waitUntil({
            diagnostics.events.filter { $0.message.hasPrefix("stage: prepareCandidates started") }.count == 2
        }, timeout: .seconds(5))
        XCTAssertTrue(preparing)
        manager.cancelConnect(reason: .backgroundDrain)
        releaseCache.signal()
        await hold.value
        await connectTask.value

        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(manager.archivedAttemptsForTesting.count, 1)
        let report = try XCTUnwrap(manager.lastAttempt)
        XCTAssertEqual(report.outcome, .cancelled(by: .backgroundDrain))
        XCTAssertEqual(report.dialCount, 1)
        XCTAssertEqual(report.dialedCount, 2)
        XCTAssertEqual(report.reportedCount, 2)
        XCTAssertNotNil(report.dialStartedAt)
        XCTAssertEqual(report.candidates.map(\.address), ["journal-a.example:7657", "relay.example.com"])
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testPinnedEventOnUnpinnedCandidateAppendsNoAddress() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let diagnostics = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            pairing: Self.fixturePairing(localEndpoints: [LocalEndpoint(host: "192.168.1.20", port: 7657, scope: "lan")]),
            diagnosticLog: diagnostics
        )
        let connectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        // Sorted map: 0 pinned, 1 unpinned, 2 relay.
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 1, failure: .unreachable, milliseconds: 3)
        await Self.settle()
        let messages = diagnostics.events.map(\.message)
        XCTAssertTrue(messages.contains("candidate 1: direct pinned failed unreachable 3ms"))
        XCTAssertFalse(messages.contains { $0.hasPrefix("candidate 1:") && $0.contains("→") })
        XCTAssertNil(manager.lastFailedDial)

        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .unreachable, milliseconds: 4)
        await Self.settle()
        XCTAssertTrue(diagnostics.events.contains { $0.message == "candidate 0: direct pinned failed unreachable 4ms → 192.168.1.20:7657" })
        XCTAssertEqual(manager.state, .waitingForHome)
        XCTAssertEqual(manager.lastFailedDial, TriedAddresses(
            entries: [TriedAddresses.Entry(address: "192.168.1.20:7657", outcome: .noAnswer)],
            omittedCount: 0
        ))
        await manager.disconnect(reason: .backgroundDrain)
        await connectTask.value
    }

    @MainActor
    func testSuccessfulRaceRecordsWinningAddressAndNoTriedAddresses() async {
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        let manager = makeManager(
            transport: transport,
            pairing: Self.fixturePairing(localEndpoints: [
                LocalEndpoint(host: "192.168.1.20", port: 7657, scope: "lan"),
                LocalEndpoint(host: "192.168.1.21", port: 7657, scope: "lan"),
            ])
        )
        let connectTask = Task { @MainActor in await manager.connect() }
        let started = await Self.waitUntil { transport.connectCallCount == 1 }
        XCTAssertTrue(started)

        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .tls, milliseconds: 5)
        transport.emitStage(.attemptEvent(TunnelAttemptEvent(route: .directPinned, ordinal: 1, phase: .started)), attempt: 1)
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(route: .directPinned, ordinal: 1, phase: .selected(elapsedMilliseconds: 6))),
            attempt: 1
        )
        transport.emitStage(.attemptUpdatesFinished, attempt: 1)
        await Self.settle()
        transport.completeSuspendedConnect(port: 6060)
        await connectTask.value

        XCTAssertEqual(manager.state, .connected(localPort: 6060, via: .remote))
        XCTAssertNil(manager.lastFailedDial)
        XCTAssertEqual(manager.connectedAddress, "192.168.1.21:7657")
        XCTAssertEqual(manager.connectedDirectAddress, "192.168.1.21:7657")
        XCTAssertTrue(manager.diagnosticSnapshotLines().contains("connected through: 192.168.1.21:7657"))
        await manager.disconnect(reason: .backgroundDrain)
        XCTAssertNil(manager.connectedAddress)
    }

    @MainActor
    func testCandidateListFailureLeavesNoTriedAddresses() async throws {
        let holder = OSAllocatedUnfairLock<StoredPairing?>(
            initialState: Self.fixturePairing(localEndpoints: [LocalEndpoint(host: "192.168.1.20", port: 7657, scope: "lan")])
        )
        let store = PairingCredentialStore(
            loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } },
            deletePairing: { holder.withLock { $0 = nil } }
        )
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        let manager = makeManager(transport: transport, store: store, jitterRandom: { _ in 1.0 })
        let connectTask = Task { @MainActor in await manager.connect() }
        let started = await Self.waitUntil { transport.connectCallCount == 1 }
        XCTAssertTrue(started)
        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .unreachable, milliseconds: 5)
        transport.emitStage(.attemptUpdatesFinished, attempt: 1)
        await Self.settle()
        transport.failSuspendedConnect(error: SessionError.unreachable)
        await connectTask.value
        XCTAssertNotNil(manager.lastFailedDial)

        // No direct endpoints and no relay: the candidate list throws before any race.
        try store.applyPairing(Self.fixturePairing(localEndpoints: [], relayEnrollment: .unavailable))
        await manager.connect()

        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNil(manager.lastFailedDial)
        XCTAssertTrue(manager.diagnosticSnapshotLines().contains("relay: off"))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testTriedAddressesOmittedCountMatchesSnapshot() async {
        let endpoints = (1...7).map { LocalEndpoint(host: "journal-\($0).example", port: 7657, scope: "lan") }
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        let manager = makeManager(transport: transport, pairing: Self.fixturePairing(localEndpoints: endpoints))
        let connectTask = Task { @MainActor in await manager.connect() }
        let started = await Self.waitUntil { transport.connectCallCount == 1 }
        XCTAssertTrue(started)

        // Sorted map: 0-6 the seven hostnames in order, 7 relay.
        for ordinal in 0...6 {
            Self.emitFailedCandidate(transport, route: .directPinned, ordinal: ordinal, failure: .unreachable, milliseconds: ordinal + 1)
        }
        Self.emitFailedCandidate(transport, route: .relay, ordinal: 7, failure: .transport, milliseconds: 8)
        transport.emitStage(.attemptUpdatesFinished, attempt: 1)
        await Self.settle()

        let snapshot = manager.diagnosticSnapshotLines()
        XCTAssertTrue(snapshot.contains("candidate outcomes omitted: 2"))
        XCTAssertEqual(manager.lastFailedDial?.omittedCount, 2)
        XCTAssertEqual(
            manager.lastFailedDial?.entries.map(\.address),
            (1...6).map { "journal-\($0).example:7657" }
        )
        await manager.disconnect(reason: .backgroundDrain)
        await connectTask.value
    }

    @MainActor
    func testIPv6AddressIsBracketedInLogSnapshotAndTriedAddresses() async {
        XCTAssertEqual(JournalAddress.display(host: "fd00::1", port: 7657), "[fd00::1]:7657")
        XCTAssertEqual(JournalAddress.display(host: "fe80::1%en0", port: 7657), "[fe80::1%en0]:7657")
        XCTAssertEqual(JournalAddress.display(host: "192.168.1.20", port: 7657), "192.168.1.20:7657")

        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let diagnostics = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            pairing: Self.fixturePairing(localEndpoints: [LocalEndpoint(host: "fd00::1", port: 7657, scope: "ula")]),
            diagnosticLog: diagnostics
        )
        let connectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        Self.emitFailedCandidate(transport, route: .directPinned, ordinal: 0, failure: .unreachable, milliseconds: 4)
        await Self.settle()

        XCTAssertTrue(diagnostics.events.contains { $0.message == "candidate 0: direct pinned failed unreachable 4ms → [fd00::1]:7657" })
        XCTAssertTrue(manager.diagnosticSnapshotLines().contains("  [fd00::1]:7657 (ula)"))
        XCTAssertEqual(manager.lastFailedDial?.entries.map(\.address), ["[fd00::1]:7657"])
        await manager.disconnect(reason: .backgroundDrain)
        await connectTask.value
    }

    @MainActor
    func testPairingChangeRetiresWaitingAttemptBeforeRacingNewPairing() async throws {
        let oldPairing = Self.fixturePairing(
            instanceID: "old-instance",
            localEndpoints: [LocalEndpoint(host: "10.0.0.1", port: 8676, scope: "")]
        )
        let newPairing = Self.fixturePairing(
            instanceID: "new-instance",
            localEndpoints: [LocalEndpoint(host: "10.0.0.2", port: 9676, scope: "")]
        )
        let pairingStore = OSAllocatedUnfairLock<StoredPairing?>(initialState: oldPairing)
        let store = PairingCredentialStore(
            loadPairing: { pairingStore.withLock { $0 } },
            savePairing: { updated in pairingStore.withLock { $0 = updated } },
            deletePairing: { pairingStore.withLock { $0 = nil } }
        )
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(
            transport: transport,
            store: store
        )
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)
        try store.applyPairing(newPairing)
        transport.onDisconnectInvoked = {
            transport.emitAwaitingBrokerBeforeResult = false
            transport.suspendAfterAwaitingBroker = false
            transport.nextResult = .success(5656)
        }

        await manager.reconnectAfterPairingChange()
        _ = await firstConnectTask.value

        XCTAssertEqual(manager.state, TunnelState.connected(localPort: 5656, via: .remote))
        XCTAssertEqual(transport.operations, [
            .connect(1),
            .disconnect(1),
            .suspendedConnectFinished(1),
            .connect(2),
        ])
        XCTAssertEqual(transport.capturedCandidateBatches.count, 2)
        XCTAssertTrue(transport.capturedCandidateBatches[1].contains { endpoint in
            guard case .lan(let host, let port, _, _) = endpoint else { return false }
            return host == "10.0.0.2" && port == 9676
        })
        XCTAssertFalse(transport.capturedCandidateBatches[1].contains { endpoint in
            guard case .lan(let host, _, _, _) = endpoint else { return false }
            return host == "10.0.0.1"
        })
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testWaitReraceDiagnosticsKeepFixtureSecretsOutOfEventsAndSnapshot() async {
        let previousVerboseErrors = UserSettings.verboseErrors
        UserSettings.verboseErrors = true
        defer { UserSettings.verboseErrors = previousVerboseErrors }

        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"relay_listen_generation":7}"#.utf8)
            )
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }

        let instanceID = "privacy-instance-identifier"
        let lanHost = "privacy-lan-host.example"
        let lanPort = 49731
        let relayURL = "wss://privacy-relay.example/relay"
        let deviceToken = "privacy-device-token.eyJpYXQiOjE3NjcyMjU2MDAsImV4cCI6MjA4Mjc1ODQwMH0.signature"
        let authorizationValue = "privacy-authorization-value"
        let certificatePEM = "privacy-certificate-pem"
        let keyPEM = "privacy-key-pem"
        let caPEM = "privacy-ca-pem"
        let upstreamError = "privacy-upstream-error Authorization: Bearer \(authorizationValue)"
        let pairing = StoredPairing(
            instanceID: instanceID,
            homeLabel: "sol",
            relayEndpoint: relayURL,
            fingerprint: "privacy-pairing-fingerprint",
            clientCertPEM: certificatePEM,
            clientKeyPEM: keyPEM,
            caChainPEM: caPEM,
            relayEnrollment: .enrolled(deviceToken: deviceToken, expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: lanHost, port: lanPort, scope: "privacy-lan-scope")],
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
        let clock = FakeTunnelClock()
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        transport.upstreamFailureBeforeAwaitingBroker = upstreamError
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            pairing: pairing,
            clock: clock,
            probeSession: session,
            diagnosticLog: diagnosticLog
        )
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        transport.emitAwaitingBrokerBeforeResult = false
        transport.suspendAfterAwaitingBroker = false
        transport.upstreamFailureBeforeAwaitingBroker = nil
        transport.nextResult = .success(48123)
        await clock.advance(by: .seconds(30))
        let didConnect = await Self.waitUntil {
            manager.state == .connected(localPort: 48123, via: .remote)
        }
        XCTAssertTrue(didConnect)
        await firstConnectTask.value

        let probeResult = await manager.probeConnection()
        XCTAssertEqual(probeResult?.alive, true)
        let loopbackEndpoint = "http://127.0.0.1:48123/app/network/api/status"
        XCTAssertTrue(TunnelProbeURLProtocol.capturedRequests.contains { $0.url?.absoluteString == loopbackEndpoint })

        let rawEventValues = diagnosticLog.events.flatMap { event in
            [event.message, event.detail].compactMap { $0 }
        }
        let snapshot = diagnosticLog.snapshot(tunnel: manager)
        let valuesToCheck = rawEventValues + rawEventValues.map(DiagnosticLog.redact) + [snapshot, DiagnosticLog.redact(snapshot)]
        // The journal's own address and the relay's host are diagnostics the owner needs;
        // the relay path, identity and credentials stay out.
        for value in [snapshot, DiagnosticLog.redact(snapshot)] {
            XCTAssertTrue(value.contains("\(lanHost):\(lanPort)"), "snapshot should name the journal address")
            XCTAssertTrue(value.contains("relay: privacy-relay.example"), "snapshot should name the relay host")
        }
        let forbidden = [
            instanceID,
            relayURL,
            deviceToken,
            authorizationValue,
            certificatePEM,
            keyPEM,
            caPEM,
            upstreamError,
        ]
        for value in valuesToCheck {
            for secret in forbidden {
                XCTAssertFalse(value.contains(secret), "diagnostic exposed \(secret)")
            }
        }

        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testDisconnectClearsDiagnosticIdentityAfterPairingIsRemoved() async {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"relay_listen_generation":7}"#.utf8)
            )
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }

        let pairingStore = OSAllocatedUnfairLock(initialState: Self.fixturePairing() as StoredPairing?)
        let transport = MockCFTunnelTransport()
        transport.nextResult = .success(48123)
        let diagnostics = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            loadPairing: { pairingStore.withLock { $0 } },
            probeSession: session,
            diagnosticLog: diagnostics
        )

        await manager.connect()
        let probeResult = await manager.probeConnection()
        XCTAssertEqual(probeResult?.alive, true)
        pairingStore.withLock { $0 = nil }
        await manager.disconnect(reason: .backgroundDrain)

        let snapshot = diagnostics.snapshot(tunnel: manager)
        XCTAssertTrue(snapshot.contains("journal fingerprint: unavailable"))
        XCTAssertTrue(snapshot.contains("last known journal listener: unavailable"))
    }

    @MainActor
    func testOwnerPairingCompletionArmsOwnerConnectSuccessBanner() {
        let manager = TunnelManager()

        XCTAssertFalse(manager.ownerConnectSuccessBannerArmedForTesting)
        OwnerPairingCompletion.completeOwnerPairing(tunnelManager: manager)
        XCTAssertTrue(manager.ownerConnectSuccessBannerArmedForTesting)
    }

    @MainActor
    func testSuccessfulDirectConnectPublishesLoopbackPort() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .success(8080)
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing())
        let manager = makeManager(transport: transport, endpointCache: cache)

        await manager.connect()

        XCTAssertEqual(manager.state, .connected(localPort: 8080, via: .lan))
        XCTAssertEqual(transport.capturedCandidates.count, 2)
    }

    @MainActor
    func testAFinishedHandshakeIsNotHeardUntilTheJournalAnswers() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .success(8080)
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing())
        let manager = makeManager(
            transport: transport, endpointCache: cache, probeSession: session,
            probeInterval: .milliseconds(50), probeFailureThreshold: 5
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .connected(localPort: 8080, via: .lan))
        XCTAssertNil(manager.lastHeardAt)
        for _ in 0..<200 where TunnelProbeURLProtocol.capturedRequests.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        // The journal was asked, and a refusal is not heard.
        XCTAssertFalse(TunnelProbeURLProtocol.capturedRequests.isEmpty)
        XCTAssertNil(manager.lastHeardAt)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testTheJournalsFirstAnswerAfterConnectingCountsAsHeard() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("ok".utf8))
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .success(8080)
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing())
        let manager = makeManager(
            transport: transport, endpointCache: cache, probeSession: session,
            probeInterval: .milliseconds(50)
        )

        await manager.connect()
        XCTAssertNil(manager.lastHeardAt)
        for _ in 0..<200 where manager.lastHeardAt == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertNotNil(manager.lastHeardAt)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testConnectionEpochTracksSuccessfulConnectionsAndHidesWhenInactive() async throws {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .success(1111)
        let manager = makeManager(transport: transport)

        XCTAssertEqual(manager.connectionEpoch, 0)
        XCTAssertNil(manager.activeConnection)

        await manager.connect()

        XCTAssertEqual(manager.connectionEpoch, 1)
        let first = try XCTUnwrap(manager.activeConnection)
        XCTAssertEqual(first.port, 1111)
        XCTAssertEqual(first.epoch, 1)

        await manager.disconnect(reason: .backgroundDrain)

        XCTAssertEqual(manager.connectionEpoch, 1)
        XCTAssertNil(manager.activeConnection)

        transport.connectionMode = .plViaSpl
        transport.nextResult = .success(1111)
        await manager.connect()

        XCTAssertEqual(manager.connectionEpoch, 2)
        let second = try XCTUnwrap(manager.activeConnection)
        XCTAssertEqual(second.port, 1111)
        XCTAssertEqual(second.epoch, 2)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testForceConnectedAdvancesConnectionEpoch() throws {
        let manager = makeManager(transport: MockCFTunnelTransport())

        manager.forceConnected(port: 8080, via: .lan)

        XCTAssertEqual(manager.connectionEpoch, 1)
        let first = try XCTUnwrap(manager.activeConnection)
        XCTAssertEqual(first.port, 8080)
        XCTAssertEqual(first.epoch, 1)

        manager.forceConnected(port: 8080, via: .lan)

        XCTAssertEqual(manager.connectionEpoch, 2)
        let second = try XCTUnwrap(manager.activeConnection)
        XCTAssertEqual(second.port, 8080)
        XCTAssertEqual(second.epoch, 2)
    }

    @MainActor
    func testCandidateListIncludesBootstrapLocalsWhenCacheEmpty() async {
        let transport = MockCFTunnelTransport()
        let pairing = Self.fixturePairing(localEndpoints: [
            Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local"),
            Self.localEndpoint(host: "fd12::1", port: 7657, scope: "ula"),
        ])
        let manager = makeManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: Self.tempFileURL()),
            pairing: pairing
        )

        await manager.connect()

        XCTAssertEqual(Self.lanCandidates(from: transport.capturedCandidates), [
            .lan(host: "10.0.0.10", port: 7657, scope: "local"),
            .lan(host: "10.0.0.10", port: 7657, scope: "local", unpinnedInterface: true),
            .lan(host: "fd12::1", port: 7657, scope: "ula"),
        ])
        XCTAssertEqual(Self.relayCandidateCount(from: transport.capturedCandidates), 1)
    }

    @MainActor
    func testCandidateListDedupesCacheAndBootstrapLocalsWithCacheFirst() async {
        let transport = MockCFTunnelTransport()
        let cachePairing = Self.fixturePairing(localEndpoints: [
            Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local"),
        ])
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: cachePairing)
        let pairing = Self.fixturePairing(localEndpoints: [
            Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local"),
            Self.localEndpoint(host: "fd12::1", port: 7657, scope: "ula"),
        ])
        let manager = makeManager(transport: transport, endpointCache: cache, pairing: pairing)

        await manager.connect()

        XCTAssertEqual(Self.lanCandidates(from: transport.capturedCandidates), [
            .lan(host: "10.0.0.10", port: 7657, scope: "local"),
            .lan(host: "10.0.0.10", port: 7657, scope: "local", unpinnedInterface: true),
            .lan(host: "fd12::1", port: 7657, scope: "ula"),
        ])
        XCTAssertEqual(Self.relayCandidateCount(from: transport.capturedCandidates), 1)
    }

    @MainActor
    func testCandidateListProducesTwoPinnedCandidatesWhenCacheAndBootstrapDisagreeOnHost() async {
        let transport = MockCFTunnelTransport()
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [
            Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local"),
        ]))
        let pairing = Self.fixturePairing(localEndpoints: [
            Self.localEndpoint(host: "10.0.0.99", port: 7657, scope: "local"),
        ])
        let manager = makeManager(transport: transport, endpointCache: cache, pairing: pairing)

        await manager.connect()

        let pinned = transport.capturedCandidates.filter { endpoint in
            if case .lan(_, _, _, let unpinnedInterface) = endpoint {
                return !unpinnedInterface
            }
            return false
        }
        XCTAssertEqual(pinned, [
            .lan(host: "10.0.0.10", port: 7657, scope: "local"),
            .lan(host: "10.0.0.99", port: 7657, scope: "local"),
        ])
    }

    @MainActor
    func testFailureOnPostSortOrdinalEvictsULACandidateAtItsSortedPosition() async throws {
        let cacheEndpoint = Self.localEndpoint(host: "fd00::1", port: 7657, scope: "local")
        let bootstrapEndpoint = Self.localEndpoint(host: "10.0.0.50", port: 7657, scope: "local")
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [cacheEndpoint]))
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: Self.fixturePairing(localEndpoints: [bootstrapEndpoint])
        )

        await manager.connect()

        let sortedCandidates = CandidateOrdering.sorted(transport.capturedCandidates, preferredEndpoint: nil)
        let bootstrapCandidate = TransportEndpoint.lan(
            host: bootstrapEndpoint.host,
            port: bootstrapEndpoint.port,
            scope: bootstrapEndpoint.scope
        )
        let cacheCandidate = TransportEndpoint.lan(
            host: cacheEndpoint.host,
            port: cacheEndpoint.port,
            scope: cacheEndpoint.scope
        )
        let bootstrapOrdinal = try XCTUnwrap(sortedCandidates.firstIndex(of: bootstrapCandidate))
        let cacheOrdinal = try XCTUnwrap(sortedCandidates.firstIndex(of: cacheCandidate))
        XCTAssertEqual(transport.capturedCandidates.first, cacheCandidate)
        XCTAssertEqual(bootstrapOrdinal, 0)
        XCTAssertEqual(cacheOrdinal, 1)

        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .directPinned,
                ordinal: bootstrapOrdinal,
                phase: .failed(.tls, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        await Self.settle()
        let afterBootstrapFailure = await cache.endpoints()
        XCTAssertTrue(afterBootstrapFailure.contains(cacheCandidate))

        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .directPinned,
                ordinal: cacheOrdinal,
                phase: .failed(.tls, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        await Self.settle()
        let afterCacheFailure = await cache.endpoints()
        XCTAssertFalse(afterCacheFailure.contains(cacheCandidate))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testFailureEvictsOnlyMatchingSameRankCacheCandidate() async throws {
        let cacheEndpoint = Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local")
        let bootstrapEndpoint = Self.localEndpoint(host: "10.0.0.99", port: 7657, scope: "local")
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [cacheEndpoint]))
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: Self.fixturePairing(localEndpoints: [bootstrapEndpoint])
        )

        await manager.connect()

        let cacheCandidate = TransportEndpoint.lan(
            host: cacheEndpoint.host,
            port: cacheEndpoint.port,
            scope: cacheEndpoint.scope
        )
        let sortedCandidates = CandidateOrdering.sorted(transport.capturedCandidates, preferredEndpoint: nil)
        let cacheOrdinal = try XCTUnwrap(sortedCandidates.firstIndex(of: cacheCandidate))
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .directPinned,
                ordinal: cacheOrdinal,
                phase: .failed(.tls, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        await Self.settle()

        let endpoints = await cache.endpoints()
        XCTAssertFalse(endpoints.contains(cacheCandidate))
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by keeping an address where a peer other than the paired journal answered.
    @MainActor
    func testUnknownJournalDirectFailureEvictsCachedCandidate() async throws {
        let cacheEndpoint = Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local")
        let bootstrapEndpoint = Self.localEndpoint(host: "10.0.0.99", port: 7657, scope: "local")
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [cacheEndpoint]))
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: Self.fixturePairing(localEndpoints: [bootstrapEndpoint])
        )

        await manager.connect()

        let cacheCandidate = TransportEndpoint.lan(
            host: cacheEndpoint.host,
            port: cacheEndpoint.port,
            scope: cacheEndpoint.scope
        )
        let sortedCandidates = CandidateOrdering.sorted(transport.capturedCandidates, preferredEndpoint: nil)
        let cacheOrdinal = try XCTUnwrap(sortedCandidates.firstIndex(of: cacheCandidate))
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .directPinned,
                ordinal: cacheOrdinal,
                phase: .failed(.unknownJournal, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        await Self.settle()

        let endpoints = await cache.endpoints()
        XCTAssertFalse(endpoints.contains(cacheCandidate))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testEvictedCandidateExcludedFromNextConnectCycleCandidateList() async throws {
        let cacheEndpoint = Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local")
        let bootstrapEndpoint = Self.localEndpoint(host: "10.0.0.99", port: 7657, scope: "local")
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [cacheEndpoint]))
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: Self.fixturePairing(localEndpoints: [bootstrapEndpoint])
        )

        await manager.connect()

        let cacheCandidate = TransportEndpoint.lan(
            host: cacheEndpoint.host,
            port: cacheEndpoint.port,
            scope: cacheEndpoint.scope
        )
        let sortedCandidates = CandidateOrdering.sorted(transport.capturedCandidates, preferredEndpoint: nil)
        let cacheOrdinal = try XCTUnwrap(sortedCandidates.firstIndex(of: cacheCandidate))
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .directPinned,
                ordinal: cacheOrdinal,
                phase: .failed(.tls, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        await Self.settle()

        await manager.reconnectAfterPairingChange()

        XCTAssertEqual(transport.capturedCandidateBatches.count, 2)
        guard transport.capturedCandidateBatches.count == 2 else {
            return
        }
        let secondBatch = transport.capturedCandidateBatches[1]
        XCTAssertFalse(secondBatch.contains { endpoint in
            if case .lan(let host, _, _, _) = endpoint {
                return host == cacheEndpoint.host
            }
            return false
        })
        XCTAssertTrue(secondBatch.contains { endpoint in
            if case .lan(let host, _, _, _) = endpoint {
                return host == bootstrapEndpoint.host
            }
            return false
        })
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testFailureClassesThatDoNotIndictTheAddressKeepCachedCandidate() async throws {
        let cacheEndpoint = Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local")
        let bootstrapEndpoint = Self.localEndpoint(host: "10.0.0.99", port: 7657, scope: "local")
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [cacheEndpoint]))
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: Self.fixturePairing(localEndpoints: [bootstrapEndpoint])
        )

        await manager.connect()

        let cacheCandidate = TransportEndpoint.lan(
            host: cacheEndpoint.host,
            port: cacheEndpoint.port,
            scope: cacheEndpoint.scope
        )
        let sortedCandidates = CandidateOrdering.sorted(transport.capturedCandidates, preferredEndpoint: nil)
        let cacheOrdinal = try XCTUnwrap(sortedCandidates.firstIndex(of: cacheCandidate))
        // A refusal, a stop, or a journal that cannot read its device list all came from the
        // paired journal at this address, so the address is still good.
        let failureClasses: [TunnelAttemptFailureClass] = [
            .authRefreshRequired,
            .notEntitled,
            .revoked,
            .refused,
            .certificateUnknown,
            .refusalsExhausted,
            .other,
        ]
        for failureClass in failureClasses {
            transport.emitStage(
                .attemptEvent(TunnelAttemptEvent(
                    route: .directPinned,
                    ordinal: cacheOrdinal,
                    phase: .failed(failureClass, elapsedMilliseconds: 1)
                )),
                attempt: 1
            )
        }
        await Self.settle()

        let endpoints = await cache.endpoints()
        XCTAssertTrue(endpoints.contains(cacheCandidate))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testRefusedDirectConnectEvictsCachedCandidate() async throws {
        let cacheEndpoint = Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local")
        let bootstrapEndpoint = Self.localEndpoint(host: "10.0.0.99", port: 7657, scope: "local")
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [cacheEndpoint]))
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: Self.fixturePairing(localEndpoints: [bootstrapEndpoint])
        )

        await manager.connect()

        let cacheCandidate = TransportEndpoint.lan(
            host: cacheEndpoint.host,
            port: cacheEndpoint.port,
            scope: cacheEndpoint.scope
        )
        let sortedCandidates = CandidateOrdering.sorted(transport.capturedCandidates, preferredEndpoint: nil)
        let cacheOrdinal = try XCTUnwrap(sortedCandidates.firstIndex(of: cacheCandidate))
        // A refused connect reports as a transport failure; the address is as stale as one that never answers.
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .directPinned,
                ordinal: cacheOrdinal,
                phase: .failed(.transport, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        await Self.settle()

        let endpoints = await cache.endpoints()
        XCTAssertFalse(endpoints.contains(cacheCandidate))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testRelayCandidateFailureNeverMutatesCache() async throws {
        let cacheEndpoint = Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local")
        let bootstrapEndpoint = Self.localEndpoint(host: "10.0.0.99", port: 7657, scope: "local")
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [cacheEndpoint]))
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: Self.fixturePairing(localEndpoints: [bootstrapEndpoint])
        )

        await manager.connect()

        let sortedCandidates = CandidateOrdering.sorted(transport.capturedCandidates, preferredEndpoint: nil)
        let relayOrdinal = try XCTUnwrap(sortedCandidates.firstIndex { endpoint in
            if case .relay = endpoint {
                return true
            }
            return false
        })
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .relay,
                ordinal: relayOrdinal,
                phase: .failed(.tls, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .relay,
                ordinal: relayOrdinal,
                phase: .failed(.unreachable, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        await Self.settle()

        let cacheCandidate = TransportEndpoint.lan(
            host: cacheEndpoint.host,
            port: cacheEndpoint.port,
            scope: cacheEndpoint.scope
        )
        let endpoints = await cache.endpoints()
        XCTAssertTrue(endpoints.contains(cacheCandidate))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testTwoIndependentDirectFailuresBothEvictTheirCachedCandidates() async throws {
        let rfc1918CacheEndpoint = Self.localEndpoint(host: "10.0.0.10", port: 7657, scope: "local")
        let ulaCacheEndpoint = Self.localEndpoint(host: "fd00::1", port: 7657, scope: "local")
        let bootstrapEndpoint = Self.localEndpoint(host: "10.0.0.99", port: 7657, scope: "local")
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        await cache.bootstrap(from: Self.fixturePairing(localEndpoints: [rfc1918CacheEndpoint, ulaCacheEndpoint]))
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: Self.fixturePairing(localEndpoints: [bootstrapEndpoint])
        )

        await manager.connect()

        let rfc1918Candidate = TransportEndpoint.lan(
            host: rfc1918CacheEndpoint.host,
            port: rfc1918CacheEndpoint.port,
            scope: rfc1918CacheEndpoint.scope
        )
        let ulaCandidate = TransportEndpoint.lan(
            host: ulaCacheEndpoint.host,
            port: ulaCacheEndpoint.port,
            scope: ulaCacheEndpoint.scope
        )
        let sortedCandidates = CandidateOrdering.sorted(transport.capturedCandidates, preferredEndpoint: nil)
        let rfc1918Ordinal = try XCTUnwrap(sortedCandidates.firstIndex(of: rfc1918Candidate))
        let ulaOrdinal = try XCTUnwrap(sortedCandidates.firstIndex(of: ulaCandidate))
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .directPinned,
                ordinal: rfc1918Ordinal,
                phase: .failed(.tls, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(
                route: .directPinned,
                ordinal: ulaOrdinal,
                phase: .failed(.unreachable, elapsedMilliseconds: 1)
            )),
            attempt: 1
        )
        await Self.settle()

        let endpoints = await cache.endpoints()
        XCTAssertFalse(endpoints.contains(rfc1918Candidate))
        XCTAssertFalse(endpoints.contains(ulaCandidate))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testCandidateListFallsBackToRelayWhenNoLocalEndpointsExist() async {
        let transport = MockCFTunnelTransport()
        let pairing = Self.fixturePairing(localEndpoints: [])
        let manager = makeManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: Self.tempFileURL()),
            pairing: pairing
        )

        await manager.connect()

        XCTAssertEqual(Self.lanCandidates(from: transport.capturedCandidates), [])
        XCTAssertEqual(Self.relayCandidateCount(from: transport.capturedCandidates), 1)
    }

    @MainActor
    func testCandidateListOmitsRelayWhenDeviceTokenIsEmpty() async {
        let transport = MockCFTunnelTransport()
        let pairing = Self.fixturePairing(deviceToken: "")
        let manager = makeManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: Self.tempFileURL()),
            pairing: pairing
        )

        await manager.connect()

        XCTAssertEqual(Self.lanCandidates(from: transport.capturedCandidates), [
            .lan(host: "127.0.0.1", port: 8676, scope: ""),
        ])
        XCTAssertEqual(Self.relayCandidateCount(from: transport.capturedCandidates), 0)
    }

    @MainActor
    func testSuccessfulRelayConnectPublishesLoopbackPort() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        transport.nextResult = .success(9090)
        let manager = makeManager(transport: transport)

        await manager.connect()

        XCTAssertEqual(manager.state, .connected(localPort: 9090, via: .remote))
        XCTAssertEqual(transport.connectionMode, .plViaSpl)
    }

    @MainActor
    func testPreDialRefreshUsesFreshRelayTokenAndSavesPairing() async {
        let now = Date()
        let iat = Int(now.timeIntervalSince1970) - 900
        let exp = Int(now.timeIntervalSince1970) + 100
        let oldToken = Self.makeDeviceToken(iat: iat, exp: exp)
        let newToken = Self.makeDeviceToken(jti: "secret-jti-2")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let expiresAt = formatter.string(from: Date(timeIntervalSince1970: Double(exp)))
        let base = Self.fixturePairing(localEndpoints: [])
        let original = StoredPairing(
            instanceID: base.instanceID,
            homeLabel: base.homeLabel,
            relayEndpoint: base.relayEndpoint,
            fingerprint: base.fingerprint,
            clientCertPEM: base.clientCertPEM,
            clientKeyPEM: base.clientKeyPEM,
            caChainPEM: base.caChainPEM,
            relayEnrollment: .enrolled(deviceToken: oldToken, expiresAt: expiresAt),
            localEndpoints: base.localEndpoints,
            pairedAt: base.pairedAt
        )
        let saved = OSAllocatedUnfairLock<StoredPairing?>(initialState: nil)
        let transport = MockCFTunnelTransport()
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(responseData: Self.tokenRefreshSuccessData(deviceToken: newToken)),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            pairing: original,
            savePairing: { updated in saved.withLock { $0 = updated } },
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(saved.withLock { $0?.relayEnrollment }, .enrolled(deviceToken: newToken, expiresAt: "2036-01-01T00:00:00Z"))
        XCTAssertEqual(Self.relayTokens(from: transport.capturedCandidates), [newToken])
    }

    @MainActor
    func testReactiveTokenExpiredRefreshesAndRedialsOnce() async {
        let newToken = Self.makeDeviceToken(jti: "secret-jti-2")
        let pairingBox = OSAllocatedUnfairLock(initialState: Self.fixturePairing(localEndpoints: [], deviceToken: Self.validFutureDeviceToken))
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [
            .failure(SessionError.authRefreshRequired),
            .success(8181),
        ]
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(responseData: Self.tokenRefreshSuccessData(deviceToken: newToken)),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            loadPairing: { pairingBox.withLock { $0 } },
            savePairing: { updated in pairingBox.withLock { $0 = updated } },
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .connected(localPort: 8181, via: .remote))
        XCTAssertEqual(transport.connectCallCount, 2)
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs(), ["https://relay.example.com/token/refresh"])
        XCTAssertEqual(Self.relayTokens(from: transport.capturedCandidateBatches.last ?? []), [newToken])
    }

    @MainActor
    func testRepeatedAuthRefreshRequiredWithinOneConnectAttemptDoesNotDestroyPairing() async {
        let didDeletePairing = OSAllocatedUnfairLock(initialState: false)
        let pairingBox = OSAllocatedUnfairLock(initialState: Self.fixturePairing(localEndpoints: [], deviceToken: Self.validFutureDeviceToken))
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [
            .failure(SessionError.authRefreshRequired),
            .failure(SessionError.authRefreshRequired),
        ]
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(responseData: Self.tokenRefreshSuccessData()),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            loadPairing: { pairingBox.withLock { $0 } },
            savePairing: { updated in pairingBox.withLock { $0 = updated } },
            didDeletePairing: didDeletePairing,
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertEqual(transport.connectCallCount, 2)
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 1)
        XCTAssertFalse(didDeletePairing.withLock { $0 })
    }

    @MainActor
    func testReactiveTokenExpiredNotNeededStaysRetryable() async throws {
        let didDeletePairing = OSAllocatedUnfairLock(initialState: false)
        let enrolledPairing = Self.fixturePairing(localEndpoints: [])
        let store = PairingCredentialStore(
            loadPairing: { enrolledPairing },
            savePairing: { _ in },
            deletePairing: { didDeletePairing.withLock { $0 = true } }
        )
        let transport = MockCFTunnelTransport()
        transport.onConnectInvoked = {
            _ = try? await store.disableRelayAccess(pairingGen: 0, mutationGen: 0)
        }
        transport.queuedResults = [
            .failure(SessionError.authRefreshRequired),
        ]
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            didDeletePairing: didDeletePairing,
            store: store,
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, TunnelState.error(.unreachable))
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 0)
        XCTAssertFalse(didDeletePairing.withLock { $0 })
    }

    @MainActor
    func testAuthRefreshRequiredRefreshesThenRetriesStaysRetryable() async {
        let newToken = Self.makeDeviceToken(jti: "secret-jti-2")
        let didDeletePairing = OSAllocatedUnfairLock(initialState: false)
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.fixturePairing())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [
            .failure(SessionError.authRefreshRequired),
            .failure(SessionError.authRefreshRequired),
        ]
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(responseData: Self.tokenRefreshSuccessData(deviceToken: newToken)),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            didDeletePairing: didDeletePairing,
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertEqual(transport.connectCallCount, 2)
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 1)
        XCTAssertFalse(didDeletePairing.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    // Falsified by ending the pairing on the relay's word: only the journal, the owner or a new
    // pairing ends one, so the next connection at a saved address must still have it.
    @MainActor
    func testARelayThatWillNotRenewAccessKeepsThePairingForAConnectionAtHome() async {
        let refusals: [(status: Int, body: String)] = [
            (401, #"{"error":"invalid device_token","reason":"expired"}"#),
            (403, #"{"error":"instance revoked"}"#),
        ]
        for refusal in refusals {
            let didDeletePairing = OSAllocatedUnfairLock(initialState: false)
            let fileURL = Self.tempFileURL()
            let cache = EndpointCache(fileURL: fileURL)
            await cache.bootstrap(from: Self.fixturePairing())
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
            let transport = MockCFTunnelTransport()
            transport.queuedResults = [.failure(SessionError.authRefreshRequired), .success(9091)]
            let refresher = DeviceTokenRefresher(session: Self.tokenRefreshSession(
                responseData: Data(refusal.body.utf8),
                statusCode: refusal.status
            ), clientInfo: SPLRuntime.clientInfo)
            let manager = makeManager(
                transport: transport,
                endpointCache: cache,
                didDeletePairing: didDeletePairing,
                deviceTokenRefresher: refresher
            )
            let pairing = manager.store.snapshot().pairing

            await manager.connect()

            XCTAssertEqual(manager.state, .error(.unreachable), refusal.body)
            XCTAssertNotNil(manager.reconnectCountdown, refusal.body)
            XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 1, refusal.body)
            XCTAssertFalse(didDeletePairing.withLock { $0 }, refusal.body)
            XCTAssertNotNil(pairing)
            XCTAssertEqual(manager.store.snapshot().pairing, pairing, refusal.body)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), refusal.body)

            transport.connectionMode = .plDirect
            await manager.connect()

            XCTAssertEqual(manager.state, .connected(localPort: 9091, via: .lan), refusal.body)
            XCTAssertEqual(manager.store.snapshot().pairing, pairing, refusal.body)
            await manager.disconnect(reason: .backgroundDrain)
            await cache.wipe()
        }
    }

    @MainActor
    func testAuthRefreshRequiredWafCoincidenceStaysRetryable() async {
        let didDeletePairing = OSAllocatedUnfairLock(initialState: false)
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.fixturePairing())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let transport = MockCFTunnelTransport()
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(statusCode: 403),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            didDeletePairing: didDeletePairing,
            deviceTokenRefresher: refresher
        )

        for _ in 0..<3 {
            transport.queuedResults = [
                .failure(SessionError.authRefreshRequired),
            ]
            await manager.connect()
            XCTAssertEqual(manager.state, .error(.unreachable))
        }

        XCTAssertEqual(transport.connectCallCount, 3)
        XCTAssertFalse(didDeletePairing.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @MainActor
    func testAuthRefreshRequired404StaysRetryable() async {
        let didDeletePairing = OSAllocatedUnfairLock(initialState: false)
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.fixturePairing())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [
            .failure(SessionError.authRefreshRequired),
        ]
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(statusCode: 404),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            didDeletePairing: didDeletePairing,
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertFalse(didDeletePairing.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @MainActor
    func testAuthRefreshRequiredNotNeededStaysRetryable() async throws {
        let didDeletePairing = OSAllocatedUnfairLock(initialState: false)
        let enrolledPairing = Self.fixturePairing()
        let store = PairingCredentialStore(
            loadPairing: { enrolledPairing },
            savePairing: { _ in },
            deletePairing: { didDeletePairing.withLock { $0 = true } }
        )
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: enrolledPairing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let transport = MockCFTunnelTransport()
        transport.onConnectInvoked = {
            _ = try? await store.disableRelayAccess(pairingGen: 0, mutationGen: 0)
        }
        transport.queuedResults = [
            .failure(SessionError.authRefreshRequired),
        ]
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            didDeletePairing: didDeletePairing,
            store: store,
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, TunnelState.error(.unreachable))
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 0)
        XCTAssertFalse(didDeletePairing.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @MainActor
    func testMissingPairingAtConnectTerminatesRevoked() async {
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.fixturePairing())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let transport = MockCFTunnelTransport()
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            loadPairing: { nil },
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.revoked))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(transport.connectCallCount, 0)
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 0)
    }

    @MainActor
    func testUnreachablePropagatesAsUIError() async {
        let transport = MockCFTunnelTransport()
        transport.nextResult = .failure(.unreachable)
        let manager = makeManager(transport: transport)

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertEqual(transport.disconnectCallCount, 1)
    }

    @MainActor
    func testNotEntitledStopsAutomaticReconnectAfterCapAndRetryNowRecovers() async {
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [
            .failure(SessionError.notEntitled),
            .failure(SessionError.notEntitled),
            .failure(SessionError.notEntitled),
            .success(9090),
        ]
        let manager = makeManager(transport: transport, jitterRandom: { _ in 1.0 })

        await manager.connect()
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNotNil(manager.reconnectCountdown)
        manager.cancelReconnect()

        await manager.connect()
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNotNil(manager.reconnectCountdown)
        manager.cancelReconnect()

        await manager.connect()
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertEqual(transport.connectCallCount, 3)
        XCTAssertNil(manager.reconnectCountdown)

        await manager.retryNow()

        XCTAssertEqual(manager.state, .connected(localPort: 9090, via: .remote))
        XCTAssertEqual(transport.connectCallCount, 4)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by deleting an ordinary pairing on an error that is not the journal's refusal.
    @MainActor
    func testAnOrdinaryPairingStillStoredOutlivesARevokedErrorThatIsNotTheJournals() async {
        let didDelete = OSAllocatedUnfairLock(initialState: false)
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.fixturePairing())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let transport = MockCFTunnelTransport()
        transport.nextResult = .failure(.revoked)
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            didDeletePairing: didDelete
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNotNil(manager.reconnectCountdown)
        XCTAssertFalse(didDelete.withLock { $0 })
        XCTAssertNotNil(manager.store.snapshot().pairing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        await manager.disconnect(reason: .backgroundDrain)
        await cache.wipe()
    }

    // Falsified by sending the journal's verified access-denied through the relay token refresh
    // first: the owner would see a retrying state instead of the re-pair banner, and a refresh
    // that cannot confirm the revocation would leave them there.
    @MainActor
    func testVerifiedAccessDeniedPresentsRevokedWithoutTokenRefresh() async {
        let didDelete = OSAllocatedUnfairLock(initialState: false)
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.fixturePairing())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [.failure(SessionError.revoked)]
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            didDeletePairing: didDelete,
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.revoked))
        XCTAssertTrue(manager.state.asksToPairAgain)
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 0)
        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertNil(manager.reconnectCountdown)
        // Only a new pairing or the owner's unpair ends a refused pairing.
        XCTAssertFalse(didDelete.withLock { $0 })
        XCTAssertNotNil(manager.store.snapshot().pairing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    // Falsified by deleting the pairing on a refusal stop (only a new pairing ends it, and the
    // owner's held material waits for that pairing), by scheduling another dial, or by sending
    // the stop through the token refresh meant for an auth challenge.
    @MainActor
    func testRefusalsExhaustedKeepsPairingAndStopsReconnecting() async {
        let didDelete = OSAllocatedUnfairLock(initialState: false)
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.fixturePairing())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [.failure(SessionError.refusalsExhausted)]
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            didDeletePairing: didDelete,
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.refusalsExhausted))
        XCTAssertTrue(manager.state.asksToPairAgain)
        XCTAssertFalse(didDelete.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 0)
    }

    // Falsified by treating a counted refusal, a journal that cannot read its device list, or
    // a peer that is not the paired journal as a revocation: the pairing must stay and the
    // manager must keep retrying.
    @MainActor
    func testRetryingRefusalsKeepPairingAndScheduleReconnect() async {
        let cases: [(SessionError, TunnelError)] = [
            (.refused, .unreachable),
            (.certificateUnknown, .unreachable),
            (.unknownJournal, .tlsHandshakeFailed),
        ]
        for (sessionError, expected) in cases {
            let didDelete = OSAllocatedUnfairLock(initialState: false)
            let fileURL = Self.tempFileURL()
            let cache = EndpointCache(fileURL: fileURL)
            await cache.bootstrap(from: Self.fixturePairing())
            let transport = MockCFTunnelTransport()
            transport.queuedResults = [.failure(sessionError)]
            let refresher = DeviceTokenRefresher(
                session: Self.tokenRefreshSession(),
                clientInfo: SPLRuntime.clientInfo
            )
            let manager = makeManager(
                transport: transport,
                endpointCache: cache,
                didDeletePairing: didDelete,
                deviceTokenRefresher: refresher,
                jitterRandom: { _ in 1.0 }
            )

            await manager.connect()

            XCTAssertEqual(manager.state, .error(expected), "\(sessionError)")
            XCTAssertFalse(manager.state.asksToPairAgain, "\(sessionError)")
            XCTAssertFalse(didDelete.withLock { $0 }, "\(sessionError)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "\(sessionError)")
            XCTAssertNotNil(manager.reconnectCountdown, "\(sessionError)")
            XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 0, "\(sessionError)")
            manager.cancelReconnect()
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    @MainActor
    func testReconnectAfterOnDisconnect() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let manager = makeManager(transport: transport)

        await manager.connect()
        transport.simulateDisconnect(error: TunnelError.muxTeardown)
        await Self.settle()

        XCTAssertEqual(manager.state, .error(.muxTeardown))
        XCTAssertNotNil(manager.reconnectCountdown)
    }

    @MainActor
    func testReconnectCountBucketTransportClosed() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let manager = makeManager(transport: transport)

        await manager.connect()
        transport.simulateDisconnect(error: TunnelError.muxTeardown)
        let didSchedule = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didSchedule)

        await manager.retryNow()

        Self.assertReconnectBuckets(manager, expected: [.transportClosed: 1])
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testSatisfiedPathPreservesPendingTransportClosedBucket() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)

        await manager.connect()
        transport.simulateDisconnect(error: TunnelError.muxTeardown)
        let didSchedule = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didSchedule)

        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        let didApplyPath = await Self.waitUntil {
            manager.currentPathStatus == .satisfiedWiFi
        }
        XCTAssertTrue(didApplyPath)

        await manager.retryNow()

        Self.assertReconnectBuckets(manager, expected: [.transportClosed: 1])
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testReconnectCountBucketKeepaliveMissed() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let manager = makeManager(transport: transport)

        await manager.connect()
        transport.simulateDisconnect(error: SessionError.directKeepaliveMissed)
        let didSchedule = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didSchedule)

        await manager.retryNow()

        Self.assertReconnectBuckets(manager, expected: [.keepaliveMissed: 1])
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testReconnectCountBucketPathChanged() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)

        await manager.connect()
        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        let didApplyWiFiBaseline = await Self.waitUntil {
            manager.currentPathStatus == .satisfiedWiFi
        }
        XCTAssertTrue(didApplyWiFiBaseline)

        source.trigger(NetworkPathStatus(
            isSatisfied: true,
            isWiFi: false,
            isCellular: true,
            isExpensive: false,
            isConstrained: false
        ))
        let didSchedule = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didSchedule)

        await manager.retryNow()

        Self.assertReconnectBuckets(manager, expected: [.pathChanged: 1])
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testReconnectCountBucketProbeFailed() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            probeSession: session,
            probeInterval: .milliseconds(20),
            probeFailureThreshold: 1,
            degradedInterval: .milliseconds(20),
            jitterRandom: { _ in 1.0 }
        )

        await manager.connect()
        let didSchedule = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }, timeout: .seconds(2))
        XCTAssertTrue(didSchedule)

        TunnelProbeURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data("ok".utf8)
            )
        }
        await manager.retryNow()

        Self.assertReconnectBuckets(manager, expected: [.probeFailed: 1])
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testReconnectCountTotalEqualsSumAcrossMixedSequence() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.suspendConnectUntilDisconnect = true
        let manager = makeManager(
            transport: transport,
            pathMonitor: pathMonitor,
            connectDeadline: .milliseconds(100)
        )

        let timeoutConnectTask = Task { @MainActor in
            await manager.connect()
        }
        let didTimeout = await Self.waitUntil {
            if case .error(.unreachable) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didTimeout)
        await timeoutConnectTask.value

        transport.suspendConnectUntilDisconnect = false
        transport.nextResult = .success(1111)
        await manager.retryNow()
        XCTAssertEqual(manager.state, .connected(localPort: 1111, via: .lan))

        transport.queuedResults = [
            .failure(TunnelError.unreachable),
            .success(2222),
        ]
        transport.simulateDisconnect(error: TunnelError.muxTeardown)
        let didScheduleTransportClosed = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didScheduleTransportClosed)

        await manager.retryNow()
        XCTAssertEqual(manager.state, .error(.unreachable))
        await manager.retryNow()
        XCTAssertEqual(manager.state, .connected(localPort: 2222, via: .lan))

        transport.nextResult = .success(3333)
        transport.simulateDisconnect(error: SessionError.directKeepaliveMissed)
        let didScheduleKeepalive = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didScheduleKeepalive)
        await manager.retryNow()
        XCTAssertEqual(manager.state, .connected(localPort: 3333, via: .lan))

        transport.simulateDisconnect(error: TunnelError.muxTeardown)
        let didScheduleBeforePathRestore = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didScheduleBeforePathRestore)
        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        let didApplyPathRestore = await Self.waitUntil({
            manager.currentPathStatus == .satisfiedWiFi
        }, timeout: .seconds(2))
        XCTAssertTrue(didApplyPathRestore)
        transport.nextResult = .success(4444)
        await manager.retryNow()
        XCTAssertEqual(manager.state, .connected(localPort: 4444, via: .lan))

        Self.assertReconnectBuckets(manager, expected: [
            .transportClosed: 2,
            .keepaliveMissed: 1,
            .connectFailed: 1,
            .watchdogTimeout: 1,
        ])
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testRealCFTunnelTransportSessionFailureForcesManagerReconnect() async {
        let pairing = Self.fixturePairing()
        let fakeSession = FakeTunnelSession()
        let transport = CFTunnelTransport(
            loadPairing: { pairing },
            makeSession: { _ in fakeSession }
        )
        let manager = makeManager(transport: transport, pairing: pairing)

        await manager.connect()
        guard case .connected = manager.state else {
            XCTFail("expected connected state")
            return
        }

        await fakeSession.pushFailed(.transportFailed("pump ended"))

        let didSchedule = await Self.waitUntil {
            if case .error(.unreachable) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didSchedule)
        let fakeConnectCallCount = await fakeSession.connectCallCount
        XCTAssertEqual(fakeConnectCallCount, 1)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testTerminalDuringConnectSchedulesReconnectWithoutPublishingConnected() async {
        let pairing = Self.fixturePairing()
        let fakeSession = FakeTunnelSession(failureDuringConnect: .transportFailed("pump ended during connect"))
        let transport = CFTunnelTransport(
            loadPairing: { pairing },
            makeSession: { _ in fakeSession }
        )
        let manager = makeManager(transport: transport, pairing: pairing)

        await manager.connect()

        if case .connected = manager.state {
            XCTFail("manager must not publish connected after a connect-window terminal")
        }
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNotNil(manager.reconnectCountdown)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testRealTransportUnionAuthFailureIsNonDestructiveAtManagerLevel() async {
        let newToken = Self.makeDeviceToken(jti: "secret-jti-2")
        let didDeletePairing = OSAllocatedUnfairLock(initialState: false)
        let pairing = Self.fixturePairing()
        // why: auth failure reaches the manager through CFTunnelTransport; repeat auth must stay non-destructive.
        let fakeSession = FakeTunnelSession(thrownDuringConnect: SessionError.authRefreshRequired)
        let transport = CFTunnelTransport(
            loadPairing: { pairing },
            makeSession: { _ in fakeSession }
        )
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: pairing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(responseData: Self.tokenRefreshSuccessData(deviceToken: newToken)),
            clientInfo: SPLRuntime.clientInfo
        )
        let manager = makeManager(
            transport: transport,
            endpointCache: cache,
            pairing: pairing,
            didDeletePairing: didDeletePairing,
            deviceTokenRefresher: refresher
        )

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertFalse(didDeletePairing.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(TunnelTokenRefreshURLProtocol.requestURLs().count, 1)
        let fakeConnectCallCount = await fakeSession.connectCallCount
        XCTAssertEqual(fakeConnectCallCount, 2)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testMapTransportErrorInboundFaultUnchanged() {
        let manager = makeManager(transport: MockCFTunnelTransport())

        let inboundClosed = manager.mapTransportError(SessionError.inboundClosed(fault: "streamReset(streamID: 3)"))
        let transportFailed = manager.mapTransportError(SessionError.transportFailed("inbound closed"))

        XCTAssertEqual(inboundClosed, .unreachable)
        XCTAssertEqual(inboundClosed, transportFailed)
        XCTAssertEqual(inboundClosed.userMessage, transportFailed.userMessage)
        XCTAssertEqual(inboundClosed.isRetryable, transportFailed.isRetryable)
    }

    @MainActor
    func testInboundClosedFaultAggregatesBeforeTransportMapping() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let manager = makeManager(transport: transport)

        await manager.connect()
        transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "streamReset(streamID: 3)"))

        let didAggregate = await Self.waitUntil {
            manager.inboundClosedFaultCounts["streamReset(streamID: 3)"] == 1
        }
        XCTAssertTrue(didAggregate)
        XCTAssertEqual(manager.state, .error(.unreachable))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testDirectKeepaliveMissDiagnosticIncludesScopeDirect() async throws {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnosticLog)

        await manager.connect()
        transport.simulateDisconnect(error: SessionError.directKeepaliveMissed)
        let didLog = await Self.waitUntil {
            diagnosticLog.events.contains { event in
                event.message == "forcing reconnect" && (event.detail?.contains("scope=direct") ?? false)
            }
        }
        XCTAssertTrue(didLog)
        let detail = try XCTUnwrap(
            diagnosticLog.events.last { $0.message == "forcing reconnect" }?.detail
        )
        XCTAssertTrue(detail.contains("scope=direct"))
        XCTAssertFalse(detail.contains("scope=relay"))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testRelayKeepaliveMissDiagnosticIncludesScopeRelay() async throws {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnosticLog)

        await manager.connect()
        transport.simulateDisconnect(error: SessionError.relayKeepaliveMissed)
        let didLog = await Self.waitUntil {
            diagnosticLog.events.contains { event in
                event.message == "forcing reconnect" && (event.detail?.contains("scope=relay") ?? false)
            }
        }
        XCTAssertTrue(didLog)
        let detail = try XCTUnwrap(
            diagnosticLog.events.last { $0.message == "forcing reconnect" }?.detail
        )
        XCTAssertTrue(detail.contains("scope=relay"))
        XCTAssertFalse(detail.contains("scope=direct"))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testInboundClosedDiagnosticIncludesFault() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnosticLog)

        await manager.connect()
        transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "someFault"))
        let didLog = await Self.waitUntil {
            diagnosticLog.events.contains { event in
                event.message == "forcing reconnect" && (event.detail?.contains("fault=someFault") ?? false)
            }
        }
        XCTAssertTrue(didLog)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testScheduleReconnectDiagnosticUsesCoarseErrorLabelAndDelayMs() async throws {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            jitterRandom: { _ in 1.0 },
            diagnosticLog: diagnosticLog
        )

        await manager.connect()
        transport.simulateDisconnect(error: SessionError.directKeepaliveMissed)
        let didLog = await Self.waitUntil {
            diagnosticLog.events.contains { $0.message == "scheduling reconnect" }
        }
        XCTAssertTrue(didLog)
        let detail = try XCTUnwrap(
            diagnosticLog.events.last { $0.message == "scheduling reconnect" }?.detail
        )
        let delay = try XCTUnwrap(manager.lastScheduledReconnectDelay)
        let delayMs = Self.milliseconds(for: delay)
        XCTAssertEqual(detail, "delayMs=\(delayMs) error=muxTeardown")
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testNotEntitledGiveUpDiagnosticIncludesExactLimit() async {
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [
            .failure(SessionError.notEntitled),
            .failure(SessionError.notEntitled),
            .failure(SessionError.notEntitled),
        ]
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            jitterRandom: { _ in 1.0 },
            diagnosticLog: diagnosticLog
        )

        await manager.connect()
        manager.cancelReconnect()
        await manager.connect()
        manager.cancelReconnect()
        await manager.connect()

        let didLog = await Self.waitUntil {
            diagnosticLog.events.contains { $0.message == "relay not entitled repeated" }
        }
        XCTAssertTrue(didLog)
        XCTAssertEqual(
            diagnosticLog.events.last { $0.message == "relay not entitled repeated" }?.detail,
            "consecutiveNotEntitled=3 limit=3"
        )
        XCTAssertNil(manager.reconnectCountdown)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testDisconnectClearsInboundClosedFaultsAndRecentReconnects() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnosticLog)

        await manager.connect()
        transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "someFault"))
        let didAggregate = await Self.waitUntil {
            manager.inboundClosedFaultCounts["someFault"] == 1
        }
        XCTAssertTrue(didAggregate)
        await manager.retryNow()
        XCTAssertEqual(manager.reconnectCountLastFiveMinutes(), 1)

        await manager.disconnect(reason: .backgroundDrain)
        XCTAssertTrue(manager.inboundClosedFaultCounts.isEmpty)
        XCTAssertEqual(manager.reconnectCountLastFiveMinutes(), 0)
        XCTAssertTrue(diagnosticLog.snapshot(tunnel: manager).contains("tunnel reconnects (last 5m): 0"))
    }

    @MainActor
    func testSnapshotLastFiveMinuteReconnectCountMatchesScriptedReconnects() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnosticLog)

        await manager.connect()
        transport.simulateDisconnect(error: SessionError.directKeepaliveMissed)
        let didSchedule = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didSchedule)
        await manager.retryNow()
        transport.simulateDisconnect(error: SessionError.directKeepaliveMissed)
        let didScheduleAgain = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didScheduleAgain)
        await manager.retryNow()

        XCTAssertEqual(manager.reconnectCountLastFiveMinutes(), 2)
        XCTAssertTrue(diagnosticLog.snapshot(tunnel: manager).contains("tunnel reconnects (last 5m): 2"))

        await manager.disconnect(reason: .backgroundDrain)
        XCTAssertEqual(manager.reconnectCountLastFiveMinutes(), 0)
        XCTAssertTrue(diagnosticLog.snapshot(tunnel: manager).contains("tunnel reconnects (last 5m): 0"))
    }

    @MainActor
    func testConnectingWatchdogDisconnectsWhileStillConnecting() async {
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            connectDeadline: .milliseconds(200),
            diagnosticLog: diagnosticLog
        )
        var wasConnectingAtDisconnect = false
        transport.onDisconnectInvoked = {
            if case .connecting = manager.state {
                wasConnectingAtDisconnect = true
            }
        }

        let connectTask = Task { @MainActor in
            await manager.connect()
        }
        let didTimeout = await Self.waitUntil {
            if case .error(.unreachable) = manager.state {
                return true
            }
            return false
        }
        guard didTimeout else {
            connectTask.cancel()
            await manager.disconnect(reason: .backgroundDrain)
            XCTFail("watchdog did not time out")
            return
        }
        await connectTask.value
        await Self.settle()

        XCTAssertTrue(wasConnectingAtDisconnect)
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNotNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertNil(transport.returnedPort)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testConnectingWatchdogTimeoutIsIdempotentAfterSuspendedConnectThrows() async {
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            connectDeadline: .milliseconds(200),
            diagnosticLog: diagnosticLog
        )

        let connectTask = Task { @MainActor in
            await manager.connect()
        }
        let didTimeout = await Self.waitUntil {
            if case .error(.unreachable) = manager.state {
                return true
            }
            return false
        }
        guard didTimeout else {
            connectTask.cancel()
            await manager.disconnect(reason: .backgroundDrain)
            XCTFail("watchdog did not time out")
            return
        }
        await connectTask.value
        await Self.settle()

        let timeoutEvents = diagnosticLog.events.filter {
            $0.category == .tunnel && $0.severity == .warning && $0.message == "connection timed out"
        }
        let connectionFailedEvents = diagnosticLog.events.filter {
            $0.category == .tunnel && $0.message == "connection failed"
        }
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNotNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertEqual(timeoutEvents.count, 1)
        XCTAssertEqual(connectionFailedEvents.count, 0)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testFastSuccessfulConnectCancelsWatchdog() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .success(6060)
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            connectDeadline: .milliseconds(200),
            diagnosticLog: diagnosticLog
        )

        await manager.connect()
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        XCTAssertEqual(manager.state, .connected(localPort: 6060, via: .lan))
        XCTAssertEqual(transport.disconnectCallCount, 0)
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.returnedPort, 6060)
        XCTAssertFalse(diagnosticLog.events.contains { $0.message == "connection timed out" })
    }

    @MainActor
    func testAwaitingBrokerDisarmsConnectWatchdogAndCanLaterConnect() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(
            transport: transport,
            connectDeadline: .milliseconds(100)
        )

        let connectTask = Task { @MainActor in
            await manager.connect()
        }
        let didEnterWait = await Self.waitUntil {
            manager.state == .waitingForHome
        }
        XCTAssertTrue(didEnterWait)
        try? await Task.sleep(for: .milliseconds(180))
        await Self.settle()

        XCTAssertEqual(manager.state, .waitingForHome)
        XCTAssertEqual(transport.disconnectCallCount, 0)

        transport.completeSuspendedConnect(port: 4242)
        await connectTask.value

        XCTAssertEqual(manager.state, .connected(localPort: 4242, via: .remote))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testAwaitingBrokerCadenceReracesWithoutBackoff() async {
        let clock = FakeTunnelClock()
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(
            transport: transport,
            connectDeadline: .seconds(1),
            clock: clock
        )

        let connectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)
        await Self.settle()
        await clock.advance(by: .seconds(30))
        let didRerace = await Self.waitUntil {
            manager.state == .waitingForHome && transport.connectCallCount == 2
        }
        XCTAssertTrue(didRerace)

        XCTAssertEqual(manager.state, .waitingForHome)
        XCTAssertNil(manager.reconnectCountdown)
        await manager.disconnect(reason: .backgroundDrain)
        await connectTask.value
    }

    @MainActor
    func testAwaitingBrokerDropRoutesToBackoffReconnect() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(
            transport: transport,
            connectDeadline: .seconds(1),
            jitterRandom: { _ in 1.0 }
        )

        let connectTask = Task { @MainActor in
            await manager.connect()
        }
        let didEnterWait = await Self.waitUntil {
            manager.state == .waitingForHome
        }
        XCTAssertTrue(didEnterWait)

        transport.failSuspendedConnect(error: SessionError.tlsFailed("relay closed"))
        await connectTask.value

        XCTAssertEqual(manager.state, .error(.tlsHandshakeFailed))
        XCTAssertNotNil(manager.reconnectCountdown)
        XCTAssertNotEqual(manager.reconnectCountdown, 60)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testReconnectBackoffUsesPackageTableAndDisplayRounding() async {
        let scaledTransport = MockCFTunnelTransport()
        scaledTransport.queuedResults = Array(repeating: .failure(TunnelError.unreachable), count: 5)
        let scaledManager = makeManager(
            transport: scaledTransport,
            jitterRandom: { range in range.lowerBound }
        )
        var scaledDelays: [Duration] = []
        var scaledCountdowns: [Int] = []

        for _ in 0..<5 {
            await scaledManager.connect()
            scaledDelays.append(scaledManager.lastScheduledReconnectDelay ?? .zero)
            scaledCountdowns.append(scaledManager.reconnectCountdown ?? 0)
            scaledManager.cancelReconnect()
        }

        XCTAssertEqual(scaledDelays, [
            .milliseconds(750),
            .milliseconds(3_750),
            .milliseconds(7_500),
            .milliseconds(22_500),
            .milliseconds(22_500),
        ])
        XCTAssertEqual(scaledCountdowns, [1, 4, 8, 23, 23])

        let unscaledTransport = MockCFTunnelTransport()
        unscaledTransport.queuedResults = Array(repeating: .failure(TunnelError.unreachable), count: 5)
        let unscaledManager = makeManager(
            transport: unscaledTransport,
            jitterRandom: { _ in 1.0 }
        )
        var unscaledDelays: [Duration] = []
        var unscaledCountdowns: [Int] = []

        for _ in 0..<5 {
            await unscaledManager.connect()
            unscaledDelays.append(unscaledManager.lastScheduledReconnectDelay ?? .zero)
            unscaledCountdowns.append(unscaledManager.reconnectCountdown ?? 0)
            unscaledManager.cancelReconnect()
        }

        XCTAssertEqual(unscaledDelays, [
            .seconds(1),
            .seconds(5),
            .seconds(10),
            .seconds(30),
            .seconds(30),
        ])
        XCTAssertEqual(unscaledCountdowns, [1, 5, 10, 30, 30])
    }

    @MainActor
    func testWaitingForHomePathBucketChangeRedrivesAndConnects() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)
        var connectCountsAtDisconnect: [Int] = []
        transport.onDisconnectInvoked = {
            connectCountsAtDisconnect.append(transport.connectCallCount)
        }

        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        let didApplyBaseline = await Self.waitUntil {
            manager.currentPathStatus == .satisfiedWiFi
        }
        XCTAssertTrue(didApplyBaseline)
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        source.trigger(.satisfiedCellular)
        let didDisconnectFirst = await Self.waitUntil {
            transport.disconnectCallCount >= 1 && connectCountsAtDisconnect.first == 1
        }
        XCTAssertTrue(didDisconnectFirst)
        let didStartFreshConnect = await Self.waitUntil {
            transport.connectCallCount == 2
        }
        XCTAssertTrue(didStartFreshConnect)

        transport.completeSuspendedConnect(port: 5151)
        await firstConnectTask.value
        let didConnect = await Self.waitUntil {
            manager.state == .connected(localPort: 5151, via: .remote)
        }

        XCTAssertTrue(didConnect)
        XCTAssertEqual(manager.state, .connected(localPort: 5151, via: .remote))
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testWaitingForHomeReturnToSatisfiedPathRedrives() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)
        var connectCountsAtDisconnect: [Int] = []
        transport.onDisconnectInvoked = {
            connectCountsAtDisconnect.append(transport.connectCallCount)
        }

        manager.startNetworkMonitoring()
        source.trigger(.unsatisfiedWiFi)
        let didApplyUnsatisfiedBaseline = await Self.waitUntil {
            manager.currentPathStatus == .unsatisfiedWiFi
        }
        XCTAssertTrue(didApplyUnsatisfiedBaseline)
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        source.trigger(.satisfiedWiFi)
        let didDisconnectFirst = await Self.waitUntil {
            transport.disconnectCallCount >= 1 && connectCountsAtDisconnect.first == 1
        }
        XCTAssertTrue(didDisconnectFirst)
        let didStartFreshConnect = await Self.waitUntil {
            transport.connectCallCount == 2
        }
        XCTAssertTrue(didStartFreshConnect)

        transport.completeSuspendedConnect(port: 5252)
        await firstConnectTask.value
        let didConnect = await Self.waitUntil {
            manager.state == .connected(localPort: 5252, via: .remote)
        }

        XCTAssertTrue(didConnect)
        XCTAssertEqual(manager.state, .connected(localPort: 5252, via: .remote))
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testWaitingForHomeForegroundRedrivesAndConnects() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport)
        var connectCountsAtDisconnect: [Int] = []
        transport.onDisconnectInvoked = {
            connectCountsAtDisconnect.append(transport.connectCallCount)
        }
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        let redriveTask = Task { @MainActor in
            await manager.redriveFromWaitingForHome(reason: .foreground)
        }
        let didDisconnectFirst = await Self.waitUntil {
            transport.disconnectCallCount >= 1 && connectCountsAtDisconnect.first == 1
        }
        XCTAssertTrue(didDisconnectFirst)
        let didStartFreshConnect = await Self.waitUntil {
            transport.connectCallCount == 2
        }
        XCTAssertTrue(didStartFreshConnect)

        transport.completeSuspendedConnect(port: 5353)
        await redriveTask.value
        await firstConnectTask.value

        XCTAssertEqual(manager.state, .connected(localPort: 5353, via: .remote))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testWaitingForHomeSameSatisfiedBucketPathDoesNotRedrive() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)

        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        let didApplyBaseline = await Self.waitUntil {
            manager.currentPathStatus == .satisfiedWiFi
        }
        XCTAssertTrue(didApplyBaseline)
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        source.trigger(NetworkPathStatus(
            isSatisfied: true,
            isWiFi: true,
            isCellular: false,
            isExpensive: true,
            isConstrained: true
        ))
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(transport.disconnectCallCount, 0)
        XCTAssertEqual(manager.state, .waitingForHome)
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
        await firstConnectTask.value
    }

    @MainActor
    func testConcurrentWaitingRedrivesStartAtMostOneFreshConnect() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport)
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        transport.emitAwaitingBrokerBeforeResult = false
        transport.suspendAfterAwaitingBroker = false
        transport.connectDelay = .milliseconds(120)
        transport.nextResult = .success(5454)

        let firstRedriveTask = Task { @MainActor in
            await manager.redriveFromWaitingForHome(reason: .foreground)
        }
        let secondRedriveTask = Task { @MainActor in
            await manager.redriveFromWaitingForHome(reason: .foreground)
        }

        await firstRedriveTask.value
        await secondRedriveTask.value
        await firstConnectTask.value

        XCTAssertLessThanOrEqual(transport.connectCallCount, 2)
        XCTAssertEqual(manager.state, .connected(localPort: 5454, via: .remote))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testWaitingRedriveContinuesCadenceWhenFreshAttemptAwaitsBroker() async {
        let clock = FakeTunnelClock()
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(
            transport: transport,
            clock: clock
        )
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        let redriveTask = Task { @MainActor in
            await manager.redriveFromWaitingForHome(reason: .foreground)
        }
        let didStartFreshConnect = await Self.waitUntil {
            transport.connectCallCount == 2 && manager.state == .waitingForHome
        }
        XCTAssertTrue(didStartFreshConnect)
        let didArmFreshCadence = await Self.waitUntil {
            clock.pendingSleeperCount >= 2
        }
        XCTAssertTrue(didArmFreshCadence)
        await clock.advance(by: .seconds(30))
        let didReraceAgain = await Self.waitUntil {
            transport.connectCallCount == 3 && manager.state == .waitingForHome
        }
        guard didReraceAgain else {
            await manager.disconnect(reason: .backgroundDrain)
            await redriveTask.value
            await firstConnectTask.value
            XCTFail("fresh broker wait did not re-arm cadence")
            return
        }

        await redriveTask.value
        await firstConnectTask.value
        XCTAssertEqual(manager.reconnectCount, 0)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testWaitingRedriveFastFailureSchedulesReconnect() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(
            transport: transport,
            jitterRandom: { _ in 1.0 }
        )
        var connectCountsAtDisconnect: [Int] = []
        transport.onDisconnectInvoked = {
            connectCountsAtDisconnect.append(transport.connectCallCount)
        }
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        let redriveTask = Task { @MainActor in
            await manager.redriveFromWaitingForHome(reason: .foreground)
        }
        let didStartFreshConnect = await Self.waitUntil {
            transport.connectCallCount == 2
        }
        XCTAssertTrue(didStartFreshConnect)

        transport.failSuspendedConnect(error: TunnelError.unreachable)
        await redriveTask.value
        await firstConnectTask.value

        XCTAssertEqual(connectCountsAtDisconnect.first, 1)
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNotNil(manager.reconnectCountdown)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testWaitingRedriveDoesNotIncrementReconnectBuckets() async {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = makeManager(transport: transport)
        let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

        let redriveTask = Task { @MainActor in
            await manager.redriveFromWaitingForHome(reason: .foreground)
        }
        let didStartFreshConnect = await Self.waitUntil {
            transport.connectCallCount == 2
        }
        XCTAssertTrue(didStartFreshConnect)

        transport.completeSuspendedConnect(port: 5555)
        await redriveTask.value
        await firstConnectTask.value

        XCTAssertEqual(manager.state, .connected(localPort: 5555, via: .remote))
        Self.assertReconnectBuckets(manager, expected: [:])
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testWaitingRedriveLogsTriggerDiagnostic() async {
        do {
            let transport = MockCFTunnelTransport()
            transport.emitAwaitingBrokerBeforeResult = true
            transport.suspendAfterAwaitingBroker = true
            let diagnosticLog = DiagnosticLog()
            let manager = makeManager(transport: transport, diagnosticLog: diagnosticLog)
            let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

            let redriveTask = Task { @MainActor in
                await manager.redriveFromWaitingForHome(reason: .foreground)
            }
            let didStartFreshConnect = await Self.waitUntil {
                transport.connectCallCount == 2
            }
            XCTAssertTrue(didStartFreshConnect)
            transport.completeSuspendedConnect(port: 5656)
            await redriveTask.value
            await firstConnectTask.value

            XCTAssertTrue(diagnosticLog.events.contains {
                $0.category == .tunnel && $0.message == "re-dialing" && $0.detail == "foreground"
            })
            await manager.disconnect(reason: .backgroundDrain)
        }

        do {
            let source = MockPathSource()
            let pathMonitor = PathMonitor(source: source)
            let transport = MockCFTunnelTransport()
            transport.emitAwaitingBrokerBeforeResult = true
            transport.suspendAfterAwaitingBroker = true
            let diagnosticLog = DiagnosticLog()
            let manager = makeManager(
                transport: transport,
                pathMonitor: pathMonitor,
                diagnosticLog: diagnosticLog
            )

            manager.startNetworkMonitoring()
            source.trigger(.satisfiedWiFi)
            let didApplyBaseline = await Self.waitUntil {
                manager.currentPathStatus == .satisfiedWiFi
            }
            XCTAssertTrue(didApplyBaseline)
            let firstConnectTask = await Self.startAwaitingBrokerConnect(manager: manager, transport: transport)

            source.trigger(.satisfiedCellular)
            let didStartFreshConnect = await Self.waitUntil {
                transport.connectCallCount == 2
            }
            XCTAssertTrue(didStartFreshConnect)
            transport.completeSuspendedConnect(port: 5757)
            await firstConnectTask.value
            let didConnect = await Self.waitUntil {
                manager.state == .connected(localPort: 5757, via: .remote)
            }
            XCTAssertTrue(didConnect)

            XCTAssertTrue(diagnosticLog.events.contains {
                $0.category == .tunnel && $0.message == "re-dialing" && $0.detail == "network changed"
            })
            manager.stopNetworkMonitoring()
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    @MainActor
    func testSuccessfulConnectLogsSinglePrepareCandidatesCompletion() async {
        let transport = MockCFTunnelTransport()
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnosticLog)

        await manager.connect()
        await Self.settle()

        let expectedCountDetail = TunnelManager.candidateCountDetail(transport.capturedCandidates.count)
        let prepareDonePattern = #"^stage: prepareCandidates done \([0-9]+\.[0-9]s\) \("# + expectedCountDetail + #"\)$"#
        let prepareDoneEvents = diagnosticLog.events.filter {
            $0.category == .tunnel && $0.message.range(of: prepareDonePattern, options: .regularExpression) != nil
        }
        let raceStartedEvents = diagnosticLog.events.filter {
            $0.category == .tunnel && $0.message == "stage: raceCandidates started"
        }
        let raceDoneEvents = diagnosticLog.events.filter {
            $0.category == .tunnel && $0.message.hasPrefix("stage: raceCandidates done")
        }
        XCTAssertEqual(prepareDoneEvents.count, 1)
        XCTAssertFalse(raceStartedEvents.isEmpty)
        XCTAssertFalse(raceDoneEvents.isEmpty)
    }

    @MainActor
    func testLoopbackStageStartLogsPortAndDropsLegacyReadyLine() async {
        let expectedPort = 54321
        let transport = MockCFTunnelTransport()
        transport.nextResult = .success(expectedPort)
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, diagnosticLog: diagnosticLog)

        await manager.connect()
        await Self.settle()

        let loopbackStartedEvents = diagnosticLog.events.filter {
            $0.category == .tunnel && $0.message == "stage: loopback started (port \(expectedPort))"
        }
        XCTAssertEqual(loopbackStartedEvents.count, 1)
        XCTAssertFalse(diagnosticLog.events.contains { $0.message.contains("loopback ready on port") })
    }

    @MainActor
    func testCandidateCountDetailPluralizesAtBoundaries() {
        // 0 is unreachable in production because candidateList throws .unreachable on an empty merge.
        XCTAssertEqual(TunnelManager.candidateCountDetail(0), "0 candidates")
        XCTAssertEqual(TunnelManager.candidateCountDetail(1), "1 candidate")
        XCTAssertEqual(TunnelManager.candidateCountDetail(2), "2 candidates")
    }

    @MainActor
    func testFailedCandidatePreparationLogsWarningStage() async {
        let transport = MockCFTunnelTransport()
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, pairing: nil, diagnosticLog: diagnosticLog)

        await manager.connect()
        await Self.settle()

        let failedPrepareEvents = diagnosticLog.events.filter {
            $0.category == .tunnel &&
            $0.severity == .warning &&
            $0.message == "stage: prepareCandidates failed"
        }
        XCTAssertEqual(failedPrepareEvents.count, 1)
        XCTAssertFalse(diagnosticLog.events.contains {
            $0.message.hasPrefix("stage: prepareCandidates done")
        })
    }

    @MainActor
    func testConnectingWatchdogLogsTimeoutWarningDiagnostic() async {
        let transport = MockCFTunnelTransport()
        transport.suspendConnectUntilDisconnect = true
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            connectDeadline: .milliseconds(200),
            diagnosticLog: diagnosticLog
        )

        let connectTask = Task { @MainActor in
            await manager.connect()
        }
        let didTimeout = await Self.waitUntil {
            if case .error(.unreachable) = manager.state {
                return true
            }
            return false
        }
        guard didTimeout else {
            connectTask.cancel()
            await manager.disconnect(reason: .backgroundDrain)
            XCTFail("watchdog did not time out")
            return
        }
        await connectTask.value
        await Self.settle()

        let timeoutEvents = diagnosticLog.events.filter {
            $0.category == .tunnel && $0.severity == .warning && $0.message == "connection timed out"
        }
        XCTAssertEqual(timeoutEvents.count, 1)
        XCTAssertNil(timeoutEvents.first?.detail)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testPathInterfaceFlipWhileConnectedForcesReconnect() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)

        await manager.connect()
        XCTAssertEqual(transport.connectCallCount, 1)

        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        let didApplyWiFiBaseline = await Self.waitUntil {
            manager.currentPathStatus == .satisfiedWiFi
        }

        XCTAssertTrue(didApplyWiFiBaseline)
        XCTAssertEqual(transport.disconnectCallCount, 0)
        XCTAssertEqual(transport.connectCallCount, 1)

        source.trigger(NetworkPathStatus(
            isSatisfied: true,
            isWiFi: false,
            isCellular: true,
            isExpensive: true,
            isConstrained: false
        ))
        let didForceReconnect = await Self.waitUntil {
            transport.disconnectCallCount == 1 && manager.reconnectCountdown != nil
        }

        XCTAssertTrue(didForceReconnect)
        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(manager.isNetworkSatisfied, true)
        XCTAssertEqual(manager.currentInterfaceIsWiFi, false)
        XCTAssertEqual(manager.currentPathStatus?.isCellular, true)
        XCTAssertEqual(manager.currentPathStatus?.isExpensive, true)
        XCTAssertNotNil(manager.reconnectCountdown)

        source.trigger(NetworkPathStatus(
            isSatisfied: true,
            isWiFi: false,
            isCellular: true,
            isExpensive: false,
            isConstrained: false
        ))
        try? await Task.sleep(for: .milliseconds(80))
        await Self.settle()
        XCTAssertEqual(transport.disconnectCallCount, 1)

        await manager.retryNow()
        XCTAssertEqual(transport.connectCallCount, 2)
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testSameBucketPathChangeWhileConnectedRecordsFactsWithoutFreshRace() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)

        await manager.connect()
        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        // Clear PathMonitor's 200ms debounce so the baseline bucket is established.
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        source.trigger(NetworkPathStatus(
            isSatisfied: true,
            isWiFi: true,
            isCellular: false,
            isExpensive: true,
            isConstrained: true
        ))
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        XCTAssertEqual(transport.disconnectCallCount, 0)
        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(manager.isNetworkSatisfied, true)
        XCTAssertEqual(manager.currentInterfaceIsWiFi, true)
        XCTAssertEqual(manager.currentPathStatus?.isExpensive, true)
        XCTAssertNil(manager.reconnectCountdown)
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testSatisfiedPathSchedulesReconnectFromRetryableError() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)
        manager.state = .error(.unreachable)

        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        XCTAssertNotNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.connectCallCount, 0)

        await manager.retryNow()

        Self.assertReconnectBuckets(manager, expected: [.pathRestore: 1])
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testPathUpdatesWhileRetryIsArmedDoNotAdvanceBackoff() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            pathMonitor: pathMonitor,
            jitterRandom: { range in range.upperBound },
            diagnosticLog: diagnosticLog
        )
        manager.state = .error(.unreachable)
        let schedules = { diagnosticLog.events.filter { $0.message == "scheduling reconnect" }.count }

        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        let didSchedule = await Self.waitUntil { schedules() == 1 }
        XCTAssertTrue(didSchedule)
        XCTAssertEqual(manager.lastScheduledReconnectDelay, .milliseconds(1_250))

        // The same path reported again is not a failed attempt: the armed retry stands.
        source.trigger(.satisfiedWiFi)
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()
        XCTAssertEqual(schedules(), 1)
        XCTAssertEqual(manager.lastScheduledReconnectDelay, .milliseconds(1_250))

        // A real path change re-arms, on the delay already earned rather than the next step.
        source.trigger(.satisfiedCellular)
        let didRearm = await Self.waitUntil { schedules() == 2 }
        XCTAssertTrue(didRearm)
        XCTAssertEqual(manager.lastScheduledReconnectDelay, .milliseconds(1_250))
        XCTAssertEqual(transport.connectCallCount, 0)

        manager.cancelReconnect()
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testSatisfiedPathSchedulesReconnectFromDisconnected() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)

        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        XCTAssertNotNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.connectCallCount, 0)
    }

    @MainActor
    func testUnsatisfiedPathDoesNotScheduleReconnect() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor)
        manager.state = .error(.unreachable)

        manager.startNetworkMonitoring()
        source.trigger(.unsatisfiedCellular)
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.connectCallCount, 0)
        XCTAssertEqual(manager.isNetworkSatisfied, false)
    }

    @MainActor
    func testProbeConnectionMarksNotAliveOnNon2xx() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/app/network/api/status")
            XCTAssertEqual(request.url?.port, 8080)
            return (
                HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!,
                Data("not ready".utf8)
            )
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, probeSession: session)
        manager.forceConnected(port: 8080, via: .lan)
        manager.lastHeardAt = nil

        let result = await manager.probeConnection()

        XCTAssertEqual(result?.alive, false)
        XCTAssertNil(manager.lastHeardAt)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 1)
    }

    @MainActor
    func testProbeConnectionMarksAliveOn2xx() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/app/network/api/status")
            XCTAssertEqual(request.url?.port, 8080)
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data("ok".utf8)
            )
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, probeSession: session)
        manager.forceConnected(port: 8080, via: .lan)
        manager.lastHeardAt = nil

        let result = await manager.probeConnection()

        XCTAssertEqual(result?.alive, true)
        XCTAssertNotNil(manager.lastHeardAt)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 1)
    }

    @MainActor
    func testProbeConnectionMarksNotReachableOnTransportFailure() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, probeSession: session)
        manager.forceConnected(port: 8080, via: .lan)
        manager.lastHeardAt = nil

        let result = await manager.probeConnection()

        XCTAssertEqual(result?.alive, false)
        XCTAssertNil(manager.lastHeardAt)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 1)
    }

    @MainActor
    func testBusyProbeWaitsForReplyBeforeDrainingOrClaimingRefresh() async throws {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let clock = FakeTunnelClock()
        let manager = makeManager(
            transport: transport, clock: clock, probeSession: session, activeLocalTransferCountProvider: { 1 }
        )
        manager.forceConnected(port: 8080, via: .lan)
        manager.lastHeardAt = nil
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        TunnelProbeURLProtocol.asyncHandler = { request in
            if request.timeoutInterval == 6 {
                clock.elapse(by: .seconds(6))
                throw URLError(.timedOut)
            }
            XCTAssertEqual(request.timeoutInterval, 24, accuracy: 0.01)
            if TunnelProbeURLProtocol.capturedRequests.count == 2 {
                await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        var drains = 0
        let foreground = Task { @MainActor in
            await SolstoneSwiftApp.revalidateThenRequestDrain(tunnelManager: manager) { drains += 1 }
        }
        let waiting = await Self.waitUntil({ gate.withLock { $0 != nil } }, timeout: .seconds(3))
        XCTAssertTrue(waiting)
        XCTAssertEqual(drains, 0)
        XCTAssertNil(manager.lastHeardAt)
        gate.withLock { $0 }?.resume()
        await foreground.value
        XCTAssertEqual(drains, 1)
        XCTAssertNotNil(manager.lastHeardAt)
        var claimed = false
        let refreshed = await manager.connectForSourceRefresh { claimed = true }
        XCTAssertTrue(refreshed)
        XCTAssertFalse(claimed)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 4)
        XCTAssertEqual(transport.disconnectCallCount, 0)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testBusyProbeStopsRetryingAfterTheSharedDeadline() async {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let clock = FakeTunnelClock()
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport, clock: clock, probeSession: session, activeLocalTransferCountProvider: { 1 }
        )
        manager.forceConnected(port: 8080, via: .lan)
        manager.lastHeardAt = nil
        TunnelProbeURLProtocol.handler = { request in
            clock.elapse(by: .seconds(request.timeoutInterval))
            throw URLError(.timedOut)
        }
        let verified = await manager.revalidateConnectedTunnelForForeground()
        XCTAssertFalse(verified)
        XCTAssertNil(manager.lastHeardAt)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.map(\.timeoutInterval), [6, 24])
        XCTAssertEqual(transport.disconnectCallCount, 1)
        manager.cancelReconnect()
    }

    @MainActor
    func testBusyProbeTimeoutAfterANewerAnswerDoesNotDisconnect() async {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport, probeSession: session, activeLocalTransferCountProvider: { 1 }
        )
        manager.forceConnected(port: 8080, via: .lan)
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        TunnelProbeURLProtocol.asyncHandler = { request in
            if TunnelProbeURLProtocol.capturedRequests.count == 1 {
                await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
                throw URLError(.timedOut)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let foreground = Task { await manager.revalidateConnectedTunnelForForeground() }
        let waiting = await Self.waitUntil({ gate.withLock { $0 != nil } }, timeout: .seconds(3))
        XCTAssertTrue(waiting)
        let newer = await manager.probeConnection()
        XCTAssertEqual(newer?.alive, true)
        let heard = manager.lastHeardAt
        gate.withLock { $0 }?.resume()
        let verified = await foreground.value
        XCTAssertTrue(verified)
        XCTAssertEqual(manager.lastHeardAt, heard)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 2)
        XCTAssertEqual(transport.disconnectCallCount, 0)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testBusyProbeEarlierCheckOwnsDeadlineEvenWhenItTimesOutLast() async {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let clock = FakeTunnelClock()
        let manager = makeManager(
            transport: MockCFTunnelTransport(), clock: clock, probeSession: session,
            activeLocalTransferCountProvider: { 1 }
        )
        manager.forceConnected(port: 8080, via: .lan)
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        TunnelProbeURLProtocol.asyncHandler = { request in
            if TunnelProbeURLProtocol.capturedRequests.count == 1 {
                await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
            } else {
                clock.elapse(by: .seconds(request.timeoutInterval))
            }
            throw URLError(.timedOut)
        }
        let earlier = Task { await manager.probeConnection(automatic: true) }
        let waiting = await Self.waitUntil({ gate.withLock { $0 != nil } }, timeout: .seconds(3))
        XCTAssertTrue(waiting)
        clock.elapse(by: .seconds(2))
        let later = await manager.probeConnection(automatic: true)
        gate.withLock { $0 }?.resume()
        let first = await earlier.value
        XCTAssertEqual(first?.alive, false)
        XCTAssertEqual(later?.alive, false)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.map(\.timeoutInterval), [6, 6, 22])
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testHeldInboundSnapshotCannotRenewOldOrReplacedConnection() async {
        enum Change { case suspended, cancelled, replaced }
        for change in [Change.suspended, .cancelled, .replaced] {
            TunnelProbeURLProtocol.reset()
            let session = Self.probeSession()
            defer {
                session.invalidateAndCancel()
                TunnelProbeURLProtocol.reset()
            }
            let transport = MockCFTunnelTransport()
            transport.inboundActivitySnapshots = [1, 2]
            let clock = FakeTunnelClock()
            var evaluations = 0
            let manager = makeManager(
                transport: transport, clock: clock, probeSession: session,
                probeInterval: .milliseconds(30), degradedInterval: .seconds(30),
                activeLocalTransferCountProvider: {
                    evaluations += 1
                    return 0
                }
            )
            TunnelProbeURLProtocol.handler = { _ in throw URLError(.cannotConnectToHost) }
            var held: CheckedContinuation<Void, Never>?
            transport.beforeInboundSnapshot = { [weak transport] in
                if transport?.inboundActivitySnapshots.count == 1 {
                    await withCheckedContinuation { held = $0 }
                }
            }
            await manager.connect()
            let waiting = await Self.waitUntil({ held != nil }, timeout: .seconds(3))
            XCTAssertTrue(waiting)
            transport.beforeInboundSnapshot = nil
            switch change {
            case .suspended: clock.elapse(by: .seconds(12))
            case .cancelled:
                manager.receiveScenePhase(.background)
                manager.receiveScenePhase(.active)
            case .replaced: manager.forceConnected(port: 8080, via: .lan)
            }
            manager.lastHeardAt = nil
            let before = evaluations
            held?.resume()
            let returned = await Self.waitUntil({ transport.inboundActivitySnapshots.isEmpty }, timeout: .seconds(3))
            XCTAssertTrue(returned)
            XCTAssertNil(manager.lastHeardAt)
            if change == .suspended {
                XCTAssertEqual(evaluations, before + 1)
            } else if change == .replaced {
                XCTAssertEqual(evaluations, before)
            }
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    @MainActor
    func testBusyPeriodicProbeRetriesThenStillDetectsSilence() async {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport, probeSession: session, probeInterval: .milliseconds(30),
            probeFailureThreshold: 1, activeLocalTransferCountProvider: { 1 }
        )
        TunnelProbeURLProtocol.handler = { request in
            if TunnelProbeURLProtocol.capturedRequests.count == 2, request.timeoutInterval > 6 {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
            }
            throw URLError(.timedOut)
        }
        await manager.connect()
        let disconnected = await Self.waitUntil({ transport.disconnectCallCount > 0 }, timeout: .seconds(3))
        XCTAssertTrue(disconnected)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 4)
        manager.cancelReconnect()
    }

    @MainActor
    func testBusyChecksShareOneAllowanceAndManualMeasurementDoesNotRetry() async {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let clock = FakeTunnelClock()
        let manager = makeManager(
            transport: MockCFTunnelTransport(), clock: clock, probeSession: session,
            activeLocalTransferCountProvider: { 1 }
        )
        manager.forceConnected(port: 8080, via: .lan)
        manager.lastHeardAt = nil
        TunnelProbeURLProtocol.handler = { request in
            clock.elapse(by: .seconds(6))
            throw URLError(.timedOut)
        }
        for automatic in [false, true, true, true] {
            let result = await manager.probeConnection(automatic: automatic)
            XCTAssertEqual(result?.alive, false)
        }
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.map(\.timeoutInterval), [6, 6, 24, 6, 12, 6])
        XCTAssertNil(manager.lastHeardAt)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testBusyCheckDoesNotRetryAnHTTPFailureOrAfterUploadEndsDuringPortCheck() async {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        var transfers = 1
        let manager = makeManager(
            transport: transport, probeSession: session, activeLocalTransferCountProvider: { transfers }
        )
        manager.forceConnected(port: 8080, via: .lan)
        manager.lastHeardAt = nil
        TunnelProbeURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
        }
        let refused = await manager.probeConnection(automatic: true)
        XCTAssertEqual(refused?.alive, false)
        XCTAssertNil(manager.lastHeardAt)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 1)

        manager.receiveScenePhase(.background)
        var held: CheckedContinuation<Bool, Never>?
        transport.servesPort = { _ in
            if TunnelProbeURLProtocol.capturedRequests.count == 1 { return true }
            return await withCheckedContinuation { held = $0 }
        }
        TunnelProbeURLProtocol.handler = { _ in throw URLError(.timedOut) }
        let check = Task { await manager.probeConnection(automatic: true) }
        let waiting = await Self.waitUntil({ held != nil }, timeout: .seconds(3))
        XCTAssertTrue(waiting)
        transfers = 0
        held?.resume(returning: true)
        let result = await check.value
        XCTAssertEqual(result?.alive, false)
        XCTAssertNil(manager.lastHeardAt)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 2)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testBusyProbeRechecksPortBeforeRetryingInBackground() async {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport, probeSession: session, activeLocalTransferCountProvider: { 1 }
        )
        manager.forceConnected(port: 8080, via: .lan)
        manager.receiveScenePhase(.background)
        transport.servesPort = { _ in TunnelProbeURLProtocol.capturedRequests.isEmpty }
        TunnelProbeURLProtocol.handler = { _ in throw URLError(.timedOut) }
        let result = await manager.probeConnection(automatic: true)
        XCTAssertEqual(result?.alive, false)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 1)
        XCTAssertEqual(transport.portChecks, [8080, 8080, 8080])
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testStandingLineStaysConnectedAfterSingleFailedProbe() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!,
                Data("not ready".utf8)
            )
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport, probeSession: session)
        manager.forceConnected(port: 8080, via: .lan)
        manager.lastHeardAt = nil

        let first = await manager.probeConnection()

        XCTAssertEqual(first?.alive, false)
        XCTAssertNil(manager.lastHeardAt)
    }

    @MainActor
    func testProbeConnectionLogsTransitionsAndFailuresWithoutRedundantHealthyLogs() async throws {
        TunnelProbeURLProtocol.reset()
        let responseIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        TunnelProbeURLProtocol.handler = { request in
            let step = responseIndex.withLock { count -> Int in
                defer { count += 1 }
                return count
            }
            switch step {
            case 0, 1, 3:
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data("ok".utf8)
                )
            case 2:
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!,
                    Data("not ready".utf8)
                )
            default:
                throw URLError(.timedOut)
            }
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }

        let log = DiagnosticLog()
        let manager = makeManager(
            transport: MockCFTunnelTransport(),
            probeSession: session,
            diagnosticLog: log
        )
        manager.forceConnected(port: 8080, via: .lan)

        // 200 -> 200 -> 503 -> 200 -> thrown error
        let firstOK = await manager.probeConnection()
        XCTAssertEqual(firstOK?.alive, true)
        XCTAssertEqual(log.events.count, 1)
        XCTAssertEqual(log.events[0].message, AppStrings.ios_tunnel_probeconnection2_native())
        XCTAssertTrue(log.events[0].detail?.contains(AppStrings.ios_tunnel_detail4("200")) == true)

        let secondOK = await manager.probeConnection()
        XCTAssertEqual(secondOK?.alive, true)
        XCTAssertEqual(log.events.count, 1, "consecutive healthy tick must not append a duplicate diagnostic entry")

        let failed503 = await manager.probeConnection()
        XCTAssertEqual(failed503?.alive, false)
        XCTAssertEqual(log.events.count, 2)
        XCTAssertEqual(log.events[1].message, AppStrings.ios_tunnel_probenotreachable())
        XCTAssertTrue(log.events[1].detail?.contains(AppStrings.ios_tunnel_detail4("503")) == true)

        let recoveredOK = await manager.probeConnection()
        XCTAssertEqual(recoveredOK?.alive, true)
        XCTAssertEqual(log.events.count, 3)
        XCTAssertEqual(log.events[2].message, AppStrings.ios_tunnel_probeconnection2_native())
        XCTAssertTrue(log.events[2].detail?.contains(AppStrings.ios_tunnel_detail4("200")) == true)

        let thrownError = await manager.probeConnection()
        XCTAssertEqual(thrownError?.alive, false)
        XCTAssertEqual(log.events.count, 4)
        XCTAssertEqual(log.events[3].message, AppStrings.ios_tunnel_probenotreachable())
        let errorTemplate = AppStrings.ios_tunnel_detail2("__ERR__")
        let errorPrefix = errorTemplate.components(separatedBy: "__ERR__").first ?? errorTemplate
        XCTAssertTrue(log.events[3].detail?.contains(errorPrefix) == true)
        XCTAssertTrue(
            log.events[3].detail?.contains("-1001") == true
                || log.events[3].detail?.contains("timedOut") == true
        )
        XCTAssertFalse(log.events[3].detail?.contains("127.0.0.1") == true, "it names the address")
        XCTAssertFalse(log.events[3].detail?.contains("NSErrorFailing") == true)

        // Non-HTTP URLResponse branch
        let nonHTTPConfig = URLSessionConfiguration.ephemeral
        nonHTTPConfig.protocolClasses = [NonHTTPProbeURLProtocol.self]
        let nonHTTPSession = URLSession(configuration: nonHTTPConfig)
        defer { nonHTTPSession.invalidateAndCancel() }
        let nonHTTPLog = DiagnosticLog()
        let nonHTTPManager = makeManager(
            transport: MockCFTunnelTransport(),
            probeSession: nonHTTPSession,
            diagnosticLog: nonHTTPLog
        )
        nonHTTPManager.forceConnected(port: 8080, via: .lan)
        let nonHTTPResult = await nonHTTPManager.probeConnection()
        XCTAssertEqual(nonHTTPResult?.alive, false)
        XCTAssertEqual(nonHTTPLog.events.count, 1)
        XCTAssertEqual(nonHTTPLog.events[0].message, AppStrings.ios_tunnel_probenotreachable())
        XCTAssertTrue(nonHTTPLog.events[0].detail?.contains(AppStrings.ios_tunnel_detail3()) == true)

        // Nil URL branch
        let nilURLLog = DiagnosticLog()
        let nilURLManager = makeManager(
            transport: MockCFTunnelTransport(),
            probeSession: session,
            probeURLBuilder: { _ in nil },
            diagnosticLog: nilURLLog
        )
        nilURLManager.forceConnected(port: 8080, via: .lan)
        let nilURLResult = await nilURLManager.probeConnection()
        XCTAssertEqual(nilURLResult?.alive, false)
        XCTAssertEqual(nilURLLog.events.count, 1)
        XCTAssertEqual(nilURLLog.events[0].message, AppStrings.ios_tunnel_probenotreachable())
        XCTAssertTrue(nilURLLog.events[0].detail?.contains(AppStrings.ios_tunnel_detail()) == true)
    }

    /// In the background a healthy line is probed at the slower background cadence; back in
    /// the foreground it is probed at once and then at the usual cadence.
    @MainActor
    func testLivenessProbeSlowsInTheBackgroundAndResumesOnReturn() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("ok".utf8))
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let log = DiagnosticLog()
        let manager = makeManager(
            transport: MockCFTunnelTransport(),
            probeSession: session,
            probeInterval: .milliseconds(20),
            backgroundProbeInterval: .seconds(5),
            jitterRandom: { _ in 1.0 },
            diagnosticLog: log
        )
        manager.receiveScenePhase(.active)
        await manager.connect()
        let foreground = await Self.waitUntil({ TunnelProbeURLProtocol.capturedRequests.count >= 5 }, timeout: .seconds(2))
        XCTAssertTrue(foreground)
        XCTAssertEqual(log.events.filter { $0.message == "probe available" }.count, 1, "an unchanged answer is logged once")

        manager.receiveScenePhase(.background)
        // The probe already sleeping finishes; after it the next is a background interval away.
        try? await Task.sleep(for: .milliseconds(100))
        let backgroundCount = TunnelProbeURLProtocol.capturedRequests.count
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, backgroundCount)

        manager.receiveScenePhase(.active)
        let resumed = await Self.waitUntil({ TunnelProbeURLProtocol.capturedRequests.count >= backgroundCount + 3 }, timeout: .seconds(1))
        XCTAssertTrue(resumed)
        await manager.disconnect(reason: .backgroundDrain)
    }

    /// Going to the background slows the transport's keepalive and coming back restores it;
    /// moving between active and inactive in the foreground changes nothing.
    @MainActor
    func testBackgroundSlowsTheTransportKeepaliveAndReturningRestoresIt() async throws {
        let transport = MockCFTunnelTransport()
        let manager = makeManager(transport: transport)

        manager.receiveScenePhase(.active)
        manager.receiveScenePhase(.inactive)
        manager.receiveScenePhase(.background)
        let slowed = await Self.waitUntil { transport.inBackgroundCalls == [true] }
        XCTAssertTrue(slowed, "calls: \(transport.inBackgroundCalls)")

        manager.receiveScenePhase(.inactive)
        manager.receiveScenePhase(.active)
        let restored = await Self.waitUntil { transport.inBackgroundCalls == [true, false] }
        XCTAssertTrue(restored, "calls: \(transport.inBackgroundCalls)")
    }

    @MainActor
    func testLivenessProbeReconnectsAfterSustainedFailuresAndStops() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            probeSession: session,
            probeInterval: .milliseconds(20),
            probeFailureThreshold: 2,
            degradedInterval: .milliseconds(20),
            jitterRandom: { _ in 1.0 }
        )

        await manager.connect()
        let didForceReconnect = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }, timeout: .seconds(2))

        XCTAssertTrue(didForceReconnect)
        let requestCount = TunnelProbeURLProtocol.capturedRequests.count
        XCTAssertGreaterThanOrEqual(requestCount, 2)
        try? await Task.sleep(for: .milliseconds(140))
        await Self.settle()
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, requestCount)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testLivenessProbeDoesNotEscalateWhenInboundAdvancesDuringFailedProbes() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        transport.inboundActivitySnapshots = Array(0...100)
        let manager = makeManager(
            transport: transport,
            probeSession: session,
            probeInterval: .milliseconds(20),
            probeFailureThreshold: 2,
            degradedInterval: .milliseconds(20),
            activeInboundFailureLimit: 4,
            jitterRandom: { _ in 1.0 }
        )

        await manager.connect()
        let didStayConnectedAtRaisedLimitMinusOne = await Self.waitUntil({
            TunnelProbeURLProtocol.capturedRequests.count >= 3
        }, timeout: .seconds(2))

        XCTAssertTrue(didStayConnectedAtRaisedLimitMinusOne)
        XCTAssertEqual(manager.state, .connected(localPort: 54321, via: .remote))
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.disconnectCallCount, 0)
        // why: inbound progress raises the probe-failure limit; it does not suppress escalation indefinitely.
        let didEscalateAtRaisedLimit = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }, timeout: .seconds(2))
        XCTAssertTrue(didEscalateAtRaisedLimit)
        XCTAssertGreaterThanOrEqual(TunnelProbeURLProtocol.capturedRequests.count, 4)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testLivenessProbeAnnotatesActiveTransferStallOnEscalation() async throws {
        // Regression: a stalled active transfer with no inbound delta used to force an
        // immediate reconnect on the very first failed probe, regardless of the configured
        // threshold — a single busy tick was treated as proof of death. It now takes the
        // same silentFailureLimit strikes as any other silent failure; this test asserts
        // that corrected cadence while still verifying the diagnostic annotation fires once
        // escalation actually happens.
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        transport.inboundActivitySnapshotValue = 42
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            probeSession: session,
            probeInterval: .milliseconds(20),
            probeFailureThreshold: 2,
            degradedInterval: .milliseconds(20),
            jitterRandom: { _ in 1.0 },
            activeLocalTransferCountProvider: { 1 },
            diagnosticLog: diagnosticLog
        )

        await manager.connect()
        let didForceReconnect = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }, timeout: .seconds(2))

        XCTAssertTrue(didForceReconnect)
        // At least the threshold, not exactly it. The regression guarded here is
        // escalating too EARLY (one failed probe), so the lower bound is the
        // invariant. The upper bound is not ours to assert: the 20ms probe timer
        // keeps firing between the escalation and waitUntil observing it, so a
        // third probe can land before this line runs. Failed 3-vs-2 in a full
        // suite on 2026-09-21 and passed alone at the same revision. Whether
        // probing stops after escalation is covered by its own test above, which
        // snapshots the count and asserts it stops growing.
        XCTAssertGreaterThanOrEqual(TunnelProbeURLProtocol.capturedRequests.count, 2)
        let escalation = try XCTUnwrap(diagnosticLog.events.last {
            $0.category == .tunnel && $0.message == "probe not reachable during active uploads"
        })
        XCTAssertEqual(escalation.severity, .warning)
        XCTAssertTrue((escalation.detail ?? "").contains("activeUploads=1"))
        XCTAssertTrue((escalation.detail ?? "").contains("port=54321"))
        XCTAssertTrue((escalation.detail ?? "").contains("epoch=1"))
        let reconnect = try XCTUnwrap(diagnosticLog.events.last {
            $0.category == .tunnel && $0.message == "forcing reconnect"
        })
        XCTAssertTrue((reconnect.detail ?? "").contains("probe failed"))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testLivenessProbeActiveTransfersStillYieldToInboundAdvance() async throws {
        TunnelProbeURLProtocol.reset()
        let clock = FakeTunnelClock()
        TunnelProbeURLProtocol.handler = { request in
            clock.elapse(by: .seconds(request.timeoutInterval))
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        transport.inboundActivitySnapshots = Array(0...100)
        let manager = makeManager(
            transport: transport, clock: clock,
            probeSession: session,
            probeInterval: .milliseconds(20),
            probeFailureThreshold: 1,
            degradedInterval: .milliseconds(20),
            activeInboundFailureLimit: 4,
            jitterRandom: { _ in 1.0 },
            activeLocalTransferCountProvider: { 1 }
        )

        await manager.connect()
        let didRunRepeatedFailedProbes = await Self.waitUntil({
            TunnelProbeURLProtocol.capturedRequests.count >= 3
        }, timeout: .seconds(2))

        XCTAssertTrue(didRunRepeatedFailedProbes)
        XCTAssertEqual(manager.state, .connected(localPort: 54321, via: .remote))
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.disconnectCallCount, 0)
        let disconnected = await Self.waitUntil({ transport.disconnectCallCount > 0 }, timeout: .seconds(3))
        XCTAssertTrue(disconnected)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.map(\.timeoutInterval), [6, 24, 6, 6, 6])
        manager.cancelReconnect()
    }

    @MainActor
    func testLivenessProbeEscalatesBusyButStuckWithoutInboundDelta() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        transport.inboundActivitySnapshotValue = 42
        let manager = makeManager(
            transport: transport,
            probeSession: session,
            probeInterval: .milliseconds(20),
            probeFailureThreshold: 2,
            degradedInterval: .milliseconds(20),
            jitterRandom: { _ in 1.0 }
        )

        await manager.connect()
        let didForceReconnect = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }, timeout: .seconds(2))

        XCTAssertTrue(didForceReconnect)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testLivenessProbeEscalatesIdleUnresponsiveWithoutInboundDelta() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            probeSession: session,
            probeInterval: .milliseconds(20),
            probeFailureThreshold: 1,
            degradedInterval: .milliseconds(20),
            jitterRandom: { _ in 1.0 }
        )

        await manager.connect()
        let didForceReconnect = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }, timeout: .seconds(2))

        XCTAssertTrue(didForceReconnect)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testProbeWatchdogReconnectVerdictReturnsHealthyInterval() {
        let policy = ProbeWatchdogPolicy(
            healthyInterval: .milliseconds(30),
            degradedInterval: .milliseconds(10),
            silentFailureLimit: 1
        )
        var watchdog = ProbeWatchdog(policy: policy, random: { _ in 1.0 })

        let verdict = watchdog.evaluate(
            probeSucceeded: false,
            inboundAdvanced: false,
            activeLocalTransfers: 0
        )

        XCTAssertEqual(verdict.action, .reconnect)
        XCTAssertEqual(verdict.nextInterval, .milliseconds(30))
    }

    @MainActor
    func testLivenessProbeResetsOnlyOnNewArmAndStillEscalatesWithinConnection() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            probeSession: session,
            probeInterval: .milliseconds(300),
            probeFailureThreshold: 1,
            degradedInterval: .milliseconds(200),
            activeInboundFailureLimit: 6,
            forcedReconnectDegradedIntervalCap: .milliseconds(2_000),
            jitterRandom: { _ in 1.0 }
        )

        await manager.connect()
        let didFirstForceReconnect = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil && TunnelProbeURLProtocol.capturedRequests.count >= 1
            }
            return false
        }, timeout: .seconds(2), interval: .milliseconds(20))
        XCTAssertTrue(didFirstForceReconnect)

        await manager.retryNow()
        XCTAssertEqual(manager.state, .connected(localPort: 54321, via: .remote))
        let requestsAfterFirstReconnect = TunnelProbeURLProtocol.capturedRequests.count
        let didSecondForceReconnect = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
                    && TunnelProbeURLProtocol.capturedRequests.count >= requestsAfterFirstReconnect + 1
            }
            return false
        }, timeout: .seconds(2), interval: .milliseconds(20))
        XCTAssertTrue(didSecondForceReconnect)

        await manager.retryNow()
        XCTAssertEqual(manager.state, .connected(localPort: 54321, via: .remote))
        let requestsAfterSecondReconnect = TunnelProbeURLProtocol.capturedRequests.count
        transport.inboundActivitySnapshots = [0, 1]
        let didStoreEscalatedInterval = await Self.waitUntil({
            manager.state == .connected(localPort: 54321, via: .remote)
                && TunnelProbeURLProtocol.capturedRequests.count >= requestsAfterSecondReconnect + 1
        }, timeout: .seconds(2), interval: .milliseconds(20))
        XCTAssertTrue(didStoreEscalatedInterval)
        XCTAssertEqual(transport.disconnectCallCount, 2)

        transport.simulateDisconnect(error: TunnelError.muxTeardown)
        let didScheduleExternalReconnect = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }, timeout: .seconds(1), interval: .milliseconds(20))
        XCTAssertTrue(didScheduleExternalReconnect)

        await manager.retryNow()
        XCTAssertEqual(manager.state, .connected(localPort: 54321, via: .remote))
        let requestsAfterExternalReconnect = TunnelProbeURLProtocol.capturedRequests.count
        transport.inboundActivitySnapshots = [1, 2]
        let didUseHealthyIntervalOnNewArm = await Self.waitUntil({
            TunnelProbeURLProtocol.capturedRequests.count >= requestsAfterExternalReconnect + 1
        }, timeout: .milliseconds(450), interval: .milliseconds(20))
        XCTAssertTrue(didUseHealthyIntervalOnNewArm)

        let requestsAfterFirstNewArmFailure = TunnelProbeURLProtocol.capturedRequests.count
        try? await Task.sleep(for: .milliseconds(450))
        await Self.settle()
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, requestsAfterFirstNewArmFailure)

        let didSecondFailureOnSameConnection = await Self.waitUntil({
            TunnelProbeURLProtocol.capturedRequests.count >= requestsAfterFirstNewArmFailure + 1
        }, timeout: .seconds(1), interval: .milliseconds(20))
        XCTAssertTrue(didSecondFailureOnSameConnection)
        let didEscalateOnSameConnection = await Self.waitUntil({
            manager.state == .error(.muxTeardown)
        }, timeout: .seconds(2), interval: .milliseconds(20))
        XCTAssertTrue(didEscalateOnSameConnection)
        XCTAssertEqual(manager.state, .error(.muxTeardown))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testConvergingDeathPathSignalsProduceSingleReconnectAttempt() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            pathMonitor: pathMonitor,
            probeSession: session,
            probeInterval: .milliseconds(40),
            probeFailureThreshold: 1,
            degradedInterval: .milliseconds(40),
            jitterRandom: { _ in 1.0 }
        )

        await manager.connect()
        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        await Self.settle()

        let probeForcedReconnect = await Self.waitUntil({
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }, timeout: .seconds(2))
        XCTAssertTrue(probeForcedReconnect)

        transport.simulateDisconnect(error: TunnelError.muxTeardown)
        source.trigger(NetworkPathStatus(
            isSatisfied: true,
            isWiFi: false,
            isCellular: true,
            isExpensive: false,
            isConstrained: false
        ))
        await Self.settle()
        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertEqual(transport.connectCallCount, 1)

        TunnelProbeURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data("ok".utf8)
            )
        }
        await manager.retryNow()
        XCTAssertEqual(transport.connectCallCount, 2)
        try? await Task.sleep(for: .milliseconds(120))
        await Self.settle()
        XCTAssertEqual(transport.connectCallCount, 2)
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testDeliberateDisconnectStopsProbeAndIgnoresUnsatisfiedPathChange() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            pathMonitor: pathMonitor,
            probeSession: session,
            probeInterval: .milliseconds(40),
            probeFailureThreshold: 1,
            degradedInterval: .milliseconds(40),
            jitterRandom: { _ in 1.0 }
        )

        await manager.connect()
        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        await Self.settle()

        await manager.disconnect(reason: .backgroundDrain)
        let requestCount = TunnelProbeURLProtocol.capturedRequests.count
        source.trigger(.unsatisfiedCellular)
        try? await Task.sleep(for: .milliseconds(140))
        await Self.settle()

        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, requestCount)
        XCTAssertNil(manager.reconnectCountdown)
        manager.stopNetworkMonitoring()
    }

    @MainActor
    func testPostConnectForceReconnectIsNotOverwrittenByOldWatchdogDeadline() async {
        let transport = MockCFTunnelTransport()
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            connectDeadline: .milliseconds(80),
            diagnosticLog: diagnosticLog
        )

        await manager.connect()
        XCTAssertEqual(transport.connectCallCount, 1)

        // The watchdog should already be cancelled after connect success; this pins the defensive
        // forceReconnect cancellation so an old deadline cannot overwrite recovery with .unreachable.
        transport.simulateDisconnect(error: SessionError.directKeepaliveMissed)
        let didSchedule = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return manager.reconnectCountdown != nil
            }
            return false
        }
        XCTAssertTrue(didSchedule)

        try? await Task.sleep(for: .milliseconds(160))
        await Self.settle()
        XCTAssertEqual(manager.state, .error(.muxTeardown))
        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertNotNil(manager.reconnectCountdown)
        let reconnectEvents = diagnosticLog.events.filter {
            $0.category == .tunnel && $0.message == "forcing reconnect"
        }
        XCTAssertEqual(reconnectEvents.last?.detail, "keepalive missed port=54321 epoch=1 scope=direct")
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testForcedReconnectStateSequenceLeavesConnectedAndReturns() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .success(1111)
        let manager = makeManager(transport: transport)
        var states: [solstone_swift.TunnelState] = []

        await manager.connect()
        XCTAssertEqual(manager.state, .connected(localPort: 1111, via: .lan))
        states.append(manager.state)

        transport.connectDelay = .milliseconds(80)
        transport.nextResult = .success(2222)
        transport.simulateDisconnect(error: TunnelError.muxTeardown)
        let didReachError = await Self.waitUntil {
            if case .error(.muxTeardown) = manager.state {
                return true
            }
            return false
        }
        XCTAssertTrue(didReachError)
        states.append(manager.state)

        let retryTask = Task { @MainActor in
            await manager.retryNow()
        }
        let didStartConnecting = await Self.waitUntil {
            manager.state == .connecting
        }
        XCTAssertTrue(didStartConnecting)
        states.append(manager.state)
        await retryTask.value
        XCTAssertEqual(manager.state, .connected(localPort: 2222, via: .lan))
        states.append(manager.state)

        let firstConnected = states.firstIndex(of: .connected(localPort: 1111, via: .lan))
        let error = states.firstIndex(of: .error(.muxTeardown))
        let connecting = states.firstIndex(of: .connecting)
        let secondConnected = states.firstIndex(of: .connected(localPort: 2222, via: .lan))
        XCTAssertNotNil(firstConnected)
        XCTAssertNotNil(error)
        XCTAssertNotNil(connecting)
        XCTAssertNotNil(secondConnected)
        XCTAssertLessThan(firstConnected ?? 0, error ?? 0)
        XCTAssertLessThan(error ?? 0, connecting ?? 0)
        XCTAssertLessThan(connecting ?? 0, secondConnected ?? 0)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testPathChangeDiagnosticsOnlyEmitForMeaningfulTransitions() async {
        let source = MockPathSource()
        let pathMonitor = PathMonitor(source: source)
        let transport = MockCFTunnelTransport()
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(transport: transport, pathMonitor: pathMonitor, diagnosticLog: diagnosticLog)

        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        XCTAssertEqual(Self.pathChangedEvents(in: diagnosticLog).count, 1)

        source.trigger(NetworkPathStatus(
            isSatisfied: true,
            isWiFi: true,
            isCellular: false,
            isExpensive: true,
            isConstrained: true
        ))
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        XCTAssertEqual(Self.pathChangedEvents(in: diagnosticLog).count, 1)

        source.trigger(NetworkPathStatus(
            isSatisfied: false,
            isWiFi: true,
            isCellular: false,
            isExpensive: true,
            isConstrained: true
        ))
        try? await Task.sleep(for: .milliseconds(260))
        await Self.settle()

        XCTAssertEqual(Self.pathChangedEvents(in: diagnosticLog).count, 2)
        manager.cancelReconnect()
        manager.stopNetworkMonitoring()
    }

    // Falsified by clearing the logged path when monitoring stops, or by leaving the reconnect
    // unarmed because the path was already logged.
    @MainActor
    func testRestartedMonitoringOnTheSamePathRearmsTheReconnectWithoutLoggingAgain() async {
        let source = MockPathSource()
        let transport = MockCFTunnelTransport()
        let diagnosticLog = DiagnosticLog()
        let manager = makeManager(
            transport: transport,
            pathMonitor: PathMonitor(source: source),
            jitterRandom: { range in range.upperBound },
            diagnosticLog: diagnosticLog
        )
        manager.state = .error(.unreachable)
        let schedules = { diagnosticLog.events.filter { $0.message == "scheduling reconnect" }.count }

        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        let didSchedule = await Self.waitUntil { schedules() == 1 }
        XCTAssertTrue(didSchedule)
        XCTAssertEqual(Self.pathChangedEvents(in: diagnosticLog).count, 1)

        manager.stopNetworkMonitoring()
        manager.startNetworkMonitoring()
        source.trigger(.satisfiedWiFi)
        let didRearm = await Self.waitUntil { schedules() == 2 }
        XCTAssertTrue(didRearm)
        XCTAssertEqual(Self.pathChangedEvents(in: diagnosticLog).count, 1)

        source.trigger(.satisfiedCellular)
        let didLog = await Self.waitUntil { Self.pathChangedEvents(in: diagnosticLog).count == 2 }
        XCTAssertTrue(didLog)

        manager.cancelReconnect()
        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testStatePreservationAcrossReconnects() async {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .success(1111)
        let manager = makeManager(transport: transport)

        await manager.connect()
        XCTAssertEqual(manager.state, .connected(localPort: 1111, via: .lan))

        await manager.disconnect(reason: .backgroundDrain)
        transport.connectionMode = .plViaSpl
        transport.nextResult = .success(2222)
        await manager.connect()

        XCTAssertEqual(manager.state, .connected(localPort: 2222, via: .remote))
    }

    @MainActor
    private static func emitFailedCandidate(
        _ transport: MockCFTunnelTransport,
        route: TunnelAttemptRoute,
        ordinal: Int,
        failure: TunnelAttemptFailureClass,
        milliseconds: Int,
        attempt: Int = 1
    ) {
        transport.emitStage(.attemptEvent(TunnelAttemptEvent(route: route, ordinal: ordinal, phase: .started)), attempt: attempt)
        transport.emitStage(
            .attemptEvent(TunnelAttemptEvent(route: route, ordinal: ordinal, phase: .failed(failure, elapsedMilliseconds: milliseconds))),
            attempt: attempt
        )
    }

    private static func settle() async {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
    }

    private static func milliseconds(for duration: Duration) -> Int {
        let components = duration.components
        let fromSeconds = components.seconds * 1_000
        let fromAttoseconds = components.attoseconds / 1_000_000_000_000_000
        return Int(fromSeconds + fromAttoseconds)
    }

    @MainActor
    private static func assertReconnectBuckets(
        _ manager: TunnelManager,
        expected: [ReconnectReasonBucket: Int]
    ) {
        XCTAssertEqual(manager.reconnectCount, expected.values.reduce(0, +))
        for bucket in ReconnectReasonBucket.allCases {
            XCTAssertEqual(
                manager.reconnectReasonCounts[bucket] ?? 0,
                expected[bucket] ?? 0,
                "bucket \(bucket)"
            )
        }
    }

    @MainActor
    private static func waitUntil(
        _ condition: () -> Bool,
        timeout: Duration = .seconds(1),
        interval: Duration = .milliseconds(20)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: interval)
        }
        return condition()
    }

    @MainActor
    private static func startAwaitingBrokerConnect(
        manager: TunnelManager,
        transport: MockCFTunnelTransport,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Task<Void, Never> {
        manager.receiveScenePhase(.active)
        let connectTask = Task { @MainActor in
            await manager.connect()
        }
        let didEnterWait = await Self.waitUntil {
            manager.state == .waitingForHome && transport.connectCallCount == 1
        }
        XCTAssertTrue(didEnterWait, "tunnel did not enter waitingForHome", file: file, line: line)
        return connectTask
    }

    private static func tempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("endpoints.json")
    }

    private static func probeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TunnelProbeURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static func tokenRefreshSession(responseData: Data = Data(), statusCode: Int = 200, error: URLError? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TunnelTokenRefreshURLProtocol.self]
        TunnelTokenRefreshURLProtocol.configure(responseData: responseData, statusCode: statusCode, error: error)
        return URLSession(configuration: configuration)
    }

    @MainActor
    private static func pathChangedEvents(in log: DiagnosticLog) -> [DiagnosticEvent] {
        log.events.filter { $0.category == .tunnel && $0.message == "path changed" }
    }

    private static func makeDeviceToken(
        instanceID: String = "instance-123",
        iat: Int = 1_767_225_600,
        exp: Int = 2_082_758_400,
        jti: String = "secret-jti"
    ) -> String {
        let claims: [String: Any] = [
            "iss": "independent-issuer",
            "sub": "instance:\(instanceID)",
            "aud": "spl-relay",
            "scope": "session.dial",
            "ver": 2,
            "instance_id": instanceID,
            "iat": iat,
            "exp": exp,
            "jti": jti
        ]
        let payload = try! JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "e30.\(payload).sig"
    }

    private static let validFutureDeviceToken = makeDeviceToken()

    private static func fixturePairing(
        instanceID: String = "instance-123",
        localEndpoints: [LocalEndpoint] = [LocalEndpoint(host: "127.0.0.1", port: 8676, scope: "")],
        deviceToken: String? = nil,
        relayEnrollment: RelayEnrollment? = nil
    ) -> StoredPairing {
        let deviceToken = deviceToken ?? Self.makeDeviceToken(instanceID: instanceID)
        return StoredPairing(
            instanceID: instanceID,
            homeLabel: "sol",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "a", count: 64))",
            clientCertPEM: "cert",
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: relayEnrollment ?? .enrolled(deviceToken: deviceToken, expiresAt: nil),
            localEndpoints: localEndpoints,
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
    }

    private static func localEndpoint(host: String, port: Int, scope: String) -> LocalEndpoint {
        LocalEndpoint(host: host, port: port, scope: scope)
    }

    private static func tokenRefreshSuccessData(deviceToken: String = validFutureDeviceToken) -> Data {
        Data(#"{"protocol_version":2,"device_token":"\#(deviceToken)","expires_at":"2036-01-01T00:00:00Z"}"#.utf8)
    }

    private static func lanCandidates(from candidates: [TransportEndpoint]) -> [TransportEndpoint] {
        candidates.filter { endpoint in
            if case .lan = endpoint {
                return true
            }
            return false
        }
    }

    private static func relayCandidateCount(from candidates: [TransportEndpoint]) -> Int {
        candidates.filter { endpoint in
            if case .relay = endpoint {
                return true
            }
            return false
        }.count
    }

    private static func relayTokens(from candidates: [TransportEndpoint]) -> [String] {
        candidates.compactMap { endpoint in
            if case .relay(_, _, let deviceToken) = endpoint {
                return deviceToken
            }
            return nil
        }
    }

    @MainActor
    func testCASPersistFalseCannotRedialOldTokenOriginOrCert() async throws {
        let oldToken = Self.makeDeviceToken(instanceID: "inst-1", jti: "old-jti")
        let newPairingToken = Self.makeDeviceToken(instanceID: "inst-1", jti: "fresh-jti")
        let base = Self.fixturePairing(instanceID: "inst-1", localEndpoints: [])
        let original = StoredPairing(
            instanceID: base.instanceID,
            homeLabel: base.homeLabel,
            relayEndpoint: base.relayEndpoint,
            fingerprint: base.fingerprint,
            clientCertPEM: base.clientCertPEM,
            clientKeyPEM: base.clientKeyPEM,
            caChainPEM: base.caChainPEM,
            relayEnrollment: .enrolled(deviceToken: oldToken, expiresAt: "2036-01-01T00:00:00Z"),
            localEndpoints: base.localEndpoints,
            pairedAt: base.pairedAt
        )
        let updatedStorePairing = StoredPairing(
            instanceID: base.instanceID,
            homeLabel: base.homeLabel,
            relayEndpoint: "https://new-relay.example.com",
            fingerprint: base.fingerprint,
            clientCertPEM: "new-cert",
            clientKeyPEM: base.clientKeyPEM,
            caChainPEM: base.caChainPEM,
            relayEnrollment: .enrolled(deviceToken: newPairingToken, expiresAt: "2036-01-01T00:00:00Z"),
            localEndpoints: base.localEndpoints,
            pairedAt: base.pairedAt
        )
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: original)
        let store = PairingCredentialStore(
            loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } },
            deletePairing: { holder.withLock { $0 = nil } }
        )
        let transport = MockCFTunnelTransport()
        let refresher = DeviceTokenRefresher(
            session: Self.tokenRefreshSession(responseData: Self.tokenRefreshSuccessData(deviceToken: "refreshed-during-dial")),
            clientInfo: SPLRuntime.clientInfo
        )
        transport.onConnectInvoked = {
            _ = try? await store.applyPairing(updatedStorePairing)
        }
        transport.connectionMode = .plViaSpl
        transport.queuedResults = [
            .failure(SessionError.authRefreshRequired),
            .success(54321)
        ]
        let manager = makeManager(
            transport: transport,
            store: store,
            deviceTokenRefresher: refresher
        )
        await manager.connect()

        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertNotEqual(manager.state, TunnelState.connected(localPort: 54321, via: .remote))
    }

    @MainActor
    func testConnectAwaitAcrossDisableCannotPublishStaleRelayConnected() async throws {
        let pairing = Self.fixturePairing(localEndpoints: [])
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } },
            deletePairing: { holder.withLock { $0 = nil } }
        )
        let transport = MockCFTunnelTransport()
        transport.onConnectInvoked = {
            _ = try? await store.disableRelayAccess(pairingGen: 0, mutationGen: 0)
        }
        transport.connectionMode = .plViaSpl
        transport.queuedResults = [
            .success(54321)
        ]
        let manager = makeManager(
            transport: transport,
            store: store
        )
        await manager.connect()

        XCTAssertNotEqual(manager.state, TunnelState.connected(localPort: 54321, via: .remote))
    }

    @MainActor
    func testReadyNextDialUsesAcceptedOriginAndToken() async throws {
        let base = Self.fixturePairing(relayEnrollment: .unavailable)
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: base)
        let store = PairingCredentialStore(
            loadPairing: { holder.withLock { $0 } },
            savePairing: { updated in holder.withLock { $0 = updated } },
            deletePairing: { holder.withLock { $0 = nil } }
        )
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            store: store
        )
        transport.connectionMode = .plDirect
        await manager.connect()
        XCTAssertEqual(Self.relayCandidateCount(from: transport.capturedCandidates), 0)
        XCTAssertEqual(transport.connectCallCount, 1)
        let readyToken = Self.makeDeviceToken(instanceID: base.instanceID, jti: "ready-jti")
        _ = try await store.commitReadyAccess(
            relayOrigin: "https://new-relay.example.com",
            deviceToken: readyToken,
            expiresAt: "2036-01-01T00:00:00Z",
            pairingGen: 0,
            mutationGen: 0
        )

        XCTAssertEqual(manager.state, .connected(localPort: 54321, via: .lan))
        XCTAssertEqual(transport.connectCallCount, 1)
        await manager.disconnect(reason: .backgroundDrain)
        transport.connectionMode = .plViaSpl
        await manager.connect()

        XCTAssertEqual(Self.relayTokens(from: transport.capturedCandidates), [readyToken])
        let origins = transport.capturedCandidates.compactMap { candidate -> String? in
            if case .relay(let endpoint, _, _) = candidate { return endpoint.host }
            return nil
        }
        XCTAssertEqual(origins, ["new-relay.example.com"])
        XCTAssertEqual(manager.state, .connected(localPort: 54321, via: .remote))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testDisabledLiveRelayLANPresentRelayOnlyEmpty() async throws {
        for saveFails in [false, true] {
            let base = Self.fixturePairing(localEndpoints: [LocalEndpoint(host: "192.168.1.50", port: 8676, scope: "local")])
            let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: base)
            let store = PairingCredentialStore(
                loadPairing: { holder.withLock { $0 } },
                savePairing: { updated in
                    if saveFails { throw URLError(.cannotWriteToFile) }
                    holder.withLock { $0 = updated }
                },
                deletePairing: { holder.withLock { $0 = nil } }
            )
            let transport = MockCFTunnelTransport()
            transport.connectionMode = .plDirect
            let manager = makeManager(transport: transport, store: store)
            await manager.connect()
            do {
                _ = try await store.disableRelayAccess(pairingGen: 0, mutationGen: 0)
                XCTAssertFalse(saveFails)
            } catch { XCTAssertTrue(saveFails) }
            XCTAssertEqual(manager.state, .connected(localPort: 54321, via: .lan))
            XCTAssertEqual(transport.connectCallCount, 1)
            await manager.disconnect(reason: .backgroundDrain)
            await manager.connect()
            XCTAssertFalse(Self.lanCandidates(from: transport.capturedCandidates).isEmpty)
            XCTAssertEqual(Self.relayCandidateCount(from: transport.capturedCandidates), 0)
            await manager.disconnect(reason: .backgroundDrain)
            let priorDials = transport.connectCallCount
            manager.installIntegrationGateRelayOnlyCandidatePolicy()
            await manager.connect()
            XCTAssertEqual(transport.connectCallCount, priorDials)
            XCTAssertEqual(manager.integrationGateCandidateBuildSummary?.returnedRelayCandidateCount, 0)
            XCTAssertEqual(manager.integrationGateCandidateBuildSummary?.returnedDirectCandidateCount, 0)
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    @MainActor
    func testStaleCandidateTeardownDoesNotDisconnectNewerSession() async throws {
        let base = Self.fixturePairing(localEndpoints: [
            LocalEndpoint(host: "10.0.0.1", port: 8676, scope: "local"),
            LocalEndpoint(host: "10.0.0.2", port: 8676, scope: "local")
        ])
        let transport = MockCFTunnelTransport()
        let manager = makeManager(
            transport: transport,
            pairing: base
        )
        transport.connectionMode = .plDirect
        transport.queuedResults = [.success(54321)]

        await manager.connect()
        XCTAssertEqual(manager.state, TunnelState.connected(localPort: 54321, via: .lan))
        XCTAssertEqual(transport.disconnectCallCount, 0)
    }
    @MainActor
    func testOldConnectCompletionAndCallbackCannotDisconnectNewerConnection() async throws {
        for oldFails in [false, true] {
            let transport = MockCFTunnelTransport()
            transport.connectionMode = .plDirect
            let entered = expectation(description: "old dial entered")
            let gate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            transport.onConnectInvoked = {
                await withCheckedContinuation { continuation in
                    gate.withLock { $0 = continuation }
                    entered.fulfill()
                }
            }
            let manager = makeManager(transport: transport)
            let old = Task { await manager.connect() }
            await fulfillment(of: [entered], timeout: 2)
            await manager.disconnect(reason: .backgroundDrain)
            transport.onConnectInvoked = nil
            transport.queuedResults = [.success(54322)]
            await manager.connect()
            XCTAssertEqual(manager.state, .connected(localPort: 54322, via: .lan))
            let disconnects = transport.disconnectCallCount
            transport.nextResult = oldFails ? .failure(.revoked) : .success(54321)
            gate.withLock { value in value?.resume(); value = nil }
            await old.value
            transport.simulateDisconnect(attempt: 2, error: SessionError.revoked)
            await Self.settle()
            XCTAssertEqual(manager.state, .connected(localPort: 54322, via: .lan))
            XCTAssertEqual(transport.disconnectCallCount, disconnects)
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    @MainActor
    func testOldErrorAfterBlockedDisconnectCannotPublishOverNewConnection() async throws {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .failure(.unreachable)
        let entered = expectation(description: "old error teardown entered")
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        transport.onDisconnectAwaited = {
            await withCheckedContinuation { continuation in
                gate.withLock { $0 = continuation }
                entered.fulfill()
            }
        }
        let manager = makeManager(transport: transport)
        let old = Task { await manager.connect() }
        await fulfillment(of: [entered], timeout: 2)
        transport.onDisconnectAwaited = nil
        await manager.disconnect(reason: .backgroundDrain)
        transport.nextResult = .success(54322)
        await manager.connect()
        gate.withLock { value in value?.resume(); value = nil }
        await old.value
        XCTAssertEqual(manager.state, .connected(localPort: 54322, via: .lan))
        XCTAssertNil(manager.reconnectCountdown)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testReadyDuringRevokedTeardownPreservesPairingAndReconnects() async throws {
        try await self.assertReadyDuringRevokedTeardownReconnects(TunnelError.revoked)
    }

    // Falsified by letting a refusal of the old credential stop the one that replaced it.
    @MainActor
    func testReadyDuringJournalRefusalTeardownPreservesPairingAndReconnects() async throws {
        try await self.assertReadyDuringRevokedTeardownReconnects(SessionError.revoked)
    }

    @MainActor
    private func assertReadyDuringRevokedTeardownReconnects(_ refusal: any Error) async throws {
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [.failure(refusal)]
        let entered = expectation(description: "revoked teardown entered")
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        transport.onDisconnectAwaited = {
            await withCheckedContinuation { continuation in
                gate.withLock { $0 = continuation }
                entered.fulfill()
            }
        }
        let manager = makeManager(transport: transport)
        let old = Task { await manager.connect() }
        await fulfillment(of: [entered], timeout: 2)
        let snapshot = manager.store.snapshot()
        let pairing = try XCTUnwrap(snapshot.pairing)
        let readyToken = Self.makeDeviceToken(instanceID: pairing.instanceID, jti: "new-ready")
        let accepted = try await manager.store.commitReadyAccess(
            relayOrigin: "https://new-relay.example.com",
            deviceToken: readyToken,
            expiresAt: "2036-01-01T00:00:00Z",
            pairingGen: snapshot.pairingGeneration,
            mutationGen: snapshot.accessMutationGeneration
        )
        XCTAssertTrue(accepted)
        transport.onDisconnectAwaited = nil
        gate.withLock { value in value?.resume(); value = nil }
        await old.value
        XCTAssertEqual(manager.store.snapshot().pairing?.relayEnrollment,
                       .enrolled(deviceToken: readyToken, expiresAt: "2036-01-01T00:00:00Z"))
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNotNil(manager.reconnectCountdown)
        await manager.disconnect(reason: .backgroundDrain)
    }

}

private extension EndpointCache {
    /// Keeps the cache busy until the test lets go.
    func holdForTesting(entered: DispatchSemaphore, until release: DispatchSemaphore) {
        entered.signal()
        release.wait()
    }
}

private final class TunnelTokenRefreshURLProtocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable {
        var responseData = Data()
        var statusCode = 200
        var error: URLError?
        var requestURLs: [String] = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func configure(responseData: Data = Data(), statusCode: Int = 200, error: URLError? = nil) {
        state.withLock {
            $0.responseData = responseData
            $0.statusCode = statusCode
            $0.error = error
            $0.requestURLs = []
        }
    }

    static func requestURLs() -> [String] {
        state.withLock { $0.requestURLs }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "relay.example.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let current = Self.state.withLock { state in
            state.requestURLs.append(self.request.url?.absoluteString ?? "")
            return state
        }
        if let error = current.error {
            self.client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(
            url: self.request.url!,
            statusCode: current.statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: current.responseData)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class NonHTTPProbeURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "127.0.0.1"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let response = URLResponse(
            url: self.request.url!,
            mimeType: "text/plain",
            expectedContentLength: 0,
            textEncodingName: nil
        )
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private extension NetworkPathStatus {
    static let satisfiedWiFi = NetworkPathStatus(
        isSatisfied: true,
        isWiFi: true,
        isCellular: false,
        isExpensive: false,
        isConstrained: false
    )

    static let unsatisfiedWiFi = NetworkPathStatus(
        isSatisfied: false,
        isWiFi: true,
        isCellular: false,
        isExpensive: false,
        isConstrained: false
    )

    static let satisfiedCellular = NetworkPathStatus(
        isSatisfied: true,
        isWiFi: false,
        isCellular: true,
        isExpensive: true,
        isConstrained: false
    )

    static let unsatisfiedCellular = NetworkPathStatus(
        isSatisfied: false,
        isWiFi: false,
        isCellular: true,
        isExpensive: true,
        isConstrained: false
    )
}
