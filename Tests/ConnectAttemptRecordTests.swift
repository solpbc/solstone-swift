// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SolstoneSPL
import XCTest
import os

/// A transport whose dials and teardowns finish only when the test says so, the way a real one
/// takes time over both. A teardown aborts the dial in flight, as the real one does.
@MainActor
private final class GatedTransport: Transporting {
    var mode: ConnectionMode? = .plDirect
    /// Runs once, the first time a finished dial's mode is read. That is after the manager's first
    /// check that the pairing is unchanged and before its last one.
    var onModeRead: (() -> Void)?
    var connectionMode: ConnectionMode? {
        let hook = self.onModeRead
        self.onModeRead = nil
        hook?()
        return self.mode
    }
    let generationSnapshot = TransportGenerationSnapshot(currentGeneration: 0, activeGeneration: nil, lastClosedGeneration: nil)
    private(set) var connectCount = 0
    private(set) var candidates: [TransportEndpoint] = []
    private(set) var disconnectCount = 0
    var holdsDisconnects = false
    var holdsBackgroundChange = false
    let backgroundChangeEntered = XCTestExpectation(description: "background change entered")
    private var connectEntered: [Int: XCTestExpectation] = [:]
    private var disconnectEntered: [Int: XCTestExpectation] = [:]
    private var pendingConnect: CheckedContinuation<Int, any Error>?
    private var heldDisconnects: [CheckedContinuation<Void, Never>] = []
    private var heldBackgroundChange: CheckedContinuation<Void, Never>?
    private var onDisconnect: (@Sendable ((any Error)?) -> Void)?
    private var onStageChange: (@Sendable (TransportStage) -> Void)?

    /// Fulfilled once the nth dial has started and is waiting.
    func dial(_ number: Int) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "dial \(number) entered")
        self.connectEntered[number] = expectation
        if number <= self.connectCount { expectation.fulfill() }
        return expectation
    }

    /// Fulfilled once the nth teardown has started.
    func teardown(_ number: Int) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "teardown \(number) entered")
        self.disconnectEntered[number] = expectation
        if number <= self.disconnectCount { expectation.fulfill() }
        return expectation
    }

    func connect(
        candidates: [TransportEndpoint],
        onDisconnect: @Sendable @escaping ((any Error)?) -> Void,
        onStageChange: @Sendable @escaping (TransportStage) -> Void
    ) async throws -> Int {
        self.connectCount += 1
        self.candidates = candidates
        self.onDisconnect = onDisconnect
        self.onStageChange = onStageChange
        let number = self.connectCount
        return try await withCheckedThrowingContinuation { continuation in
            self.pendingConnect = continuation
            self.connectEntered[number]?.fulfill()
        }
    }

    func finishConnect(_ result: Result<Int, any Error>) {
        let pending = self.pendingConnect
        self.pendingConnect = nil
        pending?.resume(with: result)
    }

    func disconnect() async {
        self.disconnectCount += 1
        self.disconnectEntered[self.disconnectCount]?.fulfill()
        if self.holdsDisconnects {
            await withCheckedContinuation { self.heldDisconnects.append($0) }
        }
        self.finishConnect(.failure(CancellationError()))
    }

    func releaseDisconnects() {
        self.holdsDisconnects = false
        let held = self.heldDisconnects
        self.heldDisconnects = []
        held.forEach { $0.resume() }
    }

    func setInBackground(_ inBackground: Bool) async {
        guard self.holdsBackgroundChange else { return }
        self.holdsBackgroundChange = false
        await withCheckedContinuation {
            self.heldBackgroundChange = $0
            self.backgroundChangeEntered.fulfill()
        }
    }

    func releaseBackgroundChange() {
        self.heldBackgroundChange?.resume()
        self.heldBackgroundChange = nil
    }

    func inboundActivitySnapshot() async -> UInt64 { 0 }

    func emit(_ stage: TransportStage) {
        self.onStageChange?(stage)
    }

    func drop(_ error: any Error) {
        self.onDisconnect?(error)
    }
}

nonisolated final class ConnectAttemptRecordTests: XCTestCase {
    private static let refused = AttemptOutcome.failed(.error(tunnel: "unreachable", session: "refused"))

    @MainActor
    private struct Rig {
        let transport = GatedTransport()
        let log: DiagnosticLog
        let recent: RecentConnectionLog
        let store: PairingCredentialStore
        let manager: TunnelManager

        init(
            connectDeadline: Duration = .seconds(30),
            pairing storedPairing: StoredPairing = ConnectAttemptRecordTests.pairing(),
            log: DiagnosticLog = DiagnosticLog(),
            recent: RecentConnectionLog = RecentConnectionLog(),
            fallbackScenePhase: @escaping @MainActor () -> TunnelScenePhase = { .active }
        ) {
            let pairing = OSAllocatedUnfairLock<StoredPairing?>(initialState: storedPairing)
            self.log = log
            self.recent = recent
            self.store = PairingCredentialStore(
                loadPairing: { pairing.withLock { $0 } },
                savePairing: { updated in pairing.withLock { $0 = updated } },
                deletePairing: { pairing.withLock { $0 = nil } }
            )
            self.manager = TunnelManager(
                transport: self.transport,
                endpointCache: EndpointCache(
                    fileURL: FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString, isDirectory: true)
                        .appendingPathComponent("endpoints.json")
                ),
                store: self.store,
                connectDeadline: connectDeadline,
                probeWatchdogPolicy: ProbeWatchdogPolicy(
                    healthyInterval: .seconds(60),
                    silentFailureLimit: 2,
                    activeInboundFailureLimit: 6
                ),
                fallbackScenePhase: fallbackScenePhase,
                diagnosticLog: self.log,
                recentConnections: recent,
                automaticallyReconnectOnCredentialReplacement: false
            )
        }

        var outcomes: [AttemptOutcome] { self.manager.archivedAttemptsForTesting.map(\.outcome) }

        /// The count, the history and the log agree that each attempt begun was recorded once.
        func assertRecordedOnce(
            begun: Int, abandoned: Int = 0, file: StaticString = #filePath, line: UInt = #line
        ) {
            XCTAssertEqual(self.outcomes.count, begun, "history", file: file, line: line)
            XCTAssertEqual(
                self.manager.attemptOutcomeCounts.values.reduce(0, +), begun, "counts", file: file, line: line
            )
            let prefix = AppStrings.ios_tunnel_attempt_logmessage("")
            XCTAssertEqual(
                self.log.events.filter { $0.message.hasPrefix(prefix) }.count, begun, "log lines", file: file, line: line
            )
            XCTAssertEqual(
                self.manager.attemptOutcomeCounts[.abandoned] ?? 0, abandoned, "abandoned", file: file, line: line
            )
        }
    }

    private static func pairing(
        instanceID: String = "instance-123",
        localEndpoints: [LocalEndpoint] = [LocalEndpoint(host: "journal-a.example", port: 7657, scope: "lan")]
    ) -> StoredPairing {
        let claims: [String: Any] = [
            "iss": "independent-issuer", "sub": "instance:\(instanceID)", "aud": "spl-relay",
            "scope": "session.dial", "ver": 2, "instance_id": instanceID,
            "iat": 1_767_225_600, "exp": 2_082_758_400, "jti": "attempt-record",
        ]
        let payload = try! JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return StoredPairing(
            instanceID: instanceID,
            homeLabel: "sol",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "a", count: 64))",
            clientCertPEM: "cert",
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .enrolled(deviceToken: "e30.\(payload).sig", expiresAt: nil),
            localEndpoints: localEndpoints,
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
    }

    /// Starts an attempt and returns once its dial is waiting on the test.
    @MainActor
    private func startDial(_ rig: Rig) async -> Task<Void, Never> {
        let entered = rig.transport.dial(rig.transport.connectCount + 1)
        let task = Task { await rig.manager.connect() }
        await fulfillment(of: [entered], timeout: 5)
        return task
    }

    @MainActor
    private func connectSuccessfully(_ rig: Rig) async {
        let attempt = await self.startDial(rig)
        rig.transport.finishConnect(.success(54321))
        await attempt.value
        XCTAssertTrue(rig.manager.state.isConnected)
    }

    @MainActor
    private func failConnect(_ rig: Rig, _ error: any Error = SessionError.refused) async {
        let attempt = await self.startDial(rig)
        rig.transport.finishConnect(.failure(error))
        await attempt.value
        rig.manager.cancelReconnect()
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "condition not reached", file: file, line: line)
    }

    // MARK: - Every way an attempt ends

    // Falsified by recording success before the watchdog is cancelled, or by a teardown after a
    // success recording the same attempt again.
    @MainActor
    func testSuccessIsRecordedOnceThroughTheDeadlineAndTheLaterTeardown() async throws {
        let rig = Rig(connectDeadline: .seconds(1))
        await self.connectSuccessfully(rig)
        XCTAssertEqual(rig.outcomes, [.connected])

        // Past the deadline: a watchdog still running would have had its say.
        try await Task.sleep(for: .milliseconds(1_300))
        await rig.manager.disconnect(reason: .backgroundDrain)

        XCTAssertEqual(rig.outcomes, [.connected])
        rig.assertRecordedOnce(begun: 1)
    }

    // Cancelling the watchdog wakes it, and whether it runs before the success is recorded is a
    // race, so this goes round many times. Falsified by a watchdog that records its deadline before
    // checking that it was cancelled.
    @MainActor
    func testACancelledWatchdogNeverTakesTheRecordFromASuccess() async {
        let rounds = 50
        // The default ring drops its oldest events before this many rounds are done.
        let rig = Rig(log: DiagnosticLog(capacity: rounds * 100))
        for _ in 0..<rounds {
            await self.connectSuccessfully(rig)
            await rig.manager.disconnect(reason: .backgroundDrain)
        }
        XCTAssertEqual(rig.manager.attemptOutcomeCounts, [.connected: rounds])
        rig.assertRecordedOnce(begun: rounds)
    }

    @MainActor
    func testDeadlineIsRecordedBeforeItsTeardown() async {
        let rig = Rig(connectDeadline: .seconds(1))
        rig.transport.holdsDisconnects = true
        let teardown = rig.transport.teardown(1)
        let attempt = await self.startDial(rig)
        rig.transport.emit(.awaitingBroker)

        await fulfillment(of: [teardown], timeout: 10)
        XCTAssertEqual(rig.outcomes, [.deadline])
        rig.transport.finishConnect(.success(54321))
        await attempt.value
        XCTAssertNil(rig.manager.activeConnection)
        rig.transport.releaseDisconnects()
        await self.waitUntil { rig.manager.state == .error(.unreachable) }
        rig.manager.cancelReconnect()
        rig.assertRecordedOnce(begun: 1)
        await rig.manager.disconnect(reason: .backgroundDrain)
        rig.assertRecordedOnce(begun: 1)
    }

    // Falsified by letting a deliberate end, arriving while the watchdog is still tearing down,
    // take the record from the deadline.
    @MainActor
    func testADisconnectDuringTheWatchdogsTeardownLeavesTheDeadlineOnRecord() async {
        let rig = Rig(connectDeadline: .seconds(1))
        rig.transport.holdsDisconnects = true
        let watchdogTeardown = rig.transport.teardown(1)
        let deliberateTeardown = rig.transport.teardown(2)
        let attempt = await self.startDial(rig)
        await fulfillment(of: [watchdogTeardown], timeout: 10)

        let disconnect = Task { await rig.manager.disconnect(reason: .backgroundDrain) }
        await fulfillment(of: [deliberateTeardown], timeout: 5)
        rig.transport.releaseDisconnects()
        await disconnect.value
        await attempt.value

        XCTAssertEqual(rig.outcomes, [.deadline])
        XCTAssertEqual(rig.manager.state, .disconnected)
        rig.assertRecordedOnce(begun: 1)
    }

    @MainActor
    func testAFailedConnectNamesTheErrorOnBothSidesOfTheMapping() async {
        let rig = Rig()
        await self.failConnect(rig, SessionError.refused)
        await self.failConnect(rig, SessionError.unreachable)
        await self.failConnect(rig, SessionError.transportFailed("free text"))
        await self.failConnect(rig, TunnelError.unknown("free text"))

        XCTAssertEqual(rig.outcomes, [
            Self.refused,
            .failed(.error(tunnel: "unreachable", session: "unreachable")),
            .failed(.error(tunnel: "unreachable", session: "transportFailed")),
            .failed(.error(tunnel: "unknown", session: nil)),
        ])
        rig.assertRecordedOnce(begun: 4)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by recording a failure only after its teardown has finished.
    @MainActor
    func testACancelDuringAFailuresTeardownLeavesTheFailureOnRecord() async {
        let rig = Rig()
        rig.transport.holdsDisconnects = true
        let teardown = rig.transport.teardown(1)
        let attempt = await self.startDial(rig)
        rig.transport.finishConnect(.failure(SessionError.refused))
        await fulfillment(of: [teardown], timeout: 5)

        rig.manager.cancelConnect(reason: .backgroundDrain)
        rig.transport.releaseDisconnects()
        await attempt.value

        XCTAssertEqual(rig.outcomes, [Self.refused])
        rig.assertRecordedOnce(begun: 1)
        await rig.manager.disconnect(reason: .backgroundDrain)
        rig.assertRecordedOnce(begun: 1)
    }

    // A dial the transport gave up on by itself, with nothing here having cancelled it.
    @MainActor
    func testATransportThatCancelsItselfIsAFailure() async {
        let rig = Rig()
        await self.failConnect(rig, CancellationError())

        XCTAssertEqual(rig.outcomes, [.failed(.error(tunnel: "unreachable", session: nil))])
        XCTAssertEqual(rig.manager.state, .error(.unreachable))
        rig.assertRecordedOnce(begun: 1)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // Falsified by recording success before the pairing it dialed with is checked again.
    @MainActor
    func testADialThatOutlivedItsPairingIsRejectedNotConnected() async throws {
        let rig = Rig()
        let attempt = await self.startDial(rig)
        try rig.store.applyPairing(Self.pairing(instanceID: "another-journal"))
        rig.transport.finishConnect(.success(54321))
        await attempt.value

        XCTAssertEqual(rig.outcomes, [.failed(.rejected)])
        rig.assertRecordedOnce(begun: 1)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // The same change, landing between the manager's two checks. Falsified by recording success
    // before the last of them.
    @MainActor
    func testAPairingChangeInTheLastStepBeforeConnectedIsRejectedToo() async {
        let rig = Rig()
        let attempt = await self.startDial(rig)
        var changed = false
        rig.transport.onModeRead = {
            changed = (try? rig.store.applyPairing(Self.pairing(instanceID: "another-journal"))) != nil
        }
        rig.transport.finishConnect(.success(54321))
        await attempt.value

        XCTAssertTrue(changed)
        XCTAssertEqual(rig.outcomes, [.failed(.rejected)])
        XCTAssertEqual(rig.recent.rows, [])
        rig.assertRecordedOnce(begun: 1)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testCancelConnectNamesWhoCancelled() async {
        let rig = Rig()
        let attempt = await self.startDial(rig)
        rig.manager.cancelConnect(reason: .backgroundDrain)
        await rig.manager.disconnect(reason: .ageGate)
        await attempt.value

        XCTAssertEqual(rig.outcomes, [.cancelled(by: .backgroundDrain)])
        rig.assertRecordedOnce(begun: 1)
    }

    @MainActor
    func testAPairingChangeMidAttemptCancelsItAndBeginsAnother() async {
        let rig = Rig()
        let first = await self.startDial(rig)
        let secondDial = rig.transport.dial(2)
        let change = Task { await rig.manager.reconnectAfterPairingChange() }
        await fulfillment(of: [secondDial], timeout: 5)
        rig.transport.finishConnect(.success(54321))
        await change.value
        await first.value

        XCTAssertEqual(rig.outcomes, [.cancelled(by: .pairingChanged), .connected])
        rig.assertRecordedOnce(begun: 2)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testLegacyBrokerStageDoesNotHideTransportCancellation() async {
        let rig = Rig()
        let first = await self.startDial(rig)
        rig.transport.emit(.awaitingBroker)
#if DEBUG && targetEnvironment(simulator)
        await self.waitUntil { rig.manager.integrationGateLastTransportStage == .awaitingBroker }
#endif
        rig.transport.finishConnect(.failure(CancellationError()))
        await first.value
        XCTAssertEqual(rig.manager.state, .error(.unreachable))

        await self.connectSuccessfully(rig)
        XCTAssertEqual(rig.outcomes, [.failed(.error(tunnel: "unreachable", session: nil)), .connected])
        rig.assertRecordedOnce(begun: 2)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - What a record keeps

    // The calls the app makes, in the order it makes them, when it drains in the background.
    @MainActor
    func testABackgroundDrainMidAttemptLeavesOneRecordAndNamesItself() async throws {
        let rig = Rig()
        await self.failConnect(rig)
        let failure = try XCTUnwrap(rig.manager.lastFailedAttempt)

        let attempt = await self.startDial(rig)
        rig.manager.cancelConnect(reason: .backgroundDrain)
        rig.manager.cancelReconnect()
        rig.manager.stopNetworkMonitoring()
        await rig.manager.disconnect(reason: .backgroundDrain)
        await attempt.value

        XCTAssertEqual(rig.outcomes, [Self.refused, .cancelled(by: .backgroundDrain)])
        XCTAssertEqual(rig.manager.lastAttempt?.outcome, .cancelled(by: .backgroundDrain))
        XCTAssertEqual(rig.manager.lastFailedAttempt, failure)
        rig.assertRecordedOnce(begun: 2)
        let disconnected = rig.log.events.filter { $0.message == AppStrings.ios_tunnel_disconnected() }
        XCTAssertEqual(disconnected.count, 1)
        XCTAssertEqual(disconnected.first?.detail?.hasSuffix(" by=backgroundDrain"), true)
    }

    @MainActor
    func testTheLastFailureOutlivesACancelAndASuccessButNotItsPairing() async throws {
        let rig = Rig(connectDeadline: .seconds(1))
        let timedOut = await self.startDial(rig)
        await timedOut.value
        await self.waitUntil { rig.manager.state == .error(.unreachable) }
        rig.manager.cancelReconnect()
        let deadline = try XCTUnwrap(rig.manager.lastFailedAttempt)
        XCTAssertEqual(deadline.outcome, .deadline)

        let cancelled = await self.startDial(rig)
        rig.manager.cancelConnect(reason: .backgroundDrain)
        await rig.manager.disconnect(reason: .backgroundDrain)
        await cancelled.value
        await self.connectSuccessfully(rig)

        XCTAssertEqual(rig.outcomes, [.deadline, .cancelled(by: .backgroundDrain), .connected])
        XCTAssertEqual(rig.manager.lastAttempt?.outcome, .connected)
        XCTAssertEqual(rig.manager.lastFailedAttempt, deadline)
        XCTAssertEqual(rig.recent.rows.count, 1)

        let nextDial = rig.transport.dial(rig.transport.connectCount + 1)
        let change = Task { await rig.manager.reconnectAfterPairingChange() }
        await fulfillment(of: [nextDial], timeout: 5)
        XCTAssertNil(rig.manager.lastAttempt)
        XCTAssertNil(rig.manager.lastFailedAttempt)
        XCTAssertEqual(rig.recent.rows, [])
        XCTAssertEqual(rig.manager.attemptOutcomeCounts[.deadline], 1)

        rig.transport.finishConnect(.success(54321))
        await change.value
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testForgettingThePairingClearsItsReportsAndRows() async throws {
        let rig = Rig()
        await self.failConnect(rig)
        await self.connectSuccessfully(rig)
        XCTAssertEqual(rig.recent.rows.count, 1)

        let lease = try rig.store.beginPairingInvalidation()
        XCTAssertTrue(try rig.store.clearPairing(invalidation: lease))
        await rig.manager.disconnectIfPairingInvalidated(generation: rig.store.snapshot().pairingGeneration)

        XCTAssertNil(rig.manager.lastAttempt)
        XCTAssertNil(rig.manager.lastFailedAttempt)
        XCTAssertEqual(rig.recent.rows, [])
        XCTAssertEqual(rig.manager.attemptOutcomeCounts, [.failed: 1, .connected: 1])
    }

    // The reconnect counters are the status screen's, and a deliberate disconnect resets them. The
    // attempt counts sit beside them and change nothing about that.
    @MainActor
    func testReconnectCountersStillRestartAfterADeliberateDisconnect() async {
        let rig = Rig(connectDeadline: .seconds(1))
        let timedOut = await self.startDial(rig)
        await timedOut.value
        await self.waitUntil { rig.manager.state == .error(.unreachable) }
        await rig.manager.disconnect(reason: .backgroundDrain)
        XCTAssertEqual(rig.manager.state, .disconnected)

        await self.connectSuccessfully(rig)

        XCTAssertEqual(rig.manager.reconnectCount, 0)
        XCTAssertEqual(rig.manager.reconnectReasonCounts, [:])
        XCTAssertEqual(rig.manager.attemptOutcomeCounts, [.deadline: 1, .connected: 1])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testADeadlineBeforeTheDialHasNoDialAndNoNetworkUntilOneIsReported() async throws {
        let rig = Rig(connectDeadline: .seconds(1), fallbackScenePhase: { .background })
        rig.transport.holdsBackgroundChange = true
        XCTAssertNil(rig.manager.currentPathStatus)
        let attempt = Task { await rig.manager.connect() }
        await fulfillment(of: [rig.transport.backgroundChangeEntered], timeout: 5)
        await self.waitUntil { rig.manager.lastAttempt != nil }
        rig.transport.releaseBackgroundChange()
        await attempt.value

        let report = try XCTUnwrap(rig.manager.lastAttempt)
        XCTAssertEqual(report.outcome, .deadline)
        XCTAssertEqual(report.network, .unknown)
        XCTAssertEqual(report.dialedCount, 0)
        XCTAssertEqual(report.dialCount, 0)
        XCTAssertNil(report.dialStartedAt)
        XCTAssertEqual(report.candidates, [])
        let formatter = DiagnosticTimestamp.makeFormatter()
        let ended = formatter.string(from: report.endedAt)
        XCTAssertEqual(report.detailLines(formatter: formatter), [
            AppStrings.ios_tunnel_attempt_started(formatter.string(from: report.startedAt)),
            AppStrings.ios_tunnel_attempt_notdialed(),
            AppStrings.ios_tunnel_attempt_ended(ended),
            AppStrings.ios_tunnel_attempt_outcome("deadline"),
            AppStrings.ios_tunnel_attempt_network("unknown"),
        ])
        await rig.manager.disconnect(reason: .backgroundDrain)
        rig.assertRecordedOnce(begun: 1)
    }

    @MainActor
    func testASuccessReportNamesTheRouteThatWon() async throws {
        let rig = Rig()
        rig.manager.forceNetworkStatus(isSatisfied: true, isWiFi: false)
        let attempt = await self.startDial(rig)
        rig.transport.emit(.attemptEvent(TunnelAttemptEvent(route: .relay, ordinal: 1, phase: .started)))
        rig.transport.emit(.attemptEvent(TunnelAttemptEvent(route: .directPinned, ordinal: 0, phase: .started)))
        rig.transport.emit(.attemptEvent(TunnelAttemptEvent(
            route: .directPinned, ordinal: 0, phase: .selected(elapsedMilliseconds: 0)
        )))
        await self.waitUntil { rig.manager.connectedAddress != nil }
        rig.transport.finishConnect(.success(54321))
        await attempt.value

        let report = try XCTUnwrap(rig.manager.lastAttempt)
        XCTAssertEqual(report.outcome, .connected)
        XCTAssertEqual(report.selectedOrdinal, 0)
        XCTAssertEqual(report.network, .cellular)
        XCTAssertEqual(report.dialedCount, 2)
        XCTAssertEqual(report.dialCount, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(report.dialStartedAt), report.startedAt)
        XCTAssertEqual(report.candidates, [
            .init(
                ordinal: 0, route: .directPinned, address: "journal-a.example:7657",
                phase: .selected(elapsedMilliseconds: 0)
            ),
            .init(ordinal: 1, route: .relay, address: "relay.example.com", phase: .started),
        ])
        XCTAssertEqual(rig.recent.rows.map(\.route), ["direct(lan)"])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// Reports a failure for one route, the way a finished dial does.
    @MainActor
    private func emitFailure(_ rig: Rig, route: TunnelAttemptRoute, ordinal: Int) {
        rig.transport.emit(.attemptEvent(TunnelAttemptEvent(route: route, ordinal: ordinal, phase: .started)))
        rig.transport.emit(.attemptEvent(TunnelAttemptEvent(
            route: route, ordinal: ordinal, phase: .failed(.unreachable, elapsedMilliseconds: 0)
        )))
    }

    // A private address is a candidate twice and dialed once. Falsified by counting candidates.
    @MainActor
    func testAPrivateAddressListedTwiceCountsAsOneDial() async throws {
        let rig = Rig(pairing: Self.pairing(
            localEndpoints: [LocalEndpoint(host: "192.168.1.20", port: 7657, scope: "lan")]
        ))
        let attempt = await self.startDial(rig)
        let sorted = CandidateOrdering.sorted(rig.transport.candidates, preferredEndpoint: nil)
        XCTAssertEqual(sorted.count, 3)
        let relay = try XCTUnwrap(sorted.firstIndex { if case .relay = $0 { true } else { false } })

        // The transport reports a direct dial against the first candidate with its address.
        self.emitFailure(rig, route: .directPinned, ordinal: 0)
        self.emitFailure(rig, route: .relay, ordinal: relay)
        await self.waitUntil { rig.log.events.contains { $0.message.hasPrefix("candidate \(relay): relay failed") } }
        rig.transport.finishConnect(.failure(SessionError.unreachable))
        await attempt.value
        rig.manager.cancelReconnect()

        let report = try XCTUnwrap(rig.manager.lastFailedAttempt)
        XCTAssertEqual(report.dialedCount, 2)
        XCTAssertEqual(report.reportedCount, 2)
        XCTAssertEqual(report.candidates.map(\.address), ["192.168.1.20:7657", "relay.example.com"])
        XCTAssertTrue(
            rig.manager.diagnosticSnapshotLines().contains("  \(AppStrings.ios_tunnel_attempt_routesheard("2", "2"))")
        )
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testDialedCountFollowsTheTransportsOwnRules() throws {
        let relay = TransportEndpoint.relay(
            endpoint: try XCTUnwrap(URL(string: "wss://relay.example.com")), instanceID: "instance-123", deviceToken: "token"
        )
        XCTAssertEqual(TunnelManager.dialedCount(for: []), 0)
        XCTAssertEqual(TunnelManager.dialedCount(for: [relay, relay]), 1)
        XCTAssertEqual(TunnelManager.dialedCount(for: [
            .lan(host: "192.168.1.20", port: 7657, scope: "lan"),
            .lan(host: "192.168.1.20", port: 7657, scope: "lan", unpinnedInterface: true),
            .lan(host: "192.168.1.20", port: 7657, scope: "vpn"),
            .lan(host: "192.168.1.20", port: 7658, scope: "lan"),
            .lan(host: "192.168.1.21", port: 65_536, scope: "lan"),
        ]), 2)
    }

    // The report lists only the first few routes. Falsified by counting the listed ones.
    @MainActor
    func testTheReportedCountIncludesRoutesTheReportDoesNotList() async throws {
        let rig = Rig(pairing: Self.pairing(
            localEndpoints: (0..<7).map { LocalEndpoint(host: "journal-\($0).example", port: 7657, scope: "lan") }
        ))
        let attempt = await self.startDial(rig)
        for ordinal in 0..<7 {
            self.emitFailure(rig, route: .directPinned, ordinal: ordinal)
        }
        self.emitFailure(rig, route: .relay, ordinal: 7)
        rig.transport.emit(.attemptUpdatesFinished)
        await self.waitUntil { rig.log.events.contains { $0.message.hasPrefix("candidate telemetry:") } }
        rig.transport.finishConnect(.failure(SessionError.unreachable))
        await attempt.value
        rig.manager.cancelReconnect()

        let report = try XCTUnwrap(rig.manager.lastFailedAttempt)
        XCTAssertEqual(report.candidates.count, 6)
        XCTAssertEqual(report.dialedCount, 8)
        XCTAssertTrue(
            report.detailLines(formatter: DiagnosticTimestamp.makeFormatter())
                .contains(AppStrings.ios_tunnel_attempt_routesheard("8", "8"))
        )
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - Timestamps

    @MainActor
    func testEveryLogEventAndLinkEventInTheSnapshotHasAMillisecondTimeAndNumericOffset() async throws {
        let rig = Rig()
        await self.failConnect(rig)
        await self.connectSuccessfully(rig)
        await rig.manager.disconnect(reason: .backgroundDrain)
        rig.log.noteJournalLinkEvent(.transportClosed)

        let lines = rig.log.snapshot(tunnel: rig.manager).components(separatedBy: "\n")
        let separator = try XCTUnwrap(lines.lastIndex(of: "---"))
        let eventLines = lines[(separator + 1)...]
        XCTAssertEqual(eventLines.count, rig.log.events.count)
        let time = #"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} [+-]\d{2}:\d{2}"#
        XCTAssertNotNil(lines[1].range(of: "^\(time)$", options: .regularExpression), lines[1])
        for line in eventLines {
            XCTAssertNotNil(line.range(of: #"^\[\#(time)\] "#, options: .regularExpression), line)
        }
        let linkLine = rig.log.journalLinkReport()
        XCTAssertNotNil(linkLine.range(of: "^\(time) tunnel\\.transport_closed", options: .regularExpression), linkLine)
        XCTAssertTrue(lines.contains { $0.contains(linkLine) })
    }

    func testTheTimestampKeepsMillisecondsAndWritesTheOffsetInDigits() throws {
        let formatter = DiagnosticTimestamp.makeFormatter()
        formatter.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 19_800))
        XCTAssertEqual(
            formatter.string(from: Date(timeIntervalSince1970: 1_767_225_600.25)),
            "2026-01-01 05:30:00.250 +05:30"
        )
        formatter.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        XCTAssertEqual(
            formatter.string(from: Date(timeIntervalSince1970: 1_767_225_600.25)),
            "2026-01-01 00:00:00.250 +00:00"
        )
    }

    // MARK: - Recent connections

    @MainActor
    private func withStoredLog(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let suite = "ConnectAttemptRecordTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults)
    }

    private static let day = Date(timeIntervalSince1970: 1_767_225_600)

    @MainActor
    func testRecentConnectionsPersistAndKeepTheLastTen() async throws {
        try await self.withStoredLog { defaults in
            let log = RecentConnectionLog(defaults: defaults)
            for index in 0..<12 {
                let start = Self.day.addingTimeInterval(Double(index) * 60)
                log.open(route: "relay", network: .cellular, at: start)
                log.close(
                    reason: DisconnectReason.backgroundDrain.rawValue,
                    lastHeardAt: start.addingTimeInterval(5),
                    at: start.addingTimeInterval(10)
                )
            }
            XCTAssertEqual(log.rows.count, RecentConnectionLog.capacity)
            XCTAssertEqual(log.rows.first?.connectedAt, Self.day.addingTimeInterval(120))

            let relaunched = RecentConnectionLog(defaults: defaults)
            XCTAssertEqual(relaunched.rows, log.rows)

            relaunched.clear()
            XCTAssertEqual(RecentConnectionLog(defaults: defaults).rows, [])
        }
    }

    @MainActor
    func testAnUnreadableOrNewerStoredLogStartsEmpty() async throws {
        try await self.withStoredLog { defaults in
            for blob in [#"{"version":1,"rows":[{"#, #"{"version":99,"rows":[]}"#, "[]"] {
                defaults.set(Data(blob.utf8), forKey: RecentConnectionLog.storageKey)
                let log = RecentConnectionLog(defaults: defaults)
                XCTAssertEqual(log.rows, [], blob)
                log.open(route: "relay", network: .wifi, at: Self.day)
                XCTAssertEqual(log.rows.count, 1, blob)
            }
        }
    }

    @MainActor
    func testOpeningOverAnOpenRowClosesItAsNotRecorded() {
        let log = RecentConnectionLog()
        log.open(route: "relay", network: .wifi, at: Self.day)
        log.open(route: "direct", network: .wifi, at: Self.day.addingTimeInterval(60))

        XCTAssertEqual(log.rows.map(\.endReason), [RecentConnection.notRecorded, nil])
        XCTAssertNil(log.rows[0].endNoticedAt)
    }

    func testOnlyTheJournalsKnownScopesAreWrittenDown() {
        XCTAssertEqual(RecentConnection.directRoute(scope: "lan"), "direct(lan)")
        XCTAssertEqual(RecentConnection.directRoute(scope: "ula"), "direct(ula)")
        XCTAssertEqual(RecentConnection.directRoute(scope: "vpn"), "direct(vpn)")
        XCTAssertEqual(RecentConnection.directRoute(scope: ""), "direct")
        XCTAssertEqual(RecentConnection.directRoute(scope: "192.168.1.20"), "direct")
        XCTAssertEqual(RecentConnection.directRoute(scope: nil), "direct")
    }

    // Falsified by closing the row after the teardown has cleared when the journal was last heard.
    @MainActor
    func testBothWaysAConnectionEndsKeepWhenTheJournalWasLastHeard() async {
        let rig = Rig()
        rig.transport.mode = .plViaSpl
        rig.manager.forceNetworkStatus(isSatisfied: true, isWiFi: false)

        await self.connectSuccessfully(rig)
        rig.manager.lastHeardAt = Self.day
        let teardown = rig.transport.teardown(rig.transport.disconnectCount + 1)
        rig.transport.drop(SessionError.transportFailed("free text"))
        await fulfillment(of: [teardown], timeout: 5)
        await self.waitUntil { rig.manager.reconnectCountdown != nil }
        rig.manager.cancelReconnect()
        XCTAssertNil(rig.manager.lastHeardAt)

        await self.connectSuccessfully(rig)
        rig.manager.lastHeardAt = Self.day.addingTimeInterval(60)
        await rig.manager.disconnect(reason: .calendarRefresh)
        XCTAssertNil(rig.manager.lastHeardAt)

        let rows = rig.recent.rows
        XCTAssertEqual(rows.map(\.endReason), [
            ReconnectReasonBucket.transportClosed.rawValue, DisconnectReason.calendarRefresh.rawValue,
        ])
        XCTAssertEqual(rows.map(\.lastAliveAt), [Self.day, Self.day.addingTimeInterval(60)])
        XCTAssertEqual(rows.map(\.route), ["relay", "relay"])
        XCTAssertEqual(rows.map(\.network), [.cellular, .cellular])
        XCTAssertTrue(rows.allSatisfy { $0.endNoticedAt != nil })
    }

    @MainActor
    func testAConnectionTheAppDidNotComeBackFromKeepsWhenItWasLastAlive() async throws {
        try await self.withStoredLog { defaults in
            let rig = Rig(recent: RecentConnectionLog(defaults: defaults))
            await self.connectSuccessfully(rig)
            rig.manager.lastHeardAt = Self.day
            rig.manager.receiveScenePhase(.background)

            let relaunched = RecentConnectionLog(defaults: defaults)
            XCTAssertEqual(relaunched.rows.count, 1)
            XCTAssertEqual(relaunched.rows.first?.lastAliveAt, Self.day)
            XCTAssertEqual(relaunched.rows.first?.endReason, RecentConnection.notRecorded)
            XCTAssertNil(relaunched.rows.first?.endNoticedAt)
            await rig.manager.disconnect(reason: .backgroundDrain)
        }
    }
}
