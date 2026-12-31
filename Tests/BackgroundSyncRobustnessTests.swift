// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import BackgroundTasks
import Foundation
import Network
import os
import SolstonePhotosCore
import XCTest

nonisolated final class BackgroundSyncRobustnessTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        TransferURLProtocol.reset()
        for dir in self.tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        self.tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "BgSyncRobust") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempDirectories.append(dir)
        return dir
    }

    // MARK: - AC-1: Real Loopback didSendBodyData (.file and .streamed)

    func testTransferTransportDeliversMonotonicOnBytesSentForBothFileAndStreamedBodies() async throws {
        let server = try await ThrottledUploadLoopbackServer.start(
            readChunkBytes: 64 * 1024,
            delayMilliseconds: 4
        )
        defer { server.stop() }

        let dir = try self.makeTempDir("LoopbackProgress")
        let payloadSize = 6 * 1024 * 1024 // 6 MiB — exceeds loopback socket auto-tuned buffer so .file emits >= 2 callbacks
        let payloadData = Data(repeating: 0x5A, count: payloadSize)

        let transport = TransferTransport(sessionConfiguration: .ephemeral)
        defer { transport.invalidateAndCancel() }
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
            port: server.port,
            dispatchOwner: TransferDispatchOwner(
                pairingGeneration: 1,
                ownerID: UUID(),
                credentialCID: "loopback-cid"
            )
        )

        // 1. `.file(URL)` body
        let fileBodyURL = dir.appendingPathComponent("file-body.bin")
        try payloadData.write(to: fileBodyURL)
        let fileManifest = Self.makeShareManifest(itemID: UUID(), byteCount: payloadSize)
        let fileItem = TransferStoredItem(manifest: fileManifest, directoryURL: dir)
        let fileProgress = ProgressRecorderBox()
        let fileResult = await transport.send(
            item: fileItem,
            body: .file(fileBodyURL),
            endpoint: endpoint,
            phase: .save,
            onBytesSent: { sent, expected in
                fileProgress.append(sent: sent, expected: expected)
            }
        )
        XCTAssertEqual(fileResult.statusCode, 200)
        let fileSamples = fileProgress.snapshot()
        XCTAssertGreaterThanOrEqual(fileSamples.count, 2, "expected multiple didSendBodyData callbacks for .file body")
        for pair in zip(fileSamples, fileSamples.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.1.sent, pair.0.sent, ".file progress must be monotonic")
        }
        XCTAssertGreaterThanOrEqual(fileSamples.last?.sent ?? 0, Int64(payloadSize))

        // 2. `.streamed(TransferStreamedBody)` body
        let rawPayloadURL = dir.appendingPathComponent("streamed-raw.bin")
        try payloadData.write(to: rawPayloadURL)
        let streamedBody = TransferStreamedBody(
            prefix: Data("--boundary\r\nContent-Disposition: form-data; name=\"file\"; filename=\"blob.bin\"\r\n\r\n".utf8),
            fileURL: rawPayloadURL,
            fileLength: Int64(payloadSize),
            suffix: Data("\r\n--boundary--\r\n".utf8)
        )
        let streamedManifest = Self.makeShareManifest(itemID: UUID(), byteCount: Int(streamedBody.contentLength))
        let streamedItem = TransferStoredItem(manifest: streamedManifest, directoryURL: dir)
        let streamedProgress = ProgressRecorderBox()
        let streamedResult = await transport.send(
            item: streamedItem,
            body: .streamed(streamedBody),
            endpoint: endpoint,
            phase: .save,
            onBytesSent: { sent, expected in
                streamedProgress.append(sent: sent, expected: expected)
            }
        )
        XCTAssertEqual(streamedResult.statusCode, 200)
        let streamedSamples = streamedProgress.snapshot()
        XCTAssertGreaterThanOrEqual(streamedSamples.count, 2, "expected multiple didSendBodyData callbacks for .streamed body")
        for pair in zip(streamedSamples, streamedSamples.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.1.sent, pair.0.sent, ".streamed progress must be monotonic")
        }
        XCTAssertGreaterThanOrEqual(streamedSamples.last?.sent ?? 0, streamedBody.contentLength)
    }

    // MARK: - AC-1: TransferEngine Byte Accounting, Stale Attempt Tokens, Mirror Sequence, .startPending, Resumable Rate

    @MainActor
    func testTransferStatusMirrorRejectsOutOfOrderSequenceSnapshots() {
        let mirror = TransferStatusMirror()
        let sourceKey = ObserverAudioTransferSource.share

        let newer = TransferStatusSnapshot(
            counters: TransferCounters(queuedCount: 0, attentionCount: 0, inFlightCount: 0, deliveredCount: 1, droppedCount: 0),
            paused: false,
            policyPaused: false,
            backoffPendingCount: 0,
            soonestNextAttemptAt: nil,
            endpointHeld: false,
            lastEventSummary: "delivered",
            lastUpdatedAt: Date(),
            sources: [
                sourceKey: TransferSourceStatusSnapshot(
                    queuedCount: 0, attentionCount: 0, inFlightCount: 0, deliveredCount: 1, droppedCount: 0,
                    lastDeliveredAt: Date(), lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 1024,
                    queuedBytes: 0, inFlightBytesSent: 0
                ),
            ],
            aggregateBytesPerSecond: 1024,
            sequence: 10
        )
        let stale = TransferStatusSnapshot(
            counters: TransferCounters(queuedCount: 1, attentionCount: 0, inFlightCount: 1, deliveredCount: 0, droppedCount: 0),
            paused: false,
            policyPaused: false,
            backoffPendingCount: 0,
            soonestNextAttemptAt: nil,
            endpointHeld: false,
            lastEventSummary: "sending",
            lastUpdatedAt: Date(),
            sources: [
                sourceKey: TransferSourceStatusSnapshot(
                    queuedCount: 1, attentionCount: 0, inFlightCount: 1, deliveredCount: 0, droppedCount: 0,
                    lastDeliveredAt: nil, lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 512,
                    queuedBytes: 5_000_000, inFlightBytesSent: 1_000_000
                ),
            ],
            aggregateBytesPerSecond: 512,
            sequence: 9
        )

        mirror.apply(snapshot: newer)
        XCTAssertEqual(mirror.deliveredCount, 1)
        XCTAssertEqual(mirror.queuedCount, 0)

        // Applying an older sequence must be silently ignored (never revives delivered items or regresses bytes)
        mirror.apply(snapshot: stale)
        XCTAssertEqual(mirror.deliveredCount, 1)
        XCTAssertEqual(mirror.queuedCount, 0)
        XCTAssertEqual(mirror.sources[sourceKey]?.queuedBytes, 0)
        XCTAssertEqual(mirror.sources[sourceKey]?.inFlightBytesSent, 0)

        // Equal non-zero sequence is also rejected
        var duplicate = stale
        duplicate.sequence = 10
        mirror.apply(snapshot: duplicate)
        XCTAssertEqual(mirror.deliveredCount, 1)
    }

    @MainActor
    func testSendableUploadBytesExcludesBlockedAndAuthHeldSourcesAndAddsFolders() {
        let mirror = TransferStatusMirror()
        mirror.apply(snapshot: TransferStatusSnapshot(
            counters: .empty,
            paused: false,
            policyPaused: false,
            backoffPendingCount: 0,
            soonestNextAttemptAt: nil,
            endpointHeld: false,
            lastEventSummary: nil,
            lastUpdatedAt: Date(),
            sources: [
                ObserverAudioTransferSource.share: TransferSourceStatusSnapshot(
                    queuedCount: 1, attentionCount: 0, inFlightCount: 1, deliveredCount: 0, droppedCount: 0,
                    lastDeliveredAt: nil, lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 0,
                    queuedBytes: 20_000_000, inFlightBytesSent: 5_000_000
                ),
                CalendarTransfer.sourceKey: TransferSourceStatusSnapshot(
                    queuedCount: 1, attentionCount: 0, inFlightCount: 0, deliveredCount: 0, droppedCount: 0,
                    lastDeliveredAt: nil, lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 0,
                    authHeld: true,
                    queuedBytes: 10_000_000, inFlightBytesSent: 0
                ),
                PhotosLibraryWire.sourceKey: TransferSourceStatusSnapshot(
                    queuedCount: 2, attentionCount: 0, inFlightCount: 0, deliveredCount: 0, droppedCount: 0,
                    lastDeliveredAt: nil, lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 0,
                    queuedBytes: 8_000_000, inFlightBytesSent: 0
                ),
            ],
            aggregateBytesPerSecond: 0,
            sequence: 1
        ))

        let result = sendableUploadBytes(
            mirror: mirror,
            excludedSourceKeys: [PhotosLibraryWire.sourceKey],
            foldersSendableBytes: 4_000_000
        )
        // share (20M total, 5M sent) + folders (4M) = 24M total, 19M remaining; authHeld calendar & excluded photos omitted
        XCTAssertEqual(result.totalBytes, 24_000_000)
        XCTAssertEqual(result.remainingBytes, 19_000_000)
    }

    func testTransferEngineByteAccountingStaleTokenStartPendingAndResumableRate() async throws {
        let dir = try self.makeTempDir("EngineBytes")
        let spool = TransferSpool(rootURL: dir.appendingPathComponent("spool", isDirectory: true))
        let mirror = await MainActor.run { TransferStatusMirror() }
        let resolver = TransferEndpointResolverStub(.unavailable("offline"))

        let engine = TransferEngine(
            spool: spool,
            transport: TransferTransport(sessionConfiguration: .ephemeral),
            endpointResolver: resolver,
            statusMirror: mirror
        )
        try await engine.start()

        let itemID = UUID()
        let payloadSize = 512 * 1024
        let manifest = Self.makeShareManifest(itemID: itemID, byteCount: payloadSize)
        try await engine.enqueue(manifest: manifest, payloads: ["raw": Data(repeating: 0x22, count: payloadSize)])
        await engine.flushStatusUpdate()

        let queuedBytes = await MainActor.run { mirror.sources[ObserverAudioTransferSource.share]?.queuedBytes }
        XCTAssertEqual(queuedBytes, Int64(payloadSize))

        // Gate an active in-flight dispatch cleanly in `TransferTransport(admission:)` before any
        // URLSession task starts (zero concurrent didSendBodyData noise!) so both the attemptToken
        // guard and monotonic-max guard are 100% deterministic and falsifiable.
        let admissionGate = AdmissionGateBox()
        defer { admissionGate.release() }
        let liveEndpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            port: 9,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "gate-cid")
        )
        let liveSpool = TransferSpool(rootURL: dir.appendingPathComponent("live-spool", isDirectory: true))
        let liveMirror = await MainActor.run { TransferStatusMirror() }
        let liveEngine = TransferEngine(
            spool: liveSpool,
            transport: TransferTransport(
                sessionConfiguration: .ephemeral,
                admission: { _ in
                    await admissionGate.wait()
                }
            ),
            endpointResolver: TransferEndpointResolverStub(.available(liveEndpoint)),
            statusMirror: liveMirror,
            bodyBuilder: { item, spool in
                if item.manifest.saveThenStart?.phase == .savePending {
                    return try ShareImportSaveBody.build(item: item, spool: spool)
                }
                return try DefaultTransferBodyBuilder.build(item: item, spool: spool)
            }
        )
        try await liveEngine.start()
        let activeID = UUID()
        let activeSize = 256 * 1024
        let activeData = Data(repeating: 0x2A, count: activeSize)
        let activeManifest = TransferManifest(
            itemID: activeID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "active.bin",
                    filename: "active.bin",
                    contentType: "application/octet-stream",
                    byteCount: activeSize,
                    requiredForDispatch: true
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
                filename: "active.bin",
                originApp: nil,
                itemTime: nil,
                bytes: Int64(activeSize),
                requestSource: "file"
            )),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
        try await liveEngine.enqueue(manifest: activeManifest, payloads: ["file": activeData])
        await liveEngine.kick()

        // Wait until dispatch is parked inside `admission:` with an active attemptToken and 0 bytes sent
        var liveToken: UUID?
        let tokenDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < tokenDeadline {
            if let token = await liveEngine.activeAttemptToken(for: activeID), admissionGate.isWaiting {
                liveToken = token
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let realToken = try XCTUnwrap(liveToken, "expected active in-flight upload attempt token")
        await liveEngine.flushStatusUpdate()
        let initialSent = await MainActor.run { liveMirror.sources[ObserverAudioTransferSource.share]?.inFlightBytesSent ?? -1 }
        XCTAssertEqual(initialSent, 0)

        // 1. Valid token advances inFlightBytesSent to exact 150_000
        await liveEngine.noteInFlightBytesSent(itemID: activeID, attemptToken: realToken, bytesSent: 150_000)
        await liveEngine.flushStatusUpdate()
        let advancedBytes = await MainActor.run { liveMirror.sources[ObserverAudioTransferSource.share]?.inFlightBytesSent ?? 0 }
        XCTAssertEqual(advancedBytes, 150_000)

        // 2. Mismatched attemptToken with larger byte count (200_000) MUST be rejected (falsifies token-guard removal)
        await liveEngine.noteInFlightBytesSent(itemID: activeID, attemptToken: UUID(), bytesSent: 200_000)
        await liveEngine.flushStatusUpdate()
        let afterStaleToken = await MainActor.run { liveMirror.sources[ObserverAudioTransferSource.share]?.inFlightBytesSent ?? 0 }
        XCTAssertEqual(afterStaleToken, 150_000, "mismatched attemptToken must be rejected while in-flight")

        // 3. Valid attemptToken with smaller out-of-order byte count (32_000) MUST NOT regress (falsifies monotonic-max removal)
        await liveEngine.noteInFlightBytesSent(itemID: activeID, attemptToken: realToken, bytesSent: 32_000)
        await liveEngine.flushStatusUpdate()
        let afterSmallerBytes = await MainActor.run { liveMirror.sources[ObserverAudioTransferSource.share]?.inFlightBytesSent ?? 0 }
        XCTAssertEqual(afterSmallerBytes, 150_000, "smaller out-of-order byte count must not regress inFlightBytesSent")

        // 4. Valid attemptToken with larger byte count (200_000) advances cleanly
        await liveEngine.noteInFlightBytesSent(itemID: activeID, attemptToken: realToken, bytesSent: 200_000)
        await liveEngine.flushStatusUpdate()
        let afterValidAdvance = await MainActor.run { liveMirror.sources[ObserverAudioTransferSource.share]?.inFlightBytesSent ?? 0 }
        XCTAssertEqual(afterValidAdvance, 200_000)

        admissionGate.release()
        await liveEngine.pause()

        // Resumable `.startPending` keeps remaining bytes at 0 (no jump-back to full size!)
        let resumableID = UUID()
        let resumableSize: Int64 = 256 * 1024
        let resumablePayloadURL = dir.appendingPathComponent("big.bin")
        try Data(repeating: 0x33, count: Int(resumableSize)).write(to: resumablePayloadURL)
        let resumableManifest = TransferManifest(
            itemID: resumableID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "raw",
                    kind: .file,
                    relativePath: "big.bin",
                    filename: "big.bin",
                    contentType: "application/octet-stream",
                    byteCount: Int(resumableSize),
                    requiredForDispatch: true
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .saveThenStart,
                path: ImporterServerURL.savePath,
                startPath: ImporterServerURL.startPath
            ),
            saveThenStart: TransferSaveThenStartState(
                phase: .startPending,
                savedPath: "/imports/live",
                savedTimestamp: "20261213_120000",
                recommendedAction: "start",
                resumable: TransferResumableUploadState(
                    uploadID: "u-1",
                    remoteOffset: resumableSize,
                    totalBytes: resumableSize,
                    chunkBytes: ResumableImportDefaults.chunkBytes,
                    phase: .checking
                )
            )
        )
        _ = try await engine.enqueueIfAbsent(manifest: resumableManifest, payloadFileURLs: ["raw": resumablePayloadURL])
        await engine.flushStatusUpdate()
        let shareStatus = await MainActor.run { mirror.sources[ObserverAudioTransferSource.share] }
        XCTAssertEqual(shareStatus?.queuedBytes, Int64(payloadSize) + resumableSize)
        XCTAssertEqual(shareStatus?.inFlightBytesSent, resumableSize)

        // Resumable chunk delivery updates aggregateBytesPerSecond > 0
        let resumableServer = try await MinimalResumableLoopbackServer.start(
            thresholdBytes: 64 * 1024,
            chunkBytes: 64 * 1024
        )
        defer { resumableServer.stop() }
        let resSpool = TransferSpool(rootURL: dir.appendingPathComponent("res-spool", isDirectory: true))
        let resMirror = await MainActor.run { TransferStatusMirror() }
        let resEndpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:\(resumableServer.port)")!,
            port: resumableServer.port,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "res-cid")
        )
        let resTransport = TransferTransport(sessionConfiguration: .ephemeral)
        let resEngine = TransferEngine(
            spool: resSpool,
            transport: resTransport,
            endpointResolver: TransferEndpointResolverStub(.available(resEndpoint)),
            statusMirror: resMirror,
            bodyBuilder: { item, spool in
                if item.manifest.saveThenStart?.phase == .savePending {
                    return try ShareImportSaveBody.build(item: item, spool: spool)
                }
                return try DefaultTransferBodyBuilder.build(item: item, spool: spool)
            },
            resumableImportProbe: JournalResumableImportCapabilityProbe(transport: resTransport)
        )
        try await resEngine.start()
        let chunkedID = UUID()
        let chunkedData = Data(repeating: 0x44, count: 160 * 1024)
        let chunkedManifest = TransferManifest(
            itemID: chunkedID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "chunked.bin",
                    filename: "chunked.bin",
                    contentType: "application/octet-stream",
                    byteCount: chunkedData.count,
                    contentHash: ResumableFileReader.sha256Hex(of: chunkedData),
                    requiredForDispatch: true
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
                filename: "chunked.bin",
                originApp: nil,
                itemTime: nil,
                bytes: Int64(chunkedData.count),
                requestSource: "file"
            )),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
        try await resEngine.enqueue(manifest: chunkedManifest, payloads: ["file": chunkedData])
        await resEngine.kick()
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let done = await MainActor.run { resMirror.sources[ObserverAudioTransferSource.share]?.deliveredCount ?? 0 }
            if done >= 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let delivered = await MainActor.run { resMirror.sources[ObserverAudioTransferSource.share]?.deliveredCount ?? 0 }
        XCTAssertEqual(delivered, 1, "resumable loopback upload must deliver cleanly")
        let aggRate = await MainActor.run { aggregateTransferBytesPerSecond(mirror: resMirror) }
        XCTAssertGreaterThan(aggRate, 0, "resumable chunk uploads must update aggregateBytesPerSecond")
    }

    // MARK: - AC-1 / AC-4: FoldersEngine.sendableWaitingBytes & onProgressChanged

    @MainActor
    func testFoldersEngineSendableWaitingBytesFiltersMetadataAndRemovedAndFiresOnProgressChanged() async throws {
        let root = try self.makeTempDir("FoldersBytes")
        let folderDir = root.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let tBase: Int64 = 1_795_689_600_000
        let clock = RobustnessFolderClock(ms: tBase + 360_000)
        // Content file (.md -> content), metadata-only large binary (.bin -> metadata)
        let noteData = Data(repeating: 0x61, count: 4_096)
        let binaryData = Data(repeating: 0x62, count: 100_000)
        let noteURL = folderDir.appendingPathComponent("note.md")
        let binURL = folderDir.appendingPathComponent("archive.bin")
        try noteData.write(to: noteURL)
        try binaryData.write(to: binURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(tBase + 60_000) / 1000.0)], ofItemAtPath: noteURL.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(tBase + 120_000) / 1000.0)], ofItemAtPath: binURL.path)

        let transport = RobustnessFoldersTransport()
        transport.failUploads = true
        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { true }

        let pickedFolderID = await engine.handlePickedFolder(url: folderDir)
        let folderID = try XCTUnwrap(pickedFolderID)
        _ = await engine.confirmFolder(folderID: folderID, range: .last30Days)

        // Delivery failed (transient) -> segment remains queued!
        // `note.md` (4096 B, .content) MUST be counted; `archive.bin` (100000 B, .metadata) MUST be excluded!
        XCTAssertEqual(engine.sendableWaitingBytes, Int64(noteData.count))

        // Now advance past retry backoff, allow upload to succeed, and confirm `onProgressChanged` fires when draining
        var progressTicks = 0
        engine.onProgressChanged = { progressTicks += 1 }
        transport.failUploads = false
        clock.ms += 600_000
        await engine.drainPending(allowCloudFetch: false)
        XCTAssertGreaterThanOrEqual(progressTicks, 1, "drainPending must invoke onProgressChanged after segment outcome")
        XCTAssertEqual(engine.sendableWaitingBytes, 0)

        // Removing the note creates a `.removed` event -> sendableWaitingBytes MUST stay 0 even while queued!
        transport.failUploads = true
        try FileManager.default.removeItem(at: noteURL)
        clock.ms = tBase + 900_000
        _ = await engine.backgroundRefresh()
        XCTAssertEqual(engine.sendableWaitingBytes, 0, "removed events must contribute 0 bytes")
    }

    // MARK: - AC-6: BackgroundTunnelGrantLedger, sync-processing, cold-wake safety & expiration ordering

    @MainActor
    func testBackgroundTunnelGrantLedgerRefcountingSameEpochFastPathAndSustainPreservation() async {
        var connectCalls = 0
        var syncEndpointCalls = 0
        var disconnectCalls = 0
        var isConnected = false
        var epoch: UInt64?
        var inBackground = true
        var otherSustainer = false

        let ledger = BackgroundTunnelGrantLedger(
            connectForRefresh: { onStartDial in
                connectCalls += 1
                onStartDial()
                isConnected = true
                epoch = 42
                return true
            },
            currentVerifiedEpoch: { epoch },
            isTunnelConnected: { isConnected },
            syncConnectedEndpoint: { syncEndpointCalls += 1 },
            disconnectOwnedTunnel: {
                disconnectCalls += 1
                isConnected = false
                epoch = nil
            },
            isInBackground: { inBackground },
            isOtherSustainerActive: { otherSustainer }
        )

        let g1 = UUID()
        let g2 = UUID()
        let ok1 = await ledger.acquire(grant: g1)
        XCTAssertTrue(ok1)
        XCTAssertTrue(ledger.isUsingTunnel)
        XCTAssertEqual(connectCalls, 1)
        XCTAssertEqual(syncEndpointCalls, 1)

        // Overlapping grant at same verified epoch takes fast path (0 redundant connect/probe)
        let ok2 = await ledger.acquire(grant: g2)
        XCTAssertTrue(ok2)
        XCTAssertEqual(connectCalls, 1)
        XCTAssertEqual(syncEndpointCalls, 1)

        // Releasing first grant keeps tunnel open because sibling grant is still active
        await ledger.release(grant: g1)
        XCTAssertTrue(ledger.isUsingTunnel)
        XCTAssertEqual(disconnectCalls, 0)

        // Releasing final grant disconnects owned tunnel exactly once
        await ledger.release(grant: g2)
        XCTAssertFalse(ledger.isUsingTunnel)
        XCTAssertEqual(disconnectCalls, 1)

        // Foregrounded release does NOT disconnect
        inBackground = false
        let g3 = UUID()
        let ok3 = await ledger.acquire(grant: g3)
        XCTAssertTrue(ok3)
        await ledger.release(grant: g3)
        XCTAssertEqual(disconnectCalls, 1)

        // Audio/export-sustained background release does NOT disconnect
        inBackground = true
        otherSustainer = true
        let g4 = UUID()
        let ok4 = await ledger.acquire(grant: g4)
        XCTAssertTrue(ok4)
        await ledger.release(grant: g4)
        XCTAssertEqual(disconnectCalls, 1)

        // Cancelled task before acquire leaves activeGrants empty (no grant leak!)
        otherSustainer = false
        let cancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await ledger.acquire(grant: UUID())
        }
        let cancelledResult = await cancelledTask.value
        XCTAssertFalse(cancelledResult)
        XCTAssertFalse(ledger.isUsingTunnel)
    }

    @MainActor
    func testSyncProcessingSchedulingSerializationColdWakeGuardAgeGateAndCalendarRefreshTunnel() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        await rig.harness.engine.launch()
        XCTAssertFalse(rig.harness.engine.wantsBackgroundRefresh)

        var submitted: [BGTaskRequest] = []
        var cancelled: [String] = []
        var isPairedAndConfirmed = true
        var isBootstrapped = false
        var hasBacklog = true

        var connectCalls = 0
        var disconnectCalls = 0
        let ledger = BackgroundTunnelGrantLedger(
            connectForRefresh: { onStartDial in
                connectCalls += 1
                onStartDial()
                return true
            },
            currentVerifiedEpoch: { 1 },
            isTunnelConnected: { true },
            disconnectOwnedTunnel: { disconnectCalls += 1 },
            isInBackground: { true },
            isOtherSustainerActive: { false }
        )

        var eventLog: [String] = []
        var suspendFirstSubmit = false
        var firstSubmitEntered = false
        var resumeFirstSubmit: CheckedContinuation<Void, Never>?
        let refresh = CalendarBackgroundRefresh(
            engine: rig.harness.engine,
            registrationStandIn: { true },
            asyncSubmitter: { request in
                if suspendFirstSubmit {
                    suspendFirstSubmit = false
                    firstSubmitEntered = true
                    await withCheckedContinuation { continuation in
                        resumeFirstSubmit = continuation
                    }
                }
                submitted.append(request)
                eventLog.append("submit:\(request.identifier)")
            },
            canceller: { id in
                cancelled.append(id)
                eventLog.append("cancel:\(id)")
            }
        )
        refresh.sync = BackgroundSyncOpportunity(
            canSync: { isPairedAndConfirmed },
            isBootstrapped: { isBootstrapped },
            hasBacklog: { hasBacklog },
            bootstrap: {
                eventLog.append("bootstrap")
                isBootstrapped = true
            },
            drainLoop: {
                eventLog.append("drainLoop")
                hasBacklog = false
                return true
            },
            ledger: ledger
        )
        refresh.register()

        // 1. Backlog schedules sync-processing with network=true, externalPower=false even with all periodic sources OFF
        await refresh.scheduleAsync()
        let syncReq = try XCTUnwrap(submitted.first(where: { $0.identifier == CalendarBackgroundRefresh.syncProcessingIdentifier }) as? BGProcessingTaskRequest)
        XCTAssertTrue(syncReq.requiresNetworkConnectivity)
        XCTAssertFalse(syncReq.requiresExternalPower)
        XCTAssertTrue(cancelled.isEmpty)

        // 2. Cold-wake guard: when !isBootstrapped and hasBacklog == false, NEVER cancel pending sync-processing
        submitted.removeAll()
        cancelled.removeAll()
        hasBacklog = false
        isBootstrapped = false
        await refresh.scheduleSyncProcessingIfNeededAsync()
        XCTAssertTrue(cancelled.isEmpty, "unbootstrapped cold wake must never cancel pending sync-processing")

        // 3. Once bootstrapped with 0 backlog, cancel cleanly
        isBootstrapped = true
        await refresh.scheduleSyncProcessingIfNeededAsync()
        XCTAssertEqual(cancelled, [CalendarBackgroundRefresh.syncProcessingIdentifier])

        // 4. Unconfirmed pairing (`!canSync`) cancels even with backlog
        cancelled.removeAll()
        hasBacklog = true
        isPairedAndConfirmed = false
        await refresh.scheduleSyncProcessingIfNeededAsync()
        XCTAssertEqual(cancelled, [CalendarBackgroundRefresh.syncProcessingIdentifier])
        isPairedAndConfirmed = true

        // 5. True overlapping FIFO serialization: suspend first submit on a CheckedContinuation,
        // start second while first is suspended, prove second cannot overtake first, and assert order [t1, t2] with 0 cancels.
        submitted.removeAll()
        cancelled.removeAll()
        let t1 = Date(timeIntervalSinceNow: 60)
        let t2 = Date(timeIntervalSinceNow: 900)
        suspendFirstSubmit = true
        firstSubmitEntered = false
        let firstTask = Task { @MainActor in
            await refresh.scheduleSyncProcessingIfNeededAsync(earliestBeginDate: t1)
        }
        while !firstSubmitEntered {
            await Task.yield()
        }
        let secondTask = Task { @MainActor in
            await refresh.scheduleSyncProcessingIfNeededAsync(earliestBeginDate: t2)
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(submitted.isEmpty, "second schedule call must wait behind suspended first call")
        resumeFirstSubmit?.resume()
        resumeFirstSubmit = nil
        await firstTask.value
        await secondTask.value
        XCTAssertTrue(cancelled.isEmpty)
        XCTAssertEqual(submitted.map(\.earliestBeginDate), [t1, t2])

        // Submit followed by backlog dropping to 0 cancels cleanly
        hasBacklog = false
        await refresh.scheduleSyncProcessingIfNeededAsync()
        XCTAssertEqual(cancelled, [CalendarBackgroundRefresh.syncProcessingIdentifier])

        // 6. Cold-wake sync-processing run: bootstrap -> acquire -> drainLoop -> release/disconnect -> complete(true)
        isBootstrapped = false
        hasBacklog = true
        connectCalls = 0
        disconnectCalls = 0
        eventLog.removeAll()
        let syncOK = await refresh.runSyncProcessingForTesting()
        XCTAssertTrue(syncOK)
        XCTAssertEqual(connectCalls, 1)
        XCTAssertEqual(disconnectCalls, 1)
        XCTAssertTrue(eventLog.starts(with: ["bootstrap", "drainLoop"]))

        // 7. calendar-refresh with Photos OFF connects tunnel BEFORE draining and finishes real TransferEngine HTTP delivery BEFORE disconnecting!
        do {
            let realDir = try self.makeTempDir("CalRefreshRealDrain")
            let delayedServer = try await DelayedOKLoopbackServer.start(delayMilliseconds: 80)
            defer { delayedServer.stop() }
            let realMirror = TransferStatusMirror()
            let realEndpoint = TransferResolvedEndpoint(
                baseURL: URL(string: "http://127.0.0.1:\(delayedServer.port)")!,
                port: delayedServer.port,
                dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "cal-drain")
            )
            let realResolver = TransferEndpointResolverStub(.unavailable("not connected"))
            let realEngine = TransferEngine(
                spool: TransferSpool(rootURL: realDir.appendingPathComponent("spool", isDirectory: true)),
                transport: TransferTransport(sessionConfiguration: .ephemeral),
                endpointResolver: realResolver,
                statusMirror: realMirror,
                bodyBuilder: { _, _ in .inMemory(Data("{}".utf8)) }
            )
            try await realEngine.start()
            let realItemID = UUID()
            let realManifest = TransferManifest(
                itemID: realItemID,
                source: CalendarTransfer.sourceKey,
                createdAt: Date(),
                priority: TransferPriorityInputs(basePriority: .normal, sourceKey: CalendarTransfer.sourceKey),
                payloadParts: [
                    TransferPayloadPartDescriptor(
                        partID: "note",
                        kind: .text,
                        relativePath: "note.json",
                        filename: "note.json",
                        contentType: "application/json",
                        byteCount: 2,
                        requiredForDispatch: true
                    ),
                ],
                endpoint: TransferEndpointDescriptor(
                    destinationKind: .observerIngest,
                    path: "/app/observer/ingest"
                ),
                observerIngest: TransferObserverIngestMetadata(
                    segment: "seg-1",
                    day: "20261213",
                    startedAt: Date(),
                    durationS: 1,
                    sources: ["calendar"],
                    chunkIndex: 0,
                    sessionID: UUID(),
                    modeRawValue: "calendar",
                    segmentID: UUID()
                )
            )
            _ = try await realEngine.enqueue(manifest: realManifest, payloads: ["note": Data("{}".utf8)])
            await realEngine.flushStatusUpdate()

            var realOrder: [String] = []
            await realEngine.registerDeliveredHook(sourceKey: CalendarTransfer.sourceKey) { _, _ in
                await MainActor.run { realOrder.append("delivered") }
            }
            var connected = false
            let realLedger = BackgroundTunnelGrantLedger(
                connectForRefresh: { onStartDial in
                    onStartDial()
                    connected = true
                    realResolver.setResolution(.available(realEndpoint))
                    await realEngine.endpointAvailabilityChanged()
                    realOrder.append("connect")
                    return true
                },
                currentVerifiedEpoch: { connected ? 7 : nil },
                isTunnelConnected: { connected },
                disconnectOwnedTunnel: {
                    connected = false
                    realResolver.setResolution(.unavailable("disconnected"))
                    realOrder.append("disconnect")
                },
                isInBackground: { true },
                isOtherSustainerActive: { false }
            )
            let realRefresh = CalendarBackgroundRefresh(
                engine: rig.harness.engine,
                registrationStandIn: { true },
                asyncSubmitter: { _ in }
            )
            realRefresh.sync = BackgroundSyncOpportunity(
                canSync: { true },
                isBootstrapped: { true },
                hasBacklog: { realMirror.queuedCount > 0 || realMirror.inFlightCount > 0 },
                bootstrap: {},
                drainLoop: {
                    var previous = realMirror.queuedCount
                    var stalled = 0
                    while !Task.isCancelled && connected {
                        await realEngine.kick()
                        await realEngine.flushStatusUpdate()
                        let decision = evaluateDrainRound(DrainRoundInput(
                            previousTotal: previous,
                            currentTotal: realMirror.queuedCount,
                            inFlight: realMirror.inFlightCount,
                            stalledRounds: stalled,
                            backoffPendingCount: realMirror.backoffPendingCount,
                            endpointHeld: realMirror.endpointHeld
                        ))
                        switch decision {
                        case .finished:
                            return true
                        case .stalled:
                            return realMirror.queuedCount == 0
                        case .keepGoing(let nextPrev, let nextStalled):
                            previous = nextPrev
                            stalled = nextStalled
                            try? await Task.sleep(for: .milliseconds(25))
                        }
                    }
                    return realMirror.queuedCount == 0
                },
                ledger: realLedger
            )
            realRefresh.register()
            let calOK = await realRefresh.runForTesting(photosOnly: false)
            XCTAssertTrue(calOK)
            XCTAssertEqual(realMirror.deliveredCount, 1, "calendar-refresh with Photos OFF must finish delivering queued item before disconnecting")
            XCTAssertEqual(realOrder, ["connect", "delivered", "disconnect"])
            await realEngine.pause()
        }

        // 8. Age gate closed blocks scheduling & execution
        let suite = "BgSyncRobust.age.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let ageStore = AgeSignalStore(suiteName: suite)
        ageStore.saveOutcome(.stopped)
        var gatedSubmits = 0
        let gatedRefresh = CalendarBackgroundRefresh(
            engine: rig.harness.engine,
            registrationStandIn: { true },
            asyncSubmitter: { _ in gatedSubmits += 1 },
            ageGate: AgeSignalGate(isEnabled: true, store: ageStore)
        )
        gatedRefresh.sync = refresh.sync
        gatedRefresh.register()
        hasBacklog = true
        await gatedRefresh.scheduleAsync()
        XCTAssertEqual(gatedSubmits, 0)
        let gatedRun = await gatedRefresh.runSyncProcessingForTesting()
        XCTAssertFalse(gatedRun)
    }

    /// A cold launch for photos alone loads no queue, so what a new pairing owes has to run here, before the
    /// journal is reached.
    @MainActor
    func testAPhotosRunFinishesANewPairingBeforeItConnects() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        var order: [String] = []
        let refresh = CalendarBackgroundRefresh(
            engine: rig.harness.engine, registrationStandIn: { true }, asyncSubmitter: { _ in }
        )
        refresh.finishOwedNewPairing = { order.append("new pairing") }
        refresh.photos = PhotosRefreshOpportunity(
            wantsRefresh: { true },
            hasBacklog: { false },
            connect: {
                order.append("connect")
                return true
            },
            deliver: {
                order.append("photos")
                return true
            },
            release: {}
        )
        refresh.register()
        let ok = await refresh.runForTesting(photosOnly: true)
        XCTAssertTrue(ok)
        XCTAssertEqual(order, ["new pairing", "connect", "photos"])
    }

    @MainActor
    func testSingleOwnerExpirationOrdersDisconnectAndAsyncRescheduleBeforeCompleteAcrossAllThreeHandlers() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])

        // 1. sync-processing mid-drain expiration: disconnect -> async reschedule -> onComplete(false)
        do {
            var order: [String] = []
            let ledger = BackgroundTunnelGrantLedger(
                connectForRefresh: { onStartDial in
                    onStartDial()
                    return true
                },
                currentVerifiedEpoch: { 1 },
                isTunnelConnected: { true },
                disconnectOwnedTunnel: {
                    await Task.yield()
                    order.append("disconnect")
                },
                isInBackground: { true },
                isOtherSustainerActive: { false }
            )
            let refresh = CalendarBackgroundRefresh(
                engine: rig.harness.engine,
                registrationStandIn: { true },
                asyncSubmitter: { req in
                    await Task.yield()
                    order.append("reschedule:\(req.identifier)")
                }
            )
            var fireExp: (@Sendable () -> Void)?
            refresh.sync = BackgroundSyncOpportunity(
                canSync: { true },
                isBootstrapped: { true },
                hasBacklog: { true },
                bootstrap: {},
                drainLoop: {
                    fireExp?()
                    try? await Task.sleep(for: .seconds(5))
                    return false
                },
                ledger: ledger
            )
            refresh.register()
            let ok = await refresh.runSyncProcessingForTesting(setExpiration: { fireExp = $0 })
            order.append("complete:\(ok)")
            XCTAssertFalse(ok)
            XCTAssertEqual(
                order,
                ["disconnect", "reschedule:\(CalendarBackgroundRefresh.syncProcessingIdentifier)", "complete:false"]
            )
        }

        // 1b. sync-processing cold-wake expiration DURING bootstrap() (!isBootstrapped && !hasBacklog yet)
        // must fail closed by rescheduling sync-processing strictly before onComplete(false)!
        do {
            var order: [String] = []
            let ledger = BackgroundTunnelGrantLedger(
                connectForRefresh: { onStartDial in onStartDial(); return true },
                currentVerifiedEpoch: { 1 },
                isTunnelConnected: { true },
                disconnectOwnedTunnel: {},
                isInBackground: { true },
                isOtherSustainerActive: { false }
            )
            let refresh = CalendarBackgroundRefresh(
                engine: rig.harness.engine,
                registrationStandIn: { true },
                asyncSubmitter: { req in
                    await Task.yield()
                    order.append("reschedule:\(req.identifier)")
                }
            )
            var fireExp: (@Sendable () -> Void)?
            refresh.sync = BackgroundSyncOpportunity(
                canSync: { true },
                isBootstrapped: { false },
                hasBacklog: { false },
                bootstrap: {
                    fireExp?()
                    try? await Task.sleep(for: .seconds(5))
                },
                drainLoop: { false },
                ledger: ledger
            )
            refresh.register()
            let ok = await refresh.runSyncProcessingForTesting(setExpiration: { fireExp = $0 })
            order.append("complete:\(ok)")
            XCTAssertFalse(ok)
            XCTAssertFalse(ledger.isUsingTunnel)
            XCTAssertEqual(
                order,
                ["reschedule:\(CalendarBackgroundRefresh.syncProcessingIdentifier)", "complete:false"],
                "sync-processing expiring during cold-wake bootstrap must fail closed and reschedule"
            )
        }

        // 2. photos-processing mid-deliver expiration: release -> async reschedule(photos-processing) -> onComplete(false)
        do {
            var order: [String] = []
            let refresh = CalendarBackgroundRefresh(
                engine: rig.harness.engine,
                registrationStandIn: { true },
                asyncSubmitter: { req in
                    await Task.yield()
                    order.append("reschedule:\(req.identifier)")
                }
            )
            var fireExp: (@Sendable () -> Void)?
            refresh.photos = PhotosRefreshOpportunity(
                wantsRefresh: { true },
                hasBacklog: { true },
                connect: { true },
                deliver: {
                    fireExp?()
                    try? await Task.sleep(for: .seconds(5))
                    return false
                },
                release: {
                    await Task.yield()
                    order.append("release")
                }
            )
            refresh.register()
            let ok = await refresh.runForTesting(photosOnly: true, setExpiration: { fireExp = $0 })
            order.append("complete:\(ok)")
            XCTAssertFalse(ok)
            XCTAssertEqual(
                order,
                ["release", "reschedule:\(CalendarBackgroundRefresh.photosProcessingIdentifier)", "complete:false"]
            )
        }

        // 3. calendar-refresh expiration during bootstrap() leaves ledger.activeGrants empty and completes false once
        do {
            let ledger = BackgroundTunnelGrantLedger(
                connectForRefresh: { onStartDial in onStartDial(); return true },
                currentVerifiedEpoch: { 1 },
                isTunnelConnected: { true },
                disconnectOwnedTunnel: {},
                isInBackground: { true },
                isOtherSustainerActive: { false }
            )
            let refresh = CalendarBackgroundRefresh(
                engine: rig.harness.engine,
                registrationStandIn: { true },
                asyncSubmitter: { _ in }
            )
            var fireExp: (@Sendable () -> Void)?
            refresh.sync = BackgroundSyncOpportunity(
                canSync: { true },
                isBootstrapped: { false },
                hasBacklog: { true },
                bootstrap: {
                    fireExp?()
                    try? await Task.sleep(for: .seconds(5))
                },
                drainLoop: { false },
                ledger: ledger
            )
            refresh.register()
            let ok = await refresh.runForTesting(photosOnly: false, setExpiration: { fireExp = $0 })
            XCTAssertFalse(ok)
            XCTAssertFalse(ledger.isUsingTunnel, "expiration during bootstrap must leave activeGrants empty")
        }
    }

    // MARK: - AC-7: Complete Source Coverage, Safari Ghost Backlog, Glow recoverAndWait, activeTransferCount, Share Pairing Refusal

    @MainActor
    func testSafariAuthHeldRefusalPacingAndRefreshAsyncClearing() async {
        let pendingID = UUID()
        var local = SafariBrowserSnapshot(
            confirmed: true,
            heldBytes: 0,
            queuedBytes: 0,
            lastAccepted: Date(),
            lastContact: Date(),
            full: false,
            pendingPeriodIDs: [pendingID]
        )
        let safari = SafariSourceModel(load: { local })
        let mirror = TransferStatusMirror()
        safari.bindTransferMirror(mirror)

        // Initially unadopted local period is sendable
        XCTAssertEqual(safari.waitingCount, 1)
        XCTAssertEqual(safari.unsendableCount, 0)
        XCTAssertTrue(safari.hasSendableBacklog)

        // When browser source is authHeld, even unadopted local periods are unsendable!
        let authHeldBrowser = TransferSourceStatusSnapshot(
            queuedCount: 0, attentionCount: 0, inFlightCount: 0, deliveredCount: 0, droppedCount: 0,
            lastDeliveredAt: nil, lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 0,
            authHeld: true
        )
        mirror.apply(snapshot: TransferStatusSnapshot(
            counters: .empty, paused: false, policyPaused: false, backoffPendingCount: 0,
            soonestNextAttemptAt: nil, endpointHeld: false, lastEventSummary: nil, lastUpdatedAt: Date(),
            sources: ["browser": authHeldBrowser], aggregateBytesPerSecond: 0, sequence: 1
        ))
        XCTAssertEqual(safari.waitingCount, 1)
        XCTAssertEqual(safari.unsendableCount, 1)
        XCTAssertFalse(safari.hasSendableBacklog)

        // Refusal-paced Safari items live in failedCount/refusalPacedCount (excluded from waitingCount and sendable totals)
        let pacedBrowser = TransferSourceStatusSnapshot(
            queuedCount: 0, attentionCount: 2, inFlightCount: 0, deliveredCount: 0, droppedCount: 0,
            lastDeliveredAt: nil, lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 0,
            refusalPacedCount: 2
        )
        local.pendingPeriodIDs = []
        await safari.refreshAsync()
        mirror.apply(snapshot: TransferStatusSnapshot(
            counters: .empty, paused: false, policyPaused: false, backoffPendingCount: 0,
            soonestNextAttemptAt: nil, endpointHeld: false, lastEventSummary: nil, lastUpdatedAt: Date(),
            sources: ["browser": pacedBrowser], aggregateBytesPerSecond: 0, sequence: 2
        ))
        XCTAssertEqual(safari.waitingCount, 0)
        XCTAssertEqual(safari.failedCount, 2)
        XCTAssertEqual(safari.refusalPacedCount, 2)
        XCTAssertEqual(safari.unsendableCount, 0)
        XCTAssertFalse(safari.hasSendableBacklog)

        // After delivery clears mirror + refreshAsync clears local store -> counts drop to 0
        mirror.apply(snapshot: TransferStatusSnapshot(
            counters: .empty, paused: false, policyPaused: false, backoffPendingCount: 0,
            soonestNextAttemptAt: nil, endpointHeld: false, lastEventSummary: nil, lastUpdatedAt: Date(),
            sources: [:], aggregateBytesPerSecond: 0, sequence: 3
        ))
        await safari.refreshAsync()
        XCTAssertEqual(safari.waitingCount, 0)
        XCTAssertEqual(safari.failedCount, 0)
        XCTAssertEqual(safari.unsendableCount, 0)
    }

    @MainActor
    func testGlowRecoverAndWaitEnqueuesDraftBeforeReturningAndDayHomeViewCountsGlowOnce() async throws {
        let dir = try self.makeTempDir("GlowRecover")
        let draftRoot = dir.appendingPathComponent("glow-drafts", isDirectory: true)
        let id = UUID()
        var draft = try GlowDraft(id: id, opened: Date(timeIntervalSince1970: 100), root: draftRoot, zone: .gmt)
        try draft.edit(text: "hello", typing: true, at: 1200)
        try draft.close(at: 1700)

        let spool = TransferSpool(rootURL: dir.appendingPathComponent("spool", isDirectory: true))
        let mirror = TransferStatusMirror()
        let engine = TransferEngine(
            spool: spool,
            transport: TransferTransport(sessionConfiguration: .ephemeral),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline")),
            statusMirror: mirror
        )
        try await engine.start()

        let session = GlowSession(
            engine: engine,
            mirror: mirror,
            draftRoot: draftRoot,
            isEnabled: { true },
            enqueueDraft: { url, targetEngine in
                for (manifest, files) in try GlowDraft(recovering: url).freeze() {
                    _ = try await targetEngine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
                }
            }
        )
        await session.recoverAndWait()
        await engine.flushStatusUpdate()

        let queued = await engine.queuedItems
        XCTAssertNotNil(queued[id], "recoverAndWait must finish enqueueing on-disk draft before returning")
        XCTAssertEqual(session.pendingCount, 1)
        XCTAssertEqual(session.waiting, 1)

        // Verify uploadTotals counts Glow once (no double count) and DayHomeView does not re-add glowSession.waiting
        let store = ShareImportStore(cacheRootURL: dir.appendingPathComponent("share-store", isDirectory: true))
        let uploader = MobileSegmentUploader(
            transferEngine: engine,
            store: MobileSegmentStore(rootURL: dir.appendingPathComponent("seg", isDirectory: true)),
            clock: MockObserverClock()
        )
        let mobile = MobileSegmentTransferHolder(transferEngine: engine, mirror: mirror, uploader: uploader)
        let watch = WatchUploaderHolder(transferEngine: engine, mirror: mirror)
        let share = ShareTransferHolder(transferEngine: engine, mirror: mirror, store: store)
        let totals = uploadTotals(
            mobileSegment: mobile,
            watch: watch,
            share: share,
            glowPending: session.pendingCount,
            glowFailed: session.failedCount
        )
        XCTAssertEqual(totals.pending, 1)
        XCTAssertEqual(totals.failed, 0)

        let dayHomeSource = try StringCatalogTestSource.read(
            StringLiteralGrepSupport.worktreeRoot().appendingPathComponent("Sources/Home/DayHomeView.swift")
        )
        let inventorySource = try StringCatalogTestSource.read(
            StringLiteralGrepSupport.worktreeRoot().appendingPathComponent("Sources/UploadReach.swift")
        )
        XCTAssertTrue(dayHomeSource.contains("var backlogCount: WatchAwareBacklog { self.waiting.current.backlog }"))
        XCTAssertTrue(inventorySource.contains("glowPending: glows.pending"))
        XCTAssertFalse(dayHomeSource.contains("+ (self.appConfig.glowSession?.waiting ?? 0)"))
    }

    @MainActor
    func testActiveTransferCountCoversAllSourcesAndPairingRefusedHidesLargeImportCandidate() async throws {
        let dir = try self.makeTempDir("ActiveCountAndRefusal")
        let mirror = TransferStatusMirror()
        let spool = TransferSpool(rootURL: dir.appendingPathComponent("spool", isDirectory: true))
        let engine = TransferEngine(
            spool: spool,
            transport: TransferTransport(sessionConfiguration: .ephemeral),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline")),
            statusMirror: mirror
        )
        try await engine.start()

        // Enqueue a real >= 16 MiB share import item so `share.onDeviceItems` contains a genuine candidate!
        let largeSize = Int(FinishSyncingCoordinator.byteThreshold)
        let largeFileURL = dir.appendingPathComponent("large-import.bin")
        try Data(count: largeSize).write(to: largeFileURL)
        let largeManifest = TransferManifest(
            itemID: UUID(),
            source: ObserverAudioTransferSource.share,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "large-import.bin",
                    filename: "large-import.bin",
                    contentType: "application/octet-stream",
                    byteCount: largeSize,
                    requiredForDispatch: true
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
                filename: "large-import.bin",
                originApp: nil,
                itemTime: nil,
                bytes: Int64(largeSize),
                requestSource: "file"
            )),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
        _ = try await engine.enqueueIfAbsent(manifest: largeManifest, payloadFileURLs: ["file": largeFileURL])
        await engine.flushStatusUpdate()

        let share = ShareTransferHolder(
            transferEngine: engine,
            mirror: mirror,
            store: ShareImportStore(cacheRootURL: dir.appendingPathComponent("share", isDirectory: true))
        )
        await share.refreshActiveItems()

        // Positive control BEFORE pairing refusal: genuine >= 16 MiB item IS a large background import candidate!
        XCTAssertFalse(share.isPairingRefused)
        XCTAssertTrue(share.hasLargeBackgroundImportCandidate, "expected real >= 16 MiB share item to qualify before pairing refusal")
        XCTAssertEqual(share.sendableQueuedBytes, Int64(largeSize))
        XCTAssertTrue(share.hasSendableImport)

        // Now apply snapshot with Photos + Screenshots in flight AND Share authHeld (pairing refused):
        mirror.apply(snapshot: TransferStatusSnapshot(
            counters: TransferCounters(queuedCount: 3, attentionCount: 0, inFlightCount: 2, deliveredCount: 0, droppedCount: 0),
            paused: false,
            policyPaused: false,
            backoffPendingCount: 0,
            soonestNextAttemptAt: nil,
            endpointHeld: false,
            lastEventSummary: nil,
            lastUpdatedAt: Date(),
            sources: [
                PhotosLibraryWire.sourceKey: TransferSourceStatusSnapshot(
                    queuedCount: 1, attentionCount: 0, inFlightCount: 1, deliveredCount: 0, droppedCount: 0,
                    lastDeliveredAt: nil, lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 0
                ),
                ScreenshotsWire.sourceKey: TransferSourceStatusSnapshot(
                    queuedCount: 1, attentionCount: 0, inFlightCount: 1, deliveredCount: 0, droppedCount: 0,
                    lastDeliveredAt: nil, lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 0
                ),
                ObserverAudioTransferSource.share: TransferSourceStatusSnapshot(
                    queuedCount: 1, attentionCount: 0, inFlightCount: 0, deliveredCount: 0, droppedCount: 0,
                    lastDeliveredAt: nil, lastErrorDetail: nil, recentErrorCount: 0, bytesPerSecond: 0,
                    authHeld: true,
                    queuedBytes: Int64(largeSize), inFlightBytesSent: 0
                ),
            ],
            aggregateBytesPerSecond: 0,
            sequence: 100
        ))

        XCTAssertEqual(activeTransferCount(mirror: mirror, foldersInFlight: 1), 3)
        XCTAssertTrue(share.isPairingRefused)
        XCTAssertFalse(share.hasLargeBackgroundImportCandidate, "pairing refusal must hide large background import candidate")
        XCTAssertEqual(share.sendableQueuedBytes, 0)
        XCTAssertFalse(share.hasSendableImport)
        await engine.pause()
    }

    @MainActor
    func testForegroundTransferEngineDeliveryClearsUnlaunchedQueuedFinishSyncingTaskAutomatically() async throws {
        let dir = try self.makeTempDir("ForegroundUnlaunchedAutoClear")
        let server = try await DelayedOKLoopbackServer.start(delayMilliseconds: 40)
        defer { server.stop() }
        let mirror = TransferStatusMirror()
        let resolver = TransferEndpointResolverStub(.unavailable("offline"))
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: dir.appendingPathComponent("spool", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: .ephemeral),
            endpointResolver: resolver,
            statusMirror: mirror,
            bodyBuilder: { _, _ in .inMemory(Data("{}".utf8)) }
        )
        try await engine.start()

        let manifest = TransferManifest(
            itemID: UUID(),
            source: CalendarTransfer.sourceKey,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .normal, sourceKey: CalendarTransfer.sourceKey),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "note",
                    kind: .text,
                    relativePath: "note.json",
                    filename: "note.json",
                    contentType: "application/json",
                    byteCount: 2,
                    requiredForDispatch: true
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .observerIngest,
                path: "/app/observer/ingest"
            ),
            observerIngest: TransferObserverIngestMetadata(
                segment: "seg-fg-1",
                day: "20261213",
                startedAt: Date(),
                durationS: 1,
                sources: ["calendar"],
                chunkIndex: 0,
                sessionID: UUID(),
                modeRawValue: "calendar",
                segmentID: UUID()
            )
        )
        _ = try await engine.enqueue(manifest: manifest, payloads: ["note": Data("{}".utf8)])
        await engine.flushStatusUpdate()
        XCTAssertEqual(mirror.queuedCount, 1)

        let scheduling = ForegroundAutoClearSpyScheduling()
        let coordinator = FinishSyncingCoordinator(
            totals: { (failed: mirror.attentionCount, pending: mirror.queuedCount) },
            inFlight: { mirror.inFlightCount },
            backoff: { uploadBackoff(mirror: mirror) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: scheduling,
            clock: MockObserverClock()
        )
        await engine.setUploadProgressObserver { [weak coordinator] in
            await MainActor.run {
                coordinator?.handleProgressUpdate()
            }
        }

        await coordinator.submit()?.value
        let pendingID = try XCTUnwrap(scheduling.submitIdentifier)
        XCTAssertTrue(coordinator.isFinishing)
        XCTAssertFalse(coordinator.isSustainingBackground)

        // Bring endpoint online so TransferEngine delivers in foreground via normal
        // `scheduleStatusUpdate -> applyScheduledStatusUpdate` WITHOUT any manual flush or handleProgressUpdate!
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
            port: server.port,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "fg-cid")
        )
        resolver.setResolution(.available(endpoint))
        await engine.endpointAvailabilityChanged()

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if !coordinator.isFinishing && mirror.deliveredCount == 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(mirror.deliveredCount, 1)
        XCTAssertFalse(coordinator.isFinishing, "normal foreground delivery must clear unlaunched .queue task via applyScheduledStatusUpdate")
        XCTAssertEqual(scheduling.cancelledIdentifiers, [pendingID])
        await engine.pause()
    }

    // MARK: - Helpers

    private static func makeShareManifest(itemID: UUID, byteCount: Int) -> TransferManifest {
        TransferManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "raw",
                    kind: .file,
                    relativePath: "blob.bin",
                    filename: "blob.bin",
                    contentType: "application/octet-stream",
                    byteCount: byteCount,
                    requiredForDispatch: true
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .saveThenStart,
                path: ImporterServerURL.savePath,
                startPath: ImporterServerURL.startPath
            ),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
    }

    // MARK: - Upload Progress Throttling, Coalescing & Single Admission

    func testTransferProgressThrottleSuppressesRapidChunksAndEmitsIntermediateAndFinal() {
        let chunkSize: Int64 = 64 * 1024
        let totalChunks = 100
        let totalBytes = chunkSize * Int64(totalChunks)

        // 1. 100 monotonic 64 KiB advances within < 250 ms -> exactly 2 emits (first + finishedBody).
        var lastBytes: Int64 = 0
        var lastNs: UInt64 = 0
        var rapidEmits: [Int64] = []
        let startNs: UInt64 = 1_000_000_000
        for step in 1...totalChunks {
            let sent = Int64(step) * chunkSize
            let nowNs = startNs + UInt64(step) * 2_000_000 // 2 ms per 64 KiB (200 ms total < 250 ms)
            if TransferProgressThrottle.shouldEmit(
                totalBytesSent: sent,
                totalBytesExpectedToSend: totalBytes,
                lastEmittedBytes: lastBytes,
                lastEmittedUptimeNs: lastNs,
                nowNs: nowNs
            ) {
                rapidEmits.append(sent)
                lastBytes = sent
                lastNs = nowNs
            }
        }
        XCTAssertEqual(rapidEmits, [chunkSize, totalBytes])

        // 2. Negative twin: steady transfer spanning 650 ms emits intermediate tick(s), skips stalled repeats,
        //    and emits finishedBody immediately even < 250 ms after the prior tick.
        var slowLastBytes: Int64 = 0
        var slowLastNs: UInt64 = 0
        var slowEmits: [Int64] = []
        let slowEvents: [(sent: Int64, nowNs: UInt64)] = [
            (chunkSize, startNs),                       // t=0 ms -> first emit
            (chunkSize, startNs + 300_000_000),         // stalled repeat -> suppressed
            (chunkSize * 10, startNs + 300_000_000),    // t=300 ms (>= 250 ms) -> intermediate emit
            (chunkSize * 20, startNs + 400_000_000),    // t=400 ms (< 250 ms) -> suppressed
            (chunkSize * 30, startNs + 600_000_000),    // t=600 ms (>= 250 ms) -> intermediate emit
            (totalBytes, startNs + 650_000_000),        // t=650 ms (50 ms after prior) -> finishedBody emits immediately
        ]
        for event in slowEvents {
            if TransferProgressThrottle.shouldEmit(
                totalBytesSent: event.sent,
                totalBytesExpectedToSend: totalBytes,
                lastEmittedBytes: slowLastBytes,
                lastEmittedUptimeNs: slowLastNs,
                nowNs: event.nowNs
            ) {
                slowEmits.append(event.sent)
                slowLastBytes = event.sent
                slowLastNs = event.nowNs
            }
        }
        XCTAssertEqual(slowEmits, [chunkSize, chunkSize * 10, chunkSize * 30, totalBytes])

        // 3. Unknown expected bytes (-1) falls back to streamed body contentLength for finishedBody.
        XCTAssertTrue(
            TransferProgressThrottle.shouldEmit(
                totalBytesSent: totalBytes,
                totalBytesExpectedToSend: -1,
                fallbackExpectedBytes: totalBytes,
                lastEmittedBytes: chunkSize,
                lastEmittedUptimeNs: startNs,
                nowNs: startNs + 10_000_000
            )
        )
    }

    func testFastStreamedLoopbackUploadRespectsTimeThrottleBound() async throws {
        // 64 KiB every 4 ms (~400-600 ms total across 96 chunks) guarantees CFNetwork delivers
        // didSendBodyData callbacks while still sending 64 KiB chunks far faster than 250 ms.
        let server = try await ThrottledUploadLoopbackServer.start(
            readChunkBytes: 64 * 1024,
            delayMilliseconds: 4
        )
        defer { server.stop() }

        let dir = try self.makeTempDir("FastStreamedThrottle")
        let payloadSize = 6 * 1024 * 1024 // 96 x 64 KiB chunks
        let rawPayloadURL = dir.appendingPathComponent("fast-streamed.bin")
        try Data(repeating: 0x6B, count: payloadSize).write(to: rawPayloadURL)

        let streamedBody = TransferStreamedBody(
            prefix: Data("--boundary\r\nContent-Disposition: form-data; name=\"file\"; filename=\"blob.bin\"\r\n\r\n".utf8),
            fileURL: rawPayloadURL,
            fileLength: Int64(payloadSize),
            suffix: Data("\r\n--boundary--\r\n".utf8)
        )
        let manifest = Self.makeShareManifest(itemID: UUID(), byteCount: Int(streamedBody.contentLength))
        let item = TransferStoredItem(manifest: manifest, directoryURL: dir)
        let transport = TransferTransport(sessionConfiguration: .ephemeral)
        defer { transport.invalidateAndCancel() }
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
            port: server.port,
            dispatchOwner: TransferDispatchOwner(
                pairingGeneration: 1,
                ownerID: UUID(),
                credentialCID: "fast-streamed-cid"
            )
        )
        let progress = ProgressRecorderBox()
        let start = ContinuousClock.now
        let result = await transport.send(
            item: item,
            body: .streamed(streamedBody),
            endpoint: endpoint,
            phase: .save,
            onBytesSent: { sent, expected in
                progress.append(sent: sent, expected: expected)
            }
        )
        let elapsed = ContinuousClock.now - start
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18

        XCTAssertEqual(result.statusCode, 200)
        let samples = progress.snapshot()
        XCTAssertGreaterThanOrEqual(samples.count, 1)
        for pair in zip(samples, samples.dropFirst()) {
            XCTAssertGreaterThan(pair.1.sent, pair.0.sent, "progress must advance strictly monotonically")
        }
        XCTAssertEqual(samples.last?.sent, streamedBody.contentLength)
        let maxExpected = max(2, Int(ceil(elapsedSeconds / 0.25)) + 2)
        XCTAssertLessThanOrEqual(
            samples.count,
            maxExpected,
            "6 MiB streamed upload must throttle by 250 ms rather than firing per 64 KiB chunk (got \(samples.count) in \(elapsedSeconds)s)"
        )
    }

    func testNoteInFlightBytesSentBurstCoalescesAndNotifiesUploadProgressObserver() async throws {
        let dir = try self.makeTempDir("ProgressBurstCoalesce")
        let spool = TransferSpool(rootURL: dir.appendingPathComponent("spool", isDirectory: true))
        let mirror = await MainActor.run { TransferStatusMirror() }
        let gate = AdmissionGateBox()
        defer { gate.release() }
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7099")!,
            port: 7099,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "burst-cid")
        )
        let transport = TransferTransport(
            sessionConfiguration: .ephemeral,
            admission: { _ in
                _ = await gate.wait()
                return false
            }
        )
        defer { transport.invalidateAndCancel() }
        let engine = TransferEngine(
            spool: spool,
            transport: transport,
            endpointResolver: TransferEndpointResolverStub(.available(endpoint)),
            statusMirror: mirror,
            bodyBuilder: { item, spool in
                if item.manifest.saveThenStart?.phase == .savePending {
                    return try ShareImportSaveBody.build(item: item, spool: spool)
                }
                return try DefaultTransferBodyBuilder.build(item: item, spool: spool)
            }
        )
        let observerHits = OSAllocatedUnfairLock(initialState: 0)
        await engine.setUploadProgressObserver {
            observerHits.withLock { $0 += 1 }
        }
        try await engine.start()

        let activeID = UUID()
        let activeSize = 1_000_000
        let activeData = Data(repeating: 0x22, count: activeSize)
        let activeManifest = TransferManifest(
            itemID: activeID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "active.bin",
                    filename: "active.bin",
                    contentType: "application/octet-stream",
                    byteCount: activeSize,
                    requiredForDispatch: true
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
                filename: "active.bin",
                originApp: nil,
                itemTime: nil,
                bytes: Int64(activeSize),
                requestSource: "file"
            )),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
        try await engine.enqueue(manifest: activeManifest, payloads: ["file": activeData])
        await engine.kick()

        var liveToken: UUID?
        let tokenDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < tokenDeadline {
            if let token = await engine.activeAttemptToken(for: activeID), gate.isWaiting {
                liveToken = token
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let realToken = try XCTUnwrap(liveToken)
        await engine.flushStatusUpdate()

        let baselineApplyCount = await MainActor.run { mirror.applyCount }
        observerHits.withLock { $0 = 0 }

        // Fire 50 rapid monotonic progress updates without calling flushStatusUpdate().
        let burstCount = 50
        let finalBytes = Int64(burstCount * 10_000)
        for i in 1...burstCount {
            await engine.noteInFlightBytesSent(itemID: activeID, attemptToken: realToken, bytesSent: Int64(i * 10_000))
        }

        // Wait for the scheduled coalescing timer to converge naturally.
        let convergeDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < convergeDeadline {
            let current = await MainActor.run { mirror.sources[ObserverAudioTransferSource.share]?.inFlightBytesSent ?? 0 }
            if current == finalBytes { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(50))

        let (convergedBytes, afterApplyCount) = await MainActor.run {
            (mirror.sources[ObserverAudioTransferSource.share]?.inFlightBytesSent ?? 0, mirror.applyCount)
        }
        let applyDelta = afterApplyCount - baselineApplyCount
        XCTAssertEqual(convergedBytes, finalBytes)
        XCTAssertGreaterThanOrEqual(applyDelta, 1)
        XCTAssertLessThanOrEqual(applyDelta, 5, "50 rapid progress ticks must coalesce instead of flushing every tick")
        XCTAssertGreaterThanOrEqual(observerHits.withLock { $0 }, 1)

        gate.release()
        await engine.pause()
    }

    func testResumableMultiChunkProgressCoalescesWithUploadProgressObserverInstalled() async throws {
        let dir = try self.makeTempDir("ResumableCoalesce")
        let chunkBytes = ResumableImportDefaults.minChunkBytes
        let server = try await MinimalResumableLoopbackServer.start(
            thresholdBytes: Int64(chunkBytes),
            chunkBytes: chunkBytes
        )
        defer { server.stop() }

        let spool = TransferSpool(rootURL: dir.appendingPathComponent("spool", isDirectory: true))
        let mirror = await MainActor.run { TransferStatusMirror() }
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:\(server.port)")!,
            port: server.port,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "res-coalesce")
        )
        let transport = TransferTransport(sessionConfiguration: .ephemeral)
        defer { transport.invalidateAndCancel() }
        let engine = TransferEngine(
            spool: spool,
            transport: transport,
            endpointResolver: TransferEndpointResolverStub(.available(endpoint)),
            statusMirror: mirror,
            bodyBuilder: { item, spool in
                if item.manifest.saveThenStart?.phase == .savePending {
                    return try ShareImportSaveBody.build(item: item, spool: spool)
                }
                return try DefaultTransferBodyBuilder.build(item: item, spool: spool)
            },
            resumableImportProbe: JournalResumableImportCapabilityProbe(transport: transport)
        )
        let observerHits = OSAllocatedUnfairLock(initialState: 0)
        await engine.setUploadProgressObserver {
            observerHits.withLock { $0 += 1 }
        }
        try await engine.start()
        let baselineApplyCount = await MainActor.run { mirror.applyCount }

        // 40 chunks of minChunkBytes (64 KiB) -> without coalescing, persistResumableState flushes >= 40 times.
        let payloadData = Data(repeating: 0x45, count: 40 * chunkBytes)
        let itemID = UUID()
        let manifest = TransferManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "chunks.bin",
                    filename: "chunks.bin",
                    contentType: "application/octet-stream",
                    byteCount: payloadData.count,
                    contentHash: ResumableFileReader.sha256Hex(of: payloadData),
                    requiredForDispatch: true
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
                filename: "chunks.bin",
                originApp: nil,
                itemTime: nil,
                bytes: Int64(payloadData.count),
                requestSource: "file"
            )),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
        try await engine.enqueue(manifest: manifest, payloads: ["file": payloadData])
        await engine.kick()

        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            let delivered = await MainActor.run { mirror.sources[ObserverAudioTransferSource.share]?.deliveredCount ?? 0 }
            if delivered >= 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let (delivered, afterApplyCount) = await MainActor.run {
            (mirror.sources[ObserverAudioTransferSource.share]?.deliveredCount ?? 0, mirror.applyCount)
        }
        XCTAssertEqual(delivered, 1)
        XCTAssertEqual(server.putChunkCount, 40, "test must exercise 40 distinct PUT chunks")
        XCTAssertGreaterThanOrEqual(observerHits.withLock { $0 }, 1)
        XCTAssertLessThan(
            afterApplyCount - baselineApplyCount,
            20,
            "40-chunk resumable upload must coalesce per-chunk status updates even with uploadProgressObserver installed"
        )
        await engine.pause()
    }

    /// A test can end its session while a request is still on its way there. Either way round the
    /// request ends, once, and nothing is started in a session that has ended.
    func testARequestEndsOnceWhetherItsSessionEndsBeforeOrAfterItStarts() async throws {
        let dir = try self.makeTempDir("SessionDoor")
        let body = dir.appendingPathComponent("body")
        try Data("made up".utf8).write(to: body)
        let endpoint = TransferResolvedEndpoint(baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:7099")), port: 7099)
        let item = TransferStoredItem(manifest: Self.makeShareManifest(itemID: UUID(), byteCount: 7), directoryURL: dir)
        for startsFirst in [false, true] {
            let door = TransferSessionDoor()
            let (reached, reach) = AsyncStream<Bool?>.makeStream()
            let (goesOn, goOn) = AsyncStream<Void>.makeStream()
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SilentURLProtocol.self]
            let transport = TransferTransport(sessionConfiguration: configuration, requestAdmission: { _, start in
                if startsFirst {
                    let admitted = door.admit(start)
                    reach.yield(admitted)
                    return admitted
                }
                reach.yield(nil)
                for await _ in goesOn { break }
                return door.admit(start)
            })
            let sending = Task { await transport.send(item: item, bodyURL: body, endpoint: endpoint, phase: .save) }
            for await admitted in reached {
                XCTAssertEqual(admitted, startsFirst ? true : nil)
                break
            }
            door.end(transport)
            goOn.yield()
            let result = await sending.value
            XCTAssertNil(result.statusCode)
            XCTAssertEqual(result.issue, .cancelled, "starts first: \(startsFirst)")
        }
    }

    func testTransferTransportSingleAdmissionAndBothLayerDenialsForSendAndRawRequest() async throws {
        let dir = try self.makeTempDir("SingleAdmission")
        let bodyURL = dir.appendingPathComponent("body.bin")
        try Data("payload".utf8).write(to: bodyURL)

        let validEndpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7071")!,
            port: 7071,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "adm-cid")
        )
        let invalidEndpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "solstone:")!,
            port: 7071,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "adm-cid")
        )
        let validItem = TransferStoredItem(
            manifest: Self.makeShareManifest(itemID: UUID(), byteCount: 7),
            directoryURL: dir
        )
        let invalidPathManifest = TransferManifest(
            itemID: UUID(),
            source: ObserverAudioTransferSource.share,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share),
            payloadParts: [],
            endpoint: TransferEndpointDescriptor(destinationKind: .saveThenStart, path: "//bad")
        )
        let invalidPathItem = TransferStoredItem(manifest: invalidPathManifest, directoryURL: dir)

        func makeTransport(
            admit: Bool,
            requestAdmit: Bool
        ) -> (TransferTransport, OSAllocatedUnfairLock<Int>, OSAllocatedUnfairLock<Int>) {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [TransferURLProtocol.self]
            let admissionCount = OSAllocatedUnfairLock(initialState: 0)
            let requestAdmissionCount = OSAllocatedUnfairLock(initialState: 0)
            let transport = TransferTransport(
                sessionConfiguration: config,
                admission: { _ in
                    admissionCount.withLock { $0 += 1 }
                    return admit
                },
                requestAdmission: { _, start in
                    requestAdmissionCount.withLock { $0 += 1 }
                    guard requestAdmit else { return false }
                    start()
                    return true
                }
            )
            return (transport, admissionCount, requestAdmissionCount)
        }

        // (a) Admitted: admission == 1, requestAdmission == 1 for both send and sendRawRequest.
        TransferURLProtocol.reset()
        TransferURLProtocol.handler = { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"status":"ok"}"#.utf8))
        }
        let (admitSend, admSend1, reqAdmSend1) = makeTransport(admit: true, requestAdmit: true)
        defer { admitSend.invalidateAndCancel() }
        let sendOK = await admitSend.send(item: validItem, bodyURL: bodyURL, endpoint: validEndpoint, phase: .save)
        XCTAssertEqual(sendOK.statusCode, 200)
        XCTAssertEqual(admSend1.withLock { $0 }, 1)
        XCTAssertEqual(reqAdmSend1.withLock { $0 }, 1)

        let (admitRaw, admRaw1, reqAdmRaw1) = makeTransport(admit: true, requestAdmit: true)
        defer { admitRaw.invalidateAndCancel() }
        let rawOK = await admitRaw.sendRawRequest(method: "POST", path: "/app/import/api/save", body: Data("ok".utf8), endpoint: validEndpoint)
        XCTAssertEqual(rawOK.statusCode, 200)
        XCTAssertEqual(admRaw1.withLock { $0 }, 1)
        XCTAssertEqual(reqAdmRaw1.withLock { $0 }, 1)

        // (b) Denied at initial admission: .cancelled, admission == 1, requestAdmission == 0, 0 HTTP requests.
        TransferURLProtocol.reset()
        let (denyPreSend, admSend2, reqAdmSend2) = makeTransport(admit: false, requestAdmit: true)
        defer { denyPreSend.invalidateAndCancel() }
        let sendPreDenied = await denyPreSend.send(item: validItem, bodyURL: bodyURL, endpoint: validEndpoint, phase: .save)
        XCTAssertEqual(sendPreDenied.issue, .cancelled)
        XCTAssertEqual(admSend2.withLock { $0 }, 1)
        XCTAssertEqual(reqAdmSend2.withLock { $0 }, 0)

        let (denyPreRaw, admRaw2, reqAdmRaw2) = makeTransport(admit: false, requestAdmit: true)
        defer { denyPreRaw.invalidateAndCancel() }
        let rawPreDenied = await denyPreRaw.sendRawRequest(method: "POST", path: "/app/import/api/save", body: Data("ok".utf8), endpoint: validEndpoint)
        XCTAssertEqual(rawPreDenied.issue, .cancelled)
        XCTAssertEqual(admRaw2.withLock { $0 }, 1)
        XCTAssertEqual(reqAdmRaw2.withLock { $0 }, 0)
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)

        // (c) Denied at locked requestAdmission: .cancelled, admission == 1, requestAdmission == 1, 0 HTTP requests.
        TransferURLProtocol.reset()
        let (denyLockSend, admSend3, reqAdmSend3) = makeTransport(admit: true, requestAdmit: false)
        defer { denyLockSend.invalidateAndCancel() }
        let sendLockDenied = await denyLockSend.send(item: validItem, bodyURL: bodyURL, endpoint: validEndpoint, phase: .save)
        XCTAssertEqual(sendLockDenied.issue, .cancelled)
        XCTAssertEqual(admSend3.withLock { $0 }, 1)
        XCTAssertEqual(reqAdmSend3.withLock { $0 }, 1)

        let (denyLockRaw, admRaw3, reqAdmRaw3) = makeTransport(admit: true, requestAdmit: false)
        defer { denyLockRaw.invalidateAndCancel() }
        let rawLockDenied = await denyLockRaw.sendRawRequest(method: "POST", path: "/app/import/api/save", body: Data("ok".utf8), endpoint: validEndpoint)
        XCTAssertEqual(rawLockDenied.issue, .cancelled)
        XCTAssertEqual(admRaw3.withLock { $0 }, 1)
        XCTAssertEqual(reqAdmRaw3.withLock { $0 }, 1)
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)

        // (d) Invalid URL: .transport("invalid url"), admission == 1, requestAdmission == 0.
        TransferURLProtocol.reset()
        let (badURLSend, admSend4, reqAdmSend4) = makeTransport(admit: true, requestAdmit: true)
        defer { badURLSend.invalidateAndCancel() }
        let sendBadURL = await badURLSend.send(item: invalidPathItem, bodyURL: bodyURL, endpoint: invalidEndpoint, phase: .save)
        XCTAssertEqual(sendBadURL.issue, .transport("invalid url"))
        XCTAssertEqual(admSend4.withLock { $0 }, 1)
        XCTAssertEqual(reqAdmSend4.withLock { $0 }, 0)

        let (badURLRaw, admRaw4, reqAdmRaw4) = makeTransport(admit: true, requestAdmit: true)
        defer { badURLRaw.invalidateAndCancel() }
        let rawBadURL = await badURLRaw.sendRawRequest(method: "POST", path: "//bad", body: Data("ok".utf8), endpoint: invalidEndpoint)
        XCTAssertEqual(rawBadURL.issue, .transport("invalid url"))
        XCTAssertEqual(admRaw4.withLock { $0 }, 1)
        XCTAssertEqual(reqAdmRaw4.withLock { $0 }, 0)
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
    }
}

// MARK: - Test Doubles

private nonisolated final class ProgressRecorderBox: Sendable {
    private let lock = OSAllocatedUnfairLock<[(sent: Int64, expected: Int64)]>(initialState: [])

    func append(sent: Int64, expected: Int64) {
        self.lock.withLock { $0.append((sent: sent, expected: expected)) }
    }

    func snapshot() -> [(sent: Int64, expected: Int64)] {
        self.lock.withLock { $0 }
    }
}

private nonisolated final class ThrottledUploadLoopbackServer: @unchecked Sendable {
    var port: Int
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.throttled.upload.loopback")
    private let readChunkBytes: Int
    private let delayMilliseconds: Int

    private init(listener: NWListener, port: Int, readChunkBytes: Int, delayMilliseconds: Int) {
        self.listener = listener
        self.port = port
        self.readChunkBytes = readChunkBytes
        self.delayMilliseconds = delayMilliseconds
    }

    static func start(readChunkBytes: Int, delayMilliseconds: Int) async throws -> ThrottledUploadLoopbackServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let server = ThrottledUploadLoopbackServer(
            listener: listener,
            port: 0,
            readChunkBytes: readChunkBytes,
            delayMilliseconds: delayMilliseconds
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
        let buffer = OSAllocatedUnfairLock<Data>(initialState: Data())
        let expectedTotal = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let headerLength = OSAllocatedUnfairLock<Int?>(initialState: nil)
        self.readNext(
            on: connection,
            buffer: buffer,
            expectedTotal: expectedTotal,
            headerLength: headerLength
        )
    }

    private func readNext(
        on connection: NWConnection,
        buffer: OSAllocatedUnfairLock<Data>,
        expectedTotal: OSAllocatedUnfairLock<Int?>,
        headerLength: OSAllocatedUnfairLock<Int?>
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: self.readChunkBytes) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let data, !data.isEmpty {
                let done: Bool = buffer.withLock { acc in
                    acc.append(data)
                    if headerLength.withLock({ $0 }) == nil,
                       let range = acc.range(of: Data("\r\n\r\n".utf8))
                    {
                        let hLen = range.upperBound
                        headerLength.withLock { $0 = hLen }
                        let headerText = String(decoding: acc[..<range.lowerBound], as: UTF8.self)
                        for line in headerText.split(separator: "\r\n") {
                            if line.lowercased().hasPrefix("content-length:"),
                               let len = Int(line.split(separator: ":").dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces))
                            {
                                expectedTotal.withLock { $0 = hLen + len }
                                break
                            }
                        }
                    }
                    if let total = expectedTotal.withLock({ $0 }) {
                        return acc.count >= total
                    }
                    return false
                }
                if done {
                    let response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"status\":\"ok\"}".utf8)
                    connection.send(content: response, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                    return
                }
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(self.delayMilliseconds)) { [weak self] in
                self?.readNext(
                    on: connection,
                    buffer: buffer,
                    expectedTotal: expectedTotal,
                    headerLength: headerLength
                )
            }
        }
    }
}

private nonisolated final class MinimalResumableLoopbackServer: @unchecked Sendable {
    private struct State {
        var buffer = Data()
        var totalBytes: Int64 = 0
        var putChunkCount: Int = 0
    }

    var putChunkCount: Int {
        self.state.withLock { $0.putChunkCount }
    }

    var port: Int
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.minimal.resumable.loopback")
    private let thresholdBytes: Int64
    private let chunkBytes: Int
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    private init(listener: NWListener, port: Int, thresholdBytes: Int64, chunkBytes: Int) {
        self.listener = listener
        self.port = port
        self.thresholdBytes = thresholdBytes
        self.chunkBytes = chunkBytes
    }

    static func start(thresholdBytes: Int64, chunkBytes: Int) async throws -> MinimalResumableLoopbackServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let server = MinimalResumableLoopbackServer(
            listener: listener,
            port: 0,
            thresholdBytes: thresholdBytes,
            chunkBytes: chunkBytes
        )
        listener.newConnectionHandler = { [weak server] conn in
            server?.handle(connection: conn)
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
        let buffer = accumulated
        if let sep = buffer.range(of: Data("\r\n\r\n".utf8)) {
            let headerText = String(decoding: buffer[..<sep.lowerBound], as: UTF8.self)
            let lines = headerText.components(separatedBy: "\r\n")
            if let firstLine = lines.first {
                let parts = firstLine.split(separator: " ")
                if parts.count >= 2 {
                    var contentLength = 0
                    for line in lines.dropFirst() {
                        if let idx = line.firstIndex(of: ":") {
                            let key = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                            if key == "content-length" {
                                contentLength = Int(line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)) ?? 0
                            }
                        }
                    }
                    let bodyStart = sep.upperBound
                    if buffer.count >= bodyStart + contentLength {
                        let body = Data(buffer[bodyStart..<(bodyStart + contentLength)])
                        let remainder = Data(buffer[(bodyStart + contentLength)...])
                        let response = self.respond(method: String(parts[0]), target: String(parts[1]), body: body)
                        connection.send(content: response, completion: .contentProcessed { [weak self] err in
                            if err != nil {
                                connection.cancel()
                                return
                            }
                            self?.readNextRequest(on: connection, accumulated: remainder)
                        })
                        return
                    }
                }
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                var next = buffer
                next.append(data)
                self.readNextRequest(on: connection, accumulated: next)
                return
            }
            if isComplete || error != nil {
                connection.cancel()
            }
        }
    }

    private func respond(method: String, target: String, body: Data) -> Data {
        let pathOnly = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        if method == "GET", pathOnly == ResumableImportDefaults.statusPath {
            return Self.httpResponse(status: "200 OK", json: #"{"capabilities":["resumable_import_uploads"]}"#)
        }
        if method == "GET", pathOnly == ResumableImportDefaults.sourcesPath {
            return Self.httpResponse(
                status: "200 OK",
                json: #"{"resumable":{"threshold_bytes":\#(self.thresholdBytes),"chunk_bytes":\#(self.chunkBytes),"max_file_bytes":4294967296}}"#
            )
        }
        if method == "POST", pathOnly == ImporterServerURL.uploadsPath {
            let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            let clientItemID = parsed?["client_item_id"] as? String ?? "item"
            let total = (parsed?["total_bytes"] as? NSNumber)?.int64Value ?? 0
            self.state.withLock {
                $0.buffer = Data()
                $0.totalBytes = total
                $0.putChunkCount = 0
            }
            return Self.httpResponse(
                status: "201 Created",
                json: #"{"upload_id":"live-1","client_item_id":"\#(clientItemID)","status":"open","next_offset":0,"total_bytes":\#(total),"chunk_bytes":\#(self.chunkBytes),"expires_at":"2026-12-31T12:00:00Z"}"#
            )
        }
        if method == "PUT", pathOnly == "\(ImporterServerURL.uploadsPath)/live-1" {
            let (nextOffset, total, complete) = self.state.withLock { st -> (Int64, Int64, Bool) in
                st.buffer.append(body)
                st.putChunkCount += 1
                let next = Int64(st.buffer.count)
                return (next, st.totalBytes, next == st.totalBytes)
            }
            return Self.httpResponse(
                status: "200 OK",
                json: #"{"upload_id":"live-1","next_offset":\#(nextOffset),"total_bytes":\#(total),"complete":\#(complete ? "true" : "false"),"expires_at":"2026-12-31T12:00:00Z"}"#
            )
        }
        if method == "POST", pathOnly == "\(ImporterServerURL.uploadsPath)/live-1/commit" {
            return Self.httpResponse(
                status: "200 OK",
                json: #"{"status":"staged","replay":false,"client_item_id":"prior","recommended_action":"start","path":"/imports/live","timestamp":"20261213_120500"}"#
            )
        }
        if method == "POST", pathOnly == ImporterServerURL.startPath {
            return Self.httpResponse(status: "200 OK", json: #"{"status":"ok","task_id":"live-task","import_id":"20261213_120500"}"#)
        }
        return Self.httpResponse(status: "404 Not Found", json: #"{"error":"not found"}"#)
    }

    private static func httpResponse(status: String, json: String) -> Data {
        let body = Data(json.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n"
        return Data(header.utf8) + body
    }
}

@MainActor
private final class ForegroundAutoClearSpyScheduling: FinishSyncingScheduling {
    private(set) var submitIdentifier: String?
    private(set) var cancelledIdentifiers: [String] = []

    func register(
        identifier: String,
        launchHandler: @escaping @MainActor (any FinishSyncingTaskHandle) -> Void
    ) -> Bool {
        true
    }

    func submit(identifier: String, title: String, subtitle: String) async throws {
        self.submitIdentifier = identifier
    }

    func cancel(identifier: String) {
        self.cancelledIdentifiers.append(identifier)
    }
}

private nonisolated final class AdmissionGateBox: Sendable {
    private struct State {
        var waiting = false
        var released = false
        var continuation: CheckedContinuation<Bool, Never>?
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    var isWaiting: Bool {
        self.state.withLock { $0.waiting }
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let immediate: Bool? = self.state.withLock { st in
                if st.released { return false }
                st.waiting = true
                st.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    func release() {
        let cont = self.state.withLock { st -> CheckedContinuation<Bool, Never>? in
            st.released = true
            let existing = st.continuation
            st.continuation = nil
            return existing
        }
        cont?.resume(returning: false)
    }
}

private nonisolated final class DelayedOKLoopbackServer: @unchecked Sendable {
    var port: Int
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.delayed.ok.loopback")
    private let delayMilliseconds: Int

    private init(listener: NWListener, port: Int, delayMilliseconds: Int) {
        self.listener = listener
        self.port = port
        self.delayMilliseconds = delayMilliseconds
    }

    static func start(delayMilliseconds: Int) async throws -> DelayedOKLoopbackServer {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let server = DelayedOKLoopbackServer(listener: listener, port: 0, delayMilliseconds: delayMilliseconds)
        listener.newConnectionHandler = { [weak server] conn in
            server?.handle(connection: conn)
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
        self.readRequest(
            on: connection,
            buffer: OSAllocatedUnfairLock<Data>(initialState: Data()),
            expectedTotal: OSAllocatedUnfairLock<Int?>(initialState: nil)
        )
    }

    private func readRequest(
        on connection: NWConnection,
        buffer: OSAllocatedUnfairLock<Data>,
        expectedTotal: OSAllocatedUnfairLock<Int?>
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let data, !data.isEmpty {
                let done: Bool = buffer.withLock { acc in
                    acc.append(data)
                    if expectedTotal.withLock({ $0 }) == nil,
                       let range = acc.range(of: Data("\r\n\r\n".utf8))
                    {
                        let hLen = range.upperBound
                        let headerText = String(decoding: acc[..<range.lowerBound], as: UTF8.self)
                        var contentLength = 0
                        for line in headerText.split(separator: "\r\n") {
                            if line.lowercased().hasPrefix("content-length:"),
                               let len = Int(line.split(separator: ":").dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces))
                            {
                                contentLength = len
                                break
                            }
                        }
                        let totalLength = hLen + contentLength
                        expectedTotal.withLock { $0 = totalLength }
                    }
                    if let total = expectedTotal.withLock({ $0 }) {
                        return acc.count >= total
                    }
                    return false
                }
                if done {
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(self.delayMilliseconds)) {
                        let body = Data(#"{"status":"ok","file_descriptors":[{"submitted":"note.json","size":2,"sha256":"44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a","disposition":"written"}]}"#.utf8)
                        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                    }
                    return
                }
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.readRequest(on: connection, buffer: buffer, expectedTotal: expectedTotal)
        }
    }
}

private nonisolated final class RobustnessFolderClock: FolderClock, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Int64>(initialState: 0)
    var ms: Int64 {
        get { self.lock.withLock { $0 } }
        set { self.lock.withLock { $0 = newValue } }
    }
    var timeZone: TimeZone { TimeZone(secondsFromGMT: 0)! }
    init(ms: Int64) { self.lock.withLock { $0 = ms } }
    func nowMs() -> Int64 { self.ms }
    func offsetSeconds(at ms: Int64) -> Int { 0 }
}

private nonisolated final class RobustnessFoldersTransport: FoldersTransport, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Bool>(initialState: false)
    var failUploads: Bool {
        get { self.lock.withLock { $0 } }
        set { self.lock.withLock { $0 = newValue } }
    }

    func checkCapability() async -> Bool? { true }
    func fetchFacets() async -> (FolderFacetsAvailability, [FolderFacet]) { (.ready, []) }
    func fetchSupported() async -> FolderSupportedList? { .default }
    func fetchEstimate(folderID: String, items: [FolderEstimateItem]) async -> FolderBackfillEstimate? { nil }

    func uploadSegment(
        _ delivery: FolderSegmentDelivery,
        supported: FolderSupportedList,
        canSend: @escaping @Sendable () async -> Bool,
        readContent: @escaping @Sendable (FolderStagedContentFile) -> Data?
    ) async -> FolderDeliveryOutcome {
        if self.failUploads {
            return .hold
        }
        return .delivered
    }
}

/// Takes every request and never answers.
private nonisolated final class SilentURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}
