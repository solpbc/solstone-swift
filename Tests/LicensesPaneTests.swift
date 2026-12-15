// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import XCTest

nonisolated final class LicensesPaneTests: XCTestCase {
    private func resource(_ name: String, _ ext: String) throws -> String {
        let copies = Bundle.main.urls(forResourcesWithExtension: ext, subdirectory: nil) ?? []
        let matches = copies.filter { $0.lastPathComponent == "\(name).\(ext)" }
        XCTAssertEqual(matches.count, 1)
        let text = try String(contentsOf: XCTUnwrap(matches.first), encoding: .utf8)
        XCTAssertFalse(text.isEmpty)
        return text
    }

    func testBundledNoticesReachThePaneInFull() throws {
        let markdown = try resource("THIRD_PARTY_NOTICES", "md")
        let rust = try resource("RustNotices", "txt")
        let blocks = LicensesText.load()
        let original = LicensesText.blocks(of: markdown)
        XCTAssertEqual(Array(blocks.prefix(original.count)), original)
        let added = blocks.dropFirst(original.count)
        let lines = rust.split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(Array(added.prefix(2)), [.divider, .heading(level: 2, try XCTUnwrap(lines.first))])
        let shown = added.dropFirst(2).flatMap { block -> [String] in
            guard case .text(let text) = block else { return [] }
            return text.components(separatedBy: "\n")
        }
        XCTAssertFalse(shown.isEmpty)
        XCTAssertEqual(shown, Array(lines.dropFirst()))
    }

    func testEachResourceStandsAloneAndPlainTextStaysLiteral() {
        XCTAssertEqual(LicensesText.sections(markdown: "# one", rust: ""), [.heading(level: 1, "one")])
        XCTAssertEqual(LicensesText.sections(markdown: "", rust: "two\n\n---\n# three\n```"),
                       [.heading(level: 2, "two"), .text("---\n# three\n```")])
    }

    // Falsified by a section with no text behind it, or by swift-crypto's NOTICE.txt going missing.
    func testTheFileNamesEverySectionAndCarriesTheUpstreamNotice() throws {
        let text = try resource("THIRD_PARTY_NOTICES", "md")
        for section in ["## swift-crypto", "## Comfortaa", "## Inter", "## Lucide", "## EFF"] {
            XCTAssertTrue(text.contains(section), section)
        }
        XCTAssertTrue(text.contains("The SwiftCrypto Project"))
        let rust = try resource("RustNotices", "txt")
        for cratePrefix in ["argon2-", "aws-lc-rs-", "rustls-"] {
            XCTAssertTrue(rust.contains(cratePrefix), cratePrefix)
        }
    }

    func testHeadingMarkersAndDividersBecomeStructure() {
        XCTAssertEqual(
            LicensesText.blocks(of: "# one\n\nbody a\nbody b\n\n---\n\n### three\n#not a heading\n----\n"),
            [
                .heading(level: 1, "one"),
                .text("body a\nbody b"),
                .divider,
                .heading(level: 3, "three"),
                .text("#not a heading\n----"),
            ]
        )
    }

    // Falsified by a code fence reaching the owner as three backticks.
    func testCodeFencesEndARunAndAreNotShown() {
        XCTAssertEqual(
            LicensesText.blocks(of: "- license: x\n```\nlicence text\n```\n"),
            [.text("- license: x"), .text("licence text")]
        )
    }

    // Falsified by reading CRLF lines as one long line: the upstream font licence ends its lines
    // that way, so its blank lines would stop separating anything and a --- would go unseen.
    func testCRLFLinesAreLinesToo() {
        XCTAssertEqual(
            LicensesText.blocks(of: "a\r\nb\r\n\r\n---\r\nc\r\n"),
            [.text("a\nb"), .divider, .text("c")]
        )
    }

    // Falsified by the pane dropping or reflowing a line: every line that isn't a marker or blank
    // comes through, in order and unchanged.
    func testThePaneShowsTheWholeFile() throws {
        let text = try resource("THIRD_PARTY_NOTICES", "md")
        var fileLines: [String] = []
        text.enumerateLines { line, _ in
            if !line.allSatisfy(\.isWhitespace), line != "---", line != "```" { fileLines.append(line) }
        }
        let shown: [String] = LicensesText.blocks(of: text).flatMap { block -> [String] in
            switch block {
            case .heading(let level, let heading): [String(repeating: "#", count: level) + " " + heading]
            case .divider: []
            case .text(let run): run.components(separatedBy: "\n")
            }
        }
        XCTAssertEqual(shown, fileLines)
        XCTAssertGreaterThan(fileLines.count, 350)
    }
}
