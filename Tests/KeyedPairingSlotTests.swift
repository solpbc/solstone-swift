// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import Security
import SolstoneSPL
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

    private let origin = "https://link.solstone.app"
    private let expiry: UInt64 = 4_102_444_800

    // An unsigned test fixture exercises the shared routing decoder only.
    private func bundle(_ jid: String, signature: UInt8 = 0) -> Data {
        func encode(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
        }
        let id = "00000000-0000-7000-8000-000000000000"
        let header = #"{"alg":"EdDSA","typ":"JWT","kid":"\#(id)"}"#
        let claims = """
        {"ver":2,"scope":"session.dial","iss":"link.solstone.app","sub":"instance:\(jid)",
         "instance_id":"\(jid)","aud":"spl-relay","iat":1,"exp":\(expiry),"jti":"\(id)"}
        """
        let token = [encode(Data(header.utf8)), encode(Data(claims.utf8)), encode(Data(repeating: signature, count: 64))]
            .joined(separator: ".")
        var result = Data([2])
        for field in [origin, token] {
            withUnsafeBytes(of: UInt16(field.utf8.count).bigEndian) { result.append(contentsOf: $0) }
            result.append(contentsOf: field.utf8)
        }
        withUnsafeBytes(of: expiry.bigEndian) { result.append(contentsOf: $0) }
        return result
    }

    private func device(relay: Bool = false) -> KeyedDevice {
        let leaf = Data([1, 2, 3])
        let pem = CertlessTrustConstants.caPEM
        let jid = try! CertChain.journalID(ofCAChainPEM: pem)
        let ca = SecCertificateCopyData(try! CertChain.certificates(fromPEM: pem)[0]) as Data
        let binding = KeyedBinding(
            jid: jid, handle: Data(repeating: 21, count: 16),
            cid: Data(SHA256.hash(data: leaf)), ca: ca,
            path: relay ? .relay("https://link.solstone.app") : .direct(["10.1.1.1"], 7657)
        )
        return KeyedDevice(binding: binding, leaf: leaf, spki: Data([3]),
            privateKey: Data(repeating: 66, count: 64), deviceKey: Data(repeating: 88, count: 32),
            relayBundle: relay ? self.bundle(jid) : nil)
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
        XCTAssertThrowsError(try slot.moveMaterial(active))
    }

    func testRestoreRequiresPositiveAbsenceAndUsableRoute() throws {
        for relay in [false, true] {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let approved = try slot.change(self.stage(slot, relay: relay), .approve)
            let before = try XCTUnwrap(items.read(.portable))
            _ = try slot.change(approved, .trafficOK)
            let portable = try XCTUnwrap(items.read(.portable))
            let decoded = try PropertyListSerialization.propertyList(from: portable, format: nil)
            let fields = try XCTUnwrap(decoded as? [String: Any])
            var keys: Set<String> = ["revision", "binding", "moveKey", "eligible"]
            if relay { keys.insert("relayBundle") }
            XCTAssertEqual(Set(fields.keys), keys)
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
            XCTAssertThrowsError(try restored.moveMaterial(pending))
            try items.write(portable, to: .portable)
            let snapshot = try restored.current()
            XCTAssertEqual(snapshot.binding, self.device(relay: relay).binding)
            XCTAssertThrowsError(try restored.proof(snapshot))
            XCTAssertEqual(snapshot.phase, .restored)
            let material = try restored.moveMaterial(snapshot)
            XCTAssertEqual(material.binding, snapshot.binding)
            XCTAssertEqual(material.moveKey, self.moveKey)
            XCTAssertEqual(material.relayBundle, self.device(relay: relay).relayBundle)
            items.state.withLock { $0.readsFail = true }
            XCTAssertThrowsError(try restored.moveMaterial(snapshot))
        }
    }

    func testRestoreRefusesChangedExpiredOrMissingRelay() throws {
        let items = SlotItems()
        let clock = OSAllocatedUnfairLock(initialState: self.expiry - 1)
        let slot = KeyedPairingSlot(items: items, now: { clock.withLock { $0 } })
        let approved = try slot.change(self.stage(slot, relay: true), .approve)
        _ = try slot.change(approved, .trafficOK)
        items.state.withLock { $0.rows[.device] = nil }
        let restored = try slot.current()
        XCTAssertNotNil(try slot.moveMaterial(restored).relayBundle)
        clock.withLock { $0 += 1 }
        XCTAssertThrowsError(try slot.moveMaterial(restored))
        XCTAssertEqual(try slot.current().phase, .needsRoute)
        clock.withLock { $0 -= 1 }

        let saved = try XCTUnwrap(items.read(.portable))
        let decoded = try PropertyListSerialization.propertyList(from: saved, format: nil)
        let fields = try XCTUnwrap(decoded as? [String: Any])
        for damage in ["missing", "truncated", "origin", "http", "CA", "claims"] {
            var record = fields
            var binding = try XCTUnwrap(fields["binding"] as? [String: Any])
            switch damage {
            case "missing": record.removeValue(forKey: "relayBundle")
            case "truncated": record["relayBundle"] = Data([2])
            case "origin": binding["path"] = ["relay": ["_0": "https://example.org"]]
            case "http": binding["path"] = ["relay": ["_0": "http://link.solstone.app"]]
            case "CA": binding["ca"] = Data([1])
            default: record["relayBundle"] = self.bundle("ba0305ce-1729-8fe9-8f35-9129d3342be6")
            }
            record["binding"] = binding
            let changed = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
            try items.write(changed, to: .portable)
            XCTAssertEqual(try slot.current().phase, .needsRoute, damage)
            XCTAssertThrowsError(try slot.moveMaterial(restored), damage)
        }
    }

    func testRestoreRequiresTheOriginalBindingEvenWhenTheRouteStillWorks() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let approved = try slot.change(self.stage(slot, relay: true), .approve)
        let active = try slot.change(approved, .trafficOK)
        let portable = try XCTUnwrap(items.read(.portable))
        let decoded = try PropertyListSerialization.propertyList(from: portable, format: nil)
        var record = try XCTUnwrap(decoded as? [String: Any])
        var binding = try XCTUnwrap(record["binding"] as? [String: Any])
        func write() throws {
            let data = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
            try items.write(data, to: .portable)
        }

        let device = self.device(relay: true)
        let other = self.bundle(device.binding.jid, signature: 1)
        XCTAssertTrue(device.binding.accepts(other, now: expiry - 1))
        record["relayBundle"] = other
        try write()
        XCTAssertThrowsError(try slot.proof(active))
        try items.write(portable, to: .portable)
        XCTAssertEqual(try slot.proof(active).binding, device.binding)

        items.state.withLock { $0.rows[.device] = nil }
        let restored = try slot.current()
        record["relayBundle"] = device.relayBundle
        binding["handle"] = Data(repeating: 123, count: 16)
        record["binding"] = binding
        try write()
        XCTAssertEqual(try slot.current().phase, .restored)
        XCTAssertThrowsError(try slot.moveMaterial(restored))
    }

    func testPortableBeforeHostedRoutesNeedsANewRoute() throws {
        let items = SlotItems()
        let record: [String: Any] = [
            "revision": "22E26376-9300-4CD3-AF21-BC113AF67BE5", "eligible": true,
            "moveKey": self.moveKey,
            "binding": [
                "jid": "ba0305ce-1729-8fe9-8f35-9129d3342be6", "handle": Data(repeating: 7, count: 16),
                "cid": Data(repeating: 8, count: 32), "ca": Data([1, 2]),
                "path": ["relay": ["_0": "https://link.solstone.app"]],
            ] as [String: Any],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
        try items.write(data, to: .portable, creating: true)
        let slot = KeyedPairingSlot(items: items)
        let restored = try slot.current()
        XCTAssertEqual(restored.phase, .needsRoute)
        XCTAssertThrowsError(try slot.moveMaterial(restored))
    }

    func testExpiryDoesNotPreventRetirementOrResume() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let approved = try slot.change(self.stage(slot, relay: true), .approve)
        let live = try slot.change(approved, .trafficOK)
        let expired = KeyedPairingSlot(items: items, now: { .max })
        XCTAssertThrowsError(try expired.proof(live))
        items.fail(after: 1)
        XCTAssertThrowsError(try expired.change(live, .revoked))
        items.fail(after: nil)
        XCTAssertEqual(try expired.current().phase, .vacant)
        XCTAssertNil(try items.read(.portable))
        XCTAssertThrowsError(try self.stage(expired, relay: true))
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
