// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import XCTest
@testable import solstone_swift

@MainActor
final class ObsidianScanTests: XCTestCase {
    private var testDir: URL!
    private var intakeURL: URL!
    private var storeURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        self.testDir = URL(fileURLWithPath: "/var/tmp/obsidian_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.testDir, withIntermediateDirectories: true)
        self.intakeURL = self.testDir.appendingPathComponent("intake", isDirectory: true)
        try FileManager.default.createDirectory(at: self.intakeURL, withIntermediateDirectories: true)
        self.storeURL = self.testDir.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: self.storeURL, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let dir = self.testDir {
            try? FileManager.default.removeItem(at: dir)
        }
        try await super.tearDown()
    }

    private func createTestVault(name: String) throws -> URL {
        let vaultURL = self.testDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: vaultURL, withIntermediateDirectories: true)
        let configURL = vaultURL.appendingPathComponent(".obsidian", isDirectory: true)
        try FileManager.default.createDirectory(at: configURL, withIntermediateDirectories: true)
        return vaultURL
    }

    // MARK: - 1. Location Validator Tests

    func testUnknownProviderCannotMasqueradeAsAnApplicationDocumentsPath() {
        XCTAssertFalse(ObsidianLocationValidator.isDocumentsClass(canonicalPath: "/unqualified/provider/Application/uuid/Documents/Vault"))
        XCTAssertFalse(ObsidianLocationValidator.isDocumentsClass(canonicalPath: "/var/mobile/Library/Application/uuid/Documents/Vault"))
        XCTAssertTrue(ObsidianLocationValidator.isDocumentsClass(canonicalPath: "/private/var/mobile/Containers/Data/Application/uuid/Documents/Vault"))
    }

    func testNativeLocalVaultMayOmitUbiquitousResourceButNeedsPositiveLocalEvidence() {
        let url = URL(fileURLWithPath: "/private/var/mobile/Containers/Data/Application/uuid/Documents/Notes")
        var resources = ObsidianLocationResources(isDirectory: true, isUbiquitousItem: nil,
            volumeIsLocal: true, canonicalPath: url.path, isSymbolicLink: false)
        XCTAssertTrue(ObsidianLocationValidator.validate(url: url, resources: resources).isSuccess)
        resources.volumeIsLocal = nil
        XCTAssertFalse(ObsidianLocationValidator.validate(url: url, resources: resources).isSuccess)
        resources.volumeIsLocal = true
        resources.canonicalPath = "/var/mobile/Library/File Provider Storage/Notes"
        XCTAssertFalse(ObsidianLocationValidator.validate(url: url, resources: resources).isSuccess)
        resources.canonicalPath = url.path
        resources.isUbiquitousItem = true
        XCTAssertFalse(ObsidianLocationValidator.validate(url: url, resources: resources).isSuccess)
    }

    func testCorruptStoreIsVisibleAndCannotBeOverwrittenBySelection() async throws {
        let corrupt = Data("broken private checkpoint".utf8)
        try corrupt.write(to: self.storeURL.appendingPathComponent("store.json"))
        let store = ObsidianStore(rootURL: self.storeURL)
        let engine = ObsidianSourceEngine(store: store)
        XCTAssertEqual(engine.status.tileState, .needsAttention)
        XCTAssertEqual(engine.status.attention, .privateStoreFault)
        let folder = try self.createTestVault(name: "CorruptStore")
        let result = await engine.chooseVault(url: folder)
        XCTAssertEqual(result.failureError, .invalidFolder(sentence: ObsidianVocabulary.PRIVATE_STORE_FAULT))
        XCTAssertEqual(try Data(contentsOf: self.storeURL.appendingPathComponent("store.json")), corrupt)
    }

    func testPauseAfterWindowPreparationKeepsMutablePendingChanges() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let engine = ObsidianSourceEngine(store: store)
        let vaultURL = try self.createTestVault(name: "PauseAtCommit")
        try "note".write(to: vaultURL.appendingPathComponent("note.md"), atomically: true, encoding: .utf8)
        let resources = ObsidianLocationResources(isDirectory: true, isUbiquitousItem: false,
            volumeIsLocal: true, canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/PauseAtCommit", isSymbolicLink: false)
        _ = await engine.chooseVault(url: vaultURL, resources: resources)
        await engine.turnOn()
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let pending = try XCTUnwrap(store.selectedVault?.pendingChanges)
        let change = try XCTUnwrap(pending.first)
        let afterClose = Date(timeIntervalSince1970: TimeInterval(change.changedAt.closeEpochSeconds + 1))
        engine.clock = { afterClose }
        engine.testAfterPreparingCheckpoint = { engine.pause() }
        await engine.closeDueWindowsAndDeliver()
        XCTAssertTrue(store.document.paused)
        XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges, pending)
        XCTAssertTrue(store.document.vaults[vaultID]?.outboxItems.isEmpty ?? false)
        XCTAssertNil(store.document.vaults[vaultID]?.table["note.md"]?.lastImmutableWindowStart)
        let disk = ObsidianStore(rootURL: self.storeURL)
        XCTAssertTrue(disk.document.paused)
        XCTAssertEqual(disk.document.vaults[vaultID]?.pendingChanges, pending)
    }

    /// A check that finds nothing new must not rewrite the store, which holds every note's text.
    func testUnchangedVaultChecksDoNotRewriteTheStore() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let engine = ObsidianSourceEngine(store: store)
        let vaultURL = try self.createTestVault(name: "Unchanged")
        try "one".write(to: vaultURL.appendingPathComponent("one.md"), atomically: true, encoding: .utf8)
        try "two".write(to: vaultURL.appendingPathComponent("two.md"), atomically: true, encoding: .utf8)
        let resources = ObsidianLocationResources(isDirectory: true, isUbiquitousItem: false,
            volumeIsLocal: true, canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/Unchanged", isSymbolicLink: false)
        _ = await engine.chooseVault(url: vaultURL, resources: resources)
        await engine.turnOn()
        // Paused, so no window closes during the test and only the checks can write.
        engine.pause()
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let fileURL = store.storeFileURL
        func identity() throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: fileURL.path)[.systemFileNumber] as? Int)
        }
        let before = try identity()
        let bytesBefore = try Data(contentsOf: fileURL)
        let checkedBefore = try XCTUnwrap(store.document.vaults[vaultID]?.lastChecked)
        let start = Date()
        engine.clock = { start.addingTimeInterval(1) }
        await engine.checkNow()
        engine.clock = { start.addingTimeInterval(2) }
        await engine.checkNow()
        XCTAssertEqual(try identity(), before)
        XCTAssertEqual(try Data(contentsOf: fileURL), bytesBefore)
        // The check time still moves for what the owner sees.
        let checkedAfter = try XCTUnwrap(store.document.vaults[vaultID]?.lastChecked)
        XCTAssertGreaterThan(checkedAfter, checkedBefore)
        XCTAssertEqual(engine.status.lastChecked, checkedAfter)

        // A real change still commits.
        try "two, edited".write(to: vaultURL.appendingPathComponent("two.md"), atomically: true, encoding: .utf8)
        engine.clock = { start.addingTimeInterval(3) }
        await engine.checkNow()
        XCTAssertNotEqual(try identity(), before)
        XCTAssertEqual(ObsidianStore(rootURL: self.storeURL).document.vaults[vaultID]?.table["two.md"]?.text, "two, edited")
    }

    /// Notes found in one check are counted in the intake totals in one write, not one per note.
    func testNewNotesFromOneCheckAreCountedInOneIntakeWrite() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)
        let vaultURL = try self.createTestVault(name: "NewNotes")
        try "first".write(to: vaultURL.appendingPathComponent("first.md"), atomically: true, encoding: .utf8)
        let resources = ObsidianLocationResources(isDirectory: true, isUbiquitousItem: false,
            volumeIsLocal: true, canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/NewNotes", isSymbolicLink: false)
        _ = await engine.chooseVault(url: vaultURL, resources: resources)
        await engine.turnOn()
        engine.pause()
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        for index in 0..<20 {
            try "note \(index)".write(to: vaultURL.appendingPathComponent("note-\(index).md"), atomically: true, encoding: .utf8)
        }
        let writesBefore = intake.writeCount
        await engine.checkNow()
        XCTAssertEqual(store.document.vaults[vaultID]?.unappliedIntakeOps, [])
        XCTAssertEqual(intake.writeCount - writesBefore, 1)
        guard case .ready(let snapshot) = intake.load() else { return XCTFail("intake unavailable") }
        XCTAssertEqual(snapshot.obsidian.total, 20)
    }

    func testLocationValidatorDocumentsClassAcceptedWithArbitraryUUID() {
        let url = URL(fileURLWithPath: "/private/var/mobile/Containers/Data/Application/12345678-ABCD-EF01-2345-6789ABCDEF01/Documents/MyVault")
        let resources = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/private/var/mobile/Containers/Data/Application/12345678-ABCD-EF01-2345-6789ABCDEF01/Documents/MyVault",
            isSymbolicLink: false,
            isObsidianPresent: true,
            isObsidianDirectory: true,
            isObsidianSymbolicLink: false
        )
        let result = ObsidianLocationValidator.validate(url: url, resources: resources)
        XCTAssertTrue(result.isSuccess)
    }

    func testLocationValidatorRefusals() {
        let url = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/UUID/Documents/MyVault")

        // Non-ubiquitous third-party provider (File Provider Storage)
        let thirdPartyRes = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Library/File Provider Storage/MyVault",
            isSymbolicLink: false
        )

        // Ubiquitous (iCloud)
        let ubiquitousRes = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: true,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/MyVault",
            isSymbolicLink: false
        )

        // Non-local volume
        let nonLocalRes = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: false,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/MyVault",
            isSymbolicLink: false
        )

        // Nil canonicalPath (unclassifiable)
        let unclassifiableRes = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: nil,
            isSymbolicLink: false
        )
        for isPad in [false, true] {
            let sentence = isPad
                ? ObsidianVocabulary.REFUSED_UNSUPPORTED_LOCATION_IPAD
                : ObsidianVocabulary.REFUSED_UNSUPPORTED_LOCATION_IPHONE
            for resources in [thirdPartyRes, ubiquitousRes, nonLocalRes, unclassifiableRes] {
                let result = ObsidianLocationValidator.validate(url: url, resources: resources, isPad: isPad)
                XCTAssertEqual(result.failureError, .unsupportedLocation(sentence: sentence))
            }
        }

        // Symlink root
        let symlinkRootRes = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/MyVault",
            isSymbolicLink: true
        )
        XCTAssertEqual(ObsidianLocationValidator.validate(url: url, resources: symlinkRootRes).failureError, .invalidFolder(sentence: ObsidianVocabulary.REFUSED_INVALID_FOLDER))

        // Symlink .obsidian
        let symlinkConfigRes = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/MyVault",
            isSymbolicLink: false,
            isObsidianPresent: true,
            isObsidianDirectory: true,
            isObsidianSymbolicLink: true
        )
        XCTAssertEqual(ObsidianLocationValidator.validate(url: url, resources: symlinkConfigRes).failureError, .invalidFolder(sentence: ObsidianVocabulary.REFUSED_INVALID_FOLDER))

        // Missing .obsidian
        let missingConfigRes = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/MyVault",
            isSymbolicLink: false,
            isObsidianPresent: false,
            isObsidianDirectory: false,
            isObsidianSymbolicLink: false
        )
        XCTAssertEqual(ObsidianLocationValidator.validate(url: url, resources: missingConfigRes).failureError, .invalidFolder(sentence: ObsidianVocabulary.REFUSED_INVALID_FOLDER))
    }

    func testRefusalPreservesPreviousVault() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultAURL = try self.createTestVault(name: "VaultA")
        let resA = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/VaultA",
            isSymbolicLink: false
        )
        let outA = await engine.chooseVault(url: vaultAURL, resources: resA)
        XCTAssertTrue(outA.isSuccess)
        let selectedA = engine.status.selectedVaultID
        XCTAssertNotNil(selectedA)

        // Choose invalid vault B
        let vaultBURL = self.testDir.appendingPathComponent("VaultB", isDirectory: true)
        let resB = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: true, // iCloud -> refusal
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Library/Mobile Documents/VaultB",
            isSymbolicLink: false
        )
        let outB = await engine.chooseVault(url: vaultBURL, resources: resB)
        XCTAssertFalse(outB.isSuccess)
        // Selected vault is still VaultA
        XCTAssertEqual(engine.status.selectedVaultID, selectedA)
    }

    // MARK: - 2. Walk & Exclusion Tests

    func testWalkerExclusionsAndSymlinks() throws {
        let vaultURL = try self.createTestVault(name: "WalkerVault")

        // Regular note
        let note1 = vaultURL.appendingPathComponent("note1.md")
        try "# Note 1\nContent".write(to: note1, atomically: true, encoding: .utf8)

        // Nested note
        let sub = vaultURL.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let note2 = sub.appendingPathComponent("note2.md")
        try "# Note 2\nNested".write(to: note2, atomically: true, encoding: .utf8)

        // Dot file (.hidden.md)
        let hidden = vaultURL.appendingPathComponent(".hidden.md")
        try "hidden".write(to: hidden, atomically: true, encoding: .utf8)

        // Templates folders
        let templates = vaultURL.appendingPathComponent("templates", isDirectory: true)
        try FileManager.default.createDirectory(at: templates, withIntermediateDirectories: true)
        try "template".write(to: templates.appendingPathComponent("tmpl.md"), atomically: true, encoding: .utf8)

        let uTemplates = vaultURL.appendingPathComponent("_templates", isDirectory: true)
        try FileManager.default.createDirectory(at: uTemplates, withIntermediateDirectories: true)
        try "template".write(to: uTemplates.appendingPathComponent("tmpl.md"), atomically: true, encoding: .utf8)

        // Symlink note (should be excluded without error)
        let symlinkNote = vaultURL.appendingPathComponent("symlink.md")
        try? FileManager.default.createSymbolicLink(at: symlinkNote, withDestinationURL: note1)

        let snapshot = try ObsidianVaultWalker.walk(rootURL: vaultURL)
        let walkedPaths = Set(snapshot.notes.map(\.relativePath))

        XCTAssertTrue(walkedPaths.contains("note1.md"))
        XCTAssertTrue(walkedPaths.contains("nested/note2.md"))
        XCTAssertFalse(walkedPaths.contains(".hidden.md"))
        XCTAssertFalse(walkedPaths.contains("templates/tmpl.md"))
        XCTAssertFalse(walkedPaths.contains("_templates/tmpl.md"))
        XCTAssertFalse(walkedPaths.contains("symlink.md"))
    }

    // MARK: - 3. First Scan & Intake Seeding

    func testFirstScanSeedsIntakeAtZeroAndEmitsChangedNotes() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "SeedVault")
        let note1 = vaultURL.appendingPathComponent("note1.md")
        try "Hello World".write(to: note1, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/SeedVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        // Intake should be seeded at 0
        guard case .ready(let snap) = intake.load() else {
            XCTFail("intake not ready")
            return
        }
        XCTAssertEqual(snap.obsidian.total, 0)

        // Engine store should have recorded the note as a pending changed note
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let vaultState = try XCTUnwrap(store.document.vaults[vaultID])
        XCTAssertEqual(vaultState.pendingChanges.count, 1)
        XCTAssertEqual(vaultState.pendingChanges.first?.change, .changed)
        XCTAssertEqual(vaultState.pendingChanges.first?.path, "note1.md")
        XCTAssertEqual(vaultState.frozenBaselineHashes.count, 1)
    }

    func testUnchangedMtimeAndSizeSkipFileRead() throws {
        let vaultURL = try self.createTestVault(name: "SkipVault")
        let noteURL = vaultURL.appendingPathComponent("file.md")
        try "Original Text".write(to: noteURL, atomically: true, encoding: .utf8)

        // First walk
        let snap1 = try ObsidianVaultWalker.walk(rootURL: vaultURL)
        XCTAssertEqual(snap1.notes.count, 1)
        let note = snap1.notes[0]
        guard case .sendable(let text, let hash) = note.content else {
            XCTFail("expected sendable note")
            return
        }

        // Prepare previousTable
        var lookup: [String: (mtimeMs: Int64, size: Int64, contentHash: String, text: String)] = [:]
        lookup[note.relativePath] = (note.mtimeMs, note.size, hash, text)

        // Second walk with identical file: content should be reused
        let snap2 = try ObsidianVaultWalker.walk(rootURL: vaultURL, previousTable: lookup)
        XCTAssertEqual(snap2.notes.count, 1)
        guard case .sendable(let text2, let hash2) = snap2.notes[0].content else {
            XCTFail("expected sendable note")
            return
        }
        XCTAssertEqual(hash2, hash)
        XCTAssertEqual(text2, text)
    }

    func testEqualHashIsNotAChange() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "HashEqualVault")
        let noteURL = vaultURL.appendingPathComponent("note.md")
        try "Content".write(to: noteURL, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/HashEqualVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let countAfterScan1 = store.document.vaults[vaultID]?.pendingChanges.count ?? 0

        // Touch the file: same content, touch changes mtime
        let later = Date(timeIntervalSinceNow: 10)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: noteURL.path)

        await engine.checkNow()
        let countAfterScan2 = store.document.vaults[vaultID]?.pendingChanges.count ?? 0
        XCTAssertEqual(countAfterScan1, countAfterScan2, "Touch without content change must not emit a pending change")
    }

    // MARK: - 4. Rename & Delayed Removal

    func testDelayedRemovalRequiresTwoScans() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "RemovalVault")
        let noteURL = vaultURL.appendingPathComponent("toBeRemoved.md")
        try "Bye bye".write(to: noteURL, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/RemovalVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        // Seal the baseline through the real packer before testing removal of
        // an existing note. A wholly mutable first sight is correctly dropped.
        let initial = try XCTUnwrap(store.document.vaults[vaultID]?.pendingChanges.first)
        let afterClose = Date(timeIntervalSince1970: TimeInterval(initial.changedAt.closeEpochSeconds + 1))
        engine.clock = { afterClose }
        await engine.closeDueWindowsAndDeliver()
        XCTAssertEqual(store.document.vaults[vaultID]?.outboxItems.count, 1)

        // Delete the file
        try FileManager.default.removeItem(at: noteURL)

        // First scan missing: recorded as firstObservedMissingAt, no removal emitted yet
        await engine.checkNow()
        XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges.count, 0)
        XCTAssertNotNil(store.document.vaults[vaultID]?.table["toBeRemoved.md"]?.firstObservedMissingAt)

        // Second scan missing: removal emitted
        await engine.checkNow()
        let changes = store.document.vaults[vaultID]?.pendingChanges ?? []
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.change, .removed)
        XCTAssertEqual(changes.first?.path, "toBeRemoved.md")
    }

    func testRenameViaDocumentIdentifierOrContentHash() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "RenameVault")
        let oldURL = vaultURL.appendingPathComponent("old.md")
        try "Renamed Content".write(to: oldURL, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/RenameVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        store.document.vaults[vaultID]?.pendingChanges.removeAll()

        // Move the file
        let newURL = vaultURL.appendingPathComponent("new.md")
        try FileManager.default.moveItem(at: oldURL, to: newURL)

        await engine.checkNow()
        let changes = store.document.vaults[vaultID]?.pendingChanges ?? []
        XCTAssertEqual(changes.count, 1)
        let rename = try XCTUnwrap(changes.first)
        XCTAssertEqual(rename.change, .renamed)
        XCTAssertEqual(rename.path, "new.md")
        XCTAssertEqual(rename.previousPath, "old.md")
    }

    // MARK: - 5. Coalescing in 5-Minute Windows

    func testSameWindowCoalescing() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "CoalesceVault")
        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/CoalesceVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)

        // Multiple saves of note.md in same window replace text
        let noteURL = vaultURL.appendingPathComponent("note.md")
        try "First Text".write(to: noteURL, atomically: true, encoding: .utf8)
        await engine.checkNow()

        try "Second Text".write(to: noteURL, atomically: true, encoding: .utf8)
        await engine.checkNow()

        let logicalID = try XCTUnwrap(store.document.vaults[vaultID]?.table["note.md"]?.logicalID)
        let changes = store.document.vaults[vaultID]?.pendingChanges.filter { $0.logicalKey == logicalID } ?? []
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.text, "Second Text")
    }

    func testWindowAEditPreservedWhenWindowBRenameOccurs() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "WindowVault")
        let noteURL = vaultURL.appendingPathComponent("note.md")
        try "Window A Text".write(to: noteURL, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/WindowVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let initialChanges = store.document.vaults[vaultID]?.pendingChanges ?? []
        XCTAssertEqual(initialChanges.count, 1)
        let changeA = initialChanges[0]
        XCTAssertEqual(changeA.path, "note.md")

        // Advance clock to Window B (+400 seconds)
        engine.clock = { Date(timeIntervalSince1970: 1794156000 + 400) }

        // Rename in window B
        let renamedURL = vaultURL.appendingPathComponent("renamed.md")
        try FileManager.default.moveItem(at: noteURL, to: renamedURL)

        await engine.checkNow()

        let changes = store.document.vaults[vaultID]?.pendingChanges ?? []
        // Edit from window A must still be preserved, and rename from window B added
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes[0].path, "note.md")
        XCTAssertEqual(changes[1].path, "renamed.md")
        XCTAssertEqual(changes[1].previousPath, "note.md")
    }

    // MARK: - 6. Failure & Error Safety

    func testCancellationLeavesStateUnmodified() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "CancelVault")
        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/CancelVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let genBefore = store.document.generation

        // Cancelled background refresh should return false and leave generation
        let task = Task {
            await engine.backgroundRefresh()
        }
        task.cancel()
        _ = await task.value

        XCTAssertEqual(store.document.generation, genBefore)
    }

    // MARK: - 7. Acceptance Cases

    func testFutureAndBackwardMtime() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "TimeVault")
        let noteURL = vaultURL.appendingPathComponent("timeNote.md")
        try "Content 1".write(to: noteURL, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/TimeVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        store.document.vaults[vaultID]?.pendingChanges.removeAll()

        // 1. Future mtime (> now): must use observation time
        let futureDate = Date(timeIntervalSinceNow: 3600)
        try "Content 2".write(to: noteURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: noteURL.path)

        let obsDate1 = Date(timeIntervalSince1970: 1_700_000_100)
        engine.clock = { obsDate1 }
        await engine.checkNow()

        let changes1 = store.document.vaults[vaultID]?.pendingChanges ?? []
        XCTAssertEqual(changes1.count, 1)
        XCTAssertEqual(changes1.first?.changedAt.epochSeconds, Int64(obsDate1.timeIntervalSince1970))

        // 2. Backward mtime (<= lastReportedTime): must use observation time
        let pastDate = Date(timeIntervalSince1970: 1_000_000_000)
        try "Content 3".write(to: noteURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: pastDate], ofItemAtPath: noteURL.path)

        let obsDate2 = Date(timeIntervalSince1970: 1_700_000_200)
        engine.clock = { obsDate2 }
        await engine.checkNow()

        let changes2 = store.document.vaults[vaultID]?.pendingChanges ?? []
        let lastChange = changes2.last
        XCTAssertEqual(lastChange?.changedAt.epochSeconds, Int64(obsDate2.timeIntervalSince1970))
    }

    private func ready(_ store: SourceIntakeStore) throws -> SourceIntakeSnapshot {
        guard case .ready(let snapshot) = store.load() else {
            XCTFail("Intake store not ready")
            throw CocoaError(.fileReadCorruptFile)
        }
        return snapshot
    }

    func testNoteOversizeMoveByDocIDThenShrinks() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)
        engine.documentIdentifierProvider = { url in
            if url.lastPathComponent == "note.md" || url.lastPathComponent == "moved.md" {
                return 1001
            }
            return nil
        }

        let vaultURL = try self.createTestVault(name: "SizeVault")
        let noteURL = vaultURL.appendingPathComponent("note.md")
        try "Normal note".write(to: noteURL, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/SizeVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let intakeAfterBaseline = try self.ready(intake).obsidian.total

        // Note grows past limit (> 4 MiB)
        let largeData = Data(repeating: 0x41, count: ObsidianWire.maxNoteFileSizeBytes + 1024)
        try largeData.write(to: noteURL)

        await engine.checkNow()
        XCTAssertEqual(store.document.vaults[vaultID]?.tooLargeCount, 1)
        // No removal emitted
        let removals1 = store.document.vaults[vaultID]?.pendingChanges.filter { $0.change == .removed } ?? []
        XCTAssertTrue(removals1.isEmpty)

        // Move note by documentIdentifier while too large
        let movedURL = vaultURL.appendingPathComponent("moved.md")
        try FileManager.default.moveItem(at: noteURL, to: movedURL)

        await engine.checkNow()
        let removals2 = store.document.vaults[vaultID]?.pendingChanges.filter { $0.change == .removed } ?? []
        XCTAssertTrue(removals2.isEmpty)

        // Shrink back <= 4 MiB
        try "Shrunk back".write(to: movedURL, atomically: true, encoding: .utf8)
        await engine.checkNow()

        let removals3 = store.document.vaults[vaultID]?.pendingChanges.filter { $0.change == .removed } ?? []
        XCTAssertTrue(removals3.isEmpty)

        // No new intake count
        let intakeFinal = try self.ready(intake).obsidian.total
        XCTAssertEqual(intakeFinal, intakeAfterBaseline)
    }

    func testDeleteThenCreatePairsByHash() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "DeleteCreateVault")
        let fileA = vaultURL.appendingPathComponent("fileA.md")
        try "Identical content for hash pairing".write(to: fileA, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/DeleteCreateVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        store.document.vaults[vaultID]?.pendingChanges.removeAll()

        // Delete file A and create file B with identical content
        try FileManager.default.removeItem(at: fileA)
        let fileB = vaultURL.appendingPathComponent("fileB.md")
        try "Identical content for hash pairing".write(to: fileB, atomically: true, encoding: .utf8)

        await engine.checkNow()

        let changes = store.document.vaults[vaultID]?.pendingChanges ?? []
        XCTAssertEqual(changes.count, 1)
        let rename = try XCTUnwrap(changes.first)
        XCTAssertEqual(rename.change, .renamed)
        XCTAssertEqual(rename.path, "fileB.md")
        XCTAssertEqual(rename.previousPath, "fileA.md")
    }

    func testDuplicateContentMatchedOneToOne() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "DupContentVault")
        let a1 = vaultURL.appendingPathComponent("a1.md")
        let a2 = vaultURL.appendingPathComponent("a2.md")
        try "Duplicate Content".write(to: a1, atomically: true, encoding: .utf8)
        try "Duplicate Content".write(to: a2, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/DupContentVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        store.document.vaults[vaultID]?.pendingChanges.removeAll()

        // Delete both a1 and a2, create b1 and b2
        try FileManager.default.removeItem(at: a1)
        try FileManager.default.removeItem(at: a2)
        let b1 = vaultURL.appendingPathComponent("b1.md")
        let b2 = vaultURL.appendingPathComponent("b2.md")
        try "Duplicate Content".write(to: b1, atomically: true, encoding: .utf8)
        try "Duplicate Content".write(to: b2, atomically: true, encoding: .utf8)

        await engine.checkNow()

        let changes = store.document.vaults[vaultID]?.pendingChanges ?? []
        XCTAssertEqual(changes.count, 2)
        for change in changes {
            XCTAssertEqual(change.change, .renamed)
        }
        let oldPaths = Set(changes.compactMap(\.previousPath))
        let newPaths = Set(changes.map(\.path))
        XCTAssertEqual(oldPaths, ["a1.md", "a2.md"])
        XCTAssertEqual(newPaths, ["b1.md", "b2.md"])
    }

    func testContentIdenticalRenameAnchor() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        engine.clock = { baseDate }

        let vaultURL = try self.createTestVault(name: "AnchorVault")
        let noteA = vaultURL.appendingPathComponent("noteA.md")
        let noteB = vaultURL.appendingPathComponent("noteB.md")
        try "Content A".write(to: noteA, atomically: true, encoding: .utf8)
        try "Content B".write(to: noteB, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/AnchorVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        store.document.vaults[vaultID]?.pendingChanges.removeAll()

        // Edit Note A with a distinct mtime newer than lastChecked
        let editMtime = Date(timeIntervalSince1970: 1_700_000_050)
        try "Edited Content A".write(to: noteA, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: editMtime], ofItemAtPath: noteA.path)

        // Rename Note B (content-identical)
        let noteBRenamed = vaultURL.appendingPathComponent("noteB_renamed.md")
        try FileManager.default.moveItem(at: noteB, to: noteBRenamed)

        let obsDate = Date(timeIntervalSince1970: 1_700_000_100)
        engine.clock = { obsDate }
        await engine.checkNow()

        let changes = store.document.vaults[vaultID]?.pendingChanges ?? []
        let renameB = try XCTUnwrap(changes.first(where: { $0.path == "noteB_renamed.md" }))
        // Content-identical rename anchors to Note A's mtime (1_700_000_050), not obsDate
        XCTAssertEqual(renameB.changedAt.epochSeconds, Int64(editMtime.timeIntervalSince1970))
    }

    func testLaterChangeAfterClosedWindowUsesNewWindow() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "WindowShiftVault")
        let note = vaultURL.appendingPathComponent("note.md")
        try "Initial".write(to: note, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/WindowShiftVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        store.document.vaults[vaultID]?.pendingChanges.removeAll()

        // Edit in Window 1 (epoch 1_700_000_000)
        let time1 = Date(timeIntervalSince1970: 1_700_000_000)
        engine.clock = { time1 }
        try "Edit 1".write(to: note, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: time1], ofItemAtPath: note.path)
        await engine.checkNow()

        let changes1 = store.document.vaults[vaultID]?.pendingChanges ?? []
        XCTAssertEqual(changes1.count, 1)
        let window1Key = changes1[0].windowKey

        // Advance past window close (+400 seconds)
        let time2 = Date(timeIntervalSince1970: 1_700_000_400)
        engine.clock = { time2 }
        await engine.closeDueWindowsAndDeliver()

        // Pending changes from window 1 are packed to outbox
        let pendingAfterClose = store.document.vaults[vaultID]?.pendingChanges ?? []
        XCTAssertTrue(pendingAfterClose.isEmpty)
        XCTAssertEqual(store.document.vaults[vaultID]?.outboxItems.count, 1)

        // Edit 2 in Window 2
        try "Edit 2".write(to: note, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: time2], ofItemAtPath: note.path)
        await engine.checkNow()

        let changes2 = store.document.vaults[vaultID]?.pendingChanges ?? []
        XCTAssertEqual(changes2.count, 1)
        XCTAssertNotEqual(changes2[0].windowKey, window1Key)
    }

    func testIncompleteEnumerationAndFailedPrivateWrite() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "ErrorFaultVault")
        let note = vaultURL.appendingPathComponent("note.md")
        try "Original".write(to: note, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/ErrorFaultVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let lastCheckedBefore = store.document.vaults[vaultID]?.lastChecked

        // Simulate failed private write
        store.testFailNextSave = true
        try "Modified".write(to: note, atomically: true, encoding: .utf8)

        await engine.checkNow()

        // Prior rows kept, lastChecked not advanced
        XCTAssertEqual(store.document.vaults[vaultID]?.lastChecked, lastCheckedBefore)
        XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Original")
    }

    func testFinishedScanAfterOffOrReselectionDoesNotPublish() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "OffReselectVault")
        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/OffReselectVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        // Turn off increments generation
        let genBefore = store.document.generation
        await engine.turnOff()
        XCTAssertGreaterThan(store.document.generation, genBefore)

        // Reselect vault also increments generation
        let genBeforeReselect = store.document.generation
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        XCTAssertGreaterThan(store.document.generation, genBeforeReselect)
    }

    func testRelaunchReplaysPendingAndAdoption() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "RelaunchVault")
        let note = vaultURL.appendingPathComponent("note.md")
        try "Persistent Content".write(to: note, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/RelaunchVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let pendingCount = store.document.vaults[vaultID]?.pendingChanges.count ?? 0
        XCTAssertGreaterThan(pendingCount, 0)

        // Relaunch by creating a new store instance from same directory
        let reloadedStore = ObsidianStore(rootURL: self.storeURL)
        let reloadedPending = reloadedStore.document.vaults[vaultID]?.pendingChanges.count ?? 0
        XCTAssertEqual(reloadedPending, pendingCount)
    }

    func testInterruptedBaselineAndIntakeCounting() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "IntakeVault")
        let note1 = vaultURL.appendingPathComponent("note1.md")
        try "Note 1".write(to: note1, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/IntakeVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        // Baseline seeds at zero
        let snap1 = try self.ready(intake)
        XCTAssertEqual(snap1.obsidian.total, 0)

        // New note increments intake once
        let note2 = vaultURL.appendingPathComponent("note2.md")
        try "Note 2".write(to: note2, atomically: true, encoding: .utf8)
        await engine.checkNow()

        let snap2 = try self.ready(intake)
        XCTAssertEqual(snap2.obsidian.total, 1)

        // Edit does not increment intake
        try "Note 2 edited".write(to: note2, atomically: true, encoding: .utf8)
        await engine.checkNow()
        let snap3 = try self.ready(intake)
        XCTAssertEqual(snap3.obsidian.total, 1)

        // Rename does not increment intake
        let note2Renamed = vaultURL.appendingPathComponent("note2_renamed.md")
        try FileManager.default.moveItem(at: note2, to: note2Renamed)
        await engine.checkNow()
        let snap4 = try self.ready(intake)
        XCTAssertEqual(snap4.obsidian.total, 1)

        // Paused new note still counts intake
        engine.pause()
        let note3 = vaultURL.appendingPathComponent("note3.md")
        try "Note 3".write(to: note3, atomically: true, encoding: .utf8)
        await engine.checkNow()
        let snap5 = try self.ready(intake)
        XCTAssertEqual(snap5.obsidian.total, 2)
    }

    // MARK: - Filesystem Fixture Tests

    func testVaultRootOrObsidianUnreadableKeepsPriorRowsLastCheckedUnchanged() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "UnreadableVault")
        let note = vaultURL.appendingPathComponent("note.md")
        try "Original Note".write(to: note, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/UnreadableVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let lastChecked1 = try XCTUnwrap(store.document.vaults[vaultID]?.lastChecked)
        XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Original Note")

        // 1. Chmod vault root unreadable
        chmod(vaultURL.path, 0000)
        do {
            defer { chmod(vaultURL.path, 0755) }
            await engine.checkNow()
            XCTAssertEqual(store.document.vaults[vaultID]?.lastChecked, lastChecked1)
            XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Original Note")
            XCTAssertNil(store.document.vaults[vaultID]?.table["note.md"]?.firstObservedMissingAt)
            XCTAssertFalse((store.document.vaults[vaultID]?.pendingChanges ?? []).contains { $0.change == .removed })
        }

        // 2. Chmod .obsidian unreadable
        let obsDir = vaultURL.appendingPathComponent(".obsidian")
        chmod(obsDir.path, 0000)
        do {
            defer { chmod(obsDir.path, 0755) }
            await engine.checkNow()
            XCTAssertEqual(store.document.vaults[vaultID]?.lastChecked, lastChecked1)
            XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Original Note")
            XCTAssertNil(store.document.vaults[vaultID]?.table["note.md"]?.firstObservedMissingAt)
            XCTAssertFalse((store.document.vaults[vaultID]?.pendingChanges ?? []).contains { $0.change == .removed })
        }
    }

    func testUnreadableNoteKeepsLastRowAndPendingStateNotDelete() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "UnreadableNoteVault")
        let note = vaultURL.appendingPathComponent("note.md")
        try "Original Note Content".write(to: note, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/UnreadableNoteVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Original Note Content")
        let pendingBefore = store.document.vaults[vaultID]?.pendingChanges.count ?? 0

        // Make note unreadable
        chmod(note.path, 0000)
        defer { chmod(note.path, 0644) }

        await engine.checkNow()

        // Keeps last row and pending state; not a delete
        XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Original Note Content")
        XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges.count, pendingBefore)
        XCTAssertNil(store.document.vaults[vaultID]?.table["note.md"]?.firstObservedMissingAt)
        XCTAssertFalse((store.document.vaults[vaultID]?.pendingChanges ?? []).contains { $0.change == .removed })
    }

    func testICloudPlaceholderMarksUnavailableNotRemoval() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "ICloudPlaceholderVault")
        let note = vaultURL.appendingPathComponent("note.md")
        try "Known Note Content".write(to: note, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/ICloudPlaceholderVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Known Note Content")

        // Replace note with .note.md.icloud placeholder
        try FileManager.default.removeItem(at: note)
        let placeholder = vaultURL.appendingPathComponent(".note.md.icloud")
        try "placeholder".write(to: placeholder, atomically: true, encoding: .utf8)

        await engine.checkNow()

        // Unavailable count incremented, table keeps prior row, not added to delayed removals
        XCTAssertEqual(store.document.vaults[vaultID]?.unavailableCount, 1)
        XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Known Note Content")
        XCTAssertNil(store.document.vaults[vaultID]?.table["note.md"]?.firstObservedMissingAt)
        XCTAssertFalse((store.document.vaults[vaultID]?.pendingChanges ?? []).contains { $0.change == .removed })
    }

    func testEnumerationFailureDoesNotFinalizeMissingPathNorAdvanceLastChecked() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "SubdirFailureVault")
        let subdir = vaultURL.appendingPathComponent("subfolder", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        let subnote = subdir.appendingPathComponent("subnote.md")
        try "Subnote Content".write(to: subnote, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/SubdirFailureVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let lastChecked1 = try XCTUnwrap(store.document.vaults[vaultID]?.lastChecked)
        XCTAssertEqual(store.document.vaults[vaultID]?.table["subfolder/subnote.md"]?.text, "Subnote Content")

        // Make subdirectory unreadable so contentsOfDirectory throws
        chmod(subdir.path, 0000)
        defer { chmod(subdir.path, 0755) }

        await engine.checkNow()

        // Does not finalize missing path, does not advance lastChecked
        XCTAssertEqual(store.document.vaults[vaultID]?.lastChecked, lastChecked1)
        XCTAssertEqual(store.document.vaults[vaultID]?.table["subfolder/subnote.md"]?.text, "Subnote Content")
        XCTAssertNil(store.document.vaults[vaultID]?.table["subfolder/subnote.md"]?.firstObservedMissingAt)
        XCTAssertFalse((store.document.vaults[vaultID]?.pendingChanges ?? []).contains { $0.change == .removed })
    }

    func testTurnOffInTestHookDoesNotPublishAndCancellationDoesNotRaiseIncompleteScan() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "TestHookVault")
        let note = vaultURL.appendingPathComponent("note.md")
        try "Initial Note".write(to: note, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/TestHookVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Initial Note")

        // Edit note, but install hook that turns off engine before generation check
        try "Late Note Content".write(to: note, atomically: true, encoding: .utf8)
        engine.testAfterWalkBeforeGenerationCheck = {
            engine.turnOff()
        }

        await engine.checkNow()

        // Generation changed, finished walk did not publish to store table
        XCTAssertEqual(store.document.vaults[vaultID]?.table["note.md"]?.text, "Initial Note")
        XCTAssertFalse(engine.incompleteScanOccurred)

        // Cancellation alone does not raise incompleteScanOccurred
        let task = Task {
            await engine.checkNow()
        }
        task.cancel()
        _ = await task.value
        XCTAssertFalse(engine.incompleteScanOccurred)
    }

    func testOutboxWriteFailureKeepsPendingWindow() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "OutboxFailVault")
        let note = vaultURL.appendingPathComponent("note.md")
        try "Outbox Note".write(to: note, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/OutboxFailVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let time1 = Date(timeIntervalSince1970: 1_700_000_000)
        engine.clock = { time1 }

        try "Outbox Note Changed".write(to: note, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: time1], ofItemAtPath: note.path)
        await engine.checkNow()

        let pendingChangesCount = store.document.vaults[vaultID]?.pendingChanges.count ?? 0
        XCTAssertGreaterThan(pendingChangesCount, 0)

        // Make outbox directory unwriteable
        chmod(store.outboxDirectoryURL.path, 0000)
        do {
            defer { chmod(store.outboxDirectoryURL.path, 0755) }
            // Advance clock past window close
            let time2 = Date(timeIntervalSince1970: 1_700_000_400)
            engine.clock = { time2 }
            await engine.closeDueWindowsAndDeliver()

            // Pending window kept because outbox write failed
            XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges.count, pendingChangesCount)
            XCTAssertEqual(store.document.vaults[vaultID]?.outboxItems.count, 0)
        }

        // Reloading ObsidianStore still has the pending rows from the committed scan
        let reloadedStore = ObsidianStore(rootURL: self.storeURL)
        XCTAssertEqual(reloadedStore.document.vaults[vaultID]?.pendingChanges.count, pendingChangesCount)
    }

    func testFailedIntakeWriteAfterNoteCommittedReplaysAtOriginalTime() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "IntakeFailVault")
        let note1 = vaultURL.appendingPathComponent("note1.md")
        try "Baseline Note".write(to: note1, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/IntakeFailVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()

        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let snap1 = try self.ready(intake)
        XCTAssertEqual(snap1.obsidian.total, 0)

        // Make intake directory unwriteable
        chmod(self.intakeURL.path, 0000)
        let originalIntakeTime = Date(timeIntervalSince1970: 1_700_000_123)
        engine.clock = { originalIntakeTime }

        let note2 = vaultURL.appendingPathComponent("note2.md")
        try "New Note".write(to: note2, atomically: true, encoding: .utf8)
        await engine.checkNow()

        // Note committed in store, but intake write failed -> unappliedIntakeOps retains it
        XCTAssertNotNil(store.document.vaults[vaultID]?.table["note2.md"])
        let unapplied = store.document.vaults[vaultID]?.unappliedIntakeOps ?? []
        XCTAssertEqual(unapplied.count, 1)
        XCTAssertEqual(unapplied.first?.intakeTime, originalIntakeTime)

        // Edits do not count again. Renames append an ordered seen-key move,
        // which replays after the original keep without adding to the total.
        try "New Note Edited".write(to: note2, atomically: true, encoding: .utf8)
        await engine.checkNow()
        XCTAssertEqual(store.document.vaults[vaultID]?.unappliedIntakeOps.count, 1)

        let note2Renamed = vaultURL.appendingPathComponent("note2_renamed.md")
        try FileManager.default.moveItem(at: note2, to: note2Renamed)
        await engine.checkNow()
        XCTAssertEqual(store.document.vaults[vaultID]?.unappliedIntakeOps.map(\.kind), [.keep, .move])

        try FileManager.default.removeItem(at: note2Renamed)
        await engine.checkNow()
        XCTAssertEqual(store.document.vaults[vaultID]?.unappliedIntakeOps.map(\.kind), [.keep, .move])

        // Restore intake directory permissions
        chmod(self.intakeURL.path, 0755)

        // Relaunch at a later time
        let replayTime = Date(timeIntervalSince1970: 1_700_010_000)
        let store2 = ObsidianStore(rootURL: self.storeURL)
        let intake2 = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine2 = ObsidianSourceEngine(store: store2, intakeStore: intake2)
        engine2.clock = { replayTime }

        // Counts once at original time
        let snap2 = try self.ready(intake2)
        XCTAssertEqual(snap2.obsidian.total, 1)
        XCTAssertEqual(store2.document.vaults[vaultID]?.unappliedIntakeOps.count, 0)
    }

    func testRePickWithInjectedDocumentIdentifierRestoresSameVaultID() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)

        let vaultURL = try self.createTestVault(name: "DocIDVault")
        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/DocIDVault",
            isSymbolicLink: false
        )

        // 1. Initial pick with injected doc ID 4242
        final class IDBox: @unchecked Sendable {
            var id: Int? = 4242
        }
        let idBox = IDBox()
        engine.documentIdentifierProvider = { _ in idBox.id }
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        let initialVaultID = try XCTUnwrap(store.document.selectedVaultID)
        XCTAssertEqual(store.document.vaults[initialVaultID]?.rootDocumentIdentifier, 4242)

        // 2. Re-pick with same identifier restores initialVaultID
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        let rePickVaultID = try XCTUnwrap(store.document.selectedVaultID)
        XCTAssertEqual(rePickVaultID, initialVaultID)

        // 3. Pick with different doc ID (even with same folder name) does NOT restore initialVaultID
        idBox.id = 8888
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        let differentDocVaultID = try XCTUnwrap(store.document.selectedVaultID)
        XCTAssertNotEqual(differentDocVaultID, initialVaultID)
        XCTAssertEqual(store.document.vaults[differentDocVaultID]?.rootDocumentIdentifier, 8888)
    }

    // MARK: - Progress Line: Delivered & Found Counts

    func testObsidianProgressDeliveredAndFoundCounts() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)
        engine.isPairedProvider = { true }

        let vaultURL = try self.createTestVault(name: "ProgressVault")
        let note1 = vaultURL.appendingPathComponent("note1.md")
        let note2 = vaultURL.appendingPathComponent("note2.md")
        let note3 = vaultURL.appendingPathComponent("note3.md")
        try "Note 1 text".write(to: note1, atomically: true, encoding: .utf8)
        try "Note 2 text".write(to: note2, atomically: true, encoding: .utf8)
        try "Note 3 text".write(to: note3, atomically: true, encoding: .utf8)

        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/ProgressVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)

        // 1. Initial scan commits: found is the committed population (3), delivered is 0 (no acknowledgement)
        await engine.turnOn()
        XCTAssertEqual(engine.status.totalFoundNotes, 3)
        XCTAssertEqual(engine.status.deliveredNotesCount, 0)

        // 2. One multi-note file acknowledged (containing note1 and note2) while note3 is still queued
        let hash1 = try XCTUnwrap(store.document.vaults[vaultID]?.table["note1.md"]?.logicalID)
        let hash2 = try XCTUnwrap(store.document.vaults[vaultID]?.table["note2.md"]?.logicalID)
        let hash3 = try XCTUnwrap(store.document.vaults[vaultID]?.table["note3.md"]?.logicalID)

        let outboxItem1 = ObsidianOutboxItem(
            itemID: UUID(),
            filename: "file1.jsonl",
            window: ObsidianWindow(day: "20261108", segment: "094000_300"),
            createdAt: Date(),
            lineCount: 2,
            byteCount: 100,
            sha256Hex: "hash1",
            timeZoneIdentifier: "America/Denver",
            offsetSeconds: -25200,
            vaultID: vaultID,
            folderName: "ProgressVault",
            noteIdentityHashes: [hash1, hash2]
        )
        let manifest1 = ObsidianTransfer.manifest(for: outboxItem1)

        // A failed acknowledgement save publishes nothing and preserves replayable state.
        let beforeAcknowledgement = store.document
        store.testFailNextDeliveredSave = true
        await engine.recordDelivered(manifest: manifest1, successKind: .delivered(serverPath: nil, serverTimestamp: nil))
        XCTAssertEqual(store.document, beforeAcknowledgement)
        XCTAssertTrue(store.deliveredNotes.isEmpty)
        XCTAssertEqual(engine.status.deliveredNotesCount, 0)
        XCTAssertEqual(engine.status.totalFoundNotes, 3)
        let afterFailedSave = ObsidianStore(rootURL: self.storeURL)
        XCTAssertEqual(afterFailedSave.document, beforeAcknowledgement)
        XCTAssertTrue(afterFailedSave.deliveredNotes.isEmpty)

        // Retrying the same acknowledged file commits its unique notes once.
        await engine.recordDelivered(manifest: manifest1, successKind: .delivered(serverPath: nil, serverTimestamp: nil))
        XCTAssertEqual(engine.status.deliveredNotesCount, 2)
        XCTAssertEqual(engine.status.totalFoundNotes, 3)

        // Duplicate delivery of the same manifest or same path does not add again
        await engine.recordDelivered(manifest: manifest1, successKind: .alreadyStartedOrComplete(serverPath: nil, serverTimestamp: nil))
        XCTAssertEqual(engine.status.deliveredNotesCount, 2)

        // segment_removed does not add notes
        let outboxItem2 = ObsidianOutboxItem(
            itemID: UUID(),
            filename: "file2.jsonl",
            window: ObsidianWindow(day: "20261108", segment: "094500_300"),
            createdAt: Date(),
            lineCount: 1,
            byteCount: 50,
            sha256Hex: "hash2",
            timeZoneIdentifier: "America/Denver",
            offsetSeconds: -25200,
            vaultID: vaultID,
            folderName: "ProgressVault",
            noteIdentityHashes: [hash3]
        )
        let manifest2 = ObsidianTransfer.manifest(for: outboxItem2)
        await engine.recordDelivered(manifest: manifest2, successKind: .removedInJournal)
        XCTAssertEqual(engine.status.deliveredNotesCount, 2)

        // 3. Every note acknowledged -> delivered equals found
        await engine.recordDelivered(manifest: manifest2, successKind: .delivered(serverPath: nil, serverTimestamp: nil))
        XCTAssertEqual(engine.status.deliveredNotesCount, 3)
        XCTAssertEqual(engine.status.deliveredNotesCount, engine.status.totalFoundNotes)

        // 4. A new store on the same directory keeps both numbers across relaunch
        let store2 = ObsidianStore(rootURL: self.storeURL)
        let engine2 = ObsidianSourceEngine(store: store2, intakeStore: intake)
        engine2.isPairedProvider = { true }
        XCTAssertEqual(engine2.status.totalFoundNotes, 3)
        XCTAssertEqual(engine2.status.deliveredNotesCount, 3)
        // With no journal paired there is no journal's progress to show.
        engine2.isPairedProvider = { false }
        XCTAssertEqual(engine2.status.deliveredNotesCount, 0)
    }

    // MARK: - A new pairing: the vault's first setup again

    func testANewPairingSendsTheCurrentNotesOnceAndProgressReachesThemAll() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let intake = SourceIntakeStore(directoryURL: self.intakeURL)
        let engine = ObsidianSourceEngine(store: store, intakeStore: intake)
        engine.isPairedProvider = { true }
        let vaultURL = try self.createTestVault(name: "RepairVault")
        for index in 1...3 {
            try "Note \(index)".write(to: vaultURL.appendingPathComponent("note\(index).md"), atomically: true, encoding: .utf8)
        }
        let res = ObsidianLocationResources(isDirectory: true, isUbiquitousItem: false, volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/RepairVault", isSymbolicLink: false)
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        await engine.turnOn()
        let notes = Self.notes(store, vaultID)
        XCTAssertEqual(notes.count, 3)
        XCTAssertEqual(Self.linesToSend(store, vaultID), notes)
        XCTAssertTrue(engine.markSameNameAccepted(vaultID: vaultID))

        // The first journal takes all three; a later check and a relaunch send nothing more.
        try await Self.deliverEverything(store, vaultID, to: engine)
        XCTAssertEqual(engine.status.deliveredNotesCount, 3)
        await engine.checkNow()
        let relaunched = ObsidianSourceEngine(store: ObsidianStore(rootURL: self.storeURL), intakeStore: intake)
        relaunched.isPairedProvider = { true }
        await relaunched.launch()
        XCTAssertTrue(Self.linesToSend(relaunched.store, vaultID).isEmpty)
        XCTAssertTrue(relaunched.isAcceptedForSameName(vaultID: vaultID))
        XCTAssertEqual(relaunched.status.deliveredNotesCount, 3)

        // A window still waiting when the owner pairs again goes to the new journal as it is.
        let held = ObsidianOutboxItem(itemID: UUID(), filename: "held.jsonl",
            window: ObsidianWindow(day: "20261108", segment: "094000_300"), createdAt: Date(), lineCount: 1,
            byteCount: 10, sha256Hex: "held", timeZoneIdentifier: "America/Denver", offsetSeconds: -25200,
            vaultID: vaultID, folderName: "RepairVault")
        relaunched.store.document.vaults[vaultID]?.outboxItems = [held]
        try relaunched.store.save()

        relaunched.restartFirstSetup()
        XCTAssertEqual(relaunched.status.deliveredNotesCount, 0)
        XCTAssertEqual(relaunched.status.totalFoundNotes, 3)
        XCTAssertFalse(relaunched.isAcceptedForSameName(vaultID: vaultID))
        XCTAssertEqual(relaunched.store.document.vaults[vaultID]?.outboxItems, [held])
        // Saved before it returns.
        let reopened = ObsidianStore(rootURL: self.storeURL)
        XCTAssertFalse(reopened.document.vaults[vaultID]?.sameNameChecked ?? true)
        XCTAssertTrue(reopened.document.vaults[vaultID]?.table.values.allSatisfy { $0.representedPath == nil } ?? false)

        for _ in 0..<200 where Self.linesToSend(relaunched.store, vaultID).count < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(Self.linesToSend(relaunched.store, vaultID), notes)
        XCTAssertTrue(relaunched.store.document.vaults[vaultID]?.outboxItems.contains { $0.itemID == held.itemID } ?? false)
        await relaunched.checkNow()
        XCTAssertEqual(Self.linesToSend(relaunched.store, vaultID), notes)
        try await Self.deliverEverything(relaunched.store, vaultID, to: relaunched)
        XCTAssertEqual(relaunched.status.deliveredNotesCount, 3)
        XCTAssertEqual(relaunched.status.totalFoundNotes, 3)
    }

    func testAStoreFromAnEarlierBuildKeepsItsProgressAndSameNameCheck() throws {
        let earlier = #"""
        {"generation":1,"enabled":true,"paused":false,"selectedVaultID":"v","version":1,"vaults":{"v":{
        "id":"v","folderName":"Notes","table":{},"pendingChanges":[],"outboxItems":[],"frozenBaselineHashes":[],
        "unappliedIntakeOps":[],"acceptedSameNameEndpoints":["token"],"unavailableCount":0,"tooLargeCount":0,
        "acknowledgedNotesByJournal":{"a":["n1","n2"],"b":["n2","n3"]},"foundNotesCount":3,
        "foundNoteIdentities":["n1","n2","n3"],"baselineCompleted":true,"intakeSequence":4}}}
        """#
        try Data(earlier.utf8).write(to: self.storeURL.appendingPathComponent("store.json"))
        let store = ObsidianStore(rootURL: self.storeURL)
        XCTAssertFalse(store.hasFault)
        let vault = try XCTUnwrap(store.document.vaults["v"])
        XCTAssertTrue(vault.sameNameChecked)
        // Which earlier journal is paired is unknown: only what both have counts.
        XCTAssertEqual(store.deliveredNotes["v"], ["n2"])
        XCTAssertEqual(vault.intakeSequence, 4)
    }

    func testVaultAccessLossClassificationRespectsDomainAndUnderlyingErrors() {
        XCTAssertTrue(ObsidianSourceEngine.isVaultAccessLoss(ObsidianWalkError.unreadableRootOrConfig))
        XCTAssertTrue(ObsidianSourceEngine.isVaultAccessLoss(CocoaError(.fileReadNoPermission)))
        XCTAssertTrue(ObsidianSourceEngine.isVaultAccessLoss(CocoaError(.fileReadNoSuchFile)))
        XCTAssertTrue(ObsidianSourceEngine.isVaultAccessLoss(CocoaError(.fileNoSuchFile)))
        XCTAssertTrue(ObsidianSourceEngine.isVaultAccessLoss(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))))
        XCTAssertTrue(ObsidianSourceEngine.isVaultAccessLoss(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        XCTAssertTrue(ObsidianSourceEngine.isVaultAccessLoss(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))))

        let wrappedMissing = NSError(
            domain: "TestWrapperDomain",
            code: 99,
            userInfo: [NSUnderlyingErrorKey: CocoaError(.fileReadNoSuchFile)]
        )
        XCTAssertTrue(ObsidianSourceEngine.isVaultAccessLoss(wrappedMissing))

        let wrappedPosix = NSError(
            domain: "TestWrapperDomain",
            code: 99,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))]
        )
        XCTAssertTrue(ObsidianSourceEngine.isVaultAccessLoss(wrappedPosix))

        // Mid-walk enumeration failures and non-Cocoa errors sharing integer code 4 (EINTR) must NOT trigger accessLost.
        XCTAssertFalse(ObsidianSourceEngine.isVaultAccessLoss(ObsidianWalkError.enumerationFailed))
        XCTAssertFalse(ObsidianSourceEngine.isVaultAccessLoss(NSError(domain: NSPOSIXErrorDomain, code: Int(EINTR))))
        XCTAssertFalse(ObsidianSourceEngine.isVaultAccessLoss(NSError(domain: "OtherDomain", code: CocoaError.fileNoSuchFile.rawValue)))
    }

    func testTransientEnumerationFailureStaysCalmOnTileWhileKeepingDiagnosticsAndMissingRootBecomesAccessLost() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let engine = ObsidianSourceEngine(store: store)
        let vaultURL = try self.createTestVault(name: "SignalVault")
        let subdir = vaultURL.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        try "hello".write(to: subdir.appendingPathComponent("note.md"), atomically: true, encoding: .utf8)
        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/SignalVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)
        await engine.turnOn()
        XCTAssertEqual(engine.status.tileState, .active)

        // Subdirectory enumeration failure stays calm on tile while still exporting diagnostics.
        chmod(subdir.path, 0o000)
        do {
            defer { chmod(subdir.path, 0o755) }
            await engine.checkNow()
            XCTAssertTrue(engine.incompleteScanOccurred)
            XCTAssertNil(engine.status.attention)
            XCTAssertEqual(engine.status.tileState, .active)
            XCTAssertTrue(engine.diagnosticLines.contains { $0.hasPrefix("obsidian: needs attention: incomplete_scan ") })
        }

        // Delivery-queue attention does NOT blame the Obsidian source tile.
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)
        let item = ObsidianOutboxItem(
            itemID: UUID(),
            filename: "w.jsonl",
            window: ObsidianWindow(day: "20261213", segment: "100000_300"),
            createdAt: Date(),
            lineCount: 1,
            byteCount: 10,
            sha256Hex: "abc",
            timeZoneIdentifier: "America/Denver",
            offsetSeconds: -25200,
            vaultID: vaultID,
            folderName: "SignalVault",
            noteIdentityHashes: ["h1"]
        )
        let attentionManifest = ObsidianTransfer.manifest(for: item)
        engine.transferSnapshots = [
            TransferItemSnapshot(
                manifest: attentionManifest,
                state: .attention,
                attempts: 1,
                refusalPaced: false
            ),
        ]
        engine.refreshStatus()
        XCTAssertNil(engine.status.attention)
        XCTAssertEqual(engine.status.tileState, .active)

        // Removing the vault root maps cleanly to accessLost and populates Home tile subtext.
        try FileManager.default.removeItem(at: vaultURL)
        await engine.checkNow()
        XCTAssertEqual(engine.status.attention, .accessLost)
        XCTAssertEqual(engine.status.tileState, .needsAttention)
        let homeSource = makeObsidianSource(engine, isJournalPaired: true)
        XCTAssertEqual(homeSource.state, .needsAttention)
        XCTAssertEqual(homeSource.subtextOverride, ObsidianVocabulary.ACCESS_LOST)
    }

    func testMidScanTileStateIsCheckingOnlyOnInitialScanNotRoutinePolls() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let engine = ObsidianSourceEngine(store: store)
        let vaultURL = try self.createTestVault(name: "MidScanVault")
        try "initial".write(to: vaultURL.appendingPathComponent("note.md"), atomically: true, encoding: .utf8)
        let res = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/MidScanVault",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vaultURL, resources: res)

        var observedStates: [SourceState] = []
        engine.testAfterWalkBeforeGenerationCheck = {
            observedStates.append(engine.status.tileState)
        }

        // First scan (lastChecked == nil) -> .checking
        await engine.turnOn()
        // Routine poll (lastChecked != nil) -> .active
        await engine.checkNow()
        // Routine poll while paused (lastChecked != nil) -> .paused
        engine.pause()
        await engine.checkNow()

        XCTAssertEqual(observedStates, [.checking, .active, .paused])
    }

    func testChooseVaultWhileEnabledScansReplacementEvenMidWalkAndPreservesAccessLostOnSaveFailure() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let engine = ObsidianSourceEngine(store: store)
        let vault1 = try self.createTestVault(name: "VaultOne")
        try "one".write(to: vault1.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        let vault2 = try self.createTestVault(name: "VaultTwo")
        try "two".write(to: vault2.appendingPathComponent("fresh.md"), atomically: true, encoding: .utf8)
        let res1 = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/VaultOne",
            isSymbolicLink: false
        )
        let res2 = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/VaultTwo",
            isSymbolicLink: false
        )
        _ = await engine.chooseVault(url: vault1, resources: res1)
        await engine.turnOn()

        // Edit vault1 so commitPlannedVault runs and suspends while isScanning == true;
        // trigger chooseVault(vault2) during that active scan.
        try "one-edited".write(to: vault1.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        var rechooseTask: Task<Result<Void, ObsidianLocationRefusal>, Never>?
        engine.testAfterWalkBeforeGenerationCheck = {
            engine.testAfterWalkBeforeGenerationCheck = nil
            rechooseTask = Task { @MainActor in
                await engine.chooseVault(url: vault2, resources: res2)
            }
        }
        await engine.checkNow()
        let unwrappedTask = try XCTUnwrap(rechooseTask)
        let rechooseResult = await unwrappedTask.value
        XCTAssertTrue(rechooseResult.isSuccess)
        let vault2ID = try XCTUnwrap(store.document.selectedVaultID)
        XCTAssertEqual(store.document.vaults[vault2ID]?.folderName, "VaultTwo")
        XCTAssertNotNil(store.document.vaults[vault2ID]?.lastChecked)
        XCTAssertEqual(store.document.vaults[vault2ID]?.table["fresh.md"]?.text, "two")

        // Delete vault2 so accessLost triggers, then block store writes and verify failed chooseVault keeps accessLost.
        try FileManager.default.removeItem(at: vault2)
        await engine.checkNow()
        XCTAssertEqual(engine.status.attention, .accessLost)

        let vault3 = try self.createTestVault(name: "VaultThree")
        let res3 = ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/VaultThree",
            isSymbolicLink: false
        )
        chmod(self.storeURL.path, 0o555)
        do {
            defer { chmod(self.storeURL.path, 0o755) }
            let failedChoose = await engine.chooseVault(url: vault3, resources: res3)
            XCTAssertFalse(failedChoose.isSuccess)
            XCTAssertEqual(engine.status.attention, .accessLost)
            XCTAssertEqual(engine.status.tileState, .needsAttention)
        }
    }

    /// The notes an open window or the outbox holds for the journal, one entry per line.
    private static func linesToSend(_ store: ObsidianStore, _ vaultID: String) -> [String] {
        guard let vault = store.document.vaults[vaultID] else { return [] }
        return (vault.pendingChanges.map(\.logicalKey) + vault.outboxItems.flatMap(\.noteIdentityHashes)).sorted()
    }

    private static func notes(_ store: ObsidianStore, _ vaultID: String) -> [String] {
        store.document.vaults[vaultID]?.table.values.map(\.logicalID).sorted() ?? []
    }

    /// The journal takes what is waiting: the lines leave and every note is acknowledged.
    private static func deliverEverything(_ store: ObsidianStore, _ vaultID: String, to engine: ObsidianSourceEngine) async throws {
        let lines = Self.linesToSend(store, vaultID)
        let item = ObsidianOutboxItem(itemID: UUID(), filename: "sent.jsonl",
            window: ObsidianWindow(day: "20261108", segment: "094000_300"), createdAt: Date(),
            lineCount: lines.count, byteCount: 10, sha256Hex: "sent",
            timeZoneIdentifier: "America/Denver", offsetSeconds: -25200, vaultID: vaultID, folderName: "vault",
            noteIdentityHashes: lines)
        store.document.vaults[vaultID]?.pendingChanges.removeAll()
        store.document.vaults[vaultID]?.outboxItems.removeAll()
        try store.save()
        await engine.recordDelivered(manifest: ObsidianTransfer.manifest(for: item),
            successKind: .delivered(serverPath: nil, serverTimestamp: nil))
    }

    // MARK: - Scan-Before-Pack Ordering & Orphan Outbox Pruning

    private func makeLocalVaultResources(name: String) -> ObsidianLocationResources {
        ObsidianLocationResources(
            isDirectory: true,
            isUbiquitousItem: false,
            volumeIsLocal: true,
            canonicalPath: "/var/mobile/Containers/Data/Application/UUID/Documents/\(name)",
            isSymbolicLink: false
        )
    }

    /// Creates a vault with `note.md` sealed in W0, edited to "v2" in W1, removed from disk, and
    /// observed missing once at W1+30 while paused. Returns `(store, engine, vaultID, initialItemID)`.
    private func preparePendingDeleteAfterFirstMiss(name: String, storeSubdir: String) async throws -> (ObsidianStore, ObsidianSourceEngine, String, UUID) {
        let dir = self.testDir.appendingPathComponent(storeSubdir, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ObsidianStore(rootURL: dir)
        let engine = ObsidianSourceEngine(store: store)
        engine.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Denver"))

        let vaultURL = try self.createTestVault(name: name)
        let noteURL = vaultURL.appendingPathComponent("note.md")
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)
        try "v1".write(to: noteURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: noteURL.path)

        let t0Obs = Date(timeIntervalSince1970: 1_700_000_110)
        engine.clock = { t0Obs }
        _ = await engine.chooseVault(url: vaultURL, resources: self.makeLocalVaultResources(name: name))
        await engine.turnOn()
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)

        // Seal W0 (closes at 1_700_000_490).
        let tSeal = Date(timeIntervalSince1970: 1_700_000_495)
        engine.clock = { tSeal }
        await engine.closeDueWindowsAndDeliver()
        let initialItem = try XCTUnwrap(store.document.vaults[vaultID]?.outboxItems.first)

        // Edit in W1 (closes at 1_700_000_790).
        let tEdit = Date(timeIntervalSince1970: 1_700_000_500)
        try "v2".write(to: noteURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: tEdit], ofItemAtPath: noteURL.path)
        let tEditObs = Date(timeIntervalSince1970: 1_700_000_505)
        engine.clock = { tEditObs }
        await engine.checkNow()
        XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges.count, 1)

        // Delete on disk, record first miss at W1+120 while paused.
        try FileManager.default.removeItem(at: noteURL)
        engine.pause()
        let tMiss1 = Date(timeIntervalSince1970: 1_700_000_520)
        engine.clock = { tMiss1 }
        await engine.checkNow()
        XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges.count, 1)
        return (store, engine, vaultID, initialItem.itemID)
    }

    private func assertOnlyRemovedNotePacked(store: ObsidianStore, vaultID: String, initialItemID: UUID) throws {
        let items = store.document.vaults[vaultID]?.outboxItems ?? []
        let added = items.filter { $0.itemID != initialItemID }
        XCTAssertEqual(added.count, 1)
        let item = try XCTUnwrap(added.first)
        let data = try Data(contentsOf: store.outboxDirectoryURL.appendingPathComponent("\(item.itemID.uuidString).jsonl"))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 1)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(json["change"] as? String, "removed")
        XCTAssertEqual(json["path"] as? String, "note.md")
        XCTAssertFalse(text.contains("\"v2\""))
    }

    func testLaunchResumeAndRetryStoreLoadScanBeforePackingDueWindows() async throws {
        let pastClose = Date(timeIntervalSince1970: 1_700_000_900)

        // 1. resume() clears lastScanEndedAt synchronously and scans before packing W1.
        let (resumeStore, resumeEngine, resumeVaultID, resumeInitialID) =
            try await self.preparePendingDeleteAfterFirstMiss(name: "ResumeOrder", storeSubdir: "store-resume")
        XCTAssertNotNil(resumeEngine.lastScanEndedAt)
        resumeEngine.clock = { pastClose }
        let resumeDone = self.expectation(description: "resume task completes")
        resumeEngine.testAfterResumeTask = { resumeDone.fulfill() }
        resumeEngine.resume()
        XCTAssertNil(resumeEngine.lastScanEndedAt)
        await self.fulfillment(of: [resumeDone], timeout: 5)
        try self.assertOnlyRemovedNotePacked(store: resumeStore, vaultID: resumeVaultID, initialItemID: resumeInitialID)

        // setAppActive false -> true clears lastScanEndedAt synchronously.
        XCTAssertNotNil(resumeEngine.lastScanEndedAt)
        resumeEngine.setAppActive(true)
        defer { resumeEngine.setAppActive(false) }
        XCTAssertNil(resumeEngine.lastScanEndedAt)
        resumeEngine.setAppActive(false)

        // 2. launch() scans before packing W1.
        let (launchStore, _, launchVaultID, launchInitialID) =
            try await self.preparePendingDeleteAfterFirstMiss(name: "LaunchOrder", storeSubdir: "store-launch")
        launchStore.document.paused = false
        try launchStore.save()
        let relaunchedStore = ObsidianStore(rootURL: launchStore.rootURL)
        let relaunched = ObsidianSourceEngine(store: relaunchedStore)
        relaunched.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Denver"))
        relaunched.clock = { pastClose }
        await relaunched.launch()
        try self.assertOnlyRemovedNotePacked(store: relaunchedStore, vaultID: launchVaultID, initialItemID: launchInitialID)

        // 3. retryStoreLoad() scans before packing W1.
        let (retrySource, _, retryVaultID, retryInitialID) =
            try await self.preparePendingDeleteAfterFirstMiss(name: "RetryOrder", storeSubdir: "store-retry")
        retrySource.document.paused = false
        try retrySource.save()
        let validBytes = try Data(contentsOf: retrySource.storeFileURL)
        try Data("{corrupt".utf8).write(to: retrySource.storeFileURL)
        let faultStore = ObsidianStore(rootURL: retrySource.rootURL)
        XCTAssertTrue(faultStore.hasFault)
        let retryEngine = ObsidianSourceEngine(store: faultStore)
        retryEngine.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Denver"))
        retryEngine.clock = { pastClose }
        try validBytes.write(to: retrySource.storeFileURL)
        await retryEngine.retryStoreLoad()
        XCTAssertTrue(faultStore.isLoaded)
        try self.assertOnlyRemovedNotePacked(store: faultStore, vaultID: retryVaultID, initialItemID: retryInitialID)
    }

    func testUnreadableVaultOnLaunchAndResumeDeliversOutboxWithoutPackingPending() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let engine = ObsidianSourceEngine(store: store)
        engine.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Denver"))
        let vaultURL = try self.createTestVault(name: "UnreadableVault")
        let noteURL = vaultURL.appendingPathComponent("note.md")
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)
        try "v1".write(to: noteURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: noteURL.path)
        let t0Obs = Date(timeIntervalSince1970: 1_700_000_110)
        engine.clock = { t0Obs }
        _ = await engine.chooseVault(url: vaultURL, resources: self.makeLocalVaultResources(name: "UnreadableVault"))
        await engine.turnOn()
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)

        // Seal W0 into outbox (with payload on disk), then add a mutable W1 edit while paused.
        let tSeal = Date(timeIntervalSince1970: 1_700_000_495)
        engine.clock = { tSeal }
        await engine.closeDueWindowsAndDeliver()
        let packed1 = try XCTUnwrap(store.document.vaults[vaultID]?.outboxItems.first)
        engine.pause()
        let tEdit = Date(timeIntervalSince1970: 1_700_000_500)
        try "v2".write(to: noteURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: tEdit], ofItemAtPath: noteURL.path)
        let tEditObs = Date(timeIntervalSince1970: 1_700_000_505)
        engine.clock = { tEditObs }
        await engine.checkNow()
        XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges.count, 1)

        // Remove vault root so scans fail with accessLost.
        try FileManager.default.removeItem(at: vaultURL)
        let pastClose = Date(timeIntervalSince1970: 1_700_000_900)

        // launch() delivers already-packed outbox item and leaves W1 pending unpacked.
        store.document.paused = false
        try store.save()
        let launchDelivery = ScanTestObsidianDelivery()
        let launchStore = ObsidianStore(rootURL: self.storeURL)
        let launchEngine = ObsidianSourceEngine(store: launchStore, delivery: launchDelivery)
        launchEngine.clock = { pastClose }
        await launchEngine.launch()
        XCTAssertEqual(launchDelivery.delivered.map(\.itemID), [packed1.itemID])
        XCTAssertEqual(launchStore.document.vaults[vaultID]?.pendingChanges.count, 1)
        XCTAssertTrue(launchStore.document.vaults[vaultID]?.outboxItems.isEmpty ?? false)

        // resume() likewise delivers a second already-packed outbox item and leaves W1 pending unpacked.
        let packed2ID = UUID()
        let payload2 = Data("{\"v\":1}\n".utf8)
        _ = try launchStore.writeOutboxPayload(itemID: packed2ID, bytes: payload2)
        let packed2 = ObsidianOutboxItem(itemID: packed2ID, filename: "p2.jsonl",
            window: ObsidianWindow(day: "20231114", segment: "151500_300", startEpochSeconds: 1_700_000_100),
            createdAt: t0, lineCount: 1, byteCount: payload2.count, sha256Hex: ObsidianWire.sha256Hex(payload2),
            timeZoneIdentifier: "America/Denver", offsetSeconds: -25200, vaultID: vaultID, folderName: "UnreadableVault")
        launchStore.document.vaults[vaultID]?.outboxItems = [packed2]
        launchStore.document.paused = true
        try launchStore.save()
        let resumeDelivery = ScanTestObsidianDelivery()
        launchEngine.delivery = resumeDelivery
        let resumeDone = self.expectation(description: "resume unreadable vault completes")
        launchEngine.testAfterResumeTask = { resumeDone.fulfill() }
        launchEngine.resume()
        await self.fulfillment(of: [resumeDone], timeout: 5)
        XCTAssertEqual(resumeDelivery.delivered.map(\.itemID), [packed2ID])
        XCTAssertEqual(launchStore.document.vaults[vaultID]?.pendingChanges.count, 1)
        XCTAssertTrue(launchStore.document.vaults[vaultID]?.outboxItems.isEmpty ?? false)
    }

    func testActiveLoopElseWakeDoesNotPackAfterIncompleteScanOrAccessLost() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let delivery = ScanTestObsidianDelivery()
        let engine = ObsidianSourceEngine(store: store, delivery: delivery)
        engine.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Denver"))

        let vaultURL = try self.createTestVault(name: "LoopVault")
        let subdir = vaultURL.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        let noteURL = subdir.appendingPathComponent("note.md")
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)
        try "v1".write(to: noteURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: noteURL.path)

        let t1 = Date(timeIntervalSince1970: 1_700_000_110)
        engine.clock = { t1 }
        _ = await engine.chooseVault(url: vaultURL, resources: self.makeLocalVaultResources(name: "LoopVault"))
        await engine.turnOn()
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)

        // Scan just before W0 close (490) so lastScanEndedAt = 480 and W0 stays pending.
        let tBeforeClose = Date(timeIntervalSince1970: 1_700_000_480)
        engine.clock = { tBeforeClose }
        await engine.checkNow()
        XCTAssertEqual(engine.lastScanEndedAt, tBeforeClose)
        XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges.count, 1)

        // Seed one already-packed outbox item to confirm it still delivers during the else wake.
        let readyID = UUID()
        let readyBytes = Data("{\"v\":1}\n".utf8)
        _ = try store.writeOutboxPayload(itemID: readyID, bytes: readyBytes)
        let readyItem = ObsidianOutboxItem(itemID: readyID, filename: "ready.jsonl",
            window: ObsidianWindow(day: "20231114", segment: "151000_300", startEpochSeconds: 1_699_999_800),
            createdAt: Date(timeIntervalSince1970: 1_699_999_800), lineCount: 1, byteCount: readyBytes.count,
            sha256Hex: ObsidianWire.sha256Hex(readyBytes), timeZoneIdentifier: "America/Denver",
            offsetSeconds: -25200, vaultID: vaultID, folderName: "LoopVault")
        store.document.vaults[vaultID]?.outboxItems = [readyItem]
        try store.save()

        // 1. incompleteScanOccurred keeps W0 unpacked in the else branch (clock < 480 + 60).
        chmod(subdir.path, 0o000)
        do {
            defer { chmod(subdir.path, 0o755) }
            let tFail = Date(timeIntervalSince1970: 1_700_000_485)
            engine.clock = { tFail }
            await engine.checkNow()
            XCTAssertTrue(engine.incompleteScanOccurred)
            XCTAssertFalse(engine.shouldPackDueInActiveLoop)

            let tWake = Date(timeIntervalSince1970: 1_700_000_500)
            engine.clock = { tWake }
            await engine.runActiveLoopIteration()
            XCTAssertEqual(delivery.delivered.map(\.itemID), [readyID])
            XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges.count, 1)
            XCTAssertTrue(store.document.vaults[vaultID]?.outboxItems.isEmpty ?? false)
        }

        // 2. accessLostOccurred also keeps W0 unpacked in the else branch (clock < 480 + 60).
        engine.incompleteScanOccurred = false
        try FileManager.default.removeItem(at: vaultURL)
        let tLost = Date(timeIntervalSince1970: 1_700_000_505)
        engine.clock = { tLost }
        await engine.checkNow()
        XCTAssertEqual(engine.status.attention, .accessLost)
        XCTAssertFalse(engine.shouldPackDueInActiveLoop)

        let tWake2 = Date(timeIntervalSince1970: 1_700_000_510)
        engine.clock = { tWake2 }
        await engine.runActiveLoopIteration()
        XCTAssertEqual(store.document.vaults[vaultID]?.pendingChanges.count, 1)
        XCTAssertTrue(store.document.vaults[vaultID]?.outboxItems.isEmpty ?? false)
    }

    func testNextActiveLoopWakePacing() {
        let now = Date(timeIntervalSince1970: 1_700_001_000)

        // (a) didAttemptScan == true with stale lastScanEndedAt <= now - interval paces to now + interval.
        // Fast scan (<= 0.6 s -> 60 s interval): strictly stale and exact boundary.
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-120),
                lastScanDuration: 0.2,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(60)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-60),
                lastScanDuration: 0.2,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(60)
        )
        // Slow scan (scaled 100x, capped at 900 s).
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-400),
                lastScanDuration: 3.0,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(300)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-1_000),
                lastScanDuration: 15.0,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(900)
        )
        // Missing lastScanEndedAt (e.g. failed initial scan) paces to now + 60 s.
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: nil,
                lastScanDuration: 0.2,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(60)
        )

        // (b) didAttemptScan == false with followingScan <= now (close-due path finishing past scan time)
        // returns now + 1 s so the due scan runs promptly without false backoff.
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-70),
                lastScanDuration: 0.2,
                didAttemptScan: false,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(1)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-60),
                lastScanDuration: 0.2,
                didAttemptScan: false,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(1)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-950),
                lastScanDuration: 12.0,
                didAttemptScan: false,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(1)
        )

        // (c) Future followingScan > now returns exact followingScan (with 1 s floor).
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-20),
                lastScanDuration: 0.2,
                didAttemptScan: false,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(40)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now,
                lastScanDuration: 0.2,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(60)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-10),
                lastScanDuration: 3.0,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(290)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-59.8),
                lastScanDuration: 0.2,
                didAttemptScan: false,
                paused: false,
                earliestPendingDue: nil
            ),
            now.addingTimeInterval(1)
        )

        // (d) Pending window closing sooner returns exact earliestPendingDue when unpaused.
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-20),
                lastScanDuration: 0.2,
                didAttemptScan: false,
                paused: false,
                earliestPendingDue: now.addingTimeInterval(15)
            ),
            now.addingTimeInterval(15)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-120),
                lastScanDuration: 0.2,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: now.addingTimeInterval(15)
            ),
            now.addingTimeInterval(15)
        )
        // Later pending window does not delay an earlier scan; paused ignores pending windows.
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-20),
                lastScanDuration: 0.2,
                didAttemptScan: false,
                paused: false,
                earliestPendingDue: now.addingTimeInterval(120)
            ),
            now.addingTimeInterval(40)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-20),
                lastScanDuration: 0.2,
                didAttemptScan: false,
                paused: true,
                earliestPendingDue: now.addingTimeInterval(15)
            ),
            now.addingTimeInterval(40)
        )

        // (e) Overdue pending window (due <= now) paces to min(nextWake, now + 60 s) when unpaused.
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-400),
                lastScanDuration: 3.0,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: now.addingTimeInterval(-10)
            ),
            now.addingTimeInterval(60)
        )
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-400),
                lastScanDuration: 3.0,
                didAttemptScan: true,
                paused: false,
                earliestPendingDue: now
            ),
            now.addingTimeInterval(60)
        )
        // Overdue pending window still yields to an earlier wake (e.g. due scan at now + 1 s).
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-70),
                lastScanDuration: 0.2,
                didAttemptScan: false,
                paused: false,
                earliestPendingDue: now.addingTimeInterval(-10)
            ),
            now.addingTimeInterval(1)
        )
        // Paused ignores overdue pending window.
        XCTAssertEqual(
            ObsidianSourceEngine.nextActiveLoopWake(
                now: now,
                lastScanEndedAt: now.addingTimeInterval(-400),
                lastScanDuration: 3.0,
                didAttemptScan: true,
                paused: true,
                earliestPendingDue: now.addingTimeInterval(-10)
            ),
            now.addingTimeInterval(300)
        )
    }

    func testActiveLoopFailedScanPacesWakeAndCloseBranchDoesNot() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let delivery = ScanTestObsidianDelivery()
        let engine = ObsidianSourceEngine(store: store, delivery: delivery)
        engine.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Denver"))

        let vaultURL = try self.createTestVault(name: "LoopPacingVault")
        let subdir = vaultURL.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        let noteURL = subdir.appendingPathComponent("note.md")
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)
        try "v1".write(to: noteURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: noteURL.path)

        let tInitial = Date(timeIntervalSince1970: 1_700_000_110)
        engine.clock = { tInitial }
        _ = await engine.chooseVault(url: vaultURL, resources: self.makeLocalVaultResources(name: "LoopPacingVault"))
        await engine.turnOn()
        let vaultID = try XCTUnwrap(store.document.selectedVaultID)

        // Seal W0 (closes at 1_700_000_490) and take a clean scan at tLastSuccess so pendingChanges is empty.
        let tSeal = Date(timeIntervalSince1970: 1_700_000_495)
        engine.clock = { tSeal }
        await engine.closeDueWindowsAndDeliver()
        let tLastSuccess = Date(timeIntervalSince1970: 1_700_000_600)
        engine.clock = { tLastSuccess }
        await engine.checkNow()
        XCTAssertEqual(engine.lastScanEndedAt, tLastSuccess)
        XCTAssertTrue(store.document.vaults[vaultID]?.pendingChanges.isEmpty ?? false)
        let interval = ObsidianWire.scanInterval(afterScanTaking: engine.lastScanDuration)

        // 1. Negative twin: before next scan is due, runActiveLoopIteration takes the close/deliver branch
        //    and returns didAttemptScan == false. Even if the clock crosses followingScan while closing,
        //    nextActiveLoopWake returns now + 1 s instead of falsely backing off.
        delivery.delivered.removeAll()
        let readyID = UUID()
        let readyBytes = Data("{\"v\":1}\n".utf8)
        _ = try store.writeOutboxPayload(itemID: readyID, bytes: readyBytes)
        let readyItem = ObsidianOutboxItem(
            itemID: readyID,
            filename: "ready.jsonl",
            window: ObsidianWindow(day: "20231114", segment: "151000_300", startEpochSeconds: 1_699_999_800),
            createdAt: Date(timeIntervalSince1970: 1_699_999_800),
            lineCount: 1,
            byteCount: readyBytes.count,
            sha256Hex: ObsidianWire.sha256Hex(readyBytes),
            timeZoneIdentifier: "America/Denver",
            offsetSeconds: -25200,
            vaultID: vaultID,
            folderName: "LoopPacingVault"
        )
        store.document.vaults[vaultID]?.outboxItems = [readyItem]
        try store.save()

        let tBeforeDue = tLastSuccess.addingTimeInterval(30)
        engine.clock = { tBeforeDue }
        let didAttemptOnClose = await engine.runActiveLoopIteration()
        XCTAssertFalse(didAttemptOnClose)
        XCTAssertEqual(delivery.delivered.map(\.itemID), [readyID])
        XCTAssertEqual(engine.lastScanEndedAt, tLastSuccess)

        let wakeBeforeDue = ObsidianSourceEngine.nextActiveLoopWake(
            now: tBeforeDue,
            lastScanEndedAt: engine.lastScanEndedAt,
            lastScanDuration: engine.lastScanDuration,
            didAttemptScan: didAttemptOnClose,
            paused: store.document.paused,
            earliestPendingDue: nil
        )
        XCTAssertEqual(wakeBeforeDue, tLastSuccess.addingTimeInterval(interval))

        let nowAfterSlowClose = tLastSuccess.addingTimeInterval(interval + 5)
        let wakeAfterSlowClose = ObsidianSourceEngine.nextActiveLoopWake(
            now: nowAfterSlowClose,
            lastScanEndedAt: engine.lastScanEndedAt,
            lastScanDuration: engine.lastScanDuration,
            didAttemptScan: didAttemptOnClose,
            paused: store.document.paused,
            earliestPendingDue: nil
        )
        XCTAssertEqual(wakeAfterSlowClose, nowAfterSlowClose.addingTimeInterval(1))

        // 2. Failing due scan (walk failure): didAttemptScan == true, lastScanEndedAt unchanged, wake >= now + 60 s.
        chmod(subdir.path, 0o000)
        do {
            defer { chmod(subdir.path, 0o755) }
            let tDueWalkFail = tLastSuccess.addingTimeInterval(interval + 10)
            engine.clock = { tDueWalkFail }
            let didAttemptOnWalkFail = await engine.runActiveLoopIteration()
            XCTAssertTrue(didAttemptOnWalkFail)
            XCTAssertTrue(engine.incompleteScanOccurred)
            XCTAssertEqual(engine.lastScanEndedAt, tLastSuccess)

            let wakeAfterWalkFail = ObsidianSourceEngine.nextActiveLoopWake(
                now: tDueWalkFail,
                lastScanEndedAt: engine.lastScanEndedAt,
                lastScanDuration: engine.lastScanDuration,
                didAttemptScan: didAttemptOnWalkFail,
                paused: store.document.paused,
                earliestPendingDue: nil
            )
            XCTAssertEqual(wakeAfterWalkFail, tDueWalkFail.addingTimeInterval(interval))
            XCTAssertGreaterThanOrEqual(wakeAfterWalkFail.timeIntervalSince(tDueWalkFail), 60)
        }

        // 3. Failing due scan (persistence failure, plus follow-up iteration while persistenceFailed holds):
        //    didAttemptScan == true, lastScanEndedAt unchanged, wake >= now + 60 s.
        let tDueSaveFail = tLastSuccess.addingTimeInterval(interval + 15)
        try "v2-edited".write(to: noteURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: tDueSaveFail], ofItemAtPath: noteURL.path)
        store.testFailNextSave = true
        engine.clock = { tDueSaveFail }
        let didAttemptOnSaveFail = await engine.runActiveLoopIteration()
        XCTAssertTrue(didAttemptOnSaveFail)
        XCTAssertNotNil(engine.persistenceError)
        XCTAssertEqual(engine.lastScanEndedAt, tLastSuccess)

        let wakeAfterSaveFail = ObsidianSourceEngine.nextActiveLoopWake(
            now: tDueSaveFail,
            lastScanEndedAt: engine.lastScanEndedAt,
            lastScanDuration: engine.lastScanDuration,
            didAttemptScan: didAttemptOnSaveFail,
            paused: store.document.paused,
            earliestPendingDue: nil
        )
        XCTAssertEqual(wakeAfterSaveFail, tDueSaveFail.addingTimeInterval(interval))
        XCTAssertGreaterThanOrEqual(wakeAfterSaveFail.timeIntervalSince(tDueSaveFail), 60)

        let tDueWhileSaveFailed = tLastSuccess.addingTimeInterval(interval + 20)
        engine.clock = { tDueWhileSaveFailed }
        let didAttemptWhileSaveFailed = await engine.runActiveLoopIteration()
        XCTAssertTrue(didAttemptWhileSaveFailed)
        XCTAssertEqual(engine.lastScanEndedAt, tLastSuccess)

        let wakeWhileSaveFailed = ObsidianSourceEngine.nextActiveLoopWake(
            now: tDueWhileSaveFailed,
            lastScanEndedAt: engine.lastScanEndedAt,
            lastScanDuration: engine.lastScanDuration,
            didAttemptScan: didAttemptWhileSaveFailed,
            paused: store.document.paused,
            earliestPendingDue: nil
        )
        XCTAssertEqual(wakeWhileSaveFailed, tDueWhileSaveFailed.addingTimeInterval(interval))
        XCTAssertGreaterThanOrEqual(wakeWhileSaveFailed.timeIntervalSince(tDueWhileSaveFailed), 60)

        // 4. Recover save, then remove vault root (access loss) with a real overdue pending window:
        //    didAttemptScan == true, lastScanEndedAt unchanged, wake paces to now + 60 s.
        let tRetry = tDueWhileSaveFailed.addingTimeInterval(100)
        try FileManager.default.setAttributes([.modificationDate: tRetry], ofItemAtPath: noteURL.path)
        engine.clock = { tRetry }
        await engine.retrySave()
        XCTAssertNil(engine.persistenceError)
        XCTAssertEqual(engine.lastScanEndedAt, tRetry)
        let intervalAfterRetry = ObsidianWire.scanInterval(afterScanTaking: engine.lastScanDuration)

        try FileManager.default.removeItem(at: vaultURL)
        let tDueAccessLost = tRetry.addingTimeInterval(max(intervalAfterRetry, 900) + 10)
        engine.clock = { tDueAccessLost }
        let didAttemptOnAccessLost = await engine.runActiveLoopIteration()
        XCTAssertTrue(didAttemptOnAccessLost)
        XCTAssertEqual(engine.status.attention, .accessLost)
        XCTAssertEqual(engine.lastScanEndedAt, tRetry)

        let pendingDueAfterAccessLost = store.selectedVault?.pendingChanges.compactMap { change in
            ObsidianWindow(key: change.windowKey)?.closeDate(offsetSeconds: change.changedAt.offsetSeconds)
        }.min()
        XCTAssertLessThan(try XCTUnwrap(pendingDueAfterAccessLost), tDueAccessLost)

        let wakeAfterAccessLost = ObsidianSourceEngine.nextActiveLoopWake(
            now: tDueAccessLost,
            lastScanEndedAt: engine.lastScanEndedAt,
            lastScanDuration: engine.lastScanDuration,
            didAttemptScan: didAttemptOnAccessLost,
            paused: store.document.paused,
            earliestPendingDue: pendingDueAfterAccessLost
        )
        XCTAssertEqual(wakeAfterAccessLost, tDueAccessLost.addingTimeInterval(60))
        XCTAssertGreaterThanOrEqual(wakeAfterAccessLost.timeIntervalSince(tDueAccessLost), 60)
    }

    func testLaunchAndRetryStoreLoadPruneOrphanOutboxFilesSafely() async throws {
        let store = ObsidianStore(rootURL: self.storeURL)
        let activeID = UUID()
        let inactiveID = UUID()
        func makeItem(_ id: UUID, vaultID: String) -> ObsidianOutboxItem {
            ObsidianOutboxItem(itemID: id, filename: "\(id.uuidString).jsonl",
                window: ObsidianWindow(day: "20231114", segment: "151500_300", startEpochSeconds: 1_700_000_100),
                createdAt: Date(), lineCount: 1, byteCount: 2, sha256Hex: "aa",
                timeZoneIdentifier: "America/Denver", offsetSeconds: -25200, vaultID: vaultID, folderName: "Notes")
        }
        var activeVault = ObsidianVaultState(id: "v1", folderName: "Active")
        activeVault.outboxItems = [makeItem(activeID, vaultID: "v1")]
        var inactiveVault = ObsidianVaultState(id: "v2", folderName: "Inactive")
        inactiveVault.outboxItems = [makeItem(inactiveID, vaultID: "v2")]
        store.document.vaults = ["v1": activeVault, "v2": inactiveVault]
        store.document.selectedVaultID = "v1"
        store.document.enabled = false
        try store.save()

        let fm = FileManager.default
        let outbox = store.outboxDirectoryURL

        // 1. Missing outbox directory is a clean no-op.
        if fm.fileExists(atPath: outbox.path) {
            try fm.removeItem(at: outbox)
        }
        let absentEngine = ObsidianSourceEngine(store: ObsidianStore(rootURL: self.storeURL))
        await absentEngine.launch()
        XCTAssertFalse(fm.fileExists(atPath: outbox.path))

        // 2. launch() prunes unreferenced UUID.jsonl (case-insensitive) while keeping referenced,
        //    non-UUID, non-.jsonl, and directory entries.
        try fm.createDirectory(at: outbox, withIntermediateDirectories: true)
        let orphanUpper = outbox.appendingPathComponent("\(UUID().uuidString).jsonl")
        let orphanLower = outbox.appendingPathComponent("\(UUID().uuidString.lowercased()).jsonl")
        let activeFile = outbox.appendingPathComponent("\(activeID.uuidString).jsonl")
        let inactiveFile = outbox.appendingPathComponent("\(inactiveID.uuidString.lowercased()).jsonl")
        let nonUUIDFile = outbox.appendingPathComponent("keep-me.jsonl")
        let tmpFile = outbox.appendingPathComponent("\(UUID().uuidString).tmp")
        let uuidDir = outbox.appendingPathComponent("\(UUID().uuidString).jsonl", isDirectory: true)
        for file in [orphanUpper, orphanLower, activeFile, inactiveFile, nonUUIDFile, tmpFile] {
            try Data("x".utf8).write(to: file)
        }
        try fm.createDirectory(at: uuidDir, withIntermediateDirectories: true)

        let launchEngine = ObsidianSourceEngine(store: ObsidianStore(rootURL: self.storeURL))
        await launchEngine.launch()
        XCTAssertFalse(fm.fileExists(atPath: orphanUpper.path))
        XCTAssertFalse(fm.fileExists(atPath: orphanLower.path))
        XCTAssertTrue(fm.fileExists(atPath: activeFile.path))
        XCTAssertTrue(fm.fileExists(atPath: inactiveFile.path))
        XCTAssertTrue(fm.fileExists(atPath: nonUUIDFile.path))
        XCTAssertTrue(fm.fileExists(atPath: tmpFile.path))
        XCTAssertTrue(fm.fileExists(atPath: uuidDir.path))

        // 3. Corrupt/unloaded store keeps ALL files intact on launch() and retryStoreLoad().
        let validBytes = try Data(contentsOf: store.storeFileURL)
        try Data("{corrupt".utf8).write(to: store.storeFileURL)
        let orphanDuringFault = outbox.appendingPathComponent("\(UUID().uuidString).jsonl")
        try Data("x".utf8).write(to: orphanDuringFault)

        let faultStore = ObsidianStore(rootURL: self.storeURL)
        XCTAssertTrue(faultStore.hasFault)
        let faultEngine = ObsidianSourceEngine(store: faultStore)
        await faultEngine.launch()
        await faultEngine.retryStoreLoad()
        XCTAssertTrue(fm.fileExists(atPath: orphanDuringFault.path))
        XCTAssertTrue(fm.fileExists(atPath: activeFile.path))
        XCTAssertTrue(fm.fileExists(atPath: inactiveFile.path))

        // 4. Once store.json is valid again, retryStoreLoad() prunes the orphan while keeping referenced files.
        try validBytes.write(to: store.storeFileURL)
        await faultEngine.retryStoreLoad()
        XCTAssertTrue(faultStore.isLoaded)
        XCTAssertFalse(fm.fileExists(atPath: orphanDuringFault.path))
        XCTAssertTrue(fm.fileExists(atPath: activeFile.path))
        XCTAssertTrue(fm.fileExists(atPath: inactiveFile.path))
        XCTAssertTrue(fm.fileExists(atPath: nonUUIDFile.path))
    }
}

@MainActor
private final class ScanTestObsidianDelivery: ObsidianNoteDelivering {
    var delivered: [ObsidianOutboxItem] = []

    func deliver(item: ObsidianOutboxItem, fileURL: URL) async throws -> TransferEnqueueIfAbsentOutcome {
        self.delivered.append(item)
        return .enqueued
    }

    func queuedFileCount() async -> Int { 0 }
}

private extension Result where Success == Void, Failure: Equatable {
    var failureError: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}
