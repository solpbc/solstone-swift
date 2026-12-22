// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SolstoneSPL
import XCTest

/// The owner opens the journal while the tunnel is asleep between retries.
@MainActor
final class TunnelOpenWakeTests: XCTestCase {
    /// When each dial started, in milliseconds of the fake clock.
    private final class DialLog {
        var times: [Int] = []
        /// The test is keeping a dial open, so nothing should wait for it to end.
        var isHeld = false
    }

    /// Holds a dial open whatever the manager does to it.
    @MainActor private final class Gate {
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            await withCheckedContinuation { self.waiter = $0 }
        }

        func open() {
            self.waiter?.resume()
            self.waiter = nil
        }
    }

    private final class PathFeed: PathMonitoringSource, @unchecked Sendable {
        private var handler: (@Sendable (NetworkPathStatus) -> Void)?

        func start(onPathChange: @Sendable @escaping (NetworkPathStatus) -> Void) { self.handler = onPathChange }
        func stop() { self.handler = nil }

        func send(isSatisfied: Bool) {
            self.handler?(NetworkPathStatus(
                isSatisfied: isSatisfied, isWiFi: true, isCellular: false, isExpensive: false, isConstrained: false
            ))
        }
    }

    private struct Rig {
        let manager: TunnelManager
        let transport: MockCFTunnelTransport
        let clock: FakeTunnelClock
        let start: ContinuousClock.Instant
        let dials: DialLog
        let path: PathFeed

        @MainActor var now: Int { Int(self.start.duration(to: self.clock.monotonicNow()) / .milliseconds(1)) }
    }

    /// Every dial fails unless the test says otherwise. No jitter, so the passive dials of a journal
    /// that never answers start at 0, 1, 6, 16, 46 and 76 seconds.
    private func makeRig(
        connectDeadline: Duration = .seconds(600),
        ageGate: AgeSignalGate = AgeSignalGate(isEnabled: false, store: .appGroup)
    ) -> Rig {
        let clock = FakeTunnelClock()
        let transport = MockCFTunnelTransport()
        transport.nextResult = .failure(.unreachable)
        let pairing = StoredPairing(
            instanceID: "instance-123",
            homeLabel: "sol",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "a", count: 64))",
            clientCertPEM: "cert",
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .unavailable,
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8676, scope: "")],
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
        let path = PathFeed()
        let manager = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent("endpoints.json")),
            pathMonitor: PathMonitor(source: path),
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {},
            connectDeadline: connectDeadline,
            clock: clock,
            random: { _ in 1.0 },
            ageGate: ageGate
        )
        manager.receiveScenePhase(.active)
        let start = clock.monotonicNow()
        let dials = DialLog()
        transport.onConnectInvoked = { @MainActor in
            dials.times.append(Int(start.duration(to: clock.monotonicNow()) / .milliseconds(1)))
        }
        return Rig(manager: manager, transport: transport, clock: clock, start: start, dials: dials, path: path)
    }

    /// Lets what a step set off finish: a dial nobody is holding ends, and the timer sleeps again.
    private func settle(_ rig: Rig) async {
        for _ in 0..<5 { await Task.yield() }
        for _ in 0..<500 {
            try? await Task.sleep(for: .milliseconds(1))
            if rig.dials.isHeld || rig.transport.suspendConnectUntilDisconnect { return }
            let isDialing = rig.manager.state == .connecting
            let isTimerBetweenSleeps = rig.manager.reconnectCountdown != nil && rig.clock.pendingSleeperCount == 0
            if !isDialing, !isTimerBetweenSleeps { return }
        }
    }

    /// The path monitor waits a moment of real time before it passes a change on.
    private func setNetwork(_ rig: Rig, isUp: Bool) async {
        rig.path.send(isSatisfied: isUp)
        for _ in 0..<200 where rig.manager.isNetworkSatisfied != isUp {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rig.manager.isNetworkSatisfied, isUp)
        await self.settle(rig)
    }

    /// Steps of 250 ms, because the retry timer sleeps a second at a time.
    private func run(_ rig: Rig, until milliseconds: Int) async {
        while rig.now < milliseconds {
            await rig.clock.advance(by: .milliseconds(min(250, milliseconds - rig.now)))
            await self.settle(rig)
        }
    }

    // MARK: - The wake

    func testOpenDialsNowWhileARetryIsAsleep() async {
        let rig = self.makeRig()
        for _ in 0..<4 {
            rig.manager.cancelReconnect()
            await rig.manager.connect()
        }
        XCTAssertEqual(rig.manager.lastScheduledReconnectDelay, .seconds(30))
        XCTAssertEqual(rig.manager.reconnectCountdown, 30)
        // The journal is back, just after a refused attempt.
        rig.transport.nextResult = .success(5_400)

        await rig.manager.wakeForOpen()

        XCTAssertEqual(rig.transport.connectCallCount, 5)
        XCTAssertNotNil(rig.manager.activeConnection)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// A path change before any attempt also arms a retry, and that one can be woken too.
    func testOpenDialsNowWhileARetryArmedByThePathIsAsleep() async {
        let rig = self.makeRig()
        rig.manager.startNetworkMonitoring()
        await self.setNetwork(rig, isUp: true)
        XCTAssertEqual(rig.manager.state, .disconnected)
        XCTAssertEqual(rig.manager.reconnectCountdown, 1)

        await rig.manager.wakeForOpen()
        await self.run(rig, until: 7_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 6_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testAWokenDialReplacesTheSleepingRetryRatherThanAddingASecond() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 3_000)
        rig.transport.nextResult = .success(5_400)
        await rig.manager.wakeForOpen()
        XCTAssertNotNil(rig.manager.activeConnection)

        await self.run(rig, until: 40_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - The passive schedule

    func testPassiveDialsKeepTheirTable() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 80_000)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 6_000, 16_000, 46_000, 76_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// An early tap that fails must not push the next retry later than it would have been.
    func testAFailedWakeLeavesEveryPassiveDialWhereItWas() async {
        for tap in [500, 3_000, 5_750, 9_250, 20_000, 45_750] {
            let rig = self.makeRig()
            await rig.manager.connect()
            await self.run(rig, until: tap)
            let earned = rig.manager.lastScheduledReconnectDelay
            await rig.manager.wakeForOpen()
            XCTAssertEqual(rig.manager.lastScheduledReconnectDelay, earned)
            XCTAssertNotNil(rig.manager.reconnectCountdown)
            await self.run(rig, until: 80_000)
            XCTAssertEqual(
                rig.dials.times,
                ([0, 1_000, 6_000, 16_000, 46_000, 76_000] + [tap]).sorted(),
                "tap at \(tap) ms"
            )
            await rig.manager.disconnect(reason: .backgroundDrain)
        }
    }

    func testAWokenDialThatOutlastsTheRetryCountsAsThatRetry() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 3_000)
        rig.transport.suspendConnectUntilDisconnect = true
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.settle(rig)
        await self.run(rig, until: 8_000)
        XCTAssertEqual(rig.manager.state, .connecting)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000])
        rig.transport.suspendConnectUntilDisconnect = false
        rig.transport.failSuspendedConnect(error: SessionError.unreachable)
        await wake.value

        await self.run(rig, until: 50_000)

        // The retry due at 6 s was this dial, so the next delay is the table's 10 s, then 30 s.
        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000, 18_000, 48_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// The watchdog runs on the real clock, so the fake one stands still while it fires.
    private func waitForWatchdog(_ rig: Rig, dials: Int) async {
        for _ in 0..<200 where rig.manager.state != .error(.unreachable) || rig.dials.times.count < dials {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rig.manager.state, .error(.unreachable))
        XCTAssertEqual(rig.dials.times.count, dials)
    }

    func testAWokenDialTheWatchdogEndsLeavesTheRetryStanding() async {
        let rig = self.makeRig(connectDeadline: .milliseconds(100))
        await rig.manager.connect()
        await self.run(rig, until: 3_000)
        rig.transport.suspendConnectUntilDisconnect = true
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.waitForWatchdog(rig, dials: 3)
        rig.transport.suspendConnectUntilDisconnect = false

        await self.run(rig, until: 15_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000, 6_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
        await wake.value
    }

    /// The retry comes due at 6 s, but the dial the watchdog ended takes until 9 s to close. A retry
    /// that fired in between would be skipped, and nothing would dial again.
    func testARetryDueWhileTheWokenDialIsClosingWaitsForIt() async {
        let rig = self.makeRig(connectDeadline: .milliseconds(100))
        await rig.manager.connect()
        await self.run(rig, until: 5_500)
        let record = rig.transport.onConnectInvoked
        let gate = Gate()
        rig.dials.isHeld = true
        rig.transport.onConnectInvoked = { @MainActor in
            await record?()
            await gate.wait()
        }
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.waitForWatchdog(rig, dials: 3)
        rig.transport.onConnectInvoked = record

        await self.run(rig, until: 8_000)
        await rig.manager.wakeForOpen()
        await self.run(rig, until: 9_000)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 5_500])

        gate.open()
        rig.dials.isHeld = false
        await wake.value
        await self.settle(rig)
        await self.run(rig, until: 20_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 5_500, 9_000, 19_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// The other order: the dial closes while the watchdog is still tearing the transport down. That
    /// teardown is part of the dial, so the dial counts as the retry and the next step follows.
    func testARetryDueDuringTheWatchdogsTeardownMovesToTheNextStep() async {
        let rig = self.makeRig(connectDeadline: .milliseconds(100))
        await rig.manager.connect()
        await self.run(rig, until: 5_500)
        let gate = Gate()
        rig.dials.isHeld = true
        rig.transport.suspendConnectUntilDisconnect = true
        let closes = rig.transport.disconnectCallCount
        rig.transport.onDisconnectAwaited = { @MainActor in await gate.wait() }
        let wake = Task { await rig.manager.wakeForOpen() }
        for _ in 0..<200 where rig.transport.disconnectCallCount == closes {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rig.manager.state, .connecting)

        await self.run(rig, until: 6_500)
        rig.transport.onDisconnectAwaited = nil
        rig.transport.suspendConnectUntilDisconnect = false
        rig.transport.failSuspendedConnect(error: SessionError.unreachable)
        await wake.value
        await self.settle(rig)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 5_500])

        gate.open()
        rig.dials.isHeld = false
        await self.settle(rig)
        await self.run(rig, until: 17_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 5_500, 16_500])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// A path change replaces the retry that is waiting for the dial to close. The old one must not
    /// dial when that dial finally does.
    func testAPathChangeReplacesARetryWaitingForTheWokenDialToClose() async {
        let rig = self.makeRig(connectDeadline: .milliseconds(100))
        await rig.manager.connect()
        rig.manager.startNetworkMonitoring()
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 5_500)
        let record = rig.transport.onConnectInvoked
        let gate = Gate()
        rig.dials.isHeld = true
        rig.transport.onConnectInvoked = { @MainActor in
            await record?()
            await gate.wait()
        }
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.waitForWatchdog(rig, dials: 3)
        rig.transport.onConnectInvoked = record

        await self.run(rig, until: 7_000)
        await self.setNetwork(rig, isUp: false)
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 8_000)
        gate.open()
        rig.dials.isHeld = false
        await wake.value
        await self.settle(rig)
        await self.run(rig, until: 13_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 5_500, 12_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testAWokenDialThatIsCancelledLeavesTheRetryStanding() async {
        let rig = self.makeRig()
        rig.transport.queuedResults = [
            .failure(SessionError.unreachable), .failure(SessionError.unreachable), .failure(CancellationError()),
        ]
        await rig.manager.connect()
        await self.run(rig, until: 3_000)
        await rig.manager.wakeForOpen()
        await self.run(rig, until: 7_000)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000, 6_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// Without a tap the returning network also starts the earned delay over, from its return.
    func testANetworkThatDropsDuringAWokenDialAndReturnsKeepsTheEarnedDelay() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        rig.manager.startNetworkMonitoring()
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 3_000)
        rig.transport.suspendConnectUntilDisconnect = true
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.settle(rig)
        await self.setNetwork(rig, isUp: false)
        rig.transport.suspendConnectUntilDisconnect = false
        rig.transport.failSuspendedConnect(error: SessionError.unreachable)
        await wake.value

        await self.run(rig, until: 4_000)
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 20_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000, 9_000, 19_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testARetryThatStoodBehindAWokenDialDoesNotDialWithTheNetworkDown() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        rig.manager.startNetworkMonitoring()
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 3_000)
        rig.transport.suspendConnectUntilDisconnect = true
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.settle(rig)
        await self.setNetwork(rig, isUp: false)
        rig.transport.suspendConnectUntilDisconnect = false
        rig.transport.failSuspendedConnect(error: SessionError.unreachable)
        await wake.value

        await self.run(rig, until: 10_000)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000])

        // Its return arms the next step, as it does when nobody tapped.
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 21_000)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000, 20_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - When the old retry no longer applies

    func testAWokenConnectionThatDropsStartsTheTableAgain() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 20_000)
        rig.transport.nextResult = .success(5_400)
        await rig.manager.wakeForOpen()
        XCTAssertNotNil(rig.manager.activeConnection)
        rig.transport.nextResult = .failure(.unreachable)

        rig.transport.simulateDisconnect(attempt: rig.transport.connectCallCount)
        await self.settle(rig)
        await self.run(rig, until: 27_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 6_000, 16_000, 20_000, 21_000, 26_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// "try again" starts the table over, mid-dial included.
    func testAManualRetryDuringAWokenDialStartsTheTableAgain() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 20_000)
        rig.transport.suspendConnectUntilDisconnect = true
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.settle(rig)
        await rig.manager.retryNow()
        rig.transport.suspendConnectUntilDisconnect = false
        rig.transport.failSuspendedConnect(error: SessionError.unreachable)
        await wake.value

        await self.run(rig, until: 27_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 6_000, 16_000, 20_000, 21_000, 26_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testARefusalOfTheWokenDialEndsTheSleepingRetry() async {
        for refusal in [SessionError.revoked, .refusalsExhausted] {
            let rig = self.makeRig()
            rig.transport.queuedResults = [.failure(SessionError.unreachable), .failure(refusal)]
            await rig.manager.connect()
            await self.run(rig, until: 500)
            await rig.manager.wakeForOpen()
            XCTAssertNil(rig.manager.reconnectCountdown, "\(refusal)")
            await self.run(rig, until: 40_000)
            XCTAssertEqual(rig.dials.times, [0, 500], "\(refusal)")
            await rig.manager.disconnect(reason: .backgroundDrain)
        }
    }

    func testAWokenDialThatIsTheThirdNotEntitledEndsTheSleepingRetry() async {
        let rig = self.makeRig()
        rig.transport.queuedResults = Array(repeating: .failure(SessionError.notEntitled), count: 3)
        await rig.manager.connect()
        await self.run(rig, until: 3_000)
        await rig.manager.wakeForOpen()
        XCTAssertNil(rig.manager.reconnectCountdown)
        await self.run(rig, until: 20_000)
        await rig.manager.wakeForOpen()
        await self.run(rig, until: 40_000)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - Joining

    func testOpenJoinsADialAlreadyRunning() async {
        let rig = self.makeRig()
        rig.transport.suspendConnectUntilDisconnect = true
        let dial = Task { await rig.manager.connect() }
        await self.settle(rig)
        XCTAssertEqual(rig.manager.state, .connecting)

        for _ in 0..<5 { await rig.manager.wakeForOpen() }

        XCTAssertEqual(rig.transport.connectCallCount, 1)
        XCTAssertEqual(rig.transport.disconnectCallCount, 0)
        rig.transport.completeSuspendedConnect(port: 5_400)
        await dial.value
        XCTAssertNotNil(rig.manager.activeConnection)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testOpenLeavesAWaitForTheJournalAlone() async {
        let rig = self.makeRig()
        rig.transport.emitAwaitingBrokerBeforeResult = true
        rig.transport.suspendAfterAwaitingBroker = true
        let dial = Task { await rig.manager.connect() }
        await self.settle(rig)
        XCTAssertEqual(rig.manager.state, .waitingForHome)

        await rig.manager.wakeForOpen()

        XCTAssertEqual(rig.manager.state, .waitingForHome)
        XCTAssertEqual(rig.transport.connectCallCount, 1)
        XCTAssertEqual(rig.transport.disconnectCallCount, 0)
        await rig.manager.disconnect(reason: .backgroundDrain)
        await dial.value
    }

    func testOpenLeavesALiveConnectionAlone() async {
        let rig = self.makeRig()
        rig.transport.nextResult = .success(5_400)
        await rig.manager.connect()
        let before = rig.manager.activeConnection

        await rig.manager.wakeForOpen()

        XCTAssertEqual(rig.manager.activeConnection?.epoch, before?.epoch)
        XCTAssertEqual(rig.transport.connectCallCount, 1)
        XCTAssertEqual(rig.transport.disconnectCallCount, 0)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testAWokenDialThatReachesTheJournalWaitIsTheOnlyOne() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 3_000)
        rig.transport.emitAwaitingBrokerBeforeResult = true
        rig.transport.suspendAfterAwaitingBroker = true
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.settle(rig)
        XCTAssertEqual(rig.manager.state, .waitingForHome)

        // Past the retry's 6 s, and with another tap.
        await self.run(rig, until: 32_000)
        await rig.manager.wakeForOpen()
        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000])

        // The wait's own 30 s cadence is the next dial.
        await self.run(rig, until: 40_000)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 3_000, 33_000])
        XCTAssertEqual(rig.manager.state, .waitingForHome)
        await rig.manager.disconnect(reason: .backgroundDrain)
        await wake.value
    }

    /// Joined taps must not use up the limit either: the last one here still dials.
    func testTapsDuringAWokenDialJoinIt() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 20_000)
        rig.transport.suspendConnectUntilDisconnect = true
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.settle(rig)
        for tap in [22_000, 24_000] {
            await self.run(rig, until: tap)
            await rig.manager.wakeForOpen()
        }
        rig.transport.suspendConnectUntilDisconnect = false
        rig.transport.failSuspendedConnect(error: SessionError.unreachable)
        await wake.value
        XCTAssertEqual(rig.dials.times, [0, 1_000, 6_000, 16_000, 20_000])

        await self.run(rig, until: 26_000)
        await rig.manager.wakeForOpen()

        XCTAssertEqual(rig.dials.times, [0, 1_000, 6_000, 16_000, 20_000, 26_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testLeavingAndReturningDuringAWokenDialMakesOneDial() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        rig.transport.suspendConnectUntilDisconnect = true
        let wake = Task { await rig.manager.wakeForOpen() }
        await self.settle(rig)

        for phase in [TunnelScenePhase.inactive, .background, .inactive, .active] {
            rig.manager.receiveScenePhase(phase)
        }
        await rig.manager.wakeForOpen()
        await self.settle(rig)

        XCTAssertEqual(rig.transport.connectCallCount, 2)
        rig.transport.completeSuspendedConnect(port: 5_400)
        await wake.value
        XCTAssertNotNil(rig.manager.activeConnection)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - Repeated taps

    func testRepeatedTapsAreSpacedAndCappedAndTheRetryStillFires() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 20_000)
        // Ten taps in five seconds.
        for tap in 0..<10 {
            await self.run(rig, until: 20_000 + tap * 500)
            await rig.manager.wakeForOpen()
        }
        XCTAssertEqual(rig.dials.times, [0, 1_000, 6_000, 16_000, 20_000, 21_500, 23_000])

        // The first of them leaves the ten-second window here.
        await self.run(rig, until: 30_000)
        await rig.manager.wakeForOpen()
        await self.run(rig, until: 80_000)

        XCTAssertEqual(
            rig.dials.times,
            [0, 1_000, 6_000, 16_000, 20_000, 21_500, 23_000, 30_000, 46_000, 76_000]
        )
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - At the moment the retry is due

    func testOpenAheadOfTheDueRetryTakesItsPlace() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 750)
        rig.clock.elapse(by: .milliseconds(250))
        XCTAssertNotNil(rig.manager.reconnectCountdown, "the timer must not have run yet")

        await rig.manager.wakeForOpen()
        await self.run(rig, until: 50_000)

        XCTAssertEqual(rig.dials.times, [0, 1_000, 6_000, 16_000, 46_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testOpenJustAfterTheRetryFiredJoinsIt() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        rig.transport.suspendConnectUntilDisconnect = true
        await self.run(rig, until: 1_000)
        XCTAssertEqual(rig.manager.state, .connecting)

        await rig.manager.wakeForOpen()

        XCTAssertEqual(rig.dials.times, [0, 1_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - What Open must not restart

    func testOpenNeverRetriesARefusedPairing() async {
        for refusal in [SessionError.revoked, .refusalsExhausted] {
            let rig = self.makeRig()
            rig.transport.queuedResults = [.failure(refusal)]
            await rig.manager.connect()
            let refused = rig.manager.state
            XCTAssertTrue(refused.asksToPairAgain, "\(refusal)")

            await rig.manager.wakeForOpen()

            XCTAssertEqual(rig.manager.state, refused)
            XCTAssertEqual(rig.transport.connectCallCount, 1)
            await rig.manager.disconnect(reason: .backgroundDrain)
        }
    }

    func testAWokenDialCountsTowardTheNotEntitledStop() async {
        let rig = self.makeRig()
        rig.transport.queuedResults = Array(repeating: .failure(SessionError.notEntitled), count: 3)
        await rig.manager.connect()
        await rig.manager.wakeForOpen()
        await self.run(rig, until: 1_000)
        XCTAssertEqual(rig.dials.times, [0, 0, 1_000])
        XCTAssertNil(rig.manager.reconnectCountdown)

        await self.run(rig, until: 60_000)
        await rig.manager.wakeForOpen()

        XCTAssertEqual(rig.dials.times, [0, 0, 1_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testOpenDoesNotDialInTheBackgroundOrWithTheNetworkDown() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        await self.run(rig, until: 1_000)
        XCTAssertEqual(rig.transport.connectCallCount, 2)

        rig.manager.isBackgroundAutoReconnectAllowed = { true }
        rig.manager.receiveScenePhase(.background)
        await rig.manager.wakeForOpen()
        XCTAssertEqual(rig.transport.connectCallCount, 2)

        rig.manager.receiveScenePhase(.active)
        rig.manager.isNetworkSatisfied = false
        await rig.manager.wakeForOpen()
        XCTAssertEqual(rig.transport.connectCallCount, 2)

        // Neither used up the retry: the control dials from the same state.
        rig.manager.isNetworkSatisfied = true
        await rig.manager.wakeForOpen()
        XCTAssertEqual(rig.transport.connectCallCount, 3)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testATapStillQueuedWhenTheAppStopsBeingActiveDoesNotDial() async {
        for phase in [TunnelScenePhase.inactive, .background] {
            let rig = self.makeRig()
            await rig.manager.connect()
            let tap = Task { await rig.manager.wakeForOpen() }
            rig.manager.receiveScenePhase(phase)
            await tap.value
            XCTAssertEqual(rig.dials.times, [0], "\(phase)")

            // The retry still runs, or not, exactly as it does without a tap.
            await self.run(rig, until: 2_000)
            XCTAssertEqual(rig.dials.times, phase == .inactive ? [0, 1_000] : [0], "\(phase)")
            await rig.manager.disconnect(reason: .backgroundDrain)
        }
    }

    func testAHeldLaunchCheckKeepsTheSleepingRetry() async {
        let suite = "TunnelOpenWakeTests.age.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let ageStore = AgeSignalStore(suiteName: suite)
        ageStore.saveOutcome(.run)
        let rig = self.makeRig(ageGate: AgeSignalGate(isEnabled: true, store: ageStore))
        await rig.manager.connect()
        ageStore.saveOutcome(.held)

        await rig.manager.wakeForOpen()

        XCTAssertEqual(rig.transport.connectCallCount, 1)
        XCTAssertNotNil(rig.manager.reconnectCountdown)
        ageStore.saveOutcome(.run)
        await rig.manager.wakeForOpen()
        XCTAssertEqual(rig.transport.connectCallCount, 2)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - Stale timers and callbacks

    func testARetryLeftByAnOlderAttemptIsNotWoken() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        // A second attempt starts without clearing the first one's timer, and is then cancelled.
        rig.transport.suspendConnectUntilDisconnect = true
        let second = Task { await rig.manager.connect() }
        await self.settle(rig)
        rig.manager.cancelConnect(reason: .backgroundDrain)
        XCTAssertEqual(rig.manager.state, .disconnected)
        rig.transport.suspendConnectUntilDisconnect = false

        await rig.manager.wakeForOpen()

        XCTAssertEqual(rig.transport.connectCallCount, 2)
        await rig.manager.disconnect(reason: .backgroundDrain)
        await second.value
    }

    func testALateDropFromBeforeTheWakeLeavesTheNewConnectionUp() async {
        let rig = self.makeRig()
        rig.transport.queuedResults = [.success(5_400), .failure(SessionError.unreachable), .success(5_401)]
        await rig.manager.connect()
        rig.transport.simulateDisconnect(attempt: 1)
        await self.settle(rig)
        await self.run(rig, until: 1_000)
        XCTAssertEqual(rig.transport.connectCallCount, 2)
        await rig.manager.wakeForOpen()
        let woken = rig.manager.activeConnection
        XCTAssertEqual(woken?.port, 5_401)

        rig.transport.simulateDisconnect(attempt: 1)
        rig.transport.simulateDisconnect(attempt: 2)
        await self.run(rig, until: 40_000)

        XCTAssertEqual(rig.manager.activeConnection?.epoch, woken?.epoch)
        XCTAssertEqual(rig.transport.connectCallCount, 3)
        await rig.manager.disconnect(reason: .backgroundDrain)
    }
}
