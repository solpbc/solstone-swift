// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest
@testable import solstone_swift

/// What an owner chose for a vault, and the vault's store, while the disk can't be written or read.
@MainActor
final class ObsidianSavingTests: XCTestCase {
    private func makeVault(noteCount: Int = 2) throws -> SavedVault {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("obsidian-saving-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try SavedVault(in: dir, noteCount: noteCount)
    }

    func testAnOpenAppSavesAnOffLaterWithTheVaultOff() async throws {
        let v = try self.makeVault()
        v.engine.retryIntervalSeconds = 0.05
        v.engine.setAppActive(true)
        defer { v.engine.setAppActive(false) }
        try v.blockSaving(true)
        v.engine.turnOff()
        XCTAssertFalse(v.engine.canDeliver)
        XCTAssertEqual(v.engine.status.attention, .privateSaveFault)
        XCTAssertTrue(v.engine.wantsBackgroundRefresh)
        XCTAssertEqual(try v.saved().enabled, true)

        try v.blockSaving(false)
        try await v.until { v.engine.status.attention == nil }
        XCTAssertFalse(v.engine.wantsBackgroundRefresh)
        XCTAssertEqual(try v.saved().enabled, false)

        v.reopen()
        await v.engine.launch()
        await v.engine.closeDueWindowsAndDeliver()
        XCTAssertEqual(v.delivery.delivered.count, 0)
    }

    func testAnOffOrPauseIsSavedWhenTheAppIsPutAwayOrRefreshesInTheBackground() async throws {
        for isPause in [false, true] {
            for isPutAway in [false, true] {
                let v = try self.makeVault()
                try v.blockSaving(true)
                if isPause { v.engine.pause() } else { v.engine.turnOff() }
                XCTAssertEqual(v.engine.status.attention, .privateSaveFault)
                await v.engine.closeDueWindowsAndDeliver()
                XCTAssertEqual(v.delivery.delivered.count, 0)

                try v.blockSaving(false)
                if isPutAway {
                    v.engine.setAppActive(false)
                } else {
                    _ = await v.engine.backgroundRefresh()
                }
                XCTAssertNil(v.engine.status.attention)
                XCTAssertEqual(try v.saved().enabled, isPause)
                XCTAssertEqual(try v.saved().paused, isPause)
            }
        }
    }

    func testAnOffDuringASendIsSavedWhenTheAppIsPutAway() async throws {
        let v = try self.makeVault()
        v.delivery.holds = true
        let send = Task { @MainActor in await v.engine.closeDueWindowsAndDeliver() }
        try await v.until { v.delivery.isAsked }
        try v.blockSaving(true)
        v.engine.turnOff()
        try v.blockSaving(false)
        v.engine.setAppActive(false)
        XCTAssertEqual(try v.saved().enabled, false)

        v.delivery.holds = false
        await send.value
        XCTAssertEqual(v.delivery.delivered.count, 1, "the next one isn't offered")
        XCTAssertEqual(try v.saved().enabled, false)
        XCTAssertEqual(try v.saved().vaults["vault"]?.outboxItems.count, 2)
    }

    /// The count of delivered notes is saved first, and can't keep an Off from being saved.
    func testAnOffIsSavedWhereTheCountOfDeliveredNotesCannotBe() async throws {
        let v = try self.makeVault()
        try await v.deliver(["logical-0"])
        let counts = v.engine.store.deliveredFileURL
        try FileManager.default.removeItem(at: counts)
        try FileManager.default.createDirectory(at: counts.appendingPathComponent("in-the-way"), withIntermediateDirectories: true)
        v.engine.restartFirstSetup()
        v.engine.turnOff()
        XCTAssertNil(v.engine.status.attention)
        XCTAssertEqual(try v.saved().enabled, false)
        XCTAssertTrue(v.engine.wantsBackgroundRefresh, "the count is still to be saved")

        try FileManager.default.removeItem(at: counts)
        _ = await v.engine.backgroundRefresh()
        XCTAssertFalse(v.engine.wantsBackgroundRefresh)
        v.reopen()
        XCTAssertFalse(v.engine.status.isEnabled)
        XCTAssertFalse(v.engine.isAcceptedForSameName(vaultID: "vault"))
        XCTAssertEqual(v.engine.status.deliveredNotesCount, 0)
    }

    func testAReceiptThatIsSavedDoesNotHideAnOffThatIsNot() async throws {
        let v = try self.makeVault()
        v.engine.store.testFailNextSave = true
        v.engine.turnOff()
        try await v.deliver(["logical-0"])
        XCTAssertEqual(v.engine.status.attention, .privateSaveFault)
        await v.engine.checkNow()
        XCTAssertNil(v.engine.status.attention)
        XCTAssertEqual(try v.saved().enabled, false)
    }

    func testAReceiptThatCannotBeSavedIsAskedForAgainWithoutTheNotice() async throws {
        let v = try self.makeVault()
        try v.blockSaving(true)
        do {
            try await v.deliver(["logical-0"])
            XCTFail("the file is kept until its receipt is saved")
        } catch {}
        XCTAssertNil(v.engine.status.attention)
        try v.blockSaving(false)
        try await v.deliver(["logical-0"])
        v.reopen()
        XCTAssertEqual(v.engine.status.deliveredNotesCount, 1)
    }

    func testClosingAWindowThatCannotBeSavedIsTriedAgainWithoutTheNotice() async throws {
        let v = try self.makeVault()
        try v.blockSaving(true)
        await v.engine.closeDueWindowsAndDeliver()
        XCTAssertNil(v.engine.status.attention)
        XCTAssertEqual(v.delivery.delivered.count, 0)
        XCTAssertEqual(v.engine.diagnosticLines.count, 1)

        try v.blockSaving(false)
        _ = await v.engine.backgroundRefresh()
        await v.engine.closeDueWindowsAndDeliver()
        XCTAssertEqual(v.delivery.delivered.count, 2)
    }

    func testAStoreThatCannotBeReadComesBackWhole() async throws {
        for pairs in [false, true] {
            let v = try self.makeVault()
            try await v.deliver(["logical-0"])
            try v.blockReading(true)
            v.reopen()
            XCTAssertEqual(v.engine.status.attention, .privateStoreFault)
            XCTAssertFalse(v.engine.canDeliver)
            if pairs { v.engine.restartFirstSetup() }
            await v.engine.launch()
            XCTAssertTrue(FileManager.default.fileExists(atPath: v.engine.store.storeFileURL.appendingPathComponent("in-the-way").path))
            XCTAssertTrue(v.engine.wantsBackgroundRefresh)

            if !pairs {
                v.engine.retryIntervalSeconds = 0.05
                v.engine.setAppActive(true)
            }
            try v.blockReading(false)
            if pairs {
                _ = await v.engine.backgroundRefresh()
            } else {
                try await v.until { v.engine.status.attention == nil }
                v.engine.setAppActive(false)
            }
            for isReopened in [false, true] {
                if isReopened { v.reopen() }
                XCTAssertNil(v.engine.status.attention)
                XCTAssertTrue(v.engine.canDeliver)
                XCTAssertEqual(v.engine.store.document.vaults["vault"]?.table.count, 2)
                XCTAssertEqual(v.engine.isAcceptedForSameName(vaultID: "vault"), !pairs)
                XCTAssertEqual(v.engine.status.deliveredNotesCount, pairs ? 0 : 1)
            }
        }
    }
}

/// A vault that is on, with each note changed in a window of its own, and a disk that can stop
/// taking or giving anything.
@MainActor
private final class SavedVault {
    let delivery = HeldDelivery()
    private(set) var engine: ObsidianSourceEngine
    private let root: URL
    private let state: URL
    private var isSavingBlocked = false

    private var stateAside: URL { self.root.appendingPathComponent("state-aside", isDirectory: true) }
    private var storeAside: URL { self.root.appendingPathComponent("store-aside") }
    private var storeFile: URL { self.state.appendingPathComponent("store.json") }

    init(in root: URL, noteCount: Int) throws {
        self.root = root
        self.state = root.appendingPathComponent("state", isDirectory: true)
        let zone = TimeZone(identifier: "America/Denver")!
        var vault = ObsidianVaultState(id: "vault", folderName: "Notes")
        for index in 0..<noteCount {
            let path = "note\(index).md"
            let text = "note \(index)"
            let hash = ObsidianWire.sha256Hex(Data(text.utf8))
            let logicalID = "logical-\(index)"
            vault.table[path] = ObsidianNoteRecord(path: path, documentIdentifier: index, mtimeMs: 0,
                sizeBytes: Int64(text.utf8.count), contentHash: hash, text: text, logicalID: logicalID, representedPath: path)
            let stamp = ObsidianStamp(epochSeconds: 1_700_000_100 + Int64(index) * 300, timeZone: zone)
            vault.pendingChanges.append(ObsidianPendingChange(change: .changed, vault: "Notes", path: path,
                changedAt: stamp, observedAt: stamp, text: text, contentHash: hash,
                logicalKey: logicalID, windowKey: stamp.window.key))
        }
        vault.foundNoteIdentities = Set(vault.table.values.map(\.logicalID))
        vault.foundNotesCount = noteCount
        vault.sameNameChecked = true
        let store = ObsidianStore(rootURL: self.state)
        store.document.vaults["vault"] = vault
        store.document.selectedVaultID = "vault"
        store.document.enabled = true
        try store.save()
        self.engine = ObsidianSourceEngine(store: store, delivery: self.delivery)
        self.engine.isPairedProvider = { true }
    }

    /// As after the app was stopped and started again.
    func reopen() {
        self.engine = ObsidianSourceEngine(store: ObsidianStore(rootURL: self.state), delivery: self.delivery)
        self.engine.isPairedProvider = { true }
    }

    /// The journal's receipt for a file with these notes.
    func deliver(_ notes: [String]) async throws {
        let item = ObsidianOutboxItem(itemID: UUID(), filename: "a.jsonl",
            window: ObsidianWindow(day: "20261108", segment: "094000_300"), createdAt: Date(), lineCount: notes.count,
            byteCount: 10, sha256Hex: "a", timeZoneIdentifier: "America/Denver", offsetSeconds: -25200,
            vaultID: "vault", folderName: "Notes", noteIdentityHashes: notes)
        try await self.engine.commitDelivered(manifest: ObsidianTransfer.manifest(for: item),
            successKind: .delivered(serverPath: nil, serverTimestamp: nil))
    }

    /// The store as the next start would read it.
    func saved() throws -> ObsidianStoreDocument {
        let file = self.isSavingBlocked ? self.stateAside.appendingPathComponent("store.json") : self.storeFile
        return try JSONDecoder().decode(ObsidianStoreDocument.self, from: Data(contentsOf: file))
    }

    /// A folder with something in it where the store should be can't be read as one, whoever asks.
    func blockReading(_ isBlocked: Bool) throws {
        let files = FileManager.default
        if isBlocked {
            try files.moveItem(at: self.storeFile, to: self.storeAside)
            try files.createDirectory(at: self.storeFile.appendingPathComponent("in-the-way"), withIntermediateDirectories: true)
        } else {
            try files.removeItem(at: self.storeFile)
            try files.moveItem(at: self.storeAside, to: self.storeFile)
        }
    }

    /// A file where the state's folder should be stops every save, whoever asks.
    func blockSaving(_ isBlocked: Bool) throws {
        let files = FileManager.default
        if isBlocked {
            try files.moveItem(at: self.state, to: self.stateAside)
            try Data().write(to: self.state)
        } else {
            try files.removeItem(at: self.state)
            try files.moveItem(at: self.stateAside, to: self.state)
        }
        self.isSavingBlocked = isBlocked
    }

    func until(_ isDone: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if isDone() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("it never happened")
    }
}

/// Takes every file, once the test lets it.
@MainActor
private final class HeldDelivery: ObsidianNoteDelivering {
    var holds = false
    private(set) var isAsked = false
    private(set) var delivered: [UUID] = []

    func deliver(item: ObsidianOutboxItem, fileURL: URL) async throws -> TransferEnqueueIfAbsentOutcome {
        self.isAsked = true
        for _ in 0..<2_000 where self.holds { try await Task.sleep(for: .milliseconds(10)) }
        self.delivered.append(item.itemID)
        return .enqueued
    }

    func queuedFileCount() async -> Int { 0 }
}
