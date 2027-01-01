// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import Observation
import os
import XCTest

@MainActor
final class DayHomeBacklogTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUp() {
        super.setUp()
        self.temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DayHomeBacklogTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.temporaryDirectory)
        self.temporaryDirectory = nil
        super.tearDown()
    }

    func testWaitingAcrossLaunchAndSourceChanges() async throws {
        TransferURLProtocol.reset()
        TransferURLProtocol.handler = { request, _ in
            (transferTestResponse(for: request, statusCode: 404), Data("mobile failure".utf8))
        }
        defer { TransferURLProtocol.reset() }

        let harness = makeTransferCutoverHarness(
            rootURL: self.temporaryDirectory.appendingPathComponent("transfer", isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: TransferEndpointResolverStub(
                .available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))
            ),
            maxConcurrent: 1
        )
        let mobileUploader = MobileSegmentUploader(
            transferEngine: harness.engine,
            store: MobileSegmentStore(rootURL: self.temporaryDirectory.appendingPathComponent("mobile", isDirectory: true)),
            clock: MockObserverClock()
        )
        let mobileHolder = MobileSegmentTransferHolder(
            transferEngine: harness.engine,
            mirror: harness.mirror,
            uploader: mobileUploader
        )
        let shareHolder = ShareTransferHolder(
            transferEngine: harness.engine,
            mirror: harness.mirror,
            store: ShareImportStore(
                cacheRootURL: self.temporaryDirectory.appendingPathComponent("share", isDirectory: true)
            )
        )
        let suite = "WaitingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var browser: SafariBrowserSnapshot? = SafariBrowserSnapshot(
            confirmed: true, heldBytes: 0, queuedBytes: 0, lastAccepted: nil, lastContact: nil, full: false
        )
        let safari = SafariSourceModel(load: {
            guard let browser else { throw SafariBrowserError.storage }
            return browser
        }, defaults: defaults)
        var folders = (shown: 0, full: 0)
        var garmin = false
        var photos = 0
        var screenshots = 0
        var glow = (pending: 0, failed: 0)
        var foldersHoldMore = false
        var obsidianHoldsMore = false
        var takenIn = true
        let waiting = WaitingSources(
            mobileSegment: mobileHolder, watch: harness.watch, share: shareHolder, safari: safari,
            screenshots: { screenshots }, photos: { photos }, folders: { folders },
            foldersHoldMore: { foldersHoldMore }, obsidianHoldsMore: { obsidianHoldsMore }, glow: { glow }, keepsGarminGlow: { garmin },
            journalHasTakenIn: { takenIn }
        )
        func checkEmpty(known: Bool, kept: Bool, line: UInt = #line) {
            let value = waiting.current
            XCTAssertEqual(value.backlog, WatchAwareBacklog(0, known: known), line: line)
            XCTAssertEqual(value.keepsMore, kept, line: line)
            XCTAssertEqual(value.canConfirmDelivery, known && !kept, line: line)
            XCTAssertEqual(value.confirmationCount, known ? 0 : nil, line: line)
            XCTAssertTrue(value.rows.isEmpty, line: line)
            let lead = StatusPaneLead.resolve(pillState: .caughtUp, waitingTotal: value.total,
                showsConnectionDetails: false, quiet: value.quiet)
            XCTAssertEqual(lead.headline, known && !kept ? SourceVocabulary.syncedHeadline : SourceVocabulary.connectedLabel,
                           line: line)
        }
        checkEmpty(known: false, kept: false)
        try await harness.engine.start()
        checkEmpty(known: true, kept: false)
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = waiting.current
        } onChange: {
            changed.withLock { $0 = true }
        }
        harness.watch.pendingGlowPieces = true
        XCTAssertTrue(changed.withLock { $0 }, "a zero-count handoff invalidates the live read")
        checkEmpty(known: true, kept: true)
        harness.watch.pendingGlowPieces = false
        garmin = true
        checkEmpty(known: true, kept: true)
        garmin = false
        foldersHoldMore = true
        checkEmpty(known: true, kept: true)
        foldersHoldMore = false
        obsidianHoldsMore = true
        checkEmpty(known: true, kept: true)
        obsidianHoldsMore = false
        checkEmpty(known: true, kept: false)
        takenIn = false
        XCTAssertEqual(waiting.current.quiet, .nothingYet)
        XCTAssertFalse(waiting.current.canConfirmDelivery, "nothing says anything reached this journal")
        takenIn = true

        folders = (0, 4)
        XCTAssertTrue(waiting.current.keepsMore)
        XCTAssertTrue(waiting.current.hasPendingFolderFiles)
        XCTAssertEqual(waiting.current.total, 0)
        XCTAssertTrue(waiting.current.withoutItemRows.isEmpty)
        XCTAssertFalse(waiting.current.canConfirmDelivery)
        XCTAssertEqual(waiting.current.confirmationCount, 4)
        XCTAssertEqual(waiting.current.heldTotals.pending, 4)
        folders = (1, 4)
        screenshots = 2
        photos = 3
        glow = (4, 1)
        browser?.pendingPeriodIDs = [UUID()]
        safari.refresh()
        XCTAssertEqual(waiting.current.total, 11)
        XCTAssertEqual(waiting.current.fullPending, 14)
        XCTAssertEqual(waiting.current.heldTotals.failed, 1)
        XCTAssertEqual(waiting.current.withoutItemRows.map(\.source), [.screenshots, .folders, .safari, .photos])
        XCTAssertEqual(waiting.current.withoutItemRows.map(\.count), [2, 1, 1, 3])
        XCTAssertEqual(waiting.current.glowCount, 4)
        browser = nil
        safari.refresh()
        XCTAssertEqual(waiting.current.backlog, .partiallyUnknown(known: 10))
        XCTAssertEqual(waiting.current.withoutItemRows.first { $0.source == .safari }?.count, 0)
        XCTAssertNil(waiting.current.confirmationCount)
        XCTAssertFalse(waiting.current.canConfirmDelivery)

        folders = (0, 0)
        screenshots = 0
        photos = 0
        glow = (0, 0)
        shareHolder.store.pendingCount = 2
        shareHolder.store.failedCount = 1
        let startedAt = Date(timeIntervalSince1970: 1_780_480_800)
        _ = try await harness.engine.enqueue(
            manifest: Self.mobileManifest(itemID: UUID(), startedAt: startedAt),
            payloads: ["audio": Data("failed-mobile".utf8)]
        )
        try await transferTestWaitFor("mobile attention") {
            await MainActor.run { mobileHolder.failedCount == 1 }
        }

        await harness.engine.pause()
        _ = try await harness.engine.enqueue(
            manifest: Self.mobileManifest(itemID: UUID(), startedAt: startedAt.addingTimeInterval(60)),
            payloads: ["audio": Data("queued-mobile".utf8)]
        )
        try await transferTestWaitFor("mobile queued") {
            await MainActor.run { mobileHolder.pendingCount == 1 }
        }

        let value = waiting.current
        XCTAssertEqual(value.backlog, .partiallyUnknown(known: 3))
        XCTAssertEqual(value.heldTotals.pending, 3)
        XCTAssertEqual(value.heldTotals.failed, 2)
        // The first request for rows schedules the asynchronous facet read.
        XCTAssertEqual(waiting.statusRows.map(\.source), [.import])
        try await transferTestWaitFor("status reads the mobile breakdown") {
            await MainActor.run { waiting.statusRows.map(\.source) == [.audio, .import] }
        }
        XCTAssertEqual(waiting.statusRows.map(\.count), [1, 2])
    }

    func testEverySourceContributesOnceToTheDisplayedAndFullCounts() {
        let cases: [(WaitingSnapshot, WaitingSource?)] = [
            (.init(mobileAggregateCount: 1, audioCount: 1), .audio),
            (.init(mobileAggregateCount: 1, locationCount: 1), .location),
            (.init(mobileAggregateCount: 1, screencastCount: 1), .screencast),
            (.init(watchCount: 1), .watch), (.init(calendarCount: 1), .calendar),
            (.init(obsidianCount: 1), .obsidian), (.init(screenshotsCount: 1), .screenshots),
            (.init(photosCount: 1), .photos), (.init(foldersCount: 1), .folders),
            (.init(safariCount: 1), .safari), (.init(importCount: 1), .import), (.init(glowCount: 1), nil),
        ]
        for (value, source) in cases {
            XCTAssertEqual(value.backlog, .known(1))
            XCTAssertEqual(value.confirmationCount, 1)
            XCTAssertEqual(value.fullPending, 1)
            XCTAssertEqual(value.heldTotals.pending, 1)
            XCTAssertEqual(value.rows.map(\.source), source.map { [$0] } ?? [])
        }
    }

    private static func mobileManifest(itemID: UUID, startedAt: Date) -> TransferManifest {
        ObserverAudioTransferEnqueuer.makeManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.mobileSegment,
            platform: "ios",
            createdAt: startedAt,
            segment: "090000_60",
            day: "20260628",
            startedAt: startedAt,
            durationS: 60,
            sources: [MobileSegmentSource.audio.rawValue],
            chunkIndex: nil,
            sessionID: nil,
            modeRawValue: ObserverMode.meeting.rawValue,
            segmentID: UUID(),
            payloadParts: [ObserverAudioTransferEnqueuer.audioPart()]
        )
    }
}
