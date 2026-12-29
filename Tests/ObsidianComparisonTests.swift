// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest
@testable import solstone_swift

final class ObsidianComparisonTests: XCTestCase {
    private func stamp(_ time: Int64) -> ObsidianStamp { ObsidianStamp(epochSeconds: time, timeZone: TimeZone(identifier: "America/Denver")!) }
    private func note(_ path: String, _ text: String, id: Int? = 1, time: Int64 = 1_700_000_100) -> ObsidianWalkedNote {
        ObsidianWalkedNote(relativePath: path, documentIdentifier: id, mtimeMs: time * 1000,
            size: Int64(text.utf8.count), content: .sendable(text: text, contentHash: ObsidianWire.sha256Hex(Data(text.utf8))))
    }
    private func scan(_ vault: ObsidianVaultState, _ notes: [ObsidianWalkedNote], at time: Int64) throws -> ObsidianVaultState {
        try ObsidianComparison.reduce(vault, snapshot: ObsidianWalkSnapshot(notes: notes,
            unavailableCount: 0, tooLargeCount: 0, duration: 0.01), observed: self.stamp(time))
    }
    private func empty() -> ObsidianVaultState { ObsidianVaultState(id: "vault", folderName: "Notes") }
    private func established() throws -> ObsidianVaultState {
        var vault = try self.scan(self.empty(), [self.note("A.md", "original")], at: 1_700_000_110)
        vault.pendingChanges = []
        vault.table["A.md"]?.lastImmutableWindowStart = self.stamp(1_700_000_100).window.startEpochSeconds
        return vault
    }

    func testEmptyBaselineIsNotRepeatedWhenFirstNewNoteAppears() throws {
        var vault = try self.scan(self.empty(), [], at: 1_700_000_100)
        XCTAssertTrue(vault.baselineCompleted)
        vault = try self.scan(vault, [self.note("new.md", "new")], at: 1_700_000_500)
        XCTAssertEqual(vault.unappliedIntakeOps.map(\.kind), [.seed, .keep])
        XCTAssertEqual(vault.unappliedIntakeOps.map(\.sequence), [1, 2])
    }

    func testRenameEditRenameKeepsStableIdentityAndOriginalPreviousPath() throws {
        var vault = try self.established()
        let logicalID = vault.table["A.md"]?.logicalID
        vault = try self.scan(vault, [self.note("B.md", "original")], at: 1_700_000_500)
        vault = try self.scan(vault, [self.note("B.md", "edited", time: 1_700_000_510)], at: 1_700_000_515)
        vault = try self.scan(vault, [self.note("C.md", "edited", time: 1_700_000_510)], at: 1_700_000_520)
        XCTAssertEqual(vault.table["C.md"]?.logicalID, logicalID)
        XCTAssertEqual(vault.pendingChanges.count, 1)
        XCTAssertEqual(vault.pendingChanges.first?.change, .renamed)
        XCTAssertEqual(vault.pendingChanges.first?.previousPath, "A.md")
        XCTAssertEqual(vault.pendingChanges.first?.path, "C.md")
        XCTAssertEqual(vault.pendingChanges.first?.text, "edited")
    }

    func testExistingEditThenRemovalEmitsRemovalButFirstSightThenRemovalDrops() throws {
        var vault = try self.established()
        vault = try self.scan(vault, [self.note("A.md", "edit", time: 1_700_000_500)], at: 1_700_000_505)
        vault = try self.scan(vault, [], at: 1_700_000_510)
        vault = try self.scan(vault, [], at: 1_700_000_515)
        XCTAssertEqual(vault.pendingChanges.map(\.change), [.removed])
        XCTAssertEqual(vault.pendingChanges.first?.changedAt, self.stamp(1_700_000_510))
        XCTAssertEqual(vault.pendingChanges.first?.observedAt, self.stamp(1_700_000_510))
        var fresh = try self.scan(self.empty(), [], at: 1_700_000_100)
        fresh = try self.scan(fresh, [self.note("new.md", "new", time: 1_700_000_500)], at: 1_700_000_505)
        fresh = try self.scan(fresh, [], at: 1_700_000_510)
        fresh = try self.scan(fresh, [], at: 1_700_000_515)
        XCTAssertTrue(fresh.pendingChanges.isEmpty)
    }

    func testOversizedMoveRetainsRepresentedPathUntilReadableAgain() throws {
        var vault = try self.established()
        let logicalID = vault.table["A.md"]?.logicalID
        let tooLarge = ObsidianWalkedNote(relativePath: "B.md", documentIdentifier: 1,
            mtimeMs: 1_700_000_500_000, size: 5_000_000, content: .tooLarge(bytes: 5_000_000))
        vault = try self.scan(vault, [tooLarge], at: 1_700_000_505)
        XCTAssertEqual(vault.table["B.md"]?.representedPath, "A.md")
        XCTAssertTrue(vault.pendingChanges.isEmpty)
        vault = try self.scan(vault, [self.note("B.md", "small again", time: 1_700_000_510)], at: 1_700_000_515)
        XCTAssertEqual(vault.pendingChanges.first?.change, .renamed)
        XCTAssertEqual(vault.pendingChanges.first?.previousPath, "A.md")
        XCTAssertEqual(vault.pendingChanges.first?.logicalKey, logicalID)
    }

    func testEscapedLineLimitDoesNotKeepOrCountOversizeAndOtherNoteProceeds() throws {
        let baseline = try self.scan(self.empty(), [], at: 1_700_000_100)
        let text = String(repeating: "\u{0}", count: ObsidianWire.maxNoteBytes)
        let result = try self.scan(baseline, [self.note("huge.md", text), self.note("fit.md", "fits", id: 2)], at: 1_700_000_500)
        XCTAssertEqual(result.pendingChanges.map(\.path), ["fit.md"])
        XCTAssertNil(result.table["huge.md"]?.representedPath)
        XCTAssertFalse(result.table["huge.md"]?.intakeKept ?? true)
        XCTAssertEqual(result.unappliedIntakeOps.filter { $0.kind == .keep }.count, 1)
        XCTAssertEqual(result.tooLargeCount, 1)
    }

    func testUnidentifiedUnavailableCandidateHoldsMissingConfirmation() throws {
        var vault = try self.established()
        let unavailable = ObsidianWalkedNote(relativePath: "maybe-moved.md", documentIdentifier: nil,
            mtimeMs: 0, size: 0, content: .unavailable)
        vault = try self.scan(vault, [unavailable], at: 1_700_000_500)
        vault = try self.scan(vault, [unavailable], at: 1_700_000_600)
        XCTAssertNotNil(vault.table["A.md"])
        XCTAssertNil(vault.table["A.md"]?.firstMissingStamp)
        XCTAssertFalse(vault.pendingChanges.contains { $0.change == .removed })
        vault = try self.scan(vault, [self.note("maybe-moved.md", "original", id: nil)], at: 1_700_000_610)
        XCTAssertNil(vault.table["A.md"])
        XCTAssertEqual(vault.pendingChanges.first?.change, .renamed)
        XCTAssertEqual(vault.pendingChanges.first?.previousPath, "A.md")
        XCTAssertFalse(vault.unappliedIntakeOps.contains { $0.kind == .keep })
    }

    func testDuplicateFilesystemObservationsRejectTheScanWithoutTrapping() throws {
        let vault = try self.established()
        let duplicate = ObsidianWalkedNote(relativePath: "A.md", documentIdentifier: nil,
            mtimeMs: 0, size: 0, content: .unavailable)
        XCTAssertThrowsError(try self.scan(vault, [self.note("A.md", "original"), duplicate], at: 1_700_000_500))
    }

    func testPlaceholderCannotEraseIdentityBeforeAnUnavailableMove() throws {
        var vault = try self.established()
        let logicalID = vault.table["A.md"]?.logicalID
        let placeholder = ObsidianWalkedNote(relativePath: "A.md", documentIdentifier: nil,
            mtimeMs: 0, size: 0, content: .unavailable)
        vault = try self.scan(vault, [placeholder], at: 1_700_000_500)
        XCTAssertEqual(vault.table["A.md"]?.documentIdentifier, 1)
        let moved = ObsidianWalkedNote(relativePath: "B.md", documentIdentifier: 1,
            mtimeMs: 1_700_000_510_000, size: 5_000_000, content: .tooLarge(bytes: 5_000_000))
        vault = try self.scan(vault, [moved], at: 1_700_000_515)
        vault = try self.scan(vault, [moved], at: 1_700_000_520)
        XCTAssertNil(vault.table["A.md"])
        XCTAssertEqual(vault.table["B.md"]?.representedPath, "A.md")
        XCTAssertEqual(vault.table["B.md"]?.logicalID, logicalID)
        XCTAssertTrue(vault.pendingChanges.isEmpty)
        vault = try self.scan(vault, [self.note("B.md", "readable", time: 1_700_000_525)], at: 1_700_000_530)
        XCTAssertEqual(vault.pendingChanges.first?.change, .renamed)
        XCTAssertEqual(vault.pendingChanges.first?.previousPath, "A.md")
        XCTAssertEqual(vault.pendingChanges.first?.logicalKey, logicalID)
        XCTAssertFalse(vault.unappliedIntakeOps.contains { $0.kind == .keep })
    }

    func testUnsentFirstSightIsDroppedAcrossWindows() throws {
        var vault = try self.scan(self.empty(), [], at: 1_700_000_100)
        vault = try self.scan(vault, [self.note("new.md", "new", time: 1_700_000_500)], at: 1_700_000_505)
        vault = try self.scan(vault, [self.note("new.md", "edit", time: 1_700_000_900)], at: 1_700_000_905)
        XCTAssertEqual(vault.pendingChanges.count, 2)
        vault = try self.scan(vault, [], at: 1_700_000_910)
        vault = try self.scan(vault, [], at: 1_700_000_915)
        XCTAssertTrue(vault.pendingChanges.isEmpty)
    }

    @MainActor
    func testCounterSequencePreventsRenameReplayFromRemovingReusedPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let intake = SourceIntakeStore(directoryURL: root)
        let time = Date(timeIntervalSince1970: 1_700_000_100)
        let operations = [
            ObsidianUnappliedIntakeOp(hash: "", intakeTime: time, sequence: 1, kind: .seed, baselineHashes: ["A"]),
            ObsidianUnappliedIntakeOp(hash: "B", intakeTime: time, sequence: 2, kind: .move, previousHash: "A"),
            ObsidianUnappliedIntakeOp(hash: "A", intakeTime: time, sequence: 3, kind: .keep)
        ]
        for operation in operations { XCTAssertEqual(intake.applyObsidianOperations(vaultID: "vault", operations: [operation]), 1) }
        let writes = intake.writeCount
        XCTAssertEqual(intake.applyObsidianOperations(vaultID: "vault", operations: operations), 3)
        XCTAssertEqual(intake.writeCount, writes, "a replay of applied operations does not write")
        guard case .ready(let snapshot) = intake.load() else { return XCTFail("intake unavailable") }
        XCTAssertEqual(snapshot.obsidian.total, 1)
        XCTAssertEqual(snapshot.obsidian.last, time)
        XCTAssertEqual(intake.applyObsidianOperations(vaultID: "vault", operations: [
            ObsidianUnappliedIntakeOp(hash: "C", intakeTime: time, sequence: 4, kind: .keep),
            ObsidianUnappliedIntakeOp(hash: "missing", intakeTime: time, sequence: 6),
        ]), 1, "an operation out of sequence stops the run after the ones before it")
    }

    func testCrossWindowPendingGraceEmitsOnlyRemoved() throws {
        let outbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outbox) }

        var vault = try self.scan(self.empty(), [self.note("A.md", "original", id: 1, time: 1_700_000_100)], at: 1_700_000_110)
        vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
        XCTAssertEqual(vault.outboxItems.count, 1)
        XCTAssertTrue(vault.pendingChanges.isEmpty)

        // Two unsent edits across separate open windows (W1 and W2), then deleted in W3.
        vault = try self.scan(vault, [self.note("A.md", "edit1", id: 1, time: 1_700_000_500)], at: 1_700_000_505)
        vault = try self.scan(vault, [self.note("A.md", "edit2", id: 1, time: 1_700_000_800)], at: 1_700_000_805)
        XCTAssertEqual(vault.pendingChanges.count, 2)
        vault = try self.scan(vault, [], at: 1_700_001_050)
        vault = try self.scan(vault, [], at: 1_700_001_060)

        XCTAssertEqual(vault.foundNotesCount, 0)
        XCTAssertEqual(vault.pendingChanges.count, 1)
        let pending = try XCTUnwrap(vault.pendingChanges.first)
        XCTAssertEqual(pending.change, .removed)
        XCTAssertEqual(pending.path, "A.md")
        XCTAssertNil(pending.previousPath)
        XCTAssertNil(pending.text)
        XCTAssertNil(pending.contentHash)
        XCTAssertEqual(pending.changedAt, self.stamp(1_700_001_050))
        XCTAssertEqual(pending.observedAt, self.stamp(1_700_001_050))

        vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_002_000), directory: outbox).vault
        XCTAssertEqual(vault.outboxItems.count, 2)
        let added = try XCTUnwrap(vault.outboxItems.last)
        let data = try Data(contentsOf: outbox.appendingPathComponent("\(added.itemID.uuidString).jsonl"))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 1)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(json["change"] as? String, "removed")
        XCTAssertEqual(json["path"] as? String, "A.md")
        XCTAssertTrue(json["previous_path"] is NSNull)
        XCTAssertTrue(json["text"] is NSNull)
        XCTAssertTrue(json["content_hash"] is NSNull)
        XCTAssertEqual(json["changed_at"] as? String, self.stamp(1_700_001_050).rfc3339)
    }

    private func withTempOutbox(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    private func readLines(outbox: URL, item: ObsidianOutboxItem) throws -> [[String: Any]] {
        let data = try Data(contentsOf: outbox.appendingPathComponent("\(item.itemID.uuidString).jsonl"))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        return try text.split(separator: "\n", omittingEmptySubsequences: true).map { line in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }

    func testMultiWindowNeverSealedDeletionDropsAllAndPacksNothing() throws {
        try self.withTempOutbox { outbox in
            var vault = try self.scan(self.empty(), [], at: 1_700_000_100)
            vault = try self.scan(vault, [self.note("draft.md", "v1", id: 1, time: 1_700_000_500)], at: 1_700_000_505)
            vault = try self.scan(vault, [self.note("draft.md", "v2", id: 1, time: 1_700_000_800)], at: 1_700_000_805)
            XCTAssertEqual(vault.pendingChanges.count, 2)
            vault = try self.scan(vault, [], at: 1_700_001_050)
            vault = try self.scan(vault, [], at: 1_700_001_060)
            XCTAssertTrue(vault.pendingChanges.isEmpty)
            XCTAssertEqual(vault.foundNotesCount, 0)
            let packed = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_002_000), directory: outbox)
            XCTAssertFalse(packed.changed)
            XCTAssertTrue(packed.vault.outboxItems.isEmpty)
            let files = try FileManager.default.contentsOfDirectory(atPath: outbox.path)
            XCTAssertTrue(files.isEmpty)
        }
    }

    func testRenameAcrossWindowsBeforeDeletionTargetsLastSealedPath() throws {
        try self.withTempOutbox { outbox in
            // 1. Never-sealed rename across windows then deleted emits nothing.
            var fresh = try self.scan(self.empty(), [], at: 1_700_000_100)
            fresh = try self.scan(fresh, [self.note("A.md", "v1", id: 1, time: 1_700_000_410)], at: 1_700_000_420)
            fresh = try self.scan(fresh, [self.note("B.md", "v1", id: 1, time: 1_700_000_410)], at: 1_700_000_720)
            fresh = try self.scan(fresh, [], at: 1_700_000_730)
            fresh = try self.scan(fresh, [], at: 1_700_000_740)
            XCTAssertTrue(fresh.pendingChanges.isEmpty)

            // 2. W1 seals A while A -> B is pending in W2: B records W1 and "A.md"; deleting B emits only removed A.md.
            //    Deleting a never-sealed A2 at A after W1 closes emits zero lines.
            var vault = try self.scan(self.empty(), [self.note("A.md", "v1", id: 1, time: 1_700_000_410)], at: 1_700_000_420)
            vault = try self.scan(vault, [self.note("B.md", "v1", id: 1, time: 1_700_000_410)], at: 1_700_000_720)
            // Pack at 1_700_000_800: closes W1 (close 790) while leaving W2 (close 1090) open.
            vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_800), directory: outbox).vault
            XCTAssertEqual(vault.table["B.md"]?.lastImmutableWindowStart, 1_700_000_400)
            XCTAssertEqual(vault.table["B.md"]?.lastImmutablePath, "A.md")
            XCTAssertEqual(vault.pendingChanges.count, 1)

            // Branch: delete B while no A2 exists -> only removed A.md.
            var deletedB = try self.scan(vault, [], at: 1_700_001_050)
            deletedB = try self.scan(deletedB, [], at: 1_700_001_060)
            XCTAssertEqual(deletedB.pendingChanges.count, 1)
            XCTAssertEqual(deletedB.pendingChanges.first?.change, .removed)
            XCTAssertEqual(deletedB.pendingChanges.first?.path, "A.md")

            // Branch: create never-sealed A2 at A after W1 closes while B lives, then delete A2 -> zero lines for A2.
            vault = try self.scan(vault, [
                self.note("B.md", "v1", id: 1, time: 1_700_000_410),
                self.note("A.md", "a2", id: 2, time: 1_700_000_810)
            ], at: 1_700_000_820)
            vault = try self.scan(vault, [self.note("B.md", "v1", id: 1, time: 1_700_000_410)], at: 1_700_000_830)
            vault = try self.scan(vault, [self.note("B.md", "v1", id: 1, time: 1_700_000_410)], at: 1_700_000_840)
            XCTAssertFalse(vault.pendingChanges.contains { $0.change == .removed })
            XCTAssertEqual(vault.pendingChanges.map(\.path), ["B.md"])
        }
    }

    func testPathReuseAndSlotAdoptionAndLexicalOrder() throws {
        try self.withTempOutbox { outbox in
            // Base: A sealed in W0 -> A -> B pending in W1 -> live A2 created at A in W1.
            var base = try self.scan(self.empty(), [self.note("A.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_110)
            base = try ObsidianWindowPacker.pack(base, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            base = try self.scan(base, [self.note("B.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_500)
            base = try self.scan(base, [
                self.note("B.md", "orig", id: 1, time: 1_700_000_100),
                self.note("A.md", "a2", id: 2, time: 1_700_000_510)
            ], at: 1_700_000_515)

            // Deleting B keeps A2 with no removed A; deleting A2 before packing emits removed A.
            var adopted = try self.scan(base, [self.note("A.md", "a2", id: 2, time: 1_700_000_510)], at: 1_700_000_520)
            adopted = try self.scan(adopted, [self.note("A.md", "a2", id: 2, time: 1_700_000_510)], at: 1_700_000_525)
            XCTAssertFalse(adopted.pendingChanges.contains { $0.change == .removed })
            XCTAssertEqual(adopted.pendingChanges.map(\.path), ["A.md"])
            XCTAssertEqual(adopted.table["A.md"]?.lastImmutablePath, "A.md")
            XCTAssertEqual(adopted.table["A.md"]?.lastImmutableWindowStart, 1_700_000_100)

            // (a) Slot-transferred A2 renamed A -> D in same window emits renamed A -> D (never bare changed D).
            let renamed = try self.scan(adopted, [self.note("D.md", "a2", id: 2, time: 1_700_000_510)], at: 1_700_000_530)
            XCTAssertEqual(renamed.pendingChanges.count, 1)
            XCTAssertEqual(renamed.pendingChanges.first?.change, .renamed)
            XCTAssertEqual(renamed.pendingChanges.first?.previousPath, "A.md")
            XCTAssertEqual(renamed.pendingChanges.first?.path, "D.md")
            XCTAssertEqual(renamed.pendingChanges.first?.firstSight, false)

            // Deleting adopted A2 emits removed A.
            var deletedAdopted = try self.scan(adopted, [], at: 1_700_000_530)
            deletedAdopted = try self.scan(deletedAdopted, [], at: 1_700_000_535)
            XCTAssertEqual(deletedAdopted.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(deletedAdopted.pendingChanges.map(\.path), ["A.md"])

            // Same-scan deletion emits exactly one removal in both lexical orders (a.md -> b.md and z.md -> a.md).
            for (origin, moved) in [("a.md", "b.md"), ("z.md", "a.md")] {
                var v = try self.scan(self.empty(), [self.note(origin, "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_110)
                v = try ObsidianWindowPacker.pack(v, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
                v = try self.scan(v, [self.note(moved, "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_500)
                v = try self.scan(v, [
                    self.note(moved, "orig", id: 1, time: 1_700_000_100),
                    self.note(origin, "new", id: 2, time: 1_700_000_510)
                ], at: 1_700_000_515)
                v = try self.scan(v, [], at: 1_700_000_520)
                v = try self.scan(v, [], at: 1_700_000_525)
                XCTAssertEqual(v.pendingChanges.count, 1, "expected one removal for \(origin) -> \(moved)")
                XCTAssertEqual(v.pendingChanges.first?.change, .removed)
                XCTAssertEqual(v.pendingChanges.first?.path, origin)
            }

            // (b) Unrepresented A2 (tooLarge, distinct docID) does not suppress removed A.
            var unrep = try self.scan(self.empty(), [self.note("A.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_110)
            unrep = try ObsidianWindowPacker.pack(unrep, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            unrep = try self.scan(unrep, [self.note("B.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_500)
            let big = ObsidianWalkedNote(relativePath: "A.md", documentIdentifier: 2,
                mtimeMs: 1_700_000_510_000, size: 5_000_000, content: .tooLarge(bytes: 5_000_000))
            unrep = try self.scan(unrep, [self.note("B.md", "orig", id: 1, time: 1_700_000_100), big], at: 1_700_000_515)
            unrep = try self.scan(unrep, [big], at: 1_700_000_520)
            unrep = try self.scan(unrep, [big], at: 1_700_000_525)
            XCTAssertEqual(unrep.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(unrep.pendingChanges.map(\.path), ["A.md"])

            // (c) Slot-transferred A2 with mtime in W_old <= W0 is re-stamped past W0.
            var oldMtime = try self.scan(self.empty(), [self.note("A.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_110)
            oldMtime = try ObsidianWindowPacker.pack(oldMtime, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            oldMtime = try self.scan(oldMtime, [self.note("B.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_500)
            let a2Old = self.note("A.md", "backdated", id: 2, time: 1_700_000_120)
            oldMtime = try self.scan(oldMtime, [self.note("B.md", "orig", id: 1, time: 1_700_000_100), a2Old], at: 1_700_000_510)
            oldMtime = try self.scan(oldMtime, [a2Old], at: 1_700_000_520)
            oldMtime = try self.scan(oldMtime, [a2Old], at: 1_700_000_530)
            XCTAssertEqual(oldMtime.pendingChanges.count, 1)
            let restamped = try XCTUnwrap(oldMtime.pendingChanges.first)
            XCTAssertEqual(restamped.change, .changed)
            XCTAssertEqual(restamped.path, "A.md")
            XCTAssertGreaterThan(restamped.changedAt.window.startEpochSeconds, 1_700_000_100)
            XCTAssertEqual(restamped.changedAt, self.stamp(1_700_000_530))
            XCTAssertEqual(oldMtime.table["A.md"]?.lastReportedTime, 1_700_000_530)
            XCTAssertEqual(oldMtime.table["A.md"]?.lastReportedWindowKey, self.stamp(1_700_000_530).window.key)

            // (d) Sealed occupant with no pending change at origin and lastImmutableWindowStart <= imm:
            //     contentIsCurrent == true emits fresh .changed in W1; contentIsCurrent == false forces re-read.
            var sealedOcc = try self.established()
            var movedRec = try XCTUnwrap(sealedOcc.table.removeValue(forKey: "A.md"))
            movedRec.path = "B.md"
            movedRec.representedPath = "B.md"
            movedRec.lastImmutablePath = "A.md"
            sealedOcc.table["B.md"] = movedRec
            sealedOcc.table["A.md"] = ObsidianNoteRecord(path: "A.md", documentIdentifier: 2, mtimeMs: 1_700_000_100_000,
                sizeBytes: 3, contentHash: ObsidianWire.sha256Hex(Data("occ".utf8)), text: "occ",
                lastReportedTime: 1_700_000_100, lastReportedWindowKey: self.stamp(1_700_000_100).window.key,
                firstObservedMissingAt: nil, logicalID: "occ-1", representedPath: "A.md",
                intakeKept: true, contentIsCurrent: true, firstMissingStamp: nil,
                lastImmutableWindowStart: 1_700_000_100, lastImmutablePath: "A.md")
            sealedOcc = try self.scan(sealedOcc, [self.note("A.md", "occ", id: 2, time: 1_700_000_100)], at: 1_700_000_520)
            sealedOcc = try self.scan(sealedOcc, [self.note("A.md", "occ", id: 2, time: 1_700_000_100)], at: 1_700_000_530)
            XCTAssertEqual(sealedOcc.pendingChanges.map(\.change), [.changed])
            XCTAssertEqual(sealedOcc.pendingChanges.first?.logicalKey, "occ-1")
            XCTAssertEqual(sealedOcc.pendingChanges.first?.changedAt, self.stamp(1_700_000_530))

            var staleOcc = try self.established()
            var movedRec2 = try XCTUnwrap(staleOcc.table.removeValue(forKey: "A.md"))
            movedRec2.path = "B.md"
            movedRec2.representedPath = "B.md"
            movedRec2.lastImmutablePath = "A.md"
            staleOcc.table["B.md"] = movedRec2
            staleOcc.table["A.md"] = ObsidianNoteRecord(path: "A.md", documentIdentifier: 2, mtimeMs: 1_700_000_100_000,
                sizeBytes: 3, contentHash: "oldhash", text: "", lastReportedTime: 1_700_000_100,
                lastReportedWindowKey: self.stamp(1_700_000_100).window.key, firstObservedMissingAt: nil,
                logicalID: "occ-2", representedPath: "A.md", intakeKept: true, contentIsCurrent: false,
                firstMissingStamp: nil, lastImmutableWindowStart: 1_700_000_100, lastImmutablePath: "A.md")
            let unavail = ObsidianWalkedNote(relativePath: "A.md", documentIdentifier: 2,
                mtimeMs: 1_700_000_100_000, size: 3, content: .unavailable)
            staleOcc = try self.scan(staleOcc, [unavail], at: 1_700_000_520)
            staleOcc = try self.scan(staleOcc, [unavail], at: 1_700_000_530)
            XCTAssertTrue(staleOcc.pendingChanges.isEmpty)
            XCTAssertEqual(staleOcc.table["A.md"]?.contentIsCurrent, false)
            XCTAssertEqual(staleOcc.table["A.md"]?.mtimeMs, Int64.min)
            XCTAssertEqual(staleOcc.table["A.md"]?.contentHash, "")
        }
    }

    func testDoubleSealedDisplacementAndSameWindowCollapse() throws {
        try self.withTempOutbox { outbox in
            var vault = try self.scan(self.empty(), [
                self.note("A.md", "a", id: 1, time: 1_700_000_100),
                self.note("C.md", "c", id: 2, time: 1_700_000_100)
            ], at: 1_700_000_110)
            vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            let logicalC = try XCTUnwrap(vault.table["C.md"]?.logicalID)

            // A -> B, then C -> A, then B deleted.
            vault = try self.scan(vault, [
                self.note("B.md", "a", id: 1, time: 1_700_000_100),
                self.note("C.md", "c", id: 2, time: 1_700_000_100)
            ], at: 1_700_000_500)
            vault = try self.scan(vault, [
                self.note("B.md", "a", id: 1, time: 1_700_000_100),
                self.note("A.md", "c", id: 2, time: 1_700_000_100)
            ], at: 1_700_000_510)
            vault = try self.scan(vault, [self.note("A.md", "c", id: 2, time: 1_700_000_100)], at: 1_700_000_520)
            vault = try self.scan(vault, [self.note("A.md", "c", id: 2, time: 1_700_000_100)], at: 1_700_000_525)
            XCTAssertFalse(vault.pendingChanges.contains { $0.change == .removed })
            XCTAssertEqual(vault.table["A.md"]?.lastImmutablePath, "C.md")
            XCTAssertEqual(vault.table["A.md"]?.displacedImmutablePaths, ["A.md"])

            // 1. If C seals at A, deleting A emits only removed A.
            var sealed = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_800), directory: outbox).vault
            XCTAssertEqual(sealed.table["A.md"]?.lastImmutablePath, "A.md")
            XCTAssertNil(sealed.table["A.md"]?.displacedImmutablePaths)
            sealed = try self.scan(sealed, [], at: 1_700_000_810)
            sealed = try self.scan(sealed, [], at: 1_700_000_820)
            XCTAssertEqual(sealed.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(sealed.pendingChanges.map(\.path), ["A.md"])

            // 2. If C is deleted before packing, both removed A and removed C are emitted.
            var deleted = try self.scan(vault, [], at: 1_700_000_530)
            deleted = try self.scan(deleted, [], at: 1_700_000_535)
            XCTAssertEqual(deleted.pendingChanges.map(\.change), [.removed, .removed])
            XCTAssertEqual(Set(deleted.pendingChanges.map(\.path)), ["A.md", "C.md"])

            // 3. Same-window C -> A -> D emits renamed C -> D plus removed A (fresh logicalKey).
            let chained = try self.scan(vault, [self.note("D.md", "c", id: 2, time: 1_700_000_100)], at: 1_700_000_540)
            XCTAssertNil(chained.table["D.md"]?.displacedImmutablePaths)
            XCTAssertEqual(chained.pendingChanges.count, 2)
            let renameLine = try XCTUnwrap(chained.pendingChanges.first { $0.change == .renamed })
            XCTAssertEqual(renameLine.previousPath, "C.md")
            XCTAssertEqual(renameLine.path, "D.md")
            let removedChain = try XCTUnwrap(chained.pendingChanges.first { $0.change == .removed })
            XCTAssertEqual(removedChain.path, "A.md")
            XCTAssertNotEqual(removedChain.logicalKey, logicalC)
            XCTAssertEqual(removedChain.replacesImmutableWindowStart, 1_700_000_100)

            // 4. Same-window away-and-back C -> A -> C emits changed C plus removed A (fresh logicalKey).
            let roundTrip = try self.scan(vault, [self.note("C.md", "c", id: 2, time: 1_700_000_100)], at: 1_700_000_540)
            XCTAssertNil(roundTrip.table["C.md"]?.displacedImmutablePaths)
            XCTAssertEqual(roundTrip.pendingChanges.count, 2)
            let changedLine = try XCTUnwrap(roundTrip.pendingChanges.first { $0.change == .changed })
            XCTAssertEqual(changedLine.path, "C.md")
            XCTAssertNil(changedLine.previousPath)
            let removedBack = try XCTUnwrap(roundTrip.pendingChanges.first { $0.change == .removed })
            XCTAssertEqual(removedBack.path, "A.md")
            XCTAssertNotEqual(removedBack.logicalKey, logicalC)
        }
    }

    func testDeleteRecreateRenamedOverRemovedAndMaxLineBytes() throws {
        try self.withTempOutbox { outbox in
            var sealed = try self.scan(self.empty(), [self.note("A.md", "v1", id: 1, time: 1_700_000_100)], at: 1_700_000_110)
            sealed = try ObsidianWindowPacker.pack(sealed, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            // Delete A in W1 -> pending removed A in W1.
            var delW1 = try self.scan(sealed, [], at: 1_700_000_500)
            delW1 = try self.scan(delW1, [], at: 1_700_000_510)
            XCTAssertEqual(delW1.pendingChanges.map(\.change), [.removed])

            // 1. Cross-window: A2 created W2, deleted W3 -> keeps W1 removed A and drops W2 A2.
            var cross = try self.scan(delW1, [self.note("A.md", "a2", id: 2, time: 1_700_000_800)], at: 1_700_000_805)
            cross = try self.scan(cross, [], at: 1_700_001_050)
            cross = try self.scan(cross, [], at: 1_700_001_060)
            XCTAssertEqual(cross.pendingChanges.count, 1)
            XCTAssertEqual(cross.pendingChanges.first?.change, .removed)
            XCTAssertEqual(cross.pendingChanges.first?.changedAt.window.startEpochSeconds, 1_700_000_400)

            // 2. Same-window: A2 created W1 overwrites removed A (1 line in W1); deleting A2 in W2 emits removed A.
            var same = try self.scan(delW1, [self.note("A.md", "a2", id: 2, time: 1_700_000_520)], at: 1_700_000_525)
            XCTAssertEqual(same.pendingChanges.count, 1)
            XCTAssertEqual(same.pendingChanges.first?.change, .changed)
            XCTAssertEqual(same.pendingChanges.first?.firstSight, false)
            let packedSame = try ObsidianWindowPacker.pack(same, now: Date(timeIntervalSince1970: 1_700_000_800), directory: outbox).vault
            let lines = try self.readLines(outbox: outbox, item: try XCTUnwrap(packedSame.outboxItems.last))
            XCTAssertEqual(lines.count, 1)
            XCTAssertEqual(lines[0]["change"] as? String, "changed")
            XCTAssertEqual(lines[0]["path"] as? String, "A.md")
            same = try self.scan(same, [], at: 1_700_000_810)
            same = try self.scan(same, [], at: 1_700_000_820)
            XCTAssertEqual(same.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(same.pendingChanges.map(\.path), ["A.md"])

            // 3. A2 exceeding maxLineBytes increments tooLargeCount and leaves pending removed A intact.
            let hugeText = String(repeating: "\u{0}", count: ObsidianWire.maxNoteBytes)
            let huge = try self.scan(delW1, [self.note("A.md", hugeText, id: 2, time: 1_700_000_520)], at: 1_700_000_525)
            XCTAssertEqual(huge.tooLargeCount, 1)
            XCTAssertEqual(huge.pendingChanges, delW1.pendingChanges)

            // 4. Same-window unsealed renamed old -> A onto removed A emits changed A (firstSight = false, adopts slot).
            var unsealedSame = try self.scan(delW1, [self.note("old.md", "tmp", id: 3, time: 1_700_000_520)], at: 1_700_000_525)
            unsealedSame = try self.scan(unsealedSame, [self.note("A.md", "tmp", id: 3, time: 1_700_000_520)], at: 1_700_000_530)
            XCTAssertEqual(unsealedSame.pendingChanges.count, 1)
            XCTAssertEqual(unsealedSame.pendingChanges.first?.change, .changed)
            XCTAssertEqual(unsealedSame.pendingChanges.first?.path, "A.md")
            XCTAssertEqual(unsealedSame.pendingChanges.first?.firstSight, false)
            XCTAssertEqual(unsealedSame.table["A.md"]?.lastImmutablePath, "A.md")
            XCTAssertEqual(unsealedSame.table["A.md"]?.lastImmutableWindowStart, 1_700_000_100)

            // 5. Cross-window unsealed renamed old (W0) -> A onto removed A (W1) defers in W1 without mutating table or intake,
            //    and bumps to observed in W2.
            var unsealedCross = try self.scan(delW1, [self.note("old.md", "tmp", id: 3, time: 1_700_000_120)], at: 1_700_000_520)
            let crossBefore = unsealedCross
            let crossDeferred = try self.scan(unsealedCross, [self.note("A.md", "tmp", id: 3, time: 1_700_000_120)], at: 1_700_000_530)
            XCTAssertNotNil(crossDeferred.table["old.md"])
            XCTAssertNil(crossDeferred.table["A.md"])
            XCTAssertEqual(crossDeferred.pendingChanges, crossBefore.pendingChanges)
            XCTAssertEqual(crossDeferred.unappliedIntakeOps.filter { $0.kind == .move }.count,
                           crossBefore.unappliedIntakeOps.filter { $0.kind == .move }.count)
            unsealedCross = try self.scan(crossDeferred, [self.note("A.md", "tmp2", id: 3, time: 1_700_000_525)], at: 1_700_000_810)
            XCTAssertNil(unsealedCross.table["old.md"])
            XCTAssertNotNil(unsealedCross.table["A.md"])
            let crossRename = try XCTUnwrap(unsealedCross.pendingChanges.first { $0.change == .renamed })
            XCTAssertEqual(crossRename.previousPath, "old.md")
            XCTAssertEqual(crossRename.path, "A.md")
            XCTAssertEqual(crossRename.changedAt.window.startEpochSeconds, 1_700_000_700)

            // 6. Sealed old != A renamed old -> A onto removed A (W1) defers in W1, bumps in W2.
            var twoSealed = try self.scan(self.empty(), [
                self.note("A.md", "a", id: 1, time: 1_700_000_100),
                self.note("old.md", "o", id: 2, time: 1_700_000_100)
            ], at: 1_700_000_110)
            twoSealed = try ObsidianWindowPacker.pack(twoSealed, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            twoSealed = try self.scan(twoSealed, [self.note("old.md", "o", id: 2, time: 1_700_000_100)], at: 1_700_000_500)
            twoSealed = try self.scan(twoSealed, [self.note("old.md", "o", id: 2, time: 1_700_000_100)], at: 1_700_000_510)
            let sealedBefore = twoSealed
            let sealedDeferred = try self.scan(twoSealed, [self.note("A.md", "o", id: 2, time: 1_700_000_100)], at: 1_700_000_520)
            XCTAssertNotNil(sealedDeferred.table["old.md"])
            XCTAssertNil(sealedDeferred.table["A.md"])
            XCTAssertEqual(sealedDeferred.pendingChanges, sealedBefore.pendingChanges)
            XCTAssertEqual(sealedDeferred.unappliedIntakeOps.filter { $0.kind == .move }.count, 0)
            let sealedBumped = try self.scan(sealedDeferred, [self.note("A.md", "o2", id: 2, time: 1_700_000_525)], at: 1_700_000_810)
            let sealedRename = try XCTUnwrap(sealedBumped.pendingChanges.first { $0.change == .renamed })
            XCTAssertEqual(sealedRename.previousPath, "old.md")
            XCTAssertEqual(sealedRename.path, "A.md")
            XCTAssertEqual(sealedRename.changedAt.window.startEpochSeconds, 1_700_000_700)
        }
    }

    func testCollisionDeferralAtomicityClockRollbackAndTimeZone() throws {
        // 1. Multi-target deletion defers atomically when target 2 collides, then emits both once observed advances.
        var vault = try self.established()
        var rec = try XCTUnwrap(vault.table.removeValue(forKey: "A.md"))
        rec.path = "X.md"
        rec.representedPath = "X.md"
        rec.lastImmutablePath = "C.md"
        rec.displacedImmutablePaths = ["A.md"]
        vault.table["X.md"] = rec
        let w1Stamp = self.stamp(1_700_000_500)
        let blocker = ObsidianPendingChange(change: .changed, vault: "Notes", path: "A.md", previousPath: nil,
            changedAt: w1Stamp, observedAt: w1Stamp, text: "busy", contentHash: "h",
            logicalKey: "other-note", windowKey: w1Stamp.window.key, documentIdentifier: 99)
        vault.pendingChanges = [blocker]
        vault = try self.scan(vault, [], at: 1_700_000_510)
        vault = try self.scan(vault, [], at: 1_700_000_520)
        XCTAssertNotNil(vault.table["X.md"])
        XCTAssertEqual(vault.table["X.md"]?.firstMissingStamp, self.stamp(1_700_000_510))
        XCTAssertEqual(vault.pendingChanges, [blocker], "target 1 must not be emitted when target 2 defers")

        vault = try self.scan(vault, [], at: 1_700_000_810)
        XCTAssertNil(vault.table["X.md"])
        let removals = vault.pendingChanges.filter { $0.change == .removed }
        XCTAssertEqual(Set(removals.map(\.path)), ["A.md", "C.md"])
        XCTAssertEqual(removals.first { $0.path == "C.md" }?.changedAt, self.stamp(1_700_000_510))
        XCTAssertEqual(removals.first { $0.path == "A.md" }?.changedAt, self.stamp(1_700_000_810))

        // 2. observed.window == lastImmutableWindowStart defers keeping firstMissingStamp, then emits in W1.
        var sameWin = try self.established()
        sameWin = try self.scan(sameWin, [], at: 1_700_000_120)
        sameWin = try self.scan(sameWin, [], at: 1_700_000_130)
        XCTAssertNotNil(sameWin.table["A.md"])
        XCTAssertEqual(sameWin.table["A.md"]?.firstMissingStamp, self.stamp(1_700_000_120))
        XCTAssertTrue(sameWin.pendingChanges.isEmpty)
        sameWin = try self.scan(sameWin, [], at: 1_700_000_500)
        XCTAssertNil(sameWin.table["A.md"])
        XCTAssertEqual(sameWin.pendingChanges.map(\.change), [.removed])
        XCTAssertEqual(sameWin.pendingChanges.first?.changedAt, self.stamp(1_700_000_500))

        // 3. Clock rollback (observed < lastImmutableWindowStart) does not stall.
        var rollback = try self.established()
        rollback = try self.scan(rollback, [], at: 1_699_999_810)
        rollback = try self.scan(rollback, [], at: 1_699_999_820)
        XCTAssertNil(rollback.table["A.md"])
        XCTAssertEqual(rollback.pendingChanges.map(\.change), [.removed])
        XCTAssertEqual(rollback.pendingChanges.first?.changedAt, self.stamp(1_699_999_820))

        // 4. Same window start with different timeZoneIdentifier does not collide.
        var tzVault = try self.established()
        let utcStamp = ObsidianStamp(epochSeconds: 1_700_000_500, timeZone: TimeZone(identifier: "UTC")!)
        let utcEntry = ObsidianPendingChange(change: .changed, vault: "Notes", path: "A.md", previousPath: nil,
            changedAt: utcStamp, observedAt: utcStamp, text: "utc", contentHash: "u",
            logicalKey: "other-utc", windowKey: utcStamp.window.key, documentIdentifier: 77)
        tzVault.pendingChanges = [utcEntry]
        tzVault = try self.scan(tzVault, [], at: 1_700_000_510)
        tzVault = try self.scan(tzVault, [], at: 1_700_000_520)
        XCTAssertNil(tzVault.table["A.md"])
        XCTAssertEqual(tzVault.pendingChanges.filter { $0.change == .removed }.count, 1)

        // 5. Coalescing .removed entries keeps max(replacesImmutableWindowStart).
        var coal = try self.established()
        let priorRem = ObsidianPendingChange(change: .removed, vault: "Notes", path: "A.md", previousPath: nil,
            changedAt: w1Stamp, observedAt: w1Stamp, text: nil, contentHash: nil,
            logicalKey: "prior-rem", windowKey: w1Stamp.window.key, documentIdentifier: nil,
            replacesImmutableWindowStart: 1_700_000_700)
        coal.pendingChanges = [priorRem]
        coal = try self.scan(coal, [], at: 1_700_000_510)
        coal = try self.scan(coal, [], at: 1_700_000_520)
        let remEntries = coal.pendingChanges.filter { $0.change == .removed }
        XCTAssertEqual(remEntries.count, 1)
        XCTAssertEqual(remEntries.first?.replacesImmutableWindowStart, 1_700_000_700)
    }

    func testSingleMissUnknownCandidateAndUnrelatedSiblingPreserved() throws {
        try self.withTempOutbox { outbox in
            var vault = try self.scan(self.empty(), [
                self.note("A.md", "a", id: 1, time: 1_700_000_100),
                self.note("keep.md", "k", id: 2, time: 1_700_000_100)
            ], at: 1_700_000_110)
            vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            vault = try self.scan(vault, [
                self.note("A.md", "a2", id: 1, time: 1_700_000_500),
                self.note("keep.md", "k2", id: 2, time: 1_700_000_500)
            ], at: 1_700_000_505)

            // Single miss keeps pending edit for A.
            vault = try self.scan(vault, [self.note("keep.md", "k2", id: 2, time: 1_700_000_500)], at: 1_700_000_510)
            XCTAssertEqual(vault.pendingChanges.count, 2)
            XCTAssertFalse(vault.pendingChanges.contains { $0.change == .removed })

            // Unknown candidate holds confirmation and keeps pending edit for A.
            let unknown = ObsidianWalkedNote(relativePath: "mystery.md", documentIdentifier: nil,
                mtimeMs: 0, size: 0, content: .unavailable)
            let held = try self.scan(vault, [self.note("keep.md", "k2", id: 2, time: 1_700_000_500), unknown], at: 1_700_000_515)
            XCTAssertEqual(held.pendingChanges.count, 2)
            XCTAssertFalse(held.pendingChanges.contains { $0.change == .removed })

            // Second miss drops A's edit while keeping sibling intact and byte-valid.
            vault = try self.scan(vault, [self.note("keep.md", "k2", id: 2, time: 1_700_000_500)], at: 1_700_000_520)
            vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_800), directory: outbox).vault
            let lines = try self.readLines(outbox: outbox, item: try XCTUnwrap(vault.outboxItems.last))
            XCTAssertEqual(lines.count, 2)
            XCTAssertEqual(lines.first { $0["path"] as? String == "A.md" }?["change"] as? String, "removed")
            XCTAssertEqual(lines.first { $0["path"] as? String == "keep.md" }?["text"] as? String, "k2")
        }
    }

    func testAlreadyPackedOutboxBytesUnchangedOnCrossWindowDelete() throws {
        try self.withTempOutbox { outbox in
            var vault = try self.scan(self.empty(), [self.note("A.md", "original", id: 1, time: 1_700_000_100)], at: 1_700_000_110)
            vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            let frozenItem = try XCTUnwrap(vault.outboxItems.first)
            let frozenURL = outbox.appendingPathComponent("\(frozenItem.itemID.uuidString).jsonl")
            let frozenBytes = try Data(contentsOf: frozenURL)

            vault = try self.scan(vault, [self.note("A.md", "edited", id: 1, time: 1_700_000_500)], at: 1_700_000_505)
            vault = try self.scan(vault, [], at: 1_700_000_800)
            vault = try self.scan(vault, [], at: 1_700_000_810)
            vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_001_500), directory: outbox).vault

            XCTAssertEqual(try Data(contentsOf: frozenURL), frozenBytes)
            XCTAssertEqual(vault.outboxItems.first?.filename, frozenItem.filename)
            XCTAssertEqual(vault.outboxItems.count, 2)
            let lines = try self.readLines(outbox: outbox, item: try XCTUnwrap(vault.outboxItems.last))
            XCTAssertEqual(lines.count, 1)
            XCTAssertEqual(lines[0]["change"] as? String, "removed")
            XCTAssertEqual(lines[0]["path"] as? String, "A.md")
        }
    }

    func testLegacyCompatibilityAndRestartFirstSetup() throws {
        // 1. Literal pre-change store.json omitting new optional fields decodes cleanly.
        let legacyJSON = #"""
        {"version":1,"selectedVaultID":"v","enabled":true,"paused":false,"generation":1,"vaults":{"v":{
        "id":"v","folderName":"Notes","table":{"B.md":{"path":"B.md","documentIdentifier":1,"mtimeMs":1700000100000,
        "sizeBytes":4,"contentHash":"h","text":"orig","lastReportedTime":1700000720,"lastReportedWindowKey":"20231114-152500_300",
        "logicalID":"leg-1","representedPath":"B.md","intakeKept":true,"contentIsCurrent":true,"lastImmutableWindowStart":1700000100}},
        "pendingChanges":[
        {"change":"changed","vault":"Notes","path":"A.md","changedAt":{"epochSeconds":1700000410,"offsetSeconds":-25200,"timeZoneIdentifier":"America/Denver"},
        "observedAt":{"epochSeconds":1700000415,"offsetSeconds":-25200,"timeZoneIdentifier":"America/Denver"},"text":"v2","contentHash":"h2",
        "logicalKey":"leg-1","windowKey":"20231114-152000_300","documentIdentifier":1,"firstSight":false},
        {"change":"renamed","vault":"Notes","path":"B.md","previousPath":"A.md","changedAt":{"epochSeconds":1700000720,"offsetSeconds":-25200,"timeZoneIdentifier":"America/Denver"},
        "observedAt":{"epochSeconds":1700000725,"offsetSeconds":-25200,"timeZoneIdentifier":"America/Denver"},"text":"v2","contentHash":"h2",
        "logicalKey":"leg-1","windowKey":"20231114-152500_300","documentIdentifier":1,"firstSight":false}
        ],"outboxItems":[],"frozenBaselineHashes":[],"unappliedIntakeOps":[],"sameNameChecked":true,
        "unavailableCount":0,"tooLargeCount":0,"foundNotesCount":1,"foundNoteIdentities":["leg-1"],"baselineCompleted":true,"intakeSequence":1}}}
        """#
        let doc = try JSONDecoder().decode(ObsidianStoreDocument.self, from: Data(legacyJSON.utf8))
        var vault = try XCTUnwrap(doc.vaults["v"])
        XCTAssertNil(vault.table["B.md"]?.lastImmutablePath)
        XCTAssertNil(vault.table["B.md"]?.displacedImmutablePaths)
        XCTAssertNil(vault.table["B.md"]?.displacedImmutableWindowStart)
        XCTAssertNil(vault.pendingChanges.first?.replacesImmutableWindowStart)

        // 2. Deleting legacy sealed record with earlier changed A + renamed A -> B emits removed A.
        vault = try self.scan(vault, [], at: 1_700_001_050)
        vault = try self.scan(vault, [], at: 1_700_001_060)
        XCTAssertEqual(vault.pendingChanges.map(\.change), [.removed])
        XCTAssertEqual(vault.pendingChanges.map(\.path), ["A.md"])

        // 3. Legacy .removed omitting replacesImmutableWindowStart overwritten by same-window A2 still emits removed A.
        let legacyRem = ObsidianPendingChange(change: .removed, vault: "Notes", path: "A.md", previousPath: nil,
            changedAt: self.stamp(1_700_000_500), observedAt: self.stamp(1_700_000_500),
            text: nil, contentHash: nil, logicalKey: "old-key", windowKey: self.stamp(1_700_000_500).window.key,
            documentIdentifier: nil, replacesImmutableWindowStart: nil)
        var vRem = try self.scan(self.empty(), [], at: 1_700_000_100)
        vRem.pendingChanges = [legacyRem]
        vRem = try self.scan(vRem, [self.note("A.md", "new", id: 2, time: 1_700_000_510)], at: 1_700_000_515)
        XCTAssertEqual(vRem.pendingChanges.map(\.change), [.changed])
        XCTAssertEqual(vRem.table["A.md"]?.lastImmutablePath, "A.md")
        XCTAssertNil(vRem.table["A.md"]?.lastImmutableWindowStart)
        vRem = try self.scan(vRem, [], at: 1_700_000_810)
        vRem = try self.scan(vRem, [], at: 1_700_000_820)
        XCTAssertEqual(vRem.pendingChanges.map(\.change), [.removed])
        XCTAssertEqual(vRem.pendingChanges.map(\.path), ["A.md"])

        // 4. restartFirstSetup() clears lastImmutablePath and displacedImmutablePaths while preserving pending & outbox.
        var reset = try self.established()
        reset.table["A.md"]?.lastImmutablePath = "A.md"
        reset.table["A.md"]?.displacedImmutablePaths = ["old.md"]
        reset.table["A.md"]?.displacedImmutableWindowStart = 1_700_000_100
        reset.pendingChanges = [legacyRem]
        let outboxItem = ObsidianOutboxItem(itemID: UUID(), filename: "kept.jsonl",
            window: ObsidianWindow(day: "20231114", segment: "151500_300"), createdAt: Date(),
            lineCount: 1, byteCount: 10, sha256Hex: "abc", timeZoneIdentifier: "America/Denver",
            offsetSeconds: -25200, vaultID: "vault", folderName: "Notes")
        reset.outboxItems = [outboxItem]
        reset.restartFirstSetup()
        XCTAssertNil(reset.table["A.md"]?.lastImmutableWindowStart)
        XCTAssertNil(reset.table["A.md"]?.lastImmutablePath)
        XCTAssertNil(reset.table["A.md"]?.displacedImmutablePaths)
        XCTAssertNil(reset.table["A.md"]?.displacedImmutableWindowStart)
        XCTAssertEqual(reset.pendingChanges, [legacyRem])
        XCTAssertEqual(reset.outboxItems, [outboxItem])
    }

    private func unsealedCrossPathTransferBase(outbox: URL, createdAt cMtime: Int64) throws -> ObsidianVaultState {
        var vault = try self.scan(self.empty(), [self.note("A.md", "a", id: 1, time: 1_700_000_100)], at: 1_700_000_110)
        vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
        // W1: A -> B; unsealed C created with cMtime (W1 or backdated W_old < W0).
        vault = try self.scan(vault, [
            self.note("B.md", "a", id: 1, time: 1_700_000_100),
            self.note("C.md", "c", id: 2, time: cMtime)
        ], at: 1_700_000_500)
        // W2: C -> A while B stays alive; then delete B (two misses) so A's slot transfers as displaced.
        vault = try self.scan(vault, [
            self.note("B.md", "a", id: 1, time: 1_700_000_100),
            self.note("A.md", "c", id: 2, time: cMtime)
        ], at: 1_700_000_720)
        vault = try self.scan(vault, [self.note("A.md", "c", id: 2, time: cMtime)], at: 1_700_000_730)
        vault = try self.scan(vault, [self.note("A.md", "c", id: 2, time: cMtime)], at: 1_700_000_740)
        return vault
    }

    func testSlotTransferOntoUnsealedCrossPathOccupant() throws {
        try self.withTempOutbox { outbox in
            let base = try self.unsealedCrossPathTransferBase(outbox: outbox, createdAt: 1_700_000_410)
            XCTAssertNil(base.table["A.md"]?.lastImmutableWindowStart)
            XCTAssertNil(base.table["A.md"]?.lastImmutablePath)
            XCTAssertEqual(base.table["A.md"]?.displacedImmutablePaths, ["A.md"])
            XCTAssertEqual(base.pendingChanges.count, 2)

            // 1. Deleting A before W1 packs emits only removed A.md (no spurious removed C.md).
            var beforePack = try self.scan(base, [], at: 1_700_000_750)
            beforePack = try self.scan(beforePack, [], at: 1_700_000_760)
            XCTAssertEqual(beforePack.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(beforePack.pendingChanges.map(\.path), ["A.md"])

            // 2. Packing W1 (close 790) while W2 (close 1090) stays open records C.md and keeps displaced A.md;
            //    deleting A then emits both removed A.md and removed C.md.
            let packedW1 = try ObsidianWindowPacker.pack(base, now: Date(timeIntervalSince1970: 1_700_000_800), directory: outbox).vault
            XCTAssertEqual(packedW1.table["A.md"]?.lastImmutableWindowStart, 1_700_000_400)
            XCTAssertEqual(packedW1.table["A.md"]?.lastImmutablePath, "C.md")
            XCTAssertEqual(packedW1.table["A.md"]?.displacedImmutablePaths, ["A.md"])
            XCTAssertEqual(packedW1.pendingChanges.map(\.change), [.renamed])
            var deletedAfterW1 = try self.scan(packedW1, [], at: 1_700_000_810)
            deletedAfterW1 = try self.scan(deletedAfterW1, [], at: 1_700_000_820)
            XCTAssertEqual(deletedAfterW1.pendingChanges.map(\.change), [.removed, .removed])
            XCTAssertEqual(Set(deletedAfterW1.pendingChanges.map(\.path)), ["A.md", "C.md"])

            // 3. Packing W2 (renamed C -> A) after W1 clears displacedImmutablePaths.
            let packedW2 = try ObsidianWindowPacker.pack(packedW1, now: Date(timeIntervalSince1970: 1_700_001_100), directory: outbox).vault
            XCTAssertEqual(packedW2.table["A.md"]?.lastImmutableWindowStart, 1_700_000_700)
            XCTAssertEqual(packedW2.table["A.md"]?.lastImmutablePath, "A.md")
            XCTAssertNil(packedW2.table["A.md"]?.displacedImmutablePaths)
            XCTAssertTrue(packedW2.pendingChanges.isEmpty)
        }
    }

    func testBackdatedPackPreservesDisplacedAndSortsWindowsNumerically() throws {
        try self.withTempOutbox { outbox in
            // 1. Backdated C.md in W_old (1_699_999_800 < W0): W_old packs while W2 stays open;
            //    deleting A emits both removed A.md and removed C.md.
            let base = try self.unsealedCrossPathTransferBase(outbox: outbox, createdAt: 1_699_999_850)
            XCTAssertEqual(base.pendingChanges.first { $0.path == "C.md" }?.changedAt.window.startEpochSeconds, 1_699_999_800)
            let packedOld = try ObsidianWindowPacker.pack(base, now: Date(timeIntervalSince1970: 1_700_000_750), directory: outbox).vault
            XCTAssertEqual(packedOld.table["A.md"]?.lastImmutableWindowStart, 1_699_999_800)
            XCTAssertEqual(packedOld.table["A.md"]?.lastImmutablePath, "C.md")
            XCTAssertEqual(packedOld.table["A.md"]?.displacedImmutablePaths, ["A.md"])
            XCTAssertEqual(packedOld.pendingChanges.map(\.change), [.renamed])
            var deleted = try self.scan(packedOld, [], at: 1_700_000_760)
            deleted = try self.scan(deleted, [], at: 1_700_000_770)
            XCTAssertEqual(deleted.pendingChanges.map(\.change), [.removed, .removed])
            XCTAssertEqual(Set(deleted.pendingChanges.map(\.path)), ["A.md", "C.md"])

            // 2. Packing a window older than lastImmutableWindowStart keeps the newer watermark
            //    and records the older packed path as displaced.
            var sealedOlder = try self.established()
            let logicalA = try XCTUnwrap(sealedOlder.table["A.md"]?.logicalID)
            sealedOlder.table["A.md"]?.lastImmutablePath = "A.md"
            let oldStamp = self.stamp(1_699_999_850)
            sealedOlder.pendingChanges = [ObsidianPendingChange(
                change: .changed, vault: "Notes", path: "C.md", previousPath: nil,
                changedAt: oldStamp, observedAt: oldStamp, text: "old", contentHash: "h",
                logicalKey: logicalA, windowKey: oldStamp.window.key, documentIdentifier: 1
            )]
            sealedOlder = try ObsidianWindowPacker.pack(sealedOlder, now: Date(timeIntervalSince1970: 1_700_000_750), directory: outbox).vault
            XCTAssertEqual(sealedOlder.table["A.md"]?.lastImmutableWindowStart, 1_700_000_100)
            XCTAssertEqual(sealedOlder.table["A.md"]?.lastImmutablePath, "A.md")
            XCTAssertEqual(sealedOlder.table["A.md"]?.displacedImmutablePaths, ["C.md"])
            sealedOlder = try self.scan(sealedOlder, [], at: 1_700_000_760)
            sealedOlder = try self.scan(sealedOlder, [], at: 1_700_000_770)
            XCTAssertEqual(sealedOlder.pendingChanges.map(\.change), [.removed, .removed])
            XCTAssertEqual(Set(sealedOlder.pendingChanges.map(\.path)), ["A.md", "C.md"])

            // 3. Window groups sort numerically by startEpochSeconds across digit-count boundaries.
            let utc = TimeZone(identifier: "UTC")!
            let nineDigit = ObsidianStamp(epochSeconds: 999_999_900, timeZone: utc)
            let tenDigit = ObsidianStamp(epochSeconds: 1_000_000_200, timeZone: utc)
            var numeric = try self.scan(self.empty(), [self.note("new.md", "v", id: 5, time: 1_000_000_200)], at: 1_000_000_210)
            let numericID = try XCTUnwrap(numeric.table["new.md"]?.logicalID)
            numeric.pendingChanges = [
                ObsidianPendingChange(change: .renamed, vault: "Notes", path: "new.md", previousPath: "old.md",
                    changedAt: tenDigit, observedAt: tenDigit, text: "v", contentHash: "hv",
                    logicalKey: numericID, windowKey: tenDigit.window.key, documentIdentifier: 5),
                ObsidianPendingChange(change: .changed, vault: "Notes", path: "old.md", previousPath: nil,
                    changedAt: nineDigit, observedAt: nineDigit, text: "v", contentHash: "hv",
                    logicalKey: numericID, windowKey: nineDigit.window.key, documentIdentifier: 5)
            ]
            numeric = try ObsidianWindowPacker.pack(numeric, now: Date(timeIntervalSince1970: 1_000_001_000), directory: outbox).vault
            XCTAssertEqual(numeric.outboxItems.map(\.window.startEpochSeconds), [999_999_900, 1_000_000_200])
            XCTAssertEqual(numeric.table["new.md"]?.lastImmutableWindowStart, 1_000_000_200)
            XCTAssertEqual(numeric.table["new.md"]?.lastImmutablePath, "new.md")
            XCTAssertNil(numeric.table["new.md"]?.displacedImmutablePaths)
        }
    }

    func testDisplacedRenameBeforePackAndNormalSealedRoundTrip() throws {
        try self.withTempOutbox { outbox in
            let base = try self.unsealedCrossPathTransferBase(outbox: outbox, createdAt: 1_700_000_410)

            // 1. Before W1 packs, renaming A -> D in W2 emits removed A.md; deleting D emits no removed C.md.
            var renamedD = try self.scan(base, [self.note("D.md", "c", id: 2, time: 1_700_000_410)], at: 1_700_000_750)
            XCTAssertNil(renamedD.table["D.md"]?.displacedImmutablePaths)
            XCTAssertNil(renamedD.table["D.md"]?.displacedImmutableWindowStart)
            let removedD = try XCTUnwrap(renamedD.pendingChanges.first { $0.change == .removed })
            XCTAssertEqual(renamedD.pendingChanges.filter { $0.change == .removed }.map(\.path), ["A.md"])
            XCTAssertEqual(removedD.replacesImmutableWindowStart, 1_700_000_100)
            XCTAssertTrue(renamedD.pendingChanges.contains {
                $0.change == .renamed && $0.previousPath == "C.md" && $0.path == "D.md"
            })
            renamedD = try self.scan(renamedD, [], at: 1_700_000_760)
            renamedD = try self.scan(renamedD, [], at: 1_700_000_770)
            XCTAssertEqual(renamedD.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(renamedD.pendingChanges.map(\.path), ["A.md"])

            // 2. Before W1 packs, renaming A -> C in W2 emits removed A.md; deleting C emits no removed C.md.
            var renamedC = try self.scan(base, [self.note("C.md", "c", id: 2, time: 1_700_000_410)], at: 1_700_000_750)
            XCTAssertNil(renamedC.table["C.md"]?.displacedImmutablePaths)
            XCTAssertNil(renamedC.table["C.md"]?.displacedImmutableWindowStart)
            let removedC = try XCTUnwrap(renamedC.pendingChanges.first { $0.change == .removed })
            XCTAssertEqual(renamedC.pendingChanges.filter { $0.change == .removed }.map(\.path), ["A.md"])
            XCTAssertEqual(removedC.replacesImmutableWindowStart, 1_700_000_100)
            XCTAssertTrue(renamedC.pendingChanges.contains {
                $0.change == .changed && $0.previousPath == nil && $0.path == "C.md"
                    && $0.changedAt.window.startEpochSeconds == 1_700_000_700
            })
            renamedC = try self.scan(renamedC, [], at: 1_700_000_760)
            renamedC = try self.scan(renamedC, [], at: 1_700_000_770)
            XCTAssertEqual(renamedC.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(renamedC.pendingChanges.map(\.path), ["A.md"])

            // 3. Normal sealed A -> B (W1) -> B -> A (W2) -> A -> D (W2) emits no spurious removed A.md,
            //    and deleting D before W1 packs still emits removed A.md.
            var sealed = try self.scan(self.empty(), [self.note("A.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_110)
            sealed = try ObsidianWindowPacker.pack(sealed, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            sealed = try self.scan(sealed, [self.note("B.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_500)
            sealed = try self.scan(sealed, [self.note("A.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_720)
            sealed = try self.scan(sealed, [self.note("D.md", "orig", id: 1, time: 1_700_000_100)], at: 1_700_000_730)
            XCTAssertFalse(sealed.pendingChanges.contains { $0.change == .removed })
            XCTAssertEqual(sealed.pendingChanges.count, 2)
            XCTAssertTrue(sealed.pendingChanges.contains {
                $0.change == .renamed && $0.previousPath == "A.md" && $0.path == "B.md"
            })
            XCTAssertTrue(sealed.pendingChanges.contains {
                $0.change == .renamed && $0.previousPath == "B.md" && $0.path == "D.md"
            })
            sealed = try self.scan(sealed, [], at: 1_700_000_740)
            sealed = try self.scan(sealed, [], at: 1_700_000_750)
            XCTAssertEqual(sealed.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(sealed.pendingChanges.map(\.path), ["A.md"])

            // 4. An unconsumed displaced slot blocks firstSight collapse on same-window rename
            //    and defers renaming onto a pending removal in the same window.
            var displaced = try self.scan(self.empty(), [self.note("X.md", "x", id: 3, time: 1_700_000_500)], at: 1_700_000_505)
            displaced.table["X.md"]?.displacedImmutablePaths = ["X.md"]
            let collapsed = try self.scan(displaced, [self.note("Y.md", "x", id: 3, time: 1_700_000_500)], at: 1_700_000_510)
            XCTAssertEqual(collapsed.pendingChanges.count, 1)
            XCTAssertEqual(collapsed.pendingChanges.first?.change, .renamed)
            XCTAssertEqual(collapsed.pendingChanges.first?.previousPath, "X.md")
            XCTAssertEqual(collapsed.pendingChanges.first?.path, "Y.md")
            XCTAssertEqual(collapsed.pendingChanges.first?.firstSight, false)

            let w1Stamp = self.stamp(1_700_000_505)
            displaced.pendingChanges.append(ObsidianPendingChange(
                change: .removed, vault: "Notes", path: "Z.md", previousPath: nil,
                changedAt: w1Stamp, observedAt: w1Stamp, text: nil, contentHash: nil,
                logicalKey: "other-z", windowKey: w1Stamp.window.key, documentIdentifier: nil
            ))
            let deferred = try self.scan(displaced, [self.note("Z.md", "x", id: 3, time: 1_700_000_500)], at: 1_700_000_515)
            XCTAssertNotNil(deferred.table["X.md"])
            XCTAssertNil(deferred.table["Z.md"])
        }
    }

    func testDisplacedWatermarkRestampsChainedOccupantDefersRollbackAndClears() throws {
        try self.withTempOutbox { outbox in
            let w0: Int64 = 1_700_000_100
            let w3: Int64 = 1_700_001_000
            let base = try self.unsealedCrossPathTransferBase(outbox: outbox, createdAt: 1_700_000_410)
            XCTAssertNil(base.table["A.md"]?.lastImmutableWindowStart)
            XCTAssertNil(base.table["A.md"]?.lastImmutablePath)
            XCTAssertEqual(base.table["A.md"]?.displacedImmutablePaths, ["A.md"])
            XCTAssertEqual(base.table["A.md"]?.displacedImmutableWindowStart, w0)

            // 1. C moves A -> D in W3, G lands at A with backdated mtime <= W0, D deleted in W3 -> G restamps to W3.
            var chained = try self.scan(base, [self.note("D.md", "c", id: 2, time: 1_700_000_410)], at: 1_700_001_010)
            XCTAssertEqual(chained.table["D.md"]?.displacedImmutablePaths, ["A.md"])
            XCTAssertEqual(chained.table["D.md"]?.displacedImmutableWindowStart, w0)
            let backdatedG = self.note("A.md", "g", id: 3, time: w0)
            chained = try self.scan(chained, [self.note("D.md", "c", id: 2, time: 1_700_000_410), backdatedG], at: 1_700_001_020)
            XCTAssertEqual(
                chained.pendingChanges.first { $0.path == "A.md" && $0.text == "g" }?.changedAt.window.startEpochSeconds,
                w0
            )
            chained = try self.scan(chained, [backdatedG], at: 1_700_001_030)
            chained = try self.scan(chained, [backdatedG], at: 1_700_001_040)
            XCTAssertNil(chained.table["D.md"])
            XCTAssertEqual(chained.pendingChanges.count, 1)
            let restampedG = try XCTUnwrap(chained.pendingChanges.first)
            XCTAssertEqual(restampedG.change, .changed)
            XCTAssertEqual(restampedG.path, "A.md")
            XCTAssertEqual(restampedG.text, "g")
            XCTAssertEqual(restampedG.changedAt.window.startEpochSeconds, w3)
            XCTAssertEqual(restampedG.changedAt, self.stamp(1_700_001_040))
            XCTAssertEqual(chained.table["A.md"]?.lastImmutableWindowStart, w0)
            XCTAssertEqual(chained.table["A.md"]?.lastImmutablePath, "A.md")
            XCTAssertEqual(chained.table["A.md"]?.lastReportedTime, 1_700_001_040)

            // 2. Clock rollback into W0 defers removed A.md until observed advances past W0.
            var rollback = try self.scan(base, [], at: 1_700_000_120)
            rollback = try self.scan(rollback, [], at: 1_700_000_130)
            XCTAssertNotNil(rollback.table["A.md"])
            XCTAssertEqual(rollback.table["A.md"]?.firstMissingStamp, self.stamp(1_700_000_120))
            XCTAssertFalse(rollback.pendingChanges.contains { $0.change == .removed })
            rollback = try self.scan(rollback, [], at: 1_700_001_050)
            XCTAssertNil(rollback.table["A.md"])
            XCTAssertEqual(rollback.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(rollback.pendingChanges.map(\.path), ["A.md"])
            XCTAssertEqual(rollback.pendingChanges.first?.changedAt, self.stamp(1_700_001_050))
            XCTAssertEqual(rollback.pendingChanges.first?.replacesImmutableWindowStart, w0)

            // 3. displacedImmutableWindowStart clears when displacedImmutablePaths empties (pack and slot adoption).
            let packedW1 = try ObsidianWindowPacker.pack(base, now: Date(timeIntervalSince1970: 1_700_000_800), directory: outbox).vault
            XCTAssertEqual(packedW1.table["A.md"]?.displacedImmutablePaths, ["A.md"])
            XCTAssertEqual(packedW1.table["A.md"]?.displacedImmutableWindowStart, w0)
            let packedW2 = try ObsidianWindowPacker.pack(packedW1, now: Date(timeIntervalSince1970: 1_700_001_100), directory: outbox).vault
            XCTAssertNil(packedW2.table["A.md"]?.displacedImmutablePaths)
            XCTAssertNil(packedW2.table["A.md"]?.displacedImmutableWindowStart)

            var adopted = base
            let w3Stamp = self.stamp(1_700_001_010)
            adopted.pendingChanges.append(ObsidianPendingChange(
                change: .removed, vault: "Notes", path: "A.md", previousPath: nil,
                changedAt: w3Stamp, observedAt: w3Stamp, text: nil, contentHash: nil,
                logicalKey: "other-rem", windowKey: w3Stamp.window.key, documentIdentifier: nil,
                replacesImmutableWindowStart: nil
            ))
            adopted = try self.scan(adopted, [self.note("A.md", "c2", id: 2, time: 1_700_001_020)], at: 1_700_001_025)
            XCTAssertEqual(adopted.table["A.md"]?.lastImmutablePath, "A.md")
            XCTAssertEqual(adopted.table["A.md"]?.lastImmutableWindowStart, w0)
            XCTAssertNil(adopted.table["A.md"]?.displacedImmutablePaths)
            XCTAssertNil(adopted.table["A.md"]?.displacedImmutableWindowStart)
        }
    }

    func testLegacySealedOccupantPreservesOriginalPathOnSlotTransfer() throws {
        try self.withTempOutbox { outbox in
            let w0: Int64 = 1_700_000_100
            var vault = try self.scan(self.empty(), [
                self.note("A.md", "a", id: 1, time: w0),
                self.note("C.md", "c", id: 2, time: w0)
            ], at: 1_700_000_110)
            vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault
            vault.table["C.md"]?.lastImmutablePath = nil

            vault = try self.scan(vault, [
                self.note("B.md", "a", id: 1, time: w0),
                self.note("C.md", "c", id: 2, time: w0)
            ], at: 1_700_000_500)
            vault = try self.scan(vault, [
                self.note("B.md", "a", id: 1, time: w0),
                self.note("A.md", "c", id: 2, time: w0)
            ], at: 1_700_000_510)
            vault = try self.scan(vault, [self.note("A.md", "c", id: 2, time: w0)], at: 1_700_000_520)
            vault = try self.scan(vault, [self.note("A.md", "c", id: 2, time: w0)], at: 1_700_000_525)
            XCTAssertEqual(vault.table["A.md"]?.lastImmutablePath, "C.md")
            XCTAssertEqual(vault.table["A.md"]?.displacedImmutablePaths, ["A.md"])
            XCTAssertFalse(vault.pendingChanges.contains { $0.change == .removed })

            // 1. Deleting A.md before pack emits both removed C.md and removed A.md.
            var deleted = try self.scan(vault, [], at: 1_700_000_530)
            deleted = try self.scan(deleted, [], at: 1_700_000_535)
            XCTAssertEqual(deleted.pendingChanges.map(\.change), [.removed, .removed])
            XCTAssertEqual(Set(deleted.pendingChanges.map(\.path)), ["A.md", "C.md"])

            // 2. Renaming A -> D in the same window emits removed A.md; later deleting D emits removed C.md.
            var renamed = try self.scan(vault, [self.note("D.md", "c", id: 2, time: w0)], at: 1_700_000_540)
            XCTAssertEqual(renamed.pendingChanges.filter { $0.change == .removed }.map(\.path), ["A.md"])
            XCTAssertTrue(renamed.pendingChanges.contains {
                $0.change == .renamed && $0.previousPath == "C.md" && $0.path == "D.md"
            })
            XCTAssertEqual(renamed.table["D.md"]?.lastImmutablePath, "C.md")
            XCTAssertNil(renamed.table["D.md"]?.displacedImmutablePaths)
            renamed = try self.scan(renamed, [], at: 1_700_000_550)
            renamed = try self.scan(renamed, [], at: 1_700_000_560)
            XCTAssertEqual(renamed.pendingChanges.map(\.change), [.removed, .removed])
            XCTAssertEqual(Set(renamed.pendingChanges.map(\.path)), ["A.md", "C.md"])
        }
    }

    func testUnrepresentedOccupantAtOriginDoesNotSuppressRemoval() throws {
        try self.withTempOutbox { outbox in
            let w0: Int64 = 1_700_000_100
            var vault = try self.scan(self.empty(), [
                self.note("A.md", "a", id: 1, time: w0),
                self.note("C.md", "c", id: 2, time: w0)
            ], at: 1_700_000_110)
            vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: 1_700_000_495), directory: outbox).vault

            vault = try self.scan(vault, [
                self.note("B.md", "a", id: 1, time: w0),
                self.note("C.md", "c", id: 2, time: w0)
            ], at: 1_700_000_500)
            let tooLargeAtA = ObsidianWalkedNote(
                relativePath: "A.md",
                documentIdentifier: 2,
                mtimeMs: 1_700_000_510_000,
                size: 5_000_000,
                content: .tooLarge(bytes: 5_000_000)
            )
            vault = try self.scan(vault, [self.note("B.md", "a", id: 1, time: w0), tooLargeAtA], at: 1_700_000_510)
            XCTAssertEqual(vault.table["A.md"]?.representedPath, "C.md")

            vault = try self.scan(vault, [tooLargeAtA], at: 1_700_000_520)
            vault = try self.scan(vault, [tooLargeAtA], at: 1_700_000_530)
            XCTAssertNil(vault.table["B.md"])
            XCTAssertEqual(vault.pendingChanges.map(\.change), [.removed])
            XCTAssertEqual(vault.pendingChanges.map(\.path), ["A.md"])
            XCTAssertEqual(vault.pendingChanges.first?.replacesImmutableWindowStart, w0)
            XCTAssertEqual(vault.table["A.md"]?.lastImmutablePath, "C.md")
            XCTAssertNil(vault.table["A.md"]?.displacedImmutablePaths)
            XCTAssertNil(vault.table["A.md"]?.displacedImmutableWindowStart)
        }
    }

    func testPackingEarlierWindowConsumingDisplacedAndLegacyEditAdopt() throws {
        try self.withTempOutbox { outbox in
            // 1. Consuming a displaced path while packing an earlier window preserves the higher displaced watermark.
            let wNeg: Int64 = 1_699_999_800
            let w0: Int64 = 1_700_000_100
            let w2: Int64 = 1_700_000_700
            let w3: Int64 = 1_700_001_000
            var vault = try self.scan(self.empty(), [self.note("A.md", "a", id: 1, time: w2)], at: w2 + 10)
            vault = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: TimeInterval(w2 + 395)), directory: outbox).vault
            vault = try self.scan(vault, [
                self.note("B.md", "a", id: 1, time: w2),
                self.note("C.md", "c", id: 2, time: wNeg)
            ], at: w3 + 5)
            vault = try self.scan(vault, [
                self.note("B.md", "a", id: 1, time: w2),
                self.note("A.md", "c1", id: 2, time: w0)
            ], at: w3 + 10)
            vault = try self.scan(vault, [
                self.note("B.md", "a", id: 1, time: w2),
                self.note("A.md", "c2", id: 2, time: w3 + 20)
            ], at: w3 + 25)
            vault = try self.scan(vault, [self.note("A.md", "c2", id: 2, time: w3 + 20)], at: w3 + 30)
            vault = try self.scan(vault, [self.note("A.md", "c2", id: 2, time: w3 + 20)], at: w3 + 40)
            XCTAssertEqual(vault.table["A.md"]?.displacedImmutablePaths, ["A.md"])
            XCTAssertEqual(vault.table["A.md"]?.displacedImmutableWindowStart, w2)
            let packed = try ObsidianWindowPacker.pack(vault, now: Date(timeIntervalSince1970: TimeInterval(w0 + 395)), directory: outbox).vault
            XCTAssertEqual(packed.table["A.md"]?.lastImmutablePath, "A.md")
            XCTAssertEqual(packed.table["A.md"]?.lastImmutableWindowStart, w2)
            XCTAssertNil(packed.table["A.md"]?.displacedImmutablePaths)
            XCTAssertNil(packed.table["A.md"]?.displacedImmutableWindowStart)

            // 2. Legacy-sealed note adopting a pending .removed on in-place edit preserves its original sealed path.
            let w1: Int64 = 1_700_000_400
            var leg = try self.scan(self.empty(), [
                self.note("A.md", "a", id: 1, time: w0),
                self.note("C.md", "c", id: 2, time: w0)
            ], at: w0 + 10)
            leg = try ObsidianWindowPacker.pack(leg, now: Date(timeIntervalSince1970: TimeInterval(w0 + 395)), directory: outbox).vault
            leg.table["C.md"]?.lastImmutablePath = nil
            leg.table.removeValue(forKey: "A.md")
            let w2Stamp = self.stamp(w2)
            leg.pendingChanges.append(ObsidianPendingChange(
                change: .removed, vault: "Notes", path: "A.md", previousPath: nil,
                changedAt: w2Stamp, observedAt: w2Stamp, text: nil, contentHash: nil,
                logicalKey: "old-a-rem", windowKey: w2Stamp.window.key, documentIdentifier: nil,
                replacesImmutableWindowStart: w0
            ))
            leg = try self.scan(leg, [self.note("A.md", "a1", id: 2, time: w1)], at: w2 + 5)
            leg = try self.scan(leg, [self.note("A.md", "a2", id: 2, time: w2 + 10)], at: w2 + 20)
            XCTAssertEqual(leg.table["A.md"]?.lastImmutablePath, "C.md")
            XCTAssertEqual(leg.table["A.md"]?.displacedImmutablePaths, ["A.md"])
            leg = try self.scan(leg, [], at: w2 + 30)
            leg = try self.scan(leg, [], at: w2 + 40)
            XCTAssertEqual(Set(leg.pendingChanges.map(\.path)), Set(["A.md", "C.md"]))
            XCTAssertTrue(leg.pendingChanges.allSatisfy { $0.change == .removed })
        }
    }

    private func referenceRenamePairs(
        missing: Set<String>,
        appeared: Set<String>,
        table: [String: ObsidianNoteRecord],
        current: [String: ObsidianWalkedNote]
    ) -> [String: String] {
        let byteOrder: (String, String) -> Bool = { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var remainingMissing = missing
        var remainingAppeared = appeared
        var pairs: [String: String] = [:]
        for old in remainingMissing.sorted(by: byteOrder) {
            guard let id = table[old]?.documentIdentifier,
                  let new = remainingAppeared.sorted(by: byteOrder).first(where: { current[$0]?.documentIdentifier == id })
            else { continue }
            pairs[new] = old; remainingMissing.remove(old); remainingAppeared.remove(new)
        }
        for old in remainingMissing.sorted(by: byteOrder) {
            guard let hash = table[old]?.contentHash, !hash.isEmpty,
                  let new = remainingAppeared.sorted(by: byteOrder).first(where: {
                      if case .sendable(_, let candidate) = current[$0]?.content { return candidate == hash }
                      return false
                  }) else { continue }
            pairs[new] = old; remainingMissing.remove(old); remainingAppeared.remove(new)
        }
        return pairs
    }

    func testIndexedRenameMatchingReferenceParityAndTies() throws {
        // Covers: duplicate documentIdentifiers (idCursor > 0), Pass-2 claimed-candidate skipping
        // (ID-matched move keeps identical body and sorts first in appearedByHash), UTF-8 byte order
        // ("Z.md" < "a.md" < "é.md") in Pass 2, and a moved .tooLarge note matched by ID in Pass 1.
        let shared = "same-body"
        let dupIDBodyA = "dup-id-a"
        let dupIDBodyB = "dup-id-b"
        var vault = try self.scan(self.empty(), [
            self.note("A.md", dupIDBodyA, id: 10, time: 1_700_000_100),
            self.note("B.md", dupIDBodyB, id: 10, time: 1_700_000_100),
            self.note("id-shared.md", shared, id: 30, time: 1_700_000_100),
            self.note("Z.md", shared, id: nil, time: 1_700_000_100),
            self.note("a.md", shared, id: nil, time: 1_700_000_100),
            self.note("é.md", shared, id: nil, time: 1_700_000_100),
            self.note("big.md", "huge-body", id: 20, time: 1_700_000_100),
        ], at: 1_700_000_110)
        vault.pendingChanges = []
        let imm = self.stamp(1_700_000_100).window.startEpochSeconds
        let logicalByOld = Dictionary(uniqueKeysWithValues: vault.table.map { ($0.key, $0.value.logicalID) })
        for k in Array(vault.table.keys) {
            vault.table[k]?.lastImmutableWindowStart = imm
            vault.table[k]?.representedPath = k
        }

        let bigMoved = ObsidianWalkedNote(
            relativePath: "big-moved.md",
            documentIdentifier: 20,
            mtimeMs: 1_700_000_500_000,
            size: 5_000_000,
            content: .tooLarge(bytes: 5_000_000)
        )
        // "0-claimed.md" keeps `shared` and sorts before "1-t.md".."3-t.md" in appearedByHash[hash(shared)],
        // forcing Pass 2 to skip it because Pass 1 claimed it for "id-shared.md" (id 30).
        let movedNotes: [ObsidianWalkedNote] = [
            self.note("X.md", "edited-a", id: 10, time: 1_700_000_500),
            self.note("Y.md", "edited-b", id: 10, time: 1_700_000_500),
            self.note("0-claimed.md", shared, id: 30, time: 1_700_000_500),
            self.note("1-t.md", shared, id: nil, time: 1_700_000_500),
            self.note("2-t.md", shared, id: nil, time: 1_700_000_500),
            self.note("3-t.md", shared, id: nil, time: 1_700_000_500),
            bigMoved,
        ]
        let currentMap = Dictionary(uniqueKeysWithValues: movedNotes.map { ($0.relativePath, $0) })
        let expectedPairs = self.referenceRenamePairs(
            missing: Set(vault.table.keys),
            appeared: Set(currentMap.keys),
            table: vault.table,
            current: currentMap
        )
        XCTAssertEqual(expectedPairs, [
            "X.md": "A.md",
            "Y.md": "B.md",
            "0-claimed.md": "id-shared.md",
            "1-t.md": "Z.md",
            "2-t.md": "a.md",
            "3-t.md": "é.md",
            "big-moved.md": "big.md",
        ])

        let result = try self.scan(vault, movedNotes, at: 1_700_000_510)
        for (newPath, oldPath) in expectedPairs {
            XCTAssertEqual(result.table[newPath]?.logicalID, logicalByOld[oldPath], "mismatch for \(oldPath) -> \(newPath)")
        }
        XCTAssertEqual(result.table["big-moved.md"]?.representedPath, "big.md")
        XCTAssertNil(result.table["big.md"])
        let renames = Dictionary(uniqueKeysWithValues: result.pendingChanges.map { ($0.path, $0.previousPath) })
        XCTAssertEqual(renames, [
            "X.md": "A.md",
            "Y.md": "B.md",
            "0-claimed.md": "id-shared.md",
            "1-t.md": "Z.md",
            "2-t.md": "a.md",
            "3-t.md": "é.md",
        ])
    }

    func testPendingTableOverlayRestampAndMultiTargetDeferral() throws {
        // Multi-target disappearance where target 1 ("C.md") restamps a backdated occupant in
        // plan.occupantRestamps during planTarget, and target 2 ("A.md") collides in W1 so the
        // entire plan must defer atomically without applying target 1's restamp, then succeed in W2.
        let w0: Int64 = 1_700_000_100
        let w1: Int64 = 1_700_000_400
        let w2: Int64 = 1_700_000_700
        var vault = try self.established()
        var displacedRec = try XCTUnwrap(vault.table.removeValue(forKey: "A.md"))
        displacedRec.path = "M.md"
        displacedRec.representedPath = "M.md"
        displacedRec.lastImmutablePath = "C.md"
        displacedRec.displacedImmutablePaths = ["A.md"]
        displacedRec.lastImmutableWindowStart = self.stamp(w0).window.startEpochSeconds
        vault.table["M.md"] = displacedRec

        // Live occupant at C.md with a backdated pending entry in W0 (must restamp into W1/W2).
        let occStamp = self.stamp(w0 + 20)
        vault.table["C.md"] = ObsidianNoteRecord(
            path: "C.md", documentIdentifier: 2, mtimeMs: (w0 + 20) * 1000, sizeBytes: 3,
            contentHash: ObsidianWire.sha256Hex(Data("occ".utf8)), text: "occ",
            lastReportedTime: w0 + 20, lastReportedWindowKey: occStamp.window.key,
            firstObservedMissingAt: nil, logicalID: "occ-c", representedPath: "C.md",
            intakeKept: true, contentIsCurrent: true, firstMissingStamp: nil,
            lastImmutableWindowStart: nil, lastImmutablePath: nil
        )
        let occPending = ObsidianPendingChange(
            change: .changed, vault: "Notes", path: "C.md", previousPath: nil,
            changedAt: occStamp, observedAt: self.stamp(w1), text: "occ",
            contentHash: ObsidianWire.sha256Hex(Data("occ".utf8)),
            logicalKey: "occ-c", windowKey: occStamp.window.key, documentIdentifier: 2
        )
        // Blocker at A.md in W1 forces target 2 to defer during W1.
        let w1Stamp = self.stamp(w1 + 10)
        let blocker = ObsidianPendingChange(
            change: .changed, vault: "Notes", path: "A.md", previousPath: nil,
            changedAt: w1Stamp, observedAt: w1Stamp, text: "busy", contentHash: "hb",
            logicalKey: "other-a", windowKey: w1Stamp.window.key, documentIdentifier: 99
        )
        vault.pendingChanges = [occPending, blocker]

        let liveC = self.note("C.md", "occ", id: 2, time: w0 + 20)
        vault = try self.scan(vault, [liveC], at: w1 + 20) // first miss
        vault = try self.scan(vault, [liveC], at: w1 + 30) // second miss in W1 -> must defer atomically
        XCTAssertNotNil(vault.table["M.md"])
        XCTAssertEqual(vault.pendingChanges, [occPending, blocker], "target 1 restamp must not leak when target 2 defers")

        // Advance observed into W2 -> target 1 restamps C.md into W2, target 2 emits removed A.md in W2.
        vault = try self.scan(vault, [liveC], at: w2 + 10)
        XCTAssertNil(vault.table["M.md"])
        let cEntry = try XCTUnwrap(vault.pendingChanges.first { $0.logicalKey == "occ-c" })
        XCTAssertEqual(cEntry.changedAt, self.stamp(w2 + 10))
        let aRemoval = try XCTUnwrap(vault.pendingChanges.first { $0.path == "A.md" && $0.change == .removed })
        XCTAssertEqual(aRemoval.changedAt, self.stamp(w2 + 10))
    }

    func testPendingTableReindexesInPlaceReplaceAndSlotReuse() throws {
        // Note 1 creates a pending change at "Z.md" in W1; on Scan 2 ("A.md" sorts before "Z.md"),
        // Note 1 moves "Z.md" -> "A.md" (replacing its pending entry in place, vacating slot W1/Z.md
        // and occupying slot W1/A.md), and brand-new Note 2 arrives at "Z.md" in W1.
        // Without reindexing bySlot on in-place replace, Note 2 would falsely collide with Note 1's
        // vacated W1/Z.md slot and get pushed to observed W2.
        let w1: Int64 = 1_700_000_400
        let w2: Int64 = 1_700_000_700
        var vault = try self.scan(self.empty(), [
            self.note("Z.md", "one", id: 1, time: 1_700_000_100),
        ], at: 1_700_000_110)
        vault.pendingChanges = []
        vault.table["Z.md"]?.lastImmutableWindowStart = self.stamp(1_700_000_100).window.startEpochSeconds
        vault.table["Z.md"]?.representedPath = "Z.md"

        // Scan 1: Note 1 edited at Z.md in W1 (adds pending entry at slot W1/Z.md)
        vault = try self.scan(vault, [
            self.note("Z.md", "one-v2", id: 1, time: w1 + 10),
        ], at: w1 + 15)
        XCTAssertEqual(vault.pendingChanges.count, 1)

        // Scan 2: Note 1 moves Z.md -> A.md (processed first in byteOrder, vacating W1/Z.md),
        // and brand-new Note 2 appears at Z.md (processed second, must take W1/Z.md without colliding).
        vault = try self.scan(vault, [
            self.note("A.md", "one-v3", id: 1, time: w1 + 20),
            self.note("Z.md", "two", id: 2, time: w1 + 20),
        ], at: w2 + 10)

        let byPath = Dictionary(uniqueKeysWithValues: vault.pendingChanges.map { ($0.path, $0) })
        XCTAssertEqual(vault.pendingChanges.count, 2)
        XCTAssertEqual(byPath["A.md"]?.changedAt.window.startEpochSeconds, self.stamp(w1).window.startEpochSeconds)
        XCTAssertEqual(byPath["Z.md"]?.changedAt.window.startEpochSeconds, self.stamp(w1).window.startEpochSeconds)
    }

    func testBulkTwoThousandRenameAndOneThousandReplaceScale() throws {
        // 1. 2,000-note bulk rename: 1,000 by documentIdentifier + 1,000 by contentHash (100 duplicate-hash pairs).
        var initial: [ObsidianWalkedNote] = []
        initial.reserveCapacity(2_000)
        for i in 0..<1_000 {
            initial.append(self.note(String(format: "id-%04d.md", i), "id-body-\(i)", id: i + 1, time: 1_700_000_100))
        }
        for i in 0..<1_000 {
            let body = i < 200 ? "dup-hash-\(i / 2)" : "unique-hash-\(i)"
            initial.append(self.note(String(format: "hash-%04d.md", i), body, id: nil, time: 1_700_000_100))
        }
        var vault = try self.scan(self.empty(), initial, at: 1_700_000_110)
        vault.pendingChanges = []
        let imm = self.stamp(1_700_000_100).window.startEpochSeconds
        let logicalByOld = Dictionary(uniqueKeysWithValues: vault.table.map { ($0.key, $0.value.logicalID) })
        for k in Array(vault.table.keys) {
            vault.table[k]?.lastImmutableWindowStart = imm
            vault.table[k]?.representedPath = k
        }

        var moved: [ObsidianWalkedNote] = []
        moved.reserveCapacity(2_000)
        for i in 0..<1_000 {
            moved.append(self.note(String(format: "moved-id-%04d.md", i), "id-body-\(i)", id: i + 1, time: 1_700_000_410))
        }
        for i in 0..<1_000 {
            let body = i < 200 ? "dup-hash-\(i / 2)" : "unique-hash-\(i)"
            moved.append(self.note(String(format: "moved-hash-%04d.md", i), body, id: nil, time: 1_700_000_410))
        }
        let renamed = try self.scan(vault, moved, at: 1_700_000_420)
        XCTAssertEqual(renamed.table.count, 2_000)
        XCTAssertEqual(renamed.pendingChanges.count, 2_000)
        XCTAssertTrue(renamed.pendingChanges.allSatisfy { $0.change == .renamed })
        for i in 0..<1_000 {
            XCTAssertEqual(renamed.table[String(format: "moved-id-%04d.md", i)]?.logicalID,
                           logicalByOld[String(format: "id-%04d.md", i)])
            XCTAssertEqual(renamed.table[String(format: "moved-hash-%04d.md", i)]?.logicalID,
                           logicalByOld[String(format: "hash-%04d.md", i)])
        }

        // 2. 2,000-note vault with 2,000 pending edits -> 2-scan bulk replace (1,000 deleted + 1,000 new).
        let baseNotes = (0..<2_000).map { i in
            self.note(String(format: "keep-%04d.md", i), "body-\(i)", id: i + 1, time: 1_700_000_100)
        }
        var replaceVault = try self.scan(self.empty(), baseNotes, at: 1_700_000_110)
        replaceVault.pendingChanges = []
        for k in Array(replaceVault.table.keys) {
            replaceVault.table[k]?.lastImmutableWindowStart = imm
            replaceVault.table[k]?.representedPath = k
        }
        let edited = (0..<2_000).map { i in
            self.note(String(format: "keep-%04d.md", i), "edited-\(i)", id: i + 1, time: 1_700_000_410)
        }
        replaceVault = try self.scan(replaceVault, edited, at: 1_700_000_420)
        XCTAssertEqual(replaceVault.pendingChanges.count, 2_000)

        let survivors = (1_000..<2_000).map { i in
            self.note(String(format: "keep-%04d.md", i), "edited-\(i)", id: i + 1, time: 1_700_000_410)
        }
        let added = (0..<1_000).map { i in
            self.note(String(format: "new-%04d.md", i), "fresh-\(i)", id: 10_000 + i, time: 1_700_000_710)
        }
        replaceVault = try self.scan(replaceVault, survivors + added, at: 1_700_000_720)
        replaceVault = try self.scan(replaceVault, survivors + added, at: 1_700_000_750)

        let removed = replaceVault.pendingChanges.filter { $0.change == .removed }
        let keptEdits = replaceVault.pendingChanges.filter { $0.path.hasPrefix("keep-") && $0.change == .changed }
        let newAdds = replaceVault.pendingChanges.filter { $0.path.hasPrefix("new-") && $0.change == .changed }
        XCTAssertEqual(removed.count, 1_000)
        XCTAssertEqual(keptEdits.count, 1_000)
        XCTAssertEqual(newAdds.count, 1_000)
        XCTAssertEqual(replaceVault.pendingChanges.count, 3_000)
        XCTAssertEqual(keptEdits.map(\.path), (1_000..<2_000).map { String(format: "keep-%04d.md", $0) })
        XCTAssertEqual(replaceVault.table.count, 2_000)
    }
}
