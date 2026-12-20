// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest
@testable import solstone_swift

nonisolated final class WelcomeScreenCopyTests: XCTestCase {
    func testWelcomeNamesLocalUseAndOffersBothJournalRoutes() throws {
        let text = try Self.contents("Sources/Onboarding/WelcomeScreen.swift")
        let title = try XCTUnwrap(text.range(of: "welcome to solstone."))
        let intro = try XCTUnwrap(text.range(of: "you can start now. your memories wait on this device until you connect your journal."))
        let start = try XCTUnwrap(text.range(of: "let's start remembering"))
        let create = try XCTUnwrap(text.range(of: "CreateJournalButton()"))
        let connect = try XCTUnwrap(text.range(of: "i already have a journal"))
        XCTAssertLessThan(title.lowerBound, intro.lowerBound)
        XCTAssertLessThan(intro.lowerBound, start.lowerBound)
        XCTAssertLessThan(start.lowerBound, create.lowerBound)
        XCTAssertLessThan(create.lowerBound, connect.lowerBound)
        let setup = try Self.contents("Sources/Onboarding/JournalSetupRoute.swift")
        XCTAssertTrue(setup.contains(#"Button("create your journal")"#))
        XCTAssertTrue(text.contains("opens home without connecting a journal"))
        XCTAssertFalse(text.contains("private by design"))
        XCTAssertFalse(text.contains("no ads, no analytics"))
    }

    func testComputerLinksSelectTheRequestedInstaller() {
        XCTAssertEqual(JournalComputer.allCases.map { $0.installURL.absoluteString }, [
            "https://solstone.app/install#macos",
            "https://solstone.app/install#windows",
            "https://solstone.app/install#linux",
        ])
    }
}

private extension WelcomeScreenCopyTests {
    static func contents(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(relative)
        return try StringCatalogTestSource.read(url)
    }
}
