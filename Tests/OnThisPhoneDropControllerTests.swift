// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import os
import XCTest

@MainActor
final class OnThisPhoneDropControllerTests: XCTestCase {
    private static let one = UUID()
    private static let first = UUID()
    private static let second = UUID()

    func testRequestDropCommitsOnceAfterTimerFires() async {
        let sleeper = TestSleeper()
        let probe = CommitProbe()
        let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
            try await sleeper.sleep(for: duration)
        })

        controller.requestDrop(id: Self.one, descriptor: "first") {
            probe.record("one")
            return .removed
        }
        await sleeper.waitForPending(1)

        XCTAssertEqual(probe.count, 0)
        XCTAssertEqual(controller.hiddenIDs, [Self.one])
        XCTAssertEqual(controller.surfaced?.id, Self.one)

        sleeper.fireNext()
        await probe.waitForCount(1)

        XCTAssertEqual(probe.ids, ["one"])
        XCTAssertEqual(controller.hiddenIDs, [Self.one], "the list still holds its row until it is read again")
        XCTAssertNil(controller.surfaced)
        XCTAssertNil(controller.notice)

        sleeper.fireNext()
        await Task.yield()
        XCTAssertEqual(probe.count, 1)
    }

    func testUndoBeforeTimerFiresNeverCommits() async {
        let sleeper = TestSleeper()
        let probe = CommitProbe()
        let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
            try await sleeper.sleep(for: duration)
        })

        controller.requestDrop(id: Self.one, descriptor: "first") {
            probe.record("one")
            return .removed
        }
        await sleeper.waitForPending(1)

        controller.undo(id: Self.one)
        XCTAssertEqual(controller.hiddenIDs, [])
        XCTAssertNil(controller.surfaced)

        sleeper.fireNext()
        await Task.yield()
        XCTAssertEqual(probe.count, 0)
    }

    func testUndoNewestResurfacesPreviousWithoutResettingTimer() async {
        let sleeper = TestSleeper()
        let probe = CommitProbe()
        let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
            try await sleeper.sleep(for: duration)
        })

        controller.requestDrop(id: Self.first, descriptor: "first") {
            probe.record("first")
            return .removed
        }
        await sleeper.waitForPending(1)

        controller.requestDrop(id: Self.second, descriptor: "second") {
            probe.record("second")
            return .removed
        }
        await sleeper.waitForPending(2)
        XCTAssertEqual(controller.surfaced?.id, Self.second)

        controller.undo(id: Self.second)
        XCTAssertEqual(controller.surfaced?.id, Self.first)
        XCTAssertEqual(controller.hiddenIDs, [Self.first])

        sleeper.fire(at: 0)
        await probe.waitForCount(1)
        XCTAssertEqual(probe.ids, ["first"])

        sleeper.fireNext()
        await Task.yield()
        XCTAssertEqual(probe.count, 1)
    }

    func testNonSurfacedEntryCommitsAndClearsWithoutResurfacing() async {
        let sleeper = TestSleeper()
        let probe = CommitProbe()
        let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
            try await sleeper.sleep(for: duration)
        })

        controller.requestDrop(id: Self.first, descriptor: "first") {
            probe.record("first")
            return .removed
        }
        controller.requestDrop(id: Self.second, descriptor: "second") {
            probe.record("second")
            return .removed
        }
        await sleeper.waitForPending(2)
        XCTAssertEqual(controller.surfaced?.id, Self.second)

        sleeper.fire(at: 0)
        await probe.waitForCount(1)
        XCTAssertEqual(probe.ids, ["first"])
        XCTAssertEqual(controller.hiddenIDs, [Self.first, Self.second])
        XCTAssertEqual(controller.surfaced?.id, Self.second)

        sleeper.fireNext()
        await probe.waitForCount(2)
        XCTAssertEqual(probe.ids, ["first", "second"])
        XCTAssertNil(controller.surfaced)
    }

    func testDuplicateUnfinishedIDIsIgnored() async {
        let sleeper = TestSleeper()
        let probe = CommitProbe()
        let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
            try await sleeper.sleep(for: duration)
        })

        controller.requestDrop(id: Self.one, descriptor: "first") {
            probe.record("first")
            return .removed
        }
        await sleeper.waitForPending(1)

        controller.requestDrop(id: Self.one, descriptor: "second") {
            probe.record("second")
            return .removed
        }
        await Task.yield()
        XCTAssertEqual(sleeper.pendingCount, 1)
        XCTAssertEqual(controller.surfaced?.descriptor, "first")

        sleeper.fireNext()
        await probe.waitForCount(1)
        XCTAssertEqual(probe.ids, ["first"])
        XCTAssertEqual(probe.count, 1)
    }

    func testADropGoesOnWhenNothingHoldsItsControllerAnyMore() async {
        let sleeper = TestSleeper()
        let probe = CommitProbe()
        var controller: OnThisPhoneDropController? = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
            try await sleeper.sleep(for: duration)
        })
        controller?.requestDrop(id: Self.one, descriptor: "first") {
            probe.record("one")
            return .removed
        }
        await sleeper.waitForPending(1)

        controller = nil
        sleeper.fireNext()
        await probe.waitForCount(1)

        XCTAssertEqual(probe.ids, ["one"])
    }

    /// An undo right after the request must not overtake it, or the item would stay held.
    func testTheStepsOfOneItemRunInOrder() async {
        let sleeper = TestSleeper()
        let probe = CommitProbe()
        let holding = TestSleeper()
        let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
            try await sleeper.sleep(for: duration)
        })
        func request() {
            controller.requestDrop(
                id: Self.one,
                descriptor: "first",
                hold: {
                    probe.record("hold")
                    try? await holding.sleep(for: .zero)
                },
                release: { probe.record("release") },
                commit: {
                    probe.record("commit")
                    return .removed
                }
            )
        }

        request()
        await holding.waitForPending(1)
        controller.undo(id: Self.one)
        XCTAssertEqual(controller.hiddenIDs, [], "the row is back at once")
        request()
        XCTAssertEqual(probe.ids, ["hold"])

        holding.fireNext()
        await holding.waitForPending(1)
        XCTAssertEqual(probe.ids, ["hold", "release", "hold"])
        holding.fireNext()
        await sleeper.waitForPending(1)
        sleeper.fireNext()
        await probe.waitForCount(4)

        XCTAssertEqual(probe.ids, ["hold", "release", "hold", "commit"])
    }

    /// Holding an item can outlast the time to undo its drop, so an undo can still come after that.
    func testAnUndoAfterItsTimeEndedStillTakesTheDropBack() async {
        for asksAgain in [false, true] {
            let sleeper = TestSleeper(), holding = TestSleeper()
            let probe = CommitProbe()
            let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
                try await sleeper.sleep(for: duration)
            })
            controller.requestDrop(
                id: Self.one,
                descriptor: "first",
                hold: { try? await holding.sleep(for: .zero) },
                release: { probe.record("release") },
                commit: {
                    probe.record("commit")
                    return .removed
                }
            )
            await holding.waitForPending(1)
            await sleeper.waitForPending(1)
            sleeper.fireNext()
            controller.undo(id: Self.one)
            if asksAgain {
                controller.requestDrop(
                    id: Self.one,
                    descriptor: "first",
                    release: { probe.record("second release") },
                    commit: {
                        probe.record("second commit")
                        return .removed
                    }
                )
                await sleeper.waitForPending(1)
            }

            holding.fireNext()
            await probe.waitForCount(1)
            XCTAssertEqual(probe.ids, ["release"])
            guard asksAgain else { continue }
            sleeper.fireNext()
            await probe.waitForCount(2)
            XCTAssertEqual(probe.ids, ["release", "second commit"], "the new drop has its own time")
        }
    }

    func testADropThatDidNotGoAsAskedSaysSo() async throws {
        for outcome in [OwnerDropOutcome.failed, .alreadyInJournal] {
            let sleeper = TestSleeper()
            let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
                try await sleeper.sleep(for: duration)
            })
            controller.requestDrop(id: Self.one, descriptor: "note.txt") { outcome }
            await sleeper.waitForPending(1)
            XCTAssertNil(controller.notice)

            sleeper.fireNext()
            for _ in 0..<1000 where controller.notice == nil { await Task.yield() }
            let notice = try XCTUnwrap(controller.notice)
            XCTAssertEqual(notice.outcome, outcome)
            XCTAssertEqual(notice.descriptor, "note.txt")
            XCTAssertEqual(controller.hiddenIDs, outcome == .failed ? [] : [Self.one], "\(outcome)")
            XCTAssertEqual(sleeper.pendingCount, 0, "the owner may be elsewhere, so it waits for the page")

            // The page went away before the notice's time was up, and came back.
            let cutShort = Task { await controller.noticeShown(notice.id) }
            await sleeper.waitForPending(1)
            cutShort.cancel()
            await cutShort.value
            XCTAssertEqual(controller.notice, notice)
            let shown = Task { await controller.noticeShown(notice.id) }
            await sleeper.waitForPending(1)
            sleeper.fireNext()
            await shown.value
            XCTAssertNil(controller.notice)
        }
    }

    func testEachDropThatDidNotGoAsAskedIsShownInTurn() async throws {
        let sleeper = TestSleeper()
        let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
            try await sleeper.sleep(for: duration)
        })
        controller.requestDrop(id: Self.first, descriptor: "first") { .failed }
        await sleeper.waitForPending(1)
        controller.requestDrop(id: Self.second, descriptor: "second") { .alreadyInJournal }
        await sleeper.waitForPending(2)
        sleeper.fire(at: 0)
        for _ in 0..<1000 where controller.notice == nil { await Task.yield() }
        sleeper.fireNext()
        for _ in 0..<200 { await Task.yield() }

        for descriptor in ["first", "second"] {
            for _ in 0..<1000 where controller.notice == nil { await Task.yield() }
            let notice = try XCTUnwrap(controller.notice)
            XCTAssertEqual(notice.descriptor, descriptor)
            let shown = Task { await controller.noticeShown(notice.id) }
            await sleeper.waitForPending(1)
            sleeper.fireNext()
            await shown.value
        }
        XCTAssertNil(controller.notice)
    }

    func testMakeDropCommitReturnsClosureForValidIDsAndNilForInvalidIDs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneDropControllerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mobileSegmentUploader = Self.mobileSegmentUploader(root: root)
        let transferHarness = makeTransferCutoverHarness(rootURL: root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true))
        let shareHolder = Self.shareHolder(root: root, transferEngine: transferHarness.engine, mirror: transferHarness.mirror)
        let transferID = UUID()
        let shareID = UUID()
        let segmentID = UUID()

        XCTAssertNotNil(makeDropCommit(
            for: Self.item(id: shareID.uuidString, sourceKind: .share),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        XCTAssertNotNil(makeDropCommit(
            for: Self.item(
                id: OnThisPhoneItemID.transferIDString(itemID: transferID, source: .watch),
                sourceKind: .audio
            ),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        XCTAssertNotNil(makeDropCommit(
            for: Self.item(id: "mobile-segment:\(segmentID.uuidString):location", sourceKind: .location),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        XCTAssertNotNil(makeDropCommit(
            for: Self.item(
                id: OnThisPhoneItemID.mobileSegmentTransferIDString(itemID: transferID, facet: .screencast),
                sourceKind: .screencast
            ),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        for item in [
            Self.item(id: OnThisPhoneItemID.calendarTransferIDString(itemID: transferID), sourceKind: .calendar),
            Self.item(id: OnThisPhoneItemID.obsidianTransferIDString(itemID: transferID), sourceKind: .obsidian),
        ] {
            XCTAssertNil(item.dropID, "\(item.sourceKind)")
            XCTAssertNil(makeDropCommit(
                for: item,
                share: shareHolder,
                transferEngine: transferHarness.engine,
                mobileSegmentUploader: mobileSegmentUploader
            ))
        }
        XCTAssertNil(makeDropCommit(
            for: Self.item(id: "audio:not-a-uuid:chunk", sourceKind: .audio),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
    }

    /// What is waiting goes into the journal and is removed there. That includes what the journal turned away for a
    /// reason of its own.
    func testOnlyRowsThatAreNotWaitingCanBeDropped() {
        func item(_ state: OnThisPhoneSendState, stopped: Bool = false, onJournal: Bool = false) -> OnThisPhoneItem {
            Self.item(
                id: UUID().uuidString, sourceKind: .share, sendState: state,
                retryAvailable: stopped, waitingOnJournal: onJournal
            )
        }

        for waiting in [
            item(.savedOnThisPhone), item(.sending), item(.needsAttention, stopped: true, onJournal: true),
        ] {
            XCTAssertFalse(waiting.canDrop, waiting.sendState.stateID)
        }
        for other in [
            item(.needsAttention), item(.needsAttention, stopped: true), item(.savedOnThisPhone, stopped: true),
            item(.inYourJournal), item(.readyToReview), item(.reviewExpired, stopped: true),
        ] {
            XCTAssertTrue(other.canDrop, other.sendState.stateID)
        }
        XCTAssertFalse(Self.item(
            id: OnThisPhoneItemID.calendarTransferIDString(itemID: UUID()), sourceKind: .calendar, sendState: .needsAttention
        ).canDrop)
    }

    /// What stopped can start waiting again while the owner is being asked about it.
    func testADropThatNoLongerAppliesDropsNothingAndSaysSo() async throws {
        for undone in [false, true] {
            let sleeper = TestSleeper()
            let asking = TestSleeper()
            let probe = CommitProbe()
            let controller = OnThisPhoneDropController(window: .seconds(5), sleep: { duration in
                try await sleeper.sleep(for: duration)
            })
            controller.requestDrop(
                id: Self.one,
                descriptor: "note.txt",
                hold: { probe.record("hold") },
                release: { probe.record("release") },
                refusal: {
                    try? await asking.sleep(for: .zero)
                    return .waitingAgain
                },
                commit: {
                    probe.record("commit")
                    return .removed
                }
            )
            await asking.waitForPending(1)
            if undone { controller.undo(id: Self.one) }
            asking.fireNext()
            await probe.waitForCount(2)
            for _ in 0..<1000 where controller.notice == nil { await Task.yield() }

            XCTAssertEqual(probe.ids, ["hold", "release"])
            XCTAssertEqual(controller.notice?.outcome, undone ? nil : .waitingAgain)
            XCTAssertNil(controller.surfaced)
            XCTAssertEqual(controller.hiddenIDs, [])
        }
    }

    /// Only an answer about what the item holds leaves it stopped.
    func testAnAnswerAboutTheJournalOrThisDeviceLeavesTheItemWaiting() {
        func info(_ reasonCode: String?) -> TransferAttentionInfo {
            TransferAttentionInfo(
                reason: TransferAttentionReason.httpClientErrorCode, shortDetail: "", movedAt: Date(),
                journalReasonCode: reasonCode
            )
        }
        for code in [
            "insufficient_journal_space", "journal_write_failed", "protocol_version_legacy", "protocol_version_future",
            "linked_device_required", "pairing_identity_unavailable", "foreign_stream_binding",
        ] {
            XCTAssertTrue(info(code).isWaitingOnJournal, code)
        }
        for code in [nil, "envelope_invalid", "segment_invalid", "import_preview_required", "whole_file_checksum_mismatch"] {
            XCTAssertFalse(info(code).isWaitingOnJournal, code ?? "none")
        }
    }

    func testMakeRetryCommitReturnsClosureForValidIDsAndNilForInvalidIDs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneRetryControllerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mobileSegmentUploader = Self.mobileSegmentUploader(root: root)
        let transferHarness = makeTransferCutoverHarness(rootURL: root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true))
        let shareHolder = Self.shareHolder(root: root, transferEngine: transferHarness.engine, mirror: transferHarness.mirror)
        let transferID = UUID()
        let shareID = UUID()
        let segmentID = UUID()

        XCTAssertNotNil(makeRetryCommit(
            for: Self.item(id: shareID.uuidString, sourceKind: .share),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        XCTAssertNotNil(makeRetryCommit(
            for: Self.item(
                id: OnThisPhoneItemID.transferIDString(itemID: transferID, source: .watch),
                sourceKind: .audio
            ),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        XCTAssertNotNil(makeRetryCommit(
            for: Self.item(id: "mobile-segment:\(segmentID.uuidString):location", sourceKind: .location),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        XCTAssertNotNil(makeRetryCommit(
            for: Self.item(
                id: OnThisPhoneItemID.mobileSegmentTransferIDString(itemID: transferID, facet: .location),
                sourceKind: .location
            ),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        XCTAssertNil(makeRetryCommit(
            for: Self.item(id: "audio:not-a-uuid:chunk", sourceKind: .audio),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
    }

    func testMobileTransferDropCommitRoutesThroughEngine() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneMobileTransferDropTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mobileSegmentUploader = Self.mobileSegmentUploader(root: root)
        let transferHarness = makeTransferCutoverHarness(rootURL: root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true))
        let shareHolder = Self.shareHolder(root: root, transferEngine: transferHarness.engine, mirror: transferHarness.mirror)
        let transferItemID = try await transferHarness.engine.enqueue(
            manifest: Self.mobileTransferManifest(itemID: UUID(), segmentID: UUID()),
            payloads: ["audio": Data("audio".utf8)]
        )

        let commit = try XCTUnwrap(makeDropCommit(
            for: Self.item(
                id: OnThisPhoneItemID.mobileSegmentTransferIDString(itemID: transferItemID, facet: .audio),
                sourceKind: .audio
            ),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        let outcome = await commit()

        XCTAssertEqual(outcome, .removed)
        let snapshot = await transferHarness.engine.itemSnapshot(itemID: transferItemID)
        XCTAssertNil(snapshot)
    }

    func testAShareDroppedAtOnceIgnoresItsLateAnswer() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }
        let gate = DispatchSemaphore(value: 0)
        TransferURLProtocol.handler = { request, _ in
            _ = gate.wait(timeout: .now() + .seconds(5))
            return (
                transferTestResponse(for: request, statusCode: 400),
                Data(#"{"reason_code":"invalid_operation_for_state","kind":"already_imported"}"#.utf8)
            )
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneShareLateCompletionDropTests-\(UUID().uuidString)", isDirectory: true)
        defer {
            gate.signal()
            try? FileManager.default.removeItem(at: root)
        }
        let transferHarness = makeTransferCutoverHarness(
            rootURL: root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))),
            bodyBuilder: TransferCutoverDispatchTests.shareBodyBuilder
        )
        let shareHolder = Self.shareHolder(root: root, transferEngine: transferHarness.engine, mirror: transferHarness.mirror)
        try await transferHarness.engine.start()
        let itemID = try await transferHarness.engine.enqueue(
            manifest: TransferCutoverDispatchTests.shareManifest(itemID: UUID(), index: 2),
            payloads: ["text": Data("share late".utf8)]
        )
        try await transferTestWaitFor("share in flight") {
            await transferHarness.engine.snapshot().counters.inFlightCount == 1
        }
        // Import's own page drops at once, without waiting for the answer.
        await shareHolder.dropShare(itemID: itemID)
        let dropped = await transferHarness.engine.itemSnapshot(itemID: itemID)
        XCTAssertNil(dropped)
        gate.signal()
        try await Task.sleep(for: .milliseconds(100))
        await shareHolder.dropShare(itemID: itemID)

        let snapshot = await transferHarness.engine.snapshot()
        let lateSnapshot = await transferHarness.engine.itemSnapshot(itemID: itemID)
        XCTAssertNil(lateSnapshot)
        XCTAssertEqual(snapshot.counters.queuedCount, 0)
        XCTAssertEqual(snapshot.counters.inFlightCount, 0)
        XCTAssertEqual(snapshot.counters.deliveredCount, 0)
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
        XCTAssertEqual(snapshot.sources[ObserverAudioTransferSource.share]?.deliveredCount ?? 0, 0)
    }

    func testMobileSegmentStoreDropCommitRemovesFailedDirectory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneMobileStoreDropTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mobileSegmentUploader = Self.mobileSegmentUploader(root: root)
        let transferHarness = makeTransferCutoverHarness(rootURL: root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true))
        let shareHolder = Self.shareHolder(root: root, transferEngine: transferHarness.engine, mirror: transferHarness.mirror)
        let segmentID = UUID()
        let failedDirectory = try Self.writeFailedMobileSegment(uploader: mobileSegmentUploader, segmentID: segmentID)

        let commit = try XCTUnwrap(makeDropCommit(
            for: Self.item(id: "mobile-segment:\(segmentID.uuidString):location", sourceKind: .location),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        let outcome = await commit()

        XCTAssertEqual(outcome, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedDirectory.path))
    }

    /// A stretch whose audio couldn't be read goes on with its location alone, while the audio's old row is on screen.
    func testAStretchGoesByHowItStandsNow() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneStretchStandingTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uploader = Self.mobileSegmentUploader(root: root)
        let harness = makeTransferCutoverHarness(rootURL: root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true))
        let engine = harness.engine
        try await engine.initialize()
        let share = Self.shareHolder(root: root, transferEngine: engine, mirror: harness.mirror)

        for isQueued in [false, true] {
            let segmentID = UUID()
            let startedAt = Date(timeIntervalSince1970: 1_780_480_800)
            var manifest = MobileSegmentManifest(
                segmentID: segmentID, startedAt: startedAt, openedWithSources: [.audio, .location], activeSourceSetVersion: 1
            )
            manifest.audio = MobileSegmentSourceResolution(state: .removed, reason: "test", stage: "source-finalize")
            manifest.location = MobileSegmentSourceResolution(
                state: .finalizedArtifact, artifactFilename: "location.jsonl", bytes: 2,
                startedAt: startedAt, endedAt: startedAt.addingTimeInterval(60), fixCount: 1
            )
            manifest.upload = .pending
            let store = uploader.storeForTransferMigration
            let directory = store.segmentDirectoryURL(.pending, segmentID: segmentID)
            if isQueued {
                _ = try await engine.enqueue(
                    manifest: ObserverAudioTransferEnqueuer.makeMobileSegmentManifest(
                        itemID: segmentID, manifest: manifest, now: startedAt.addingTimeInterval(60),
                        sources: [.location], payloadParts: [ObserverAudioTransferEnqueuer.locationPart()]
                    ),
                    payloads: ["location": Data("{}".utf8)]
                )
            } else {
                try store.writeManifest(manifest, in: directory)
                try Data("{}".utf8).write(to: store.locationURL(in: directory))
            }

            let audio = Self.item(id: "mobile-segment:\(segmentID.uuidString):audio", sourceKind: .audio, retryAvailable: true)
            let location = Self.item(id: "mobile-segment:\(segmentID.uuidString):location", sourceKind: .location, retryAvailable: true)
            for row in [audio, location] {
                let controller = OnThisPhoneDropController(window: .zero)
                controller.requestDrop(
                    of: row, descriptor: "row", share: share, transferEngine: engine, mobileSegmentUploader: uploader
                )
                for _ in 0..<1000 where controller.notice == nil { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertEqual(controller.notice?.outcome, .waitingAgain, "queued: \(isQueued)")
            }
            let isInQueue = await engine.itemSnapshot(itemID: segmentID) != nil
            XCTAssertEqual(isInQueue, isQueued)
            XCTAssertEqual(FileManager.default.fileExists(atPath: store.locationURL(in: directory).path), !isQueued)

            func standing(_ row: OnThisPhoneItem) async throws -> OnThisPhoneStanding {
                try await OnThisPhoneSnapshotAggregator.standing(
                    of: row, share: share, mobileSegmentUploader: uploader, transferEngine: engine
                )
            }
            let audioStanding = try await standing(audio)
            XCTAssertEqual(audioStanding, .gone)
            guard case .here(let row) = try await standing(location) else { return XCTFail("the location is still here") }
            XCTAssertFalse(row.canDrop)
        }
    }

    func testAStretchThatCannotBeReadIsKept() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneStretchUnreadableTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uploader = Self.mobileSegmentUploader(root: root)
        let harness = makeTransferCutoverHarness(rootURL: root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true))
        try await harness.engine.initialize()
        let segmentID = UUID()
        let directory = try Self.writeFailedMobileSegment(uploader: uploader, segmentID: segmentID)
        try Data("{".utf8).write(to: uploader.storeForTransferMigration.manifestURL(in: directory))

        let controller = OnThisPhoneDropController(window: .zero)
        controller.requestDrop(
            of: Self.item(id: "mobile-segment:\(segmentID.uuidString):location", sourceKind: .location, retryAvailable: true),
            descriptor: "row",
            share: Self.shareHolder(root: root, transferEngine: harness.engine, mirror: harness.mirror),
            transferEngine: harness.engine,
            mobileSegmentUploader: uploader
        )
        for _ in 0..<1000 where controller.notice == nil { try await Task.sleep(for: .milliseconds(5)) }

        XCTAssertEqual(controller.notice?.outcome, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
    }

    /// Only a part that was itself on its way can be said to be in the journal.
    func testAStretchInTheJournalSaysNothingOfAPartThatNeverLeft() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneStretchJournalTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uploader = Self.mobileSegmentUploader(root: root)
        let harness = makeTransferCutoverHarness(rootURL: root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true))
        let share = Self.shareHolder(root: root, transferEngine: harness.engine, mirror: harness.mirror)
        let segmentID = UUID()
        await harness.engine.noteInJournal(segmentID)

        for (id, expected) in [
            ("mobile-segment:\(segmentID.uuidString):audio", OnThisPhoneStanding.gone),
            (OnThisPhoneItemID.mobileSegmentTransferIDString(itemID: segmentID, facet: .audio), .inJournal),
        ] {
            let standing = try await OnThisPhoneSnapshotAggregator.standing(
                of: Self.item(id: id, sourceKind: .audio, retryAvailable: true),
                share: share, mobileSegmentUploader: uploader, transferEngine: harness.engine
            )
            XCTAssertEqual(standing, expected)
        }
    }

    func testMobileTransferRetryCommitRoutesThroughEngine() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneMobileTransferRetryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mobileSegmentUploader = Self.mobileSegmentUploader(root: root)
        let transferSpool = TransferSpool(rootURL: root.appendingPathComponent("RetryTransfer", isDirectory: true))
        let transferItemID = UUID()
        let transferManifest = Self.mobileTransferManifest(itemID: transferItemID, segmentID: UUID())
        let staged = try transferSpool.stage(manifest: transferManifest, payloads: ["audio": Data("audio".utf8)])
        let queued = try transferSpool.commitStagedItem(itemID: staged.item.manifest.itemID)
        _ = try transferSpool.moveQueuedItemToAttention(
            queued,
            reason: "needs_attention",
            detail: "held",
            now: Date(timeIntervalSince1970: 1_780_480_800)
        )
        let retryEngine = TransferEngine(
            spool: transferSpool,
            transport: TransferTransport(),
            endpointResolver: TransferCutoverEndpointResolver()
        )
        try await retryEngine.start()
        let shareHolder = Self.shareHolder(root: root, transferEngine: retryEngine, mirror: TransferStatusMirror())

        let watchCommit = try XCTUnwrap(makeRetryCommit(
            for: Self.item(
                id: OnThisPhoneItemID.mobileSegmentTransferIDString(itemID: transferItemID, facet: .audio),
                sourceKind: .audio
            ),
            share: shareHolder,
            transferEngine: retryEngine,
            mobileSegmentUploader: mobileSegmentUploader
        ))
        let sent = await watchCommit()

        XCTAssertTrue(sent)
        let retriedSnapshot = await retryEngine.itemSnapshot(itemID: transferItemID)
        XCTAssertEqual(retriedSnapshot?.state, .queued)
    }

    /// A "try now" that leaves the item held answers `false`, so the item's page can say so; the
    /// item is still in attention with its cached body, and a later tap that can move it does.
    func testTryNowThatLeavesTheItemHeldAnswersFalse() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneHeldRetryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let faults = RepairFaultFileSystem()
        let transferSpool = TransferSpool(
            rootURL: root.appendingPathComponent("RetryTransfer", isDirectory: true),
            fileSystem: faults
        )
        let transferItemID = UUID()
        let staged = try transferSpool.stage(
            manifest: Self.mobileTransferManifest(itemID: transferItemID, segmentID: UUID()),
            payloads: ["audio": Data("audio".utf8)]
        )
        let queued = try transferSpool.commitStagedItem(itemID: staged.item.manifest.itemID)
        let held = try transferSpool.moveQueuedItemToAttention(
            queued,
            reason: "needs_attention",
            detail: "held",
            now: Date(timeIntervalSince1970: 1_780_480_800)
        )
        let cacheURL = try transferSpool.writeBodyCache(Data("refused body".utf8), for: held)
        faults.failBodyDelete(for: [transferItemID])
        let retryEngine = TransferEngine(
            spool: transferSpool,
            transport: TransferTransport(),
            endpointResolver: TransferCutoverEndpointResolver()
        )
        try await retryEngine.start()
        let commit = try XCTUnwrap(makeRetryCommit(
            for: Self.item(
                id: OnThisPhoneItemID.mobileSegmentTransferIDString(itemID: transferItemID, facet: .audio),
                sourceKind: .audio
            ),
            share: Self.shareHolder(root: root, transferEngine: retryEngine, mirror: TransferStatusMirror()),
            transferEngine: retryEngine,
            mobileSegmentUploader: Self.mobileSegmentUploader(root: root)
        ))

        let firstTap = await commit()

        XCTAssertFalse(firstTap)
        let stillHeld = await retryEngine.itemSnapshot(itemID: transferItemID)
        XCTAssertEqual(stillHeld?.state, .attention)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        faults.failBodyDelete(for: [])
        let sent = await commit()

        XCTAssertTrue(sent)
        let retried = await retryEngine.itemSnapshot(itemID: transferItemID)
        XCTAssertEqual(retried?.state, .queued)
    }

    func testWatchAudioDropAlsoRemovesStagingDirectory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnThisPhoneWatchDropTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mobileSegmentUploader = Self.mobileSegmentUploader(root: root)
        let transferHarness = makeTransferCutoverHarness(rootURL: root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true))
        let shareHolder = Self.shareHolder(root: root, transferEngine: transferHarness.engine, mirror: transferHarness.mirror)
        let sessionID = UUID()
        let stagingRoot = root.appendingPathComponent("staging", isDirectory: true)
        let stagedDirectory = try Self.writeStagedWatchSegment(stagingRoot: stagingRoot, id: sessionID)
        let watchManifest = try Self.loadWatchManifest(in: stagedDirectory)
        let transferItemID = try await transferHarness.engine.enqueue(
            manifest: ObserverAudioTransferEnqueuer.makeWatchManifest(
                watchManifest: watchManifest,
                hasAudio: true,
                hasLocation: false
            ),
            payloads: ["audio": Data("audio".utf8)]
        )
        let ledgerURL = root.appendingPathComponent("ledger.json", isDirectory: false)
        let pipeline = makeWatchPhonePipeline(
            transferEngine: transferHarness.engine,
            transferStatusMirror: transferHarness.mirror,
            transferEnqueuer: transferHarness.enqueuer,
            watchConnectivitySession: MockWatchConnectivitySession(),
            watchSourceFacts: Self.watchSourceFacts(),
            ledgerFileURL: ledgerURL,
            drainStagingRootURL: stagingRoot
        )

        let commit = try XCTUnwrap(makeDropCommit(
            for: Self.item(
                id: OnThisPhoneItemID.transferIDString(itemID: transferItemID, source: .watch),
                sourceKind: .audio
            ),
            share: shareHolder,
            transferEngine: transferHarness.engine,
            mobileSegmentUploader: mobileSegmentUploader,
            removeWatchStaging: pipeline.watchUploaderHolder.removeStaging
        ))
        let outcome = await commit()

        XCTAssertEqual(outcome, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedDirectory.path))
        XCTAssertEqual(pipeline.watchSegmentLedger.lifetimeReceived, 1)
        XCTAssertEqual(pipeline.watchSegmentLedger.lifetimeHanded, 0)
        XCTAssertTrue(pipeline.watchSegmentLedger.isTerminal(id: sessionID))
        pipeline.watchSegmentLedger.recordHanded(id: sessionID)
        XCTAssertEqual(pipeline.watchSegmentLedger.lifetimeHanded, 0)
        XCTAssertNil(pipeline.watchSegmentLedger.lastHandedAt)
        var store = try Self.loadLedgerStore(ledgerURL)
        var droppedEntry = try XCTUnwrap(store.entries[sessionID.uuidString])
        XCTAssertNotNil(droppedEntry.droppedAt)
        XCTAssertNil(droppedEntry.handedAt)

        let handThenDropID = UUID()
        let handThenDropDirectory = try Self.writeStagedWatchSegment(stagingRoot: stagingRoot, id: handThenDropID)
        pipeline.watchSegmentLedger.recordHanded(id: handThenDropID)
        pipeline.watchUploaderHolder.removeStaging?(handThenDropID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: handThenDropDirectory.path))
        XCTAssertEqual(pipeline.watchSegmentLedger.lifetimeHanded, 1)
        XCTAssertNotNil(pipeline.watchSegmentLedger.lastHandedAt)
        store = try Self.loadLedgerStore(ledgerURL)
        droppedEntry = try XCTUnwrap(store.entries[handThenDropID.uuidString])
        XCTAssertNotNil(droppedEntry.handedAt)
        XCTAssertNil(droppedEntry.droppedAt)
    }

    static func item(
        id: String, sourceKind: OnThisPhoneSourceKind, sendState: OnThisPhoneSendState = .savedOnThisPhone,
        retryAvailable: Bool = false, waitingOnJournal: Bool = false
    ) -> OnThisPhoneItem {
        OnThisPhoneItem(
            id: id,
            sourceKind: sourceKind,
            sendState: sendState,
            contentType: "application/octet-stream",
            filename: "item.bin",
            bytes: nil,
            originApp: nil,
            basis: nil,
            itemTime: Date(timeIntervalSince1970: 1_780_480_800),
            targetJournal: nil,
            stream: nil,
            day: nil,
            segment: nil,
            deliveredAt: nil,
            rawFileURL: nil,
            retryAvailable: retryAvailable,
            waitingOnJournal: waitingOnJournal
        )
    }

    @MainActor
    private static func mobileSegmentUploader(root: URL) -> MobileSegmentUploader {
        MobileSegmentUploader(
            store: MobileSegmentStore(rootURL: root.appendingPathComponent("MobileSegment", isDirectory: true)),
            clock: MockObserverClock()
        )
    }

    @MainActor
    private static func shareHolder(
        root: URL,
        transferEngine: TransferEngine,
        mirror: TransferStatusMirror
    ) -> ShareTransferHolder {
        ShareTransferHolder(
            transferEngine: transferEngine,
            mirror: mirror,
            store: ShareImportStore(cacheRootURL: root.appendingPathComponent("ImportQueue", isDirectory: true))
        )
    }

    @MainActor
    private static func watchSourceFacts() -> WatchSourceFacts {
        let suite = "OnThisPhoneDropControllerTests-WatchFacts-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return WatchSourceFacts(defaults: defaults)
    }

    @MainActor
    private static func writeFailedMobileSegment(uploader: MobileSegmentUploader, segmentID: UUID) throws -> URL {
        let store = uploader.storeForTransferMigration
        let startedAt = Date(timeIntervalSince1970: 1_780_480_800)
        let directory = store.segmentDirectoryURL(.failed, segmentID: segmentID)
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: [.location],
            activeSourceSetVersion: 1
        )
        manifest.location = MobileSegmentSourceResolution(
            state: .failedToFinalize,
            reason: "test",
            stage: "source-finalize",
            lastAttemptAt: startedAt
        )
        manifest.upload = .failed
        try store.writeManifest(manifest, in: directory)
        try store.writeFailure(
            MobileSegmentFailureSidecar(
                reason: "test",
                httpStatus: nil,
                transportError: nil,
                attemptCount: 1,
                stage: "source-finalize",
                lastAttemptAt: startedAt
            ),
            in: directory
        )
        uploader.refreshCounts()
        return directory
    }

    private static func mobileTransferManifest(itemID: UUID, segmentID: UUID) -> TransferManifest {
        let startedAt = Date(timeIntervalSince1970: 1_780_480_800)
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: [.audio],
            activeSourceSetVersion: 1
        )
        manifest.audio = MobileSegmentSourceResolution(
            state: .finalizedArtifact,
            artifactFilename: "audio.m4a",
            bytes: 5,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(60),
            durationS: 60,
            mode: .meeting
        )
        manifest.endedAt = startedAt.addingTimeInterval(60)
        manifest.durationS = 60
        manifest.upload = .pending
        return ObserverAudioTransferEnqueuer.makeMobileSegmentManifest(
            itemID: itemID,
            manifest: manifest,
            now: startedAt.addingTimeInterval(60),
            sources: [.audio],
            payloadParts: [ObserverAudioTransferEnqueuer.audioPart()]
        )
    }

    private static func loadLedgerStore(_ fileURL: URL) throws -> WatchSegmentLedgerStore {
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WatchSegmentLedgerStore.self, from: data)
    }

    static func loadWatchManifest(in directory: URL) throws -> WatchSegmentManifest {
        let data = try Data(contentsOf: directory.appendingPathComponent(WatchSegmentBundleCodec.manifestFilename))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WatchSegmentManifest.self, from: data)
    }

    @MainActor
    static func writeStagedWatchSegment(stagingRoot: URL, id: UUID) throws -> URL {
        let directory = stagingRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest = WatchSegmentManifest(
            id: id,
            day: "20260603",
            segment: "120000_300",
            startedAt: Date(timeIntervalSince1970: 1_780_444_800),
            duration: 300,
            sensors: [.audio],
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: .finalized,
            failureReason: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(
            to: directory.appendingPathComponent(WatchSegmentBundleCodec.manifestFilename, isDirectory: false),
            options: .atomic
        )
        try Data("audio".utf8).write(
            to: directory.appendingPathComponent(WatchSegmentBundleCodec.audioFilename, isDirectory: false),
            options: .atomic
        )
        return directory
    }

}

/// Sleeps until told to go on, and like the real one ends at once when its task is cancelled.
private nonisolated final class TestSleeper: Sendable {
    private struct State {
        var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
        var cancelled: Set<UUID> = []
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var pendingCount: Int {
        self.state.withLockUnchecked { $0.waiting.count }
    }

    func sleep(for _: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let isCancelled = self.state.withLockUnchecked { state in
                    if state.cancelled.remove(id) != nil { return true }
                    state.waiting.append((id, continuation))
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiting = self.state.withLockUnchecked { state -> CheckedContinuation<Void, any Error>? in
                guard let index = state.waiting.firstIndex(where: { $0.id == id }) else {
                    state.cancelled.insert(id)
                    return nil
                }
                return state.waiting.remove(at: index).continuation
            }
            waiting?.resume(throwing: CancellationError())
        }
    }

    func waitForPending(_ count: Int) async {
        while self.pendingCount < count {
            await Task.yield()
        }
    }

    func fireNext() {
        self.fire(at: 0)
    }

    func fire(at index: Int) {
        let waiting = self.state.withLockUnchecked { state in
            state.waiting.indices.contains(index) ? state.waiting.remove(at: index).continuation : nil
        }
        waiting?.resume()
    }
}

@MainActor
private final class CommitProbe {
    private(set) var ids: [String] = []

    var count: Int {
        self.ids.count
    }

    func record(_ id: String) {
        self.ids.append(id)
    }

    func waitForCount(_ count: Int) async {
        while self.ids.count < count {
            await Task.yield()
        }
    }
}
