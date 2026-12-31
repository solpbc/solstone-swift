// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import Observation
import XCTest

nonisolated final class OnThisPhoneAggregatorTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneAggregatorTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        super.tearDown()
    }

    @MainActor
    func testAggregatorMergesSourcesNewestFirstWithCountsKindsAndPayloads() async throws {
        let queues = self.makeQueues()
        let audioSegmentID = UUID()
        let locationSegmentID = UUID()
        let audioID = "mobile-segment:\(audioSegmentID.uuidString):audio"
        let locationID = "mobile-segment:\(locationSegmentID.uuidString):location"
        let shareID = "share-delivered"

        try self.writeMobileSegment(
            root: queues.mobileSegmentRoot,
            lifecycle: .failed,
            segmentID: audioSegmentID,
            source: .audio,
            startedAt: Date(timeIntervalSince1970: 1_780_480_800),
            durationS: 42
        )
        try self.writeMobileSegment(
            root: queues.mobileSegmentRoot,
            lifecycle: .failed,
            segmentID: locationSegmentID,
            source: .location,
            startedAt: Date(timeIntervalSince1970: 1_780_480_700),
            durationS: 300,
            fixCount: 7
        )
        try self.writeShareLedger(
            root: queues.importRoot,
            itemID: shareID,
            deliveredAt: Date(timeIntervalSince1970: 1_780_473_600)
        )

        let snapshot = await OnThisPhoneSnapshotAggregator.snapshot(
            share: queues.shareHolder,
            mobileSegmentUploader: queues.mobileSegmentUploader,
            transferEngine: queues.transferEngine
        )

        XCTAssertEqual(snapshot.items.map(\.id), [audioID, locationID, shareID])
        XCTAssertEqual(try self.count(for: .audio, in: snapshot), 1)
        XCTAssertEqual(try self.count(for: .location, in: snapshot), 1)
        XCTAssertEqual(try self.count(for: .share, in: snapshot), 1)
        XCTAssertEqual(snapshot.items.map(\.sourceKind), [.audio, .location, .share])
        XCTAssertEqual(snapshot.items.first { $0.id == audioID }?.sendState, .savedOnThisPhone)
        XCTAssertEqual(snapshot.items.first { $0.id == locationID }?.sendState, .savedOnThisPhone)
        XCTAssertEqual(snapshot.items.first { $0.id == shareID }?.sendState, .inYourJournal)
        XCTAssertEqual(snapshot.items.first { $0.id == audioID }?.audioDurationS, 42)
        XCTAssertEqual(snapshot.items.first { $0.id == locationID }?.locationFixCount, 7)

        let emptyQueues = self.makeQueues(suffix: "empty")
        let empty = await OnThisPhoneSnapshotAggregator.snapshot(
            share: emptyQueues.shareHolder,
            mobileSegmentUploader: emptyQueues.mobileSegmentUploader,
            transferEngine: emptyQueues.transferEngine
        )
        XCTAssertEqual(empty.items, [])
        XCTAssertEqual(try self.count(for: .audio, in: empty), 0)
        XCTAssertEqual(try self.count(for: .location, in: empty), 0)
        XCTAssertEqual(try self.count(for: .share, in: empty), 0)
    }

    @MainActor
    func testAggregatorKeepsHealthySourcesWhenShareStoreFails() async throws {
        let queues = self.makeQueues()
        let audioSegmentID = UUID()
        let locationSegmentID = UUID()
        let audioID = "mobile-segment:\(audioSegmentID.uuidString):audio"
        let locationID = "mobile-segment:\(locationSegmentID.uuidString):location"
        try self.writeMobileSegment(
            root: queues.mobileSegmentRoot,
            lifecycle: .failed,
            segmentID: audioSegmentID,
            source: .audio,
            startedAt: Date(timeIntervalSince1970: 1_780_480_800),
            durationS: 12
        )
        try self.writeMobileSegment(
            root: queues.mobileSegmentRoot,
            lifecycle: .failed,
            segmentID: locationSegmentID,
            source: .location,
            startedAt: Date(timeIntervalSince1970: 1_780_480_700),
            durationS: 300,
            fixCount: 3
        )
        try Data("{".utf8).write(to: queues.importRoot.appendingPathComponent("ledger.json"), options: .atomic)

        let snapshot = await OnThisPhoneSnapshotAggregator.snapshot(
            share: queues.shareHolder,
            mobileSegmentUploader: queues.mobileSegmentUploader,
            transferEngine: queues.transferEngine
        )

        XCTAssertEqual(snapshot.items.map(\.id), [audioID, locationID])
        XCTAssertTrue(try self.isFailed(.share, in: snapshot))
        XCTAssertEqual(try self.count(for: .audio, in: snapshot), 1)
        XCTAssertEqual(try self.count(for: .location, in: snapshot), 1)
    }

    @MainActor
    func testAggregatorIncludesWatchAudioWithDistinctNamespace() async throws {
        let queues = self.makeQueues()
        let mobileSegmentID = UUID()
        let watchSessionID = UUID()
        let watchChunkID = "watch-chunk"
        let observerID = "mobile-segment:\(mobileSegmentID.uuidString):audio"

        try self.writeMobileSegment(
            root: queues.mobileSegmentRoot,
            lifecycle: .failed,
            segmentID: mobileSegmentID,
            source: .audio,
            startedAt: Date(timeIntervalSince1970: 1_780_480_800),
            durationS: 42
        )
        let watchItemID = try await self.enqueueWatchChunk(
            queues: queues,
            sessionID: watchSessionID,
            chunkID: watchChunkID,
            startedAt: Date(timeIntervalSince1970: 1_780_480_900),
            durationS: 12
        )
        let watchID = OnThisPhoneItemID.transferIDString(itemID: watchItemID, source: .watch)

        let snapshot = await OnThisPhoneSnapshotAggregator.snapshot(
            share: queues.shareHolder,
            mobileSegmentUploader: queues.mobileSegmentUploader,
            transferEngine: queues.transferEngine
        )

        XCTAssertEqual(snapshot.items.map(\.id), [watchID, observerID])
        XCTAssertEqual(try self.count(for: .audio, in: snapshot), 2)
        XCTAssertNil(snapshot.items.first { $0.id == observerID }?.sourceLabel)
        XCTAssertEqual(snapshot.items.first { $0.id == watchID }?.sourceLabel, SourceVocabulary.onThisPhoneWatchAudioSourceLabel)
    }

    #if DEBUG
    @MainActor
    func testLargeBacklogSeedSurfacesMobileAndWatchRowsWithLabels() async throws {
        let queues = self.makeQueues(suffix: "large")
        let requestedCount = 7
        let mobileCount = (requestedCount + 1) / 2
        let watchCount = requestedCount / 2
        let baseDate = Date(timeIntervalSince1970: 1_780_500_000)
        for index in 0..<mobileCount {
            _ = try await queues.transferEngine.enqueue(
                manifest: self.mobileAudioManifest(
                    itemID: UUID(uuidString: String(format: "30000000-0000-0000-0000-%012d", index))!,
                    segmentID: UUID(uuidString: String(format: "40000000-0000-0000-0000-%012d", index))!,
                    startedAt: baseDate.addingTimeInterval(Double(index)),
                    durationS: TimeInterval(30 + (index % 90))
                ),
                payloads: ["audio": Data("mobile-audio-\(index)".utf8)]
            )
        }
        for index in 0..<watchCount {
            _ = try await self.enqueueWatchChunk(
                queues: queues,
                sessionID: UUID(uuidString: String(format: "20000000-0000-0000-0000-%012d", index))!,
                chunkID: String(format: "ui-test-large-backlog-watch-%04d", index),
                startedAt: baseDate.addingTimeInterval(Double(mobileCount + index)),
                durationS: TimeInterval(30 + ((mobileCount + index) % 90))
            )
        }

        let snapshot = await OnThisPhoneSnapshotAggregator.snapshot(
            share: queues.shareHolder,
            mobileSegmentUploader: queues.mobileSegmentUploader,
            transferEngine: queues.transferEngine
        )
        let mobileItems = snapshot.items.filter { $0.id.hasPrefix("transfer:mobile-segment:") && $0.sourceKind == .audio }
        let watchItems = snapshot.items.filter { $0.id.hasPrefix("transfer:watch:") }

        XCTAssertEqual(snapshot.items.count, requestedCount)
        XCTAssertEqual(mobileItems.count, mobileCount)
        XCTAssertEqual(watchItems.count, watchCount)
        XCTAssertTrue(mobileItems.allSatisfy { $0.sourceLabel == nil })
        XCTAssertTrue(watchItems.allSatisfy { $0.sourceLabel == SourceVocabulary.onThisPhoneWatchAudioSourceLabel })
    }
    #endif

    @MainActor
    func testPureSnapshotKeepsGapCountDistinctFromLoadedZero() throws {
        let snapshot = OnThisPhoneSnapshotAggregator.snapshot(sources: [
            OnThisPhoneSourceSnapshot(sourceKind: .audio, result: .failed),
            OnThisPhoneSourceSnapshot(sourceKind: .location, result: .loaded(items: [])),
            OnThisPhoneSourceSnapshot(sourceKind: .share, result: .loaded(items: [])),
        ])

        let audio = try self.result(for: .audio, in: snapshot)
        let location = try self.result(for: .location, in: snapshot)
        XCTAssertNil(audio.count)
        XCTAssertEqual(location.count, 0)
        XCTAssertEqual(snapshot.sendStateSummary, [])
    }

    @MainActor
    func testSendStateSummaryCountsSuppressesZeroAndUsesFixedOrder() {
        let saved1 = Self.item(
            id: "saved-1",
            sourceKind: .audio,
            itemTime: Date(timeIntervalSince1970: 40),
            sendState: .savedOnThisPhone
        )
        let needsAttention = Self.item(
            id: "attention",
            sourceKind: .location,
            itemTime: Date(timeIntervalSince1970: 30),
            sendState: .needsAttention
        )
        let sending = Self.item(
            id: "sending",
            sourceKind: .share,
            itemTime: Date(timeIntervalSince1970: 20),
            sendState: .sending
        )
        let saved2 = Self.item(
            id: "saved-2",
            sourceKind: .share,
            itemTime: Date(timeIntervalSince1970: 10),
            sendState: .savedOnThisPhone
        )

        let snapshot = OnThisPhoneSnapshotAggregator.snapshot(sources: [
            OnThisPhoneSourceSnapshot(sourceKind: .audio, result: .loaded(items: [saved1])),
            OnThisPhoneSourceSnapshot(sourceKind: .location, result: .failed),
            OnThisPhoneSourceSnapshot(sourceKind: .share, result: .loaded(items: [needsAttention, sending, saved2])),
        ])

        XCTAssertEqual(snapshot.sendStateSummary.map(\.sendState), [
            .savedOnThisPhone,
            .sending,
            .needsAttention,
        ])
        XCTAssertEqual(snapshot.sendStateSummary.map(\.count), [2, 1, 1])
        XCTAssertEqual(snapshot.sendStateSummary.map(\.id), [
            "savedOnThisPhone",
            "sending",
            "needsAttention",
        ])
    }

    @MainActor
    func testFilteringOutPendingRemovesItemsSourcesAndUpdatesSummary() throws {
        let audio = Self.item(
            id: "audio:00000000-0000-0000-0000-000000000001:chunk",
            sourceKind: .audio,
            itemTime: Date(timeIntervalSince1970: 40),
            sendState: .savedOnThisPhone
        )
        let location = Self.item(
            id: "mobile-segment:00000000-0000-0000-0000-000000000002:location",
            sourceKind: .location,
            itemTime: Date(timeIntervalSince1970: 30),
            sendState: .needsAttention
        )
        let share = Self.item(
            id: "11111111-1111-1111-1111-111111111111",
            sourceKind: .share,
            itemTime: Date(timeIntervalSince1970: 20),
            sendState: .sending
        )

        let sources = [
            OnThisPhoneSourceSnapshot(sourceKind: .audio, result: .loaded(items: [audio])),
            OnThisPhoneSourceSnapshot(sourceKind: .location, result: .loaded(items: [location])),
            OnThisPhoneSourceSnapshot(sourceKind: .share, result: .loaded(items: [share])),
        ]
        let snapshot = OnThisPhoneAggregateSnapshot(
            sources: sources,
            items: [share, location, audio]
        )

        let filtered = snapshot.filteringOutPending([try XCTUnwrap(location.dropID)])

        XCTAssertEqual(filtered.items.map(\.id), [share.id, audio.id])
        XCTAssertEqual(try self.count(for: .audio, in: filtered), 1)
        XCTAssertEqual(try self.count(for: .location, in: filtered), 0)
        XCTAssertEqual(try self.count(for: .share, in: filtered), 1)
        XCTAssertEqual(filtered.sendStateSummary.map(\.sendState), [.savedOnThisPhone, .sending])
        XCTAssertEqual(filtered.sendStateSummary.map(\.count), [1, 1])
    }

    @MainActor
    func testFilteringOutPendingUnknownIDIsNoOp() {
        let audio = Self.item(
            id: "audio:00000000-0000-0000-0000-000000000001:chunk",
            sourceKind: .audio,
            itemTime: Date(timeIntervalSince1970: 40)
        )
        let snapshot = OnThisPhoneSnapshotAggregator.snapshot(sources: [
            OnThisPhoneSourceSnapshot(sourceKind: .audio, result: .loaded(items: [audio])),
            OnThisPhoneSourceSnapshot(sourceKind: .location, result: .failed),
            OnThisPhoneSourceSnapshot(sourceKind: .share, result: .loaded(items: [])),
        ])

        XCTAssertEqual(snapshot.filteringOutPending([UUID()]), snapshot)
    }

    @MainActor
    func testPureSnapshotPartialFailureMergesLoadedItems() {
        let audio = Self.item(id: "audio", sourceKind: .audio, itemTime: Date(timeIntervalSince1970: 30))
        let share = Self.item(id: "share", sourceKind: .share, itemTime: Date(timeIntervalSince1970: 20))

        let snapshot = OnThisPhoneSnapshotAggregator.snapshot(sources: [
            OnThisPhoneSourceSnapshot(sourceKind: .audio, result: .loaded(items: [audio])),
            OnThisPhoneSourceSnapshot(sourceKind: .location, result: .failed),
            OnThisPhoneSourceSnapshot(sourceKind: .share, result: .loaded(items: [share])),
        ])

        XCTAssertEqual(snapshot.items.map(\.id), ["audio", "share"])
    }

    @MainActor
    func testAgedBacklogThresholdRequiresCountAndAge() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(OnThisPhoneBacklogNudge.shouldShow(
            items: Self.items(count: 50, oldest: now.addingTimeInterval(-8 * 24 * 60 * 60)),
            now: now
        ))
        XCTAssertFalse(OnThisPhoneBacklogNudge.shouldShow(
            items: Self.items(count: 51, oldest: now.addingTimeInterval(-6 * 24 * 60 * 60)),
            now: now
        ))
        XCTAssertTrue(OnThisPhoneBacklogNudge.shouldShow(
            items: Self.items(count: 51, oldest: now.addingTimeInterval(-8 * 24 * 60 * 60)),
            now: now
        ))
    }

    func testLocationRowPayloadUsesObservationNoun() {
        let itemTime = Date(timeIntervalSince1970: 1_780_480_800)
        let singular = Self.item(
            id: "location:one",
            sourceKind: .location,
            itemTime: itemTime,
            locationFixCount: 1
        )
        let plural = Self.item(
            id: "location:two",
            sourceKind: .location,
            itemTime: itemTime,
            locationFixCount: 2
        )

        XCTAssertTrue(singular.rowPayloadText.hasPrefix("1 memory · "))
        XCTAssertTrue(plural.rowPayloadText.hasPrefix("2 memories · "))
        XCTAssertTrue(singular.voiceOverText.contains("1 memory"))
        XCTAssertTrue(plural.voiceOverText.contains("2 memories"))
        XCTAssertFalse(singular.rowPayloadText.contains("place"))
        XCTAssertFalse(plural.rowPayloadText.contains("place"))
    }

    func testRowDescriptorAndTimestampText() {
        let itemTime = Date(timeIntervalSince1970: 1_780_480_800)
        let deliveredAt = Date(timeIntervalSince1970: 1_780_481_200)
        let audio = Self.item(
            id: "audio.m4a",
            sourceKind: .audio,
            itemTime: itemTime,
            audioDurationS: 75
        )
        let failedAudio = Self.item(
            id: "audio-failed.m4a",
            sourceKind: .audio,
            itemTime: itemTime,
            sendState: .needsAttention,
            audioDurationS: 75,
            retryAvailable: true
        )
        let location = Self.item(
            id: "location",
            sourceKind: .location,
            itemTime: itemTime,
            locationFixCount: 2
        )
        let share = Self.item(
            id: "share.pdf",
            sourceKind: .share,
            itemTime: itemTime
        )
        let deliveredOnly = Self.item(
            id: "delivered.pdf",
            sourceKind: .share,
            itemTime: nil,
            deliveredAt: deliveredAt
        )
        let nilTime = Self.item(
            id: "nil-time",
            sourceKind: .share,
            itemTime: nil
        )

        XCTAssertEqual(audio.rowDescriptorText, "1m 15s")
        XCTAssertEqual(failedAudio.rowDescriptorText, "1m 15s · \(SourceVocabulary.onThisPhoneFailureRowHint)")
        XCTAssertEqual(location.rowDescriptorText, "2 memories")
        XCTAssertEqual(share.rowDescriptorText, "share.pdf")
        XCTAssertEqual(audio.rowTimestampText, itemTime.formatted(date: .omitted, time: .shortened))
        XCTAssertEqual(deliveredOnly.rowTimestampText, deliveredAt.formatted(date: .omitted, time: .shortened))
        XCTAssertEqual(nilTime.rowTimestampText, "")
    }

    func testDropDescriptorForParseableItems() throws {
        let sessionID = UUID()
        let audioDuration: Double = 75
        let audioDurationText = try XCTUnwrap(OnThisPhoneItem.formattedDuration(audioDuration))
        let audio = Self.item(
            id: "mobile-segment:\(sessionID.uuidString):audio",
            sourceKind: .audio,
            itemTime: Date(timeIntervalSince1970: 1_780_480_800),
            audioDurationS: audioDuration
        )
        let locationSegmentID = UUID()
        let location = Self.item(
            id: "mobile-segment:\(locationSegmentID.uuidString):location",
            sourceKind: .location,
            itemTime: Date(timeIntervalSince1970: 1_780_480_800),
            locationFixCount: 2
        )
        let shareID = UUID()
        let share = Self.item(
            id: shareID.uuidString,
            sourceKind: .share,
            itemTime: Date(timeIntervalSince1970: 1_780_480_800)
        )

        XCTAssertEqual(audio.dropDescriptor(kinds: [.audio]), SourceVocabulary.onThisPhoneDropAudioDescriptor(duration: audioDurationText))
        XCTAssertEqual(location.dropDescriptor(kinds: [.location]), SourceVocabulary.onThisPhoneDropLocationDescriptor(count: 2))
        XCTAssertEqual(share.dropDescriptor(kinds: [.share]), share.filename)
    }

    /// One stretch is dropped whole, whichever of its rows the owner picked, and moves into the queue under other row ids.
    @MainActor
    func testADropNamesEveryKindThatGoesWithIt() throws {
        let stretch = UUID()
        let time = Date(timeIntervalSince1970: 1_780_480_800)
        let audio = Self.item(id: "mobile-segment:\(stretch.uuidString):audio", sourceKind: .audio, itemTime: time)
        let location = Self.item(
            id: OnThisPhoneItemID.mobileSegmentTransferIDString(itemID: stretch, facet: .location), sourceKind: .location, itemTime: time
        )
        let screen = Self.item(id: "mobile-segment:\(stretch.uuidString):screencast", sourceKind: .screencast, itemTime: time)
        let alone = Self.item(id: "mobile-segment:\(UUID().uuidString):audio", sourceKind: .audio, itemTime: time)
        let share = Self.item(id: UUID().uuidString, sourceKind: .share, itemTime: time)
        let items = [audio, location, screen, alone, share]

        for row in [audio, location, screen] {
            XCTAssertEqual(row.dropKinds(among: items), [.audio, .location, .screencast])
        }
        XCTAssertEqual(alone.dropKinds(among: items), [.audio])
        XCTAssertEqual(share.dropKinds(among: items), [.share])

        let all = audio.dropDescriptor(kinds: [.audio, .location, .screencast])
        XCTAssertTrue(all.contains(SourceVocabulary.onThisPhoneDropKinds([.audio, .location, .screencast])))
        XCTAssertTrue(all.contains(audio.rowTimestampText))
        let plain = SourceVocabulary.onThisPhoneDropConfirmMessage(sendState: .savedOnThisPhone)
        XCTAssertEqual(SourceVocabulary.onThisPhoneDropConfirmMessage(sendState: .savedOnThisPhone, others: []), plain)
        let asked = SourceVocabulary.onThisPhoneDropConfirmMessage(sendState: .savedOnThisPhone, others: [.location, .screencast])
        XCTAssertTrue(asked.hasPrefix(plain))
        XCTAssertTrue(asked.contains(SourceVocabulary.onThisPhoneDropKinds([.location, .screencast])))
    }

    func testDropDescriptorUsesParseFailureFallbacks() throws {
        let audio = Self.item(
            id: "audio:not-a-uuid:chunk",
            sourceKind: .audio,
            itemTime: Date(timeIntervalSince1970: 1_780_480_800)
        )
        let location = Self.item(
            id: "20260603-110000_300",
            sourceKind: .location,
            itemTime: Date(timeIntervalSince1970: 1_780_480_800)
        )
        let share = Self.item(
            id: "location:20260603-110000_300",
            sourceKind: .share,
            itemTime: Date(timeIntervalSince1970: 1_780_480_800)
        )

        // The file names are the app's own, so the owner has never seen them.
        XCTAssertFalse(audio.dropDescriptor(kinds: [.audio]).contains(try XCTUnwrap(audio.filename)))
        XCTAssertTrue(audio.dropDescriptor(kinds: [.audio]).contains(audio.rowTimestampText))
        XCTAssertFalse(location.dropDescriptor(kinds: [.location]).contains(try XCTUnwrap(location.filename)))
        XCTAssertTrue(location.dropDescriptor(kinds: [.location]).contains(location.rowTimestampText))
        XCTAssertEqual(share.dropDescriptor(kinds: [.share]), share.filename)
    }

    func testOnThisPhoneItemIDParsing() throws {
        let sessionID = UUID()
        let shareID = UUID()
        let segmentID = UUID()

        XCTAssertNil(OnThisPhoneItemID(sourceKind: .audio, id: "audio:\(sessionID.uuidString):chunk:with:colons"))
        XCTAssertNil(OnThisPhoneItemID(sourceKind: .audio, id: "watch:\(sessionID.uuidString):chunk"))
        XCTAssertEqual(
            OnThisPhoneItemID(sourceKind: .audio, id: "transfer:watch:\(sessionID.uuidString)"),
            .transfer(itemID: sessionID, source: .watch)
        )
        XCTAssertEqual(
            OnThisPhoneItemID(
                sourceKind: .screencast,
                id: OnThisPhoneItemID.mobileSegmentTransferIDString(itemID: sessionID, facet: .screencast)
            ),
            .mobileSegmentTransfer(itemID: sessionID, facet: .screencast)
        )
        XCTAssertEqual(
            OnThisPhoneItemID(sourceKind: .location, id: "mobile-segment:\(segmentID.uuidString):location"),
            .mobileSegment(segmentID: segmentID, facet: .location)
        )
        XCTAssertEqual(
            OnThisPhoneItemID(sourceKind: .share, id: shareID.uuidString),
            .share(shareID)
        )
        XCTAssertNil(OnThisPhoneItemID(sourceKind: .audio, id: "audio:not-a-uuid:chunk"))
        XCTAssertNil(OnThisPhoneItemID(sourceKind: .audio, id: "watch:not-a-uuid:chunk"))
        XCTAssertNil(OnThisPhoneItemID(sourceKind: .location, id: "location:20260603-110000_300"))
        XCTAssertNil(OnThisPhoneItemID(sourceKind: .location, id: "20260603-110000_300"))
        XCTAssertNil(OnThisPhoneItemID(sourceKind: .share, id: "location:20260603-110000_300"))
    }

    @MainActor
    func testWatchUploaderHolderCountProxiesObserveUploaderCounts() async {
        let queues = self.makeQueues()
        let holder = queues.watchHolder
        let pendingChanged = self.expectation(description: "pending count changed")
        let failedChanged = self.expectation(description: "failed count changed")

        withObservationTracking {
            _ = holder.pendingCount
        } onChange: {
            pendingChanged.fulfill()
        }
        withObservationTracking {
            _ = holder.failedCount
        } onChange: {
            failedChanged.fulfill()
        }

        queues.transferMirror.apply(snapshot: TransferStatusSnapshot(
            counters: TransferCounters(
                queuedCount: 1,
                attentionCount: 2,
                inFlightCount: 0,
                deliveredCount: 0,
                droppedCount: 0
            ),
            paused: false,
            policyPaused: false,
            backoffPendingCount: 0,
            soonestNextAttemptAt: nil,
            endpointHeld: false,
            lastEventSummary: nil,
            lastUpdatedAt: Date(),
            sources: [
                ObserverAudioTransferSource.watch: TransferSourceStatusSnapshot(
                    queuedCount: 1,
                    attentionCount: 2,
                    inFlightCount: 0,
                    deliveredCount: 0,
                    droppedCount: 0,
                    lastDeliveredAt: nil,
                    lastErrorDetail: nil,
                    recentErrorCount: 0,
                    bytesPerSecond: 0
                ),
            ],
            aggregateBytesPerSecond: 0
        ))

        await fulfillment(of: [pendingChanged, failedChanged], timeout: 1)
    }
}

private extension OnThisPhoneAggregatorTests {
    struct Queues {
        let importRoot: URL
        let mobileSegmentRoot: URL
        let watchRoot: URL
        let shareHolder: ShareTransferHolder
        let mobileSegmentUploader: MobileSegmentUploader
        let transferEngine: TransferEngine
        let transferEnqueuer: ObserverAudioTransferEnqueuer
        let transferMirror: TransferStatusMirror
        let watchHolder: WatchUploaderHolder
    }

    @MainActor
    func makeQueues(suffix: String = "main") -> Queues {
        let importRoot = self.tempDirectory.appendingPathComponent("\(suffix)-import", isDirectory: true)
        let mobileSegmentRoot = self.tempDirectory.appendingPathComponent("\(suffix)-mobile-segment", isDirectory: true)
        let watchRoot = self.tempDirectory.appendingPathComponent("\(suffix)-watch", isDirectory: true)
        let transferHarness = makeTransferCutoverHarness(
            rootURL: self.tempDirectory.appendingPathComponent("\(suffix)-transfer", isDirectory: true)
        )
        let shareImportStore = ShareImportStore(cacheRootURL: importRoot)
        return Queues(
            importRoot: importRoot,
            mobileSegmentRoot: mobileSegmentRoot,
            watchRoot: watchRoot,
            shareHolder: ShareTransferHolder(
                transferEngine: transferHarness.engine,
                mirror: transferHarness.mirror,
                store: shareImportStore
            ),
            mobileSegmentUploader: MobileSegmentUploader(
                transferEngine: transferHarness.engine,
                store: MobileSegmentStore(rootURL: mobileSegmentRoot),
                clock: MockObserverClock()
            ),
            transferEngine: transferHarness.engine,
            transferEnqueuer: transferHarness.enqueuer,
            transferMirror: transferHarness.mirror,
            watchHolder: transferHarness.watch
        )
    }

    @MainActor
    func enqueueWatchChunk(
        queues: Queues,
        sessionID: UUID,
        chunkID: String,
        startedAt: Date,
        durationS: TimeInterval
    ) async throws -> UUID {
        let audioURL = queues.watchRoot.appendingPathComponent("\(chunkID).m4a", isDirectory: false)
        try FileManager.default.createDirectory(at: queues.watchRoot, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: audioURL)
        let sidecar = ChunkSidecar(
            segment: "120000_300",
            day: "20260603",
            chunkIndex: 0,
            startedAt: startedAt,
            durationS: durationS,
            sessionID: sessionID,
            mode: .meeting,
            locationJSONL: nil
        )
        return try await queues.transferEnqueuer.enqueueWatchChunkMovingFiles(
            audioURL: audioURL,
            locationURL: nil,
            sidecar: sidecar
        )
    }

    func mobileAudioManifest(
        itemID: UUID,
        segmentID: UUID,
        startedAt: Date,
        durationS: TimeInterval
    ) -> TransferManifest {
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: [.audio],
            activeSourceSetVersion: 0
        )
        manifest.day = "20260603"
        manifest.segment = "120000_\(Int(durationS))"
        manifest.endedAt = startedAt.addingTimeInterval(durationS)
        manifest.durationS = durationS
        manifest.audio = MobileSegmentSourceResolution(
            state: .finalizedArtifact,
            artifactFilename: "audio.m4a",
            bytes: Int64(Data("audio".utf8).count),
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(durationS),
            durationS: durationS,
            mode: .meeting
        )
        return ObserverAudioTransferEnqueuer.makeMobileSegmentManifest(
            itemID: itemID,
            manifest: manifest,
            now: startedAt,
            sources: [.audio],
            payloadParts: [ObserverAudioTransferEnqueuer.audioPart()]
        )
    }

    @MainActor
    func writeObserverChunk(
        root: URL,
        sessionID: UUID,
        chunkID: String,
        status: String,
        startedAt: Date,
        durationS: TimeInterval
    ) throws {
        let directory = root
            .appendingPathComponent(sessionID.uuidString, isDirectory: true)
            .appendingPathComponent(status, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: directory.appendingPathComponent("\(chunkID).m4a"))
        let sidecar = ChunkSidecar(
            segment: "120000_300",
            day: "20260603",
            chunkIndex: 0,
            startedAt: startedAt,
            durationS: durationS,
            sessionID: sessionID,
            mode: .meeting,
            locationJSONL: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(sidecar).write(to: directory.appendingPathComponent("\(chunkID).json"))
    }

    @MainActor
    func writeMobileSegment(
        root: URL,
        lifecycle: MobileSegmentLifecycle,
        segmentID: UUID,
        source: MobileSegmentSource,
        startedAt: Date,
        durationS: TimeInterval,
        fixCount: Int? = nil
    ) throws {
        let store = MobileSegmentStore(rootURL: root)
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: Set([source]),
            activeSourceSetVersion: 0
        )
        manifest.day = "20260603"
        manifest.segment = "120000_\(Int(durationS))"
        manifest.endedAt = startedAt.addingTimeInterval(durationS)
        manifest.durationS = durationS
        manifest.upload = lifecycle == .failed ? .failed : .pending
        let directory = try store.createActive(manifest: manifest)

        switch source {
        case .audio:
            let audioURL = store.audioURL(in: directory)
            try Data("audio".utf8).write(to: audioURL, options: .atomic)
            let resolution = MobileSegmentSourceResolution(
                state: .finalizedArtifact,
                artifactFilename: audioURL.lastPathComponent,
                bytes: store.fileSize(at: audioURL),
                startedAt: startedAt,
                endedAt: startedAt.addingTimeInterval(durationS),
                durationS: durationS,
                mode: .meeting
            )
            try store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: startedAt)
        case .location:
            let locationURL = store.locationURL(in: directory)
            let data = Data(
                #"{"accuracy":"full","fix_count":\#(fixCount ?? 0),"gap":false,"kind":"location","platform":"ios","schema":"solstone.location.segment/1","source":"location","tier":"balanced"}"#
                    .utf8
            ) + Data([0x0A])
            try data.write(to: locationURL, options: .atomic)
            let resolution = MobileSegmentSourceResolution(
                state: .finalizedArtifact,
                artifactFilename: locationURL.lastPathComponent,
                bytes: store.fileSize(at: locationURL),
                startedAt: startedAt,
                endedAt: startedAt.addingTimeInterval(durationS),
                durationS: durationS,
                fixCount: fixCount
            )
            try store.writeOutcome(resolution, source: .location, manifest: &manifest, in: directory, now: startedAt)
        case .screencast:
            let screenURL = store.screenURL(in: directory)
            try Data("screen".utf8).write(to: screenURL, options: .atomic)
            let resolution = MobileSegmentSourceResolution(
                state: .finalizedArtifact,
                artifactFilename: screenURL.lastPathComponent,
                bytes: store.fileSize(at: screenURL),
                startedAt: startedAt,
                endedAt: startedAt.addingTimeInterval(durationS),
                durationS: durationS
            )
            try store.writeOutcome(resolution, source: .screencast, manifest: &manifest, in: directory, now: startedAt)
        }

        if lifecycle == .failed {
            try store.writeFailure(
                MobileSegmentFailureSidecar(
                    reason: "test failure",
                    httpStatus: nil,
                    transportError: nil,
                    attemptCount: 1,
                    stage: "reconcile",
                    lastAttemptAt: startedAt
                ),
                in: directory
            )
        }
        _ = try store.move(segmentID: segmentID, from: .active, to: lifecycle)
    }

    func writeShareLedger(root: URL, itemID: String, deliveredAt: Date) throws {
        let ledger = [
            itemID: ShareLedgerFixture(
                itemID: itemID,
                basis: "sent",
                contentType: "application/pdf",
                targetJournal: "home",
                serverPath: "/imports/share",
                serverTimestamp: "2026-06-03T12:00:00Z",
                deliveredAt: deliveredAt,
                filename: "share.pdf",
                originApp: nil,
                itemTime: nil
            ),
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(ledger).write(to: root.appendingPathComponent("ledger.json"), options: .atomic)
    }

    func count(for sourceKind: OnThisPhoneSourceKind, in snapshot: OnThisPhoneAggregateSnapshot) throws -> Int {
        let result = try self.result(for: sourceKind, in: snapshot)
        guard case .loaded(let items) = result else {
            XCTFail("Expected loaded source")
            return 0
        }
        return items.count
    }

    func isFailed(_ sourceKind: OnThisPhoneSourceKind, in snapshot: OnThisPhoneAggregateSnapshot) throws -> Bool {
        let result = try self.result(for: sourceKind, in: snapshot)
        guard case .failed = result else { return false }
        return true
    }

    func result(for sourceKind: OnThisPhoneSourceKind, in snapshot: OnThisPhoneAggregateSnapshot) throws -> OnThisPhoneSourceResult {
        try XCTUnwrap(snapshot.sources.first { $0.sourceKind == sourceKind }?.result)
    }

    static func items(count: Int, oldest: Date) -> [OnThisPhoneItem] {
        (0..<count).map { index in
            Self.item(
                id: "item-\(index)",
                sourceKind: .share,
                itemTime: index == 0 ? oldest : Date(timeIntervalSince1970: oldest.timeIntervalSince1970 + Double(index + 1))
            )
        }
    }

    static func item(
        id: String,
        sourceKind: OnThisPhoneSourceKind,
        itemTime: Date?,
        sendState: OnThisPhoneSendState = .savedOnThisPhone,
        deliveredAt: Date? = nil,
        audioDurationS: Double? = nil,
        locationFixCount: Int? = nil,
        failureReason: String? = nil,
        failureAttemptCount: Int? = nil,
        sourceLabel: String? = nil,
        retryAvailable: Bool = false
    ) -> OnThisPhoneItem {
        OnThisPhoneItem(
            id: id,
            sourceKind: sourceKind,
            sendState: sendState,
            contentType: "application/octet-stream",
            filename: id,
            bytes: nil,
            originApp: nil,
            basis: nil,
            itemTime: itemTime,
            targetJournal: nil,
            stream: nil,
            day: nil,
            segment: nil,
            deliveredAt: deliveredAt,
            rawFileURL: nil,
            audioDurationS: audioDurationS,
            locationFixCount: locationFixCount,
            failureReason: failureReason,
            failureAttemptCount: failureAttemptCount,
            sourceLabel: sourceLabel,
            retryAvailable: retryAvailable
        )
    }
}

private struct ShareLedgerFixture: Codable {
    let itemID: String
    let basis: String
    let contentType: String
    let targetJournal: String
    let serverPath: String?
    let serverTimestamp: String?
    let deliveredAt: Date
    let filename: String?
    let originApp: String?
    let itemTime: String?

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case basis
        case contentType = "content_type"
        case targetJournal = "target_journal"
        case serverPath = "server_path"
        case serverTimestamp = "server_timestamp"
        case deliveredAt = "delivered_at"
        case filename
        case originApp = "origin_app"
        case itemTime = "item_time"
    }
}
