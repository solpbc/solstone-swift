// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import UniformTypeIdentifiers
import XCTest

nonisolated final class ShareImportSaveBodyTests: XCTestCase {
    private var tempDirectory = FileManager.default.temporaryDirectory

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareImportSaveBodyTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        TransferURLProtocol.reset()
    }

    override func tearDown() {
        TransferURLProtocol.reset()
        try? FileManager.default.removeItem(at: self.tempDirectory)
        super.tearDown()
    }

    @MainActor
    func testSaveBodiesMatchGoldenFixturesAfterBoundaryNormalization() throws {
        for name in ["quick-text", "jpeg", "pdf", "m4a"] {
            let fixture = try self.fixture(named: name)
            let expected = try Data(contentsOf: try self.fixtureURL(name: name, suffix: "save.body"))
            let payload = try self.payload(fromSaveBody: expected, fixture: fixture)
            let kind: TransferPayloadKind = fixture.source == "quick" ? .text : .file
            let item = try self.storedItem(fixture: fixture, payload: payload, kind: kind, phase: .savePending)

            let actual = try self.bodyData(ShareImportSaveBody.build(
                item: item.item,
                spool: item.spool
            ))

            XCTAssertEqual(
                self.normalizedSaveBody(actual, itemID: fixture.itemID),
                self.normalizedSaveBody(expected, itemID: fixture.itemID),
                name
            )
        }
    }

    @MainActor
    func testStartBodiesMatchGoldenFixturesExactly() throws {
        for name in ["quick-text", "jpeg", "pdf", "m4a"] {
            let fixture = try self.fixture(named: name)
            let expected = try Data(contentsOf: try self.fixtureURL(name: name, suffix: "start.body"))
            let saveBody = try Data(contentsOf: try self.fixtureURL(name: name, suffix: "save.body"))
            let payload = try self.payload(fromSaveBody: saveBody, fixture: fixture)
            let kind: TransferPayloadKind = fixture.source == "quick" ? .text : .file
            let item = try self.storedItem(fixture: fixture, payload: payload, kind: kind, phase: .startPending)

            let actual = try self.bodyData(DefaultTransferBodyBuilder.build(item: item.item, spool: item.spool))

            XCTAssertEqual(actual, expected, name)
        }
    }

    @MainActor
    func testFileSaveBodyLengthEqualsWrappingPlusPayload() throws {
        let payload = Data(repeating: 0x61, count: 8_192)
        let item = try self.storedFileItem(payload: payload)
        let wrapping = try ShareImportSaveBody.fileWrappingByteCount(item: item.item)
        XCTAssertGreaterThan(payload.count, wrapping)

        let built = try ShareImportSaveBody.build(
            item: item.item,
            spool: item.spool
        )
        guard case .streamed(let streamed) = built else {
            XCTFail("expected streamed file body")
            return
        }
        XCTAssertEqual(streamed.contentLength, Int64(wrapping + payload.count))
        XCTAssertEqual(try streamed.materialize().count, wrapping + payload.count)
        XCTAssertFalse(item.spool.bodyCacheExists(for: item.item))
    }

    @MainActor
    func testFileSaveBodyDoesNotSlurpPayload() throws {
        let payload = Data(repeating: 0x62, count: 8_192)
        let fileSystem = WrappingBudgetTransferFileSystem()
        let spool = TransferSpool(
            rootURL: self.tempDirectory.appendingPathComponent("stream-\(UUID().uuidString)", isDirectory: true),
            fileSystem: fileSystem
        )
        let itemID = UUID(uuidString: "00000000-0000-0000-0000-000000000701")!
        let manifest = self.fileManifest(itemID: itemID)
        let staged = try spool.stage(manifest: manifest, payloads: ["file": payload])
        let item = try spool.commitStagedItem(itemID: staged.item.manifest.itemID)
        let wrapping = try ShareImportSaveBody.fileWrappingByteCount(item: item)
        fileSystem.wrappingBudget = wrapping
        XCTAssertGreaterThan(payload.count, wrapping)

        let built = try ShareImportSaveBody.build(
            item: item,
            spool: spool
        )
        guard case .streamed(let streamed) = built else {
            XCTFail("expected streamed file body")
            return
        }
        XCTAssertEqual(streamed.contentLength, Int64(wrapping + payload.count))
        XCTAssertEqual(fileSystem.payloadDataReads, 0)
        XCTAssertEqual(fileSystem.overBudgetAppends, 0)
        XCTAssertEqual(fileSystem.streamedPayloadAppends, 0)
        XCTAssertFalse(spool.bodyCacheExists(for: item))
    }

    @MainActor
    func testAdoptedSaveBodyClientItemIDMatchesGoldenFixtureBytes() async throws {
        let fixture = try self.fixture(named: "quick-text")
        let itemID = try XCTUnwrap(UUID(uuidString: fixture.itemID))
        let storeRoot = self.tempDirectory.appendingPathComponent("ImportQueue", isDirectory: true)
        let store = ShareImportStore(cacheRootURL: storeRoot, now: { Self.baseDate })
        _ = try ShareImportLegacyTestSupport.writeLegacyItem(
            root: storeRoot,
            itemID: itemID,
            source: fixture.source,
            raw: Data("adopted quick text".utf8),
            contentType: fixture.descriptorContentType,
            requestFilename: fixture.descriptorFilename,
            originalFilename: fixture.originalFilename
        )
        TransferURLProtocol.handler = { request, _ in
            (
                transferTestResponse(for: request, statusCode: 200),
                Data(#"{"recommended_action":"do_not_start","path":"/fixture/adopted","timestamp":"2026-07-09T00:00:00Z"}"#.utf8)
            )
        }
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("Transfers", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))),
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [0], maxDelay: 300)),
            clock: FakeTransferClock(wall: Self.baseDate),
            bodyBuilder: { item, spool in
                if item.manifest.saveThenStart?.phase == .savePending {
                    return try ShareImportSaveBody.build(item: item, spool: spool)
                }
                return try DefaultTransferBodyBuilder.build(item: item, spool: spool)
            }
        )
        try await engine.start()

        let unresolved = await store.adoptToTransfer(
            engine: engine,
            diagnosticLog: nil,
            quarantineRootURL: self.tempDirectory.appendingPathComponent("TransferQuarantine", isDirectory: true)
        )
        XCTAssertEqual(unresolved, 0)
        try await transferTestWaitFor("adopted share save body") {
            TransferURLProtocol.bodies.count == 1
        }

        let expected = try Data(contentsOf: try self.fixtureURL(name: "quick-text", suffix: "save.body"))
        let expectedClientItemID = try XCTUnwrap(self.multipartValue(named: "client_item_id", in: expected))
        let actualClientItemID = try XCTUnwrap(self.multipartValue(named: "client_item_id", in: TransferURLProtocol.bodies[0]))
        XCTAssertEqual(actualClientItemID, expectedClientItemID)
        XCTAssertEqual(actualClientItemID, fixture.itemID.lowercased())
    }

    @MainActor
    func testAdoptedWebPageSaveBodyUsesQuickTextPart() async throws {
        let storeRoot = self.tempDirectory.appendingPathComponent("WebPageQueue", isDirectory: true)
        let store = ShareImportStore(cacheRootURL: storeRoot, now: { Self.baseDate })
        let coordinator = ShareImportCoordinator(queue: store)
        let payload: NSDictionary = [
            NSExtensionJavaScriptPreprocessingResultsKey: [
                "URL": "https://example.invalid/order",
                "title": "Order confirmed",
                "selection": "",
                "text": "Pickup at 6pm",
                "truncated": false,
            ] as NSDictionary,
        ]
        let plistProvider = NSItemProvider(item: payload, typeIdentifier: UTType.propertyList.identifier)
        let item = NSExtensionItem()
        item.attachments = [plistProvider]
        let outcomes = await coordinator.accept(item: ShareExtensionItem(item))
        guard case .success(let itemID)? = outcomes.first?.result else {
            return XCTFail("Expected staged web page")
        }

        TransferURLProtocol.handler = { request, _ in
            (
                transferTestResponse(for: request, statusCode: 200),
                Data(#"{"recommended_action":"do_not_start","path":"/fixture/page","timestamp":"2026-07-09T00:00:00Z"}"#.utf8)
            )
        }
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent("WebPageTransfers", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))),
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [0], maxDelay: 300)),
            clock: FakeTransferClock(wall: Self.baseDate),
            bodyBuilder: { stored, spool in
                if stored.manifest.saveThenStart?.phase == .savePending {
                    return try ShareImportSaveBody.build(item: stored, spool: spool)
                }
                return try DefaultTransferBodyBuilder.build(item: stored, spool: spool)
            }
        )
        try await engine.start()

        let unresolved = await store.adoptToTransfer(
            engine: engine,
            diagnosticLog: nil,
            quarantineRootURL: self.tempDirectory.appendingPathComponent("WebPageQuarantine", isDirectory: true)
        )
        XCTAssertEqual(unresolved, 0)
        try await transferTestWaitFor("adopted web page save body") {
            TransferURLProtocol.bodies.count == 1
        }
        let body = TransferURLProtocol.bodies[0]
        let bodyText = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(bodyText.contains("Content-Disposition: form-data; name=\"text\"\r\n\r\n"))
        XCTAssertFalse(bodyText.contains("name=\"file\""))
        XCTAssertEqual(self.multipartValue(named: "text", in: body), "Order confirmed\nhttps://example.invalid/order\n\nPickup at 6pm")
        XCTAssertEqual(self.multipartValue(named: "client_item_id", in: body), itemID.uuidString.lowercased())
    }

    func testSaveBodyIncludesCapturedAtAndExactWrappingByteCount() throws {
        let itemID = UUID(uuidString: "00000000-0000-0000-0000-000000000799")!
        let payload = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let fields = ShareImportTransferMetadata.Fields(
            basis: "file",
            contentType: "public.jpeg",
            targetJournal: "journal-1",
            filename: "IMG_4821.jpg",
            originApp: nil,
            itemTime: "2026-11-11T23:30:00Z",
            bytes: Int64(payload.count),
            requestSource: "file",
            capturedAt: "2026-11-12T08:30:00+09:00"
        )
        let manifest = TransferManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(timeIntervalSince1970: 1_783_536_000),
            priority: TransferPriorityInputs(basePriority: .normal, sourceKey: ObserverAudioTransferSource.share),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "raw.bin",
                    filename: "image.jpg",
                    contentType: "image/jpeg"
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .saveThenStart,
                path: ImporterServerURL.savePath,
                startPath: ImporterServerURL.startPath
            ),
            meta: ShareImportTransferMetadata.meta(fields: fields),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent(itemID.uuidString, isDirectory: true))
        let staged = try spool.stage(manifest: manifest, payloads: ["file": payload])
        let item = try spool.commitStagedItem(itemID: staged.item.manifest.itemID)

        let built = try ShareImportSaveBody.build(item: item, spool: spool)
        let data = try self.bodyData(built)
        let wrappingBytes = try ShareImportSaveBody.fileWrappingByteCount(item: item)
        XCTAssertEqual(data.count, wrappingBytes + payload.count)
        XCTAssertEqual(self.multipartValue(named: "captured_at", in: data), "2026-11-12T08:30:00+09:00")
    }

    func testHandedOffSaveBodyCarriesAreaAndWholeContext() throws {
        let itemID = UUID(uuidString: "00000000-0000-0000-0000-000000000800")!
        let payload = Data("conformance".utf8)
        let context = #"{"future":{"preserve":true},"setting":"host conformance"}"#
        let fields = ShareImportTransferMetadata.Fields(
            basis: "file",
            contentType: "public.zip-archive",
            targetJournal: "",
            filename: "chatgpt-export.zip",
            originApp: nil,
            itemTime: "2026-11-20T23:30:00Z",
            bytes: Int64(payload.count),
            requestSource: "file",
            importArea: "chatgpt",
            importContext: context
        )
        let manifest = TransferManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(timeIntervalSince1970: 1_783_536_000),
            priority: TransferPriorityInputs(basePriority: .normal, sourceKey: ObserverAudioTransferSource.share),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "raw.bin",
                    filename: "chatgpt-export.zip",
                    contentType: "application/zip"
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .saveThenStart,
                path: ImporterServerURL.savePath,
                startPath: ImporterServerURL.startPath
            ),
            meta: ShareImportTransferMetadata.meta(fields: fields),
            saveThenStart: TransferSaveThenStartState(phase: .savePending)
        )
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent(itemID.uuidString, isDirectory: true))
        let staged = try spool.stage(manifest: manifest, payloads: ["file": payload])
        let item = try spool.commitStagedItem(itemID: staged.item.manifest.itemID)

        let data = try self.bodyData(try ShareImportSaveBody.build(item: item, spool: spool))
        XCTAssertEqual(self.multipartValue(named: "area", in: data), "chatgpt")
        XCTAssertEqual(self.multipartValue(named: "context", in: data), context)
        XCTAssertEqual(self.multipartValue(named: "imported_via", in: data), "ios")
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#"filename="chatgpt-export.zip""#))
    }

    private func bodyData(_ payload: TransferBodyPayload) throws -> Data {
        switch payload {
        case .inMemory(let data):
            return data
        case .written(let url, _):
            return try Data(contentsOf: url)
        case .streamed(let streamed):
            return try streamed.materialize()
        }
    }

    private func storedFileItem(payload: Data) throws -> (spool: TransferSpool, item: TransferStoredItem) {
        let itemID = UUID(uuidString: "00000000-0000-0000-0000-000000000702")!
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent(itemID.uuidString, isDirectory: true))
        let staged = try spool.stage(manifest: self.fileManifest(itemID: itemID), payloads: ["file": payload])
        return (spool, try spool.commitStagedItem(itemID: staged.item.manifest.itemID))
    }

    private func fileManifest(itemID: UUID) -> TransferManifest {
        TransferManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(timeIntervalSince1970: 1_783_536_000),
            priority: TransferPriorityInputs(basePriority: .normal, sourceKey: ObserverAudioTransferSource.share),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: "file",
                    kind: .file,
                    relativePath: "raw.bin",
                    filename: "document.pdf",
                    contentType: "application/pdf"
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

    private func storedItem(
        fixture: ShareImportBodyFixtureMetadata,
        payload: Data,
        kind: TransferPayloadKind,
        phase: TransferSaveThenStartPhase
    ) throws -> (spool: TransferSpool, item: TransferStoredItem) {
        let itemID = try XCTUnwrap(UUID(uuidString: fixture.itemID))
        let partID = kind == .text ? "text" : "file"
        let state: TransferSaveThenStartState
        switch phase {
        case .savePending:
            state = TransferSaveThenStartState(phase: .savePending)
        case .startPending:
            state = TransferSaveThenStartState(
                phase: .startPending,
                savedPath: fixture.savePath,
                savedTimestamp: fixture.saveTimestamp,
                recommendedAction: TransferRecommendedAction.start.rawValue
            )
        }
        let manifest = TransferManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.share,
            createdAt: Date(timeIntervalSince1970: 1_783_536_000),
            priority: TransferPriorityInputs(basePriority: .normal, sourceKey: ObserverAudioTransferSource.share),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: partID,
                    kind: kind,
                    relativePath: "raw.bin",
                    filename: fixture.descriptorFilename,
                    contentType: fixture.descriptorContentType
                ),
            ],
            endpoint: TransferEndpointDescriptor(
                destinationKind: .saveThenStart,
                path: ImporterServerURL.savePath,
                startPath: ImporterServerURL.startPath
            ),
            saveThenStart: state
        )
        let spool = TransferSpool(rootURL: self.tempDirectory.appendingPathComponent(fixture.itemID, isDirectory: true))
        let staged = try spool.stage(manifest: manifest, payloads: [partID: payload])
        return (spool, try spool.commitStagedItem(itemID: staged.item.manifest.itemID))
    }

    private func payload(fromSaveBody body: Data, fixture: ShareImportBodyFixtureMetadata) throws -> Data {
        let boundary = "Boundary-\(fixture.itemID)"
        let marker: Data
        if fixture.source == "quick" {
            marker = Data("Content-Disposition: form-data; name=\"text\"\r\n\r\n".utf8)
        } else {
            marker = Data(
                "Content-Disposition: form-data; name=\"file\"; filename=\"\(fixture.descriptorFilename)\"\r\nContent-Type: \(fixture.descriptorContentType)\r\n\r\n".utf8
            )
        }
        let startRange = try XCTUnwrap(body.range(of: marker), fixture.itemID)
        let payloadStart = startRange.upperBound
        let endMarker = Data("\r\n--\(boundary)".utf8)
        let payloadEnd = try XCTUnwrap(body[payloadStart...].range(of: endMarker)?.lowerBound, fixture.itemID)
        return Data(body[payloadStart..<payloadEnd])
    }

    private func normalizedSaveBody(_ body: Data, itemID: String) -> Data {
        var result = body
        let replacement = Data("Boundary-NORMALIZED".utf8)
        for token in ["Boundary-\(itemID)", "Boundary-\(itemID.uppercased())"] {
            let needle = Data(token.utf8)
            while let range = result.range(of: needle) {
                result.replaceSubrange(range, with: replacement)
            }
        }
        return result
    }

    private func fixture(named name: String) throws -> ShareImportBodyFixtureMetadata {
        let data = try Data(contentsOf: try self.fixtureURL(name: name, suffix: "metadata.json"))
        return try JSONDecoder().decode(ShareImportBodyFixtureMetadata.self, from: data)
    }

    private func fixtureURL(name: String, suffix: String) throws -> URL {
        let resourceName = "\(name).\(suffix)"
        let resourceURL = try XCTUnwrap(Bundle(for: Self.self).resourceURL, "test bundle resources are unavailable")
        let rootCandidate = resourceURL.appendingPathComponent(resourceName, isDirectory: false)
        if FileManager.default.fileExists(atPath: rootCandidate.path) {
            return rootCandidate
        }
        for directory in ["ShareImportBodies", "Fixtures/ShareImportBodies"] {
            let candidate = resourceURL
                .appendingPathComponent(directory, isDirectory: true)
                .appendingPathComponent(resourceName, isDirectory: false)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        throw ShareImportFixtureError.missingFixture(resourceName)
    }

    private static let baseDate = Date(timeIntervalSince1970: 1_783_536_000)
}

private enum ShareImportFixtureError: Error {
    case missingFixture(String)
}

private struct ShareImportBodyFixtureMetadata: Decodable {
    let descriptorContentType: String
    let descriptorFilename: String
    let itemID: String
    let originalFilename: String
    let savePath: String
    let saveTimestamp: String
    let source: String
}

private final class WrappingBudgetTransferFileSystem: TransferFileSystem, @unchecked Sendable {
    private let base = FoundationTransferFileSystem()
    var wrappingBudget = Int.max
    private let lock = NSLock()
    private var payloadReads = 0
    private var overBudget = 0
    private var streamed = 0

    var payloadDataReads: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.payloadReads
    }

    var overBudgetAppends: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.overBudget
    }

    var streamedPayloadAppends: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.streamed
    }

    func fileExists(atPath path: String) -> Bool { self.base.fileExists(atPath: path) }
    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try self.base.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }
    func contentsOfDirectory(at url: URL) throws -> [URL] { try self.base.contentsOfDirectory(at: url) }
    func removeItem(at url: URL) throws { try self.base.removeItem(at: url) }
    func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        try self.base.moveItem(at: sourceURL, to: destinationURL)
    }
    func replaceItem(at originalURL: URL, withItemAt newURL: URL) throws {
        try self.base.replaceItem(at: originalURL, withItemAt: newURL)
    }
    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
        try self.base.write(data, to: url, options: options)
    }
    func data(contentsOf url: URL) throws -> Data {
        if url.lastPathComponent == "raw.bin" {
            self.lock.lock()
            self.payloadReads += 1
            self.lock.unlock()
            throw CocoaError(.fileReadUnknown)
        }
        return try self.base.data(contentsOf: url)
    }
    func byteCount(at url: URL) throws -> Int { try self.base.byteCount(at: url) }
    func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws {
        try self.base.readChunks(at: url, chunkSize: chunkSize, consume)
    }
    func writeStream(to url: URL, _ body: (any TransferByteSink) throws -> Void) throws -> Int {
        let sink = BudgetSink(base: self.base, url: url, budget: self.wrappingBudget) { overBudget, streamed in
            self.lock.lock()
            if overBudget { self.overBudget += 1 }
            if streamed { self.streamed += 1 }
            self.lock.unlock()
        }
        return try sink.run(body)
    }
}

private final class BudgetSink: TransferByteSink, @unchecked Sendable {
    private let base: FoundationTransferFileSystem
    private let url: URL
    private let budget: Int
    private let record: (Bool, Bool) -> Void
    private var inner: (any TransferByteSink)?
    private var count = 0

    init(base: FoundationTransferFileSystem, url: URL, budget: Int, record: @escaping (Bool, Bool) -> Void) {
        self.base = base
        self.url = url
        self.budget = budget
        self.record = record
    }

    func run(_ body: (any TransferByteSink) throws -> Void) throws -> Int {
        try self.base.writeStream(to: self.url) { inner in
            self.inner = inner
            try body(self)
        }
        return self.count
    }

    func append(_ data: Data) throws {
        if data.count > self.budget {
            self.record(true, false)
            throw CocoaError(.fileWriteUnknown)
        }
        try self.inner?.append(data)
        self.count += data.count
    }

    func append(contentsOf url: URL) throws {
        self.record(false, true)
        try self.inner?.append(contentsOf: url)
        self.count += try self.base.byteCount(at: url)
    }
}
