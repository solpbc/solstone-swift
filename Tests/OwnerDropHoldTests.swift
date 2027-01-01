// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import os
import XCTest

/// An item the owner has asked to drop, while it can still be undone.
@MainActor
final class OwnerDropHoldTests: XCTestCase {
    @MainActor
    private final class Cleared {
        var ids: [UUID] = []
    }

    private var root: URL!

    override func setUp() async throws {
        TransferURLProtocol.reset()
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OwnerDropHoldTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        TransferURLProtocol.reset()
        try? FileManager.default.removeItem(at: self.root)
    }

    private nonisolated static let endpoint = TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)

    private func notLoaded(resolver: any TransferEndpointResolver = TransferEndpointResolverStub(.available(OwnerDropHoldTests.endpoint))) -> TransferEngine {
        makeTransferCutoverHarness(
            rootURL: self.root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: resolver,
            bodyBuilder: TransferCutoverDispatchTests.shareBodyBuilder
        ).engine
    }

    /// Each call is a new launch over the same disk.
    private func launch(resolver: any TransferEndpointResolver = TransferEndpointResolverStub(.available(OwnerDropHoldTests.endpoint))) async throws -> TransferEngine {
        let engine = self.notLoaded(resolver: resolver)
        try await engine.initialize()
        return engine
    }

    private func add(_ text: String, id: UUID = UUID(), to engine: TransferEngine) async throws -> UUID {
        try await engine.enqueue(
            manifest: TransferCutoverDispatchTests.shareManifest(itemID: id, index: 1),
            payloads: ["text": Data(text.utf8)]
        )
    }

    /// Answers every upload with `status`, once `gate` opens if there is one.
    private func answer(_ status: Int, after gate: DispatchSemaphore? = nil) {
        TransferURLProtocol.handler = { request, _ in
            if let gate {
                _ = gate.wait(timeout: .now() + .seconds(10))
                gate.signal()
            }
            return (
                transferTestResponse(for: request, statusCode: status),
                Data((status == 400 ? #"{"reason_code":"invalid_operation_for_state","kind":"already_imported"}"# : "{}").utf8)
            )
        }
    }

    private func sent(_ text: String) -> Bool {
        TransferURLProtocol.bodies.contains { $0.range(of: Data(text.utf8)) != nil }
    }

    private func isHere(_ id: UUID, _ engine: TransferEngine) async -> Bool {
        await engine.itemSnapshot(itemID: id) != nil
    }

    func testAnItemWaitsWhileItsDropCanBeUndoneAndOthersGo() async throws {
        self.answer(400)
        let engine = try await self.launch()
        let held = try await self.add("held note", to: engine)
        let other = try await self.add("other note", to: engine)
        await engine.holdForDrop(itemID: held)

        await engine.enableDispatch()
        try await transferTestWaitFor("the other one goes") { await engine.itemSnapshot(itemID: other) == nil }
        XCTAssertFalse(self.sent("held note"))
        var isHere = await self.isHere(held, engine)
        XCTAssertTrue(isHere)

        await engine.releaseDrop(itemID: held)
        try await transferTestWaitFor("after an undo it goes too") { await engine.itemSnapshot(itemID: held) == nil }
        XCTAssertTrue(self.sent("held note"))
        isHere = await self.isHere(held, engine)
        XCTAssertFalse(isHere)
    }

    /// Chosen, and not yet on its way, when the owner drops it.
    func testAnItemHeldWhileItIsBeingPreparedIsNotSent() async throws {
        self.answer(400)
        let resolver = GatedResolver(endpoint: Self.endpoint)
        let engine = try await self.launch(resolver: resolver)
        let id = try await self.add("held note", to: engine)
        await engine.enableDispatch()
        try await transferTestWaitFor("it waits for the address it goes to") { await resolver.isWaiting }
        let isChosen = await engine.inFlight.contains(id)
        XCTAssertTrue(isChosen, "it was chosen before it was held")

        await engine.holdForDrop(itemID: id)
        await resolver.open()
        try await transferTestWaitFor("it is let go of") { await engine.inFlight.isEmpty }

        XCTAssertFalse(self.sent("held note"))
        let attempts = await engine.attemptCountByItemID[id]
        XCTAssertNil(attempts, "it was never offered, so it wasn't an attempt")
        await engine.releaseDrop(itemID: id)
        try await transferTestWaitFor("after an undo it goes") { await engine.itemSnapshot(itemID: id) == nil }
    }

    /// A file takes the resumable path, which asks the journal what it can do first.
    func testAFileHeldWhileTheJournalIsAskedIsNotSent() async throws {
        self.answer(400)
        let probe = GatedProbe()
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: self.root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.available(Self.endpoint)),
            bodyBuilder: TransferCutoverDispatchTests.shareBodyBuilder,
            resumableImportProbe: probe
        )
        self.addTeardownBlock { await engine.pause() }
        var manifest = TransferCutoverDispatchTests.shareManifest(itemID: UUID(), index: 1)
        let id = manifest.itemID
        manifest.payloadParts = [TransferPayloadPartDescriptor(
            partID: "file", kind: .file, relativePath: "raw.bin", filename: "raw.bin", contentType: "application/octet-stream", byteCount: 200_000
        )]
        try await engine.initialize()
        _ = try await engine.enqueue(manifest: manifest, payloads: ["file": Data(repeating: 7, count: 200_000)])
        await engine.enableDispatch()
        try await transferTestWaitFor("the journal is being asked") { await probe.isWaiting }

        await engine.holdForDrop(itemID: id)
        await probe.open()
        try await transferTestWaitFor("it is let go of") { await engine.inFlight.isEmpty }

        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
        let attempts = await engine.attemptCountByItemID[id]
        XCTAssertNil(attempts)
        // A drop waits for the attempt under way, so it would wait here for good.
        guard attempts == nil, await engine.inFlight.isEmpty else { return }
        let outcome = await engine.commitDrop(itemID: id)
        XCTAssertEqual(outcome, .removed)
    }

    func testADropTheAppClosedOnIsFinishedAtTheNextLaunch() async throws {
        self.answer(400)
        let before = try await self.launch()
        let id = try await self.add("held note", to: before)
        await before.holdForDrop(itemID: id)

        for launch in ["first", "second"] {
            let after = try await self.launch()
            await after.enableDispatch()
            let isHere = await self.isHere(id, after)
            XCTAssertFalse(isHere, launch)
            let asked = try await after.spool.askedDrops()
            XCTAssertEqual(asked, [], launch)
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(self.sent("held note"))
    }

    func testAnUndoneDropIsNotFinishedAtTheNextLaunch() async throws {
        let before = try await self.launch()
        let id = try await self.add("kept note", to: before)
        await before.holdForDrop(itemID: id)
        await before.releaseDrop(itemID: id)
        let asked = try await before.spool.askedDrops()
        XCTAssertEqual(asked, [])

        self.answer(400)
        let after = try await self.launch()
        let isHere = await self.isHere(id, after)
        XCTAssertTrue(isHere)
        await after.enableDispatch()
        try await transferTestWaitFor("it goes") { await after.itemSnapshot(itemID: id) == nil }
        XCTAssertTrue(self.sent("kept note"))
    }

    /// Asked in this launch, before the queue had read its disk: only the owner's undo or the time to undo ends it.
    func testADropAskedBeforeTheQueueLoadedCanStillBeUndone() async throws {
        let id = try await self.add("kept note", to: self.launch())
        let engine = self.notLoaded()
        await engine.holdForDrop(itemID: id)
        try await engine.initialize()
        let isHere = await self.isHere(id, engine)
        XCTAssertTrue(isHere)

        self.answer(400)
        await engine.releaseDrop(itemID: id)
        await engine.enableDispatch()
        try await transferTestWaitFor("it goes") { await engine.itemSnapshot(itemID: id) == nil }
        XCTAssertTrue(self.sent("kept note"))
    }

    /// The journal has one copy, and a fuller one waits under the same id.
    func testACopyQueuedAfterOneWasDeliveredIsDroppedForItself() async throws {
        self.answer(400)
        let engine = try await self.launch()
        await engine.enableDispatch()
        let id = try await self.add("short note", to: engine)
        try await transferTestWaitFor("the first goes") { await engine.itemSnapshot(itemID: id) == nil }
        var outcome = await engine.commitDrop(itemID: id)
        XCTAssertEqual(outcome, .alreadyInJournal)

        await engine.pause()
        _ = try await self.add("fuller note", id: id, to: engine)
        var isHere = await self.isHere(id, engine)
        XCTAssertTrue(isHere, "the drop above removed nothing, so it refuses nothing")
        outcome = await engine.commitDrop(itemID: id)
        XCTAssertEqual(outcome, .removed)
        isHere = await self.isHere(id, engine)
        XCTAssertFalse(isHere)
    }

    /// The journal took the item and the app ended before the drop did. A removal recorded for it at the next launch
    /// would refuse a fuller copy.
    func testADropWhoseItemReachedTheJournalLeavesNothingForTheNextLaunch() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        self.answer(400, after: gate)
        let first = try await self.launch()
        await first.enableDispatch()
        let id = try await self.add("short note", to: first)
        try await transferTestWaitFor("it is under way") { TransferURLProtocol.requests.count > 0 }
        await first.holdForDrop(itemID: id)
        gate.signal()
        try await transferTestWaitFor("it goes") { await first.itemSnapshot(itemID: id) == nil }
        await first.pause()

        let second = try await self.launch()
        await second.pause()
        let fuller = self.root.appendingPathComponent("fuller.txt", isDirectory: false)
        try Data("fuller note".utf8).write(to: fuller)
        try await second.enqueue(
            manifest: TransferCutoverDispatchTests.shareManifest(itemID: id, index: 1), payloadFileURLs: ["text": fuller]
        )
        let isHere = await self.isHere(id, second)
        XCTAssertTrue(isHere)
    }

    /// What the journal took is cleared from the watch's own copies as delivered, not as dropped.
    func testAWatchClipTheJournalTookDuringItsDropIsNotClearedAsDropped() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        TransferURLProtocol.handler = { request, body in
            _ = gate.wait(timeout: .now() + .seconds(10))
            gate.signal()
            return (
                transferTestResponse(for: request, statusCode: 200),
                transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))
            )
        }
        let harness = makeTransferCutoverHarness(
            rootURL: self.root.appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: TransferEndpointResolverStub(.available(Self.endpoint))
        )
        try await harness.engine.initialize()
        await harness.engine.enableDispatch()
        let directory = try OnThisPhoneDropControllerTests.writeStagedWatchSegment(
            stagingRoot: self.root.appendingPathComponent("staging", isDirectory: true), id: UUID()
        )
        _ = try await harness.enqueuer.enqueueWatchSegment(
            manifest: OnThisPhoneDropControllerTests.loadWatchManifest(in: directory), audioData: Data("audio".utf8), locationData: nil
        )
        let snapshots = await harness.engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.watch)
        let id = try XCTUnwrap(snapshots.first).itemID
        try await transferTestWaitFor("it is under way") { TransferURLProtocol.requests.count > 0 }
        let cleared = Cleared()
        let store = MobileSegmentStore(rootURL: self.root.appendingPathComponent("MobileSegment", isDirectory: true))
        let share = ShareTransferHolder(
            transferEngine: harness.engine, mirror: harness.mirror,
            store: ShareImportStore(cacheRootURL: self.root.appendingPathComponent("ImportQueue", isDirectory: true))
        )
        let uploader = MobileSegmentUploader(transferEngine: harness.engine, store: store)
        func dropCommit(_ sendState: OnThisPhoneSendState) throws -> @MainActor () async -> OwnerDropOutcome {
            try XCTUnwrap(makeDropCommit(
                for: OnThisPhoneDropControllerTests.item(
                    id: OnThisPhoneItemID.transferIDString(itemID: id, source: .watch), sourceKind: .audio, sendState: sendState
                ),
                share: share,
                transferEngine: harness.engine,
                mobileSegmentUploader: uploader,
                removeWatchStaging: { cleared.ids.append($0) }
            ))
        }
        let commit = try dropCommit(.savedOnThisPhone)
        let ending = Task { await commit() }
        try await Task.sleep(for: .milliseconds(200))
        gate.signal()

        let outcome = await ending.value
        XCTAssertEqual(outcome, .alreadyInJournal)
        let known = try dropCommit(.inYourJournal)
        let outcomeOfKnown = await known()
        XCTAssertEqual(outcomeOfKnown, .removed, "a row that said it was in the journal has nothing new to say")
        XCTAssertEqual(cleared.ids, [])
    }

    /// The owner can confirm a drop on a row that is older than what has happened to the item since.
    func testAConfirmedDropGoesByHowTheItemStandsNow() async throws {
        self.answer(400)
        for (isSent, outcome) in [(false, OwnerDropOutcome.waitingAgain), (true, .alreadyInJournal)] {
            let harness = makeTransferCutoverHarness(
                rootURL: self.root.appendingPathComponent("spool \(isSent)", isDirectory: true),
                sessionConfiguration: makeTransferTestURLSessionConfiguration(),
                endpointResolver: TransferEndpointResolverStub(.available(Self.endpoint)),
                bodyBuilder: TransferCutoverDispatchTests.shareBodyBuilder
            )
            let engine = harness.engine
            try await engine.initialize()
            let id = try await self.add("note", to: engine)
            if isSent {
                await engine.enableDispatch()
                try await transferTestWaitFor("it goes") { await engine.itemSnapshot(itemID: id) == nil }
            }

            let controller = OnThisPhoneDropController(window: .zero)
            controller.requestDrop(
                of: OnThisPhoneDropControllerTests.item(
                    id: id.uuidString, sourceKind: .share, sendState: .needsAttention, retryAvailable: true
                ),
                descriptor: "note.txt",
                share: ShareTransferHolder(
                    transferEngine: engine, mirror: harness.mirror,
                    store: ShareImportStore(cacheRootURL: self.root.appendingPathComponent("ImportQueue \(isSent)", isDirectory: true))
                ),
                transferEngine: engine,
                mobileSegmentUploader: MobileSegmentUploader(
                    transferEngine: engine,
                    store: MobileSegmentStore(rootURL: self.root.appendingPathComponent("MobileSegment \(isSent)", isDirectory: true))
                )
            )
            for _ in 0..<1000 where controller.notice == nil { try await Task.sleep(for: .milliseconds(5)) }

            XCTAssertEqual(controller.notice?.outcome, outcome)
            let isHere = await self.isHere(id, engine)
            XCTAssertEqual(isHere, !isSent)
            let held = await engine.heldForDropIDs
            XCTAssertEqual(held, [])
            await engine.pause()
        }
    }

    /// Every kind of row that can be dropped tells an answer about the journal from one about the item.
    func testAnItemTheJournalCannotTakeRightNowHasNoDrop() async throws {
        let engine = self.notLoaded()
        for (reasonCode, canDrop) in [("journal_write_failed", false), ("envelope_invalid", true)] {
            func snapshot(_ manifest: TransferManifest) -> TransferItemSnapshot {
                var manifest = manifest
                manifest.attention = TransferAttentionInfo(
                    reason: TransferAttentionReason.httpClientErrorCode, shortDetail: "", movedAt: Date(),
                    journalReasonCode: reasonCode
                )
                return TransferItemSnapshot(manifest: manifest, state: .attention, attempts: 1, refusalPaced: false)
            }
            func recording(_ source: String) -> TransferManifest {
                TransferManifest(
                    itemID: UUID(), source: source, createdAt: Date(),
                    priority: TransferPriorityInputs(basePriority: .normal, sourceKey: source),
                    payloadParts: [ObserverAudioTransferEnqueuer.audioPart()],
                    endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest"),
                    meta: .object([:])
                )
            }

            let shared = await ShareTransferSnapshotMapper.items(
                snapshots: [snapshot(TransferCutoverDispatchTests.shareManifest(itemID: UUID(), index: 1))], engine: engine
            )
            let watch = await ObserverAudioTransferSnapshotMapper.items(
                snapshots: [snapshot(recording(ObserverAudioTransferSource.watch))], source: .watch, engine: engine
            )
            let phone = await ObserverAudioTransferSnapshotMapper.mobileSegmentItems(
                snapshots: [snapshot(recording(ObserverAudioTransferSource.mobileSegment))], engine: engine
            )
            XCTAssertEqual([shared, watch, phone].map { $0.map(\.canDrop) }, [[canDrop], [canDrop], [canDrop]], reasonCode)
        }
    }

    /// An upload already under way can still put the item in the journal, so the owner is told what became of it.
    func testAnUploadUnderWayDecidesHowTheDropEnded() async throws {
        for (status, expected) in [(400, OwnerDropOutcome.alreadyInJournal), (500, .removed)] {
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            self.answer(status, after: gate)
            let engine = try await self.launch()
            await engine.enableDispatch()
            let id = try await self.add("note \(status)", to: engine)
            try await transferTestWaitFor("it is under way") { TransferURLProtocol.requests.count > 0 }
            await engine.holdForDrop(itemID: id)

            let ended = OSAllocatedUnfairLock<OwnerDropOutcome?>(initialState: nil)
            let commit = Task {
                let outcome = await engine.commitDrop(itemID: id)
                ended.withLock { $0 = outcome }
            }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertNil(ended.withLock { $0 }, "\(status): it waits for the answer")
            gate.signal()
            await commit.value

            XCTAssertEqual(ended.withLock { $0 }, expected, "\(status)")
            let isHere = await self.isHere(id, engine)
            XCTAssertFalse(isHere, "\(status)")
            let held = await engine.heldForDropIDs
            XCTAssertEqual(held, [])
            await engine.pause()
            TransferURLProtocol.reset()
        }
    }
}

/// Lets `free` questions through and keeps the next waiting until it is opened.
private actor TestGate {
    private var free: Int
    private var waiter: CheckedContinuation<Void, Never>?
    private var isOpen = false
    var isWaiting: Bool { self.waiter != nil }

    init(free: Int = 0) { self.free = free }

    func pass() async {
        guard !self.isOpen, self.waiter == nil else { return }
        guard self.free == 0 else {
            self.free -= 1
            return
        }
        await withCheckedContinuation { self.waiter = $0 }
    }

    func open() {
        self.isOpen = true
        self.waiter?.resume()
        self.waiter = nil
    }
}

/// The first question picks the item. The second is asked once its body is ready, right before it goes.
private nonisolated final class GatedResolver: TransferEndpointResolver {
    private let gate = TestGate(free: 1)
    private let endpoint: TransferResolvedEndpoint

    init(endpoint: TransferResolvedEndpoint) {
        self.endpoint = endpoint
    }

    var isWaiting: Bool { get async { await self.gate.isWaiting } }
    func open() async { await self.gate.open() }

    func resolve(_: TransferEndpointDescriptor) async -> TransferEndpointResolution {
        await self.gate.pass()
        return .available(self.endpoint)
    }
}

private nonisolated final class GatedProbe: ResumableImportCapabilityProbing {
    private let gate = TestGate()

    var isWaiting: Bool { get async { await self.gate.isWaiting } }
    func open() async { await self.gate.open() }

    func capability(for _: TransferResolvedEndpoint, journalVersion _: String?) async -> ResumableImportCapabilityResult {
        await self.gate.pass()
        return .supported(ResumableImportConfig(thresholdBytes: 1, chunkBytes: 65_536, maxFileBytes: 1_000_000_000))
    }

    func markUnsupported(for _: TransferResolvedEndpoint, journalVersion _: String?) async {}
    func invalidate() async {}
}
