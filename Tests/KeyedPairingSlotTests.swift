// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import Security
import XCTest
import os
@testable import solstone_swift

private final class SlotItems: KeyedItems {
    struct Storage {
        var rows: [KeyedItem: Data] = [:]
        var readsFail = false
        var dropPeerOnUpdate = false
        var beforeFailure: Int?
    }
    let state = OSAllocatedUnfairLock(initialState: Storage())

    func read(_ item: KeyedItem) throws -> Data? {
        try state.withLock {
            if item == .device && $0.readsFail { throw KeyedStorageError.unavailable }
            return $0.rows[item]
        }
    }
    private func set(_ item: KeyedItem, _ data: Data?) throws {
        try state.withLock {
            if let count = $0.beforeFailure {
                if count == 0 { throw KeyedStorageError.unavailable }
                $0.beforeFailure = count - 1
            }
            $0.rows[item] = data
        }
    }
    func write(_ data: Data, to item: KeyedItem, creating: Bool = false) throws {
        try state.withLock {
            if item == .portable, $0.dropPeerOnUpdate { $0.rows[item] = nil }
            guard ($0.rows[item] == nil) == creating else { throw KeyedStorageError.unavailable }
        }
        try set(item, data)
    }
    func removePortable() throws { try set(.portable, nil) }
    func fail(after count: Int?) { state.withLock { $0.beforeFailure = count } }
}

final class KeyedPairingSlotTests: XCTestCase {
    private let moveKey = Data(repeating: 44, count: 32)

    private func device(relay: Bool = false) -> KeyedDevice {
        let leaf = Data([1, 2, 3])
        let binding = KeyedBinding(
            jid: "ba0305ce-1729-8fe9-8f35-9129d3342be6", handle: Data(repeating: 21, count: 16),
            cid: Data(SHA256.hash(data: leaf)), ca: Data([7, 8]),
            path: relay ? .relay("https://link.solstone.app") : .direct(["10.1.1.1"], 7657)
        )
        return KeyedDevice(binding: binding, leaf: leaf, spki: Data([3]),
            privateKey: Data(repeating: 66, count: 64), deviceKey: Data(repeating: 88, count: 32),
            relayBundle: relay ? Data(repeating: 32, count: 50) : nil)
    }

    private func stage(_ store: KeyedPairingSlot, relay: Bool = false) throws -> KeyedPairingSlot.Snapshot {
        try store.stage(self.device(relay: relay), moveKey: self.moveKey, replacing: store.current())
    }

    func testLostProofAndStaleDecisions() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let vacant = try slot.current()
        let old = try self.stage(slot)
        XCTAssertThrowsError(try slot.proof(old))
        _ = try slot.change(old, .mismatch)
        XCTAssertThrowsError(try slot.stage(self.device(), moveKey: self.moveKey, replacing: vacant))
        let next = try self.stage(slot)
        XCTAssertThrowsError(try slot.change(old, .approve))
        let approved = try slot.change(next, .approve)
        XCTAssertThrowsError(try slot.change(approved, .mismatch))
        let reopen = KeyedPairingSlot(items: items)
        XCTAssertEqual(try reopen.current().phase, .approved)
        XCTAssertEqual(try reopen.proof(approved).binding, self.device().binding)
        _ = try reopen.change(approved, .abandon)
        let successor = try slot.change(self.stage(slot), .approve)
        XCTAssertThrowsError(try slot.change(approved, .revoked))
        let active = try slot.change(successor, .trafficOK)
        XCTAssertThrowsError(try slot.change(active, .abandon))
        XCTAssertEqual(try slot.current().phase, .confirmed)
        XCTAssertThrowsError(try slot.moveKey(active))
    }

    func testRestoreRequiresPositiveAbsenceAndDirectRoute() throws {
        for relay in [false, true] {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let approved = try slot.change(self.stage(slot, relay: relay), .approve)
            let before = try XCTUnwrap(items.read(.portable))
            _ = try slot.change(approved, .trafficOK)
            let portable = try XCTUnwrap(items.read(.portable))
            let decoded = try PropertyListSerialization.propertyList(from: portable, format: nil)
            let fields = try XCTUnwrap(decoded as? [String: Any])
            XCTAssertEqual(Set(fields.keys), ["revision", "binding", "moveKey", "eligible"])
            let binding = try XCTUnwrap(fields["binding"] as? [String: Any])
            XCTAssertEqual(Set(binding.keys), ["jid", "handle", "cid", "ca", "path"])
            items.state.withLock { $0.readsFail = true }
            XCTAssertThrowsError(try slot.current())
            items.state.withLock {
                $0.readsFail = false
                $0.rows = [.portable: before]
            }
            let restored = KeyedPairingSlot(items: items)
            let pending = try restored.current()
            XCTAssertEqual(pending.phase, .recovery)
            XCTAssertThrowsError(try restored.moveKey(pending))
            try items.write(portable, to: .portable)
            let snapshot = try restored.current()
            XCTAssertEqual(snapshot.binding, self.device(relay: relay).binding)
            XCTAssertThrowsError(try restored.proof(snapshot))
            if relay {
                XCTAssertEqual(snapshot.phase, .needsRoute)
                XCTAssertThrowsError(try restored.moveKey(snapshot))
            } else {
                XCTAssertEqual(snapshot.phase, .restored)
                XCTAssertEqual(try restored.moveKey(snapshot), self.moveKey)
                items.state.withLock { $0.readsFail = true }
                XCTAssertThrowsError(try restored.moveKey(snapshot))
            }
        }
    }

    func testInterruptedPublishAndRetirement() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        _ = try slot.current()
        items.fail(after: 1)
        XCTAssertThrowsError(try self.stage(slot))
        let incomplete = try slot.current()
        XCTAssertEqual(incomplete.phase, .incomplete)
        items.fail(after: nil)
        let previous = try items.read(.device)
        XCTAssertThrowsError(try slot.change(incomplete, .approve))
        XCTAssertThrowsError(try slot.proof(incomplete))
        XCTAssertEqual(try items.read(.device), previous)
        _ = try slot.change(incomplete, .abandon)
        for checkpoint in 0...2 {
            let approved = try slot.change(self.stage(slot), .approve)
            items.fail(after: 1)
            XCTAssertThrowsError(try slot.change(approved, .trafficOK))
            XCTAssertThrowsError(try slot.current())
            items.fail(after: nil)
            let confirmed = try slot.current()
            XCTAssertEqual(confirmed.phase, .confirmed)
            items.fail(after: checkpoint)
            XCTAssertThrowsError(try slot.change(confirmed, .revoked))
            let reopen = KeyedPairingSlot(items: items)
            XCTAssertThrowsError(try reopen.proof(confirmed))
            items.fail(after: nil)
            if checkpoint == 0 {
                XCTAssertThrowsError(try reopen.current())
                _ = try reopen.change(confirmed, .revoked)
            }
            XCTAssertEqual(try reopen.current().phase, .vacant)
            XCTAssertNil(try items.read(.portable))
        }
    }

    func testFailedOwnerRemovalFencesOtherInstances() throws {
        for action in [KeyedPairingSlot.Action.mismatch, .abandon] {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let staged = try self.stage(slot)
            let old = action == .mismatch ? staged : try slot.change(staged, .approve)
            items.fail(after: 0)
            XCTAssertThrowsError(try slot.change(old, action))
            items.fail(after: nil)
            let second = KeyedPairingSlot(items: items)
            XCTAssertThrowsError(try second.current())
            XCTAssertThrowsError(try second.change(old, .approve))
            XCTAssertThrowsError(try second.proof(old))
            XCTAssertEqual(try second.change(old, action).phase, .vacant)
        }
    }

    func testRetirementKeepsAnUnrelatedPortableItem() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let staged = try self.stage(slot)
        items.fail(after: 1)
        XCTAssertThrowsError(try slot.change(staged, .mismatch))
        items.fail(after: nil)
        let other = SlotItems()
        _ = try self.stage(KeyedPairingSlot(items: other))
        let peer = try XCTUnwrap(other.read(.portable))
        try items.write(peer, to: .portable)
        XCTAssertThrowsError(try KeyedPairingSlot(items: items).current())
        XCTAssertEqual(try items.read(.portable), peer)
    }

    func testConfirmationCannotRecreatePortable() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let ready = try slot.change(self.stage(slot), .approve)
        items.state.withLock { $0.dropPeerOnUpdate = true }
        XCTAssertThrowsError(try slot.change(ready, .trafficOK))
        XCTAssertNil(try items.read(.portable))
        XCTAssertThrowsError(try slot.current())
    }

    func testWrongOrMissingPortableNeverRepairsConfirmed() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let approved = try slot.change(self.stage(slot), .approve)
        let current = try slot.change(approved, .trafficOK)
        let other = SlotItems()
        _ = try self.stage(KeyedPairingSlot(items: other), relay: true)
        try items.write(XCTUnwrap(other.read(.portable)), to: .portable)
        XCTAssertThrowsError(try slot.proof(current))
        try items.removePortable()
        XCTAssertThrowsError(try slot.current())
        XCTAssertNil(try items.read(.portable))
    }
}

extension KeyedPairingSlotTests {
    func testPrivateKeychainClassesAndIsolation() throws {
        let service = "app.solstone.swift.slot.test." + UUID().uuidString
        let prefix = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "solstoneTeamPrefix") as? String)
        let app = prefix + "app.solstone.swift"
        let push = prefix + "app.solstone.push"
        func query(_ group: String, _ account: String) -> [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccessGroup as String: group,
                kSecAttrAccount as String: account,
                kSecAttrService as String: service,
                kSecAttrSynchronizable as String: false,
            ]
        }
        defer {
            for group in [app, push] {
                for name in ["device", "portable"] {
                    SecItemDelete(query(group, name) as CFDictionary)
                }
            }
        }
        let sentinel = Data([7])
        var sibling = query(push, "portable")
        sibling[kSecValueData as String] = sentinel
        XCTAssertEqual(SecItemAdd(sibling as CFDictionary, nil), errSecSuccess)
        let slot = KeyedPairingSlot(items: try PrivateKeyedItems(service: service))
        let pending = try self.stage(slot)
        let approved = try slot.change(pending, .approve)
        let active = try slot.change(approved, .trafficOK)
        let reopened = KeyedPairingSlot(items: try PrivateKeyedItems(service: service))
        XCTAssertEqual(try reopened.proof(active).binding, self.device().binding)
        for (account, expected) in [("device", kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly),
                                    ("portable", kSecAttrAccessibleAfterFirstUnlock)] {
            var fetch = query(app, account)
            fetch[kSecReturnAttributes as String] = true
            var result: CFTypeRef?
            XCTAssertEqual(SecItemCopyMatching(fetch as CFDictionary, &result), errSecSuccess)
            let attrs = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(attrs[kSecAttrAccessible as String] as? String, expected as String)
            XCTAssertEqual(attrs[kSecAttrAccessGroup as String] as? String, app)
        }
        _ = try reopened.change(active, .revoked)
        var siblingRead = query(push, "portable")
        siblingRead[kSecReturnData as String] = true
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(siblingRead as CFDictionary, &result), errSecSuccess)
        XCTAssertEqual(result as? Data, sentinel)
    }
}
