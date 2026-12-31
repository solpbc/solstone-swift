// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import Security
import SolstoneRust

public enum PhoneMoveError: Error {
    case revoked
}

public struct PhoneOperation: Codable, Sendable, Equatable, CustomReflectable {
    public let id, nonce, signingKey, csr, spki: Data
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    public static func prepare() -> PhoneOperation? {
        guard !Thread.isMainThread else { return nil }
        let output = Preparation()
        withExtendedLifetime(output) {
            solstone_prepare_move(Unmanaged.passUnretained(output).toOpaque()) { context, pem, csr, spki in
                guard let context, let key = borrowedField(pem, secret: true),
                      let request = borrowedField(csr), let point = borrowedField(spki),
                      let id = PhoneOperation.random(16), let nonce = PhoneOperation.random(32) else { return }
                Unmanaged<Preparation>.fromOpaque(context).takeUnretainedValue().value =
                    PhoneOperation(id: id, nonce: nonce, signingKey: key, csr: request, spki: point)
            }
        }
        return output.value
    }

    private static func random(_ n: Int) -> Data? {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 1)
        guard SecRandomCopyBytes(kSecRandomDefault, n, buffer) == errSecSuccess else {
            _ = memset_s(buffer, n, 0, n)
            buffer.deallocate()
            return nil
        }
        return Data(bytesNoCopy: buffer, count: n, deallocator: .custom { bytes, count in
            _ = memset_s(bytes, count, 0, count)
            bytes.deallocate()
        })
    }

    public func resume(jid: String, ca: Data, predecessor: Data, moveKey: Data, route: ConnectionProof.Route,
                       current: @escaping @Sendable () -> Bool) throws -> PhoneSuccessor? {
        guard !Thread.isMainThread else { return nil }
        let call = MoveCall(fields: [Data(jid.utf8), ca, predecessor, moveKey, id, nonce, csr, spki, signingKey],
                            route: route, current: current)
        return try call.run()
    }
}

public struct PhoneSuccessor: Sendable, CustomReflectable {
    public let wire, handle, leaf, deviceKey, moveKey: Data
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

private final class Preparation {
    var value: PhoneOperation?
}

// Both native calls complete on the same thread. Only the caller retains the context.
private final class MoveCall {
    private let fields: [Data]
    private let route: ConnectionProof.Route
    private let current: @Sendable () -> Bool
    private var reply: PhoneSuccessor?

    init(fields: [Data], route: ConnectionProof.Route, current: @escaping @Sendable () -> Bool) {
        self.fields = fields
        self.route = route
        self.current = current
    }

    static func borrow(_ context: UnsafeMutableRawPointer?) -> MoveCall? {
        guard let context else { return nil }
        return Unmanaged<MoveCall>.fromOpaque(context).takeUnretainedValue()
    }

    func run() throws -> PhoneSuccessor? {
        let revoked = withExtendedLifetime(self) {
            solstone_resume_move(SolstoneMove(
                context: Unmanaged.passUnretained(self).toOpaque(),
                current: { MoveCall.borrow($0)?.current() == true ? 1 : 0 },
                read: { context, field, bytes, count in
                    guard let call = MoveCall.borrow(context), let bytes else { return 0 }
                    if field == 9 {
                        return ConnectionProof.copy(call.route, into: UnsafeMutableBufferPointer(start: bytes, count: count))
                    }
                    guard call.fields.indices.contains(Int(field)) else { return 0 }
                    let data = call.fields[Int(field)]
                    guard data.count <= count else { return 0 }
                    data.copyBytes(to: bytes, count: data.count)
                    return data.count
                },
                receive: { context, moved in
                    guard let call = MoveCall.borrow(context), call.reply == nil, let result = moved?.pointee,
                          let wire = borrowedField(result.wire, secret: true, limit: 65535 + 67),
                          let handle = borrowedField(result.handle), let leaf = borrowedField(result.leaf),
                          let device = borrowedField(result.device_key, secret: true),
                          let move = borrowedField(result.move_key, secret: true) else { return }
                    call.reply = PhoneSuccessor(wire: wire, handle: handle, leaf: leaf, deviceKey: device, moveKey: move)
                }
            ))
        }
        if revoked == 1 { throw PhoneMoveError.revoked }
        return reply
    }
}
