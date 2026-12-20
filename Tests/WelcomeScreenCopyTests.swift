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

    func testWelcomeLayoutIsWideOnlyInLandscapeAtOrAbove540AndNonAccessibility() {
        // Portrait phones and tablets stack cleanly.
        XCTAssertFalse(WelcomeLayout.isWide(size: CGSize(width: 390, height: 844), isAccessibilitySize: false))
        XCTAssertFalse(WelcomeLayout.isWide(size: CGSize(width: 466, height: 678), isAccessibilitySize: false))
        XCTAssertFalse(WelcomeLayout.isWide(size: CGSize(width: 744, height: 1133), isAccessibilitySize: false))
        XCTAssertFalse(WelcomeLayout.isWide(size: CGSize(width: 756, height: 1158), isAccessibilitySize: false))
        XCTAssertFalse(WelcomeLayout.isWide(size: CGSize(width: 820, height: 1180), isAccessibilitySize: false))

        // Landscape phones (>= 540 pt), unfolded Duo, and landscape tablets go side-by-side.
        XCTAssertTrue(WelcomeLayout.isWide(size: CGSize(width: 726, height: 369), isAccessibilitySize: false))
        XCTAssertTrue(WelcomeLayout.isWide(size: CGSize(width: 844, height: 390), isAccessibilitySize: false))
        XCTAssertTrue(WelcomeLayout.isWide(size: CGSize(width: 540, height: 390), isAccessibilitySize: false))
        XCTAssertTrue(WelcomeLayout.isWide(size: CGSize(width: 951, height: 669), isAccessibilitySize: false))
        XCTAssertTrue(WelcomeLayout.isWide(size: CGSize(width: 1180, height: 820), isAccessibilitySize: false))

        // Narrow landscape (< 540 pt) and accessibility sizes stay stacked.
        XCTAssertFalse(WelcomeLayout.isWide(size: CGSize(width: 539, height: 390), isAccessibilitySize: false))
        XCTAssertFalse(WelcomeLayout.isWide(size: CGSize(width: 1180, height: 820), isAccessibilitySize: true))

        // Compact-height landscape detection for short phones.
        XCTAssertTrue(WelcomeLayout.isCompactHeight(size: CGSize(width: 844, height: 390)))
        XCTAssertFalse(WelcomeLayout.isCompactHeight(size: CGSize(width: 951, height: 669)))
        XCTAssertFalse(WelcomeLayout.isCompactHeight(size: CGSize(width: 1180, height: 820)))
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
