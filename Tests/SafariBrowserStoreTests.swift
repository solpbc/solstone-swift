// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Darwin
import Foundation
import SolstoneSPL
import SQLite3
import XCTest

nonisolated final class SafariBrowserStoreTests: XCTestCase {
    private func rig() throws -> (URL, BrowserContractProjection) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vendor = Bundle.main.resourceURL!.appendingPathComponent("browser-contract")
        return (root, try BrowserContractProjection(rootURL: vendor))
    }

    private func object(_ frame: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
    }

    private func hello(_ store: SafariBrowserStore, _ projection: BrowserContractProjection,
                       now: Double = Date().timeIntervalSince1970) throws -> [String: Any] {
        let frames = try store.exchange(connection: "test", frame: "{\"type\":\"hello\",\"protocol\":1,\"version\":\"0.4.0\",\"brand\":\"safari\",\"inst\":\"test-instance\"}", projection: projection, now: now)
        return try self.object(XCTUnwrap(frames.last))
    }

    private func batch(generation: String, id: String = String(repeating: "a", count: 32), text: String = "synthetic marker",
                       delta: Bool = false) throws -> String {
        let record: [String: Any] = delta
            ? ["t": "delta", "ts": 2000, "ctx": "context", "inst": "test-instance", "site": "example.test",
               "op": "add", "block": ["id": "c", "text": text]]
            : ["t": "segment_start", "ts": 1000, "ctx": "context", "inst": "test-instance",
               "n": 1, "blocks": [["id": "b", "text": text]], "url": "https://example.test/",
               "site": "example.test", "adapter": "generic", "title": "synthetic"]
        let value: [String: Any] = ["type": "batch", "destination_generation": generation,
            "inst": "test-instance", "batch_id": id, "queued_at_ms": 1000, "records": [record]]
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }

    private func id(_ c: Character) -> String { String(repeating: c, count: 32) }

    private func state(_ frames: [String]) throws -> [String: Any] { try self.object(XCTUnwrap(frames.last)) }

    func testMobileDoesNotAdvertiseOrApplyDesktopSiteRules() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let state = try self.hello(store, projection)
        XCTAssertNil(state["desktop"])
        XCTAssertNil(state["left_out"])
        let rule = #"{"type":"site_rule","id":1,"host":"Example.test","out":true}"#
        XCTAssertThrowsError(try store.exchange(connection: "test", frame: rule, projection: projection))
    }

    func testFreshInstallClosedAndLostReplyRetriesOnlyOnceAcrossReopen() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        XCTAssertEqual(try self.hello(store, projection)["capture"] as? String, "not_paired")
        try store.setConfirmed(true)
        let state = try self.hello(store, projection)
        let frame = try self.batch(generation: XCTUnwrap(state["destination_generation"] as? String))
        let first = try store.exchange(connection: "test", frame: frame, projection: projection)
        XCTAssertEqual(try self.object(first[0])["result"] as? String, "accepted")
        let reopened = try SafariBrowserStore(root: root)
        let retry = try reopened.exchange(connection: "test", frame: frame, projection: projection)
        XCTAssertEqual(try self.object(retry[0])["result"] as? String, "duplicate")
        XCTAssertEqual(try reopened.inventory()["acceptedBatches"] as? Double, 1)
        // After a restart the extension can offer the whole page under the id of the change it held.
        let held = try XCTUnwrap(reopened.inventory()["heldBytes"] as? Double)
        let promoted = try reopened.exchange(connection: "test",
            frame: self.batch(generation: XCTUnwrap(state["destination_generation"] as? String), text: "different"), projection: projection)
        XCTAssertEqual(try self.object(promoted[0])["result"] as? String, "duplicate")
        XCTAssertEqual(try reopened.inventory()["heldBytes"] as? Double, held)
    }

    func testUnpairRefusesPriorAuthorityWithoutDroppingHeldPages() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let state = try self.hello(store, projection)
        let generation = try XCTUnwrap(state["destination_generation"] as? String)
        _ = try store.exchange(connection: "test", frame: self.batch(generation: generation), projection: projection)
        try store.setConfirmed(false)
        try store.setConfirmed(true)
        let late = try store.exchange(connection: "test", frame: self.batch(generation: generation,
            id: String(repeating: "b", count: 32)), projection: projection)
        XCTAssertEqual(try self.object(late[0])["result"] as? String, "rejected")
        XCTAssertGreaterThan(try XCTUnwrap(store.inventory()["heldBytes"] as? Double), 0)
    }

    func testAQuietConnectionKeepsItsSession() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let state = try self.hello(store, projection)
        let frame = try self.batch(generation: XCTUnwrap(state["destination_generation"] as? String))
        let later = try store.exchange(connection: "test", frame: frame, projection: projection,
                                       now: Date().timeIntervalSince1970 + 3600)
        XCTAssertEqual(try self.object(later[0])["result"] as? String, "accepted")
    }

    func testPendingHandoffSurvivesReopenAndOnlyAdoptsItsSealedBytes() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try SafariBrowserStore(root: root)
        try app.setConfirmed(true)
        let state = try self.hello(app, projection)
        let generation = try XCTUnwrap(state["destination_generation"] as? String)
        _ = try app.exchange(connection: "test", frame: self.batch(generation: generation), projection: projection)
        let sealed = try XCTUnwrap(app.prepareHandoffs().first)
        XCTAssertFalse(try app.admitsDispatch())
        let handler = try SafariBrowserStore(root: root)
        _ = try handler.exchange(connection: "test", frame: self.batch(generation: generation,
            id: String(repeating: "b", count: 32), text: "next period"), projection: projection)
        let resumed = try SafariBrowserStore(root: root)
        XCTAssertEqual(try resumed.prepareHandoffs().first?.payload, sealed.payload)
        try resumed.adopt(id: sealed.id)
        XCTAssertGreaterThan(try XCTUnwrap(resumed.inventory()["heldBytes"] as? Double), 0)
        XCTAssertEqual(try resumed.inventory()["acceptedBatches"] as? Double, 2)
        XCTAssertFalse(try resumed.admitsDispatch()) // the second period remains pending
        let rest = try resumed.prepareHandoffs()
        XCTAssertEqual(rest.count, 1)
        try resumed.adopt(id: XCTUnwrap(rest.first?.id))
        XCTAssertTrue(try resumed.admitsDispatch())
        XCTAssertTrue(try resumed.prepareHandoffs().isEmpty)
    }

    func testFailedCommitNeverAcknowledgesOrLeavesPartialDedupState() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let generation = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        let frame = try self.batch(generation: generation)
        XCTAssertThrowsError(try store.exchange(connection: "test", frame: frame, projection: projection,
            beforeCustodyCommit: { throw SafariBrowserError.storage }))
        let recovered = try SafariBrowserStore(root: root)
        XCTAssertEqual(try recovered.inventory()["acceptedBatches"] as? Double, 0)
        XCTAssertEqual(try recovered.inventory()["heldBytes"] as? Double, 0)
        XCTAssertEqual(try self.object(recovered.exchange(connection: "test", frame: frame, projection: projection)[0])["result"] as? String, "accepted")
    }

    @MainActor func testEngineSpoolCommitBeforeAdoptionRecoversWithoutTwinOrLostPayload() async throws {
        let (root, projection) = try self.rig()
        let spoolRoot = root.appendingPathComponent("engine")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let generation = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        _ = try store.exchange(connection: "test", frame: self.batch(generation: generation), projection: projection)
        // Before spool commit: sealed producer custody alone is enough to recover.
        let period = try XCTUnwrap(store.prepareHandoffs().first)
        XCTAssertFalse(try store.admitsDispatch())
        let first = makeTransferCutoverHarness(rootURL: spoolRoot)
        try await first.engine.initialize()
        // After spool commit, before adoption: both durable copies remain, gated.
        await SafariBrowserDelivery.drain(engine: first.engine, store: store,
            beforeAdoption: { throw SafariBrowserError.storage })
        XCTAssertEqual(try store.prepareHandoffs().first?.payload, period.payload)
        XCTAssertFalse(try store.admitsDispatch())
        let queued = await first.engine.itemSnapshots(sourceKey: "browser")
        XCTAssertEqual(queued.map(\.itemID.uuidString), [period.id])
        let recovered = try SafariBrowserStore(root: root)
        let second = makeTransferCutoverHarness(rootURL: spoolRoot)
        try await second.engine.initialize()
        await SafariBrowserDelivery.drain(engine: second.engine, store: recovered)
        let resumed = await second.engine.itemSnapshots(sourceKey: "browser")
        XCTAssertEqual(resumed.map(\.itemID.uuidString), [period.id])
        XCTAssertTrue(try recovered.admitsDispatch())
        XCTAssertEqual(try recovered.inventory()["heldBytes"] as? Double, 0)
        // The adopted producer stays retired across reopen without depending
        // on a best-effort engine delivery hook.
        XCTAssertTrue(try SafariBrowserStore(root: root).prepareHandoffs().isEmpty)
    }

    func testAPeriodSealsAtItsAgeAndADeltaAfterwardAsksForASnapshot() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let generation = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        let t0 = Date().timeIntervalSince1970
        let first = try store.exchange(connection: "test", frame: self.batch(generation: generation), projection: projection, now: t0)
        XCTAssertEqual(try self.object(first[0])["result"] as? String, "accepted")
        let sameContext = try store.exchange(connection: "test", frame: self.batch(generation: generation, id: self.id("b"), delta: true),
            projection: projection, now: t0 + 10)
        XCTAssertEqual(try self.object(sameContext[0])["result"] as? String, "accepted")
        let later = t0 + SafariBrowserStore.periodSeconds + 1
        _ = try self.hello(store, projection, now: later)
        let afterSeal = try store.exchange(connection: "test", frame: self.batch(generation: generation, id: self.id("c"), delta: true),
            projection: projection, now: later)
        XCTAssertEqual(try self.object(afterSeal[0])["reason"] as? String, "snapshot_required")
        let snapshot = try store.exchange(connection: "test", frame: self.batch(generation: generation, id: self.id("d")),
            projection: projection, now: later + 1)
        XCTAssertEqual(try self.object(snapshot[0])["result"] as? String, "accepted")
        let periods = try store.prepareHandoffs(now: later + 2)
        XCTAssertEqual(periods.count, 2)
        // The first segment ends at its last page, not when the app drained it.
        XCTAssertEqual(try XCTUnwrap(periods.first).ended, t0 + 10, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(periods.last).started, later + 1, accuracy: 0.001)
    }

    func testAPageOfferedAgainDaysAfterTheAppTookItIsStillADuplicate() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let generation = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        let t0 = Date().timeIntervalSince1970
        let frame = try self.batch(generation: generation)
        _ = try store.exchange(connection: "test", frame: frame, projection: projection, now: t0)
        try store.adopt(id: XCTUnwrap(store.prepareHandoffs().first).id)
        let later = t0 + 9 * 86_400
        _ = try self.hello(store, projection, now: later)
        let retry = try store.exchange(connection: "test", frame: frame, projection: projection, now: later)
        XCTAssertEqual(try self.object(retry[0])["result"] as? String, "duplicate")
        XCTAssertEqual(try store.inventory()["heldBytes"] as? Double, 0)
        XCTAssertEqual(try XCTUnwrap(store.snapshot().lastAccepted).timeIntervalSince1970, t0, accuracy: 0.001)
    }

    func testIdentitiesStayBoundedWithoutLosingWaitingRecentOrQuietOnes() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let t0 = Date().timeIntervalSince1970, day = 86_400.0
        let generation = try XCTUnwrap(self.hello(store, projection, now: t0 - day)["destination_generation"] as? String)
        _ = try store.exchange(connection: "test", frame: self.batch(generation: generation), projection: projection, now: t0 - day)
        let waiting = try XCTUnwrap(store.prepareHandoffs(now: t0 - day).first).id

        func add(_ count: Int, _ inst: String, _ accepted: Double) throws {
            try self.execute("""
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(count))
                INSERT INTO batches SELECT '\(inst)', lower(hex(randomblob(16))), '', 'taken-' || (i / 25), \(accepted) FROM n
                """, in: root)
        }
        func kept(_ condition: String) throws -> Int { try self.execute("SELECT COUNT(*) FROM batches WHERE \(condition)", in: root) }
        try add(3_000, "test-instance", t0 - day)
        try add(5, "quiet", t0 - 200 * day)
        try add(3_000, "fast", t0 - 600)

        let limit = 2_048
        _ = try self.hello(store, projection, now: t0)
        XCTAssertEqual(try kept("inst = 'test-instance'"), limit + 1)
        XCTAssertEqual(try kept("period = '\(waiting)'"), 1)
        XCTAssertEqual(try kept("inst = 'quiet'"), 5)
        XCTAssertEqual(try kept("inst = 'fast'"), 3_000)

        // Once the app takes the waiting page, the next period lets its identity go too.
        try store.adopt(id: waiting)
        _ = try store.exchange(connection: "test", frame: self.batch(generation: generation, id: self.id("b")), projection: projection, now: t0 + 1)
        _ = try store.prepareHandoffs(now: t0 + 2)
        _ = try self.hello(store, projection, now: t0 + 3)
        XCTAssertEqual(try kept("period = '\(waiting)'"), 0)
        XCTAssertEqual(try store.inventory()["periods"] as? Double, 2)
    }

    func testAStoreAtItsIdentityCapTakesPagesAgainOnceTheAppHasTheOldOnes() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let t0 = Date().timeIntervalSince1970
        let generation = try XCTUnwrap(self.hello(store, projection, now: t0)["destination_generation"] as? String)
        let first = try store.exchange(connection: "test", frame: self.batch(generation: generation), projection: projection, now: t0)
        let waiting = try XCTUnwrap(self.object(first[0])["period_id"] as? String)
        // 100,000 waiting pages from 100 installs, 99 of them with 1,010 or 1,011 each.
        try self.execute("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 99999)
            INSERT INTO batches SELECT 'install-' || (i % 99), lower(hex(randomblob(16))), '', '\(waiting)', \(t0) FROM n
            """, in: root)

        let next = try self.batch(generation: generation, id: self.id("b"))
        let refused = try store.exchange(connection: "test", frame: next, projection: projection, now: t0 + 1_500)
        XCTAssertEqual(try self.object(refused[0])["reason"] as? String, "resource_exhausted")
        XCTAssertEqual(try self.execute("SELECT COUNT(*) FROM batches", in: root), 100_000)

        XCTAssertEqual(try store.prepareHandoffs(now: t0 + 1_501).map(\.id), [waiting])
        try store.adopt(id: waiting)
        let taken = try store.exchange(connection: "test", frame: next, projection: projection, now: t0 + 1_502)
        XCTAssertEqual(try self.object(taken[0])["result"] as? String, "accepted")
        XCTAssertEqual(try self.state(taken)["capture"] as? String, "permitted")
        // Each of the 99 keeps its newest 81, beside the two real pages.
        XCTAssertEqual(try self.execute("SELECT COUNT(*) FROM batches", in: root), 99 * 81 + 2)
    }

    /// Runs one statement on a second connection and returns its first column, if it has one.
    @discardableResult
    private func execute(_ sql: String, in root: URL) throws -> Int {
        var db: OpaquePointer?, stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        guard sqlite3_open(root.appendingPathComponent(SafariBrowserStore.databaseFilename).path, &db) == SQLITE_OK,
            sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw SafariBrowserError.storage }
        let result = sqlite3_step(stmt)
        guard result == SQLITE_ROW || result == SQLITE_DONE else { throw SafariBrowserError.storage }
        return result == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    func testDeliveryReadsKeptLocallyOnlyWhileThePhoneStillHoldsPages() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        XCTAssertEqual(try self.hello(store, projection)["delivery"] as? String, "idle")
        let generation = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        let accepted = try store.exchange(connection: "test", frame: self.batch(generation: generation), projection: projection)
        XCTAssertEqual(try self.state(accepted)["delivery"] as? String, "kept_locally")
        let period = try XCTUnwrap(store.prepareHandoffs().first)
        try store.adopt(id: period.id)
        try store.setQueuedBytes(period.payload.count)
        XCTAssertEqual(try self.state(store.exchange(connection: "test", frame: nil, projection: projection))["delivery"] as? String, "kept_locally")
        try store.setQueuedBytes(0)
        XCTAssertEqual(try self.state(store.exchange(connection: "test", frame: nil, projection: projection))["delivery"] as? String, "idle")
    }

    /// The app's pass runs every few seconds, and opening the store writes to disk.
    /// It opens the store only when something has moved since the last pass that ran.
    @MainActor func testThePassOpensTheStoreOnlyWhenSomethingMoved() async throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = SafariPassGate(rootURL: { root })
        func pass(queued: Int) throws {
            var store: SafariBrowserStore? = try SafariBrowserStore(root: root)
            try store?.setConfirmed(true)
            XCTAssertTrue(try XCTUnwrap(store).prepareHandoffs().isEmpty)
            try store?.setQueuedBytes(queued)
            _ = try store?.snapshot()
            store = nil
        }
        func assertPass(_ expected: Bool, confirmed: Bool, queued: Int, line: UInt = #line) async {
            let shouldRun = await gate.shouldRunAsync(confirmed: confirmed, queued: queued)
            XCTAssertEqual(shouldRun, expected, line: line)
        }

        await assertPass(true, confirmed: true, queued: 0)
        try pass(queued: 0)
        // The first pass created the store and wrote the confirmation, so the next one runs once more.
        await assertPass(true, confirmed: true, queued: 0)
        try pass(queued: 0)
        await assertPass(false, confirmed: true, queued: 0)
        await assertPass(false, confirmed: true, queued: 0)

        // Safari says hello.
        do {
            let store = try SafariBrowserStore(root: root)
            _ = try self.hello(store, projection)
        }
        await assertPass(true, confirmed: true, queued: 0)
        try pass(queued: 0)
        await assertPass(false, confirmed: true, queued: 0)

        // The app's own inputs move.
        await assertPass(true, confirmed: true, queued: 9)
        await assertPass(true, confirmed: false, queued: 9)
        await assertPass(false, confirmed: false, queued: 9)

        // A pass that failed runs again.
        gate.forget()
        await assertPass(true, confirmed: false, queued: 9)
    }

    func testAFullStoreRefusesNewPagesSaysSoAndReopensAfterTheAppTakesThem() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root, quota: 3000)
        try store.setConfirmed(true)
        let generation = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        let big = String(repeating: "x", count: 2000)
        let t0 = Date().timeIntervalSince1970
        _ = try store.exchange(connection: "test", frame: self.batch(generation: generation, text: big), projection: projection, now: t0)
        let refused = try store.exchange(connection: "test", frame: self.batch(generation: generation, id: self.id("b"), text: big),
            projection: projection, now: t0 + 1)
        XCTAssertEqual(try self.object(refused[0])["result"] as? String, "rejected")
        let full = try self.state(refused)
        XCTAssertEqual(full["capture"] as? String, "intake_off")
        XCTAssertEqual((full["custody"] as? [String: Any])?["full"] as? Bool, true)
        try store.adopt(id: XCTUnwrap(store.prepareHandoffs().first).id)
        let reopened = try self.state(store.exchange(connection: "test", frame: nil, projection: projection, now: t0 + 2))
        XCTAssertEqual(reopened["capture"] as? String, "permitted")
    }

    func testHeldPagesWaitThroughUnpairAndFollowTheNextConfirmation() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let first = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        _ = try store.exchange(connection: "test", frame: self.batch(generation: first), projection: projection)
        try store.setConfirmed(false)
        XCTAssertEqual(try self.hello(store, projection)["capture"] as? String, "not_paired")
        let held = try XCTUnwrap(store.inventory()["heldBytes"] as? Double)
        XCTAssertGreaterThan(held, 0)
        try store.setConfirmed(true)
        let second = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        XCTAssertNotEqual(first, second)
        // Nothing about the held page names a journal: it seals and hands off as before.
        let periods = try store.prepareHandoffs()
        XCTAssertEqual(periods.count, 1)
        XCTAssertEqual(Double(try XCTUnwrap(periods.first).payload.count), held)
    }

    // MARK: - Phase 1 Startup & Foreground Unblock Tests

    func testSafariAuthorityCoordinatorPreLockRevocationSupersedesAsyncTrue() async throws {
        let confirmedBox = NSLockBox<Bool>(false)
        let enteredBeforeLock = DispatchSemaphore(value: 0)
        let releaseBeforeLock = DispatchSemaphore(value: 0)
        let coordinator = SafariAuthorityCoordinator(
            writeConfirmed: { value in confirmedBox.set(value) },
            beforeAcquireWriteLock: {
                enteredBeforeLock.signal()
                releaseBeforeLock.wait()
            }
        )

        let asyncTask = coordinator.enqueuePublish(true)
        let entered = await TestSemaphore.wait(enteredBeforeLock, timeout: .now() + 5)
        XCTAssertEqual(entered, .success)

        // Synchronous revocation arrives while the detached task is suspended before acquiring writeLock.
        try coordinator.publishSync(false)
        releaseBeforeLock.signal()

        let published = await asyncTask.value
        XCTAssertFalse(published)
        XCTAssertFalse(confirmedBox.get())
    }

    func testSafariAuthorityCoordinatorInWriteRevocationSerializesAfterAsyncTrue() async throws {
        let confirmedBox = NSLockBox<Bool>(false)
        let writesBox = NSLockBox<[Bool]>([])
        let enteredTrueWrite = DispatchSemaphore(value: 0)
        let releaseTrueWrite = DispatchSemaphore(value: 0)
        let coordinator = SafariAuthorityCoordinator(
            writeConfirmed: { value in
                if value {
                    enteredTrueWrite.signal()
                    releaseTrueWrite.wait()
                }
                confirmedBox.set(value)
                writesBox.mutate { $0.append(value) }
            }
        )

        let asyncTask = coordinator.enqueuePublish(true)
        let entered = await TestSemaphore.wait(enteredTrueWrite, timeout: .now() + 5)
        XCTAssertEqual(entered, .success)

        let syncFinished = DispatchSemaphore(value: 0)
        let syncQueue = DispatchQueue(label: "test.safari.authority.sync")
        syncQueue.async {
            try? coordinator.publishSync(false)
            syncFinished.signal()
        }
        // Give sync revocation a moment to block on writeLock after bumping epoch.
        let blocked = await TestSemaphore.wait(syncFinished, timeout: .now() + 0.05)
        XCTAssertEqual(blocked, .timedOut)
        releaseTrueWrite.signal()

        let done = await TestSemaphore.wait(syncFinished, timeout: .now() + 5)
        XCTAssertEqual(done, .success)
        _ = await asyncTask.value
        XCTAssertFalse(confirmedBox.get())
        XCTAssertEqual(writesBox.get(), [true, false])
    }

    @MainActor
    func testAppConfigJournalSendConfirmedRacesWithRevocationAndRequiresActiveOwner() async throws {
        let pairing = StoredPairing(
            instanceID: "inst-safari",
            homeLabel: "sol",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "b", count: 64))",
            clientCertPEM: "cert",
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .enrolled(deviceToken: "token", expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8676, scope: "")],
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
        let otherPairing = StoredPairing(
            instanceID: "inst-safari-2",
            homeLabel: "sol-2",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "c", count: 64))",
            clientCertPEM: "cert",
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .enrolled(deviceToken: "token-2", expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8677, scope: "")],
            pairedAt: Date(timeIntervalSince1970: 1_776_144_100)
        )

        enum RevocationPath { case clearPairing, applyPairing, setFalse, none }
        for path in [RevocationPath.clearPairing, .applyPairing, .setFalse, .none] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let storedBox = NSLockBox<StoredPairing?>(pairing)
            let confirmation = JournalSendConfirmationStore.memory()
            let credentialStore = PairingCredentialStore(
                confirmationStore: confirmation,
                migrationStore: .memory(),
                loadPairing: { storedBox.get() },
                savePairing: { storedBox.set($0) },
                deletePairing: { storedBox.set(nil) }
            )
            let config = AppConfig(
                loadPairing: { storedBox.get() },
                savePairing: { storedBox.set($0) },
                deletePairing: { storedBox.set(nil) },
                confirmationStore: confirmation,
                store: credentialStore,
                appGroupMirror: AppGroupMirror(rootURLProvider: { root })
            )
            let confirmedBox = NSLockBox<Bool>(false)
            let enteredBeforeLock = DispatchSemaphore(value: 0)
            let releaseBeforeLock = DispatchSemaphore(value: 0)
            let gateEnabled = NSLockBox<Bool>(path != .none)
            config.safariAuthorityCoordinator = SafariAuthorityCoordinator(
                writeConfirmed: { confirmedBox.set($0) },
                beforeAcquireWriteLock: {
                    if gateEnabled.get() {
                        gateEnabled.set(false)
                        enteredBeforeLock.signal()
                        releaseBeforeLock.wait()
                    }
                }
            )

            config.journalSendConfirmed = true
            if path != .none {
                let entered = await TestSemaphore.wait(enteredBeforeLock, timeout: .now() + 5)
                XCTAssertEqual(entered, .success)
            }
            switch path {
            case .clearPairing:
                XCTAssertTrue(config.clearPairing())
            case .applyPairing:
                try config.applyPairing(otherPairing)
            case .setFalse:
                config.journalSendConfirmed = false
            case .none:
                break
            }
            if path != .none {
                releaseBeforeLock.signal()
            }
            await config.waitForPendingSafariAuthorityForTesting()
            if path == .none {
                XCTAssertTrue(confirmedBox.get(), "negative twin: without revocation confirmed becomes true")
            } else {
                XCTAssertFalse(confirmedBox.get(), "revocation \(path) must leave confirmed == false")
            }
        }

        // Setting journalSendConfirmed = true without an active owner stays false.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let emptyBox = NSLockBox<StoredPairing?>(nil)
        let confirmation = JournalSendConfirmationStore.memory()
        let emptyStore = PairingCredentialStore(
            confirmationStore: confirmation,
            migrationStore: .memory(),
            loadPairing: { emptyBox.get() },
            savePairing: { emptyBox.set($0) },
            deletePairing: { emptyBox.set(nil) }
        )
        let config = AppConfig(
            loadPairing: { emptyBox.get() },
            savePairing: { emptyBox.set($0) },
            deletePairing: { emptyBox.set(nil) },
            confirmationStore: confirmation,
            store: emptyStore,
            appGroupMirror: AppGroupMirror(rootURLProvider: { root })
        )
        let confirmedBox = NSLockBox<Bool>(true)
        config.safariAuthorityCoordinator = SafariAuthorityCoordinator(writeConfirmed: { confirmedBox.set($0) })
        XCTAssertFalse(emptyStore.hasActiveOwner)
        config.journalSendConfirmed = true
        await config.waitForPendingSafariAuthorityForTesting()
        XCTAssertFalse(config.journalSendConfirmed)
        XCTAssertFalse(confirmedBox.get())
    }

    @MainActor
    func testSafariBrowserDeliveryDrainRunsOffMainThread() async throws {
        let (root, projection) = try self.rig()
        let spoolRoot = root.appendingPathComponent("engine")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let generation = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        _ = try store.exchange(connection: "test", frame: self.batch(generation: generation), projection: projection)
        let harness = makeTransferCutoverHarness(rootURL: spoolRoot)
        try await harness.engine.initialize()

        let ranOffMain = NSLockBox<Bool>(false)
        let drained = await SafariBrowserDelivery.drain(
            engine: harness.engine,
            store: store,
            beforeAdoption: {
                ranOffMain.set(!Thread.isMainThread)
            }
        )
        XCTAssertTrue(drained)
        XCTAssertTrue(ranOffMain.get(), "SafariBrowserDelivery.drain must execute off @MainActor")
    }

    func testSetQueuedBytesNoOpsWhenUnchangedWithoutAdvancingSQLiteDataVersion() throws {
        let (root, projection) = try self.rig()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SafariBrowserStore(root: root)
        let dbPath = root.appendingPathComponent(SafariBrowserStore.databaseFilename).path
        let walPath = dbPath + "-wal"

        var observer: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbPath, &observer, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(observer) }

        func readDataVersion() throws -> Int64 {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(observer, "PRAGMA data_version", -1, &stmt, nil) == SQLITE_OK else {
                throw SafariBrowserError.storage
            }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw SafariBrowserError.storage }
            return sqlite3_column_int64(stmt, 0)
        }

        func walSize() -> Int64 {
            var st = stat()
            return lstat(walPath, &st) == 0 ? Int64(st.st_size) : 0
        }

        let initialVersion = try readDataVersion()
        let initialWalSize = walSize()

        // Already 0: 0 and negative inputs clamp to 0 and must not perform a SQLite write.
        try store.setQueuedBytes(0)
        try store.setQueuedBytes(-1)
        XCTAssertEqual(try readDataVersion(), initialVersion)
        XCTAssertEqual(walSize(), initialWalSize)

        // Negative twin: changing queued bytes from 0 -> 42 must write durably and advance data_version.
        try store.setQueuedBytes(42)
        let after42Version = try readDataVersion()
        XCTAssertGreaterThan(after42Version, initialVersion)
        XCTAssertEqual(try self.state(store.exchange(connection: "test", frame: nil, projection: projection))["delivery"] as? String, "kept_locally")

        // Setting 42 again is a no-op.
        let versionBeforeRepeat = try readDataVersion()
        let walBeforeRepeat = walSize()
        try store.setQueuedBytes(42)
        XCTAssertEqual(try readDataVersion(), versionBeforeRepeat)
        XCTAssertEqual(walSize(), walBeforeRepeat)

        // Changing 42 -> 0 writes durably and restores idle delivery state.
        try store.setQueuedBytes(0)
        XCTAssertGreaterThan(try readDataVersion(), versionBeforeRepeat)
        XCTAssertEqual(try self.state(store.exchange(connection: "test", frame: nil, projection: projection))["delivery"] as? String, "idle")
    }

    @MainActor
    func testSafariPassGateAsyncRunsOffMainThreadDetectsSubsecondInodeAndFailsOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SafariPassGateAsync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            _ = chmod(root.path, 0o755)
            try? FileManager.default.removeItem(at: root)
        }

        let dbURL = root.appendingPathComponent(SafariBrowserStore.databaseFilename)
        try Data("abcd".utf8).write(to: dbURL)

        let ranOffMain = NSLockBox<Bool>(false)
        let gate = SafariPassGate(rootURL: {
            ranOffMain.set(!Thread.isMainThread)
            return root
        })

        // First probe runs off main thread and arms the gate.
        let first = await gate.shouldRunAsync(confirmed: true, queued: 0)
        XCTAssertTrue(first)
        XCTAssertTrue(ranOffMain.get(), "SafariPassGate.shouldRunAsync must resolve rootURL and stat off @MainActor")

        // Unchanged file skips.
        let second = await gate.shouldRunAsync(confirmed: true, queued: 0)
        XCTAssertFalse(second)

        // Sub-second mtime change (same tv_sec, different tv_nsec, same size) triggers a pass.
        var stBefore = stat()
        XCTAssertEqual(lstat(dbURL.path, &stBefore), 0)
        let nextNsec = stBefore.st_mtimespec.tv_nsec == 123_456_000 ? 654_321_000 : 123_456_000
        var subsecondTimes = [
            stBefore.st_atimespec,
            timespec(tv_sec: stBefore.st_mtimespec.tv_sec, tv_nsec: nextNsec)
        ]
        XCTAssertEqual(utimensat(AT_FDCWD, dbURL.path, &subsecondTimes, 0), 0)
        let afterSubsecond = await gate.shouldRunAsync(confirmed: true, queued: 0)
        XCTAssertTrue(afterSubsecond, "sub-second mtime change must trigger SafariPassGate")
        let afterSubsecondRepeat = await gate.shouldRunAsync(confirmed: true, queued: 0)
        XCTAssertFalse(afterSubsecondRepeat)

        // Inode replacement with identical size and identical timestamps triggers a pass.
        var stCurrent = stat()
        XCTAssertEqual(lstat(dbURL.path, &stCurrent), 0)
        let replacementURL = root.appendingPathComponent("replacement.sqlite")
        try Data("wxyz".utf8).write(to: replacementURL)
        var sameTimes = [stCurrent.st_atimespec, stCurrent.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, replacementURL.path, &sameTimes, 0), 0)
        XCTAssertEqual(rename(replacementURL.path, dbURL.path), 0)
        var stReplaced = stat()
        XCTAssertEqual(lstat(dbURL.path, &stReplaced), 0)
        XCTAssertNotEqual(stReplaced.st_ino, stCurrent.st_ino)
        let afterInodeSwap = await gate.shouldRunAsync(confirmed: true, queued: 0)
        XCTAssertTrue(afterInodeSwap, "inode change must trigger SafariPassGate even with matching size and mtime")

        // Non-ENOENT stat failure (EACCES) must fail open on every call instead of caching nil.
        XCTAssertEqual(chmod(root.path, 0o000), 0)
        let deniedFirst = await gate.shouldRunAsync(confirmed: true, queued: 0)
        let deniedSecond = await gate.shouldRunAsync(confirmed: true, queued: 0)
        XCTAssertEqual(chmod(root.path, 0o755), 0)
        XCTAssertTrue(deniedFirst)
        XCTAssertTrue(deniedSecond, "non-ENOENT stat errors must fail open instead of caching absent")

        // Cancelled task calling shouldRunAsync must not commit `last`.
        gate.forget()
        let cancelledTask = Task { @MainActor () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await gate.shouldRunAsync(confirmed: true, queued: 0)
        }
        let cancelledResult = await cancelledTask.value
        XCTAssertFalse(cancelledResult)
        let afterCancelled = await gate.shouldRunAsync(confirmed: true, queued: 0)
        XCTAssertTrue(afterCancelled, "cancelled shouldRunAsync must not stamp last")
    }

    @MainActor
    func testBrowserQueueSummaryReportsIdleQueuedAndAttentionItems() async throws {
        let (root, projection) = try self.rig()
        let spoolRoot = root.appendingPathComponent("engine")
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = makeTransferCutoverHarness(rootURL: spoolRoot)
        try await harness.engine.initialize()

        let empty = await SafariBrowserDelivery.queueSummary(engine: harness.engine)
        XCTAssertEqual(empty, SafariBrowserDelivery.BrowserQueueSummary(queuedBytes: 0, hasQueuedItems: false))

        let store = try SafariBrowserStore(root: root)
        try store.setConfirmed(true)
        let generation = try XCTUnwrap(self.hello(store, projection)["destination_generation"] as? String)
        _ = try store.exchange(connection: "test", frame: self.batch(generation: generation), projection: projection)
        let drained = await SafariBrowserDelivery.drain(engine: harness.engine, store: store)
        XCTAssertTrue(drained)

        let queued = await SafariBrowserDelivery.queueSummary(engine: harness.engine)
        XCTAssertGreaterThan(queued.queuedBytes, 0)
        XCTAssertTrue(queued.hasQueuedItems)

        // Negative twin: an item in `.attention` still reports queuedBytes > 0 for status,
        // but hasQueuedItems is false so the 5 s idle loop does not repeatedly kick the engine.
        let spool = TransferSpool(rootURL: spoolRoot)
        let stored = try XCTUnwrap(try spool.initialize().queued.first)
        _ = try spool.moveQueuedItemToAttention(stored, reason: "test", detail: "test", now: Date())
        let attentionHarness = makeTransferCutoverHarness(rootURL: spoolRoot)
        try await attentionHarness.engine.initialize()

        let attention = await SafariBrowserDelivery.queueSummary(engine: attentionHarness.engine)
        XCTAssertEqual(attention.queuedBytes, queued.queuedBytes)
        XCTAssertFalse(attention.hasQueuedItems)
    }
}

private nonisolated final class NSLockBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { self.lock.lock(); defer { self.lock.unlock() }; return self.value }
    func set(_ value: T) { self.lock.lock(); self.value = value; self.lock.unlock() }
    func mutate(_ body: (inout T) -> Void) { self.lock.lock(); body(&self.value); self.lock.unlock() }
}
