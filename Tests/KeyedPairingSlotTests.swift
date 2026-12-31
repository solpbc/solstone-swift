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
        var afterNextPeerRead: [KeyedItem: Data]?
        var readsFail = false
        var dropPeerOnUpdate = false
        var beforeFailure: Int?
        var readCount = 0
        var writeCount = 0
        var removeCount = 0
        var sawMainThread = false
        var onRead: (@Sendable (KeyedItem) -> Void)?
        var onWrite: (@Sendable (KeyedItem) -> Void)?
    }
    let gateID = UUID().uuidString
    let state = OSAllocatedUnfairLock(initialState: Storage())

    func resetCounters() {
        state.withLock {
            $0.readCount = 0
            $0.writeCount = 0
            $0.removeCount = 0
            $0.sawMainThread = false
        }
    }

    func counts() -> (reads: Int, writes: Int, removes: Int) {
        state.withLock { ($0.readCount, $0.writeCount, $0.removeCount) }
    }

    func read(_ item: KeyedItem) throws -> Data? {
        let onMain = Thread.isMainThread
        let (data, hook) = try state.withLock { s -> (Data?, (@Sendable (KeyedItem) -> Void)?) in
            s.readCount += 1
            if onMain { s.sawMainThread = true }
            if item == .device && s.readsFail { throw KeyedStorageError.unavailable }
            let data = s.rows[item]
            if item == .portable, let replacement = s.afterNextPeerRead {
                s.afterNextPeerRead = nil
                s.rows = replacement
            }
            return (data, s.onRead)
        }
        hook?(item)
        return data
    }
    private func set(_ item: KeyedItem, _ data: Data?) throws {
        let onMain = Thread.isMainThread
        let hook = try state.withLock { s -> (@Sendable (KeyedItem) -> Void)? in
            if onMain { s.sawMainThread = true }
            if data == nil { s.removeCount += 1 } else { s.writeCount += 1 }
            if let count = s.beforeFailure {
                if count == 0 { throw KeyedStorageError.unavailable }
                s.beforeFailure = count - 1
            }
            s.rows[item] = data
            return data == nil ? nil : s.onWrite
        }
        hook?(item)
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
    func testIssueKeepsOnlyTheExactUnconfirmedRecordAfterEitherCommitOutcome() throws {
        for verdict in [EnrollmentResult.acknowledged, .uncertain] {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let vacancy = try slot.current()
            let peer = device()
            let view = try slot.issue(replacing: vacancy, cancelled: { false }) { save in
                XCTAssertTrue(save(peer, moveKey))
                XCTAssertFalse(save(peer, moveKey))
                XCTAssertNil(try? slot.current())
                return verdict
            }
            XCTAssertEqual(view.phase, .unconfirmed)
            XCTAssertEqual(try slot.current(), view)
            XCTAssertThrowsError(try slot.proof(view))
            XCTAssertThrowsError(try slot.issue(replacing: vacancy, cancelled: { false }) { _ in
                XCTFail("stale issue")
                return .notAttempted
            })
            let local = try XCTUnwrap(items.read(.device))
            let portable = try XCTUnwrap(items.read(.portable))
            XCTAssertTrue(local.contains(peer.deviceKey))
            XCTAssertFalse(local.contains(moveKey))
            XCTAssertFalse(portable.contains(peer.deviceKey))
            XCTAssertTrue(portable.contains(moveKey))
            let approved = try slot.change(view, .approve)
            XCTAssertThrowsError(try slot.comparison(view))
            XCTAssertEqual(try slot.proof(approved).deviceKey, peer.deviceKey)
        }
    }

    func testNoCommitDiscardsStageEvenWhenSecondWriteOrCleanupFails() throws {
        for writes in [0, 1, 2, 3, 4, 5] {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let vacancy = try slot.current()
            items.fail(after: writes)
            XCTAssertThrowsError(try slot.issue(replacing: vacancy, cancelled: { false }) { save in
                XCTAssertEqual(save(device(), moveKey), writes >= 2)
                return .notAttempted
            })
            items.fail(after: nil)
            let reopened = KeyedPairingSlot(items: items)
            if let first = try? reopened.current() { XCTAssertEqual(first.phase, .vacant) }
            XCTAssertEqual(try reopened.current().phase, .vacant)
            XCTAssertNil(try items.read(.portable))
        }
    }

    func testCancellationCannotApproveOrReplayAnIssue() throws {
        let slot = KeyedPairingSlot(items: SlotItems())
        let vacancy = try slot.current()
        let stopped = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(try slot.issue(replacing: vacancy, cancelled: { stopped.withLock { $0 } }) { save in
            stopped.withLock { $0 = true }
            XCTAssertFalse(save(device(), moveKey))
            return .notAttempted
        })
        XCTAssertEqual(try slot.current(), vacancy)
        stopped.withLock { $0 = false }
        XCTAssertThrowsError(try slot.issue(replacing: vacancy, cancelled: { stopped.withLock { $0 } }) { save in
            XCTAssertTrue(save(device(), moveKey))
            stopped.withLock { $0 = true }
            return .uncertain
        })
        let held = try slot.current()
        XCTAssertEqual(held.phase, .unconfirmed)
        XCTAssertThrowsError(try slot.proof(held))
    }

    @MainActor
    func testComparisonRequiresCurrentStageBeforeAndAfterDerivation() async throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let sample = device()
        let certificate = try XCTUnwrap(CertChain.certificates(fromPEM: CertlessTrustConstants.leafPEM).first)
        let leaf = SecCertificateCopyData(certificate) as Data
        let key = try XCTUnwrap(SecCertificateCopyKey(certificate))
        let raw = try XCTUnwrap(SecKeyCopyExternalRepresentation(key, nil)) as Data
        let spki = try P256.Signing.PublicKey(x963Representation: raw).derRepresentation
        let binding = KeyedBinding(jid: sample.binding.jid, handle: sample.binding.handle,
            cid: Data(SHA256.hash(data: leaf)), ca: sample.binding.ca, path: sample.binding.path)
        let candidate = KeyedDevice(binding: binding, leaf: leaf, spki: spki,
            privateKey: sample.privateKey, deviceKey: sample.deviceKey, relayBundle: nil)
        let original = try slot.stage(candidate, moveKey: moveKey, replacing: slot.current())
        let first = items.state.withLock { $0.rows }
        let actual = try await Task.detached { try slot.comparison(original) }.value
        XCTAssertEqual(actual, try markFromJournalID(binding.jid))
        #if DEBUG
        let view = try await KeyedComparison(slot: slot, expected: original)
        let later = try await KeyedComparison(slot: slot, expected: original)
        XCTAssertEqual(view.mark, JournalMark(actual))
        XCTAssertNotEqual(view.id, later.id)
        for icon in [actual.icon1, actual.icon2] {
            XCTAssertTrue(view.details.contains(icon.name))
            XCTAssertTrue(view.details.contains(icon.color.name))
            XCTAssertTrue(view.details.contains(String(icon.rot)))
        }
        for word in actual.words { XCTAssertTrue(view.details.contains(word)) }
        do {
            _ = try await view.answer(true, presentation: later.id, slot: slot)
            XCTFail("An answer belongs to one presentation")
        } catch KeyedStorageError.unavailable {}
        XCTAssertEqual(try slot.current(), original)
        _ = try await later.answer(false, presentation: later.id, slot: slot)
        #else
        _ = try slot.change(original, .mismatch)
        #endif
        let next = try slot.stage(candidate, moveKey: moveKey, replacing: slot.current())
        #if DEBUG
        do {
            _ = try await view.answer(true, presentation: view.id, slot: slot)
            XCTFail("A replacement needs its own answer")
        } catch KeyedStorageError.unavailable {}
        XCTAssertEqual(try slot.current(), next)
        #endif
        let second = items.state.withLock { $0.rows }
        let refused: @Sendable () -> Bool = {
            do {
                _ = try slot.comparison(original)
                return false
            } catch KeyedStorageError.unavailable { return true }
            catch { return false }
        }
        let stale = await Task.detached(operation: refused).value
        XCTAssertTrue(stale)
        items.state.withLock {
            $0.rows = first
            $0.afterNextPeerRead = second
        }
        let changed = await Task.detached(operation: refused).value
        XCTAssertTrue(changed)
        XCTAssertEqual(try slot.current(), next)
    }

    @MainActor
    func testMalformedExternalDraftIsRejectedBeforeEitherPairingFlow() throws {
        let state = PairingHandoffState()
        let url = try XCTUnwrap(URL(string: "https://go.solstone.app/p#bad"))
        XCTAssertTrue(state.stageExternalLink(url))
        XCTAssertNil(state.stagedDraft)
        XCTAssertNotNil(state.pairURLError)
        XCTAssertNil(state.pairURL)
    }

    func testInvalidInvitationIsRefusedAtTheNativeBoundary() throws {
        let link = Data("https://go.solstone.app/p#bad".utf8)
        XCTAssertFalse(KeyedEnrollment.accepts(link))
        let slot = KeyedPairingSlot(items: SlotItems())
        let vacancy = try slot.current()
        XCTAssertThrowsError(try slot.enroll(link: link, label: "phone", replacing: vacancy, cancelled: { false }))
        XCTAssertEqual(try slot.current(), vacancy)
    }

    func testSuccessfulAdmissionTracksTheNewRevisionThroughCancellationAndRemoval() throws {
        let slot = KeyedPairingSlot(items: SlotItems())
        let staged = try stage(slot)
        XCTAssertThrowsError(try KeyedAdmission(slot: slot, expected: staged))
        let approved = try slot.change(staged, .approve)
        let adapter = try KeyedAdmission(slot: slot, expected: approved)
        XCTAssertTrue(adapter.current())
        XCTAssertNotNil(adapter.read())
        XCTAssertNil(adapter.confirmed())
        XCTAssertTrue(adapter.admitted())
        let active = try XCTUnwrap(adapter.confirmed())
        XCTAssertNotEqual(active, approved)
        XCTAssertEqual(active.phase, .confirmed)
        XCTAssertEqual(try slot.current(), active)
        XCTAssertTrue(adapter.admitted())
        XCTAssertEqual(adapter.confirmed(), active)
        let rejoined = try KeyedAdmission(slot: slot, expected: active)
        XCTAssertNil(rejoined.confirmed())
        XCTAssertFalse(rejoined.completedCheck(closed: true))
        XCTAssertTrue(rejoined.admitted())
        XCTAssertFalse(adapter.completedCheck(closed: false))
        XCTAssertTrue(adapter.completedCheck(closed: true))
        adapter.cancel()
        XCTAssertFalse(adapter.completedCheck(closed: true))
        XCTAssertNil(adapter.confirmed())
        XCTAssertNil(adapter.read())
        XCTAssertEqual(try slot.current(), active)
        adapter.revoked()
        XCTAssertEqual(try slot.current().phase, .vacant)
        XCTAssertTrue(adapter.removed())
        let replacement = try slot.change(stage(slot), .approve)
        XCTAssertFalse(adapter.removed())
        XCTAssertFalse(rejoined.current())
        rejoined.revoked()
        XCTAssertEqual(try slot.current(), replacement)
    }

    func testFailedAdmissionAndFailedRetirementStayFenced() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let approved = try slot.change(stage(slot), .approve)
        let adapter = try KeyedAdmission(slot: slot, expected: approved)
        items.fail(after: 0)
        XCTAssertFalse(adapter.admitted())
        XCTAssertNil(adapter.confirmed())
        XCTAssertNil(adapter.read())
        adapter.revoked()
        XCTAssertFalse(adapter.removed())
        items.fail(after: nil)
        XCTAssertThrowsError(try slot.proof(approved))
        XCTAssertThrowsError(try slot.current())
        adapter.revoked()
        XCTAssertEqual(try slot.current().phase, .vacant)
    }

    func testExpiredBundleRefusesReuseButStillAllowsVerifiedRemoval() throws {
        let clock = OSAllocatedUnfairLock(initialState: expiry - 1)
        let slot = KeyedPairingSlot(items: SlotItems(), now: { clock.withLock { $0 } })
        let approved = try slot.change(stage(slot, relay: true), .approve)
        let adapter = try KeyedAdmission(slot: slot, expected: approved)
        XCTAssertTrue(adapter.admitted())
        XCTAssertTrue(adapter.current())
        clock.withLock { $0 += 1 }
        XCTAssertFalse(adapter.current())
        XCTAssertNil(adapter.confirmed())
        XCTAssertNil(adapter.read())
        XCTAssertEqual(try slot.current().phase, .confirmed)
        adapter.revoked()
        XCTAssertEqual(try slot.current().phase, .vacant)
    }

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

extension KeyedPairingSlotTests {
    private func restoreForMove(_ items: SlotItems) throws {
        let slot = KeyedPairingSlot(items: items)
        let approved = try slot.change(self.stage(slot), .approve)
        _ = try slot.change(approved, .trafficOK)
        items.state.withLock { $0.rows[.device] = nil }
        XCTAssertEqual(try slot.current().phase, .restored)
    }

    #if DEBUG
    func testPairRetryKeepsSuccessorAndRejectsOldRestore() async throws {
        let items = SlotItems()
        try self.restoreForMove(items)
        let slot = KeyedPairingSlot(items: items)
        let restored = try slot.current()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await slot.retryTarget(restored)
        }
        do {
            _ = try await cancelled.value
            XCTFail("cancelled retry")
        } catch is CancellationError {}
        XCTAssertEqual(try slot.current(), restored)

        let proving = try await Task.detached {
            try slot.runMove(restored, cancelled: { false }) { _, _, _ in Self.movedFixture() }
        }.value
        let cold = KeyedPairingSlot(items: items)
        do {
            _ = try await cold.retryTarget(restored)
            XCTFail("stale restore")
        } catch KeyedStorageError.unavailable {}
        let target = try await cold.retryTarget(cold.current())
        XCTAssertEqual(target, proving)
        let access = try KeyedAdmission(slot: cold, expected: target)
        XCTAssertTrue(access.admitted())
        XCTAssertThrowsError(try KeyedAdmission(slot: cold, expected: proving))
        XCTAssertEqual(try cold.current().phase, .confirmed)
    }
    #endif

    func testRevokedMoveKeepsTheExactOperationUntilTheOwnerForgetsIt() async throws {
        let items = SlotItems()
        try self.restoreForMove(items)
        try await Task.detached {
            let slot = KeyedPairingSlot(items: items)
            let restored = try slot.current()
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            XCTAssertThrowsError(try slot.runMove(restored, cancelled: { cancelled.withLock { $0 } }) { _, _, _ in
                cancelled.withLock { $0 = true }
                throw PhoneMoveError.revoked
            }) { XCTAssertTrue($0 is KeyedStorageError) }
            let prepared = try slot.current()
            XCTAssertEqual(prepared.phase, .moving)
            do {
                _ = try slot.runMove(prepared, cancelled: { false }) { _, _, _ in throw PhoneMoveError.revoked }
                XCTFail("expected a refusal")
            } catch let refusal as KeyedPairingSlot.RevokedMove {
                XCTAssertEqual(refusal.target, prepared)
                XCTAssertEqual(try slot.current(), prepared)
                XCTAssertThrowsError(try slot.change(restored, .remove))
                XCTAssertEqual(try slot.change(refusal.target, .remove).phase, .vacant)
            }
        }.value
    }

    func testMoveOnlyReplaysTheOriginalDeviceOperationInsideItsWindow() async throws {
        let items = SlotItems()
        try self.restoreForMove(items)
        try await Task.detached {
            let clock = OSAllocatedUnfairLock(initialState: UInt64(100))
            let slot = KeyedPairingSlot(items: items, now: { clock.withLock { $0 } })
            let original = try slot.current()
            var attempted: [PhoneOperation] = []
            let lost: KeyedPairingSlot.Exchange = { operation, _, check in
                XCTAssertTrue(check())
                XCTAssertNil(try? slot.current())
                attempted.append(operation)
                return nil
            }
            items.fail(after: 0)
            XCTAssertThrowsError(try slot.runMove(original, cancelled: { false }, exchange: lost))
            items.fail(after: nil)
            XCTAssertThrowsError(try slot.runMove(original, cancelled: { true }, exchange: lost))
            XCTAssertTrue(attempted.isEmpty)
            for time: UInt64 in [100, 999, 1000, 500] {
                clock.withLock { $0 = time }
                XCTAssertThrowsError(try slot.runMove(slot.current(), cancelled: { false }, exchange: lost))
                XCTAssertEqual(try slot.current().phase, .moving)
            }
            guard attempted.count == 4 else { return XCTFail("missing attempt") }
            XCTAssertTrue(attempted[0] == attempted[1])
            XCTAssertTrue(attempted[1].id != attempted[2].id && attempted[2].id != attempted[3].id)
            XCTAssertThrowsError(try slot.runMove(original, cancelled: { false }, exchange: lost))
            XCTAssertEqual(attempted.count, 4)
        }.value
    }

    nonisolated private static func movedFixture() -> KeyedPairingSlot.MoveReply {
        KeyedPairingSlot.MoveReply(wire: Data(repeating: 4, count: 72), handle: Data(repeating: 5, count: 16),
                                   leaf: Data([7, 8]), deviceKey: Data(repeating: 10, count: 32),
                                   moveKey: Data(repeating: 11, count: 32))
    }

    func testMoveAdmissionResumesAtEveryPromotionBoundary() async throws {
        for checkpoint in 0...2 {
            let items = SlotItems()
            try self.restoreForMove(items)
            try await Task.detached {
                let slot = KeyedPairingSlot(items: items)
                let old = try items.read(.portable)
                let reply = KeyedPairingSlotTests.movedFixture()
                let proving = try slot.runMove(slot.current(), cancelled: { false }) { _, _, _ in reply }
                XCTAssertEqual(proving.phase, .proving)
                XCTAssertTrue(try items.read(.portable) == old)
                XCTAssertTrue(try slot.proof(proving).deviceKey == reply.deviceKey)
                XCTAssertThrowsError(try slot.moveMaterial(proving))
                let owner = try KeyedAdmission(slot: slot, expected: proving)
                items.fail(after: checkpoint)
                XCTAssertFalse(owner.admitted())
                items.fail(after: nil)
                let cold = KeyedPairingSlot(items: items)
                if checkpoint == 0 {
                    XCTAssertEqual(try cold.current(), proving)
                    XCTAssertThrowsError(try cold.runMove(proving, cancelled: { false }) { _, _, _ in XCTFail(); return nil })
                    XCTAssertTrue(try KeyedAdmission(slot: cold, expected: proving).admitted())
                }
                let ready = try cold.current()
                XCTAssertEqual(ready.phase, .confirmed)
                XCTAssertTrue(ready.binding == proving.binding)
                let bytes = try XCTUnwrap(items.read(.device))
                let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
                XCTAssertNil(fields["movement"])
                items.state.withLock { $0.rows[.device] = nil }
                let restored = try cold.current()
                XCTAssertTrue(try cold.moveMaterial(restored).moveKey == reply.moveKey)
                XCTAssertTrue(restored.binding == ready.binding)
            }.value
        }
    }

    func testMoveLostWriteCancellationAndVerifiedRemoval() async throws {
        let items = SlotItems()
        try self.restoreForMove(items)
        try await Task.detached {
            let slot = KeyedPairingSlot(items: items)
            let cancel = OSAllocatedUnfairLock(initialState: false)
            var first: PhoneOperation?
            items.fail(after: 1)
            XCTAssertThrowsError(try slot.runMove(slot.current(), cancelled: { false }) { operation, _, _ in
                first = operation
                return KeyedPairingSlotTests.movedFixture()
            })
            items.fail(after: nil)
            XCTAssertEqual(try slot.current().phase, .moving)
            XCTAssertThrowsError(try slot.runMove(slot.current(), cancelled: { cancel.withLock { $0 } }) { operation, _, _ in
                XCTAssertTrue(operation == first)
                cancel.withLock { $0 = true }
                return KeyedPairingSlotTests.movedFixture()
            })
            let proving = try slot.current()
            XCTAssertEqual(proving.phase, .proving)
            let owner = try KeyedAdmission(slot: slot, expected: proving)
            owner.cancel()
            owner.revoked()
            XCTAssertEqual(try slot.current().phase, .vacant)
            XCTAssertNil(try items.read(.portable))
        }.value
    }
}

extension KeyedPairingSlotTests {
    func testMoveChecksRouteOnEachLegAndCannotPromoteOverAnotherRestore() async throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let approved = try slot.change(self.stage(slot, relay: true), .approve)
        _ = try slot.change(approved, .trafficOK)
        items.state.withLock { $0.rows[.device] = nil }
        let unrelated = SlotItems()
        try self.restoreForMove(unrelated)
        let other = try XCTUnwrap(unrelated.read(.portable))
        let expiry = self.expiry
        try await Task.detached {
            let clock = OSAllocatedUnfairLock(initialState: expiry - 1)
            let client = KeyedPairingSlot(items: items, now: { clock.withLock { $0 } })
            let ready = try client.current()
            XCTAssertThrowsError(try client.runMove(ready, cancelled: { false }) { _, _, current in
                XCTAssertTrue(current())
                clock.withLock { $0 = expiry }
                XCTAssertFalse(current())
                return nil
            })
            XCTAssertThrowsError(try client.runMove(client.current(), cancelled: { false }) { _, _, _ in
                XCTFail("expired route")
                return nil
            })
            clock.withLock { $0 = expiry - 1 }
            let proving = try client.runMove(client.current(), cancelled: { false }) { _, _, _ in
                KeyedPairingSlotTests.movedFixture()
            }
            items.fail(after: 1)
            XCTAssertThrowsError(try client.change(proving, .trafficOK))
            items.fail(after: nil)
            try items.write(other, to: .portable)
            XCTAssertThrowsError(try client.current())
            XCTAssertTrue(try items.read(.portable) == other)
        }.value
    }
}

extension KeyedPairingSlotTests {
    func testMoveRejectsSameRevisionParentOrRouteChange() async throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let approved = try slot.change(self.stage(slot, relay: true), .approve)
        let active = try slot.change(approved, .trafficOK)
        let original = try XCTUnwrap(items.read(.portable))
        items.state.withLock { $0.rows[.device] = nil }
        let restored = try slot.current()
        let jid = try XCTUnwrap(active.binding?.jid)
        let values = ["relayBundle": self.bundle(jid, signature: 1), "moveKey": Data(repeating: 111, count: 32)]
        for (name, value) in values {
            var fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: original, format: nil) as? [String: Any])
            fields[name] = value
            try items.write(PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0), to: .portable)
            XCTAssertEqual(try slot.current().phase, .restored)
            XCTAssertThrowsError(try slot.moveMaterial(restored))
            await Task.detached {
                do {
                    _ = try slot.runMove(restored, cancelled: { false }) { _, _, _ in XCTFail("changed snapshot"); return nil }
                    XCTFail("unexpected MOVE")
                } catch {}
            }.value
            XCTAssertNil(try items.read(.device))
        }
    }

    func testProvingColdReopenAfterFreshWindowNeverReissuesMOVE() async throws {
        let items = SlotItems()
        try self.restoreForMove(items)
        try await Task.detached {
            let slot = KeyedPairingSlot(items: items, now: { 100 })
            let reply = KeyedPairingSlotTests.movedFixture()
            let exchanges = OSAllocatedUnfairLock(initialState: 0)
            let send: KeyedPairingSlot.Exchange = { _, _, _ in
                exchanges.withLock { $0 += 1 }
                return reply
            }
            let proving = try slot.runMove(slot.current(), cancelled: { false }, exchange: send)
            XCTAssertEqual(proving.phase, .proving)
            let cold = KeyedPairingSlot(items: items, now: { 5000 })
            let state = try cold.current()
            XCTAssertEqual(state.phase, .proving)
            let data = try XCTUnwrap(items.state.withLock { $0.rows[.device] })
            let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let move = try XCTUnwrap(fields["movement"] as? [String: Any])
            XCTAssertTrue((move["moved"] as? Data) == reply.wire)
            XCTAssertThrowsError(try cold.runMove(state, cancelled: { false }, exchange: send))
            XCTAssertEqual(exchanges.withLock { $0 }, 1)
        }.value
    }

    func testCurrentOnEmptyStoreDoesNotWriteKeychain() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let first = try slot.current()
        XCTAssertEqual(first.phase, .vacant)
        let c1 = items.counts()
        XCTAssertEqual(c1.reads, 2)
        XCTAssertEqual(c1.writes, 0)
        XCTAssertEqual(c1.removes, 0)
        XCTAssertNil(items.state.withLock { $0.rows[.device] })
        let second = try slot.current()
        XCTAssertEqual(second, first)
        let c2 = items.counts()
        XCTAssertEqual(c2.reads, 4)
        XCTAssertEqual(c2.writes, 0)
        let staged = try slot.stage(self.device(), moveKey: self.moveKey, replacing: first)
        _ = try slot.change(staged, .mismatch)
        XCTAssertThrowsError(try slot.stage(self.device(), moveKey: self.moveKey, replacing: first))
    }

    func testEmptyRevisionPersistedIsRejected() async throws {
        @Sendable func rewriteRevision(_ data: Data) throws -> Data {
            var dict = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            dict["revision"] = "00000000-0000-0000-0000-000000000000"
            return try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        }
        // Vacant persisted .device
        do {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let staged = try self.stage(slot)
            _ = try slot.change(staged, .mismatch)
            let raw = try XCTUnwrap(items.state.withLock { $0.rows[.device] })
            XCTAssertEqual(try slot.current().phase, .vacant)
            try items.write(rewriteRevision(raw), to: .device)
            XCTAssertThrowsError(try slot.current())
        }
        // Retiring persisted .device
        do {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let approved = try slot.change(self.stage(slot), .approve)
            items.fail(after: 1)
            XCTAssertThrowsError(try slot.change(approved, .revoked))
            items.fail(after: nil)
            let raw = try XCTUnwrap(items.state.withLock { $0.rows[.device] })
            try items.write(rewriteRevision(raw), to: .device)
            XCTAssertThrowsError(try KeyedPairingSlot(items: items).current())
        }
        // Portable-only (restored) with zero revision
        do {
            let items = SlotItems()
            try self.restoreForMove(items)
            let raw = try XCTUnwrap(items.state.withLock { $0.rows[.portable] })
            XCTAssertEqual(try KeyedPairingSlot(items: items).current().phase, .restored)
            try items.write(rewriteRevision(raw), to: .portable)
            XCTAssertThrowsError(try KeyedPairingSlot(items: items).current())
        }
        // Movement phases: moving, proving, promoting
        let sample = self.device()
        let moveKey = self.moveKey
        try await Task.detached {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let staged = try slot.stage(sample, moveKey: moveKey, replacing: slot.current())
            let approved = try slot.change(staged, .approve)
            _ = try slot.change(approved, .trafficOK)
            items.state.withLock { $0.rows[.device] = nil }
            _ = try? slot.runMove(slot.current(), cancelled: { false }) { _, _, _ in nil }
            let movingRaw = try XCTUnwrap(items.state.withLock { $0.rows[.device] })
            XCTAssertEqual(try slot.current().phase, .moving)
            try items.write(rewriteRevision(movingRaw), to: .device)
            XCTAssertThrowsError(try slot.current(), "moving")
            try items.write(movingRaw, to: .device)

            let proving = try slot.runMove(slot.current(), cancelled: { false }) { _, _, _ in
                KeyedPairingSlotTests.movedFixture()
            }
            let provingRaw = try XCTUnwrap(items.state.withLock { $0.rows[.device] })
            try items.write(rewriteRevision(provingRaw), to: .device)
            XCTAssertThrowsError(try slot.current(), "proving")
            try items.write(provingRaw, to: .device)

            items.fail(after: 1)
            XCTAssertThrowsError(try slot.change(proving, .trafficOK))
            items.fail(after: nil)
            let promotingRaw = try XCTUnwrap(items.state.withLock { $0.rows[.device] })
            try items.write(rewriteRevision(promotingRaw), to: .device)
            XCTAssertThrowsError(try slot.current(), "promoting")
        }.value
    }

    func testTransitionsAvoidReadAfterWriteAndPostWriteReloads() async throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let vacancy = try slot.current()
        items.resetCounters()
        let staged = try slot.stage(self.device(), moveKey: self.moveKey, replacing: vacancy)
        let cStage = items.counts()
        XCTAssertEqual((cStage.reads, cStage.writes, cStage.removes).0, 2)
        XCTAssertEqual((cStage.reads, cStage.writes, cStage.removes).1, 2)
        XCTAssertEqual((cStage.reads, cStage.writes, cStage.removes).2, 0)

        items.resetCounters()
        let approved = try slot.change(staged, .approve)
        let cApprove = items.counts()
        XCTAssertEqual(cApprove.reads, 2)
        XCTAssertEqual(cApprove.writes, 1)
        XCTAssertEqual(cApprove.removes, 0)

        items.resetCounters()
        let confirmed = try slot.change(approved, .trafficOK)
        let cConfirm = items.counts()
        XCTAssertEqual(cConfirm.reads, 2)
        XCTAssertEqual(cConfirm.writes, 2)
        XCTAssertEqual(cConfirm.removes, 0)

        items.resetCounters()
        _ = try slot.change(confirmed, .revoked)
        let cRevoke = items.counts()
        XCTAssertEqual(cRevoke.reads, 2)
        XCTAssertEqual(cRevoke.writes, 2)
        XCTAssertEqual(cRevoke.removes, 1)

        // Proving -> confirmed via MOVE promotion (2R / 3W / 0D)
        let moveItems = SlotItems()
        try self.restoreForMove(moveItems)
        try await Task.detached {
            let moveSlot = KeyedPairingSlot(items: moveItems)
            let proving = try moveSlot.runMove(moveSlot.current(), cancelled: { false }) { _, _, _ in
                KeyedPairingSlotTests.movedFixture()
            }
            moveItems.resetCounters()
            let promoted = try moveSlot.change(proving, .trafficOK)
            XCTAssertEqual(promoted.phase, .confirmed)
            let cPromote = moveItems.counts()
            XCTAssertEqual(cPromote.reads, 2)
            XCTAssertEqual(cPromote.writes, 3)
            XCTAssertEqual(cPromote.removes, 0)
        }.value
    }

    func testAdmissionCurrentDoesNotReadKeychain() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let approved = try slot.change(self.stage(slot), .approve)
        let adapter = try KeyedAdmission(slot: slot, expected: approved)
        let peer = try KeyedAdmission(slot: slot, expected: approved)
        items.resetCounters()
        for _ in 0..<10 { XCTAssertTrue(adapter.current()) }
        XCTAssertEqual(items.counts().reads, 0)
        XCTAssertEqual(items.counts().writes, 0)
        // Mirror redacts cached relay bundle / secrets.
        XCTAssertTrue(Mirror(reflecting: adapter).children.isEmpty)
        XCTAssertTrue(adapter.admitted())
        items.resetCounters()
        for _ in 0..<5 { XCTAssertTrue(adapter.current()) }
        XCTAssertFalse(peer.current())
        XCTAssertEqual(items.counts().reads, 0)
    }

    func testAdmissionCurrentRacingAdmittedDoesNotSelfKill() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let approved = try slot.change(self.stage(slot), .approve)
        let adapter = try KeyedAdmission(slot: slot, expected: approved)
        let midTransitionResults = OSAllocatedUnfairLock(initialState: [Bool]())
        items.state.withLock {
            $0.onWrite = { _ in
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    let ok = adapter.current()
                    midTransitionResults.withLock { $0.append(ok) }
                    done.signal()
                }
                XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
            }
        }
        XCTAssertTrue(adapter.admitted())
        XCTAssertEqual(midTransitionResults.withLock { $0 }, [true, true])
        let active = try XCTUnwrap(adapter.confirmed())
        XCTAssertEqual(active.phase, .confirmed)
        let postDone = DispatchSemaphore(value: 0)
        let postOK = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.global().async {
            postOK.withLock { $0 = adapter.current() }
            postDone.signal()
        }
        XCTAssertEqual(postDone.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(postOK.withLock { $0 })
    }

    func testAdmittedRefusesExpiredRelayBeforePromotingApprovedOrProving() async throws {
        let expiry = self.expiry
        // From .approved: expired relay refuses without writing Keychain or marking eligible.
        do {
            let items = SlotItems()
            let clock = OSAllocatedUnfairLock(initialState: expiry - 1)
            let slot = KeyedPairingSlot(items: items, now: { clock.withLock { $0 } })
            let approved = try slot.change(self.stage(slot, relay: true), .approve)
            let adapter = try KeyedAdmission(slot: slot, expected: approved)
            let portableBefore = items.state.withLock { $0.rows[.portable] }
            clock.withLock { $0 = expiry }
            items.resetCounters()
            XCTAssertFalse(adapter.admitted())
            XCTAssertEqual(items.counts().writes, 0)
            XCTAssertEqual(items.counts().removes, 0)
            XCTAssertNil(adapter.confirmed())
            XCTAssertEqual(try slot.current(), approved)
            XCTAssertEqual(items.state.withLock { $0.rows[.portable] }, portableBefore)
        }
        // From .proving: expired relay refuses without promoting successor or overwriting .portable.
        let items = SlotItems()
        let sample = self.device(relay: true)
        let moveKey = self.moveKey
        try await Task.detached {
            let clock = OSAllocatedUnfairLock(initialState: expiry - 1)
            let slot = KeyedPairingSlot(items: items, now: { clock.withLock { $0 } })
            let staged = try slot.stage(sample, moveKey: moveKey, replacing: slot.current())
            let approved = try slot.change(staged, .approve)
            _ = try slot.change(approved, .trafficOK)
            items.state.withLock { $0.rows[.device] = nil }
            let proving = try slot.runMove(slot.current(), cancelled: { false }) { _, _, _ in
                KeyedPairingSlotTests.movedFixture()
            }
            let adapter = try KeyedAdmission(slot: slot, expected: proving)
            let portableBefore = items.state.withLock { $0.rows[.portable] }
            clock.withLock { $0 = expiry }
            items.resetCounters()
            XCTAssertFalse(adapter.admitted())
            XCTAssertEqual(items.counts().writes, 0)
            XCTAssertEqual(items.counts().removes, 0)
            XCTAssertNil(adapter.confirmed())
            XCTAssertEqual(try slot.current(), proving)
            XCTAssertEqual(items.state.withLock { $0.rows[.portable] }, portableBefore)
        }.value
    }

    func testAdmissionCancelDuringTransitionAndRead() throws {
        // Cancel mid-transition: admitted returns false, revoked still retires confirmed revision.
        do {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let approved = try slot.change(self.stage(slot), .approve)
            let adapter = try KeyedAdmission(slot: slot, expected: approved)
            items.state.withLock {
                $0.onWrite = { item in
                    if item == .device { adapter.cancel() }
                }
            }
            XCTAssertFalse(adapter.admitted())
            XCTAssertNil(adapter.confirmed())
            items.state.withLock { $0.onWrite = nil }
            XCTAssertEqual(try slot.current().phase, .confirmed)
            adapter.revoked()
            XCTAssertTrue(adapter.removed())
            XCTAssertEqual(try slot.current().phase, .vacant)
        }
        // Cancel mid-read: read returns nil instead of leaking ConnectionProof.
        do {
            let items = SlotItems()
            let slot = KeyedPairingSlot(items: items)
            let approved = try slot.change(self.stage(slot), .approve)
            let adapter = try KeyedAdmission(slot: slot, expected: approved)
            items.state.withLock {
                $0.onRead = { item in
                    if item == .portable { adapter.cancel() }
                }
            }
            XCTAssertNil(adapter.read())
            XCTAssertFalse(adapter.current())
        }
    }

    func testCurrentRevisionSurvivesBenignErrorAndFailsClosedOnIOError() throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let staged = try self.stage(slot)
        let approved = try slot.change(staged, .approve)
        let adapter = try KeyedAdmission(slot: slot, expected: approved)
        // Benign stale-snapshot rejection must not clear currentRevision.
        XCTAssertThrowsError(try slot.change(staged, .revoked))
        XCTAssertThrowsError(try slot.moveMaterial(approved))
        items.resetCounters()
        XCTAssertTrue(adapter.current())
        XCTAssertEqual(items.counts().reads, 0)
        // Read failure clears currentRevision (fail closed).
        items.state.withLock { $0.readsFail = true }
        XCTAssertThrowsError(try slot.current())
        items.state.withLock { $0.readsFail = false }
        XCTAssertFalse(adapter.current())
        // Subsequent load repopulates currentRevision.
        XCTAssertEqual(try slot.current(), approved)
        let fresh = try KeyedAdmission(slot: slot, expected: approved)
        XCTAssertTrue(fresh.current())
        // Non-revoking write failure also clears currentRevision (fail closed).
        items.fail(after: 0)
        XCTAssertThrowsError(try slot.change(approved, .trafficOK))
        items.fail(after: nil)
        XCTAssertFalse(fresh.current())
        XCTAssertEqual(try slot.current(), approved)
        let recovered = try KeyedAdmission(slot: slot, expected: approved)
        XCTAssertTrue(recovered.current())
    }

    func testDistinctStoresDoNotShareGateAndPinReleasesAfterRecovery() throws {
        let itemsA = SlotItems()
        let itemsB = SlotItems()
        let slotA = KeyedPairingSlot(items: itemsA)
        let slotB = KeyedPairingSlot(items: itemsB)
        let vacA = try slotA.current()
        let vacB = try slotB.current()
        let peerA = self.device()
        let peerB = self.device()
        // Active issue attempt on store A does not block store B.
        _ = try slotA.issue(replacing: vacA, cancelled: { false }) { save in
            XCTAssertEqual(try? slotB.current(), vacB)
            XCTAssertNotNil(try? slotB.stage(peerB, moveKey: self.moveKey, replacing: vacB))
            return save(peerA, self.moveKey) ? .acknowledged : .notAttempted
        }
        // Failed-removal fence survives slot deallocation and unpins after checkpoint-1/2 recovery.
        for checkpoint in [1, 2] {
            let items = SlotItems()
            do {
                let slot = KeyedPairingSlot(items: items)
                let approved = try slot.change(self.stage(slot), .approve)
                let confirmed = try slot.change(approved, .trafficOK)
                items.fail(after: checkpoint)
                XCTAssertThrowsError(try slot.change(confirmed, .revoked))
                items.fail(after: nil)
            }
            XCTAssertTrue(KeyedPairingSlot.isCoordinatorPinned(forGateID: items.gateID))
            let reopened = KeyedPairingSlot(items: items)
            XCTAssertEqual(try reopened.current().phase, .vacant)
            XCTAssertFalse(KeyedPairingSlot.isCoordinatorPinned(forGateID: items.gateID))
        }
        // Failed discard mid-issue unpins after recovery.
        do {
            let items = SlotItems()
            do {
                let slot = KeyedPairingSlot(items: items)
                let vacancy = try slot.current()
                items.fail(after: 3)
                XCTAssertThrowsError(try slot.issue(replacing: vacancy, cancelled: { false }) { save in
                    XCTAssertTrue(save(self.device(), self.moveKey))
                    return .notAttempted
                })
                items.fail(after: nil)
            }
            XCTAssertTrue(KeyedPairingSlot.isCoordinatorPinned(forGateID: items.gateID))
            let reopened = KeyedPairingSlot(items: items)
            if let first = try? reopened.current() { XCTAssertEqual(first.phase, .vacant) }
            XCTAssertEqual(try reopened.current().phase, .vacant)
            XCTAssertFalse(KeyedPairingSlot.isCoordinatorPinned(forGateID: items.gateID))
        }
    }

    #if DEBUG
    @MainActor
    func testKeyedComparisonAndAnswerRunOffMainThreadWithoutRederiving() async throws {
        let items = SlotItems()
        let slot = KeyedPairingSlot(items: items)
        let sample = self.device()
        let certificate = try XCTUnwrap(CertChain.certificates(fromPEM: CertlessTrustConstants.leafPEM).first)
        let leaf = SecCertificateCopyData(certificate) as Data
        let key = try XCTUnwrap(SecCertificateCopyKey(certificate))
        let raw = try XCTUnwrap(SecKeyCopyExternalRepresentation(key, nil)) as Data
        let spki = try P256.Signing.PublicKey(x963Representation: raw).derRepresentation
        let binding = KeyedBinding(jid: sample.binding.jid, handle: sample.binding.handle,
            cid: Data(SHA256.hash(data: leaf)), ca: sample.binding.ca, path: sample.binding.path)
        let candidate = KeyedDevice(binding: binding, leaf: leaf, spki: spki,
            privateKey: sample.privateKey, deviceKey: sample.deviceKey, relayBundle: nil)
        let staged = try slot.stage(candidate, moveKey: self.moveKey, replacing: slot.current())

        items.resetCounters()
        let view = try await KeyedComparison(slot: slot, expected: staged)
        XCTAssertFalse(items.state.withLock { $0.sawMainThread })
        let cInit = items.counts()
        XCTAssertEqual(cInit.reads, 4)
        XCTAssertEqual(cInit.writes, 0)

        items.resetCounters()
        let approved = try await view.answer(true, presentation: view.id, slot: slot)
        XCTAssertEqual(approved.phase, .approved)
        XCTAssertFalse(items.state.withLock { $0.sawMainThread })
        let cAnswer = items.counts()
        XCTAssertEqual(cAnswer.reads, 2)
        XCTAssertEqual(cAnswer.writes, 1)
    }
    #endif
}
