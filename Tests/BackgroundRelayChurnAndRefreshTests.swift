// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import os
import SolstoneSPL
import XCTest

@MainActor
final class BackgroundRelayChurnAndRefreshTests: XCTestCase {
    private var tempDirectories: [URL] = []
    private var userDefaultsSuites: [String] = []
    private var probeSessions: [URLSession] = []

    override func tearDown() {
        TunnelProbeURLProtocol.reset()
        for session in self.probeSessions {
            session.invalidateAndCancel()
        }
        self.probeSessions.removeAll()
        for suite in self.userDefaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        self.userDefaultsSuites.removeAll()
        for dir in self.tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        self.tempDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - AC 2: isBackgroundAutoReconnectPermitted truth table

    func testIsBackgroundAutoReconnectPermittedTruthTable() {
        XCTAssertFalse(isBackgroundAutoReconnectPermitted(finishSyncingActive: false))
        XCTAssertTrue(isBackgroundAutoReconnectPermitted(finishSyncingActive: true))
        XCTAssertTrue(isBackgroundAutoReconnectPermitted(finishSyncingActive: false, syncProcessingActive: true))
        XCTAssertTrue(isBackgroundAutoReconnectPermitted(finishSyncingActive: false, observerAudioSustaining: true))
        XCTAssertTrue(isBackgroundAutoReconnectPermitted(finishSyncingActive: false, exportDownloadActive: true))
        XCTAssertTrue(isBackgroundAutoReconnectPermitted(finishSyncingActive: false, photosRefreshActive: true))
    }

    // MARK: - AC 1 & AC 2: .balanced drains and disconnects; .full keeps open then quiesces cleanly without churn

    func testBalancedLocationDrainsAndDisconnectsOnBackgroundEntry() async throws {
        let location = self.makeLocationManager(capability: .always(accuracy: .full))
        await location.start(tier: .balanced)
        await Self.yieldToMainActor()
        XCTAssertFalse(location.isSustainingBackground)

        var disconnectCount = 0
        var driveCount = 0
        let asserter = ChurnSpyBackgroundTaskAsserter()
        let drain = BackgroundDrainCoordinator(
            totals: { (failed: 0, pending: 0) },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            isSustaining: {
                isBackgroundTunnelSustained(
                    locationSustaining: location.isSustainingBackground,
                    finishSyncingActive: false
                )
            },
            isConnected: { true },
            drive: { driveCount += 1 },
            disconnect: { disconnectCount += 1 },
            asserter: asserter,
            settleInterval: .milliseconds(5)
        )

        await drain.run()
        XCTAssertEqual(disconnectCount, 1)
        XCTAssertEqual(driveCount, 0)
        XCTAssertEqual(asserter.beginCount, 0)
        await location.stop()
    }

    func testFullLocationKeepsTunnelOnBackgroundEntryThenQuiescesOnDropProbeFailureAndPathChangePreservingCounters() async throws {
        let location = self.makeLocationManager(capability: .always(accuracy: .full))
        await location.start(tier: .full)
        await Self.yieldToMainActor()
        XCTAssertTrue(location.isSustainingBackground)

        // Production wiring: isBackgroundTunnelSustained includes location, while
        // isBackgroundAutoReconnectPermitted excludes location.
        let isTunnelSustained: @MainActor () -> Bool = {
            isBackgroundTunnelSustained(
                locationSustaining: location.isSustainingBackground,
                finishSyncingActive: false
            )
        }
        let isAutoReconnectAllowed: @MainActor () -> Bool = {
            isBackgroundAutoReconnectPermitted(finishSyncingActive: false)
        }
        XCTAssertTrue(isTunnelSustained())
        XCTAssertFalse(isAutoReconnectAllowed())

        // 1. Background onDisconnect under .full Location keeps tunnel on background entry,
        // then quiesces cleanly to .disconnected with 0 reconnects and preserved counters.
        let transport = MockCFTunnelTransport()
        let pathSource = ChurnMockPathSource()
        let probeSession = self.makeProbeSession()
        TunnelProbeURLProtocol.handler = { request in
            (Self.httpResponse(url: request.url!, statusCode: 200), Data("{}".utf8))
        }
        let manager = self.makeManager(
            transport: transport,
            pathSource: pathSource,
            probeSession: probeSession,
            probePolicy: ProbeWatchdogPolicy(
                healthyInterval: .milliseconds(40),
                degradedInterval: .milliseconds(30),
                silentFailureLimit: 2,
                activeInboundFailureLimit: 6
            ),
            backgroundProbeInterval: .milliseconds(40),
            isBackgroundAutoReconnectAllowed: isAutoReconnectAllowed
        )
        manager.receiveScenePhase(.active)
        manager.startNetworkMonitoring()
        pathSource.trigger(Self.wifiPath)
        try await Self.waitUntil("initial wifi path applied") {
            manager.currentPathStatus?.isWiFi == true
        }

        // Seed genuine non-zero diagnostic counters via one foreground drop + reconnect.
        await manager.connect()
        XCTAssertEqual(manager.state, .connected(localPort: 54321, via: .remote))
        transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "seed_fault"))
        try await Self.waitUntil("foreground seed reconnect completed") {
            transport.connectCallCount == 2 && manager.state.isConnected
        }
        XCTAssertEqual(manager.reconnectCount, 1)
        XCTAssertGreaterThanOrEqual(manager.reconnectCountLastFiveMinutes(), 1)
        XCTAssertEqual(manager.inboundClosedFaultCounts["seed_fault"], 1)

        // Transition to background: BackgroundDrainCoordinator keeps the tunnel open because .full is active.
        manager.receiveScenePhase(.background)
        var drainDisconnectCount = 0
        let drain = BackgroundDrainCoordinator(
            totals: { (failed: 0, pending: 0) },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            isSustaining: isTunnelSustained,
            isConnected: { manager.state.isConnected },
            drive: {},
            disconnect: { drainDisconnectCount += 1 },
            asserter: ChurnSpyBackgroundTaskAsserter(),
            settleInterval: .milliseconds(5)
        )
        await drain.run()
        XCTAssertEqual(drainDisconnectCount, 0)
        XCTAssertTrue(manager.state.isConnected)

        // Simulated post-suspension wake: inboundClosed arrives in background under .full.
        let connectsBeforeDrop = transport.connectCallCount
        transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "bad_fd"))
        try await Self.waitUntil("background quiesced to disconnected on drop") {
            manager.state == .disconnected
        }
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertFalse(manager.isNetworkMonitoring)
        XCTAssertEqual(manager.reconnectCount, 1, "quiesce must preserve pre-seeded reconnectCount without incrementing")
        XCTAssertGreaterThanOrEqual(manager.reconnectCountLastFiveMinutes(), 1)
        XCTAssertEqual(manager.inboundClosedFaultCounts["seed_fault"], 1)
        XCTAssertEqual(manager.inboundClosedFaultCounts["bad_fd"], 1)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(transport.connectCallCount, connectsBeforeDrop)

        // 2. Background liveness probe failure under .full Location quiesces cleanly with 0 reconnects.
        manager.receiveScenePhase(.active)
        await manager.connect()
        XCTAssertTrue(manager.state.isConnected)
        let connectsBeforeProbeFailure = transport.connectCallCount
        manager.receiveScenePhase(.background)
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.cannotConnectToHost)
        }
        try await Self.waitUntil("background probe failure quiesced to disconnected") {
            manager.state == .disconnected
        }
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(manager.reconnectCount, 1)
        XCTAssertEqual(transport.connectCallCount, connectsBeforeProbeFailure)

        // 3. Background path interface switch under .full Location quiesces cleanly with 0 reconnects.
        TunnelProbeURLProtocol.handler = { request in
            (Self.httpResponse(url: request.url!, statusCode: 200), Data("{}".utf8))
        }
        manager.receiveScenePhase(.active)
        manager.startNetworkMonitoring()
        pathSource.trigger(Self.wifiPath)
        try await Self.waitUntil("wifi path re-applied") {
            manager.currentPathStatus?.isWiFi == true
        }
        await manager.connect()
        XCTAssertTrue(manager.state.isConnected)
        let connectsBeforePathSwitch = transport.connectCallCount
        manager.receiveScenePhase(.background)
        pathSource.trigger(Self.cellularPath)
        try await Self.waitUntil("background path switch quiesced to disconnected") {
            manager.state == .disconnected
        }
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(manager.reconnectCount, 1)
        XCTAssertEqual(transport.connectCallCount, connectsBeforePathSwitch)

        await manager.disconnect(reason: .backgroundDrain)
        await location.stop()
    }

    // MARK: - AC 2: Headless cold background launch fallbackScenePhase + UIKit-ordered foreground recovery

    func testHeadlessColdBackgroundLaunchUsesFallbackAndRecoversOnForeground() async throws {
        let fallbackPhase = ChurnPhaseBox(.background)
        let transport = MockCFTunnelTransport()
        let pathSource = ChurnMockPathSource()
        let probeSession = self.makeProbeSession()
        let probeCount = OSAllocatedUnfairLock(initialState: 0)
        TunnelProbeURLProtocol.handler = { request in
            probeCount.withLock { $0 += 1 }
            return (Self.httpResponse(url: request.url!, statusCode: 200), Data("{}".utf8))
        }
        let manager = self.makeManager(
            transport: transport,
            pathSource: pathSource,
            connectDeadline: .milliseconds(80),
            probeSession: probeSession,
            probePolicy: ProbeWatchdogPolicy(
                healthyInterval: .seconds(60),
                silentFailureLimit: 2,
                activeInboundFailureLimit: 6
            ),
            backgroundProbeInterval: .seconds(60),
            isBackgroundAutoReconnectAllowed: { false },
            fallbackScenePhase: { fallbackPhase.value }
        )
        XCTAssertFalse(manager.hasReceivedScenePhase)

        // 1. Failed connect() in headless background schedules 0 reconnects.
        transport.nextResult = .failure(.unreachable)
        await manager.connect()
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.inBackgroundCalls, [true])
        XCTAssertEqual(transport.connectCallCount, 1)

        // 2. Path monitor update in headless background schedules 0 reconnects.
        manager.startNetworkMonitoring()
        pathSource.trigger(Self.wifiPath)
        try await Self.waitUntil("wifi path observed") {
            manager.currentPathStatus?.isWiFi == true
        }
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.connectCallCount, 1)

        // 3. Connect watchdog timeout in headless background schedules 0 reconnects.
        transport.suspendConnectUntilDisconnect = true
        let stalledTask = Task { @MainActor in await manager.connect() }
        try await Self.waitUntil("watchdog fired in headless background") {
            manager.state == .error(.unreachable) && transport.disconnectCallCount >= 2
        }
        await stalledTask.value
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.connectCallCount, 2)

        // 4. Successful headless background connect, then UIKit flips applicationState to .active
        // BEFORE SwiftUI calls receiveScenePhase(.active).
        transport.suspendConnectUntilDisconnect = false
        transport.nextResult = .success(55100)
        await manager.connect()
        XCTAssertEqual(manager.state, .connected(localPort: 55100, via: .remote))
        XCTAssertEqual(transport.inBackgroundCalls, [true])
        let probesBeforeForeground = probeCount.withLock { $0 }

        // Flip fallbackScenePhase to .active first (exact UIKit ordering).
        fallbackPhase.value = .active
        manager.receiveScenePhase(.active)

        try await Self.waitUntil("transport restored to foreground cadence and immediate probe ran") {
            transport.inBackgroundCalls == [true, false] && probeCount.withLock { $0 } > probesBeforeForeground
        }

        // 5. Headless onDisconnect quiesces to .disconnected with 0 retries.
        let headlessTransport = MockCFTunnelTransport()
        let headlessManager = self.makeManager(
            transport: headlessTransport,
            isBackgroundAutoReconnectAllowed: { false },
            fallbackScenePhase: { .background }
        )
        await headlessManager.connect()
        XCTAssertTrue(headlessManager.state.isConnected)
        headlessTransport.simulateDisconnect(error: SessionError.inboundClosed(fault: "headless_drop"))
        try await Self.waitUntil("headless background drop quiesced") {
            headlessManager.state == .disconnected
        }
        XCTAssertNil(headlessManager.reconnectCountdown)
        XCTAssertEqual(headlessTransport.connectCallCount, 1)

        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
        await headlessManager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - AC 2: Non-retryable errors (.revoked vs .refusalsExhausted) in background

    func testNonRetryableBackgroundDisconnectPreservesRevokedAndRefusalsExhausted() async throws {
        // 1. .revoked enters .error(.revoked), fires onTunnelRevoked once, schedules 0 retries.
        let revokedTransport = MockCFTunnelTransport()
        let revokedManager = self.makeManager(
            transport: revokedTransport,
            isBackgroundAutoReconnectAllowed: { false }
        )
        var revokedCallbackCount = 0
        revokedManager.onStateChanged = { state in
            if case .error(.revoked) = state {
                revokedCallbackCount += 1
            }
        }
        revokedManager.receiveScenePhase(.active)
        await revokedManager.connect()
        revokedManager.receiveScenePhase(.background)

        revokedTransport.simulateDisconnect(error: SessionError.revoked)
        try await Self.waitUntil("entered .error(.revoked)") {
            revokedManager.state == .error(.revoked)
        }
        XCTAssertEqual(revokedCallbackCount, 1)
        XCTAssertNil(revokedManager.reconnectCountdown)
        XCTAssertEqual(revokedTransport.connectCallCount, 1)

        // 2. .refusalsExhausted enters .error(.refusalsExhausted), does NOT fire onTunnelRevoked, schedules 0 retries.
        let exhaustedTransport = MockCFTunnelTransport()
        let exhaustedManager = self.makeManager(
            transport: exhaustedTransport,
            isBackgroundAutoReconnectAllowed: { false }
        )
        var exhaustedRevokedCallbackCount = 0
        exhaustedManager.onStateChanged = { state in
            if case .error(.revoked) = state {
                exhaustedRevokedCallbackCount += 1
            }
        }
        exhaustedManager.receiveScenePhase(.active)
        await exhaustedManager.connect()
        exhaustedManager.receiveScenePhase(.background)

        exhaustedTransport.simulateDisconnect(error: SessionError.refusalsExhausted)
        try await Self.waitUntil("entered .error(.refusalsExhausted)") {
            exhaustedManager.state == .error(.refusalsExhausted)
        }
        XCTAssertEqual(exhaustedRevokedCallbackCount, 0)
        XCTAssertNil(exhaustedManager.reconnectCountdown)
        XCTAssertEqual(exhaustedTransport.connectCallCount, 1)

        await revokedManager.disconnect(reason: .backgroundDrain)
        await exhaustedManager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - AC 2: Already-armed retryTask suppressed after background transition

    func testAlreadyArmedRetryTaskSuppressesConnectWhenBackgrounded() async throws {
        let transport = MockCFTunnelTransport()
        transport.nextResult = .failure(.unreachable)
        let manager = self.makeManager(
            transport: transport,
            isBackgroundAutoReconnectAllowed: { false }
        )
        manager.receiveScenePhase(.active)
        await manager.connect()
        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertNotNil(manager.reconnectCountdown)

        manager.receiveScenePhase(.background)
        try await Self.waitUntil("armed retry timer cleared without connecting", timeout: .seconds(5)) {
            manager.reconnectCountdown == nil
        }
        XCTAssertEqual(transport.connectCallCount, 1)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - AC 2: pathMonitor all four arms in background (unsustained vs sustained positive twin)

    func testBackgroundPathMonitorFourArmsUnsustainedAndSustainedTwin() async throws {
        // --- Unsustained: isBackgroundAutoReconnectAllowed == false ---
        let pathSource = ChurnMockPathSource()
        let transport = MockCFTunnelTransport()
        let allowed = ChurnFlagBox(false)
        let manager = self.makeManager(
            transport: transport,
            pathSource: pathSource,
            isBackgroundAutoReconnectAllowed: { allowed.value }
        )
        manager.receiveScenePhase(.active)
        manager.startNetworkMonitoring()
        pathSource.trigger(Self.wifiPath)
        try await Self.waitUntil("initial wifi applied") { manager.currentPathStatus?.isWiFi == true }

        // Arm 1: .connected -> interface change quiesces cleanly to .disconnected with 0 reconnects.
        await manager.connect()
        XCTAssertTrue(manager.state.isConnected)
        manager.receiveScenePhase(.background)
        pathSource.trigger(Self.cellularPath)
        try await Self.waitUntil("connected arm quiesced on background interface switch") {
            manager.state == .disconnected
        }
        XCTAssertEqual(transport.connectCallCount, 1)
        XCTAssertNil(manager.reconnectCountdown)

        // Arm 2: .disconnected -> path restore in background schedules 0 reconnects.
        manager.startNetworkMonitoring()
        pathSource.trigger(Self.wifiPath)
        try await Self.waitUntil("disconnected arm observed wifi") { manager.currentPathStatus?.isWiFi == true }
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.connectCallCount, 1)

        // Arm 3: .error(.unreachable) -> path restore in background schedules 0 reconnects.
        transport.nextResult = .failure(.unreachable)
        await manager.connect()
        XCTAssertEqual(manager.state, .error(.unreachable))
        XCTAssertEqual(transport.connectCallCount, 2)
        pathSource.trigger(Self.cellularPath)
        try await Self.waitUntil("error arm observed cellular") { manager.currentPathStatus?.isCellular == true }
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.connectCallCount, 2)

        // Arm 4: .waitingForHome -> interface switch in background updates baseline without redriving.
        manager.receiveScenePhase(.active)
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let waitingTask = Task { @MainActor in await manager.connect() }
        try await Self.waitUntil("entered waitingForHome") {
            manager.state == .waitingForHome && transport.connectCallCount == 3
        }
        manager.receiveScenePhase(.background)
        pathSource.trigger(Self.wifiPath)
        try await Self.waitUntil("waitingForHome observed wifi without redriving") {
            manager.currentPathStatus?.isWiFi == true
        }
        // The wifi event's redrive decision runs just after the path is applied. Join it before
        // `allowed` flips, or it can redial here and swallow the cellular switch below.
        await manager.redriveFromWaitingForHome(reason: .networkChanged)
        XCTAssertEqual(transport.connectCallCount, 3)
        XCTAssertEqual(manager.state, .waitingForHome)

        // --- Positive twin: flip isBackgroundAutoReconnectAllowed = true ---
        // Because baseline updated to wifi while unsustained, switching to cellular redrives now!
        allowed.value = true
        transport.emitAwaitingBrokerBeforeResult = false
        transport.suspendAfterAwaitingBroker = false
        transport.nextResult = .success(55200)
        pathSource.trigger(Self.cellularPath)
        try await Self.waitUntil("sustained waitingForHome redrove on cellular") {
            transport.connectCallCount == 4 && manager.state == .connected(localPort: 55200, via: .remote)
        }
        await waitingTask.value

        // Positive twin Arm 1: .connected interface change forces reconnect and dials.
        transport.nextResult = .success(55201)
        pathSource.trigger(Self.wifiPath)
        try await Self.waitUntil("sustained connected reconnected on wifi", timeout: .seconds(5)) {
            transport.connectCallCount == 5 && manager.state == .connected(localPort: 55201, via: .remote)
        }

        // Positive twin Arm 3: .error(.unreachable) schedules reconnect on path change.
        transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "sustained_drop"))
        try await Self.waitUntil("sustained background drop reconnected", timeout: .seconds(5)) {
            transport.connectCallCount == 6 && manager.state.isConnected
        }

        // Positive twin Arm 2: .disconnected schedules reconnect on path change.
        await manager.disconnect(reason: .backgroundDrain)
        manager.startNetworkMonitoring()
        transport.nextResult = .success(55202)
        pathSource.trigger(Self.cellularPath)
        try await Self.waitUntil("sustained disconnected scheduled reconnect on path restore", timeout: .seconds(5)) {
            transport.connectCallCount == 7 && manager.state == .connected(localPort: 55202, via: .remote)
        }

        manager.stopNetworkMonitoring()
        await manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - AC 2: forceReconnect stale-epoch guard across await transport.disconnect()

    func testForceReconnectStaleEpochDoesNotClobberFreshAttemptAfterDisconnect() async throws {
        let transport = MockCFTunnelTransport()
        let manager = self.makeManager(
            transport: transport,
            isBackgroundAutoReconnectAllowed: { true }
        )
        manager.receiveScenePhase(.active)
        await manager.connect()
        XCTAssertEqual(transport.connectCallCount, 1)

        let disconnectGate = ChurnAsyncGate()
        transport.onDisconnectAwaited = {
            await disconnectGate.waitOnce()
        }

        transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "stale_race"))
        try await Self.waitUntil("first forceReconnect suspended in transport.disconnect") {
            disconnectGate.hasEntered
        }

        // Concurrent retryNow() advances epoch and connects cleanly while first forceReconnect is suspended.
        transport.nextResult = .success(55300)
        await manager.retryNow()
        XCTAssertEqual(manager.state, .connected(localPort: 55300, via: .remote))
        XCTAssertEqual(transport.connectCallCount, 2)

        // Release the stale forceReconnect's disconnect() — it must NOT arm a retry or disturb epoch 2.
        disconnectGate.release()
        await Self.yieldToMainActor()
        XCTAssertEqual(manager.state, .connected(localPort: 55300, via: .remote))
        XCTAssertNil(manager.reconnectCountdown)
        XCTAssertEqual(transport.connectCallCount, 2)

        await manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - AC 3: connectForSourceRefresh cold-wake race suite

    func testConnectForSourceRefreshWarmTunnelFastPath() async throws {
        let transport = MockCFTunnelTransport()
        let probeSession = self.makeProbeSession()
        TunnelProbeURLProtocol.handler = { request in
            (Self.httpResponse(url: request.url!, statusCode: 200), Data("{}".utf8))
        }
        let manager = self.makeManager(transport: transport, probeSession: probeSession)
        manager.receiveScenePhase(.active)
        await manager.connect()
        let epochBefore = manager.connectionEpoch

        var dialStarted = false
        let ok = await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
        XCTAssertTrue(ok)
        XCTAssertFalse(dialStarted)
        XCTAssertEqual(manager.connectionEpoch, epochBefore)
        XCTAssertEqual(transport.connectCallCount, 1)
        await manager.disconnect(reason: .backgroundDrain)
    }

    func testConnectForSourceRefreshDeadConnectedReplacesPreservingCounters() async throws {
        let transport = MockCFTunnelTransport()
        let probeSession = self.makeProbeSession()
        TunnelProbeURLProtocol.handler = { request in
            (Self.httpResponse(url: request.url!, statusCode: 200), Data("{}".utf8))
        }
        let manager = self.makeManager(
            transport: transport,
            probeSession: probeSession,
            isBackgroundAutoReconnectAllowed: { true }
        )
        manager.receiveScenePhase(.active)
        await manager.connect()

        // Seed non-zero counters via one foreground drop + reconnect.
        transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "prior_fault"))
        try await Self.waitUntil("seed reconnect completed") {
            transport.connectCallCount == 2 && manager.state.isConnected
        }
        let seededEpoch = manager.connectionEpoch
        XCTAssertEqual(manager.reconnectCount, 1)
        XCTAssertEqual(manager.inboundClosedFaultCounts["prior_fault"], 1)

        // Simulate cold wake where socket is dead before inboundClosed is processed.
        manager.receiveScenePhase(.background)
        TunnelProbeURLProtocol.handler = { _ in
            throw URLError(.cannotConnectToHost)
        }
        transport.nextResult = .success(55400)

        var dialStarted = false
        let ok = await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
        XCTAssertTrue(ok)
        XCTAssertTrue(dialStarted)
        XCTAssertGreaterThan(manager.connectionEpoch, seededEpoch)
        XCTAssertEqual(manager.activeConnection?.port, 55400)
        // Diagnostic counters were preserved (not wiped by disconnectCurrentTransport).
        XCTAssertGreaterThanOrEqual(manager.reconnectCount, 1)
        XCTAssertGreaterThanOrEqual(manager.reconnectCountLastFiveMinutes(), 1)
        XCTAssertEqual(manager.inboundClosedFaultCounts["prior_fault"], 1)
        await manager.disconnect(reason: .backgroundDrain)
    }

    func testConnectForSourceRefreshMidProbeInboundClosedVariants() async throws {
        // Variant (a): inboundClosed mid-probe under isBackgroundAutoReconnectAllowed == true
        // arms 1s retryTask -> connectForSourceRefresh cancels backoff and reconnects well under 1s.
        do {
            let transport = MockCFTunnelTransport()
            let probeSession = self.makeProbeSession()
            let manager = self.makeManager(
                transport: transport,
                probeSession: probeSession,
                isBackgroundAutoReconnectAllowed: { true }
            )
            manager.receiveScenePhase(.active)
            await manager.connect()
            manager.receiveScenePhase(.background)
            transport.nextResult = .success(55410)

            TunnelProbeURLProtocol.asyncHandler = { _ in
                await MainActor.run {
                    transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "mid_probe_allowed"))
                }
                // Let forceReconnect enter .error and arm retryTask before probe fails.
                try? await Task.sleep(for: .milliseconds(30))
                throw URLError(.cannotConnectToHost)
            }

            let started = ContinuousClock.now
            var dialStarted = false
            let ok = await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
            let elapsed = ContinuousClock.now - started
            XCTAssertTrue(ok)
            XCTAssertTrue(dialStarted)
            XCTAssertLessThan(elapsed, .milliseconds(800))
            XCTAssertEqual(manager.activeConnection?.port, 55410)
            await manager.disconnect(reason: .backgroundDrain)
        }

        // Variant (b): inboundClosed mid-probe under isBackgroundAutoReconnectAllowed == false
        // quiesces to .disconnected -> connectForSourceRefresh reconnects immediately.
        do {
            let transport = MockCFTunnelTransport()
            let probeSession = self.makeProbeSession()
            let manager = self.makeManager(
                transport: transport,
                probeSession: probeSession,
                isBackgroundAutoReconnectAllowed: { false }
            )
            manager.receiveScenePhase(.active)
            await manager.connect()
            manager.receiveScenePhase(.background)
            transport.nextResult = .success(55411)

            TunnelProbeURLProtocol.asyncHandler = { _ in
                await MainActor.run {
                    transport.simulateDisconnect(error: SessionError.inboundClosed(fault: "mid_probe_quiesce"))
                }
                try? await Task.sleep(for: .milliseconds(30))
                throw URLError(.cannotConnectToHost)
            }

            var dialStarted = false
            let ok = await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
            XCTAssertTrue(ok)
            XCTAssertTrue(dialStarted)
            XCTAssertEqual(manager.activeConnection?.port, 55411)
            await manager.disconnect(reason: .backgroundDrain)
        }

        // Variant (c): inboundClosed(.revoked) mid-probe -> returns false without redialing or claiming ownership.
        do {
            let transport = MockCFTunnelTransport()
            let probeSession = self.makeProbeSession()
            let manager = self.makeManager(
                transport: transport,
                probeSession: probeSession,
                isBackgroundAutoReconnectAllowed: { true }
            )
            manager.receiveScenePhase(.active)
            await manager.connect()
            manager.receiveScenePhase(.background)

            TunnelProbeURLProtocol.asyncHandler = { _ in
                await MainActor.run {
                    transport.simulateDisconnect(error: SessionError.revoked)
                }
                try? await Task.sleep(for: .milliseconds(30))
                throw URLError(.cannotConnectToHost)
            }

            var dialStarted = false
            let ok = await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
            XCTAssertFalse(ok)
            XCTAssertFalse(dialStarted)
            XCTAssertEqual(manager.state, .error(.revoked))
            XCTAssertEqual(transport.connectCallCount, 1)
            await manager.disconnect(reason: .backgroundDrain)
        }

        // Variant (d): mid-probe replacement by another caller -> returns true without calling onStartDial.
        do {
            let transport = MockCFTunnelTransport()
            let probeSession = self.makeProbeSession()
            let manager = self.makeManager(
                transport: transport,
                probeSession: probeSession,
                isBackgroundAutoReconnectAllowed: { true }
            )
            manager.receiveScenePhase(.active)
            await manager.connect()
            manager.receiveScenePhase(.background)

            TunnelProbeURLProtocol.asyncHandler = { _ in
                await MainActor.run {
                    transport.nextResult = .success(55412)
                }
                await manager.disconnect(reason: .backgroundDrain)
                await manager.connect()
                throw URLError(.cancelled)
            }

            var dialStarted = false
            let ok = await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
            XCTAssertTrue(ok)
            XCTAssertFalse(dialStarted, "must not claim ownership when another caller already replaced the epoch")
            XCTAssertEqual(manager.activeConnection?.port, 55412)
            XCTAssertEqual(transport.connectCallCount, 2)
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    func testConnectForSourceRefreshWaitingForHomeRedrivesInsteadOfHanging() async throws {
        let transport = MockCFTunnelTransport()
        transport.emitAwaitingBrokerBeforeResult = true
        transport.suspendAfterAwaitingBroker = true
        let manager = self.makeManager(
            transport: transport,
            isBackgroundAutoReconnectAllowed: { true }
        )
        manager.receiveScenePhase(.active)
        let parkedConnect = Task { @MainActor in await manager.connect() }
        try await Self.waitUntil("entered waitingForHome") {
            manager.state == .waitingForHome && transport.connectCallCount == 1
        }
        manager.receiveScenePhase(.background)

        transport.emitAwaitingBrokerBeforeResult = false
        transport.suspendAfterAwaitingBroker = false
        transport.nextResult = .success(55420)

        var dialStarted = false
        let ok = await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
        await parkedConnect.value
        XCTAssertTrue(ok)
        XCTAssertTrue(dialStarted)
        XCTAssertEqual(transport.connectCallCount, 2)
        XCTAssertEqual(manager.activeConnection?.port, 55420)
        await manager.disconnect(reason: .backgroundDrain)
    }

    func testConnectForSourceRefreshConnectingJoinsOnceOnSuccessAndFailure() async throws {
        // Failure: joins in-flight dial once and returns false without starting a second dial.
        do {
            let transport = MockCFTunnelTransport()
            transport.suspendConnectUntilDisconnect = true
            let manager = self.makeManager(
                transport: transport,
                isBackgroundAutoReconnectAllowed: { false }
            )
            manager.receiveScenePhase(.background)
            let inFlight = Task { @MainActor in await manager.connect() }
            try await Self.waitUntil("in-flight dial started") {
                manager.state == .connecting && transport.connectCallCount == 1
            }

            var dialStarted = false
            let refreshTask = Task { @MainActor in
                await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
            }
            await Self.yieldToMainActor()
            transport.failSuspendedConnect(error: SessionError.unreachable)

            let ok = await refreshTask.value
            await inFlight.value
            XCTAssertFalse(ok)
            XCTAssertFalse(dialStarted)
            XCTAssertEqual(transport.connectCallCount, 1)
            await manager.disconnect(reason: .backgroundDrain)
        }

        // Success: joins in-flight dial once and returns true with 0 extra probes.
        do {
            let transport = MockCFTunnelTransport()
            transport.suspendConnectUntilDisconnect = true
            let probeSession = self.makeProbeSession()
            let probeCalls = OSAllocatedUnfairLock(initialState: 0)
            TunnelProbeURLProtocol.handler = { request in
                probeCalls.withLock { $0 += 1 }
                return (Self.httpResponse(url: request.url!, statusCode: 200), Data("{}".utf8))
            }
            let manager = self.makeManager(
                transport: transport,
                probeSession: probeSession,
                isBackgroundAutoReconnectAllowed: { true }
            )
            manager.receiveScenePhase(.background)
            let inFlight = Task { @MainActor in await manager.connect() }
            try await Self.waitUntil("in-flight dial started") {
                manager.state == .connecting && transport.connectCallCount == 1
            }

            var dialStarted = false
            let refreshTask = Task { @MainActor in
                await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
            }
            await Self.yieldToMainActor()
            transport.completeSuspendedConnect(port: 55430)

            let ok = await refreshTask.value
            await inFlight.value
            XCTAssertTrue(ok)
            XCTAssertFalse(dialStarted)
            XCTAssertEqual(probeCalls.withLock { $0 }, 0)
            XCTAssertEqual(transport.connectCallCount, 1)
            XCTAssertEqual(manager.activeConnection?.port, 55430)
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    func testConnectForSourceRefreshAwaitsLingeringCancelledConnectTaskBeforeRedial() async throws {
        let transport = MockCFTunnelTransport()
        // connectDelay uses `try? await Task.sleep`, so the first connectTask lingers briefly
        // after connectWatchdogTask cancels it and transitions state to .error(.unreachable).
        transport.connectDelay = .milliseconds(250)
        transport.nextResult = .failure(.unreachable)
        let manager = self.makeManager(
            transport: transport,
            connectDeadline: .milliseconds(40),
            isBackgroundAutoReconnectAllowed: { false }
        )
        manager.receiveScenePhase(.background)

        let initialTask = Task { @MainActor in await manager.connect() }
        try await Self.waitUntil("watchdog fired and entered .error(.unreachable)") {
            manager.state == .error(.unreachable)
        }

        // First connectTask is still winding down inside connectDelay; clear delay for the fresh dial.
        transport.connectDelay = nil
        transport.nextResult = .success(55440)
        var dialStarted = false
        let ok = await manager.connectForSourceRefresh(onStartDial: { dialStarted = true })
        await initialTask.value
        XCTAssertTrue(ok)
        XCTAssertTrue(dialStarted)
        XCTAssertEqual(transport.connectCallCount, 2)
        XCTAssertEqual(manager.activeConnection?.port, 55440)
        await manager.disconnect(reason: .backgroundDrain)
    }

    // MARK: - AC 3: Production PhotosRefreshOpportunity.make factory ownership matrix

    func testPhotosRefreshOpportunityFactoryOwnershipMatrix() async throws {
        let location = self.makeLocationManager(capability: .always(accuracy: .full))
        await location.start(tier: .full)
        await Self.yieldToMainActor()
        XCTAssertTrue(location.isSustainingBackground)

        // (a) Replacing a dead .connected tunnel in background under .full Location -> end(grant:) disconnects it.
        do {
            let transport = MockCFTunnelTransport()
            let probeSession = self.makeProbeSession()
            TunnelProbeURLProtocol.handler = { _ in throw URLError(.cannotConnectToHost) }

            weak var opportunityRef: PhotosRefreshOpportunity?
            let manager = self.makeManager(
                transport: transport,
                probeSession: probeSession,
                isBackgroundAutoReconnectAllowed: {
                    isBackgroundAutoReconnectPermitted(
                        finishSyncingActive: false,
                        photosRefreshActive: opportunityRef?.isUsingTunnel == true
                    )
                }
            )
            let opportunity = PhotosRefreshOpportunity.make(
                tunnel: manager,
                wantsRefresh: { true },
                deliverWithMode: { _ in true },
                isInBackground: { true }
            )
            opportunityRef = opportunity

            manager.receiveScenePhase(.active)
            await manager.connect()
            manager.receiveScenePhase(.background)
            transport.nextResult = .success(55501)

            let grant = UUID()
            let ok = await opportunity.run(grant: grant)
            XCTAssertTrue(ok)
            XCTAssertEqual(manager.activeConnection?.port, 55501)

            // Even though .full Location is active, isBackgroundAutoReconnectPermitted excludes Location,
            // so end(grant:) disconnects the replacement tunnel cleanly.
            XCTAssertTrue(isBackgroundTunnelSustained(locationSustaining: location.isSustainingBackground, finishSyncingActive: false))
            await opportunity.end(grant: grant)
            XCTAssertEqual(manager.state, .disconnected)
            await manager.disconnect(reason: .backgroundDrain)
        }

        // (b) Warm .connected tunnel -> end(grant:) leaves it connected.
        do {
            let transport = MockCFTunnelTransport()
            let probeSession = self.makeProbeSession()
            TunnelProbeURLProtocol.handler = { request in
                (Self.httpResponse(url: request.url!, statusCode: 200), Data("{}".utf8))
            }
            weak var opportunityRef: PhotosRefreshOpportunity?
            let manager = self.makeManager(
                transport: transport,
                probeSession: probeSession,
                isBackgroundAutoReconnectAllowed: {
                    isBackgroundAutoReconnectPermitted(
                        finishSyncingActive: false,
                        photosRefreshActive: opportunityRef?.isUsingTunnel == true
                    )
                }
            )
            let opportunity = PhotosRefreshOpportunity.make(
                tunnel: manager,
                wantsRefresh: { true },
                deliverWithMode: { _ in true },
                isInBackground: { true }
            )
            opportunityRef = opportunity

            manager.receiveScenePhase(.active)
            await manager.connect()
            let epochBefore = manager.connectionEpoch
            manager.receiveScenePhase(.background)

            let grant = UUID()
            let ok = await opportunity.run(grant: grant)
            XCTAssertTrue(ok)
            XCTAssertEqual(manager.connectionEpoch, epochBefore)

            await opportunity.end(grant: grant)
            XCTAssertTrue(manager.state.isConnected, "warm tunnel must remain connected after end(grant:)")
            XCTAssertEqual(manager.connectionEpoch, epochBefore)
            await manager.disconnect(reason: .backgroundDrain)
        }

        // (c) BGTask expiration while connectForSourceRefresh() is suspended mid-dial -> end(grant:) cancels & disconnects.
        do {
            let transport = MockCFTunnelTransport()
            transport.suspendConnectUntilDisconnect = true
            weak var opportunityRef: PhotosRefreshOpportunity?
            let manager = self.makeManager(
                transport: transport,
                isBackgroundAutoReconnectAllowed: {
                    isBackgroundAutoReconnectPermitted(
                        finishSyncingActive: false,
                        photosRefreshActive: opportunityRef?.isUsingTunnel == true
                    )
                }
            )
            let opportunity = PhotosRefreshOpportunity.make(
                tunnel: manager,
                wantsRefresh: { true },
                deliverWithMode: { _ in true },
                isInBackground: { true }
            )
            opportunityRef = opportunity
            manager.receiveScenePhase(.background)

            let grant = UUID()
            let runTask = Task { @MainActor in
                await opportunity.run(grant: grant)
            }
            try await Self.waitUntil("mid-dial suspended") {
                manager.state == .connecting && transport.connectCallCount == 1
            }

            runTask.cancel()
            await opportunity.end(grant: grant)
            let ok = await runTask.value
            XCTAssertFalse(ok)
            XCTAssertEqual(manager.state, .disconnected)
            XCTAssertNil(manager.reconnectCountdown)
            XCTAssertGreaterThanOrEqual(transport.disconnectCallCount, 1)
            await manager.disconnect(reason: .backgroundDrain)
        }

        // (d) Failed dial (arms retry while activeGrant != nil) -> end(grant:) cancels retry and disconnects.
        do {
            let transport = MockCFTunnelTransport()
            transport.nextResult = .failure(.unreachable)
            weak var opportunityRef: PhotosRefreshOpportunity?
            let manager = self.makeManager(
                transport: transport,
                isBackgroundAutoReconnectAllowed: {
                    isBackgroundAutoReconnectPermitted(
                        finishSyncingActive: false,
                        photosRefreshActive: opportunityRef?.isUsingTunnel == true
                    )
                }
            )
            let opportunity = PhotosRefreshOpportunity.make(
                tunnel: manager,
                wantsRefresh: { true },
                deliverWithMode: { _ in true },
                isInBackground: { true }
            )
            opportunityRef = opportunity
            manager.receiveScenePhase(.background)

            let grant = UUID()
            let ok = await opportunity.run(grant: grant)
            XCTAssertFalse(ok)
            XCTAssertNotNil(manager.reconnectCountdown, "retry should arm while grant is active")

            await opportunity.end(grant: grant)
            XCTAssertEqual(manager.state, .disconnected)
            XCTAssertNil(manager.reconnectCountdown, "end(grant:) must cancel retry timer on failed dial")
            await manager.disconnect(reason: .backgroundDrain)
        }

        // (e) Foregrounding mid-grant consumes ownsConnection so a later warm-tunnel background grant leaves it connected.
        do {
            let transport = MockCFTunnelTransport()
            let probeSession = self.makeProbeSession()
            TunnelProbeURLProtocol.handler = { request in
                (Self.httpResponse(url: request.url!, statusCode: 200), Data("{}".utf8))
            }
            let inBackground = ChurnFlagBox(true)
            weak var opportunityRef: PhotosRefreshOpportunity?
            let manager = self.makeManager(
                transport: transport,
                probeSession: probeSession,
                isBackgroundAutoReconnectAllowed: {
                    isBackgroundAutoReconnectPermitted(
                        finishSyncingActive: false,
                        photosRefreshActive: opportunityRef?.isUsingTunnel == true
                    )
                }
            )
            let opportunity = PhotosRefreshOpportunity.make(
                tunnel: manager,
                wantsRefresh: { true },
                deliverWithMode: { _ in true },
                isInBackground: { inBackground.value }
            )
            opportunityRef = opportunity
            manager.receiveScenePhase(.background)

            // Grant 1 dials in background -> ownsConnection = true, then user foregrounds before end(grant:).
            let grant1 = UUID()
            let grant1OK = await opportunity.run(grant: grant1)
            XCTAssertTrue(grant1OK)
            inBackground.value = false
            manager.receiveScenePhase(.active)
            await opportunity.end(grant: grant1)
            XCTAssertTrue(manager.state.isConnected, "foregrounded tunnel must stay open")

            // Grant 2 runs later in background on that warm tunnel (probe alive -> onStartDial NOT called).
            inBackground.value = true
            manager.receiveScenePhase(.background)
            let grant2 = UUID()
            let grant2OK = await opportunity.run(grant: grant2)
            XCTAssertTrue(grant2OK)
            await opportunity.end(grant: grant2)
            XCTAssertTrue(manager.state.isConnected, "grant 1 ownership must not leak into grant 2")
            await manager.disconnect(reason: .backgroundDrain)
        }

        await location.stop()
    }

    // MARK: - Helpers

    private static let wifiPath = NetworkPathStatus(
        isSatisfied: true,
        isWiFi: true,
        isCellular: false,
        isExpensive: false,
        isConstrained: false
    )

    private static let cellularPath = NetworkPathStatus(
        isSatisfied: true,
        isWiFi: false,
        isCellular: true,
        isExpensive: true,
        isConstrained: false
    )

    private func makeProbeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TunnelProbeURLProtocol.self]
        let session = URLSession(configuration: config)
        self.probeSessions.append(session)
        return session
    }

    private func makeManager(
        transport: MockCFTunnelTransport,
        pathSource: ChurnMockPathSource = ChurnMockPathSource(),
        connectDeadline: Duration = .seconds(5),
        probeSession: URLSession = AuthenticatedHomeClient.sharedEphemeralLoopbackSession,
        probePolicy: ProbeWatchdogPolicy = ProbeWatchdogPolicy(
            healthyInterval: .seconds(60),
            silentFailureLimit: 2,
            activeInboundFailureLimit: 6
        ),
        backgroundProbeInterval: Duration = .seconds(60),
        isBackgroundAutoReconnectAllowed: @escaping @MainActor () -> Bool = { false },
        fallbackScenePhase: @escaping @MainActor () -> TunnelScenePhase = { .active }
    ) -> TunnelManager {
        let pairing = Self.fixturePairing()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChurnTest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempDirectories.append(dir)
        let suite = "ChurnTest.age.\(UUID().uuidString)"
        self.userDefaultsSuites.append(suite)
        return TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("endpoints.json")),
            pathMonitor: PathMonitor(source: pathSource),
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {},
            connectDeadline: connectDeadline,
            probeSession: probeSession,
            probeWatchdogPolicy: probePolicy,
            backgroundProbeInterval: backgroundProbeInterval,
            isBackgroundAutoReconnectAllowed: isBackgroundAutoReconnectAllowed,
            fallbackScenePhase: fallbackScenePhase,
            random: { range in range.lowerBound },
            automaticallyReconnectOnCredentialReplacement: false,
            ageGate: AgeSignalGate(isEnabled: false, store: AgeSignalStore(suiteName: suite))
        )
    }

    private func makeLocationManager(capability: LocationCapability) -> LocationManager {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChurnLoc-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempDirectories.append(dir)
        let suite = "ChurnLoc.\(UUID().uuidString)"
        self.userDefaultsSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let clock = MockObserverClock()
        let provider = MockLocationProvider()
        provider.capability = capability
        let uploader = MobileSegmentUploader(
            store: MobileSegmentStore(rootURL: dir.appendingPathComponent("MobileSegment", isDirectory: true)),
            clock: clock
        )
        let engine = MobileSegmentEngine(uploader: uploader, clock: clock)
        return LocationManager(
            provider: provider,
            mobileSegmentEngine: engine,
            clock: clock,
            defaults: defaults
        )
    }

    private nonisolated static func httpResponse(url: URL, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
    }

    private static func yieldToMainActor(rounds: Int = 15) async {
        for _ in 0..<rounds {
            await Task.yield()
        }
    }

    private static func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("Timed out waiting for: \(description)")
    }

    private nonisolated static func fixturePairing() -> StoredPairing {
        let instanceID = "instance-churn-test"
        let claims: [String: Any] = [
            "iss": "independent-issuer",
            "sub": "instance:\(instanceID)",
            "aud": "spl-relay",
            "scope": "session.dial",
            "ver": 2,
            "instance_id": instanceID,
            "iat": 1_767_225_600,
            "exp": 2_082_758_400,
            "jti": "churn-jti",
        ]
        let payload = try! JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let token = "e30.\(payload).sig"
        return StoredPairing(
            instanceID: instanceID,
            homeLabel: "sol",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "c", count: 64))",
            clientCertPEM: CertlessTrustConstants.leafPEM,
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .enrolled(deviceToken: token, expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8676, scope: "")],
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
    }
}

private final class ChurnMockPathSource: PathMonitoringSource, @unchecked Sendable {
    var handler: (@Sendable (NetworkPathStatus) -> Void)?

    func start(onPathChange: @Sendable @escaping (NetworkPathStatus) -> Void) {
        self.handler = onPathChange
    }

    func stop() {
        self.handler = nil
    }

    func trigger(_ status: NetworkPathStatus) {
        self.handler?(status)
    }
}

@MainActor
private final class ChurnSpyBackgroundTaskAsserter: BackgroundTaskAsserting {
    private(set) var beginCount = 0
    private(set) var endCount = 0

    func begin(expirationHandler: @escaping @MainActor () -> Void) -> Bool {
        self.beginCount += 1
        return true
    }

    func end() {
        self.endCount += 1
    }
}

@MainActor
private final class ChurnFlagBox {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

@MainActor
private final class ChurnPhaseBox {
    var value: TunnelScenePhase
    init(_ value: TunnelScenePhase) { self.value = value }
}

private final class ChurnAsyncGate: @unchecked Sendable {
    private struct State {
        var entered = false
        var released = false
        var continuation: CheckedContinuation<Void, Never>?
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    var hasEntered: Bool {
        self.lock.withLock { $0.entered }
    }

    func waitOnce() async {
        let shouldWait = self.lock.withLock { state -> Bool in
            if state.entered { return false }
            state.entered = true
            return !state.released
        }
        guard shouldWait else { return }
        await withCheckedContinuation { continuation in
            let resumeNow = self.lock.withLock { state -> Bool in
                if state.released {
                    return true
                }
                state.continuation = continuation
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func release() {
        let continuation = self.lock.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            let cont = state.continuation
            state.continuation = nil
            return cont
        }
        continuation?.resume()
    }
}
