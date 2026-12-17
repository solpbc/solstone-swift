// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import SolstoneSPL
import os

nonisolated enum KeyedPath: Codable, Equatable, Sendable {
    case direct([String], UInt16)
    case relay(String)
}

// Public binding for MOVE_IDENT. Keep route credentials out of snapshots.
nonisolated struct KeyedBinding: Codable, Equatable, Sendable {
    let jid: String
    let handle: Data
    let cid: Data
    let ca: Data
    let path: KeyedPath

    func validate(allowUnusableRelay: Bool = false) throws {
        guard UUID(uuidString: self.jid)?.uuidString.lowercased() == self.jid,
              self.handle.count == 16, self.cid.count == 32, !self.ca.isEmpty
        else { throw KeyedStorageError.unavailable }
        switch self.path {
        case .direct(let addresses, let port):
            guard (1...4).contains(addresses.count), !addresses.contains(""), port > 0 else {
                throw KeyedStorageError.unavailable
            }
        case .relay(let origin):
            guard allowUnusableRelay || origin.hasPrefix("https://") else { throw KeyedStorageError.unavailable }
        }
    }

    func accepts(_ bundle: Data?, now: UInt64) -> Bool {
        switch self.path {
        case .direct: return bundle == nil
        case .relay(let origin):
            guard let bundle else { return false }
            return KeyedRelayRoute.accepts(ca: self.ca, jid: self.jid, origin: origin, bundle: bundle, now: now)
        }
    }
}

// Only verified issuance supplies these values. Revalidate the public identity
// and the exact route in the shared client before comparison or dialing.
nonisolated struct KeyedDevice: Codable, Sendable, CustomReflectable {
    let binding: KeyedBinding
    let leaf: Data
    let spki: Data
    let privateKey: Data
    let deviceKey: Data
    let relayBundle: Data?

    var customMirror: Mirror { Mirror(self, children: [:]) }

    func validate() throws {
        try self.binding.validate()
        guard self.deviceKey.count == 32, !self.leaf.isEmpty, !self.spki.isEmpty, !self.privateKey.isEmpty,
              Data(SHA256.hash(data: self.leaf)) == self.binding.cid
        else { throw KeyedStorageError.unavailable }
        switch self.binding.path {
        case .direct: guard self.relayBundle == nil else { throw KeyedStorageError.unavailable }
        case .relay: guard self.relayBundle?.isEmpty == false else { throw KeyedStorageError.unavailable }
        }
    }
}

nonisolated struct KeyedPairingSlot: Sendable {
    enum Phase: String, Codable, Sendable {
        case vacant, unconfirmed, approved, confirmed, retiring
        case incomplete, restored, needsRoute, recovery
        case moving, proving, promoting
    }
    enum Action { case approve, mismatch, abandon, trafficOK, revoked }
    struct Snapshot: Sendable, Equatable {
        let phase: Phase
        fileprivate let revision: UUID
        let binding: KeyedBinding?
        let leaf: Data?
        let spki: Data?
        fileprivate let parentDigest: Data?
        fileprivate let routeDigest: Data?
    }

    private struct Local: Codable {
        let revision: UUID
        let phase: Phase
        let device: KeyedDevice?
        let peerID: UUID?
        let retiring: KeyedBinding?
        var movement: Movement?
    }

    private struct Portable: Codable, Equatable, CustomReflectable {
        let revision: UUID
        let binding: KeyedBinding
        let moveKey: Data
        let relayBundle: Data?
        var eligible: Bool
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    // One app process, including all scenes. No owner or network callback under this lock.
    private struct Gate {
        var fenced = Set<UUID>()
        var attempt: UUID?
        var discarding = Set<UUID>()
    }
    private static let guardLock = OSAllocatedUnfairLock(initialState: Gate())
    private let items: any KeyedItems

    private let now: @Sendable () -> UInt64

    init(items: any KeyedItems, now: @escaping @Sendable () -> UInt64 = {
        UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)) ?? .max
    }) {
        self.items = items
        self.now = now
    }

    private func save<T: Encodable>(_ record: T, to item: KeyedItem, creating: Bool = false) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        guard data.count <= 1024 * 1024 else { throw KeyedStorageError.unavailable }
        try self.items.write(data, to: item, creating: creating)
        guard try self.items.read(item) == data else { throw KeyedStorageError.unavailable }
    }

    private func read<T: Decodable>(_ item: KeyedItem, as type: T.Type) throws -> T? {
        guard let data = try self.items.read(item) else { return nil }
        guard data.count <= 1024 * 1024 else { throw KeyedStorageError.unavailable }
        return try PropertyListDecoder().decode(type, from: data)
    }

    private func publish(
        _ phase: Phase, _ device: KeyedDevice?, peerID: UUID? = nil,
        retiring: KeyedBinding? = nil, creating: Bool = false, revision: UUID = UUID()
    ) throws -> Local {
        let local = Local(revision: revision, phase: phase, device: device, peerID: peerID, retiring: retiring)
        try self.save(local, to: .device, creating: creating)
        return local
    }

    private func finishRemoval(_ intent: Local, peer: Portable?) throws -> Local {
        guard intent.phase == .retiring, intent.device == nil, let expected = intent.retiring else {
            throw KeyedStorageError.unavailable
        }
        try expected.validate()
        if let peer {
            guard intent.peerID == peer.revision, expected == peer.binding else {
                throw KeyedStorageError.unavailable
            }
            try self.items.removePortable()
        }
        guard try self.items.read(.portable) == nil else { throw KeyedStorageError.unavailable }
        return try self.publish(.vacant, nil)
    }

    private func load() throws -> (Local, Portable?) {
        let local = try self.read(.device, as: Local.self)
        var portable = try self.read(.portable, as: Portable.self)
        if let portable {
            try portable.binding.validate(allowUnusableRelay: local == nil)
            guard portable.moveKey.count == 32 else { throw KeyedStorageError.unavailable }
        }
        guard let local else {
            guard let portable else { return (try self.publish(.vacant, nil, creating: true), nil) }
            let phase: Phase
            if !portable.eligible { phase = .recovery }
            else if portable.binding.accepts(portable.relayBundle, now: self.now()) { phase = .restored }
            else { phase = .needsRoute }
            return (Local(revision: portable.revision, phase: phase, device: nil, peerID: portable.revision, retiring: nil), portable)
        }
        if let movement = local.movement {
            return try self.reopen(local, portable, movement)
        }
        if local.phase == .retiring { return (try self.finishRemoval(local, peer: portable), nil) }
        guard local.retiring == nil else { throw KeyedStorageError.unavailable }
        if local.phase == .vacant && local.device == nil && local.peerID == nil && portable == nil { return (local, nil) }
        guard let device = local.device, [.unconfirmed, .approved, .confirmed].contains(local.phase) else {
            throw KeyedStorageError.unavailable
        }
        try device.validate()
        guard var peer = portable else {
            guard local.phase == .unconfirmed else { throw KeyedStorageError.unavailable }
            return (Local(revision: local.revision, phase: .incomplete, device: device, peerID: nil, retiring: nil), nil)
        }
        guard local.peerID == peer.revision, device.binding == peer.binding,
              peer.relayBundle == nil || device.relayBundle == peer.relayBundle,
              !peer.eligible || local.phase == .confirmed else {
            throw KeyedStorageError.unavailable
        }
        if local.phase == .confirmed && !peer.eligible {
            peer.eligible = true
            try self.save(peer, to: .portable)
            portable = peer
        }
        return (local, portable)
    }

    private func snapshot(_ local: Local, _ portable: Portable?) -> Snapshot {
        let restored = [.restored, .moving].contains(local.phase) ? portable : nil
        return Snapshot(phase: local.phase, revision: local.revision, binding: local.device?.binding ?? portable?.binding,
                 leaf: local.device?.leaf, spki: local.device?.spki,
                 parentDigest: restored.map { Data(SHA256.hash(data: $0.moveKey)) },
                 routeDigest: restored?.relayBundle.map { Data(SHA256.hash(data: $0)) })
    }

    private func guarded<T: Sendable>(
        _ expected: Snapshot? = nil, revoking: Bool = false,
        _ body: @Sendable (Local, Portable?) throws -> T
    ) throws -> T {
        do {
            return try Self.guardLock.withLock { gate in
                if revoking, let expected { gate.fenced.insert(expected.revision) }
                guard gate.attempt == nil else { throw KeyedStorageError.unavailable }
                let (local, portable) = try self.load()
                if gate.discarding.contains(local.revision) {
                    _ = try self.discard(local, portable)
                    gate.discarding.remove(local.revision)
                    throw KeyedStorageError.unavailable
                }
                if let expected, expected != self.snapshot(local, portable) {
                    if expected.revision != local.revision { gate.fenced.remove(expected.revision) }
                    throw KeyedStorageError.unavailable
                }
                guard revoking || !gate.fenced.contains(local.revision) else { throw KeyedStorageError.unavailable }
                let result = try body(local, portable)
                if revoking { gate.fenced.remove(local.revision) }
                return result
            }
        } catch {
            throw KeyedStorageError.unavailable
        }
    }

    func current() throws -> Snapshot { try self.guarded { self.snapshot($0, $1) } }

    private func discard(_ local: Local, _ peer: Portable?) throws -> Local {
        guard [.unconfirmed, .incomplete].contains(local.phase) else { throw KeyedStorageError.unavailable }
        let intent = try self.publish(.retiring, nil, peerID: peer?.revision, retiring: local.device?.binding)
        return try self.finishRemoval(intent, peer: peer)
    }

    private func writeStage(
        _ device: KeyedDevice, moveKey: Data, revision: UUID
    ) throws -> Snapshot {
        guard moveKey.count == 32 else { throw KeyedStorageError.unavailable }
        try device.validate()
        guard device.binding.accepts(device.relayBundle, now: self.now()) else {
            throw KeyedStorageError.unavailable
        }
        let portable = Portable(revision: UUID(), binding: device.binding, moveKey: moveKey,
                                relayBundle: device.relayBundle, eligible: false)
        let staged = try self.publish(.unconfirmed, device, peerID: portable.revision, revision: revision)
        try self.save(portable, to: .portable, creating: true)
        return self.snapshot(staged, portable)
    }

    func stage(_ device: KeyedDevice, moveKey: Data, replacing vacancy: Snapshot) throws -> Snapshot {
        try self.guarded(vacancy) { local, _ in
            guard local.phase == .vacant else { throw KeyedStorageError.unavailable }
            return try self.writeStage(device, moveKey: moveKey, revision: UUID())
        }
    }

    typealias Save = @Sendable (KeyedDevice, Data) -> Bool

    // Reserve across scenes, without holding a Keychain lock across a dial.
    func issue(
        replacing vacancy: Snapshot, cancelled: @escaping @Sendable () -> Bool,
        run: (@escaping Save) -> EnrollmentResult
    ) throws -> Snapshot {
        let id = UUID()
        guard !cancelled(), vacancy.phase == .vacant else { throw KeyedStorageError.unavailable }
        try Self.guardLock.withLock { gate in
            guard gate.attempt == nil, !gate.fenced.contains(vacancy.revision),
                  try self.load().0.revision == vacancy.revision else { throw KeyedStorageError.unavailable }
            gate.attempt = id
        }
        let saved = OSAllocatedUnfairLock<Snapshot?>(initialState: nil)
        let used = OSAllocatedUnfairLock(initialState: false)
        let result = run { device, moveKey in
            guard !cancelled(), used.withLock({ flag in
                defer { flag = true }
                return !flag
            }) else { return false }
            do {
                let staged = try Self.guardLock.withLock { gate in
                    guard gate.attempt == id else { throw KeyedStorageError.unavailable }
                    let (previous, portable) = try self.load()
                    guard self.snapshot(previous, portable) == vacancy else { throw KeyedStorageError.unavailable }
                    let value = try self.writeStage(device, moveKey: moveKey, revision: id)
                    let (local, peer) = try self.load()
                    guard value == self.snapshot(local, peer) else { throw KeyedStorageError.unavailable }
                    return value
                }
                saved.withLock { $0 = staged }
                return !cancelled()
            } catch { return false }
        }
        let ready = saved.withLock { $0 }
        let reopened = try Self.guardLock.withLock { gate -> Snapshot in
            defer { gate.attempt = nil }
            if result == .notAttempted { gate.discarding.insert(id) }
            let (local, peer) = try self.load()
            if result == .notAttempted {
                if local.revision == id { _ = try self.discard(local, peer) }
                gate.discarding.remove(id)
                throw KeyedStorageError.unavailable
            }
            let current = self.snapshot(local, peer)
            guard current == ready, current.revision == id, current.phase == .unconfirmed else {
                throw KeyedStorageError.unavailable
            }
            return current
        }
        guard !cancelled() else { throw KeyedStorageError.unavailable }
        return reopened
    }

    func enroll(
        link: Data, label: String, replacing vacancy: Snapshot,
        cancelled: @escaping @Sendable () -> Bool
    ) throws -> Snapshot {
        try self.issue(replacing: vacancy, cancelled: cancelled) { save in
            KeyedEnrollment.enroll(link: link, label: label) { stage in
                let path = stage.origin.map(KeyedPath.relay) ?? .direct(stage.addresses, stage.port)
                let binding = KeyedBinding(jid: stage.jid, handle: stage.handle, cid: stage.cid,
                                           ca: stage.ca, path: path)
                return save(KeyedDevice(binding: binding, leaf: stage.leaf, spki: stage.spki,
                                       privateKey: stage.signingKey, deviceKey: stage.deviceKey,
                                       relayBundle: stage.bundle), stage.moveKey)
            }
        }
    }

    func comparison(_ expected: Snapshot) throws -> MarkRenderSpec {
        guard expected.phase == .unconfirmed, let binding = expected.binding,
              let leaf = expected.leaf, let spki = expected.spki,
              try self.current() == expected else { throw KeyedStorageError.unavailable }
        let mark = try KeyedEnrollment.compare(jid: binding.jid, cid: binding.cid, ca: binding.ca,
                                               leaf: leaf, spki: spki)
        guard try self.current() == expected else { throw KeyedStorageError.unavailable }
        return mark
    }

    func change(_ expected: Snapshot, _ action: Action) throws -> Snapshot {
        let revoking: Bool
        switch action {
        case .revoked: revoking = [.approved, .confirmed, .proving].contains(expected.phase)
        case .abandon: revoking = [.incomplete, .unconfirmed, .approved].contains(expected.phase)
        case .mismatch: revoking = expected.phase == .unconfirmed
        default: revoking = false
        }
        return try self.guarded(expected, revoking: revoking) { local, peer in
            switch (local.phase, action) {
            case (.unconfirmed, .approve):
                return try self.snapshot(self.publish(.approved, local.device, peerID: local.peerID), peer)
            case (.proving, .trafficOK):
                var intent = Local(revision: UUID(), phase: .promoting, device: local.device,
                                   peerID: local.peerID, retiring: nil)
                intent.movement = local.movement
                try self.save(intent, to: .device)
                let (confirmed, portable) = try self.load()
                return self.snapshot(confirmed, portable)
            case (.proving, .revoked):
                // Until promotion the portable item still names the predecessor.
                _ = try self.publish(.retiring, nil, peerID: peer?.revision, retiring: peer?.binding)
                let (empty, _) = try self.load()
                return self.snapshot(empty, nil)
            case (.approved, .trafficOK):
                _ = try self.publish(.confirmed, local.device, peerID: local.peerID)
                let (confirmed, portable) = try self.load()
                return self.snapshot(confirmed, portable)
            case (.unconfirmed, .mismatch), (.incomplete, .abandon), (.unconfirmed, .abandon),
                 (.approved, .abandon), (.approved, .revoked), (.confirmed, .revoked):
                _ = try self.publish(.retiring, nil, peerID: peer?.revision, retiring: local.device?.binding)
                let (empty, _) = try self.load()
                return self.snapshot(empty, nil)
            default: throw KeyedStorageError.unavailable
            }
        }
    }

    func proof(_ expected: Snapshot) throws -> KeyedDevice {
        try self.guarded(expected) { local, _ in
            guard [.approved, .confirmed, .proving].contains(local.phase), let device = local.device,
                  device.binding.accepts(device.relayBundle, now: self.now()) else {
                throw KeyedStorageError.unavailable
            }
            return device
        }
    }

    struct MoveMaterial: Sendable, CustomReflectable {
        let binding: KeyedBinding
        let moveKey: Data
        let relayBundle: Data?

        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    // guarded reloads and checks the route against the clock again before
    // lending either secret. The caller must revalidate at the actual dial.
    func moveMaterial(_ expected: Snapshot) throws -> MoveMaterial {
        try self.guarded(expected) { local, peer in
            guard local.phase == .restored, let peer, expected.binding == peer.binding else { throw KeyedStorageError.unavailable }
            return MoveMaterial(binding: peer.binding, moveKey: peer.moveKey, relayBundle: peer.relayBundle)
        }
    }
}

nonisolated extension KeyedPairingSlot {
    // Entirely ThisDeviceOnly, including the prospective portable item.
    nonisolated private struct Movement: Codable, Equatable, CustomReflectable {
        let previous: KeyedBinding
        let parentDigest: Data
        let routeDigest: Data?
        let started: UInt64
        let operation: PhoneOperation
        var moved: Data?
        var successor: Portable?
        var customMirror: Mirror { Mirror(self, children: [:]) }

        func matches(_ peer: Portable) -> Bool {
            peer.eligible && previous == peer.binding && parentDigest == Data(SHA256.hash(data: peer.moveKey))
                && routeDigest == peer.relayBundle.map { Data(SHA256.hash(data: $0)) }
        }

        func fresh(_ now: UInt64) -> Bool { now >= started && now - started < 900 }
    }

    private func reopen(_ local: Local, _ portable: Portable?, _ move: Movement) throws -> (Local, Portable?) {
        guard let peer = portable, local.retiring == nil else { throw KeyedStorageError.unavailable }
        let previous = local.peerID == peer.revision && move.matches(peer)
        if local.phase == .moving, previous, local.device == nil, move.moved == nil, move.successor == nil {
            return (local, peer)
        }
        // MOVED is a permanent proving marker. A lost ok or interrupted
        // promotion can never send the device back to the predecessor.
        guard let device = local.device, let next = move.successor, next.eligible,
              next.binding == device.binding, next.relayBundle == device.relayBundle,
              next.binding.jid == move.previous.jid, next.binding.ca == move.previous.ca,
              next.binding.path == move.previous.path, next.binding.handle != move.previous.handle,
              next.moveKey.count == 32, move.moved?.isEmpty == false,
              move.operation.signingKey == device.privateKey, move.operation.spki == device.spki else {
            throw KeyedStorageError.unavailable
        }
        try device.validate()
        if local.phase == .proving, previous { return (local, peer) }
        guard local.phase == .promoting, previous || peer == next else { throw KeyedStorageError.unavailable }
        if previous { try self.save(next, to: .portable) }
        return (try self.publish(.confirmed, device, peerID: next.revision), next)
    }

    private func prepareMove(_ expected: Snapshot) throws -> (Local, Portable, Movement) {
        let (local, portable) = try self.load()
        guard let peer = portable, peer.eligible, self.snapshot(local, peer) == expected,
              [.restored, .moving].contains(local.phase), local.device == nil,
              peer.binding.accepts(peer.relayBundle, now: self.now()) else { throw KeyedStorageError.unavailable }
        let now = self.now()
        if let existing = local.movement, existing.fresh(now) { return (local, peer, existing) }
        guard now != .max, let operation = PhoneOperation.prepare() else { throw KeyedStorageError.unavailable }
        let move = Movement(previous: peer.binding, parentDigest: Data(SHA256.hash(data: peer.moveKey)),
                            routeDigest: peer.relayBundle.map { Data(SHA256.hash(data: $0)) },
                            started: now, operation: operation)
        let prepared = Local(revision: UUID(), phase: .moving, device: nil, peerID: peer.revision,
                             retiring: nil, movement: move)
        try self.save(prepared, to: .device, creating: local.phase == .restored)
        return (prepared, peer, move)
    }

    private func checkMove(_ revision: UUID, _ peer: Portable, _ move: Movement) throws {
        let (local, portable) = try self.load()
        guard local.revision == revision, local.phase == .moving, local.movement == move, portable == peer else {
            throw KeyedStorageError.unavailable
        }
    }

    struct MoveReply: Sendable, CustomReflectable {
        let wire, handle, leaf, deviceKey, moveKey: Data
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    private func storeMove(_ reply: MoveReply, peer: Portable, movement: Movement) throws -> Snapshot {
        let op = movement.operation
        let binding = KeyedBinding(jid: peer.binding.jid, handle: reply.handle,
                                   cid: Data(SHA256.hash(data: reply.leaf)), ca: peer.binding.ca, path: peer.binding.path)
        let device = KeyedDevice(binding: binding, leaf: reply.leaf, spki: op.spki, privateKey: op.signingKey,
                                 deviceKey: reply.deviceKey, relayBundle: peer.relayBundle)
        try device.validate()
        guard !reply.wire.isEmpty, reply.moveKey.count == 32, reply.handle != peer.binding.handle else {
            throw KeyedStorageError.unavailable
        }
        var saved = movement
        saved.moved = reply.wire
        saved.successor = Portable(revision: UUID(), binding: binding, moveKey: reply.moveKey,
                                   relayBundle: peer.relayBundle, eligible: true)
        let proving = Local(revision: UUID(), phase: .proving, device: device, peerID: peer.revision,
                            retiring: nil, movement: saved)
        try self.save(proving, to: .device)
        let (reopened, original) = try self.load()
        guard reopened.revision == proving.revision, reopened.movement == saved, original == peer else {
            throw KeyedStorageError.unavailable
        }
        return self.snapshot(reopened, original)
    }

    typealias Exchange = (PhoneOperation, MoveMaterial, @escaping @Sendable () -> Bool) -> MoveReply?

    func runMove(_ expected: Snapshot, cancelled: @escaping @Sendable () -> Bool,
                 exchange: Exchange) throws -> Snapshot {
        try KeyedConnection.withMoveReservation {
            let id = UUID()
            guard !cancelled() else { throw KeyedStorageError.unavailable }
            let (prepared, peer, move) = try Self.guardLock.withLock { gate in
                guard gate.attempt == nil, !gate.fenced.contains(expected.revision) else {
                    throw KeyedStorageError.unavailable
                }
                let prepared = try self.prepareMove(expected)
                gate.attempt = id
                return prepared
            }
            defer { Self.guardLock.withLock { $0.attempt = nil } }
            let material = MoveMaterial(binding: peer.binding, moveKey: peer.moveKey, relayBundle: peer.relayBundle)
            let current: @Sendable () -> Bool = {
                guard !cancelled() else { return false }
                return Self.guardLock.withLock { gate in
                    let now = self.now()
                    return gate.attempt == id && move.fresh(now) && peer.binding.accepts(peer.relayBundle, now: now)
                        && (try? self.checkMove(prepared.revision, peer, move)) != nil
                }
            }
            guard current(), let reply = exchange(move.operation, material, current) else {
                throw KeyedStorageError.unavailable
            }
            // Cancellation may withhold publication, never persistence of MOVED.
            let result = try Self.guardLock.withLock { gate in
                guard gate.attempt == id else { throw KeyedStorageError.unavailable }
                try self.checkMove(prepared.revision, peer, move)
                return try self.storeMove(reply, peer: peer, movement: move)
            }
            guard !cancelled() else { throw KeyedStorageError.unavailable }
            return result
        }
    }

    func move(_ expected: Snapshot, cancelled: @escaping @Sendable () -> Bool) throws -> Snapshot {
        try self.runMove(expected, cancelled: cancelled) { operation, material, current in
            let binding = material.binding
            let route: ConnectionProof.Route
            switch binding.path {
            case .direct(let addresses, let port): route = .direct(addresses, port)
            case .relay(let origin):
                guard let bundle = material.relayBundle else { return nil }
                route = .relay(binding.jid, origin, bundle)
            }
            guard let reply = operation.resume(jid: binding.jid, ca: binding.ca, predecessor: binding.handle,
                                               moveKey: material.moveKey, route: route, current: current) else { return nil }
            return MoveReply(wire: reply.wire, handle: reply.handle, leaf: reply.leaf,
                             deviceKey: reply.deviceKey, moveKey: reply.moveKey)
        }
    }
}
