// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

/// The row in about solstone, and the pane it opens. The renders are the check on the file's text.
///
/// Extract the renders after a run:
///   xcrun xcresulttool export attachments --path <result bundle> --output-path /tmp/shots
final class LicensesPaneUITests: XCTestCase {
    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testAboutOpensTheNoticesFileAndItScrolls() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-no-journal", "--ui-test-open-pane=shelfAbout"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelfAbout.heading"].waitForExistence(timeout: 20))

        let row = app.descendants(matching: .any).matching(identifier: "shell.pane.shelfAbout.licenses").firstMatch
        var swipes = 0
        while !(row.exists && row.isHittable), swipes < 4 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(row.exists)
        self.attach(app, "01-about-row")
        row.tap()

        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.licenses.heading"].waitForExistence(timeout: 10))
        let topSection = app.staticTexts["swift-crypto"]
        XCTAssertTrue(topSection.waitForExistence(timeout: 10), "a section's name, without its marker")
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '#'")).count, 0)
        let initialTopY = topSection.frame.minY
        self.attach(app, "02-licenses-top")

        // Verify the notices list scrolls cleanly. Full-file parsing (including the CRLF font
        // licence and trailing EFF Long Wordlist section) is proven by LicensesPaneTests.
        var scrolled = false
        for _ in 0..<4 {
            app.swipeUp(velocity: .fast)
            if !topSection.exists || !topSection.isHittable || topSection.frame.minY < initialTopY - 80 {
                scrolled = true
                break
            }
        }
        XCTAssertTrue(scrolled, "licenses pane did not scroll after swiping up")
        self.attach(app, "03-licenses-scrolled")
    }
}
