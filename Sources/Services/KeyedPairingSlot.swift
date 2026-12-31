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
    enum Action { case approve, mismatch, abandon, trafficOK, revoked, remove }
    struct Snapshot: Sendable, Equatable {
        let phase: Phase
        fileprivate let revision: UUID
        let binding: KeyedBinding?
        let leaf: Data?
        let spki: Data?
        fileprivate let parentDigest: Data?
        fileprivate let routeDigest: Data?
        let pairedAt: Date?

        var snapshotRevision: UUID { self.revision }
    }

    private struct Local: Codable {
        let revision: UUID
        let phase: Phase
        let device: KeyedDevice?
        let peerID: UUID?
        let retiring: KeyedBinding?
        var ownerRemovalHandle: Data? = nil
        var movement: Movement? = nil
        var pairedAt: Date? = nil
        /// Whether the steps a new pairing brings are still to run for this one. Nil in a slot approved
        /// before this was kept, and in one that a move brought here.
        var newPairingOwed: Bool? = nil
    }

    private struct Portable: Codable, Equatable, CustomReflectable {
        let revision: UUID
        let binding: KeyedBinding
        let moveKey: Data
        let relayBundle: Data?
        var eligible: Bool
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    // Per-store serialization: Keychain I/O runs on a serial queue, while
    // stateLock guards only brief in-memory reads/mutations. Lock order is
    // strictly stateLock -> registryLock (never the reverse).
    private final class SlotCoordinator: @unchecked Sendable {
        struct Gate {
            var fenced = Set<UUID>()
            var attempt: UUID?
            var discarding = Set<UUID>()
            var currentRevision: UUID?
        }

        private final class WeakBox: @unchecked Sendable {
            weak var value: SlotCoordinator?
            init(_ value: SlotCoordinator) { self.value = value }
        }

        private struct Registry: @unchecked Sendable {
            var entries: [String: WeakBox] = [:]
            var pinned: [String: SlotCoordinator] = [:]
        }

        private static let registryLock = OSAllocatedUnfairLock(initialState: Registry())

        let gateID: String
        private let queue = DispatchQueue(label: "app.solstone.swift.keyed-slot")
        private let stateLock = OSAllocatedUnfairLock(initialState: Gate())

        private init(gateID: String) {
            self.gateID = gateID
        }

        static func coordinator(for gateID: String) -> SlotCoordinator {
            Self.registryLock.withLock { registry in
                if let existing = registry.pinned[gateID] ?? registry.entries[gateID]?.value {
                    return existing
                }
                registry.entries = registry.entries.filter { $0.value.value != nil }
                let created = SlotCoordinator(gateID: gateID)
                registry.entries[gateID] = WeakBox(created)
                return created
            }
        }

        static func isPinned(gateID: String) -> Bool {
            Self.registryLock.withLock { $0.pinned[gateID] != nil }
        }

        func sync<T>(_ body: () throws -> T) rethrows -> T {
            try self.queue.sync(execute: body)
        }

        func withGate<T: Sendable>(_ body: @Sendable (Gate) -> T) -> T {
            self.stateLock.withLock { body($0) }
        }

        @discardableResult
        func updateGate<T: Sendable>(_ body: @Sendable (inout Gate) -> T) -> T {
            let (result, released) = self.stateLock.withLock { gate -> (T, SlotCoordinator?) in
                let value = body(&gate)
                let needsPin = !gate.fenced.isEmpty || !gate.discarding.isEmpty || gate.attempt != nil
                let id = self.gateID
                let dropped: SlotCoordinator? = Self.registryLock.withLock { registry in
                    if needsPin {
                        registry.pinned[id] = self
                        return nil
                    }
                    if registry.pinned[id] === self {
                        return registry.pinned.removeValue(forKey: id)
                    }
                    return nil
                }
                return (value, dropped)
            }
            withExtendedLifetime(released) {}
            return result
        }
    }

    // Sentinel returned when neither Keychain item exists; never persisted.
    private static let emptyRevision = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private let items: any KeyedItems
    private let coordinator: SlotCoordinator
    private let now: @Sendable () -> UInt64

    init(items: any KeyedItems, now: @escaping @Sendable () -> UInt64 = {
        UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)) ?? .max
    }) {
        self.items = items
        self.coordinator = SlotCoordinator.coordinator(for: items.gateID)
        self.now = now
    }

    static func isCoordinatorPinned(forGateID gateID: String) -> Bool {
        SlotCoordinator.isPinned(gateID: gateID)
    }

    func isRevisionActive(_ snapshot: Snapshot) -> Bool {
        self.isRevisionActive(snapshot.revision)
    }

    func isRevisionActive(_ revision: UUID) -> Bool {
        self.coordinator.withGate { gate in
            gate.attempt == nil && gate.currentRevision == revision
                && !gate.fenced.contains(revision)
                && !gate.discarding.contains(revision)
        }
    }

    private func currentPairedAt() -> Date? {
        let timestamp = self.now()
        return timestamp == .max ? nil : Date(timeIntervalSince1970: TimeInterval(timestamp))
    }

    func storedPairingProjection(from snapshot: Snapshot) -> StoredPairing? {
        let phase: KeyedPairingPhase
        switch snapshot.phase {
        case .approved: phase = .approved
        case .confirmed: phase = .confirmed
        case .proving: phase = .proving
        default: return nil
        }
        guard let binding = snapshot.binding, let leaf = snapshot.leaf else { return nil }
        let clientCertPEM = CertChain.encodePEM(label: "CERTIFICATE", der: leaf)
        let caChainPEM = CertChain.encodePEM(label: "CERTIFICATE", der: binding.ca)
        let fingerprint = binding.cid.map { String(format: "%02x", $0) }.joined()
        let localEndpoints: [LocalEndpoint]
        let relayEndpoint: String
        let isRelay: Bool
        switch binding.path {
        case .direct(let addresses, let port):
            localEndpoints = addresses.map { LocalEndpoint(host: $0, port: Int(port), scope: "") }
            relayEndpoint = ""
            isRelay = false
        case .relay(let origin):
            localEndpoints = []
            relayEndpoint = origin
            isRelay = true
        }
        return StoredPairing(
            instanceID: binding.jid,
            homeLabel: "",
            relayEndpoint: relayEndpoint,
            fingerprint: fingerprint,
            clientCertPEM: clientCertPEM,
            clientKeyPEM: "",
            caChainPEM: caChainPEM,
            relayEnrollment: .unavailable,
            localEndpoints: localEndpoints,
            pairedAt: snapshot.pairedAt ?? Date(timeIntervalSince1970: 0),
            keyed: KeyedPairingInfo(
                handle: binding.handle,
                revision: snapshot.revision,
                phase: phase,
                isRelay: isRelay
            )
        )
    }

    func isRouteAccepted(_ binding: KeyedBinding, bundle: Data?) -> Bool {
        binding.accepts(bundle, now: self.now())
    }

    private func encode<T: Encodable>(_ record: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        guard data.count <= 1024 * 1024 else { throw KeyedStorageError.unavailable }
        return data
    }

    private func saveLocal(_ record: Local, creating: Bool = false) throws {
        let data = try self.encode(record)
        do {
            try self.items.write(data, to: .device, creating: creating)
        } catch {
            self.coordinator.updateGate { $0.currentRevision = nil }
            throw error
        }
        self.coordinator.updateGate { $0.currentRevision = record.revision }
    }

    private func savePortable(_ record: Portable, creating: Bool = false) throws {
        let data = try self.encode(record)
        do {
            try self.items.write(data, to: .portable, creating: creating)
        } catch {
            self.coordinator.updateGate { $0.currentRevision = nil }
            throw error
        }
    }

    private func removePortable() throws {
        do {
            try self.items.removePortable()
        } catch {
            self.coordinator.updateGate { $0.currentRevision = nil }
            throw error
        }
    }

    private func read<T: Decodable>(_ item: KeyedItem, as type: T.Type) throws -> T? {
        guard let data = try self.items.read(item) else { return nil }
        guard data.count <= 1024 * 1024 else { throw KeyedStorageError.unavailable }
        return try PropertyListDecoder().decode(type, from: data)
    }

    private func publish(
        _ phase: Phase, _ device: KeyedDevice?, peerID: UUID? = nil,
        retiring: KeyedBinding? = nil, creating: Bool = false, revision: UUID = UUID(),
        pairedAt: Date? = nil, newPairingOwed: Bool? = nil
    ) throws -> Local {
        let local = Local(revision: revision, phase: phase, device: device, peerID: peerID, retiring: retiring,
                          pairedAt: pairedAt, newPairingOwed: newPairingOwed)
        try self.saveLocal(local, creating: creating)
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
            try self.removePortable()
        }
        let vacant = try self.publish(.vacant, nil)
        self.coordinator.updateGate { gate in
            gate.fenced.formIntersection([vacant.revision])
            gate.discarding.formIntersection([vacant.revision])
        }
        return vacant
    }

    private func load() throws -> (Local, Portable?) {
        let loaded: (Local, Portable?)
        do {
            loaded = try self.loadFromStore()
        } catch {
            self.coordinator.updateGate { $0.currentRevision = nil }
            throw error
        }
        let revision = loaded.0.revision
        self.coordinator.updateGate { gate in
            gate.fenced.formIntersection([revision])
            gate.discarding.formIntersection([revision])
            gate.currentRevision = revision
        }
        return loaded
    }

    private func loadFromStore() throws -> (Local, Portable?) {
        let local = try self.read(.device, as: Local.self)
        var portable = try self.read(.portable, as: Portable.self)
        if let portable {
            try portable.binding.validate(allowUnusableRelay: local == nil)
            guard portable.revision != Self.emptyRevision, portable.moveKey.count == 32 else {
                throw KeyedStorageError.unavailable
            }
        }
        guard let local else {
            guard let portable else {
                return (Local(revision: Self.emptyRevision, phase: .vacant, device: nil, peerID: nil, retiring: nil), nil)
            }
            let phase: Phase
            if !portable.eligible { phase = .recovery }
            else if portable.binding.accepts(portable.relayBundle, now: self.now()) { phase = .restored }
            else { phase = .needsRoute }
            return (Local(revision: portable.revision, phase: phase, device: nil, peerID: portable.revision, retiring: nil), portable)
        }
        guard local.revision != Self.emptyRevision else { throw KeyedStorageError.unavailable }
        if let movement = local.movement {
            return try self.reopen(local, portable, movement)
        }
        // Owner removal must also retire the confirmation and push key before
        // publishing vacancy. Only the credential store can complete that work.
        guard local.ownerRemovalHandle == nil else { throw KeyedStorageError.unavailable }
        if local.phase == .retiring { return (try self.finishRemoval(local, peer: portable), nil) }
        guard local.retiring == nil else { throw KeyedStorageError.unavailable }
        if local.phase == .vacant && local.device == nil && local.peerID == nil && portable == nil { return (local, nil) }
        guard let device = local.device, [.unconfirmed, .approved, .confirmed].contains(local.phase) else {
            throw KeyedStorageError.unavailable
        }
        try device.validate()
        guard var peer = portable else {
            guard local.phase == .unconfirmed else { throw KeyedStorageError.unavailable }
            return (Local(revision: local.revision, phase: .incomplete, device: device, peerID: nil, retiring: nil, pairedAt: local.pairedAt), nil)
        }
        guard local.peerID == peer.revision, device.binding == peer.binding,
              peer.relayBundle == nil || device.relayBundle == peer.relayBundle,
              !peer.eligible || local.phase == .confirmed else {
            throw KeyedStorageError.unavailable
        }
        if local.phase == .confirmed && !peer.eligible {
            peer.eligible = true
            try self.savePortable(peer)
            portable = peer
        }
        return (local, portable)
    }

    private func snapshot(_ local: Local, _ portable: Portable?) -> Snapshot {
        let restored = [.restored, .moving].contains(local.phase) ? portable : nil
        return Snapshot(phase: local.phase, revision: local.revision, binding: local.device?.binding ?? portable?.binding,
                 leaf: local.device?.leaf, spki: local.device?.spki,
                 parentDigest: restored.map { Data(SHA256.hash(data: $0.moveKey)) },
                 routeDigest: restored?.relayBundle.map { Data(SHA256.hash(data: $0)) },
                 pairedAt: local.pairedAt)
    }

    private func guarded<T: Sendable>(
        _ expected: Snapshot? = nil, revoking: Bool = false,
        _ body: (Local, Portable?) throws -> T
    ) throws -> T {
        do {
            return try self.coordinator.sync {
                if revoking, let expected {
                    self.coordinator.updateGate { $0.fenced.insert(expected.revision) }
                }
                guard self.coordinator.withGate({ $0.attempt == nil }) else {
                    throw KeyedStorageError.unavailable
                }
                let (local, portable) = try self.load()
                if self.coordinator.withGate({ $0.discarding.contains(local.revision) }) {
                    _ = try self.discard(local, portable)
                    self.coordinator.updateGate { $0.discarding.remove(local.revision) }
                    throw KeyedStorageError.unavailable
                }
                if let expected, expected != self.snapshot(local, portable) {
                    throw KeyedStorageError.unavailable
                }
                guard revoking || self.coordinator.withGate({ !$0.fenced.contains(local.revision) }) else {
                    throw KeyedStorageError.unavailable
                }
                let result = try body(local, portable)
                if revoking {
                    self.coordinator.updateGate { $0.fenced.remove(local.revision) }
                }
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
        _ device: KeyedDevice, moveKey: Data, revision: UUID, creatingDevice: Bool
    ) throws -> Snapshot {
        guard moveKey.count == 32 else { throw KeyedStorageError.unavailable }
        try device.validate()
        guard device.binding.accepts(device.relayBundle, now: self.now()) else {
            throw KeyedStorageError.unavailable
        }
        let portable = Portable(revision: UUID(), binding: device.binding, moveKey: moveKey,
                                relayBundle: device.relayBundle, eligible: false)
        let staged = try self.publish(.unconfirmed, device, peerID: portable.revision,
                                      creating: creatingDevice, revision: revision,
                                      pairedAt: self.currentPairedAt())
        try self.savePortable(portable, creating: true)
        return self.snapshot(staged, portable)
    }

    func stage(_ device: KeyedDevice, moveKey: Data, replacing vacancy: Snapshot) throws -> Snapshot {
        try self.guarded(vacancy) { local, _ in
            guard local.phase == .vacant else { throw KeyedStorageError.unavailable }
            return try self.writeStage(device, moveKey: moveKey, revision: UUID(),
                                       creatingDevice: local.revision == Self.emptyRevision)
        }
    }

    typealias Save = @Sendable (KeyedDevice, Data) -> Bool

    // Reserve across scenes without holding the slot queue across a dial.
    func issue(
        replacing vacancy: Snapshot, cancelled: @escaping @Sendable () -> Bool,
        run: (@escaping Save) -> EnrollmentResult
    ) throws -> Snapshot {
        let id = UUID()
        guard !cancelled(), vacancy.phase == .vacant else { throw KeyedStorageError.unavailable }
        try self.coordinator.sync {
            guard self.coordinator.withGate({ $0.attempt == nil && !$0.fenced.contains(vacancy.revision) }) else {
                throw KeyedStorageError.unavailable
            }
            let (local, portable) = try self.load()
            guard self.snapshot(local, portable) == vacancy else { throw KeyedStorageError.unavailable }
            self.coordinator.updateGate { $0.attempt = id }
        }
        defer {
            self.coordinator.updateGate { if $0.attempt == id { $0.attempt = nil } }
        }
        let saved = OSAllocatedUnfairLock<Snapshot?>(initialState: nil)
        let used = OSAllocatedUnfairLock(initialState: false)
        let result = run { device, moveKey in
            guard !cancelled(), used.withLock({ flag in
                defer { flag = true }
                return !flag
            }) else { return false }
            do {
                let staged = try self.coordinator.sync {
                    guard self.coordinator.withGate({ $0.attempt == id }) else {
                        throw KeyedStorageError.unavailable
                    }
                    let (previous, portable) = try self.load()
                    guard self.snapshot(previous, portable) == vacancy else {
                        throw KeyedStorageError.unavailable
                    }
                    return try self.writeStage(device, moveKey: moveKey, revision: id,
                                               creatingDevice: previous.revision == Self.emptyRevision)
                }
                saved.withLock { $0 = staged }
                return !cancelled()
            } catch { return false }
        }
        let ready = saved.withLock { $0 }
        let committed = try self.coordinator.sync { () throws -> Snapshot in
            defer {
                self.coordinator.updateGate { if $0.attempt == id { $0.attempt = nil } }
            }
            if result == .notAttempted {
                self.coordinator.updateGate { $0.discarding.insert(id) }
                let (local, peer) = try self.load()
                if local.revision == id { _ = try self.discard(local, peer) }
                self.coordinator.updateGate { $0.discarding.remove(id) }
                throw KeyedStorageError.unavailable
            }
            guard let ready, ready.revision == id, ready.phase == .unconfirmed else {
                throw KeyedStorageError.unavailable
            }
            self.coordinator.updateGate { $0.currentRevision = ready.revision }
            return ready
        }
        guard !cancelled() else { throw KeyedStorageError.unavailable }
        return committed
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

    // Keep only the public binding on disk. The live session and in-memory
    // certificate can still send the authenticated self-removal request.
    func beginOwnerRemoval(handle: Data) throws {
        try self.coordinator.sync {
            guard self.coordinator.withGate({ $0.attempt == nil }) else { throw KeyedStorageError.unavailable }
            let (local, peer) = try self.load()
            guard local.device?.binding.handle == handle,
                  [.approved, .confirmed, .proving].contains(local.phase) else {
                throw KeyedStorageError.unavailable
            }
            // A phone still proving its move has the previous portable binding.
            let retiring = local.phase == .proving ? peer?.binding : local.device?.binding
            let intent = Local(revision: UUID(), phase: .retiring, device: nil,
                               peerID: peer?.revision, retiring: retiring, ownerRemovalHandle: handle)
            try self.saveLocal(intent, creating: false)
        }
    }

    @discardableResult
    func finishOwnerRemoval(handle: Data? = nil, cleanup: () throws -> Void) throws -> Bool {
        try self.coordinator.sync {
            guard let local = try self.read(.device, as: Local.self),
                  let pending = local.ownerRemovalHandle else {
                if handle != nil { throw KeyedStorageError.unavailable }
                return false
            }
            guard handle == nil || handle == pending, pending.count == 16,
                  local.phase == .retiring, let binding = local.retiring else {
                throw KeyedStorageError.unavailable
            }
            let peer = try self.read(.portable, as: Portable.self)
            if let peer {
                guard local.peerID == peer.revision, peer.binding == binding else {
                    throw KeyedStorageError.unavailable
                }
            }
            try cleanup()
            _ = try self.finishRemoval(local, peer: peer)
            return true
        }
    }

    private func removeLoaded(_ local: Local, _ peer: Portable?) throws -> Local {
        switch local.phase {
        case .restored, .needsRoute, .recovery:
            try self.removePortable()
            self.coordinator.updateGate { gate in
                gate.fenced.formIntersection([Self.emptyRevision])
                gate.discarding.formIntersection([Self.emptyRevision])
                gate.currentRevision = Self.emptyRevision
            }
            return Local(revision: Self.emptyRevision, phase: .vacant, device: nil, peerID: nil, retiring: nil)
        case .moving, .proving:
            let intent = try self.publish(.retiring, nil, peerID: peer?.revision, retiring: peer?.binding)
            return try self.finishRemoval(intent, peer: peer)
        case .unconfirmed, .incomplete, .approved, .confirmed:
            let intent = try self.publish(.retiring, nil, peerID: peer?.revision, retiring: local.device?.binding)
            return try self.finishRemoval(intent, peer: peer)
        default:
            throw KeyedStorageError.unavailable
        }
    }

    /// Removes the slot's stored pairing if it matches `handle`, running inside a single
    /// `coordinator.sync` block with revoking semantics (does not reject already-fenced
    /// revisions so retry after a transient Keychain failure succeeds). No-op if `.vacant`.
    func removeMatchingHandle(_ handle: Data) throws {
        do {
            try self.coordinator.sync {
                guard self.coordinator.withGate({ $0.attempt == nil }) else {
                    throw KeyedStorageError.unavailable
                }
                let local: Local
                let peer: Portable?
                do {
                    (local, peer) = try self.loadFromStore()
                } catch {
                    self.coordinator.updateGate { $0.currentRevision = nil }
                    throw error
                }
                if local.phase == .vacant {
                    self.coordinator.updateGate { gate in
                        gate.fenced.formIntersection([local.revision])
                        gate.discarding.formIntersection([local.revision])
                        gate.currentRevision = local.revision
                    }
                    return
                }
                let matches = local.device?.binding.handle == handle || peer?.binding.handle == handle
                guard matches else {
                    throw KeyedStorageError.unavailable
                }
                self.coordinator.updateGate { $0.fenced.insert(local.revision) }
                _ = try self.removeLoaded(local, peer)
                self.coordinator.updateGate { $0.fenced.remove(local.revision) }
            }
        } catch {
            throw KeyedStorageError.unavailable
        }
    }

    func change(_ expected: Snapshot, _ action: Action) throws -> Snapshot {
        let revoking: Bool
        switch action {
        case .revoked: revoking = [.approved, .confirmed, .proving].contains(expected.phase)
        case .abandon: revoking = [.incomplete, .unconfirmed, .approved].contains(expected.phase)
        case .mismatch: revoking = expected.phase == .unconfirmed
        case .remove: revoking = expected.phase != .vacant && expected.phase != .retiring && expected.phase != .promoting
        default: revoking = false
        }
        return try self.guarded(expected, revoking: revoking) { local, peer in
            switch (local.phase, action) {
            case (.unconfirmed, .approve):
                return try self.snapshot(self.publish(.approved, local.device, peerID: local.peerID,
                                                      pairedAt: local.pairedAt, newPairingOwed: true), peer)
            case (.proving, .trafficOK):
                guard let movement = local.movement else { throw KeyedStorageError.unavailable }
                let intent = Local(revision: UUID(), phase: .promoting, device: local.device,
                                   peerID: local.peerID, retiring: nil, movement: movement, pairedAt: local.pairedAt)
                try self.saveLocal(intent)
                let (confirmed, portable) = try self.reopen(intent, peer, movement)
                return self.snapshot(confirmed, portable)
            case (.proving, .revoked):
                // Until promotion the portable item still names the predecessor.
                return try self.snapshot(self.removeLoaded(local, peer), nil)
            case (.approved, .trafficOK):
                guard var peer else { throw KeyedStorageError.unavailable }
                let confirmed = try self.publish(.confirmed, local.device, peerID: local.peerID,
                                                 pairedAt: local.pairedAt, newPairingOwed: local.newPairingOwed)
                if !peer.eligible {
                    peer.eligible = true
                    try self.savePortable(peer)
                }
                return self.snapshot(confirmed, peer)
            case (.unconfirmed, .mismatch), (.incomplete, .abandon), (.unconfirmed, .abandon),
                 (.approved, .abandon), (.approved, .revoked), (.confirmed, .revoked):
                return try self.snapshot(self.removeLoaded(local, peer), nil)
            case (_, .remove) where revoking:
                return try self.snapshot(self.removeLoaded(local, peer), nil)
            default: throw KeyedStorageError.unavailable
            }
        }
    }

    /// Whether the steps a new pairing brings are still to run. Nil when the slot doesn't say.
    func owesNewPairingSteps(handle: Data) throws -> Bool? {
        try self.guarded { local, _ in
            guard local.device?.binding.handle == handle else { throw KeyedStorageError.unavailable }
            return local.newPairingOwed
        }
    }

    /// Records that they ran. The pairing itself is unchanged, so its revision is too.
    func finishNewPairingSteps(handle: Data) throws {
        try self.guarded { local, _ in
            guard local.device?.binding.handle == handle else { throw KeyedStorageError.unavailable }
            guard local.newPairingOwed != false, [.approved, .confirmed].contains(local.phase) else { return }
            var finished = local
            finished.newPairingOwed = false
            do {
                try self.saveLocal(finished)
            } catch {
                // Only the note failed to save. The pairing stands, so it goes on sending.
                _ = try? self.load()
                throw error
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
              next.revision != Self.emptyRevision,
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
        if previous { try self.savePortable(next) }
        return (try self.publish(.confirmed, device, peerID: next.revision, pairedAt: local.pairedAt), next)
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
                             retiring: nil, movement: move, pairedAt: local.pairedAt)
        try self.saveLocal(prepared, creating: local.phase == .restored)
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
                            retiring: nil, movement: saved, pairedAt: self.currentPairedAt())
        try self.saveLocal(proving)
        return self.snapshot(proving, peer)
    }

    struct RevokedMove: Error {
        let target: Snapshot
    }

    typealias Exchange = (PhoneOperation, MoveMaterial, @escaping @Sendable () -> Bool) throws -> MoveReply?

    func runMove(_ expected: Snapshot, cancelled: @escaping @Sendable () -> Bool,
                 exchange: Exchange) throws -> Snapshot {
        try KeyedConnection.withMoveReservation {
            let id = UUID()
            guard !cancelled() else { throw KeyedStorageError.unavailable }
            let (prepared, peer, move) = try self.coordinator.sync {
                guard self.coordinator.withGate({ $0.attempt == nil && !$0.fenced.contains(expected.revision) }) else {
                    throw KeyedStorageError.unavailable
                }
                let prepared = try self.prepareMove(expected)
                self.coordinator.updateGate { $0.attempt = id }
                return prepared
            }
            defer {
                self.coordinator.updateGate { if $0.attempt == id { $0.attempt = nil } }
            }
            let material = MoveMaterial(binding: peer.binding, moveKey: peer.moveKey, relayBundle: peer.relayBundle)
            let current: @Sendable () -> Bool = {
                guard !cancelled(), self.coordinator.withGate({ $0.attempt == id }) else { return false }
                let now = self.now()
                return move.fresh(now) && peer.binding.accepts(peer.relayBundle, now: now)
            }
            guard current() else { throw KeyedStorageError.unavailable }
            let reply: MoveReply
            do {
                guard let moved = try exchange(move.operation, material, current) else {
                    throw KeyedStorageError.unavailable
                }
                reply = moved
            } catch PhoneMoveError.revoked {
                // A refusal may offer the owner a choice only for this exact pending move.
                let target = try self.coordinator.sync {
                    guard current() else { throw KeyedStorageError.unavailable }
                    try self.checkMove(prepared.revision, peer, move)
                    return self.snapshot(prepared, peer)
                }
                throw RevokedMove(target: target)
            }
            // Cancellation may withhold publication, never persistence of MOVED.
            let result = try self.coordinator.sync { () throws -> Snapshot in
                defer {
                    self.coordinator.updateGate { if $0.attempt == id { $0.attempt = nil } }
                }
                guard self.coordinator.withGate({ $0.attempt == id }) else { throw KeyedStorageError.unavailable }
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
            guard let reply = try operation.resume(jid: binding.jid, ca: binding.ca, predecessor: binding.handle,
                                               moveKey: material.moveKey, route: route, current: current) else { return nil }
            return MoveReply(wire: reply.wire, handle: reply.handle, leaf: reply.leaf,
                             deviceKey: reply.deviceKey, moveKey: reply.moveKey)
        }
    }
}
