// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import SwiftUI
import XCTest

nonisolated final class MobileSegmentOwnerSurfaceTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_780_480_800)
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileSegmentOwnerSurfaceTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        super.tearDown()
    }

    /// What waits goes to the journal being confirmed, so the notice stands from the relaunch until the
    /// recording has gone, first as something not checked yet, then as one.
    @MainActor
    func testTheNoticeBeforeConfirmingHasARecordingThatIsNotCheckedYet() async throws {
        let harness = self.makeHarness()
        let waiting = WaitingSources(mobileSegment: harness.mobileSegmentHolder, watch: harness.watchHolder,
                                     share: harness.shareHolder)
        func noticeHeight() -> CGFloat {
            let notice = ConfirmationWaiting().environment(waiting)
            return UIHostingController(rootView: notice).sizeThatFits(in: CGSize(width: 320, height: 10_000)).height
        }
        func leaveRecording(_ id: UUID) throws {
            let now = harness.clock.now()
            let directory = try harness.store.createActive(manifest: MobileSegmentManifest(
                segmentID: id, startedAt: now.addingTimeInterval(-22), openedWithSources: [.audio], activeSourceSetVersion: 1
            ))
            let url = harness.store.audioURL(in: directory)
            try MobileSegmentTestFixtures.writeReadableAudio(at: url, seconds: 12)
            try MobileSegmentTestFixtures.setAudioModificationDate(at: url, offset: -10, clock: harness.clock)
        }

        XCTAssertFalse(harness.mobileSegmentHolder.waitingIsKnown)
        XCTAssertGreaterThan(noticeHeight(), 0)
        for source in MobileSegmentSource.allCases {
            XCTAssertEqual(harness.mobileSegmentHolder.deliveryLine(for: source), SafariVocabulary.unreadableCompact)
        }
        try await harness.transferEngine.start()
        await harness.transferEngine.pause()
        let live = UUID(), interrupted = UUID()
        PhoneAudioWriterLease.acquire(live)
        defer { PhoneAudioWriterLease.release(live) }
        try leaveRecording(live)
        await harness.mobileSegmentUploader.resumeFromDisk()
        XCTAssertEqual(noticeHeight(), 0, "a live recording is not one that waits")

        try leaveRecording(interrupted)
        await harness.mobileSegmentUploader.resumeFromDisk()
        XCTAssertEqual(harness.mobileSegmentHolder.pendingCount, 0, "nothing is counted before it is checked")
        XCTAssertFalse(harness.mobileSegmentHolder.waitingIsKnown)
        let unknown = noticeHeight()
        XCTAssertGreaterThan(unknown, 0)

        let due = harness.clock.now().addingTimeInterval(291)
        try await transferTestWaitFor("another look is set") {
            await MainActor.run { harness.clock.hasSleeper(at: due) }
        }
        harness.clock.advance(by: 291)
        try await transferTestWaitFor("the recording is counted") {
            await MainActor.run { harness.mobileSegmentHolder.waitingIsKnown }
        }
        try await transferTestWaitFor("it is counted once") {
            await MainActor.run { harness.mobileSegmentHolder.pendingCount == 1 }
        }
        XCTAssertGreaterThan(noticeHeight(), unknown, "the notice now has the number too")
    }

    @MainActor
    func testOwnerSurfacesCountMixedBundleOnceWhileRenderingThreeFacets() async throws {
        let harness = self.makeHarness()
        let segmentID = UUID()
        try self.writeMixedBundle(store: harness.store, segmentID: segmentID, lifecycle: .pending)
        await harness.mobileSegmentUploader.resumeFromDisk()

        let snapshot = await OnThisPhoneSnapshotAggregator.snapshot(
            share: harness.shareHolder,
            mobileSegmentUploader: harness.mobileSegmentUploader,
            transferEngine: harness.transferEngine
        )
        let transferSnapshots = await harness.transferEngine.itemSnapshots(sourceKey: ObserverAudioTransferSource.mobileSegment)
        let transferSnapshot = try XCTUnwrap(
            transferSnapshots.first { $0.manifest.observerIngest?.segmentID == segmentID }
        )
        let facets = snapshot.items.filter {
            $0.dropGroupID == OnThisPhoneItemID.mobileSegmentTransferDropGroupID(itemID: transferSnapshot.itemID)
        }
        XCTAssertEqual(facets.count, 3)
        XCTAssertEqual(Set(facets.map(\.sourceKind)), [.audio, .location, .screencast])
        XCTAssertEqual(harness.mobileSegmentUploader.pendingCount, 0)
        try await transferTestWaitFor("mobile holder queued") {
            await MainActor.run { harness.mobileSegmentHolder.pendingCount == 1 }
        }
        await harness.mobileSegmentHolder.refreshFacetSummaries()
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .audio).pendingCount, 1)
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .location).pendingCount, 1)
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .screencast).pendingCount, 1)
        XCTAssertEqual(harness.mobileSegmentHolder.primaryPendingCount(for: .screencast), 1)
        XCTAssertEqual(harness.mobileSegmentHolder.primaryPendingCount(for: .audio), 0)
        XCTAssertEqual(harness.mobileSegmentHolder.primaryPendingCount(for: .location), 0)
        XCTAssertEqual(harness.mobileSegmentHolder.deliveryLine(for: .audio), AppStrings.ios_location_deliverywaitingline())
        XCTAssertEqual(harness.mobileSegmentHolder.deliveryLine(for: .location), AppStrings.ios_location_deliverywaitingline())
        XCTAssertEqual(harness.mobileSegmentHolder.deliveryLine(for: .screencast), ScreencastDetailPresentation.deliverySummary(pending: 1).line)

        let totals = uploadTotals(
            mobileSegment: harness.mobileSegmentHolder,
            watch: harness.watchHolder,
            share: harness.shareHolder
        )
        XCTAssertEqual(totals.pending, 1)
    }

    @MainActor
    func testPrimaryPendingCountAttributesEachBundleToSingleOriginAndExcludesAttention() async throws {
        XCTAssertEqual(MobileSegmentSource.primary(among: [.screencast, .audio, .location]), .screencast)
        XCTAssertEqual(MobileSegmentSource.primary(among: [.screencast, .location]), .screencast)
        XCTAssertEqual(MobileSegmentSource.primary(among: [.audio, .location]), .audio)
        XCTAssertEqual(MobileSegmentSource.primary(among: [.location]), .location)
        XCTAssertNil(MobileSegmentSource.primary(among: []))

        let harness = self.makeHarness()
        try await harness.transferEngine.start()
        await harness.transferEngine.pause()

        XCTAssertEqual(harness.mobileSegmentHolder.deliveryLine(for: .location), LocationVocabulary.deliveryQuietLine)

        // 1. screen + location queued -> only screen counted
        let screenLocManifest = self.mobileTransferManifest(
            itemID: UUID(),
            segmentID: UUID(),
            sources: [.location, .screencast]
        )
        _ = try await harness.transferEngine.enqueue(
            manifest: screenLocManifest,
            payloads: ["location": Data("{}".utf8), "screencast": Data("mp4".utf8)]
        )

        // 2. audio + location queued -> only audio counted
        let audioLocManifest = self.mobileTransferManifest(
            itemID: UUID(),
            segmentID: UUID(),
            sources: [.audio, .location]
        )
        _ = try await harness.transferEngine.enqueue(
            manifest: audioLocManifest,
            payloads: ["audio": Data("m4a".utf8), "location": Data("{}".utf8)]
        )

        // 3. location only queued -> location counted
        let locOnlyManifest = self.mobileTransferManifest(
            itemID: UUID(),
            segmentID: UUID(),
            sources: [.location]
        )
        _ = try await harness.transferEngine.enqueue(
            manifest: locOnlyManifest,
            payloads: ["location": Data("{}".utf8)]
        )

        // 4. screen + location moved to attention -> excluded from primaryPendingCount
        let stuckID = UUID()
        let stuckManifest = self.mobileTransferManifest(
            itemID: stuckID,
            segmentID: UUID(),
            sources: [.location, .screencast]
        )
        _ = try await harness.transferEngine.enqueue(
            manifest: stuckManifest,
            payloads: ["location": Data("{}".utf8), "screencast": Data("mp4".utf8)]
        )
        let stuckSnapshotOpt = await harness.transferEngine.itemSnapshot(itemID: stuckID)
        let stuckSnapshot = try XCTUnwrap(stuckSnapshotOpt)
        let stuckQueuedURL = self.tempDirectory
            .appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true)
            .appendingPathComponent(TransferSpool.queuedDirectoryName, isDirectory: true)
            .appendingPathComponent(stuckID.uuidString, isDirectory: true)
        await harness.transferEngine.moveToAttention(
            item: TransferStoredItem(
                manifest: stuckSnapshot.manifest,
                directoryURL: stuckQueuedURL
            ),
            reason: .httpClientError(statusCode: 400, detail: "bad"),
            detail: "bad"
        )
        try await self.waitFor("stuck item moved to attention") {
            harness.mobileSegmentHolder.failedCount == 1 && harness.mobileSegmentHolder.pendingCount == 3
        }

        await harness.mobileSegmentHolder.refreshFacetSummaries()
        XCTAssertEqual(harness.mobileSegmentHolder.primaryPendingCount(for: .screencast), 1)
        XCTAssertEqual(harness.mobileSegmentHolder.primaryPendingCount(for: .audio), 1)
        XCTAssertEqual(harness.mobileSegmentHolder.primaryPendingCount(for: .location), 1)
        XCTAssertEqual(
            harness.mobileSegmentHolder.primaryPendingCount(for: .screencast)
                + harness.mobileSegmentHolder.primaryPendingCount(for: .audio)
                + harness.mobileSegmentHolder.primaryPendingCount(for: .location),
            harness.mobileSegmentHolder.pendingCount
        )
    }

    @MainActor
    func testStorePendingEnqueueFailureCountsOnceInTotals() async throws {
        let fileSystem = FailingManifestWriteFileSystem()
        fileSystem.failManifestWrites = true
        let harness = self.makeHarness(fileSystem: fileSystem)
        let waiting = WaitingSources(mobileSegment: harness.mobileSegmentHolder, watch: harness.watchHolder,
                                     share: harness.shareHolder, journalHasTakenIn: { true })
        XCTAssertEqual(onThisPhoneQuietFallback(waiting.current, isConnected: true), AppStrings.ios_liveactivity_unavailablelabel())
        try await harness.transferEngine.start()
        await harness.transferEngine.pause()
        XCTAssertNil(onThisPhoneQuietFallback(waiting.current, isConnected: true))
        for (kept, connected, line) in [
            (WaitingSnapshot(), true, SourceVocabulary.nothingWaitingToSync),
            (WaitingSnapshot(), false, SourceVocabulary.nothingWaitingToSync),
            (WaitingSnapshot(foldersHoldMore: true, journalHasTakenIn: true), true, SourceVocabulary.connectedLabel),
            (WaitingSnapshot(foldersHoldMore: true, journalHasTakenIn: true), false, SourceVocabulary.heldOnThisDevice),
        ] {
            XCTAssertEqual(onThisPhoneQuietFallback(kept, isConnected: connected), line)
        }
        let segmentID = UUID()
        try self.writeMixedBundle(store: harness.store, segmentID: segmentID, lifecycle: .pending)

        await harness.mobileSegmentUploader.resumeFromDisk()
        await harness.mobileSegmentHolder.refreshFacetSummaries()

        XCTAssertEqual(harness.mobileSegmentUploader.pendingCount, 1)
        XCTAssertEqual(harness.mobileSegmentHolder.pendingCount, 1)
        let snapshots = await harness.transferEngine.itemSnapshots(sourceKey: ObserverAudioTransferSource.mobileSegment)
        XCTAssertTrue(snapshots.isEmpty)
        XCTAssertTrue(waiting.current.isKnown)
        XCTAssertEqual(onThisPhoneQuietFallback(waiting.current, isConnected: true), SourceVocabulary.waitingToSync)
        let totals = uploadTotals(
            mobileSegment: harness.mobileSegmentHolder,
            watch: harness.watchHolder,
            share: harness.shareHolder
        )
        XCTAssertEqual(totals.pending, 1)
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .audio).pendingCount, 1)
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .location).pendingCount, 1)
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .screencast).pendingCount, 1)

    }

    @MainActor
    func testSummaryForFacetCountsOnlyMatchingTransferParts() async throws {
        let harness = self.makeHarness()
        try await harness.transferEngine.start()
        let audioItemID = UUID()
        _ = try await harness.transferEngine.enqueue(
            manifest: self.mobileTransferManifest(itemID: audioItemID, segmentID: UUID(), source: .audio),
            payloads: ["audio": Data("audio".utf8)]
        )
        await harness.mobileSegmentHolder.refreshFacetSummaries()

        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .audio).pendingCount, 1)
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .location).pendingCount, 0)
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .screencast).pendingCount, 0)

        await harness.transferEngine.drop(itemID: audioItemID)
        _ = try await harness.transferEngine.enqueue(
            manifest: self.mobileTransferManifest(itemID: UUID(), segmentID: UUID(), source: .screencast),
            payloads: ["screencast": Data("screen".utf8)]
        )
        await harness.mobileSegmentHolder.refreshFacetSummaries()

        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .audio).pendingCount, 0)
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .location).pendingCount, 0)
        XCTAssertEqual(harness.mobileSegmentHolder.summary(for: .screencast).pendingCount, 1)
    }

    @MainActor
    func testMixedBundleDropAndRetryMoveTheWholeBundle() async throws {
        let harness = self.makeHarness()
        let pendingSegmentID = UUID()
        try self.writeMixedBundle(store: harness.store, segmentID: pendingSegmentID, lifecycle: .pending)
        harness.mobileSegmentUploader.refreshCounts()

        let failedSegmentID = UUID()
        try self.writeMixedBundle(store: harness.store, segmentID: failedSegmentID, lifecycle: .failed)
        harness.mobileSegmentUploader.refreshCounts()

        let item = try XCTUnwrap(harness.mobileSegmentUploader.onThisPhoneSnapshot(for: .audio).loadedItems.first)
        let commit = try XCTUnwrap(makeDropCommit(
            for: item,
            share: harness.shareHolder,
            transferEngine: harness.transferEngine,
            mobileSegmentUploader: harness.mobileSegmentUploader
        ))
        let outcome = await commit()
        XCTAssertEqual(outcome, .removed)

        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: pendingSegmentID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: failedSegmentID).path))
        XCTAssertTrue(harness.mobileSegmentUploader.onThisPhoneSnapshot(for: .audio).loadedItems.isEmpty)
        XCTAssertTrue(harness.mobileSegmentUploader.onThisPhoneSnapshot(for: .location).loadedItems.isEmpty)
        XCTAssertTrue(harness.mobileSegmentUploader.onThisPhoneSnapshot(for: .screencast).loadedItems.isEmpty)
        XCTAssertEqual(harness.mobileSegmentUploader.pendingCount, 1)
        XCTAssertEqual(harness.mobileSegmentUploader.failedCount, 0)
    }

    /// The app closed inside the time to undo, before the stretch had moved into the queue.
    @MainActor
    func testAStretchWhoseDropTheAppClosedOnIsGoneAtTheNextLaunch() async throws {
        let before = self.makeHarness()
        try await before.transferEngine.start()
        let (waiting, failed, neighbor) = (UUID(), UUID(), UUID())
        try self.writeMixedBundle(store: before.store, segmentID: waiting, lifecycle: .pending)
        try self.writeMixedBundle(store: before.store, segmentID: failed, lifecycle: .failed)
        try self.writeMixedBundle(store: before.store, segmentID: neighbor, lifecycle: .pending)
        for id in [waiting, failed] { await before.transferEngine.holdForDrop(itemID: id) }

        let after = self.makeHarness()
        try await after.transferEngine.initialize()
        await after.mobileSegmentUploader.resumeFromDisk()

        XCTAssertNil(after.store.findDirectory(segmentID: waiting))
        XCTAssertNil(after.store.findDirectory(segmentID: failed))
        let queued = await after.transferEngine.itemSnapshots().map(\.manifest.itemID)
        XCTAssertEqual(queued, [neighbor])
    }

    /// The stretch moves from its own folder into the queue while the owner can still undo.
    @MainActor
    func testAStretchThatMovesIntoTheQueueWhileItsDropCanBeUndoneIsGone() async throws {
        let harness = self.makeHarness()
        try await harness.transferEngine.start()
        let id = UUID()
        try self.writeMixedBundle(store: harness.store, segmentID: id, lifecycle: .pending)
        let item = OnThisPhoneDropControllerTests.item(id: "mobile-segment:\(id.uuidString):audio", sourceKind: .audio)
        let commit = try XCTUnwrap(makeDropCommit(
            for: item,
            share: harness.shareHolder,
            transferEngine: harness.transferEngine,
            mobileSegmentUploader: harness.mobileSegmentUploader
        ))
        await harness.transferEngine.holdForDrop(itemID: try XCTUnwrap(item.dropID))
        await harness.mobileSegmentUploader.resumeFromDisk()
        var queued = await harness.transferEngine.itemSnapshots().map(\.manifest.itemID)
        XCTAssertEqual(queued, [id])

        let outcome = await commit()

        XCTAssertEqual(outcome, .removed)
        queued = await harness.transferEngine.itemSnapshots().map(\.manifest.itemID)
        XCTAssertEqual(queued, [])
        XCTAssertNil(harness.store.findDirectory(segmentID: id))
    }

    /// Recorded is enough for the owner: it is never sent, and what couldn't be deleted now goes later.
    @MainActor
    func testADroppedStretchWhoseFilesCannotBeDeletedYetGoesLater() async throws {
        let harness = self.makeHarness()
        try await harness.transferEngine.start()
        let id = UUID()
        try self.writeMixedBundle(store: harness.store, segmentID: id, lifecycle: .failed)
        let item = try XCTUnwrap(harness.mobileSegmentUploader.onThisPhoneSnapshot(for: .audio).loadedItems.first)
        let commit = try XCTUnwrap(makeDropCommit(
            for: item,
            share: harness.shareHolder,
            transferEngine: harness.transferEngine,
            mobileSegmentUploader: harness.mobileSegmentUploader
        ))
        let parent = harness.store.segmentDirectoryURL(.failed, segmentID: id).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }

        let outcome = await commit()

        XCTAssertEqual(outcome, .removed)
        XCTAssertNotNil(harness.store.findDirectory(segmentID: id))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
        await harness.mobileSegmentUploader.resumeFromDisk()
        XCTAssertNil(harness.store.findDirectory(segmentID: id))
    }

    @MainActor
    func testScreencastRedactionPreservesRemainingFacetsAndTombstonesScreencastOnlyBundle() async throws {
        let harness = self.makeHarness()
        let mixedSegmentID = UUID()
        try self.writeMixedBundle(store: harness.store, segmentID: mixedSegmentID, lifecycle: .pending)

        await harness.mobileSegmentUploader.redactScreencastFacet(segmentID: mixedSegmentID)

        let mixedDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: mixedSegmentID)
        let mixedSnapshots = await harness.transferEngine.itemSnapshots(sourceKey: ObserverAudioTransferSource.mobileSegment)
        let mixedSnapshot = try XCTUnwrap(
            mixedSnapshots.first { $0.manifest.observerIngest?.segmentID == mixedSegmentID }
        )
        XCTAssertEqual(Set(mixedSnapshot.manifest.payloadParts.map(\.partID)), ["audio", "location"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mixedDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.screenURL(in: mixedDirectory).path))

        let screenOnlySegmentID = UUID()
        try self.writeScreencastBundle(store: harness.store, segmentID: screenOnlySegmentID, lifecycle: .pending)
        await harness.mobileSegmentUploader.redactScreencastFacet(segmentID: screenOnlySegmentID)

        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: screenOnlySegmentID).path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: harness.store.tombstoneDirectory(kind: "empty")
                .appendingPathComponent("\(screenOnlySegmentID.uuidString).json", isDirectory: false)
                .path
        ))
    }

    // AC8: Redact screencast with undecodable audio writes audio_undecodable_container tombstone
    @MainActor
    func testRedactScreencastFacetWithUndecodableAudioWritesAudioUndecodableTombstone() async throws {
        let diagnosticLog = DiagnosticLog()
        let harness = self.makeHarness(diagnosticLog: diagnosticLog)
        let segmentID = UUID()
        let startedAt = self.fixedNow
        let endedAt = startedAt.addingTimeInterval(60)
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: [.audio, .screencast],
            activeSourceSetVersion: 1
        )
        manifest.day = "20260628"
        manifest.segment = "090000_60"
        manifest.endedAt = endedAt
        manifest.durationS = 60
        manifest.upload = .pending
        let directory = try harness.store.createActive(manifest: manifest)
        try Data("screen".utf8).write(to: harness.store.screenURL(in: directory), options: .atomic)
        try harness.store.writeOutcome(
            MobileSegmentSourceResolution(
                state: .removed,
                reason: "audio_undecodable_container",
                stage: "AVFoundationErrorDomain -11829",
                lastAttemptAt: endedAt,
                mode: .meeting
            ),
            source: .audio,
            manifest: &manifest,
            in: directory,
            now: endedAt
        )
        manifest = try harness.store.readManifest(in: directory)
        try harness.store.writeOutcome(
            MobileSegmentSourceResolution(
                state: .finalizedArtifact,
                artifactFilename: "screen.mp4",
                bytes: harness.store.fileSize(at: harness.store.screenURL(in: directory)),
                startedAt: startedAt,
                endedAt: endedAt,
                durationS: 60
            ),
            source: .screencast,
            manifest: &manifest,
            in: directory,
            now: endedAt
        )
        _ = try harness.store.move(segmentID: segmentID, from: .active, to: .pending)

        await harness.mobileSegmentUploader.redactScreencastFacet(segmentID: segmentID)

        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: tombstoneURL))
        XCTAssertEqual(tombstone.reason, "audio_undecodable_container")

        let uploadEvents = diagnosticLog.filtered(by: [.upload])
        XCTAssertTrue(uploadEvents.contains(where: {
            $0.detail?.contains("audio_undecodable_container") == true &&
            $0.detail?.contains("AVFoundationErrorDomain") == true &&
            $0.detail?.contains("-11829") == true &&
            $0.detail?.contains(segmentID.uuidString) == true
        }))
    }

    // AC9: dropSegment with undecodable audio writes audio_undecodable_container tombstone and emits diagnostic [.audio]
    @MainActor
    func testDropSegmentWithUndecodableAudioWritesTombstoneAndEmitsDiagnostic() async throws {
        let diagnosticLog = DiagnosticLog()
        let harness = self.makeHarness(diagnosticLog: diagnosticLog)
        let segmentID = UUID()
        let startedAt = self.fixedNow
        let endedAt = startedAt.addingTimeInterval(60)
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: [.audio],
            activeSourceSetVersion: 1
        )
        manifest.day = "20260628"
        manifest.segment = "090000_60"
        manifest.endedAt = endedAt
        manifest.durationS = 60
        manifest.upload = .pending
        let directory = try harness.store.createActive(manifest: manifest)
        try harness.store.writeOutcome(
            MobileSegmentSourceResolution(
                state: .removed,
                reason: "audio_undecodable_container",
                stage: "AVFoundationErrorDomain -11829",
                lastAttemptAt: endedAt,
                mode: .meeting
            ),
            source: .audio,
            manifest: &manifest,
            in: directory,
            now: endedAt
        )
        _ = try harness.store.move(segmentID: segmentID, from: .active, to: .pending)

        harness.mobileSegmentUploader.dropSegment(segmentID: segmentID)

        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: tombstoneURL))
        XCTAssertEqual(tombstone.reason, "audio_undecodable_container")

        let uploadEvents = diagnosticLog.filtered(by: [.upload])
        XCTAssertTrue(uploadEvents.contains(where: {
            $0.detail?.contains("audio_undecodable_container") == true &&
            $0.detail?.contains("AVFoundationErrorDomain") == true &&
            $0.detail?.contains("-11829") == true &&
            $0.detail?.contains(segmentID.uuidString) == true
        }))
    }

    @MainActor
    func testFailedSegmentWithoutFailureSidecarPreventsCaughtUp() async throws {
        let harness = self.makeHarness()
        try await harness.transferEngine.start()
        self.addTeardownBlock { await harness.transferEngine.pause() }
        let waiting = WaitingSources(
            mobileSegment: harness.mobileSegmentHolder,
            watch: harness.watchHolder,
            share: harness.shareHolder,
            journalHasTakenIn: { true }
        )
        XCTAssertEqual(waiting.current.quiet, .caughtUp)

        let failedSegmentID = UUID()
        try self.writeMixedBundle(store: harness.store, segmentID: failedSegmentID, lifecycle: .failed)
        let failedDir = harness.store.segmentDirectoryURL(.failed, segmentID: failedSegmentID)
        try FileManager.default.removeItem(at: harness.store.failureURL(in: failedDir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.failureURL(in: failedDir).path))

        harness.mobileSegmentUploader.refreshCounts()
        XCTAssertEqual(harness.mobileSegmentUploader.finalizeFailedCount, 0)
        XCTAssertEqual(harness.mobileSegmentUploader.failedCount, 1)
        XCTAssertEqual(harness.mobileSegmentHolder.failedCount, 1)
        XCTAssertEqual(waiting.current.failed, 1)
        XCTAssertEqual(waiting.current.quiet, .nothingYet)
        XCTAssertFalse(waiting.current.canConfirmDelivery)

        try FileManager.default.removeItem(at: failedDir)
        harness.mobileSegmentUploader.refreshCounts()
        XCTAssertEqual(harness.mobileSegmentHolder.failedCount, 0)
        XCTAssertEqual(waiting.current.quiet, .caughtUp)
        XCTAssertTrue(waiting.current.canConfirmDelivery)
    }
}

@MainActor
private extension MobileSegmentOwnerSurfaceTests {
    struct Harness {
        let mobileSegmentUploader: MobileSegmentUploader
        let mobileSegmentHolder: MobileSegmentTransferHolder
        let store: MobileSegmentStore
        let shareHolder: ShareTransferHolder
        let transferEngine: TransferEngine
        let watchHolder: WatchUploaderHolder
        let clock: MockObserverClock
    }

    func makeHarness(fileSystem: (any TransferFileSystem)? = nil, diagnosticLog: DiagnosticLog? = nil) -> Harness {
        let store = MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment", isDirectory: true))
        let clock = MockObserverClock(now: self.fixedNow)
        let transferHarness = makeTransferCutoverHarness(
            rootURL: self.tempDirectory.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true),
            fileSystem: fileSystem
        )
        let mobileSegmentUploader = MobileSegmentUploader(
            transferEngine: transferHarness.engine,
            store: store,
            clock: clock,
            diagnosticLog: diagnosticLog
        )
        let mobileSegmentHolder = MobileSegmentTransferHolder(
            transferEngine: transferHarness.engine,
            mirror: transferHarness.mirror,
            uploader: mobileSegmentUploader
        )
        return Harness(
            mobileSegmentUploader: mobileSegmentUploader,
            mobileSegmentHolder: mobileSegmentHolder,
            store: store,
            shareHolder: ShareTransferHolder(
                transferEngine: transferHarness.engine,
                mirror: transferHarness.mirror,
                store: ShareImportStore(cacheRootURL: self.tempDirectory.appendingPathComponent("ImportQueue", isDirectory: true))
            ),
            transferEngine: transferHarness.engine,
            watchHolder: transferHarness.watch,
            clock: clock
        )
    }

    func mobileTransferManifest(itemID: UUID, segmentID: UUID, source: MobileSegmentSource) -> TransferManifest {
        self.mobileTransferManifest(itemID: itemID, segmentID: segmentID, sources: [source])
    }

    func mobileTransferManifest(itemID: UUID, segmentID: UUID, sources: [MobileSegmentSource]) -> TransferManifest {
        let startedAt = self.fixedNow
        let endedAt = startedAt.addingTimeInterval(60)
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: Set(sources),
            activeSourceSetVersion: 1
        )
        manifest.day = "20260628"
        manifest.segment = "090000_60"
        manifest.endedAt = endedAt
        manifest.durationS = 60
        manifest.upload = .pending
        return ObserverAudioTransferEnqueuer.makeMobileSegmentManifest(
            itemID: itemID,
            manifest: manifest,
            now: endedAt,
            sources: sources,
            payloadParts: sources.map { self.transferPart(for: $0) }
        )
    }

    func transferPart(for source: MobileSegmentSource) -> TransferPayloadPartDescriptor {
        switch source {
        case .audio:
            ObserverAudioTransferEnqueuer.audioPart()
        case .location:
            ObserverAudioTransferEnqueuer.locationPart()
        case .screencast:
            ObserverAudioTransferEnqueuer.screencastPart()
        }
    }

    func writeMixedBundle(store: MobileSegmentStore, segmentID: UUID, lifecycle: MobileSegmentLifecycle) throws {
        let startedAt = self.fixedNow
        let endedAt = startedAt.addingTimeInterval(60)
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: [.audio, .location, .screencast],
            activeSourceSetVersion: 1
        )
        manifest.day = "20260628"
        manifest.segment = "090000_60"
        manifest.endedAt = endedAt
        manifest.durationS = 60
        manifest.upload = lifecycle == .failed ? .failed : .pending
        let directory = try store.createActive(manifest: manifest)
        try Data("audio".utf8).write(to: store.audioURL(in: directory), options: .atomic)
        try Data(#"{"schema":"solstone.location.segment/1","fix_count":1}"#.utf8).write(to: store.locationURL(in: directory), options: .atomic)
        try Data("screen".utf8).write(to: store.screenURL(in: directory), options: .atomic)
        try store.writeOutcome(
            MobileSegmentSourceResolution(
                state: .finalizedArtifact,
                artifactFilename: "audio.m4a",
                bytes: store.fileSize(at: store.audioURL(in: directory)),
                startedAt: startedAt,
                endedAt: endedAt,
                durationS: 60,
                mode: .meeting
            ),
            source: .audio,
            manifest: &manifest,
            in: directory,
            now: endedAt
        )
        manifest = try store.readManifest(in: directory)
        try store.writeOutcome(
            MobileSegmentSourceResolution(
                state: .finalizedArtifact,
                artifactFilename: "location.jsonl",
                bytes: store.fileSize(at: store.locationURL(in: directory)),
                startedAt: startedAt,
                endedAt: endedAt,
                durationS: 60,
                fixCount: 1
            ),
            source: .location,
            manifest: &manifest,
            in: directory,
            now: endedAt
        )
        manifest = try store.readManifest(in: directory)
        try store.writeOutcome(
            MobileSegmentSourceResolution(
                state: .finalizedArtifact,
                artifactFilename: "screen.mp4",
                bytes: store.fileSize(at: store.screenURL(in: directory)),
                startedAt: startedAt,
                endedAt: endedAt,
                durationS: 60
            ),
            source: .screencast,
            manifest: &manifest,
            in: directory,
            now: endedAt
        )
        if lifecycle == .failed {
            try store.writeFailure(
                MobileSegmentFailureSidecar(
                    reason: "test failure",
                    httpStatus: nil,
                    transportError: nil,
                    attemptCount: 1,
                    stage: "source-finalize",
                    lastAttemptAt: endedAt
                ),
                in: directory
            )
        }
        _ = try store.move(segmentID: segmentID, from: .active, to: lifecycle)
    }

    func writeScreencastBundle(store: MobileSegmentStore, segmentID: UUID, lifecycle: MobileSegmentLifecycle) throws {
        let startedAt = self.fixedNow
        let endedAt = startedAt.addingTimeInterval(60)
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: [.screencast],
            activeSourceSetVersion: 1
        )
        manifest.day = "20260628"
        manifest.segment = "090000_60"
        manifest.endedAt = endedAt
        manifest.durationS = 60
        manifest.upload = lifecycle == .failed ? .failed : .pending
        let directory = try store.createActive(manifest: manifest)
        try Data("screen".utf8).write(to: store.screenURL(in: directory), options: .atomic)
        try store.writeOutcome(
            MobileSegmentSourceResolution(
                state: .finalizedArtifact,
                artifactFilename: "screen.mp4",
                bytes: store.fileSize(at: store.screenURL(in: directory)),
                startedAt: startedAt,
                endedAt: endedAt,
                durationS: 60
            ),
            source: .screencast,
            manifest: &manifest,
            in: directory,
            now: endedAt
        )
        _ = try store.move(segmentID: segmentID, from: .active, to: lifecycle)
    }

    func createPublicFinalizedLocationScreencastSegment(
        uploader: MobileSegmentUploader
    ) async throws -> UUID {
        let startedAt = self.fixedNow
        let endedAt = startedAt.addingTimeInterval(60)
        let segmentID = try uploader.openSegment(sources: [.location, .screencast], startedAt: startedAt, sourceSetVersion: 1)

        let fix = LocationFix(
            t: startedAt,
            lat: 0,
            lon: 0,
            hAcc: 1,
            alt: nil,
            vAcc: nil,
            speed: nil,
            course: nil,
            stationary: false
        )
        try uploader.recordLocationFinalized(
            segmentID: segmentID,
            batch: LocationSegmentBatch(
                tier: .balanced,
                accuracy: .full,
                segmentStart: startedAt,
                coveredSeconds: 60,
                fixes: [fix],
                visits: [],
                gap: false
            ),
            endedAt: endedAt,
            reason: nil
        )

        let screenURL = uploader.activeScreencastURL(segmentID: segmentID)
        try Data("fake-screen".utf8).write(to: screenURL, options: .atomic)
        try uploader.recordScreencastFinalized(
            segmentID: segmentID,
            artifactURL: screenURL,
            startedAt: startedAt,
            endedAt: endedAt,
            durationS: 60
        )

        await uploader.finalizeActiveSegment(segmentID: segmentID, endedAt: endedAt)
        return segmentID
    }

    func waitFor(_ label: String, timeout: Duration = .seconds(2), condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(label)")
    }
}

private extension OnThisPhoneSourceResult {
    var loadedItems: [OnThisPhoneItem] {
        if case .loaded(let items) = self {
            return items
        }
        return []
    }
}
