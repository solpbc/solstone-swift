// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust
import os

public protocol KeyedCustody: AnyObject, Sendable {
    func cancel()
    func current() -> Bool
    func read() -> ConnectionProof?
    func admitted() -> Bool
    func revoked()
    func wasRevoked() -> Bool
}

public extension KeyedCustody {
    func wasRevoked() -> Bool { false }
}

public struct ConnectionProof: Sendable, CustomReflectable {
    public enum Route: Sendable {
        case direct([String], UInt16)
        case relay(String, String, Data)
    }

    private let handle: Data
    private let device: Data
    private let route: Route
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    public init(handle: Data, device: Data, route: Route) {
        self.handle = handle
        self.device = device
        self.route = route
    }

    // Write into Rust's single-use, zeroizing allocation.
    fileprivate func copy(into output: UnsafeMutableBufferPointer<UInt8>) -> Int {
        guard handle.count == 16, device.count == 32, output.count >= 48 else { return 0 }
        handle.copyBytes(to: output.baseAddress!, count: 16)
        device.copyBytes(to: output.baseAddress!.advanced(by: 16), count: 32)
        let n = Self.copy(route, into: UnsafeMutableBufferPointer(rebasing: output[48...]))
        return n == 0 ? 0 : n + 48
    }

    static func copy(_ route: Route, into output: UnsafeMutableBufferPointer<UInt8>) -> Int {
        var offset = 0
        func put(_ bytes: Data) -> Bool {
            guard !bytes.isEmpty, bytes.count <= output.count - offset else { return false }
            bytes.copyBytes(to: output.baseAddress!.advanced(by: offset), count: bytes.count)
            offset += bytes.count
            return true
        }
        func number(_ n: UInt16) -> Bool {
            withUnsafeBytes(of: n.bigEndian) { put(Data($0)) }
        }
        switch route {
        case let .direct(ips, port):
            guard port != 0, (1...4).contains(ips.count), number(port),
                  put(Data(ips.joined(separator: ",").utf8)) else { return 0 }
        case let .relay(jid, origin, bundle):
            guard jid.utf8.count == 36, let size = UInt16(exactly: origin.utf8.count),
                  number(0), put(Data(jid.utf8)), number(size), put(Data(origin.utf8)), put(bundle) else { return 0 }
        }
        return offset
    }
}

final class CallbackOwner: Sendable {
    let slot: any KeyedCustody
    init(_ slot: any KeyedCustody) { self.slot = slot }

    static func borrow(_ context: UnsafeMutableRawPointer?) -> (any KeyedCustody)? {
        guard let context else { return nil }
        return Unmanaged<CallbackOwner>.fromOpaque(context).takeUnretainedValue().slot
    }

    func connect() -> UInt64 {
        let callbacks = SolstoneSlot(
            context: Unmanaged.passRetained(self).toOpaque(),
            current: { CallbackOwner.borrow($0)?.current() == true ? 1 : 0 },
            read: { context, bytes, n in
                guard let bytes, let proof = CallbackOwner.borrow(context)?.read() else { return 0 }
                return proof.copy(into: UnsafeMutableBufferPointer(start: bytes, count: n))
            },
            admitted: { CallbackOwner.borrow($0)?.admitted() == true ? 1 : 0 },
            revoked: { CallbackOwner.borrow($0)?.revoked() },
            release: { if let context = $0 { Unmanaged<CallbackOwner>.fromOpaque(context).release() } }
        )
        return solstone_keyed_connect(callbacks)
    }
}

private struct DestroyReceipt: Decodable { let destroyed: Bool }

public actor KeyedConnection {
    private static let reserved = OSAllocatedUnfairLock(initialState: false)
    /// Sessions whose link has ended for good before they were disposed of. Each gave the
    /// reservation back then, and it may be another's by now.
    private static let endedEarly = OSAllocatedUnfairLock(initialState: Set<UInt64>())
    private let box: SessionHandleBox
    private var closed = false

    private init(_ id: UInt64) {
        let box = SessionHandleBox()
        _ = box.installSession(id)
        self.box = box
    }

    public static func runBlocking<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await FFIBridge.runBlocking(work)
    }

    static func reserve() throws {
        guard reserved.withLock({ held in
            guard !held else { return false }
            held = true
            return true
        }) else { throw SessionError.notConnected }
    }

    public static func withMoveReservation<T>(_ body: () throws -> T) throws -> T {
        try reserve()
        defer { reserved.withLock { $0 = false } }
        return try body()
    }

    public static func open(_ slot: any KeyedCustody) async throws -> KeyedConnection {
        try Task.checkCancellation()
        try reserve()
        var handedOff = false
        defer {
            if !handedOff { reserved.withLock { $0 = false } }
        }
        // Cancelling notifies the slot; an active in-flight dial leg in Rust
        // still unwinds before connect() returns and releases the reservation.
        let handle = try await withTaskCancellationHandler {
            try await FFIBridge.runBlocking { CallbackOwner(slot).connect() }
        } onCancel: {
            slot.cancel()
        }
        guard handle != 0 else {
            throw SessionError.notConnected
        }
        let owner = KeyedConnection(handle)
        handedOff = true
        guard !Task.isCancelled, slot.current() else {
            _ = await owner.close()
            throw SessionError.notConnected
        }
        return owner
    }

    static func releaseReservation() {
        reserved.withLock { $0 = false }
    }

    static var isReservedForTesting: Bool {
        reserved.withLock { $0 }
    }

    static func releaseReservation(before id: UInt64) {
        guard endedEarly.withLock({ $0.insert(id).inserted }) else { return }
        releaseReservation()
    }

    static func dispose(_ id: UInt64) -> Bool {
        defer { if endedEarly.withLock({ $0.remove(id) }) == nil { releaseReservation() } }
        let receipt: DestroyReceipt? = try? FFIBridge.callUnit { spl_session_destroy(id) }
        return receipt?.destroyed == true
    }

    deinit {
        if let id = box.takeSessionForDestroy() {
            FFIBridge.dispatchAsync { _ = KeyedConnection.dispose(id) }
        }
    }

    public func close() async -> Bool {
        guard !closed, let id = box.takeSessionForDestroy() else { return false }
        closed = true
        return (try? await FFIBridge.runBlocking { Self.dispose(id) }) == true
    }
}

/// Single-shot SPL/2 keyed tunnel session backed by `spl_client::keyed::connect_slot`.
///
/// Shares the single `spl_client` loopback bridge (`SPLSessionFFI`) and blocking event-wait
/// pump contract with `TunnelSession`, while keeping `TunnelManager` as the sole reconnect
/// supervisor. Holds `KeyedConnection`'s exclusive reservation for the lifetime of an active
/// dial or open session so `MOVE` and daily traffic never overlap.
public actor KeyedTunnelSession: TunnelSessioning, LoopbackBridging {
    public nonisolated var stateUpdates: AsyncStream<TunnelState> { stateStream }
    public nonisolated var connectionModeUpdates: AsyncStream<ConnectionMode?> { connectionModeStream }

    public private(set) var connectionMode: ConnectionMode?

    private let pairing: StoredPairing
    private let policy: SessionPolicy
    private let makeCustody: @Sendable () throws -> any KeyedCustody
    private let openSession: @Sendable (any KeyedCustody) -> UInt64
    private let applyKeepalive: @Sendable (UInt64, UInt64, Int, Bool) async -> Void
    private let teardownSession: @Sendable (UInt64) -> Void
    private let dropLink: @Sendable (UInt64) -> Bool
    private let handleBox = SessionHandleBox()

    private let stateStream: AsyncStream<TunnelState>
    private let stateContinuation: AsyncStream<TunnelState>.Continuation
    private let connectionModeStream: AsyncStream<ConnectionMode?>
    private let connectionModeContinuation: AsyncStream<ConnectionMode?>.Continuation

    /// Behind a lock, so that `endLink` needn't wait for its turn.
    private let custodyLock = OSAllocatedUnfairLock<(any KeyedCustody)?>(uncheckedState: nil)
    private var custody: (any KeyedCustody)? {
        get { custodyLock.withLockUnchecked { $0 } }
        set { custodyLock.withLockUnchecked { $0 = newValue } }
    }
    private var keepaliveInterval: Duration
    private var pushedKeepaliveMS: UInt64?
    private var keepaliveSyncInFlight = false
    private var onPeerStreamReset: (@Sendable (ResetReason) -> Void)?
    private var eventPumpTask: Task<Void, Never>?
    private var disconnectTask: Task<Void, Never>?
    private var isDisconnected = false

    public init(
        pairing: StoredPairing,
        policy: SessionPolicy = SessionPolicy(),
        makeCustody: @escaping @Sendable () throws -> any KeyedCustody
    ) {
        self.init(
            pairing: pairing,
            policy: policy,
            makeCustody: makeCustody,
            openSession: { CallbackOwner($0).connect() },
            applyKeepalive: { sid, intervalMS, missedLimit, runOnRelay in
                await SPLSessionFFI.setKeepalive(
                    sessionID: sid,
                    intervalMS: intervalMS,
                    missedLimit: missedLimit,
                    runOnRelay: runOnRelay
                )
            },
            teardownSession: { sid in
                SPLSessionFFI.shutdownSync(sid)
                _ = KeyedConnection.dispose(sid)
            }
        )
    }

    init(
        pairing: StoredPairing,
        policy: SessionPolicy = SessionPolicy(),
        makeCustody: @escaping @Sendable () throws -> any KeyedCustody,
        openSession: @escaping @Sendable (any KeyedCustody) -> UInt64,
        applyKeepalive: @escaping @Sendable (UInt64, UInt64, Int, Bool) async -> Void,
        teardownSession: @escaping @Sendable (UInt64) -> Void,
        dropLink: @escaping @Sendable (UInt64) -> Bool = { SPLSessionFFI.dropLink(sessionID: $0) }
    ) {
        self.pairing = pairing
        self.policy = policy
        self.makeCustody = makeCustody
        self.openSession = openSession
        self.applyKeepalive = applyKeepalive
        self.teardownSession = teardownSession
        self.dropLink = dropLink
        self.keepaliveInterval = policy.keepalive.interval

        let state = AsyncStream<TunnelState>.makeStream()
        self.stateStream = state.stream
        self.stateContinuation = state.continuation

        let mode = AsyncStream<ConnectionMode?>.makeStream()
        self.connectionModeStream = mode.stream
        self.connectionModeContinuation = mode.continuation
    }

    deinit {
        eventPumpTask?.cancel()
        if let sid = handleBox.takeSessionForDestroy() {
            let teardown = teardownSession
            FFIBridge.dispatchAsync {
                teardown(sid)
            }
        }
    }

    @discardableResult
    public func connect(endpoints _: [TransportEndpoint]) async throws -> ConnectedVia {
        guard !isDisconnected else { throw CancellationError() }
        guard let keyed = pairing.keyed else {
            stateContinuation.yield(.failed(.tlsFailed("keyed session requires keyed pairing")))
            throw SessionError.tlsFailed("keyed session requires keyed pairing")
        }
        let via: ConnectedVia
        let connMode: ConnectionMode
        if keyed.isRelay {
            guard let url = URL(string: pairing.relayEndpoint),
                  let relayEndpoint = try? RelayEndpoint(url) else {
                stateContinuation.yield(.failed(.unreachable))
                throw SessionError.unreachable
            }
            via = .relay(endpoint: relayEndpoint.url)
            connMode = .plViaSpl
        } else {
            // `spl-rust` v0.26.0 `native::Owner` leaves `DialMeta.endpoint` empty; use the
            // first configured direct endpoint as the display approximation for multi-IP links.
            guard let first = pairing.localEndpoints.first else {
                stateContinuation.yield(.failed(.unreachable))
                throw SessionError.unreachable
            }
            via = .lanDirect(host: first.host, port: first.port)
            connMode = .plDirect
        }

        try Task.checkCancellation()
        try KeyedConnection.reserve()
        var handedOff = false
        defer {
            if !handedOff {
                KeyedConnection.releaseReservation()
            }
        }

        let slot = try await FFIBridge.runBlocking { [makeCustody] in
            try makeCustody()
        }
        self.custody = slot
        if Task.isCancelled || isDisconnected {
            slot.cancel()
            throw CancellationError()
        }

        stateContinuation.yield(.connecting(candidates: [via]))

        let sid = try await withTaskCancellationHandler {
            try await FFIBridge.runBlocking { [openSession] in
                openSession(slot)
            }
        } onCancel: {
            slot.cancel()
        }

        guard sid != 0 else {
            if slot.wasRevoked() {
                stateContinuation.yield(.failed(.revoked))
                throw SessionError.revoked
            }
            if Task.isCancelled || isDisconnected {
                throw CancellationError()
            }
            stateContinuation.yield(.failed(.unreachable))
            throw SessionError.unreachable
        }

        let teardown = teardownSession
        guard handleBox.tryInstallSession(sid) else {
            handedOff = true
            _ = try? await FFIBridge.runBlocking { teardown(sid) }
            if slot.wasRevoked() {
                throw SessionError.revoked
            }
            throw CancellationError()
        }
        // Ownership of `sid` and the exclusive reservation now lives solely in `handleBox`.
        handedOff = true

        if Task.isCancelled || isDisconnected || !slot.current() {
            slot.cancel()
            if let owned = handleBox.takeSessionForDestroy() {
                _ = try? await FFIBridge.runBlocking { teardown(owned) }
            }
            if slot.wasRevoked() {
                stateContinuation.yield(.failed(.revoked))
                throw SessionError.revoked
            }
            throw CancellationError()
        }

        await syncKeepaliveIfNeeded()
        if isDisconnected {
            throw CancellationError()
        }

        connectionMode = connMode
        connectionModeContinuation.yield(connMode)
        stateContinuation.yield(.connected(via: via))
        startEventPump(sessionID: sid, slot: slot)
        return via
    }

    public func startLoopbackBridge(
        preferredPort: UInt16?,
        capability: LoopbackCapability = .process,
        onPeerStreamReset: (@Sendable (ResetReason) -> Void)? = nil
    ) async throws -> LoopbackBinding {
        guard let sid = handleBox.currentSessionID else {
            throw SessionError.notConnected
        }
        self.onPeerStreamReset = onPeerStreamReset
        return try await SPLSessionFFI.startLoopbackBridge(
            sessionID: sid,
            preferredPort: preferredPort,
            capability: capability
        )
    }

    public func stopLoopbackBridge() async {
        guard let sid = handleBox.currentSessionID else { return }
        await SPLSessionFFI.stopLoopbackBridge(sessionID: sid)
    }

    public nonisolated func endLink() -> Bool {
        guard let sid = handleBox.currentSessionID else { return true }
        // Without a current slot it stops before it asks for a proof, so it never dials again.
        guard let custody = custodyLock.withLockUnchecked({ $0 }) else { return false }
        custody.cancel()
        guard !custody.current(), self.dropLink(sid) else { return false }
        // If it is being disposed of meanwhile, that gives the reservation back.
        if handleBox.currentSessionID == sid { KeyedConnection.releaseReservation(before: sid) }
        return true
    }

    public func setKeepaliveInterval(_ interval: Duration) async {
        keepaliveInterval = interval
        await syncKeepaliveIfNeeded()
    }

    private func syncKeepaliveIfNeeded() async {
        guard !keepaliveSyncInFlight else { return }
        keepaliveSyncInFlight = true
        defer { keepaliveSyncInFlight = false }

        while !isDisconnected, let sid = handleBox.currentSessionID {
            let targetMS = SPLSessionFFI.durationMS(keepaliveInterval)
            guard pushedKeepaliveMS != targetMS else { break }
            await applyKeepalive(
                sid,
                targetMS,
                policy.keepalive.missedLimit,
                policy.keepalive.runsOnRelayPath
            )
            pushedKeepaliveMS = targetMS
        }
    }

    public func inboundActivitySnapshot() async -> UInt64 {
        guard let sid = handleBox.currentSessionID else { return 0 }
        return await SPLSessionFFI.inboundActivitySnapshot(sessionID: sid)
    }

    public func disconnect() async {
        if let existing = disconnectTask {
            await existing.value
            return
        }
        let task = Task {
            await self.performDisconnect()
        }
        disconnectTask = task
        await task.value
    }

    private func performDisconnect() async {
        guard !isDisconnected else { return }
        isDisconnected = true
        custody?.cancel()
        let pump = eventPumpTask
        eventPumpTask = nil
        onPeerStreamReset = nil

        if let sid = handleBox.takeSessionForDestroy() {
            let teardown = teardownSession
            _ = try? await FFIBridge.runBlocking {
                SPLSessionFFI.stopBridgeSync(sid)
                SPLSessionFFI.shutdownSync(sid)
            }
            await pump?.value
            _ = try? await FFIBridge.runBlocking {
                teardown(sid)
            }
        } else {
            pump?.cancel()
        }

        connectionMode = nil
        connectionModeContinuation.yield(nil)
        stateContinuation.yield(.disconnected)
        stateContinuation.finish()
        connectionModeContinuation.finish()
    }

    private func startEventPump(sessionID sid: UInt64, slot: any KeyedCustody) {
        eventPumpTask?.cancel()
        eventPumpTask = Task { [weak self] in
            while true {
                let batch: WaitEventsFFIResponse
                do {
                    batch = try await SPLSessionFFI.waitEvents(sessionID: sid)
                } catch {
                    break
                }
                guard let self else { break }
                let keepRunning = await self.applyWaitBatch(batch, slot: slot)
                if !keepRunning {
                    break
                }
            }
        }
    }

    private func applyWaitBatch(_ batch: WaitEventsFFIResponse, slot: any KeyedCustody) -> Bool {
        var sawTerminalDrop = false
        for event in batch.events {
            switch event.type {
            case "peer_stream_reset":
                onPeerStreamReset?(ResetReason.fromRust(reason: event.reason, code: event.code))
            case "state_changed":
                guard !isDisconnected, event.connected == false else { continue }
                slot.cancel()
                let error: SessionError = slot.wasRevoked() ? .revoked : .inboundClosed(fault: nil)
                stateContinuation.yield(.failed(error))
                sawTerminalDrop = true
            default:
                break
            }
        }
        return TunnelSession.shouldContinueWaitPump(
            eventCount: batch.events.count,
            closed: batch.closed,
            sawTerminalDrop: sawTerminalDrop
        )
    }

    func cancelHandleBoxForTesting() {
        handleBox.cancelInFlight()
    }
}
