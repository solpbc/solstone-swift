// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class ShareImportCoordinatorTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareImportCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        super.tearDown()
    }

    @MainActor
    func testDurableSaveBeforeCommitEventSuccessOrdering() async throws {
        let queueRoot = self.tempDirectory.appendingPathComponent("queue", isDirectory: true)
        let queue = ShareImportStore(cacheRootURL: queueRoot)
        let source = try self.makeFile(named: "share.pdf", data: Data("pdf".utf8))
        let provider = StubShareItemProvider(contentType: "com.adobe.pdf", filename: "share.pdf", fileURL: source)
        let recorder = ShareImportEventRecorder()
        let coordinator = ShareImportCoordinator(queue: queue) { event in
            recorder.append(event)
        }

        let result = await coordinator.accept(provider: provider)
        coordinator.saveCommitted()

        guard case .success(let itemID) = result else {
            XCTFail("Expected success")
            return
        }
        XCTAssertNil(result.failureMessage)
        let itemIDString = itemID.uuidString.lowercased()
        XCTAssertTrue(FileManager.default.fileExists(atPath: queueRoot.appendingPathComponent("pending/\(itemIDString)/raw.bin").path))
        let itemJSONURL = queueRoot.appendingPathComponent("pending/\(itemIDString)/item.json")
        let itemJSONData = try Data(contentsOf: itemJSONURL)
        let itemJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: itemJSONData) as? [String: Any])
        XCTAssertEqual(itemJSON["source"] as? String, "document")
        XCTAssertEqual(itemJSON["target_journal"] as? String, "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(recorder.events(), [
            .resolved,
            .precheckPassed,
            .enqueueStarted,
            .enqueueSucceeded(itemID),
            .saveCommitted,
        ])
    }

    @MainActor
    func testUnsupportedRepresentationShowsCantSaveAndNothingEnqueued() async throws {
        try await self.assertPreEnqueueFailure(
            provider: StubShareItemProvider(contentType: "public.url", filename: "link.url", fileURL: nil),
            expectedFailure: .unsupported
        )
    }

    /// The journal decides what a file is, so the app takes any file: a ChatGPT export, a bitmap.
    @MainActor
    func testAnyFileIsTakenUnderItsOwnName() async throws {
        for (contentType, filename) in [("public.zip-archive", "chatgpt-export.zip"), ("com.microsoft.bmp", "scan.bmp")] {
            let queue = CapturingShareImportQueue()
            let coordinator = ShareImportCoordinator(queue: queue)
            let source = try self.makeFile(named: "\(UUID().uuidString).bin", data: Data("data".utf8))
            let result = await coordinator.accept(
                provider: StubShareItemProvider(contentType: contentType, filename: filename, fileURL: source)
            )
            guard case .success = result else {
                XCTFail("Expected \(contentType) to be taken")
                continue
            }
            XCTAssertEqual(queue.lastSource, "file")
            XCTAssertEqual(queue.lastOriginalFilename, filename)
        }
        XCTAssertEqual(
            ShareImportOrigin.requestFilename(originApp: nil, ownName: "chatgpt-export.zip", standIn: "item.zip"),
            "chatgpt-export.zip"
        )
        XCTAssertEqual(ShareImportStore.rawFileInfo(for: "public.zip-archive").mimeType, "application/zip")
    }

    /// The share sheet offers solstone for any file, and not for a bare link.
    func testShareSheetOffersAnyFileButNotABareLink() throws {
        let plist = try XCTUnwrap(NSDictionary(contentsOf: StringLiteralGrepSupport.worktreeRoot()
            .appendingPathComponent("SolstoneShareExtension/Info.plist")))
        let rule = try XCTUnwrap(((plist["NSExtension"] as? NSDictionary)?["NSExtensionAttributes"] as? NSDictionary)?["NSExtensionActivationRule"] as? String)
        let predicate = NSPredicate(format: rule)
        func offered(_ types: [[String]]) -> Bool {
            predicate.evaluate(with: ["extensionItems": [["attachments": types.map { ["registeredTypeIdentifiers": $0] }]]])
        }
        XCTAssertFalse(offered([]))
        XCTAssertFalse(predicate.evaluate(with: ["extensionItems": []]))
        XCTAssertTrue(predicate.evaluate(with: ["extensionItems": [["attachments": [], "attributedContentText": "A note"]]]))
        XCTAssertTrue(offered([["public.folder"]]))
        XCTAssertTrue(offered([["public.file-url"]]))
        XCTAssertTrue(offered([["com.adobe.pdf", "public.file-url"], ["public.folder"]]))
        XCTAssertFalse(offered([["com.apple.rtfd"]]))
        XCTAssertTrue(offered([["public.zip-archive"]]))
        XCTAssertTrue(offered([["com.adobe.pdf"], ["public.jpeg"]]))
        XCTAssertTrue(offered([["public.plain-text"]]))
        XCTAssertTrue(offered([["com.garmin.fit", "public.data"]]))
        // The sheet sees advertised identifiers only. The receiver examines each provider and
        // rejects standalone web links or invitations carrying only link/thumbnail previews.
        XCTAssertTrue(offered([["public.url", "public.plain-text"]]))
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["public.url", "public.html"]), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["public.url", "public.rtf"]), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["public.url", "public.plain-text"]), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["public.url", "public.jpeg"]), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.apple.SharedWithYou.SWCollaborationMetadata", "public.png"]), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.adobe.pdf", "public.url"]), ["com.adobe.pdf"])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["net.daringfireball.markdown", "public.url"]), ["net.daringfireball.markdown"])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["public.json", "public.url"]), ["public.json"])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.apple.mapkit.map-item"], suggestedName: "Map Item"), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.apple.mapkit.map-item", "public.data"], suggestedName: "Map Item"), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.apple.mapkit.map-item", "com.apple.property-list"], suggestedName: "Map Item"), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.apple.property-list"], suggestedName: nil), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.apple.binary-property-list"], suggestedName: nil), [])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.apple.property-list"], suggestedName: "Config.plist"), ["com.apple.property-list"])
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.apple.property-list", "public.file-url"], suggestedName: nil), ["com.apple.property-list", "public.file-url"])
        XCTAssertTrue(offered([["public.url"]]))
        XCTAssertFalse(offered([["com.apple.SharedWithYou.SWCollaborationMetadata"]]))
        XCTAssertTrue(predicate.evaluate(with: ["extensionItems": [["attachments": [["registeredTypeIdentifiers": ["public.url"]]], "attributedContentText": "Web page"]]]))
        XCTAssertFalse(predicate.evaluate(with: ["extensionItems": [["attachments": [["registeredTypeIdentifiers": ["com.apple.SharedWithYou.SWCollaborationMetadata"]]], "attributedContentText": "Join my note"]]]))
        // Mixed shares with at least one supported item are offered (e.g. Safari PDF + URL).
        XCTAssertTrue(offered([["public.zip-archive"], ["public.url"]]))
        XCTAssertTrue(offered([["com.adobe.pdf"], ["com.apple.rtfd"]]))
        XCTAssertTrue(offered([["com.adobe.pdf"], ["com.apple.SharedWithYou.SWCollaborationMetadata"]]))
        XCTAssertTrue(predicate.evaluate(with: ["extensionItems": [
            ["attachments": [["registeredTypeIdentifiers": ["com.adobe.pdf"]]], "attributedContentText": ""],
            ["attachments": [["registeredTypeIdentifiers": ["public.url"]]]],
        ]]))
        XCTAssertTrue(predicate.evaluate(with: ["extensionItems": [
            ["attachments": [], "attributedContentText": "Accompanying note"],
            ["attachments": [["registeredTypeIdentifiers": ["public.url"]]]],
        ]]))
    }

    @MainActor
    func testUnreadableLoadFailureShowsCantSaveAndNothingEnqueued() async throws {
        try await self.assertPreEnqueueFailure(
            provider: StubShareItemProvider(contentType: "com.adobe.pdf", filename: "share.pdf", fileURL: nil, loadError: StubProviderError.loadFailed),
            expectedFailure: .unreadable
        )
    }

    @MainActor
    func testProtectedFileShowsCantSaveAndNothingEnqueued() async throws {
        let directoryURL = self.tempDirectory.appendingPathComponent("protected.pdf", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        try await self.assertPreEnqueueFailure(
            provider: StubShareItemProvider(contentType: "com.adobe.pdf", filename: "protected.pdf", fileURL: directoryURL),
            expectedFailure: .protected
        )
    }

    @MainActor
    func testPlainTextWhitespaceDropsWithoutEnqueue() async throws {
        let queue = CapturingShareImportQueue()
        let recorder = ShareImportEventRecorder()
        let coordinator = ShareImportCoordinator(queue: queue) { event in
            recorder.append(event)
        }
        let provider = StubShareItemProvider(contentType: "public.plain-text", filename: nil, fileURL: nil, text: " \n\t ")

        let result = await coordinator.accept(provider: provider)

        XCTAssertEqual(result, .dropped)
        XCTAssertNil(result.failureMessage)
        XCTAssertEqual(queue.enqueueCallCount, 0)
        XCTAssertEqual(recorder.events(), [.resolved])
    }

    @MainActor
    func testPlainTextPreservesOriginalTextAndEnqueuesQuick() async throws {
        let queue = CapturingShareImportQueue()
        let recorder = ShareImportEventRecorder()
        let coordinator = ShareImportCoordinator(queue: queue) { event in
            recorder.append(event)
        }
        let provider = StubShareItemProvider(contentType: "public.plain-text", filename: nil, fileURL: nil, text: "  hello  ")

        let result = await coordinator.accept(provider: provider)

        guard case .success = result else {
            XCTFail("Expected success")
            return
        }
        XCTAssertEqual(queue.lastSource, "quick")
        XCTAssertEqual(queue.lastContentType, "public.plain-text")
        XCTAssertEqual(queue.lastOriginalFilename, "shared-text.txt")
        XCTAssertEqual(queue.lastFileText, "  hello  ")
        XCTAssertEqual(Array(recorder.events().prefix(3)), [.resolved, .precheckPassed, .enqueueStarted])
    }

    @MainActor
    func testBatchAcceptReturnsOrderedPerItemResults() async throws {
        let queue = CapturingShareImportQueue()
        let coordinator = ShareImportCoordinator(queue: queue)
        let image = try self.makeFile(named: "image.jpg", data: Data("image".utf8))
        let providers: [any ShareItemProvider] = [
            StubShareItemProvider(contentType: "public.jpeg", filename: "image.jpg", fileURL: image),
            StubShareItemProvider(contentType: "public.url", filename: "link.url", fileURL: nil),
            StubShareItemProvider(contentType: "public.plain-text", filename: nil, fileURL: nil, text: " \n\t "),
        ]

        let results = await coordinator.accept(providers: providers)

        XCTAssertEqual(results.count, 3)
        guard case .success = results[0] else {
            XCTFail("Expected first batch result to succeed")
            return
        }
        XCTAssertEqual(results[1], .failure(.unsupported))
        XCTAssertEqual(results[2], .dropped)
        XCTAssertEqual(queue.enqueueCallCount, 1)
    }

    @MainActor
    func testBatchStatusExactStrings() {
        XCTAssertEqual(ShareImportCopy.batchStatus(saved: 1, failed: 0), "saved")
        XCTAssertEqual(ShareImportCopy.batchStatus(saved: 3, failed: 0), "saved 3 of 3")
        let partial = ShareImportCopy.batchStatus(saved: 2, failed: 1)
        XCTAssertEqual(partial, "2 saved · 1 couldn't")
        let partialBytes = Array(partial.utf8)
        XCTAssertTrue(partialBytes.indices.dropLast().contains { partialBytes[$0] == 0xC2 && partialBytes[$0 + 1] == 0xB7 })
        XCTAssertEqual(ShareImportCopy.batchStatus(saved: 0, failed: 3), "couldn't save 3 items — nothing was added.")
        XCTAssertEqual(ShareImportCopy.batchStatus(saved: 0, failed: 1), "")

        let id = UUID()
        let counts = ShareImportCopy.batchCounts(for: [
            .success(id),
            .failure(.unsupported),
            .dropped,
            .success(UUID()),
        ])
        XCTAssertEqual(counts.saved, 2)
        XCTAssertEqual(counts.failed, 1)
    }

    func testRichDocumentPrecedesItsImageAndTextPreviews() {
        for original in ["public.rtf", "public.html", "com.adobe.pdf"] {
            XCTAssertEqual(ShareImportCoordinator.orderedTypes(["public.jpeg", "public.plain-text", original]).first, original)
        }
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["public.rtf", "org.openxmlformats.wordprocessingml.document", "public.png"]).first,
                       "org.openxmlformats.wordprocessingml.document")
    }

    func testJournalDropRequiresAConcreteMaterializedFileAndNoteFilenameRetainsRoutingSuffix() {
        XCTAssertNil(JournalDropStaging.contentType(for: ["public.file-url", "public.folder"]))
        XCTAssertEqual(JournalDropStaging.contentType(for: ["public.file-url", "com.adobe.pdf"]), "com.adobe.pdf")
        XCTAssertEqual(ShareImportCoordinator.orderedTypes(["com.adobe.pdf", "public.file-url", "public.url"]).first, "com.adobe.pdf")
        let longGrapheme = "a" + String(repeating: "\u{0301}", count: 90)
        XCTAssertEqual(ShareImportOrigin.requestFilename(originApp: nil, ownName: longGrapheme + ".solnote", standIn: "item.bin"), "note.solnote")
    }

    @MainActor
    func testContentTypesMapToImporterSources() async throws {
        let cases: [(String, String)] = [
            ("com.adobe.pdf", "document"),
            ("public.jpeg", "image"),
            ("public.png", "image"),
            ("org.webmproject.webp", "image"),
            ("com.compuserve.gif", "image"),
            ("public.m4a-audio", "audio"),
            ("public.mp3", "audio"),
        ]

        for (contentType, expectedSource) in cases {
            let queue = CapturingShareImportQueue()
            let coordinator = ShareImportCoordinator(queue: queue)
            let source = try self.makeFile(named: "\(UUID().uuidString).bin", data: Data("data".utf8))
            let provider = StubShareItemProvider(contentType: contentType, filename: "shared.bin", fileURL: source)

            let result = await coordinator.accept(provider: provider)

            guard case .success = result else {
                XCTFail("Expected success for \(contentType)")
                continue
            }
            XCTAssertEqual(queue.lastSource, expectedSource)
        }
    }

    @MainActor
    func testHEICTranscodeFailureShowsUndecodableAndNothingEnqueued() async throws {
        let queue = CapturingShareImportQueue()
        let recorder = ShareImportEventRecorder()
        let coordinator = ShareImportCoordinator(queue: queue) { event in
            recorder.append(event)
        }
        let source = try self.makeFile(named: "bad.heic", data: Data("not an image".utf8))
        let provider = StubShareItemProvider(contentType: "public.heic", filename: "bad.heic", fileURL: source)

        let result = await coordinator.accept(provider: provider)

        XCTAssertEqual(result, .failure(.undecodable))
        XCTAssertEqual(result.failureMessage, "couldn't save this — couldn't read the image. nothing was added.")
        XCTAssertEqual(queue.enqueueCallCount, 0)
        XCTAssertEqual(recorder.events(), [.resolved, .failed(.undecodable)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    @MainActor
    func testEnqueueThrowShowsCantSaveAfterCleanupAndNoSavedCopy() async throws {
        let queueRoot = self.tempDirectory.appendingPathComponent("late-failure-queue", isDirectory: true)
        let realQueue = ShareImportStore(
            cacheRootURL: queueRoot,
            fileManager: CoordinatorNoteWriteFailingFileManager()
        )
        let queue = RecordingShareImportQueue(base: realQueue)
        let source = try self.makeFile(named: "share.pdf", data: Data("pdf".utf8))
        let provider = StubShareItemProvider(contentType: "com.adobe.pdf", filename: "share.pdf", fileURL: source)
        let recorder = ShareImportEventRecorder()
        let coordinator = ShareImportCoordinator(queue: queue) { event in
            recorder.append(event)
        }

        let result = await coordinator.accept(provider: provider)

        XCTAssertEqual(result, .failure(.unreadable))
        XCTAssertEqual(result.failureMessage, "couldn't save this — couldn't read it. nothing was added.")
        XCTAssertEqual(queue.enqueueCallCount, 1)
        XCTAssertEqual(recorder.events(), [
            .resolved,
            .precheckPassed,
            .enqueueStarted,
            .failed(.unreadable),
        ])
        XCTAssertFalse(recorder.events().contains(.saveCommitted))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        try self.assertQueueDirectoriesEmpty(root: queueRoot)
    }

    @MainActor
    private func assertPreEnqueueFailure(
        provider: StubShareItemProvider,
        expectedFailure: ShareImportFailure
    ) async throws {
        let queue = CapturingShareImportQueue()
        let recorder = ShareImportEventRecorder()
        let coordinator = ShareImportCoordinator(queue: queue) { event in
            recorder.append(event)
        }

        let result = await coordinator.accept(provider: provider)

        XCTAssertEqual(result, .failure(expectedFailure))
        XCTAssertEqual(result.failureMessage, "couldn't save this — \(expectedFailure.plainReason). nothing was added.")
        XCTAssertEqual(queue.enqueueCallCount, 0)
        XCTAssertFalse(recorder.events().contains(.enqueueStarted))
        XCTAssertTrue(recorder.events().contains(.failed(expectedFailure)))
        if let fileURL = provider.fileURL {
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        }
    }

    private func makeFile(named name: String, data: Data) throws -> URL {
        let url = self.tempDirectory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func assertQueueDirectoriesEmpty(root: URL) throws {
        for subdirectory in ["pending", "failed"] {
            let directory = root.appendingPathComponent(subdirectory, isDirectory: true)
            let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            XCTAssertTrue(entries.isEmpty, "\(subdirectory) should be empty")
        }
    }
}

@MainActor
private final class StubShareItemProvider: ShareItemProvider {
    let contentType: String?
    let filename: String?
    let fileURL: URL?
    let text: String
    let loadError: Error?
    let isInPlace: Bool

    init(
        contentType: String?,
        filename: String?,
        fileURL: URL?,
        text: String = "",
        loadError: Error? = nil,
        isInPlace: Bool = true
    ) {
        self.contentType = contentType
        self.filename = filename
        self.fileURL = fileURL
        self.text = text
        self.loadError = loadError
        self.isInPlace = isInPlace
    }

    func registeredContentType() -> String? {
        self.contentType
    }

    func suggestedFilename() -> String? {
        self.filename
    }

    func deliverFile(to sink: any ShareFileSink) async throws -> ShareFileDelivery {
        if let loadError {
            throw loadError
        }
        guard let fileURL else {
            throw StubProviderError.loadFailed
        }
        return try sink.consume(sourceURL: fileURL, isInPlace: self.isInPlace)
    }

    func loadText() async throws -> String {
        if let loadError {
            throw loadError
        }
        return self.text
    }
}

@MainActor
private final class RecordingShareImportQueue: ShareImportQueueing {
    private let base: any ShareImportQueueing
    var enqueueCallCount = 0

    init(base: any ShareImportQueueing) {
        self.base = base
    }

    func beginEnqueue() throws -> ShareImportEnqueueHandle {
        try self.base.beginEnqueue()
    }

    func makeFileSink(
        handle: ShareImportEnqueueHandle,
        operation: ShareImportLandingOperation,
        inboundContentType: String,
        suggestedFilename: String?
    ) -> any ShareFileSink {
        self.base.makeFileSink(
            handle: handle,
            operation: operation,
            inboundContentType: inboundContentType,
            suggestedFilename: suggestedFilename
        )
    }

    func commitEnqueue(
        handle: ShareImportEnqueueHandle,
        delivery: ShareFileDelivery,
        source: String,
        targetJournal: String,
        originApp: String?,
        handoff: ShareImportHandoff?
    ) throws -> UUID {
        self.enqueueCallCount += 1
        return try self.base.commitEnqueue(
            handle: handle,
            delivery: delivery,
            source: source,
            targetJournal: targetJournal,
            originApp: originApp,
            handoff: handoff
        )
    }

    func abortEnqueue(_ handle: ShareImportEnqueueHandle) {
        self.base.abortEnqueue(handle)
    }
}

@MainActor
private final class CapturingShareImportQueue: ShareImportQueueing {
    var enqueueCallCount = 0
    var lastSource: String?
    var lastContentType: String?
    var lastOriginalFilename: String?
    var lastFileText: String?
    private let scratchRoot: URL

    init() {
        self.scratchRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapturingShareImportQueue-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.scratchRoot, withIntermediateDirectories: true)
    }

    func beginEnqueue() throws -> ShareImportEnqueueHandle {
        let itemID = UUID()
        let itemIDString = itemID.uuidString.lowercased()
        let staging = self.scratchRoot.appendingPathComponent(itemIDString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return ShareImportEnqueueHandle(
            itemID: itemID,
            itemIDString: itemIDString,
            stagingDirectoryURL: staging,
            stagingRawURL: staging.appendingPathComponent("raw.bin", isDirectory: false)
        )
    }

    func makeFileSink(
        handle: ShareImportEnqueueHandle,
        operation: ShareImportLandingOperation,
        inboundContentType: String,
        suggestedFilename: String?
    ) -> any ShareFileSink {
        ShareImportFileSink(
            stagingRawURL: handle.stagingRawURL,
            volumeURL: handle.stagingDirectoryURL,
            payloadIO: FoundationShareImportPayloadIO(),
            operation: operation,
            inboundContentType: inboundContentType,
            suggestedFilename: suggestedFilename,
            now: { Date() }
        )
    }

    func commitEnqueue(
        handle: ShareImportEnqueueHandle,
        delivery: ShareFileDelivery,
        source: String,
        targetJournal: String,
        originApp: String?,
        handoff: ShareImportHandoff?
    ) throws -> UUID {
        self.enqueueCallCount += 1
        self.lastSource = source
        self.lastContentType = delivery.contentType
        self.lastOriginalFilename = delivery.filename
        self.lastFileText = try? String(contentsOf: handle.stagingRawURL, encoding: .utf8)
        return handle.itemID
    }

    func abortEnqueue(_ handle: ShareImportEnqueueHandle) {
        try? FileManager.default.removeItem(at: handle.stagingDirectoryURL)
    }
}

private enum StubProviderError: Error {
    case loadFailed
}

private final class CoordinatorNoteWriteFailingFileManager: FileManager, @unchecked Sendable {
    override func createFile(atPath path: String, contents data: Data?, attributes attr: [FileAttributeKey: Any]? = nil) -> Bool {
        if path.hasSuffix("item.json") {
            return false
        }
        return super.createFile(atPath: path, contents: data, attributes: attr)
    }
}

private final class ShareImportEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ShareImportEvent] = []

    func append(_ event: ShareImportEvent) {
        self.lock.lock()
        self.recorded.append(event)
        self.lock.unlock()
    }

    func events() -> [ShareImportEvent] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.recorded
    }
}
