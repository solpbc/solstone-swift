// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

nonisolated final class AppleJournalImportPackagerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppleJournalImportPackagerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        self.tempDir = nil
    }

    @MainActor
    func testUnzippedAppleJournalFolderLandsViaInAppImportWithHEICAndAudio() async throws {
        let exportDir = try self.makeAppleJournalExportDirectory()
        let queueRoot = self.tempDir.appendingPathComponent("queue-dir", isDirectory: true)
        let store = ShareImportStore(cacheRootURL: queueRoot)

        let results = await InAppImport.accept(fileURLs: [exportDir], queue: store)
        XCTAssertEqual(results.count, 1)
        guard case .success(let itemID) = results[0] else {
            return XCTFail("expected Apple Journal folder to land, got \(results[0])")
        }

        let itemDir = queueRoot.appendingPathComponent("pending/\(itemID.uuidString.lowercased())", isDirectory: true)
        let noteData = try Data(contentsOf: itemDir.appendingPathComponent("item.json"))
        let note = try XCTUnwrap(JSONSerialization.jsonObject(with: noteData) as? [String: Any])
        XCTAssertEqual(note["filename"] as? String, "AppleJournalEntries.zip")
        XCTAssertEqual(note["source"] as? String, "file")

        let zipURL = itemDir.appendingPathComponent("raw.bin")
        try self.assertPackagedArchiveIsValid(at: zipURL)
    }

    @MainActor
    func testZippedAppleJournalArchiveRepackagesHEICToJPEGViaInAppImport() async throws {
        let exportDir = try self.makeAppleJournalExportDirectory()
        let rawZipURL = self.tempDir.appendingPathComponent("AppleJournalEntries.zip")
        try self.zipDirectoryRaw(exportDir, to: rawZipURL)

        let queueRoot = self.tempDir.appendingPathComponent("queue-zip", isDirectory: true)
        let store = ShareImportStore(cacheRootURL: queueRoot)
        let results = await InAppImport.accept(fileURLs: [rawZipURL], queue: store)
        XCTAssertEqual(results.count, 1)
        guard case .success(let itemID) = results[0] else {
            return XCTFail("expected Apple Journal zip to land, got \(results[0])")
        }

        let zipURL = queueRoot.appendingPathComponent("pending/\(itemID.uuidString.lowercased())/raw.bin")
        try self.assertPackagedArchiveIsValid(at: zipURL)
    }

    @MainActor
    func testUnrelatedNonJournalFolderStillFailsWithFolderReason() async throws {
        let randomDir = self.tempDir.appendingPathComponent("RandomFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: randomDir, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: randomDir.appendingPathComponent("readme.txt"))
        try Data("world".utf8).write(to: randomDir.appendingPathComponent("other.txt"))

        let queueRoot = self.tempDir.appendingPathComponent("queue-unrelated", isDirectory: true)
        let store = ShareImportStore(cacheRootURL: queueRoot)
        let results = await InAppImport.accept(fileURLs: [randomDir], queue: store)
        XCTAssertEqual(results, [.failure(.folder)])
        XCTAssertEqual(store.pendingCount, 0)
    }

    func testExtensionMaxEdgeCapsLarge24MPHEICInsideAppleJournal() throws {
        let exportDir = self.tempDir.appendingPathComponent("AppleJournal24MP", isDirectory: true)
        let entriesDir = exportDir.appendingPathComponent("Entries", isDirectory: true)
        let resourcesDir = exportDir.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: entriesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let heic24MP = try Self.makeHEIC(
            width: 6000,
            height: 4000,
            exifDate: "2026:12:01 16:00:00",
            orientation: 6
        )
        try heic24MP.write(to: resourcesDir.appendingPathComponent("BIG.heic"))

        let html = """
        <!DOCTYPE html><html><head><title>Big Photo</title></head><body>
        <div class="pageContainer">
          <div class="pageHeader">Tuesday, December 1, 2026</div>
          <div class="title">Big Photo</div>
          <div class="assetGrid"><div class="gridItem assetType_photo"><img src="../Resources/BIG.heic" class="asset_image"></div></div>
          <div class="bodyText"><p>Shot in 24 MP.</p></div>
        </div></body></html>
        """
        try Data(html.utf8).write(to: entriesDir.appendingPathComponent("2026-12-01_Big_Photo.html"))

        let outZip = self.tempDir.appendingPathComponent("out-24mp.zip")
        let summary = try AppleJournalImportPackager.packageDirectory(
            exportDir,
            to: outZip,
            maxBytes: 256 * 1024 * 1024,
            minFreeBytes: 0,
            maxEncodedEdge: ShareImportImageTranscode.extensionMaxEncodedEdge,
            freeSpace: { 1024 * 1024 * 1024 }
        )
        XCTAssertEqual(summary.entryCount, 1)
        XCTAssertEqual(summary.convertedHEICCount, 1)

        let reader = try BoundedZipReader(url: outZip)
        let photoRecord = try XCTUnwrap(reader.record(namedCaseInsensitive: "AppleJournalEntries/Resources/BIG.jpg"))
        let jpegBytes = try reader.readEntry(photoRecord, maxBytes: 25 * 1024 * 1024)
        XCTAssertEqual(Array(jpegBytes.prefix(3)), [0xFF, 0xD8, 0xFF])

        let src = try XCTUnwrap(CGImageSourceCreateWithData(jpegBytes as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let w = try XCTUnwrap((props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue)
        let h = try XCTUnwrap((props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue)
        XCTAssertLessThanOrEqual(max(w, h), 4096)
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:12:01 16:00:00")
    }

    // MARK: - Helpers

    private func makeAppleJournalExportDirectory() throws -> URL {
        let root = self.tempDir.appendingPathComponent("AppleJournalEntries", isDirectory: true)
        let entriesDir = root.appendingPathComponent("Entries", isDirectory: true)
        let resourcesDir = root.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: entriesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let realHEIC = try Self.makeHEIC(
            width: 32,
            height: 24,
            exifDate: "2026:12:01 08:15:00",
            orientation: 6
        )
        let chromeHEIC = try Self.makeHEIC(width: 8, height: 8, exifDate: nil, orientation: nil)
        let audioBytes = Data("ftypM4A_synthetic_voice_note".utf8)
        let sidecarJSON = Data(#"{"date":786270900,"placeName":"Trailhead"}"#.utf8)

        // True .heic photo, HEIC-bytes-named-.jpeg photo (Apple export quirk), chrome icon, audio + sidecar.
        try realHEIC.write(to: resourcesDir.appendingPathComponent("PHOTO1.heic"))
        try realHEIC.write(to: resourcesDir.appendingPathComponent("MISNAMED.jpeg"))
        try chromeHEIC.write(to: resourcesDir.appendingPathComponent("photos_icon.heic"))
        try audioBytes.write(to: resourcesDir.appendingPathComponent("VOICE1.m4a"))
        try sidecarJSON.write(to: resourcesDir.appendingPathComponent("VOICE1.json"))

        let indexHTML = "<!DOCTYPE html><html><body><a href=\"Entries/2026-12-01_Morning.html\">Morning</a></body></html>"
        try Data(indexHTML.utf8).write(to: root.appendingPathComponent("index.html"))

        let entryHTML = """
        <!DOCTYPE html><html><head><title>Morning Walk</title></head><body>
        <div class="pageContainer">
          <div class="pageHeader">Tuesday, December 1, 2026</div>
          <div class="title">Morning Walk</div>
          <div class="assetGrid">
            <div class="gridItem assetType_photo"><img src="../Resources/PHOTO1.heic" class="asset_image"></div>
            <div class="gridItem assetType_photo"><img src="../Resources/MISNAMED.jpeg" class="asset_image"></div>
            <div class="gridItem assetType_audio">
              <img src="../Resources/photos_icon.heic" class="icon">
              <audio controls><source src="../Resources/VOICE1.m4a" type="audio/mp4"></audio>
            </div>
          </div>
          <div class="bodyText"><p>Crisp mountain air.</p></div>
        </div></body></html>
        """
        try Data(entryHTML.utf8).write(to: entriesDir.appendingPathComponent("2026-12-01_Morning.html"))
        return root
    }

    private func zipDirectoryRaw(_ directory: URL, to outputURL: URL) throws {
        let writer = try AppleJournalZipWriter(url: outputURL)
        let fm = FileManager.default
        let enumerator = try XCTUnwrap(fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let fileURL as URL in enumerator {
            guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let rel = fileURL.path.replacingOccurrences(of: directory.path + "/", with: "")
            try writer.addEntry(path: "AppleJournalEntries/\(rel)", data: Data(contentsOf: fileURL))
        }
        try writer.finish()
    }

    private func assertPackagedArchiveIsValid(at zipURL: URL) throws {
        let reader = try BoundedZipReader(url: zipURL)
        let entryRecord = try XCTUnwrap(reader.record(namedCaseInsensitive: "AppleJournalEntries/Entries/2026-12-01_Morning.html"))
        let html = String(decoding: try reader.readEntry(entryRecord, maxBytes: 1_000_000), as: UTF8.self)
        XCTAssertTrue(html.contains("../Resources/PHOTO1.jpg"), "expected .heic link rewritten to .jpg: \(html)")
        XCTAssertTrue(html.contains("../Resources/MISNAMED.jpeg"))
        XCTAssertTrue(html.contains("../Resources/VOICE1.m4a"))

        // Chrome icon must be stripped.
        XCTAssertNil(reader.record(namedCaseInsensitive: "AppleJournalEntries/Resources/photos_icon.heic"))

        // Both HEIC photos (including HEIC-bytes-named-.jpeg) must be genuine JPEG preserving EXIF + orientation.
        for resourcePath in ["AppleJournalEntries/Resources/PHOTO1.jpg", "AppleJournalEntries/Resources/MISNAMED.jpeg"] {
            let rec = try XCTUnwrap(reader.record(namedCaseInsensitive: resourcePath), "missing \(resourcePath)")
            let data = try reader.readEntry(rec, maxBytes: 10_000_000)
            XCTAssertEqual(Array(data.prefix(3)), [0xFF, 0xD8, 0xFF], "\(resourcePath) should be genuine JPEG")
            let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
            let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary] as? [CFString: Any])
            XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:12:01 08:15:00")
            XCTAssertEqual((props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 6)
        }

        // Audio and its JSON timestamp sidecar must be preserved byte-for-byte.
        let audioRec = try XCTUnwrap(reader.record(namedCaseInsensitive: "AppleJournalEntries/Resources/VOICE1.m4a"))
        XCTAssertEqual(try reader.readEntry(audioRec, maxBytes: 1_000_000), Data("ftypM4A_synthetic_voice_note".utf8))
        let sidecarRec = try XCTUnwrap(reader.record(namedCaseInsensitive: "AppleJournalEntries/Resources/VOICE1.json"))
        XCTAssertEqual(try reader.readEntry(sidecarRec, maxBytes: 64 * 1024), Data(#"{"date":786270900,"placeName":"Trailhead"}"#.utf8))
    }

    private static func makeHEIC(width: Int, height: Int, exifDate: String?, orientation: Int?) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dst = try XCTUnwrap(CGImageDestinationCreateWithData(out as CFMutableData, UTType.heic.identifier as CFString, 1, nil))
        var props: [CFString: Any] = [:]
        if let exifDate {
            props[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: exifDate]
        }
        if let orientation {
            props[kCGImagePropertyOrientation] = orientation
        }
        CGImageDestinationAddImage(dst, img, props.isEmpty ? nil : (props as CFDictionary))
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        return out as Data
    }
}
