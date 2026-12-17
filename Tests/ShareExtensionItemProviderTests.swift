// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import ImageIO
import JavaScriptCore
import UIKit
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
    func testAnActualURLProviderWithTextPreviewStagesTitleAndURLOnce() async throws {
        let root = tempDirectory.appendingPathComponent("web")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let item = NSExtensionItem()
        item.attributedContentText = NSAttributedString(string: "Web page")
        let page = NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/")) as NSURL)
        page.registerObject("Web page" as NSString, visibility: .all)
        item.attachments = [page]
        let outcomes = await coordinator.accept(item: ShareExtensionItem(item))
        let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
        XCTAssertEqual(counts.saved, 1)
        XCTAssertEqual(counts.failed, 0)
        let ids = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("pending").path)
        XCTAssertEqual(ids.count, 1)
        let id = try XCTUnwrap(ids.first)
        XCTAssertEqual(
            try String(contentsOf: root.appendingPathComponent("pending/\(id)/raw.bin"), encoding: .utf8),
            "Web page\n\nhttps://example.invalid/"
        )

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
    func testAppleMapsShapeSavesPlaceTextAndURLWhileOmittingMapItem() async throws {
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
                "Golden Gate Bridge\n\nhttps://maps.apple/p/example"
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

    func testSharePreprocessingScriptCapturesAndBoundsDOM() throws {
        let scriptURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("SolstoneShareExtension")
            .appendingPathComponent("SharePreprocessing.js")
        let script = try String(contentsOf: scriptURL, encoding: .utf8)

        func runScript(setup: String) throws -> [String: Any] {
            let context = try XCTUnwrap(JSContext())
            var jsError: String?
            context.exceptionHandler = { _, exception in
                jsError = exception?.toString()
            }
            context.evaluateScript(setup)
            context.evaluateScript(script)
            XCTAssertNil(jsError, "JS error: \(jsError ?? "")")
            XCTAssertFalse(try XCTUnwrap(context.evaluateScript("globalThis.ExtensionPreprocessingJS")).isUndefined)
            context.evaluateScript("""
                var __captured = null;
                ExtensionPreprocessingJS.run({
                    completionFunction: function (payload) { __captured = payload; }
                });
            """)
            XCTAssertNil(jsError, "JS error: \(jsError ?? "")")
            return try XCTUnwrap(context.objectForKeyedSubscript("__captured")?.toDictionary() as? [String: Any])
        }

        // Unselected page captures title, URL, and innerText, stripping NUL.
        let full = try runScript(setup: """
            var document = { URL: "https://example.invalid/a\\u0000b", title: "Hel\\u0000lo", body: { innerText: "Body\\u0000 text" } };
            var window = { getSelection: function () { return { toString: function () { return "   \\n\\t "; } }; } };
        """)
        XCTAssertEqual(full["URL"] as? String, "https://example.invalid/ab")
        XCTAssertEqual(full["title"] as? String, "Hello")
        XCTAssertEqual(full["text"] as? String, "Body text")
        XCTAssertEqual(full["truncated"] as? Bool, false)

        // Selection takes precedence and leaves text empty.
        let selected = try runScript(setup: """
            var document = { URL: "https://example.invalid/", title: "Page", body: { innerText: "Full body" } };
            var window = { getSelection: function () { return { toString: function () { return "Highlighted\\u0000"; } }; } };
        """)
        XCTAssertEqual(selected["selection"] as? String, "Highlighted")
        XCTAssertEqual(selected["text"] as? String, "")
        XCTAssertEqual(selected["truncated"] as? Bool, false)

        // Exact 1_000_000 UTF-16 limit is not truncated; 1_000_001 with split surrogate trims cleanly.
        let exact = try runScript(setup: """
            var document = { URL: "https://example.invalid/", title: "T", body: { innerText: "a".repeat(1000000) } };
            var window = { getSelection: function () { return { toString: function () { return ""; } }; } };
        """)
        XCTAssertEqual(exact["truncated"] as? Bool, false)
        XCTAssertEqual((exact["text"] as? String)?.utf16.count, 1_000_000)

        let surrogateBody = try runScript(setup: """
            var document = { URL: "https://example.invalid/", title: "T", body: { innerText: "a".repeat(999999) + "\\uD83D\\uDE00" } };
            var window = { getSelection: function () { return { toString: function () { return ""; } }; } };
        """)
        XCTAssertEqual(surrogateBody["truncated"] as? Bool, true)
        XCTAssertEqual((surrogateBody["text"] as? String)?.utf16.count, 999_999)

        let overSelection = try runScript(setup: """
            var document = { URL: "https://example.invalid/", title: "T", body: { innerText: "" } };
            var window = { getSelection: function () { return { toString: function () { return "x".repeat(1000001); } }; } };
        """)
        XCTAssertEqual(overSelection["truncated"] as? Bool, true)

        let overTitle = try runScript(setup: """
            var document = { URL: "https://example.invalid/", title: "t".repeat(16385), body: { innerText: "" } };
            var window = { getSelection: function () { return { toString: function () { return ""; } }; } };
        """)
        XCTAssertEqual(overTitle["truncated"] as? Bool, true)

        let overURL = try runScript(setup: """
            var document = { URL: "https://example.invalid/" + "u".repeat(16384), title: "T", body: { innerText: "" } };
            var window = { getSelection: function () { return { toString: function () { return ""; } }; } };
        """)
        XCTAssertEqual(overURL["truncated"] as? Bool, true)

        // Null body and throwing getters still call completionFunction.
        let throwing = try runScript(setup: """
            var document = {
                URL: "https://example.invalid/empty",
                title: "Empty",
                get body() { return null; }
            };
            var window = { getSelection: function () { throw new Error("blocked"); } };
        """)
        XCTAssertEqual(throwing["URL"] as? String, "https://example.invalid/empty")
        XCTAssertEqual(throwing["text"] as? String, "")
        XCTAssertEqual(throwing["truncated"] as? Bool, false)

        let throwingInner = try runScript(setup: """
            var document = {
                URL: "https://example.invalid/err",
                title: "Err",
                body: { get innerText() { throw new Error("no layout"); } }
            };
            var window = { getSelection: function () { return { toString: function () { return ""; } }; } };
        """)
        XCTAssertEqual(throwingInner["text"] as? String, "")
        XCTAssertEqual(throwingInner["truncated"] as? Bool, false)
    }

    @MainActor
    func testPreprocessedWebPageStagesQuickTextAndSuppressesSiblingURL() async throws {
        let root = tempDirectory.appendingPathComponent("safari-page")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))

        let pageItem = NSExtensionItem()
        pageItem.attachments = [Self.webPageProvider(
            url: "https://example.invalid/receipt",
            title: "Order\0 confirmed",
            selection: "",
            text: "Item 1\0 - $12",
            truncated: false
        )]
        let siblingURL = NSExtensionItem()
        siblingURL.attributedContentText = NSAttributedString(string: "Order confirmed")
        siblingURL.attachments = [NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/receipt")) as NSURL)]

        let outcomes = await coordinator.accept(items: [ShareExtensionItem(pageItem), ShareExtensionItem(siblingURL)])
        let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
        XCTAssertEqual(counts.saved, 1)
        XCTAssertEqual(counts.failed, 0)
        guard case .success(let id)? = outcomes.first?.result else { return XCTFail("Expected staged web page") }
        let staged = root.appendingPathComponent("pending/\(id.uuidString.lowercased())")
        let raw = try Data(contentsOf: staged.appendingPathComponent("raw.bin"))
        XCTAssertFalse(raw.contains(0))
        XCTAssertEqual(String(decoding: raw, as: UTF8.self), "Order confirmed\nhttps://example.invalid/receipt\n\nItem 1 - $12")
        let note = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: staged.appendingPathComponent("item.json"))) as? [String: Any])
        XCTAssertEqual(note["source"] as? String, "quick")
        XCTAssertEqual(note["content_type"] as? String ?? note["contentType"] as? String, "public.plain-text")
        XCTAssertEqual(note["filename"] as? String, "shared-page.txt")
        let request = try JSONDecoder().decode(
            ShareImportStore.RequestDescriptor.self,
            from: Data(contentsOf: staged.appendingPathComponent("request.json"))
        )
        XCTAssertEqual(request.source, "quick")
        XCTAssertEqual(request.contentType, "text/plain")

        // Selection wins over text, and title == URL deduplicates.
        let selRoot = tempDirectory.appendingPathComponent("safari-sel")
        let selCoordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: selRoot))
        let selItem = NSExtensionItem()
        selItem.attachments = [Self.webPageProvider(
            url: "https://example.invalid/same",
            title: "https://example.invalid/same",
            selection: "Selected sentence",
            text: "Entire body",
            truncated: false
        )]
        let selOut = await selCoordinator.accept(item: ShareExtensionItem(selItem))
        guard case .success(let selID)? = selOut.first?.result else { return XCTFail("Expected selected page") }
        XCTAssertEqual(
            try String(contentsOf: selRoot.appendingPathComponent("pending/\(selID.uuidString.lowercased())/raw.bin"), encoding: .utf8),
            "https://example.invalid/same\n\nSelected sentence"
        )
    }

    @MainActor
    func testPreprocessedWebPageTooLargeAndNoRoomSuppressSameURLOnly() async throws {
        // Truncated page fails .tooLarge, suppresses same URL, still stages different URL.
        let root = tempDirectory.appendingPathComponent("safari-trunc")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let truncItem = NSExtensionItem()
        truncItem.attachments = [Self.webPageProvider(
            url: "https://example.invalid/big",
            title: "Big",
            selection: "",
            text: "partial",
            truncated: true
        )]
        let sameURL = NSExtensionItem()
        sameURL.attachments = [NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/big")) as NSURL)]
        let otherURL = NSExtensionItem()
        otherURL.attachments = [NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/other")) as NSURL)]

        let outcomes = await coordinator.accept(items: [
            ShareExtensionItem(truncItem),
            ShareExtensionItem(sameURL),
            ShareExtensionItem(otherURL),
        ])
        let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
        XCTAssertEqual(counts.saved, 1)
        XCTAssertEqual(counts.failed, 1)
        XCTAssertTrue(outcomes.contains { $0.result == .failure(.tooLarge) })
        let ids = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("pending").path)
        XCTAssertEqual(ids.count, 1)
        let id = try XCTUnwrap(ids.first)
        XCTAssertEqual(
            try String(contentsOf: root.appendingPathComponent("pending/\(id)/raw.bin"), encoding: .utf8),
            "https://example.invalid/other"
        )

        // UTF-8 body > maxBodyBytes fails .tooLarge even when truncated == false.
        let bigRoot = tempDirectory.appendingPathComponent("safari-utf8")
        let bigCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: bigRoot))
        let bigText = String(repeating: "a", count: ShareNotePackage.maxBodyBytes + 1)
        let bigItem = NSExtensionItem()
        bigItem.attachments = [Self.webPageProvider(
            url: "https://example.invalid/huge",
            title: "Huge",
            selection: "",
            text: bigText,
            truncated: false
        )]
        let bigSame = NSExtensionItem()
        bigSame.attachments = [NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/huge")) as NSURL)]
        let bigOut = await bigCoord.accept(items: [ShareExtensionItem(bigItem), ShareExtensionItem(bigSame)])
        XCTAssertEqual(bigOut.map(\.result), [.failure(.tooLarge)])

        // .noRoom on web page also suppresses same-URL sibling.
        let noRoomQueue = FailingEnqueueQueue(error: ShareImportStoreError.noRoom)
        let noRoomCoord = ShareImportCoordinator(queue: noRoomQueue)
        let okItem = NSExtensionItem()
        okItem.attachments = [Self.webPageProvider(
            url: "https://example.invalid/noroom",
            title: "Room",
            selection: "",
            text: "Hello",
            truncated: false
        )]
        let noRoomSame = NSExtensionItem()
        noRoomSame.attachments = [NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/noroom")) as NSURL)]
        let noRoomOut = await noRoomCoord.accept(items: [ShareExtensionItem(okItem), ShareExtensionItem(noRoomSame)])
        XCTAssertEqual(noRoomOut.map(\.result), [.failure(.noRoom)])
    }

    @MainActor
    func testEmptyOrFileOnlyOrCorruptWebPageFallsBackToURLOrUnsupported() async throws {
        let empty = Self.webPageProvider(url: "", title: "  ", selection: "", text: "\n", truncated: false)
        let fileOnly = Self.webPageProvider(url: "file:///etc/passwd", title: "", selection: "", text: "", truncated: false)
        let corrupt = NSItemProvider()
        corrupt.registerDataRepresentation(forTypeIdentifier: "com.apple.binary-property-list", visibility: .all) { done in
            done(Data("bplist00".utf8), nil)
            return nil
        }

        for provider in [empty, fileOnly, corrupt] {
            // Alone -> .unsupported
            let soloRoot = tempDirectory.appendingPathComponent("solo-\(UUID().uuidString)")
            let soloCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: soloRoot))
            let solo = NSExtensionItem()
            solo.attachments = [provider]
            let soloOut = await soloCoord.accept(item: ShareExtensionItem(solo))
            XCTAssertEqual(soloOut.map(\.result), [.failure(.unsupported)])

            // With sibling public.url -> falls back to URL
            let fbRoot = tempDirectory.appendingPathComponent("fb-\(UUID().uuidString)")
            let fbCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: fbRoot))
            let fb = NSExtensionItem()
            fb.attachments = [provider, NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/fb")) as NSURL)]
            let fbOut = await fbCoord.accept(item: ShareExtensionItem(fb))
            let fbCounts = ShareImportCopy.batchCounts(for: fbOut.map(\.result))
            XCTAssertEqual(fbCounts.saved, 1)
            XCTAssertEqual(fbCounts.failed, 0)
            let ids = try FileManager.default.contentsOfDirectory(atPath: fbRoot.appendingPathComponent("pending").path)
            let id = try XCTUnwrap(ids.first)
            XCTAssertEqual(
                try String(contentsOf: fbRoot.appendingPathComponent("pending/\(id)/raw.bin"), encoding: .utf8),
                "https://example.invalid/fb"
            )
        }
    }

    @MainActor
    func testBareURLEncodingsPreviewBundlesAndBoundaryDedup() async throws {
        // Preview bundles: HTML and JPEG paired with public.url on one provider.
        for previewType in [UTType.html.identifier, UTType.jpeg.identifier] {
            let root = tempDirectory.appendingPathComponent("preview-\(UUID().uuidString)")
            let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
            let provider = NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/article")) as NSURL)
            provider.registerDataRepresentation(forTypeIdentifier: previewType, visibility: .all) { done in
                done(Data("<html>preview</html>".utf8), nil)
                return nil
            }
            let item = NSExtensionItem()
            item.attributedContentText = NSAttributedString(string: "Great article")
            item.attachments = [provider]
            let outcomes = await coordinator.accept(item: ShareExtensionItem(item))
            let previewCounts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
            XCTAssertEqual(previewCounts.saved, 1)
            XCTAssertEqual(previewCounts.failed, 0)
            let ids = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("pending").path)
            let id = try XCTUnwrap(ids.first)
            XCTAssertEqual(
                try String(contentsOf: root.appendingPathComponent("pending/\(id)/raw.bin"), encoding: .utf8),
                "Great article\n\nhttps://example.invalid/article"
            )
        }

        // Data, bplist00 NSURL, and NSString encodings.
        let archivedURL = try NSKeyedArchiver.archivedData(
            withRootObject: try XCTUnwrap(URL(string: "https://example.invalid/archived")) as NSURL,
            requiringSecureCoding: true
        )
        let dataProvider = NSItemProvider(item: Data("https://example.invalid/data".utf8) as NSData, typeIdentifier: UTType.url.identifier)
        let bplistProvider = NSItemProvider(item: archivedURL as NSData, typeIdentifier: UTType.url.identifier)
        let stringProvider = NSItemProvider(item: "  https://example.invalid/string  \n" as NSString, typeIdentifier: UTType.url.identifier)
        let relativeURL = try XCTUnwrap(URL(string: "sub/page", relativeTo: URL(string: "https://example.invalid/dir/")))
        let relativeProvider = NSItemProvider(object: relativeURL as NSURL)
        let encRoot = tempDirectory.appendingPathComponent("enc")
        let encCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: encRoot))
        let encItem = NSExtensionItem()
        encItem.attachments = [dataProvider, bplistProvider, stringProvider, relativeProvider]
        let encOut = await encCoord.accept(item: ShareExtensionItem(encItem))
        let encCounts = ShareImportCopy.batchCounts(for: encOut.map(\.result))
        XCTAssertEqual(encCounts.saved, 1)
        XCTAssertEqual(encCounts.failed, 0)
        let encIDs = try FileManager.default.contentsOfDirectory(atPath: encRoot.appendingPathComponent("pending").path)
        let encID = try XCTUnwrap(encIDs.first)
        XCTAssertEqual(
            try String(contentsOf: encRoot.appendingPathComponent("pending/\(encID)/raw.bin"), encoding: .utf8),
            "https://example.invalid/data\n\nhttps://example.invalid/archived\n\nhttps://example.invalid/string\n\nhttps://example.invalid/dir/sub/page"
        )

        // Token-boundary dedup: prefix-collision stays; exact boundary match is omitted.
        XCTAssertFalse(ShareImportCoordinator.containsURL("https://example.invalid/page", in: "https://example.invalid/page-2"))
        XCTAssertFalse(ShareImportCoordinator.containsURL("https://example.invalid/page", in: "https://example.invalid/page.html"))
        XCTAssertTrue(ShareImportCoordinator.containsURL("https://example.invalid/page", in: "See (https://example.invalid/page)."))
        XCTAssertTrue(ShareImportCoordinator.containsURL("https://example.invalid/page", in: "https://example.invalid/page!"))

        let prefixRoot = tempDirectory.appendingPathComponent("prefix")
        let prefixCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: prefixRoot))
        let prefixItem = NSExtensionItem()
        prefixItem.attributedContentText = NSAttributedString(string: "Compare https://example.invalid/page-2")
        prefixItem.attachments = [NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/page")) as NSURL)]
        let prefixOut = await prefixCoord.accept(item: ShareExtensionItem(prefixItem))
        guard case .success(let prefixID)? = prefixOut.first?.result else { return XCTFail("Expected staged note") }
        XCTAssertEqual(
            try String(contentsOf: prefixRoot.appendingPathComponent("pending/\(prefixID.uuidString.lowercased())/raw.bin"), encoding: .utf8),
            "Compare https://example.invalid/page-2\n\nhttps://example.invalid/page"
        )

        // Duplicate snippet matching baseText still keeps baseText when URL fails.
        let dupRoot = tempDirectory.appendingPathComponent("dup-snippet")
        let dupCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: dupRoot))
        let dupItem = NSExtensionItem()
        dupItem.attributedContentText = NSAttributedString(string: "Kept note")
        dupItem.attachments = [
            NSItemProvider(item: "javascript:alert(1)" as NSString, typeIdentifier: UTType.url.identifier),
            NSItemProvider(object: "Kept note" as NSString),
        ]
        let dupOut = await dupCoord.accept(item: ShareExtensionItem(dupItem))
        let dupCounts = ShareImportCopy.batchCounts(for: dupOut.map(\.result))
        XCTAssertEqual(dupCounts.saved, 1)
        XCTAssertEqual(dupCounts.failed, 1)
        let dupIDs = try FileManager.default.contentsOfDirectory(atPath: dupRoot.appendingPathComponent("pending").path)
        let dupID = try XCTUnwrap(dupIDs.first)
        XCTAssertEqual(
            try String(contentsOf: dupRoot.appendingPathComponent("pending/\(dupID)/raw.bin"), encoding: .utf8),
            "Kept note"
        )
    }

    @MainActor
    func testDisallowedURLsAndInvitationWithURLFailUnsupportedWithoutLeakingText() async throws {
        let oversized = "https://example.invalid/" + String(repeating: "a", count: 16 * 1024)
        let fileBasePlist = try PropertyListSerialization.data(fromPropertyList: ["/etc/passwd", "file:///"], format: .binary, options: 0)
        let jsBasePlist = try PropertyListSerialization.data(fromPropertyList: ["javascript:alert(1)", "https://example.invalid/"], format: .binary, options: 0)
        let badProviders: [NSItemProvider] = [
            NSItemProvider(item: "file:///etc/passwd" as NSString, typeIdentifier: UTType.url.identifier),
            NSItemProvider(item: "javascript:alert(1)" as NSString, typeIdentifier: UTType.url.identifier),
            NSItemProvider(item: "JAVASCRIPT:alert(1)" as NSString, typeIdentifier: UTType.url.identifier),
            NSItemProvider(item: "data:text/plain,hi" as NSString, typeIdentifier: UTType.url.identifier),
            NSItemProvider(item: "about:blank" as NSString, typeIdentifier: UTType.url.identifier),
            NSItemProvider(item: "example.com" as NSString, typeIdentifier: UTType.url.identifier),
            NSItemProvider(object: try XCTUnwrap(URL(string: oversized)) as NSURL),
            NSItemProvider(item: fileBasePlist as NSData, typeIdentifier: UTType.url.identifier),
            NSItemProvider(item: jsBasePlist as NSData, typeIdentifier: UTType.url.identifier),
            NSItemProvider(item: oversized as NSString, typeIdentifier: UTType.url.identifier),
            NSItemProvider(item: Data(oversized.utf8) as NSData, typeIdentifier: UTType.url.identifier),
            NSItemProvider(item: Data("bplist00corrupt".utf8) as NSData, typeIdentifier: UTType.url.identifier),
        ]
        for bad in badProviders {
            let root = tempDirectory.appendingPathComponent("bad-\(UUID().uuidString)")
            let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
            let item = NSExtensionItem()
            item.attributedContentText = NSAttributedString(string: "Must not leak")
            item.attachments = [bad]
            let outcomes = await coordinator.accept(item: ShareExtensionItem(item))
            XCTAssertEqual(outcomes.map(\.result), [.failure(.unsupported)])
            let pending = root.appendingPathComponent("pending").path
            if FileManager.default.fileExists(atPath: pending) {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pending), [])
            }
        }

        // SWCollaborationMetadata paired with public.url fails .unsupported and leaks no text.
        let inviteRoot = tempDirectory.appendingPathComponent("invite-url")
        let inviteCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: inviteRoot))
        let invite = NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/collab")) as NSURL)
        invite.registerDataRepresentation(forTypeIdentifier: "com.apple.SharedWithYou.SWCollaborationMetadata", visibility: .all) { done in
            done(Data("invite".utf8), nil)
            return nil
        }
        let inviteItem = NSExtensionItem()
        inviteItem.attributedContentText = NSAttributedString(string: "Secret title")
        inviteItem.attachments = [invite]
        let inviteOut = await inviteCoord.accept(item: ShareExtensionItem(inviteItem))
        XCTAssertEqual(inviteOut.map(\.result), [.failure(.unsupported)])
        let pending = inviteRoot.appendingPathComponent("pending").path
        if FileManager.default.fileExists(atPath: pending) {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pending), [])
        }
    }

    @MainActor
    func testMixedSharesDeferralAndNoDuplication() async throws {
        // 1. Failing concrete file + item.text + auxiliary URL stages item.text once (not twice).
        let failRoot = tempDirectory.appendingPathComponent("fail-file")
        let failCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: failRoot))
        let missingPDF = NSItemProvider()
        missingPDF.suggestedName = "broken.pdf"
        missingPDF.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(nil, NSError(domain: "test", code: 1))
            return nil
        }
        let failItem = NSExtensionItem()
        failItem.attributedContentText = NSAttributedString(string: "Once only")
        failItem.attachments = [
            missingPDF,
            NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/fail")) as NSURL),
        ]
        let failOut = await failCoord.accept(item: ShareExtensionItem(failItem))
        let failCounts = ShareImportCopy.batchCounts(for: failOut.map(\.result))
        XCTAssertEqual(failCounts.saved, 1)
        XCTAssertEqual(failCounts.failed, 1)

        // 2. Standalone plain text + sibling URL item -> both stage.
        let bothRoot = tempDirectory.appendingPathComponent("text-and-url")
        let bothCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: bothRoot))
        let textItem = NSExtensionItem()
        textItem.attributedContentText = NSAttributedString(string: "Standalone note")
        let urlItem = NSExtensionItem()
        urlItem.attachments = [NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/link")) as NSURL)]
        let bothOut = await bothCoord.accept(items: [ShareExtensionItem(textItem), ShareExtensionItem(urlItem)])
        let bothCounts = ShareImportCopy.batchCounts(for: bothOut.map(\.result))
        XCTAssertEqual(bothCounts.saved, 2)
        XCTAssertEqual(bothCounts.failed, 0)

        // 3. Succeeding concrete file + deferred item carrying snippetProvider -> snippet still stages.
        let snipRoot = tempDirectory.appendingPathComponent("file-and-snip")
        let snipCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: snipRoot))
        let pdf = NSItemProvider()
        pdf.suggestedName = "doc.pdf"
        pdf.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { done in
            done(Data("%PDF-1.4".utf8), nil)
            return nil
        }
        let pdfItem = NSExtensionItem()
        pdfItem.attachments = [pdf]
        let deferredSnipItem = NSExtensionItem()
        deferredSnipItem.attachments = [
            NSItemProvider(object: try XCTUnwrap(URL(string: "https://example.invalid/drop")) as NSURL),
            NSItemProvider(object: "Keep this snippet" as NSString),
        ]
        let snipOut = await snipCoord.accept(items: [ShareExtensionItem(pdfItem), ShareExtensionItem(deferredSnipItem)])
        let snipCounts = ShareImportCopy.batchCounts(for: snipOut.map(\.result))
        XCTAssertEqual(snipCounts.saved, 2)
        XCTAssertEqual(snipCounts.failed, 0)
        let snipIDs = try FileManager.default.contentsOfDirectory(atPath: snipRoot.appendingPathComponent("pending").path)
        let texts = snipIDs.compactMap {
            try? String(contentsOf: snipRoot.appendingPathComponent("pending/\($0)/raw.bin"), encoding: .utf8)
        }
        XCTAssertTrue(texts.contains("Keep this snippet"))
        XCTAssertFalse(texts.contains { $0.contains("https://example.invalid/drop") })
    }

    @MainActor
    func testKeyedArchiveUIImageDecodesToPNGAndHEICTranscodesToJPEG() async throws {
        // Wide 4x2 image oriented .right -> normalized PNG should be 2x4 with orientation .up.
        let wide = Self.makeSolidImage(width: 4, height: 2, color: .red)
        let oriented = UIImage(cgImage: try XCTUnwrap(wide.cgImage), scale: 1, orientation: .right)
        let archive = try NSKeyedArchiver.archivedData(withRootObject: oriented, requiringSecureCoding: true)
        let archiveFile = try makeFile(named: "archived.jpg", data: archive)

        // MIME "image/jpeg" with suggestedName == nil, refusing loadObject -> PNG named "image.png".
        let root = tempDirectory.appendingPathComponent("keyed-png")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))
        let provider = ImageTestItemProvider(
            types: ["image/jpeg"],
            fileURL: archiveFile,
            isInPlace: true,
            fallbackImage: nil,
            canLoadUIImage: false
        )
        let result = await coordinator.accept(provider: ShareExtensionItemProvider(provider: provider))
        guard case .success(let id) = result else { return XCTFail("Expected decoded PNG, got \(result)") }
        XCTAssertEqual(provider.loadObjectCount, 0)
        let staged = root.appendingPathComponent("pending/\(id.uuidString.lowercased())")
        let bytes = try Data(contentsOf: staged.appendingPathComponent("raw.bin"))
        XCTAssertEqual(Array(bytes.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual((props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 4)
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        XCTAssertEqual(orientation, 1)
        let note = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: staged.appendingPathComponent("item.json"))) as? [String: Any])
        XCTAssertEqual(note["content_type"] as? String ?? note["contentType"] as? String, UTType.png.identifier)
        XCTAssertEqual(note["filename"] as? String, "image.png")

        // Advertised as public.heic or public.tiff with suggestedName -> transcodes to JPEG with .jpg extension.
        for (index, advertisedType) in [UTType.heic.identifier, UTType.tiff.identifier].enumerated() {
            let transRoot = tempDirectory.appendingPathComponent("keyed-trans-\(index)")
            let transCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: transRoot))
            let transProvider = ImageTestItemProvider(
                types: [advertisedType],
                fileURL: archiveFile,
                isInPlace: false,
                fallbackImage: nil,
                canLoadUIImage: false
            )
            transProvider.suggestedName = "photo.\(index == 0 ? "heic" : "tiff")"
            let transResult = await transCoord.accept(provider: ShareExtensionItemProvider(provider: transProvider))
            guard case .success(let transID) = transResult else { return XCTFail("Expected transcoded JPEG for \(advertisedType), got \(transResult)") }
            let transStaged = transRoot.appendingPathComponent("pending/\(transID.uuidString.lowercased())")
            let jpegBytes = try Data(contentsOf: transStaged.appendingPathComponent("raw.bin"))
            XCTAssertEqual(Array(jpegBytes.prefix(2)), [0xFF, 0xD8])
            let transNote = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: transStaged.appendingPathComponent("item.json"))) as? [String: Any])
            XCTAssertEqual(transNote["content_type"] as? String ?? transNote["contentType"] as? String, UTType.jpeg.identifier)
            XCTAssertEqual(transNote["filename"] as? String, "photo.jpg")
        }

        // renderPNGData downscales when exceeding edge cap and fullResolutionPixels.
        let medium = Self.makeSolidImage(width: 400, height: 200, color: .blue)
        let scaledData = try ShareExtensionItemProvider.renderPNGData(from: medium, maxEncodedEdge: 100, fullResolutionPixels: 10_000)
        let scaledSource = try XCTUnwrap(CGImageSourceCreateWithData(scaledData as CFData, nil))
        let scaledProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(scaledSource, 0, nil) as? [CFString: Any])
        XCTAssertEqual((scaledProps[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 100)
        XCTAssertEqual((scaledProps[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 50)

        let unscaledData = try ShareExtensionItemProvider.renderPNGData(from: medium, maxEncodedEdge: 100, fullResolutionPixels: 100_000)
        let unscaledSource = try XCTUnwrap(CGImageSourceCreateWithData(unscaledData as CFData, nil))
        let unscaledProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(unscaledSource, 0, nil) as? [CFString: Any])
        XCTAssertEqual((unscaledProps[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 400)

        // > 32 MiB bplist00 archive fails .tooLarge without calling loadObject.
        let hugeURL = tempDirectory.appendingPathComponent("huge.jpg")
        FileManager.default.createFile(atPath: hugeURL.path, contents: Data("bplist00".utf8))
        let hugeHandle = try FileHandle(forWritingTo: hugeURL)
        try hugeHandle.truncate(atOffset: 32 * 1024 * 1024 + 1)
        try hugeHandle.close()
        let hugeProvider = ImageTestItemProvider(
            types: [UTType.jpeg.identifier],
            fileURL: hugeURL,
            isInPlace: true,
            fallbackImage: wide,
            canLoadUIImage: true
        )
        let hugeResult = await coordinator.accept(provider: ShareExtensionItemProvider(provider: hugeProvider))
        XCTAssertEqual(hugeResult, .failure(.tooLarge))
        XCTAssertEqual(hugeProvider.loadObjectCount, 0)
        XCTAssertEqual(hugeProvider.loadFileRepresentationCount, 0)
    }

    @MainActor
    func testCorruptKeyedArchiveAndTypedImageFallbackRules() async throws {
        let fallback = Self.makeSolidImage(width: 6, height: 6, color: .green)
        let corruptArchive = try makeFile(named: "corrupt.jpg", data: Data("bplist00not-valid".utf8))
        let root = tempDirectory.appendingPathComponent("img-fallback")
        let coordinator = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: root))

        // Corrupt bplist00 with loadObject -> succeeds via fallback without calling loadFileRepresentation.
        let recovering = ImageTestItemProvider(
            types: [UTType.jpeg.identifier],
            fileURL: corruptArchive,
            isInPlace: true,
            fallbackImage: fallback,
            canLoadUIImage: true
        )
        let recovered = await coordinator.accept(provider: ShareExtensionItemProvider(provider: recovering))
        guard case .success(let recID) = recovered else { return XCTFail("Expected loadObject recovery, got \(recovered)") }
        XCTAssertEqual(recovering.loadFileRepresentationCount, 0)
        XCTAssertEqual(recovering.loadObjectCount, 1)
        let recBytes = try Data(contentsOf: root.appendingPathComponent("pending/\(recID.uuidString.lowercased())/raw.bin"))
        XCTAssertEqual(Array(recBytes.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // Corrupt bplist00 without loadObject -> .undecodable, no raw bplist00 copied.
        let soloRoot = tempDirectory.appendingPathComponent("img-corrupt-solo")
        let soloCoord = ShareImportCoordinator(queue: ShareImportStore(cacheRootURL: soloRoot))
        let noFallback = ImageTestItemProvider(
            types: [UTType.jpeg.identifier],
            fileURL: corruptArchive,
            isInPlace: true,
            fallbackImage: nil,
            canLoadUIImage: false
        )
        let noFallbackResult = await soloCoord.accept(provider: ShareExtensionItemProvider(provider: noFallback))
        XCTAssertEqual(noFallbackResult, .failure(.undecodable))
        XCTAssertEqual(noFallback.loadFileRepresentationCount, 0)
        let pending = soloRoot.appendingPathComponent("pending").path
        if FileManager.default.fileExists(atPath: pending) {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pending), [])
        }

        // Image whose file representations fail with provider error -> falls back to loadObject.
        let failingFiles = ImageTestItemProvider(
            types: [UTType.png.identifier],
            fileURL: nil,
            isInPlace: true,
            fileError: NSError(domain: "test", code: 42),
            fallbackImage: fallback,
            canLoadUIImage: true
        )
        let fileFallback = await coordinator.accept(provider: ShareExtensionItemProvider(provider: failingFiles))
        if case .success = fileFallback {} else { XCTFail("Expected typed image fallback, got \(fileFallback)") }
        XCTAssertEqual(failingFiles.loadFileRepresentationCount, 1)
        XCTAssertEqual(failingFiles.loadObjectCount, 1)

        // Corrupt non-bplist00 HEIC -> .undecodable, loadObject == 0.
        let corruptHEIC = try makeFile(named: "bad.heic", data: Data("not-a-heic-file".utf8))
        let heicProvider = ImageTestItemProvider(
            types: [UTType.heic.identifier],
            fileURL: corruptHEIC,
            isInPlace: true,
            fallbackImage: fallback,
            canLoadUIImage: true
        )
        let heicResult = await coordinator.accept(provider: ShareExtensionItemProvider(provider: heicProvider))
        XCTAssertEqual(heicResult, .failure(.undecodable))
        XCTAssertEqual(heicProvider.loadObjectCount, 0)

        // .noRoom during archive image delivery -> .noRoom, loadObject == 0.
        let validArchive = try NSKeyedArchiver.archivedData(withRootObject: fallback, requiringSecureCoding: true)
        let validFile = try makeFile(named: "valid-archived.jpg", data: validArchive)
        let noRoomStore = ShareImportStore(
            cacheRootURL: tempDirectory.appendingPathComponent("img-noroom"),
            payloadIO: NoRoomPayloadIO()
        )
        let noRoomCoord = ShareImportCoordinator(queue: noRoomStore)
        let noRoomProvider = ImageTestItemProvider(
            types: [UTType.jpeg.identifier],
            fileURL: validFile,
            isInPlace: true,
            fallbackImage: fallback,
            canLoadUIImage: true
        )
        let noRoomResult = await noRoomCoord.accept(provider: ShareExtensionItemProvider(provider: noRoomProvider))
        XCTAssertEqual(noRoomResult, .failure(.noRoom))
        XCTAssertEqual(noRoomProvider.loadObjectCount, 0)

        // Multi-frame TIFF -> .unsupported, never flattened via loadFileRepresentation or loadObject.
        let multiTIFFURL = tempDirectory.appendingPathComponent("multi.tiff")
        let tiffDest = try XCTUnwrap(CGImageDestinationCreateWithURL(multiTIFFURL as CFURL, UTType.tiff.identifier as CFString, 2, nil))
        let frame1 = try XCTUnwrap(Self.makeSolidImage(width: 4, height: 4, color: .red).cgImage)
        let frame2 = try XCTUnwrap(Self.makeSolidImage(width: 4, height: 4, color: .blue).cgImage)
        CGImageDestinationAddImage(tiffDest, frame1, nil)
        CGImageDestinationAddImage(tiffDest, frame2, nil)
        XCTAssertTrue(CGImageDestinationFinalize(tiffDest))
        let multiTIFFProvider = ImageTestItemProvider(
            types: [UTType.tiff.identifier],
            fileURL: multiTIFFURL,
            isInPlace: true,
            fallbackImage: fallback,
            canLoadUIImage: true
        )
        let multiTIFFResult = await coordinator.accept(provider: ShareExtensionItemProvider(provider: multiTIFFProvider))
        XCTAssertEqual(multiTIFFResult, .failure(.unsupported))
        XCTAssertEqual(multiTIFFProvider.loadFileRepresentationCount, 0)
        XCTAssertEqual(multiTIFFProvider.loadObjectCount, 0)

        // Task cancellation -> loadObject == 0 and loadFileRepresentation == 0 once in-place load is entered.
        let heldProvider = ImageTestItemProvider(
            types: [UTType.jpeg.identifier],
            fileURL: validFile,
            isInPlace: true,
            holdInPlace: true,
            fallbackImage: fallback,
            canLoadUIImage: true
        )
        var task: Task<ShareImportResult, Never>?
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            heldProvider.setOnInPlaceEntered { entered.resume() }
            task = Task { @MainActor in
                await coordinator.accept(provider: ShareExtensionItemProvider(provider: heldProvider, timeout: 10))
            }
        }
        task?.cancel()
        _ = await task?.value
        XCTAssertEqual(heldProvider.loadInPlaceCount, 1)
        XCTAssertEqual(heldProvider.loadObjectCount, 0)
        XCTAssertEqual(heldProvider.loadFileRepresentationCount, 0)
    }

    private static func webPageProvider(
        url: String,
        title: String,
        selection: String,
        text: String,
        truncated: Bool
    ) -> NSItemProvider {
        let payload: NSDictionary = [
            NSExtensionJavaScriptPreprocessingResultsKey: [
                "URL": url,
                "title": title,
                "selection": selection,
                "text": text,
                "truncated": truncated,
            ] as NSDictionary,
        ]
        return NSItemProvider(item: payload, typeIdentifier: UTType.propertyList.identifier)
    }

    private static func makeSolidImage(width: Int, height: Int, color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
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

private final class NoRoomPayloadIO: ShareImportPayloadIO, @unchecked Sendable {
    private let base = FoundationShareImportPayloadIO()

    func byteCount(at url: URL) throws -> Int64 { try self.base.byteCount(at: url) }
    func itemDates(at url: URL) throws -> (created: Date?, modified: Date?) { try self.base.itemDates(at: url) }
    func importantUsageCapacity(at url: URL) throws -> Int64? { 0 }
    func copyItem(at sourceURL: URL, to destinationURL: URL) throws { try self.base.copyItem(at: sourceURL, to: destinationURL) }
    func readWholeFile(at url: URL) throws -> Data { try self.base.readWholeFile(at: url) }
}

@MainActor
private final class FailingEnqueueQueue: ShareImportQueueing {
    let error: Error
    init(error: Error) { self.error = error }
    func beginEnqueue() throws -> ShareImportEnqueueHandle { throw self.error }
    func makeFileSink(
        handle: ShareImportEnqueueHandle,
        operation: ShareImportLandingOperation,
        inboundContentType: String,
        suggestedFilename: String?
    ) -> any ShareFileSink {
        fatalError("unexpected makeFileSink")
    }
    func commitEnqueue(
        handle: ShareImportEnqueueHandle,
        delivery: ShareFileDelivery,
        source: String,
        targetJournal: String,
        originApp: String?,
        handoff: ShareImportHandoff?
    ) throws -> UUID {
        throw self.error
    }
    func abortEnqueue(_ handle: ShareImportEnqueueHandle) {}
}

private final class ImageTestItemProvider: NSItemProvider, @unchecked Sendable {
    private var types: [String] = []
    private var fileURL: URL?
    private var offersInPlace = false
    private var fileError: Error?
    private var holdInPlace = false
    private var fallbackImage: UIImage?
    private var canLoadUIImage = false
    private let lock = NSLock()
    private var inPlaceCount = 0
    private var fileRepresentationCount = 0
    private var objectLoadCount = 0
    private var onInPlaceEntered: (@Sendable () -> Void)?

    var loadInPlaceCount: Int { self.lock.withLock { self.inPlaceCount } }
    var loadFileRepresentationCount: Int { self.lock.withLock { self.fileRepresentationCount } }
    var loadObjectCount: Int { self.lock.withLock { self.objectLoadCount } }

    func setOnInPlaceEntered(_ handler: @escaping @Sendable () -> Void) {
        self.lock.withLock { self.onInPlaceEntered = handler }
    }

    override init() {
        super.init()
    }

    convenience init(
        types: [String],
        fileURL: URL?,
        isInPlace: Bool,
        fileError: Error? = nil,
        holdInPlace: Bool = false,
        fallbackImage: UIImage?,
        canLoadUIImage: Bool
    ) {
        self.init()
        self.types = types
        self.fileURL = fileURL
        self.offersInPlace = isInPlace
        self.fileError = fileError
        self.holdInPlace = holdInPlace
        self.fallbackImage = fallbackImage
        self.canLoadUIImage = canLoadUIImage
    }

    override var registeredTypeIdentifiers: [String] { self.types }

    override func canLoadObject(ofClass aClass: any NSItemProviderReading.Type) -> Bool {
        if aClass == UIImage.self { return self.canLoadUIImage }
        return super.canLoadObject(ofClass: aClass)
    }

    override func loadObject(
        ofClass aClass: any NSItemProviderReading.Type,
        completionHandler: @escaping @Sendable ((any NSItemProviderReading)?, (any Error)?) -> Void
    ) -> Progress {
        if aClass == UIImage.self {
            self.lock.withLock { self.objectLoadCount += 1 }
            let image = self.fallbackImage
            DispatchQueue.global(qos: .userInitiated).async {
                completionHandler(image, image == nil ? NSError(domain: "test", code: 99) : nil)
            }
            return Progress()
        }
        return super.loadObject(ofClass: aClass, completionHandler: completionHandler)
    }

    override func loadInPlaceFileRepresentation(
        forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (URL?, Bool, (any Error)?) -> Void
    ) -> Progress {
        let entered = self.lock.withLock { () -> (@Sendable () -> Void)? in
            self.inPlaceCount += 1
            let callback = self.onInPlaceEntered
            self.onInPlaceEntered = nil
            return callback
        }
        entered?()
        if self.holdInPlace { return Progress() }
        let url = self.fileURL
        let inPlace = self.offersInPlace
        let error = self.fileError
        DispatchQueue.global(qos: .userInitiated).async {
            completionHandler(url, inPlace, error)
        }
        return Progress()
    }

    override func loadFileRepresentation(
        forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void
    ) -> Progress {
        self.lock.withLock { self.fileRepresentationCount += 1 }
        let url = self.fileURL
        let error = self.fileError
        DispatchQueue.global(qos: .userInitiated).async {
            completionHandler(url, error)
        }
        return Progress()
    }
}
