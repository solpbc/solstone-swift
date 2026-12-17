// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneSPL
import os

// The native owner and every Rust callback follow the same guarded
// generation, including the revision change on first admission.
nonisolated final class KeyedAdmission: KeyedCustody, CustomReflectable {
    typealias Snapshot = KeyedPairingSlot.Snapshot

    private struct State {
        var expected: Snapshot
        let binding: KeyedBinding
        let relayBundle: Data?
        var admitted = false
        var admitting = false
        var stopped = false
        var removal: Snapshot?
    }

    let handle: Data
    private let slot: KeyedPairingSlot
    private let guardLock: OSAllocatedUnfairLock<State>
    private let opQueue = DispatchQueue(label: "app.solstone.swift.keyed-admission")

    var customMirror: Mirror { Mirror(self, children: [:]) }

    init(slot: KeyedPairingSlot, expected: Snapshot) throws {
        guard [.approved, .confirmed, .proving].contains(expected.phase),
              let handle = expected.binding?.handle else { throw KeyedStorageError.unavailable }
        let device = try slot.proof(expected)
        self.slot = slot
        self.handle = handle
        self.guardLock = OSAllocatedUnfairLock(initialState: State(
            expected: expected, binding: device.binding, relayBundle: device.relayBundle
        ))
    }

    func cancel() { self.guardLock.withLock { $0.stopped = true } }

    // Non-blocking in-memory check (no Keychain I/O or opQueue wait).
    func current() -> Bool {
        while true {
            let snap = self.guardLock.withLock { state in
                (state.stopped, state.admitting, state.expected, state.binding, state.relayBundle)
            }
            if snap.0 { return false }
            let routeOK = self.slot.isRouteAccepted(snap.3, bundle: snap.4)
            if snap.1 {
                if routeOK { return true }
                let latched = self.guardLock.withLock { state -> Bool in
                    guard state.expected == snap.2, state.admitting else { return false }
                    state.stopped = true
                    return true
                }
                if latched { return false }
                continue
            }
            if routeOK && self.slot.isRevisionActive(snap.2) { return true }
            let latched = self.guardLock.withLock { state -> Bool in
                guard state.expected == snap.2, !state.admitting else { return false }
                state.stopped = true
                return true
            }
            if latched { return false }
        }
    }

    func read() -> ConnectionProof? {
        self.opQueue.sync {
            let (stopped, expected) = self.guardLock.withLock { ($0.stopped, $0.expected) }
            guard !stopped else { return nil }
            let peer = try? self.slot.proof(expected)
            return self.guardLock.withLock { state -> ConnectionProof? in
                guard !state.stopped, let peer else {
                    state.stopped = true
                    return nil
                }
                let route: ConnectionProof.Route
                switch peer.binding.path {
                case .direct(let addresses, let port): route = .direct(addresses, port)
                case .relay(let origin):
                    guard let bundle = peer.relayBundle else {
                        state.stopped = true
                        return nil
                    }
                    route = .relay(peer.binding.jid, origin, bundle)
                }
                return ConnectionProof(handle: peer.binding.handle, device: peer.deviceKey, route: route)
            }
        }
    }

    func admitted() -> Bool {
        self.opQueue.sync {
            let initial = self.guardLock.withLock { state -> (Bool, Snapshot, KeyedBinding, Data?) in
                (state.stopped, state.expected, state.binding, state.relayBundle)
            }
            if initial.0 { return false }
            let (expected, binding, relayBundle) = (initial.1, initial.2, initial.3)
            let transitioning = expected.phase == .approved || expected.phase == .proving
            if transitioning {
                guard self.slot.isRouteAccepted(binding, bundle: relayBundle) else {
                    self.guardLock.withLock { $0.stopped = true }
                    return false
                }
                let started = self.guardLock.withLock { state -> Bool in
                    guard !state.stopped, state.expected == expected else { return false }
                    state.admitting = true
                    return true
                }
                guard started else { return false }
                let next: Snapshot
                do {
                    next = try self.slot.change(expected, .trafficOK)
                } catch {
                    self.guardLock.withLock { state in
                        state.admitting = false
                        state.stopped = true
                    }
                    return false
                }
                let active = self.slot.isRouteAccepted(binding, bundle: relayBundle)
                    && self.slot.isRevisionActive(next)
                return self.guardLock.withLock { state in
                    state.admitting = false
                    // Always record the persisted revision so a later revoked() targets it.
                    state.expected = next
                    guard !state.stopped, next.phase == .confirmed, active else {
                        state.stopped = true
                        return false
                    }
                    state.admitted = true
                    return true
                }
            }
            guard expected.phase == .confirmed, self.current() else {
                self.guardLock.withLock { $0.stopped = true }
                return false
            }
            return self.guardLock.withLock { state in
                guard !state.stopped else { return false }
                state.admitted = true
                return true
            }
        }
    }

    func confirmed() -> Snapshot? {
        let ready = self.guardLock.withLock { $0.admitted && !$0.stopped }
        guard ready, self.current() else { return nil }
        return self.guardLock.withLock { $0.admitted && !$0.stopped ? $0.expected : nil }
    }

    func revoked() {
        // Cancellation never suppresses a verified verdict. change
        // fences this exact revision if removal cannot be persisted.
        self.guardLock.withLock { $0.stopped = true }
        self.opQueue.sync {
            let target = self.guardLock.withLock { state -> Snapshot? in
                guard state.removal == nil else { return nil }
                return state.expected
            }
            guard let target else { return }
            let receipt = try? self.slot.change(target, .revoked)
            self.guardLock.withLock { state in
                if state.removal == nil { state.removal = receipt }
            }
        }
    }

    func completedCheck(closed: Bool) -> Bool {
        closed && self.confirmed() != nil
    }

    func removed() -> Bool {
        self.opQueue.sync {
            let receipt = self.guardLock.withLock { $0.removal }
            guard let receipt, receipt.phase == .vacant else { return false }
            return (try? self.slot.current()) == receipt
        }
    }
}
