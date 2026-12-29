// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreGraphics
import Foundation
import ImageIO
import os
import SolstonePhotosCore
import UniformTypeIdentifiers
import XCTest
@testable import solstone_swift

/// What happens to a folder's photos around the moment its owner turns photo choices on.
@MainActor
final class FolderPhotoChoiceTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folder-photo-choice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - How a photo may go

    func testAPhotoWaitsUnreadUntilTheJournalSaysHowItMayGo() async throws {
        for takesFolderPhotos in [true, false] {
            let f = try await PhotoFolder(in: self.makeTempDir(), optedIn: true)
            f.reopen()
            f.journal.takesFolderPhotos = nil
            try f.save("new.jpg")
            try f.save("cloud.jpg")
            try f.save("note.md")
            f.fs.placeholders = ["cloud.jpg"]
            await f.engine.setDownloadsFromCloud(folderID: f.id, on: true)
            await f.tick()
            XCTAssertEqual(f.journal.uploads, ["note.md whole"])
            XCTAssertEqual(f.fs.photosRead, [])
            XCTAssertEqual(f.fs.fetched, [], "a photo isn't downloaded either")
            XCTAssertEqual(f.engine.waitingCount, 2)
            XCTAssertEqual(f.engine.displayWaitingCount, 0)

            f.journal.takesFolderPhotos = takesFolderPhotos
            await f.tick()
            await f.tick()
            XCTAssertTrue(f.journal.uploads.contains("new.jpg details"))
            XCTAssertFalse(f.journal.uploads.contains("new.jpg whole"))
            XCTAssertEqual(f.fs.fetched, takesFolderPhotos ? [] : ["cloud.jpg"])
            if takesFolderPhotos { XCTAssertEqual(f.fs.photosRead, []) }
        }
    }

    func testAFolderWithoutPhotoChoicesSendsPhotosAsBefore() async throws {
        for answer in [nil, true, false] as [Bool?] {
            let f = try await PhotoFolder(in: self.makeTempDir())
            f.reopen()
            f.journal.takesFolderPhotos = answer
            try f.save("new.jpg")
            await f.tick()
            XCTAssertEqual(f.journal.uploads, ["new.jpg whole"])
        }
    }

    func testAPhotoFoundOfflineIsNotSentWholeAfterReconnecting() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), optedIn: true)
        f.reopen()
        f.journal.isOnline = false
        try f.save("new.jpg")
        try f.save("note.md")
        await f.tick()
        XCTAssertEqual(f.fs.photosRead, [])
        f.journal.isOnline = true
        // Sending is the first to ask, before another look.
        await f.engine.drainPending()
        await f.tick()
        XCTAssertTrue(f.journal.uploads.contains("note.md whole"))
        XCTAssertFalse(f.journal.uploads.contains("new.jpg whole"))
        XCTAssertEqual(f.journal.photos, ["new.jpg"], "its details go for the journal to choose from")
    }

    func testConfirmingAFolderBeforeTheJournalAnswersLeavesItsPhotosUnread() async throws {
        for takesFolderPhotos in [true, false] {
            let f = try await PhotoFolder(in: self.makeTempDir(), optedIn: true)
            f.engine.restartFirstSetup()
            f.journal.takesFolderPhotos = nil
            try f.save("new.jpg")
            try f.save("note.md")
            f.nextWindow()
            let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
            XCTAssertTrue(confirmed)
            XCTAssertEqual(f.journal.uploads, ["note.md whole"])
            XCTAssertEqual(f.fs.photosRead, [])

            f.journal.takesFolderPhotos = takesFolderPhotos
            await f.tick()
            XCTAssertEqual(f.journal.uploads, ["note.md whole", "new.jpg details"])
        }
    }

    func testAnOlderPhotoGoesOnceALongerSpanIsChosenOffline() async throws {
        for takesFolderPhotos in [true, false] {
            let f = try await PhotoFolder(in: self.makeTempDir(), optedIn: true)
            f.engine.restartFirstSetup()
            try f.save("old.jpg", atMs: f.clock.nowMs() - 40 * 86_400_000)
            let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .last30Days)
            XCTAssertTrue(confirmed)
            await f.tick()
            XCTAssertEqual(f.journal.uploads, [], "it is from before the days chosen")

            f.reopen()
            f.journal.takesFolderPhotos = nil
            let widened = await f.engine.confirmFolder(folderID: f.id, range: .everything)
            XCTAssertTrue(widened)
            XCTAssertEqual(f.journal.uploads, [])
            XCTAssertEqual(f.fs.photosRead, [])
            f.journal.takesFolderPhotos = takesFolderPhotos
            await f.tick()
            XCTAssertEqual(f.journal.uploads, ["old.jpg details"])
        }
    }

    func testAnOlderPhotoOnlyInICloudFollowsTheJournalsAnswer() async throws {
        for answer in [nil, true, false] as [Bool?] {
            let f = try await PhotoFolder(in: self.makeTempDir(), optedIn: true)
            f.engine.restartFirstSetup()
            try f.save("old.jpg", atMs: f.clock.nowMs() - 40 * 86_400_000)
            f.fs.placeholders = ["old.jpg"]
            await f.engine.setDownloadsFromCloud(folderID: f.id, on: true)
            let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .last30Days)
            XCTAssertTrue(confirmed)
            await f.tick()
            XCTAssertEqual(f.journal.uploads, [], "it is from before the days chosen")

            f.reopen()
            f.journal.takesFolderPhotos = answer
            await f.engine.refreshJournalMetadata()
            let widened = await f.engine.confirmFolder(folderID: f.id, range: .everything)
            XCTAssertTrue(widened)
            await f.engine.cloudKickTask?.value
            await f.tick()
            await f.tick()
            XCTAssertEqual(f.fs.fetched, answer == false ? ["old.jpg"] : [], "answer: \(String(describing: answer))")
            XCTAssertEqual(f.journal.uploads, answer == nil ? [] : ["old.jpg details"], "answer: \(String(describing: answer))")
        }
    }

    func testAWaitingPhotoKeepsItsBytesUntilTheJournalAnswers() async throws {
        for takesFolderPhotos in [true, false] {
            let f = try await PhotoFolder(in: self.makeTempDir())
            try f.save("new.jpg")
            await f.look()
            let read = f.fs.photosRead
            f.reopen()
            f.journal.takesFolderPhotos = nil
            XCTAssertTrue(f.engine.setPhotoPath(id: f.id, enabled: true))
            await f.engine.awaitPhotoSyncTasks()
            await f.tick()
            XCTAssertEqual(f.journal.uploads, [])
            XCTAssertEqual(f.engine.waitingCount, 1)
            XCTAssertEqual(f.engine.displayWaitingCount, 0)
            XCTAssertEqual(f.fs.photosRead, read)

            f.journal.takesFolderPhotos = takesFolderPhotos
            await f.tick()
            XCTAssertEqual(f.journal.uploads, ["new.jpg \(takesFolderPhotos ? "details" : "whole")"])
        }
    }

    func testTurningChoicesOnWhileAnUploadIsPreparedStopsIt() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir())
        try f.save("new.jpg")
        await f.look()
        f.journal.takesFolderPhotos = true
        await f.engine.refreshJournalMetadata()
        f.journal.onceRead = { [engine = f.engine, id = f.id] in
            engine.setPhotoPath(id: id, enabled: true)
        }
        await f.tick()
        XCTAssertNil(f.journal.onceRead)
        XCTAssertEqual(f.journal.stopped, 1)
        XCTAssertEqual(f.journal.uploads, ["new.jpg details"], "it goes again at once, without a wait")
    }

    func testAnUploadWhoseReplyIsLostIsAFailedTryEvenIfChoicesChanged() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir())
        try f.save("new.jpg")
        try f.save("note.md")
        await f.look()
        f.journal.takesFolderPhotos = true
        await f.engine.refreshJournalMetadata()
        f.journal.whileLosingReply = { [engine = f.engine, id = f.id] in
            engine.setPhotoPath(id: id, enabled: true)
        }
        await f.tick()
        XCTAssertNil(f.journal.whileLosingReply)
        XCTAssertEqual(f.journal.uploads, [])
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.tries), [1, 1], "they wait like any other failed try")
        await f.tick()
        XCTAssertEqual(f.journal.uploads.sorted(), ["new.jpg details", "note.md whole"])
    }

    func testAnUploadStoppedBeforehandReadsNoFile() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir())
        try f.save("new.jpg")
        await f.tick()
        let delivery = try XCTUnwrap(f.journal.deliveries.last)
        XCTAssertEqual(delivery.contentFiles.count, 1)
        let client = AuthenticatedFoldersClient(
            localPortProvider: { 1 }, isPairedProvider: { true }, admitSend: { true }, pairingGeneration: { 1 }
        )
        let read = f.fs.photosRead
        let outcome = await client.uploadSegment(
            delivery, supported: .default, canSend: { false },
            readContent: { [fs = f.fs, path = f.dir.path] in
                try? fs.readFile(bookmarkData: nil, fallbackPath: path, relPath: $0.relPath, maxBytes: 1_000_000)
            }
        )
        XCTAssertEqual(outcome, .hold)
        XCTAssertEqual(f.fs.photosRead, read)
    }

    func testAnAnswerFromBeforeANewPairingIsNotUsed() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), optedIn: true)
        f.reopen()
        f.journal.takesFolderPhotos = false
        let asks: [@MainActor () async -> Void] = [
            { await f.engine.refreshJournalMetadata() },
            { await f.engine.drainPending() },
            { await f.engine.syncFolderPhotos(folderID: f.id, allowRemote: false) },
        ]
        for ask in asks {
            f.journal.whileAnswering = { [engine = f.engine] in engine.restartFirstSetup() }
            await ask()
            XCTAssertNil(f.journal.whileAnswering)
            XCTAssertNil(f.engine.folderPhotosCapabilityListed)
            XCTAssertNil(f.engine.capabilityListed)
        }
        f.journal.takesFolderPhotos = true
        await f.engine.refreshJournalMetadata()
        XCTAssertEqual(f.engine.folderPhotosCapabilityListed, true)
    }

    /// It can say so while its photos are looked at, or while it is told that choices are off.
    func testAJournalPairedBeforeCannotLetPhotosGoWhole() async throws {
        for whileTurningOff in [false, true] {
            let f = try await PhotoFolder(in: self.makeTempDir(), optedIn: true)
            f.journal.whileRefusingPhotos = { [engine = f.engine, journal = f.journal] in
                engine.restartFirstSetup()
                journal.takesFolderPhotos = nil
            }
            if whileTurningOff {
                f.engine.setPhotoPath(id: f.id, enabled: false)
                await f.engine.awaitPhotoSyncTasks()
            } else {
                await f.tick()
            }
            XCTAssertNil(f.journal.whileRefusingPhotos)
            XCTAssertNil(f.engine.folderPhotosCapabilityListed)
        }
    }

    // MARK: - Which photos were there first

    func testOnlyPhotosThatArriveAfterOneWholeLookAreNew() async throws {
        for isOnline in [true, false] {
            let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
            try f.save("evicted.jpg")
            try f.save("missed.jpg", atMs: 4_000_000_000_000)
            f.fs.placeholders = ["evicted.jpg"]
            f.journal.takesFolderPhotos = true
            f.journal.isOnline = isOnline
            f.clock.advance(ms: 5_000)
            XCTAssertTrue(f.engine.setPhotoPath(id: f.id, enabled: true))
            await f.engine.awaitPhotoSyncTasks()
            XCTAssertFalse(try f.owesInventory(), "it is looked through at once")
            try f.save("later.jpg")
            await f.tick()
            f.journal.isOnline = true
            await f.tick()
            XCTAssertEqual(f.journal.photos, ["later.jpg"])

            // A renamed one is still the old one, and so it is after a restart and a new pairing.
            try f.rename("old.jpg", "renamed.jpg")
            f.reopen()
            await f.tick()
            f.engine.restartFirstSetup()
            let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
            XCTAssertTrue(confirmed)
            await f.tick()
            XCTAssertEqual(f.journal.photos, ["later.jpg"])
        }
    }

    func testAPartialLookLeavesTheInventoryOwed() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        try f.save("sub/missed.jpg")
        f.fs.change = { listing in
            listing.files.removeAll { $0.relPath.hasPrefix("sub/") }
            listing.deferredPaths.insert("sub")
            listing.unreadable += 1
            listing.complete = false
        }
        await f.optIn()
        try f.save("during.jpg")
        await f.tick()
        XCTAssertTrue(try f.owesInventory())

        f.reopen()
        f.fs.change = nil
        await f.tick()
        XCTAssertFalse(try f.owesInventory())
        try f.save("later.jpg")
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["later.jpg"])
    }

    func testFalseEmptyListingsCannotErasePartialInventory() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        f.fs.change = {
            $0.complete = false
            $0.unreadable += 1
        }
        await f.optIn()
        f.fs.change = { $0.files = [] }
        await f.tick()
        f.reopen()
        await f.tick()
        XCTAssertTrue(try f.owesInventory())
        f.fs.change = nil
        await f.tick()
        try f.save("later.jpg")
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["later.jpg"])
    }

    func testTemporaryRenameDuringAnOfflineCheck() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        await f.optIn()
        f.journal.isOnline = false
        try f.rename("old.jpg", "temporary.tmp")
        await f.tick()
        f.reopen()
        try f.rename("temporary.tmp", "renamed.jpg")
        try f.save("later.jpg")
        f.journal.isOnline = true
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["later.jpg"])
    }

    func testDeferredReplacementDuringInventoryStaysOutAfterRename() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        try FileManager.default.removeItem(at: f.dir.appendingPathComponent("old.jpg"))
        try f.save("old.jpg")
        f.fs.change = { listing in
            listing.deferredPaths.insert("old.jpg")
            listing.deferredIdentities["old.jpg"] = listing.files.first { $0.relPath == "old.jpg" }?.identity
            listing.files.removeAll { $0.relPath == "old.jpg" }
        }
        await f.optIn()
        f.reopen()
        try f.rename("old.jpg", "downloaded.jpg")
        f.fs.change = nil
        try f.save("later.jpg")
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["later.jpg"])
    }

    func testAnEmptyListingOfAFolderWithPhotosIsNotAWholeLook() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        try f.save("missed.jpg")
        f.fs.change = { $0.files = [] }
        await f.optIn()
        XCTAssertTrue(try f.owesInventory())

        f.fs.change = nil
        await f.tick()
        XCTAssertFalse(try f.owesInventory())
        await f.tick()
        XCTAssertEqual(f.journal.photos, [])
    }

    func testAnEmptyListingOfAFolderWhoseFilesAreOnlyInICloudIsNotAWholeLook() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir())
        f.fs.placeholders = ["evicted.jpg"]
        try f.save("evicted.jpg")
        await f.tick()
        XCTAssertEqual(f.engine.folder(id: f.id)?.cloudWaiting, 1)
        XCTAssertEqual(f.engine.folder(id: f.id)?.files.count, 0)

        f.fs.change = { $0.files = [] }
        await f.optIn()
        XCTAssertTrue(try f.owesInventory(), "however often it is looked through")

        f.fs.change = nil
        await f.tick()
        XCTAssertFalse(try f.owesInventory())
        f.fs.placeholders = []
        await f.tick()
        XCTAssertEqual(f.journal.photos, [])
    }

    func testALinkToAPhotoThatIsGoneDoesNotHoldOutNewOnes() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        for (link, target) in [("gone.jpg", "nothing.jpg"), ("itself.jpg", "itself.jpg")] {
            try FileManager.default.createSymbolicLink(
                at: f.dir.appendingPathComponent(link), withDestinationURL: f.dir.appendingPathComponent(target)
            )
        }
        await f.optIn()
        XCTAssertFalse(try f.owesInventory())
        XCTAssertEqual(f.engine.folder(id: f.id)?.cantRead, 0)
        try f.save("later.jpg")
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["later.jpg"])
    }

    func testAPhotoInICloudFromDuringAGlowIsStillAnOlderOne() async throws {
        // A Glow long ago, which hides nothing in other tests.
        let start = Date(timeIntervalSince1970: 981_200_000)
        let isolation = try GlowIsolation(root: AppGroupContainer.rootURL())
        try isolation.end(isolation.begin(now: start, host: 0), now: start.addingTimeInterval(60), host: 60)

        for isRenamed in [false, true] {
            let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
            f.fs.foundInICloud = ["hidden.jpg"]
            try f.save("hidden.jpg", atMs: 981_200_030_000)
            await f.optIn()
            XCTAssertFalse(try f.owesInventory())
            if isRenamed {
                try f.rename("hidden.jpg", "renamed.jpg")
                f.fs.foundInICloud = ["renamed.jpg"]
                await f.tick()
            }

            // Downloaded, it is seen not to be a screenshot, and is listed.
            f.fs.foundInICloud = []
            try f.save("later.jpg")
            await f.tick()
            XCTAssertEqual(f.journal.photos, ["later.jpg"])
        }

        // It can be all there is in a folder, and that isn't an empty one.
        let only = try await PhotoFolder(in: self.makeTempDir())
        try only.save("hidden.jpg", atMs: 981_200_030_000)
        await only.tick()
        XCTAssertEqual(only.engine.folder(id: only.id)?.files.count, 1)
        only.fs.foundInICloud = ["hidden.jpg"]
        await only.optIn()
        XCTAssertFalse(try only.owesInventory())
        try only.save("later.jpg")
        await only.tick()
        XCTAssertEqual(only.journal.photos, ["later.jpg"])

        // The journal has that one. Renamed there, it hasn't gone, and says so once it is downloaded.
        only.journal.forget()
        try only.rename("hidden.jpg", "renamed.jpg")
        only.fs.foundInICloud = ["renamed.jpg"]
        await only.tick()
        only.fs.foundInICloud = []
        await only.tick()
        await only.tick()
        XCTAssertEqual(only.journal.deliveries.flatMap(\.events).map(\.verb), [.renamed])

        // One the journal can choose from is still the same photo after that.
        let chosen = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        await chosen.optIn()
        try chosen.save("hidden.jpg", atMs: 981_200_030_000)
        await chosen.tick()
        XCTAssertEqual(chosen.journal.photos, ["hidden.jpg"])
        try chosen.rename("hidden.jpg", "renamed.jpg")
        chosen.fs.foundInICloud = ["renamed.jpg"]
        await chosen.tick()
        chosen.fs.foundInICloud = []
        await chosen.tick()
        await chosen.tick()
        XCTAssertEqual(chosen.journal.photos, ["hidden.jpg", "renamed.jpg"])
        XCTAssertEqual(chosen.journal.photoIDs["renamed.jpg"], chosen.journal.photoIDs["hidden.jpg"])
    }

    func testOlderPhotosCanBeChosenWhileTheInventoryIsOwed() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir())
        try f.save("private/one.jpg")
        let denied = f.dir.appendingPathComponent("private").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: denied)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied) }
        await f.optIn()
        XCTAssertTrue(try f.owesInventory())
        XCTAssertTrue(f.engine.hasHeldOutPhotoHistory(for: f.id))
        try f.save("two.jpg")
        await f.tick()
        XCTAssertEqual(f.journal.photos, [])

        f.engine.scanOlderPhotoHistory(id: f.id)
        await f.engine.awaitPhotoSyncTasks()
        XCTAssertEqual(f.journal.photos, ["two.jpg"])
        XCTAssertFalse(try f.owesInventory())
        XCTAssertFalse(f.engine.hasHeldOutPhotoHistory(for: f.id))
        try f.save("three.jpg")
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["three.jpg", "two.jpg"])
    }

    func testAFolderFoundAgainKeepsWhatWasHeldOut() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        await f.optIn()
        try f.save("later.jpg")
        await f.tick()
        try f.moveFolder(to: "Moved")
        let found = await f.engine.rechooseFolder(folderID: f.id, url: f.dir)
        XCTAssertTrue(found)
        await f.tick()
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["later.jpg"])
        XCTAssertEqual(f.journal.photoIDs["later.jpg"]?.count, 1)
    }

    func testOfflineRenamesKeepOnlyTheOlderPhotosOut() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["a.jpg", "b.jpg", "edited.jpg", "gone.jpg"])
        await f.optIn()
        f.journal.isOnline = false
        try f.rename("b.jpg", "c.jpg")
        try f.rename("a.jpg", "b.jpg")
        try f.save("a.jpg")
        try f.rename("edited.jpg", "edited.jpg_original")
        try f.save("edited.jpg")
        try FileManager.default.removeItem(at: f.dir.appendingPathComponent("gone.jpg"))
        await f.tick()
        f.reopen()
        try f.rename("edited.jpg", "moved.jpg")
        try f.save("gone.jpg")
        f.journal.isOnline = true
        await f.tick()
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["a.jpg", "gone.jpg"])
    }

    func testAHeldOutNameStaysHeldOut() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["a.jpg", "b.jpg", "edited.jpg"])
        await f.optIn()
        // Two that trade names, and an editor that keeps the original beside its edit.
        try f.rename("a.jpg", "c.tmp")
        try f.rename("b.jpg", "a.jpg")
        try f.rename("c.tmp", "b.jpg")
        try f.rename("edited.jpg", "edited.jpg_original")
        try f.save("edited.jpg")
        try f.save("later.jpg")
        await f.tick()
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["later.jpg"])
    }

    // MARK: - The saved photo state

    func testTurningChoicesOffAndOnUsesNewPhotoIDs() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        await f.optIn()
        try f.save("known.jpg")
        await f.tick()
        let earlier = try XCTUnwrap(f.journal.photoIDs["known.jpg"])
        f.engine.setPhotoPath(id: f.id, enabled: false)
        await f.tick()
        await f.optIn()
        try f.save("later.jpg")
        await f.tick()
        let later = try XCTUnwrap(f.journal.photoIDs["later.jpg"])
        XCTAssertTrue(later.isDisjoint(with: earlier))
    }

    func testOptingInReportsAFailedSave() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        // A file where the folder for photo state should be.
        try Data().write(to: f.photoState.deletingLastPathComponent())
        XCTAssertFalse(f.engine.setPhotoPath(id: f.id, enabled: true))
    }

    func testLostPhotoStateBringsNothingInAsNew() async throws {
        for contents in [nil, "{not a state"] as [String?] {
            let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
            await f.optIn()
            try f.save("known.jpg")
            await f.tick()
            let earlier = try XCTUnwrap(f.journal.photoIDs["known.jpg"])

            try FileManager.default.removeItem(at: f.photoState)
            if let contents { try Data(contents.utf8).write(to: f.photoState) }
            f.reopen()
            f.journal.forget()
            try f.save("missed.jpg")
            await f.tick()
            await f.tick()
            XCTAssertEqual(f.journal.photos, [])
            XCTAssertTrue(f.engine.hasHeldOutPhotoHistory(for: f.id))
            XCTAssertFalse(f.journal.startsActivated, "the journal keeps its own choices")
            if let contents {
                XCTAssertEqual(try String(contentsOf: f.photoState.appendingPathExtension("unread"), encoding: .utf8), contents)
            }

            try f.save("later.jpg")
            await f.tick()
            XCTAssertEqual(f.journal.photos, ["later.jpg"])
            XCTAssertEqual(f.journal.photoIDs["later.jpg"]?.isDisjoint(with: earlier), true)
        }
    }

    func testPhotoStateThatCannotBeReadForAMomentIsReadAgain() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        await f.optIn()
        try f.save("known.jpg")
        await f.tick()
        let saved = try Data(contentsOf: f.photoState)

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.photoState.path)
        f.reopen()
        try f.save("later.jpg")
        await f.tick()
        XCTAssertEqual(f.journal.photos, ["known.jpg"])
        XCTAssertEqual(f.journal.uploads.last, "later.jpg details")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.photoState.path)
        XCTAssertEqual(try Data(contentsOf: f.photoState), saved)

        await f.tick()
        XCTAssertEqual(f.journal.photos, ["known.jpg", "later.jpg"])
        XCTAssertEqual(f.journal.photoIDs["known.jpg"]?.count, 1)
    }

    func testSettlingPhotoInventoryOwedRewritesLedgerAndDeletesSidecar() async throws {
        let f = try await PhotoFolder(in: self.makeTempDir(), ["old.jpg"])
        f.fs.change = { listing in
            listing.complete = false
            listing.unreadable += 1
        }
        await f.optIn()
        XCTAssertTrue(try f.owesInventory())
        XCTAssertNotNil(f.engine.folder(id: f.id)?.inventory?.through)

        // Put an inventory-through sidecar on disk before the settling scan.
        let sidecarURL = f.engine.store.inventoryThroughURL
        XCTAssertTrue(f.engine.store.saveInventoryThrough())
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))

        // With no file changes, settling photoInventoryOwed must still rewrite ledger.json and delete the sidecar.
        f.fs.change = nil
        f.clock.advance(ms: 60_000)
        await f.engine.scanAll()
        let settledAt = f.clock.nowMs()

        XCTAssertFalse(try f.owesInventory())
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))
        let persisted = try JSONDecoder().decode(FolderLedger.self, from: Data(contentsOf: f.engine.store.fileURL))
        XCTAssertEqual(persisted.folders.first?.inventory?.through, settledAt)
        XCTAssertNil(persisted.folders.first?.photoInventoryOwed)
    }
}

/// A folder that is on, with its first files already in the journal, and a clock the test moves.
@MainActor
private final class PhotoFolder {
    private(set) var dir: URL
    let fs = WatchedFolderFS()
    let journal = PhotoJournal()
    let clock = PhotoChoiceClock(ms: 1_795_689_610_000)
    private let root: URL
    private(set) var engine: FoldersEngine
    private(set) var id = ""

    private var ledgerURL: URL { self.root.appendingPathComponent("state/ledger.json") }
    var photoState: URL { self.engine.store.photoSyncStateURL(for: self.id) }

    /// `optedIn` starts the folder with photo choices on, for a journal that takes folder photos.
    init(in root: URL, _ names: [String] = [], optedIn: Bool = false) async throws {
        self.root = root
        self.dir = root.appendingPathComponent("Pictures", isDirectory: true)
        try FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true)
        self.engine = Self.open(root.appendingPathComponent("state/ledger.json"), self.fs, self.journal, self.clock)
        self.journal.takesFolderPhotos = optedIn
        for name in names { try self.save(name) }
        await self.engine.refreshJournalMetadata()
        let picked = await self.engine.handlePickedFolder(url: self.dir)
        self.id = try XCTUnwrap(picked)
        let confirmed = await self.engine.confirmFolder(folderID: self.id, range: .fromToday)
        XCTAssertTrue(confirmed)
        await self.tick()
        XCTAssertEqual(self.engine.folder(id: self.id)?.photoPathOptedIn, optedIn)
        XCTAssertEqual(self.engine.waitingCount, 0)
        self.journal.forget()
    }

    private static func open(
        _ ledgerURL: URL, _ fs: WatchedFolderFS, _ journal: PhotoJournal, _ clock: PhotoChoiceClock
    ) -> FoldersEngine {
        let engine = FoldersEngine(store: FoldersStore(fileURL: ledgerURL), fileSystem: fs, transport: journal, clock: clock)
        engine.isPairedProvider = { true }
        return engine
    }

    /// As after closing and opening the app again.
    func reopen() { self.engine = Self.open(self.ledgerURL, self.fs, self.journal, self.clock) }

    func save(_ name: String, atMs ms: Int64? = nil) throws {
        let url = self.dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (name.hasSuffix(".jpg") ? Self.jpeg(name) : Data(name.utf8)).write(to: url)
        let date = Date(timeIntervalSince1970: Double(ms ?? self.clock.nowMs()) / 1_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    func rename(_ from: String, _ to: String) throws {
        try FileManager.default.moveItem(at: self.dir.appendingPathComponent(from), to: self.dir.appendingPathComponent(to))
    }

    func moveFolder(to name: String) throws {
        let new = self.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.moveItem(at: self.dir, to: new)
        self.dir = new
    }

    /// Photo choices turned on in a folder that was already on.
    func optIn() async {
        self.journal.takesFolderPhotos = true
        self.clock.advance(ms: 65_000)
        await self.engine.refreshJournalMetadata()
        XCTAssertTrue(self.engine.setPhotoPath(id: self.id, enabled: true))
        await self.engine.awaitPhotoSyncTasks()
        await self.tick()
    }

    /// Notice what changed, without sending it.
    func look() async {
        self.clock.advance(ms: 5_000)
        await self.engine.scanAll()
    }

    func nextWindow() { self.clock.advance(ms: 310_000) }

    /// What the app does when it comes to the front, with the current window closed.
    func tick() async {
        self.nextWindow()
        await self.engine.checkNow()
        await self.engine.awaitPhotoSyncTasks()
    }

    func owesInventory() throws -> Bool {
        let list = try JSONSerialization.jsonObject(with: Data(contentsOf: self.ledgerURL)) as? [String: Any]
        let saved = try XCTUnwrap((list?["folders"] as? [[String: Any]])?.first)
        XCTAssertNotEqual(saved["photoInventoryOwed"] as? Bool, false, "left out when it isn't owed")
        return saved["photoInventoryOwed"] != nil
    }

    /// A small picture, different for each name.
    private static func jpeg(_ name: String) throws -> Data {
        let shade = CGFloat(name.utf8.reduce(0) { ($0 * 31 + Int($1)) % 256 }) / 255
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 40 + name.utf8.count, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: shade, green: 0.5, blue: 0.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 30))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:07:14 10:00:00"],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

private nonisolated final class PhotoChoiceClock: FolderClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int64
    var timeZone: TimeZone { TimeZone(secondsFromGMT: 0)! }

    init(ms: Int64) { self.ms = ms }

    func nowMs() -> Int64 { self.lock.withLock { self.ms } }
    func offsetSeconds(at ms: Int64) -> Int { 0 }
    func advance(ms delta: Int64) { self.lock.withLock { self.ms += delta } }
}

/// The real file system, with the photos read for the ordinary route and what a test changes about a
/// listing.
private nonisolated final class WatchedFolderFS: FolderFileSystem, @unchecked Sendable {
    private let inner: LiveFolderFileSystem
    private let inICloud: OSAllocatedUnfairLock<Set<String>>
    private let lock = NSLock()
    private var _placeholders: Set<String> = []
    private var _change: (@Sendable (inout FolderWalkOutcome) -> Void)?
    private var _photosRead: [String] = []
    private var _fetched: [String] = []

    init() {
        let inICloud = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        self.inICloud = inICloud
        self.inner = LiveFolderFileSystem(isOnlyInICloudOverride: { path in inICloud.withLock { $0.contains(path) } })
    }

    /// Files the real listing takes for iCloud-only. `placeholders` are marked once it has listed them.
    var foundInICloud: Set<String> {
        get { self.inICloud.withLock { $0 } }
        set { self.inICloud.withLock { $0 = newValue } }
    }
    /// Files that are only in iCloud.
    var placeholders: Set<String> {
        get { self.lock.withLock { self._placeholders } }
        set { self.lock.withLock { self._placeholders = newValue } }
    }
    var change: (@Sendable (inout FolderWalkOutcome) -> Void)? {
        get { self.lock.withLock { self._change } }
        set { self.lock.withLock { self._change = newValue } }
    }
    var photosRead: [String] { self.lock.withLock { self._photosRead } }
    var fetched: [String] { self.lock.withLock { self._fetched } }

    func probePickedFolder(url: URL) throws -> FolderProbeResult {
        try self.inner.probePickedFolder(url: url)
    }

    func walk(bookmarkData: Data?, fallbackPath: String, isCloudProvider: Bool) throws -> FolderWalkOutcome {
        var outcome = try self.inner.walk(bookmarkData: bookmarkData, fallbackPath: fallbackPath, isCloudProvider: isCloudProvider)
        let cloudOnly = self.placeholders
        for i in outcome.files.indices where cloudOnly.contains(outcome.files[i].relPath) {
            outcome.files[i].isPlaceholder = true
            outcome.placeholdersSkipped += 1
        }
        self.change?(&outcome)
        return outcome
    }

    func readFile(bookmarkData: Data?, fallbackPath: String, relPath: String, maxBytes: UInt64) throws -> Data? {
        if relPath.hasSuffix(".jpg") { self.lock.withLock { self._photosRead.append(relPath) } }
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
        self.lock.withLock {
            self._fetched.append(relPath)
            self._placeholders.remove(relPath)
        }
        return true
    }

    func releaseCloudDownload(bookmarkData: Data?, fallbackPath: String, relPath: String, sizeBytes: UInt64, mtimeMs: Int64) {}

    func inspectPhotoHeader(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        sidecarPath: String?,
        sidecarState: PhotoSidecarPairingState
    ) -> (outcome: FolderPhotoEdgeMetadataResult, bytesRead: UInt64) {
        self.inner.inspectPhotoHeader(
            bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath,
            sidecarPath: sidecarPath, sidecarState: sidecarState
        )
    }
}

/// A journal that takes everything, and keeps what it was sent by each route.
private nonisolated final class PhotoJournal: FoldersTransport, @unchecked Sendable {
    typealias Hook = @MainActor () async -> Void

    private let lock = NSLock()
    var isOnline = true
    /// `nil` leaves the question about folder photos without an answer.
    var takesFolderPhotos: Bool? = false
    var whileAnswering: Hook?
    /// Runs once an upload's files have been read.
    var onceRead: Hook?
    /// Runs once an upload has arrived whose reply is then lost.
    var whileLosingReply: Hook?
    /// Runs while the journal answers a call about photos by saying it doesn't take them.
    var whileRefusingPhotos: Hook?
    private(set) var deliveries: [FolderSegmentDelivery] = []
    private(set) var stopped = 0
    private(set) var photoIDs: [String: Set<String>] = [:]
    private(set) var startsActivated = false

    var photos: [String] { self.photoIDs.keys.sorted() }
    var uploads: [String] {
        self.deliveries.flatMap(\.events).map { "\($0.relPath) \($0.delivery == .content ? "whole" : "details")" }
    }

    func forget() {
        self.deliveries = []
        self.photoIDs = [:]
        self.startsActivated = false
    }

    /// Runs a hook the first time it is reached.
    private func run(_ hook: ReferenceWritableKeyPath<PhotoJournal, Hook?>) async -> Bool {
        let work: Hook? = self.lock.withLock {
            defer { self[keyPath: hook] = nil }
            return self[keyPath: hook]
        }
        guard let work else { return false }
        await work()
        return true
    }

    func checkCapability() async -> Bool? { self.isOnline ? true : nil }

    func checkCapabilities() async -> (folder: Bool?, folderPhotos: Bool?) {
        guard self.isOnline else { return (nil, nil) }
        let answer = self.takesFolderPhotos
        _ = await self.run(\.whileAnswering)
        return (true, answer)
    }

    func fetchFacets() async -> (FolderFacetsAvailability, [FolderFacet]) { (self.isOnline ? .ready : .offline, []) }
    func fetchSupported() async -> FolderSupportedList? { self.isOnline ? .default : nil }
    func fetchEstimate(folderID: String, items: [FolderEstimateItem]) async -> FolderBackfillEstimate? { nil }

    /// Reads and checks in the same order as the shipping client.
    func uploadSegment(
        _ delivery: FolderSegmentDelivery,
        supported: FolderSupportedList,
        canSend: @escaping @Sendable () async -> Bool,
        readContent: @escaping @Sendable (FolderStagedContentFile) -> Data?
    ) async -> FolderDeliveryOutcome {
        guard self.isOnline, await canSend() else { return .hold }
        for file in delivery.contentFiles { _ = readContent(file) }
        if !delivery.contentFiles.isEmpty { _ = await self.run(\.onceRead) }
        guard await canSend() else {
            self.lock.withLock { self.stopped += 1 }
            return .hold
        }
        if await self.run(\.whileLosingReply) { return .hold }
        self.lock.withLock { self.deliveries.append(delivery) }
        return .delivered
    }

    private func photoAnswer<T: Sendable>(_ value: T) -> FolderPhotoHTTPResult<T> {
        self.isOnline ? .ok(value) : .retryable(statusCode: nil, retryAfterMs: nil)
    }

    private func keep(_ candidates: [FolderPhotoCandidate]) {
        guard self.isOnline else { return }
        self.lock.withLock {
            for photo in candidates { self.photoIDs[photo.relativePath, default: []].insert(photo.candidateID) }
        }
    }

    private func status(_ folderID: String) -> PhotoCollectionStatus {
        PhotoCollectionStatus(
            collection: .folder(deviceCID: "made-up-device", folderID: folderID),
            state: "on", substate: "steady", upgradeState: .sharedPhotoPathActive, counts: PhotoCollectionCounts()
        )
    }

    func postFolderPhotoScanStart(_ request: FolderPhotoScanStartRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanStartResponse> {
        if self.isOnline, request.activate { self.startsActivated = true }
        return self.photoAnswer(FolderPhotoScanStartResponse(ok: true, collection: self.status(request.folderID).collection))
    }

    func postFolderPhotoScanBatch(_ request: FolderPhotoScanBatchRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanBatchResponse> {
        self.keep(request.candidates)
        return self.photoAnswer(FolderPhotoScanBatchResponse(ok: true, accepted: request.candidates.count))
    }

    func postFolderPhotoScanFinish(_ request: FolderPhotoScanFinishRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanFinishResponse> {
        self.photoAnswer(FolderPhotoScanFinishResponse(ok: true, selectionRevision: "1", status: self.status(request.folderID)))
    }

    func postFolderPhotoScanChanges(_ request: FolderPhotoScanChangesRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanChangesResponse> {
        self.keep(request.addedOrUpdated)
        return self.photoAnswer(FolderPhotoScanChangesResponse(ok: true, selectionRevision: "2", status: self.status(request.folderID)))
    }

    func postFolderPhotoConfigure(_ request: FolderPhotoConfigureRequest) async -> FolderPhotoHTTPResult<PhotoCollectionStatus> {
        if await self.run(\.whileRefusingPhotos) { return .folderPhotosDisabled }
        return self.photoAnswer(self.status(request.folderID))
    }

    func fetchFolderPhotoWanted(folderID: String, limit: Int) async -> FolderPhotoHTTPResult<FolderPhotoWantedResponse> {
        self.photoAnswer(FolderPhotoWantedResponse(collection: self.status(folderID).collection, wanted: []))
    }

    func fetchFolderPhotoStatus(folderID: String) async -> FolderPhotoHTTPResult<FolderPhotoStatusResponse> {
        if await self.run(\.whileRefusingPhotos) { return .folderPhotosDisabled }
        return self.photoAnswer(FolderPhotoStatusResponse(ok: true, status: self.status(folderID)))
    }
}
