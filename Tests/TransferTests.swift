// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Crypto
import Foundation
import os
import SolstoneSPL
import XCTest

nonisolated final class TransferTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TransferTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        TransferURLProtocol.reset()
    }

    override func tearDown() {
        TransferURLProtocol.reset()
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        super.tearDown()
    }

    func testGlowOfflineRestartAndFinalReceipt() async throws {
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("Transfers"))
        let draftRoot = self.tempDirectory.appendingPathComponent("drafts")
        let id = UUID()
        var draft = try GlowDraft(id: id, opened: Date(timeIntervalSince1970: 100), root: draftRoot, zone: .gmt)
        try draft.edit(text: "synthetic", typing: true, at: 1200)
        try draft.close(at: 1700)
        let (manifest, files) = try XCTUnwrap(draft.freeze().first)
        let expected = try manifest.payloadParts.map { try Data(contentsOf: XCTUnwrap(files[$0.filename])) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransferURLProtocol.self]
        let transport = TransferTransport(sessionConfiguration: configuration)
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7071")!, port: 7071,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "test")
        )
        let dark = TransferEngine(spool: spool, transport: transport,
                                  endpointResolver: TransferEndpointResolverStub(.available(endpoint)))
        try await dark.start()
        _ = try await dark.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
        try await self.waitFor("disabled dispatch pass") { await !dark.isSchedulingTransfers }
        let pending = await dark.queuedItems
        XCTAssertNotNil(pending[id])
        await dark.pause()
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
        let delivered = self.expectation(description: "final receipt retires exactly once")
        delivered.assertForOverFulfill = true
        TransferURLProtocol.handler = { request, body in
            let url = try XCTUnwrap(request.url)
            let isPart = url.path == GlowWire.root + "/part"
            XCTAssertEqual(body, expected[isPart ? 0 : 1])
            let digest = GlowWire.digest(body)
            var value: [String: Any] = ["id": id.uuidString.lowercased(), "sha256": digest]
            if isPart { value["index"] = 0 }
            let data = try JSONSerialization.data(withJSONObject: value)
            return (HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!, data)
        }
        let logged = OSAllocatedUnfairLock(initialState: [TransferRuntimeState]())
        let engine = TransferEngine(spool: spool, transport: transport,
                                    endpointResolver: TransferEndpointResolverStub(.available(endpoint)),
                                    diagnosticsSink: { event in
                                        guard event.itemID == id else { return }
                                        logged.withLock { $0.append(event.nextState) }
                                    },
                                    glowCapability: { $0 == 7071 })
        await engine.registerDeliveredHook(sourceKey: "glow") { received, _ in
            XCTAssertEqual(received.itemID, id)
            delivered.fulfill()
        }
        try await engine.start()
        await self.fulfillment(of: [delivered], timeout: 6)
        await engine.pause()
        XCTAssertEqual(TransferURLProtocol.requests.compactMap { $0.url?.path }, [GlowWire.root + "/part", GlowWire.root + "/finish"])
        XCTAssertEqual(logged.withLock { $0.filter { $0 == .dispatching }.count }, 1, "two requests, one upload")
        XCTAssertEqual(logged.withLock { $0.filter { $0 == .delivered }.count }, 1)
        let queue = await engine.queuedItems
        XCTAssertNil(queue[id])
    }

    func testTransportRechecksAdmissionBeforeAttachingLoopbackRequest() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransferURLProtocol.self]
        let transport = TransferTransport(sessionConfiguration: configuration, admission: { _ in false })
        let manifest = self.makeManifest()
        let item = TransferStoredItem(manifest: manifest, directoryURL: self.tempDirectory)
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7071")!,
            port: 7071,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "old")
        )

        let result = await transport.send(
            item: item,
            bodyURL: self.tempDirectory.appendingPathComponent("not-opened"),
            endpoint: endpoint,
            phase: .observerIngest
        )

        XCTAssertEqual(result.issue, .cancelled)
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
    }

    func testTransportRejectsAdmissionLostWhilePreparingRequest() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransferURLProtocol.self]
        let admissions = OSAllocatedUnfairLock(initialState: 0)
        let requestAdmissions = OSAllocatedUnfairLock(initialState: 0)
        let transport = TransferTransport(
            sessionConfiguration: configuration,
            admission: { _ in
                admissions.withLock { $0 += 1 }
                return true
            },
            requestAdmission: { _, _ in
                requestAdmissions.withLock { $0 += 1 }
                return false
            }
        )
        let manifest = self.makeManifest()
        let item = TransferStoredItem(manifest: manifest, directoryURL: self.tempDirectory)
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7071")!,
            port: 7071,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "old")
        )

        let result = await transport.send(
            item: item,
            bodyURL: self.tempDirectory.appendingPathComponent("not-opened"),
            endpoint: endpoint,
            phase: .observerIngest
        )

        XCTAssertEqual(result.issue, .cancelled)
        XCTAssertEqual(admissions.withLock { $0 }, 1)
        XCTAssertEqual(requestAdmissions.withLock { $0 }, 1)
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
    }

    @MainActor
    func testTransportDoesNotPrepareLoopbackRequestAfterPairingInvalidation() async throws {
        let pairing = StoredPairing(
            instanceID: "transfer-admission-instance",
            homeLabel: "Journal",
            relayEndpoint: "https://relay.example.invalid",
            fingerprint: "sha256:" + String(repeating: "a", count: 64),
            clientCertPEM: CertlessTrustConstants.leafPEM,
            clientKeyPEM: "unused",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .unavailable,
            localEndpoints: [],
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let confirmation = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )
        try credentials.applyPairing(pairing)
        try confirmation.writeRecord(for: pairing)

        let resolver = LoopbackTransferEndpointResolver(credentials: credentials, confirmation: confirmation)
        await resolver.update(activeLocalPort: 7071, connectionEpoch: 4)
        guard case .available(let endpoint) = await resolver.resolve(
            TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest")
        ) else {
            return XCTFail("expected an admitted endpoint before invalidation")
        }

        let admissionCalls = OSAllocatedUnfairLock(initialState: 0)
        let requestBuilds = OSAllocatedUnfairLock(initialState: 0)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransferURLProtocol.self]
        let transport = TransferTransport(
            sessionConfiguration: configuration,
            admission: { endpoint in
                let wasCurrent = await resolver.isCurrent(endpoint)
                let call = admissionCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 { try? credentials.clearPairing() }
                return wasCurrent
            },
            requestAdmission: { endpoint, start in
                await resolver.startRequest(endpoint) {
                    requestBuilds.withLock { $0 += 1 }
                    start()
                }
            }
        )
        let manifest = self.makeManifest()
        let item = TransferStoredItem(manifest: manifest, directoryURL: self.tempDirectory)

        let result = await transport.send(
            item: item,
            bodyURL: self.tempDirectory.appendingPathComponent("not-opened"),
            endpoint: endpoint,
            phase: .observerIngest
        )

        XCTAssertEqual(result.issue, .cancelled)
        XCTAssertEqual(admissionCalls.withLock { $0 }, 1)
        XCTAssertEqual(requestBuilds.withLock { $0 }, 0)
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
        XCTAssertNil(credentials.snapshot().pairing)
    }

    func testCrashResumeRestoresPersistedQueuedAndAttentionOnly() async throws {
        let clock = FakeTransferClock(wall: Self.baseDate)
        let spool = TransferSpool(rootURL: self.tempDirectory)
        let queued = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(source: "alpha"),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        _ = try spool.moveQueuedItemToAttention(
            try spool.commitStagedItem(itemID: spool.stage(
                manifest: self.makeManifest(source: "beta"),
                payloads: self.audioPayloads()
            ).item.manifest.itemID),
            reason: "needs_attention",
            detail: "held",
            now: Self.baseDate
        )
        _ = try spool.writeBodyCache(Data("body".utf8), for: queued)

        let engine = self.makeEngine(spool: spool, clock: clock, resolver: TransferEndpointResolverStub(.unavailable("held")))
        try await engine.start()

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 1)
        XCTAssertEqual(snapshot.counters.attentionCount, 1)
        XCTAssertEqual(snapshot.counters.inFlightCount, 0)
    }

    func testDecodePredecessorTransferManifestLiteralWithoutPowerKeys() async throws {
        let jsonLiteral = """
        {"schemaVersion":"solstone.transfer.item/1","itemID":"00000000-0000-0000-0000-000000000700","source":"watch","createdAt":"2026-04-20T12:00:00Z","priority":{"basePriority":"normal","sourceKey":"watch","userInitiated":false},"payloadParts":[{"partID":"audio","kind":"audio","relativePath":"audio.m4a","filename":"audio.m4a","contentType":"audio/mp4","requiredForDispatch":true}],"endpoint":{"destinationKind":"observer_ingest","path":"/app/devices/ingest"},"observerIngest":{"platform":"watchos","segment":"120000_300","day":"20260420","startedAt":"2026-04-20T12:00:00Z","durationS":300,"sources":["audio"],"chunkIndex":0,"sessionID":"00000000-0000-0000-0000-000000000700","modeRawValue":"meeting","segmentID":"00000000-0000-0000-0000-000000000700","ingestProtocolVersion":3},"meta":{"source":"watch"},"diskState":"queued","retryCount":0}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(TransferManifest.self, from: Data(jsonLiteral.utf8))
        XCTAssertEqual(manifest.itemID, UUID(uuidString: "00000000-0000-0000-0000-000000000700"))
        XCTAssertEqual(manifest.source, "watch")
        XCTAssertNil(manifest.observerIngest?.batteryLevel)
        XCTAssertNil(manifest.observerIngest?.batteryState)
        XCTAssertNil(manifest.observerIngest?.lowPowerMode)
        XCTAssertNil(manifest.observerIngest?.powerSampledAt)

        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
        }

        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("predecessor-transfer-spool", isDirectory: true))
        _ = try spool.commitStagedItem(itemID: spool.stage(manifest: manifest, payloads: self.audioPayloads()).item.manifest.itemID)

        let resolver = TransferEndpointResolverStub(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        let engine = self.makeEngine(spool: spool, resolver: resolver)
        try await engine.start()
        try await self.waitFor("predecessor manifest dispatch") { TransferURLProtocol.bodies.count == 1 }
        XCTAssertEqual(TransferURLProtocol.bodies.count, 1)
    }

    func testQueuedPredecessorObserverItemDeletesV2CacheBeforeV3Dispatch() async throws {
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
        }
        let spool = TransferSpool(rootURL: self.tempDirectory)
        var manifest = self.makeManifest()
        manifest.endpoint.path = "/app/observer/ingest"
        manifest.observerIngest?.ingestProtocolVersion = nil
        let staged = try spool.stage(manifest: manifest, payloads: self.audioPayloads())
        let queuedURL = spool.queuedDirectoryURL.appendingPathComponent(
            staged.item.manifest.itemID.uuidString,
            isDirectory: true
        )
        try FileManager.default.moveItem(at: staged.item.directoryURL, to: queuedURL)
        let queued = TransferStoredItem(manifest: manifest, directoryURL: queuedURL)
        try spool.writeBodyCache(Data("stale-v2-body".utf8), for: queued)

        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(spool: spool, resolver: resolver)
        try await engine.start()

        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.bodyCacheURL(for: queued).path))
        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("v3 predecessor dispatch") { TransferURLProtocol.requests.count == 1 }
        XCTAssertEqual(TransferURLProtocol.requests[0].url?.path, "/app/devices/ingest")
        XCTAssertEqual(TransferURLProtocol.requests[0].value(forHTTPHeaderField: ObserverServerURL.protocolVersionHeaderName), "3")
        XCTAssertNil(TransferURLProtocol.requests[0].value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(TransferURLProtocol.bodies[0].contains(Data("audio".utf8)))
    }

    func testStagedPredecessorNormalizationFailureRecoversV3DispatchC6C8() async throws {
        let root = self.tempDirectory.appendingPathComponent("staged-normalization-recovery", isDirectory: true)
        let fileSystem = FailingManifestWriteFileSystem()
        let failingSpool = TransferSpool(rootURL: root, fileSystem: fileSystem)
        let itemID = Self.uuid(611)
        let durableBytes = Data("durable-after-normalization-failure".utf8)
        let staleV2Bytes = Data("stale-v2-body".utf8)
        _ = try self.stagePredecessor(
            spool: failingSpool,
            itemID: itemID,
            durableBytes: durableBytes,
            cachedBytes: staleV2Bytes
        )
        fileSystem.failManifestWrites = true

        let failedSnapshot = try failingSpool.initialize(now: Self.baseDate)
        let failedItem = try XCTUnwrap(failedSnapshot.attention.first { $0.manifest.itemID == itemID })
        XCTAssertFalse(failedSnapshot.queued.contains { $0.manifest.itemID == itemID })
        XCTAssertNil(failedItem.manifest.observerIngest?.ingestProtocolVersion)
        XCTAssertEqual(failedItem.manifest.endpoint.path, "/app/observer/ingest")
        XCTAssertFalse(FileManager.default.fileExists(atPath: failingSpool.bodyCacheURL(for: failedItem).path))
        XCTAssertTrue(failedSnapshot.recoveryDiagnostics.contains {
            $0.itemID == itemID
                && $0.previousState == .staged
                && $0.nextState == .attention
                && $0.detail.hasPrefix("v3 normalization failed:")
        })

        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
        }
        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(
            spool: TransferSpool(rootURL: root),
            resolver: resolver
        )
        try await engine.start()
        let relaunchedItemValue = await engine.itemSnapshot(itemID: itemID)
        let relaunchedItem = try XCTUnwrap(relaunchedItemValue)
        XCTAssertEqual(relaunchedItem.manifest.observerIngest?.ingestProtocolVersion, 3)
        XCTAssertEqual(relaunchedItem.manifest.endpoint.path, "/app/devices/ingest")

        try await engine.retryAttention(itemID: itemID)
        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("recovered staged predecessor dispatch") {
            TransferURLProtocol.requests.count == 1
        }
        XCTAssertEqual(TransferURLProtocol.requests[0].value(forHTTPHeaderField: ObserverServerURL.protocolVersionHeaderName), "3")
        XCTAssertTrue(TransferURLProtocol.bodies[0].contains(durableBytes))
        XCTAssertFalse(TransferURLProtocol.bodies[0].contains(staleV2Bytes))
    }

    func testStagedNormalizationFailureDoesNotBlockHealthyItemC6() async throws {
        let root = self.tempDirectory.appendingPathComponent("staged-normalization-isolation", isDirectory: true)
        let fileSystem = FailingManifestWriteFileSystem()
        let failingSpool = TransferSpool(rootURL: root, fileSystem: fileSystem)
        let failingItemID = Self.uuid(612)
        let healthyItemID = Self.uuid(613)
        _ = try self.stagePredecessor(
            spool: failingSpool,
            itemID: failingItemID,
            durableBytes: Data("failing-durable".utf8),
            cachedBytes: Data("failing-stale-v2".utf8)
        )
        _ = try failingSpool.stage(
            manifest: self.makeManifest(itemID: healthyItemID, source: "healthy"),
            payloads: ["audio": Data("healthy-durable".utf8)]
        )
        fileSystem.failingManifestItemID = failingItemID
        fileSystem.failManifestWrites = true

        let snapshot = try failingSpool.initialize(now: Self.baseDate)
        XCTAssertTrue(snapshot.attention.contains { $0.manifest.itemID == failingItemID })
        XCTAssertTrue(snapshot.queued.contains { $0.manifest.itemID == healthyItemID })
        XCTAssertTrue(snapshot.recoveryDiagnostics.contains { $0.itemID == failingItemID })

        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root))
        try await engine.start()
        try await self.waitFor("healthy staged item dispatch") {
            TransferURLProtocol.requests.count == 1
        }
        XCTAssertEqual(Self.boundaryItemID(from: try XCTUnwrap(TransferURLProtocol.requests.first)), healthyItemID)
        let engineSnapshot = await engine.snapshot()
        XCTAssertEqual(engineSnapshot.counters.deliveredCount, 1)
        XCTAssertEqual(engineSnapshot.counters.attentionCount, 1)
    }

    func testStagedNormalizationFailureNeverDispatchesV2CachedBytesC7() async throws {
        let root = self.tempDirectory.appendingPathComponent("staged-normalization-no-v2-dispatch", isDirectory: true)
        let fileSystem = FailingManifestWriteFileSystem()
        let spool = TransferSpool(rootURL: root, fileSystem: fileSystem)
        let itemID = Self.uuid(614)
        _ = try self.stagePredecessor(
            spool: spool,
            itemID: itemID,
            durableBytes: Data("durable-c7".utf8),
            cachedBytes: Data("stale-v2-c7".utf8)
        )
        fileSystem.failManifestWrites = true
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
        }

        let engine = self.makeEngine(spool: spool)
        try await engine.start()

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 0)
        XCTAssertEqual(snapshot.counters.attentionCount, 1)
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
    }

    func testOwnerFailureReasonReadsAJournalRefusalInItsOwnWords() {
        let now = Date(timeIntervalSince1970: 1_780_480_800)
        let legacy = TransferAttentionInfo(
            reason: "http_client_error",
            shortDetail: #"{"error":"that action isn't available in the current state.","reason_code":"invalid_operation_for_state","detail":"content already imported"}"#,
            movedAt: now
        )
        XCTAssertEqual(legacy.ownerFailureReason, "that action isn't available in the current state.")

        let sentence = TransferAttentionInfo(reason: "http_client_error", shortDetail: "that file is too large to bring in.", movedAt: now)
        XCTAssertEqual(sentence.ownerFailureReason, "that file is too large to bring in.")

        let coded = TransferAttentionInfo(reason: "http_client_error", shortDetail: "reason_code=protocol_version_legacy", movedAt: now)
        XCTAssertEqual(coded.ownerFailureReason, "your journal couldn't accept it")

        let status = TransferAttentionInfo(reason: "http_client_error", shortDetail: "http 413", movedAt: now)
        XCTAssertEqual(status.ownerFailureReason, "your journal couldn't accept it")

        let other = TransferAttentionInfo(reason: "missing_payload", shortDetail: "source file", movedAt: now)
        XCTAssertEqual(other.ownerFailureReason, AppStrings.ios_transfer_missingpayload())

        let bare = TransferAttentionInfo(reason: "payload_unreadable", shortDetail: "payload_unreadable", movedAt: now)
        XCTAssertEqual(bare.ownerFailureReason, AppStrings.ios_transfer_payloadunreadable())
    }

    /// Builds before refusals were parsed stored up to 200 characters of the body. A body cut
    /// short, or one with no `error`, never reaches the owner's item page as stored JSON.
    func testOwnerFailureReasonNeverShowsAStoredBody() {
        let now = Date(timeIntervalSince1970: 1_780_480_800)
        let stored = [
            #"{"detail":"linked device required: cid 0f3a9c spki MCowBQYDK2VwAyEA","reason_code":"linked_device_required"}"#,
            #"{"error":"not found","reason_code":"not_found","detail":"linked device required: cid 0f3a9c spki MCowBQYDK2Vw"#,
            #"{"error":"","detail":"cid 0f3a9c"}"#,
            #"{"error":7,"detail":"cid 0f3a9c"}"#,
            "{",
            #"[{"detail":"cid 0f3a9c"}]"#,
            "\u{FEFF}" + #"{"detail":"cid 0f3a9c"}"#,
        ]
        for detail in stored {
            let info = TransferAttentionInfo(reason: "http_client_error", shortDetail: detail, movedAt: now)
            XCTAssertEqual(info.ownerFailureReason, SourceVocabulary.onThisPhoneFailureReasonServer, detail)
        }
    }

    func testOutcomeClassifierTable() {
        let saveResult = TransferSaveThenStartState(
            phase: .startPending,
            savedPath: "/imports/item",
            savedTimestamp: "20260420_120000",
            recommendedAction: "start",
            serverSource: "audio"
        )
        let rows: [(TransferHTTPResult, TransferEndpointPhase, TransferOutcome)] = [
            (
                TransferHTTPResult(statusCode: 200, data: Data(#"{"status":"ok"}"#.utf8)),
                .observerIngest,
                .terminalSuccess(.delivered(serverPath: nil, serverTimestamp: nil))
            ),
            (
                TransferHTTPResult(statusCode: 200, data: Data(#"{"status":"duplicate"}"#.utf8)),
                .observerIngest,
                .terminalSuccess(.delivered(serverPath: nil, serverTimestamp: nil))
            ),
            (
                TransferHTTPResult(statusCode: 200, data: Data(#"{"status":"collision"}"#.utf8)),
                .observerIngest,
                .terminalSuccess(.delivered(serverPath: nil, serverTimestamp: nil))
            ),
            (
                TransferHTTPResult(statusCode: 200, data: Data(#"{"status":"failed","reason_code":"envelope_invalid"}"#.utf8)),
                .observerIngest,
                .terminalAttention(.httpClientError(statusCode: 200, detail: "reason_code=envelope_invalid", journalReasonCode: "envelope_invalid"))
            ),
            (
                TransferHTTPResult(statusCode: 200, data: Data(#"{"status":"conflict","reason_code":"content_conflict"}"#.utf8)),
                .observerIngest,
                .terminalAttention(.httpClientError(statusCode: 200, detail: "reason_code=content_conflict", journalReasonCode: "content_conflict"))
            ),
            (
                TransferHTTPResult(statusCode: 204),
                .observerIngest,
                .terminalAttention(.decodeFailed("invalid ingest response"))
            ),
            (
                TransferHTTPResult(statusCode: 200, data: Data(#"{"status":"other"}"#.utf8)),
                .observerIngest,
                .terminalAttention(.decodeFailed("unknown ingest status other"))
            ),
            (
                TransferHTTPResult(statusCode: 200, data: Data(#"{"status":"staged","client_item_id":"prior","replay":false,"recommended_action":"start","path":"/imports/item","timestamp":"20260420_120000","source":"audio"}"#.utf8)),
                .save,
                .continueWithStart(saveResult)
            ),
            (
                TransferHTTPResult(statusCode: 200, data: Data(#"{"recommended_action":"do_not_start","path":"/imports/item","timestamp":"20260420_120000"}"#.utf8)),
                .save,
                .terminalAttention(.decodeFailed(AppStrings.ios_transfer_classifysavesuccess()))
            ),
            (
                TransferHTTPResult(statusCode: 400, data: Data(#"{"reason_code":"invalid_operation_for_state","kind":"already_imported"}"#.utf8)),
                .start(saveResult: saveResult),
                .terminalSuccess(.alreadyStartedOrComplete(serverPath: "/imports/item", serverTimestamp: "20260420_120000"))
            ),
            (
                TransferHTTPResult(statusCode: 404, data: Data("missing".utf8)),
                .observerIngest,
                .terminalAttention(.httpClientError(statusCode: 404, detail: "missing"))
            ),
            (
                TransferHTTPResult(statusCode: 426, data: Data(#"{"status":"failed","reason_code":"protocol_version_legacy"}"#.utf8)),
                .observerIngest,
                .terminalAttention(.httpClientError(statusCode: 426, detail: "reason_code=protocol_version_legacy", journalReasonCode: "protocol_version_legacy"))
            ),
            (
                TransferHTTPResult(statusCode: 409, data: Data(#"{"error":"Ingest request failed","reason_code":"segment_conflict"}"#.utf8)),
                .observerIngest,
                .terminalAttention(.httpClientError(statusCode: 409, detail: "reason_code=segment_conflict", journalReasonCode: "segment_conflict"))
            ),
            (
                TransferHTTPResult(statusCode: 400, data: Data(#"{"error":"that action isn't available in the current state.","reason_code":"invalid_operation_for_state","kind":"already_imported","detail":"content already imported"}"#.utf8)),
                .save,
                .terminalSuccess(.alreadyStartedOrComplete(serverPath: nil, serverTimestamp: nil))
            ),
            (
                TransferHTTPResult(statusCode: 400, data: Data(#"{"error":"that action isn't available in the current state.","reason_code":"invalid_operation_for_state","detail":"client_item_id already staged for different content; use a new client_item_id"}"#.utf8)),
                .save,
                .terminalAttention(.httpClientError(
                    statusCode: 400,
                    detail: "that action isn't available in the current state.",
                    journalReasonCode: "invalid_operation_for_state"
                ))
            ),
            (
                TransferHTTPResult(statusCode: 413, data: Data(#"{"error":"that file is too large to bring in.","reason_code":"multipart_part_too_large"}"#.utf8)),
                .save,
                .terminalAttention(.httpClientError(
                    statusCode: 413,
                    detail: "that file is too large to bring in.",
                    journalReasonCode: "multipart_part_too_large"
                ))
            ),
            (
                TransferHTTPResult(statusCode: 500, data: Data(#"{"status":"failed","error":"Ingest request failed","reason_code":"segment_removed"}"#.utf8)),
                .observerIngest,
                .terminalSuccess(.removedInJournal)
            ),
            (
                TransferHTTPResult(statusCode: 500, data: Data(#"{"status":"failed","reason_code":"segment_removed"}"#.utf8)),
                .save,
                .transientRetry(.httpServerError(statusCode: 500))
            ),
            (
                TransferHTTPResult(statusCode: 503),
                .observerIngest,
                .transientRetry(.httpServerError(statusCode: 503))
            ),
            (
                TransferHTTPResult(statusCode: nil, issue: .timeout),
                .observerIngest,
                .transientRetry(.timeout)
            ),
            (
                TransferHTTPResult(statusCode: nil, issue: .cancelled),
                .observerIngest,
                .transientRetry(.cancelled)
            ),
            (
                TransferHTTPResult(statusCode: 200, data: Data(#"{"bad":true}"#.utf8)),
                .start(saveResult: saveResult),
                .terminalAttention(.decodeFailed("invalid start response"))
            ),
        ]

        for (result, phase, expected) in rows {
            XCTAssertEqual(TransferHTTPClassifier.classify(result: result, endpointPhase: phase, itemID: UUID()), expected)
        }
    }

    func testAttentionPredecessorObserverItemNormalizesBeforeRequeueDispatch() async throws {
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("attention-v3", isDirectory: true))
        let manifest = self.makeManifest(itemID: Self.uuid(21))
        let queued = try spool.commitStagedItem(itemID: spool.stage(manifest: manifest, payloads: self.audioPayloads()).item.manifest.itemID)
        let attention = try spool.moveQueuedItemToAttention(queued, reason: "test", detail: "test", now: Self.baseDate)
        var predecessorManifest = attention.manifest
        predecessorManifest.endpoint.path = "/app/observer/ingest"
        predecessorManifest.observerIngest?.ingestProtocolVersion = nil
        try spool.writeManifestAtomically(predecessorManifest, in: attention.directoryURL)
        let predecessor = TransferStoredItem(manifest: predecessorManifest, directoryURL: attention.directoryURL)
        try spool.writeBodyCache(Data("stale-v2-body".utf8), for: predecessor)

        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(spool: TransferSpool(rootURL: spool.rootURL), resolver: resolver)
        try await engine.start()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.bodyCacheURL(for: predecessor).path))
        try await engine.retryAttention()
        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("attention v3 dispatch") { TransferURLProtocol.requests.count == 1 }
        XCTAssertEqual(TransferURLProtocol.requests[0].value(forHTTPHeaderField: ObserverServerURL.protocolVersionHeaderName), "3")
        XCTAssertNil(TransferURLProtocol.requests[0].value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(TransferURLProtocol.bodies[0].contains(Data("audio".utf8)))
    }

    func testNormalizedObserverItemRemainsDurableAfterNonSuccessResponse() async throws {
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(#"{"status":"failed","reason_code":"envelope_invalid"}"#.utf8))
        }
        let delivered = OSAllocatedUnfairLock<Int>(initialState: 0)
        let engine = self.makeEngine()
        await engine.registerDeliveredHook(sourceKey: "alpha") { _, _ in delivered.withLock { $0 += 1 } }
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.makeManifest(), payloads: self.audioPayloads())
        try await self.waitFor("ingest attention") { (await engine.snapshot()).counters.attentionCount == 1 }
        XCTAssertEqual(delivered.withLock { $0 }, 0)
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 0)
    }

    func testSyncStateDetailSurfacesServerRejectionReasonAndOldestAge() async throws {
        // The client-side mirror of a server ingest rejection: once an item lands
        // in .attention, SourceSyncStateDetail must surface the exact reason the
        // server gave (not just a count), and the oldest still-waiting item's
        // creation time, from data TransferEngine already tracks.
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(#"{"status":"failed","reason_code":"envelope_invalid"}"#.utf8))
        }
        let engine = self.makeEngine()
        try await engine.start()
        let createdAt = Self.baseDate.addingTimeInterval(-42)
        _ = try await engine.enqueue(
            manifest: self.makeManifest(source: ObserverAudioTransferSource.watch, createdAt: createdAt),
            payloads: self.audioPayloads()
        )
        try await self.waitFor("watch ingest attention") { (await engine.snapshot()).counters.attentionCount == 1 }

        let detail = await SourceSyncStateDetail.build(from: engine, sourceKey: ObserverAudioTransferSource.watch)

        XCTAssertEqual(detail.attentionItemCount, 1)
        XCTAssertEqual(detail.mostRecentAttention?.reason, "http_client_error")
        XCTAssertEqual(detail.mostRecentAttention?.shortDetail, "reason_code=envelope_invalid")
        XCTAssertEqual(detail.oldestPendingItemCreatedAt, createdAt)
        XCTAssertEqual(detail.mostRecentAttentionRetryCount, 0)
        XCTAssertNil(detail.mostRecentAttentionLastRetriedAt)

        let otherSourceDetail = await SourceSyncStateDetail.build(from: engine, sourceKey: ObserverAudioTransferSource.mobileSegment)
        XCTAssertEqual(otherSourceDetail.attentionItemCount, 0)
        XCTAssertNil(otherSourceDetail.mostRecentAttention)
        XCTAssertNil(otherSourceDetail.oldestPendingItemCreatedAt)
        XCTAssertEqual(otherSourceDetail.mostRecentAttentionRetryCount, 0)
        XCTAssertNil(otherSourceDetail.mostRecentAttentionLastRetriedAt)
    }

    func testHeldObserverEndpointMakesZeroNetworkCalls() async throws {
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        let engine = self.makeEngine(resolver: resolver, diagnosticsSink: { event in
            events.withLock { $0.append(event) }
        })
        let manifest = self.makeManifest()
        try await engine.start()
        _ = try await engine.enqueue(manifest: manifest, payloads: self.audioPayloads())
        try await self.waitFor("held observer item") {
            let snapshot = await engine.snapshot()
            return events.withLock { $0.contains { $0.outcome == .held } }
                && snapshot.counters.queuedCount == 1
        }
        // Earlier engines can still finish requests against the shared protocol fixture.
        XCTAssertEqual(TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:)).filter { $0 == manifest.itemID }.count, 0)

        // Prove that the same transfer is visible to this assertion once admitted.
        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("released observer item") { (await engine.snapshot()).counters.deliveredCount == 1 }
        XCTAssertEqual(TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:)).filter { $0 == manifest.itemID }.count, 1)
        await engine.pause()
    }

    func testSaveThenStartUnsupportedAndMalformedItemsMoveToAttentionWithoutRequests() async throws {
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data())
        }
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        let engine = self.makeEngine(
            diagnosticsSink: { event in events.withLock { $0.append(event) } }
        )
        try await engine.start()

        var savePending = self.makeManifest(itemID: Self.uuid(86))
        savePending.endpoint = TransferEndpointDescriptor(
            destinationKind: .saveThenStart,
            path: "/imports/save",
            startPath: "/imports/start"
        )
        savePending.saveThenStart = TransferSaveThenStartState(phase: .savePending)
        _ = try await engine.enqueue(manifest: savePending, payloads: self.audioPayloads())

        var malformedStart = self.makeManifest(itemID: Self.uuid(87))
        malformedStart.endpoint = TransferEndpointDescriptor(
            destinationKind: .saveThenStart,
            path: "/imports/save",
            startPath: "/imports/start"
        )
        malformedStart.saveThenStart = TransferSaveThenStartState(phase: .startPending)
        _ = try await engine.enqueue(manifest: malformedStart, payloads: self.audioPayloads())

        try await self.waitFor("save items held for attention") {
            (await engine.snapshot()).counters.attentionCount == 2
        }

        XCTAssertEqual(
            // Scoped by path: an in-flight request from a prior test's engine can outlive teardown.
            TransferURLProtocol.requests.filter { request in
                request.url?.path == "/imports/save" || request.url?.path == "/imports/start"
            }.count,
            0
        )
        XCTAssertEqual(events.withLock { values in values.filter { $0.outcome == .needsAttention }.count }, 2)
    }

    func testPacerNeverTerminalsTransientAndCapsDelayAcrossManyFailures() {
        let pacer = TransferPacer()
        let itemID = UUID()

        for attempt in 1...25 {
            let decision = pacer.delay(for: TransferPacerInput(
                itemID: itemID,
                source: "alpha",
                attemptCount: attempt,
                lastOutcome: .timeout
            ))
            XCTAssertLessThanOrEqual(decision.delay, 300)
            XCTAssertGreaterThanOrEqual(decision.delay, 0)
        }
    }

    func testEngineKeepsTransientOutcomesQueuedAcrossManyFailures() async throws {
        let steps = OSAllocatedUnfairLock<[TransferTransientStep]>(initialState: (0..<25).map { index in
            switch index % 3 {
            case 0:
                return .status(503)
            case 1:
                return .urlIssue(.timedOut)
            default:
                return .urlIssue(.cancelled)
            }
        })
        TransferURLProtocol.handler = { request, body in
            guard let step = steps.withLock({ values -> TransferTransientStep? in
                values.isEmpty ? nil : values.removeFirst()
            }) else {
                return TransferURLProtocol.hold(request)
            }
            switch step {
            case .status(let statusCode):
                let data = statusCode == 200 ? transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")) : Data()
                return (Self.response(for: request, statusCode: statusCode), data)
            case .urlIssue(let code):
                throw URLError(code)
            }
        }
        let clock = FakeTransferClock(wall: Self.baseDate)
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        let pacer = TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [400], maxDelay: 300, jitterSalt: 1))
        let engine = self.makeEngine(
            clock: clock,
            pacer: pacer,
            diagnosticsSink: { event in events.withLock { $0.append(event) } }
        )
        try await engine.start()
        let itemID = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(88)), payloads: self.audioPayloads())

        for attempt in 1...25 {
            try await self.waitFor("retry \(attempt)", timeout: .seconds(4)) {
                events.withLock { values in values.filter { $0.outcome == .retrying }.count >= attempt }
            }
            let snapshot = await engine.snapshot()
            XCTAssertEqual(snapshot.counters.attentionCount, 0)
            XCTAssertEqual(snapshot.counters.deliveredCount, 0)
            XCTAssertEqual(snapshot.counters.queuedCount, 1)
            try await self.waitFor("sleep \(attempt)") {
                clock.sleepDurations.count >= attempt
            }
            XCTAssertLessThanOrEqual(clock.sleepDurations[attempt - 1], 300)
            if attempt < 25 {
                clock.advanceWall(by: 300)
                clock.resumeSleeps()
            }
        }

        await engine.pause()
        clock.resumeSleeps()
        await engine.drop(itemID: itemID)
        let finalSnapshot = await engine.snapshot()
        XCTAssertEqual(finalSnapshot.counters.attentionCount, 0)
        XCTAssertEqual(finalSnapshot.counters.deliveredCount, 0)
    }

    func testTransientRetryDetailNamesTheCause() {
        // Four causes whose next action differs: the service, the network twice over,
        // and a cancel, which is the ordinary consequence of backgrounding the app.
        let rendered: [String] = [
            TransferTransientReason.httpServerError(statusCode: 503).retryDetail,
            TransferTransientReason.timeout.retryDetail,
            TransferTransientReason.cancelled.retryDetail,
            TransferTransientReason.transport("connection lost").retryDetail,
        ]
        XCTAssertEqual(Set(rendered).count, rendered.count, "each cause needs its own detail")
        for detail in rendered {
            // The state word stays first: a bare cause under a row labelled
            // `last upload error` reads as a settled failure, and a retry is not one.
            XCTAssertTrue(detail.hasPrefix("retrying: "), detail)
        }
        XCTAssertEqual(TransferTransientReason.httpServerError(statusCode: 503).retryDetail, "retrying: http 503")
        XCTAssertEqual(TransferTransientReason.timeout.retryDetail, "retrying: timeout")
        XCTAssertEqual(TransferTransientReason.cancelled.retryDetail, "retrying: cancelled")
    }

    func testTransientRetryDetailBoundsTheTransportPayload() {
        let hostile = "failed for https://journal.example/ingest at /Users/someone/Library/x "
            + String(repeating: "y", count: 400)
        let detail = TransferTransientReason.transport(hostile).retryDetail

        // The authored token survives whatever the payload is.
        XCTAssertTrue(detail.hasPrefix("retrying: network"), detail)
        // Bounded before it is stored, so every consumer inherits the bound rather
        // than only the one that redacts at render time.
        XCTAssertFalse(detail.contains("https://"), detail)
        XCTAssertFalse(detail.contains("/Users/"), detail)
        XCTAssertLessThanOrEqual(detail.count, WatchTransferFailureFormatter.maxDescriptionLength + 32, detail)
    }

    func testTransientRetryDetailFallsBackToTheTokenWhenThePayloadIsEmpty() {
        XCTAssertEqual(TransferTransientReason.transport("").retryDetail, "retrying: network")
    }

    func testTerminalAttentionDetailBoundsBothRuntimePayloads() {
        let serverBody = "request to https://journal.example/ingest at /Users/owner/Library/Private "
            + "Authorization: Bearer secret-token "
            + String(repeating: "x", count: 400)
        let httpDetail = TransferAttentionReason
            .httpClientError(statusCode: 422, detail: serverBody)
            .ownerSafeDetail
        XCTAssertFalse(httpDetail.contains("https://"), httpDetail)
        XCTAssertFalse(httpDetail.contains("/Users/"), httpDetail)
        XCTAssertFalse(httpDetail.contains("secret-token"), httpDetail)
        XCTAssertLessThanOrEqual(httpDetail.count, WatchTransferFailureFormatter.maxDescriptionLength, httpDetail)

        let errorDetail = TransferAttentionReason
            .missingPayload("Error Domain=upload Code=1 UserInfo={NSFilePath=/Users/owner/Library/Private/file.m4a}")
            .ownerSafeDetail
        XCTAssertFalse(errorDetail.contains("/Users/"), errorDetail)
        XCTAssertLessThanOrEqual(errorDetail.count, WatchTransferFailureFormatter.maxDescriptionLength, errorDetail)

        XCTAssertEqual(TransferAttentionReason.decodeFailed("invalid response").ownerSafeDetail, "invalid response")
        XCTAssertEqual(TransferAttentionReason.malformedManifest("invalid manifest").ownerSafeDetail, "invalid manifest")
    }

    func testTerminalHttpAttentionStoresOnlyTheBoundedServerDetail() async throws {
        let hostile = "request to https://journal.example/ingest at /Users/owner/Library/Private "
            + String(repeating: "x", count: 400)
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 422), Data(hostile.utf8))
        }
        let engine = self.makeEngine()
        try await engine.start()
        let itemID = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(92)), payloads: self.audioPayloads())

        try await self.waitFor("terminal http attention") {
            (await engine.itemSnapshot(itemID: itemID))?.state == .attention
        }
        let itemSnapshot = await engine.itemSnapshot(itemID: itemID)
        let detail = try XCTUnwrap(itemSnapshot?.manifest.attention?.shortDetail)
        let sourceDetail = (await engine.snapshot()).sources["alpha"]?.lastErrorDetail
        XCTAssertEqual(sourceDetail, detail)
        XCTAssertFalse(detail.contains("https://"), detail)
        XCTAssertFalse(detail.contains("/Users/"), detail)
        XCTAssertLessThanOrEqual(detail.count, WatchTransferFailureFormatter.maxDescriptionLength, detail)
    }

    func testTerminalMissingPayloadStoresOnlyTheBoundedNSErrorDescription() async throws {
        let engine = self.makeEngine(bodyBuilder: { _, _ in
            throw NSError(
                domain: "Upload",
                code: 1,
                userInfo: [NSFilePathErrorKey: "/Users/owner/Library/Private/file.m4a"]
            )
        })
        try await engine.start()
        let itemID = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(93)), payloads: self.audioPayloads())

        try await self.waitFor("terminal missing-payload attention") {
            (await engine.itemSnapshot(itemID: itemID))?.state == .attention
        }
        let itemSnapshot = await engine.itemSnapshot(itemID: itemID)
        let detail = try XCTUnwrap(itemSnapshot?.manifest.attention?.shortDetail)
        let sourceDetail = (await engine.snapshot()).sources["alpha"]?.lastErrorDetail
        XCTAssertEqual(sourceDetail, "payload_unavailable")
        XCTAssertFalse(detail.contains("/Users/"), detail)
        XCTAssertLessThanOrEqual(detail.count, WatchTransferFailureFormatter.maxDescriptionLength, detail)
    }

    func testTransientRetryRecordsTheCauseNotTheState() async throws {
        // Drives the engine so the retry CALL SITE is exercised. Asserting the rendering
        // in isolation passes even when the branch still records a bare state word.
        let spool = TransferSpool(rootURL: self.tempDirectory, fileSystem: FoundationTransferFileSystem())
        let clock = FakeTransferClock(wall: Self.baseDate)
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        let itemID = Self.uuid(91)
        TransferURLProtocol.handler = { request, body in
            if Self.boundaryItemID(from: request) == itemID {
                return (Self.response(for: request, statusCode: 503), Data())
            }
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine(
            spool: spool,
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [60], maxDelay: 300, jitterSalt: 1)),
            diagnosticsSink: { event in events.withLock { $0.append(event) } }
        )
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())

        try await self.waitFor("retry names the cause") {
            events.withLock { values in
                values.contains { $0.outcome == .retrying && $0.shortDetail == "retrying: http 503" }
            }
        }
        let bareState = events.withLock { values in
            values.contains { $0.outcome == .retrying && $0.shortDetail == "retrying" }
        }
        XCTAssertFalse(bareState, "a retry must not record a bare state word as its detail")
    }

    func testRetryPersistenceFailureStillAppliesInMemoryBackoffAndDiagnostic() async throws {
        let fileSystem = FailingManifestWriteFileSystem()
        let spool = TransferSpool(rootURL: self.tempDirectory, fileSystem: fileSystem)
        let clock = FakeTransferClock(wall: Self.baseDate)
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        let itemID = Self.uuid(89)
        TransferURLProtocol.handler = { request, body in
            // Scoped by item: an in-flight request from a prior test's engine can outlive teardown.
            if Self.boundaryItemID(from: request) == itemID {
                fileSystem.failManifestWrites = true
                return (Self.response(for: request, statusCode: 503), Data())
            }
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine(
            spool: spool,
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [60], maxDelay: 300, jitterSalt: 1)),
            diagnosticsSink: { event in events.withLock { $0.append(event) } }
        )
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())

        try await self.waitFor("retry persistence diagnostic") {
            events.withLock { values in
                values.contains { $0.outcome == .retrying && $0.shortDetail == "retry persistence failed" }
            }
        }
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 1)
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
        try await self.waitFor("retry sleep after persistence failure") {
            clock.sleepDurations.count == 1
        }
        XCTAssertGreaterThan(clock.sleepDurations[0], 0)
        XCTAssertLessThanOrEqual(clock.sleepDurations[0], 300)
    }

    func testElapsedSinceFirstAttemptMatchesScriptedClockDelta() async throws {
        let itemID = Self.uuid(91)
        TransferURLProtocol.handler = { request, body in
            if Self.boundaryItemID(from: request) == itemID {
                return (Self.response(for: request, statusCode: 503), Data())
            }
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let clock = FakeTransferClock(wall: Self.baseDate)
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        let engine = self.makeEngine(
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [400], maxDelay: 300, jitterSalt: 1)),
            diagnosticsSink: { event in events.withLock { $0.append(event) } }
        )
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())

        try await self.waitFor("first retry") {
            events.withLock { values in
                values.contains { $0.itemID == itemID && $0.outcome == .retrying && $0.attempt == 1 }
            }
        }
        try await self.waitFor("sleep after first retry") { clock.sleepDurations.count >= 1 }
        clock.advanceWall(by: 300)
        clock.resumeSleeps()

        try await self.waitFor("second retry") {
            events.withLock { values in
                values.contains { $0.itemID == itemID && $0.outcome == .retrying && $0.attempt == 2 }
            }
        }
        try await self.waitFor("sleep after second retry") { clock.sleepDurations.count >= 2 }
        clock.advanceWall(by: 300)
        clock.resumeSleeps()

        try await self.waitFor("third dispatch") {
            events.withLock { values in
                values.contains {
                    $0.itemID == itemID && $0.attempt == 3 && $0.nextState == .dispatching
                }
            }
        }
        let third = events.withLock { values in
            values.last { $0.itemID == itemID && $0.attempt == 3 && $0.nextState == .dispatching }
        }
        XCTAssertEqual(third?.attempt, 3)
        XCTAssertEqual(third?.elapsedSinceFirstAttempt, 600)
    }

    func testAtomicEnqueueCrashBeforeCommitLeavesOnlyDiscardableStaging() throws {
        let spool = TransferSpool(rootURL: self.tempDirectory)
        let staged = try spool.stage(manifest: self.makeManifest(), payloads: self.audioPayloads())

        let snapshot = try TransferSpool(rootURL: self.tempDirectory).initialize(now: Self.baseDate)

        XCTAssertEqual(snapshot.queued.count, 1)
        XCTAssertEqual(snapshot.attention.count, 0)
        let queuedURL = self.tempDirectory
            .appendingPathComponent(TransferSpool.queuedDirectoryName, isDirectory: true)
            .appendingPathComponent(staged.item.manifest.itemID.uuidString, isDirectory: true)
        let salvageRootURL = self.tempDirectory
            .appendingPathComponent(TransferSpool.salvageDirectoryName, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: queuedURL.path))
        XCTAssertFalse(self.pathExists(containing: staged.item.manifest.itemID.uuidString, under: salvageRootURL))

        let committed = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: committed.directoryURL.path))
    }

    func testMissingRequiredPayloadMovesQueuedItemToAttention() throws {
        let spool = TransferSpool(rootURL: self.tempDirectory)
        let committed = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        let audioPart = try XCTUnwrap(committed.manifest.payloadParts.first)
        try FileManager.default.removeItem(at: try spool.payloadURL(for: audioPart, in: committed.directoryURL))

        let snapshot = try spool.initialize(now: Self.baseDate)

        XCTAssertEqual(snapshot.queued.count, 0)
        XCTAssertEqual(snapshot.attention.count, 1)
        XCTAssertEqual(snapshot.attention.first?.manifest.attention?.reason, "missing_payload")
    }

    func testInitScanAdoptsDirectoryStateForMidMoveManifests() throws {
        let queuedRoot = self.tempDirectory.appendingPathComponent("queued-mismatch", isDirectory: true)
        let queuedSpool = TransferSpool(rootURL: queuedRoot)
        let queuedItem = try queuedSpool.commitStagedItem(itemID: queuedSpool.stage(
            manifest: self.makeManifest(itemID: Self.uuid(81)),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        try queuedSpool.writeManifestAtomically(queuedItem.manifest.replacingDiskState(.attention), in: queuedItem.directoryURL)

        let queuedSnapshot = try TransferSpool(rootURL: queuedRoot).initialize(now: Self.baseDate)

        XCTAssertEqual(queuedSnapshot.queued.count, 1)
        XCTAssertEqual(queuedSnapshot.attention.count, 0)
        XCTAssertEqual(queuedSnapshot.queued.first?.manifest.diskState, .queued)
        XCTAssertEqual(try TransferSpool(rootURL: queuedRoot).initialize(now: Self.baseDate).queued.first?.manifest.diskState, .queued)

        let attentionRoot = self.tempDirectory.appendingPathComponent("attention-mismatch", isDirectory: true)
        let attentionSpool = TransferSpool(rootURL: attentionRoot)
        let attentionItem = try attentionSpool.moveQueuedItemToAttention(
            try attentionSpool.commitStagedItem(itemID: attentionSpool.stage(
                manifest: self.makeManifest(itemID: Self.uuid(82)),
                payloads: self.audioPayloads()
            ).item.manifest.itemID),
            reason: "needs_attention",
            detail: "held",
            now: Self.baseDate
        )
        try attentionSpool.writeManifestAtomically(attentionItem.manifest.replacingDiskState(.queued), in: attentionItem.directoryURL)

        let attentionSnapshot = try TransferSpool(rootURL: attentionRoot).initialize(now: Self.baseDate)

        XCTAssertEqual(attentionSnapshot.queued.count, 0)
        XCTAssertEqual(attentionSnapshot.attention.count, 1)
        XCTAssertEqual(attentionSnapshot.attention.first?.manifest.diskState, .attention)
        XCTAssertEqual(try TransferSpool(rootURL: attentionRoot).initialize(now: Self.baseDate).attention.first?.manifest.diskState, .attention)
    }

    func testOptionalUnusedPayloadDoesNotBlockObserverDelivery() async throws {
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        var manifest = self.makeManifest(itemID: Self.uuid(83))
        manifest.payloadParts.append(TransferPayloadPartDescriptor(
            partID: "notes",
            kind: .file,
            relativePath: "notes.txt",
            filename: "notes.txt",
            contentType: "text/plain",
            requiredForDispatch: false
        ))
        manifest.payloadParts.append(TransferPayloadPartDescriptor(
            partID: "location",
            kind: .location,
            relativePath: "location.jsonl",
            filename: "location.jsonl",
            contentType: "application/x-ndjson",
            requiredForDispatch: false
        ))
        let spool = TransferSpool(rootURL: self.tempDirectory)
        let committed = try spool.commitStagedItem(itemID: spool.stage(
            manifest: manifest,
            payloads: [
                "audio": Data("audio".utf8),
                "notes": Data("notes".utf8),
                "location": Data("{\"event\":\"loc\"}\n".utf8),
            ]
        ).item.manifest.itemID)
        for partID in ["notes", "location"] {
            let part = try XCTUnwrap(committed.manifest.payloadParts.first { $0.partID == partID })
            try FileManager.default.removeItem(at: try spool.payloadURL(for: part, in: committed.directoryURL))
        }
        let engine = self.makeEngine(spool: spool)
        try await engine.start()

        try await self.waitFor("delivered") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
    }

    func testInitRecoveryEmitsDiagnosticForMissingPayloadMove() async throws {
        let spool = TransferSpool(rootURL: self.tempDirectory)
        let committed = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(itemID: Self.uuid(84)),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        let audioPart = try XCTUnwrap(committed.manifest.payloadParts.first)
        try FileManager.default.removeItem(at: try spool.payloadURL(for: audioPart, in: committed.directoryURL))
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        let engine = self.makeEngine(
            spool: spool,
            resolver: TransferEndpointResolverStub(.unavailable("held")),
            diagnosticsSink: { event in events.withLock { $0.append(event) } }
        )

        try await engine.start()

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 0)
        XCTAssertEqual(snapshot.counters.attentionCount, 1)
        XCTAssertTrue(events.withLock { values in
            values.contains {
                $0.itemID == Self.uuid(84)
                    && $0.previousState == .queued
                    && $0.nextState == .attention
                    && $0.outcome == .needsAttention
                    && $0.shortDetail == "payload_unavailable"
            }
        })
    }

    func testEndpointAvailabilityEdgesEmitBoundedDiagnostics() async throws {
        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        TransferURLProtocol.handler = { request, _ in
            TransferURLProtocol.hold(request)
        }
        let engine = self.makeEngine(
            resolver: resolver,
            diagnosticsSink: { event in events.withLock { $0.append(event) } }
        )
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(85)), payloads: self.audioPayloads())

        try await self.waitFor("held edge") {
            events.withLock { values in values.filter { $0.outcome == .held }.count == 1 }
        }
        await engine.endpointAvailabilityChanged()
        await engine.endpointAvailabilityChanged()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(events.withLock { values in values.filter { $0.outcome == .held }.count }, 1)

        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()

        try await self.waitFor("resumed edge") {
            events.withLock { values in values.filter { $0.outcome == .resumed }.count == 1 }
        }
        XCTAssertEqual(events.withLock { values in values.filter { $0.outcome == .held }.count }, 1)
        try await self.waitFor("resumed request") {
            TransferURLProtocol.requests.contains { Self.boundaryItemID(from: $0) == Self.uuid(85) }
        }
        await engine.pause()
        await engine.drop(itemID: Self.uuid(85))
    }

    func testDispatchSelectionRespectsFreshPriorityRoundRobinConcurrencyAndPause() async throws {
        TransferURLProtocol.handler = { request, _ in
            TransferURLProtocol.hold(request)
        }
        let clock = FakeTransferClock(wall: Self.baseDate)
        let engine = self.makeEngine(clock: clock, maxConcurrent: 2)
        try await engine.start()

        let alpha = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(1), source: "alpha"),
            payloads: self.audioPayloads()
        )
        let beta = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(2), source: "beta"),
            payloads: self.audioPayloads()
        )
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(3), source: "alpha"),
            payloads: self.audioPayloads()
        )

        try await self.waitFor("two requests") {
            TransferURLProtocol.requests.count == 2
        }
        let boundaries = TransferURLProtocol.requests.compactMap(Self.boundaryItemID)
        XCTAssertEqual(Set(boundaries), Set([alpha, beta]))
        let inFlightSnapshot = await engine.snapshot()
        XCTAssertEqual(inFlightSnapshot.counters.inFlightCount, 2)

        await engine.pause()
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(4), source: "gamma"),
            payloads: self.audioPayloads()
        )
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(TransferURLProtocol.requests.count, 2)
    }

    func testDispatchPolicyConditionsReduceConcurrencyAndCriticalPauseResumes() async throws {
        let conditions = MutableTransferConditionsProvider()
        let state = OSAllocatedUnfairLock<TransferPolicyDispatchState>(initialState: TransferPolicyDispatchState())
        TransferURLProtocol.handler = { request, _ in
            let phase = conditions.current().lowPowerModeEnabled ? "lowPower" : "normal"
            state.withLock { values in
                if let itemID = Self.boundaryItemID(from: request) {
                    values.dispatches.append(TransferPolicyDispatch(itemID: itemID, phase: phase))
                }
            }
            return TransferURLProtocol.hold(request)
        }
        let engine = self.makeEngine(
            conditions: conditions
        )
        try await engine.start()

        for index in 0..<20 {
            _ = try await engine.enqueue(
                manifest: self.makeManifest(itemID: Self.uuid(500 + index), source: "source-\(index % 3)"),
                payloads: self.audioPayloads()
            )
        }

        try await self.waitFor("initial two dispatches") {
            let normalDispatches = state.withLock { values in
                values.dispatches.filter { $0.phase == "normal" }.count
            }
            let snapshot = await engine.snapshot()
            return normalDispatches == 2 && snapshot.counters.inFlightCount == 2
        }
        conditions.update(lowPowerModeEnabled: true)
        await engine.kick()
        TransferURLProtocol.completeHeld(2)

        try await self.waitFor("first low power dispatch") {
            let lowPowerDispatches = state.withLock { values in
                values.dispatches.filter { $0.phase == "lowPower" }.count
            }
            let snapshot = await engine.snapshot()
            return lowPowerDispatches == 1 && snapshot.counters.inFlightCount == 1
        }
        TransferURLProtocol.completeHeld(1)
        try await self.waitFor("second low power dispatch") {
            let lowPowerDispatches = state.withLock { values in
                values.dispatches.filter { $0.phase == "lowPower" }.count
            }
            let snapshot = await engine.snapshot()
            return lowPowerDispatches == 2 && snapshot.counters.inFlightCount == 1
        }

        XCTAssertEqual(state.withLock { $0.dispatches.filter { $0.phase == "normal" }.count }, 2)
        XCTAssertEqual(state.withLock { $0.dispatches.filter { $0.phase == "lowPower" }.count }, 2)

        await engine.pause()
    }

    func testCriticalPolicyPauseStopsNewDispatchesAndKickResumesAfterLift() async throws {
        let conditions = MutableTransferConditionsProvider()
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        TransferURLProtocol.handler = { request, _ in
            TransferURLProtocol.hold(request)
        }
        let engine = self.makeEngine(
            diagnosticsSink: { event in events.withLock { $0.append(event) } },
            conditions: conditions
        )
        try await engine.start()
        let thirdID = Self.uuid(620)
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(618)), payloads: self.audioPayloads())
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(619), source: "beta"), payloads: self.audioPayloads())
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: thirdID, source: "gamma"), payloads: self.audioPayloads())

        try await self.waitFor("two in flight") {
            let snapshot = await engine.snapshot()
            return TransferURLProtocol.requests.count == 2 && snapshot.counters.inFlightCount == 2
        }
        conditions.update(thermalState: .critical)
        await engine.kick()
        TransferURLProtocol.completeHeld(2)

        try await self.waitFor("policy paused after in-flight completion") {
            let snapshot = await engine.snapshot()
            return snapshot.counters.deliveredCount == 2
                && snapshot.counters.inFlightCount == 0
                && snapshot.policyPaused
        }
        XCTAssertEqual(TransferURLProtocol.requests.count, 2)
        let pausedSnapshot = await engine.snapshot()
        XCTAssertEqual(pausedSnapshot.paused, false)
        XCTAssertTrue(events.withLock { values in
            values.contains { $0.outcome == .paused && $0.shortDetail == "thermal critical" }
        })

        conditions.update(thermalState: .nominal)
        await engine.kick()
        try await self.waitFor("dispatch resumes after policy lift") {
            TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:)).contains(thirdID)
        }
        XCTAssertTrue(events.withLock { values in
            values.contains { $0.outcome == .resumed && $0.shortDetail == "policy resumed" }
        })
    }

    func testCriticalPolicyPauseIsNotTerminalAndDoesNotConsumeAttempts() async throws {
        let conditions = MutableTransferConditionsProvider(thermalState: .critical)
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine(
            diagnosticsSink: { event in events.withLock { $0.append(event) } },
            conditions: conditions
        )
        try await engine.start()
        let itemID = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(621)),
            payloads: self.audioPayloads()
        )

        try await self.waitFor("policy pause snapshot") {
            (await engine.snapshot()).policyPaused
        }

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 1)
        XCTAssertEqual(snapshot.counters.inFlightCount, 0)
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
        XCTAssertEqual(snapshot.paused, false)
        XCTAssertEqual(snapshot.policyPaused, true)
        let itemSnapshot = await engine.itemSnapshot(itemID: itemID)
        XCTAssertEqual(itemSnapshot?.attempts, 0)
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
        XCTAssertFalse(events.withLock { values in values.contains { $0.outcome == .needsAttention } })
    }

    func testDispatchPolicyDelayUsesTransferClockBetweenDispatches() async throws {
        let conditions = MutableTransferConditionsProvider(thermalState: .serious)
        let clock = FakeTransferClock(wall: Self.baseDate)
        var defaults = TransferDispatchPolicyDefaults.standard
        defaults.throttledConcurrency = defaults.normalConcurrency
        TransferURLProtocol.handler = { request, _ in
            TransferURLProtocol.hold(request)
        }
        let engine = self.makeEngine(
            clock: clock,
            conditions: conditions,
            dispatchPolicy: TransferDispatchPolicy(defaults: defaults)
        )
        try await engine.start()
        await engine.pause()
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(630)), payloads: self.audioPayloads())
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(631), source: "beta"), payloads: self.audioPayloads())
        await engine.resume()

        try await self.waitFor("first dispatch before delay") {
            TransferURLProtocol.requests.count == 1 && clock.sleepDurations == [0.5]
        }
        clock.resumeSleeps()
        try await self.waitFor("second dispatch after delay") {
            TransferURLProtocol.requests.count == 2
        }

        let dispatched = TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:))
        XCTAssertEqual(dispatched, [Self.uuid(630), Self.uuid(631)])
        XCTAssertEqual(clock.sleepDurations, [0.5])
        await engine.pause()
    }

    @MainActor
    func testSnapshotBackoffEndpointHeldAndMirrorFieldsPopulate() async throws {
        let mirror = TransferStatusMirror()
        let clock = FakeTransferClock(wall: Self.baseDate)
        let resolver = TransferEndpointResolverStub(.unavailable("waiting"))
        let engine = self.makeEngine(
            clock: clock,
            resolver: resolver,
            statusMirror: mirror
        )
        try await engine.start()
        let nextAttemptAt = Self.baseDate.addingTimeInterval(60)
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(640), nextAttemptAt: nextAttemptAt),
            payloads: self.audioPayloads()
        )
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(641)),
            payloads: self.audioPayloads()
        )

        try await self.waitFor("snapshot backoff and endpoint held") {
            let snapshot = await engine.snapshot()
            return snapshot.backoffPendingCount == 1
                && snapshot.soonestNextAttemptAt == nextAttemptAt
                && snapshot.endpointHeld
        }
        try await self.waitFor("mirror backoff and endpoint held") {
            await MainActor.run {
                mirror.backoffPendingCount == 1
                    && mirror.soonestNextAttemptAt == nextAttemptAt
                    && mirror.endpointHeld
            }
        }
    }

    func testBackoffRefreshClearsStaleEndpointHoldWhenEndpointReturns() async throws {
        let clock = FakeTransferClock(wall: Self.baseDate)
        let resolver = TransferEndpointResolverStub(.unavailable("waiting"))
        let engine = self.makeEngine(clock: clock, resolver: resolver)
        try await engine.start()

        let heldItemID = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(642)),
            payloads: self.audioPayloads()
        )
        try await self.waitFor("endpoint held") {
            (await engine.snapshot()).endpointHeld
        }
        await engine.drop(itemID: heldItemID)

        let nextAttemptAt = Self.baseDate.addingTimeInterval(60)
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(643), nextAttemptAt: nextAttemptAt),
            payloads: self.audioPayloads()
        )
        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()

        try await self.waitFor("stale endpoint hold cleared") {
            let snapshot = await engine.snapshot()
            return snapshot.backoffPendingCount == 1
                && snapshot.soonestNextAttemptAt == nextAttemptAt
                && !snapshot.endpointHeld
        }

        let snapshot = await engine.snapshot()
        XCTAssertEqual(
            evaluateDrainRound(DrainRoundInput(
                previousTotal: 1,
                currentTotal: snapshot.counters.queuedCount,
                inFlight: snapshot.counters.inFlightCount,
                stalledRounds: 1,
                backoffPendingCount: snapshot.backoffPendingCount,
                endpointHeld: snapshot.endpointHeld
            )),
            .keepGoing(previousTotal: 1, stalledRounds: 0)
        )
    }

    func testDropInFlightAndAlreadyGoneAreNoOps() async throws {
        let gate = DispatchSemaphore(value: 0)
        TransferURLProtocol.handler = { request, body in
            _ = gate.wait(timeout: .now() + .seconds(5))
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine()
        try await engine.start()
        let itemID = try await engine.enqueue(manifest: self.makeManifest(), payloads: self.audioPayloads())
        try await self.waitFor("in flight") {
            (await engine.snapshot()).counters.inFlightCount == 1
        }

        await engine.drop(itemID: itemID)
        gate.signal()
        try await Task.sleep(for: .milliseconds(100))
        await engine.drop(itemID: itemID)

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
        XCTAssertEqual(snapshot.counters.queuedCount, 0)
        XCTAssertEqual(snapshot.counters.deliveredCount, 0)
    }

    func testDropDuringDispatchSuspensionDoesNotDoubleDecrementSourceInFlight() async throws {
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let resolver = SecondResolveSuspendingResolver()
        let engine = self.makeEngine(resolver: resolver, bodyBuilder: { _, _ in .inMemory(Data("body".utf8)) })
        try await engine.start()
        let itemID = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(90)), payloads: self.audioPayloads())

        await resolver.waitUntilParked()
        var snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.sources["alpha"]?.inFlightCount, 1)
        await engine.drop(itemID: itemID)
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.sources["alpha"]?.inFlightCount, 0)

        await resolver.resumeUnavailable()
        try await Task.sleep(for: .milliseconds(100))
        snapshot = await engine.snapshot()
        let sourceInFlightCount = snapshot.sources.values.reduce(0) { $0 + $1.inFlightCount }
        XCTAssertEqual(snapshot.sources["alpha"]?.inFlightCount, 0)
        XCTAssertEqual(snapshot.counters.inFlightCount, sourceInFlightCount)
    }

    func testPauseDuringEligibleResolvePreventsDispatch() async throws {
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let resolver = FirstResolveSuspendingResolver()
        let engine = self.makeEngine(resolver: resolver, bodyBuilder: { _, _ in .inMemory(Data("body".utf8)) })
        try await engine.start()
        let itemID = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(91)), payloads: self.audioPayloads())

        await resolver.waitUntilParked()
        await engine.pause()
        await resolver.resumeAvailable()
        try await Task.sleep(for: .milliseconds(100))

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 1)
        XCTAssertEqual(snapshot.counters.inFlightCount, 0)
        XCTAssertEqual(
            TransferURLProtocol.requests.filter { Self.boundaryItemID(from: $0) == itemID }.count,
            0
        )
    }

    func testBodyUploadBuiltOnceReusedAcrossRetriesAndRemovedAfterDelivery() async throws {
        let callCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let statusCodes = OSAllocatedUnfairLock<[Int]>(initialState: [500, 500, 200])
        TransferURLProtocol.handler = { request, body in
            let status = statusCodes.withLock { values in values.removeFirst() }
            let data = status == 200 ? transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")) : Data()
            return (Self.response(for: request, statusCode: status), data)
        }
        let pacer = TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [0], maxDelay: 300, jitterSalt: 1))
        let engine = self.makeEngine(pacer: pacer, bodyBuilder: { item, spool in
            callCount.withLock { $0 += 1 }
            return try DefaultTransferBodyBuilder.build(item: item, spool: spool)
        })
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.makeManifest(), payloads: self.audioPayloads())

        try await self.waitFor("delivery") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }

        XCTAssertEqual(callCount.withLock { $0 }, 1)
        let finalSnapshot = await engine.snapshot()
        XCTAssertEqual(finalSnapshot.counters.queuedCount, 0)
    }

    @MainActor
    func testObserverIngestV3EnvelopeContainsOnlyAuthorityFields() throws {
        let boundary = "Boundary-observer"
        let body = try ObserverIngestMultipartBody.build(payload: ObserverIngestMultipartPayload(
            boundary: boundary,
            day: "20260420",
            segment: "120000_3",
            source: "mobile-segment",
            platform: "ios",
            startedAt: Self.baseDate,
            durationS: 3,
            sources: ["audio"],
            chunkIndex: 7,
            sessionID: Self.uuid(8),
            modeRawValue: ObserverMode.meeting.rawValue,
            parts: [ObserverIngestMultipartPart(filename: "audio.m4a", contentType: "audio/mp4", data: Data("audio".utf8))]
        ))

        let envelope = try self.multipartEnvelope(body, boundary: boundary)
        XCTAssertEqual(Set(envelope.keys), ["day", "segment", "source", "files", "meta"])
        XCTAssertEqual(envelope["day"] as? String, "20260420")
        XCTAssertEqual(envelope["segment"] as? String, "120000_3")
        XCTAssertEqual(envelope["source"] as? String, "mobile-segment")
        XCTAssertEqual(envelope["files"] as? [[String: String]], [["submitted": "audio.m4a"]])
        let meta = try XCTUnwrap(envelope["meta"] as? [String: Any])
        XCTAssertNil(meta["segment"])
        XCTAssertNil(meta["day"])
        XCTAssertNil(meta["source"])
        XCTAssertEqual(meta["platform"] as? String, "ios")
        XCTAssertEqual(meta["chunk_index"] as? Int, 7)
    }

    func testDescriptorDrivenObserverBodySupportsFileTextAndAbsentOptionalPart() throws {
        let spool = TransferSpool(rootURL: self.tempDirectory)
        var manifest = self.makeManifest(itemID: Self.uuid(502))
        manifest.payloadParts = [
            TransferPayloadPartDescriptor(partID: "file", kind: .file, relativePath: "note.txt", filename: "note.txt", contentType: "text/plain"),
            TransferPayloadPartDescriptor(partID: "text", kind: .text, relativePath: "caption.txt", filename: "caption.txt", contentType: "text/plain"),
            TransferPayloadPartDescriptor(partID: "optional", kind: .file, relativePath: "optional.bin", filename: "optional.bin", contentType: "application/octet-stream", requiredForDispatch: false),
        ]
        let item = try spool.stage(
            manifest: manifest,
            payloads: [
                "file": Data("file-bytes".utf8),
                "text": Data("text-bytes".utf8),
                "optional": Data("optional-bytes".utf8),
            ]
        ).item
        let optionalPart = try XCTUnwrap(item.manifest.payloadParts.first { $0.partID == "optional" })
        try FileManager.default.removeItem(at: try spool.payloadURL(for: optionalPart, in: item.directoryURL))

        let body = try self.bodyData(DefaultTransferBodyBuilder.build(item: item, spool: spool))
        let envelope = try self.multipartEnvelope(body, boundary: TransferTransport.boundary(for: manifest.itemID))
        XCTAssertEqual(envelope["files"] as? [[String: String]], [["submitted": "note.txt"], ["submitted": "caption.txt"]])
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains(#"filename="note.txt""#))
        XCTAssertTrue(text.contains(#"filename="caption.txt""#))
        XCTAssertFalse(text.contains(#"filename="optional.bin""#))
        XCTAssertFalse(text.contains(#"name="segment""#))
        XCTAssertFalse(text.contains(#"name="day""#))
        XCTAssertFalse(text.contains(#"name="platform""#))
    }

    func testCrashTimingHonestyForBodyAndPhaseRecovery() async throws {
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("a", isDirectory: true))
        _ = try spool.stage(manifest: self.makeManifest(itemID: Self.uuid(31)), payloads: self.audioPayloads())
        XCTAssertEqual(try spool.initialize(now: Self.baseDate).queued.count, 1)

        let buildCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let engine = self.makeEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("b", isDirectory: true)),
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [0], maxDelay: 300)),
            bodyBuilder: { item, spool in
                buildCount.withLock { $0 += 1 }
                return try DefaultTransferBodyBuilder.build(item: item, spool: spool)
            }
        )
        TransferURLProtocol.handler = { request, body in (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))) }
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(32)), payloads: self.audioPayloads())
        try await self.waitFor("one delivered") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }
        XCTAssertEqual(buildCount.withLock { $0 }, 1)

        let saveResult = TransferSaveThenStartState(
            phase: .startPending,
            savedPath: "/imports/item",
            savedTimestamp: "20260420_120000",
            recommendedAction: "start"
        )
        XCTAssertEqual(
            TransferHTTPClassifier.classify(
                result: TransferHTTPResult(statusCode: 400, data: Data(#"{"reason_code":"invalid_operation_for_state","kind":"already_imported"}"#.utf8)),
                endpointPhase: .start(saveResult: saveResult)
            ),
            .terminalSuccess(.alreadyStartedOrComplete(serverPath: "/imports/item", serverTimestamp: "20260420_120000"))
        )
    }

    func testHotPathCountersDoNotEnumerateDirectories() async throws {
        let fileSystem = CountingTransferFileSystem()
        let spool = TransferSpool(rootURL: self.tempDirectory, fileSystem: fileSystem)
        TransferURLProtocol.handler = { request, body in (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))) }
        let engine = self.makeEngine(spool: spool)
        try await engine.start()
        fileSystem.resetEnumerationCount()

        _ = try await engine.enqueue(manifest: self.makeManifest(), payloads: self.audioPayloads())
        try await self.waitFor("delivered") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }
        _ = await engine.snapshot()

        XCTAssertEqual(fileSystem.enumerationCount, 0)
    }

    @MainActor
    func testStatusMirrorUpdatesAreCoalescedBelowItemCount() async throws {
        let mirror = TransferStatusMirror()
        let engine = self.makeEngine(
            resolver: TransferEndpointResolverStub(.unavailable("held")),
            statusMirror: mirror,
            maxConcurrent: 1,
            bodyBuilder: { _, _ in .inMemory(Data("body".utf8)) }
        )
        try await engine.start()

        for index in 0..<100 {
            _ = try await engine.enqueue(
                manifest: self.makeManifest(itemID: Self.uuid(1_000 + index), source: "alpha"),
                payloads: self.audioPayloads()
            )
        }
        try await Task.sleep(for: .milliseconds(600))

        XCTAssertLessThanOrEqual(mirror.applyCount, 20)
        XCTAssertEqual(mirror.queuedCount, 100)
    }

    /// The app doesn't hold the port, though its connection says nothing of the kind. Nothing is
    /// sent, nothing counts as tried, and it is looked at again without a new connection.
    func testItemsWaitWithoutAnAttemptWhileThePortIsNotOurs() async throws {
        let isOurs = OSAllocatedUnfairLock(initialState: false)
        let looks = OSAllocatedUnfairLock(initialState: 0)
        let loopback = LoopbackGuard(
            isOurs: { _ in
                looks.withLock { $0 += 1 }
                return isOurs.withLock { $0 }
            },
            time: LoopbackBackgroundTime(system: .init(begin: { _ in 1 }, end: { _ in })),
            allowsAnyPort: false
        )
        _ = loopback.bound(port: 7071)
        TransferURLProtocol.handler = { request, body in
            let receipt = transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))
            return (Self.response(for: request, statusCode: 200), receipt)
        }
        let clock = FakeTransferClock(wall: Self.baseDate)
        let engine = self.makeEngine(clock: clock, loopback: loopback)
        try await engine.start()
        let ids = (0..<5).map { Self.uuid(1_300 + $0) }
        for id in ids {
            _ = try await engine.enqueue(manifest: self.makeManifest(itemID: id), payloads: self.audioPayloads())
        }
        try await self.waitFor("held") { clock.sleepDurations.contains(2) }
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
        for id in ids {
            let attempts = await engine.attemptCountByItemID[id]
            XCTAssertNil(attempts, "it counted as an attempt")
            let state = await engine.itemSnapshot(itemID: id)?.state
            XCTAssertNotEqual(state, .attention)
        }
        let before = looks.withLock { $0 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(looks.withLock { $0 }, before, "it kept asking")

        clock.resumeSleeps()
        try await self.waitFor("held longer") { clock.sleepDurations.contains(15) }
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
        isOurs.withLock { $0 = true }
        clock.resumeSleeps()
        try await self.waitFor("sent") { TransferURLProtocol.requests.count >= ids.count }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(TransferURLProtocol.requests.count, ids.count)
        await engine.pause()
    }

    /// Row 18, transfers. iOS has called time and nothing keeps the app running: no attempt, no delay,
    /// no timer. Each goes when a reason begins, when the app is in front, and at once if a reason
    /// began before it was put to wait.
    func testItemsRefusedAfterTheCallWaitWithoutATimer() async throws {
        for (number, what) in ["a reason", "the front", "before it waits"].enumerated() {
            let time = LoopbackFakeTime()
            let loopback = LoopbackGuard(isOurs: { _ in true }, time: time.time, allowsAnyPort: false)
            _ = loopback.bound(port: 7071)
            let pass = try await loopback.pass(for: URL(string: "http://127.0.0.1:7071/made-up"))
            await time.call()
            pass.end()
            TransferURLProtocol.reset()
            TransferURLProtocol.handler = { request, body in
                let receipt = transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))
                return (Self.response(for: request, statusCode: 200), receipt)
            }
            let clock = FakeTransferClock(wall: Self.baseDate)
            let reason = loopback.reason(.finishSyncing)
            let engine = self.makeEngine(
                spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("called-\(number)")),
                clock: clock,
                // The queue says that it is held just before it begins to wait.
                diagnosticsSink: { event in if what == "before it waits", event.outcome == .held { reason.begin() } },
                loopback: loopback
            )
            try await engine.start()
            let ids = (0..<3).map { Self.uuid(1_400 + 10 * number + $0) }
            for id in ids {
                _ = try await engine.enqueue(manifest: self.makeManifest(itemID: id), payloads: self.audioPayloads())
            }
            if what != "before it waits" {
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(TransferURLProtocol.requests.count, 0, what)
                for id in ids {
                    let attempts = await engine.attemptCountByItemID[id]
                    XCTAssertNil(attempts, "\(what): it counted as an attempt")
                    let snapshot = await engine.itemSnapshot(itemID: id)
                    XCTAssertNotEqual(snapshot?.state, .attention, what)
                }
            }
            if what == "a reason" { reason.begin() }
            if what == "the front" { loopback.appMoved(toBackground: false) }
            try await self.waitFor("sent: \(what)") { TransferURLProtocol.requests.count >= ids.count }
            XCTAssertEqual(TransferURLProtocol.requests.count, ids.count, what)
            XCTAssertEqual(clock.sleepDurations.filter { $0 == 2 || $0 == 15 }, [], "\(what): a timer ran")
            XCTAssertEqual(time.asked, what == "the front" ? 2 : 1, what)
            await engine.pause()
            reason.end()
        }
    }

    /// Items are on their way when the app is about to be suspended. Each is sent once more after
    /// the return, one attempt dearer, and one that hadn't started is none the worse.
    func testItemsCutOffAreSentOnceMoreAfterTheReturn() async throws {
        let calls = OSAllocatedUnfairLock<(@MainActor @Sendable () -> Void)?>(initialState: nil)
        let loopback = LoopbackGuard(
            isOurs: { _ in true },
            time: LoopbackBackgroundTime(system: .init(
                begin: { timeCalled in
                    calls.withLock { $0 = timeCalled }
                    return 1
                },
                end: { _ in }
            )),
            allowsAnyPort: false
        )
        _ = loopback.bound(port: 7071)
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let engine = self.makeEngine(maxConcurrent: 2, loopback: loopback)
        try await engine.start()
        let ids = (0..<5).map { Self.uuid(1_350 + $0) }
        for id in ids {
            _ = try await engine.enqueue(manifest: self.makeManifest(itemID: id), payloads: self.audioPayloads())
        }
        try await self.waitFor("two on their way") { TransferURLProtocol.requests.count == 2 }
        await engine.pause()
        TransferURLProtocol.handler = { request, body in
            let receipt = transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))
            return (Self.response(for: request, statusCode: 200), receipt)
        }
        loopback.appMoved(toBackground: true)
        let call = try XCTUnwrap(calls.withLock { $0 })
        await call()
        try await self.waitFor("cut") { loopback.running == 0 }
        loopback.appMoved(toBackground: false)
        await engine.resume()
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("all delivered", timeout: .seconds(5)) {
            await engine.snapshot().counters.deliveredCount == ids.count
        }
        XCTAssertEqual(TransferURLProtocol.requests.count, ids.count + 2)
        for id in ids {
            let state = await engine.itemSnapshot(itemID: id)?.state
            XCTAssertNotEqual(state, .attention)
        }
        await engine.pause()
    }

    @MainActor
    func testEnqueueIfAbsentReturnsWithTheMirrorCountingEveryQueuedItem() async throws {
        let mirror = TransferStatusMirror()
        let engine = self.makeEngine(
            resolver: TransferEndpointResolverStub(.unavailable("held")),
            statusMirror: mirror,
            maxConcurrent: 1,
            bodyBuilder: { _, _ in .inMemory(Data("body".utf8)) }
        )
        try await engine.start()

        for index in 0..<20 {
            _ = try await engine.enqueue(
                manifest: self.makeManifest(itemID: Self.uuid(1_200 + index), source: "alpha"),
                payloads: self.audioPayloads()
            )
        }
        let sourceURL = self.tempDirectory.appendingPathComponent("if-absent-audio.m4a")
        try Data("file-audio".utf8).write(to: sourceURL)
        let outcome = try await engine.enqueueIfAbsent(
            manifest: self.makeManifest(itemID: Self.uuid(1_250), source: "alpha"),
            payloadFileURLs: ["audio": sourceURL]
        )

        XCTAssertEqual(outcome, .enqueued)
        XCTAssertEqual(mirror.queuedCount, 21)
    }

    func testParkedEngineSleepsOnlyOnWakeOrDeadline() async throws {
        let clock = FakeTransferClock(wall: Self.baseDate)
        let engine = self.makeEngine(clock: clock, resolver: TransferEndpointResolverStub(.unavailable("held")))
        try await engine.start()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(clock.sleepCallCount, 0)

        let futureManifest = self.makeManifest(nextAttemptAt: Self.baseDate.addingTimeInterval(60))
        let engineWithDeadline = self.makeEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("deadline", isDirectory: true)),
            clock: clock,
            bodyBuilder: { _, _ in .inMemory(Data("body".utf8)) }
        )
        try await engineWithDeadline.start()
        _ = try await engineWithDeadline.enqueue(manifest: futureManifest, payloads: self.audioPayloads())
        try await self.waitFor("single sleep") {
            clock.sleepCallCount == 1
        }
    }

    func testPacerJitterRangeAndNonConstantDistribution() {
        let defaults = TransferPacerDefaults(ladderSeconds: [40], maxDelay: 300, jitterSalt: 42)
        let pacer = TransferPacer(defaults: defaults)
        let delays = (0..<20).map { index in
            pacer.delay(for: TransferPacerInput(
                itemID: Self.uuid(2_000 + index),
                source: "alpha",
                attemptCount: 1,
                lastOutcome: .timeout
            )).delay
        }

        XCTAssertTrue(delays.allSatisfy { (30...50).contains($0) })
        XCTAssertGreaterThan(Set(delays.map { Int($0 * 1000) }).count, 1)
    }

    func testRetryAttentionAllAndPerSource() async throws {
        let spool = TransferSpool(rootURL: self.tempDirectory)
        let alpha = try spool.moveQueuedItemToAttention(
            try spool.commitStagedItem(itemID: spool.stage(
                manifest: self.makeManifest(itemID: Self.uuid(41), source: "alpha"),
                payloads: self.audioPayloads()
            ).item.manifest.itemID),
            reason: "needs_attention",
            detail: "held",
            now: Self.baseDate
        )
        _ = alpha
        _ = try spool.moveQueuedItemToAttention(
            try spool.commitStagedItem(itemID: spool.stage(
                manifest: self.makeManifest(itemID: Self.uuid(42), source: "beta"),
                payloads: self.audioPayloads()
            ).item.manifest.itemID),
            reason: "needs_attention",
            detail: "held",
            now: Self.baseDate
        )
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let engine = self.makeEngine(spool: spool)
        try await engine.start()

        try await engine.retryAttention(source: "alpha")
        var snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 1)
        XCTAssertEqual(snapshot.counters.attentionCount, 1)

        try await engine.retryAttention()
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 2)
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
    }

    func testOneSourceSendsOldestFirstEvenPastTheFreshBand() async throws {
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let clock = FakeTransferClock(wall: Self.baseDate)
        let engine = self.makeEngine(clock: clock, maxConcurrent: 2)
        try await engine.start()
        await engine.pause()

        // A backlog captured hours ago, then something just captured on the
        // same source, and something just captured on another source.
        let backlog = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(701), createdAt: Self.baseDate.addingTimeInterval(-3 * 3600)),
            payloads: self.audioPayloads()
        )
        let justCaptured = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(702), createdAt: Self.baseDate.addingTimeInterval(-60)),
            payloads: self.audioPayloads()
        )
        let otherSource = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(703), source: "beta", createdAt: Self.baseDate.addingTimeInterval(-60)),
            payloads: self.audioPayloads()
        )

        await engine.resume()
        try await self.waitFor("two dispatches") {
            TransferURLProtocol.requests.count == 2
        }
        try await Task.sleep(for: .milliseconds(50))
        let dispatched = Set(TransferURLProtocol.requests.compactMap(Self.boundaryItemID))
        XCTAssertEqual(dispatched, Set([backlog, otherSource]))
        XCTAssertFalse(dispatched.contains(justCaptured))
    }

    func testAnItemWaitingToRetryHoldsItsSourceUntilItKeepsFailing() async throws {
        try await self.assertRetryingItemHoldsItsSource(retryCount: 0, newerGoes: false)
    }

    func testAnItemThatKeepsFailingStopsHoldingItsSource() async throws {
        try await self.assertRetryingItemHoldsItsSource(retryCount: TransferEngine.orderedRetryLimit, newerGoes: true)
    }

    private func assertRetryingItemHoldsItsSource(retryCount: Int, newerGoes: Bool) async throws {
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let clock = FakeTransferClock(wall: Self.baseDate)
        let engine = self.makeEngine(clock: clock, maxConcurrent: 2)
        try await engine.start()
        await engine.pause()
        var waiting = self.makeManifest(
            itemID: Self.uuid(711),
            createdAt: Self.baseDate.addingTimeInterval(-600),
            nextAttemptAt: Self.baseDate.addingTimeInterval(60)
        )
        waiting.retryCount = retryCount
        _ = try await engine.enqueue(manifest: waiting, payloads: self.audioPayloads())
        let newer = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(712), createdAt: Self.baseDate.addingTimeInterval(-300)),
            payloads: self.audioPayloads()
        )
        await engine.resume()
        if newerGoes {
            try await self.waitFor("newer item dispatched") {
                TransferURLProtocol.requests.count == 1
            }
            XCTAssertEqual(TransferURLProtocol.requests.compactMap(Self.boundaryItemID), [newer])
        } else {
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(TransferURLProtocol.requests.isEmpty, "a retrying item holds its source")
        }
    }

    func testAnItemFailingInPlaceStopsHoldingItsSourceAfterTheLimit() async throws {
        // Server errors back an item off without moving it through attention, so
        // its stored retry count never rises. On one lane, the hold has to count
        // those attempts or the newer item never goes.
        let stuck = Self.uuid(721)
        let newer = Self.uuid(722)
        TransferURLProtocol.handler = { request, body in
            if Self.boundaryItemID(from: request) == stuck {
                return (Self.response(for: request, statusCode: 503), Data())
            }
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let clock = FakeTransferClock(wall: Self.baseDate)
        let engine = self.makeEngine(
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [60], maxDelay: 300, jitterSalt: 1)),
            maxConcurrent: 1
        )
        try await engine.start()
        await engine.pause()
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: stuck, createdAt: Self.baseDate.addingTimeInterval(-600)),
            payloads: self.audioPayloads()
        )
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: newer, createdAt: Self.baseDate.addingTimeInterval(-300)),
            payloads: self.audioPayloads()
        )
        await engine.resume()

        @Sendable func sends(of itemID: UUID) -> Int {
            TransferURLProtocol.requests.compactMap(Self.boundaryItemID).filter { $0 == itemID }.count
        }
        for attempt in 1..<TransferEngine.orderedRetryLimit {
            try await self.waitFor("failed attempt \(attempt)") { sends(of: stuck) == attempt }
            try await self.waitFor("retry wait \(attempt)") { clock.sleepDurations.count >= attempt }
            XCTAssertEqual(sends(of: newer), 0, "a retrying item holds its source")
            clock.advanceWall(by: 300)
            clock.resumeSleeps()
        }
        try await self.waitFor("failed attempt \(TransferEngine.orderedRetryLimit)") {
            sends(of: stuck) == TransferEngine.orderedRetryLimit
        }
        try await self.waitFor("newer item sent once the stuck one reached the limit") { sends(of: newer) == 1 }
        await engine.pause()
    }

    func testFreshBandBoundaryAtFifteenMinutes() async throws {
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let clock = FakeTransferClock(wall: Self.baseDate)
        let buildOrder = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        let engine = self.makeEngine(
            clock: clock,
            maxConcurrent: 3,
            bodyBuilder: { item, _ in
                buildOrder.withLock { $0.append(item.manifest.itemID) }
                return .inMemory(Data("body".utf8))
            }
        )
        try await engine.start()
        await engine.pause()

        let stale = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(51), createdAt: Self.baseDate.addingTimeInterval(-901)),
            payloads: self.audioPayloads()
        )
        let fresh = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(52), source: "beta", createdAt: Self.baseDate.addingTimeInterval(-899)),
            payloads: self.audioPayloads()
        )
        let exact = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(53), source: "gamma", createdAt: Self.baseDate.addingTimeInterval(-900)),
            payloads: self.audioPayloads()
        )
        _ = stale

        await engine.resume()
        try await self.waitFor("three dispatches") {
            buildOrder.withLock { $0.count == 3 }
        }
        let firstTwo = buildOrder.withLock { Array($0.prefix(2)) }
        XCTAssertEqual(Set(firstTwo), Set([fresh, exact]))
        // An engine left running sends its retries into the tests that follow.
        try await self.waitFor("three held requests") { TransferURLProtocol.requests.count == 3 }
        await engine.pause()
    }

    func testPersistedFutureNextAttemptClampAndRebootGate() async throws {
        let clock = FakeTransferClock(wall: Self.baseDate)
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("restart", isDirectory: true))
        _ = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(itemID: Self.uuid(61), nextAttemptAt: Self.baseDate.addingTimeInterval(60)),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        _ = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(itemID: Self.uuid(62), source: "beta", nextAttemptAt: Self.baseDate.addingTimeInterval(600)),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)

        let freshEngine = self.makeEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("restart", isDirectory: true)),
            clock: clock,
            maxConcurrent: 1,
            bodyBuilder: { _, _ in .inMemory(Data("body".utf8)) }
        )
        try await freshEngine.start()

        try await self.waitFor("clamped request") {
            TransferURLProtocol.requests.count == 1
        }
        XCTAssertEqual(Self.boundaryItemID(from: try XCTUnwrap(TransferURLProtocol.requests.first)), Self.uuid(62))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)
    }

    func testFileURLEnqueueMovesPayloadsWithoutReadingPayloadData() async throws {
        let fileSystem = CountingTransferFileSystem()
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("file-url", isDirectory: true), fileSystem: fileSystem)
        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(spool: spool, resolver: resolver)
        try await engine.start()
        fileSystem.resetDataReadURLs()

        let sourceURL = self.tempDirectory.appendingPathComponent("source-audio.m4a")
        try Data("file-audio".utf8).write(to: sourceURL)
        let manifest = self.makeManifest(itemID: Self.uuid(300))

        _ = try await engine.enqueue(manifest: manifest, payloadFileURLs: ["audio": sourceURL])
        try await self.waitFor("held file item") {
            resolver.resolveCount > 0
        }

        let queuedPayloadURL = self.tempDirectory
            .appendingPathComponent("file-url", isDirectory: true)
            .appendingPathComponent(TransferSpool.queuedDirectoryName, isDirectory: true)
            .appendingPathComponent(manifest.itemID.uuidString, isDirectory: true)
            .appendingPathComponent("audio.m4a", isDirectory: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: queuedPayloadURL.path))
        XCTAssertFalse(fileSystem.dataReadURLs.contains { $0.lastPathComponent == "audio.m4a" })
    }

    func testFileURLManifestWriteFailureLeavesSourceBeforeAnyMove() throws {
        let root = self.tempDirectory.appendingPathComponent("manifest-first", isDirectory: true)
        let fileSystem = FailingManifestWriteFileSystem()
        fileSystem.failManifestWrites = true
        let spool = TransferSpool(rootURL: root, fileSystem: fileSystem)
        let sourceURL = self.tempDirectory.appendingPathComponent("manifest-first-source.m4a", isDirectory: false)
        try Data("audio".utf8).write(to: sourceURL)
        let manifest = self.makeManifest(itemID: Self.uuid(307))

        XCTAssertThrowsError(try spool.stage(manifest: manifest, payloadFileURLs: ["audio": sourceURL]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        let stagedAudioURL = root
            .appendingPathComponent(TransferSpool.stagingDirectoryName, isDirectory: true)
            .appendingPathComponent(manifest.itemID.uuidString, isDirectory: true)
            .appendingPathComponent("audio.m4a", isDirectory: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedAudioURL.path))
    }

    func testInitPromotesCompleteStagingAndSalvagesIncompleteAndDuplicateStaging() throws {
        let root = self.tempDirectory.appendingPathComponent("staging-recovery", isDirectory: true)
        let seedSpool = TransferSpool(rootURL: root)
        let completeID = Self.uuid(301)
        _ = try seedSpool.stage(manifest: self.makeManifest(itemID: completeID), payloads: self.audioPayloads())

        let incompleteID = Self.uuid(302)
        let incomplete = try seedSpool.stage(manifest: self.makeManifest(itemID: incompleteID), payloads: self.audioPayloads())
        let incompletePart = try XCTUnwrap(incomplete.item.manifest.payloadParts.first)
        try FileManager.default.removeItem(at: try seedSpool.payloadURL(for: incompletePart, in: incomplete.item.directoryURL))

        let queuedDuplicateID = Self.uuid(303)
        _ = try seedSpool.commitStagedItem(itemID: seedSpool.stage(
            manifest: self.makeManifest(itemID: queuedDuplicateID),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        _ = try seedSpool.stage(manifest: self.makeManifest(itemID: queuedDuplicateID), payloads: self.audioPayloads())

        let attentionDuplicateID = Self.uuid(305)
        _ = try seedSpool.moveQueuedItemToAttention(
            try seedSpool.commitStagedItem(itemID: seedSpool.stage(
                manifest: self.makeManifest(itemID: attentionDuplicateID),
                payloads: self.audioPayloads()
            ).item.manifest.itemID),
            reason: "needs_attention",
            detail: "held",
            now: Self.baseDate
        )
        _ = try seedSpool.stage(manifest: self.makeManifest(itemID: attentionDuplicateID), payloads: self.audioPayloads())

        let snapshot = try TransferSpool(rootURL: root).initialize(now: Self.baseDate)

        XCTAssertTrue(snapshot.queued.contains { $0.manifest.itemID == completeID })
        XCTAssertEqual(snapshot.queued.filter { $0.manifest.itemID == queuedDuplicateID }.count, 1)
        XCTAssertEqual(snapshot.attention.filter { $0.manifest.itemID == attentionDuplicateID }.count, 1)
        XCTAssertEqual((snapshot.queued + snapshot.attention).filter { $0.manifest.itemID == queuedDuplicateID }.count, 1)
        XCTAssertEqual((snapshot.queued + snapshot.attention).filter { $0.manifest.itemID == attentionDuplicateID }.count, 1)
        XCTAssertTrue(self.pathExists(containing: incompleteID.uuidString, under: root.appendingPathComponent(TransferSpool.salvageDirectoryName)))
        XCTAssertTrue(self.pathExists(containing: queuedDuplicateID.uuidString, under: root.appendingPathComponent(TransferSpool.salvageDirectoryName)))
        XCTAssertTrue(self.pathExists(containing: attentionDuplicateID.uuidString, under: root.appendingPathComponent(TransferSpool.salvageDirectoryName)))
        XCTAssertTrue(snapshot.recoveryDiagnostics.contains { $0.detail == "incomplete_staging" })
        XCTAssertEqual(snapshot.recoveryDiagnostics.filter { $0.detail == "committed_twin_exists" }.count, 2)
    }

    func testStageCollisionSalvagesExistingStagingAndProceeds() throws {
        let root = self.tempDirectory.appendingPathComponent("stage-collision", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(306)
        let first = try spool.stage(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())
        let markerURL = first.item.directoryURL.appendingPathComponent("collision-marker", isDirectory: false)
        try Data("marker".utf8).write(to: markerURL)

        let second = try spool.stage(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())

        XCTAssertTrue(FileManager.default.fileExists(atPath: second.item.directoryURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
        XCTAssertTrue(self.pathExists(containing: itemID.uuidString, under: root.appendingPathComponent(TransferSpool.salvageDirectoryName)))
        XCTAssertTrue(self.pathExists(containing: "collision-marker", under: root.appendingPathComponent(TransferSpool.salvageDirectoryName)))
        XCTAssertEqual(second.recoveryDiagnostics.first?.detail, "staging_collision")
    }

    func testFileURLPartialMoveFailureLeavesStagingForRestartSalvage() throws {
        let root = self.tempDirectory.appendingPathComponent("partial-file-url", isDirectory: true)
        let fileSystem = FailingMoveTransferFileSystem(failingPartFilename: "location.jsonl")
        let spool = TransferSpool(rootURL: root, fileSystem: fileSystem)
        var manifest = self.makeManifest(itemID: Self.uuid(304))
        manifest.payloadParts.append(TransferPayloadPartDescriptor(
            partID: "location",
            kind: .location,
            relativePath: "location.jsonl",
            filename: "location.jsonl",
            contentType: "application/x-ndjson"
        ))
        let audioURL = self.tempDirectory.appendingPathComponent("partial-audio.m4a")
        let locationURL = self.tempDirectory.appendingPathComponent("partial-location.jsonl")
        try Data("audio".utf8).write(to: audioURL)
        try Data("{\"event\":\"loc\"}\n".utf8).write(to: locationURL)

        XCTAssertThrowsError(try spool.stage(manifest: manifest, payloadFileURLs: [
            "audio": audioURL,
            "location": locationURL,
        ])) { error in
            XCTAssertEqual(
                error as? TransferSpoolError,
                .partialFileMove(
                    itemID: manifest.itemID,
                    consumedPartIDs: ["audio"],
                    failedPartID: "location",
                    detail: "forced move failure"
                )
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: locationURL.path))
        let stagingItemURL = root
            .appendingPathComponent(TransferSpool.stagingDirectoryName, isDirectory: true)
            .appendingPathComponent(manifest.itemID.uuidString, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingItemURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root
            .appendingPathComponent(TransferSpool.stagingDirectoryName, isDirectory: true)
            .appendingPathComponent(manifest.itemID.uuidString, isDirectory: true)
            .appendingPathComponent("audio.m4a").path))

        let snapshot = try TransferSpool(rootURL: root).initialize(now: Self.baseDate)
        XCTAssertEqual(snapshot.queued.count, 0)
        XCTAssertTrue(self.pathExists(containing: manifest.itemID.uuidString, under: root.appendingPathComponent(TransferSpool.salvageDirectoryName)))
    }

    @MainActor
    func testFileURLPreConsumptionStageFailuresLeaveNoStagingAndAllowRetry() async throws {
        // (a) Missing source URL fails at byteCount before staging/<itemID> is created.
        do {
            let root = self.tempDirectory.appendingPathComponent("pre-consume-missing-source", isDirectory: true)
            let spool = TransferSpool(rootURL: root)
            let itemID = Self.uuid(305)
            let manifest = self.makeManifest(itemID: itemID)
            let missingURL = self.tempDirectory.appendingPathComponent("missing-audio.m4a")
            let stagingItemURL = root
                .appendingPathComponent(TransferSpool.stagingDirectoryName, isDirectory: true)
                .appendingPathComponent(itemID.uuidString, isDirectory: true)

            XCTAssertThrowsError(try spool.stage(manifest: manifest, payloadFileURLs: ["audio": missingURL]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagingItemURL.path))

            let retryAudioURL = self.tempDirectory.appendingPathComponent("retry-audio-a.m4a")
            try Data("audio-a".utf8).write(to: retryAudioURL)
            let harness = makeTransferCutoverHarness(
                rootURL: root,
                sessionConfiguration: makeTransferTestURLSessionConfiguration(),
                endpointResolver: TransferCutoverEndpointResolver()
            )
            let outcome = try await harness.engine.enqueueIfAbsent(
                manifest: manifest,
                payloadFileURLs: ["audio": retryAudioURL]
            )
            XCTAssertEqual(outcome, .enqueued)
        }

        // (b) writeManifestAtomically failure removes unpopulated staging/<itemID> and leaves source untouched.
        do {
            let root = self.tempDirectory.appendingPathComponent("pre-consume-manifest-write", isDirectory: true)
            let fileSystem = FailingManifestWriteFileSystem()
            fileSystem.failManifestWrites = true
            let itemID = Self.uuid(306)
            let manifest = self.makeManifest(itemID: itemID)
            let audioURL = self.tempDirectory.appendingPathComponent("retry-audio-b.m4a")
            try Data("audio-b".utf8).write(to: audioURL)
            let stagingItemURL = root
                .appendingPathComponent(TransferSpool.stagingDirectoryName, isDirectory: true)
                .appendingPathComponent(itemID.uuidString, isDirectory: true)

            let harness = makeTransferCutoverHarness(
                rootURL: root,
                fileSystem: fileSystem,
                sessionConfiguration: makeTransferTestURLSessionConfiguration(),
                endpointResolver: TransferCutoverEndpointResolver()
            )
            do {
                _ = try await harness.engine.enqueueIfAbsent(
                    manifest: manifest,
                    payloadFileURLs: ["audio": audioURL]
                )
                XCTFail("Expected manifest write failure")
            } catch {
                // Expected failure on first attempt.
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagingItemURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))

            let outcome = try await harness.engine.enqueueIfAbsent(
                manifest: manifest,
                payloadFileURLs: ["audio": audioURL]
            )
            XCTAssertEqual(outcome, .enqueued)
        }

        // (c) First-part moveItem failure (consumedPartIDs.isEmpty) removes staging/<itemID> and allows retry.
        do {
            let root = self.tempDirectory.appendingPathComponent("pre-consume-first-move", isDirectory: true)
            let failingFS = FailingMoveTransferFileSystem(failingPartFilename: "audio.m4a")
            let spool = TransferSpool(rootURL: root, fileSystem: failingFS)
            let itemID = Self.uuid(307)
            var manifest = self.makeManifest(itemID: itemID)
            manifest.payloadParts.append(TransferPayloadPartDescriptor(
                partID: "location",
                kind: .location,
                relativePath: "location.jsonl",
                filename: "location.jsonl",
                contentType: "application/x-ndjson"
            ))
            let audioURL = self.tempDirectory.appendingPathComponent("first-move-audio.m4a")
            let locationURL = self.tempDirectory.appendingPathComponent("first-move-location.jsonl")
            try Data("audio-c".utf8).write(to: audioURL)
            try Data("{\"event\":\"loc\"}\n".utf8).write(to: locationURL)
            let stagingItemURL = root
                .appendingPathComponent(TransferSpool.stagingDirectoryName, isDirectory: true)
                .appendingPathComponent(itemID.uuidString, isDirectory: true)

            XCTAssertThrowsError(try spool.stage(manifest: manifest, payloadFileURLs: [
                "audio": audioURL,
                "location": locationURL,
            ])) { error in
                XCTAssertEqual(
                    error as? TransferSpoolError,
                    .partialFileMove(
                        itemID: itemID,
                        consumedPartIDs: [],
                        failedPartID: "audio",
                        detail: "forced move failure"
                    )
                )
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagingItemURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: locationURL.path))

            let harness = makeTransferCutoverHarness(
                rootURL: root,
                sessionConfiguration: makeTransferTestURLSessionConfiguration(),
                endpointResolver: TransferCutoverEndpointResolver()
            )
            let outcome = try await harness.engine.enqueueIfAbsent(
                manifest: manifest,
                payloadFileURLs: [
                    "audio": audioURL,
                    "location": locationURL,
                ]
            )
            XCTAssertEqual(outcome, .enqueued)
        }
    }

    @MainActor
    func testFileURLPostConsumptionFailureKeepsStagingAndBlocksImmediateEnqueueIfAbsent() async throws {
        let root = self.tempDirectory.appendingPathComponent("post-consume-staging-only", isDirectory: true)
        let failingFS = FailingMoveTransferFileSystem(failingPartFilename: "location.jsonl")
        let spool = TransferSpool(rootURL: root, fileSystem: failingFS)
        let itemID = Self.uuid(308)
        var manifest = self.makeManifest(itemID: itemID)
        manifest.payloadParts.append(TransferPayloadPartDescriptor(
            partID: "location",
            kind: .location,
            relativePath: "location.jsonl",
            filename: "location.jsonl",
            contentType: "application/x-ndjson"
        ))
        let audioURL = self.tempDirectory.appendingPathComponent("post-consume-audio.m4a")
        let locationURL = self.tempDirectory.appendingPathComponent("post-consume-location.jsonl")
        try Data("audio-d".utf8).write(to: audioURL)
        try Data("{\"event\":\"loc\"}\n".utf8).write(to: locationURL)

        XCTAssertThrowsError(try spool.stage(manifest: manifest, payloadFileURLs: [
            "audio": audioURL,
            "location": locationURL,
        ])) { error in
            XCTAssertEqual(
                error as? TransferSpoolError,
                .partialFileMove(
                    itemID: itemID,
                    consumedPartIDs: ["audio"],
                    failedPartID: "location",
                    detail: "forced move failure"
                )
            )
        }
        let stagingItemURL = root
            .appendingPathComponent(TransferSpool.stagingDirectoryName, isDirectory: true)
            .appendingPathComponent(itemID.uuidString, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingItemURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingItemURL.appendingPathComponent("audio.m4a").path))

        let retryAudioURL = self.tempDirectory.appendingPathComponent("post-consume-audio-retry.m4a")
        try Data("audio-d".utf8).write(to: retryAudioURL)
        let harness = makeTransferCutoverHarness(
            rootURL: root,
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: TransferCutoverEndpointResolver()
        )
        do {
            _ = try await harness.engine.enqueueIfAbsent(
                manifest: manifest,
                payloadFileURLs: [
                    "audio": retryAudioURL,
                    "location": locationURL,
                ]
            )
            XCTFail("Expected unverifiedOwnership(.stagingOnly)")
        } catch let error as TransferEnqueueIfAbsentError {
            XCTAssertEqual(error, .unverifiedOwnership(.stagingOnly))
        }
    }

    func testPerSourceCountersUpdateAndRebuildFromDiskSnapshot() async throws {
        let root = self.tempDirectory.appendingPathComponent("source-counters", isDirectory: true)
        let alphaID = Self.uuid(310)
        let betaID = Self.uuid(311)
        let deliveredID = Self.uuid(312)
        let droppedID = Self.uuid(313)
        TransferURLProtocol.handler = { request, body in
            if Self.boundaryItemID(from: request) == betaID {
                return (Self.response(for: request, statusCode: 404), Data("missing".utf8))
            }
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let resolverA = PathEndpointResolver(availablePaths: ["/attention", "/delivered"])
        let engineA = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolverA)
        try await engineA.start()

        var alphaManifest = self.makeManifest(itemID: alphaID, source: "alpha")
        alphaManifest.endpoint = TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/queued")
        _ = try await engineA.enqueue(manifest: alphaManifest, payloads: self.audioPayloads())
        var betaManifest = self.makeManifest(itemID: betaID, source: "beta")
        betaManifest.endpoint = TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/attention")
        _ = try await engineA.enqueue(manifest: betaManifest, payloads: self.audioPayloads())
        var deliveredManifest = self.makeManifest(itemID: deliveredID, source: "delivered")
        deliveredManifest.endpoint = TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/delivered")
        _ = try await engineA.enqueue(manifest: deliveredManifest, payloads: self.audioPayloads())
        var droppedManifest = self.makeManifest(itemID: droppedID, source: "dropped")
        droppedManifest.endpoint = TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/queued")
        _ = try await engineA.enqueue(manifest: droppedManifest, payloads: self.audioPayloads())
        await engineA.drop(itemID: droppedID)

        try await self.waitFor("engine A source states") {
            let snapshot = await engineA.snapshot()
            return snapshot.sources["alpha"]?.queuedCount == 1
                && snapshot.sources["beta"]?.attentionCount == 1
                && snapshot.sources["delivered"]?.deliveredCount == 1
                && snapshot.sources["dropped"]?.droppedCount == 1
        }
        await engineA.pause()

        let engineB = self.makeEngine(
            spool: TransferSpool(rootURL: root),
            resolver: TransferEndpointResolverStub(.unavailable("held"))
        )
        try await engineB.start()
        let snapshot = await engineB.snapshot()

        XCTAssertEqual(snapshot.counters.queuedCount, 1)
        XCTAssertEqual(snapshot.counters.attentionCount, 1)
        XCTAssertEqual(snapshot.counters.deliveredCount, 0)
        XCTAssertEqual(snapshot.counters.droppedCount, 0)
        XCTAssertEqual(snapshot.sources["alpha"]?.queuedCount, 1)
        XCTAssertEqual(snapshot.sources["beta"]?.attentionCount, 1)
        XCTAssertNil(snapshot.sources["delivered"])
        XCTAssertNil(snapshot.sources["dropped"])
        XCTAssertTrue(snapshot.sources.values.allSatisfy { $0.lastDeliveredAt == nil })
        XCTAssertTrue(snapshot.sources.values.allSatisfy { $0.recentErrorCount == 0 })
    }

    func testItemSnapshotsReflectQueuedInFlightAttentionAndAttempts() async throws {
        let root = self.tempDirectory.appendingPathComponent("item-snapshots", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let attentionID = Self.uuid(320)
        _ = try spool.moveQueuedItemToAttention(
            try spool.commitStagedItem(itemID: spool.stage(
                manifest: self.makeManifest(itemID: attentionID, source: "beta"),
                payloads: self.audioPayloads()
            ).item.manifest.itemID),
            reason: "needs_attention",
            detail: "held",
            now: Self.baseDate
        )
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let engine = self.makeEngine(spool: spool)
        try await engine.start()
        let queuedID = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(321), source: "alpha"), payloads: self.audioPayloads())

        // Its request has to have arrived, or the next test counts it as one of its own.
        try await self.waitFor("in-flight snapshot") {
            (await engine.snapshot()).counters.inFlightCount == 1 && !TransferURLProtocol.requests.isEmpty
        }

        let attentionSnapshot = await engine.itemSnapshot(itemID: attentionID)
        XCTAssertEqual(attentionSnapshot?.state, .attention)
        let queuedSnapshotValue = await engine.itemSnapshot(itemID: queuedID)
        let queuedSnapshot = try XCTUnwrap(queuedSnapshotValue)
        XCTAssertEqual(queuedSnapshot.state, .dispatching)
        XCTAssertEqual(queuedSnapshot.attempts, 1)
        let alphaSnapshots = await engine.itemSnapshots(sourceKey: "alpha")
        XCTAssertEqual(alphaSnapshots.map(\.itemID), [queuedID])
    }

    func testPayloadFileURLReturnsLiveDeclaredFileOnlyWhileCommitted() async throws {
        let resolver = TransferEndpointResolverStub(.unavailable("waiting"))
        let engine = self.makeEngine(resolver: resolver)
        try await engine.start()
        let itemID = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(323)),
            payloads: self.audioPayloads()
        )

        let audioURLValue = await engine.payloadFileURL(itemID: itemID, partID: "audio")
        let audioURL = try XCTUnwrap(audioURLValue)
        XCTAssertEqual(try Data(contentsOf: audioURL), Data("audio".utf8))
        let unknownURL = await engine.payloadFileURL(itemID: Self.uuid(324), partID: "audio")
        XCTAssertNil(unknownURL)
        let undeclaredURL = await engine.payloadFileURL(itemID: itemID, partID: "location")
        XCTAssertNil(undeclaredURL)

        TransferURLProtocol.handler = { request, body in (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))) }
        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("payload file removed after delivery") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }

        let deliveredURL = await engine.payloadFileURL(itemID: itemID, partID: "audio")
        XCTAssertNil(deliveredURL)
    }

    func testItemSnapshotMidBackoffShowsAttemptsAndNextAttemptAt() async throws {
        let clock = FakeTransferClock(wall: Self.baseDate)
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 503), Data())
        }
        let engine = self.makeEngine(
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [60], maxDelay: 300, jitterSalt: 1)),
            diagnosticsSink: { event in events.withLock { $0.append(event) } },
            bodyBuilder: { _, _ in .inMemory(Data("body".utf8)) }
        )
        try await engine.start()
        let itemID = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(322)), payloads: self.audioPayloads())

        try await self.waitFor("retrying item snapshot") {
            events.withLock { values in values.contains { $0.itemID == itemID && $0.outcome == .retrying } }
        }
        let snapshotValue = await engine.itemSnapshot(itemID: itemID)
        let snapshot = try XCTUnwrap(snapshotValue)
        XCTAssertGreaterThanOrEqual(snapshot.attempts, 1)
        XCTAssertNotNil(snapshot.nextAttemptAt)
        XCTAssertEqual(snapshot.state, .queued)
    }

    func testThroughputWindowAggregatesPerSourceAndDecaysAfterWindow() async throws {
        let clock = FakeTransferClock(wall: Self.baseDate)
        TransferURLProtocol.handler = { request, body in (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))) }
        let engine = self.makeEngine(clock: clock)
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(330), source: "alpha"), payloads: self.audioPayloads())
        try await self.waitFor("throughput delivery") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }
        var snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.aggregateBytesPerSecond, Double(Data("audio".utf8).count) / 15.0)
        XCTAssertEqual(snapshot.sources["alpha"]?.bytesPerSecond, Double(Data("audio".utf8).count) / 15.0)

        clock.advanceWall(by: 16)
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.aggregateBytesPerSecond, 0)
        XCTAssertEqual(snapshot.sources["alpha"]?.bytesPerSecond, 0)
    }

    func testRetryAttentionItemIDMovesOnlyRequestedItem() async throws {
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("retry-item", isDirectory: true))
        let alphaID = Self.uuid(340)
        _ = try spool.moveQueuedItemToAttention(
            try spool.commitStagedItem(itemID: spool.stage(
                manifest: self.makeManifest(itemID: alphaID, source: "alpha"),
                payloads: self.audioPayloads()
            ).item.manifest.itemID),
            reason: "needs_attention",
            detail: "held",
            now: Self.baseDate
        )
        _ = try spool.moveQueuedItemToAttention(
            try spool.commitStagedItem(itemID: spool.stage(
                manifest: self.makeManifest(itemID: Self.uuid(341), source: "beta"),
                payloads: self.audioPayloads()
            ).item.manifest.itemID),
            reason: "needs_attention",
            detail: "held",
            now: Self.baseDate
        )
        let engine = self.makeEngine(spool: spool, resolver: TransferEndpointResolverStub(.unavailable("held")))
        try await engine.start()

        try await engine.retryAttention(itemID: alphaID)

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 1)
        XCTAssertEqual(snapshot.counters.attentionCount, 1)
        let itemSnapshot = await engine.itemSnapshot(itemID: alphaID)
        XCTAssertEqual(itemSnapshot?.attempts, 0)
    }

    func testDeliveredHookSurvivesRelaunchFromDiskState() async throws {
        let root = self.tempDirectory.appendingPathComponent("hook-relaunch", isDirectory: true)
        let resolverA = TransferEndpointResolverStub(.unavailable("held"))
        let engineA = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolverA)
        try await engineA.start()
        let itemID = try await engineA.enqueue(manifest: self.makeManifest(itemID: Self.uuid(350), source: "alpha"), payloads: self.audioPayloads())
        try await self.waitFor("engine A held") {
            resolverA.resolveCount > 0
        }
        await engineA.pause()

        TransferURLProtocol.handler = { request, body in (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))) }
        let delivered = OSAllocatedUnfairLock<[TransferManifest]>(initialState: [])
        let engineB = self.makeEngine(spool: TransferSpool(rootURL: root))
        await engineB.registerDeliveredHook(sourceKey: "alpha") { manifest, _ in
            delivered.withLock { $0.append(manifest) }
        }
        try await engineB.start()

        try await self.waitFor("hook after relaunch") {
            delivered.withLock { !$0.isEmpty }
        }
        XCTAssertEqual(delivered.withLock { $0.first?.observerIngest?.sessionID }, itemID)
    }

    func testDeliveredHookFiresOncePerDeliveryWithDeliveredManifest() async throws {
        TransferURLProtocol.handler = { request, body in (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))) }
        let delivered = OSAllocatedUnfairLock<[TransferManifest]>(initialState: [])
        let itemID = Self.uuid(351)
        let engine = self.makeEngine()
        await engine.registerDeliveredHook(sourceKey: "alpha") { manifest, _ in
            delivered.withLock { $0.append(manifest) }
        }
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID, source: "alpha"), payloads: self.audioPayloads())
        try await self.waitFor("one delivered hook") {
            delivered.withLock { $0.count == 1 }
        }

        let received = try XCTUnwrap(delivered.withLock { $0.first })
        XCTAssertEqual(delivered.withLock { $0.count }, 1)
        XCTAssertEqual(received.itemID, itemID)
        XCTAssertEqual(received.observerIngest?.sessionID, itemID)
    }

    func testDeliveredHookFiresForAllTerminalSuccessKinds() async throws {
        let deliveredID = Self.uuid(352)
        let alreadyID = Self.uuid(353)
        let completeID = Self.uuid(354)
        TransferURLProtocol.handler = { request, body in
            if request.url?.path == "/imports/start" {
                return (
                    Self.response(for: request, statusCode: 400),
                    Data(#"{"reason_code":"invalid_operation_for_state","kind":"already_imported"}"#.utf8)
                )
            }
            guard let itemID = Self.boundaryItemID(from: request) else {
                return (Self.response(for: request, statusCode: 500), Data())
            }
            if itemID == alreadyID {
                return (
                    Self.response(for: request, statusCode: 200),
                    transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"), status: "duplicate")
                )
            }
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"), status: "ok"))
        }
        let delivered = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        let engine = self.makeEngine(bodyBuilder: DefaultTransferBodyBuilder.build)
        await engine.registerDeliveredHook(sourceKey: "alpha") { manifest, _ in
            delivered.withLock { $0.append(manifest.itemID) }
        }
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: deliveredID, source: "alpha"), payloads: self.audioPayloads())
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: alreadyID, source: "alpha"), payloads: self.audioPayloads())
        var completeManifest = self.makeManifest(itemID: completeID, source: "alpha")
        completeManifest.endpoint = TransferEndpointDescriptor(
            destinationKind: .saveThenStart,
            path: "/imports/save",
            startPath: "/imports/start"
        )
        completeManifest.saveThenStart = TransferSaveThenStartState(
            phase: .startPending,
            savedPath: "/imports/item",
            savedTimestamp: "20260420_120000",
            recommendedAction: "start"
        )
        _ = try await engine.enqueue(manifest: completeManifest, payloads: self.audioPayloads())

        try await self.waitFor("three terminal success hooks") {
            delivered.withLock { $0.count == 3 }
        }
        XCTAssertEqual(Set(delivered.withLock { $0 }), Set([deliveredID, alreadyID, completeID]))
    }

    func testThrowingDeliveredHookLeavesEngineStateAndCountersUntouched() async throws {
        TransferURLProtocol.handler = { request, body in (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))) }
        let events = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
        let itemID = Self.uuid(355)
        let engine = self.makeEngine(
            diagnosticsSink: { event in events.withLock { $0.append(event) } }
        )
        await engine.registerDeliveredHook(sourceKey: "alpha") { _, _ in
            throw DeliveredHookTestError.failed
        }
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID, source: "alpha"), payloads: self.audioPayloads())
        try await self.waitFor("throwing hook diagnostic") {
            events.withLock { values in
                values.contains { $0.itemID == itemID && $0.outcome == .hookFailed }
            }
        }

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.deliveredCount, 1)
        XCTAssertEqual(snapshot.counters.queuedCount, 0)
        XCTAssertEqual(snapshot.counters.inFlightCount, 0)
        XCTAssertEqual(snapshot.sources["alpha"]?.deliveredCount, 1)
        XCTAssertEqual(snapshot.sources["alpha"]?.queuedCount, 0)
        XCTAssertEqual(snapshot.sources["alpha"]?.inFlightCount, 0)
    }

    func testNoDeliveredHookFiresForDroppedOrAttentionItems() async throws {
        let root = self.tempDirectory.appendingPathComponent("hook-no-fire", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let droppedID = Self.uuid(356)
        _ = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(itemID: droppedID, source: "alpha"),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        let attentionID = Self.uuid(357)
        let attentionItem = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(itemID: attentionID, source: "alpha"),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        let audioPart = try XCTUnwrap(attentionItem.manifest.payloadParts.first)
        try FileManager.default.removeItem(at: try spool.payloadURL(for: audioPart, in: attentionItem.directoryURL))

        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let hookCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolver)
        await engine.registerDeliveredHook(sourceKey: "alpha") { _, _ in
            hookCount.withLock { $0 += 1 }
        }
        try await engine.start()
        try await self.waitFor("dropped item held") {
            resolver.resolveCount > 0
        }
        await engine.drop(itemID: droppedID)
        try await self.waitFor("drop and attention settle") {
            let snapshot = await engine.snapshot()
            return snapshot.counters.droppedCount == 1 && snapshot.counters.attentionCount == 1
        }

        XCTAssertEqual(hookCount.withLock { $0 }, 0)
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
    }

    func testDeliverySucceedsForSourceWithNoRegisteredHook() async throws {
        TransferURLProtocol.handler = { request, body in (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))) }
        let engine = self.makeEngine()
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(358), source: "alpha"), payloads: self.audioPayloads())
        try await self.waitFor("delivery without hook") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.queuedCount, 0)
        XCTAssertEqual(snapshot.sources["alpha"]?.deliveredCount, 1)
    }

    func testDeliveredHooksAreDetachedFromDeliveryDrain() async throws {
        TransferURLProtocol.handler = { request, body in (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))) }
        let gate = HookGate()
        let delivered = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        let firstID = Self.uuid(360)
        let secondID = Self.uuid(361)
        let engine = self.makeEngine()
        await engine.registerDeliveredHook(sourceKey: "alpha") { manifest, _ in
            if manifest.itemID == firstID {
                await gate.wait()
            }
            delivered.withLock { $0.append(manifest.itemID) }
        }
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: firstID, source: "alpha"), payloads: self.audioPayloads())
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: secondID, source: "alpha"), payloads: self.audioPayloads())
        try await self.waitFor("two deliveries before first hook resumes") {
            (await engine.snapshot()).counters.deliveredCount == 2
        }
        try await self.waitFor("first hook waiting") {
            await gate.isWaiting
        }
        XCTAssertFalse(delivered.withLock { $0.contains(firstID) })
        await gate.resume()
        try await self.waitFor("first hook resumes") {
            delivered.withLock { $0.contains(firstID) && $0.contains(secondID) }
        }
    }

    func testStageThrowsForAnyDeclaredMissingPayload() throws {
        var dataManifest = self.makeManifest(itemID: Self.uuid(370))
        dataManifest.payloadParts.append(TransferPayloadPartDescriptor(
            partID: "location",
            kind: .location,
            relativePath: "location.jsonl",
            filename: "location.jsonl",
            contentType: "application/x-ndjson",
            requiredForDispatch: false
        ))
        let dataRoot = self.tempDirectory.appendingPathComponent("strict-stage-data", isDirectory: true)
        let dataSpool = TransferSpool(rootURL: dataRoot)
        XCTAssertThrowsError(try dataSpool.stage(manifest: dataManifest, payloads: self.audioPayloads())) { error in
            XCTAssertEqual(error as? TransferManifestError, .missingPayload("location"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dataRoot
            .appendingPathComponent(TransferSpool.queuedDirectoryName, isDirectory: true)
            .appendingPathComponent(dataManifest.itemID.uuidString, isDirectory: true)
            .path))

        var fileManifest = self.makeManifest(itemID: Self.uuid(371))
        fileManifest.payloadParts.append(TransferPayloadPartDescriptor(
            partID: "location",
            kind: .location,
            relativePath: "location.jsonl",
            filename: "location.jsonl",
            contentType: "application/x-ndjson",
            requiredForDispatch: false
        ))
        let fileRoot = self.tempDirectory.appendingPathComponent("strict-stage-file", isDirectory: true)
        let fileSpool = TransferSpool(rootURL: fileRoot)
        let audioURL = self.tempDirectory.appendingPathComponent("strict-stage-audio.m4a")
        try Data("audio".utf8).write(to: audioURL)
        XCTAssertThrowsError(try fileSpool.stage(manifest: fileManifest, payloadFileURLs: ["audio": audioURL])) { error in
            XCTAssertEqual(error as? TransferManifestError, .missingPayload("location"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileRoot
            .appendingPathComponent(TransferSpool.queuedDirectoryName, isDirectory: true)
            .appendingPathComponent(fileManifest.itemID.uuidString, isDirectory: true)
            .path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testCommittedItemPayloadPresenceValidationNamesMissingRequiredPayload() throws {
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("payload-validation", isDirectory: true))
        let committed = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(itemID: Self.uuid(372)),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        XCTAssertNil(spool.validatePayloads(for: committed))

        let audioPart = try XCTUnwrap(committed.manifest.payloadParts.first)
        try FileManager.default.removeItem(at: try spool.payloadURL(for: audioPart, in: committed.directoryURL))
        XCTAssertEqual(spool.validatePayloads(for: committed), "audio.m4a")
    }

    @MainActor
    func testLinkedDeviceIngestAndReconciliationSetNoAuthorization() async throws {
        TransferURLProtocol.handler = { request, body in
            if request.httpMethod == "GET" {
                return (
                    Self.response(for: request, statusCode: 200),
                    Data(#"{"protocol_version":3,"total":0,"items":[]}"#.utf8)
                )
            }
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransferURLProtocol.self]
        let transport = TransferTransport(sessionConfiguration: configuration)
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("auth", isDirectory: true)),
            transport: transport,
            endpointResolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))),
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [0], maxDelay: 300))
        )
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(380)), payloads: self.audioPayloads())

        try await self.waitFor("ingest request") {
            TransferURLProtocol.requests.count == 1
        }
        let readConfiguration = URLSessionConfiguration.ephemeral
        readConfiguration.protocolClasses = [TransferURLProtocol.self]
        let readClient = LinkedDeviceIngestClient(session: URLSession(configuration: readConfiguration))
        let readResult = await readClient.fetchSegments(
            localPort: 7071,
            source: ObserverAudioTransferSource.mobileSegment,
            day: "20260420"
        )
        XCTAssertEqual(readResult, .success(LinkedDeviceIngestSegmentsResponse(protocolVersion: 3, total: 0, items: [])))
        XCTAssertTrue(TransferURLProtocol.requests.allSatisfy {
            $0.value(forHTTPHeaderField: "Authorization") == nil
                && $0.value(forHTTPHeaderField: ObserverServerURL.protocolVersionHeaderName) == "3"
        })
    }

    func testKickCoalescesIdleDrainPassesAndPreservesRetryDeadline() async throws {
        TransferURLProtocol.handler = { request, _ in TransferURLProtocol.hold(request) }
        let root = self.tempDirectory.appendingPathComponent("kick", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        _ = try spool.commitStagedItem(itemID: spool.stage(
            manifest: self.makeManifest(itemID: Self.uuid(390)),
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        let resolver = BlockedUnavailableResolver()
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolver)
        try await engine.start()
        try await self.waitFor("initial held pass") {
            await resolver.resolveCount > 0
        }
        await resolver.resetResolveCount()
        await resolver.setBlocked(true)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    await engine.kick()
                }
            }
            await group.waitForAll()
        }
        try await self.waitFor("blocked kick pass") {
            await resolver.resolveCount > 0
        }
        await resolver.setBlocked(false)
        try await Task.sleep(for: .milliseconds(200))

        let resolveCount = await resolver.resolveCount
        XCTAssertLessThanOrEqual(resolveCount, 2)
        // Engines outlive the test that made them, so `requests` is not exclusively ours.
        // Scope the no-dispatch assertion to this engine's only item.
        let dispatched = TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:))
        XCTAssertFalse(dispatched.contains(Self.uuid(390)))
    }

    func testByteCountPopulatedForDataAndFileURLAndBackfilledWithoutEnumeration() async throws {
        let dataSpool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("byte-data", isDirectory: true))
        let dataStaged = try dataSpool.stage(manifest: self.makeManifest(itemID: Self.uuid(400)), payloads: self.audioPayloads())
        XCTAssertEqual(dataStaged.item.manifest.payloadParts.first?.byteCount, Data("audio".utf8).count)

        let fileRoot = self.tempDirectory.appendingPathComponent("byte-file", isDirectory: true)
        let fileSpool = TransferSpool(rootURL: fileRoot)
        let sourceURL = self.tempDirectory.appendingPathComponent("byte-audio.m4a")
        try Data("legacy-audio".utf8).write(to: sourceURL)
        let fileStaged = try fileSpool.stage(
            manifest: self.makeManifest(itemID: Self.uuid(401)),
            payloadFileURLs: ["audio": sourceURL]
        )
        XCTAssertEqual(fileStaged.item.manifest.payloadParts.first?.byteCount, Data("legacy-audio".utf8).count)

        let fileSystem = CountingTransferFileSystem()
        let root = self.tempDirectory.appendingPathComponent("byte-legacy", isDirectory: true)
        let legacySpool = TransferSpool(rootURL: root, fileSystem: fileSystem)
        var legacyManifest = self.makeManifest(itemID: Self.uuid(402), source: "legacy")
        legacyManifest.payloadParts[0].byteCount = nil
        let committed = try legacySpool.commitStagedItem(itemID: legacySpool.stage(
            manifest: legacyManifest,
            payloads: self.audioPayloads()
        ).item.manifest.itemID)
        try legacySpool.writeManifestAtomically(legacyManifest.replacingDiskState(.queued), in: committed.directoryURL)

        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(
            spool: TransferSpool(rootURL: root, fileSystem: fileSystem),
            resolver: resolver
        )
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        try await engine.start()
        try await self.waitFor("legacy held") {
            resolver.resolveCount > 0
        }
        fileSystem.resetEnumerationCount()
        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("legacy delivered") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }

        let snapshot = await engine.snapshot()
        XCTAssertEqual(fileSystem.enumerationCount, 0)
        XCTAssertEqual(snapshot.sources["legacy"]?.bytesPerSecond, Double(Data("audio".utf8).count) / 15.0)
    }

    func testProjectYmlAutoIncludesTransferSourcesAndTests() throws {
        let projectURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("project.yml")
        let project = try String(contentsOf: projectURL)

        XCTAssertTrue(project.contains("solstone-swift:\n    type: application\n    platform: iOS\n    sources:\n      - path: Sources"))
        XCTAssertFalse(project.contains("excludes:\n          - SolstoneSPL"))
        XCTAssertTrue(project.contains("solstone-swiftTests:\n    type: bundle.unit-test\n    platform: iOS\n    sources:\n      - path: Tests"))
        XCTAssertFalse(project.contains("Sources/Transfer/"))
    }

    func testOldManifestJSONMissingRetryFieldsDecodesAsZeroAndNil() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(self.makeManifest(itemID: Self.uuid(700)))) as? [String: Any]
        )
        object.removeValue(forKey: "retryCount")
        object.removeValue(forKey: "lastRetriedAt")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(
            TransferManifest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertEqual(decoded.retryCount, 0)
        XCTAssertNil(decoded.lastRetriedAt)
    }

    func testRetryCountIncrementsOnManualRetryAndSurvivesRelaunch() async throws {
        let root = self.tempDirectory.appendingPathComponent("retry-history-relaunch", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(701)
        let clock = FakeTransferClock(wall: Self.baseDate)
        _ = try self.seedAttentionItem(spool: spool, itemID: itemID)
        let engineA = self.makeEngine(
            spool: TransferSpool(rootURL: root),
            clock: clock,
            resolver: TransferEndpointResolverStub(.unavailable("held"))
        )
        try await engineA.start()

        try await engineA.retryAttention(itemID: itemID)
        let retriedValue = await engineA.itemSnapshot(itemID: itemID)
        let retried = try XCTUnwrap(retriedValue)
        XCTAssertEqual(retried.manifest.retryCount, 1)
        XCTAssertEqual(retried.manifest.lastRetriedAt, Self.baseDate)
        XCTAssertEqual(retried.state, .queued)

        let engineB = self.makeEngine(
            spool: TransferSpool(rootURL: root),
            resolver: TransferEndpointResolverStub(.unavailable("held"))
        )
        try await engineB.start()
        let restoredValue = await engineB.itemSnapshot(itemID: itemID)
        let restored = try XCTUnwrap(restoredValue)
        XCTAssertEqual(restored.manifest.retryCount, 1)
        XCTAssertEqual(restored.manifest.lastRetriedAt, Self.baseDate)
    }

    func testMoveQueuedItemToAttentionPreservesRetryHistory() throws {
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("retry-preserve", isDirectory: true))
        let lastRetriedAt = Self.baseDate.addingTimeInterval(-30)
        let moved = try self.seedAttentionItem(
            spool: spool,
            itemID: Self.uuid(702),
            now: Self.baseDate,
            retryCount: 4,
            lastRetriedAt: lastRetriedAt
        )
        XCTAssertEqual(moved.manifest.retryCount, 4)
        XCTAssertEqual(moved.manifest.lastRetriedAt, lastRetriedAt)
        XCTAssertEqual(moved.manifest.attention?.movedAt, Self.baseDate)
    }

    func testAutoRetryIncrementsRetryCountAndDoesNotRetryUntilRearmed() async throws {
        let root = self.tempDirectory.appendingPathComponent("auto-retry-cycle", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(703)
        _ = try self.seedAttentionItem(spool: spool, itemID: itemID)
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(#"{"status":"failed","reason_code":"envelope_invalid"}"#.utf8))
        }
        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let clock = FakeTransferClock(wall: Self.baseDate)
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), clock: clock, resolver: resolver)
        try await engine.start()
        let initialSnapshot = await engine.snapshot()
        XCTAssertEqual(initialSnapshot.counters.attentionCount, 1)

        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("auto-retry failed back to attention") {
            guard let snapshot = await engine.itemSnapshot(itemID: itemID) else { return false }
            return snapshot.state == .attention && snapshot.manifest.retryCount == 1
        }
        let afterFirstValue = await engine.itemSnapshot(itemID: itemID)
        let afterFirst = try XCTUnwrap(afterFirstValue)
        XCTAssertEqual(afterFirst.manifest.retryCount, 1)
        XCTAssertEqual(afterFirst.manifest.lastRetriedAt, Self.baseDate)

        clock.advanceWall(by: 15)
        await engine.endpointAvailabilityChanged()
        try await Task.sleep(for: .milliseconds(80))
        let withoutRearmValue = await engine.itemSnapshot(itemID: itemID)
        let withoutRearm = try XCTUnwrap(withoutRearmValue)
        XCTAssertEqual(withoutRearm.state, .attention)
        XCTAssertEqual(withoutRearm.manifest.retryCount, 1)

        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("second connection auto-retry") {
            guard let snapshot = await engine.itemSnapshot(itemID: itemID) else { return false }
            return snapshot.state == .attention && snapshot.manifest.retryCount == 2
        }
        let afterSecondValue = await engine.itemSnapshot(itemID: itemID)
        let afterSecond = try XCTUnwrap(afterSecondValue)
        XCTAssertEqual(afterSecond.manifest.lastRetriedAt, Self.baseDate.addingTimeInterval(15))
    }

    func testAutoRetryFiresWhenArmedOnAvailableEndpoint() async throws {
        let root = self.tempDirectory.appendingPathComponent("auto-retry-fire", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(704)
        _ = try self.seedAttentionItem(spool: spool, itemID: itemID)
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolver)
        try await engine.start()

        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("armed auto-retry delivered") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }
        let deliveredSnapshot = await engine.snapshot()
        XCTAssertEqual(deliveredSnapshot.counters.attentionCount, 0)
        XCTAssertEqual(Self.boundaryItemID(from: try XCTUnwrap(TransferURLProtocol.requests.last)), itemID)
    }

    func testRejectedItemWaitsForQueueIdleBeforeAutoRetry() async throws {
        let root = self.tempDirectory.appendingPathComponent("auto-retry-idle-gate", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let attentionID = Self.uuid(705)
        let queuedID = Self.uuid(706)
        _ = try self.seedAttentionItem(spool: spool, itemID: attentionID)
        TransferURLProtocol.handler = { request, body in
            guard Self.boundaryItemID(from: request) == queuedID else {
                return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
            }
            return TransferURLProtocol.hold(request)
        }
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), maxConcurrent: 1)
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: queuedID, source: "alpha"),
            payloads: self.audioPayloads()
        )
        try await self.waitFor("queued item in flight") {
            (await engine.snapshot()).counters.inFlightCount == 1
        }
        let inFlightSnapshot = await engine.snapshot()
        XCTAssertEqual(inFlightSnapshot.counters.attentionCount, 1)

        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()
        try await Task.sleep(for: .milliseconds(80))
        let stillAttention = await engine.snapshot()
        XCTAssertEqual(stillAttention.counters.attentionCount, 1)
        XCTAssertFalse(TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:)).contains(attentionID))

        TransferURLProtocol.completeHeld(1)
        try await self.waitFor("attention retried after idle") {
            let requests = TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:))
            let snapshot = await engine.snapshot()
            return requests.contains(attentionID) && snapshot.counters.attentionCount == 0
        }
    }

    func testIdleThenArmRetriesOnSameDrain() async throws {
        let root = self.tempDirectory.appendingPathComponent("auto-retry-idle-then-arm", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(707)
        _ = try self.seedAttentionItem(spool: spool, itemID: itemID)
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root))
        try await engine.start()
        try await self.waitFor("idle with attention") {
            let snapshot = await engine.snapshot()
            return snapshot.counters.attentionCount == 1 && snapshot.counters.inFlightCount == 0
        }

        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("idle-then-arm delivered") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }
    }

    func testConsecutiveConnectedWithoutIdleConsumesArmOnce() async throws {
        let root = self.tempDirectory.appendingPathComponent("auto-retry-once-per-connection", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let attentionID = Self.uuid(708)
        let queuedID = Self.uuid(709)
        _ = try self.seedAttentionItem(spool: spool, itemID: attentionID)
        TransferURLProtocol.handler = { request, _ in
            if Self.boundaryItemID(from: request) == queuedID {
                return TransferURLProtocol.hold(request)
            }
            return (
                Self.response(for: request, statusCode: 200),
                Data(#"{"status":"failed","reason_code":"envelope_invalid"}"#.utf8)
            )
        }
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), maxConcurrent: 1)
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: queuedID, source: "alpha"),
            payloads: self.audioPayloads()
        )
        try await self.waitFor("queued held before double arm") {
            (await engine.snapshot()).counters.inFlightCount == 1
        }

        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()
        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()
        try await Task.sleep(for: .milliseconds(80))
        let doubleArmedSnapshot = await engine.snapshot()
        XCTAssertEqual(doubleArmedSnapshot.counters.attentionCount, 1)

        TransferURLProtocol.completeHeld(1, statusCode: 200, data: Data(#"{"status":"ok"}"#.utf8))
        try await self.waitFor("single auto-retry after idle") {
            guard let snapshot = await engine.itemSnapshot(itemID: attentionID) else { return false }
            return snapshot.state == .attention && snapshot.manifest.retryCount == 1
        }
        XCTAssertEqual(
            TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:)).filter { $0 == attentionID }.count,
            1
        )
    }

    func testEndpointAvailabilityChangedWithoutArmDoesNotRequeueAttention() async throws {
        let root = self.tempDirectory.appendingPathComponent("no-arm-no-retry", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        _ = try self.seedAttentionItem(spool: spool, itemID: Self.uuid(710))
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(#"{"status":"ok"}"#.utf8))
        }
        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolver)
        try await engine.start()
        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()
        try await Task.sleep(for: .milliseconds(80))
        let unarmedSnapshot = await engine.snapshot()
        XCTAssertEqual(unarmedSnapshot.counters.attentionCount, 1)
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
    }

    func testEmptyAttentionArmIsNoOp() async throws {
        let engine = self.makeEngine(resolver: TransferEndpointResolverStub(.unavailable("held")))
        try await engine.start()
        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
        XCTAssertEqual(snapshot.counters.queuedCount, 0)
    }

    func testSyncStateDetailUsesRepresentativeMovedAtRetryCountNotBucketMax() async throws {
        let root = self.tempDirectory.appendingPathComponent("sync-state-representative", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let olderID = Self.uuid(711)
        let newerID = Self.uuid(712)
        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: olderID,
            source: ObserverAudioTransferSource.watch,
            now: Self.baseDate,
            retryCount: 9,
            lastRetriedAt: Self.baseDate.addingTimeInterval(-120)
        )
        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: newerID,
            source: ObserverAudioTransferSource.watch,
            now: Self.baseDate.addingTimeInterval(60),
            retryCount: 1,
            lastRetriedAt: Self.baseDate.addingTimeInterval(-10)
        )
        let engine = self.makeEngine(
            spool: TransferSpool(rootURL: root),
            resolver: TransferEndpointResolverStub(.unavailable("held"))
        )
        try await engine.start()

        let detail = await SourceSyncStateDetail.build(from: engine, sourceKey: ObserverAudioTransferSource.watch)
        XCTAssertEqual(detail.attentionItemCount, 2)
        XCTAssertEqual(detail.mostRecentAttention?.movedAt, Self.baseDate.addingTimeInterval(60))
        XCTAssertEqual(detail.mostRecentAttentionRetryCount, 1)
        XCTAssertEqual(detail.mostRecentAttentionLastRetriedAt, Self.baseDate.addingTimeInterval(-10))
        XCTAssertNotEqual(detail.mostRecentAttentionRetryCount, 9)
    }

    func testStuckLineOmitsRetryClauseWhenCountIsZeroAndIncludesWhenPositive() {
        let info = TransferAttentionInfo(
            reason: "http_client_error",
            shortDetail: "reason_code=envelope_invalid",
            movedAt: Self.baseDate.addingTimeInterval(-42)
        )
        let omitted = sourceSyncStuckLine(
            name: "watch",
            info: info,
            retryCount: 0,
            lastRetriedAt: nil,
            attentionItemCount: 1,
            now: Self.baseDate
        )
        XCTAssertEqual(
            omitted,
            "  watch stuck: http_client_error, reason_code=envelope_invalid (42s ago, 1 item)"
        )
        XCTAssertFalse(omitted.contains("retried"))

        let included = sourceSyncStuckLine(
            name: "watch",
            info: info,
            retryCount: 2,
            lastRetriedAt: Self.baseDate.addingTimeInterval(-10),
            attentionItemCount: 2,
            now: Self.baseDate
        )
        XCTAssertEqual(
            included,
            "  watch stuck: http_client_error, reason_code=envelope_invalid (42s ago, 2 items), retried 2x, last retry 10s ago"
        )
    }

    func testObserverIngestMatchingReceiptDeletesSpoolAndCallsDeliveredHook() async throws {
        let root = self.tempDirectory.appendingPathComponent("matching-receipt", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(801)
        let payload = Data("abc".utf8)
        let expectedSha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

        let delivered = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        let engine = self.makeEngine(spool: spool)
        await engine.registerDeliveredHook(sourceKey: "alpha") { manifest, _ in
            delivered.withLock { $0.append(manifest.itemID) }
        }
        try await engine.start()

        TransferURLProtocol.handler = { request, _ in
            let receiptJSON = """
            {
                "status": "ok",
                "file_descriptors": [
                    {
                        "submitted": "audio.m4a",
                        "size": 3,
                        "sha256": "\(expectedSha256)",
                        "disposition": "written"
                    }
                ]
            }
            """
            return (Self.response(for: request, statusCode: 200), Data(receiptJSON.utf8))
        }

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: ["audio": payload])
        try await self.waitFor("delivered hook and spool deleted") {
            delivered.withLock { $0.contains(itemID) }
        }

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.deliveredCount, 1)
        let queuedDir = root.appendingPathComponent("queued/\(itemID.uuidString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queuedDir.path))

        // Uppercase SHA-256 must fail receipt match and move to attention
        let uppercaseID = Self.uuid(802)
        TransferURLProtocol.handler = { request, _ in
            let receiptJSON = """
            {
                "status": "ok",
                "file_descriptors": [
                    {
                        "submitted": "audio.m4a",
                        "size": 3,
                        "sha256": "\(expectedSha256.uppercased())",
                        "disposition": "written"
                    }
                ]
            }
            """
            return (Self.response(for: request, statusCode: 200), Data(receiptJSON.utf8))
        }
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: uppercaseID), payloads: ["audio": payload])
        try await self.waitFor("uppercase sha256 to attention") {
            guard let item = await engine.itemSnapshot(itemID: uppercaseID) else { return false }
            return item.state == .attention
        }
        let uppercaseSnapshotVal = await engine.itemSnapshot(itemID: uppercaseID)
        let uppercaseSnapshot = try XCTUnwrap(uppercaseSnapshotVal)
        XCTAssertEqual(uppercaseSnapshot.manifest.attention?.reason, "receipt_sha256")
        XCTAssertFalse(delivered.withLock { $0.contains(uppercaseID) })

        // Status "collision" with matching receipt deletes spool item and fires hook
        let collisionID = Self.uuid(803)
        TransferURLProtocol.handler = { request, _ in
            let receiptJSON = """
            {
                "status": "collision",
                "file_descriptors": [
                    {
                        "submitted": "audio.m4a",
                        "written": "stored.m4a",
                        "size": 3,
                        "sha256": "\(expectedSha256)",
                        "disposition": "written"
                    }
                ]
            }
            """
            return (Self.response(for: request, statusCode: 200), Data(receiptJSON.utf8))
        }
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: collisionID), payloads: ["audio": payload])
        try await self.waitFor("collision delivered hook and spool deleted") {
            delivered.withLock { $0.contains(collisionID) }
        }
        let collisionQueuedDir = root.appendingPathComponent("queued/\(collisionID.uuidString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: collisionQueuedDir.path))
    }

    func testObserverIngestReceiptMismatchMatrixMovesToAttention() async throws {
        struct MismatchCase: Sendable {
            var name: String
            var reason: String
            var responseData: @Sendable (String, Int, String) -> Data
            var corruptDisk: (@Sendable (URL, UUID) throws -> Void)?
        }

        let cases: [MismatchCase] = [
            MismatchCase(
                name: "receipt_sha256",
                reason: "receipt_sha256",
                responseData: { _, size, _ in
                    Data("""
                    {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":\(size),"sha256":"0000000000000000000000000000000000000000000000000000000000000000","disposition":"written"}]}
                    """.utf8)
                },
                corruptDisk: nil
            ),
            MismatchCase(
                name: "receipt_size",
                reason: "receipt_size",
                responseData: { _, _, sha256 in
                    Data("""
                    {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":9999,"sha256":"\(sha256)","disposition":"written"}]}
                    """.utf8)
                },
                corruptDisk: nil
            ),
            MismatchCase(
                name: "receipt_disposition_not_written",
                reason: "receipt_disposition",
                responseData: { _, size, sha256 in
                    Data("""
                    {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":\(size),"sha256":"\(sha256)","disposition":"received_not_written"}]}
                    """.utf8)
                },
                corruptDisk: nil
            ),
            MismatchCase(
                name: "receipt_disposition_unknown",
                reason: "receipt_disposition",
                responseData: { _, size, sha256 in
                    Data("""
                    {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":\(size),"sha256":"\(sha256)","disposition":"kept"}]}
                    """.utf8)
                },
                corruptDisk: nil
            ),
            MismatchCase(
                name: "receipt_missing_part",
                reason: "receipt_missing_part",
                responseData: { _, _, _ in
                    Data("""
                    {"status":"ok","file_descriptors":[]}
                    """.utf8)
                },
                corruptDisk: nil
            ),
            MismatchCase(
                name: "receipt_extra_part",
                reason: "receipt_extra_part",
                responseData: { _, size, sha256 in
                    Data("""
                    {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":\(size),"sha256":"\(sha256)","disposition":"written"},{"submitted":"extra.bin","size":1,"sha256":"a","disposition":"written"}]}
                    """.utf8)
                },
                corruptDisk: nil
            ),
            MismatchCase(
                name: "receipt_duplicate_part",
                reason: "receipt_duplicate_part",
                responseData: { _, size, sha256 in
                    Data("""
                    {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":\(size),"sha256":"\(sha256)","disposition":"written"},{"submitted":"audio.m4a","size":\(size),"sha256":"0000000000000000000000000000000000000000000000000000000000000000","disposition":"written"}]}
                    """.utf8)
                },
                corruptDisk: nil
            ),
            MismatchCase(
                name: "receipt_absent",
                reason: "receipt_absent",
                responseData: { _, _, _ in
                    Data("""
                    {"status":"ok"}
                    """.utf8)
                },
                corruptDisk: nil
            ),
            MismatchCase(
                name: "receipt_absent_wrong_type",
                reason: "receipt_absent",
                responseData: { _, _, _ in
                    Data("""
                    {"status":"ok","file_descriptors":"not_an_array"}
                    """.utf8)
                },
                corruptDisk: nil
            ),
            MismatchCase(
                name: "payload_unreadable",
                reason: "payload_unreadable",
                responseData: { _, size, sha256 in
                    Data("""
                    {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":\(size),"sha256":"\(sha256)","disposition":"written"}]}
                    """.utf8)
                },
                corruptDisk: { root, itemID in
                    let payloadURL = root
                        .appendingPathComponent("queued", isDirectory: true)
                        .appendingPathComponent(itemID.uuidString, isDirectory: true)
                        .appendingPathComponent("audio.m4a", isDirectory: false)
                    try? FileManager.default.removeItem(at: payloadURL)
                }
            ),
        ]

        var testIndex = 810
        for testCase in cases {
            testIndex += 1
            let itemID = Self.uuid(testIndex)
            let root = self.tempDirectory.appendingPathComponent("mismatch-\(testCase.name)", isDirectory: true)
            let spool = TransferSpool(rootURL: root)
            let payload = Data("audio-payload-\(testCase.name)".utf8)
            let realSha256 = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

            let delivered = OSAllocatedUnfairLock<[UUID]>(initialState: [])
            let diagnostics = OSAllocatedUnfairLock<[TransferDiagnosticEvent]>(initialState: [])
            let engine = self.makeEngine(
                spool: spool,
                diagnosticsSink: { event in diagnostics.withLock { $0.append(event) } }
            )
            await engine.registerDeliveredHook(sourceKey: "alpha") { manifest, _ in
                delivered.withLock { $0.append(manifest.itemID) }
            }
            try await engine.start()

            let corrupt = testCase.corruptDisk
            let responseData = testCase.responseData
            TransferURLProtocol.handler = { request, _ in
                if let corrupt {
                    try corrupt(root, itemID)
                }
                let data = responseData("audio.m4a", payload.count, realSha256)
                return (Self.response(for: request, statusCode: 200), data)
            }

            _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: ["audio": payload])
            try await self.waitFor("\(testCase.name) moved to attention") {
                guard let item = await engine.itemSnapshot(itemID: itemID) else { return false }
                return item.state == .attention
            }

            let snapshot = await engine.snapshot()
            XCTAssertEqual(snapshot.counters.deliveredCount, 0, "\(testCase.name) deliveredCount")
            XCTAssertEqual(snapshot.sources["alpha"]?.deliveredCount ?? 0, 0, "\(testCase.name) per-source deliveredCount")
            XCTAssertFalse(delivered.withLock { $0.contains(itemID) }, "\(testCase.name) delivered hook called")
            XCTAssertFalse(diagnostics.withLock { $0.contains { $0.itemID == itemID && $0.outcome == .delivered } }, "\(testCase.name) diagnostic delivered")
            let itemSnapshotValue = await engine.itemSnapshot(itemID: itemID)
            let itemSnapshot = try XCTUnwrap(itemSnapshotValue)
            XCTAssertEqual(itemSnapshot.manifest.attention?.reason, testCase.reason, "\(testCase.name) attention reason")

            await engine.pause()

            // Verify attention state is preserved across new engine start
            let newEngine = self.makeEngine(
                spool: TransferSpool(rootURL: root),
                resolver: TransferEndpointResolverStub(.unavailable("held"))
            )
            try await newEngine.start()
            let rawSnapshot = await newEngine.itemSnapshot(itemID: itemID)
            let newSnapshot = try XCTUnwrap(rawSnapshot)
            XCTAssertEqual(newSnapshot.state, .attention, "\(testCase.name) new engine state")
            XCTAssertEqual(newSnapshot.manifest.attention?.reason, testCase.reason, "\(testCase.name) new engine attention reason")
        }
    }

    func testAttentionAutoRetryHonors24HourBoundOnReceiptTokens() async throws {
        let root = self.tempDirectory.appendingPathComponent("24h-retry-bound", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let clock = FakeTransferClock(wall: Self.baseDate)

        let recentItemID = Self.uuid(830)
        let agedItemID = Self.uuid(831)
        let nilRetryItemID = Self.uuid(832)

        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: recentItemID,
            createdAt: Self.baseDate,
            now: Self.baseDate,
            retryCount: 1,
            lastRetriedAt: Self.baseDate.addingTimeInterval(-3600) // 1 hour ago
        )
        // Set attention reason to receipt_sha256
        let recentStored = try spool.initialize(now: Self.baseDate).attention.first { $0.manifest.itemID == recentItemID }!
        _ = try spool.moveQueuedItemToAttention(
            spool.moveAttentionItemToQueued(recentStored, now: Self.baseDate),
            reason: "receipt_sha256",
            detail: "mismatch",
            now: Self.baseDate
        )
        // Reset lastRetriedAt on recent item to 1 hour ago
        var recentManifest = try spool.readManifest(in: root.appendingPathComponent("attention/\(recentItemID.uuidString)"))
        recentManifest.lastRetriedAt = Self.baseDate.addingTimeInterval(-3600)
        recentManifest.retryCount = 1
        try spool.writeManifestAtomically(recentManifest, in: root.appendingPathComponent("attention/\(recentItemID.uuidString)"))

        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: agedItemID,
            createdAt: Self.baseDate,
            now: Self.baseDate,
            retryCount: 1,
            lastRetriedAt: Self.baseDate.addingTimeInterval(-90000) // 25 hours ago
        )
        let agedStored = try spool.initialize(now: Self.baseDate).attention.first { $0.manifest.itemID == agedItemID }!
        _ = try spool.moveQueuedItemToAttention(
            spool.moveAttentionItemToQueued(agedStored, now: Self.baseDate),
            reason: "receipt_sha256",
            detail: "mismatch",
            now: Self.baseDate
        )
        var agedManifest = try spool.readManifest(in: root.appendingPathComponent("attention/\(agedItemID.uuidString)"))
        agedManifest.lastRetriedAt = Self.baseDate.addingTimeInterval(-90000)
        agedManifest.retryCount = 1
        try spool.writeManifestAtomically(agedManifest, in: root.appendingPathComponent("attention/\(agedItemID.uuidString)"))

        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: nilRetryItemID,
            createdAt: Self.baseDate,
            now: Self.baseDate,
            retryCount: 0,
            lastRetriedAt: nil
        )
        let nilStored = try spool.initialize(now: Self.baseDate).attention.first { $0.manifest.itemID == nilRetryItemID }!
        _ = try spool.moveQueuedItemToAttention(
            spool.moveAttentionItemToQueued(nilStored, now: Self.baseDate),
            reason: "receipt_sha256",
            detail: "mismatch",
            now: Self.baseDate
        )
        var nilManifest = try spool.readManifest(in: root.appendingPathComponent("attention/\(nilRetryItemID.uuidString)"))
        nilManifest.lastRetriedAt = nil
        nilManifest.retryCount = 0
        try spool.writeManifestAtomically(nilManifest, in: root.appendingPathComponent("attention/\(nilRetryItemID.uuidString)"))

        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }

        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), clock: clock, resolver: resolver)
        try await engine.start()

        let initialSnapshot = await engine.snapshot()
        XCTAssertEqual(initialSnapshot.counters.attentionCount, 3)

        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()

        try await self.waitFor("aged and nil items delivered") {
            (await engine.snapshot()).counters.deliveredCount == 2
        }

        let finalSnapshot = await engine.snapshot()
        XCTAssertEqual(finalSnapshot.counters.deliveredCount, 2)
        XCTAssertEqual(finalSnapshot.counters.attentionCount, 1)

        let recentSnapshotValue = await engine.itemSnapshot(itemID: recentItemID)
        let recentSnapshot = try XCTUnwrap(recentSnapshotValue)
        XCTAssertEqual(recentSnapshot.state, .attention)
        XCTAssertEqual(recentSnapshot.manifest.retryCount, 1)
    }

    func testReceiptMismatchDiscardsBodyCacheAndRebuildsOnRetry() async throws {
        let root = self.tempDirectory.appendingPathComponent("discard-body-cache", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(840)
        let payload = Data("cache-test-payload".utf8)
        let staleCache = Data("stale-cache".utf8)
        let staleSha = SHA256.hash(data: staleCache).map { String(format: "%02x", $0) }.joined()

        let staged = try spool.stage(manifest: self.makeManifest(itemID: itemID), payloads: ["audio": payload])
        _ = try spool.writeBodyCache(staleCache, for: staged.item)
        _ = try spool.commitStagedItem(itemID: itemID)

        let callCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        TransferURLProtocol.handler = { request, body in
            let count = callCount.withLock { c in
                c += 1
                return c
            }
            if count == 1 {
                // Receipt matches the uploaded body (stale cache), not the on-disk file
                let data = Data("""
                {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":\(staleCache.count),"sha256":"\(staleSha)","disposition":"written"}]}
                """.utf8)
                return (Self.response(for: request, statusCode: 200), data)
            }
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }

        let engine = self.makeEngine(spool: spool)
        try await engine.start()

        try await self.waitFor("item moved to attention") {
            guard let item = await engine.itemSnapshot(itemID: itemID) else { return false }
            return item.state == .attention
        }

        // Verify body cache was removed
        let attentionItem = try spool.initialize(now: Self.baseDate).attention.first { $0.manifest.itemID == itemID }!
        XCTAssertFalse(spool.bodyCacheExists(for: attentionItem))

        // On retry, body cache is rebuilt and delivery succeeds
        try await engine.retryAttention(itemID: itemID)
        try await self.waitFor("retry delivered") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }

        let secondBody = try XCTUnwrap(TransferURLProtocol.bodies.last)
        let secondBodyString = String(decoding: secondBody, as: UTF8.self)
        XCTAssertTrue(secondBodyString.contains("cache-test-payload"))
        XCTAssertFalse(secondBodyString.contains("stale-cache"))
    }

    func testReconnectLifecycleRetriesMobileAndWatchOnceThenHonors24HourBound() async throws {
        let root = self.tempDirectory.appendingPathComponent("reconnect-lifecycle", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let clock = FakeTransferClock(wall: Self.baseDate)

        let mobileID = Self.uuid(835)
        let watchID = Self.uuid(836)

        var mobileManifest = self.makeManifest(itemID: mobileID, source: ObserverAudioTransferSource.mobileSegment)
        mobileManifest.observerIngest?.sources = [ObserverAudioTransferSource.mobileSegment]
        var watchManifest = self.makeManifest(itemID: watchID, source: ObserverAudioTransferSource.watch)
        watchManifest.observerIngest?.sources = [ObserverAudioTransferSource.watch]

        let returnMismatch = OSAllocatedUnfairLock<Bool>(initialState: true)
        TransferURLProtocol.handler = { request, body in
            let mismatch = returnMismatch.withLock { $0 }
            if mismatch {
                return (Self.response(for: request, statusCode: 200), Data("""
                {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":9999,"sha256":"wrong","disposition":"written"}]}
                """.utf8))
            }
            return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }

        let engine1 = self.makeEngine(spool: spool, clock: clock)
        try await engine1.start()

        _ = try await engine1.enqueue(manifest: mobileManifest, payloads: self.audioPayloads())
        _ = try await engine1.enqueue(manifest: watchManifest, payloads: self.audioPayloads())

        try await self.waitFor("both in attention initially") {
            (await engine1.snapshot()).counters.attentionCount == 2
        }

        // noteNewConnectionEstablished re-sends each exactly once
        await engine1.noteNewConnectionEstablished()
        await engine1.endpointAvailabilityChanged()

        try await self.waitFor("both retried and back in attention") {
            guard let m = await engine1.itemSnapshot(itemID: mobileID),
                  let w = await engine1.itemSnapshot(itemID: watchID) else { return false }
            return m.state == .attention && m.manifest.retryCount == 1
                && w.state == .attention && w.manifest.retryCount == 1
        }
        await engine1.pause()

        let initialRequestsCount = TransferURLProtocol.requests.count

        // New engine on same spool root
        returnMismatch.withLock { $0 = false }
        let engine2 = self.makeEngine(spool: TransferSpool(rootURL: root), clock: clock)
        try await engine2.start()

        // Reconnect inside 24h adds no requests
        await engine2.noteNewConnectionEstablished()
        await engine2.endpointAvailabilityChanged()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(TransferURLProtocol.requests.count, initialRequestsCount)

        // Manual retry on mobileID sends immediately
        try await engine2.retryAttention(itemID: mobileID)
        try await self.waitFor("mobile item delivered on manual retry") {
            (await engine2.snapshot()).counters.deliveredCount == 1
        }
    }

    func testAttentionMoveThrowsOnCompletionAppliesPacerBackoff() async throws {
        let root = self.tempDirectory.appendingPathComponent("attention-move-throws", isDirectory: true)
        let fileSystem = FailingManifestWriteFileSystem()
        let spool = TransferSpool(rootURL: root, fileSystem: fileSystem)
        let itemID = Self.uuid(850)
        let clock = FakeTransferClock(wall: Self.baseDate)

        TransferURLProtocol.handler = { request, _ in
            TransferURLProtocol.hold(request)
        }

        let engine = self.makeEngine(
            spool: spool,
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [60], maxDelay: 300, jitterSalt: 1))
        )
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())

        try await self.waitFor("request is in flight") {
            TransferURLProtocol.requests.count == 1
        }

        fileSystem.failingManifestItemID = itemID
        fileSystem.failManifestWrites = true

        TransferURLProtocol.completeHeld(1, statusCode: 200, data: Data(#"{"status":"ok","file_descriptors":[]}"#.utf8))

        try await self.waitFor("item receives backoff after attention throw") {
            guard let item = await engine.itemSnapshot(itemID: itemID) else { return false }
            return item.nextAttemptAt != nil
        }

        let itemSnapshotValue = await engine.itemSnapshot(itemID: itemID)
        let itemSnapshot = try XCTUnwrap(itemSnapshotValue)
        XCTAssertEqual(itemSnapshot.state, .queued)
        XCTAssertGreaterThan(itemSnapshot.nextAttemptAt!, clock.wallNow())

        await engine.kick()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)

        clock.advanceWall(by: 61)
        await engine.kick()
        try await self.waitFor("second request after backoff deadline") {
            TransferURLProtocol.requests.count == 2
        }
    }

    func testAnItemThatCannotBePreparedOrSetAsideWaitsThenGoesOnce() async throws {
        let root = self.tempDirectory.appendingPathComponent("full-storage", isDirectory: true)
        let files = FullStorageFileSystem()
        let spool = TransferSpool(rootURL: root, fileSystem: files)
        let clock = FakeTransferClock(wall: Self.baseDate)
        let stuck = Self.uuid(871)
        let newer = Self.uuid(872)
        let other = Self.uuid(873)
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine(
            spool: spool,
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [60], maxDelay: 300, jitterSalt: 1)),
            maxConcurrent: 1
        )
        try await engine.start()
        await engine.pause()
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: stuck, createdAt: Self.baseDate.addingTimeInterval(-60)),
            payloads: self.audioPayloads()
        )
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: newer, createdAt: Self.baseDate.addingTimeInterval(-30)),
            payloads: self.audioPayloads()
        )
        // An hour old, so it is only offered once nothing fresh is ready.
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: other, source: "beta", createdAt: Self.baseDate.addingTimeInterval(-3_600)),
            payloads: self.audioPayloads()
        )
        files.fullFor = [stuck]
        await engine.resume()

        @Sendable func sends(of itemID: UUID) -> Int {
            TransferURLProtocol.requests.compactMap(Self.boundaryItemID).filter { $0 == itemID }.count
        }
        try await self.waitFor("the other source's item goes while one item is stuck") { sends(of: other) == 1 }
        for attempt in 1...TransferEngine.orderedRetryLimit {
            // Only the engine's own timer brings it back. Nothing here asks for another look.
            try await self.waitFor("attempt \(attempt)") {
                clock.resumeSleeps()
                return files.refusedBodyWrites >= attempt
            }
            try await self.waitFor("wait after attempt \(attempt)") {
                (await engine.itemSnapshot(itemID: stuck)?.nextAttemptAt).map { $0 > clock.wallNow() } ?? false
            }
            await engine.kick()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(files.refusedBodyWrites, attempt, "it is not taken up again before its wait is over")
            if attempt < TransferEngine.orderedRetryLimit {
                XCTAssertEqual(sends(of: newer), 0, "a retrying item holds its source")
                clock.advanceWall(by: 300)
            }
        }
        try await self.waitFor("newer item delivered once the stuck one reached the limit") {
            await engine.snapshot().counters.deliveredCount == 2
        }
        XCTAssertEqual(sends(of: newer), 1)

        let held = await engine.snapshot()
        XCTAssertEqual(held.counters.queuedCount, 1)
        XCTAssertEqual(held.counters.attentionCount, 0)
        let directory = spool.queuedDirectoryURL.appendingPathComponent(stuck.uuidString, isDirectory: true)
        let stored = try spool.readManifest(in: directory)
        XCTAssertEqual(stored.diskState, .queued)
        XCTAssertNil(stored.nextAttemptAt, "the wait was held in memory only")
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("audio.m4a")), Data("audio".utf8))
        XCTAssertEqual(sends(of: stuck), 0)

        files.fullFor = []
        clock.advanceWall(by: 300)
        try await self.waitFor("the stuck item is delivered once there is space") {
            clock.resumeSleeps()
            return await engine.snapshot().counters.deliveredCount == 3
        }
        await engine.kick()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sends(of: stuck), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        await engine.pause()
    }

    func testARefusedItemThatCannotBeSetAsideIsNotSentAgainAtOnce() async throws {
        let files = FullStorageFileSystem()
        let clock = FakeTransferClock(wall: Self.baseDate)
        let itemID = Self.uuid(874)
        TransferURLProtocol.handler = { request, _ in
            // The body was written and sent. Storage fills before the refusal can be recorded.
            if TransferURLProtocol.requests.count == 1 { files.fullFor = [itemID] }
            return (Self.response(for: request, statusCode: 400), Data())
        }
        let engine = self.makeEngine(
            spool: TransferSpool(rootURL: self.tempDirectory, fileSystem: files),
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [60], maxDelay: 300, jitterSalt: 1))
        )
        try await engine.start()
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())

        try await self.waitFor("retry wait") {
            (await engine.itemSnapshot(itemID: itemID)?.nextAttemptAt).map { $0 > clock.wallNow() } ?? false
        }
        await engine.kick()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)
        let held = await engine.itemSnapshot(itemID: itemID)
        XCTAssertEqual(held?.state, .queued)

        files.fullFor = []
        clock.advanceWall(by: 300)
        try await self.waitFor("the refusal is recorded once there is space") {
            clock.resumeSleeps()
            return await engine.itemSnapshot(itemID: itemID)?.state == .attention
        }
        XCTAssertEqual(TransferURLProtocol.requests.count, 2)
        await engine.pause()
    }

    @MainActor
    func testAnItemMissingItsFileThatCannotBeSetAsideWaitsLongerAndStopsHoldingItsSource() async throws {
        let mirror = TransferStatusMirror()
        let files = FullStorageFileSystem()
        let spool = TransferSpool(rootURL: self.tempDirectory, fileSystem: files)
        let clock = FakeTransferClock(wall: Self.baseDate)
        let missing = Self.uuid(875)
        let newer = Self.uuid(876)
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine(
            spool: spool,
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [10, 100], maxDelay: 300, jitterSalt: 1)),
            statusMirror: mirror
        )
        try await self.startWithOneItemMissingItsFile(missing, before: newer, engine: engine, spool: spool)
        files.fullFor = [missing]
        await engine.resume()

        @Sendable func wait() async -> TimeInterval {
            let next = await engine.itemSnapshot(itemID: missing)?.nextAttemptAt
            return next?.timeIntervalSince(clock.wallNow()) ?? 0
        }
        // Only the engine's own timer brings it back. Nothing here asks for another look.
        var waits: [TimeInterval] = []
        for attempt in 1...TransferEngine.orderedRetryLimit {
            try await self.waitFor("wait \(attempt)") {
                // Checked first, so a wait that has just begun isn't cut short.
                if await wait() > 0 { return true }
                clock.resumeSleeps()
                return false
            }
            waits.append(await wait())
            if attempt == 1 {
                try await self.waitFor("its source shows the error") {
                    await MainActor.run { mirror.sources["alpha"]?.lastErrorDetail != nil }
                }
            }
            if attempt < TransferEngine.orderedRetryLimit {
                XCTAssertTrue(TransferURLProtocol.requests.isEmpty, "a retrying item holds its source")
                clock.advanceWall(by: 200)
            }
        }
        XCTAssertLessThan(waits[0], 20)
        XCTAssertGreaterThan(waits[1], 60)
        try await self.waitFor("newer item sent once the stuck one reached the limit") {
            TransferURLProtocol.requests.compactMap(Self.boundaryItemID) == [newer]
        }

        files.fullFor = []
        clock.advanceWall(by: 200)
        try await self.waitFor("it is set aside once there is space") {
            clock.resumeSleeps()
            return await engine.itemSnapshot(itemID: missing)?.state == .attention
        }
        await engine.pause()
    }

    func testSettingAsideAnItemMissingItsFileLetsTheNextOneOfItsSourceGo() async throws {
        let spool = TransferSpool(rootURL: self.tempDirectory)
        let missing = Self.uuid(877)
        let newer = Self.uuid(878)
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine(spool: spool)
        try await self.startWithOneItemMissingItsFile(missing, before: newer, engine: engine, spool: spool)
        await engine.resume()

        try await self.waitFor("the next item goes with nothing else asking") {
            TransferURLProtocol.requests.compactMap(Self.boundaryItemID) == [newer]
        }
        let setAside = await engine.itemSnapshot(itemID: missing)
        XCTAssertEqual(setAside?.state, .attention)
        await engine.pause()
    }

    /// Leaves the engine paused with two items of one source, the older one without its file.
    private func startWithOneItemMissingItsFile(
        _ missing: UUID,
        before newer: UUID,
        engine: TransferEngine,
        spool: TransferSpool
    ) async throws {
        try await engine.start()
        await engine.pause()
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: missing, createdAt: Self.baseDate.addingTimeInterval(-60)),
            payloads: self.audioPayloads()
        )
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: newer, createdAt: Self.baseDate.addingTimeInterval(-30)),
            payloads: self.audioPayloads()
        )
        try FileManager.default.removeItem(
            at: spool.queuedDirectoryURL.appendingPathComponent("\(missing.uuidString)/audio.m4a")
        )
    }

    @MainActor
    func testOnlyAnAnswerThatTookTheItemInCountsForItsJournal() async throws {
        let taken = "\"file_descriptors\":[{\"submitted\":\"audio.m4a\",\"size\":5,\"sha256\":\""
            + GlowWire.digest(Data("audio".utf8)) + "\",\"disposition\":\"written\"}]}"
        for (index, (status, body, tookIn)) in [
            (200, #"{"status":"ok","# + taken, true),
            (200, #"{"status":"duplicate","# + taken, true),
            (500, #"{"status":"failed","reason_code":"segment_removed"}"#, false),
            (409, #"{"status":"failed","reason_code":"content_conflict"}"#, false),
        ].enumerated() {
            TransferURLProtocol.handler = { request, _ in
                (Self.response(for: request, statusCode: status), Data(body.utf8))
            }
            let journal = JournalDeliveryFixture(self)
            let engine = self.makeEngine(
                spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("took-in-\(index)", isDirectory: true)),
                resolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(
                    baseURL: URL(string: "http://127.0.0.1:7071")!,
                    dispatchOwner: TransferDispatchOwner(
                        pairingGeneration: 1, ownerID: UUID(), credentialCID: "cid-a", journalInstanceID: "journal-a"
                    )
                ))),
                journalDeliveries: journal.record
            )
            try await engine.start()
            _ = try await engine.enqueue(manifest: self.makeManifest(itemID: Self.uuid(870 + index)), payloads: self.audioPayloads())
            try await self.waitFor("settled: \(body)") {
                let counters = await engine.snapshot().counters
                return counters.deliveredCount + counters.attentionCount == 1
            }
            if tookIn {
                try await self.waitFor("counted: \(body)") { await journal.hasTakenIn }
                journal.paired = "journal-b"
                XCTAssertFalse(journal.hasTakenIn, body)
            } else {
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertFalse(journal.hasTakenIn, body)
            }
            await engine.pause()
        }
    }

    @MainActor
    func testOnlyWatchAudioCountsAsComingFromTheWatch() async throws {
        let body = "{\"status\":\"ok\",\"file_descriptors\":[{\"submitted\":\"audio.m4a\",\"size\":5,\"sha256\":\""
            + GlowWire.digest(Data("audio".utf8)) + "\",\"disposition\":\"written\"}]}"
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(body.utf8))
        }
        let journal = JournalDeliveryFixture(self)
        let engine = self.makeEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("from-watch", isDirectory: true)),
            resolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(
                baseURL: URL(string: "http://127.0.0.1:7071")!,
                dispatchOwner: TransferDispatchOwner(
                    pairingGeneration: 1, ownerID: UUID(), credentialCID: "cid-a", journalInstanceID: "journal-a"
                )
            ))),
            journalDeliveries: journal.record
        )
        try await engine.start()
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(880), source: ObserverAudioTransferSource.mobileSegment),
            payloads: self.audioPayloads()
        )
        try await self.waitFor("phone audio counted") { await journal.hasTakenIn }
        XCTAssertFalse(journal.hasTakenInFromWatch)
        _ = try await engine.enqueue(
            manifest: self.makeManifest(itemID: Self.uuid(881), source: ObserverAudioTransferSource.watch),
            payloads: self.audioPayloads()
        )
        try await self.waitFor("watch audio counted") { await journal.hasTakenInFromWatch }
        await engine.pause()
    }

    func testObserverIngest500SegmentRemovedConfirmsAndDeletesTheCopy() async throws {
        let root = self.tempDirectory.appendingPathComponent("segment-removed", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(860)

        TransferURLProtocol.handler = { request, _ in
            (
                Self.response(for: request, statusCode: 500),
                Data(#"{"status":"failed","error":"Ingest request failed","reason_code":"segment_removed","detail":"the owner removed this segment"}"#.utf8)
            )
        }

        let delivered = OSAllocatedUnfairLock<[UUID: TransferSuccessKind]>(initialState: [:])
        let engine = self.makeEngine(spool: spool)
        await engine.registerDeliveredHook(sourceKey: "alpha") { manifest, successKind in
            delivered.withLock { $0[manifest.itemID] = successKind }
        }
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())
        try await self.waitFor("segment_removed confirms the item") {
            delivered.withLock { $0[itemID] != nil }
        }

        XCTAssertEqual(delivered.withLock { $0[itemID] }, .removedInJournal)
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.deliveredCount, 1)
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
        XCTAssertEqual(snapshot.counters.queuedCount, 0)
        let itemSnapshot = await engine.itemSnapshot(itemID: itemID)
        XCTAssertNil(itemSnapshot)
        for state in ["queued", "attention"] {
            let itemURL = root.appendingPathComponent("\(state)/\(itemID.uuidString)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: itemURL.path), state)
        }
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)

        // HTTP 200 {"status":"conflict","reason_code":"segment_removed"} stays http_client_error with detail reason_code=segment_removed
        let conflict200ID = Self.uuid(861)
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data(#"{"status":"conflict","reason_code":"segment_removed"}"#.utf8))
        }
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: conflict200ID), payloads: self.audioPayloads())
        try await self.waitFor("conflict 200 moved to attention") {
            guard let item = await engine.itemSnapshot(itemID: conflict200ID) else { return false }
            return item.state == .attention
        }
        let rawConflict200Snapshot = await engine.itemSnapshot(itemID: conflict200ID)
        let conflict200Snapshot = try XCTUnwrap(rawConflict200Snapshot)
        XCTAssertEqual(conflict200Snapshot.manifest.attention?.reason, "http_client_error")
        XCTAssertEqual(conflict200Snapshot.manifest.attention?.shortDetail, "reason_code=segment_removed")

        // HTTP 409 content_conflict client error stays http_client_error
        let conflict409ID = Self.uuid(862)
        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 409), Data(#"{"status":"failed","reason_code":"content_conflict"}"#.utf8))
        }
        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: conflict409ID), payloads: self.audioPayloads())
        try await self.waitFor("conflict 409 moved to attention") {
            guard let item = await engine.itemSnapshot(itemID: conflict409ID) else { return false }
            return item.state == .attention
        }
        let rawConflict409Snapshot = await engine.itemSnapshot(itemID: conflict409ID)
        let conflict409Snapshot = try XCTUnwrap(rawConflict409Snapshot)
        XCTAssertEqual(conflict409Snapshot.manifest.attention?.reason, "http_client_error")
    }

    func testObserverIngestNonRequiredPartOmittedFromReceiptMovesToAttention() async throws {
        let root = self.tempDirectory.appendingPathComponent("optional-part-omitted", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(870)

        var manifest = self.makeManifest(itemID: itemID)
        manifest.payloadParts.append(TransferPayloadPartDescriptor(
            partID: "location",
            kind: .location,
            relativePath: "location.jsonl",
            filename: "location.jsonl",
            contentType: "application/x-ndjson",
            requiredForDispatch: false
        ))

        let audioSha = SHA256.hash(data: Data("audio".utf8)).map { String(format: "%02x", $0) }.joined()
        TransferURLProtocol.handler = { request, _ in
            // Return receipt covering only audio.m4a, omitting location.jsonl
            (Self.response(for: request, statusCode: 200), Data("""
            {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":5,"sha256":"\(audioSha)","disposition":"written"}]}
            """.utf8))
        }

        let engine = self.makeEngine(spool: spool)
        try await engine.start()

        _ = try await engine.enqueue(
            manifest: manifest,
            payloads: ["audio": Data("audio".utf8), "location": Data("{\"event\":\"loc\"}\n".utf8)]
        )

        try await self.waitFor("omitted optional part moved to attention") {
            guard let item = await engine.itemSnapshot(itemID: itemID) else { return false }
            return item.state == .attention
        }

        let itemSnapshotValue = await engine.itemSnapshot(itemID: itemID)
        let itemSnapshot = try XCTUnwrap(itemSnapshotValue)
        XCTAssertEqual(itemSnapshot.manifest.attention?.reason, "receipt_missing_part")

        let locationURL = root.appendingPathComponent("attention/\(itemID.uuidString)/location.jsonl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: locationURL.path))
    }

    func testObserverIngestBlockedHashComputationPreventsConcurrentDispatch() async throws {
        let root = self.tempDirectory.appendingPathComponent("blocked-hash-dispatch", isDirectory: true)
        let fileSystem = BlockingHashFileSystem()
        let spool = TransferSpool(rootURL: root, fileSystem: fileSystem)
        let itemID = Self.uuid(880)

        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }

        let engine = self.makeEngine(spool: spool)
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())
        try await self.waitFor("entered hash computation") {
            fileSystem.isEntered
        }

        // Trigger concurrent kicks / reconnects
        await engine.kick()
        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()

        let requests = TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:)).filter { $0 == itemID }
        XCTAssertEqual(requests.count, 1)

        fileSystem.unblock()
        try await self.waitFor("delivery finishes after hash unblock") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }
    }

    func testObserverIngestDropDuringBlockedHashClearsInFlight() async throws {
        let root = self.tempDirectory.appendingPathComponent("drop-blocked-hash", isDirectory: true)
        let fileSystem = BlockingHashFileSystem()
        let spool = TransferSpool(rootURL: root, fileSystem: fileSystem)
        let item1ID = Self.uuid(890)
        let item2ID = Self.uuid(891)

        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }

        let delivered = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        let engine = self.makeEngine(spool: spool, maxConcurrent: 1)
        await engine.registerDeliveredHook(sourceKey: "alpha") { manifest, _ in
            delivered.withLock { $0.append(manifest.itemID) }
        }
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: item1ID), payloads: self.audioPayloads())
        try await self.waitFor("item 1 entered hash") {
            fileSystem.isEntered
        }

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: item2ID), payloads: self.audioPayloads())

        await engine.drop(itemID: item1ID)

        try await self.waitFor("item 2 request sent before hash unblock") {
            let requests = TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:))
            return requests.contains(item2ID)
        }

        XCTAssertFalse(delivered.withLock { $0.contains(item1ID) })
        let item1Snapshot = await engine.itemSnapshot(itemID: item1ID)
        XCTAssertNil(item1Snapshot)

        fileSystem.unblock()

        try await self.waitFor("item 2 delivered") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }

        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.droppedCount, 1)
        XCTAssertEqual(snapshot.counters.deliveredCount, 1)
        XCTAssertEqual(snapshot.counters.inFlightCount, 0)
    }

    func testObserverIngest500JournalWriteFailedRetriesWithBackoff() async throws {
        let root = self.tempDirectory.appendingPathComponent("500-write-failed", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(900)
        let clock = FakeTransferClock(wall: Self.baseDate)

        TransferURLProtocol.handler = { request, _ in
            (
                Self.response(for: request, statusCode: 500),
                Data(#"{"status":"failed","error":"Ingest request failed","reason_code":"journal_write_failed","detail":"cannot resolve or write journal content"}"#.utf8)
            )
        }

        let delivered = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        let engine = self.makeEngine(
            spool: spool,
            clock: clock,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [60], maxDelay: 300, jitterSalt: 1))
        )
        await engine.registerDeliveredHook(sourceKey: "alpha") { manifest, _ in
            delivered.withLock { $0.append(manifest.itemID) }
        }
        try await engine.start()

        _ = try await engine.enqueue(manifest: self.makeManifest(itemID: itemID), payloads: self.audioPayloads())
        try await self.waitFor("item enters retry backoff") {
            guard let item = await engine.itemSnapshot(itemID: itemID) else { return false }
            return item.nextAttemptAt != nil
        }

        let itemSnapshotValue = await engine.itemSnapshot(itemID: itemID)
        let itemSnapshot = try XCTUnwrap(itemSnapshotValue)
        XCTAssertEqual(itemSnapshot.state, .queued)
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
        XCTAssertFalse(delivered.withLock { $0.contains(itemID) })
    }

    /// Earlier builds parked a segment the journal answered `segment_removed` in attention with
    /// its payload. On launch it is removed and its delivered hook runs; nothing is sent, and
    /// every other held item, a refusal or a receipt mismatch, keeps its payload.
    func testParkedRemovedInJournalItemsAreDeletedOnLaunchAndOtherHeldItemsStay() async throws {
        let root = self.tempDirectory.appendingPathComponent("removed-parked-purge", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let removedID = Self.uuid(910)
        let receiptID = Self.uuid(911)
        let refusedID = Self.uuid(912)
        try self.seedJournalVerdict(spool: spool, itemID: removedID, reason: TransferEngine.removedInJournalReason)
        try self.seedJournalVerdict(spool: spool, itemID: receiptID, reason: "receipt_sha256")
        try self.seedJournalVerdict(spool: spool, itemID: refusedID, reason: TransferAttentionReason.httpClientErrorCode)

        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let delivered = OSAllocatedUnfairLock<[UUID: TransferSuccessKind]>(initialState: [:])
        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolver)
        await engine.registerDeliveredHook(sourceKey: "alpha") { manifest, successKind in
            delivered.withLock { $0[manifest.itemID] = successKind }
        }

        try await engine.initialize()
        let parked = await engine.snapshot()
        XCTAssertEqual(parked.counters.attentionCount, 3)

        await engine.enableDispatch()

        XCTAssertEqual(delivered.withLock { $0 }, [removedID: .removedInJournal])
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.attentionCount, 2)
        let removedSnapshot = await engine.itemSnapshot(itemID: removedID)
        XCTAssertNil(removedSnapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("attention/\(removedID.uuidString)").path))
        for keptID in [receiptID, refusedID] {
            let payloadURL = root.appendingPathComponent("attention/\(keptID.uuidString)/audio.m4a")
            XCTAssertTrue(FileManager.default.fileExists(atPath: payloadURL.path), keptID.uuidString)
        }
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)

        // A later launch finds nothing left to remove.
        let relaunched = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolver)
        try await relaunched.start()
        let relaunchedSnapshot = await relaunched.snapshot()
        XCTAssertEqual(relaunchedSnapshot.counters.attentionCount, 2)
    }

    func testAttentionAutoRetryEligibleWhenLastRetriedAtOver24HoursInPastOrFuture() async throws {
        let root = self.tempDirectory.appendingPathComponent("past-future-auto-retry", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let pastID = Self.uuid(920)
        let futureID = Self.uuid(921)

        _ = try self.seedAttentionItem(spool: spool, itemID: pastID, lastRetriedAt: Self.baseDate.addingTimeInterval(-90000))
        let pastStored = try spool.initialize(now: Self.baseDate).attention.first { $0.manifest.itemID == pastID }!
        _ = try spool.moveQueuedItemToAttention(
            spool.moveAttentionItemToQueued(pastStored, now: Self.baseDate),
            reason: "receipt_sha256",
            detail: "mismatch",
            now: Self.baseDate
        )
        var pastManifest = try spool.readManifest(in: root.appendingPathComponent("attention/\(pastID.uuidString)"))
        pastManifest.lastRetriedAt = Self.baseDate.addingTimeInterval(-90000)
        try spool.writeManifestAtomically(pastManifest, in: root.appendingPathComponent("attention/\(pastID.uuidString)"))

        _ = try self.seedAttentionItem(spool: spool, itemID: futureID, lastRetriedAt: Self.baseDate.addingTimeInterval(90000))
        let futureStored = try spool.initialize(now: Self.baseDate).attention.first { $0.manifest.itemID == futureID }!
        _ = try spool.moveQueuedItemToAttention(
            spool.moveAttentionItemToQueued(futureStored, now: Self.baseDate),
            reason: "receipt_sha256",
            detail: "mismatch",
            now: Self.baseDate
        )
        var futureManifest = try spool.readManifest(in: root.appendingPathComponent("attention/\(futureID.uuidString)"))
        futureManifest.lastRetriedAt = Self.baseDate.addingTimeInterval(90000)
        try spool.writeManifestAtomically(futureManifest, in: root.appendingPathComponent("attention/\(futureID.uuidString)"))

        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }

        let resolver = TransferEndpointResolverStub(.unavailable("held"))
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolver)
        try await engine.start()

        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.noteNewConnectionEstablished()
        await engine.endpointAvailabilityChanged()

        try await self.waitFor("both past and future items delivered") {
            (await engine.snapshot()).counters.deliveredCount == 2
        }
    }

    /// A segment a journal answered `segment_removed` is never sent to a newly paired journal,
    /// even when the pairing changes at launch before the parked copy is removed.
    func testItemsAnEarlierJournalTurnedAwayGoToNewlyPairedJournalButARemovedSegmentNever() async throws {
        let root = self.tempDirectory.appendingPathComponent("verdicts-follow-pairing", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let removedID = Self.uuid(960)
        let receiptID = Self.uuid(961)
        try self.seedJournalVerdict(spool: spool, itemID: removedID, reason: TransferEngine.removedInJournalReason)
        try self.seedJournalVerdict(spool: spool, itemID: receiptID, reason: "receipt_sha256")
        try spool.recordFollowedPairing("pairing-a")
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let resolver = TransferEndpointResolverStub(.unavailable("journal-send-held"))
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root), resolver: resolver)
        try await engine.initialize()

        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-b")
        let followed = await engine.snapshot()
        XCTAssertEqual(followed.counters.attentionCount, 1, "the removed segment does not follow the pairing")
        XCTAssertEqual(followed.counters.queuedCount, 1)
        let removedSnapshot = await engine.itemSnapshot(itemID: removedID)
        XCTAssertEqual(removedSnapshot?.state, .attention)
        XCTAssertEqual(spool.followedPairing(), "pairing-b")

        await engine.enableDispatch()
        await engine.endpointAvailabilityChanged()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(TransferURLProtocol.requests.count, 0, "nothing is sent before the new journal's mark is confirmed")
        let held = await engine.snapshot()
        XCTAssertEqual(held.counters.attentionCount, 0)
        XCTAssertEqual(held.counters.queuedCount, 1)

        resolver.setResolution(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
        await engine.endpointAvailabilityChanged()
        try await self.waitFor("the held item delivered to the new journal") {
            (await engine.snapshot()).counters.deliveredCount == 1
        }
        XCTAssertEqual(TransferURLProtocol.requests.compactMap(Self.boundaryItemID(from:)), [receiptID])
    }

    func testReconnectingToSamePairingKeepsJournalVerdicts() async throws {
        let root = self.tempDirectory.appendingPathComponent("verdicts-same-pairing", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        try self.seedJournalVerdict(spool: spool, itemID: Self.uuid(962), reason: "receipt_sha256")
        try spool.recordFollowedPairing("pairing-a")
        TransferURLProtocol.handler = { request, body in
            (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
        }
        let engine = self.makeEngine(spool: TransferSpool(rootURL: root))
        try await engine.initialize()

        await engine.noteNewConnectionEstablished(pairingIdentity: "pairing-a")
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.counters.attentionCount, 1)
    }

    func testOwnershipVerdictIgnoresRetryHistory() async throws {
        let root = self.tempDirectory.appendingPathComponent("ownership-verdict-retry", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let itemID = Self.uuid(930)

        var committedManifest = self.makeManifest(itemID: itemID)
        committedManifest.retryCount = 3
        committedManifest.lastRetriedAt = Self.baseDate

        let audioURL = self.tempDirectory.appendingPathComponent("owner-audio-\(itemID.uuidString).m4a")
        try Data("audio".utf8).write(to: audioURL)

        let staged = try spool.stage(manifest: committedManifest, payloadFileURLs: ["audio": audioURL])
        let queued = try spool.commitStagedItem(itemID: staged.item.manifest.itemID)

        var producerManifest = self.makeManifest(itemID: itemID)
        producerManifest.retryCount = 0
        producerManifest.lastRetriedAt = nil

        // Initialized but not dispatching: the test moves the item on disk itself,
        // and a live drain would retry it into the directory it just left.
        let engine = self.makeEngine(spool: spool)
        try await engine.initialize()

        let queuedVerdict = try await engine.verifyEquivalentOwnership(
            expectedManifest: producerManifest,
            equivalentObserverSegmentID: nil,
            expectedPayloadSourceURLs: [:]
        )
        XCTAssertEqual(queuedVerdict, .ownedInQueued)

        let attention = try spool.moveQueuedItemToAttention(
            queued,
            reason: "receipt_sha256",
            detail: "mismatch",
            now: Self.baseDate
        )
        XCTAssertEqual(attention.manifest.retryCount, 3)
        XCTAssertEqual(attention.manifest.lastRetriedAt, Self.baseDate)

        let attentionVerdict = try await engine.verifyEquivalentOwnership(
            expectedManifest: producerManifest,
            equivalentObserverSegmentID: nil,
            expectedPayloadSourceURLs: [:]
        )
        XCTAssertEqual(attentionVerdict, .ownedInAttention)
    }

    @MainActor
    func testWatchRelayedReceiptMismatchPreservesStagedDirectory() async throws {
        let stagingRoot = self.tempDirectory.appendingPathComponent("watch-staging", isDirectory: true)
        let segmentID = Self.uuid(940)
        let segmentDirectory = stagingRoot.appendingPathComponent(segmentID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: segmentDirectory, withIntermediateDirectories: true)
        let jsonLiteral = """
        {"day":"20260420","duration":300,"fix_count":1,"gap":false,"id":"\(segmentID.uuidString)","lost":false,"partial":false,"segment":"120001_300","sensors":["audio"],"started_at":"2026-04-20T12:00:00Z","state":"queued"}
        """
        try Data(jsonLiteral.utf8).write(to: segmentDirectory.appendingPathComponent("manifest.json"), options: .atomic)
        try Data("audio".utf8).write(to: segmentDirectory.appendingPathComponent("audio.m4a"), options: .atomic)

        let transferRoot = self.tempDirectory.appendingPathComponent("watch-transfer", isDirectory: true)
        let ledgerURL = self.tempDirectory.appendingPathComponent("watch-ledger.json")
        let ledger = WatchSegmentLedger(fileURL: ledgerURL)

        TransferURLProtocol.handler = { request, _ in
            (Self.response(for: request, statusCode: 200), Data("""
            {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":999,"sha256":"wrong","disposition":"written"}]}
            """.utf8))
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransferURLProtocol.self]
        let transport = TransferTransport(sessionConfiguration: configuration)
        let spool = TransferSpool(rootURL: transferRoot)
        let engine = TransferEngine(
            spool: spool,
            transport: transport,
            endpointResolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))),
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [0], maxDelay: 300))
        )
        try await engine.start()

        let enqueuer = ObserverAudioTransferEnqueuer(engine: engine)
        let drain = try WatchSegmentDrain(
            stagingRootURL: stagingRoot,
            ledger: ledger,
            transferEnqueuer: enqueuer,
            transferEngine: engine
        )

        await drain.drain()

        try await self.waitFor("watch transfer item moved to attention") {
            let snapshots = await engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.watch)
            return snapshots.contains { $0.state == .attention && $0.manifest.observerIngest?.sessionID == segmentID }
        }

        XCTAssertFalse(ledger.isTerminal(id: segmentID))

        await drain.drain()
        XCTAssertTrue(FileManager.default.fileExists(atPath: segmentDirectory.path))

        let watchSnapshots = await engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.watch)
        let attentionSnapshot = try XCTUnwrap(watchSnapshots.first { $0.manifest.observerIngest?.sessionID == segmentID })
        XCTAssertEqual(attentionSnapshot.state, .attention)
        XCTAssertEqual(attentionSnapshot.manifest.attention?.reason, "receipt_size")
    }

    func testPredecessorManifestWithMatchingReceiptDeliversAndMismatchReachesAttention() async throws {
        let root = self.tempDirectory.appendingPathComponent("predecessor-receipt", isDirectory: true)
        let spool = TransferSpool(rootURL: root)
        let deliverID = Self.uuid(950)
        let mismatchID = Self.uuid(951)
        let payload = Data("predecessor-data".utf8)

        let stagedDeliver = try self.stagePredecessor(
            spool: spool,
            itemID: deliverID,
            durableBytes: payload,
            cachedBytes: payload
        )
        _ = try spool.commitStagedItem(itemID: stagedDeliver.manifest.itemID)

        let stagedMismatch = try self.stagePredecessor(
            spool: spool,
            itemID: mismatchID,
            durableBytes: payload,
            cachedBytes: payload
        )
        _ = try spool.commitStagedItem(itemID: stagedMismatch.manifest.itemID)

        TransferURLProtocol.handler = { request, body in
            guard let itemID = Self.boundaryItemID(from: request) else {
                return (Self.response(for: request, statusCode: 500), Data())
            }
            if itemID == deliverID {
                return (Self.response(for: request, statusCode: 200), transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type")))
            } else {
                return (Self.response(for: request, statusCode: 200), Data("""
                {"status":"ok","file_descriptors":[{"submitted":"audio.m4a","size":999,"sha256":"wrong","disposition":"written"}]}
                """.utf8))
            }
        }

        let engine = self.makeEngine(spool: TransferSpool(rootURL: root))
        try await engine.start()

        try await self.waitFor("predecessor deliver succeeds and mismatch to attention") {
            let snapshot = await engine.snapshot()
            return snapshot.counters.deliveredCount == 1 && snapshot.counters.attentionCount == 1
        }

        let mismatchSnapshotValue = await engine.itemSnapshot(itemID: mismatchID)
        let mismatchSnapshot = try XCTUnwrap(mismatchSnapshotValue)
        XCTAssertEqual(mismatchSnapshot.state, .attention)
        XCTAssertEqual(mismatchSnapshot.manifest.attention?.reason, "receipt_size")
    }

    @MainActor
    func testBurstEnqueueCoalescesStatusSnapshotAndPreservesFieldParityAfterFlush() async throws {
        let clock = FakeTransferClock(wall: Self.baseDate)
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("burst-mirror", isDirectory: true))
        let attentionID = Self.uuid(9_100)
        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: attentionID,
            source: "beta",
            createdAt: Self.baseDate.addingTimeInterval(-120)
        )

        let mirror = TransferStatusMirror()
        let engine = self.makeEngine(
            spool: spool,
            clock: clock,
            resolver: TransferEndpointResolverStub(.unavailable("held")),
            statusMirror: mirror,
            statusCoalescingDelay: .seconds(30)
        )
        try await engine.initialize()
        await engine.flushStatusUpdate()

        let baseline = await engine.snapshot()
        let baselineApplies = mirror.applyCount

        // Enqueue 50 items exercising backoff, resumable progress, startPending bytes, and watch glow.
        for index in 0..<45 {
            _ = try await engine.enqueue(
                manifest: self.makeManifest(
                    itemID: Self.uuid(9_101 + index),
                    source: index.isMultiple(of: 2) ? "alpha" : "beta",
                    createdAt: Self.baseDate.addingTimeInterval(TimeInterval(index))
                ),
                payloads: self.audioPayloads()
            )
        }
        let laterBackoffAt = Self.baseDate.addingTimeInterval(45)
        let soonerBackoffAt = Self.baseDate.addingTimeInterval(15)
        _ = try await engine.enqueue(
            manifest: self.makeManifest(
                itemID: Self.uuid(9_146),
                source: "alpha",
                createdAt: Self.baseDate.addingTimeInterval(45),
                nextAttemptAt: laterBackoffAt
            ),
            payloads: self.audioPayloads()
        )
        _ = try await engine.enqueue(
            manifest: self.makeManifest(
                itemID: Self.uuid(9_147),
                source: "beta",
                createdAt: Self.baseDate.addingTimeInterval(46),
                nextAttemptAt: soonerBackoffAt
            ),
            payloads: self.audioPayloads()
        )

        let resumableID = Self.uuid(9_148)
        let resumablePayload = Data(repeating: 0x5A, count: 16_384)
        let resumableManifest = TransferManifest(
            itemID: resumableID,
            source: ObserverAudioTransferSource.share,
            createdAt: Self.baseDate.addingTimeInterval(47),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "resumable.bin",
                    filename: "resumable.bin",
                    contentType: "application/octet-stream",
                    byteCount: resumablePayload.count
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .saveThenStart,
                path: ImporterServerURL.savePath,
                startPath: ImporterServerURL.startPath
            ),
            saveThenStart: TransferSaveThenStartState(
                phase: .savePending,
                resumable: TransferResumableUploadState(
                    uploadID: "u-burst-1",
                    remoteOffset: 4_096,
                    totalBytes: Int64(resumablePayload.count),
                    chunkBytes: ResumableImportDefaults.minChunkBytes,
                    phase: .sending
                )
            )
        )
        _ = try await engine.enqueue(manifest: resumableManifest, payloads: ["file": resumablePayload])

        let startPendingID = Self.uuid(9_149)
        let startPendingPayload = Data(repeating: 0x5B, count: 2_048)
        let startPendingManifest = TransferManifest(
            itemID: startPendingID,
            source: ObserverAudioTransferSource.share,
            createdAt: Self.baseDate.addingTimeInterval(48),
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "staged.bin",
                    filename: "staged.bin",
                    contentType: "application/octet-stream",
                    byteCount: startPendingPayload.count
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .saveThenStart,
                path: ImporterServerURL.savePath,
                startPath: ImporterServerURL.startPath
            ),
            saveThenStart: TransferSaveThenStartState(
                phase: .startPending,
                savedPath: "/imports/20261229_120000",
                savedTimestamp: "20261229_120000"
            )
        )
        _ = try await engine.enqueue(manifest: startPendingManifest, payloads: ["file": startPendingPayload])

        let watchGlowID = Self.uuid(9_150)
        var watchGlowManifest = self.makeManifest(
            itemID: watchGlowID,
            source: "glow",
            createdAt: Self.baseDate.addingTimeInterval(49)
        )
        watchGlowManifest.endpoint = TransferEndpointDescriptor(destinationKind: .glow, path: GlowWire.root)
        watchGlowManifest.observerIngest = nil
        watchGlowManifest.meta = .object(["device": .string(GlowWire.Device.watch.rawValue)])
        _ = try await engine.enqueue(manifest: watchGlowManifest, payloads: self.audioPayloads())

        // Before flush: 50 enqueues must not build intermediate snapshots or push to the mirror.
        let beforeFlush = await engine.snapshot()
        XCTAssertEqual(beforeFlush.sequence - baseline.sequence, 1)
        XCTAssertEqual(mirror.applyCount, baselineApplies)
        let pendingBeforeFlush = await engine.hasPendingStatusUpdate
        XCTAssertTrue(pendingBeforeFlush)

        // Flush cancels the coalescing timer and applies one snapshot with full field parity.
        await engine.flushStatusUpdate()
        let pendingAfterFlush = await engine.hasPendingStatusUpdate
        XCTAssertFalse(pendingAfterFlush)
        XCTAssertEqual(mirror.applyCount, baselineApplies + 1)

        let afterFlush = await engine.snapshot()
        XCTAssertEqual(afterFlush.sequence - beforeFlush.sequence, 2)
        XCTAssertEqual(mirror.queuedCount, afterFlush.counters.queuedCount)
        XCTAssertEqual(mirror.queuedCount, 50)
        XCTAssertEqual(mirror.attentionCount, afterFlush.counters.attentionCount)
        XCTAssertEqual(mirror.attentionCount, 1)
        XCTAssertEqual(mirror.inFlightCount, afterFlush.counters.inFlightCount)
        XCTAssertEqual(mirror.deliveredCount, afterFlush.counters.deliveredCount)
        XCTAssertEqual(mirror.droppedCount, afterFlush.counters.droppedCount)
        XCTAssertEqual(mirror.paused, afterFlush.paused)
        XCTAssertEqual(mirror.policyPaused, afterFlush.policyPaused)
        XCTAssertEqual(mirror.backoffPendingCount, afterFlush.backoffPendingCount)
        XCTAssertEqual(mirror.backoffPendingCount, 2)
        XCTAssertEqual(mirror.soonestNextAttemptAt, afterFlush.soonestNextAttemptAt)
        XCTAssertEqual(mirror.soonestNextAttemptAt, soonerBackoffAt)
        XCTAssertEqual(mirror.endpointHeld, afterFlush.endpointHeld)
        XCTAssertEqual(mirror.lastEventSummary, afterFlush.lastEventSummary)
        XCTAssertEqual(mirror.lastUpdatedAt, afterFlush.lastUpdatedAt)
        XCTAssertEqual(mirror.sources, afterFlush.sources)
        XCTAssertEqual(mirror.sources["glow"]?.watchGlowQueuedCount, 1)
        XCTAssertEqual(
            mirror.sources[ObserverAudioTransferSource.share]?.queuedBytes,
            Int64(resumablePayload.count + startPendingPayload.count)
        )
        XCTAssertEqual(
            mirror.sources[ObserverAudioTransferSource.share]?.inFlightBytesSent,
            Int64(4_096 + startPendingPayload.count)
        )
        XCTAssertEqual(mirror.aggregateBytesPerSecond, afterFlush.aggregateBytesPerSecond)
        XCTAssertEqual(mirror.heldItemIDs, afterFlush.heldItemIDs)
        XCTAssertEqual(mirror.heldItemIDs.count, 51)
        XCTAssertTrue(mirror.heldItemIDs.contains(attentionID))
        XCTAssertEqual(mirror.resumableProgressByItemID, afterFlush.resumableProgressByItemID)
        XCTAssertEqual(mirror.resumableProgressByItemID[resumableID]?.bytesSent, 4_096)
        XCTAssertEqual(mirror.resumableProgressByItemID[resumableID]?.phase, .paused)
        XCTAssertEqual(mirror.advertisedResumableThresholdBytes, afterFlush.advertisedResumableThresholdBytes)
        XCTAssertEqual(mirror.aggregateByteWindow, afterFlush.aggregateByteWindow)

        // Idle flushStatusUpdate() is a no-op and does not advance sequence or applyCount.
        await engine.flushStatusUpdate()
        XCTAssertEqual(mirror.applyCount, baselineApplies + 1)
        let afterIdleFlush = await engine.snapshot()
        XCTAssertEqual(afterIdleFlush.sequence - afterFlush.sequence, 1)

        // Short-circuit when statusMirror == nil: scheduleStatusUpdate never arms a timer or snapshots.
        let noMirrorEngine = self.makeEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("burst-no-mirror", isDirectory: true)),
            clock: clock,
            resolver: TransferEndpointResolverStub(.unavailable("held")),
            statusMirror: nil
        )
        try await noMirrorEngine.initialize()
        let noMirrorPendingAtInit = await noMirrorEngine.hasPendingStatusUpdate
        XCTAssertFalse(noMirrorPendingAtInit)
        let noMirrorBaseline = await noMirrorEngine.snapshot()
        XCTAssertEqual(noMirrorBaseline.sequence, 1)

        for index in 0..<50 {
            _ = try await noMirrorEngine.enqueue(
                manifest: self.makeManifest(itemID: Self.uuid(9_200 + index), source: "alpha"),
                payloads: self.audioPayloads()
            )
        }
        let noMirrorPendingAfterBurst = await noMirrorEngine.hasPendingStatusUpdate
        XCTAssertFalse(noMirrorPendingAfterBurst)
        let noMirrorAfterBurst = await noMirrorEngine.snapshot()
        XCTAssertEqual(noMirrorAfterBurst.sequence - noMirrorBaseline.sequence, 1)
        XCTAssertEqual(noMirrorAfterBurst.counters.queuedCount, 50)
        XCTAssertEqual(noMirrorAfterBurst.lastEventSummary, "queued")
    }

    @MainActor
    func testAuthHoldAndResumableAttentionTransitionsFlushStatusImmediately() async throws {
        let clock = FakeTransferClock(wall: Self.baseDate)
        let mirror = TransferStatusMirror()
        let engine = self.makeEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("immediate-auth", isDirectory: true)),
            clock: clock,
            resolver: TransferEndpointResolverStub(.unavailable("held")),
            statusMirror: mirror,
            statusCoalescingDelay: .seconds(30)
        )
        try await engine.initialize()
        await engine.flushStatusUpdate()
        let baselineApplies = mirror.applyCount

        // Auth-hold transitions must flush immediately without waiting for the 30s coalescing timer.
        await engine.markAuthHeld(sourceKey: "alpha")
        XCTAssertEqual(mirror.applyCount, baselineApplies + 1)
        XCTAssertEqual(mirror.sources["alpha"]?.authHeld, true)
        XCTAssertEqual(mirror.lastEventSummary, "held")
        let pendingAfterMark = await engine.hasPendingStatusUpdate
        XCTAssertFalse(pendingAfterMark)

        await engine.clearAuthHold(sourceKey: "alpha")
        XCTAssertEqual(mirror.applyCount, baselineApplies + 2)
        XCTAssertEqual(mirror.sources["alpha"]?.authHeld, false)
        XCTAssertEqual(mirror.lastEventSummary, "resumed")
        let pendingAfterClear = await engine.hasPendingStatusUpdate
        XCTAssertFalse(pendingAfterClear)

        // Resumable attention transition must also flush immediately despite the 30s coalescing delay.
        TransferURLProtocol.handler = { request, _ in
            if request.httpMethod == "POST", request.url?.path == ImporterServerURL.uploadsPath {
                return (
                    Self.response(for: request, statusCode: 507),
                    Data(#"{"error":"journal full","reason_code":"insufficient_journal_space"}"#.utf8)
                )
            }
            return (Self.response(for: request, statusCode: 404), Data())
        }
        let resumableMirror = TransferStatusMirror()
        let probe = FixedResumableCapabilityProbe(
            result: .supported(ResumableImportConfig(
                thresholdBytes: 1_024,
                chunkBytes: ResumableImportDefaults.minChunkBytes,
                maxFileBytes: ResumableImportDefaults.maxFileBytes
            ))
        )
        let resumableEngine = self.makeEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("immediate-resumable", isDirectory: true)),
            clock: clock,
            resolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(
                baseURL: URL(string: "http://127.0.0.1:7071")!,
                port: 7071,
                dispatchOwner: TransferDispatchOwner(
                    pairingGeneration: 1,
                    ownerID: Self.uuid(9_300),
                    credentialCID: "resumable-attention-cid",
                    journalInstanceID: "journal-resumable-test"
                )
            ))),
            statusMirror: resumableMirror,
            resumableImportProbe: probe,
            statusCoalescingDelay: .seconds(30)
        )
        try await resumableEngine.start()

        let payload = Data(repeating: 0x3C, count: 4_096)
        let itemID = Self.uuid(9_301)
        let manifest = TransferManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.share,
            createdAt: Self.baseDate,
            priority: TransferPriorityInputs(basePriority: .high, sourceKey: ObserverAudioTransferSource.share, userInitiated: true),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "large.bin",
                    filename: "large.bin",
                    contentType: "application/octet-stream",
                    byteCount: payload.count
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .saveThenStart,
                path: ImporterServerURL.savePath,
                startPath: ImporterServerURL.startPath
            ),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
        _ = try await resumableEngine.enqueue(manifest: manifest, payloads: ["file": payload])

        try await self.waitFor("resumable attention flushed immediately to mirror", timeout: .seconds(2)) {
            await MainActor.run {
                resumableMirror.attentionCount == 1
                    && resumableMirror.queuedCount == 0
                    && resumableMirror.lastEventSummary == AppStrings.ios_transfer_needsattention()
            }
        }
        let itemSnap = await resumableEngine.itemSnapshot(itemID: itemID)
        XCTAssertEqual(itemSnap?.state, .attention)
        XCTAssertEqual(itemSnap?.manifest.attention?.journalReasonCode, TransferReasonCodes.insufficientJournalSpace)
        await resumableEngine.pause()
    }

    func testOrderedCandidatesFastPathMatchesFullSortAcrossLaneStates() async throws {
        let wallNow = Self.baseDate
        let clock = FakeTransferClock(wall: wallNow)
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("ordered-parity", isDirectory: true))
        let engine = self.makeEngine(
            spool: spool,
            clock: clock,
            resolver: TransferEndpointResolverStub(.unavailable("held")),
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [60], maxDelay: 300))
        )
        try await engine.initialize()

        let futureRetry = wallNow.addingTimeInterval(60)
        let dueRetry = wallNow.addingTimeInterval(-1)
        let clockSkewRetry = wallNow.addingTimeInterval(600) // > maxDelay (300) => retryEligible

        // 1. Normal lane: fast path selects oldest (including equal-createdAt UUID tie-break) without sorting.
        let normalTiedOlder = Self.uuid(9_401)
        let normalTiedNewer = Self.uuid(9_402)
        let normalLater = Self.uuid(9_403)
        try await self.enqueueOrderedItem(on: engine, id: normalLater, source: "normal", createdAt: wallNow.addingTimeInterval(-10))
        try await self.enqueueOrderedItem(on: engine, id: normalTiedNewer, source: "normal", createdAt: wallNow.addingTimeInterval(-100))
        try await self.enqueueOrderedItem(on: engine, id: normalTiedOlder, source: "normal", createdAt: wallNow.addingTimeInterval(-100))

        // 2. Obsidian serial lanes across three vaults:
        //    - vault-ready: oldest eligible -> picked via fast path
        //    - vault-inflight: oldest in-flight -> blocks vault (no candidate)
        //    - vault-backed-off: oldest backed off even past orderedRetryLimit -> blocks vault (no candidate)
        let obsReadyOld = Self.uuid(9_410)
        let obsReadyNew = Self.uuid(9_411)
        try await self.enqueueOrderedItem(
            on: engine,
            id: obsReadyNew,
            source: "obsidian",
            createdAt: wallNow.addingTimeInterval(-20),
            meta: .object(["vaultID": .string("vault-ready")])
        )
        try await self.enqueueOrderedItem(
            on: engine,
            id: obsReadyOld,
            source: "obsidian",
            createdAt: wallNow.addingTimeInterval(-80),
            nextAttemptAt: dueRetry,
            meta: .object(["vaultID": .string("vault-ready")])
        )

        let obsInFlightHead = Self.uuid(9_412)
        let obsInFlightTail = Self.uuid(9_413)
        try await self.enqueueOrderedItem(
            on: engine,
            id: obsInFlightHead,
            source: "obsidian",
            createdAt: wallNow.addingTimeInterval(-90),
            meta: .object(["vaultID": .string("vault-inflight")])
        )
        try await self.enqueueOrderedItem(
            on: engine,
            id: obsInFlightTail,
            source: "obsidian",
            createdAt: wallNow.addingTimeInterval(-30),
            meta: .object(["vaultID": .string("vault-inflight")])
        )

        let obsBackoffHead = Self.uuid(9_414)
        let obsBackoffTail = Self.uuid(9_415)
        try await self.enqueueOrderedItem(
            on: engine,
            id: obsBackoffHead,
            source: "obsidian",
            createdAt: wallNow.addingTimeInterval(-90),
            nextAttemptAt: futureRetry,
            retryCount: TransferEngine.orderedRetryLimit + 2,
            meta: .object(["vaultID": .string("vault-backed-off")])
        )
        try await self.enqueueOrderedItem(
            on: engine,
            id: obsBackoffTail,
            source: "obsidian",
            createdAt: wallNow.addingTimeInterval(-30),
            meta: .object(["vaultID": .string("vault-backed-off")])
        )

        // 3. Non-obsidian lane with in-flight head -> fallback sort skips in-flight head & past-limit 2nd, picks 3rd.
        let inFlightHead = Self.uuid(9_420)
        let inFlightSecondPastLimit = Self.uuid(9_421)
        let inFlightThirdReady = Self.uuid(9_422)
        try await self.enqueueOrderedItem(on: engine, id: inFlightThirdReady, source: "inflight-multi", createdAt: wallNow.addingTimeInterval(-10))
        try await self.enqueueOrderedItem(
            on: engine,
            id: inFlightSecondPastLimit,
            source: "inflight-multi",
            createdAt: wallNow.addingTimeInterval(-50),
            nextAttemptAt: futureRetry,
            retryCount: TransferEngine.orderedRetryLimit
        )
        try await self.enqueueOrderedItem(on: engine, id: inFlightHead, source: "inflight-multi", createdAt: wallNow.addingTimeInterval(-100))

        // 4. Non-obsidian lane with in-flight head whose 2nd item is backed off below limit -> blocked.
        let inFlightBlockedHead = Self.uuid(9_423)
        let inFlightBlockedSecond = Self.uuid(9_424)
        let inFlightBlockedThird = Self.uuid(9_425)
        try await self.enqueueOrderedItem(on: engine, id: inFlightBlockedHead, source: "inflight-blocked", createdAt: wallNow.addingTimeInterval(-100))
        try await self.enqueueOrderedItem(
            on: engine,
            id: inFlightBlockedSecond,
            source: "inflight-blocked",
            createdAt: wallNow.addingTimeInterval(-50),
            nextAttemptAt: futureRetry,
            retryCount: TransferEngine.orderedRetryLimit - 1
        )
        try await self.enqueueOrderedItem(on: engine, id: inFlightBlockedThird, source: "inflight-blocked", createdAt: wallNow.addingTimeInterval(-10))

        // 5. Single-item lane whose only item is in-flight -> empty.
        let inFlightSolo = Self.uuid(9_426)
        try await self.enqueueOrderedItem(on: engine, id: inFlightSolo, source: "inflight-solo", createdAt: wallNow.addingTimeInterval(-40))

        // 6. Backed-off head BELOW orderedRetryLimit (combining persisted retryCount + in-memory attempts) -> fast-path skip.
        let belowLimitHead = Self.uuid(9_430)
        let belowLimitTail = Self.uuid(9_431)
        try await self.enqueueOrderedItem(
            on: engine,
            id: belowLimitHead,
            source: "below-limit",
            createdAt: wallNow.addingTimeInterval(-100),
            nextAttemptAt: futureRetry,
            retryCount: 1
        )
        try await self.enqueueOrderedItem(on: engine, id: belowLimitTail, source: "below-limit", createdAt: wallNow.addingTimeInterval(-20))

        // 7. Backed-off head AT orderedRetryLimit (1 persisted + (limit - 1) in-memory) -> fallback sort picks 2nd.
        let atLimitHead = Self.uuid(9_432)
        let atLimitSecond = Self.uuid(9_433)
        let atLimitThird = Self.uuid(9_434)
        try await self.enqueueOrderedItem(on: engine, id: atLimitThird, source: "at-limit", createdAt: wallNow.addingTimeInterval(-10))
        try await self.enqueueOrderedItem(
            on: engine,
            id: atLimitHead,
            source: "at-limit",
            createdAt: wallNow.addingTimeInterval(-100),
            nextAttemptAt: futureRetry,
            retryCount: 1
        )
        try await self.enqueueOrderedItem(on: engine, id: atLimitSecond, source: "at-limit", createdAt: wallNow.addingTimeInterval(-50))

        // 8. Backed-off head with laneHold == true ABOVE orderedRetryLimit -> fast-path skip blocks newer items.
        let laneHoldHead = Self.uuid(9_440)
        let laneHoldTail = Self.uuid(9_441)
        try await self.enqueueOrderedItem(
            on: engine,
            id: laneHoldHead,
            source: "lane-hold",
            createdAt: wallNow.addingTimeInterval(-100),
            nextAttemptAt: futureRetry,
            retryCount: TransferEngine.orderedRetryLimit + 5,
            meta: .object(["laneHold": .bool(true)])
        )
        try await self.enqueueOrderedItem(on: engine, id: laneHoldTail, source: "lane-hold", createdAt: wallNow.addingTimeInterval(-20))

        // 9. Clock-skew head (nextAttemptAt > wallNow + maxDelay) -> retryEligible fast-path selects head.
        let skewHead = Self.uuid(9_450)
        let skewTail = Self.uuid(9_451)
        try await self.enqueueOrderedItem(
            on: engine,
            id: skewHead,
            source: "clock-skew",
            createdAt: wallNow.addingTimeInterval(-100),
            nextAttemptAt: clockSkewRetry
        )
        try await self.enqueueOrderedItem(on: engine, id: skewTail, source: "clock-skew", createdAt: wallNow.addingTimeInterval(-20))

        // 10. Auth-held source and dropped head are excluded from candidates.
        let authHeldID = Self.uuid(9_460)
        try await self.enqueueOrderedItem(on: engine, id: authHeldID, source: "auth-held-src", createdAt: wallNow.addingTimeInterval(-50))
        let droppedHead = Self.uuid(9_461)
        let survivingTail = Self.uuid(9_462)
        try await self.enqueueOrderedItem(on: engine, id: droppedHead, source: "dropped-head-src", createdAt: wallNow.addingTimeInterval(-100))
        try await self.enqueueOrderedItem(on: engine, id: survivingTail, source: "dropped-head-src", createdAt: wallNow.addingTimeInterval(-20))

        let inFlightSet: Set<UUID> = [obsInFlightHead, inFlightHead, inFlightBlockedHead, inFlightSolo]
        let attemptCounts: [UUID: Int] = [
            belowLimitHead: TransferEngine.orderedRetryLimit - 2,
            atLimitHead: TransferEngine.orderedRetryLimit - 1,
        ]
        let authHeldSources: Set<String> = ["auth-held-src"]
        let droppedIDs: Set<UUID> = [droppedHead]
        await engine.setOrderingTestState(
            inFlight: inFlightSet,
            attemptCounts: attemptCounts,
            authHeldSources: authHeldSources,
            droppedItemIDs: droppedIDs
        )

        let actualIDs = Set(await engine.orderedCandidates(wallNow: wallNow).map(\.manifest.itemID))
        let queued = Array(await engine.queuedItems.values)
        let referenceIDs = Set(self.referenceFullSortOrderedCandidates(
            queuedItems: queued,
            inFlight: inFlightSet,
            droppedItemIDs: droppedIDs,
            authHeldSources: authHeldSources,
            attemptCounts: attemptCounts,
            wallNow: wallNow,
            maxDelay: 300
        ).map(\.manifest.itemID))

        let expectedIDs: Set<UUID> = [
            normalTiedOlder,
            obsReadyOld,
            inFlightThirdReady,
            atLimitSecond,
            skewHead,
            survivingTail,
        ]
        XCTAssertEqual(actualIDs, referenceIDs, "fast-path orderedCandidates must match full-sort reference exactly")
        XCTAssertEqual(actualIDs, expectedIDs)

        // Advance wallNow to futureRetry: backed-off lanes (including obsidian and laneHold) become eligible.
        let afterBackoffNow = futureRetry
        let actualAfterBackoff = Set(await engine.orderedCandidates(wallNow: afterBackoffNow).map(\.manifest.itemID))
        let referenceAfterBackoff = Set(self.referenceFullSortOrderedCandidates(
            queuedItems: queued,
            inFlight: inFlightSet,
            droppedItemIDs: droppedIDs,
            authHeldSources: authHeldSources,
            attemptCounts: attemptCounts,
            wallNow: afterBackoffNow,
            maxDelay: 300
        ).map(\.manifest.itemID))
        let expectedAfterBackoff: Set<UUID> = [
            normalTiedOlder,
            obsReadyOld,
            obsBackoffHead,
            inFlightSecondPastLimit,
            inFlightBlockedSecond,
            belowLimitHead,
            atLimitHead,
            laneHoldHead,
            skewHead,
            survivingTail,
        ]
        XCTAssertEqual(actualAfterBackoff, referenceAfterBackoff)
        XCTAssertEqual(actualAfterBackoff, expectedAfterBackoff)
    }

    func testItemSnapshotsFiltersSourceKeyAndMatchesUnfilteredOrderAcrossQueuedAndAttention() async throws {
        let clock = FakeTransferClock(wall: Self.baseDate)
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("item-snapshots-filter", isDirectory: true))

        // Interleave "share" and non-"share" items across both queuedItems and attentionItems,
        // including an identical createdAt tie-break across queued and attention items.
        let shareAttentionOldest = Self.uuid(9_501)
        let alphaQueuedEarly = Self.uuid(9_502)
        let shareQueuedTieA = Self.uuid(9_503)
        let shareAttentionTieB = Self.uuid(9_504)
        let betaAttentionMid = Self.uuid(9_505)
        let mobileQueuedMid = Self.uuid(9_506)
        let shareQueuedLatest = Self.uuid(9_507)
        let mobileAttentionLatest = Self.uuid(9_508)

        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: shareAttentionOldest,
            source: ObserverAudioTransferSource.share,
            createdAt: Self.baseDate.addingTimeInterval(-500)
        )
        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: shareAttentionTieB,
            source: ObserverAudioTransferSource.share,
            createdAt: Self.baseDate.addingTimeInterval(-300)
        )
        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: betaAttentionMid,
            source: "beta",
            createdAt: Self.baseDate.addingTimeInterval(-200)
        )
        _ = try self.seedAttentionItem(
            spool: spool,
            itemID: mobileAttentionLatest,
            source: ObserverAudioTransferSource.mobileSegment,
            createdAt: Self.baseDate.addingTimeInterval(-10)
        )

        let engine = self.makeEngine(
            spool: spool,
            clock: clock,
            resolver: TransferEndpointResolverStub(.unavailable("held"))
        )
        try await engine.initialize()

        // Enqueue queued items out of chronological order so itemSort ordering is exercised.
        _ = try await engine.enqueue(
            manifest: self.makeManifest(
                itemID: shareQueuedLatest,
                source: ObserverAudioTransferSource.share,
                createdAt: Self.baseDate.addingTimeInterval(-50)
            ),
            payloads: self.audioPayloads()
        )
        _ = try await engine.enqueue(
            manifest: self.makeManifest(
                itemID: mobileQueuedMid,
                source: ObserverAudioTransferSource.mobileSegment,
                createdAt: Self.baseDate.addingTimeInterval(-150)
            ),
            payloads: self.audioPayloads()
        )
        _ = try await engine.enqueue(
            manifest: self.makeManifest(
                itemID: shareQueuedTieA,
                source: ObserverAudioTransferSource.share,
                createdAt: Self.baseDate.addingTimeInterval(-300)
            ),
            payloads: self.audioPayloads()
        )
        _ = try await engine.enqueue(
            manifest: self.makeManifest(
                itemID: alphaQueuedEarly,
                source: "alpha",
                createdAt: Self.baseDate.addingTimeInterval(-400)
            ),
            payloads: self.audioPayloads()
        )

        let shareSnapshots = await engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.share)
        let alphaSnapshots = await engine.itemSnapshots(sourceKey: "alpha")
        let mobileSnapshots = await engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.mobileSegment)
        let emptySnapshots = await engine.itemSnapshots(sourceKey: "nonexistent")
        let allSnapshots = await engine.itemSnapshots(sourceKey: nil)
        let defaultSnapshots = await engine.itemSnapshots()

        XCTAssertEqual(allSnapshots, defaultSnapshots)
        XCTAssertEqual(
            shareSnapshots.map(\.itemID),
            [shareAttentionOldest, shareQueuedTieA, shareAttentionTieB, shareQueuedLatest]
        )
        XCTAssertEqual(
            shareSnapshots.map(\.state),
            [.attention, .queued, .attention, .queued]
        )
        XCTAssertEqual(
            shareSnapshots,
            allSnapshots.filter { $0.sourceKey == ObserverAudioTransferSource.share }
        )
        XCTAssertEqual(
            alphaSnapshots,
            allSnapshots.filter { $0.sourceKey == "alpha" }
        )
        XCTAssertEqual(
            mobileSnapshots,
            allSnapshots.filter { $0.sourceKey == ObserverAudioTransferSource.mobileSegment }
        )
        XCTAssertTrue(emptySnapshots.isEmpty)
        XCTAssertEqual(
            allSnapshots.map(\.itemID),
            [
                shareAttentionOldest,
                alphaQueuedEarly,
                shareQueuedTieA,
                shareAttentionTieB,
                betaAttentionMid,
                mobileQueuedMid,
                shareQueuedLatest,
                mobileAttentionLatest,
            ]
        )
    }
}

private extension TransferTests {
    static let baseDate = Date(timeIntervalSince1970: 1_713_624_000)

    func bodyData(_ payload: TransferBodyPayload) throws -> Data {
        switch payload {
        case .inMemory(let data):
            return data
        case .streamed(let streamed):
            return try streamed.materialize()
        }
    }

    func multipartEnvelope(_ body: Data, boundary: String) throws -> [String: Any] {
        let text = String(decoding: body, as: UTF8.self)
        let marker = "name=\"envelope\"\r\n\r\n"
        let start = try XCTUnwrap(text.range(of: marker)?.upperBound)
        let end = try XCTUnwrap(text[start...].range(of: "\r\n--\(boundary)")).lowerBound
        let data = Data(text[start..<end].utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func makeEngine(
        spool: TransferSpool? = nil,
        clock: FakeTransferClock = FakeTransferClock(wall: TransferTests.baseDate),
        resolver: any TransferEndpointResolver = TransferEndpointResolverStub(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))),
        pacer: TransferPacer = TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [0], maxDelay: 300)),
        diagnosticsSink: @escaping TransferDiagnosticSink = { _ in },
        statusMirror: TransferStatusMirror? = nil,
        conditions: (any TransferConditionsProviding)? = nil,
        dispatchPolicy: TransferDispatchPolicy = TransferDispatchPolicy(),
        maxConcurrent: Int = 3,
        loopback: LoopbackGuard = .shared,
        bodyBuilder: @escaping TransferBodyBuilder = DefaultTransferBodyBuilder.build,
        resumableImportProbe: (any ResumableImportCapabilityProbing)? = nil,
        journalDeliveries: JournalDeliveryRecord? = nil,
        statusCoalescingDelay: Duration = .milliseconds(250)
    ) -> TransferEngine {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransferURLProtocol.self]
        return TransferEngine(
            spool: spool ?? TransferSpool(rootURL: self.tempDirectory),
            transport: TransferTransport(sessionConfiguration: configuration, loopback: loopback),
            endpointResolver: resolver,
            pacer: pacer,
            clock: clock,
            diagnosticsSink: diagnosticsSink,
            statusMirror: statusMirror,
            conditions: conditions,
            dispatchPolicy: dispatchPolicy,
            maxConcurrent: maxConcurrent,
            bodyBuilder: bodyBuilder,
            resumableImportProbe: resumableImportProbe,
            journalDeliveries: journalDeliveries,
            statusCoalescingDelay: statusCoalescingDelay
        )
    }

    func enqueueOrderedItem(
        on engine: TransferEngine,
        id: UUID,
        source: String,
        createdAt: Date,
        nextAttemptAt: Date? = nil,
        retryCount: Int = 0,
        meta: JSONValue = .object(["kind": .string("test")])
    ) async throws {
        var manifest = self.makeManifest(
            itemID: id,
            source: source,
            createdAt: createdAt,
            nextAttemptAt: nextAttemptAt
        )
        manifest.retryCount = retryCount
        manifest.meta = meta
        _ = try await engine.enqueue(manifest: manifest, payloads: self.audioPayloads())
    }

    func referenceFullSortOrderedCandidates(
        queuedItems: [TransferStoredItem],
        inFlight: Set<UUID>,
        droppedItemIDs: Set<UUID>,
        authHeldSources: Set<String>,
        attemptCounts: [UUID: Int],
        wallNow: Date,
        maxDelay: TimeInterval
    ) -> [TransferStoredItem] {
        func laneKey(_ manifest: TransferManifest) -> String {
            if manifest.sourceKey == "glow" && manifest.isWatchGlow {
                return manifest.isOpusGlow ? "glow:opus" : "glow:watch"
            }
            if manifest.sourceKey == "obsidian" {
                if case .object(let fields) = manifest.meta {
                    if case .string(let id) = fields["vaultID"] { return "obsidian:\(id)" }
                    if case .string(let id) = fields["vault_id"] { return "obsidian:\(id)" }
                    if case .string(let id) = fields["vaultId"] { return "obsidian:\(id)" }
                }
                return "obsidian:"
            }
            return manifest.sourceKey
        }
        func isLaneHeld(_ item: TransferStoredItem) -> Bool {
            if case .object(let fields) = item.manifest.meta,
               case .bool(let held) = fields["laneHold"]
            {
                return held
            }
            return false
        }
        func itemSort(_ lhs: TransferStoredItem, _ rhs: TransferStoredItem) -> Bool {
            if lhs.manifest.createdAt == rhs.manifest.createdAt {
                return lhs.manifest.itemID.uuidString < rhs.manifest.itemID.uuidString
            }
            return lhs.manifest.createdAt < rhs.manifest.createdAt
        }

        let waiting = queuedItems
            .filter { !droppedItemIDs.contains($0.manifest.itemID) }
            .filter { !authHeldSources.contains($0.manifest.sourceKey) }
        var candidates: [TransferStoredItem] = []
        for lane in Dictionary(grouping: waiting, by: { laneKey($0.manifest) }).values {
            let ordered = lane.sorted(by: itemSort)
            if ordered.first?.manifest.sourceKey == "obsidian" {
                guard let first = ordered.first,
                      !inFlight.contains(first.manifest.itemID),
                      TransferClockMath.retryEligible(
                        nextAttemptAt: first.manifest.nextAttemptAt,
                        wallNow: wallNow,
                        maxDelay: maxDelay
                      )
                else { continue }
                candidates.append(first)
                continue
            }
            for item in ordered where !inFlight.contains(item.manifest.itemID) {
                if TransferClockMath.retryEligible(
                    nextAttemptAt: item.manifest.nextAttemptAt,
                    wallNow: wallNow,
                    maxDelay: maxDelay
                ) {
                    candidates.append(item)
                    break
                }
                let failures = item.manifest.retryCount + attemptCounts[item.manifest.itemID, default: 0]
                if isLaneHeld(item) || failures < TransferEngine.orderedRetryLimit {
                    break
                }
            }
        }
        return candidates
    }

    func makeManifest(
        itemID: UUID = UUID(),
        source: String = "alpha",
        createdAt: Date = TransferTests.baseDate,
        priority: TransferBasePriority = .normal,
        nextAttemptAt: Date? = nil
    ) -> TransferManifest {
        TransferManifest(
            itemID: itemID,
            source: source,
            createdAt: createdAt,
            priority: TransferPriorityInputs(basePriority: priority, sourceKey: source),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "audio",
                    kind: .audio,
                    relativePath: "audio.m4a",
                    filename: "audio.m4a",
                    contentType: "audio/mp4"
                ),
            ],
            endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest"),
            observerIngest: TransferObserverIngestMetadata(
                segment: "120000_3",
                day: "20260420",
                startedAt: createdAt,
                durationS: 3,
                sources: ["audio"],
                chunkIndex: 0,
                sessionID: itemID,
                modeRawValue: "meeting",
                segmentID: itemID,
                ingestProtocolVersion: 3
            ),
            meta: .object(["kind": .string("test")]),
            nextAttemptAt: nextAttemptAt
        )
    }

    func audioPayloads() -> [String: Data] {
        ["audio": Data("audio".utf8)]
    }

    func seedAttentionItem(
        spool: TransferSpool,
        itemID: UUID,
        source: String = "alpha",
        createdAt: Date = TransferTests.baseDate,
        now: Date = TransferTests.baseDate,
        retryCount: Int = 0,
        lastRetriedAt: Date? = nil
    ) throws -> TransferStoredItem {
        var manifest = self.makeManifest(itemID: itemID, source: source, createdAt: createdAt)
        manifest.retryCount = retryCount
        manifest.lastRetriedAt = lastRetriedAt
        let queued = try spool.commitStagedItem(
            itemID: spool.stage(manifest: manifest, payloads: self.audioPayloads()).item.manifest.itemID
        )
        return try spool.moveQueuedItemToAttention(
            queued,
            reason: "needs_attention",
            detail: "held",
            now: now
        )
    }

    /// An attention item carrying a journal's verdict, retried moments ago.
    func seedJournalVerdict(spool: TransferSpool, itemID: UUID, reason: String) throws {
        _ = try self.seedAttentionItem(spool: spool, itemID: itemID)
        let stored = try XCTUnwrap(try spool.initialize(now: Self.baseDate).attention.first { $0.manifest.itemID == itemID })
        _ = try spool.moveQueuedItemToAttention(
            spool.moveAttentionItemToQueued(stored, now: Self.baseDate),
            reason: reason,
            detail: "held",
            now: Self.baseDate
        )
    }

    func stagePredecessor(
        spool: TransferSpool,
        itemID: UUID,
        durableBytes: Data,
        cachedBytes: Data
    ) throws -> TransferStoredItem {
        var manifest = self.makeManifest(itemID: itemID)
        manifest.endpoint.path = "/app/observer/ingest"
        manifest.observerIngest?.ingestProtocolVersion = nil
        let staged = try spool.stage(manifest: manifest, payloads: ["audio": durableBytes])
        try spool.writeBodyCache(cachedBytes, for: staged.item)
        return staged.item
    }

    func waitFor(
        _ label: String,
        timeout: Duration = .seconds(2),
        condition: @escaping @Sendable () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(label)")
    }

    static func response(for request: URLRequest, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
    }

    static func uuid(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
    }

    static func boundaryItemID(from request: URLRequest) -> UUID? {
        guard let contentType = request.value(forHTTPHeaderField: "Content-Type"),
              let boundaryRange = contentType.range(of: "boundary=Boundary-")
        else {
            return nil
        }
        return UUID(uuidString: String(contentType[boundaryRange.upperBound...]))
    }

    func pathExists(containing needle: String, under root: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return false
        }
        for case let url as URL in enumerator where url.path.contains(needle) {
            return true
        }
        return false
    }
}

private enum TransferTransientStep: Sendable {
    case status(Int)
    case urlIssue(URLError.Code)
}

private struct TransferPolicyDispatch: Equatable, Sendable {
    var itemID: UUID
    var phase: String
}

private struct TransferPolicyDispatchState: Sendable {
    var dispatches: [TransferPolicyDispatch] = []
}

private final class MutableTransferConditionsProvider: TransferConditionsProviding, @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<TransferDispatchConditions>

    init(
        thermalState: ProcessInfo.ThermalState = .nominal,
        lowPowerModeEnabled: Bool = false,
        isExpensive: Bool = false,
        isConstrained: Bool = false
    ) {
        self.state = OSAllocatedUnfairLock(initialState: TransferDispatchConditions(
            thermalState: thermalState,
            lowPowerModeEnabled: lowPowerModeEnabled,
            isExpensive: isExpensive,
            isConstrained: isConstrained
        ))
    }

    func current() -> TransferDispatchConditions {
        self.state.withLock { $0 }
    }

    func update(
        thermalState: ProcessInfo.ThermalState? = nil,
        lowPowerModeEnabled: Bool? = nil,
        isExpensive: Bool? = nil,
        isConstrained: Bool? = nil
    ) {
        self.state.withLock { conditions in
            if let thermalState {
                conditions.thermalState = thermalState
            }
            if let lowPowerModeEnabled {
                conditions.lowPowerModeEnabled = lowPowerModeEnabled
            }
            if let isExpensive {
                conditions.isExpensive = isExpensive
            }
            if let isConstrained {
                conditions.isConstrained = isConstrained
            }
        }
    }
}

private enum DeliveredHookTestError: Error, Sendable {
    case failed
}

private actor HookGate {
    private var continuation: CheckedContinuation<Void, Never>?

    var isWaiting: Bool {
        self.continuation != nil
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func resume() {
        self.continuation?.resume()
        self.continuation = nil
    }
}

final class FakeTransferClock: TransferClock, @unchecked Sendable {
    private struct State {
        var wall: Date
        var sleepCallCount = 0
        var sleepDurations: [TimeInterval] = []
        var sleepers: [CheckedContinuation<Void, Never>] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    private let baseInstant = ContinuousClock.now

    init(wall: Date) {
        self.state = OSAllocatedUnfairLock(initialState: State(wall: wall))
    }

    var sleepCallCount: Int {
        self.state.withLock { $0.sleepCallCount }
    }

    var sleepDurations: [TimeInterval] {
        self.state.withLock { $0.sleepDurations }
    }

    func wallNow() -> Date {
        self.state.withLock { $0.wall }
    }

    func monotonicNow() -> ContinuousClock.Instant {
        self.baseInstant
    }

    func sleep(for duration: Duration) async {
        await withCheckedContinuation { continuation in
            self.state.withLock { state in
                state.sleepCallCount += 1
                state.sleepDurations.append(Self.seconds(from: duration))
                state.sleepers.append(continuation)
            }
        }
    }

    func advanceWall(by interval: TimeInterval) {
        self.state.withLock { $0.wall = $0.wall.addingTimeInterval(interval) }
    }

    func resumeSleeps() {
        let sleepers = self.state.withLock { state in
            let sleepers = state.sleepers
            state.sleepers = []
            return sleepers
        }
        for sleeper in sleepers {
            sleeper.resume()
        }
    }

    private static func seconds(from duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + (TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000)
    }
}

final class TransferEndpointResolverStub: TransferEndpointResolver, @unchecked Sendable {
    private struct State {
        var resolution: TransferEndpointResolution
        var descriptors: [TransferEndpointDescriptor] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ resolution: TransferEndpointResolution) {
        self.state = OSAllocatedUnfairLock(initialState: State(resolution: resolution))
    }

    var resolveCount: Int {
        self.state.withLock { $0.descriptors.count }
    }

    func resetResolveCount() {
        self.state.withLock { $0.descriptors = [] }
    }

    func setResolution(_ resolution: TransferEndpointResolution) {
        self.state.withLock { $0.resolution = resolution }
    }

    func resolve(_ descriptor: TransferEndpointDescriptor) async -> TransferEndpointResolution {
        self.state.withLock { state in
            state.descriptors.append(descriptor)
            return state.resolution
        }
    }
}

struct PathEndpointResolver: TransferEndpointResolver {
    let availablePaths: Set<String>

    func resolve(_ descriptor: TransferEndpointDescriptor) async -> TransferEndpointResolution {
        if self.availablePaths.contains(descriptor.path) {
            return .available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))
        }
        return .unavailable("held")
    }
}

private actor FirstResolveSuspendingResolver: TransferEndpointResolver {
    private var parked = false
    private var continuation: CheckedContinuation<Void, Never>?

    func waitUntilParked() async {
        while !self.parked {
            await Task.yield()
        }
    }

    func resumeAvailable() {
        self.continuation?.resume()
        self.continuation = nil
    }

    func resolve(_ descriptor: TransferEndpointDescriptor) async -> TransferEndpointResolution {
        guard !self.parked else {
            return .available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))
        }
        self.parked = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
        return .available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))
    }
}

private actor SecondResolveSuspendingResolver: TransferEndpointResolver {
    private var resolveCount = 0
    private var parked = false
    private var continuation: CheckedContinuation<Void, Never>?

    func waitUntilParked() async {
        while !self.parked {
            await Task.yield()
        }
    }

    func resumeUnavailable() {
        self.continuation?.resume()
        self.continuation = nil
    }

    func resolve(_ descriptor: TransferEndpointDescriptor) async -> TransferEndpointResolution {
        self.resolveCount += 1
        guard self.resolveCount > 1 else {
            return .available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))
        }
        self.parked = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
        return .unavailable("held")
    }
}

private actor BlockedUnavailableResolver: TransferEndpointResolver {
    private var count = 0
    private var blocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var resolveCount: Int {
        self.count
    }

    func resetResolveCount() {
        self.count = 0
    }

    func setBlocked(_ blocked: Bool) {
        self.blocked = blocked
        guard !blocked else { return }
        let waiters = self.waiters
        self.waiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    func resolve(_ descriptor: TransferEndpointDescriptor) async -> TransferEndpointResolution {
        self.count += 1
        if self.blocked {
            await withCheckedContinuation { continuation in
                self.waiters.append(continuation)
            }
        }
        return .unavailable("held")
    }
}

private final class CountingTransferFileSystem: TransferFileSystem, @unchecked Sendable {
    private let fileManager = FileManager.default
    private let enumerationCountBox = OSAllocatedUnfairLock<Int>(initialState: 0)
    private let dataReadURLsBox = OSAllocatedUnfairLock<[URL]>(initialState: [])

    var enumerationCount: Int {
        self.enumerationCountBox.withLock { $0 }
    }

    var dataReadURLs: [URL] {
        self.dataReadURLsBox.withLock { $0 }
    }

    func resetEnumerationCount() {
        self.enumerationCountBox.withLock { $0 = 0 }
    }

    func resetDataReadURLs() {
        self.dataReadURLsBox.withLock { $0 = [] }
    }

    func fileExists(atPath path: String) -> Bool {
        self.fileManager.fileExists(atPath: path)
    }

    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try self.fileManager.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }

    func contentsOfDirectory(at url: URL) throws -> [URL] {
        self.enumerationCountBox.withLock { $0 += 1 }
        return try self.fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
    }

    func flush(_ url: URL) throws {
        try FileFlush.flush(url)
    }

    func removeItem(at url: URL) throws {
        try self.fileManager.removeItem(at: url)
    }

    func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        try self.fileManager.moveItem(at: sourceURL, to: destinationURL)
    }

    func replaceItem(at originalURL: URL, withItemAt newURL: URL) throws {
        _ = try self.fileManager.replaceItemAt(originalURL, withItemAt: newURL)
    }

    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
        try data.write(to: url, options: options)
    }

    func data(contentsOf url: URL) throws -> Data {
        self.dataReadURLsBox.withLock { $0.append(url) }
        return try Data(contentsOf: url)
    }

    func byteCount(at url: URL) throws -> Int {
        let attributes = try self.fileManager.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else {
            throw CocoaError(.fileReadUnknown)
        }
        return size.intValue
    }

    func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { return }
            try consume(data)
        }
    }
}

final class FailingManifestWriteFileSystem: TransferFileSystem, @unchecked Sendable {
    private let fileManager = FileManager.default
    private let failBox = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let failingItemIDBox = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    var failManifestWrites: Bool {
        get { self.failBox.withLock { $0 } }
        set { self.failBox.withLock { $0 = newValue } }
    }

    var failingManifestItemID: UUID? {
        get { self.failingItemIDBox.withLock { $0 } }
        set { self.failingItemIDBox.withLock { $0 = newValue } }
    }

    func fileExists(atPath path: String) -> Bool {
        self.fileManager.fileExists(atPath: path)
    }

    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try self.fileManager.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }

    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try self.fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
    }

    func flush(_ url: URL) throws {
        try FileFlush.flush(url)
    }

    func removeItem(at url: URL) throws {
        try self.fileManager.removeItem(at: url)
    }

    func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        try self.fileManager.moveItem(at: sourceURL, to: destinationURL)
    }

    func replaceItem(at originalURL: URL, withItemAt newURL: URL) throws {
        _ = try self.fileManager.replaceItemAt(originalURL, withItemAt: newURL)
    }

    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
        let failingItemID = self.failingManifestItemID
        let shouldFail = self.failBox.withLock { failManifestWrites in
            guard failManifestWrites, url.lastPathComponent.hasPrefix(".manifest-") else {
                return false
            }
            if let failingItemID,
               url.deletingLastPathComponent().lastPathComponent != failingItemID.uuidString
            {
                return false
            }
            failManifestWrites = false
            return true
        }
        if shouldFail {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: options)
    }

    func data(contentsOf url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func byteCount(at url: URL) throws -> Int {
        let attributes = try self.fileManager.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else {
            throw CocoaError(.fileReadUnknown)
        }
        return size.intValue
    }

    func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { return }
            try consume(data)
        }
    }
}

/// Refuses every write into the chosen items' folders, as storage does for an item it has no room for.
private final class FullStorageFileSystem: TransferFileSystem, @unchecked Sendable {
    /// Far more than any test needs. An engine that retries without a wait runs into it and stops,
    /// so its test fails instead of filling memory.
    private static let refusalLimit = 300

    private struct State {
        var fullFor: Set<UUID> = []
        var refusals = 0
        var refusedBodyWrites = 0
    }

    private let base = FoundationTransferFileSystem()
    private let state = OSAllocatedUnfairLock(initialState: State())

    var fullFor: Set<UUID> {
        get { self.state.withLock { $0.fullFor } }
        set { self.state.withLock { $0.fullFor = newValue } }
    }

    var refusedBodyWrites: Int { self.state.withLock { $0.refusedBodyWrites } }

    private func refuseIfFull(_ url: URL) throws {
        let folder = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent)
        let refused = self.state.withLock { state in
            guard let folder, state.fullFor.contains(folder), state.refusals < Self.refusalLimit else { return false }
            state.refusals += 1
            if url.lastPathComponent == TransferSpool.bodyUploadFilename { state.refusedBodyWrites += 1 }
            return true
        }
        if refused { throw CocoaError(.fileWriteOutOfSpace) }
    }

    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
        try self.refuseIfFull(url)
        try self.base.write(data, to: url, options: options)
    }

    func fileExists(atPath path: String) -> Bool { self.base.fileExists(atPath: path) }
    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try self.base.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }
    func contentsOfDirectory(at url: URL) throws -> [URL] { try self.base.contentsOfDirectory(at: url) }
    func flush(_ url: URL) throws {
        try self.base.flush(url)
    }

    func removeItem(at url: URL) throws { try self.base.removeItem(at: url) }
    func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        try self.base.moveItem(at: sourceURL, to: destinationURL)
    }
    func replaceItem(at originalURL: URL, withItemAt newURL: URL) throws {
        try self.base.replaceItem(at: originalURL, withItemAt: newURL)
    }
    func data(contentsOf url: URL) throws -> Data { try self.base.data(contentsOf: url) }
    func byteCount(at url: URL) throws -> Int { try self.base.byteCount(at: url) }
    func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws {
        try self.base.readChunks(at: url, chunkSize: chunkSize, consume)
    }
}

private struct ForcedMoveFailure: Error, CustomStringConvertible, Sendable {
    var description: String {
        "forced move failure"
    }
}

private final class FailingMoveTransferFileSystem: TransferFileSystem, @unchecked Sendable {
    private let fileManager = FileManager.default
    private let failingPartFilename: String

    init(failingPartFilename: String) {
        self.failingPartFilename = failingPartFilename
    }

    func fileExists(atPath path: String) -> Bool {
        self.fileManager.fileExists(atPath: path)
    }

    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try self.fileManager.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }

    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try self.fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
    }

    func flush(_ url: URL) throws {
        try FileFlush.flush(url)
    }

    func removeItem(at url: URL) throws {
        try self.fileManager.removeItem(at: url)
    }

    func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        if destinationURL.lastPathComponent == self.failingPartFilename {
            throw ForcedMoveFailure()
        }
        try self.fileManager.moveItem(at: sourceURL, to: destinationURL)
    }

    func replaceItem(at originalURL: URL, withItemAt newURL: URL) throws {
        _ = try self.fileManager.replaceItemAt(originalURL, withItemAt: newURL)
    }

    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
        try data.write(to: url, options: options)
    }

    func data(contentsOf url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func byteCount(at url: URL) throws -> Int {
        let attributes = try self.fileManager.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else {
            throw CocoaError(.fileReadUnknown)
        }
        return size.intValue
    }

    func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { return }
            try consume(data)
        }
    }
}

final class BlockingHashFileSystem: TransferFileSystem, @unchecked Sendable {
    private let underlying = FoundationTransferFileSystem()
    private let continuationBox = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
    private let enteredBox = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let blockedBox = OSAllocatedUnfairLock<Bool>(initialState: true)

    var isEntered: Bool {
        self.enteredBox.withLock { $0 }
    }

    func unblock() {
        self.blockedBox.withLock { $0 = false }
        let cont = self.continuationBox.withLock { continuation -> CheckedContinuation<Void, Never>? in
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume()
    }

    func fileExists(atPath path: String) -> Bool {
        self.underlying.fileExists(atPath: path)
    }

    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try self.underlying.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }

    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try self.underlying.contentsOfDirectory(at: url)
    }

    func flush(_ url: URL) throws {
        try self.underlying.flush(url)
    }

    func removeItem(at url: URL) throws {
        try self.underlying.removeItem(at: url)
    }

    func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        try self.underlying.moveItem(at: sourceURL, to: destinationURL)
    }

    func replaceItem(at originalURL: URL, withItemAt newURL: URL) throws {
        try self.underlying.replaceItem(at: originalURL, withItemAt: newURL)
    }

    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
        try self.underlying.write(data, to: url, options: options)
    }

    func data(contentsOf url: URL) throws -> Data {
        try self.underlying.data(contentsOf: url)
    }

    func byteCount(at url: URL) throws -> Int {
        try self.underlying.byteCount(at: url)
    }

    func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws {
        try self.underlying.readChunks(at: url, chunkSize: chunkSize, consume)
    }

    func readForHash(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) async throws {
        let isBlocked = self.blockedBox.withLock { $0 }
        if isBlocked {
            self.enteredBox.withLock { $0 = true }
            await withCheckedContinuation { continuation in
                self.continuationBox.withLock { $0 = continuation }
            }
        }
        try self.underlying.readChunks(at: url, chunkSize: chunkSize, consume)
    }
}

final class TransferURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data) throws -> (HTTPURLResponse, Data)?

    private static let handlerBox = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    private static let requestsBox = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private static let bodiesBox = OSAllocatedUnfairLock<[Data]>(initialState: [])
    private static let heldBox = OSAllocatedUnfairLock<[TransferURLProtocol]>(initialState: [])
    private var capturedBody = Data()

    static var handler: Handler? {
        get { self.handlerBox.withLock { $0 } }
        set { self.handlerBox.withLock { $0 = newValue } }
    }

    static var requests: [URLRequest] {
        self.requestsBox.withLock { $0 }
    }

    static var bodies: [Data] {
        self.bodiesBox.withLock { $0 }
    }

    static func reset() {
        self.handler = nil
        self.requestsBox.withLock { $0 = [] }
        self.bodiesBox.withLock { $0 = [] }
        self.heldBox.withLock { $0 = [] }
    }

    static func hold(_ request: URLRequest) -> (HTTPURLResponse, Data)? {
        nil
    }

    static func completeHeld(
        _ count: Int = 1,
        statusCode: Int = 200,
        data: Data? = nil
    ) {
        let held = self.heldBox.withLock { protocols -> [TransferURLProtocol] in
            let completeCount = min(count, protocols.count)
            let completed = Array(protocols.prefix(completeCount))
            protocols.removeFirst(completeCount)
            return completed
        }
        for urlProtocol in held {
            let responseData: Data
            if let data {
                responseData = data
            } else {
                let body = urlProtocol.capturedBody
                responseData = transferTestMatchingReceipt(
                    body: body,
                    contentType: urlProtocol.request.value(forHTTPHeaderField: "Content-Type"),
                    status: statusCode == 200 ? "ok" : "failed"
                )
            }
            urlProtocol.complete(statusCode: statusCode, data: responseData)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "127.0.0.1"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.requestsBox.withLock { $0.append(self.request) }
        let body = Self.bodyData(from: self.request)
        self.capturedBody = body
        Self.bodiesBox.withLock { $0.append(body) }

        guard let handler = Self.handler else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        do {
            guard let (response, data) = try handler(self.request, body) else {
                Self.heldBox.withLock { $0.append(self) }
                return
            }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        } catch {
            self.client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private func complete(statusCode: Int, data: Data) {
        guard let response = HTTPURLResponse(
            url: self.request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        ) else {
            return
        }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: data)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    private static func bodyData(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4_096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while true {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private extension TransferEngine {
    func setOrderingTestState(
        inFlight: Set<UUID> = [],
        attemptCounts: [UUID: Int] = [:],
        authHeldSources: Set<String> = [],
        droppedItemIDs: Set<UUID> = []
    ) {
        self.inFlight = inFlight
        self.attemptCountByItemID = attemptCounts
        self.authHeldSources = authHeldSources
        self.droppedItemIDs = droppedItemIDs
    }
}

private actor FixedResumableCapabilityProbe: ResumableImportCapabilityProbing {
    private let result: ResumableImportCapabilityResult

    init(result: ResumableImportCapabilityResult) {
        self.result = result
    }

    func capability(
        for endpoint: TransferResolvedEndpoint,
        journalVersion: String?
    ) async -> ResumableImportCapabilityResult {
        self.result
    }

    func markUnsupported(
        for endpoint: TransferResolvedEndpoint,
        journalVersion: String?
    ) async {}

    func invalidate() async {}
}
