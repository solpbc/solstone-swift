// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import XCTest

nonisolated final class ConveyURLTests: XCTestCase {
    func testRootURLUsesConnectedLoopbackRootRoute() throws {
        let url = try XCTUnwrap(ConveyURL.rootURL(activeLocalPort: 8080))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.host, "127.0.0.1")
        XCTAssertEqual(components.port, 8080)
        XCTAssertEqual(components.path, "/")
    }

    func testURLsAreNilWithoutLivePort() {
        XCTAssertNil(ConveyURL.rootURL(activeLocalPort: nil))
    }

    func testURLPreservesHashFragmentsAndQueryWithFragment() throws {
        let addURL = try XCTUnwrap(ConveyURL.url(localPort: 8080, path: "/app/sources/#add"))
        XCTAssertEqual(addURL.absoluteString, "http://127.0.0.1:8080/app/sources/#add")

        let guideURL = try XCTUnwrap(ConveyURL.url(localPort: 8080, path: "/app/import/#guide/old_blogs"))
        XCTAssertEqual(guideURL.absoluteString, "http://127.0.0.1:8080/app/import/#guide/old_blogs")

        let queryFragmentURL = try XCTUnwrap(ConveyURL.url(localPort: 8080, path: "/app/sources/?add=day_one#add"))
        XCTAssertEqual(queryFragmentURL.absoluteString, "http://127.0.0.1:8080/app/sources/?add=day_one#add")
    }

    func testURLRejectsAuthoritySchemeAndControlCharacters() {
        for bad in [
            "//evil.com/x",
            "https://evil.com/x",
            "javascript:alert(1)",
            "user@host/x",
            "/app/x\r\nInjected: 1",
            "relative/path",
            "",
        ] {
            XCTAssertNil(ConveyURL.url(localPort: 8080, path: bad), "must reject \(bad)")
        }
    }
}
