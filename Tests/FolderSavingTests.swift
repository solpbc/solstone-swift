// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest
@testable import solstone_swift

/// What an owner chose for a folder, and the list of folders, while the disk can't be written or read.
@MainActor
final class FolderSavingTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folder-saving-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - Opening the list

    func testAListThatCannotBeReadComesBackWhole() async throws {
        for pairs in [false, true] {
            let f = try await SavedFolders(in: self.makeTempDir())
            try f.save("a.md")
            f.clock.advance(ms: 5_000)
            await f.engine.scanAll()
            let saved = try Data(contentsOf: f.list)

            try f.blockReading(true)
            f.reopen()
            XCTAssertEqual(f.modes, [])
            let refused = await f.add("Other")
            XCTAssertNil(refused)
            XCTAssertNotNil(f.engine.pickerNotice)
            if pairs { f.engine.restartFirstSetup() }
            let nothing = await f.take()
            XCTAssertEqual(nothing, [])
            XCTAssertTrue(f.engine.wantsBackgroundRefresh)

            try f.blockReading(false)
            XCTAssertEqual(try Data(contentsOf: f.list), saved)
            await f.engine.scanAll()
            XCTAssertEqual(f.modes, [pairs ? .settingUp : .on])
            XCTAssertNil(f.engine.pickerNotice, "a folder can be added again")
            let sent = await f.take()
            XCTAssertEqual(sent, ["a.md"])

            // Set up for the new journal, it stays on.
            if pairs {
                f.reopen()
                XCTAssertEqual(f.modes, [.settingUp])
                let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
                XCTAssertTrue(confirmed)
            }
            f.reopen()
            XCTAssertEqual(f.modes, [.on])
        }
    }

    func testAnOpenAppReadsTheListAgainAndSendsWhatWaited() async throws {
        let f = try await SavedFolders(in: self.makeTempDir())
        try f.save("a.md")
        f.clock.advance(ms: 5_000)
        await f.engine.scanAll()
        f.clock.advance(ms: 310_000)
        try f.blockReading(true)
        f.reopen()
        f.engine.activePollIntervalSeconds = 0.05
        f.engine.setAppActive(true)
        defer { f.engine.setAppActive(false) }
        try f.blockReading(false)
        try await f.until { f.journal.sent == ["a.md"] }
        XCTAssertEqual(f.modes, [.on])
    }

    func testADamagedOrNewerListIsKeptUntilTheOwnerAddsAFolder() async throws {
        for text in ["{", #"{"v":99,"folders":[]}"#] {
            let f = try await SavedFolders(in: self.makeTempDir())
            try Data(text.utf8).write(to: f.list)
            let photos = f.state.appendingPathComponent("photos", isDirectory: true)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: photos.appendingPathComponent("earlier.json"))
            f.reopen()
            XCTAssertEqual(f.modes, [])
            // Neither a look nor a new pairing starts a new list.
            await f.engine.scanAll()
            f.engine.restartFirstSetup()
            f.engine.setAppActive(false)
            XCTAssertEqual(try String(contentsOf: f.list, encoding: .utf8), text)

            // It can't be moved yet.
            try f.lockList(true)
            let refused = await f.add("Other")
            XCTAssertNil(refused)
            XCTAssertNotNil(f.engine.pickerNotice)
            try f.lockList(false)
            XCTAssertEqual(try String(contentsOf: f.list, encoding: .utf8), text)

            let added = await f.add("Other")
            XCTAssertNotNil(added)
            XCTAssertNil(f.engine.pickerNotice)
            XCTAssertEqual(try f.savedModes(), [.settingUp])
            f.reopen()
            XCTAssertEqual(f.modes, [.settingUp])
            let beside = try FileManager.default.contentsOfDirectory(at: f.state, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" && $0.lastPathComponent != f.list.lastPathComponent }
            XCTAssertEqual(try beside.map { try String(contentsOf: $0, encoding: .utf8) }, [text])
            XCTAssertTrue(FileManager.default.fileExists(atPath: photos.appendingPathComponent("earlier.json").path))
        }
    }

    func testPhotoStateOfAFolderThatIsGoneIsDeletedWhenTheListIsRead() async throws {
        let f = try await SavedFolders(in: self.makeTempDir(), takesPhotos: true)
        let stray = f.photoState.deletingLastPathComponent().appendingPathComponent("gone.json")
        try Data("{}".utf8).write(to: stray)
        f.reopen()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.photoState.path))
    }

    // MARK: - Choices that can't be saved

    func testANewPairingThatCannotBeSavedStillStartsSetupAgain() async throws {
        let f = try await SavedFolders(in: self.makeTempDir())
        try f.lockList(true)
        f.engine.restartFirstSetup()
        XCTAssertEqual(f.modes, [.settingUp])
        XCTAssertFalse(f.engine.isChoiceUnsaved, "the owner chose nothing here")
        XCTAssertEqual(try f.savedModes(), [.on])

        // The app stopped before it could be saved.
        f.reopen()
        XCTAssertEqual(f.modes, [.settingUp])
        try f.save("b.md")
        let early = await f.take()
        XCTAssertEqual(early, [])

        try f.lockList(false)
        await f.engine.scanAll()
        XCTAssertEqual(try f.savedModes(), [.settingUp])
        let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
        XCTAssertTrue(confirmed)
        f.reopen()
        XCTAssertEqual(f.modes, [.on])
    }

    func testPhotoStateThatCannotBeSavedDoesNotAskForSetupAgain() async throws {
        let f = try await SavedFolders(in: self.makeTempDir(), takesPhotos: true)
        try f.blockPhotoState(true)
        f.engine.restartFirstSetup()
        XCTAssertEqual(f.modes, [.settingUp])
        let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
        XCTAssertTrue(confirmed)
        let running = f.engine
        f.reopen()
        XCTAssertEqual(f.modes, [.on])

        // The app that was running tries the photo state again on its own.
        running.turnOff(folderID: f.id)
        XCTAssertTrue(running.wantsBackgroundRefresh)
        try f.blockPhotoState(false)
        _ = await running.backgroundRefresh()
        XCTAssertFalse(running.wantsBackgroundRefresh)
        await running.awaitPhotoSyncTasks()
    }

    private enum Choice: CaseIterable {
        case off, pause, notesOff, remove
    }

    func testAChoiceCountsAtOnceAndIsSavedOnceItCanBe() async throws {
        for choice in Choice.allCases {
            let f = try await SavedFolders(in: self.makeTempDir())
            try f.save("a.md")
            f.clock.advance(ms: 5_000)
            await f.engine.scanAll()
            try f.blockSaving(true)
            switch choice {
            case .off: f.engine.turnOff(folderID: f.id)
            case .pause: f.engine.pause(folderID: f.id)
            case .notesOff: f.engine.setKinds(folderID: f.id, kinds: FolderKinds(notes: false, other: false))
            case .remove: f.engine.removeFolder(folderID: f.id)
            }
            XCTAssertTrue(f.engine.isChoiceUnsaved, "\(choice)")
            try f.save("b.md")
            let sent = await f.take()
            XCTAssertEqual(sent, [], "\(choice)")
            XCTAssertTrue(f.engine.isChoiceUnsaved, "\(choice)")

            try f.blockSaving(false)
            await f.engine.scanAll()
            XCTAssertFalse(f.engine.isChoiceUnsaved, "\(choice)")
            let folder = FoldersStore(fileURL: f.list).ledger.folders.first
            switch choice {
            case .off: XCTAssertEqual(folder?.mode, .off)
            case .pause: XCTAssertEqual(folder?.mode, .paused)
            case .notesOff: XCTAssertEqual(folder?.kinds.notes, false)
            case .remove: XCTAssertNil(folder)
            }
            f.reopen()
            let later = await f.take()
            XCTAssertEqual(later, [], "\(choice)")
        }
    }

    func testPhotoStateStaysUntilTheChoiceThatDropsItIsSaved() async throws {
        for isRemoved in [false, true] {
            let f = try await SavedFolders(in: self.makeTempDir(), takesPhotos: true)
            let state = f.photoState
            let kept = try Data(contentsOf: state)
            try f.lockList(true)
            if isRemoved {
                f.engine.removeFolder(folderID: f.id)
            } else {
                XCTAssertFalse(f.engine.setPhotoPath(id: f.id, enabled: false))
            }
            XCTAssertTrue(f.engine.isChoiceUnsaved)
            XCTAssertEqual(try? Data(contentsOf: state), kept)

            try f.lockList(false)
            await f.engine.scanAll()
            XCTAssertFalse(f.engine.isChoiceUnsaved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
            XCTAssertNotEqual(FoldersStore(fileURL: f.list).ledger.folders.first?.photoPathOptedIn, true)
        }
    }

    func testPhotoChoicesTurnedOnAgainKeepTheirNewState() async throws {
        let f = try await SavedFolders(in: self.makeTempDir(), takesPhotos: true)
        try f.lockList(true)
        f.engine.setPhotoPath(id: f.id, enabled: false)
        f.engine.setPhotoPath(id: f.id, enabled: true)
        try f.lockList(false)
        await f.engine.scanAll()
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.photoState.path))
        XCTAssertEqual(FoldersStore(fileURL: f.list).ledger.folders.first?.photoPathOptedIn, true)
        await f.engine.awaitPhotoSyncTasks()
    }

    func testAnOpenAppSavesAnOffLaterWithNoFolderLeftOn() async throws {
        let f = try await SavedFolders(in: self.makeTempDir())
        f.engine.activePollIntervalSeconds = 0.05
        f.engine.setAppActive(true)
        defer { f.engine.setAppActive(false) }
        try f.blockSaving(true)
        f.engine.turnOff(folderID: f.id)
        XCTAssertTrue(f.engine.isChoiceUnsaved)
        XCTAssertTrue(f.engine.wantsBackgroundRefresh)
        XCTAssertEqual(try f.savedModes(), [.on])
        let shown = f.engine.revision

        try f.blockSaving(false)
        try await f.until { !f.engine.isChoiceUnsaved }
        XCTAssertGreaterThan(f.engine.revision, shown, "its page is told")
        XCTAssertFalse(f.engine.wantsBackgroundRefresh)
        XCTAssertEqual(try f.savedModes(), [.off])

        f.reopen()
        try f.save("b.md")
        let sent = await f.take()
        XCTAssertEqual(sent, [])
    }

    func testAnOffIsSavedWhenTheAppIsPutAwayOrRefreshesInTheBackground() async throws {
        for isPutAway in [true, false] {
            let f = try await SavedFolders(in: self.makeTempDir())
            try f.blockSaving(true)
            f.engine.turnOff(folderID: f.id)
            try f.blockSaving(false)
            if isPutAway {
                f.engine.setAppActive(false)
            } else {
                let refreshed = await f.engine.backgroundRefresh()
                XCTAssertTrue(refreshed)
            }
            XCTAssertEqual(try f.savedModes(), [.off])
        }
    }

    func testAReceiptThatCannotBeSavedIsSavedLaterWithoutTheNotice() async throws {
        let f = try await SavedFolders(in: self.makeTempDir())
        try f.save("a.md")
        f.clock.advance(ms: 5_000)
        await f.engine.scanAll()
        try f.blockSaving(true)
        let sent = await f.take()
        XCTAssertEqual(sent, ["a.md"])
        XCTAssertFalse(f.engine.isChoiceUnsaved)

        try f.blockSaving(false)
        await f.engine.scanAll()
        f.reopen()
        let again = await f.take()
        XCTAssertEqual(again, [])
    }

    func testADownloadedCopyStaysUntilItsReceiptIsSaved() async throws {
        let f = try await SavedFolders(in: self.makeTempDir())
        try f.save("c.pdf", "%PDF-1.4")
        f.fs.placeholders = ["c.pdf"]
        f.clock.advance(ms: 5_000)
        await f.engine.setDownloadsFromCloud(folderID: f.id, on: true)
        await f.engine.scanAll()
        XCTAssertEqual(f.engine.folder(id: f.id)?.files["c.pdf"]?.fetchedFromCloud, true)

        try f.blockSaving(true)
        let sent = await f.take()
        XCTAssertEqual(sent, ["c.pdf"])
        await f.engine.cloudReleaseTask?.value
        XCTAssertEqual(f.fs.released, [])

        try f.blockSaving(false)
        await f.engine.scanAll()
        await f.engine.cloudReleaseTask?.value
        XCTAssertEqual(f.fs.released, ["c.pdf"])
    }

    // MARK: - Choices made while something is running

    private enum Work: CaseIterable {
        case look, olderFiles, anotherSetup, send
    }

    func testAnOffChosenDuringSlowWorkIsSavedAtOnce() async throws {
        for running in Work.allCases {
            let f = try await SavedFolders(in: self.makeTempDir())
            try f.save("new.md")
            let added: String?
            if running == .anotherSetup {
                added = await f.add("Other")
                try f.save("other.md", in: "Other")
            } else {
                added = f.id
            }
            let other = try XCTUnwrap(added)
            if running == .send {
                f.clock.advance(ms: 5_000)
                await f.engine.scanAll()
                f.clock.advance(ms: 310_000)
                f.journal.answers = false
            } else {
                f.fs.holdNextWalk()
            }
            let work = Task { @MainActor in
                switch running {
                case .look: await f.engine.scanAll()
                case .olderFiles, .anotherSetup: _ = await f.engine.confirmFolder(folderID: other, range: .everything)
                case .send: await f.engine.drainPending()
                }
            }
            try await f.until { f.fs.isHeld || f.journal.isAsked }
            f.engine.turnOff(folderID: f.id)
            XCTAssertEqual(try f.savedModes().first, .off, "\(running)")

            f.fs.letGo()
            if running == .send { work.cancel() }
            await work.value
            XCTAssertEqual(try f.savedModes().first, .off, "\(running)")
            XCTAssertEqual(f.modes.first, .off, "\(running)")
            f.journal.answers = true
            _ = await f.take()
            XCTAssertFalse(f.journal.sent.contains("new.md"), "\(running)")
        }
    }

    func testAConfirmThatFinishesDuringALookKeepsWhatItBroughtIn() async throws {
        let f = try await SavedFolders(in: self.makeTempDir(), olderFile: "old.md")
        f.clock.advance(ms: 5_000)
        f.fs.holdNextWalk()
        let look = Task { @MainActor in await f.engine.scanAll() }
        try await f.until { f.fs.isHeld }
        let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .everything)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.relPath), ["old.md"])
        f.fs.letGo()
        await look.value
        _ = await f.take()
        XCTAssertEqual(f.journal.sent, ["old.md"])
    }

    func testAFolderChosenAgainOrTakenFurtherBackDuringALookStaysSo() async throws {
        for isChosenAgain in [true, false] {
            let f = try await SavedFolders(in: self.makeTempDir())
            let before = try XCTUnwrap(f.engine.folder(id: f.id))
            XCTAssertNotNil(before.bookmarkData)
            f.fs.holdNextWalk()
            let look = Task { @MainActor in await f.engine.scanAll() }
            try await f.until { f.fs.isHeld }
            if isChosenAgain {
                f.fs.givesNoBookmark = true
                let isChosen = await f.engine.rechooseFolder(folderID: f.id, url: URL(fileURLWithPath: before.canonicalPath))
                XCTAssertTrue(isChosen)
            } else {
                let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .everything)
                XCTAssertTrue(confirmed)
            }
            let chosen = try XCTUnwrap(f.engine.folder(id: f.id))
            XCTAssertEqual(chosen.bookmarkData == before.bookmarkData, !isChosenAgain)
            XCTAssertEqual(chosen.spanFromMs == before.spanFromMs, isChosenAgain)
            f.fs.letGo()
            await look.value
            XCTAssertEqual(f.engine.folder(id: f.id)?.bookmarkData, chosen.bookmarkData)
            XCTAssertEqual(f.engine.folder(id: f.id)?.spanFromMs, chosen.spanFromMs)
        }
    }

    func testAConfirmStandsWhenALookFindsNothingNewMeanwhile() async throws {
        let f = try await SavedFolders(in: self.makeTempDir(), olderFile: "old.md")
        f.fs.holdNextWalk()
        let confirm = Task { @MainActor in await f.engine.confirmFolder(folderID: f.id, range: .everything) }
        try await f.until { f.fs.isHeld }
        f.clock.advance(ms: 5_000)
        await f.engine.scanAll()
        f.fs.letGo()
        let confirmed = await confirm.value
        XCTAssertTrue(confirmed)
        XCTAssertEqual(f.engine.folder(id: f.id)?.inventory?.through, f.clock.nowMs())
        _ = await f.take()
        XCTAssertEqual(f.journal.sent, ["old.md"])
    }

    func testAPausedFolderStaysPausedWhenOlderFilesAreConfirmed() async throws {
        let f = try await SavedFolders(in: self.makeTempDir(), olderFile: "old.md")
        f.engine.pause(folderID: f.id)
        let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .everything)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(f.modes, [.paused])
        let held = await f.take()
        XCTAssertEqual(held, [])
        await f.engine.resume(folderID: f.id)
        _ = await f.take()
        XCTAssertEqual(f.journal.sent, ["old.md"])

        f.engine.turnOff(folderID: f.id)
        let isOn = await f.engine.confirmFolder(folderID: f.id, range: .everything)
        XCTAssertFalse(isOn)
        XCTAssertEqual(f.modes, [.off])
    }

    func testUnsavedChoiceForcesFullLedgerSaveOnCleanScanAndPreservesChoiceOnFailure() async throws {
        let f = try await SavedFolders(in: self.makeTempDir())
        let sidecarURL = f.engine.store.inventoryThroughURL

        // Lock ledger.json while the directory stays writable so a clean scan must not bypass
        // unsavedList by writing only the sidecar, and must preserve .choice when full save fails.
        try f.lockList(true)
        defer { try? f.lockList(false) }
        f.engine.pause(folderID: f.id)
        XCTAssertTrue(f.engine.isChoiceUnsaved)

        f.clock.advance(ms: 60_000)
        await f.engine.scanFolder(folderID: f.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))
        XCTAssertTrue(f.engine.isChoiceUnsaved)

        // Once ledger.json is writable again, the next clean scan flushes both the choice and through.
        try f.lockList(false)
        f.clock.advance(ms: 60_000)
        await f.engine.scanFolder(folderID: f.id)
        let expectedThrough = f.clock.nowMs()
        XCTAssertFalse(f.engine.isChoiceUnsaved)
        XCTAssertEqual(try f.savedModes(), [.paused])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))
        let persisted = try JSONDecoder().decode(FolderLedger.self, from: Data(contentsOf: f.list))
        XCTAssertEqual(persisted.folders.first?.inventory?.through, expectedThrough)
    }

    func testFailedSidecarSaveFallsBackToFullLedgerSave() async throws {
        // When only the sidecar path fails, clean scan falls back to saveList(.record) and writes ledger.json.
        let f = try await SavedFolders(in: self.makeTempDir())
        let sidecarURL = f.engine.store.inventoryThroughURL
        try FileManager.default.createDirectory(
            at: sidecarURL.appendingPathComponent("in-the-way"),
            withIntermediateDirectories: true
        )

        f.clock.advance(ms: 60_000)
        await f.engine.scanAll()
        let t1 = f.clock.nowMs()
        XCTAssertFalse(f.engine.isChoiceUnsaved)
        let persisted1 = try JSONDecoder().decode(FolderLedger.self, from: Data(contentsOf: f.list))
        XCTAssertEqual(persisted1.folders.first?.inventory?.through, t1)

        // When both sidecar and full save fail, fallback records .record (not .choice) and retries on catch-up.
        try f.blockSaving(true)
        f.clock.advance(ms: 60_000)
        await f.engine.scanAll()
        let t2 = f.clock.nowMs()
        XCTAssertFalse(f.engine.isChoiceUnsaved)
        XCTAssertTrue(f.engine.wantsBackgroundRefresh)

        try f.blockSaving(false)
        let beforeCatchUp = try JSONDecoder().decode(FolderLedger.self, from: Data(contentsOf: f.list))
        XCTAssertEqual(beforeCatchUp.folders.first?.inventory?.through, t1)
        f.engine.setAppActive(false)
        let persisted2 = try JSONDecoder().decode(FolderLedger.self, from: Data(contentsOf: f.list))
        XCTAssertEqual(persisted2.folders.first?.inventory?.through, t2)
    }
}

/// A folder that is on, a clock the test moves, and a disk that can stop taking or giving anything.
@MainActor
private final class SavedFolders {
    let fs = HeldFolderFS()
    let journal = SavingJournal()
    let clock = SavingClock(ms: 1_795_689_610_000)
    let state: URL
    private let root: URL
    private var isSavingBlocked = false
    private(set) var engine: FoldersEngine
    private(set) var id = ""

    var list: URL { self.state.appendingPathComponent("ledger.json") }
    private var listAside: URL { self.root.appendingPathComponent("list-aside") }
    private var stateAside: URL { self.root.appendingPathComponent("state-aside", isDirectory: true) }
    private var photosAside: URL { self.root.appendingPathComponent("photos-aside") }
    var photoState: URL { self.engine.store.photoSyncStateURL(for: self.id) }
    var modes: [FolderMode] { self.engine.folders.map(\.mode) }

    /// `olderFile` was there long before the folder was added.
    init(in root: URL, takesPhotos: Bool = false, olderFile: String? = nil) async throws {
        self.root = root
        self.state = root.appendingPathComponent("state", isDirectory: true)
        self.journal.takesFolderPhotos = takesPhotos
        self.engine = Self.open(self.state.appendingPathComponent("ledger.json"), self.fs, self.journal, self.clock)
        await self.engine.refreshJournalMetadata()
        if let olderFile { try self.save(olderFile, atMs: self.clock.nowMs() - 40 * 86_400_000) }
        let added = await self.add("Notes")
        self.id = try XCTUnwrap(added)
        let confirmed = await self.engine.confirmFolder(folderID: self.id, range: .fromToday)
        XCTAssertTrue(confirmed)
        await self.engine.awaitPhotoSyncTasks()
        XCTAssertEqual(self.engine.folder(id: self.id)?.photoPathOptedIn, takesPhotos)
    }

    private static func open(
        _ list: URL, _ fs: HeldFolderFS, _ journal: SavingJournal, _ clock: SavingClock
    ) -> FoldersEngine {
        let engine = FoldersEngine(store: FoldersStore(fileURL: list), fileSystem: fs, transport: journal, clock: clock)
        engine.isPairedProvider = { true }
        return engine
    }

    /// As after the app was stopped and started again.
    func reopen() { self.engine = Self.open(self.list, self.fs, self.journal, self.clock) }

    func add(_ name: String) async -> String? {
        let url = self.root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return await self.engine.handlePickedFolder(url: url)
    }

    func save(_ name: String, _ text: String? = nil, in folder: String = "Notes", atMs ms: Int64? = nil) throws {
        let url = self.root.appendingPathComponent(folder, isDirectory: true).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((text ?? name).utf8).write(to: url)
        let date = Date(timeIntervalSince1970: Double(ms ?? self.clock.nowMs()) / 1_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// What goes once the current window closes.
    func take() async -> [String] {
        self.clock.advance(ms: 310_000)
        let before = self.journal.sent.count
        await self.engine.scanAll()
        await self.engine.drainPending()
        return Array(self.journal.sent.dropFirst(before))
    }

    /// The folders as the next start would read them.
    func savedModes() throws -> [FolderMode] {
        let list = self.isSavingBlocked ? self.stateAside.appendingPathComponent("ledger.json") : self.list
        return try JSONDecoder().decode(FolderLedger.self, from: Data(contentsOf: list)).folders.map(\.mode)
    }

    /// A folder with something in it where the list should be can't be read as one, whoever asks.
    func blockReading(_ isBlocked: Bool) throws {
        let files = FileManager.default
        if isBlocked {
            try files.moveItem(at: self.list, to: self.listAside)
            try files.createDirectory(at: self.list.appendingPathComponent("in-the-way"), withIntermediateDirectories: true)
        } else {
            try files.removeItem(at: self.list)
            try files.moveItem(at: self.listAside, to: self.list)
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

    /// Only this folder's photo state can't be read or saved.
    func blockPhotoState(_ isBlocked: Bool) throws {
        let files = FileManager.default
        if isBlocked {
            try files.moveItem(at: self.photoState, to: self.photosAside)
            try files.createDirectory(at: self.photoState.appendingPathComponent("in-the-way"), withIntermediateDirectories: true)
        } else {
            try files.removeItem(at: self.photoState)
            try files.moveItem(at: self.photosAside, to: self.photoState)
        }
    }

    /// The list can be read but not replaced, and other files beside it can be saved.
    func lockList(_ isLocked: Bool) throws {
        try FileManager.default.setAttributes([.immutable: isLocked], ofItemAtPath: self.list.path)
    }

    func until(_ isDone: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if isDone() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("it never happened")
    }
}

private nonisolated final class SavingClock: FolderClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int64
    var timeZone: TimeZone { TimeZone(secondsFromGMT: 0)! }

    init(ms: Int64) { self.ms = ms }

    func nowMs() -> Int64 { self.lock.withLock { self.ms } }
    func offsetSeconds(at ms: Int64) -> Int { 0 }
    func advance(ms delta: Int64) { self.lock.withLock { self.ms += delta } }
}

/// The real file system, with a listing that can be held up and files that are only in iCloud.
private nonisolated final class HeldFolderFS: FolderFileSystem, @unchecked Sendable {
    private let inner = LiveFolderFileSystem()
    private let lock = NSLock()
    private var holdsNext = false
    private var _isHeld = false
    private var _placeholders: Set<String> = []
    private var _released: [String] = []
    private var _givesNoBookmark = false

    var isHeld: Bool { self.lock.withLock { self._isHeld } }
    var released: [String] { self.lock.withLock { self._released } }
    var placeholders: Set<String> {
        get { self.lock.withLock { self._placeholders } }
        set { self.lock.withLock { self._placeholders = newValue } }
    }

    /// A folder picked from now on is known by its path alone.
    var givesNoBookmark: Bool {
        get { self.lock.withLock { self._givesNoBookmark } }
        set { self.lock.withLock { self._givesNoBookmark = newValue } }
    }

    func holdNextWalk() { self.lock.withLock { self.holdsNext = true } }
    func letGo() { self.lock.withLock { self._isHeld = false } }

    func probePickedFolder(url: URL) throws -> FolderProbeResult {
        var probe = try self.inner.probePickedFolder(url: url)
        if self.givesNoBookmark { probe.bookmarkData = nil }
        return probe
    }

    func walk(bookmarkData: Data?, fallbackPath: String, isCloudProvider: Bool) throws -> FolderWalkOutcome {
        let holds = self.lock.withLock {
            defer { self.holdsNext = false }
            if self.holdsNext { self._isHeld = true }
            return self.holdsNext
        }
        let longest = Date().addingTimeInterval(20)
        while holds, self.isHeld, Date() < longest { Thread.sleep(forTimeInterval: 0.01) }
        var outcome = try self.inner.walk(bookmarkData: bookmarkData, fallbackPath: fallbackPath, isCloudProvider: isCloudProvider)
        let cloudOnly = self.placeholders
        for i in outcome.files.indices where cloudOnly.contains(outcome.files[i].relPath) {
            outcome.files[i].isPlaceholder = true
            outcome.placeholdersSkipped += 1
        }
        return outcome
    }

    func readFile(bookmarkData: Data?, fallbackPath: String, relPath: String, maxBytes: UInt64) throws -> Data? {
        if self.placeholders.contains(relPath) { return nil }
        return try self.inner.readFile(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, maxBytes: maxBytes)
    }

    func fileExists(bookmarkData: Data?, fallbackPath: String, relPath: String, requireLocal: Bool) -> Bool {
        if requireLocal, self.placeholders.contains(relPath) { return false }
        return self.inner.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: requireLocal)
    }

    func fileMetadata(bookmarkData: Data?, fallbackPath: String, relPath: String) -> FolderPlatformMetadata? {
        self.inner.fileMetadata(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath)
    }

    func fetchFromCloud(bookmarkData: Data?, fallbackPath: String, relPath: String, timeout: TimeInterval) -> Bool {
        self.lock.withLock { _ = self._placeholders.remove(relPath) }
        return true
    }

    func releaseCloudDownload(bookmarkData: Data?, fallbackPath: String, relPath: String, sizeBytes: UInt64, mtimeMs: Int64) {
        self.lock.withLock {
            self._released.append(relPath)
            self._placeholders.insert(relPath)
        }
    }
}

/// A journal that takes everything, unless it stops answering.
private nonisolated final class SavingJournal: FoldersTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [String] = []
    private var _answers = true
    private var _isAsked = false
    private var _takesFolderPhotos = false

    var sent: [String] { self.lock.withLock { self._sent } }
    /// An upload is waiting for an answer that isn't coming.
    var isAsked: Bool { self.lock.withLock { self._isAsked } }
    var answers: Bool {
        get { self.lock.withLock { self._answers } }
        set { self.lock.withLock { self._answers = newValue } }
    }
    var takesFolderPhotos: Bool {
        get { self.lock.withLock { self._takesFolderPhotos } }
        set { self.lock.withLock { self._takesFolderPhotos = newValue } }
    }

    func checkCapability() async -> Bool? { true }
    func checkCapabilities() async -> (folder: Bool?, folderPhotos: Bool?) { (true, self.takesFolderPhotos) }
    func fetchFacets() async -> (FolderFacetsAvailability, [FolderFacet]) { (.ready, []) }
    func fetchSupported() async -> FolderSupportedList? { .default }
    func fetchEstimate(folderID: String, items: [FolderEstimateItem]) async -> FolderBackfillEstimate? { nil }

    func uploadSegment(
        _ delivery: FolderSegmentDelivery,
        supported: FolderSupportedList,
        canSend: @escaping @Sendable () async -> Bool,
        readContent: @escaping @Sendable (FolderStagedContentFile) -> Data?
    ) async -> FolderDeliveryOutcome {
        guard await canSend() else { return .hold }
        guard self.answers else {
            self.lock.withLock { self._isAsked = true }
            try? await Task.sleep(for: .seconds(600))
            return .hold
        }
        self.lock.withLock { self._sent += delivery.events.map(\.relPath) }
        return .delivered
    }
}
