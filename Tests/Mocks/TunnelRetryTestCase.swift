// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import os
import SolstoneSPL
import XCTest

/// Drives the tunnel's retry timer on a clock the test controls.
@MainActor
class TunnelRetryTestCase: XCTestCase {
    /// When each dial started, in milliseconds of the fake clock.
    final class DialLog {
        var times: [Int] = []
        /// The test is keeping a dial open, so nothing should wait for it to end.
        var isHeld = false
    }

    /// Holds a dial open whatever the manager does to it.
    @MainActor final class Gate {
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            await withCheckedContinuation { self.waiter = $0 }
        }

        func open() {
            self.waiter?.resume()
            self.waiter = nil
        }
    }

    final class PathFeed: PathMonitoringSource, @unchecked Sendable {
        private var handler: (@Sendable (NetworkPathStatus) -> Void)?

        func start(onPathChange: @Sendable @escaping (NetworkPathStatus) -> Void) { self.handler = onPathChange }
        func stop() { self.handler = nil }

        func send(isSatisfied: Bool) {
            self.handler?(NetworkPathStatus(
                isSatisfied: isSatisfied, isWiFi: true, isCellular: false, isExpensive: false, isConstrained: false
            ))
        }
    }

    struct Rig {
        let manager: TunnelManager
        let transport: MockCFTunnelTransport
        let clock: FakeTunnelClock
        let start: ContinuousClock.Instant
        let dials: DialLog
        let path: PathFeed

        @MainActor var now: Int { Int(self.start.duration(to: self.clock.monotonicNow()) / .milliseconds(1)) }
    }

    static let pairing = StoredPairing(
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

    /// Every dial fails unless the test says otherwise. No jitter, so the passive dials of a journal
    /// that never answers start at 0, 1, 6, 16, 46 and 76 seconds.
    func makeRig(
        connectDeadline: Duration = .seconds(600),
        ageGate: AgeSignalGate = AgeSignalGate(isEnabled: false, store: .appGroup),
        store: PairingCredentialStore? = nil
    ) -> Rig {
        let clock = FakeTunnelClock()
        let transport = MockCFTunnelTransport()
        transport.nextResult = .failure(.unreachable)
        let saved = OSAllocatedUnfairLock<StoredPairing?>(initialState: Self.pairing)
        let path = PathFeed()
        let manager = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent("endpoints.json")),
            pathMonitor: PathMonitor(source: path),
            loadPairing: { saved.withLock { $0 } },
            savePairing: { _ in },
            deletePairing: { saved.withLock { $0 = nil } },
            store: store,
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
    func settle(_ rig: Rig) async {
        for _ in 0..<5 { await Task.yield() }
        for attempt in 0..<500 {
            try? await Task.sleep(for: .milliseconds(1))
            let isDialing = rig.manager.state == .connecting
            let isTimerBetweenSleeps = rig.manager.reconnectCountdown != nil && rig.clock.pendingSleeperCount == 0
            if rig.dials.isHeld || rig.transport.suspendConnectUntilDisconnect {
                // A timer that is waiting for the held dial doesn't sleep again, so it gets a moment.
                if !isTimerBetweenSleeps || attempt == 20 { return }
            } else if !isDialing, !isTimerBetweenSleeps {
                return
            }
        }
    }

    /// The path monitor waits a moment of real time before it passes a change on.
    func setNetwork(_ rig: Rig, isUp: Bool) async {
        rig.path.send(isSatisfied: isUp)
        for _ in 0..<200 where rig.manager.isNetworkSatisfied != isUp {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rig.manager.isNetworkSatisfied, isUp)
        await self.settle(rig)
    }

    /// Steps of 250 ms, because the retry timer sleeps a second at a time.
    func run(_ rig: Rig, until milliseconds: Int) async {
        while rig.now < milliseconds {
            await rig.clock.advance(by: .milliseconds(min(250, milliseconds - rig.now)))
            await self.settle(rig)
        }
    }

    /// The watchdog runs on the real clock, so the fake one stands still while it fires.
    func waitForWatchdog(_ rig: Rig, dials: Int) async {
        for _ in 0..<200 where rig.manager.state != .error(.unreachable) || rig.dials.times.count < dials {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rig.manager.state, .error(.unreachable))
        XCTAssertEqual(rig.dials.times.count, dials)
    }
}
