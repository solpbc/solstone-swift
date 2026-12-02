// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import UniformTypeIdentifiers
import XCTest

nonisolated final class ShareExtensionItemProviderTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareExtensionItemProviderTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        super.tearDown()
    }

    // Criterion 6
    @MainActor
    func testReadableInPlaceOrTemporaryURLNeedsOnlyOneRead() async throws {
        let source = try self.makeFile(named: "share.pdf", data: Data("pdf-bytes".utf8))
        try await self.assertNeverLoadsFileRepresentation(source: source, isInPlace: true)
        try await self.assertNeverLoadsFileRepresentation(source: source, isInPlace: false)
    }

    @MainActor
    func testShortCopyIsNotSuccess() async throws {
        let source = try self.makeFile(named: "share.pdf", data: Data("full-payload-bytes".utf8))
        let queueRoot = self.tempDirectory.appendingPathComponent("queue", isDirectory: true)
        let store = ShareImportStore(
            cacheRootURL: queueRoot,
            payloadIO: ShortCopyPayloadIO()
        )
        let coordinator = ShareImportCoordinator(queue: store)
        let itemProvider = CountingItemProvider(fileURL: source, isInPlace: true)
        let provider = ShareExtensionItemProvider(provider: itemProvider)

        let result = await coordinator.accept(provider: provider)

        XCTAssertEqual(result, .failure(.unreadable))
        XCTAssertEqual(itemProvider.loadFileRepresentationCount, 1)
        let pending = queueRoot.appendingPathComponent("pending", isDirectory: true)
        if FileManager.default.fileExists(atPath: pending.path) {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pending.path), [])
        }
    }

    @MainActor
    func testMaterializedFileRecoversAfterInPlaceReadFails() async throws {
        let source = try self.makeFile(named: "original.pdf", data: Data("complete".utf8))
        let itemProvider = CountingItemProvider(fileURL: source, isInPlace: true, missingInPlace: true)
        let root = tempDirectory.appendingPathComponent("recovery")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let result = await coordinator.accept(provider: ShareExtensionItemProvider(provider: itemProvider))
        guard case .success(let id) = result else { return XCTFail("Expected materialized fallback") }
        XCTAssertEqual(itemProvider.loadInPlaceCount, 1)
        XCTAssertEqual(itemProvider.loadFileRepresentationCount, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("pending/\(id.uuidString.lowercased())/raw.bin")), Data("complete".utf8))
    }

    @MainActor
    func testFileLocatorReadsOriginalNamedBytesAndRemoteLocatorIsRefused() async throws {
        let bytes = Data([0xC0, 0, 12])
        let source = try makeFile(named: "field.md", data: bytes)
        let root = tempDirectory.appendingPathComponent("locators")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        func accept(_ url: URL) async -> ShareImportResult {
            let provider = NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
            return await coordinator.accept(provider: ShareExtensionItemProvider(provider: provider))
        }
        let result = await accept(source)
        guard case .success(let id) = result else { return XCTFail("Original file locator should resolve") }
        let staged = root.appendingPathComponent("pending/\(id.uuidString.lowercased())")
        XCTAssertEqual(try Data(contentsOf: staged.appendingPathComponent("raw.bin")), bytes)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: staged.appendingPathComponent("item.json"))) as? [String: Any])
        XCTAssertEqual(json["filename"] as? String, "field.md")
        XCTAssertEqual(json["source"] as? String, "file")
        let remote = await accept(try XCTUnwrap(URL(string: "https://example.invalid/field.md")))
        XCTAssertEqual(remote, .failure(.unreadable))
    }

    @MainActor
    func testSelectedTextPreviewIsSavedOnceWithItsItemTitle() async throws {
        let item = NSExtensionItem()
        item.attributedTitle = NSAttributedString(string: "Field notes")
        item.attributedContentText = NSAttributedString(string: "Rain at noon")
        item.attachments = [NSItemProvider(object: "Rain at noon" as NSString)]
        let root = tempDirectory.appendingPathComponent("text")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let outcomes = await coordinator.accept(item: ShareExtensionItem(item))
        XCTAssertEqual(ShareImportCopy.batchCounts(for: outcomes.map(\.result)).saved, 1)
        let ids = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("pending").path)
        let id = try XCTUnwrap(ids.first)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("pending/\(id)/raw.bin"), encoding: .utf8), "Field notes\n\nRain at noon")
    }

    @MainActor
    func testDirectNoteMatchesOneArchivedMarkerToItsNamedDrawing() async throws {
        let body = "Field notes\nRain at noon \n"
        let drawing = Data([0, 21, 254])
        let item = NSExtensionItem()
        item.attributedContentText = NSAttributedString(string: body)
        let archived = try NSKeyedArchiver.archivedData(withRootObject: (body + "\u{FFFC}") as NSString, requiringSecureCoding: true)
        let text = NSItemProvider()
        text.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { done in
            done(archived, nil)
            return nil
        }
        let image = NSItemProvider()
        image.suggestedName = "Field notes.png"
        image.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in
            done(drawing, nil)
            return nil
        }
        item.attachments = [image, text]
        let root = tempDirectory.appendingPathComponent("direct")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let outcomes = await coordinator.accept(item: ShareExtensionItem(item))
        XCTAssertEqual(outcomes.count, 1)
        guard case .success(let id)? = outcomes.first?.result else { return XCTFail("Expected one note and drawing") }
        let package = try Data(contentsOf: root.appendingPathComponent("pending/\(id.uuidString.lowercased())/raw.bin"))
        let header = package[8..<12].reduce(0) { $0 * 256 + Int($1) }
        let markdown = try XCTUnwrap(String(data: package[(12 + header)..<(package.count - drawing.count)], encoding: .utf8))
        XCTAssertEqual(markdown, body + "![Field notes.png](Attachments/Field%20notes%2Epng)")
        XCTAssertEqual(package.suffix(drawing.count), drawing)

        let ambiguous = NSItemProvider()
        let twoMarkers = try NSKeyedArchiver.archivedData(withRootObject: (body + "\u{FFFC}\u{FFFC}") as NSString, requiringSecureCoding: true)
        ambiguous.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { done in
            done(twoMarkers, nil)
            return nil
        }
        item.attachments = [image, image, ambiguous]
        let incomplete = await coordinator.accept(item: ShareExtensionItem(item))
        XCTAssertEqual(incomplete.map(\.result), [.failure(.incompleteNote)])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("pending").path).count, 1)

        let independent = NSExtensionItem()
        independent.attachments = [image, image]
        let separate = await coordinator.accept(item: ShareExtensionItem(independent))
        XCTAssertEqual(ShareImportCopy.batchCounts(for: separate.map(\.result)).saved, 2)
    }

    @MainActor
    func testAnActualURLProviderWithTextPreviewCannotStageThePageOrItsTitle() async throws {
        let item = NSExtensionItem()
        item.attributedContentText = NSAttributedString(string: "Web page")
        let page = NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/")) as NSURL)
        page.registerObject("Web page" as NSString, visibility: .all)
        item.attachments = [page]
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: tempDirectory.appendingPathComponent("web")))
        let outcomes = await coordinator.accept(item: ShareExtensionItem(item))
        XCTAssertEqual(outcomes.map(\.result), [.failure(.unsupported)])
        item.attachments = []
        item.attributedContentText = NSAttributedString(string: "https://example.invalid/")
        let text = await coordinator.accept(item: ShareExtensionItem(item))
        XCTAssertEqual(ShareImportCopy.batchCounts(for: text.map(\.result)).saved, 1)
    }

    @MainActor
    func testLateInPlaceCallbackCannotOverwriteTheMaterializedFallback() async throws {
        let real = try makeFile(named: "real.pdf", data: Data("real".utf8))
        let stale = try makeFile(named: "stale.pdf", data: Data("stale".utf8))
        let sender = CountingItemProvider(fileURL: real, isInPlace: true, holdInPlace: true)
        let root = tempDirectory.appendingPathComponent("timeout")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let result = await coordinator.accept(provider: ShareExtensionItemProvider(provider: sender, timeout: 0.25))
        guard case .success(let id) = result else { return XCTFail("Materialized fallback did not recover the stalled representation") }
        sender.deliverLate(stale)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("pending/\(id.uuidString.lowercased())/raw.bin")), Data("real".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("staging").path), [])
    }

    @MainActor
    private func assertNeverLoadsFileRepresentation(source: URL, isInPlace: Bool) async throws {
        let queueRoot = self.tempDirectory.appendingPathComponent("queue-\(UUID().uuidString)", isDirectory: true)
        let store = ShareImportStore(cacheRootURL: queueRoot)
        let coordinator = ShareImportCoordinator(queue: store)
        let itemProvider = CountingItemProvider(fileURL: source, isInPlace: isInPlace)
        let provider = ShareExtensionItemProvider(provider: itemProvider)

        let result = await coordinator.accept(provider: provider)

        guard case .success = result else {
            XCTFail("expected success for isInPlace=\(isInPlace)")
            return
        }
        XCTAssertEqual(itemProvider.loadFileRepresentationCount, 0)
        XCTAssertEqual(itemProvider.loadInPlaceCount, 1)
    }

    private func makeFile(named name: String, data: Data) throws -> URL {
        let url = self.tempDirectory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
}

private final class CountingItemProvider: NSItemProvider, @unchecked Sendable {
    private var fileURL: URL
    private var holdInPlace = false
    private var late: (@Sendable (URL?, Bool, (any Error)?) -> Void)?
    private var missingInPlace = false
    private var offersInPlace: Bool
    private let lock = NSLock()
    private var fileRepresentationCount = 0
    private var inPlaceCount = 0

    var loadFileRepresentationCount: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.fileRepresentationCount
    }

    var loadInPlaceCount: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.inPlaceCount
    }

    override init() {
        self.fileURL = URL(fileURLWithPath: "/dev/null")
        self.offersInPlace = false
        super.init()
    }

    convenience init(fileURL: URL, isInPlace: Bool, missingInPlace: Bool = false, holdInPlace: Bool = false) {
        self.init()
        self.fileURL = fileURL
        self.offersInPlace = isInPlace
        self.missingInPlace = missingInPlace
        self.holdInPlace = holdInPlace
    }

    func deliverLate(_ url: URL) {
        let callback = lock.withLock {
            defer { late = nil }
            return late
        }
        callback?(url, true, nil)
    }

    override var registeredTypeIdentifiers: [String] {
        [UTType.pdf.identifier]
    }

    override func loadFileRepresentation(
        forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void
    ) -> Progress {
        self.lock.lock()
        self.fileRepresentationCount += 1
        self.lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            completionHandler(self.fileURL, nil)
        }
        return Progress()
    }

    override func loadInPlaceFileRepresentation(
        forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (URL?, Bool, (any Error)?) -> Void
    ) -> Progress {
        self.lock.lock()
        self.inPlaceCount += 1
        if holdInPlace {
            late = completionHandler
            self.lock.unlock()
            return Progress()
        }
        self.lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            completionHandler(self.missingInPlace ? nil : self.fileURL, self.offersInPlace, nil)
        }
        return Progress()
    }
}

private final class ShortCopyPayloadIO: ShareImportPayloadIO, @unchecked Sendable {
    private let base = FoundationShareImportPayloadIO()

    func byteCount(at url: URL) throws -> Int64 { try self.base.byteCount(at: url) }
    func itemDates(at url: URL) throws -> (created: Date?, modified: Date?) { try self.base.itemDates(at: url) }
    func importantUsageCapacity(at url: URL) throws -> Int64? { try self.base.importantUsageCapacity(at: url) }
    func copyItem(at sourceURL: URL, to destinationURL: URL) throws {
        try Data("short".utf8).write(to: destinationURL)
    }
    func readWholeFile(at url: URL) throws -> Data { try self.base.readWholeFile(at: url) }
}
