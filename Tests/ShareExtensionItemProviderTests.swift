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
    func testSafariPDFMultiItemShareSavesPDFAndDropsAuxiliaryURL() async throws {
        let pdfBytes = Data("%PDF-1.4\nSafari PDF".utf8)
        let pdfProvider = NSItemProvider()
        pdfProvider.suggestedName = "hil-safari-test.pdf"
        pdfProvider.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(pdfBytes, nil)
            return nil
        }
        let pdfItem = NSExtensionItem()
        pdfItem.attributedContentText = NSAttributedString(string: "")
        pdfItem.attachments = [pdfProvider]

        let urlItem = NSExtensionItem()
        urlItem.attachments = [NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/hil-safari-test.pdf")) as NSURL)]

        let root = tempDirectory.appendingPathComponent("safari-pdf")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let outcomes = await coordinator.accept(items: [ShareExtensionItem(pdfItem), ShareExtensionItem(urlItem)])
        let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
        XCTAssertEqual(counts.saved, 1)
        XCTAssertEqual(counts.failed, 0)
        let ids = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("pending").path)
        XCTAssertEqual(ids.count, 1)
        let staged = root.appendingPathComponent("pending/\(ids[0])")
        XCTAssertEqual(try Data(contentsOf: staged.appendingPathComponent("raw.bin")), pdfBytes)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: staged.appendingPathComponent("item.json"))) as? [String: Any])
        XCTAssertEqual(json["filename"] as? String, "hil-safari-test.pdf")
        XCTAssertEqual(json["source"] as? String, "document")
    }

    @MainActor
    func testMixedSingleItemPreservesDocumentAccompanyingContextAndSingleProviderPDFWithURL() async throws {
        let pdfBytes = Data("%PDF-1.4\nContext PDF".utf8)
        let pdfProvider = NSItemProvider()
        pdfProvider.suggestedName = "q4-report.pdf"
        pdfProvider.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(pdfBytes, nil)
            return nil
        }
        let urlProvider = NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/q4")) as NSURL)
        let inviteProvider = NSItemProvider()
        inviteProvider.registerDataRepresentation(forTypeIdentifier: "com.apple.SharedWithYou.SWCollaborationMetadata", visibility: .all) { done in
            done(Data("invite".utf8), nil)
            return nil
        }

        let item = NSExtensionItem()
        item.attributedContentText = NSAttributedString(string: "Review notes from Tuesday")
        item.attachments = [pdfProvider, urlProvider, inviteProvider]

        let root = tempDirectory.appendingPathComponent("mixed-context")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let outcomes = await coordinator.accept(items: [ShareExtensionItem(item)])
        let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
        XCTAssertEqual(counts.saved, 2)
        XCTAssertEqual(counts.failed, 0)

        // Single provider offering both concrete PDF and remote URL without public.file-url.
        let combined = NSItemProvider()
        combined.suggestedName = "combined.pdf"
        combined.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(pdfBytes, nil)
            return nil
        }
        combined.registerObject(try XCTUnwrap(URL(string: "https://example.invalid/combined.pdf")) as NSURL, visibility: .all)
        let combinedItem = NSExtensionItem()
        combinedItem.attachments = [combined]
        let combinedOutcomes = await coordinator.accept(items: [ShareExtensionItem(combinedItem)])
        let combinedCounts = ShareImportCopy.batchCounts(for: combinedOutcomes.map(\.result))
        XCTAssertEqual(combinedCounts.saved, 1)
        XCTAssertEqual(combinedCounts.failed, 0)
    }

    @MainActor
    func testStandaloneInvitationAndURLPageTitleDoNotLeakText() async throws {
        let root = tempDirectory.appendingPathComponent("no-leak")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))

        let invite = NSItemProvider()
        invite.registerDataRepresentation(forTypeIdentifier: "com.apple.SharedWithYou.SWCollaborationMetadata", visibility: .all) { done in
            done(Data("invite".utf8), nil)
            return nil
        }
        invite.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in
            done(Data([1, 2, 3]), nil)
            return nil
        }
        let inviteItem = NSExtensionItem()
        inviteItem.attributedContentText = NSAttributedString(string: "Join my note")
        inviteItem.attachments = [invite]
        let inviteOutcomes = await coordinator.accept(items: [ShareExtensionItem(inviteItem)])
        XCTAssertEqual(inviteOutcomes.map(\.result), [.failure(.unsupported)])
        let pendingDir = root.appendingPathComponent("pending").path
        if FileManager.default.fileExists(atPath: pendingDir) {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pendingDir), [])
        }

        // URL-only item carrying a webpage title alongside a sibling PDF item must not stage the title.
        let urlItem = NSExtensionItem()
        urlItem.attributedContentText = NSAttributedString(string: "Webpage Title")
        urlItem.attachments = [NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/doc")) as NSURL)]
        let pdfProvider = NSItemProvider()
        pdfProvider.suggestedName = "doc.pdf"
        pdfProvider.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(Data("%PDF-1.4".utf8), nil)
            return nil
        }
        let pdfItem = NSExtensionItem()
        pdfItem.attachments = [pdfProvider]
        let mixedOutcomes = await coordinator.accept(items: [ShareExtensionItem(urlItem), ShareExtensionItem(pdfItem)])
        let mixedCounts = ShareImportCopy.batchCounts(for: mixedOutcomes.map(\.result))
        XCTAssertEqual(mixedCounts.saved, 1)
        XCTAssertEqual(mixedCounts.failed, 0)
    }

    @MainActor
    func testAppleMapsShapeSavesPlaceTextAndOmitsMapItemAndURL() async throws {
        for mapItemSuggestedName in [nil, "Map Item"] {
            let mapItem = NSItemProvider()
            mapItem.suggestedName = mapItemSuggestedName
            mapItem.registerDataRepresentation(forTypeIdentifier: "com.apple.mapkit.map-item", visibility: .all) { done in
                done(Data("bplist00mapitem".utf8), nil)
                return nil
            }
            mapItem.registerDataRepresentation(forTypeIdentifier: UTType.data.identifier, visibility: .all) { done in
                done(Data("bplist00mapitem".utf8), nil)
                return nil
            }
            let url = NSItemProvider(object: try XCTUnwrap(URL(string: "https://maps.apple/p/example")) as NSURL)
            let place = NSItemProvider(object: "Golden Gate Bridge" as NSString)

            let item = NSExtensionItem()
            item.attachments = [mapItem, url, place]

            let root = tempDirectory.appendingPathComponent("maps-\(UUID().uuidString)")
            let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
            let outcomes = await coordinator.accept(items: [ShareExtensionItem(item)])
            let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
            XCTAssertEqual(counts.saved, 1)
            XCTAssertEqual(counts.failed, 0)
            let ids = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("pending").path)
            XCTAssertEqual(ids.count, 1)
            XCTAssertEqual(
                try String(contentsOf: root.appendingPathComponent("pending/\(ids[0])/raw.bin"), encoding: .utf8),
                "Golden Gate Bridge"
            )
        }
    }

    @MainActor
    func testFilenameStemBodyDoesNotDuplicateFileOrMatchingSnippet() async throws {
        // Case 1: suggestedName has extension, body is stem.
        let pdf1 = NSItemProvider()
        pdf1.suggestedName = "Report.pdf"
        pdf1.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(Data("%PDF-1.4\nOne".utf8), nil)
            return nil
        }
        let item1 = NSExtensionItem()
        item1.attributedContentText = NSAttributedString(string: "Report")
        item1.attachments = [pdf1]

        let root1 = tempDirectory.appendingPathComponent("stem-suggested")
        let coord1 = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root1))
        let out1 = await coord1.accept(items: [ShareExtensionItem(item1)])
        let counts1 = ShareImportCopy.batchCounts(for: out1.map(\.result))
        XCTAssertEqual(counts1.saved, 1)
        XCTAssertEqual(counts1.failed, 0)

        // Case 2: suggestedName is nil (resolved from landed file URL) + sibling matching text snippet.
        let source = try makeFile(named: "Report.pdf", data: Data("%PDF-1.4\nTwo".utf8))
        let pdf2 = NSItemProvider(item: source as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let snippet = NSItemProvider(object: "Report" as NSString)
        let item2 = NSExtensionItem()
        item2.attributedContentText = NSAttributedString(string: "Report")
        item2.attachments = [pdf2, snippet]

        let root2 = tempDirectory.appendingPathComponent("stem-landed")
        let coord2 = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root2))
        let out2 = await coord2.accept(items: [ShareExtensionItem(item2)])
        let counts2 = ShareImportCopy.batchCounts(for: out2.map(\.result))
        XCTAssertEqual(counts2.saved, 1)
        XCTAssertEqual(counts2.failed, 0)
    }

    @MainActor
    func testNamedPlistStagesWhileUnnamedBinaryPlistIsTreatedAsAuxiliary() async throws {
        let plistBytes = Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8)
        let named = NSItemProvider()
        named.suggestedName = "Config.plist"
        named.registerDataRepresentation(forTypeIdentifier: UTType.propertyList.identifier, visibility: .all) { done in
            done(plistBytes, nil)
            return nil
        }
        let namedWrapped = ShareExtensionItemProvider(provider: named)
        XCTAssertEqual(namedWrapped.registeredContentType(), UTType.propertyList.identifier)
        XCTAssertFalse(namedWrapped.isAuxiliaryMetadata)

        let root = tempDirectory.appendingPathComponent("plist")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let namedItem = NSExtensionItem()
        namedItem.attachments = [named]
        let namedOut = await coordinator.accept(items: [ShareExtensionItem(namedItem)])
        let namedCounts = ShareImportCopy.batchCounts(for: namedOut.map(\.result))
        XCTAssertEqual(namedCounts.saved, 1)
        XCTAssertEqual(namedCounts.failed, 0)

        let unnamed = NSItemProvider()
        unnamed.registerDataRepresentation(forTypeIdentifier: "com.apple.binary-property-list", visibility: .all) { done in
            done(Data("bplist00".utf8), nil)
            return nil
        }
        let unnamedWrapped = ShareExtensionItemProvider(provider: unnamed)
        XCTAssertNil(unnamedWrapped.registeredContentType())
        XCTAssertTrue(unnamedWrapped.isAuxiliaryMetadata)
        let unnamedItem = NSExtensionItem()
        unnamedItem.attachments = [unnamed]
        let unnamedOut = await coordinator.accept(items: [ShareExtensionItem(unnamedItem)])
        XCTAssertEqual(unnamedOut.map(\.result), [.failure(.unsupported)])
    }

    @MainActor
    func testMultiItemBatchContinuesPastDirectDrawingIncompleteNoteAndTooLarge() async throws {
        let body = "Field notes\nRain at noon \n"
        let drawing = Data([0, 21, 254])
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
        let url = NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/note")) as NSURL)
        let drawingItem = NSExtensionItem()
        drawingItem.attributedContentText = NSAttributedString(string: body)
        drawingItem.attachments = [image, text, url]

        let oversizedItem = NSExtensionItem()
        oversizedItem.attributedContentText = NSAttributedString(string: String(repeating: "a", count: ShareNotePackage.maxBodyBytes + 1))

        let pdfProvider = NSItemProvider()
        pdfProvider.suggestedName = "sibling.pdf"
        pdfProvider.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(Data("%PDF-1.4\nSibling".utf8), nil)
            return nil
        }
        let pdfItem = NSExtensionItem()
        pdfItem.attachments = [pdfProvider]

        let root = tempDirectory.appendingPathComponent("batch-continue")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let outcomes = await coordinator.accept(items: [
            ShareExtensionItem(drawingItem),
            ShareExtensionItem(oversizedItem),
            ShareExtensionItem(pdfItem),
        ])
        let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
        XCTAssertEqual(counts.saved, 2)
        XCTAssertEqual(counts.failed, 1)
    }

    @MainActor
    func testMixedSupportedAndGenuinelyUnsupportedItemsReportsPartialFailure() async throws {
        let folder = tempDirectory.appendingPathComponent("ordinary-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: folder.appendingPathComponent("inside.txt"))
        let pdfFile = try makeFile(named: "good.pdf", data: Data("%PDF-1.4\nGood".utf8))

        let pdfProvider = NSItemProvider(item: pdfFile as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let folderProvider = NSItemProvider(item: folder as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let rtfdProvider = NSItemProvider()
        rtfdProvider.registerDataRepresentation(forTypeIdentifier: "com.apple.rtfd", visibility: .all) { done in
            done(Data("rtfd".utf8), nil)
            return nil
        }
        let auxURL = NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/mixed")) as NSURL)

        let item = NSExtensionItem()
        item.attachments = [pdfProvider, folderProvider, rtfdProvider, auxURL]

        let root = tempDirectory.appendingPathComponent("partial")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let outcomes = await coordinator.accept(items: [ShareExtensionItem(item)])
        let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
        XCTAssertEqual(counts.saved, 1)
        XCTAssertEqual(counts.failed, 2)
        let failures = outcomes.compactMap { outcome -> ShareImportFailure? in
            if case .failure(let f) = outcome.result { return f }
            return nil
        }
        XCTAssertEqual(failures, [.folder, .unsupported])

        // Direct provider batch keeps 1-to-1 semantics for updated ShareExtensionItemProvider.
        let combinedPDF = NSItemProvider()
        combinedPDF.suggestedName = "direct.pdf"
        combinedPDF.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(Data("%PDF-1.4".utf8), nil)
            return nil
        }
        combinedPDF.registerObject(try XCTUnwrap(URL(string: "https://example.invalid/direct.pdf")) as NSURL, visibility: .all)
        let mapItem = NSItemProvider()
        mapItem.registerDataRepresentation(forTypeIdentifier: "com.apple.mapkit.map-item", visibility: .all) { done in
            done(Data("bplist00".utf8), nil)
            return nil
        }
        let direct = await coordinator.accept(providers: [
            ShareExtensionItemProvider(provider: combinedPDF),
            ShareExtensionItemProvider(provider: mapItem),
        ])
        XCTAssertEqual(direct.count, 2)
        if case .success = direct[0] {} else { XCTFail("Expected combined PDF+URL provider to succeed") }
        XCTAssertEqual(direct[1], .failure(.unsupported))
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
