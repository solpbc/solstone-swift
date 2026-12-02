// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

nonisolated final class ShareNotePackageTests: XCTestCase {
    private var directory: URL!
    private var folder: URL!
    private var destination: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        folder = directory.appendingPathComponent("Field notes")
        destination = directory.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Attachments"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testExportPreservesLinkPositionAndEachOriginalByte() throws {
        let body = Data("# Field notes\n\nBefore\n![A](Attachments/z.png)\nAfter [sound](Attachments/A.m4a)\n".utf8)
        try body.write(to: folder.appendingPathComponent("Field notes.md"))
        let drawing = Data([0, 255, 3])
        let sound = Data([42, 9])
        try drawing.write(to: folder.appendingPathComponent("Attachments/z.png"))
        try sound.write(to: folder.appendingPathComponent("Attachments/A.m4a"))
        let (name, size) = try ShareNotePackage.land(folder: folder, at: destination) { _ in }
        var expected = Data("SOLNOTE1".utf8)
        let manifest = Data("""
        {"body":"Field notes.md","files":[{"path":"Field notes.md","size":\(body.count)},{"path":"Attachments/A.m4a","size":2},{"path":"Attachments/z.png","size":3}]}
        """.utf8)
        withUnsafeBytes(of: UInt32(manifest.count).bigEndian) { expected.append(contentsOf: $0) }
        expected += manifest + body + sound + drawing
        XCTAssertEqual(name, "Field notes.solnote")
        XCTAssertEqual(size, Int64(expected.count))
        XCTAssertEqual(try Data(contentsOf: destination), expected)
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent("Attachments/z.png"))
        _ = try ShareNotePackage.land(folder: folder, at: destination) { _ in }
        XCTAssertNotEqual(try Data(contentsOf: destination), expected)
    }

    func testTextOnlyExportReturnsOriginalNamedMarkdown() throws {
        let body = Data("# Field notes\r\n\r\nA note.".utf8)
        try body.write(to: folder.appendingPathComponent("Field notes.md"))
        let (name, _) = try ShareNotePackage.land(folder: folder, at: destination) { _ in }
        XCTAssertEqual(name, "Field notes.md")
        XCTAssertEqual(try Data(contentsOf: destination), body)
    }

    func testIncompleteUnrelatedOrUnsafeFoldersNeverProduceAnImport() throws {
        let body = folder.appendingPathComponent("Field notes.md")
        let asset = folder.appendingPathComponent("Attachments/sketch.png")
        try Data("![drawing](Attachments/sketch.png)".utf8).write(to: body)
        XCTAssertThrowsError(try ShareNotePackage.land(folder: folder, at: destination) { _ in })
        try FileManager.default.createSymbolicLink(at: asset, withDestinationURL: body)
        XCTAssertThrowsError(try ShareNotePackage.land(folder: folder, at: destination) { _ in })
        try FileManager.default.removeItem(at: asset)
        try Data([9]).write(to: asset)
        for markdown in ["irrelevant", "![drawing](../outside.png)", "![drawing](file:///outside.png)", "![drawing](Attachments/%2E%2E/outside.png)"] {
            try Data(markdown.utf8).write(to: body)
            XCTAssertThrowsError(try ShareNotePackage.land(folder: folder, at: destination) { _ in })
        }
        try Data("second".utf8).write(to: folder.appendingPathComponent("Second.md"))
        XCTAssertThrowsError(try ShareNotePackage.land(folder: folder, at: destination) { _ in })
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    @MainActor
    func testEmbeddedAttachmentIsPlacedWhereTheHostPutIt() throws {
        let item = NSExtensionItem()
        item.attributedTitle = NSAttributedString(string: "Drawing")
        let body = NSMutableAttributedString(string: "Before ")
        let image = NSTextAttachment(data: Data([1, 2, 3]), ofType: UTType.png.identifier)
        body.append(NSAttributedString(attachment: image))
        body.append(NSAttributedString(string: " after"))
        item.attributedContentText = body
        let input = ShareExtensionItem(item)
        XCTAssertTrue(input.hasEmbeddedAttachment)
        try input.writeEmbeddedNote(in: folder)
        let (name, _) = try ShareNotePackage.land(folder: folder, at: destination) { _ in }
        XCTAssertEqual(name, "Drawing.solnote")
        let markdown = try String(contentsOf: folder.appendingPathComponent("Drawing.md"), encoding: .utf8)
        XCTAssertTrue(markdown.hasPrefix("Drawing\n\nBefore !["))
        XCTAssertTrue(markdown.hasSuffix(" after"))
    }

    func testHEICAndTIFFAttachmentsConvertToJPEGAndRewriteMarkdownLinks() throws {
        let heicBytes = try Self.makeSyntheticImageData(
            type: .heic,
            exif: [kCGImagePropertyExifDateTimeOriginal: "2026:12:01 11:00:00"]
        )
        let tiffBytes = try Self.makeSyntheticImageData(type: .tiff, exif: nil)
        let existingJPEG = try Self.makeSyntheticImageData(type: .jpeg, exif: nil)

        try heicBytes.write(to: folder.appendingPathComponent("Attachments/IMG 1234.heic"))
        try existingJPEG.write(to: folder.appendingPathComponent("Attachments/IMG 1234.jpg"))
        try tiffBytes.write(to: folder.appendingPathComponent("Attachments/scan.tiff"))

        let markdown = """
        # Field notes

        Photo: ![IMG 1234.heic](Attachments/IMG%201234.heic)
        Existing: ![existing](Attachments/IMG%201234.jpg)
        Scan: ![scan](Attachments/scan.tiff)

        ```md
        literal ![do not touch](Attachments/IMG%201234.heic)
        ```
        """
        try Data(markdown.utf8).write(to: folder.appendingPathComponent("Field notes.md"))

        let (name, _) = try ShareNotePackage.land(folder: folder, at: destination) { _ in }
        XCTAssertEqual(name, "Field notes.solnote")

        let parsed = try Self.parseSolnote(at: destination)
        XCTAssertEqual(parsed.files.map(\.path), [
            "Field notes.md",
            "Attachments/IMG 1234-2.jpg",
            "Attachments/IMG 1234.jpg",
            "Attachments/scan.jpg",
        ])

        let bodyText = try XCTUnwrap(String(data: parsed.payloads["Field notes.md"] ?? Data(), encoding: .utf8))
        XCTAssertTrue(bodyText.contains("![IMG 1234.heic](Attachments/IMG%201234-2.jpg)"))
        XCTAssertTrue(bodyText.contains("![existing](Attachments/IMG%201234.jpg)"))
        XCTAssertTrue(bodyText.contains("![scan](Attachments/scan.jpg)"))
        XCTAssertTrue(bodyText.contains("literal ![do not touch](Attachments/IMG%201234.heic)"))

        let convertedHEIC = try XCTUnwrap(parsed.payloads["Attachments/IMG 1234-2.jpg"])
        XCTAssertEqual(Array(convertedHEIC.prefix(3)), [0xFF, 0xD8, 0xFF])
        let src = try XCTUnwrap(CGImageSourceCreateWithData(convertedHEIC as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:12:01 11:00:00")

        let convertedTIFF = try XCTUnwrap(parsed.payloads["Attachments/scan.jpg"])
        XCTAssertEqual(Array(convertedTIFF.prefix(3)), [0xFF, 0xD8, 0xFF])
        XCTAssertEqual(parsed.payloads["Attachments/IMG 1234.jpg"], existingJPEG)
    }

    @MainActor
    func testEmbeddedHEICAttachmentConvertsToJPEGInsideSolnote() throws {
        let heicBytes = try Self.makeSyntheticImageData(type: .heic, exif: nil)
        let item = NSExtensionItem()
        item.attributedTitle = NSAttributedString(string: "Photo note")
        let body = NSMutableAttributedString(string: "Look: ")
        let attachment = NSTextAttachment(data: heicBytes, ofType: UTType.heic.identifier)
        body.append(NSAttributedString(attachment: attachment))
        item.attributedContentText = body

        let input = ShareExtensionItem(item)
        try input.writeEmbeddedNote(in: folder)
        let (name, _) = try ShareNotePackage.land(folder: folder, at: destination) { _ in }
        XCTAssertEqual(name, "Photo note.solnote")

        let parsed = try Self.parseSolnote(at: destination)
        let assetEntry = try XCTUnwrap(parsed.files.first { $0.path.hasPrefix("Attachments/") })
        XCTAssertTrue(assetEntry.path.hasSuffix(".jpg"), "expected HEIC attachment to become .jpg, got \(assetEntry.path)")
        let payload = try XCTUnwrap(parsed.payloads[assetEntry.path])
        XCTAssertEqual(Array(payload.prefix(3)), [0xFF, 0xD8, 0xFF])
    }

    func testCorruptHEICAndMultiPageTIFFFallBackToOriginalBytesInSolnote() throws {
        let corruptHEIC = Data("not-a-real-heic".utf8)
        let multiPageTIFF = try Self.makeSyntheticImageData(type: .tiff, exif: nil, frames: 2)
        try corruptHEIC.write(to: folder.appendingPathComponent("Attachments/bad.heic"))
        try multiPageTIFF.write(to: folder.appendingPathComponent("Attachments/pages.tiff"))
        let markdown = "![bad](Attachments/bad.heic)\n![pages](Attachments/pages.tiff)\n"
        try Data(markdown.utf8).write(to: folder.appendingPathComponent("Field notes.md"))

        let (name, _) = try ShareNotePackage.land(folder: folder, at: destination) { _ in }
        XCTAssertEqual(name, "Field notes.solnote")

        let parsed = try Self.parseSolnote(at: destination)
        XCTAssertEqual(parsed.payloads["Attachments/bad.heic"], corruptHEIC)
        XCTAssertEqual(parsed.payloads["Attachments/pages.tiff"], multiPageTIFF)
    }

    private struct ParsedSolnote {
        struct Entry: Decodable {
            let path: String
            let size: Int
        }
        struct Manifest: Decodable {
            let body: String
            let files: [Entry]
        }
        let manifest: Manifest
        let files: [Entry]
        let payloads: [String: Data]
    }

    private static func parseSolnote(at url: URL) throws -> ParsedSolnote {
        let data = try Data(contentsOf: url)
        XCTAssertEqual(String(decoding: data.prefix(8), as: UTF8.self), "SOLNOTE1")
        let manifestLen = data.subdata(in: 8..<12).withUnsafeBytes { raw in
            UInt32(bigEndian: raw.load(as: UInt32.self))
        }
        let manifestStart = 12
        let manifestEnd = manifestStart + Int(manifestLen)
        let manifest = try JSONDecoder().decode(ParsedSolnote.Manifest.self, from: data.subdata(in: manifestStart..<manifestEnd))
        var offset = manifestEnd
        var payloads: [String: Data] = [:]
        for entry in manifest.files {
            payloads[entry.path] = data.subdata(in: offset..<(offset + entry.size))
            offset += entry.size
        }
        XCTAssertEqual(offset, data.count)
        return ParsedSolnote(manifest: manifest, files: manifest.files, payloads: payloads)
    }

    private static func makeSyntheticImageData(type: UTType, exif: [CFString: Any]?, frames: Int = 1) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 16,
            height: 12,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        let image = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dst = try XCTUnwrap(CGImageDestinationCreateWithData(out as CFMutableData, type.identifier as CFString, frames, nil))
        let props: CFDictionary? = exif.map { [kCGImagePropertyExifDictionary: $0] as CFDictionary }
        for _ in 0..<frames { CGImageDestinationAddImage(dst, image, props) }
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        return out as Data
    }
}
