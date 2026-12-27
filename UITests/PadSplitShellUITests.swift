// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

/// A window with two sides: Home on the left, and on the right the journal at rest with what the
/// owner opens on top of it.
///
/// `make ci` and `make ci-ipad` run the identical test set, so every assertion
/// here is guarded on the window shape rather than assumed. The phone lane skips
/// them; the collapse test is the mirror image and skips on iPad.
final class PadSplitShellUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }

    @MainActor
    private func launchPad(_ extra: [String] = []) throws -> XCUIApplication {
        try XCTSkipUnless(self.isPadDevice(), "the split shape is the iPad lane's")
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test"] + extra
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipUnless(self.isPadShapedWindow(app), "the split shape is the iPad lane's")
        return app
    }

    private func deck(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["dayHome.surface"]
    }

    /// Tucked away, Home keeps its place in the page tree, but nothing on it can be reached.
    private func assertHomeIsOutOfReach(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for identifier in ["dayHome.hideHome", "dayHome.yourSolstoneEntry", "dayHome.statusPill", "dayHome.tile.audio", "dayHome.openInJournal"] {
            XCTAssertTrue(
                app.descendants(matching: .any)[identifier].waitForNonExistence(timeout: 10),
                "\(identifier) can still be reached", file: file, line: line
            )
        }
    }

    private func restingJournal(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["shell.pane.journal"].firstMatch
    }

    private func close(in app: XCUIApplication) -> XCUIElement { app.buttons["shell.top.close"] }

    private func closeTop(in app: XCUIApplication) {
        XCTAssertTrue(self.close(in: app).waitForExistence(timeout: 10), "nothing to close")
        self.close(in: app).tap()
        XCTAssertTrue(self.close(in: app).waitForNonExistence(timeout: 10))
    }

    /// The deck column is pinned narrow, so a tile can sit below the fold.
    private func tapDeck(_ identifier: String, in app: XCUIApplication) {
        let element = app.buttons[identifier]
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(identifier) missing")
        for _ in 0..<3 where !element.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(element.isHittable, "\(identifier) not hittable")
        element.tap()
    }

    @MainActor
    private func tapStatusRow(_ identifier: String, in app: XCUIApplication) {
        let row = app.buttons[identifier]
        let surface = app.descendants(matching: .any)["shell.pane.status"]
        XCTAssertTrue(surface.waitForExistence(timeout: 10))
        for direction in [true, false] {
            for _ in 0..<8 {
                if row.exists, row.isHittable {
                    row.tap()
                    return
                }
                if direction {
                    surface.swipeUp()
                } else {
                    surface.swipeDown()
                }
            }
        }
        XCTAssertTrue(row.waitForExistence(timeout: 2), "\(identifier) missing")
        XCTAssertTrue(row.isHittable, "\(identifier) not hittable")
        row.tap()
    }

    private func assertMenuKeyChannelLive(
        _ app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let importPane = app.descendants(matching: .any)["shell.pane.import"]
        let deadline = Date().addingTimeInterval(40)

        repeat {
            app.typeKey("4", modifierFlags: .command)
            if importPane.waitForExistence(timeout: 2) {
                return
            }
        } while Date() < deadline

        XCTFail("⌘4 never reached the enabled import command", file: file, line: line)
    }

    // MARK: - AC1: the shape

    /// The deck is the leading column in every state: at rest, after a deck tap,
    /// and after a push inside the pane.
    @MainActor
    func testDeckLeadsInEveryState() throws {
        let app = try self.launchPad()
        XCTAssertTrue(self.deck(in: app).waitForExistence(timeout: 10))

        self.tapDeck("dayHome.tile.audio", in: app)
        XCTAssertTrue(app.navigationBars["audio"].waitForExistence(timeout: 10))
        XCTAssertTrue(self.deck(in: app).exists, "deck left the leading column after a deck tap")

        self.tapDeck("dayHome.importEntry", in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.import"].waitForExistence(timeout: 10)
        )
        XCTAssertTrue(self.deck(in: app).exists, "deck left the leading column after a second tap")
    }

    /// AC1 shot: the two-column split with the deck leading, portrait and landscape.
    @MainActor
    func testCaptureSplitShape() throws {
        let app = try self.launchPad()
        XCTAssertTrue(self.deck(in: app).waitForExistence(timeout: 10))
        self.attach(app, "ac1-split-portrait")

        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(self.deck(in: app).waitForExistence(timeout: 10))
        self.attach(app, "ac1-split-landscape")
    }

    // MARK: - The journal at rest, and what opens on top of it

    @MainActor
    func testTheJournalRestsOnTheRightAndEverythingElseClosesBackToIt() throws {
        let app = try self.launchPad()
        let journal = self.restingJournal(in: app)
        XCTAssertTrue(journal.waitForExistence(timeout: 20))
        XCTAssertFalse(self.close(in: app).exists, "the journal at rest has nothing to close")
        XCTAssertFalse(app.buttons["shell.showHome"].exists)

        for (opener, page) in [
            ("dayHome.statusPill", "shell.pane.status.heading"),
            ("dayHome.yourSolstoneEntry", "shell.pane.shelf.heading"),
            ("dayHome.importEntry", "shell.pane.import"),
        ] {
            self.tapDeck(opener, in: app)
            XCTAssertTrue(app.descendants(matching: .any)[page].waitForExistence(timeout: 10), "\(page) missing")
            XCTAssertTrue(self.deck(in: app).exists)
            self.closeTop(in: app)
            XCTAssertTrue(app.descendants(matching: .any)[page].waitForNonExistence(timeout: 10), "\(page) stayed")
            XCTAssertTrue(journal.waitForExistence(timeout: 10))
        }
    }

    /// A page opened inside another has its own way back, and the X still closes everything.
    @MainActor
    func testTheCloseControlStaysOnPagesOpenedInside() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.yourSolstoneEntry", in: app)
        let row = app.buttons["shell.pane.shelf.thisDevice"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelfThisDevice.heading"].waitForExistence(timeout: 10))
        self.popPane(in: app)
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 10))
        self.closeTop(in: app)
        XCTAssertTrue(self.restingJournal(in: app).waitForExistence(timeout: 10))
    }

    @MainActor
    func testTheJournalPillClosesWhatIsOnTop() throws {
        let app = try self.launchPad(["--ui-test-journal-mark"])
        self.tapDeck("dayHome.statusPill", in: app)
        let status = app.descendants(matching: .any)["shell.pane.status.heading"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        self.tapDeck("dayHome.openInJournal", in: app)
        XCTAssertTrue(status.waitForNonExistence(timeout: 10))
        XCTAssertFalse(self.close(in: app).exists)
        XCTAssertTrue(self.deck(in: app).exists)
    }

    @MainActor
    func testItemOpenJournalOnTwoSidesClosesTopAndRevealsRestingJournal() throws {
        let app = try self.launchPad(["--ui-test-journal-mark", "--ui-test-seed-on-this-phone"])
        XCTAssertTrue(self.restingJournal(in: app).waitForExistence(timeout: 20))

        self.tapDeck("dayHome.statusPill", in: app)
        self.tapStatusRow("status.onThisDeviceEntry", in: app)

        let surface = app.descendants(matching: .any)["onThisPhone.surface"]
        XCTAssertTrue(surface.waitForExistence(timeout: 10))
        // The seeded file that is already in the journal (`seed-share.pdf`): its page has the button that
        // opens the journal through the shell, which replaced its former sheet.
        let row = app.descendants(matching: .any)["onThisPhone.row.11111111-1111-1111-1111-111111111111"].firstMatch
        for _ in 0..<8 where !(row.exists && row.isHittable) {
            surface.swipeUp()
        }
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()

        let openJournal = app.buttons["onThisPhone.openJournal"]
        XCTAssertTrue(openJournal.waitForExistence(timeout: 10))
        XCTAssertTrue(openJournal.isEnabled)
        openJournal.tap()

        // What was on top closes and the resting journal takes the right side without stacking a modal sheet.
        XCTAssertTrue(self.close(in: app).waitForNonExistence(timeout: 10))
        XCTAssertTrue(self.deck(in: app).exists)
        XCTAssertTrue(self.restingJournal(in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["done"].exists)
        XCTAssertFalse(app.buttons["shell.journal.close"].exists)
        XCTAssertFalse(app.buttons["shell.showHome"].exists)
    }

    @MainActor
    func testHomeIsTuckedAwayAndBroughtBack() throws {
        let app = try self.launchPad()
        XCTAssertTrue(self.restingJournal(in: app).waitForExistence(timeout: 20))
        self.tapDeck("dayHome.statusPill", in: app)
        XCTAssertTrue(self.close(in: app).waitForExistence(timeout: 10))

        self.tapDeck("dayHome.hideHome", in: app)
        self.assertHomeIsOutOfReach(in: app)
        let show = app.buttons["shell.showHome"]
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.heading"].exists, "status stayed on top")
        XCTAssertTrue(self.restingJournal(in: app).exists)
        self.attach(app, "home-tucked-away")

        show.tap()
        XCTAssertTrue(self.deck(in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(show.waitForNonExistence(timeout: 10))
        XCTAssertFalse(self.close(in: app).exists, "bringing Home back opened something")
    }

    /// Turning an iPad changes neither side's contents.
    @MainActor
    func testATurnKeepsWhatIsOnTop() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.yourSolstoneEntry", in: app)
        let shelf = app.descendants(matching: .any)["shell.pane.shelf.heading"]
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        XCTAssertTrue(self.deck(in: app).exists)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        self.closeTop(in: app)
        XCTAssertTrue(self.restingJournal(in: app).waitForExistence(timeout: 10))
    }

    // MARK: - AC2: replace from the deck, push inside the pane

    /// Both halves. The pane's root changes AND the deck is still showing its
    /// grid, which is what falsifies a sidebar push.
    @MainActor
    func testDeckTapReplacesPaneRootAndLeavesTheDeckShowing() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.tile.audio", in: app)
        XCTAssertTrue(app.navigationBars["audio"].waitForExistence(timeout: 10))

        XCTAssertTrue(
            app.buttons["dayHome.tile.screencast"].waitForExistence(timeout: 5),
            "deck grid gone after a deck tap"
        )
        self.tapDeck("dayHome.tile.screencast", in: app)

        // The pane root was replaced, not pushed onto: the previous destination is
        // gone rather than sitting underneath a back button.
        XCTAssertTrue(app.navigationBars["screen"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["audio"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(self.deck(in: app).exists)
        self.attach(app, "ac2-deck-tap-replaced-pane-root")
    }

    /// A link inside the pane pushes, so the pane keeps a back button while the
    /// deck stays put.
    @MainActor
    func testInPaneLinkPushes() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.statusPill", in: app)
        let statusPane = app.descendants(matching: .any)["shell.pane.status"]
        XCTAssertTrue(statusPane.waitForExistence(timeout: 10))

        let onThisDevice = app.buttons["status.onThisDeviceEntry"]
        for _ in 0..<8 {
            if onThisDevice.exists && onThisDevice.isHittable { break }
            statusPane.swipeUp()
        }
        XCTAssertTrue(onThisDevice.waitForExistence(timeout: 10), "in-pane link missing")
        onThisDevice.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["onThisPhone.surface"].waitForExistence(timeout: 10)
        )
        XCTAssertTrue(self.deck(in: app).exists, "deck left the leading column on an in-pane push")

        // Pushed, not replaced: it pops back to the pane root.
        let back = app.navigationBars.buttons["BackButton"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.status"].waitForExistence(timeout: 10)
        )
    }

    // MARK: - AC3: the four fixed openers

    @MainActor
    func testStatusOpenerSelectsThePaneRoot() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.statusPill", in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.status.heading"].waitForExistence(timeout: 10)
        )
        XCTAssertTrue(self.deck(in: app).exists)
    }

    @MainActor
    func testYourSolstoneOpenerSelectsThePaneRoot() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.yourSolstoneEntry", in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 10)
        )
        XCTAssertTrue(self.deck(in: app).exists)
    }

    @MainActor
    func testSourcesOpenerSelectsThePaneRoot() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.sourcesEntry", in: app)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.addMore"].waitForExistence(timeout: 10)
        )
        XCTAssertTrue(self.deck(in: app).exists)
    }

    /// The paired branch of the journal pill.
    @MainActor
    func testJournalOpenerSelectsThePaneRoot() throws {
        let app = try self.launchPad(["--ui-test-journal-mark"])
        let opener = app.buttons["dayHome.openInJournal"]
        guard opener.waitForExistence(timeout: 10) else {
            throw XCTSkip("this launch state is not paired and online, so the journal door is absent")
        }
        opener.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.journal.heading"].waitForExistence(timeout: 10)
        )
        XCTAssertTrue(self.deck(in: app).exists)
    }

    /// The unpaired split branch opens directly with journal setup in the detail pane
    /// and suppresses duplicate bottom journal controls in the sidebar deck.
    @MainActor
    func testUnpairedJournalOpenerSelectsJournalSetup() throws {
        let app = try self.launchPad(["--ui-test-no-journal", "--ui-test-reset-on-this-phone"])
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.journalSetup.heading"].waitForExistence(timeout: 10)
        )
        XCTAssertFalse(app.buttons["dayHome.journalSetup"].exists)
        XCTAssertFalse(app.buttons["dayHome.createJournal"].exists)
        XCTAssertTrue(self.deck(in: app).exists)
    }

    @MainActor
    func testShelfRowsShowDedicatedPaneHeadings() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.yourSolstoneEntry", in: app)

        let rows = [
            ("shell.pane.shelf.journal", "shell.pane.shelfJournal.heading"),
            ("shell.pane.shelf.thisDevice", "shell.pane.shelfThisDevice.heading"),
            ("shell.pane.shelf.notifications", "shell.pane.shelfNotifications.heading"),
            ("shell.pane.shelf.dashboardLock", "dashboardLock.settings"),
            ("shell.pane.shelf.help", "shell.pane.shelfHelp.heading"),
            ("shell.pane.shelf.about", "shell.pane.shelfAbout.heading"),
        ]
        for row in rows {
            let button = app.buttons[row.0]
            XCTAssertTrue(button.waitForExistence(timeout: 10), "\(row.0) missing")
            button.tap()
            XCTAssertTrue(
                app.descendants(matching: .any)[row.1].waitForExistence(timeout: 10),
                "\(row.1) missing"
            )
            self.popPane(in: app)
            XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 10))
        }
    }

    @MainActor
    func testStatusPanePushesDiagnosticsAndProblemReports() throws {
        let app = try self.launchPad(["--ui-test-open-pane=status"])
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status.heading"].waitForExistence(timeout: 10))

        self.tapStatusRow("shell.pane.status.diagnostics", in: app)
        XCTAssertTrue(app.navigationBars["diagnostics"].waitForExistence(timeout: 10))
        self.popPane(in: app)

        self.tapStatusRow("shell.pane.status.problemReports", in: app)
        XCTAssertTrue(app.navigationBars["problem reports"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testShelfRowPushesAndPopsInsidePane() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.yourSolstoneEntry", in: app)
        let row = app.buttons["shell.pane.shelf.thisDevice"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelfThisDevice.heading"].waitForExistence(timeout: 10))
        XCTAssertTrue(self.deck(in: app).exists)
        self.popPane(in: app)
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testJournalSetupOwnJournalPushesPairFlow() throws {
        let app = try self.launchPad(["--ui-test-no-journal", "--ui-test-reset-on-this-phone"])
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.journalSetup.heading"].waitForExistence(timeout: 10)
        )
        let ownJournal = app.buttons["journalLives.ownJournal"]
        XCTAssertTrue(ownJournal.waitForExistence(timeout: 10))
        ownJournal.tap()
        let marker = app.staticTexts["pairFlow.title"]
        XCTAssertTrue(marker.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "identifier == %@", "pairFlow.title")).count, 1)
    }

    @MainActor
    func testAddMoreSelectionPushesSourceDetail() throws {
        let app = try self.launchPad()
        self.tapDeck("dayHome.sourcesEntry", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.addMore"].waitForExistence(timeout: 10))
        let audio = app.buttons["source.row.audio"]
        XCTAssertTrue(audio.waitForExistence(timeout: 10))
        audio.tap()
        XCTAssertTrue(app.navigationBars["audio"].waitForExistence(timeout: 10))
        XCTAssertTrue(self.deck(in: app).exists)
    }

    @MainActor
    func testCaptureRewiredPaneShots() throws {
        let status = try self.launchPad(["--ui-test-open-pane=status"])
        XCTAssertTrue(status.descendants(matching: .any)["shell.pane.status.heading"].waitForExistence(timeout: 10))
        self.attach(status, "l33-ipad-status-root")
        self.tapStatusRow("shell.pane.status.diagnostics", in: status)
        XCTAssertTrue(status.navigationBars["diagnostics"].waitForExistence(timeout: 10))
        self.attach(status, "l33-ipad-status-diagnostics")
        self.popPane(in: status)
        self.tapStatusRow("shell.pane.status.problemReports", in: status)
        XCTAssertTrue(status.navigationBars["problem reports"].waitForExistence(timeout: 10))
        self.attach(status, "l33-ipad-status-problem-reports")
        status.terminate()

        let journal = try self.launchPad(["--ui-test-journal-mark", "--ui-test-open-pane=journal"])
        XCTAssertTrue(journal.descendants(matching: .any)["shell.pane.journal.heading"].waitForExistence(timeout: 10))
        self.attach(journal, "l33-ipad-journal-root")
        journal.terminate()

        let setup = try self.launchPad(["--ui-test-no-journal", "--ui-test-reset-on-this-phone"])
        XCTAssertTrue(setup.descendants(matching: .any)["shell.pane.journalSetup.heading"].waitForExistence(timeout: 10))
        self.attach(setup, "l33-ipad-journal-setup")
        setup.buttons["journalLives.ownJournal"].tap()
        XCTAssertTrue(setup.staticTexts["pairFlow.title"].waitForExistence(timeout: 10))
        self.attach(setup, "l33-ipad-pair-flow")
        setup.terminate()

        let shelf = try self.launchPad(["--ui-test-open-pane=shelf"])
        XCTAssertTrue(shelf.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 10))
        self.attach(shelf, "l33-ipad-shelf-root")
        self.captureShelfLeaf(
            in: shelf,
            row: "shell.pane.shelf.journal",
            heading: "shell.pane.shelfJournal.heading",
            shot: "l33-ipad-shelf-journal"
        )
        self.captureShelfLeaf(
            in: shelf,
            row: "shell.pane.shelf.thisDevice",
            heading: "shell.pane.shelfThisDevice.heading",
            shot: "l33-ipad-shelf-this-device"
        )
        self.captureShelfLeaf(
            in: shelf,
            row: "shell.pane.shelf.notifications",
            heading: "shell.pane.shelfNotifications.heading",
            shot: "l33-ipad-shelf-notifications"
        )
        self.captureShelfLeaf(
            in: shelf,
            row: "shell.pane.shelf.help",
            heading: "shell.pane.shelfHelp.heading",
            shot: "l33-ipad-shelf-help"
        )
        self.captureShelfLeaf(
            in: shelf,
            row: "shell.pane.shelf.about",
            heading: "shell.pane.shelfAbout.heading",
            shot: "l33-ipad-shelf-about"
        )
    }

    // MARK: - L3.4: iPad menu shortcuts

    @MainActor
    func testMenuShortcutReplacesPaneRootAndClearsPushedPane() throws {
        let app = try self.launchPad()
        self.assertMenuKeyChannelLive(app)
        app.typeKey("5", modifierFlags: .command)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.addMore"].waitForExistence(timeout: 10)
        )

        let audio = app.buttons["source.row.audio"]
        XCTAssertTrue(audio.waitForExistence(timeout: 10))
        audio.tap()
        let pushedAudio = app.navigationBars["audio"]
        XCTAssertTrue(pushedAudio.waitForExistence(timeout: 10))

        app.typeKey("4", modifierFlags: .command)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.import"].waitForExistence(timeout: 10)
        )
        XCTAssertTrue(pushedAudio.waitForNonExistence(timeout: 10))
    }

    /// Paired, so the journal shortcut opens the journal even while offline, never
    /// pairing setup. (The waiting view itself is covered by PostPairStateTests.)
    @MainActor
    func testJournalShortcutOpensTheJournalWhileOffline() throws {
        let app = try self.launchPad(["--ui-test-network-unsatisfied"])
        self.assertMenuKeyChannelLive(app)

        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.journal.heading"].waitForExistence(timeout: 10)
        )
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.journalSetup.heading"].exists)
    }

    @MainActor
    func testMenuDeckVisibilityShortcutRendersAndMatchesNavState() throws {
        let app = try self.launchPad()
        let visibilityAll = app.descendants(matching: .any)["shell.columnVisibility.all"]
        let visibilityDetailOnly = app.descendants(matching: .any)["shell.columnVisibility.detailOnly"]
        XCTAssertTrue(visibilityAll.waitForExistence(timeout: 10))
        self.assertMenuKeyChannelLive(app)

        app.typeKey("0", modifierFlags: .command)
        XCTAssertTrue(visibilityDetailOnly.waitForExistence(timeout: 10))
        self.assertHomeIsOutOfReach(in: app)
        self.attach(app, "l34-menu-deck-hidden")

        app.typeKey("0", modifierFlags: .command)
        XCTAssertTrue(visibilityAll.waitForExistence(timeout: 10))
        XCTAssertTrue(self.deck(in: app).waitForExistence(timeout: 10))
        self.attach(app, "l34-menu-deck-shown")
    }

    @MainActor
    func testMenuShellDestinationsStayInactiveDuringOnboarding() throws {
        let app = try self.launchPad(["--ui-test-onboarding-step=welcome"])
        let onboarding = app.buttons["welcome.notNow"]
        XCTAssertTrue(onboarding.waitForExistence(timeout: 10))

        // No menu key is enabled during onboarding. Wait past the measured menu
        // attachment latency before asserting the disabled shortcuts stay inert.
        RunLoop.current.run(until: Date().addingTimeInterval(20))

        for shortcut in ["1", "2", "3", "4", "5", "6"] {
            app.typeKey(shortcut, modifierFlags: .command)
            XCTAssertTrue(onboarding.exists, "⌘\(shortcut) left onboarding")
        }

        for pane in [
            "shell.pane.status.heading",
            "shell.pane.journal.heading",
            "shell.pane.journalSetup.heading",
            "shell.pane.import",
            "shell.pane.addMore",
            "shell.pane.shelf.heading",
        ] {
            XCTAssertFalse(app.descendants(matching: .any)[pane].exists, "\(pane) appeared during onboarding")
        }

        app.terminate()
        let completed = try self.launchPad()
        self.assertMenuKeyChannelLive(completed)
        completed.typeKey("5", modifierFlags: .command)
        XCTAssertTrue(completed.descendants(matching: .any)["shell.pane.addMore"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testDeckAffordanceIdentifiersResolveWhenLinked() throws {
        let app = try self.launchPad()
        for identifier in [
            "dayHome.statusPill",
            "dayHome.openInJournal",
            "dayHome.sourcesEntry",
            "dayHome.importEntry",
            "dayHome.yourSolstoneEntry",
        ] {
            XCTAssertTrue(app.buttons[identifier].waitForExistence(timeout: 10), "\(identifier) missing")
        }
    }

    @MainActor
    func testJournalSetupDeckAffordanceIdentifierResolvesWhenUnpaired() throws {
        let app = try self.launchPad(["--ui-test-no-journal", "--ui-test-reset-on-this-phone"])
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.journalSetup.heading"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["dayHome.journalSetup"].exists)
        XCTAssertFalse(app.buttons["dayHome.createJournal"].exists)
    }

    // MARK: - AC8: the collapsed shell is the phone shell

    /// The mirror image: at compact width the shell rests on the deck, and the
    /// phone shell's own presentation is what answers the openers.
    @MainActor
    func testCompactWidthRestsOnTheDeck() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the collapsed shell is the phone lane's")

        // The deck, not the pane, is what a collapsed window opens on.
        XCTAssertTrue(self.deck(in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["shell.hitStrip"].waitForExistence(timeout: 5))
        self.attach(app, "ac8-collapsed-deck")

        // The shelf is still the phone shell's overlay with its own dismiss.
        let opener = app.buttons["dayHome.yourSolstoneEntry"]
        XCTAssertTrue(opener.waitForExistence(timeout: 10))
        opener.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 10)
        )
        // The drawer has no close button by design (2026-09-01): the dimmed shell
        // beside it is the dismiss control, and it is exposed as one.
        XCTAssertTrue(app.buttons["close settings"].waitForExistence(timeout: 5))
    }

    /// The hit strip is a phone-shell edge gesture: on iPad the leading edge
    /// belongs to the system sidebar swipe.
    @MainActor
    func testHitStripIsAbsentOnPad() throws {
        let app = try self.launchPad()
        XCTAssertTrue(self.deck(in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(
            app.descendants(matching: .any)["shell.hitStrip"].exists,
            "the leading edge belongs to the system sidebar swipe on iPad"
        )
    }

    /// Nothing but the journal is up at first, so the loss waits for the owner to open status. That
    /// visit marks it and keeps it on screen while it lasts. The next one finds nothing.
    @MainActor
    func testStatusShowsTheGapThenCaughtUp() throws {
        let app = try self.launchPad(["--ui-test-seed-journal-loss"])
        XCTAssertTrue(self.deck(in: app).waitForExistence(timeout: 20))
        let gap = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "there's a gap in your journal")
        ).firstMatch
        let dayLine = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "some of what you shared today didn't reach it.")
        ).firstMatch
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.statusPill.state.journalGap"].waitForExistence(timeout: 20))
        // The pill says there is one. What it was is only on status.
        XCTAssertFalse(dayLine.exists)

        self.tapDeck("dayHome.statusPill", in: app)
        XCTAssertTrue(gap.waitForExistence(timeout: 20))
        XCTAssertTrue(dayLine.waitForExistence(timeout: 20))
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.statusPill.state.caughtUp"].waitForExistence(timeout: 20))

        self.closeTop(in: app)
        self.tapDeck("dayHome.statusPill", in: app)
        let caughtUp = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "all caught up")
        ).firstMatch
        XCTAssertTrue(caughtUp.waitForExistence(timeout: 20))
        XCTAssertFalse(gap.exists)
    }

    /// A queued multi-source segment (screen + location) counts once, lists only its primary
    /// origin source (`screen`), and keeps both the home status indicator and the status pane
    /// in calm `waiting` when nothing is actively transferring.
    @MainActor
    func testStatusSplitShowsPrimarySourceForMixedBacklogAndCalmWaiting() throws {
        let app = try self.launchPad(["--ui-test-seed-mixed-backlog=location,screencast"])
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 20))
        self.tapDeck("dayHome.statusPill", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status.heading"].waitForExistence(timeout: 15))

        XCTAssertTrue(app.descendants(matching: .any)["dayHome.statusPill.state.waiting"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status.leadState.waiting"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["dayHome.statusPill.state.syncing"].exists)

        let screenRow = app.descendants(matching: .any)["shell.pane.status.waiting.screencast"]
        XCTAssertTrue(screenRow.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.waiting.location"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.waiting.audio"].exists)
        self.attach(app, "ipad-status-mixed-location-screencast")

        screenRow.tap()
        XCTAssertTrue(app.navigationBars["screen"].waitForExistence(timeout: 10))
        self.attach(app, "ipad-screen-detail-from-status")
    }

    @MainActor
    private func popPane(in app: XCUIApplication) {
        let back = app.navigationBars.buttons["BackButton"]
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
    }

    @MainActor
    private func captureShelfLeaf(
        in app: XCUIApplication,
        row: String,
        heading: String,
        shot: String
    ) {
        let button = app.buttons[row]
        XCTAssertTrue(button.waitForExistence(timeout: 10), "\(row) missing")
        button.tap()
        XCTAssertTrue(app.descendants(matching: .any)[heading].waitForExistence(timeout: 10))
        self.attach(app, shot)
        self.popPane(in: app)
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf.heading"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        self.add(shot)
    }
}
