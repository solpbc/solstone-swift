// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

/// Real touch-gesture and navigation-contract UI tests for the full-screen phone journal.
/// All tests skip on iPad-shaped two-side windows, which keep the resting split journal.
final class PhoneJournalFullScreenUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }

    @MainActor
    private func launchPhone(_ extra: [String] = []) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-journal-mark"] + extra
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "full-screen phone journal applies to one-side windows only")
        return app
    }

    @MainActor
    func testSwipeUpFromJournalButtonOpensFullScreenAndShortDragDropsBack() throws {
        let app = try self.launchPhone()
        let opener = app.buttons["dayHome.openInJournal"]
        XCTAssertTrue(opener.waitForExistence(timeout: 10))

        // Short slow drag upward (< 18% height) must drop back to Home without opening the journal.
        let pillCenter = opener.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let shortTarget = pillCenter.withOffset(CGVector(dx: 0, dy: -45))
        pillCenter.press(
            forDuration: 0.02,
            thenDragTo: shortTarget,
            withVelocity: .slow,
            thenHoldForDuration: 0.15
        )
        let pane = app.descendants(matching: .any)["shell.pane.journal"]
        XCTAssertFalse(pane.waitForExistence(timeout: 1.5), "short swipe up must drop back to Home")
        XCTAssertTrue(opener.exists, "Home's journal button must return after drop-back")

        // Sustained upward drag past threshold opens full-screen edge-to-edge journal.
        let fullTarget = pillCenter.withOffset(CGVector(dx: 0, dy: -280))
        pillCenter.press(
            forDuration: 0.02,
            thenDragTo: fullTarget,
            withVelocity: .default,
            thenHoldForDuration: 0.0
        )
        XCTAssertTrue(pane.waitForExistence(timeout: 10), "swipe up from journal button must open full-screen journal")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertEqual(pane.frame.minY, window.frame.minY, accuracy: 2)
        XCTAssertEqual(pane.frame.height, window.frame.height, accuracy: 2)

        let close = app.buttons["shell.showHome"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertEqual(close.label, "show home")
        XCTAssertGreaterThanOrEqual(close.frame.width, 44)
        XCTAssertGreaterThanOrEqual(close.frame.height, 44)
        XCTAssertLessThanOrEqual(close.frame.height, 60)
        let heading = app.descendants(matching: .any)["shell.pane.journal.heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(heading.frame.maxY, window.frame.minY + 140)
        XCTAssertTrue(opener.waitForNonExistence(timeout: 5), "Home's journal button must not stay reachable while open")
    }

    @MainActor
    func testBarPullDownClosesAndShortPullSnapsBack() throws {
        let app = try self.launchPhone(["--ui-test-open-pane=journal"])
        let pane = app.descendants(matching: .any)["shell.pane.journal"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        let heading = app.descendants(matching: .any)["shell.pane.journal.heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))

        // Short slow pull down on the top bar (< 22% height) must snap back open.
        let barStart = heading.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let shortPull = barStart.withOffset(CGVector(dx: 0, dy: 55))
        barStart.press(
            forDuration: 0.02,
            thenDragTo: shortPull,
            withVelocity: .slow,
            thenHoldForDuration: 0.15
        )
        XCTAssertTrue(pane.exists, "short pull down on the bar must snap back open")

        // Full pull down from the top bar closes the journal back to Home.
        let fullPull = barStart.withOffset(CGVector(dx: 0, dy: 320))
        barStart.press(
            forDuration: 0.02,
            thenDragTo: fullPull,
            withVelocity: .default,
            thenHoldForDuration: 0.0
        )
        XCTAssertTrue(pane.waitForNonExistence(timeout: 5), "pull down on the top bar must close the journal")
        let settingsButton = app.buttons["dayHome.yourSolstoneEntry"]
        let statusPill = app.buttons["dayHome.statusPill"]
        let journalButton = app.buttons["dayHome.openInJournal"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        XCTAssertTrue(settingsButton.isHittable)
        XCTAssertTrue(statusPill.waitForExistence(timeout: 5))
        XCTAssertTrue(statusPill.isHittable)
        XCTAssertTrue(journalButton.waitForExistence(timeout: 5))
        XCTAssertTrue(journalButton.isHittable)
        XCTAssertFalse(app.buttons["close settings"].exists)
    }

    @MainActor
    func testSwipeUpDoesNotOpenJournalFromPushedScreenOrShelf() throws {
        let app = try self.launchPhone()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))

        // Push Audio detail onto the phone stack.
        let audio = app.buttons["dayHome.tile.audio"]
        XCTAssertTrue(audio.waitForExistence(timeout: 10))
        audio.tap()
        XCTAssertTrue(app.navigationBars["audio"].waitForExistence(timeout: 5))

        let bottomCenter = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.90))
        let midCenter = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        bottomCenter.press(forDuration: 0.02, thenDragTo: midCenter, withVelocity: .default, thenHoldForDuration: 0.0)
        XCTAssertFalse(
            app.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 1.5),
            "swipe up must stay dead on pushed screens"
        )

        // Return to Home and open the Shelf drawer.
        app.navigationBars.buttons.firstMatch.tap()
        let shelfOpener = app.buttons["dayHome.yourSolstoneEntry"]
        XCTAssertTrue(shelfOpener.waitForExistence(timeout: 5))
        shelfOpener.tap()
        let shelf = app.descendants(matching: .any)["shell.pane.shelf"]
        XCTAssertTrue(shelf.waitForExistence(timeout: 5))

        bottomCenter.press(forDuration: 0.02, thenDragTo: midCenter, withVelocity: .default, thenHoldForDuration: 0.0)
        XCTAssertFalse(
            app.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 1.5),
            "swipe up must stay dead while Shelf is open"
        )
        XCTAssertTrue(shelf.exists)
    }

    /// Opening the journal from a pushed screen (`Import`) opens full-screen above it, labels X
    /// as `close` (`shell.journal.close`), hides the pushed screen and Home controls from
    /// assistive tech, and returns to the same pushed screen when closed.
    @MainActor
    func testJournalOverPushedScreenUsesCloseLabelHidesUnderlayAndReturnsInPlace() throws {
        let app = try self.launchPhone(["--ui-test-seed-import-ox", "--ui-test-open-pane=import"])

        let importPane = app.descendants(matching: .any)["shell.pane.import"]
        XCTAssertTrue(importPane.waitForExistence(timeout: 10))

        let openReview = app.buttons["import.review.open.00000000-0000-0000-0000-000000090001"]
        for _ in 0..<6 where !(openReview.exists && openReview.isHittable) {
            importPane.swipeUp()
        }
        XCTAssertTrue(openReview.waitForExistence(timeout: 10))
        openReview.tap()

        let pane = app.descendants(matching: .any)["shell.pane.journal"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        let window = app.windows.firstMatch
        XCTAssertEqual(pane.frame.minY, window.frame.minY, accuracy: 2)
        XCTAssertEqual(pane.frame.height, window.frame.height, accuracy: 2)

        let closeButton = app.buttons["shell.journal.close"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 5))
        XCTAssertEqual(closeButton.label, "close")
        XCTAssertGreaterThanOrEqual(closeButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(closeButton.frame.height, 44)
        XCTAssertFalse(app.buttons["shell.showHome"].exists)

        // Underlay screen, navigation bar, and Home controls must be unreachable in assistive tech while journal covers them.
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(openReview.exists)
        XCTAssertFalse(app.buttons["dayHome.openInJournal"].exists)
        XCTAssertFalse(app.buttons["close settings"].exists)
        XCTAssertEqual(app.navigationBars.buttons.count, 0)
        XCTAssertEqual(app.navigationBars.staticTexts.count, 0)

        closeButton.tap()
        XCTAssertTrue(pane.waitForNonExistence(timeout: 5))
        // Pushed screen and its navigation bar survived intact underneath.
        XCTAssertTrue(importPane.waitForExistence(timeout: 5))
        XCTAssertTrue(openReview.waitForExistence(timeout: 5))
        let backButton = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(backButton.waitForExistence(timeout: 5))
        XCTAssertTrue(backButton.isHittable)
        XCTAssertFalse(app.buttons["close settings"].exists)
    }

    /// In landscape on a Dynamic Island iPhone, the top-left close button stays clear of the
    /// 59 pt leading safe-area cutout, meets the 44x44 pt minimum tap target, and closes home.
    @MainActor
    func testLandscapeCloseButtonClearsDynamicIslandAndMeetsTapTarget() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = try self.launchPhone(["--ui-test-open-pane=journal"])
        let pane = app.descendants(matching: .any)["shell.pane.journal"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))

        XCUIDevice.shared.orientation = .landscapeLeft
        let window = app.windows.firstMatch
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && window.frame.width <= window.frame.height {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertGreaterThan(window.frame.width, window.frame.height, "phone should rotate to landscape")

        let close = app.buttons["shell.showHome"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertTrue(close.isHittable)
        XCTAssertGreaterThanOrEqual(
            close.frame.minX,
            59,
            "landscape close button must clear the 59pt Dynamic Island safe-area inset (frame=\(close.frame))"
        )
        XCTAssertGreaterThanOrEqual(close.frame.width, 44)
        XCTAssertGreaterThanOrEqual(close.frame.height, 44)

        close.tap()
        XCTAssertTrue(pane.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["dayHome.openInJournal"].waitForExistence(timeout: 5))
    }
}
