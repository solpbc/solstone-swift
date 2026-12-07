// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest

nonisolated final class LocationNoMapKitGrepTests: XCTestCase {
    private static let importMapKitRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(?m)^\s*import\s+MapKit\b"#)
    }()

    private static let bannedTokenRegexes: [(token: String, regex: NSRegularExpression)] = [
        "_MapKit_SwiftUI",
        "Map(",
        "MKMapView",
        "Marker(",
        "UserAnnotation",
        "MapUserLocationButton",
    ].map { token in
        (token, LocationNoMapKitGrepTests.makeTokenRegex(for: token))
    }

    func testSourcesDoNotImportMapKit() throws {
        let root = Self.worktreeRoot().appendingPathComponent("Sources")
        let files = try Self.swiftFiles(under: root)

        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard Self.importMapKitRegex.firstMatch(in: text, range: range) != nil else {
                continue
            }
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let lineText = String(line)
                let lineRange = NSRange(lineText.startIndex..<lineText.endIndex, in: lineText)
                if Self.importMapKitRegex.firstMatch(in: lineText, range: lineRange) != nil {
                    XCTFail("MapKit import at \(file.path):\(index + 1): \(lineText)")
                }
            }
        }
    }

    func testSourcesDoNotUseNativeMapOrLiveDotTokens() throws {
        let root = Self.worktreeRoot().appendingPathComponent("Sources")
        let files = try Self.swiftFiles(under: root)

        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            let matched = Self.bannedTokenRegexes.filter { $0.regex.firstMatch(in: text, range: range) != nil }
            guard !matched.isEmpty else {
                continue
            }
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let lineText = String(line)
                let lineRange = NSRange(lineText.startIndex..<lineText.endIndex, in: lineText)
                for (token, regex) in matched where regex.firstMatch(in: lineText, range: lineRange) != nil {
                    XCTFail("native map/live-dot token \(token) at \(file.path):\(index + 1): \(lineText)")
                }
            }
        }
    }

    func testMapTokenRequiresAnIdentifierBoundary() {
        XCTAssertTrue(Self.containsToken("Map(", in: "let view = Map(position: position)"))
        XCTAssertTrue(Self.containsToken("Map(", in: "SwiftUI.Map(position: position)"))
        XCTAssertFalse(Self.containsToken("Map(", in: "version.flatMap(sanitizedJournalVersion)"))
        XCTAssertFalse(Self.containsToken("Map(", in: "values.compactMap(transform)"))
    }

    func testNativeMapTokenMatcherUsesIdentifierBoundaries() {
        for text in ["Map(", "Map (", "SwiftUI.Map(", "let map = Map("] {
            XCTAssertTrue(Self.containsToken("Map(", in: text), text)
        }
        for text in ["version.flatMap(sanitizedJournalVersion)", "values.compactMap(transform)", "CustomMap("] {
            XCTAssertFalse(Self.containsToken("Map(", in: text), text)
        }
        XCTAssertTrue(Self.containsToken("Marker(", in: "Marker("))
        XCTAssertFalse(Self.containsToken("Marker(", in: "customMarker("))
    }

    /// Swift has no `new`: `new Map()` is JavaScript's built-in Map inside an embedded script
    /// (the dormant tile host's bridge), never SwiftUI's map view.
    func testJavaScriptConstructorIsNotANativeMapToken() {
        for text in ["const pending = new Map();", "new Map()"] {
            XCTAssertFalse(Self.containsToken("Map(", in: text), text)
        }
        for text in ["renew Map(", "new\nMap(", "newMap(); Map("] {
            XCTAssertTrue(Self.containsToken("Map(", in: text), text)
        }
    }

    private static func makeTokenRegex(for token: String) -> NSRegularExpression {
        let pattern: String
        if token.hasSuffix("(") {
            pattern = #"(?<![A-Za-z0-9_])(?<!\bnew )"# +
                NSRegularExpression.escapedPattern(for: String(token.dropLast())) + #"\s*\("#
        } else {
            pattern = #"(?<![A-Za-z0-9_])"# +
                NSRegularExpression.escapedPattern(for: token) + #"(?![A-Za-z0-9_])"#
        }
        return try! NSRegularExpression(pattern: pattern)
    }

    private static func containsToken(_ token: String, in text: String) -> Bool {
        let regex = Self.bannedTokenRegexes.first(where: { $0.token == token })?.regex
            ?? Self.makeTokenRegex(for: token)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func worktreeRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func swiftFiles(under root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return try enumerator.compactMap { item in
            guard let url = item as? URL, url.pathExtension == "swift" else {
                return nil
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            return values.isRegularFile == true ? url : nil
        }
    }
}
