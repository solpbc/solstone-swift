// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

nonisolated final class PaneHostUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testHitStripExistsOnlyOnRoot() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 10))

        let strip = app.descendants(matching: .any)["shell.hitStrip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 5))

        let audio = app.buttons["dayHome.tile.audio"]
        XCTAssertTrue(audio.waitForExistence(timeout: 5))
        audio.tap()
        XCTAssertTrue(app.navigationBars["audio"].waitForExistence(timeout: 5))
        XCTAssertFalse(strip.exists)

        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 5))
        XCTAssertTrue(strip.waitForExistence(timeout: 5))
    }

    @MainActor
    func testStatusLinksOpenDiagnostics() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-open-pane=status"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(
            self.isPadShapedWindow(app),
            "the sheet detent this asserts is the phone shell's; iPad opens half-screen"
        )

        let pane = app.descendants(matching: .any)["shell.pane.status"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status.heading"].waitForExistence(timeout: 5))
        let grabber = app.buttons["Sheet Grabber"]
        XCTAssertTrue(grabber.waitForExistence(timeout: 5))
        let mediumValue = grabber.value as? String

        let diagnostics = app.descendants(matching: .any)["shell.pane.status.diagnostics"]
        self.scrollToElement(diagnostics, in: app)
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 5))
        diagnostics.tap()
        XCTAssertTrue(app.descendants(matching: .any)["diagnostics.lifecycle"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["diagnostics"].waitForExistence(timeout: 5))
        XCTAssertEqual(grabber.value as? String, "Expanded")

        app.navigationBars.buttons["BackButton"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status.heading"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["diagnostics"].exists)
        XCTAssertNotEqual(grabber.value as? String, "Expanded")
        XCTAssertEqual(grabber.value as? String, mediumValue)

        let reports = app.descendants(matching: .any)["shell.pane.status.problemReports"]
        self.scrollToElement(reports, in: app)
        XCTAssertTrue(reports.waitForExistence(timeout: 5))
        reports.tap()
        XCTAssertTrue(
            app.otherElements["problemReports.empty.optedOut"].waitForExistence(timeout: 10)
                || app.navigationBars["problem reports"].waitForExistence(timeout: 5)
        )
        XCTAssertEqual(grabber.value as? String, "Expanded")
    }

    @MainActor
    func testStatusDegradedWhenDisconnected() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-shell-disconnected",
            "--ui-test-open-pane=status",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        let degraded = app.descendants(matching: .any)["shell.pane.status.degraded"]
        self.scrollToElement(degraded, in: app)
        XCTAssertTrue(degraded.waitForExistence(timeout: 10))
        XCTAssertTrue(degraded.label.contains("offline") || (degraded.value as? String)?.contains("offline") == true)
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.connected"].exists)
        XCTAssertNotEqual(degraded.label, "0")
        XCTAssertNotEqual(degraded.value as? String, "0")
    }

    @MainActor
    func testStatusBreakdownRoutesScreenOnlyQueuedItemToScreen() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-shell-disconnected",
            "--ui-test-seed-screen-backlog",
            "--ui-test-open-pane=status",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        let screen = app.descendants(matching: .any)["shell.pane.status.waiting.screencast"]
        XCTAssertTrue(screen.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.waiting.audio"].exists)
        let lead = app.descendants(matching: .any)["shell.pane.status.lead"]
        XCTAssertTrue(lead.waitForExistence(timeout: 5))
        XCTAssertTrue(lead.label.contains("1") || (lead.value as? String)?.contains("1") == true)

        screen.tap()
        XCTAssertTrue(app.navigationBars["screen"].waitForExistence(timeout: 10))
    }

    /// One queued segment can carry several sources. The aggregate counts it once, and
    /// `what is waiting` lists only the primary source the owner recognizes as the origin
    /// (screen > audio > location), never duplicating bundled background sources.
    @MainActor
    func testStatusRowsNameMultiSourceSegmentWithoutRecountingIt() throws {
        continueAfterFailure = true  // each fixture reports, and attaches its pixels, on its own
        let cases: [(seed: String, expectedRow: String, excludedRows: [String])] = [
            ("audio,location", "audio", ["location", "screencast"]),
            ("location,screencast", "screencast", ["audio", "location"]),
            ("audio,location,screencast", "screencast", ["audio", "location"]),
        ]
        for (seed, expectedRow, excludedRows) in cases {
            let app = XCUIApplication()
            app.launchArguments = [
                "--ui-test",
                "--ui-test-no-journal",
                "--ui-test-seed-mixed-backlog=\(seed)",
            ]
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
            try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
            XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15))

            let pill = app.buttons["dayHome.statusPill"]
            XCTAssertTrue(pill.waitForExistence(timeout: 10))
            pill.tap()
            let lead = app.descendants(matching: .any)["status.localWaiting"]
            XCTAssertTrue(lead.waitForExistence(timeout: 10))
            let primaryElement = app.descendants(matching: .any)["shell.pane.status.waiting.\(expectedRow)"]
            XCTAssertTrue(
                primaryElement.waitForExistence(timeout: 10),
                "\(expectedRow) row missing for \(seed)"
            )
            for excluded in excludedRows {
                XCTAssertFalse(
                    app.descendants(matching: .any)["shell.pane.status.waiting.\(excluded)"].exists,
                    "\(excluded) row must not appear for \(seed)"
                )
            }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "status-\(seed)"
            shot.lifetime = .keepAlways
            add(shot)

            XCTAssertEqual(lead.label, "1 memory waiting", seed)
            let value = primaryElement.value as? String ?? ""
            XCTAssertTrue(value.contains("waiting to sync"), "\(expectedRow) row for \(seed) reads \(value)")
            XCTAssertNil(value.range(of: #"\d"#, options: .regularExpression), "\(expectedRow) row for \(seed) reads \(value)")
            app.terminate()
        }
    }

    @MainActor
    func testStatusBreakdownRoutesWaitingAudioToAudio() throws {
        // The audio screen reads state the shell shares with its sheets. Reached from
        // the status sheet it must open, not stop the app.
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-shell-disconnected",
            "--ui-test-seed-audio-magic",
            "--ui-test-open-pane=status",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        let audio = app.descendants(matching: .any)["shell.pane.status.waiting.audio"]
        XCTAssertTrue(audio.waitForExistence(timeout: 10))
        audio.tap()
        XCTAssertTrue(app.navigationBars["audio"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["source.listen"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testShelfPresentsFromOpener() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        let opener = app.buttons["dayHome.yourSolstoneEntry"]
        XCTAssertTrue(opener.waitForExistence(timeout: 10))
        opener.tap()
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 5))
        // Portrait is a drawer and has no close button by design (2026-09-01): the
        // dimmed shell beside it is the dismiss control, exposed as one. `done` survives
        // only in landscape, where the panel fills the window and there is nothing to tap.
        XCTAssertTrue(app.buttons["close settings"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testShelfLeavesTrailingDeckBand() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-open-pane=shelf"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf"].waitForExistence(timeout: 10))
        let panel = app.descendants(matching: .any)["shell.pane.shelf.panelWidthProbe"]
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let panelMaxX = panel.frame.maxX
        let windowMaxX = window.frame.maxX
        let margin = windowMaxX - panelMaxX
        XCTContext.runActivity(
            named: "shelf-panel panelMaxX=\(Self.pt(panelMaxX)) windowMaxX=\(Self.pt(windowMaxX)) margin=\(Self.pt(margin))"
        ) { _ in }
        // AC2 measures the leading panel, not the modal container. The container
        // includes the trailing dim and is full-window by design; asserting
        // against it would not prove the deck is visible trailing.
        XCTAssertGreaterThanOrEqual(margin, 24, "shelf panel maxX margin \(margin)")
    }

    @MainActor
    func testShelfHidesDeckFromAccessibilityTree() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-open-pane=shelf"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["dayHome.statusPill"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["dayHome.tile.audio"].exists)
        app.buttons["close settings"].tap()
        XCTAssertTrue(app.buttons["dayHome.yourSolstoneEntry"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.shelf"].exists)
    }

    @MainActor
    func testShelfPanelFillsWindowInLandscape() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-open-pane=shelf"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(
            self.isPadShapedWindow(app),
            "ruling 7 is a compact-height rule; an iPad stays regular height in landscape"
        )
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf"].waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf"].waitForExistence(timeout: 10))
        let panel = app.descendants(matching: .any)["shell.pane.shelf.panel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let panelFrame = panel.frame
        let windowFrame = window.frame
        XCTContext.runActivity(
            named: "ac8-shelf panel=\(Self.pt(panelFrame)) window=\(Self.pt(windowFrame))"
        ) { _ in }
        XCTAssertEqual(panelFrame.minX, windowFrame.minX, accuracy: 2)
        XCTAssertEqual(panelFrame.minY, windowFrame.minY, accuracy: 2)
        XCTAssertEqual(panelFrame.width, windowFrame.width, accuracy: 2)
        XCTAssertEqual(panelFrame.height, windowFrame.height, accuracy: 2)
    }

    @MainActor
    func testJournalPresentsInLandscape() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-open-pane=journal"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let pane = app.descendants(matching: .any)["shell.pane.journal"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTContext.runActivity(
            named: "ac8-journal pane=\(Self.pt(pane.frame)) window=\(Self.pt(window.frame))"
        ) { _ in }
    }

    @MainActor
    func testStatusPresentsInLandscape() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-open-pane=status"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status"].waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let pane = app.descendants(matching: .any)["shell.pane.status"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTContext.runActivity(
            named: "ac8-status pane=\(Self.pt(pane.frame)) window=\(Self.pt(window.frame))"
        ) { _ in }
    }

    @MainActor
    func testJournalPanePresentsFromOpener() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        let opener = app.buttons["dayHome.openInJournal"]
        XCTAssertTrue(opener.waitForExistence(timeout: 10))
        opener.tap()
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.journal.heading"].waitForExistence(timeout: 5))
        let closeButton = app.buttons["shell.showHome"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 5))
        XCTAssertEqual(closeButton.label, "show home")
        XCTAssertGreaterThanOrEqual(closeButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(closeButton.frame.height, 44)
    }

    /// The phone journal fills the window edge to edge, hides Home from assistive tech while
    /// open, and leaves Home's scroll position intact when closed.
    @MainActor
    func testJournalPaneOpensBelowStatusBarWithDeckIntact() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-glow",
            "--ui-test-tiles=on",
            "--ui-test-active-sources=audio:off,screencast:off,folders:attention,calendar:active,obsidian:active,screenshots:active,photos:active,location:active",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let surface = app.scrollViews["dayHome.surface"].firstMatch
        XCTAssertTrue(surface.waitForExistence(timeout: 10))
        let tile = app.descendants(matching: .any)["dayHome.tile.audio"]
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        let tileBeforeScroll = tile.frame.minY
        var tileAfterScroll = tileBeforeScroll
        for _ in 0..<3 where abs(tileBeforeScroll - tileAfterScroll) < 40 {
            surface.swipeUp()
            tileAfterScroll = tile.frame.minY
        }
        XCTAssertGreaterThanOrEqual(
            abs(tileBeforeScroll - tileAfterScroll),
            40,
            "Home must scroll before opening the journal so scroll preservation is actually tested"
        )

        let windowFrame = window.frame
        let opener = app.buttons["dayHome.openInJournal"]
        XCTAssertTrue(opener.waitForExistence(timeout: 5))
        opener.tap()

        let pane = app.descendants(matching: .any)["shell.pane.journal"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        let paneFrame = pane.frame
        XCTContext.runActivity(
            named: "journal-full-screen window=\(Self.pt(windowFrame)) pane=\(Self.pt(paneFrame))"
        ) { _ in }

        XCTAssertEqual(paneFrame.minX, windowFrame.minX, accuracy: 2)
        XCTAssertEqual(paneFrame.minY, windowFrame.minY, accuracy: 2)
        XCTAssertEqual(paneFrame.width, windowFrame.width, accuracy: 2)
        XCTAssertEqual(paneFrame.height, windowFrame.height, accuracy: 2)

        // Nothing outside shell.pane.journal may be reachable in assistive tech while settled open
        // (drawer, close settings, status, menu button, tiles, dayHome.surface contents, navigation
        // bar buttons/text, Glow, or any alert).
        XCTAssertTrue(app.buttons["dayHome.openInJournal"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["dayHome.statusPill"].exists)
        XCTAssertFalse(app.buttons["dayHome.yourSolstoneEntry"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["dayHome.tile.audio"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.shelf"].exists)
        XCTAssertFalse(app.buttons["close settings"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["glow.surface"].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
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
        XCTAssertLessThanOrEqual(closeButton.frame.height, 60, "close button must stay compact in the header bar")
        let heading = app.descendants(matching: .any)["shell.pane.journal.heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(heading.frame.maxY, windowFrame.minY + 140, "header bar must stay compact at the top")
        closeButton.tap()
        XCTAssertTrue(pane.waitForNonExistence(timeout: 5))
        let settingsButton = app.buttons["dayHome.yourSolstoneEntry"]
        let statusPill = app.buttons["dayHome.statusPill"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        XCTAssertTrue(settingsButton.isHittable)
        XCTAssertTrue(statusPill.waitForExistence(timeout: 5))
        XCTAssertTrue(statusPill.isHittable)
        XCTAssertTrue(opener.waitForExistence(timeout: 5))
        XCTAssertTrue(opener.isHittable)
        XCTAssertGreaterThan(homeControls.count, 0, "Home has its controls back")
        XCTAssertFalse(app.buttons["close settings"].exists)
        XCTAssertTrue(tile.waitForExistence(timeout: 5))
        XCTAssertEqual(tile.frame.minY, tileAfterScroll, accuracy: 4)
    }

    @MainActor
    func testUnpairedJournalPaneShowsSetupRoute() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-no-journal",
            "--ui-test-open-pane=journal",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["journal.alreadyHaveOne"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["journalSetup.lead"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["try again"].exists)
        let heading = app.descendants(matching: .any)["shell.pane.journal.heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        XCTAssertNotEqual(heading.label, "journal")
    }

    @MainActor
    func testJournalPaneTitleUsesMarkWordsWhenSeeded() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-journal-mark",
            "--ui-test-open-pane=journal",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")
        let heading = app.descendants(matching: .any)["shell.pane.journal.heading"]
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        XCTAssertTrue(heading.label.contains("afoot"), heading.label)
        XCTAssertTrue(heading.label.contains("unfixed"), heading.label)
    }

    @MainActor
    func testStatusConnectedTwinWhenUp() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-open-pane=status"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        let connected = app.descendants(matching: .any)["shell.pane.status.connected"]
        self.scrollToElement(connected, in: app)
        XCTAssertTrue(connected.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.degraded"].exists)
        let value = (connected.value as? String) ?? connected.label
        let syncing = app.descendants(matching: .any)["shell.pane.status.leadState.syncing"]
        let waiting = app.descendants(matching: .any)["shell.pane.status.leadState.waiting"]
        let caughtUp = app.descendants(matching: .any)["shell.pane.status.leadState.caughtUp"]
        let upWord: String
        if syncing.exists {
            upWord = "syncing"
        } else if waiting.exists {
            upWord = "connected"
        } else {
            XCTAssertTrue(caughtUp.waitForExistence(timeout: 2), "the up pane is syncing, waiting, or caught up")
            upWord = "connected"
        }
        XCTAssertEqual(value, upWord)
        XCTAssertNotEqual(value, "0")
    }
}

@MainActor
private extension PaneHostUITests {
    static func pt(_ value: CGFloat) -> String {
        String(format: "%.1f", value)
    }

    static func pt(_ rect: CGRect) -> String {
        String(
            format: "(%.1f,%.1f %.1fx%.1f)",
            rect.minX,
            rect.minY,
            rect.width,
            rect.height
        )
    }

    /// A sighting counts only once it holds. The pane can still settle after it opens (a
    /// longer lead arriving a beat later), which pushes a row seen on the first frame below
    /// the fold and out of the accessibility tree.
    func sightingHolds(_ element: XCUIElement) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [gone], timeout: 2) == .timedOut
    }

    func scrollToElement(_ element: XCUIElement, in app: XCUIApplication) {
        if element.waitForExistence(timeout: 2), self.sightingHolds(element) {
            return
        }
        let scrollContainer = app.collectionViews.firstMatch.exists
            ? app.collectionViews.firstMatch
            : app.scrollViews.firstMatch
        XCTAssertTrue(scrollContainer.waitForExistence(timeout: 10))
        let start = scrollContainer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        let end = scrollContainer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        for _ in 1...10 {
            start.press(forDuration: 0.05, thenDragTo: end)
            if element.waitForExistence(timeout: 1), self.sightingHolds(element) {
                return
            }
        }
    }
}
