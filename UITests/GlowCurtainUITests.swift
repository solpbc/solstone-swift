// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

nonisolated final class GlowCurtainUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }

    @MainActor
    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-glow",
            "--ui-test-tiles=on",
            "--ui-test-active-sources=audio:off,screencast:off,folders:attention,calendar:active,obsidian:active,screenshots:active,photos:active,location:active",
        ]
        app.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(
            app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15),
            "dayHome.surface missing after launch"
        )
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        self.add(shot)
    }

    @MainActor
    private func drag(
        in app: XCUIApplication,
        from start: CGPoint,
        to end: CGPoint,
        velocity: XCUIGestureVelocity = .default
    ) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let p0 = origin.withOffset(CGVector(dx: start.x, dy: start.y))
        let p1 = origin.withOffset(CGVector(dx: end.x, dy: end.y))
        p0.press(forDuration: 0.02, thenDragTo: p1, withVelocity: velocity, thenHoldForDuration: 0)
    }

    @MainActor
    private func dismissSystemPermissionAlertsIfPresent(maxAlerts: Int = 2) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<maxAlerts {
            let alert = springboard.alerts.firstMatch
            guard alert.waitForExistence(timeout: 2) else { break }
            let buttons = alert.buttons
            let denyByID = buttons.matching(NSPredicate(format: "identifier CONTAINS[c] 'dont-allow'")).firstMatch
            if denyByID.exists {
                // Deny mic/camera in headless simulator CI so Glow exercises typing-mode keyboard
                // fallback without invoking simulator CoreAudio input RPCs.
                denyByID.tap()
            } else if buttons.count > 0 {
                buttons.firstMatch.tap()
            } else {
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        }
    }

    /// Ensures Glow opens, clears the first-use guide (`glow.guide.cta`) and any OS permission
    /// alerts, and settles into active Glow (`!glow.guide.exists && glow.surface.exists`) before
    /// returning so subsequent swipe-up assertions exercise `GlowTouchSurface.panned(_:)`.
    @MainActor
    private func waitForActiveGlow(
        in app: XCUIApplication,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let surface = app.descendants(matching: .any)["glow.surface"].firstMatch
        XCTAssertTrue(
            surface.waitForExistence(timeout: 10),
            "glow.surface did not appear (\(context))",
            file: file,
            line: line
        )
        let guide = app.descendants(matching: .any)["glow.guide"].firstMatch
        let guideCTA = app.buttons["glow.guide.cta"].firstMatch
        if guide.exists || guideCTA.waitForExistence(timeout: 1.5) {
            XCTAssertTrue(
                guideCTA.waitForExistence(timeout: 5),
                "glow.guide.cta missing while guide is showing (\(context))",
                file: file,
                line: line
            )
            guideCTA.tap()
            self.dismissSystemPermissionAlertsIfPresent(maxAlerts: 2)
        }
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if !guide.exists && surface.exists {
                break
            }
            self.dismissSystemPermissionAlertsIfPresent(maxAlerts: 1)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertFalse(guide.exists, "glow.guide still present (\(context))", file: file, line: line)
        XCTAssertTrue(surface.exists, "glow.surface missing after guide (\(context))", file: file, line: line)
        // Allow open spring to settle cleanly before geometry / swipe-up checks.
        RunLoop.current.run(until: Date().addingTimeInterval(0.45))
    }

    @MainActor
    private func assertGlowFullWindowAndHomeHidden(
        in app: XCUIApplication,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let surface = app.descendants(matching: .any)["glow.surface"].firstMatch
        let appFrame = app.frame
        let surfaceFrame = surface.frame
        XCTAssertEqual(surfaceFrame.minX, appFrame.minX, accuracy: 1, "minX mismatch (\(context))", file: file, line: line)
        XCTAssertEqual(surfaceFrame.minY, appFrame.minY, accuracy: 1, "minY mismatch (\(context))", file: file, line: line)
        XCTAssertEqual(surfaceFrame.width, appFrame.width, accuracy: 1, "width mismatch (\(context))", file: file, line: line)
        XCTAssertEqual(surfaceFrame.height, appFrame.height, accuracy: 1, "height mismatch (\(context))", file: file, line: line)

        XCTAssertFalse(
            app.descendants(matching: .any)["dayHome.yourSolstoneEntry"].exists,
            "shelf button leaked while Glow open (\(context))",
            file: file,
            line: line
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["dayHome.statusPill"].exists,
            "status pill leaked while Glow open (\(context))",
            file: file,
            line: line
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["dayHome.openInJournal"].exists,
            "journal pill leaked while Glow open (\(context))",
            file: file,
            line: line
        )
    }

    @MainActor
    private func swipeUpToDismissGlow(
        in app: XCUIApplication,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let frame = app.frame
        // Left-edge band above any software keyboard and clear of the default top-right camera pill.
        let start = CGPoint(x: frame.minX + frame.width * 0.10, y: frame.minY + frame.height * 0.45)
        let end = CGPoint(x: frame.minX + frame.width * 0.10, y: frame.minY + frame.height * 0.10)
        self.drag(in: app, from: start, to: end, velocity: .fast)
        let surface = app.descendants(matching: .any)["glow.surface"].firstMatch
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if !surface.exists && app.descendants(matching: .any)["dayHome.surface"].exists {
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertFalse(surface.exists, "glow.surface still present after swipe-up dismiss (\(context))", file: file, line: line)
        XCTAssertTrue(
            app.descendants(matching: .any)["dayHome.surface"].exists,
            "dayHome.surface did not return after dismiss (\(context))",
            file: file,
            line: line
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }

    @MainActor
    func testPhonePullDownFromTilesDiagonalScrolledHandoffShortPeekAndDismiss() throws {
        let app = self.launchApp()
        try XCTSkipIf(self.isPadShapedWindow(app), "iPhone pull-down coverage runs on the phone lane")

        let appFrame = app.frame
        self.attach(app, "glow-curtain-iphone-01-rest")

        // 1. Pull down directly from unfolded `folders` tile (with brief hold mid-pull).
        let foldersTile = app.buttons["dayHome.tile.folders"].firstMatch
        XCTAssertTrue(foldersTile.waitForExistence(timeout: 10), "folders tile missing")
        let foldersOrigin = CGPoint(x: foldersTile.frame.midX, y: foldersTile.frame.midY)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: foldersOrigin.x, dy: foldersOrigin.y)).press(
            forDuration: 0.02,
            thenDragTo: origin.withOffset(CGVector(dx: foldersOrigin.x, dy: min(appFrame.maxY - 40, foldersOrigin.y + 260))),
            withVelocity: .slow,
            thenHoldForDuration: 0.5
        )
        self.waitForActiveGlow(in: app, context: "pull from folders tile")
        self.assertGlowFullWindowAndHomeHidden(in: app, context: "pull from folders tile")
        self.attach(app, "glow-curtain-iphone-02-open-full")
        self.swipeUpToDismissGlow(in: app, context: "after folders tile pull")

        // 2. Immediate second pull-down with curved diagonal thumb drag (dx = -60, dy = +218),
        // confirming full-window geometry and 1:1 swipe-up dismissal remain invariant with
        // typing mode and the software keyboard active.
        let diagStart = CGPoint(x: appFrame.midX + 60, y: appFrame.minY + 260)
        self.drag(
            in: app,
            from: diagStart,
            to: CGPoint(x: diagStart.x - 60, y: diagStart.y + 218)
        )
        self.waitForActiveGlow(in: app, context: "immediate second diagonal pull")
        self.assertGlowFullWindowAndHomeHidden(in: app, context: "immediate second diagonal pull")
        let keyboard = app.keyboards.firstMatch
        if !keyboard.exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)).tap()
        }
        XCTAssertTrue(
            keyboard.waitForExistence(timeout: 5),
            "software keyboard must appear to verify keyboard-immune full-window Glow geometry"
        )
        self.assertGlowFullWindowAndHomeHidden(in: app, context: "typing mode with keyboard")
        self.attach(app, "glow-curtain-iphone-03-typing")
        self.swipeUpToDismissGlow(in: app, context: "after diagonal pull and typing mode")

        // 3. Expand quietFold so Home is deep and scrollable, scroll downward, verify continuous
        // pull-past-top opens Glow, and confirm quietFold expansion survives across Glow dismiss.
        let scrollStart = CGPoint(x: appFrame.midX, y: appFrame.maxY - 180)
        let scrollEnd = CGPoint(x: appFrame.midX, y: appFrame.minY + 220)
        let quietToggle = app.buttons["dayHome.quietFold.toggle"].firstMatch
        for _ in 0..<3 where !quietToggle.exists || !quietToggle.isHittable || quietToggle.frame.maxY > appFrame.maxY - 165 {
            self.drag(in: app, from: scrollStart, to: scrollEnd, velocity: .slow)
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTAssertTrue(quietToggle.waitForExistence(timeout: 5), "quietFold toggle missing")
        quietToggle.tap()
        let calendarQuietRow = app.descendants(matching: .any)["dayHome.quietFold.row.calendar"].firstMatch
        XCTAssertTrue(calendarQuietRow.waitForExistence(timeout: 5), "quietFold calendar row did not expand")

        // Scroll downward into the expanded deck and verify Home actually scrolled away from top.
        let foldersMinYBeforeScroll = foldersTile.frame.minY
        self.drag(in: app, from: scrollStart, to: scrollEnd, velocity: .slow)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let scrolledAwayFromTop = !foldersTile.exists || foldersTile.frame.minY < foldersMinYBeforeScroll - 40
        XCTAssertTrue(
            scrolledAwayFromTop,
            "Home scroll view must move away from top before testing continuous scrolled handoff"
        )

        // Pull continuously down from scrolled Home past top edge to open Glow.
        self.drag(
            in: app,
            from: CGPoint(x: appFrame.midX, y: appFrame.minY + 180),
            to: CGPoint(x: appFrame.midX, y: appFrame.maxY - 30),
            velocity: .slow
        )
        self.waitForActiveGlow(in: app, context: "continuous pull past top from scrolled Home")
        self.assertGlowFullWindowAndHomeHidden(in: app, context: "continuous pull past top")
        self.swipeUpToDismissGlow(in: app, context: "after continuous scrolled handoff")

        // 4. Short < 76 pt peek starting on `dayHome.importEntry` cancels cleanly without opening
        // Glow or Import, and a full pull from `dayHome.importEntry` near bottom opens Glow.
        let importTile = app.buttons["dayHome.importEntry"].firstMatch
        XCTAssertTrue(importTile.waitForExistence(timeout: 5), "dayHome.importEntry missing at top")
        let peekStart = CGPoint(x: importTile.frame.midX, y: min(importTile.frame.midY, appFrame.maxY - 130))
        self.drag(
            in: app,
            from: peekStart,
            to: CGPoint(x: peekStart.x, y: peekStart.y + 42),
            velocity: .slow
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(app.descendants(matching: .any)["glow.surface"].exists, "short peek must not open Glow")
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.import"].exists, "short peek on importEntry must not trigger Import tap")
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].exists)

        // Full pull starting on `dayHome.importEntry` near bottom opens Glow.
        self.drag(
            in: app,
            from: peekStart,
            to: CGPoint(x: peekStart.x, y: min(appFrame.maxY - 24, peekStart.y + 180)),
            velocity: .default
        )
        self.waitForActiveGlow(in: app, context: "pull from dayHome.importEntry")
        self.assertGlowFullWindowAndHomeHidden(in: app, context: "pull from dayHome.importEntry")
        self.swipeUpToDismissGlow(in: app, context: "after importEntry pull")

        // Verify Home controls AND expanded quietFold state survived Glow without teardown.
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.yourSolstoneEntry"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.statusPill"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.openInJournal"].exists)
        XCTAssertTrue(calendarQuietRow.exists, "DayHomeView quietFold state was torn down across Glow")
        self.attach(app, "glow-curtain-iphone-04-restored")
    }

    @MainActor
    func testPadSplitSidebarPullDownCoversFullWindowAndPreservesDetailPane() throws {
        let app = self.launchApp()
        try XCTSkipUnless(self.isPadShapedWindow(app), "iPad split coverage runs on the iPad lane")

        // Open Status in the split detail pane so we can prove Glow does not tear down splitShell.
        let statusPill = app.buttons["dayHome.statusPill"].firstMatch
        XCTAssertTrue(statusPill.waitForExistence(timeout: 10), "status pill missing on iPad")
        statusPill.tap()
        let statusPane = app.descendants(matching: .any)["shell.pane.status"].firstMatch
        XCTAssertTrue(statusPane.waitForExistence(timeout: 10), "status detail pane did not open in split")
        self.attach(app, "glow-curtain-ipad-01-rest")

        // Pull down inside the leading deck sidebar.
        let foldersTile = app.buttons["dayHome.tile.folders"].firstMatch
        XCTAssertTrue(foldersTile.waitForExistence(timeout: 10), "folders tile missing in iPad sidebar")
        let sidebarOrigin = CGPoint(x: foldersTile.frame.midX, y: foldersTile.frame.midY)
        self.drag(
            in: app,
            from: sidebarOrigin,
            to: CGPoint(x: sidebarOrigin.x, y: min(app.frame.maxY - 60, sidebarOrigin.y + 260))
        )
        self.waitForActiveGlow(in: app, context: "iPad sidebar pull-down")
        self.assertGlowFullWindowAndHomeHidden(in: app, context: "iPad sidebar pull-down")
        self.attach(app, "glow-curtain-ipad-02-open-full")

        // Swipe up to dismiss and verify both sidebar and active detail pane survived intact.
        self.swipeUpToDismissGlow(in: app, context: "iPad dismiss")
        XCTAssertTrue(
            statusPane.waitForExistence(timeout: 5),
            "iPad split detail pane was torn down across Glow open/dismiss"
        )
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.yourSolstoneEntry"].exists)
        self.attach(app, "glow-curtain-ipad-03-restored")
    }
}
