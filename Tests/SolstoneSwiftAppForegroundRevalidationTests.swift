// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SolstoneSPL
import XCTest

nonisolated final class SolstoneSwiftAppForegroundRevalidationTests: XCTestCase {
    @MainActor
    func testRevalidateThenRequestDrainWaitsForRealProbeBeforeDrainAndSkipsAfterFailure() async {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let controller = ForegroundProbeController()
        TunnelProbeURLProtocol.asyncHandler = { request in
            try await controller.handle(request)
        }
        let transport = MockCFTunnelTransport()
        let manager = self.makeManager(transport: transport, probeSession: session)
        manager.forceConnected(port: 8080, via: .lan)
        var drainCount = 0

        let task = Task { @MainActor in
            await SolstoneSwiftApp.revalidateThenRequestDrain(tunnelManager: manager) {
                drainCount += 1
            }
        }
        await controller.waitForStartedCount(1)

        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 1)
        XCTAssertEqual(drainCount, 0)
        await controller.release(.failure)
        await task.value

        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertEqual(drainCount, 0)
        manager.cancelReconnect()
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testRevalidateThenRequestDrainRequestsDrainAfterHealthyProbe() async throws {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (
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
        let manager = self.makeManager(transport: transport, probeSession: session)
        manager.forceConnected(port: 8080, via: .lan)
        var drainCount = 0

        await SolstoneSwiftApp.revalidateThenRequestDrain(tunnelManager: manager) {
            drainCount += 1
        }

        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 1)
        XCTAssertEqual(transport.disconnectCallCount, 0)
        XCTAssertEqual(drainCount, 1)
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testRevalidateThenRequestDrainDoesNothingWhenTunnelIsNotConnected() async {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            XCTFail("unexpected foreground probe: \(String(describing: request.url))")
            throw URLError(.cancelled)
        }
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let transport = MockCFTunnelTransport()
        let manager = self.makeManager(transport: transport, probeSession: session)
        var drainCount = 0

        await SolstoneSwiftApp.revalidateThenRequestDrain(tunnelManager: manager) {
            drainCount += 1
        }

        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 0)
        XCTAssertEqual(transport.disconnectCallCount, 0)
        XCTAssertEqual(drainCount, 0)
    }

    @MainActor
    func testActiveInactiveActiveWhileProbeInFlightDoesNotDrainStaleEpoch() async {
        TunnelProbeURLProtocol.reset()
        let session = Self.probeSession()
        defer {
            session.invalidateAndCancel()
            TunnelProbeURLProtocol.reset()
        }
        let controller = ForegroundProbeController()
        TunnelProbeURLProtocol.asyncHandler = { request in
            try await controller.handle(request)
        }
        let transport = MockCFTunnelTransport()
        let manager = self.makeManager(transport: transport, probeSession: session)
        manager.forceConnected(port: 8080, via: .lan)
        var drainCount = 0

        let firstActive = Task { @MainActor in
            await SolstoneSwiftApp.revalidateThenRequestDrain(tunnelManager: manager) {
                drainCount += 1
            }
        }
        await controller.waitForStartedCount(1)
        XCTAssertEqual(drainCount, 0)

        let secondActive = Task { @MainActor in
            await SolstoneSwiftApp.revalidateThenRequestDrain(tunnelManager: manager) {
                drainCount += 1
            }
        }
        await controller.waitForStartedCount(2)
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 2)
        XCTAssertEqual(drainCount, 0)

        await controller.release(.failure)
        let didDisconnect = await Self.waitUntil {
            transport.disconnectCallCount == 1
        }
        XCTAssertTrue(didDisconnect)
        await controller.release(.success(statusCode: 200))
        await firstActive.value
        await secondActive.value

        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertEqual(drainCount, 0)
        manager.cancelReconnect()
        await manager.disconnect(reason: .backgroundDrain)
    }

    /// iOS can take a suspended app's listener. Whoever holds the port then must not be sent the
    /// probe, which carries the capability, and pages must stay blocked.
    @MainActor
    func testAPortLostInTheBackgroundIsNeitherProbedNorOpenedToPages() async {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (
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
        let manager = self.makeManager(transport: transport, probeSession: session)
        var opened: [Int] = []
        manager.onPortHeld = { opened.append($0) }
        manager.receiveScenePhase(.active)
        manager.forceConnected(port: 8080, via: .lan)
        XCTAssertEqual(opened, [8080])

        manager.receiveScenePhase(.background)
        manager.receiveScenePhase(.active)
        let isStillHeld = await manager.revalidateConnectedTunnelForForeground()
        XCTAssertTrue(isStillHeld)
        XCTAssertEqual(opened, [8080, 8080])
        let probes = TunnelProbeURLProtocol.capturedRequests.count
        XCTAssertGreaterThanOrEqual(probes, 1)

        transport.servesPort = { _ in false }
        manager.receiveScenePhase(.background)
        manager.receiveScenePhase(.active)
        let isHeld = await manager.revalidateConnectedTunnelForForeground()
        XCTAssertFalse(isHeld)
        XCTAssertEqual(opened, [8080, 8080], "pages were opened onto a port that is not ours")
        XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, probes, "the capability went to a port that is not ours")
        XCTAssertGreaterThanOrEqual(transport.disconnectCallCount, 1)
        manager.cancelReconnect()
        await manager.disconnect(reason: .backgroundDrain)
    }

    /// On a busy device one look can miss a listener that is still there. That mustn't cost the
    /// connection, and with it whatever is being sent.
    @MainActor
    func testOneMissedLookAtThePortKeepsTheConnection() async {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (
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
        let manager = self.makeManager(transport: transport, probeSession: session)
        manager.receiveScenePhase(.active)
        manager.forceConnected(port: 8080, via: .lan)
        manager.receiveScenePhase(.background)
        manager.receiveScenePhase(.active)
        let looks = transport.portChecks.count
        transport.servesPort = { _ in transport.portChecks.count > looks + 1 }
        let isHeld = await manager.revalidateConnectedTunnelForForeground()
        XCTAssertTrue(isHeld)
        XCTAssertGreaterThan(transport.portChecks.count, looks, "it never looked, so this shows nothing")
        XCTAssertEqual(transport.disconnectCallCount, 0)
        manager.cancelReconnect()
        await manager.disconnect(reason: .backgroundDrain)
    }

    /// What was learned about the port holds only while nothing changed. Each case changes
    /// something while the answer is on its way, and the answer must be thrown away.
    @MainActor
    func testAnAnswerAboutThePortFromBeforeAChangeIsNotUsed() async {
        enum Change: CaseIterable { case left, cameBack, wasSuspended }
        for change in Change.allCases {
            TunnelProbeURLProtocol.reset()
            TunnelProbeURLProtocol.handler = { request in
                (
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
            let manager = self.makeManager(transport: transport, probeSession: session)
            manager.receiveScenePhase(.active)
            manager.forceConnected(port: 8080, via: .lan)
            var opened: [Int] = []
            manager.onPortHeld = { opened.append($0) }
            manager.receiveScenePhase(.background)
            if change != .cameBack { manager.receiveScenePhase(.active) }

            // Ours when first asked. By the time the answer is in, it no longer is.
            transport.servesPort = { _ in
                guard transport.portChecks.count == 1 else { return false }
                switch change {
                case .left: manager.receiveScenePhase(.background)
                case .cameBack: manager.receiveScenePhase(.active)
                case .wasSuspended: try? await Task.sleep(for: .milliseconds(1_100))
                }
                return true
            }
            let result = await manager.probeConnection()
            XCTAssertEqual(result?.alive, false, "\(change)")
            // The first answer is too old, and it takes two more to find that the port is lost.
            XCTAssertEqual(transport.portChecks.count, 3, "\(change)")
            XCTAssertEqual(TunnelProbeURLProtocol.capturedRequests.count, 0, "the capability was sent on an old answer: \(change)")
            XCTAssertEqual(opened, [], "pages were opened on an old answer: \(change)")
            manager.cancelReconnect()
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    /// In the background the app can be suspended between any two probes, so each asks anew.
    @MainActor
    func testEveryProbeInTheBackgroundLooksAtThePortAgainAndOpensNothing() async {
        TunnelProbeURLProtocol.reset()
        TunnelProbeURLProtocol.handler = { request in
            (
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
        let manager = self.makeManager(transport: transport, probeSession: session)
        manager.receiveScenePhase(.active)
        manager.forceConnected(port: 8080, via: .lan)
        var opened: [Int] = []
        manager.onPortHeld = { opened.append($0) }
        manager.receiveScenePhase(.background)
        _ = await manager.probeConnection()
        _ = await manager.probeConnection()
        XCTAssertEqual(transport.portChecks, [8080, 8080])
        XCTAssertEqual(opened, [])

        manager.receiveScenePhase(.active)
        _ = await manager.probeConnection()
        _ = await manager.probeConnection()
        XCTAssertEqual(transport.portChecks, [8080, 8080, 8080], "in front, one look lasts until the app leaves")
        XCTAssertEqual(opened, [8080])
        manager.cancelReconnect()
        await manager.disconnect(reason: .backgroundDrain)
    }

    /// A listener bound before the app was away may be gone by the time the dial finishes.
    @MainActor
    func testAPortBoundWhileTheAppWasAwayIsLookedAtBeforePagesAreOpened() async throws {
        for wasAway in [false, true] {
            let transport = MockCFTunnelTransport()
            transport.nextResult = .success(8081)
            let manager = self.makeManager(transport: transport, probeSession: .shared, pairing: Self.pairing())
            manager.receiveScenePhase(.active)
            var bound: [Int] = []
            var opened: [Int] = []
            manager.onPortBound = { bound.append($0); XCTAssertNotEqual(manager.state, .connected(localPort: $0, via: .lan)) }
            manager.onPortHeld = { opened.append($0) }
            transport.onConnectInvoked = {
                guard wasAway else { return }
                await manager.receiveScenePhase(.background)
                await manager.receiveScenePhase(.active)
            }
            await manager.connect()
            let isOpened = await Self.waitUntil { opened == [8081] }
            XCTAssertTrue(isOpened)
            XCTAssertEqual(bound, [8081])
            XCTAssertEqual(transport.portChecks.isEmpty, !wasAway)
            manager.cancelReconnect()
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    @MainActor
    private func makeManager(
        transport: MockCFTunnelTransport,
        probeSession: URLSession,
        pairing: StoredPairing? = nil
    ) -> TunnelManager {
        TunnelManager(
            transport: transport,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {},
            probeSession: probeSession,
            probeWatchdogPolicy: ProbeWatchdogPolicy(
                healthyInterval: .seconds(15),
                silentFailureLimit: 2,
                activeInboundFailureLimit: 6
            ),
            random: { _ in 1.0 }
        )
    }

    private static func pairing() -> StoredPairing {
        StoredPairing(
            instanceID: "test-journal",
            homeLabel: "sol",
            relayEndpoint: "wss://relay.example/relay",
            fingerprint: "test-fingerprint",
            clientCertPEM: "certificate",
            clientKeyPEM: "key",
            caChainPEM: "ca",
            relayEnrollment: .unavailable,
            localEndpoints: [LocalEndpoint(host: "192.0.2.10", port: 7657, scope: "lan")],
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
    }

    private static func probeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TunnelProbeURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    @MainActor
    private static func waitUntil(
        _ condition: @escaping @MainActor () -> Bool,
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
}

private actor ForegroundProbeController {
    enum Release: Sendable {
        case success(statusCode: Int)
        case failure
    }

    private struct StartedWaiter {
        let target: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private var startedCount = 0
    private var startedWaiters: [StartedWaiter] = []
    private var queuedReleases: [Release] = []
    private var releaseWaiters: [CheckedContinuation<Release, Never>] = []

    func handle(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        self.startedCount += 1
        self.resumeStartedWaiters()

        let release = await self.nextRelease()
        switch release {
        case .success(let statusCode):
            return (
                HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!,
                Data("ok".utf8)
            )
        case .failure:
            throw URLError(.timedOut)
        }
    }

    func waitForStartedCount(_ target: Int) async {
        if self.startedCount >= target {
            return
        }
        await withCheckedContinuation { continuation in
            self.startedWaiters.append(StartedWaiter(target: target, continuation: continuation))
        }
    }

    func release(_ release: Release) {
        if !self.releaseWaiters.isEmpty {
            let waiter = self.releaseWaiters.removeFirst()
            waiter.resume(returning: release)
            return
        }
        self.queuedReleases.append(release)
    }

    private func nextRelease() async -> Release {
        if !self.queuedReleases.isEmpty {
            return self.queuedReleases.removeFirst()
        }
        return await withCheckedContinuation { continuation in
            self.releaseWaiters.append(continuation)
        }
    }

    private func resumeStartedWaiters() {
        var remaining: [StartedWaiter] = []
        for waiter in self.startedWaiters {
            if self.startedCount >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        self.startedWaiters = remaining
    }
}
