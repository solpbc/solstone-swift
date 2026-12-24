// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import os
import SolstoneSPL

/// Minimal test-only IPv4 loopback TCP binder used by `FakeTunnelSession` so
/// unit tests exercise real `127.0.0.1` preferred-port reuse and `EADDRINUSE`
/// fallback without shipping any Swift loopback proxy in production.
private struct TestLoopbackSocket {
    let fd: Int32
    let port: UInt16

    static func bind(port: UInt16) throws -> TestLoopbackSocket {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LoopbackProxyError.listenerFailed("socket errno=\(errno)")
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        guard Darwin.listen(fd, 8) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(fd)
            throw LoopbackProxyError.listenerMissingPort
        }
        return TestLoopbackSocket(fd: fd, port: UInt16(bigEndian: boundAddr.sin_port))
    }

    func close() {
        Darwin.close(fd)
    }
}

actor FakeTunnelSession: TunnelSessioning, LoopbackBridging, TunnelAttemptObserving {
    nonisolated let stateUpdates: AsyncStream<TunnelState>
    nonisolated let connectionModeUpdates: AsyncStream<ConnectionMode?>
    nonisolated let attemptUpdates: AsyncStream<TunnelAttemptEvent>
    nonisolated let unknownJournalSightings: AsyncStream<UnknownJournalSighting>

    private let stateContinuation: AsyncStream<TunnelState>.Continuation
    private let connectionModeContinuation: AsyncStream<ConnectionMode?>.Continuation
    private let attemptUpdatesContinuation: AsyncStream<TunnelAttemptEvent>.Continuation
    private let sightingsContinuation: AsyncStream<UnknownJournalSighting>.Continuation
    private let sightingsDuringConnect: [UnknownJournalSighting]
    private let connectedVia: ConnectedVia
    private let connectedMode: ConnectionMode
    private let yieldAwaitingBrokerDuringConnect: Bool
    private let finishAttemptUpdatesAfterConnect: Bool
    private var failureDuringConnect: SessionError?
    private var thrownDuringConnect: (any Error & Sendable)?
    private var attemptsOnDisconnect: [TunnelAttemptEvent] = []
    private var inboundActivitySnapshotValue: UInt64 = 0
    private(set) var connectionMode: ConnectionMode?
    private let suspendConnect: Bool
    private let suspendDisconnect: Bool
    private var connectContinuation: CheckedContinuation<Void, Never>?
    private var disconnectContinuation: CheckedContinuation<Void, Never>?
    private(set) var connectCallCount = 0
    private(set) var disconnectCallCount = 0
    private let linkEnds = OSAllocatedUnfairLock(initialState: 0)
    nonisolated var endLinkCallCount: Int { linkEnds.withLock { $0 } }
    /// Every keepalive interval the transport set, in order.
    private(set) var keepaliveIntervals: [Duration] = []
    private var loopbackSocket: TestLoopbackSocket?
    /// The key its bridge was given.
    private(set) var capability: LoopbackCapability?
    private let ownBridge: (@Sendable (LoopbackCapability) async throws -> UInt16)?

    init(
        connectedVia: ConnectedVia = .lanDirect(host: "127.0.0.1", port: 8676),
        connectedMode: ConnectionMode = .plDirect,
        failureDuringConnect: SessionError? = nil,
        thrownDuringConnect: (any Error & Sendable)? = nil,
        yieldAwaitingBrokerDuringConnect: Bool = false,
        finishAttemptUpdatesAfterConnect: Bool = true,
        suspendConnect: Bool = false,
        suspendDisconnect: Bool = false,
        sightingsDuringConnect: [UnknownJournalSighting] = [],
        ownBridge: (@Sendable (LoopbackCapability) async throws -> UInt16)? = nil
    ) {
        self.ownBridge = ownBridge
        let sightings = AsyncStream<UnknownJournalSighting>.makeStream()
        self.unknownJournalSightings = sightings.stream
        self.sightingsContinuation = sightings.continuation
        self.sightingsDuringConnect = sightingsDuringConnect
        let state = AsyncStream<TunnelState>.makeStream()
        self.stateUpdates = state.stream
        self.stateContinuation = state.continuation
        let mode = AsyncStream<ConnectionMode?>.makeStream()
        self.connectionModeUpdates = mode.stream
        self.connectionModeContinuation = mode.continuation
        let attempts = AsyncStream<TunnelAttemptEvent>.makeStream()
        self.attemptUpdates = attempts.stream
        self.attemptUpdatesContinuation = attempts.continuation
        self.suspendConnect = suspendConnect
        self.suspendDisconnect = suspendDisconnect
        self.connectedVia = connectedVia
        self.connectedMode = connectedMode
        self.yieldAwaitingBrokerDuringConnect = yieldAwaitingBrokerDuringConnect
        self.finishAttemptUpdatesAfterConnect = finishAttemptUpdatesAfterConnect
        self.failureDuringConnect = failureDuringConnect
        self.thrownDuringConnect = thrownDuringConnect
    }

    @discardableResult
    func connect(endpoints: [TransportEndpoint]) async throws -> ConnectedVia {
        connectCallCount += 1
        if suspendConnect { await withCheckedContinuation { connectContinuation = $0 } }
        stateContinuation.yield(.connecting(candidates: endpoints.map(\.connectedVia)))
        for sighting in sightingsDuringConnect {
            sightingsContinuation.yield(sighting)
        }
        if let failureDuringConnect {
            stateContinuation.yield(.failed(failureDuringConnect))
            try await Task.sleep(for: .milliseconds(200))
        }
        if let thrownDuringConnect {
            throw thrownDuringConnect
        }
        if yieldAwaitingBrokerDuringConnect {
            stateContinuation.yield(.awaitingBroker(via: connectedVia))
        }
        connectionMode = connectedMode
        connectionModeContinuation.yield(connectedMode)
        stateContinuation.yield(.connected(via: connectedVia))
        if finishAttemptUpdatesAfterConnect {
            attemptUpdatesContinuation.finish()
        }
        return connectedVia
    }

    func startLoopbackBridge(
        preferredPort: UInt16?,
        capability: LoopbackCapability,
        onPeerStreamReset _: (@Sendable (ResetReason) -> Void)?
    ) async throws -> LoopbackBinding {
        stopLoopbackBridgeSync()
        self.capability = capability
        if let ownBridge { return LoopbackBinding(port: try await ownBridge(capability), fallback: nil) }
        if let preferredPort, preferredPort != 0 {
            do {
                let bound = try TestLoopbackSocket.bind(port: preferredPort)
                loopbackSocket = bound
                return LoopbackBinding(port: bound.port, fallback: nil)
            } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(EADDRINUSE) {
                let fallback = try TestLoopbackSocket.bind(port: 0)
                loopbackSocket = fallback
                return LoopbackBinding(port: fallback.port, fallback: .preferredPortInUse)
            } catch {
                let fallback = try TestLoopbackSocket.bind(port: 0)
                loopbackSocket = fallback
                return LoopbackBinding(port: fallback.port, fallback: .preferredPortFailed(String(describing: error)))
            }
        }
        let bound = try TestLoopbackSocket.bind(port: 0)
        loopbackSocket = bound
        return LoopbackBinding(port: bound.port, fallback: nil)
    }

    func stopLoopbackBridge() async {
        stopLoopbackBridgeSync()
    }

    private func stopLoopbackBridgeSync() {
        loopbackSocket?.close()
        loopbackSocket = nil
    }

    func disconnect() async {
        disconnectCallCount += 1
        stopLoopbackBridgeSync()
        if suspendDisconnect { await withCheckedContinuation { disconnectContinuation = $0 } }
        connectionMode = nil
        connectionModeContinuation.yield(nil)
        stateContinuation.yield(.disconnected)
        stateContinuation.finish()
        connectionModeContinuation.finish()
        sightingsContinuation.finish()
        for event in attemptsOnDisconnect {
            attemptUpdatesContinuation.yield(event)
        }
        attemptUpdatesContinuation.finish()
    }

    func releaseConnect() {
        connectContinuation?.resume()
        connectContinuation = nil
    }

    func releaseDisconnect() {
        disconnectContinuation?.resume()
        disconnectContinuation = nil
    }

    func inboundActivitySnapshot() async -> UInt64 {
        inboundActivitySnapshotValue
    }

    func setInboundActivitySnapshot(_ value: UInt64) {
        inboundActivitySnapshotValue = value
    }

    func failWithinConnect(_ error: SessionError) {
        failureDuringConnect = error
    }

    func throwWithinConnect(_ error: any Error & Sendable) {
        thrownDuringConnect = error
    }

    func pushFailed(_ error: SessionError) {
        stateContinuation.yield(.failed(error))
    }

    func pushDisconnected() {
        stateContinuation.yield(.disconnected)
    }

    func pushAttempt(_ event: TunnelAttemptEvent) {
        attemptUpdatesContinuation.yield(event)
    }

    func finishAttemptUpdates() {
        attemptUpdatesContinuation.finish()
    }

    func pushAttemptOnDisconnect(_ event: TunnelAttemptEvent) {
        attemptsOnDisconnect.append(event)
    }

    nonisolated func endLink() -> Bool {
        linkEnds.withLock { $0 += 1 }
        return true
    }

    func setKeepaliveInterval(_ interval: Duration) {
        keepaliveIntervals.append(interval)
    }
}
