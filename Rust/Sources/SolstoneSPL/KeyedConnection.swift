// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust
import os

public protocol KeyedCustody: AnyObject, Sendable {
    var handle: Data { get }
    func current() -> Bool
    func read() -> ConnectionProof?
    func admitted() -> Bool
    func revoked()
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

private final class CallbackOwner: Sendable {
    let slot: any KeyedCustody
    init(_ slot: any KeyedCustody) { self.slot = slot }

    static func borrow(_ context: UnsafeMutableRawPointer?) -> (any KeyedCustody)? {
        guard let context else { return nil }
        return Unmanaged<CallbackOwner>.fromOpaque(context).takeUnretainedValue().slot
    }

    func connect() -> UInt64 {
        slot.handle.withUnsafeBytes { id in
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
            return solstone_keyed_connect(id.bindMemory(to: UInt8.self).baseAddress, id.count, callbacks)
        }
    }
}

private struct DestroyReceipt: Decodable { let destroyed: Bool }

public actor KeyedConnection {
    private static let reserved = OSAllocatedUnfairLock(initialState: false)
    private let box: SessionHandleBox
    private let slot: any KeyedCustody
    private var busy = false
    private var closed = false

    private init(_ slot: any KeyedCustody, _ id: UInt64) {
        self.slot = slot
        let box = SessionHandleBox()
        _ = box.installSession(id)
        self.box = box
    }

    private static func reserve() throws {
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
        let handle = try await FFIBridge.runBlocking { CallbackOwner(slot).connect() }
        guard handle != 0 else {
            reserved.withLock { $0 = false }
            throw SessionError.notConnected
        }
        let owner = KeyedConnection(slot, handle)
        let current = try await FFIBridge.runBlocking { slot.current() }
        guard current, !Task.isCancelled else {
            _ = await owner.close()
            throw SessionError.notConnected
        }
        return owner
    }

    private static func dispose(_ id: UInt64) -> Bool {
        let receipt: DestroyReceipt? = try? FFIBridge.callUnit { spl_session_destroy(id) }
        guard receipt?.destroyed == true else { return false }
        reserved.withLock { $0 = false }
        return true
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

    public func upload(type: String, body: Data) async throws -> ControlHTTPResponse {
        guard !closed, !busy, body.count <= 8 * 1024 * 1024,
              type.hasPrefix("multipart/form-data;"), type.utf8.count <= 256,
              type.utf8.allSatisfy({ (32...126).contains($0) }) else { throw SessionError.notConnected }
        busy = true
        defer { busy = false }
        let slot = self.slot
        do {
            let box = self.box
            let response = try await withThrowingTaskGroup(of: ControlHTTPResponse.self) { group in
                group.addTask {
                    try await TunnelSession.control(
                        box: box, method: "POST", path: "/app/devices/ingest",
                        headers: [ControlHTTPHeader(name: "Content-Type", value: type),
                                  ControlHTTPHeader(name: "X-Solstone-Protocol-Version", value: "3")],
                        body: body, maxResponseBytes: 65536,
                        shouldContinue: { (try? await FFIBridge.runBlocking { slot.current() }) == true }
                    )
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(60))
                    throw URLError(.timedOut)
                }
                // Cancelling control interrupts both stream credit and response waits.
                defer { group.cancelAll() }
                guard let reply = try await group.next() else { throw CancellationError() }
                return reply
            }
            let current = try await FFIBridge.runBlocking { slot.current() }
            try Task.checkCancellation()
            guard current, !closed else { throw SessionError.notConnected }
            return response
        } catch {
            _ = await close()
            throw error
        }
    }
}
