// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Crypto
import Foundation
import Network
import os
import XCTest

nonisolated final class ResumableImportUploadTests: XCTestCase {
    private var tempDirectory = FileManager.default.temporaryDirectory

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResumableImportUploadTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        TransferURLProtocol.reset()
    }

    override func tearDown() {
        TransferURLProtocol.reset()
        try? FileManager.default.removeItem(at: self.tempDirectory)
        super.tearDown()
    }

    // MARK: - Capability gate & threshold

    @MainActor
    func testBelowAdvertisedThresholdUsesSinglePostSaveAndAtThresholdUsesResumable() async throws {
        let smallID = Self.uuid(1)
        let largeID = Self.uuid(2)
        let smallPayload = Self.deterministicData(count: 8 * 1024, seed: 1)
        let largePayload = Self.deterministicData(count: 150 * 1024, seed: 2)
        let largeSHA = ResumableFileReader.sha256Hex(of: largePayload)

        let state = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 128 * 1024,
            chunkBytes: 64 * 1024
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }

        let engine = self.makeEngine()
        let delivered = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        await engine.registerDeliveredHook(sourceKey: ObserverAudioTransferSource.share) { manifest, _ in
            delivered.withLock { $0.append(manifest.itemID) }
        }
        try await engine.start()

        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: smallID, filename: "small.bin", byteCount: smallPayload.count),
            payloads: ["file": smallPayload]
        )
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: largeID, filename: "large.bin", byteCount: largePayload.count),
            payloads: ["file": largePayload]
        )

        try await transferTestWaitFor("both small and large delivered") {
            delivered.withLock { $0.count == 2 }
        }

        let snapshot = state.withLock { $0 }
        XCTAssertEqual(snapshot.saveCount, 1)
        XCTAssertEqual(snapshot.createCount, 1)
        XCTAssertEqual(snapshot.putOffsets, [0, 64 * 1024, 128 * 1024])
        XCTAssertEqual(snapshot.commitCount, 1)
        XCTAssertEqual(snapshot.startCount, 2)
        XCTAssertEqual(snapshot.assembledSHA256[largeID.uuidString.lowercased()], largeSHA)
        XCTAssertEqual(snapshot.lastCreateDeviceNoun, "ipad")
        XCTAssertEqual(snapshot.lastCreateImportedVia, ShareImportOrigin.importedVia)
        let advertisedThreshold = await engine.snapshot().advertisedResumableThresholdBytes
        XCTAssertEqual(advertisedThreshold, 128 * 1024)
        await engine.pause()
    }

    @MainActor
    func testOlderJournalWithoutCapabilityFallsBackSilentlyToSinglePostSave() async throws {
        let itemID = Self.uuid(3)
        let payload = Self.deterministicData(count: 200 * 1024, seed: 3)

        let state = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: false,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }

        let engine = self.makeEngine()
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "archive.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        try await transferTestWaitFor("fallback save delivered") {
            await engine.snapshot().counters.deliveredCount == 1
        }

        let snapshot = state.withLock { $0 }
        XCTAssertEqual(snapshot.saveCount, 1)
        XCTAssertEqual(snapshot.createCount, 0)
        XCTAssertEqual(snapshot.putOffsets, [])
        await engine.pause()
    }

    @MainActor
    func testAttachedNotesWaitForJournalUpgradeOnBothUploadPathsWhilePlainFilesDrain() async throws {
        let smallID = Self.uuid(70)
        let largeID = Self.uuid(71)
        let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 65536, chunkBytes: 65536
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }
        let engine = self.makeEngine()
        try await engine.start()
        for (id, filename, bytes) in [(smallID, "Small.solnote", 30), (largeID, "Large.solnote", 80000), (Self.uuid(72), "Plain.md", 50)] {
            _ = try await engine.enqueue(
                manifest: self.shareFileManifest(itemID: id, filename: filename, byteCount: bytes),
                payloads: ["file": Self.deterministicData(count: bytes, seed: 7)]
            )
        }
        try await transferTestWaitFor("only the plain file delivered") {
            let counters = await engine.snapshot().counters
            return counters.attentionCount == 2 && counters.deliveredCount == 1
        }
        XCTAssertEqual(state.withLock { $0.saveCount }, 1)
        XCTAssertEqual(state.withLock { $0.createCount }, 0)
        for id in [smallID, largeID] {
            let held = await engine.itemSnapshot(itemID: id)
            XCTAssertEqual(held?.manifest.attention?.ownerFailureReason, AppStrings.ios_share_updatejournal())
            let original = await engine.payloadFileURL(itemID: id, partID: "file")
            XCTAssertNotNil(original)
        }
        state.withLock { $0.advertiseAttachedNotes = true }
        for id in [smallID, largeID] {
            let retried = try await engine.retryAttention(itemID: id)
            XCTAssertTrue(retried)
        }
        try await transferTestWaitFor("both notes delivered after upgrade") {
            await engine.snapshot().counters.deliveredCount == 3
        }
        XCTAssertEqual(state.withLock { $0.saveCount }, 2)
        XCTAssertEqual(state.withLock { $0.createCount }, 1)
        await engine.pause()
    }

    @MainActor
    func testAttachedNoteSavedOnPriorJournalRequiresFreshSaveAfterPairingSwitch() async throws {
        let id = Self.uuid(73)
        let bytes = Data("note with one drawing".utf8)
        var manifest = self.shareFileManifest(itemID: id, filename: "Switched.solnote", byteCount: bytes.count)
        manifest.saveThenStart = TransferSaveThenStartState(
            phase: .startPending, savedPath: "/imports/first-home", savedTimestamp: "20261125_120100",
            savedInstanceID: "prior-journal", recommendedAction: "start", serverSource: "document"
        )
        let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: false, thresholdBytes: 65536, chunkBytes: 65536
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }
        let engine = self.makeEngine()
        try await engine.start()
        _ = try await engine.enqueue(manifest: manifest, payloads: ["file": bytes])
        try await transferTestWaitFor("note held for the newly paired journal") {
            await engine.snapshot().counters.attentionCount == 1
        }
        XCTAssertEqual(state.withLock { $0.startCount }, 0)
        XCTAssertEqual(state.withLock { $0.saveCount }, 0)
        let held = await engine.itemSnapshot(itemID: id)
        XCTAssertEqual(held?.manifest.saveThenStart?.phase, .savePending)
        XCTAssertNil(held?.manifest.saveThenStart?.savedPath)
        await engine.pause()
    }

    @MainActor
    func testUnprobed405OnCreateFallsBackSilentlyToSinglePostSave() async throws {
        let itemID = Self.uuid(4)
        let payload = Self.deterministicData(count: 150 * 1024, seed: 4)
        let saveCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let startCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let createCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        TransferURLProtocol.handler = { request, _ in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", ImporterServerURL.uploadsPath):
                createCount.withLock { $0 += 1 }
                return (Self.response(for: request, statusCode: 405), Data())
            case ("POST", ImporterServerURL.savePath):
                saveCount.withLock { $0 += 1 }
                return (
                    Self.response(for: request, statusCode: 200),
                    Data(#"{"status":"staged","client_item_id":"prior","replay":false,"recommended_action":"start","path":"/imports/fallback","timestamp":"20261125_120000"}"#.utf8)
                )
            case ("POST", ImporterServerURL.startPath):
                startCount.withLock { $0 += 1 }
                return (Self.response(for: request, statusCode: 200),
                        Data(#"{"status":"ok","task_id":"fallback","import_id":"20261125_120000"}"#.utf8))
            default:
                XCTFail("Unexpected request \(request.httpMethod ?? "") \(request.url?.path ?? "")")
                return (Self.response(for: request, statusCode: 404), Data())
            }
        }

        let stubProbe = StaticResumableProbe(result: .supported(ResumableImportConfig(
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            maxFileBytes: ResumableImportDefaults.maxFileBytes
        )))
        let engine = self.makeEngine(probe: stubProbe)
        try await engine.start()

        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "old.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        try await transferTestWaitFor("405 fallback delivered") {
            await engine.snapshot().counters.deliveredCount == 1
        }

        XCTAssertEqual(createCount.withLock { $0 }, 1)
        XCTAssertEqual(saveCount.withLock { $0 }, 1)
        XCTAssertEqual(startCount.withLock { $0 }, 1)
        let marked = await stubProbe.markedUnsupportedCount
        XCTAssertEqual(marked, 1)
        await engine.pause()
    }

    // MARK: - Pre-upload deduplication

    @MainActor
    func testCreateAlreadyStagedUnwrapsSaveResponseAndRunsStart() async throws {
        let itemID = Self.uuid(5)
        let payload = Self.deterministicData(count: 150 * 1024, seed: 5)
        let startCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let putCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        TransferURLProtocol.handler = { request, _ in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", ImporterServerURL.uploadsPath):
                let body = """
                {
                  "status": "already_staged",
                  "replay": true,
                  "save_response": {
                    "status": "staged",
                    "replay": true,
                    "client_item_id": "\(itemID.uuidString.lowercased())",
                    "recommended_action": "start",
                    "path": "/imports/20261125_120001/export.zip",
                    "timestamp": "20261125_120001"
                  }
                }
                """
                return (Self.response(for: request, statusCode: 200), Data(body.utf8))
            case ("POST", ImporterServerURL.startPath):
                startCount.withLock { $0 += 1 }
                return (Self.response(for: request, statusCode: 200), Data(#"{"status":"ok","task_id":"task-staged","import_id":"20261125_120001"}"#.utf8))
            case ("PUT", _):
                putCount.withLock { $0 += 1 }
                return (Self.response(for: request, statusCode: 500), Data())
            default:
                return (Self.response(for: request, statusCode: 404), Data())
            }
        }

        let engine = self.makeEngine(probe: StaticResumableProbe(result: .supported(ResumableImportConfig(
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            maxFileBytes: ResumableImportDefaults.maxFileBytes
        ))))
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "export.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        try await transferTestWaitFor("already_staged started and delivered") {
            await engine.snapshot().counters.deliveredCount == 1
        }
        XCTAssertEqual(putCount.withLock { $0 }, 0)
        XCTAssertEqual(startCount.withLock { $0 }, 1)
        await engine.pause()
    }

    @MainActor
    func testCreateAlreadyImportedCompletesWithoutUploadingBytes() async throws {
        let itemID = Self.uuid(6)
        let payload = Self.deterministicData(count: 150 * 1024, seed: 6)
        let deliveredKinds = OSAllocatedUnfairLock<[TransferSuccessKind]>(initialState: [])

        TransferURLProtocol.handler = { request, _ in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, ImporterServerURL.uploadsPath)
            let body = #"{"status":"already_imported","import_id":"20261125_120002","reason_code":"invalid_operation_for_state","kind":"already_imported"}"#
            return (Self.response(for: request, statusCode: 200), Data(body.utf8))
        }

        let journal = JournalDeliveryFixture(paired: "journal-A", self)
        let engine = self.makeEngine(probe: StaticResumableProbe(result: .supported(ResumableImportConfig(
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            maxFileBytes: ResumableImportDefaults.maxFileBytes
        ))), journalDeliveries: journal.record)
        await engine.registerDeliveredHook(sourceKey: ObserverAudioTransferSource.share) { _, kind in
            deliveredKinds.withLock { $0.append(kind) }
        }
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "dup.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        try await transferTestWaitFor("already_imported delivered") {
            deliveredKinds.withLock { $0.count == 1 }
        }
        XCTAssertEqual(
            deliveredKinds.withLock { $0.first },
            .alreadyStartedOrComplete(serverPath: nil, serverTimestamp: "20261125_120002")
        )
        try await transferTestWaitFor("an import it already had counts") { await journal.hasTakenIn }
        await engine.pause()
    }

    func testCreateNeedsMatchingSessionOrCompleteDuplicateEvidence() {
        let id = Self.uuid(22)
        func create(_ json: String, code: Int = 200) -> ResumableUploadCreateResponse? {
            ResumableUploadWireDecoder.decodeCreateResponse(from: Data(json.utf8), http: code, itemID: id, total: 4_294_967_296)
        }
        let dup = #"{"status":"already_imported","reason_code":"invalid_operation_for_state","kind":"already_imported","import_id":null}"#
        XCTAssertNotNil(create(dup))
        XCTAssertNil(create(dup.replacingOccurrences(of: "{", with: #"{"client_item_id":"other","#)))
        XCTAssertNil(create(dup, code: 201))
        XCTAssertNil(create(dup.replacingOccurrences(of: "null", with: "1")))
        XCTAssertNil(create(dup.replacingOccurrences(of: #","import_id":null"#, with: "")))
        let item = id.uuidString.lowercased()
        let session = #"{"status":"open","upload_id":"u","client_item_id":"\#(item)","total_bytes":4294967296,"next_offset":1,"chunk_bytes":65536}"#
        XCTAssertNotNil(create(session))
        XCTAssertNil(create(session, code: 201))
        func reopen(_ upload: String, _ next: Int64, code: Int) -> ResumableUploadCreateResponse? {
            let body = #"{"status":"open","upload_id":"\#(upload)","client_item_id":"\#(item)","total_bytes":8192,"next_offset":\#(next),"chunk_bytes":65536}"#
            return ResumableUploadWireDecoder.decodeCreateResponse(
                from: Data(body.utf8), http: code, itemID: id, total: 8192, previousID: "old", previousOffset: 8192
            )
        }
        XCTAssertNil(reopen("other", 8192, code: 200))
        XCTAssertNil(reopen("old", 0, code: 200))
        XCTAssertNotNil(reopen("old", 8192, code: 200))
        XCTAssertNotNil(reopen("replacement", 0, code: 201))
        XCTAssertNil(reopen("old", 0, code: 201))
        XCTAssertNil(ResumableUploadWireDecoder.decodeStatusResponse(
            from: Data(session.utf8), expected: "u", itemID: id, total: 4_294_967_296, minimum: 2
        ))
        XCTAssertNil(create(session.replacingOccurrences(of: item, with: "other")))
        for value in ["true", "1.5", "-1", "4294967297", "9223372036854775808"] {
            XCTAssertNil(create(session.replacingOccurrences(of: #""next_offset":1"#, with: #""next_offset":\#(value)"#)))
        }
    }

    func testConflictingProofsNeverDeliverOrStart() {
        let id = Self.uuid(24)
        let staged = #"{"status":"staged","client_item_id":"other","replay":false,"recommended_action":"start","timestamp":"20261125_120200","path":"p"}"#
        func classify(_ json: String, _ code: Int, _ phase: TransferEndpointPhase) -> TransferOutcome {
            TransferHTTPClassifier.classify(result: TransferHTTPResult(statusCode: code, data: Data(json.utf8)),
                                            endpointPhase: phase, itemID: id)
        }
        guard case .continueWithStart(let saved) = classify(staged, 200, .save) else {
            return XCTFail("a hash match can reuse an earlier staged item")
        }
        for path in [#" /journal/imports/20261125_120201/doc\name "#, #"C:\journal\imports\20261125_120201\file"#] {
            XCTAssertFalse(ImportReply.matchesStagedPath(path, timestamp: "20261125_120200"))
            XCTAssertTrue(ImportReply.matchesStagedPath(path, timestamp: "20261125_120201"))
        }
        let start = TransferEndpointPhase.start(saveResult: saved)
        let refusal = #"{"reason_code":"invalid_operation_for_state","detail":"content already imported"}"#
        for outcome in [
            classify(staged.replacingOccurrences(of: #""p""#, with: #""/journal/imports/20261125_120201/item""#), 200, .save),
            classify(staged.replacingOccurrences(of: "false", with: "true"), 200, .save),
            classify(staged.replacingOccurrences(of: "{", with: #"{"import_id":"20261125_120201","#), 200, .save),
            classify(refusal, 400, .save), classify(refusal, 400, start),
            classify(#"{"status":"ok","task_id":"t","import_id":"20261125_120201"}"#, 200, start),
            classify(#"{"status":"ok","task_id":" ","import_id":"20261125_120200"}"#, 200, start)
        ] {
            guard case .terminalAttention = outcome else { return XCTFail("unexpected progress \(outcome)") }
        }
    }

    @MainActor
    func testRepeatedChunkRewindPausesWithCheckedCursorAndResumes() async throws {
        try await self.exerciseRewinds(atCommit: false)
    }

    @MainActor
    func testRepeatedIncompleteCommitPausesWithCheckedCursorAndResumes() async throws {
        try await self.exerciseRewinds(atCommit: true)
    }

    @MainActor
    /// The port goes just as an import is about to send its first part. Nothing was sent, so that
    /// is no attempt, and the import reads as paused.
    func testAnImportWaitsWithoutAnAttemptWhileThePortIsNotOurs() async throws {
        let id = Self.uuid(27)
        let payload = Self.deterministicData(count: 131072, seed: 27)
        let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 1, chunkBytes: 65536
        ))
        let isOurs = OSAllocatedUnfairLock(initialState: true)
        let loopback = LoopbackGuard(
            isOurs: { _ in isOurs.withLock { $0 } },
            time: LoopbackBackgroundTime(system: .init(begin: { _ in 1 }, end: { _ in })),
            allowsAnyPort: false
        )
        loopback.appMoved(toBackground: false)
        _ = loopback.bound(port: try XCTUnwrap(Self.endpoint().baseURL.port))
        let parts = OSAllocatedUnfairLock(initialState: 0)
        let hasGone = OSAllocatedUnfairLock(initialState: false)
        TransferURLProtocol.handler = { request, body in
            if request.httpMethod == "PUT" { parts.withLock { $0 += 1 } }
            let answer = Self.handleMockJournal(request: request, body: body, state: state)
            let isNow = hasGone.withLock { hasGone in
                guard !hasGone, state.withLock({ !$0.sessions.isEmpty }) else { return false }
                hasGone = true
                return true
            }
            if isNow {
                isOurs.withLock { $0 = false }
                loopback.appMoved(toBackground: true)
            }
            return answer
        }
        let engine = self.makeEngine(loopback: loopback)
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.shareFileManifest(itemID: id, filename: "made-up.zip", byteCount: payload.count),
                                     payloads: ["file": payload])
        try await transferTestWaitFor("paused") {
            await engine.itemSnapshot(itemID: id)?.resumableProgress?.phase == .paused
        }
        XCTAssertEqual(parts.withLock { $0 }, 0)
        let attempts = await engine.attemptCountByItemID[id]
        XCTAssertNil(attempts, "it counted as an attempt")

        isOurs.withLock { $0 = true }
        try await transferTestWaitFor("delivered once the port is ours", timeout: .seconds(10)) {
            await engine.snapshot().counters.deliveredCount == 1
        }
        XCTAssertEqual(state.withLock { $0.assembledSHA256[id.uuidString.lowercased()] }, ResumableFileReader.sha256Hex(of: payload))
        XCTAssertEqual(state.withLock { $0.startCount }, 1)
        await engine.pause()
    }

    /// iOS has called time and nothing else keeps the app running. The import is refused before its
    /// first request, or once the journal has begun the upload. Nothing was sent, so that is no
    /// attempt, and no timer runs. It goes on when there is a reason.
    @MainActor
    func testAnImportRefusedAfterTheCallWaitsWithoutATimer() async throws {
        for isUnderWay in [false, true] {
            let what = isUnderWay ? "under way" : "not begun"
            let id = Self.uuid(isUnderWay ? 29 : 28)
            let payload = Self.deterministicData(count: 131072, seed: 28)
            let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
                advertiseCapability: true, thresholdBytes: 1, chunkBytes: 65536
            ))
            let time = LoopbackFakeTime()
            let callsNext = OSAllocatedUnfairLock(initialState: false)
            let loopback = LoopbackGuard(
                isOurs: { _ in
                    // While the port is looked at for the first part, with nothing running.
                    let isNow = callsNext.withLock { isNow in
                        defer { isNow = false }
                        return isNow
                    }
                    if isNow { await time.call() }
                    return true
                },
                time: time.time,
                allowsAnyPort: false
            )
            let port = try XCTUnwrap(Self.endpoint().baseURL.port)
            _ = loopback.bound(port: port)
            loopback.appMoved(toBackground: false)
            if !isUnderWay {
                loopback.appMoved(toBackground: true)
                let pass = try await loopback.pass(for: URL(string: "http://127.0.0.1:\(port)/made-up"))
                time.call()
                pass.end()
            }
            let requests = OSAllocatedUnfairLock(initialState: 0)
            let parts = OSAllocatedUnfairLock(initialState: 0)
            let hasLeft = OSAllocatedUnfairLock(initialState: !isUnderWay)
            TransferURLProtocol.handler = { request, body in
                requests.withLock { $0 += 1 }
                if request.httpMethod == "PUT" { parts.withLock { $0 += 1 } }
                let answer = Self.handleMockJournal(request: request, body: body, state: state)
                let leaves = hasLeft.withLock { hasLeft in
                    guard !hasLeft, state.withLock({ !$0.sessions.isEmpty }) else { return false }
                    hasLeft = true
                    return true
                }
                if leaves {
                    loopback.appMoved(toBackground: true)
                    callsNext.withLock { $0 = true }
                }
                return answer
            }
            let clock = FakeTransferClock(wall: Date())
            let engine = self.makeEngine(
                spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent(what, isDirectory: true)),
                loopback: loopback,
                clock: clock
            )
            try await engine.start()
            _ = try await engine.enqueue(manifest: self.shareFileManifest(itemID: id, filename: "made-up.zip", byteCount: payload.count),
                                         payloads: ["file": payload])
            try await transferTestWaitFor("held: \(what)") { await engine.snapshot().endpointHeld }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(parts.withLock { $0 }, 0, what)
            if !isUnderWay { XCTAssertEqual(requests.withLock { $0 }, 0, what) }
            let attempts = await engine.attemptCountByItemID[id]
            XCTAssertNil(attempts, "\(what): it counted as an attempt")
            let phase = await engine.itemSnapshot(itemID: id)?.resumableProgress?.phase
            if isUnderWay { XCTAssertEqual(phase, .paused) }
            XCTAssertEqual(clock.sleepDurations, [], "\(what): a timer ran")

            let reason = loopback.reason(.finishSyncing)
            reason.begin()
            try await transferTestWaitFor("delivered: \(what)") {
                await engine.snapshot().counters.deliveredCount == 1
            }
            XCTAssertEqual(state.withLock { $0.assembledSHA256[id.uuidString.lowercased()] }, ResumableFileReader.sha256Hex(of: payload), what)
            XCTAssertEqual(state.withLock { $0.startCount }, 1, what)
            await engine.pause()
            reason.end()
        }
    }

    private func exerciseRewinds(atCommit: Bool) async throws {
        let id = Self.uuid(26)
        let payload = Self.deterministicData(count: 131072, seed: 26)
        let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 1, chunkBytes: 65536
        ))
        let limit = atCommit ? 4 : 5
        let rewinds = OSAllocatedUnfairLock(initialState: 0)
        TransferURLProtocol.handler = { request, body in
            let conflict = atCommit
                ? request.url?.path.hasSuffix("/commit") == true
                : request.httpMethod == "PUT" && request.url?.query == "offset=65536"
            if conflict, rewinds.withLock({ count in
                guard count <= limit else { return false }
                count += 1
                return true
            }) {
                state.withLock { $0.sessions["upload-1"]?.buffer.removeAll() }
                let reply = atCommit ? #"{"reason_code":"incomplete_upload","next_offset":65536}"# : ""
                return (Self.response(for: request, statusCode: 409), Data(reply.utf8))
            }
            return Self.handleMockJournal(request: request, body: body, state: state)
        }
        let spool = self.makeSpool()
        let engine = self.makeEngine(spool: spool, retrySteps: [60])
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.shareFileManifest(itemID: id, filename: "rewind.zip", byteCount: payload.count),
                                     payloads: ["file": payload])
        try await transferTestWaitFor("rewinds bounded") {
            await engine.itemSnapshot(itemID: id)?.resumableProgress?.phase == .paused
        }
        let url = await engine.payloadFileURL(itemID: id, partID: "file")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(url)), payload)
        await engine.pause()
        XCTAssertEqual(rewinds.withLock { $0 }, limit)
        XCTAssertEqual(state.withLock { $0.startCount + $0.commitCount }, 0)
        XCTAssertEqual(try spool.initialize(now: Self.baseDate).queued.first?.manifest.saveThenStart?.resumable?.remoteOffset, 0)

        let resumed = self.makeEngine(spool: spool)
        try await resumed.start()
        await resumed.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        try await transferTestWaitFor("one more rewind, then progress") {
            await resumed.snapshot().counters.deliveredCount == 1
        }
        XCTAssertEqual(rewinds.withLock { $0 }, limit + 1)
        XCTAssertEqual(state.withLock { $0.assembledSHA256[id.uuidString.lowercased()] }, ResumableFileReader.sha256Hex(of: payload))
        XCTAssertEqual(state.withLock { $0.startCount }, 1)
        await resumed.pause()
    }

    @MainActor
    func testRefusalAndForeignDuplicateAtCommitKeepBytes() async throws {
        for (index, refusal) in [
            #"{"reason_code":"invalid_operation_for_state"}"#,
            #"{"reason_code":"invalid_operation_for_state","kind":"already_imported","client_item_id":"other"}"#
        ].enumerated() {
            let id = Self.uuid(28)
            let payload = Self.deterministicData(count: 65536, seed: 28)
            let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
                advertiseCapability: true, thresholdBytes: 1, chunkBytes: 65536
            ))
            TransferURLProtocol.handler = { request, body in
                if request.url?.path.hasSuffix("/commit") == true {
                    state.withLock { $0.commitCount += 1 }
                    return (Self.response(for: request, statusCode: 400), Data(refusal.utf8))
                }
                return Self.handleMockJournal(request: request, body: body, state: state)
            }
            let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("refusal-\(index)"))
            let engine = self.makeEngine(spool: spool)
            try await engine.start()
            _ = try await engine.enqueue(manifest: self.shareFileManifest(itemID: id, filename: "held.zip", byteCount: payload.count),
                                         payloads: ["file": payload])
            try await transferTestWaitFor("commit refused") {
                await engine.snapshot().counters.attentionCount == 1
            }
            let url = await engine.payloadFileURL(itemID: id, partID: "file")
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(url)), payload)
            XCTAssertEqual(state.withLock { $0.commitCount }, 1)
            XCTAssertEqual(state.withLock { $0.startCount }, 0)
            await engine.pause()
        }
    }

    @MainActor
    func testLostDeferredDuplicateCanReplaceSessionButNeedsCommitProof() async throws {
        let id = Self.uuid(27)
        let payload = Self.deterministicData(count: 65536, seed: 27)
        let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 1, chunkBytes: 65536
        ))
        TransferURLProtocol.handler = { request, body in
            if request.url?.path.hasSuffix("/commit") == true {
                let count = state.withLock { journal in
                    journal.commitCount += 1
                    XCTAssertEqual(journal.sessions.values.first?.buffer, payload)
                    journal.sessions.removeAll()
                    return journal.commitCount
                }
                // A lost non-5xx commit reply leaves neither a partial nor a recent success.
                if count == 1 { return (Self.response(for: request, statusCode: 503), Data()) }
                let duplicate = #"{"reason_code":"invalid_operation_for_state","kind":"already_imported"}"#
                return (Self.response(for: request, statusCode: 400), Data(duplicate.utf8))
            }
            return Self.handleMockJournal(request: request, body: body, state: state)
        }
        let spool = self.makeSpool()
        let engine = self.makeEngine(spool: spool, retrySteps: [60])
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.shareFileManifest(itemID: id, filename: "deferred.zip", byteCount: payload.count),
                                     payloads: ["file": payload])
        try await transferTestWaitFor("lost commit paused") {
            await engine.itemSnapshot(itemID: id)?.resumableProgress?.phase == .paused
        }
        let url = await engine.payloadFileURL(itemID: id, partID: "file")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(url)), payload)
        await engine.pause()
        let resumed = self.makeEngine(spool: spool)
        try await resumed.start()
        await resumed.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        try await transferTestWaitFor("replacement session proved duplicate") {
            await resumed.snapshot().counters.deliveredCount == 1
        }
        let result = state.withLock { $0 }
        XCTAssertEqual(result.createCount, 2)
        XCTAssertEqual(result.commitCount, 2)
        XCTAssertEqual(result.startCount, 0)
        XCTAssertTrue(result.deletedUploadIDs.isEmpty)
        await resumed.pause()
    }

    @MainActor
    func testFailedCommitReceiptWriteMustReopenBeforeStart() async throws {
        let id = Self.uuid(25)
        let fs = FailingManifestWriteFileSystem()
        fs.failingManifestItemID = id
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("Transfers"), fileSystem: fs)
        let payload = Self.deterministicData(count: 65536, seed: 25)
        let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 1, chunkBytes: 65536
        ))
        TransferURLProtocol.handler = { request, body in
            let reply = Self.handleMockJournal(request: request, body: body, state: state)
            if request.url?.path.hasSuffix("/commit") == true { fs.failManifestWrites = true }
            if request.url?.path == ImporterServerURL.startPath {
                XCTAssertEqual(state.withLock { $0.createCount }, 2, "no start on a volatile receipt")
            }
            return reply
        }
        let engine = self.makeEngine(spool: spool)
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.shareFileManifest(itemID: id, filename: "receipt.bin", byteCount: payload.count),
                                     payloads: ["file": payload])
        try await transferTestWaitFor("commit receipt recovered") {
            await engine.snapshot().counters.deliveredCount == 1
        }
        let results = state.withLock { $0 }
        XCTAssertEqual(results.commitCount, 1)
        XCTAssertEqual(results.startCount, 1)
        XCTAssertEqual(results.assembledSHA256[id.uuidString.lowercased()], ResumableFileReader.sha256Hex(of: payload))
        await engine.pause()
    }

    @MainActor
    func testJumpedReceiptKeepsBytesAndUnverifiedStatusCannotAuthorizeDelete() async throws {
        let id = Self.uuid(23)
        let payload = Self.deterministicData(count: 128 * 1024, seed: 23)
        let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 1, chunkBytes: 65536
        ))
        let checked = expectation(description: "checked old session before cancellation")
        let deleted = expectation(description: "must never delete the foreign session")
        deleted.isInverted = true
        TransferURLProtocol.handler = { request, body in
            let reply = Self.handleMockJournal(request: request, body: body, state: state)
            if request.httpMethod == "DELETE" { deleted.fulfill() }
            if request.httpMethod == "PUT" {
                return (reply.0, Data(#"{"upload_id":"upload-1","next_offset":131072,"total_bytes":131072,"complete":true}"#.utf8))
            }
            if request.httpMethod == "GET", request.url?.path.hasSuffix("/upload-1") == true {
                checked.fulfill()
                let foreign = String(decoding: reply.1, as: UTF8.self).replacingOccurrences(of: id.uuidString.lowercased(), with: "other")
                return (reply.0, Data(foreign.utf8))
            }
            return reply
        }
        let spool = self.makeSpool()
        let engine = self.makeEngine(spool: spool, retrySteps: [60])
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.shareFileManifest(itemID: id, filename: "jump.bin", byteCount: payload.count),
                                     payloads: ["file": payload])
        try await transferTestWaitFor("malformed receipt paused transfer") {
            await engine.itemSnapshot(itemID: id)?.resumableProgress?.phase == .paused
        }
        let url = await engine.payloadFileURL(itemID: id, partID: "file")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(url)), payload)
        XCTAssertEqual(try spool.initialize(now: Self.baseDate).queued.first?.manifest.saveThenStart?.resumable?.remoteOffset, 0)
        XCTAssertEqual(state.withLock { $0.commitCount + $0.startCount }, 0)
        await engine.drop(itemID: id)
        await fulfillment(of: [checked], timeout: 5)
        await fulfillment(of: [deleted], timeout: 0.5)
        XCTAssertTrue(state.withLock { $0.deletedUploadIDs.isEmpty })
        await engine.pause()
    }

    // MARK: - Chunk checksum retry, 409 offset resync (JSON + bodyless)

    @MainActor
    func testChunkChecksum422ResendsChunkAnd409OffsetMismatchAndBodyless409Resync() async throws {
        let itemID = Self.uuid(7)
        let payload = Self.deterministicData(count: 192 * 1024, seed: 7)
        let expectedSHA = ResumableFileReader.sha256Hex(of: payload)

        let state = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            injectChunkChecksum422AtOffsets: [0],
            injectBodyless409AtCallIndex: 3
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }

        let engine = self.makeEngine()
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "chunks.bin", byteCount: payload.count),
            payloads: ["file": payload]
        )

        try await transferTestWaitFor("recovered chunk checksum & 409 delivered") {
            await engine.snapshot().counters.deliveredCount == 1
        }

        let snap = state.withLock { $0 }
        // Offset 0 failed 422 once and was resent; offset 64K got bodyless 409 -> GET resync -> resumed cleanly.
        XCTAssertEqual(snap.putOffsets.filter { $0 == 0 }.count, 2)
        XCTAssertGreaterThanOrEqual(snap.statusGetCount, 1)
        XCTAssertEqual(snap.assembledSHA256[itemID.uuidString.lowercased()], expectedSHA)
        await engine.pause()
    }

    // MARK: - Resume across restart, network switch, and relay restart (0 confirmed chunks re-sent)

    @MainActor
    func testResumeAcrossAppRelaunchAndNetworkSwitchNeverResendsConfirmedChunks() async throws {
        let itemID = Self.uuid(8)
        let payload = Self.deterministicData(count: 256 * 1024, seed: 8)
        let expectedSHA = ResumableFileReader.sha256Hex(of: payload)

        let state = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            inject503AtPutOffsets: [128 * 1024]
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }

        let spool = self.makeSpool()
        let resolver = MutableEndpointResolver(endpoint: Self.endpoint(port: 19001, instanceID: "journal-A"))
        let engine1 = self.makeEngine(spool: spool, endpointResolver: resolver, retrySteps: [60])
        try await engine1.start()
        await engine1.noteNewConnectionEstablished(pairingIdentity: "pairing-A")

        _ = try await engine1.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "resume.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        // Wait until first 2 chunks (128 KiB) are confirmed and chunk 3 hits 503 -> paused.
        try await transferTestWaitFor("paused after 128 KiB") {
            guard let snap = await engine1.itemSnapshot(itemID: itemID) else { return false }
            return snap.resumableProgress?.bytesSent == 128 * 1024
                && snap.resumableProgress?.phase == .paused
                && snap.state == .queued
        }
        await engine1.pause()

        // Verify persisted manifest on disk carries uploadID, remoteOffset == 128 KiB, and uploadInstanceID.
        let persisted = try spool.initialize(now: Self.baseDate).queued.first
        XCTAssertEqual(persisted?.manifest.saveThenStart?.resumable?.remoteOffset, 128 * 1024)
        XCTAssertEqual(persisted?.manifest.saveThenStart?.resumable?.uploadInstanceID, "journal-A")
        XCTAssertNotNil(persisted?.manifest.saveThenStart?.resumable?.uploadID)
        XCTAssertEqual(persisted?.manifest.saveThenStart?.resumable?.wholeFileSHA256, expectedSHA)

        // Simulate app relaunch + network switch to a new local loopback port for the SAME journal instance.
        await resolver.switchTo(Self.endpoint(port: 19002, instanceID: "journal-A"))
        let engine2 = self.makeEngine(spool: spool, endpointResolver: resolver, retrySteps: [0.01])
        try await engine2.start()
        await engine2.noteNewConnectionEstablished(pairingIdentity: "pairing-A")

        try await transferTestWaitFor("resumed upload delivered on new engine & port") {
            await engine2.snapshot().counters.deliveredCount == 1
        }

        let snap = state.withLock { $0 }
        // Confirmed chunks at offsets 0 and 64 KiB were NEVER re-sent after relaunch/reconnect!
        XCTAssertEqual(snap.putOffsets.filter { $0 == 0 }.count, 1)
        XCTAssertEqual(snap.putOffsets.filter { $0 == 64 * 1024 }.count, 1)
        XCTAssertGreaterThanOrEqual(snap.statusGetCount, 1)
        XCTAssertEqual(snap.createCount, 1)
        XCTAssertEqual(snap.assembledSHA256[itemID.uuidString.lowercased()], expectedSHA)
        await engine2.pause()
    }

    func testSlowOrPartialReceiptsHoldTheReducedChunkSize() {
        let reduced = 512 * 1024
        var growth = ImportChunkGrowth(advertised: 4 * 1024 * 1024)
        for _ in 0..<6 {
            XCTAssertEqual(growth.afterReceipt(current: reduced, sent: reduced, confirmed: reduced, elapsed: .seconds(4)), reduced)
        }
        XCTAssertEqual(growth.afterReceipt(current: reduced, sent: reduced, confirmed: reduced, elapsed: .milliseconds(100)), reduced)
        XCTAssertEqual(growth.afterReceipt(current: reduced, sent: reduced, confirmed: reduced / 2, elapsed: .milliseconds(100)), reduced)
        XCTAssertEqual(growth.afterReceipt(current: reduced, sent: reduced, confirmed: reduced, elapsed: .milliseconds(100)), reduced)
        XCTAssertEqual(growth.afterReceipt(current: reduced, sent: reduced, confirmed: reduced, elapsed: .milliseconds(100)), 2 * reduced)
    }

    @MainActor
    func testInterruptedChunkReconcilesAcrossRestartAndRegrowsAfterFastReceipts() async throws {
        try await self.deliverAfterInterruptedChunk(nextRetrySteps: [0.01])
    }

    /// Its second try is due at the very moment it is planned, so no time is left to wait for.
    @MainActor
    func testAnUploadThatIsAlreadyDueAgainGoesOnAtOnce() async throws {
        try await self.deliverAfterInterruptedChunk(nextRetrySteps: [0.5, 0])
    }

    /// Asking for the connection takes longer here than the wait for the next try.
    @MainActor
    func testAnUploadThatComesDueWhileTheQueueIsLookedThroughGoesOn() async throws {
        try await self.deliverAfterInterruptedChunk(nextRetrySteps: [0.01], resolvingTakes: .milliseconds(30))
    }

    @MainActor
    private func deliverAfterInterruptedChunk(nextRetrySteps: [TimeInterval], resolvingTakes: Duration = .zero) async throws {
        let unit = 256 * 1024
        let id = Self.uuid(48)
        let payload = Self.deterministicData(count: 16 * unit, seed: 48)
        let journal = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 64 * 1024, chunkBytes: 4 * unit
        ))
        let attempts = OSAllocatedUnfairLock(initialState: [Int]())
        let loseStatus = OSAllocatedUnfairLock(initialState: true)
        let routeAvailable = OSAllocatedUnfairLock(initialState: true)
        TransferURLProtocol.handler = { request, body in
            if request.httpMethod == "GET", request.url?.path.contains("/uploads/") == true,
               loseStatus.withLock({ value in
                   let first = value
                   value = false
                   return first
               }) {
                throw URLError(.timedOut)
            }
            guard request.httpMethod == "PUT" else {
                return Self.handleMockJournal(request: request, body: body, state: journal)
            }
            let number = attempts.withLock { calls in
                calls.append(body.count)
                return calls.count
            }
            if number == 1 {
                _ = Self.handleMockJournal(request: request, body: body, state: journal)
                routeAvailable.withLock { $0 = false }
                throw URLError(.networkConnectionLost) // A late result from the retired route, after journal storage.
            }
            if number == 2 || number == 3 { throw URLError(number == 2 ? .networkConnectionLost : .timedOut) }
            return Self.handleMockJournal(request: request, body: body, state: journal)
        }
        let spool = self.makeSpool()
        let resolver = MutableEndpointResolver(endpoint: Self.endpoint(port: 19001, instanceID: "journal-A")) {
            routeAvailable.withLock { $0 }
        }
        let first = self.makeEngine(spool: spool, endpointResolver: resolver, retrySteps: [60])
        try await first.start()
        await first.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        _ = try await first.enqueue(
            manifest: self.shareFileManifest(itemID: id, filename: "relay.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )
        try await transferTestWaitFor("waiting for the lost acknowledgement") {
            await first.itemSnapshot(itemID: id)?.manifest.saveThenStart?.resumable?.interruptedChunkBytes == 4 * unit
        }
        await first.pause()
        let stored = try spool.initialize(now: Self.baseDate).queued.first?.manifest.saveThenStart?.resumable
        XCTAssertEqual(stored?.remoteOffset, 0)
        XCTAssertEqual(stored?.interruptedChunkBytes, 4 * unit)
        await resolver.switchTo(Self.endpoint(port: 19002, instanceID: "journal-A"), resolvingTakes: resolvingTakes)
        routeAvailable.withLock { $0 = true }
        let next = self.makeEngine(spool: spool, endpointResolver: resolver, retrySteps: nextRetrySteps)
        try await next.start()
        await next.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        try await transferTestWaitFor("delivered through the new relay connection") {
            await next.snapshot().counters.deliveredCount == 1
        }
        XCTAssertEqual(attempts.withLock { $0 }, [4, 4, 2, 1, 1, 2, 2, 4, 2].map { $0 * unit })
        let receipt = journal.withLock { $0 }
        XCTAssertEqual(receipt.putOffsets, [0, 4, 5, 6, 8, 10, 14].map { Int64($0 * unit) })
        XCTAssertEqual(receipt.createCount, 1)
        XCTAssertEqual(receipt.assembledSHA256[id.uuidString.lowercased()], ResumableFileReader.sha256Hex(of: payload))
        await next.pause()
    }

    /// It is due, but the journal is out of reach. Looking at it again and again wouldn't change that.
    @MainActor
    func testAnUploadThatIsDueButHeldIsNotLookedAtAgainAndAgain() async throws {
        let id = Self.uuid(49)
        let payload = Self.deterministicData(count: 128 * 1024, seed: 49)
        let journal = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 64 * 1024, chunkBytes: 64 * 1024
        ))
        let isReachable = OSAllocatedUnfairLock(initialState: true)
        let looks = OSAllocatedUnfairLock(initialState: 0)
        TransferURLProtocol.handler = { request, body in
            if request.httpMethod == "PUT" { throw URLError(.networkConnectionLost) }
            return Self.handleMockJournal(request: request, body: body, state: journal)
        }
        let resolver = MutableEndpointResolver(endpoint: Self.endpoint(port: 19001, instanceID: "journal-A")) {
            looks.withLock { $0 += 1 }
            return isReachable.withLock { $0 }
        }
        let engine = self.makeEngine(endpointResolver: resolver, retrySteps: [1])
        try await engine.start()
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: id, filename: "held.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )
        // It fails while the journal can still be reached. Only then does it get a next try.
        try await transferTestWaitFor("its next try is planned") {
            await engine.itemSnapshot(itemID: id)?.manifest.nextAttemptAt != nil
        }
        isReachable.withLock { $0 = false }
        try await transferTestWaitFor("due while the journal is out of reach") {
            guard let due = await engine.itemSnapshot(itemID: id)?.manifest.nextAttemptAt else { return false }
            return due < Date().addingTimeInterval(-0.1)
        }
        let before = looks.withLock { $0 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertLessThanOrEqual(looks.withLock { $0 } - before, 1)
        let held = await engine.itemSnapshot(itemID: id)
        XCTAssertEqual(held?.state, .queued)
        await engine.pause()
    }

    /// One upload runs at a time. When it fails, the one behind it goes, without waiting for its next try.
    @MainActor
    func testAnUploadWaitingForAPlaceTakesItWhenTheOtherFails() async throws {
        let failing = Self.uuid(52)
        let waiting = Self.uuid(51) // Made at the same moment, so the lower number comes first in the queue.
        let payload = Self.deterministicData(count: 128 * 1024, seed: 51)
        let journal = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 64 * 1024, chunkBytes: 64 * 1024
        ))
        let isHeld = OSAllocatedUnfairLock(initialState: false)
        TransferURLProtocol.handler = { request, body in
            if request.httpMethod == "PUT", request.url?.path.contains("/upload-1") == true {
                isHeld.withLock { $0 = true }
                return TransferURLProtocol.hold(request)
            }
            return Self.handleMockJournal(request: request, body: body, state: journal)
        }
        let engine = self.makeEngine(retrySteps: [60])
        try await engine.start()
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: failing, filename: "failing.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )
        try await transferTestWaitFor("the first is on its way") { isHeld.withLock { $0 } }
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: waiting, filename: "waiting.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )
        try await transferTestWaitFor("no place for the second") { await !engine.isSchedulingTransfers }
        let isWaiting = await engine.itemSnapshot(itemID: waiting)
        XCTAssertEqual(isWaiting?.state, .queued)

        TransferURLProtocol.completeHeld(statusCode: 503, data: Data())
        try await transferTestWaitFor("the second has gone") {
            await engine.snapshot().counters.deliveredCount == 1
        }
        let gone = await engine.itemSnapshot(itemID: waiting)
        XCTAssertNil(gone)
        let failed = await engine.itemSnapshot(itemID: failing)
        XCTAssertEqual(failed?.state, .queued)
        await engine.pause()
    }

    // MARK: - Pairing-switch rule

    @MainActor
    func testPairingSwitchClearsRemoteSessionAndStartsCleanFromOffsetZeroOnNewJournal() async throws {
        let itemID = Self.uuid(9)
        let payload = Self.deterministicData(count: 192 * 1024, seed: 9)
        let expectedSHA = ResumableFileReader.sha256Hex(of: payload)

        let stateA = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            inject503AtPutOffsets: [64 * 1024]
        ))
        let stateB = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024
        ))

        TransferURLProtocol.handler = { request, body in
            if request.url?.port == 19101 {
                return Self.handleMockJournal(request: request, body: body, state: stateA)
            }
            return Self.handleMockJournal(request: request, body: body, state: stateB)
        }

        let spool = self.makeSpool()
        let resolver = MutableEndpointResolver(endpoint: Self.endpoint(port: 19101, instanceID: "journal-A"))
        let engine = self.makeEngine(spool: spool, endpointResolver: resolver, retrySteps: [60])
        try await engine.start()
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")

        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "switch.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        // Wait for chunk 0 confirmed on journal-A, then paused at 64 KiB.
        try await transferTestWaitFor("paused on journal-A at 64 KiB") {
            guard let snap = await engine.itemSnapshot(itemID: itemID) else { return false }
            return snap.resumableProgress?.bytesSent == 64 * 1024
                && snap.resumableProgress?.phase == .paused
        }

        // Switch paired journal to journal-B (different instance_id and port).
        await resolver.switchTo(Self.endpoint(port: 19102, instanceID: "journal-B"))
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-B")

        try await transferTestWaitFor("delivered cleanly to journal-B") {
            await engine.snapshot().counters.deliveredCount == 1
        }

        let snapB = stateB.withLock { $0 }
        XCTAssertEqual(snapB.statusGetCount, 0, "must NOT reuse journal-A upload_id on journal-B")
        XCTAssertEqual(snapB.createCount, 1)
        XCTAssertEqual(snapB.putOffsets, [0, 64 * 1024, 128 * 1024])
        XCTAssertEqual(snapB.assembledSHA256[itemID.uuidString.lowercased()], expectedSHA)
        await engine.pause()
    }

    // MARK: - Real faults vs auth hold vs lost commit response

    @MainActor
    func test507InsufficientSpaceMovesToRetryableAttentionAndPreservesLocalBytesAndOffset() async throws {
        let itemID = Self.uuid(10)
        let payload = Self.deterministicData(count: 192 * 1024, seed: 10)
        let expectedSHA = ResumableFileReader.sha256Hex(of: payload)

        let state = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            inject507AtPutOffsets: [64 * 1024]
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }

        let engine = self.makeEngine()
        try await engine.start()
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "big.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        try await transferTestWaitFor("moved to attention on 507") {
            await engine.snapshot().counters.attentionCount == 1
        }

        let heldSnapshot = await engine.itemSnapshot(itemID: itemID)
        let held = try XCTUnwrap(heldSnapshot)
        XCTAssertEqual(held.state, .attention)
        XCTAssertEqual(held.manifest.attention?.journalReasonCode, TransferReasonCodes.insufficientJournalSpace)
        XCTAssertEqual(held.manifest.attention?.isRetryableAttention, true)
        XCTAssertTrue(held.refusalPaced)
        XCTAssertEqual(held.manifest.saveThenStart?.resumable?.remoteOffset, 64 * 1024)
        let payloadURLAfter507 = await engine.payloadFileURL(itemID: itemID, partID: "file")
        XCTAssertNotNil(payloadURLAfter507)

        // A reconnect the same day must NOT auto-retry a 507 attention item.
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        await engine.kick()
        try await Task.sleep(for: .milliseconds(100))
        let attentionAfterReconnect = await engine.snapshot().counters.attentionCount
        XCTAssertEqual(attentionAfterReconnect, 1)

        // Owner taps "try now": resumes from 64 KiB without re-sending offset 0.
        let retried507 = try await engine.retryAttention(itemID: itemID)
        XCTAssertTrue(retried507)
        try await transferTestWaitFor("507 retried and delivered") {
            await engine.snapshot().counters.deliveredCount == 1
        }

        let snap = state.withLock { $0 }
        XCTAssertEqual(snap.putOffsets.filter { $0 == 0 }.count, 1)
        XCTAssertEqual(snap.assembledSHA256[itemID.uuidString.lowercased()], expectedSHA)
        await engine.pause()
    }

    @MainActor
    func test422WholeFileMismatchAnd404ExpiredSurfacedAsAttentionAndRetryStartsNewResumableUploadNeverSave() async throws {
        let itemID = Self.uuid(11)
        let payload = Self.deterministicData(count: 128 * 1024, seed: 11)

        let state = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            inject422WholeFileMismatchOnFirstCommit: true,
            inject404ExpiredOnPutCallIndex: 4
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }

        let engine = self.makeEngine()
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "verify.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        // 1. First commit triggers 422 whole_file_checksum_mismatch -> real fault in attention.
        try await transferTestWaitFor("422 whole-file mismatch in attention") {
            await engine.snapshot().counters.attentionCount == 1
        }
        let firstFaultSnapshot = await engine.itemSnapshot(itemID: itemID)
        let firstFault = try XCTUnwrap(firstFaultSnapshot)
        XCTAssertEqual(firstFault.manifest.attention?.journalReasonCode, TransferReasonCodes.wholeFileChecksumMismatch)
        XCTAssertNil(firstFault.manifest.saveThenStart?.resumable?.uploadID)
        XCTAssertNil(firstFault.manifest.saveThenStart?.resumable?.wholeFileSHA256)
        XCTAssertEqual(firstFault.manifest.attention?.isRetryableAttention, true)

        // 2. Owner retries -> runs POST /uploads again (never /save), hits 404 upload_not_found on PUT -> attention.
        let retriedAfter422 = try await engine.retryAttention(itemID: itemID)
        XCTAssertTrue(retriedAfter422)
        try await transferTestWaitFor("404 expired in attention") {
            let item = await engine.itemSnapshot(itemID: itemID)
            return item?.state == .attention && item?.manifest.attention?.journalReasonCode == TransferReasonCodes.uploadNotFound
        }
        let expiredFaultSnapshot = await engine.itemSnapshot(itemID: itemID)
        let expiredFault = try XCTUnwrap(expiredFaultSnapshot)
        XCTAssertNil(expiredFault.manifest.saveThenStart?.resumable?.uploadID)
        XCTAssertEqual(expiredFault.manifest.attention?.isRetryableAttention, true)

        // 3. Owner retries again -> starts clean POST /uploads (still never /save) and delivers.
        let retriedAfter404 = try await engine.retryAttention(itemID: itemID)
        XCTAssertTrue(retriedAfter404)
        try await transferTestWaitFor("recovered after 404 delivered") {
            await engine.snapshot().counters.deliveredCount == 1
        }
        let snap = state.withLock { $0 }
        XCTAssertEqual(snap.saveCount, 0, "once advertised, 404 upload_not_found must NEVER fall back to /save")
        XCTAssertEqual(snap.createCount, 3)
        await engine.pause()
    }

    // MARK: - No room in the journal: offered again about once a day

    /// The usual answer: the journal checks its space before it takes any of the file.
    @MainActor
    func testAFileRefusedForRoomBeforeItStartsIsSentADayLater() async throws {
        let rig = try await self.fullJournalRig(id: 20)
        XCTAssertEqual(rig.journal.withLock { $0.refusedCreateCount }, 1)
        let stopped = try await XCTUnwrapAsync(await rig.engine.itemSnapshot(itemID: rig.itemID))
        XCTAssertNotNil(stopped.manifest.attention?.refusedUnder)
        XCTAssertTrue(stopped.refusalPaced)

        rig.journal.withLock { $0.hasRoom = true }
        rig.clock.advanceWall(by: TransferRefusalPacing.recheckInterval - 60)
        try await self.reconnect(rig.engine)
        let sameDay = await rig.engine.snapshot().counters
        XCTAssertEqual(sameDay.attentionCount, 1)
        XCTAssertEqual(rig.journal.withLock { $0.createCount + $0.refusedCreateCount }, 1, "nothing is asked the same day")

        rig.clock.advanceWall(by: 60)
        try await self.reconnect(rig.engine)
        try await self.waitForDelivery(rig.engine)
        XCTAssertEqual(rig.journal.withLock { $0.assembledSHA256[rig.key] }, rig.sha256)
        await rig.engine.pause()
    }

    /// The round a new connection starts by itself, with nothing else asking for it.
    @MainActor
    func testAPartSentFileStoppedForRoomPicksUpWhereItStoppedADayLater() async throws {
        let rig = try await self.fullJournalRig(id: 21, hasRoom: true, fullAtOffset: 64 * 1024)
        let stopped = try await XCTUnwrapAsync(await rig.engine.itemSnapshot(itemID: rig.itemID))
        XCTAssertEqual(stopped.manifest.saveThenStart?.resumable?.remoteOffset, 64 * 1024)

        rig.clock.advanceWall(by: TransferRefusalPacing.recheckInterval)
        await rig.engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        await rig.engine.kick()
        try await self.waitForDelivery(rig.engine)
        let journal = rig.journal.withLock { $0 }
        XCTAssertEqual(journal.createCount, 1)
        XCTAssertEqual(journal.putOffsets.filter { $0 == 0 }.count, 1, "the part already there isn't sent again")
        XCTAssertEqual(journal.assembledSHA256[rig.key], rig.sha256)
        await rig.engine.pause()
    }

    @MainActor
    func testADailyOfferToAJournalThatIsStillFullSendsOneChunkAndWaitsAnotherDay() async throws {
        let rig = try await self.fullJournalRig(id: 22, hasRoom: true, fullAtOffset: 64 * 1024)
        rig.journal.withLock { $0.hasRoom = false }
        for day in 1...3 {
            let before = rig.journal.withLock { $0.putCallCount }
            rig.clock.advanceWall(by: TransferRefusalPacing.recheckInterval)
            try await self.reconnect(rig.engine)
            try await self.waitForStop(rig.engine)
            XCTAssertEqual(rig.journal.withLock { $0.putCallCount }, before + 1, "day \(day)")
            try await self.reconnect(rig.engine)
            let sameDay = await rig.engine.snapshot().counters
            XCTAssertEqual(sameDay.attentionCount, 1)
            XCTAssertEqual(rig.journal.withLock { $0.putCallCount }, before + 1, "day \(day), again")
        }
        await rig.engine.pause()
    }

    @MainActor
    func testAFileStoppedForRoomIsOfferedTheSameDayAfterAnUpdate() async throws {
        let journalUpdate = try await self.fullJournalRig(id: 23, journalVersion: "2.0.0")
        journalUpdate.journal.withLock { $0.hasRoom = true }
        await journalUpdate.engine.noteJournalVersion("2.0.1")
        try await self.waitForDelivery(journalUpdate.engine)
        await journalUpdate.engine.pause()

        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("AppUpdate", isDirectory: true))
        let appUpdate = try await self.fullJournalRig(id: 24, spool: spool)
        await appUpdate.engine.pause()
        appUpdate.journal.withLock { $0.hasRoom = true }
        let updated = self.makeEngine(spool: spool, clock: appUpdate.clock, appBuild: "401")
        try await updated.start()
        try await self.reconnect(updated)
        try await self.waitForDelivery(updated)
        await updated.pause()
    }

    @MainActor
    func testTheOwnerCanSendAFileStoppedForRoomAtAnyTime() async throws {
        let rig = try await self.fullJournalRig(id: 25)
        rig.journal.withLock { $0.hasRoom = true }
        let retried = try await rig.engine.retryAttention(itemID: rig.itemID)
        XCTAssertTrue(retried)
        try await self.waitForDelivery(rig.engine)
        await rig.engine.pause()
    }

    /// An earlier version kept no record of what the stop happened under, so its date alone paces it.
    @MainActor
    func testAFileAnEarlierVersionStoppedForRoomIsPacedByItsDate() async throws {
        let day = TransferRefusalPacing.recheckInterval
        let ages: [TimeInterval] = [day - 60, day, -2 * day]
        for (index, age) in ages.enumerated() {
            let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("Earlier-\(index)", isDirectory: true))
            let journal = self.installJournal(hasRoom: true)
            try self.seedStoppedShare(
                spool: spool, itemID: Self.uuid(30 + index), code: TransferReasonCodes.insufficientJournalSpace,
                movedAt: Self.stoppedAt.addingTimeInterval(-age)
            )
            let engine = self.makeEngine(spool: spool, clock: FakeTransferClock(wall: Self.stoppedAt))
            try await engine.start()
            let waits = index == 0
            let source = await engine.snapshot().sources[ObserverAudioTransferSource.share]
            XCTAssertEqual(source?.refusalPacedCount, waits ? 1 : 0, "age \(age)")
            try await self.reconnect(engine)
            if waits {
                let counters = await engine.snapshot().counters
                XCTAssertEqual(counters.attentionCount, 1)
                XCTAssertEqual(journal.withLock { $0.createCount }, 0)
            } else {
                try await self.waitForDelivery(engine)
            }
            await engine.pause()
        }
    }

    /// Starting any of these over can send the whole file again, or one the owner discarded in the journal.
    @MainActor
    func testWhatOnlyTheOwnerCanRestartStaysPutADayLater() async throws {
        let spool = self.makeSpool()
        let journal = self.installJournal(hasRoom: true)
        let codes: [(String, TransferImportReviewState?, Bool?)] = [
            (TransferReasonCodes.uploadNotFound, nil, true),
            (TransferReasonCodes.wholeFileChecksumMismatch, nil, true),
            (TransferReasonCodes.chunkChecksumMismatch, nil, true),
            (TransferReasonCodes.localFileUnreadable, nil, false),
            (TransferReasonCodes.importPreviewRequired, nil, true),
            (TransferReasonCodes.importPreviewRequired, .readyToReview, false),
        ]
        for (index, code) in codes.enumerated() {
            try self.seedStoppedShare(
                spool: spool, itemID: Self.uuid(40 + index), code: code.0, reviewState: code.1, retryable: code.2,
                movedAt: Self.stoppedAt.addingTimeInterval(-3 * 86_400)
            )
        }
        let engine = self.makeEngine(spool: spool, clock: FakeTransferClock(wall: Self.stoppedAt))
        try await engine.start()
        try await self.reconnect(engine)
        await engine.noteJournalVersion("9.9.9")
        try await self.reconnect(engine)
        let counters = await engine.snapshot().counters
        XCTAssertEqual(counters.attentionCount, codes.count)
        XCTAssertEqual(journal.withLock { $0.createCount + $0.saveCount + $0.startCount + $0.putCallCount }, 0)

        let snapshots = await engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.share)
        let items = await ShareTransferSnapshotMapper.items(snapshots: snapshots, engine: engine)
        XCTAssertEqual(items.count, codes.count)
        XCTAssertTrue(items.allSatisfy(\.startsOnlyWithOwner))
        await engine.pause()
    }

    @MainActor
    func testOnlyAFileThatWillBeOfferedAgainSaysItTriesAgain() async throws {
        let rig = try await self.fullJournalRig(id: 26)
        let snapshots = await rig.engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.share)
        let items = await ShareTransferSnapshotMapper.items(snapshots: snapshots, engine: rig.engine)
        let item = try XCTUnwrap(items.first)
        XCTAssertFalse(item.startsOnlyWithOwner)
        let page = OnThisPhoneItemDetailPresentation.failureLegibility(for: item, now: Self.stoppedAt)
        XCTAssertEqual(page?.message, SourceVocabulary.onThisPhoneRefusalPacedMessage)
        await rig.engine.pause()
    }

    /// Any other refusal of a large file keeps no record and is offered on the next connection.
    @MainActor
    func testAnotherRefusalOfALargeFileIsOfferedOnTheNextConnection() async throws {
        let rig = try await self.fullJournalRig(id: 27, hasRoom: true, refusesCreateAsBad: true)
        let stopped = try await XCTUnwrapAsync(await rig.engine.itemSnapshot(itemID: rig.itemID))
        XCTAssertNil(stopped.manifest.attention?.refusedUnder)
        XCTAssertFalse(stopped.refusalPaced)
        rig.journal.withLock { $0.refusesCreateAsBad = false }
        try await self.reconnect(rig.engine)
        try await self.waitForDelivery(rig.engine)
        await rig.engine.pause()
    }

    private struct FullJournalRig {
        let engine: TransferEngine
        let clock: FakeTransferClock
        let journal: OSAllocatedUnfairLock<MockResumableJournalState>
        let itemID: UUID
        let sha256: String
        var key: String { self.itemID.uuidString.lowercased() }
    }

    private static let stoppedAt = Date(timeIntervalSince1970: 1_780_480_800)

    /// One large file, sent once and stopped by the journal.
    @MainActor
    private func fullJournalRig(
        id: Int,
        spool: TransferSpool? = nil,
        hasRoom: Bool = false,
        fullAtOffset: Int64? = nil,
        refusesCreateAsBad: Bool = false,
        journalVersion: String? = nil
    ) async throws -> FullJournalRig {
        let journal = self.installJournal(hasRoom: hasRoom)
        journal.withLock {
            $0.inject507AtPutOffsets = Set([fullAtOffset].compactMap(\.self))
            $0.refusesCreateAsBad = refusesCreateAsBad
        }
        let itemID = Self.uuid(id)
        let payload = Self.deterministicData(count: 192 * 1024, seed: UInt8(id))
        let clock = FakeTransferClock(wall: Self.stoppedAt)
        let engine = self.makeEngine(
            spool: spool ?? TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("Full-\(id)", isDirectory: true)),
            clock: clock,
            appBuild: "400"
        )
        try await engine.start()
        await engine.noteJournalVersion(journalVersion)
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "big.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )
        try await self.waitForStop(engine)
        return FullJournalRig(
            engine: engine, clock: clock, journal: journal, itemID: itemID, sha256: ResumableFileReader.sha256Hex(of: payload)
        )
    }

    private func installJournal(hasRoom: Bool) -> OSAllocatedUnfairLock<MockResumableJournalState> {
        let journal = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 64 * 1024, chunkBytes: 64 * 1024, hasRoom: hasRoom
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: journal)
        }
        return journal
    }

    /// A large file an earlier run stopped, with no record of what it was stopped under.
    private func seedStoppedShare(
        spool: TransferSpool,
        itemID: UUID,
        code: String,
        reviewState: TransferImportReviewState? = nil,
        retryable: Bool? = true,
        movedAt: Date
    ) throws {
        let payload = Self.deterministicData(count: 128 * 1024, seed: 30)
        let queued = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.shareFileManifest(itemID: itemID, filename: "big.zip", byteCount: payload.count),
            payloads: ["file": payload]
        ).item.manifest.itemID)
        _ = try spool.moveQueuedItemToAttention(
            queued,
            reason: TransferAttentionReason.resumableFaultCode,
            detail: "stopped",
            journalReasonCode: code,
            importReviewState: reviewState,
            retryable: retryable,
            now: movedAt
        )
        try spool.recordFollowedPairing("pairing-A")
    }

    /// A new connection to the same journal, and the round it starts.
    private func reconnect(_ engine: TransferEngine) async throws {
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        try await engine.retryAttention()
    }

    private func waitForDelivery(_ engine: TransferEngine) async throws {
        try await transferTestWaitFor("delivered") { await engine.snapshot().counters.deliveredCount == 1 }
    }

    private func waitForStop(_ engine: TransferEngine) async throws {
        try await transferTestWaitFor("stopped") {
            let counters = await engine.snapshot().counters
            return counters.attentionCount == 1 && counters.queuedCount == 0 && counters.inFlightCount == 0
        }
    }

    /// A share whose own file has gone, found missing at each of the two places that store its name.
    @MainActor
    func testAShareWithoutItsFileIsNotNamedInTheEventsOrTheLastError() async throws {
        let state = OSAllocatedUnfairLock(initialState: MockResumableJournalState(
            advertiseCapability: true, thresholdBytes: 65536, chunkBytes: 65536
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }
        let details = OSAllocatedUnfairLock<[String]>(initialState: [])
        let engine = self.makeEngine(diagnosticsSink: { event in details.withLock { $0.append(event.shortDetail) } })
        try await engine.initialize()
        // The first is missed before anything is prepared, the second once its upload is.
        for (id, isRequired) in [(Self.uuid(80), true), (Self.uuid(81), false)] {
            var manifest = self.shareFileManifest(itemID: id, filename: "divorce papers.pdf", byteCount: 80000)
            manifest.payloadParts[0].requiredForDispatch = isRequired
            _ = try await engine.enqueue(manifest: manifest, payloads: ["file": Self.deterministicData(count: 80000, seed: 8)])
            let file = await engine.payloadFileURL(itemID: id, partID: "file")
            try FileManager.default.removeItem(at: XCTUnwrap(file))
        }
        await engine.enableDispatch()
        try await transferTestWaitFor("both need attention") { await engine.snapshot().counters.attentionCount == 2 }
        for (id, reason) in [
            (Self.uuid(80), TransferAttentionReason.missingPayloadCode), (Self.uuid(81), TransferAttentionReason.resumableFaultCode),
        ] {
            let info = await engine.itemSnapshot(itemID: id)?.manifest.attention
            let attention = try XCTUnwrap(info)
            XCTAssertEqual(attention.reason, reason)
            XCTAssertFalse(attention.exportedDetail.contains("divorce"), attention.exportedDetail)
            let dropped = await engine.drop(itemID: id)
            XCTAssertTrue(dropped)
        }
        let lastError = await engine.snapshot().sources[ObserverAudioTransferSource.share]?.lastErrorDetail
        XCTAssertFalse(try XCTUnwrap(lastError).contains("divorce"), lastError ?? "")
        let said = details.withLock { $0 }
        XCTAssertFalse(said.isEmpty)
        XCTAssertFalse(said.joined().contains("divorce"), said.joined(separator: " | "))
        await engine.pause()
    }

    @MainActor
    func test401PairingRefusalHoldsResumableQueueWithoutAttentionOrByteDeletion() async throws {
        let itemID = Self.uuid(12)
        let payload = Self.deterministicData(count: 128 * 1024, seed: 12)

        let state = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            inject401AtPutOffsets: [64 * 1024]
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }

        let mirror = TransferStatusMirror()
        let engine = self.makeEngine(statusMirror: mirror)
        try await engine.start()
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "auth.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        try await transferTestWaitFor("auth held on 401") {
            await engine.snapshot().sources[ObserverAudioTransferSource.share]?.authHeld == true
        }
        let snap = await engine.snapshot()
        XCTAssertEqual(snap.counters.attentionCount, 0)
        XCTAssertEqual(snap.counters.queuedCount, 1)
        let bytesSentOnAuthHold = await engine.itemSnapshot(itemID: itemID)?.resumableProgress?.bytesSent
        XCTAssertEqual(bytesSentOnAuthHold, 64 * 1024)
        let payloadURLOnAuthHold = await engine.payloadFileURL(itemID: itemID, partID: "file")
        XCTAssertNotNil(payloadURLOnAuthHold)

        // Reconnect clears auth hold and resumes from 64 KiB.
        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-A")
        try await transferTestWaitFor("delivered after auth hold cleared") {
            await engine.snapshot().counters.deliveredCount == 1
        }
        XCTAssertEqual(state.withLock { $0.putOffsets.filter { $0 == 0 }.count }, 1)
        await engine.pause()
    }

    @MainActor
    func testLostCommitResponseReopensByItemWithoutFalse404FromGet() async throws {
        let itemID = Self.uuid(13)
        let payload = Self.deterministicData(count: 128 * 1024, seed: 13)

        let state = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            dropFirstCommitResponseAfterServerCommits: true
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }

        let engine = self.makeEngine(retrySteps: [0.02])
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "commit-drop.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        try await transferTestWaitFor("lost commit response recovered cleanly") {
            await engine.snapshot().counters.deliveredCount == 1
        }

        let snap = state.withLock { $0 }
        XCTAssertEqual(snap.statusGetCount, 0)
        XCTAssertEqual(snap.createCount, 2)
        XCTAssertEqual(snap.commitCount, 1)
        XCTAssertEqual(snap.startCount, 1)
        await engine.pause()
    }

    @MainActor
    func testCancelDropsItemAndSendsBestEffortDeleteToOwningJournal() async throws {
        let itemID = Self.uuid(14)
        let payload = Self.deterministicData(count: 256 * 1024, seed: 14)

        let state = OSAllocatedUnfairLock<MockResumableJournalState>(initialState: MockResumableJournalState(
            advertiseCapability: true,
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024,
            inject503AtPutOffsets: [64 * 1024]
        ))
        TransferURLProtocol.handler = { request, body in
            Self.handleMockJournal(request: request, body: body, state: state)
        }

        let engine = self.makeEngine(retrySteps: [60])
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "cancel.zip", byteCount: payload.count),
            payloads: ["file": payload]
        )

        try await transferTestWaitFor("paused after 64 KiB before cancel") {
            guard let snap = await engine.itemSnapshot(itemID: itemID) else { return false }
            return snap.resumableProgress?.bytesSent == 64 * 1024
                && snap.resumableProgress?.phase == .paused
        }

        await engine.drop(itemID: itemID)

        try await transferTestWaitFor("DELETE received by journal") {
            state.withLock { !$0.deletedUploadIDs.isEmpty }
        }
        let afterCancel = await engine.snapshot()
        XCTAssertEqual(afterCancel.counters.queuedCount, 0)
        XCTAssertEqual(afterCancel.counters.droppedCount, 1)
        await engine.pause()
    }

    // MARK: - Live kernel-loopback wire framing (4 MiB chunk, exact Content-Length, no chunked TE, no Expect)

    @MainActor
    func testLiveLoopback4MiBChunkWireFramingAndZeroSpoolCopyAndOffMainThreadHashing() async throws {
        let itemID = Self.uuid(15)
        // 5 MiB payload: one full 4 MiB chunk + one 1 MiB tail chunk over real kernel loopback TCP.
        let byteCount = 5 * 1024 * 1024
        let payload = Self.deterministicData(count: byteCount, seed: 15)
        let expectedSHA = ResumableFileReader.sha256Hex(of: payload)

        // Prove off-MainActor hashing & chunk reading directly.
        let fileURL = self.tempDirectory.appendingPathComponent("off-main.bin")
        try payload.write(to: fileURL)
        let computedSHA = try await ResumableFileReader.sha256Hex(at: fileURL)
        XCTAssertEqual(computedSHA, expectedSHA)
        let readSlice = try await ResumableFileReader.readChunk(at: fileURL, offset: 4 * 1024 * 1024, length: 1024 * 1024)
        XCTAssertEqual(readSlice, payload.subdata(in: (4 * 1024 * 1024)..<byteCount))

        let server = try await LiveResumableLoopbackServer.start(
            thresholdBytes: 4 * 1024 * 1024,
            chunkBytes: 4 * 1024 * 1024
        )
        defer { server.stop() }

        let spool = self.makeSpool()
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
            port: server.port,
            dispatchOwner: TransferDispatchOwner(
                pairingGeneration: 1,
                ownerID: UUID(),
                credentialCID: "live-cid",
                journalInstanceID: "live-journal"
            )
        )
        let transport = TransferTransport(sessionConfiguration: .ephemeral)
        let probe = JournalResumableImportCapabilityProbe(transport: transport)
        let engine = TransferEngine(
            spool: spool,
            transport: transport,
            endpointResolver: TransferEndpointResolverStub(.available(endpoint)),
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [0.05], maxDelay: 10)),
            clock: LiveTransferClock(),
            maxConcurrent: 1,
            bodyBuilder: Self.shareBodyBuilder,
            resumableImportProbe: probe,
            resumableRetryLadder: ResumableRetryLadder(stepsSeconds: [0.05]),
            deviceNoun: "iphone"
        )
        try await engine.start()

        _ = try await engine.enqueue(
            manifest: self.shareFileManifest(itemID: itemID, filename: "five-mib.bin", byteCount: payload.count),
            payloads: ["file": payload]
        )

        let bodyUploadURL = spool.queuedDirectoryURL
            .appendingPathComponent(itemID.uuidString, isDirectory: true)
            .appendingPathComponent(TransferSpool.bodyUploadFilename, isDirectory: false)

        try await transferTestWaitFor("5 MiB live loopback upload delivered", timeout: .seconds(15)) {
            await engine.snapshot().counters.deliveredCount == 1
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: bodyUploadURL.path))

        let capturedPuts = server.capturedPutWireRequests
        XCTAssertEqual(capturedPuts.count, 2)
        XCTAssertEqual(capturedPuts[0].body.count, 4 * 1024 * 1024)
        XCTAssertEqual(capturedPuts[1].body.count, 1 * 1024 * 1024)

        for put in capturedPuts {
            XCTAssertEqual(put.header("content-length"), "\(put.body.count)")
            XCTAssertNil(put.header("transfer-encoding"), "PUT chunk must never use Transfer-Encoding: chunked")
            XCTAssertNil(put.header("expect"), "PUT chunk must never send Expect: 100-continue")
            XCTAssertEqual(put.header("content-type"), "application/octet-stream")
            XCTAssertEqual(put.header("x-chunk-sha256"), ResumableFileReader.sha256Hex(of: put.body))
            XCTAssertNotNil(put.header("cookie"), "loopback capability cookie must be attached on 127.0.0.1")
        }

        XCTAssertEqual(server.assembledSHA256, expectedSHA)
        await engine.pause()
        transport.invalidateAndCancel()
    }

    // MARK: - Retry ladder bounds & Legacy manifest compatibility

    func testResumableRetryLadderUsesExpectedStepsAnd20PercentJitter() {
        let ladder = ResumableRetryLadder()
        let itemID = Self.uuid(20)
        let expectedBases: [TimeInterval] = [1, 2, 5, 10, 30, 60, 60]
        for (index, base) in expectedBases.enumerated() {
            let delay = ladder.delay(itemID: itemID, attempt: index + 1)
            XCTAssertGreaterThanOrEqual(delay, base * 0.8 - 0.0001)
            XCTAssertLessThanOrEqual(delay, base * 1.2 + 0.0001)
        }
    }

    func testLegacyTransferManifestWithoutResumableDecodesCleanly() throws {
        let legacyJSON = """
        {
          "createdAt": "2026-11-24T12:00:00Z",
          "diskState": "queued",
          "endpoint": {
            "destinationKind": "save_then_start",
            "path": "/app/import/api/save",
            "startPath": "/app/import/api/start"
          },
          "itemID": "00000000-0000-0000-0000-000000000099",
          "meta": {},
          "payloadParts": [
            {
              "contentType": "application/zip",
              "filename": "legacy.zip",
              "kind": "file",
              "partID": "file",
              "relativePath": "raw.bin",
              "requiredForDispatch": true
            }
          ],
          "priority": {
            "basePriority": "normal",
            "sourceKey": "share",
            "userInitiated": false
          },
          "saveThenStart": {
            "phase": "save_pending"
          },
          "schemaVersion": "solstone.transfer.item/1",
          "source": "share"
        }
        """
        let decoded = try TransferSpool.decoder().decode(TransferManifest.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.saveThenStart?.phase, .savePending)
        XCTAssertNil(decoded.saveThenStart?.resumable)
    }

    func testResumableFileReaderPOSIXHashAndChunkReadsEdgeCases() async throws {
        // Multi-buffer payload spanning several 64 KiB hash reads plus non-aligned tail.
        let byteCount = (64 * 1024 * 5) + 12345
        let payload = Self.deterministicData(count: byteCount, seed: 42)
        let fileURL = self.tempDirectory.appendingPathComponent("posix reader sample.bin")
        try payload.write(to: fileURL)

        let expectedSHA = ResumableFileReader.sha256Hex(of: payload)
        let actualSHA = try await ResumableFileReader.sha256Hex(at: fileURL)
        XCTAssertEqual(actualSHA, expectedSHA)

        // Exact slice from middle offset and tail offset up to EOF.
        let midOffset = 100_003
        let midLength = 70_000
        let midChunk = try await ResumableFileReader.readChunk(
            at: fileURL,
            offset: Int64(midOffset),
            length: midLength
        )
        XCTAssertEqual(midChunk, payload.subdata(in: midOffset..<(midOffset + midLength)))

        let tailOffset = byteCount - 512
        let tailChunk = try await ResumableFileReader.readChunk(
            at: fileURL,
            offset: Int64(tailOffset),
            length: 512
        )
        XCTAssertEqual(tailChunk, payload.subdata(in: tailOffset..<byteCount))

        // Reading past EOF throws unexpectedEOF with the partial byte count.
        do {
            _ = try await ResumableFileReader.readChunk(
                at: fileURL,
                offset: Int64(tailOffset),
                length: 1024
            )
            XCTFail("Expected unexpectedEOF")
        } catch let error as ResumableFileReaderError {
            XCTAssertEqual(error, .unexpectedEOF(expected: 1024, actual: 512))
        }

        // Unreadable paths (missing file and directory) throw .unreadable.
        let missingURL = self.tempDirectory.appendingPathComponent("does-not-exist.bin")
        do {
            _ = try await ResumableFileReader.sha256Hex(at: missingURL)
            XCTFail("Expected unreadable for missing file")
        } catch let error as ResumableFileReaderError {
            XCTAssertEqual(error, .unreadable("does-not-exist.bin"))
        }

        do {
            _ = try await ResumableFileReader.sha256Hex(at: self.tempDirectory)
            XCTFail("Expected unreadable for directory")
        } catch let error as ResumableFileReaderError {
            XCTAssertEqual(error, .unreadable(self.tempDirectory.lastPathComponent))
        }

        // Cancelled task returns .cancelled.
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ResumableFileReader.readChunk(at: fileURL, offset: 0, length: 64)
        }
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected cancelled")
        } catch let error as ResumableFileReaderError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    // MARK: - Helpers

    private static let baseDate = Date(timeIntervalSince1970: 1_795_520_000)

    private static func uuid(_ suffix: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", suffix))!
    }

    private static func endpoint(port: Int = 19000, instanceID: String = "journal-A") -> TransferResolvedEndpoint {
        TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            port: port,
            dispatchOwner: TransferDispatchOwner(
                pairingGeneration: 1,
                ownerID: UUID(),
                credentialCID: "cid-\(instanceID)",
                journalInstanceID: instanceID
            )
        )
    }

    private func makeSpool() -> TransferSpool {
        TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("Transfers", isDirectory: true))
    }

    private func makeEngine(
        spool: TransferSpool? = nil,
        endpointResolver: (any TransferEndpointResolver)? = nil,
        statusMirror: TransferStatusMirror? = nil,
        probe: (any ResumableImportCapabilityProbing)? = nil,
        retrySteps: [TimeInterval] = [0.01, 0.02, 0.05],
        loopback: LoopbackGuard = .shared,
        clock: any TransferClock = LiveTransferClock(),
        appBuild: String? = nil,
        journalDeliveries: JournalDeliveryRecord? = nil,
        diagnosticsSink: @escaping TransferDiagnosticSink = { _ in }
    ) -> TransferEngine {
        let transport = TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration(), loopback: loopback)
        let effectiveProbe = probe ?? JournalResumableImportCapabilityProbe(transport: transport)
        return TransferEngine(
            spool: spool ?? self.makeSpool(),
            transport: transport,
            endpointResolver: endpointResolver ?? TransferEndpointResolverStub(.available(Self.endpoint())),
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [0.01], maxDelay: 300)),
            clock: clock,
            diagnosticsSink: diagnosticsSink,
            statusMirror: statusMirror,
            maxConcurrent: 1,
            bodyBuilder: Self.shareBodyBuilder,
            resumableImportProbe: effectiveProbe,
            resumableRetryLadder: ResumableRetryLadder(stepsSeconds: retrySteps),
            deviceNoun: "ipad",
            appBuild: appBuild,
            journalDeliveries: journalDeliveries
        )
    }

    private static let shareBodyBuilder: TransferBodyBuilder = { item, spool in
        if item.manifest.saveThenStart?.phase == .savePending {
            return try ShareImportSaveBody.build(item: item, spool: spool)
        }
        return try DefaultTransferBodyBuilder.build(item: item, spool: spool)
    }

    private func shareFileManifest(itemID: UUID, filename: String, byteCount: Int) -> TransferManifest {
        TransferManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.share,
            createdAt: Self.baseDate,
            priority: TransferPriorityInputs(basePriority: .normal, sourceKey: ObserverAudioTransferSource.share),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "raw.bin",
                    filename: filename,
                    contentType: "application/octet-stream",
                    byteCount: byteCount
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .saveThenStart,
                path: ImporterServerURL.savePath,
                startPath: ImporterServerURL.startPath
            ),
            meta: ShareImportTransferMetadata.meta(fields: ShareImportTransferMetadata.Fields(
                basis: "file",
                contentType: "public.data",
                targetJournal: "journal-A",
                filename: filename,
                originApp: nil,
                itemTime: nil,
                bytes: Int64(byteCount),
                requestSource: "file"
            )),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
    }

    private static func deterministicData(count: Int, seed: UInt8) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for idx in 0..<count {
                ptr[idx] = UInt8((idx &* 37 &+ Int(seed) &* 13) & 0xFF)
            }
        }
        return data
    }

    private static func response(for request: URLRequest, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
    }

    // MARK: - Stateful Mock Journal

    private struct MockUploadSession {
        var uploadID: String
        var clientItemID: String
        var totalBytes: Int64
        var expectedSHA256: String?
        var buffer = Data()
        var committed = false
    }

    private struct MockResumableJournalState {
        var advertiseCapability: Bool
        var thresholdBytes: Int64
        var chunkBytes: Int
        var advertiseAttachedNotes = false
        /// Off: no upload can be created and no chunk is taken, as when the journal's disk is full.
        var hasRoom = true
        var refusesCreateAsBad = false
        var injectChunkChecksum422AtOffsets: Set<Int64> = []
        var injectBodyless409AtCallIndex: Int? = nil
        var inject503AtPutOffsets: Set<Int64> = []
        var inject507AtPutOffsets: Set<Int64> = []
        var inject401AtPutOffsets: Set<Int64> = []
        var inject422WholeFileMismatchOnFirstCommit = false
        var inject404ExpiredOnPutCallIndex: Int? = nil
        var dropFirstCommitResponseAfterServerCommits = false

        var saveCount = 0
        var createCount = 0
        var refusedCreateCount = 0
        var statusGetCount = 0
        var commitCount = 0
        var startCount = 0
        var putCallCount = 0
        var putOffsets: [Int64] = []
        var deletedUploadIDs: [String] = []
        var lastCreateDeviceNoun: String?
        var lastCreateImportedVia: String?
        var sessions: [String: MockUploadSession] = [:]
        var recentCommittedByUploadID: [String: String] = [:]
        var assembledSHA256: [String: String] = [:]
    }

    private static let noRoomBody = Data(#"{"error":"journal full","reason_code":"insufficient_journal_space"}"#.utf8)

    private static func handleMockJournal(
        request: URLRequest,
        body: Data,
        state: OSAllocatedUnfairLock<MockResumableJournalState>
    ) -> (HTTPURLResponse, Data) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""

        if method == "GET", path == ResumableImportDefaults.statusPath {
            let capabilities = state.withLock { state in
                (state.advertiseCapability ? ["resumable_import_uploads"] : []) +
                    (state.advertiseAttachedNotes ? ["attached_note_import"] : [])
            }
            let status = try! JSONEncoder().encode(["capabilities": capabilities])
            return (Self.response(for: request, statusCode: 200), status)
        }

        if method == "GET", path == ResumableImportDefaults.sourcesPath {
            let (advertised, threshold, chunk) = state.withLock { ($0.advertiseCapability, $0.thresholdBytes, $0.chunkBytes) }
            if advertised {
                let json = #"{"resumable":{"threshold_bytes":\#(threshold),"chunk_bytes":\#(chunk),"max_file_bytes":4294967296}}"#
                return (Self.response(for: request, statusCode: 200), Data(json.utf8))
            }
            return (Self.response(for: request, statusCode: 200), Data(#"{}"#.utf8))
        }

        if method == "POST", path == ImporterServerURL.savePath {
            state.withLock { $0.saveCount += 1 }
            return (
                Self.response(for: request, statusCode: 200),
                Data(#"{"status":"staged","replay":false,"client_item_id":"prior","recommended_action":"start","path":"/imports/save","timestamp":"20261125_120100"}"#.utf8)
            )
        }

        if method == "POST", path == ImporterServerURL.startPath {
            let time = (try? JSONSerialization.jsonObject(with: body) as? [String: String])?["timestamp"] ?? ""
            state.withLock { $0.startCount += 1 }
            return (
                Self.response(for: request, statusCode: 200),
                Data(#"{"status":"ok","task_id":"task-1","import_id":"\#(time)"}"#.utf8)
            )
        }

        if method == "POST", path == ImporterServerURL.uploadsPath {
            guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let clientItemID = json["client_item_id"] as? String,
                  let totalBytes = (json["total_bytes"] as? NSNumber)?.int64Value
            else {
                return (Self.response(for: request, statusCode: 400), Data(#"{"error":"bad create"}"#.utf8))
            }
            let sha256 = json["sha256"] as? String
            let deviceNoun = json["device_noun"] as? String
            let importedVia = json["imported_via"] as? String
            let result = state.withLock { st -> (Int, Data) in
                guard st.hasRoom else {
                    st.refusedCreateCount += 1
                    return (507, Self.noRoomBody)
                }
                guard !st.refusesCreateAsBad else {
                    st.refusedCreateCount += 1
                    return (400, Data(#"{"error":"bad request","reason_code":"invalid_request_value"}"#.utf8))
                }
                st.createCount += 1
                if st.recentCommittedByUploadID.values.contains(clientItemID) {
                    let resp = #"{"status":"already_staged","replay":true,"save_response":{"status":"staged","replay":true,"client_item_id":"\#(clientItemID)","recommended_action":"start","path":"/imports/replay","timestamp":"20261125_120200"}}"#
                    return (200, Data(resp.utf8))
                }
                st.lastCreateDeviceNoun = deviceNoun
                st.lastCreateImportedVia = importedVia
                let uploadID = "upload-\(st.createCount)"
                st.sessions[uploadID] = MockUploadSession(
                    uploadID: uploadID,
                    clientItemID: clientItemID,
                    totalBytes: totalBytes,
                    expectedSHA256: sha256
                )
                let resp = """
                {
                  "upload_id": "\(uploadID)",
                  "client_item_id": "\(clientItemID)",
                  "status": "open",
                  "next_offset": 0,
                  "total_bytes": \(totalBytes),
                  "chunk_bytes": \(st.chunkBytes),
                  "expires_at": "2026-12-02T12:00:00Z"
                }
                """
                return (201, Data(resp.utf8))
            }
            return (Self.response(for: request, statusCode: result.0), result.1)
        }

        let prefix = ImporterServerURL.uploadsPath + "/"
        if path.hasPrefix(prefix) {
            let rest = String(path.dropFirst(prefix.count))
            if method == "POST", rest.hasSuffix("/commit") {
                let uploadID = String(rest.dropLast("/commit".count))
                let result = state.withLock { st -> (Int, Data) in
                    st.commitCount += 1
                    if let replayItem = st.recentCommittedByUploadID[uploadID] {
                            let resp = #"{"status":"staged","replay":true,"client_item_id":"\#(replayItem)","recommended_action":"start","path":"/imports/replay","timestamp":"20261125_120200"}"#
                        return (200, Data(resp.utf8))
                    }
                    guard var session = st.sessions[uploadID] else {
                        return (404, Data(#"{"error":"upload expired","reason_code":"upload_not_found"}"#.utf8))
                    }
                    if st.inject422WholeFileMismatchOnFirstCommit {
                        st.inject422WholeFileMismatchOnFirstCommit = false
                        st.sessions.removeValue(forKey: uploadID)
                        return (422, Data(#"{"error":"file check failed","reason_code":"whole_file_checksum_mismatch"}"#.utf8))
                    }
                    let actualSHA = ResumableFileReader.sha256Hex(of: session.buffer)
                    if let expected = session.expectedSHA256, expected != actualSHA {
                        st.sessions.removeValue(forKey: uploadID)
                        return (422, Data(#"{"error":"file check failed","reason_code":"whole_file_checksum_mismatch"}"#.utf8))
                    }
                    session.committed = true
                    st.assembledSHA256[session.clientItemID] = actualSHA
                    st.sessions.removeValue(forKey: uploadID)
                    st.recentCommittedByUploadID[uploadID] = session.clientItemID
                    if st.dropFirstCommitResponseAfterServerCommits {
                        st.dropFirstCommitResponseAfterServerCommits = false
                        return (503, Data())
                    }
                    let resp = #"{"status":"staged","replay":false,"client_item_id":"\#(session.clientItemID)","recommended_action":"start","path":"/imports/committed","timestamp":"20261125_120200"}"#
                    return (200, Data(resp.utf8))
                }
                return (Self.response(for: request, statusCode: result.0), result.1)
            }

            let uploadID = rest
            if method == "GET" {
                let result = state.withLock { st -> (Int, Data) in
                    st.statusGetCount += 1
                    guard let session = st.sessions[uploadID] else {
                        return (404, Data(#"{"error":"upload expired","reason_code":"upload_not_found"}"#.utf8))
                    }
                    let resp = """
                    {
                      "upload_id": "\(uploadID)",
                      "client_item_id": "\(session.clientItemID)",
                      "status": "open",
                      "phase": "sending",
                      "next_offset": \(session.buffer.count),
                      "total_bytes": \(session.totalBytes),
                      "chunk_bytes": \(st.chunkBytes),
                      "expires_at": "2026-12-02T12:00:00Z"
                    }
                    """
                    return (200, Data(resp.utf8))
                }
                return (Self.response(for: request, statusCode: result.0), result.1)
            }

            if method == "DELETE" {
                let result = state.withLock { st -> (Int, Data) in
                    st.deletedUploadIDs.append(uploadID)
                    st.sessions.removeValue(forKey: uploadID)
                    return (200, Data(#"{"deleted":true,"upload_id":"\#(uploadID)"}"#.utf8))
                }
                return (Self.response(for: request, statusCode: result.0), result.1)
            }

            if method == "PUT" {
                let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let offset = queryItems.first(where: { $0.name == "offset" })?.value.flatMap(Int64.init) ?? -1
                let chunkHeader = request.value(forHTTPHeaderField: "X-Chunk-Sha256")
                XCTAssertEqual(chunkHeader, ResumableFileReader.sha256Hex(of: body))

                let result = state.withLock { st -> (Int, Data) in
                    st.putCallCount += 1
                    st.putOffsets.append(offset)
                    if let targetCall = st.inject404ExpiredOnPutCallIndex, st.putCallCount == targetCall {
                        st.sessions.removeValue(forKey: uploadID)
                        return (404, Data(#"{"error":"upload expired","reason_code":"upload_not_found"}"#.utf8))
                    }
                    if st.inject401AtPutOffsets.remove(offset) != nil {
                        return (401, Data(#"{"error":"unauthorized"}"#.utf8))
                    }
                    if !st.hasRoom || st.inject507AtPutOffsets.remove(offset) != nil {
                        return (507, Self.noRoomBody)
                    }
                    if st.inject503AtPutOffsets.remove(offset) != nil {
                        return (503, Data())
                    }
                    if st.injectChunkChecksum422AtOffsets.remove(offset) != nil {
                        return (422, Data(#"{"error":"chunk mismatch","reason_code":"chunk_checksum_mismatch"}"#.utf8))
                    }
                    guard var session = st.sessions[uploadID] else {
                        return (404, Data(#"{"error":"upload expired","reason_code":"upload_not_found"}"#.utf8))
                    }
                    if let target409 = st.injectBodyless409AtCallIndex, st.putCallCount == target409 {
                        // Advance server buffer to simulate a previous chunk whose ACK was lost,
                        // then return a bodyless 409 so client must GET resync.
                        session.buffer.append(body)
                        st.sessions[uploadID] = session
                        return (409, Data())
                    }
                    if offset != Int64(session.buffer.count) {
                        let resp = #"{"error":"offset mismatch","reason_code":"offset_mismatch","next_offset":\#(session.buffer.count),"total_bytes":\#(session.totalBytes)}"#
                        return (409, Data(resp.utf8))
                    }
                    session.buffer.append(body)
                    st.sessions[uploadID] = session
                    let complete = Int64(session.buffer.count) == session.totalBytes
                    let resp = """
                    {
                      "upload_id": "\(uploadID)",
                      "next_offset": \(session.buffer.count),
                      "total_bytes": \(session.totalBytes),
                      "complete": \(complete ? "true" : "false"),
                      "expires_at": "2026-12-02T12:00:00Z"
                    }
                    """
                    return (200, Data(resp.utf8))
                }
                return (Self.response(for: request, statusCode: result.0), result.1)
            }
        }

        return (Self.response(for: request, statusCode: 404), Data())
    }
}

// MARK: - Test Doubles

private actor StaticResumableProbe: ResumableImportCapabilityProbing {
    private var result: ResumableImportCapabilityResult
    private(set) var markedUnsupportedCount = 0

    init(result: ResumableImportCapabilityResult) {
        self.result = result
    }

    func capability(for endpoint: TransferResolvedEndpoint, journalVersion: String?) async -> ResumableImportCapabilityResult {
        self.result
    }

    func markUnsupported(for endpoint: TransferResolvedEndpoint, journalVersion: String?) async {
        self.markedUnsupportedCount += 1
        self.result = .unsupported
    }

    func invalidate() async {}
}

private actor MutableEndpointResolver: TransferEndpointResolver {
    private var currentEndpoint: TransferResolvedEndpoint

    private let available: @Sendable () -> Bool
    private var resolvingTakes: Duration = .zero

    init(endpoint: TransferResolvedEndpoint, available: @escaping @Sendable () -> Bool = { true }) {
        self.available = available
        self.currentEndpoint = endpoint
    }

    func switchTo(_ next: TransferResolvedEndpoint, resolvingTakes: Duration = .zero) {
        self.currentEndpoint = next
        self.resolvingTakes = resolvingTakes
    }

    func resolve(_ descriptor: TransferEndpointDescriptor) async -> TransferEndpointResolution {
        if self.resolvingTakes > .zero { try? await Task.sleep(for: self.resolvingTakes) }
        return available() ? .available(self.currentEndpoint) : .unavailable("disconnected")
    }

    func isCurrent(_ endpoint: TransferResolvedEndpoint) async -> Bool {
        available() && endpoint == self.currentEndpoint
    }
}

// MARK: - Live Kernel-Loopback Raw HTTP/1.1 Server

private nonisolated final class LiveResumableLoopbackServer: @unchecked Sendable {
    struct CapturedRequest: Sendable {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data

        func header(_ name: String) -> String? {
            self.headers[name.lowercased()]
        }
    }

    private struct State {
        var buffer = Data()
        var totalBytes: Int64 = 0
        var expectedSHA256: String?
        var putRequests: [CapturedRequest] = []
        var assembledSHA256: String?
    }

    var port: Int
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.live.resumable.loopback")
    private let thresholdBytes: Int64
    private let chunkBytes: Int
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    var capturedPutWireRequests: [CapturedRequest] {
        self.state.withLock { $0.putRequests }
    }

    var assembledSHA256: String? {
        self.state.withLock { $0.assembledSHA256 }
    }

    private init(listener: NWListener, port: Int, thresholdBytes: Int64, chunkBytes: Int) {
        self.listener = listener
        self.port = port
        self.thresholdBytes = thresholdBytes
        self.chunkBytes = chunkBytes
    }

    static func start(thresholdBytes: Int64, chunkBytes: Int) async throws -> LiveResumableLoopbackServer {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let listener = try NWListener(using: params, on: .any)
        let server = LiveResumableLoopbackServer(
            listener: listener,
            port: 0,
            thresholdBytes: thresholdBytes,
            chunkBytes: chunkBytes
        )
        listener.newConnectionHandler = { [weak server] connection in
            server?.handle(connection: connection)
        }
        let port: Int = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    if let assigned = listener.port?.rawValue {
                        continuation.resume(returning: Int(assigned))
                    } else {
                        continuation.resume(throwing: URLError(.cannotConnectToHost))
                    }
                case .failed(let error):
                    guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: server.queue)
        }
        server.port = port
        return server
    }

    func stop() {
        self.listener.cancel()
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: self.queue)
        self.readNextRequest(on: connection, accumulated: Data())
    }

    private func readNextRequest(on connection: NWConnection, accumulated: Data) {
        var buffer = accumulated
        let headerSeparator = Data("\r\n\r\n".utf8)
        if let range = buffer.range(of: headerSeparator) {
            let headerData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            let bodyStart = range.upperBound
            if let headerText = String(data: headerData, encoding: .utf8) {
                let lines = headerText.components(separatedBy: "\r\n")
                let requestLine = lines.first?.split(separator: " ", maxSplits: 2) ?? []
                let method = requestLine.count > 0 ? String(requestLine[0]) : "GET"
                let target = requestLine.count > 1 ? String(requestLine[1]) : "/"
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[key] = value
                    }
                }
                let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
                let availableBody = buffer.count - bodyStart
                if availableBody >= contentLength {
                    let bodyEnd = bodyStart + contentLength
                    let body = buffer.subdata(in: bodyStart..<bodyEnd)
                    let remainder = buffer.subdata(in: bodyEnd..<buffer.endIndex)
                    let captured = CapturedRequest(method: method, target: target, headers: headers, body: body)
                    let responseBytes = self.respond(to: captured)
                    connection.send(content: responseBytes, completion: .contentProcessed { [weak self] error in
                        if error != nil {
                            connection.cancel()
                            return
                        }
                        self?.readNextRequest(on: connection, accumulated: remainder)
                    })
                    return
                }
            }
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                buffer.append(data)
                self.readNextRequest(on: connection, accumulated: buffer)
                return
            }
            if isComplete || error != nil {
                connection.cancel()
            }
        }
    }

    private func respond(to req: CapturedRequest) -> Data {
        let pathOnly = req.target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.target
        if req.method == "GET", pathOnly == ResumableImportDefaults.statusPath {
            return Self.httpResponse(status: "200 OK", json: #"{"capabilities":["resumable_import_uploads"]}"#)
        }
        if req.method == "GET", pathOnly == ResumableImportDefaults.sourcesPath {
            return Self.httpResponse(
                status: "200 OK",
                json: #"{"resumable":{"threshold_bytes":\#(self.thresholdBytes),"chunk_bytes":\#(self.chunkBytes),"max_file_bytes":4294967296}}"#
            )
        }
        if req.method == "POST", pathOnly == ImporterServerURL.uploadsPath {
            let parsed = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
            let clientItemID = parsed?["client_item_id"] as? String ?? "item"
            let total = (parsed?["total_bytes"] as? NSNumber)?.int64Value ?? 0
            let sha = parsed?["sha256"] as? String
            self.state.withLock {
                $0.buffer = Data()
                $0.totalBytes = total
                $0.expectedSHA256 = sha
            }
            return Self.httpResponse(
                status: "201 Created",
                json: #"{"upload_id":"live-1","client_item_id":"\#(clientItemID)","status":"open","next_offset":0,"total_bytes":\#(total),"chunk_bytes":\#(self.chunkBytes),"expires_at":"2026-12-02T12:00:00Z"}"#
            )
        }
        if req.method == "PUT", pathOnly == "\(ImporterServerURL.uploadsPath)/live-1" {
            let (nextOffset, total, complete) = self.state.withLock { st -> (Int64, Int64, Bool) in
                st.putRequests.append(req)
                st.buffer.append(req.body)
                let next = Int64(st.buffer.count)
                return (next, st.totalBytes, next == st.totalBytes)
            }
            return Self.httpResponse(
                status: "200 OK",
                json: #"{"upload_id":"live-1","next_offset":\#(nextOffset),"total_bytes":\#(total),"complete":\#(complete ? "true" : "false"),"expires_at":"2026-12-02T12:00:00Z"}"#
            )
        }
        if req.method == "POST", pathOnly == "\(ImporterServerURL.uploadsPath)/live-1/commit" {
            self.state.withLock { st in
                st.assembledSHA256 = ResumableFileReader.sha256Hex(of: st.buffer)
            }
            return Self.httpResponse(
                status: "200 OK",
                json: #"{"status":"staged","replay":false,"client_item_id":"prior","recommended_action":"start","path":"/imports/live","timestamp":"20261125_120500"}"#
            )
        }
        if req.method == "POST", pathOnly == ImporterServerURL.startPath {
            return Self.httpResponse(status: "200 OK", json: #"{"status":"ok","task_id":"live-task","import_id":"20261125_120500"}"#)
        }
        return Self.httpResponse(status: "404 Not Found", json: #"{"error":"not found"}"#)
    }

    private static func httpResponse(status: String, json: String) -> Data {
        let body = Data(json.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n"
        return Data(header.utf8) + body
    }
}
