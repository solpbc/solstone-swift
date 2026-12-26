// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import os
import SolstoneSPL
import XCTest

/// Retries nobody taps for. Left alone they start at 0, 1, 6, 16 and 46 seconds.
@MainActor
final class TunnelPassiveRetryTests: TunnelRetryTestCase {
    // MARK: - The older relay keeps its step until one connection lasts a minute

    private func relayStore() -> PairingCredentialStore {
        let pairing = TunnelManagerTests.fixturePairing()
        return PairingCredentialStore(
            confirmationStore: .memory(), migrationStore: .memory(),
            loadPairing: { pairing }, savePairing: { _ in }, deletePairing: {}
        )
    }

    private func wakeOverRelay(_ rig: Rig) async {
        rig.transport.connectionMode = .plViaSpl
        rig.transport.nextResult = .success(5_400)
        await rig.manager.wakeForOpen()
        XCTAssertEqual(rig.manager.state, .connected(localPort: 5_400, via: .remote))
        XCTAssertTrue(rig.transport.capturedCandidates.contains { candidate in
            if case .relay = candidate { return true }
            return false
        })
        rig.transport.nextResult = .failure(.unreachable)
    }

    func testLegacyRelayResetNeedsOneStableMinute() async {
        for seconds in [59, 60] {
            let rig = self.makeRig(store: self.relayStore())
            await rig.manager.connect()
            await self.run(rig, until: 500)
            await self.wakeOverRelay(rig)
            await rig.clock.advance(by: .seconds(seconds))
            rig.transport.simulateDisconnect(error: SessionError.relayKeepaliveMissed)
            await self.settle(rig)
            let next = rig.now + (seconds == 60 ? 1_000 : 5_000)
            await self.run(rig, until: next)
            XCTAssertEqual(rig.dials.times, [0, 500, next])
            await rig.manager.disconnect(reason: .backgroundDrain)
        }
    }

    func testBriefRelayConnectionsDoNotPoolTheirTimeOrResetOnRefresh() async {
        let rig = self.makeRig(store: self.relayStore())
        await rig.manager.connect()
        await self.run(rig, until: 500)
        await self.wakeOverRelay(rig)
        await rig.clock.advance(by: .seconds(59))
        rig.transport.simulateDisconnect()
        await self.settle(rig)
        XCTAssertEqual(rig.manager.lastScheduledReconnectDelay, .seconds(5))

        rig.transport.nextResult = .success(5_401)
        let refreshed = await rig.manager.connectForSourceRefresh()
        XCTAssertTrue(refreshed)
        await rig.clock.advance(by: .seconds(2))
        rig.transport.simulateDisconnect(attempt: 2)
        await self.settle(rig)
        XCTAssertEqual(rig.manager.activeConnection?.port, 5_401)
        rig.transport.nextResult = .failure(.unreachable)
        rig.transport.simulateDisconnect(attempt: 3)
        await self.settle(rig)
        await self.run(rig, until: 71_500)
        XCTAssertEqual(rig.dials.times, [0, 500, 59_500, 71_500])
        XCTAssertEqual(rig.manager.lastScheduledReconnectDelay, .seconds(30))

        await rig.manager.retryNow()
        XCTAssertEqual(rig.manager.lastScheduledReconnectDelay, .seconds(1))
        await self.run(rig, until: 72_500)
        XCTAssertEqual(rig.dials.times.suffix(2), [71_500, 72_500])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testRelayReturningOnWiFiDoesNotCountSuspensionAsConnectedTime() async {
        let rig = self.makeRig(store: self.relayStore())
        await rig.manager.connect()
        await self.run(rig, until: 500)
        await self.wakeOverRelay(rig)
        rig.manager.receiveScenePhase(.background)
        rig.transport.simulateDisconnect()
        await self.settle(rig)
        XCTAssertEqual(rig.manager.state, .disconnected)
        await rig.clock.advance(by: .seconds(90))
        rig.manager.startNetworkMonitoring()
        await self.setNetwork(rig, isUp: true)
        XCTAssertNil(rig.manager.reconnectCountdown)
        rig.manager.receiveScenePhase(.active)
        await rig.manager.retryNow(automatic: true)
        await self.run(rig, until: 95_500)
        XCTAssertEqual(rig.dials.times, [0, 500, 90_500, 95_500])
        rig.manager.stopNetworkMonitoring()
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testPathRestorationDuringRelayTeardownChargesOneStep() async {
        let rig = self.makeRig(store: self.relayStore())
        await rig.manager.connect()
        await self.run(rig, until: 500)
        await self.wakeOverRelay(rig)
        rig.manager.startNetworkMonitoring()
        let gate = Gate()
        rig.transport.onDisconnectAwaited = { await gate.wait() }
        rig.transport.simulateDisconnect()
        await self.settle(rig)
        XCTAssertNil(rig.manager.reconnectCountdown)
        await self.setNetwork(rig, isUp: true)
        XCTAssertEqual(rig.manager.reconnectCountdown, 5)
        rig.transport.onDisconnectAwaited = nil
        gate.open()
        await self.settle(rig)
        await self.run(rig, until: 5_500)
        XCTAssertEqual(rig.dials.times, [0, 500, 5_500])
        XCTAssertEqual(rig.manager.lastScheduledReconnectDelay, .seconds(10))
        rig.manager.stopNetworkMonitoring()
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testRelayRefreshAfterWatchdogCloseKeepsTheStep() async {
        let slow = await self.makeSlowClose(store: self.relayStore())
        await self.run(slow.rig, until: 500)
        let refresh = Task { await slow.rig.manager.connectForSourceRefresh() }
        await self.settle(slow.rig)
        await self.finishClosing(slow)
        let connected = await refresh.value
        XCTAssertFalse(connected)
        await self.run(slow.rig, until: 5_500)
        XCTAssertEqual(slow.rig.dials.times, [0, 500, 5_500])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testReplacingARelayPairingStartsFresh() async {
        let rig = self.makeRig(store: self.relayStore())
        await rig.manager.connect()
        await self.run(rig, until: 1_500)
        XCTAssertEqual(rig.manager.lastScheduledReconnectDelay, .seconds(5))
        await rig.manager.reconnectAfterPairingChange()
        await self.run(rig, until: 2_500)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 1_500, 2_500])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

#if DEBUG
    func testDirectAndKeyedWinnersStillResetOnSuccess() async throws {
        let (_, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot(relay: true)
        for store in [self.relayStore(), self.makeKeyedStore(slot, .memory())] {
            let rig = self.makeRig(store: store)
            await rig.manager.connect()
            await self.run(rig, until: 500)
            let keyed = store.snapshot().pairing?.isKeyed == true
            rig.transport.connectionMode = keyed ? .plViaSpl : .plDirect
            rig.transport.nextResult = .success(5_400)
            await rig.manager.wakeForOpen()
            XCTAssertEqual(rig.manager.state, .connected(localPort: 5_400, via: keyed ? .remote : .lan))
            rig.transport.simulateDisconnect()
            await self.settle(rig)
            await self.run(rig, until: 1_500)
            XCTAssertEqual(rig.dials.times, [0, 500, 1_500])
            await rig.manager.disconnect(reason: .backgroundDrain)
        }
    }
#endif

    // MARK: - A dial that takes a while to close

    /// Starts a dial that hits the connection limit at 0 s and doesn't close until the gate opens.
    /// The retry is due at 1 s.
    private func makeSlowClose(
        ageGate: AgeSignalGate = AgeSignalGate(isEnabled: false, store: .appGroup),
        store: PairingCredentialStore? = nil
    ) async -> (rig: Rig, gate: Gate, dial: Task<Void, Never>) {
        let rig = self.makeRig(connectDeadline: .milliseconds(100), ageGate: ageGate, store: store)
        let gate = Gate()
        let record = rig.transport.onConnectInvoked
        rig.dials.isHeld = true
        rig.transport.onConnectInvoked = { @MainActor in
            await record?()
            await gate.wait()
        }
        let dial = Task { await rig.manager.connect() }
        await self.waitForWatchdog(rig, dials: 1)
        // A sleep counts from when it starts, so the clock can't move until the retry is asleep.
        for _ in 0..<500 where rig.clock.pendingSleeperCount == 0 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(rig.clock.pendingSleeperCount, 1)
        rig.transport.onConnectInvoked = record
        return (rig, gate, dial)
    }

    private func finishClosing(_ slow: (rig: Rig, gate: Gate, dial: Task<Void, Never>)) async {
        slow.gate.open()
        slow.rig.dials.isHeld = false
        await slow.dial.value
        await self.settle(slow.rig)
    }

    func testARetryDueWhileADialIsClosingDialsOnceItHasClosed() async {
        let slow = await self.makeSlowClose()
        await self.run(slow.rig, until: 3_000)
        XCTAssertEqual(slow.rig.dials.times, [0])

        await self.finishClosing(slow)
        await self.run(slow.rig, until: 20_000)

        // One step of the table for each failure: 1 s, then 5 s, then 10 s.
        XCTAssertEqual(slow.rig.dials.times, [0, 3_000, 8_000, 18_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testADialThatClosesBeforeTheRetryIsDueChangesNothing() async {
        let slow = await self.makeSlowClose()
        await self.run(slow.rig, until: 500)
        await self.finishClosing(slow)
        await self.run(slow.rig, until: 7_000)
        XCTAssertEqual(slow.rig.dials.times, [0, 1_000, 6_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// The old retry must neither dial nor clear the one that replaced it.
    func testAPathChangeReplacesARetryWaitingForADialToClose() async {
        let slow = await self.makeSlowClose()
        slow.rig.manager.startNetworkMonitoring()
        await self.setNetwork(slow.rig, isUp: true)
        await self.run(slow.rig, until: 2_000)
        await self.setNetwork(slow.rig, isUp: false)
        await self.setNetwork(slow.rig, isUp: true)
        await self.run(slow.rig, until: 2_500)

        await self.finishClosing(slow)
        XCTAssertEqual(slow.rig.dials.times, [0])
        XCTAssertNotNil(slow.rig.manager.reconnectCountdown)

        await self.run(slow.rig, until: 9_000)
        XCTAssertEqual(slow.rig.dials.times, [0, 3_000, 8_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testAPairingChangeWhileARetryWaitsMakesOneDial() async {
        let slow = await self.makeSlowClose()
        await self.run(slow.rig, until: 2_000)
        slow.rig.transport.nextResult = .success(5_400)

        await slow.rig.manager.reconnectAfterPairingChange()
        XCTAssertNotNil(slow.rig.manager.activeConnection)
        await self.finishClosing(slow)
        await self.run(slow.rig, until: 10_000)

        XCTAssertEqual(slow.rig.dials.times, [0, 2_000])
        XCTAssertNotNil(slow.rig.manager.activeConnection)
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testDisconnectingWhileARetryWaitsEndsIt() async {
        let slow = await self.makeSlowClose()
        await self.run(slow.rig, until: 2_000)
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
        await self.finishClosing(slow)
        await self.run(slow.rig, until: 60_000)
        XCTAssertEqual(slow.rig.dials.times, [0])
        XCTAssertEqual(slow.rig.manager.state, .disconnected)
        XCTAssertNil(slow.rig.manager.reconnectCountdown)
    }

    func testARetryThatWaitedDoesNotDialInTheBackgroundUnlessAllowed() async {
        for isAllowed in [false, true] {
            let slow = await self.makeSlowClose()
            slow.rig.manager.isBackgroundAutoReconnectAllowed = { isAllowed }
            await self.run(slow.rig, until: 2_000)
            slow.rig.manager.receiveScenePhase(.background)
            await self.run(slow.rig, until: 3_000)
            await self.finishClosing(slow)
            XCTAssertEqual(slow.rig.dials.times, isAllowed ? [0, 3_000] : [0])

            if !isAllowed {
                await self.run(slow.rig, until: 5_000)
                slow.rig.manager.receiveScenePhase(.active)
                await slow.rig.manager.retryNow()
                XCTAssertEqual(slow.rig.dials.times, [0, 5_000])
            }
            await slow.rig.manager.disconnect(reason: .backgroundDrain)
        }
    }

    /// The app calls `retryNow()` when it comes back to the foreground, and for "try again". It
    /// retires the sleeping retry first, so a skipped dial here would leave nothing armed.
    func testRetryNowWhileADialIsClosingDialsOnceItHasClosed() async {
        let slow = await self.makeSlowClose()
        await self.run(slow.rig, until: 500)
        let retry = Task { await slow.rig.manager.retryNow() }
        await self.run(slow.rig, until: 3_000)
        XCTAssertEqual(slow.rig.dials.times, [0])

        await self.finishClosing(slow)
        await retry.value
        await self.run(slow.rig, until: 10_000)

        // It starts the table over, as it does when no dial is closing.
        XCTAssertEqual(slow.rig.dials.times, [0, 3_000, 4_000, 9_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testEveryRetryWaitingForTheSameDialMakesOneDial() async {
        let slow = await self.makeSlowClose()
        slow.rig.manager.startNetworkMonitoring()
        await self.setNetwork(slow.rig, isUp: true)
        await self.run(slow.rig, until: 500)
        let retries = [Task { await slow.rig.manager.retryNow() }, Task { await slow.rig.manager.retryNow() }]
        await self.settle(slow.rig)
        // A path change arms another retry, which comes due and waits as well.
        await self.setNetwork(slow.rig, isUp: false)
        await self.setNetwork(slow.rig, isUp: true)
        await self.run(slow.rig, until: 3_000)
        let next = Gate()
        let record = slow.rig.transport.onConnectInvoked
        slow.rig.transport.onConnectInvoked = { @MainActor in
            await record?()
            await next.wait()
        }

        slow.gate.open()
        for _ in 0..<500 where slow.rig.dials.times.count < 2 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        slow.rig.transport.onConnectInvoked = record
        next.open()
        slow.rig.dials.isHeld = false
        for retry in retries { await retry.value }
        await self.settle(slow.rig)
        await self.run(slow.rig, until: 8_000)
        // Which of them dials isn't fixed. retryNow() starts the table over, so its next step is 1 s.
        // The armed retry has spent that step and keeps its place, so its next is 5 s.
        XCTAssertTrue([[0, 3_000, 4_000], [0, 3_000, 8_000]].contains(slow.rig.dials.times), "\(slow.rig.dials.times)")
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// Asks to open all the way through the close, so one of them can land between the old dial's
    /// end and the retry that waited for it. Which goes first isn't fixed, so it tries until an
    /// Open has.
    func testAnOpenAsADialFinishesClosingAddsNoSecondDial() async {
        var didAnOpenDial = false
        for _ in 0..<20 where !didAnOpenDial {
            let slow = await self.makeSlowClose()
            await self.run(slow.rig, until: 3_000)
            slow.rig.dials.isHeld = false
            slow.gate.open()
            for _ in 0..<200 where slow.rig.dials.times.count == 1 {
                // An Open that does nothing returns without giving anything else a turn.
                let before = slow.rig.dials.times.count
                await slow.rig.manager.wakeForOpen()
                if slow.rig.dials.times.count > before { didAnOpenDial = true }
                await Task.yield()
            }
            await slow.dial.value
            await self.settle(slow.rig)
            await self.run(slow.rig, until: 9_000)
            XCTAssertEqual(slow.rig.dials.times, [0, 3_000, 8_000])
            await slow.rig.manager.disconnect(reason: .backgroundDrain)
        }
        XCTAssertTrue(didAnOpenDial)
    }

    /// The dial can also close while the watchdog is still ending the transport. The watchdog then
    /// arms the first step itself.
    func testRetryNowDuringTheWatchdogsTeardownLeavesOneRetry() async {
        let rig = self.makeRig(connectDeadline: .milliseconds(100))
        let teardown = Gate()
        rig.dials.isHeld = true
        rig.transport.suspendConnectUntilDisconnect = true
        rig.transport.onDisconnectAwaited = { @MainActor in await teardown.wait() }
        let dial = Task { await rig.manager.connect() }
        for _ in 0..<200 where rig.transport.disconnectCallCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rig.manager.state, .connecting)
        let retry = Task { await rig.manager.retryNow() }
        await self.settle(rig)
        rig.transport.onDisconnectAwaited = nil
        rig.transport.suspendConnectUntilDisconnect = false
        rig.transport.failSuspendedConnect(error: SessionError.unreachable)
        await dial.value
        await retry.value
        XCTAssertEqual(rig.dials.times, [0])

        teardown.open()
        rig.dials.isHeld = false
        await self.settle(rig)
        await self.run(rig, until: 7_000)
        XCTAssertEqual(rig.dials.times, [0, 1_000, 6_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// The path change here arms a retry that is still asleep when the dial closes. It has spent the
    /// table's first step, so the table has to start over from the dial that waited.
    func testRetryNowThatWaitedReplacesARetryArmedMeanwhile() async {
        let slow = await self.makeSlowClose()
        slow.rig.manager.startNetworkMonitoring()
        await self.setNetwork(slow.rig, isUp: true)
        await self.run(slow.rig, until: 500)
        let retry = Task { await slow.rig.manager.retryNow() }
        await self.settle(slow.rig)
        await self.setNetwork(slow.rig, isUp: false)
        await self.setNetwork(slow.rig, isUp: true)
        await self.run(slow.rig, until: 1_000)
        XCTAssertNotNil(slow.rig.manager.reconnectCountdown)
        let next = Gate()
        let record = slow.rig.transport.onConnectInvoked
        slow.rig.transport.onConnectInvoked = { @MainActor in
            await record?()
            await next.wait()
        }

        slow.gate.open()
        for _ in 0..<500 where slow.rig.dials.times.count < 2 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNil(slow.rig.manager.reconnectCountdown)
        slow.rig.transport.onConnectInvoked = record
        next.open()
        slow.rig.dials.isHeld = false
        await retry.value
        await self.settle(slow.rig)
        await self.run(slow.rig, until: 8_000)
        XCTAssertEqual(slow.rig.dials.times, [0, 1_000, 2_000, 7_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// Permission to dial in the background can end during the wait. What counts is whether it is
    /// there when the dial would start, not whether the caller had it.
    func testARetryNowThatWaitedInTheBackgroundNeedsPermissionWhenItDials() async {
        for keepsPermission in [true, false] {
            let slow = await self.makeSlowClose()
            var isAllowed = true
            slow.rig.manager.isBackgroundAutoReconnectAllowed = { isAllowed }
            slow.rig.manager.receiveScenePhase(.background)
            let retry = Task { await slow.rig.manager.retryNow() }
            await self.run(slow.rig, until: 2_000)
            isAllowed = keepsPermission
            await self.run(slow.rig, until: 3_000)
            await self.finishClosing(slow)
            await retry.value
            XCTAssertEqual(slow.rig.dials.times, keepsPermission ? [0, 3_000] : [0])
            await slow.rig.manager.disconnect(reason: .backgroundDrain)
        }
    }

    /// The new attempt belongs to someone else. Its backoff carries on from the step it was on.
    func testARetryNowThatWaitedLeavesANewerAttemptsBackoffAlone() async {
        let slow = await self.makeSlowClose()
        await self.run(slow.rig, until: 500)
        let retry = Task { await slow.rig.manager.retryNow() }
        await self.settle(slow.rig)
        slow.rig.dials.isHeld = false
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
        // Fails at 500 and 1,500 ms, so its next step is 5 s.
        await slow.rig.manager.connect()
        await self.run(slow.rig, until: 1_250)
        let next = Gate()
        let record = slow.rig.transport.onConnectInvoked
        slow.rig.transport.onConnectInvoked = { @MainActor in
            await record?()
            await next.wait()
        }
        slow.rig.dials.isHeld = true
        await self.run(slow.rig, until: 1_500)
        for _ in 0..<500 where slow.rig.dials.times.count < 3 { try? await Task.sleep(for: .milliseconds(1)) }

        slow.gate.open()
        await slow.dial.value
        for _ in 0..<20 { await Task.yield() }
        slow.rig.transport.onConnectInvoked = record
        next.open()
        slow.rig.dials.isHeld = false
        await retry.value
        await self.settle(slow.rig)
        await self.run(slow.rig, until: 7_000)
        XCTAssertEqual(slow.rig.dials.times, [0, 500, 1_500, 6_500])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testARetryNowThatWaitedStopsWhenThePairingIsRemoved() async throws {
        let slow = await self.makeSlowClose()
        await self.run(slow.rig, until: 500)
        let retry = Task { await slow.rig.manager.retryNow() }
        await self.settle(slow.rig)
        // The store drops the pairing before the app gets to disconnect.
        try slow.rig.manager.store.clearPairing()
        await self.finishClosing(slow)
        await retry.value
        XCTAssertEqual(slow.rig.dials.times, [0])
        XCTAssertEqual(slow.rig.manager.state, .error(.unreachable))
        await slow.rig.manager.disconnect(reason: .pairingInvalidated)
    }

    /// A removal takes the owner first and the pairing after. Asking again in between must not dial.
    func testARetryNowThatWaitedStopsOnceARemovalHasBegun() async throws {
        let slow = await self.makeSlowClose()
        await self.run(slow.rig, until: 500)
        let retry = Task { await slow.rig.manager.retryNow() }
        await self.settle(slow.rig)
        _ = try slow.rig.manager.store.beginPairingInvalidation()
        XCTAssertNotNil(slow.rig.manager.store.snapshot().pairing)
        await self.finishClosing(slow)
        await retry.value
        XCTAssertEqual(slow.rig.dials.times, [0])
        await slow.rig.manager.disconnect(reason: .pairingInvalidated)
    }

    /// Unpairs the way the app does, for the sleeping retry and for a retryNow(), and when the
    /// pairing can't be deleted.
    func testNothingThatWaitedDialsAfterTheOwnerUnpairs() async throws {
        for (asks, deletes) in [(false, true), (true, true), (false, false), (true, false)] {
            let saved = OSAllocatedUnfairLock<StoredPairing?>(initialState: Self.pairing)
            let confirmation = JournalSendConfirmationStore.memory()
            let store = PairingCredentialStore(
                confirmationStore: confirmation,
                migrationStore: .memory(),
                loadPairing: { saved.withLock { $0 } },
                savePairing: { _ in },
                deletePairing: {
                    guard deletes else { throw URLError(.cannotRemoveFile) }
                    saved.withLock { $0 = nil }
                }
            )
            try await self.unpairDuringTheClose(store, confirmation: confirmation, asks: asks, deletes: deletes)
        }
    }

    private func unpairDuringTheClose(
        _ store: PairingCredentialStore, confirmation: JournalSendConfirmationStore, asks: Bool, deletes: Bool
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = AppConfig(
            confirmationStore: confirmation, store: store,
            endpointCache: EndpointCache(fileURL: directory.appendingPathComponent("endpoints.json")),
            appGroupMirror: AppGroupMirror(rootURLProvider: { directory })
        )
        let slow = await self.makeSlowClose(store: store)
        await self.run(slow.rig, until: 500)
        let retry = asks ? Task { await slow.rig.manager.retryNow() } : nil
        // Left alone, the sleeping retry comes due at 1 s and waits.
        await self.run(slow.rig, until: 2_000)

        let didUnpair = await ownerUnpair(appConfig: config, tunnelManager: slow.rig.manager)
        XCTAssertEqual(didUnpair, deletes)
        XCTAssertEqual(store.snapshot().pairing == nil, deletes)
        XCTAssertNil(store.snapshot().deviceOwnerID)

        await self.finishClosing(slow)
        await retry?.value
        await self.run(slow.rig, until: 10_000)
        XCTAssertEqual(slow.rig.dials.times, [0], "asks=\(asks) deletes=\(deletes)")
        XCTAssertEqual(slow.rig.manager.state, .disconnected)
    }

#if DEBUG
    private func makeKeyedStore(_ slot: KeyedPairingSlot, _ confirmation: JournalSendConfirmationStore) -> PairingCredentialStore {
        PairingCredentialStore(
            confirmationStore: confirmation, migrationStore: .memory(),
            loadPairing: { nil }, savePairing: { _ in }, deletePairing: {}, keyedSlot: slot
        )
    }

    /// The connection limit can end a dial while its first admission is being saved. The slot moves on
    /// and the store doesn't, so there is no active owner, but the journal is still paired and
    /// connect() would dial.
    func testARetryNowThatWaitedDialsAfterAFirstAdmissionIsCutOff() async throws {
        let (items, slot, approved, _) = try KeyedPhase2Tests.makeConfirmedSlot(confirm: false)
        let store = self.makeKeyedStore(slot, .memory())
        XCTAssertTrue(store.hasActiveOwner)
        let slow = await self.makeSlowClose(store: store)
        let admission = try KeyedAdmission(
            slot: slot, expected: approved, onConfirmed: { store.refreshKeyedProjection(from: $0) }
        )
        items.state.withLock { $0.onWrite = { _ in admission.cancel() } }
        XCTAssertFalse(admission.admitted())
        items.state.withLock { $0.onWrite = nil }
        XCTAssertEqual(try slot.current().phase, .confirmed)
        XCTAssertEqual(store.snapshot().pairing?.keyed?.phase, .approved)
        XCTAssertFalse(store.hasActiveOwner)

        await self.run(slow.rig, until: 500)
        let retry = Task { await slow.rig.manager.retryNow() }
        await self.run(slow.rig, until: 3_000)
        await self.finishClosing(slow)
        await retry.value
        XCTAssertEqual(slow.rig.dials.times, [0, 3_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testNothingThatWaitedDialsAfterTheOwnerUnpairsAKeyedJournal() async throws {
        for (asks, deletes) in [(false, true), (true, true), (false, false), (true, false)] {
            let (items, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot(confirm: false)
            let confirmation = JournalSendConfirmationStore.memory()
            let store = self.makeKeyedStore(slot, confirmation)
            // The first write starts the removal. The next one would finish it.
            if !deletes { items.fail(after: 1) }
            try await self.unpairDuringTheClose(store, confirmation: confirmation, asks: asks, deletes: deletes)
        }
    }
#endif

    func testAPairingChangeWhileRetryNowWaitsMakesOneDial() async {
        let slow = await self.makeSlowClose()
        await self.run(slow.rig, until: 500)
        let retry = Task { await slow.rig.manager.retryNow() }
        await self.settle(slow.rig)
        slow.rig.transport.nextResult = .success(5_400)
        await slow.rig.manager.reconnectAfterPairingChange()
        await self.finishClosing(slow)
        await retry.value
        await self.run(slow.rig, until: 10_000)
        XCTAssertEqual(slow.rig.dials.times, [0, 500])
        XCTAssertNotNil(slow.rig.manager.activeConnection)
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testAnAgeGateThatHoldsDuringTheWaitStopsEveryDial() async {
        let suite = "TunnelPassiveRetryTests.age.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for asks in [false, true] {
            let ageStore = AgeSignalStore(suiteName: suite)
            ageStore.saveOutcome(.run)
            let slow = await self.makeSlowClose(ageGate: AgeSignalGate(isEnabled: true, store: ageStore))
            await self.run(slow.rig, until: 500)
            let retry = asks ? Task { await slow.rig.manager.retryNow() } : nil
            await self.run(slow.rig, until: 2_000)
            ageStore.saveOutcome(.held)
            await self.finishClosing(slow)
            await retry?.value
            await self.run(slow.rig, until: 10_000)
            XCTAssertEqual(slow.rig.dials.times, [0])
            await slow.rig.manager.disconnect(reason: .ageGate)
        }
    }

    func testARetryNowThatWaitedStopsWhenTheAppDisconnectsOrLeaves() async {
        for leaves in [false, true] {
            let slow = await self.makeSlowClose()
            await self.run(slow.rig, until: 500)
            let retry = Task { await slow.rig.manager.retryNow() }
            await self.settle(slow.rig)
            if leaves {
                slow.rig.manager.receiveScenePhase(.background)
            } else {
                await slow.rig.manager.disconnect(reason: .backgroundDrain)
            }
            await self.finishClosing(slow)
            await retry.value
            await self.run(slow.rig, until: 10_000)
            XCTAssertEqual(slow.rig.dials.times, [0])
            await slow.rig.manager.disconnect(reason: .backgroundDrain)
        }
    }

    /// A source refresh needs the connection for its transfer, and owns the dial it asks for. It
    /// gets both whether it arrives before the sleeping retry is due or after.
    func testASourceRefreshDuringTheCloseGetsItsOwnDial() async {
        for arrival in [500, 2_000] {
            let slow = await self.makeSlowClose()
            slow.rig.manager.isBackgroundAutoReconnectAllowed = { true }
            slow.rig.manager.receiveScenePhase(.background)
            await self.run(slow.rig, until: arrival)
            slow.rig.transport.nextResult = .success(5_400)
            slow.rig.transport.connectDelay = .milliseconds(20)
            var ownsDial = false
            let refresh = Task { await slow.rig.manager.connectForSourceRefresh(onStartDial: { ownsDial = true }) }
            await self.settle(slow.rig)
            await self.run(slow.rig, until: 3_000)

            await self.finishClosing(slow)
            let isConnected = await refresh.value

            XCTAssertTrue(isConnected, "\(arrival)")
            XCTAssertTrue(ownsDial, "\(arrival)")
            XCTAssertEqual(slow.rig.dials.times, [0, 3_000], "\(arrival)")
            await slow.rig.manager.disconnect(reason: .backgroundDrain)
        }
    }

    func testTwoSourceRefreshesDuringTheCloseShareOneDial() async {
        let slow = await self.makeSlowClose()
        slow.rig.manager.isBackgroundAutoReconnectAllowed = { true }
        slow.rig.manager.receiveScenePhase(.background)
        await self.run(slow.rig, until: 500)
        slow.rig.transport.nextResult = .success(5_400)
        slow.rig.transport.connectDelay = .milliseconds(20)
        let refreshes = (0..<2).map { _ in Task { await slow.rig.manager.connectForSourceRefresh() } }
        await self.settle(slow.rig)
        await self.run(slow.rig, until: 3_000)

        await self.finishClosing(slow)

        for refresh in refreshes {
            let isConnected = await refresh.value
            XCTAssertTrue(isConnected)
        }
        XCTAssertEqual(slow.rig.dials.times, [0, 3_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// The refresh retired the sleeping retry when it asked, so its dial still has to be made for
    /// whatever else is using the connection.
    func testASourceRefreshCancelledDuringTheCloseLeavesOneDial() async {
        let slow = await self.makeSlowClose()
        slow.rig.manager.isBackgroundAutoReconnectAllowed = { true }
        slow.rig.manager.receiveScenePhase(.background)
        await self.run(slow.rig, until: 500)
        let refresh = Task { await slow.rig.manager.connectForSourceRefresh() }
        await self.settle(slow.rig)
        refresh.cancel()
        await self.run(slow.rig, until: 3_000)

        await self.finishClosing(slow)
        let isConnected = await refresh.value

        XCTAssertFalse(isConnected)
        XCTAssertEqual(slow.rig.dials.times, [0, 3_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// The refresh's time ran out and nothing else is using the connection.
    func testASourceRefreshWhoseGrantEndsDuringTheCloseDoesNotDial() async {
        let slow = await self.makeSlowClose()
        var isGranted = true
        slow.rig.manager.isBackgroundAutoReconnectAllowed = { isGranted }
        slow.rig.manager.receiveScenePhase(.background)
        await self.run(slow.rig, until: 500)
        let refresh = Task { await slow.rig.manager.connectForSourceRefresh() }
        await self.settle(slow.rig)
        refresh.cancel()
        isGranted = false
        await self.run(slow.rig, until: 3_000)

        await self.finishClosing(slow)
        let isConnected = await refresh.value
        await self.run(slow.rig, until: 60_000)

        XCTAssertFalse(isConnected)
        XCTAssertEqual(slow.rig.dials.times, [0])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// What the ended dial says after the limit doesn't count. What the retry hears does.
    func testARefusalOfARetryThatWaitedIsFinal() async {
        let slow = await self.makeSlowClose()
        slow.rig.transport.queuedResults = [.failure(SessionError.revoked), .failure(SessionError.revoked)]
        await self.run(slow.rig, until: 3_000)
        await self.finishClosing(slow)
        await self.run(slow.rig, until: 60_000)
        XCTAssertEqual(slow.rig.dials.times, [0, 3_000])
        XCTAssertEqual(slow.rig.manager.state, .error(.revoked))
        XCTAssertNil(slow.rig.manager.reconnectCountdown)
    }

    func testARetryThatWaitedCountsTowardTheNotEntitledStop() async {
        let slow = await self.makeSlowClose()
        slow.rig.transport.queuedResults = [.failure(SessionError.unreachable)]
            + Array(repeating: .failure(SessionError.notEntitled), count: 4)
        await self.run(slow.rig, until: 3_000)
        await self.finishClosing(slow)
        await self.run(slow.rig, until: 90_000)
        XCTAssertEqual(slow.rig.dials.times, [0, 3_000, 8_000, 18_000])
    }

    // MARK: - The network goes while the retry is asleep

    func testARetryDueWithTheNetworkDownWaitsForItsReturn() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        rig.manager.startNetworkMonitoring()
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 500)
        await self.setNetwork(rig, isUp: false)
        await self.run(rig, until: 10_000)
        XCTAssertEqual(rig.dials.times, [0])

        // Its return arms the next step of the table, 5 s.
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 26_000)
        XCTAssertEqual(rig.dials.times, [0, 15_000, 25_000])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testANetworkThatReturnsBeforeTheRetryIsDueKeepsTheEarnedDelay() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        rig.manager.startNetworkMonitoring()
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 250)
        await self.setNetwork(rig, isUp: false)
        await self.run(rig, until: 500)
        await self.setNetwork(rig, isUp: true)
        await self.run(rig, until: 7_000)
        XCTAssertEqual(rig.dials.times, [0, 1_500, 6_500])
        await rig.manager.disconnect(reason: .backgroundDrain)
    }

    func testARetryThatWaitedForADialDoesNotDialWithTheNetworkDown() async {
        let slow = await self.makeSlowClose()
        slow.rig.manager.startNetworkMonitoring()
        await self.setNetwork(slow.rig, isUp: true)
        await self.run(slow.rig, until: 2_000)
        await self.setNetwork(slow.rig, isUp: false)
        await self.run(slow.rig, until: 3_000)
        await self.finishClosing(slow)
        await self.run(slow.rig, until: 5_000)
        XCTAssertEqual(slow.rig.dials.times, [0])

        await self.setNetwork(slow.rig, isUp: true)
        await self.run(slow.rig, until: 11_000)
        XCTAssertEqual(slow.rig.dials.times, [0, 10_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }

    /// The path can read as down when the app has only just returned, so this dial isn't held back.
    func testRetryNowDialsWhateverTheNetworkLastSaid() async {
        let rig = self.makeRig()
        await rig.manager.connect()
        rig.manager.startNetworkMonitoring()
        await self.setNetwork(rig, isUp: false)
        await rig.manager.retryNow()
        XCTAssertEqual(rig.dials.times, [0, 0])
        await rig.manager.disconnect(reason: .backgroundDrain)

        // The same when it had to wait for a dial to close.
        let slow = await self.makeSlowClose()
        slow.rig.manager.startNetworkMonitoring()
        await self.setNetwork(slow.rig, isUp: true)
        await self.run(slow.rig, until: 500)
        let retry = Task { await slow.rig.manager.retryNow() }
        await self.settle(slow.rig)
        await self.setNetwork(slow.rig, isUp: false)
        await self.run(slow.rig, until: 3_000)
        await self.finishClosing(slow)
        await retry.value
        XCTAssertEqual(slow.rig.dials.times, [0, 3_000])
        await slow.rig.manager.disconnect(reason: .backgroundDrain)
    }
}
