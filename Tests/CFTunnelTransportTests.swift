// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
// Reaches SolstoneSPL package internals; relies on Xcode compiling SPM products with testability in Debug.
@testable import SolstoneSPL
import XCTest
import os

extension FakeTunnelSession: UnknownJournalObserving {}
extension FakeTunnelSession: KeepaliveCadenceAdjusting {}

nonisolated final class CFTunnelTransportTests: XCTestCase {
    @MainActor
    func testMissingPairingSurfacesCleanErrorAndStage() async {
        let transport = CFTunnelTransport(loadPairing: { nil })
        let stages = OSAllocatedUnfairLock(initialState: [TransportStage]())

        do {
            _ = try await transport.connect(
                candidates: [],
                onDisconnect: { _ in },
                onStageChange: { stage in stages.withLock { $0.append(stage) } }
            )
            XCTFail("expected missing pairing")
        } catch {
            XCTAssertEqual(error as? CFTunnelTransportError, .missingPairing)
        }

        XCTAssertEqual(stages.withLock { $0 }, [.preparingCandidates, .failed("missing pairing")])
    }

    @MainActor
    func testDisconnectClearsConnectionMode() async {
        let transport = CFTunnelTransport(loadPairing: { nil })

        await transport.disconnect()

        XCTAssertNil(transport.connectionMode)
    }

    @MainActor
    func testConnectionModeUpdatesFollowSessionStream() async {
        let transport = CFTunnelTransport(loadPairing: { nil })
        let stream = AsyncStream<ConnectionMode?>.makeStream()

        transport.observeConnectionModeUpdates(stream.stream)
        stream.continuation.yield(.plDirect)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(transport.connectionMode, .plDirect)

        stream.continuation.yield(.plViaSpl)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.connectionMode, .plViaSpl)

        stream.continuation.finish()
        await transport.disconnect()
    }

    // Falsified by holding a sighting to the session epoch or cancelling its reader at disconnect:
    // a race that fails on an unknown journal disconnects at once, and the sighting explains why.
    @MainActor
    func testASightingFromAFailedRaceStillArrivesAfterTheDisconnect() async throws {
        let sighting = UnknownJournalSighting(dialled: .lanDirect(host: "127.0.0.1", port: 8676), claimedJournalID: nil)
        let fakeSession = FakeTunnelSession(
            thrownDuringConnect: SessionError.unknownJournal,
            sightingsDuringConnect: [sighting]
        )
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in fakeSession }
        )
        let stages = OSAllocatedUnfairLock(initialState: [TransportStage]())

        do {
            _ = try await transport.connect(
                candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
                onDisconnect: { _ in },
                onStageChange: { stage in stages.withLock { $0.append(stage) } }
            )
            XCTFail("expected the connect to fail")
        } catch {}
        await transport.disconnect()
        for _ in 0..<50 where !stages.withLock({ $0 }).contains(.unknownJournal(sighting)) {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(stages.withLock { $0 }.contains(.unknownJournal(sighting)))
    }

    @MainActor
    func testTerminalDuringConnectThrowsBeforeLoopbackReady() async throws {
        let fakeSession = FakeTunnelSession(failureDuringConnect: .transportFailed("pump ended during connect"))
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in fakeSession }
        )
        let stages = OSAllocatedUnfairLock(initialState: [TransportStage]())

        do {
            _ = try await transport.connect(
                candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
                onDisconnect: { _ in },
                onStageChange: { stage in stages.withLock { $0.append(stage) } }
            )
            XCTFail("expected connect-window terminal failure")
        } catch let error as SessionError {
            XCTAssertEqual(error, .transportFailed("pump ended during connect"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertFalse(stages.withLock { events in
            events.contains { event in
                if case .loopbackReady = event {
                    return true
                }
                return false
            }
        })
        await transport.disconnect()
    }

    @MainActor
    func testAuthRefreshAggregateFailureThrownDuringConnectRethrowsSessionError() async throws {
        let fakeSession = FakeTunnelSession(thrownDuringConnect: SessionError.authRefreshRequired)
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in fakeSession }
        )

        do {
            _ = try await transport.connect(
                candidates: [.relay(endpoint: URL(string: "wss://relay.example.com")!, instanceID: "instance-123", deviceToken: "device-token")],
                onDisconnect: { _ in },
                onStageChange: { _ in }
            )
            XCTFail("expected auth-refresh aggregate failure")
        } catch let error as SessionError {
            XCTAssertEqual(error, .authRefreshRequired)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        await transport.disconnect()
    }

    @MainActor
    func testAwaitingBrokerDuringConnectIsForwardedAndNonTerminal() async throws {
        let fakeSession = FakeTunnelSession(
            connectedVia: .relay(endpoint: URL(string: "wss://relay.example.com")!),
            connectedMode: .plViaSpl,
            yieldAwaitingBrokerDuringConnect: true
        )
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in fakeSession }
        )
        let stages = OSAllocatedUnfairLock(initialState: [TransportStage]())
        let disconnects = OSAllocatedUnfairLock(initialState: [DisconnectEvent]())

        _ = try await transport.connect(
            candidates: [.relay(endpoint: URL(string: "wss://relay.example.com")!, instanceID: "instance-123", deviceToken: "device-token")],
            onDisconnect: { error in
                disconnects.withLock { $0.append(DisconnectEvent(error)) }
            },
            onStageChange: { stage in stages.withLock { $0.append(stage) } }
        )

        XCTAssertTrue(stages.withLock { $0.contains(.awaitingBroker) })
        XCTAssertTrue(disconnects.withLock { $0.isEmpty })
        await transport.disconnect()
    }

    @MainActor
    func testAttemptUpdatesFlowThroughTransportIntoManager() async throws {
        let fakeSession = FakeTunnelSession(finishAttemptUpdatesAfterConnect: false)
        await fakeSession.pushAttempt(TunnelAttemptEvent(route: .directPinned, ordinal: 0, phase: .started))
        await fakeSession.pushAttempt(TunnelAttemptEvent(route: .directPinned, ordinal: 0, phase: .waitingForBroker(elapsedMilliseconds: 4)))
        await fakeSession.pushAttempt(TunnelAttemptEvent(route: .relay, ordinal: 1, phase: .started))
        await fakeSession.pushAttempt(TunnelAttemptEvent(route: .relay, ordinal: 1, phase: .failed(.transport, elapsedMilliseconds: 7)))
        await fakeSession.pushAttempt(TunnelAttemptEvent(route: .directUnpinned, ordinal: 2, phase: .started))
        await fakeSession.pushAttempt(TunnelAttemptEvent(route: .directUnpinned, ordinal: 2, phase: .transportReady(elapsedMilliseconds: 9)))
        await fakeSession.pushAttempt(TunnelAttemptEvent(route: .directUnpinned, ordinal: 2, phase: .selected(elapsedMilliseconds: 11)))
        await fakeSession.pushAttempt(TunnelAttemptEvent(route: .relay, ordinal: 3, phase: .started))
        await fakeSession.pushAttempt(TunnelAttemptEvent(route: .relay, ordinal: 3, phase: .cancelled(elapsedMilliseconds: 13)))
        await fakeSession.finishAttemptUpdates()

        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in fakeSession }
        )
        let diagnostics = DiagnosticLog()
        let manager = Self.makeManager(transport: transport, diagnostics: diagnostics)

        await manager.connect()

        let didDrainTelemetry = await Self.waitUntil {
            diagnostics.snapshot(tunnel: manager).contains("candidate telemetry: unavailable")
        }
        XCTAssertTrue(didDrainTelemetry)
        let snapshot = diagnostics.snapshot(tunnel: manager)
        XCTAssertTrue(snapshot.contains("candidate 0: direct pinned unfinished (ended) 4ms → 127.0.0.1:8676"))
        XCTAssertTrue(snapshot.contains("candidate 1: relay failed transport 7ms → relay.example.com"))
        XCTAssertTrue(snapshot.contains("candidate 2: direct unpinned selected 11ms"))
        XCTAssertTrue(snapshot.contains("candidate 3: relay cancelled 13ms"))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testRetiredAttemptUpdatesFromTransportDoNotAffectCurrentManagerEpoch() async throws {
        let retiredSession = FakeTunnelSession(
            finishAttemptUpdatesAfterConnect: false,
            suspendConnect: true
        )
        await retiredSession.pushAttemptOnDisconnect(
            TunnelAttemptEvent(route: .relay, ordinal: 77, phase: .started)
        )
        let freshSession = FakeTunnelSession()
        let sessionIndex = OSAllocatedUnfairLock(initialState: 0)
        let sessions = [retiredSession, freshSession]
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in
                sessionIndex.withLock { index in
                    defer { index += 1 }
                    return sessions[index]
                }
            }
        )
        let diagnostics = DiagnosticLog()
        let manager = Self.makeManager(transport: transport, diagnostics: diagnostics)
        manager.receiveScenePhase(.active)
        let firstConnect = Task { @MainActor in
            await manager.connect()
        }

        for _ in 0..<500 {
            if await retiredSession.connectCallCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await retiredSession.connectCallCount
        XCTAssertEqual(started, 1)
        await manager.disconnect(reason: .backgroundDrain)
        await manager.retryNow()
        await retiredSession.releaseConnect()
        await firstConnect.value

        let didConnectFreshEpoch = await Self.waitUntil { manager.state.isConnected }
        XCTAssertTrue(didConnectFreshEpoch)
        await Self.waitUntil {
            diagnostics.snapshot(tunnel: manager).contains("candidate telemetry: complete")
        }
        XCTAssertFalse(diagnostics.snapshot(tunnel: manager).contains("candidate 77:"))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testAttemptDrainTimeoutReportsUnavailableWithoutBlockingConnect() async throws {
        let fakeSession = FakeTunnelSession(finishAttemptUpdatesAfterConnect: false)
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in fakeSession },
            attemptUpdatesDrainDeadline: .milliseconds(20)
        )
        let diagnostics = DiagnosticLog()
        let manager = Self.makeManager(transport: transport, diagnostics: diagnostics)

        await manager.connect()

        XCTAssertTrue(manager.state.isConnected)
        XCTAssertTrue(diagnostics.snapshot(tunnel: manager).contains("candidate telemetry: unavailable"))
        await manager.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testFailedSessionStateRoutesToOnDisconnectError() async throws {
        let fakeSession = FakeTunnelSession()
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in fakeSession }
        )
        let events = OSAllocatedUnfairLock(initialState: [DisconnectEvent]())

        _ = try await transport.connect(
            candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
            onDisconnect: { error in
                events.withLock { $0.append(DisconnectEvent(error)) }
            },
            onStageChange: { _ in }
        )

        await fakeSession.pushFailed(.transportFailed("pump ended"))

        let didReceiveFailure = await Self.waitUntil {
            events.withLock { $0.contains(.failure(.transportFailed("pump ended"))) }
        }
        XCTAssertTrue(didReceiveFailure)
        await transport.disconnect()
    }

    /// The LAN keepalive pings every 18 s in the background and twice a second in the
    /// foreground, on the live connection and on one made while the app is already in the background.
    @MainActor
    func testKeepalivePingsLessOftenInTheBackgroundAndAtTheUsualCadenceInTheForeground() async throws {
        let fakeSession = FakeTunnelSession()
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in fakeSession }
        )

        await transport.setInBackground(true)
        _ = try await transport.connect(
            candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
            onDisconnect: { _ in },
            onStageChange: { _ in }
        )
        let connectedInBackground = await fakeSession.keepaliveIntervals
        XCTAssertEqual(connectedInBackground, [.seconds(18)])

        await transport.setInBackground(false)
        await transport.setInBackground(true)
        let afterRoundTrip = await fakeSession.keepaliveIntervals
        XCTAssertEqual(afterRoundTrip, [.seconds(18), .milliseconds(500), .seconds(18)])

        await transport.disconnect()
    }

    @MainActor
    func testDisconnectedSessionStateRoutesToCleanOnDisconnect() async throws {
        let fakeSession = FakeTunnelSession()
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in fakeSession }
        )
        let events = OSAllocatedUnfairLock(initialState: [DisconnectEvent]())

        _ = try await transport.connect(
            candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
            onDisconnect: { error in
                events.withLock { $0.append(DisconnectEvent(error)) }
            },
            onStageChange: { _ in }
        )

        await fakeSession.pushDisconnected()

        let didReceiveCleanDisconnect = await Self.waitUntil {
            events.withLock { $0.contains(.clean) }
        }
        XCTAssertTrue(didReceiveCleanDisconnect)
        await transport.disconnect()
    }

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

    private static func fixturePairing() -> StoredPairing {
        StoredPairing(
            instanceID: "instance-123",
            homeLabel: "sol",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "a", count: 64))",
            clientCertPEM: "cert",
            clientKeyPEM: "key",
            caChainPEM: "ca",
            relayEnrollment: .enrolled(deviceToken: "device-token", expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8676, scope: "")],
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
    }

    @MainActor
    private static func makeManager(transport: any Transporting, diagnostics: DiagnosticLog) -> TunnelManager {
        TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                    .appendingPathComponent("endpoints.json")
            ),
            loadPairing: { Self.fixturePairing() },
            diagnosticLog: diagnostics
        )
    }
    @MainActor
    func testLateOldStartupCannotReplaceNewSessionOrProxy() async throws {
        let oldSession = FakeTunnelSession(suspendConnect: true)
        let newSession = FakeTunnelSession()
        let sessions = OSAllocatedUnfairLock(initialState: [oldSession, newSession])
        let transport = CFTunnelTransport(loadPairing: { Self.fixturePairing() },
            makeSession: { _ in sessions.withLock { $0.removeFirst() } })
        let old = Task {
            try await transport.connect(candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
                onDisconnect: { _ in }, onStageChange: { _ in })
        }
        for _ in 0..<100 {
            if await oldSession.connectCallCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await oldSession.connectCallCount
        XCTAssertEqual(started, 1)
        await transport.disconnect()
        let newPort = try await transport.connect(candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
            onDisconnect: { _ in }, onStageChange: { _ in })
        let accepted = transport.generationSnapshot
        await oldSession.releaseConnect()
        do {
            _ = try await old.value
            XCTFail("old startup must be retired")
        } catch {}
        XCTAssertGreaterThan(newPort, 0)
        XCTAssertEqual(transport.generationSnapshot, accepted)
        XCTAssertEqual(transport.connectionMode, .plDirect)
        let newDisconnects = await newSession.disconnectCallCount
        XCTAssertEqual(newDisconnects, 0)
        await transport.disconnect()
    }

    @MainActor
    func testSlowOldTeardownKeepsNewSessionOwnedAndActive() async throws {
        let oldSession = FakeTunnelSession(suspendDisconnect: true)
        let newSession = FakeTunnelSession()
        let sessions = OSAllocatedUnfairLock(initialState: [oldSession, newSession])
        let transport = CFTunnelTransport(loadPairing: { Self.fixturePairing() },
            makeSession: { _ in sessions.withLock { $0.removeFirst() } })
        _ = try await transport.connect(candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
            onDisconnect: { _ in }, onStageChange: { _ in })
        let teardown = Task { await transport.disconnect() }
        for _ in 0..<100 {
            if await oldSession.disconnectCallCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await oldSession.disconnectCallCount
        XCTAssertEqual(started, 1)
        _ = try await transport.connect(candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
            onDisconnect: { _ in }, onStageChange: { _ in })
        let accepted = transport.generationSnapshot
        await oldSession.releaseDisconnect()
        await teardown.value
        XCTAssertEqual(transport.generationSnapshot, accepted)
        XCTAssertEqual(transport.connectionMode, .plDirect)
        let newDisconnects = await newSession.disconnectCallCount
        XCTAssertEqual(newDisconnects, 0)
        await transport.disconnect()
    }

    // MARK: - Phase 1 Startup & Foreground Unblock Tests

    @MainActor
    func testInnerTLSOrphanPurgeBarrierIdempotencyGatingCancellationAndDisconnectSafety() async throws {
        // (a) Once-only idempotent start()
        let barrier = InnerTLSOrphanPurgeBarrier()
        let purgeCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let purgeEntered = DispatchSemaphore(value: 0)
        let purgeRelease = DispatchSemaphore(value: 0)
        barrier.start {
            purgeCalls.withLock { $0 += 1 }
            purgeEntered.signal()
            purgeRelease.wait()
        }
        barrier.start {
            purgeCalls.withLock { $0 += 1 }
        }
        let entered = await TestSemaphore.wait(purgeEntered, timeout: .now() + 5)
        XCTAssertEqual(entered, .success)

        // (b) Holding purge open delays CFTunnelTransport.connect() before makeSession.
        let makeSessionCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let session = FakeTunnelSession()
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in
                makeSessionCount.withLock { $0 += 1 }
                return session
            },
            orphanPurgeBarrier: barrier
        )

        // (c) Cancelling connect() while waiting throws CancellationError IMMEDIATELY before purge finishes,
        //     without calling makeSession.
        let cancelledConnect = Task {
            try await transport.connect(
                candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
                onDisconnect: { _ in },
                onStageChange: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(makeSessionCount.withLock { $0 }, 0)
        cancelledConnect.cancel()
        do {
            _ = try await cancelledConnect.value
            XCTFail("cancelled connect waiting on orphan purge barrier must throw")
        } catch is CancellationError {
            // Expected immediately while purgeRelease is still held!
        }
        XCTAssertEqual(makeSessionCount.withLock { $0 }, 0)

        // (d1) disconnect() while waiting skips makeSession without clobbering session.
        let disconnectedConnect = Task {
            try await transport.connect(
                candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
                onDisconnect: { _ in },
                onStageChange: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        await transport.disconnect()

        // (d2) Superseding connect() while waiting skips stale connect's makeSession and lets newer connect win.
        let supersededConnect = Task {
            try await transport.connect(
                candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
                onDisconnect: { _ in },
                onStageChange: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(20))
        let winningConnect = Task {
            try await transport.connect(
                candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
                onDisconnect: { _ in },
                onStageChange: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(makeSessionCount.withLock { $0 }, 0)

        // Release purge: disconnected & superseded connects throw CancellationError; winning connect calls makeSession once!
        purgeRelease.signal()
        do {
            _ = try await disconnectedConnect.value
            XCTFail("disconnected connect must not succeed")
        } catch is CancellationError {}
        do {
            _ = try await supersededConnect.value
            XCTFail("superseded connect must not succeed")
        } catch is CancellationError {}
        let port = try await winningConnect.value
        XCTAssertGreaterThan(port, 0)
        XCTAssertEqual(makeSessionCount.withLock { $0 }, 1)
        XCTAssertEqual(purgeCalls.withLock { $0 }, 1)
        await transport.disconnect()
    }
}

private enum DisconnectEvent: Equatable, Sendable {
    case clean
    case failure(SessionError)
    case other(String)

    init(_ error: Error?) {
        if let sessionError = error as? SessionError {
            self = .failure(sessionError)
        } else if let error {
            self = .other(String(describing: error))
        } else {
            self = .clean
        }
    }

}
