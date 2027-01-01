// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

/// Drives each shell pane and attaches a screenshot, so a reviewing session can look at the
/// owner's pixels. Validation for the mobile-shell arc is the simulator plus screenshots
/// (operator approval 2026-08-22); `test/capture_shots.sh` covers launch states and cannot tap,
/// so panes are captured here.
///
/// Extract after a run:
///   xcrun xcresulttool export attachments --path build/ci-ios-test-attempt-1.xcresult \
///     --output-path /tmp/shots
final class ShellPaneShotTests: XCTestCase {

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["--ui-test", "--ui-test-no-journal"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(
            app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15),
            "deck never appeared"
        )
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Every pane, captured at rest. Each assertion is what makes the shot worth looking at:
    /// a screenshot of a pane that never opened looks like a screenshot of the deck.
    @MainActor
    func testCaptureEachPaneAtRest() throws {
        let app = launch()
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        attach(app, "00-deck")

        // shelf — the one pane that is a ZStack sibling rather than a sheet
        let shelfOpener = app.buttons["dayHome.yourSolstoneEntry"]
        XCTAssertTrue(shelfOpener.waitForExistence(timeout: 10), "shelf opener missing")
        shelfOpener.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 10),
            "shelf heading missing"
        )
        attach(app, "01-shelf")
        // Portrait shelf is a drawer with no close button (2026-09-01); the dimmed
        // shell beside it is the dismiss control and is exposed as one.
        app.buttons["close settings"].tap()

        // status — the zoom-anchored sheet
        let statusOpener = app.buttons["dayHome.statusPill"]
        if statusOpener.waitForExistence(timeout: 10) {
            statusOpener.tap()
            XCTAssertTrue(
                app.descendants(matching: .any)["shell.pane.status.heading"].waitForExistence(timeout: 10),
                "status heading missing"
            )
            attach(app, "02-status")
            app.swipeDown(velocity: .fast)
        }

        // journal connect — unpaired compact home renders inline footer links below the deck
        let journalDoor = app.buttons["dayHome.journalSetup"]
        let deckSurface = app.scrollViews["dayHome.surface"]
        if deckSurface.exists {
            for _ in 0..<6 where !(journalDoor.exists && journalDoor.isHittable) {
                deckSurface.swipeUp()
            }
        }
        if journalDoor.waitForExistence(timeout: 5) && journalDoor.isHittable {
            journalDoor.tap()
            attach(app, "03-journal-setup")
        }
    }

    /// The AX5 + landscape pass. These are threshold behaviours the default size cannot show:
    /// the deck's reflow, the pill leaving the bar, and ruling 7's full-window panes.
    @MainActor
    func testCaptureAccessibilityThresholds() throws {
        let app = XCUIApplication()
        app.launchArguments += ["--ui-test", "--ui-test-no-journal"]
        app.launchEnvironment["UIPreferredContentSizeCategoryName"] =
            "UICTContentSizeCategoryAccessibilityXXXL"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        XCTAssertTrue(
            app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15),
            "deck never appeared at AX5"
        )
        attach(app, "10-deck-ax5-portrait")

        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 2)
        attach(app, "11-deck-ax5-landscape")

        let shelfOpener = app.buttons["dayHome.yourSolstoneEntry"]
        if shelfOpener.waitForExistence(timeout: 10) {
            shelfOpener.tap()
            XCTAssertTrue(
                app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 10),
                "shelf heading missing in landscape at AX5"
            )
            attach(app, "12-shelf-ax5-landscape")
        }
        XCUIDevice.shared.orientation = .portrait
    }

    /// Owned L2.3 leaves at default type, light, portrait.
    @MainActor
    func testCaptureOwnedLeavesDefaultLight() throws {
        try self.captureOwnedLeaves(suffix: "light", style: "Light", ax5: false, landscape: false)
    }

    /// Owned L2.3 leaves at default type, dark, portrait.
    @MainActor
    func testCaptureOwnedLeavesDefaultDark() throws {
        try self.captureOwnedLeaves(suffix: "dark", style: "Dark", ax5: false, landscape: false)
    }

    /// Owned L2.3 leaves at AX5, light, portrait.
    @MainActor
    func testCaptureOwnedLeavesAX5() throws {
        try self.captureOwnedLeaves(suffix: "ax5", style: "Light", ax5: true, landscape: false)
    }

    /// Owned L2.3 leaves at default type, light, iPhone landscape.
    @MainActor
    func testCaptureOwnedLeavesLandscape() throws {
        try self.captureOwnedLeaves(suffix: "landscape", style: "Light", ax5: false, landscape: true)
    }

    @MainActor
    func testScreencastPrimerLeadingEdgeStartsFlow() throws {
        let app = self.launchOwned(style: "Light", ax5: false)
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        let screencastToggle = app.switches["dayHome.tile.screencast.toggle"].firstMatch
        self.tapHittable(screencastToggle, in: app, missing: "screencast toggle missing")
        let primerSheet = app.descendants(matching: .any)["screencast.primer.sheet"]
        if !primerSheet.waitForExistence(timeout: 3) {
            let detailStart = app.descendants(matching: .any)["source.screencast.start"].firstMatch
            XCTAssertTrue(detailStart.waitForExistence(timeout: 10), "screencast detail start missing")
            detailStart.tap()
        }
        XCTAssertTrue(primerSheet.waitForExistence(timeout: 10), "screencast primer sheet missing")

        let actionRow = app.descendants(matching: .any)["screencast.primer.action"]
        XCTAssertTrue(actionRow.waitForExistence(timeout: 5), "screencast primer action missing")
        actionRow.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()

        XCTAssertTrue(
            app.descendants(matching: .any)["waiting for the system sheet"].waitForExistence(timeout: 10),
            "waiting for the system sheet did not appear after leading-edge tap"
        )
    }

    /// The primer teaches Apple's sheet once. The next turn-on opens Apple's sheet
    /// directly, with no primer in between. Runs on both shells. The toggle's frame is
    /// the whole tile, so it taps the switch's own corner; where that opens the source
    /// instead, it uses the screen page's start button, which takes the same path.
    @MainActor
    func testScreencastPrimerShowsOnceThenOpensTheSystemSheetDirectly() throws {
        let app = self.launchOwned(style: "Light", ax5: false)
        let screencastToggle = app.switches["dayHome.tile.screencast.toggle"].firstMatch
        let primerSheet = app.descendants(matching: .any)["screencast.primer.sheet"]
        let detailStart = app.descendants(matching: .any)["source.screencast.start"].firstMatch
        XCTAssertTrue(screencastToggle.waitForExistence(timeout: 10), "screencast toggle missing")
        for _ in 0..<2 where !screencastToggle.isHittable {
            app.swipeUp()
        }

        screencastToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.77, dy: 0.25)).tap()
        var turnOn: () -> Void = {
            screencastToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.77, dy: 0.25)).tap()
        }
        if !primerSheet.waitForExistence(timeout: 3) {
            XCTAssertTrue(detailStart.waitForExistence(timeout: 10), "screencast detail start missing")
            detailStart.tap()
            turnOn = { detailStart.tap() }
        }
        XCTAssertTrue(primerSheet.waitForExistence(timeout: 10), "first turn-on did not show the primer")
        let action = app.descendants(matching: .any)["screencast.primer.action"]
        XCTAssertTrue(action.waitForExistence(timeout: 5), "primer action missing")
        Thread.sleep(forTimeInterval: 1)
        // The sheet is sized to what it holds: the explanation and the action both
        // sit inside it, unscrolled. (The action's own hit point belongs to Apple's
        // picker laid over it, so `isHittable` is not the test of reach.)
        let body = app.staticTexts["screencast.primer.body"]
        XCTAssertTrue(body.waitForExistence(timeout: 5), "primer body missing")
        let sheetFrame = primerSheet.frame
        XCTAssertTrue(sheetFrame.contains(body.frame), "primer body is cut off: \(body.frame) in \(sheetFrame)")
        XCTAssertTrue(sheetFrame.contains(action.frame), "primer action is cut off: \(action.frame) in \(sheetFrame)")
        XCTAssertLessThanOrEqual(body.frame.maxY, action.frame.minY, "primer body runs under the action")
        XCTAssertLessThan(action.frame.height, 120, "primer action grew to fill the sheet: \(action.frame)")
        XCTAssertTrue(
            app.windows.firstMatch.frame.contains(action.frame),
            "primer action is off screen: \(action.frame)"
        )
        self.attach(app, "22b-screencast-primer-first")
        app.buttons["dismiss"].firstMatch.tap()
        XCTAssertTrue(primerSheet.waitForNonExistence(timeout: 5), "primer did not dismiss")

        turnOn()
        XCTAssertTrue(
            app.descendants(matching: .any)["waiting for the system sheet"].waitForExistence(timeout: 10),
            "second turn-on did not open the system sheet"
        )
        XCTAssertFalse(primerSheet.exists, "second turn-on showed the primer again")
        Thread.sleep(forTimeInterval: 1)
        self.attach(app, "22c-screencast-second-turn-on")
    }

    /// Single-axis behavioral smoke proving the generic mark (nil identity) renders in UI.
    @MainActor
    func testGenericJournalMarkRenders() {
        self.captureGenericMark(name: "40-generic-mark-light", style: "Light", ax5: false)
    }

    /// Generic mark (nil identity): light/dark × default/AX5.
    @MainActor
    func testCaptureGenericJournalMark() {
        self.captureGenericMark(name: "40-generic-mark-light", style: "Light", ax5: false)
        self.captureGenericMark(name: "41-generic-mark-dark", style: "Dark", ax5: false)
        self.captureGenericMark(name: "42-generic-mark-ax5", style: "Light", ax5: true)
        self.captureGenericMark(name: "43-generic-mark-ax5-dark", style: "Dark", ax5: true)
    }

    /// Splash is a launch state, not a tap target. Captured here so landscape and AX5
    /// exist in the UITest attachments; `make sim-shots` covers splash/deck appearance.
    @MainActor
    func testCaptureSplashAxes() {
        self.captureSplash(name: "30-splash-light", style: "Light", ax5: false, landscape: false)
        self.captureSplash(name: "31-splash-dark", style: "Dark", ax5: false, landscape: false)
        self.captureSplash(name: "33-splash-landscape", style: "Light", ax5: false, landscape: true)
        // Keep AX5 last. Relaunching from an accessibility-size process back to the
        // default category wedges XCUITest's automation-session setup on Xcode 26.6.
        self.captureSplash(name: "32-splash-ax5", style: "Light", ax5: true, landscape: false)
    }
}

@MainActor
private extension ShellPaneShotTests {
    func launchOwned(style: String, ax5: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "--ui-test",
            "--ui-test-no-journal",
            "--ui-test-seed-on-this-phone",
            "--ui-test-reset-screencast-primer",
            "-AppleInterfaceStyle",
            style,
        ]
        if ax5 {
            app.launchEnvironment["UIPreferredContentSizeCategoryName"] =
                "UICTContentSizeCategoryAccessibilityXXXL"
        }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(
            app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15),
            "deck never appeared"
        )
        return app
    }

    func captureOwnedLeaves(suffix: String, style: String, ax5: Bool, landscape: Bool) throws {
        let app = self.launchOwned(style: style, ax5: ax5)
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        if landscape {
            XCUIDevice.shared.orientation = .landscapeLeft
            Thread.sleep(forTimeInterval: 2)
        }
        defer {
            if landscape {
                XCUIDevice.shared.orientation = .portrait
            }
        }

        self.captureSourceDetail(
            in: app,
            tileID: "dayHome.tile.audio",
            navBarTitle: "audio",
            name: "20-audio-\(suffix)"
        )

        let screencastToggle = app.switches["dayHome.tile.screencast.toggle"].firstMatch
        XCTAssertTrue(
            screencastToggle.waitForExistence(timeout: 10),
            "screencast toggle missing"
        )
        screencastToggle.tap()
        let primerSheet = app.descendants(matching: .any)["screencast.primer.sheet"]
        if !primerSheet.waitForExistence(timeout: 3) {
            // Parent tile ate the hit; detail presents the same primer sheet.
            let detailStart = app.descendants(matching: .any)["source.screencast.start"].firstMatch
            XCTAssertTrue(detailStart.waitForExistence(timeout: 10), "screencast detail start missing")
            detailStart.tap()
        }
        guard primerSheet.waitForExistence(timeout: 10) else {
            XCTFail("screencast primer sheet missing")
            return
        }
        self.attach(app, "22a-screencast-primer-\(suffix)")
        self.dismissSheet(in: app, untilMissing: "screencast.primer.sheet")
        if app.navigationBars["screen"].exists {
            self.popNavigation(in: app)
        }

        self.captureSourceDetail(
            in: app,
            tileID: "dayHome.tile.screencast",
            navBarTitle: "screen",
            name: "22-screencast-\(suffix)"
        )

        let watchTile = app.buttons["dayHome.tile.watch"]
        var capturedWatch = false
        if watchTile.waitForExistence(timeout: 3) {
            self.captureSourceDetail(
                in: app,
                tileID: "dayHome.tile.watch",
                navBarTitle: "watch",
                name: "24-watch-\(suffix)"
            )
            capturedWatch = true
        }

        self.tapDayHomeImportEntry(in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.import"].waitForExistence(timeout: 10),
            "import pane missing"
        )
        self.attach(app, "25-import-\(suffix)")

        if !UITestsIsPadShapedWindow(app) {
            self.popNavigation(in: app)
            XCTAssertTrue(
                app.descendants(matching: .any)["shell.pane.import"].waitForNonExistence(timeout: 10),
                "import still present after pop to deck"
            )
        }

        self.openStandaloneOnThisPhoneBrowse(in: app)
        let row = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
            "onThisPhone.row.transfer:mobile-segment:",
            ":audio"
        )).firstMatch
        self.scrollTo(row, in: app.descendants(matching: .any)["onThisPhone.surface"])
        XCTAssertTrue(row.waitForExistence(timeout: 10), "seeded on-this-device row missing")
        row.tap()
        XCTAssertTrue(
            app.buttons["journalSetup.prerequisite.connectJournal"].waitForExistence(timeout: 10),
            "on-this-device item detail missing"
        )
        self.attach(app, "26-onThisPhoneItem-\(suffix)")

        self.popNavigation(in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["onThisPhone.surface"].waitForExistence(timeout: 10),
            "on this device missing after item-detail pop"
        )
        self.popNavigation(in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.status"].waitForExistence(timeout: 10),
            "status pane missing after on-this-device pop"
        )
        if !UITestsIsPadShapedWindow(app) {
            let doneButton = app.navigationBars.buttons["done"]
            if doneButton.waitForExistence(timeout: 3) {
                doneButton.tap()
            } else {
                self.dismissSheet(in: app, untilMissing: "shell.pane.status")
            }
            XCTAssertTrue(
                app.descendants(matching: .any)["shell.pane.status"].waitForNonExistence(timeout: 10),
                "status sheet still present after dismiss"
            )
        }

        self.tapDayHomeSourcesEntry(in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.addMore"].waitForExistence(timeout: 10),
            "add more pane missing"
        )
        self.attach(app, "27-addMore-\(suffix)")

        let locationRow = app.buttons["source.row.location"]
        self.scrollTo(locationRow, in: app.descendants(matching: .any)["shell.pane.addMore"])
        if locationRow.waitForExistence(timeout: 5) {
            locationRow.tap()
            XCTAssertTrue(app.navigationBars["location"].waitForExistence(timeout: 10), "location detail missing")
            self.attach(app, "21-location-\(suffix)")
            self.popNavigation(in: app)
            XCTAssertTrue(
                app.descendants(matching: .any)["shell.pane.addMore"].waitForExistence(timeout: 10),
                "add more missing after location pop"
            )
        }

        // WatchConnectivity is unavailable on iPad -- WCSession.isSupported() is false there, so
        // watchSessionReadiness returns .unsupported, watchSourceModel returns nil, and
        // addMoreRows correctly omits the row. Asserting it on the iPad lane asserts the phone
        // shell. The captures either side of this block still run on both lanes.
        if !capturedWatch, !UITestsIsPadShapedWindow(app) {
            let watchRow = app.buttons["source.row.watch"]
            self.scrollTo(watchRow, in: app.descendants(matching: .any)["shell.pane.addMore"])
            XCTAssertTrue(watchRow.waitForExistence(timeout: 10), "watch row missing in add more")
            watchRow.tap()
            XCTAssertTrue(
                app.navigationBars["watch"].waitForExistence(timeout: 10),
                "watch detail missing"
            )
            self.attach(app, "24-watch-\(suffix)")
            self.popNavigation(in: app)
            XCTAssertTrue(
                app.descendants(matching: .any)["shell.pane.addMore"].waitForExistence(timeout: 10),
                "add more missing after watch pop"
            )
        }

        self.dismissSheet(in: app, untilMissing: "shell.pane.addMore")
    }

    func captureGenericMark(name: String, style: String, ax5: Bool) {
        let app = XCUIApplication()
        app.launchArguments += [
            "--ui-test",
            "--ui-test-journal-mark-generic",
            "-AppleInterfaceStyle",
            style,
        ]
        if ax5 {
            app.launchEnvironment["UIPreferredContentSizeCategoryName"] =
                "UICTContentSizeCategoryAccessibilityXXXL"
        }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(
            app.descendants(matching: .any)["journalMark.generic"].waitForExistence(timeout: 15),
            "generic mark missing"
        )
        self.attach(app, name)
    }

    func captureSplash(name: String, style: String, ax5: Bool, landscape: Bool) {
        let app = XCUIApplication()
        defer { app.terminate() }
        app.launchArguments += [
            "--ui-test",
            "--ui-test-onboarding-step=welcome",
            "-AppleInterfaceStyle",
            style,
        ]
        if ax5 {
            app.launchEnvironment["UIPreferredContentSizeCategoryName"] =
                "UICTContentSizeCategoryAccessibilityXXXL"
        }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(
            app.buttons["welcome.notNow"].waitForExistence(timeout: 15),
            "splash CTA missing"
        )
        XCTAssertTrue(
            app.staticTexts["welcome to solstone."].waitForExistence(timeout: 5),
            "splash title missing"
        )
        if landscape {
            XCUIDevice.shared.orientation = .landscapeLeft
            Thread.sleep(forTimeInterval: 2)
        }
        self.attach(app, name)
        if landscape {
            XCUIDevice.shared.orientation = .portrait
        }
    }

    func captureSourceDetail(
        in app: XCUIApplication,
        tileID: String,
        navBarTitle: String,
        name: String
    ) {
        self.tapHittable(app.buttons[tileID], in: app, missing: "\(tileID) missing")
        XCTAssertTrue(
            app.navigationBars[navBarTitle].waitForExistence(timeout: 10),
            "\(navBarTitle) nav bar missing after opening \(tileID)"
        )
        self.attach(app, name)
        self.popNavigation(in: app)
        XCTAssertTrue(
            app.navigationBars[navBarTitle].waitForNonExistence(timeout: 10),
            "\(navBarTitle) nav bar still present after pop"
        )
    }

    func tapHittable(_ element: XCUIElement, in app: XCUIApplication, missing message: String) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), message)
        let surface = app.scrollViews["dayHome.surface"]
        // SwiftUI can report a below-fold deck tile as hittable while its center
        // sits behind the bottom journal bar (especially in landscape once more
        // tiles join Home). Scroll the deck until the element's frame is clear of
        // both the navigation bar and the bottom journal bar before tapping.
        if surface.exists {
            for _ in 0..<8 {
                let footer = app.buttons["dayHome.openInJournal"]
                let bottom = footer.exists ? footer.frame.minY : app.frame.maxY - 34
                let nav = app.navigationBars.firstMatch
                let top = nav.exists ? nav.frame.maxY : app.frame.minY
                if element.isHittable, element.frame.minY >= top, element.frame.maxY <= bottom {
                    element.tap()
                    return
                }
                if element.frame.minY < top {
                    surface.swipeDown()
                } else {
                    surface.swipeUp()
                }
            }
        } else {
            if !element.isHittable {
                app.swipeUp()
            }
            if !element.isHittable {
                app.swipeUp()
            }
        }
        XCTAssertTrue(element.isHittable, "\(message) (not hittable)")
        element.tap()
    }

    func popNavigation(in app: XCUIApplication) {
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), "back button missing")
        back.tap()
    }

    func dismissSheet(in app: XCUIApplication, untilMissing identifier: String) {
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
        top.press(forDuration: 0.1, thenDragTo: bottom)
        XCTAssertTrue(
            app.descendants(matching: .any)[identifier].waitForNonExistence(timeout: 5),
            "\(identifier) still present after sheet dismiss"
        )
    }

    func scrollTo(_ element: XCUIElement, in surface: XCUIElement) {
        if element.waitForExistence(timeout: 1) {
            return
        }
        XCTAssertTrue(surface.waitForExistence(timeout: 5), "scroll surface missing")
        for _ in 0..<5 {
            surface.swipeUp()
            if element.waitForExistence(timeout: 1) {
                return
            }
        }
    }
}
