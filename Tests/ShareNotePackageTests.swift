// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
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
}
