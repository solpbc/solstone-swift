// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import os
import SolstonePhotosCore
import XCTest

/// What the owner removed, or the journal already has, does not come back.
@MainActor
final class TransferRemovalTests: XCTestCase {
    /// The real file system, with single steps failing on request.
    private nonisolated final class FaultyFileSystem: TransferFileSystem, @unchecked Sendable {
        struct Faults: Sendable {
            var moves = false
            var marks = false
            var markOf: UUID?
            var markListing = false
            var queuedManifests = false
            var askedDeletes = false
        }

        private let real = FoundationTransferFileSystem()
        private let box = OSAllocatedUnfairLock(initialState: Faults())

        var faults: Faults {
            get { self.box.withLock { $0 } }
            set { self.box.withLock { $0 = newValue } }
        }

        func moveItem(at source: URL, to destination: URL) throws {
            if self.faults.moves, destination.path.contains("/\(TransferSpool.deleteSinkDirectoryName)/") {
                throw CocoaError(.fileWriteNoPermission)
            }
            try self.real.moveItem(at: source, to: destination)
        }

        func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
            let faults = self.faults
            let isMark = url.deletingLastPathComponent().lastPathComponent == TransferSpool.removedDirectoryName
            if isMark, faults.marks || faults.markOf.map({ url.lastPathComponent.hasPrefix($0.uuidString) }) ?? false {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            if faults.queuedManifests, url.path.contains("/\(TransferSpool.queuedDirectoryName)/") {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try self.real.write(data, to: url, options: options)
        }

        func fileExists(atPath path: String) -> Bool { self.real.fileExists(atPath: path) }
        func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
            try self.real.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
        }
        func contentsOfDirectory(at url: URL) throws -> [URL] {
            if self.faults.markListing, url.lastPathComponent == TransferSpool.removedDirectoryName {
                throw CocoaError(.fileReadNoPermission)
            }
            return try self.real.contentsOfDirectory(at: url)
        }
        func flush(_ url: URL) throws {
            try self.real.flush(url)
        }

        func removeItem(at url: URL) throws {
            if self.faults.askedDeletes, url.deletingLastPathComponent().lastPathComponent == TransferSpool.askedDirectoryName {
                throw CocoaError(.fileWriteNoPermission)
            }
            try self.real.removeItem(at: url)
        }
        func replaceItem(at original: URL, withItemAt new: URL) throws { try self.real.replaceItem(at: original, withItemAt: new) }
        func data(contentsOf url: URL) throws -> Data { try self.real.data(contentsOf: url) }
        func byteCount(at url: URL) throws -> Int { try self.real.byteCount(at: url) }
        func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws {
            try self.real.readChunks(at: url, chunkSize: chunkSize, consume)
        }
    }

    private var root: URL!
    private let files = FaultyFileSystem()

    override func setUp() async throws {
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TransferRemovalTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.root)
    }

    private var spoolRoot: URL { self.root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true) }

    /// Each call is a new launch over the same disk.
    private func launch() async throws -> TransferEngine {
        let engine = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files).engine
        await engine.pause()
        try await engine.initialize()
        return engine
    }

    private func manifest(_ id: UUID, source: String) -> TransferManifest {
        TransferManifest(
            itemID: id,
            source: source,
            createdAt: Date(timeIntervalSince1970: 1_780_444_800),
            priority: TransferPriorityInputs(basePriority: .normal, sourceKey: source),
            payloadParts: [TransferPayloadPartDescriptor(
                partID: "file", kind: .file, relativePath: "raw.bin", filename: "raw.bin", contentType: "application/octet-stream"
            )],
            endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest")
        )
    }

    @discardableResult
    private func handOver(_ id: UUID, source: String, to engine: TransferEngine, bytes: String = "bytes") async throws -> TransferEnqueueIfAbsentOutcome {
        let original = self.root.appendingPathComponent("original-\(UUID().uuidString)", isDirectory: false)
        try Data(bytes.utf8).write(to: original)
        return try await engine.enqueueIfAbsent(manifest: self.manifest(id, source: source), payloadFileURLs: ["file": original])
    }

    private func ids(_ engine: TransferEngine) async -> Set<UUID> {
        Set(await engine.itemSnapshots().map(\.manifest.itemID))
    }

    private func directories(of id: UUID) -> [String] {
        [TransferSpool.queuedDirectoryName, TransferSpool.attentionDirectoryName, TransferSpool.stagingDirectoryName].filter {
            FileManager.default.fileExists(atPath: self.spoolRoot.appendingPathComponent($0).appendingPathComponent(id.uuidString).path)
        }
    }

    func testARemovedItemStaysRemovedWhenItsFilesCannotBeMoved() async throws {
        for source in [PhotosLibraryWire.sourceKey, "browser", ObserverAudioTransferSource.share] {
            for held in [false, true] {
                self.files.faults = .init()
                let (removed, neighbor) = (UUID(), UUID())
                var engine = try await self.launch()
                for id in [removed, neighbor] {
                    try await self.handOver(id, source: source, to: engine)
                }
                if held {
                    let item = try await XCTUnwrapAsync(await engine.queuedItems[removed])
                    _ = try await engine.spool.moveQueuedItemToAttention(item, reason: "test", detail: "test", now: Date())
                    engine = try await self.launch()
                }

                self.files.faults.moves = true
                let dropped = await engine.drop(itemID: removed)
                XCTAssertTrue(dropped, "\(source)")
                var left = await self.ids(engine)
                XCTAssertEqual(left.intersection([removed, neighbor]), [neighbor])

                // The files still can't be moved at the next launch, then can.
                engine = try await self.launch()
                left = await self.ids(engine)
                XCTAssertEqual(left.intersection([removed, neighbor]), [neighbor], "\(source) held \(held)")
                XCTAssertEqual(self.directories(of: removed).count, 1)
                self.files.faults.moves = false
                engine = try await self.launch()
                left = await self.ids(engine)
                XCTAssertEqual(left.intersection([removed, neighbor]), [neighbor])
                XCTAssertEqual(self.directories(of: removed), [])
                XCTAssertEqual(self.directories(of: neighbor).count, 1)
                await engine.drop(itemID: neighbor)
            }
        }
    }

    func testARemovalThatCannotBeRecordedLeavesTheItemInPlace() async throws {
        // Photos needs no record, so only a move that fails too can stop it. For the rest the record comes first.
        for (source, moves) in [(PhotosLibraryWire.sourceKey, true), ("browser", true), ("browser", false)] {
            self.files.faults = .init()
            let id = UUID()
            var engine = try await self.launch()
            try await self.handOver(id, source: source, to: engine)
            let before = await engine.snapshot().counters

            self.files.faults = .init(moves: moves, marks: true)
            let dropped = await engine.drop(itemID: id)
            XCTAssertFalse(dropped, source)
            let state = await engine.itemSnapshot(itemID: id)?.state
            XCTAssertEqual(state, .queued, "it is still shown")
            let after = await engine.snapshot().counters
            XCTAssertEqual(after, before)
            XCTAssertEqual(self.directories(of: id), [TransferSpool.queuedDirectoryName], "\(source), moves fail: \(moves)")
            let kept = await engine.payloadFileURL(itemID: id, partID: "file")
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(kept)), Data("bytes".utf8))

            self.files.faults = .init()
            engine = try await self.launch()
            let stays = await self.ids(engine)
            XCTAssertTrue(stays.contains(id))
            let again = await engine.drop(itemID: id)
            XCTAssertTrue(again)
            let gone = await self.ids(try await self.launch())
            XCTAssertFalse(gone.contains(id))
        }
    }

    func testASettledItemWhoseFilesCannotBeMovedIsNotLoadedAgain() async throws {
        let (settled, neighbor) = (UUID(), UUID())
        let engine = try await self.launch()
        for id in [settled, neighbor] {
            try await self.handOver(id, source: "browser", to: engine)
        }
        let item = try await XCTUnwrapAsync(await engine.queuedItems[settled])
        self.files.faults.moves = true
        try await engine.spool.removeCommittedItem(item)
        XCTAssertEqual(self.directories(of: settled).count, 1)

        var left = await self.ids(try await self.launch())
        XCTAssertEqual(left, [neighbor])
        self.files.faults.moves = false
        left = await self.ids(try await self.launch())
        XCTAssertEqual(left, [neighbor])
        XCTAssertEqual(self.directories(of: settled), [])
    }

    /// The app ended after the hand-over, before the source deleted its original.
    func testASourceStillHoldingItsCopyDoesNotBringARemovedItemBack() async throws {
        for source in ["browser", "glow", ObserverAudioTransferSource.share, ObserverAudioTransferSource.mobileSegment] {
            let (removed, neighbor) = (UUID(), UUID())
            var engine = try await self.launch()
            try await self.handOver(removed, source: source, to: engine)
            await engine.drop(itemID: removed)

            for _ in 0..<2 {
                let outcome = try await self.handOver(removed, source: source, to: engine)
                XCTAssertEqual(outcome, .alreadyPresent, "\(source): it may let go of its copy")
                try await self.handOver(neighbor, source: source, to: engine)
                let left = await self.ids(engine)
                XCTAssertEqual(left.intersection([removed, neighbor]), [neighbor], source)
                engine = try await self.launch()
            }
            await engine.drop(itemID: neighbor)
        }
    }

    private func marks() throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            atPath: self.spoolRoot.appendingPathComponent(TransferSpool.removedDirectoryName).path
        ).sorted()
    }

    func testAStagedCopyGoesWithARemovedItemAndANeighborsIsStillQueued() async throws {
        let (removed, neighbor) = (UUID(), UUID())
        let engine = try await self.launch()
        try await self.handOver(removed, source: ObserverAudioTransferSource.share, to: engine)
        for blocked in [false, true] {
            // A second hand-over staged its copy, and the app ended before it was queued.
            for id in [removed, neighbor] {
                let original = self.root.appendingPathComponent("staged-\(UUID().uuidString)", isDirectory: false)
                try Data("bytes".utf8).write(to: original)
                _ = try await engine.spool.stage(
                    manifest: self.manifest(id, source: ObserverAudioTransferSource.share), payloadFileURLs: ["file": original]
                )
            }
            self.files.faults.moves = blocked
            _ = await engine.removeForOwner(itemID: removed)
            for _ in 0..<2 {
                let left = await self.ids(try await self.launch())
                XCTAssertEqual(left, [neighbor], "blocked \(blocked)")
            }
            self.files.faults.moves = false
            _ = try await self.launch()
            XCTAssertEqual(self.directories(of: removed), [])
        }
    }

    func testTheQueueDoesNotLoadWhileRemovalsCannotBeListed() async throws {
        let (removed, neighbor) = (UUID(), UUID())
        let engine = try await self.launch()
        for id in [removed, neighbor] {
            try await self.handOver(id, source: "browser", to: engine)
        }
        self.files.faults.moves = true
        await engine.drop(itemID: removed)
        self.files.faults = .init(markListing: true)
        do {
            _ = try await self.launch()
            XCTFail("a removed item could load")
        } catch {}
        self.files.faults = .init()
        let left = await self.ids(try await self.launch())
        XCTAssertEqual(left, [neighbor])
        XCTAssertEqual(self.directories(of: removed), [])
    }

    func testAHalfRecordedRemovalLeavesNoMark() async throws {
        let session = UUID()
        let engine = try await self.launch()
        var manifest = self.manifest(UUID(), source: ObserverAudioTransferSource.watch)
        manifest.observerIngest = ObserverAudioTransferEnqueuer.makeGarminWatchManifest(self.garminClip(session, audio: "x")).observerIngest
        manifest.observerIngest?.platform = "watchos"
        let original = self.root.appendingPathComponent("original", isDirectory: false)
        try Data("bytes".utf8).write(to: original)
        _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: ["file": original])

        self.files.faults.markOf = manifest.itemID
        var dropped = await engine.drop(itemID: manifest.itemID)
        XCTAssertFalse(dropped)
        XCTAssertEqual(try self.marks(), [], "its source's copy is still the owner's to send")
        self.files.faults = .init()
        dropped = await engine.drop(itemID: manifest.itemID)
        XCTAssertTrue(dropped)
        XCTAssertEqual(try self.marks(), ["\(manifest.itemID.uuidString).owner", "\(session.uuidString).owner"].sorted())
    }

    /// The clip was removed where its source shows it, and its other copy can't be removed just now.
    func testAFailedRemovalKeepsTheMarkOfAnEarlierOne() async throws {
        let session = UUID()
        let engine = try await self.launch()
        var manifest = self.manifest(UUID(), source: ObserverAudioTransferSource.watch)
        manifest.observerIngest = ObserverAudioTransferEnqueuer.makeGarminWatchManifest(self.garminClip(session, audio: "x")).observerIngest
        manifest.observerIngest?.platform = "watchos"
        let original = self.root.appendingPathComponent("original", isDirectory: false)
        try Data("bytes".utf8).write(to: original)
        _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: ["file": original])
        let recorded = await engine.removeForOwner(itemID: session)
        XCTAssertTrue(recorded)

        self.files.faults.markOf = manifest.itemID
        let dropped = await engine.drop(itemID: manifest.itemID)
        XCTAssertFalse(dropped)
        XCTAssertEqual(try self.marks(), ["\(session.uuidString).owner"])
    }

    func testGarminAudioWhoseFileIsGoneCanBeRemoved() async throws {
        let clip = UUID()
        let harness = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files)
        await harness.engine.pause()
        try await harness.engine.initialize()
        _ = try await harness.enqueuer.enqueueGarminWatchSegment(self.garminClip(clip, audio: "early"))
        let item = try await XCTUnwrapAsync(await harness.engine.queuedItems[clip])
        try FileManager.default.removeItem(at: item.directoryURL.appendingPathComponent(item.manifest.payloadParts[0].relativePath))
        let dropped = await harness.engine.drop(itemID: clip)
        XCTAssertTrue(dropped)
        XCTAssertEqual(self.directories(of: clip), [])
        do {
            _ = try await harness.enqueuer.enqueueGarminWatchSegment(self.garminClip(clip, audio: "early"))
            XCTFail("nothing says it is the audio the owner removed")
        } catch {
            XCTAssertEqual(ObserverAudioTransferEnqueuer.mapGarminCommitError(error), .conflict)
        }
    }

    /// The owner confirmed removing a stuck glow, and it can't be removed just now.
    func testAGlowThatCouldNotBeRemovedStillSaysSo() async throws {
        let id = UUID()
        let engine = try await self.launch()
        let original = self.root.appendingPathComponent("original", isDirectory: false)
        try Data("bytes".utf8).write(to: original)
        _ = try await engine.enqueueAttention(
            manifest: self.manifest(id, source: "glow"), payloadFileURLs: ["file": original], reason: "test", detail: "test"
        )
        let session = GlowSession(engine: engine, mirror: TransferStatusMirror(), draftRoot: self.root.appendingPathComponent("Glow"))
        session.issue = "stuck"
        self.files.faults.marks = true
        await session.discardAttention([id])
        XCTAssertEqual(session.issue, "stuck")
        self.files.faults = .init()
        await session.discardAttention([id])
        XCTAssertNil(session.issue)
        let left = await self.ids(engine)
        XCTAssertEqual(left, [])
    }

    private func garminClip(_ id: UUID, audio: String) -> GarminCommittedSegment {
        GarminCommittedSegment(
            itemID: id, deviceKey: "watch", segId: 0, day: "20260602", segment: "180000_12",
            startedAt: Date(timeIntervalSince1970: 1_780_444_800), durationSeconds: 12, zoneId: "UTC", utcOffsetSeconds: 0,
            isPartial: true, audioData: Data(audio.utf8)
        )
    }

    /// A clip closed early and a fuller copy of it come under one id. Only what the owner removed stays away.
    func testOnlyTheGarminAudioTheOwnerRemovedStaysAway() async throws {
        let (clip, fuller) = (UUID(), UUID())
        let first = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files)
        await first.engine.pause()
        try await first.engine.initialize()
        _ = try await first.enqueuer.enqueueGarminWatchSegment(self.garminClip(clip, audio: "early"))
        await first.engine.drop(itemID: clip)

        let second = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files)
        await second.engine.pause()
        try await second.engine.initialize()
        let same = try await second.enqueuer.enqueueGarminWatchSegment(self.garminClip(clip, audio: "early"))
        XCTAssertEqual(same, .alreadyPresent)
        do {
            _ = try await second.enqueuer.enqueueGarminWatchSegment(self.garminClip(clip, audio: "early and more"))
            XCTFail("audio the owner never saw is not a repeat")
        } catch {
            XCTAssertEqual(ObserverAudioTransferEnqueuer.mapGarminCommitError(error), .conflict)
        }
        let kept = try await second.enqueuer.enqueueGarminWatchSegment(self.garminClip(fuller, audio: "early and more"))
        XCTAssertEqual(kept, .enqueued)
        let left = await self.ids(try await self.launch())
        XCTAssertEqual(left, [fuller])
    }

    /// What the owner removed, or what is offered, can't be read just now. That is no reason to file it as something new.
    func testGarminAudioThatCannotBeComparedNowIsNeitherFiledAgainNorRemoved() async throws {
        let clip = UUID()
        let harness = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files)
        await harness.engine.pause()
        try await harness.engine.initialize()
        _ = try await harness.enqueuer.enqueueGarminWatchSegment(self.garminClip(clip, audio: "early"))
        func set(_ mode: Int, _ path: String) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        }

        let item = try await XCTUnwrapAsync(await harness.engine.queuedItems[clip])
        let audio = item.directoryURL.appendingPathComponent(item.manifest.payloadParts[0].relativePath).path
        try set(0, audio)
        var dropped = await harness.engine.drop(itemID: clip)
        XCTAssertFalse(dropped, "it stays in the list")
        XCTAssertEqual(try self.marks(), [])
        try set(0o600, audio)
        dropped = await harness.engine.drop(itemID: clip)
        XCTAssertTrue(dropped)

        let mark = self.spoolRoot.appendingPathComponent(TransferSpool.removedDirectoryName).appendingPathComponent("\(clip.uuidString).owner").path
        try set(0, mark)
        do {
            _ = try await harness.enqueuer.enqueueGarminWatchSegment(self.garminClip(clip, audio: "early"))
            XCTFail("nothing says whether it is the same")
        } catch {
            guard case .failed = ObserverAudioTransferEnqueuer.mapGarminCommitError(error) else { return XCTFail("it would be filed under another id, \(error)") }
        }
        try set(0o600, mark)
        let again = try await harness.enqueuer.enqueueGarminWatchSegment(self.garminClip(clip, audio: "early"))
        XCTAssertEqual(again, .alreadyPresent)
        XCTAssertEqual(self.directories(of: clip), [])
    }

    /// The old files were stuck when the queue was done with them, and a source hands the same id over directly.
    func testStuckFilesMakeWayForAnItemHandedOverAgain() async throws {
        for attention in [false, true] {
            self.files.faults = .init()
            let id = UUID()
            let engine = try await self.launch()
            try await self.handOver(id, source: PhotosLibraryWire.sourceKey, to: engine)
            self.files.faults.moves = true
            await engine.drop(itemID: id)
            XCTAssertEqual(self.directories(of: id), [TransferSpool.queuedDirectoryName])
            self.files.faults.moves = false
            let original = self.root.appendingPathComponent("original-\(UUID().uuidString)", isDirectory: false)
            try Data("again".utf8).write(to: original)
            let manifest = self.manifest(id, source: PhotosLibraryWire.sourceKey)
            if attention {
                _ = try await engine.enqueueAttention(manifest: manifest, payloadFileURLs: ["file": original], reason: "test", detail: "test")
            } else {
                _ = try await engine.enqueue(manifest: manifest, payloadFileURLs: ["file": original])
            }
            let relaunched = try await self.launch()
            let url = await relaunched.payloadFileURL(itemID: id, partID: "file")
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(url)), Data("again".utf8), "attention \(attention)")
        }
    }

    func testAPhotoCanBeAddedAgainAfterItWasRemoved() async throws {
        for blocked in [false, true] {
            self.files.faults = .init()
            let id = UUID()
            var engine = try await self.launch()
            try await self.handOver(id, source: PhotosLibraryWire.sourceKey, to: engine)
            self.files.faults.moves = blocked
            await engine.drop(itemID: id)
            if blocked {
                do {
                    try await self.handOver(id, source: PhotosLibraryWire.sourceKey, to: engine)
                    XCTFail("the old files are still in the way")
                } catch {}
            }
            self.files.faults.moves = false
            let outcome = try await self.handOver(id, source: PhotosLibraryWire.sourceKey, to: engine, bytes: "again")
            XCTAssertEqual(outcome, .enqueued)
            for _ in 0..<2 {
                engine = try await self.launch()
                let item = try await XCTUnwrapAsync(await engine.queuedItems[id])
                XCTAssertEqual(try Data(contentsOf: item.directoryURL.appendingPathComponent("raw.bin")), Data("again".utf8))
            }
            await engine.drop(itemID: id)
        }
    }

    func testTurningPhotosOffBeforeTheQueueLoadedRemovesWhatWaits() async throws {
        let (photo, neighbor) = (UUID(), UUID())
        let seed = try await self.launch()
        try await self.handOver(photo, source: PhotosLibraryWire.sourceKey, to: seed)
        try await self.handOver(neighbor, source: ScreenshotsWire.sourceKey, to: seed)

        let cold = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files).engine
        await cold.pause()
        let outbox = PhotosTransferOutbox(
            engine: cold,
            gate: PhotosOutboxTests.gate(capabilities: [PhotosOutboxWire.capability]).gate,
            stagingURL: self.root.appendingPathComponent("PhotosStaging", isDirectory: true),
            endpoint: { nil },
            loadTimeout: .milliseconds(20)
        )
        await outbox.clearQueued()
        let left = await self.ids(try await self.launch())
        XCTAssertEqual(left, [neighbor])
        let mayDispatch = await cold.isDispatchEnabled
        XCTAssertFalse(mayDispatch, "sending still waits for launch to finish")
    }

    /// The app ended between removing the queued copy and removing the staged one.
    func testAWatchClipRemovedPartwayStaysRemoved() async throws {
        let staging = self.root.appendingPathComponent("staging", isDirectory: true)
        let ledgerURL = self.root.appendingPathComponent("ledger.json", isDirectory: false)
        let (removed, neighbor) = (UUID(), UUID())
        let first = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files)
        await first.engine.pause()
        try await first.engine.initialize()
        for id in [removed, neighbor] {
            let directory = try OnThisPhoneDropControllerTests.writeStagedWatchSegment(stagingRoot: staging, id: id)
            let manifest = try OnThisPhoneDropControllerTests.loadWatchManifest(in: directory)
            _ = try await first.enqueuer.enqueueWatchSegment(manifest: manifest, audioData: Data("audio".utf8), locationData: nil)
        }
        let items = await first.engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.watch)
        let item = try XCTUnwrap(items.first { $0.manifest.observerIngest?.sessionID == removed })
        await first.engine.drop(itemID: item.itemID)

        let second = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files)
        await second.engine.pause()
        let ledger = WatchSegmentLedger(fileURL: ledgerURL)
        let drain = try WatchSegmentDrain(
            stagingRootURL: staging, ledger: ledger, transferEnqueuer: second.enqueuer, transferEngine: second.engine
        )
        await drain.drain()
        let left = await second.engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.watch)
        XCTAssertEqual(left.compactMap { $0.manifest.observerIngest?.sessionID }, [neighbor])
        XCTAssertTrue(ledger.isTerminal(id: removed))
        XCTAssertFalse(ledger.isTerminal(id: neighbor))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: staging.path), [neighbor.uuidString],
            "the neighbor's copy waits for its delivery"
        )
    }

    /// The app ended while a share was being handed over, so the queue and the store both hold it.
    func testAShareRemovedPartwayStaysRemoved() async throws {
        for (storeGoesToo, blocked) in [(true, false), (false, false), (false, true)] {
            self.files.faults = .init()
            let (removed, neighbor) = (UUID(), UUID())
            let store = ShareImportStore(
                cacheRootURL: self.root.appendingPathComponent("ImportQueue-\(storeGoesToo)-\(blocked)", isDirectory: true)
            )
            let quarantine = self.root.appendingPathComponent("Quarantine", isDirectory: true)
            func write(_ id: UUID) throws {
                _ = try ShareImportLegacyTestSupport.writeLegacyItem(root: store.cacheRootURL, itemID: id, source: "quick")
            }
            try write(removed)
            try write(neighbor)
            let harness = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files)
            await harness.engine.pause()
            try await harness.engine.initialize()
            _ = await store.adoptToTransfer(engine: harness.engine, diagnosticLog: nil, quarantineRootURL: quarantine)
            try write(removed)
            self.files.faults.moves = blocked

            if storeGoesToo {
                let holder = ShareTransferHolder(transferEngine: harness.engine, mirror: harness.mirror, store: store)
                await holder.dropShare(itemID: removed)
            } else {
                await harness.engine.drop(itemID: removed)
            }

            let engine = try await self.launch()
            let unresolved = await store.adoptToTransfer(engine: engine, diagnosticLog: nil, quarantineRootURL: quarantine)
            XCTAssertEqual(unresolved, 0)
            let left = await self.ids(engine)
            XCTAssertEqual(left, [neighbor])
            XCTAssertEqual(store.pendingCount, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: quarantine.path))
            await engine.drop(itemID: neighbor)
        }
    }

    private struct ShareRig {
        let engine: TransferEngine
        let holder: ShareTransferHolder
        let store: ShareImportStore
        let quarantine: URL

        func adopt() async -> Int {
            await self.store.adoptToTransfer(engine: self.engine, diagnosticLog: nil, quarantineRootURL: self.quarantine)
        }
    }

    /// A launch with the share store beside the queue. `loaded` is whether the queue has read its disk yet.
    private func shareLaunch(loaded: Bool = true) async throws -> ShareRig {
        let harness = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files)
        await harness.engine.pause()
        if loaded { try await harness.engine.initialize() }
        let store = ShareImportStore(cacheRootURL: self.root.appendingPathComponent("ImportQueue", isDirectory: true))
        return ShareRig(
            engine: harness.engine,
            holder: ShareTransferHolder(transferEngine: harness.engine, mirror: harness.mirror, store: store),
            store: store,
            quarantine: self.root.appendingPathComponent("Quarantine", isDirectory: true)
        )
    }

    private func writeShare(_ id: UUID, _ rig: ShareRig) throws {
        _ = try ShareImportLegacyTestSupport.writeLegacyItem(root: rig.store.cacheRootURL, itemID: id, source: "quick")
    }

    /// The queue has two copies under one id and sends neither, and the store still shows the share.
    func testAShareWithTwoCopiesInTheQueueCanBeRemoved() async throws {
        let (removed, neighbor) = (UUID(), UUID())
        var rig = try await self.shareLaunch()
        try self.writeShare(removed, rig)
        try self.writeShare(neighbor, rig)
        _ = await rig.adopt()
        try FileManager.default.copyItem(
            at: self.spoolRoot.appendingPathComponent(TransferSpool.queuedDirectoryName).appendingPathComponent(removed.uuidString),
            to: self.spoolRoot.appendingPathComponent(TransferSpool.attentionDirectoryName).appendingPathComponent(removed.uuidString)
        )
        try self.writeShare(removed, rig)
        rig = try await self.shareLaunch()
        var ids = await self.ids(rig.engine)
        XCTAssertEqual(ids, [neighbor])

        self.files.faults.marks = true
        await rig.holder.dropShare(itemID: removed)
        XCTAssertEqual(rig.store.pendingCount, 1, "not recorded, so it is still shown")
        self.files.faults.marks = false
        await rig.holder.dropShare(itemID: removed)
        rig.store.refreshCounts()
        XCTAssertEqual(rig.store.pendingCount, 0)
        XCTAssertEqual(self.directories(of: removed), [])
        rig = try await self.shareLaunch()
        let unresolved = await rig.adopt()
        XCTAssertEqual(unresolved, 0)
        ids = await self.ids(rig.engine)
        XCTAssertEqual(ids, [neighbor])
    }

    /// The app ended with the share in both places, and more adoption passes ran before the owner removed it.
    func testAShareHandedOverTwiceIsQueuedOnceAndStaysRemoved() async throws {
        let (removed, neighbor) = (UUID(), UUID())
        var rig = try await self.shareLaunch()
        try self.writeShare(removed, rig)
        try self.writeShare(neighbor, rig)
        _ = await rig.adopt()
        try self.writeShare(removed, rig)

        rig = try await self.shareLaunch()
        for _ in 0..<2 {
            let unresolved = await rig.adopt()
            XCTAssertEqual(unresolved, 0)
        }
        XCTAssertEqual(self.directories(of: removed), [TransferSpool.queuedDirectoryName])
        XCTAssertEqual(rig.store.pendingCount, 0)
        await rig.holder.dropShare(itemID: removed)
        for _ in 0..<2 {
            rig = try await self.shareLaunch()
            _ = await rig.adopt()
            let left = await self.ids(rig.engine)
            XCTAssertEqual(left, [neighbor])
        }
    }

    /// The queue's copy has no row: its hand-over failed partway, or the queue is not loaded yet.
    func testAShareRemovedWithNoRowStaysRemoved() async throws {
        for failedPartway in [true, false] {
            let (removed, neighbor) = (UUID(), UUID())
            var rig = try await self.shareLaunch()
            try self.writeShare(removed, rig)
            if failedPartway {
                self.files.faults.queuedManifests = true
                let unresolved = await rig.adopt()
                XCTAssertEqual(unresolved, 1)
                self.files.faults = .init()
                let again = await rig.adopt()
                XCTAssertEqual(again, 1, "it loads at the next launch, and is not staged twice")
                XCTAssertEqual(self.directories(of: removed), [TransferSpool.queuedDirectoryName])
            } else {
                _ = await rig.adopt()
                try self.writeShare(removed, rig)
                rig = try await self.shareLaunch(loaded: false)
            }
            await rig.holder.dropShare(itemID: removed)
            XCTAssertEqual(rig.store.pendingCount, 0)

            rig = try await self.shareLaunch()
            try self.writeShare(neighbor, rig)
            let unresolved = await rig.adopt()
            XCTAssertEqual(unresolved, 0)
            let left = await self.ids(rig.engine)
            XCTAssertEqual(left, [neighbor], "failedPartway \(failedPartway)")
            await rig.engine.drop(itemID: neighbor)
        }
    }

    func testAShareWhoseRemovalFailsIsStillShown() async throws {
        let share = UUID()
        let rig = try await self.shareLaunch()
        try self.writeShare(share, rig)
        rig.store.refreshCounts()
        self.files.faults.marks = true
        await rig.holder.dropShare(itemID: share)
        XCTAssertEqual(rig.store.pendingCount, 1)
        XCTAssertEqual(try rig.store.itemDirectories(status: .pending).map(\.lastPathComponent), [share.uuidString.lowercased()])

        // The removal is recorded, but the store's own copy can't go yet.
        self.files.faults = .init()
        let directory = try XCTUnwrap(rig.store.itemDirectories(status: .pending).first)
        try rig.store.saveLedger([directory.lastPathComponent: ShareImportStore.LedgerEntry(
            itemID: directory.lastPathComponent, basis: "test", contentType: "text/plain", targetJournal: "test",
            serverPath: nil, serverTimestamp: nil, deliveredAt: Date(), filename: nil, originApp: nil, itemTime: nil
        )])
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        await rig.holder.dropShare(itemID: share)
        XCTAssertEqual(rig.store.pendingCount, 1)
        XCTAssertEqual(try rig.store.loadLedger().count, 1, "that it was delivered is known for as long as it is here")
        try rig.store.saveLedger([:])
        var unresolved = await rig.adopt()
        XCTAssertEqual(unresolved, 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        unresolved = await rig.adopt()
        XCTAssertEqual(unresolved, 0)
        XCTAssertEqual(rig.store.pendingCount, 0)
        let left = await self.ids(rig.engine)
        XCTAssertEqual(left, [])
    }

    /// The owner removes a share, or another pass queues it, between a pass asking about it and handing it over.
    func testAShareRemovedOrQueuedMeanwhileIsNotQueuedAgain() async throws {
        for attention in [false, true] {
            for removed in [false, true] {
                let label = "attention \(attention), removed \(removed)"
                let share = UUID()
                let engine = try await self.launch()
                let manifest = self.manifest(share, source: ObserverAudioTransferSource.share)
                func original() throws -> URL {
                    let url = self.root.appendingPathComponent("original-\(UUID().uuidString)", isDirectory: false)
                    try Data("bytes".utf8).write(to: url)
                    return url
                }
                let source = try original()
                let (wasRemoved, wasHandedOver) = await (engine.isRemovedByOwner(share), engine.isHandedOver(itemID: share, offering: source))
                XCTAssertFalse(wasRemoved || wasHandedOver, label)
                if removed {
                    let recorded = await engine.removeForOwner(itemID: share)
                    XCTAssertTrue(recorded)
                } else {
                    _ = try await engine.enqueue(manifest: manifest, payloadFileURLs: ["file": original()])
                }
                do {
                    if attention {
                        _ = try await engine.enqueueAttention(manifest: manifest, payloadFileURLs: ["file": source], reason: "test", detail: "test")
                    } else {
                        _ = try await engine.enqueue(manifest: manifest, payloadFileURLs: ["file": source])
                    }
                    XCTFail("it was queued, \(label)")
                } catch {}
                XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the source keeps its copy, \(label)")
                XCTAssertEqual(self.directories(of: share), removed ? [] : [TransferSpool.queuedDirectoryName], label)
                let ids = await self.ids(engine)
                XCTAssertEqual(ids.contains(share), !removed, label)
            }
        }
    }

    /// Launch, coming to the foreground and the background each start a pass.
    func testTwoPassesAtOnceQueueAShareOnce() async throws {
        let share = UUID()
        let rig = try await self.shareLaunch()
        try self.writeShare(share, rig)
        async let first = rig.adopt()
        async let second = rig.adopt()
        _ = await (first, second)
        XCTAssertEqual(self.directories(of: share), [TransferSpool.queuedDirectoryName])
        let unresolved = await rig.adopt()
        XCTAssertEqual(unresolved, 0)
        XCTAssertEqual(rig.store.pendingCount, 0)
        let ids = await self.ids(rig.engine)
        XCTAssertEqual(ids, [share])
    }

    /// The queue already has something else under this share's id, so the share stays where it is.
    func testAShareWhoseIDTheQueueUsesForOtherContentStays() async throws {
        for inAttention in [false, true] {
            let share = UUID()
            let rig = try await self.shareLaunch()
            let other = self.root.appendingPathComponent("other-\(UUID().uuidString)", isDirectory: false)
            try Data("something else".utf8).write(to: other)
            let manifest = self.manifest(share, source: ObserverAudioTransferSource.share)
            if inAttention {
                _ = try await rig.engine.enqueueAttention(manifest: manifest, payloadFileURLs: ["file": other], reason: "test", detail: "test")
            } else {
                _ = try await rig.engine.enqueue(manifest: manifest, payloadFileURLs: ["file": other])
            }
            let held = self.directories(of: share)
            try self.writeShare(share, rig)
            for _ in 0..<2 {
                let unresolved = await rig.adopt()
                XCTAssertEqual(unresolved, 1, "inAttention \(inAttention)")
            }
            XCTAssertEqual(self.directories(of: share), held, "inAttention \(inAttention)")
            XCTAssertEqual(rig.store.pendingCount, 1, "inAttention \(inAttention)")
            await rig.holder.dropShare(itemID: share)
            XCTAssertEqual(rig.store.pendingCount, 0)
        }
    }

    /// Earlier versions queued a segment under an id of its own.
    func testASegmentRemovedUnderAnOlderItemIDStaysRemoved() async throws {
        let store = MobileSegmentStore(rootURL: self.root.appendingPathComponent("MobileSegment", isDirectory: true))
        let (removed, neighbor) = (UUID(), UUID())
        var engine = try await self.launch()
        for segmentID in [removed, neighbor] {
            let startedAt = Date(timeIntervalSince1970: 1_780_444_800)
            var mobile = MobileSegmentManifest(segmentID: segmentID, startedAt: startedAt, openedWithSources: [.audio], activeSourceSetVersion: 1)
            mobile.day = "20260602"
            mobile.segment = "180000_60"
            mobile.endedAt = startedAt.addingTimeInterval(60)
            mobile.durationS = 60
            mobile.upload = .pending
            let directory = try store.createActive(manifest: mobile)
            let audioURL = store.audioURL(in: directory)
            try Data("audio-bytes".utf8).write(to: audioURL)
            try store.writeOutcome(
                MobileSegmentSourceResolution(
                    state: .finalizedArtifact, artifactFilename: audioURL.lastPathComponent, bytes: 11,
                    startedAt: startedAt, endedAt: mobile.endedAt, durationS: 60, mode: .meeting
                ),
                source: .audio, manifest: &mobile, in: directory, now: startedAt.addingTimeInterval(60)
            )
            _ = try store.move(segmentID: segmentID, from: .active, to: .pending)
            guard segmentID == removed else { continue }
            let older = ObserverAudioTransferEnqueuer.makeMobileSegmentManifest(
                itemID: UUID(), manifest: mobile, now: startedAt, sources: [.audio],
                payloadParts: [ObserverAudioTransferEnqueuer.audioPart()]
            )
            _ = try await engine.enqueue(manifest: older, payloads: ["audio": Data("audio-bytes".utf8)])
            let dropped = await engine.drop(itemID: older.itemID)
            XCTAssertTrue(dropped)
        }
        engine = try await self.launch()
        let uploader = MobileSegmentUploader(
            transferEngine: engine, store: store, clock: MockObserverClock(now: Date(timeIntervalSince1970: 1_780_480_800))
        )
        await uploader.resumeFromDisk()
        let left = await self.ids(engine)
        XCTAssertEqual(left, [neighbor])
        XCTAssertNil(store.findDirectory(segmentID: removed))
    }

    func testAWatchClipThatCouldNotBeRemovedKeepsItsOtherCopy() async throws {
        let harness = makeTransferCutoverHarness(rootURL: self.spoolRoot, fileSystem: self.files)
        await harness.engine.pause()
        try await harness.engine.initialize()
        let session = UUID()
        let directory = try OnThisPhoneDropControllerTests.writeStagedWatchSegment(
            stagingRoot: self.root.appendingPathComponent("staging", isDirectory: true), id: session
        )
        _ = try await harness.enqueuer.enqueueWatchSegment(
            manifest: OnThisPhoneDropControllerTests.loadWatchManifest(in: directory), audioData: Data("audio".utf8), locationData: nil
        )
        let snapshots = await harness.engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.watch)
        let id = try XCTUnwrap(snapshots.first).itemID
        let store = MobileSegmentStore(rootURL: self.root.appendingPathComponent("MobileSegment", isDirectory: true))
        let removedStaging = RemovedStaging()
        let item = OnThisPhoneDropControllerTests.item(
            id: OnThisPhoneItemID.transferIDString(itemID: id, source: .watch), sourceKind: .audio
        )
        let commit = try XCTUnwrap(makeDropCommit(
            for: item,
            share: ShareTransferHolder(
                transferEngine: harness.engine, mirror: harness.mirror,
                store: ShareImportStore(cacheRootURL: self.root.appendingPathComponent("ImportQueue", isDirectory: true))
            ),
            transferEngine: harness.engine,
            mobileSegmentUploader: MobileSegmentUploader(transferEngine: harness.engine, store: store),
            removeWatchStaging: { removedStaging.ids.append($0) }
        ))
        self.files.faults.marks = true
        let failed = await commit()
        XCTAssertEqual(failed, .failed)
        let stays = await harness.engine.itemSnapshot(itemID: id)
        XCTAssertNotNil(stays)
        XCTAssertEqual(removedStaging.ids, [])
        self.files.faults = .init()
        let removed = await commit()
        XCTAssertEqual(removed, .removed)
        XCTAssertEqual(removedStaging.ids, [session])
    }

    /// The owner is told, and nothing stays held for a drop that didn't happen.
    func testADropThatCannotBeRecordedLetsTheItemGoOn() async throws {
        let id = UUID()
        let engine = try await self.launch()
        try await self.handOver(id, source: ObserverAudioTransferSource.share, to: engine)
        await engine.holdForDrop(itemID: id)
        self.files.faults.marks = true

        let outcome = await engine.commitDrop(itemID: id)

        XCTAssertEqual(outcome, .failed)
        let held = await engine.heldForDropIDs
        XCTAssertEqual(held, [])
        let asked = try await engine.spool.askedDrops()
        XCTAssertEqual(asked, [])
        let left = await self.ids(engine)
        XCTAssertEqual(left, [id])
        self.files.faults = .init()
        let next = try await self.launch()
        let leftNext = await self.ids(next)
        XCTAssertEqual(leftNext, [id], "nor does the next launch finish it")
    }

    func testAnUndoWhoseRecordCannotBeDeletedStillHoldsAtTheNextLaunch() async throws {
        let id = UUID()
        let engine = try await self.launch()
        try await self.handOver(id, source: ObserverAudioTransferSource.share, to: engine)
        await engine.holdForDrop(itemID: id)
        self.files.faults.askedDeletes = true
        await engine.releaseDrop(itemID: id)

        let next = try await self.launch()
        let left = await self.ids(next)
        XCTAssertEqual(left, [id])
    }

    /// The app ended in the middle of a drop, and the next launch can't record the removal either.
    func testADropOneLaunchCannotFinishIsFinishedByTheNext() async throws {
        let id = UUID()
        var engine = try await self.launch()
        try await self.handOver(id, source: ObserverAudioTransferSource.share, to: engine)
        await engine.holdForDrop(itemID: id)

        self.files.faults.marks = true
        engine = try await self.launch()
        var left = await self.ids(engine)
        XCTAssertEqual(left, [id])
        let held = await engine.heldForDropIDs
        XCTAssertEqual(held, [], "nothing stays held")

        self.files.faults = .init()
        engine = try await self.launch()
        left = await self.ids(engine)
        XCTAssertEqual(left, [])
        let asked = try await engine.spool.askedDrops()
        XCTAssertEqual(asked, [])
    }

    @MainActor
    private final class RemovedStaging {
        var ids: [UUID] = []
    }

    func testAShareThatCannotBeCopiedNowWaitsAndADamagedOneIsSetAside() async throws {
        let (waiting, damaged) = (UUID(), UUID())
        let store = ShareImportStore(cacheRootURL: self.root.appendingPathComponent("ImportQueue", isDirectory: true))
        let quarantine = self.root.appendingPathComponent("Quarantine", isDirectory: true)
        let directory = try ShareImportLegacyTestSupport.writeLegacyItem(root: store.cacheRootURL, itemID: waiting, source: "quick")
        let broken = try ShareImportLegacyTestSupport.writeLegacyItem(root: store.cacheRootURL, itemID: damaged, source: "quick")
        try Data("{".utf8).write(to: broken.appendingPathComponent("item.json"))
        let raw = directory.appendingPathComponent("raw.bin").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: raw)

        // One that failed before, with the record of why not readable just now.
        let failedEarlier = UUID()
        let failedDirectory = try ShareImportLegacyTestSupport.writeLegacyItem(
            root: store.cacheRootURL, status: "failed", itemID: failedEarlier, source: "quick",
            failure: ImportFailureRecord(classification: .transient, reason: "offline", failedAt: Date(timeIntervalSince1970: 1_780_444_800))
        )
        let record = failedDirectory.appendingPathComponent("failure.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: record)

        let engine = try await self.launch()
        var unresolved = await store.adoptToTransfer(engine: engine, diagnosticLog: nil, quarantineRootURL: quarantine)
        XCTAssertEqual(unresolved, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: raw), "it is still in the store")
        XCTAssertTrue(FileManager.default.fileExists(atPath: record), "it is still in the store")
        XCTAssertFalse(FileManager.default.fileExists(atPath: broken.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: quarantine.path).count, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: raw)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record)
        unresolved = await store.adoptToTransfer(engine: engine, diagnosticLog: nil, quarantineRootURL: quarantine)
        XCTAssertEqual(unresolved, 0)
        let left = await self.ids(engine)
        XCTAssertEqual(left, [waiting, failedEarlier])
    }

    private func XCTUnwrapAsync<T>(_ value: T?, line: UInt = #line) async throws -> T {
        try XCTUnwrap(value, line: line)
    }
}
