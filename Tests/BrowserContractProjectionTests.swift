// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class BrowserContractProjectionTests: XCTestCase {
    private func limits(at root: URL) throws -> [Int] {
        let b = try BrowserContractProjection(rootURL: root).stringBounds
        return [
            b.instStringMax, b.idStringMax, b.titleStringMax, b.urlStringMax, b.siteStringMax,
            b.adapterStringMax, b.ctxStringMax, b.typeStringMax, b.linkHostStringMax,
            b.levelStringMax, b.labelStringMax, b.textMax, b.blockDepthMax, b.blocksMax
        ]
    }

    func testSiteRuleEnvelopeAndDesktopOrder() throws {
        let root = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("browser-contract")
        let projection = try BrowserContractProjection(rootURL: root)
        func decode(_ host: String, id: Int = 1, out: String = "true", direction: String = "extension_to_host") -> BrowserDecodeResult {
            let json = #"{"type":"site_rule","id":\#(id),"host":"\#(host)","out":\#(out)}"#
            return BrowserPayloadDecoder.decode(bytes: Data(json.utf8), direction: direction, projection: projection)
        }
        guard case .accept(.siteRule(let rule)) = decode("Example.test") else { return XCTFail("site rule refused") }
        XCTAssertEqual(rule.host, "Example.test")
        XCTAssertTrue(rule.out)
        for result in [decode("bad/path"), decode("example.test", id: 0), decode("example.test", out: "1"),
                       decode("example.test", direction: "host_to_extension")] {
            guard case .refuse = result else { return XCTFail("invalid site rule accepted") }
        }
        let desktop: [String: Any] = ["activity": false, "screen": true, "sites": "on"]
        let bytes = BrowserPayloadDecoder.canonicalEncode(desktop, projection: projection)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), #"{"screen":true,"activity":false,"sites":"on"}"#)
    }

    func testSchemaBoundsWithoutRustSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contract = root.appendingPathComponent("contracts/native-browser")
        try FileManager.default.createDirectory(at: contract, withIntermediateDirectories: true)
        let vendorURL = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("browser-contract")
        let source = vendorURL.appendingPathComponent("contracts/native-browser")
        try FileManager.default.copyItem(at: source.appendingPathComponent("authority.json"),
                                         to: contract.appendingPathComponent("authority.json"))
        let schema = contract.appendingPathComponent("browser.schema.json")
        XCTAssertThrowsError(try limits(at: root))

        try FileManager.default.copyItem(at: source.appendingPathComponent("browser.schema.json"), to: schema)
        let expected = [128, 256, 8192, 32768, 512, 64, 256, 64, 512, 16, 300, 2001, 4096, 1500]
        XCTAssertEqual(try limits(at: root), expected)

        func writeSchema(_ inst: String) throws {
            let json = """
            {"$defs": {
              "instString": {\(inst)},
              "idString": {"maxLength": 1},
              "titleString": {"maxLength": 2},
              "urlString": {"maxLength": 3},
              "siteString": {"maxLength": 4},
              "adapterString": {"maxLength": 5},
              "ctxString": {"maxLength": 6},
              "typeString": {"maxLength": 7},
              "linkHostString": {"maxLength": 8},
              "levelString": {"maxLength": 9},
              "blockAttributes": {"properties": {"label": {"maxLength": 10}}},
              "textBlock": {"properties": {"text": {"maxLength": 11}}},
              "blockDepth": {"maximum": 12},
              "snapshot": {"properties": {"blocks": {"maxItems": 13}}}
            }}
            """
            try Data(json.utf8).write(to: schema)
        }

        try writeSchema(#""maxLength": 0"#)
        XCTAssertEqual(try limits(at: root), Array(0...13))

        try Data("{".utf8).write(to: schema)
        XCTAssertThrowsError(try limits(at: root))
        for value in ["", "-1", "true", "1.5", "9007199254740992"] {
            try writeSchema(value.isEmpty ? "" : #""maxLength": \#(value)"#)
            XCTAssertThrowsError(try limits(at: root))
        }
    }
}
