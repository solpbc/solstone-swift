// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

/// Pinned tiles on home, on iPhone and iPad, from synthetic tiles: the cards, this
/// device's order, the card menu, offline, and nothing at all while tiles are dark.
final class TilesHomeUITests: XCTestCase {
    private let talk = "dayHome.tile.tile.tl_0a1b2c3d4e5f60718293a4b5"
    private let cat = "dayHome.tile.tile.tl_1b2c3d4e5f60718293a4b5c6"
    private let mines = "dayHome.tile.tile.tl_2c3d4e5f60718293a4b5c6d7"

    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }

    @MainActor
    private func platformTag(_ app: XCUIApplication) -> String {
        UITestsIsPadShapedWindow(app) ? "ipad" : "iphone"
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        self.add(shot)
    }

    @MainActor
    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-journal-mark", "--ui-test-reset-on-this-phone"] + extra
        app.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15))
        return app
    }

    /// Reading order on the grid: an earlier row, or the same row further left.
    @MainActor
    private func isBefore(_ a: XCUIElement, _ b: XCUIElement) -> Bool {
        let fa = a.frame, fb = b.frame
        if abs(fa.minY - fb.minY) > 1 { return fa.minY < fb.minY }
        return fa.minX < fb.minX
    }

    @MainActor
    func testPinnedTilesSitOnHomeInThisDevicesOrder() {
        let app = self.launch(["--ui-test-active-sources=none", "--ui-test-tiles=on", "--ui-test-reset-home-order"])
        let device = self.platformTag(app)
        let talk = app.buttons[self.talk], cat = app.buttons[self.cat], mines = app.buttons[self.mines]
        let screen = app.buttons["dayHome.tile.screencast"]
        XCTAssertTrue(talk.waitForExistence(timeout: 10))
        XCTAssertTrue(cat.exists)
        XCTAssertTrue(mines.exists)
        XCTAssertTrue(talk.label.contains("who i talked with this month"))
        XCTAssertTrue(talk.label.contains("made by Claude"))
        XCTAssertTrue(cat.label.contains("added from a file"))
        XCTAssertTrue(mines.label.contains("from @alice.example.com"))

        // Default: sources, then pins in the journal's order, then import and add more.
        XCTAssertTrue(self.isBefore(screen, talk))
        XCTAssertTrue(self.isBefore(talk, cat))
        XCTAssertTrue(self.isBefore(cat, mines))
        XCTAssertTrue(self.isBefore(mines, app.buttons["dayHome.importEntry"]))
        XCTAssertTrue(self.isBefore(app.buttons["dayHome.importEntry"], app.buttons["dayHome.sourcesEntry"]))
        self.attach(app, "home-tiles-on-\(device)")

        // The long-press menu: move earlier, move later, remove from home.
        talk.press(forDuration: 1.2)
        let earlier = app.buttons["move earlier"]
        XCTAssertTrue(earlier.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["move later"].exists)
        XCTAssertTrue(app.buttons["remove from home"].exists)
        self.attach(app, "home-tiles-menu-\(device)")
        earlier.tap()
        XCTAssertTrue(talk.waitForExistence(timeout: 5))
        let moved = NSPredicate { _, _ in self.isBefore(talk, screen) }
        self.wait(for: [XCTNSPredicateExpectation(predicate: moved, object: nil)], timeout: 5)
        self.attach(app, "home-tiles-moved-\(device)")
        app.terminate()

        // This device keeps its order across a relaunch.
        let again = self.launch(["--ui-test-active-sources=none", "--ui-test-tiles=on"])
        let talkAgain = again.buttons[self.talk]
        XCTAssertTrue(talkAgain.waitForExistence(timeout: 10))
        XCTAssertTrue(self.isBefore(talkAgain, again.buttons["dayHome.tile.screencast"]))
        again.terminate()
    }

    @MainActor
    func testPinnedTilesStayQuieterWhileTheJournalIsUnreachable() {
        let app = self.launch([
            "--ui-test-active-sources=none",
            "--ui-test-shell-disconnected",
            "--ui-test-tiles=offline",
            "--ui-test-reset-home-order",
        ])
        let device = self.platformTag(app)
        let talk = app.buttons[self.talk]
        XCTAssertTrue(talk.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons[self.cat].exists)
        XCTAssertTrue(app.buttons[self.mines].exists)
        XCTAssertTrue(talk.label.contains("opens when connected"))
        XCTAssertFalse(talk.label.contains("made by Claude"))
        self.attach(app, "home-tiles-offline-\(device)")
        app.terminate()
    }

    @MainActor
    func testTilesDarkDrawsNoCardsMenusOrTileStrings() {
        // A stored list with tiles off: nothing of it may be drawn.
        let app = self.launch(["--ui-test-active-sources=none", "--ui-test-tiles=dark", "--ui-test-reset-home-order"])
        let device = self.platformTag(app)
        XCTAssertTrue(app.buttons["dayHome.tile.audio"].waitForExistence(timeout: 10))
        let tileCards = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "dayHome.tile.tile."))
        XCTAssertEqual(tileCards.count, 0)
        for word in ["who i talked with this month", "made by Claude", "added from a file", "a public tile", "opens when connected"] {
            XCTAssertFalse(app.staticTexts[word].exists, word)
            XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", word)).count, 0, word)
        }
        self.attach(app, "home-tiles-dark-\(device)")
        app.buttons["dayHome.tile.audio"].press(forDuration: 1.2)
        XCTAssertFalse(app.buttons["move earlier"].waitForExistence(timeout: 1))
        XCTAssertFalse(app.buttons["move later"].exists)
        app.terminate()
    }
}
