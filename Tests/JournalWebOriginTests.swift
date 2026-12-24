// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import os
@testable import SolstoneSPL
import XCTest

/// The in-app journal's origin is `http://127.0.0.1:<proxy port>`; these pin
/// that a pairing keeps its port across reconnects and relaunches, and that a
/// different journal or an unpair starts fresh.
nonisolated final class JournalWebOriginTests: XCTestCase {
    private static func isolatedOrigins() -> JournalWebOriginStore {
        let suite = "journal-web-origin-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return JournalWebOriginStore(defaults: defaults)
    }

    @MainActor
    private static func makeTransport(
        origins: JournalWebOriginStore,
        pairing: StoredPairing = fixturePairing(),
        diagnosticLog: DiagnosticLog? = nil
    ) -> CFTunnelTransport {
        CFTunnelTransport(
            diagnosticLog: diagnosticLog,
            loadPairing: { pairing },
            makeSession: { _ in FakeTunnelSession() },
            origins: origins
        )
    }

    @MainActor
    private static func connect(_ transport: CFTunnelTransport) async throws -> Int {
        try await transport.connect(
            candidates: [.lan(host: "127.0.0.1", port: 8676, scope: "")],
            onDisconnect: { _ in },
            onStageChange: { _ in }
        )
    }

    @MainActor
    func testEveryReconnectComesBackOnTheSamePort() async throws {
        // Every reconnect trigger in TunnelManager runs the transport's
        // disconnect() and then connect(), which builds a new proxy.
        let origins = Self.isolatedOrigins()
        let transport = Self.makeTransport(origins: origins)
        let first = try await Self.connect(transport)
        for _ in 0..<5 {
            await transport.disconnect()
            let again = try await Self.connect(transport)
            XCTAssertEqual(again, first)
        }
        XCTAssertEqual(origins.preferredPort(for: "instance-123"), UInt16(first))
        await transport.disconnect()
    }

    @MainActor
    func testARelaunchComesBackOnTheRememberedPort() async throws {
        let origins = Self.isolatedOrigins()
        let before = Self.makeTransport(origins: origins)
        let port = try await Self.connect(before)
        await before.disconnect()

        let afterRelaunch = Self.makeTransport(origins: origins)
        let relaunched = try await Self.connect(afterRelaunch)
        XCTAssertEqual(relaunched, port)
        await afterRelaunch.disconnect()
    }

    @MainActor
    func testAPortTakenMeanwhileFallsBackAndIsNoted() async throws {
        let origins = Self.isolatedOrigins()
        let diagnostics = DiagnosticLog()
        let transport = Self.makeTransport(origins: origins, diagnosticLog: diagnostics)
        let port = try await Self.connect(transport)
        await transport.disconnect()

        // Something else binds the port while the app is away from it.
        let holder = FakeTunnelSession()
        let held = try await holder.startLoopbackBridge(
            preferredPort: UInt16(port),
            capability: .process,
            onPeerStreamReset: nil
        )
        XCTAssertEqual(held.port, UInt16(port))

        let moved = try await Self.connect(transport)
        XCTAssertNotEqual(moved, port)
        XCTAssertEqual(origins.preferredPort(for: "instance-123"), UInt16(moved))
        XCTAssertTrue(diagnostics.events.contains { $0.message == "journal page started fresh" && $0.detail == "reason=port-in-use" })
        await transport.disconnect()
        await holder.stopLoopbackBridge()
    }

    /// The port is often the same one again. The key never is.
    @MainActor
    func testEachConnectionHasAKeyOfItsOwn() async throws {
        let sessions = OSAllocatedUnfairLock(uncheckedState: [FakeTunnelSession]())
        var bound: [JournalBoundPort] = []
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in
                let session = FakeTunnelSession()
                sessions.withLockUnchecked { $0.append(session) }
                return session
            },
            origins: Self.isolatedOrigins(),
            giveUpPort: { _ in true },
            portBound: { bound.append($0) }
        )
        for _ in 1...3 {
            _ = try await Self.connect(transport)
            await transport.disconnect()
        }
        XCTAssertEqual(Set(bound.map(\.port)).count, 1, "this has to be about one port")
        var keys: [String] = []
        for session in sessions.withLockUnchecked({ $0 }) {
            let key = await session.capability
            keys.append(try XCTUnwrap(key).cookieHeaderValue)
        }
        XCTAssertEqual(Set(keys).count, 3)
        XCTAssertFalse("\(bound) \(sessions)".contains("spl_loopback="))
    }

    /// Its bridge holds the port until nothing is waiting for it, and only its own link is ended.
    @MainActor
    func testTheBridgeStopsOnlyOnceThePortIsGivenUp() async throws {
        var links: [Int: @Sendable () -> Bool] = [:]
        var events: [String] = []
        let sessions = OSAllocatedUnfairLock(uncheckedState: [FakeTunnelSession]())
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in
                let session = FakeTunnelSession()
                sessions.withLockUnchecked { $0.append(session) }
                return session
            },
            origins: Self.isolatedOrigins(),
            giveUpPort: { bridge in
                let port = bridge.port
                let closing = sessions.withLockUnchecked { $0.last }
                let before = await closing?.disconnectCallCount
                let hasEnded = links[port]?()
                XCTAssertEqual(hasEnded, true)
                try? await Task.sleep(for: .milliseconds(100))
                events.append("\(port) \(before ?? -1) \(await closing?.disconnectCallCount ?? -1)")
                return true
            },
            portBound: { links[$0.port] = $0.endLink }
        )
        var ports: [Int] = []
        for turn in 1...2 {
            ports.append(try await Self.connect(transport))
            await transport.disconnect()
            let made = sessions.withLockUnchecked { $0 }
            XCTAssertEqual(made.count, turn)
            for session in made {
                let (ends, closes) = (session.endLinkCallCount, await session.disconnectCallCount)
                XCTAssertEqual(ends, 1)
                XCTAssertEqual(closes, 1)
            }
        }
        XCTAssertEqual(events, ports.map { "\($0) 0 0" })
    }

    /// Something may still be sent to the old port, so it isn't let go, and nobody waits for it.
    @MainActor
    func testAPortThatIsStillWaitedForIsKeptUntilItIsNot() async throws {
        var isFree = false
        var asked: [Int] = []
        var links: [Int: @Sendable () -> Bool] = [:]
        let sessions = OSAllocatedUnfairLock(uncheckedState: [FakeTunnelSession]())
        let transport = CFTunnelTransport(
            loadPairing: { Self.fixturePairing() },
            makeSession: { _ in
                let session = FakeTunnelSession()
                sessions.withLockUnchecked { $0.append(session) }
                return session
            },
            origins: Self.isolatedOrigins(),
            giveUpPort: { bridge in
                let port = bridge.port
                asked.append(port)
                return isFree || port != asked[0]
            },
            portBound: { links[$0.port] = $0.endLink }
        )
        let port = try await Self.connect(transport)
        let began = ContinuousClock.now
        await transport.disconnect()
        XCTAssertLessThan(began.duration(to: .now), .seconds(1), "the owner had to wait for it")
        let closing = try XCTUnwrap(sessions.withLockUnchecked { $0.first })
        var calls = await closing.disconnectCallCount
        XCTAssertEqual(calls, 0)

        let next = try await Self.connect(transport)
        XCTAssertNotEqual(next, port, "the port was let go")
        // Each port ends its own link and no other.
        let hasEnded = links[port]?()
        XCTAssertEqual(hasEnded, true)
        let newer = try XCTUnwrap(sessions.withLockUnchecked { $0.last })
        let ends = [closing.endLinkCallCount, newer.endLinkCallCount]
        XCTAssertEqual(ends, [1, 0])
        try await Task.sleep(for: .milliseconds(1_300))
        XCTAssertGreaterThan(asked.filter { $0 == port }.count, 1, "it was never asked about again")
        calls = await closing.disconnectCallCount
        XCTAssertEqual(calls, 0)

        isFree = true
        let deadline = ContinuousClock.now + .seconds(5)
        while calls == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            calls = await closing.disconnectCallCount
        }
        XCTAssertEqual(calls, 1)
        await transport.disconnect()
    }

    func testADifferentJournalStartsAFreshOriginAndQueuesTheOldStore() {
        let origins = Self.isolatedOrigins()
        let first = origins.dataStoreID(for: "journal-a")
        XCTAssertNil(first.replaced)
        origins.recordPort(40_123, for: "journal-a")
        XCTAssertEqual(origins.dataStoreID(for: "journal-a").id, first.id)

        XCTAssertNil(origins.preferredPort(for: "journal-b"))
        let second = origins.dataStoreID(for: "journal-b")
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertEqual(second.replaced, first.id)
        XCTAssertEqual(origins.pendingRemovals(), [first.id])
        XCTAssertNil(origins.preferredPort(for: "journal-a"))
    }

    func testForgettingThePairingClearsThePortAndQueuesTheStore() {
        let origins = Self.isolatedOrigins()
        let id = origins.dataStoreID(for: "journal-a").id
        origins.recordPort(40_123, for: "journal-a")

        origins.forget()

        XCTAssertNil(origins.preferredPort(for: "journal-a"))
        XCTAssertEqual(origins.pendingRemovals(), [id])
        XCTAssertNotEqual(origins.dataStoreID(for: "journal-a").id, id)
        origins.markRemoved(id)
        XCTAssertEqual(origins.pendingRemovals(), [])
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
}
