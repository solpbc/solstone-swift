// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

nonisolated final class JournalDeepLinkUITests: XCTestCase {
    @MainActor
    func testMalformedJournalLinkShowsNoticeWarmAndCold() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-no-journal"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 10))
        for cold in [false, true] {
            if cold { app.terminate() }
            let link = URL(string: "solstone://open#bad=target")!
            if cold { app.open(link) } else { XCUIDevice.shared.system.open(link) }
            let notice = app.alerts.firstMatch
            XCTAssertTrue(notice.waitForExistence(timeout: 10))
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = cold ? "journal-link-invalid-cold" : "journal-link-invalid-warm"
            shot.lifetime = .keepAlways
            self.add(shot)
            notice.buttons.firstMatch.tap()
            XCTAssertFalse(notice.exists)
        }
    }

    @MainActor
    func testJournalLinkOpensUnpairedSetupWarmAndCold() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-no-journal"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 10))
        for cold in [false, true] {
            if cold { app.terminate() }
            let link = URL(string: "solstone://open#AbC-_~173012")!
            if cold { app.open(link) } else { XCUIDevice.shared.system.open(link) }
            XCTAssertTrue(app.buttons["journal.alreadyHaveOne"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.alerts.firstMatch.exists)
        }
    }

    @MainActor
    func testJournalLinkWhileShelfOpenShowsJournalAndReturnsHome() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-glow",
            "--ui-test-open-pane=shelf",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone drawer and full-screen journal belong to one-side windows")

        let shelf = app.descendants(matching: .any)["shell.pane.shelf"]
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["close settings"].waitForExistence(timeout: 5))

        let link = URL(string: "solstone://open#AbC-_~173012")!
        XCUIDevice.shared.system.open(link)

        let pane = app.descendants(matching: .any)["shell.pane.journal"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        XCTAssertFalse(app.alerts.firstMatch.exists)

        // Nothing outside shell.pane.journal may be reachable while the journal is settled open.
        XCTAssertTrue(shelf.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["close settings"].exists)
        XCTAssertFalse(app.buttons["dayHome.statusPill"].exists)
        XCTAssertFalse(app.buttons["dayHome.yourSolstoneEntry"].exists)
        XCTAssertFalse(app.buttons["dayHome.openInJournal"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["dayHome.tile.audio"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["glow.surface"].exists)
        // Every control Home has, whatever it is. Counting all buttons and texts under it doesn't work: this
        // tree also lists what is hidden from assistive tech, like the system's broadcast picker and large
        // title. That VoiceOver is kept out is checked in `JournalPagePullBridgeRuntimeTests`.
        let homeControls = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'dayHome.' AND identifier != 'dayHome.surface'"))
        if homeControls.count > 0 || app.navigationBars.buttons.count > 0 || app.navigationBars.staticTexts.count > 0 {
            print(app.debugDescription)
        }
        XCTAssertEqual(homeControls.count, 0, "no control of Home may remain while journal is open")
        XCTAssertEqual(app.navigationBars.buttons.count, 0, "no navigation bar button may remain while journal is open")
        XCTAssertEqual(app.navigationBars.staticTexts.count, 0, "no navigation bar text may remain while journal is open")

        let closeButton = app.buttons["shell.showHome"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 5))
        closeButton.tap()

        XCTAssertTrue(pane.waitForNonExistence(timeout: 5))
        let settingsButton = app.buttons["dayHome.yourSolstoneEntry"]
        let statusPill = app.buttons["dayHome.statusPill"]
        let journalButton = app.buttons["dayHome.openInJournal"]
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 5))
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        XCTAssertTrue(settingsButton.isHittable)
        XCTAssertTrue(statusPill.waitForExistence(timeout: 5))
        XCTAssertTrue(statusPill.isHittable)
        XCTAssertTrue(journalButton.waitForExistence(timeout: 5))
        XCTAssertTrue(journalButton.isHittable)
        XCTAssertGreaterThan(homeControls.count, 0, "Home has its controls back")
        XCTAssertFalse(shelf.exists)
        XCTAssertFalse(app.buttons["close settings"].exists)
    }

    @MainActor
    func testJournalDeepLinkOpensPhoneSheet() throws {
        let app = self.launchApp()
        try XCTSkipIf(self.isPadShapedWindow(app), "the journal sheet is the phone shell's presentation")

        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testJournalDeepLinkOpensPadPane() throws {
        try XCTSkipUnless(self.isPadDevice(), "the journal pane is the iPad shell's presentation")
        let app = self.launchApp()
        try XCTSkipUnless(self.isPadShapedWindow(app), "the journal pane is the iPad shell's presentation")

        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 10))
    }
}

private extension JournalDeepLinkUITests {
    @MainActor
    func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-open-pane=journal"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        return app
    }

}
