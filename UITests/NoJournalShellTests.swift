// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

nonisolated final class NoJournalShellTests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testNoJournalShellShowsPlaceholdersAndTabs() throws {
        let app = self.launchNoJournalApp()
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        XCTAssertFalse(app.staticTexts["portal.warmCard"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].exists)

        self.tapDayHomeSourcesEntry(in: app)
        XCTAssertTrue(app.buttons["source.row.audio"].waitForExistence(timeout: 5))
        self.dismissPresentedSheet(in: app, untilMissingElementID: "source.row.audio")

        app.buttons["dayHome.yourSolstoneEntry"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.shelf"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testOnThisPhoneEmptyShowsTurnOnSourceAndNoBackedUpBanner() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-reset-on-this-phone"])
        self.openStandaloneOnThisPhoneBrowse(in: app)

        let turnOnSource = app.buttons["onThisPhone.turnOnSource"]
        XCTAssertTrue(turnOnSource.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["onThisPhone.truthLine"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["onThisPhone.connectJournalButton"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["onThisPhone.notBackedUp"].exists)

        turnOnSource.tap()
        XCTAssertTrue(app.buttons["source.row.audio"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testFreshOnboardingGetStartedLandsInNoJournalShell() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-no-journal", "--ui-test-onboarding-step=welcome"]
        app.launch()

        XCTAssertTrue(app.buttons["welcome.notNow"].waitForExistence(timeout: 10))
        let start = app.buttons["welcome.notNow"]
        let create = app.buttons["journalSetup.setOneUp"]
        let connect = app.buttons["welcome.alreadyHaveOne"]
        XCTAssertLessThan(start.frame.minY, create.frame.minY)
        XCTAssertLessThan(create.frame.minY, connect.frame.minY)
        // Capture the final frame of all three staggered paths.
        let replay = app.buttons["welcome.replay"]
        if replay.exists {
            XCTAssertTrue(replay.isHittable)
            Thread.sleep(forTimeInterval: 4.3)
        }
        XCTAssertTrue(start.isHittable)
        XCTAssertTrue(connect.isHittable)
        self.attachShot(of: app, named: "welcome-before-start")
        connect.tap()
        let help = app.descendants(matching: .any)["pairFlow.help"].firstMatch
        XCTAssertTrue(help.waitForExistence(timeout: 5))
        let directions = app.staticTexts["open your journal's dashboard on the computer where it runs or on any device already paired with it."]
        XCTAssertTrue(directions.isHittable)
        XCTAssertTrue(app.buttons["pairFlow.connect"].exists)
        XCTAssertTrue(app.buttons["pairFlow.scanCode"].exists)
        XCTAssertEqual(app.segmentedControls.count, 0)
        XCTAssertFalse(app.buttons["pairFlow.return"].exists)
        XCTAssertTrue(app.buttons["pairFlow.createJournal"].isHittable)
        self.attachShot(of: app, named: "local-connect")
        help.tap()
        Thread.sleep(forTimeInterval: 3.8)
        XCTAssertTrue(app.staticTexts["on a phone, start with \"more\"."].isHittable)
        XCTAssertTrue(app.staticTexts["in the network view, scroll to devices and choose pair a device."].isHittable)
        self.attachShot(of: app, named: "local-guide")
        help.tap()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()
        self.checkComputerPicker(in: app)
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        XCTAssertTrue(start.waitForNonExistence(timeout: 5))
        if self.isPadShapedWindow(app) {
            XCTAssertTrue(app.descendants(matching: .any)["shell.pane.journalSetup.heading"].waitForExistence(timeout: 10))
        }
        XCTAssertTrue(app.buttons["dayHome.sourcesEntry"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 10))
        self.attachShot(of: app, named: "local-home")
        let location = app.buttons["dayHome.tile.location"]
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        location.tap()
        XCTAssertTrue(app.buttons["location.enrollment.turnOn"].waitForExistence(timeout: 10))
        self.attachShot(of: app, named: "local-location")

    }

    @MainActor
    func testJournalDependentSourcesExplainSetupBeforeActivation() {
        for (source, seed, unavailable) in [
            ("calendar", ["--ui-test-calendar=beforeOn"], ["calendar.turnOn", "calendar.confirm"]),
            ("calendar", ["--ui-test-calendar=confirm"], ["calendar.turnOn", "calendar.confirm"]),
            ("safari", ["--ui-test-safari=setUp"], ["safari.page.step1", "safari.openSettings", "safari.page.openSettings"]),
            ("screenshots", [], ["screenshots.turnOn", "screenshots.confirm", "screenshots.openSettings"]),
        ] {
            let app = XCUIApplication()
            app.launchArguments = ["--ui-test", "--ui-test-no-journal", "--ui-test-open-pane=source:\(source)"] + seed
            app.launch()
            let elements = app.descendants(matching: .any)
            XCTAssertTrue(elements["\(source).page"].waitForExistence(timeout: 15), source)
            XCTAssertTrue(elements["journalSetup.prerequisite"].waitForExistence(timeout: 5), source)
            for control in unavailable {
                XCTAssertFalse(elements[control].exists, control)
            }
            app.terminate()
        }
    }

    @MainActor
    func testWaitingSafariSummaryOpensSafariDirectly() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-reset-on-this-phone", "--ui-test-safari=waiting"])
        app.buttons["dayHome.localWaiting"].tap()
        let elements = app.descendants(matching: .any)
        let local = elements["status.localWaiting"]
        XCTAssertTrue(local.waitForExistence(timeout: 10))
        local.tap()
        let safari = elements["onThisPhone.waiting.safari"]
        XCTAssertTrue(safari.waitForExistence(timeout: 10))
        XCTAssertFalse(elements["onThisPhone.turnOnSource"].exists)
        safari.tap()
        XCTAssertTrue(elements["safari.page.waiting"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testAudioEnrollmentAvailableAtZeroJournal() {
        let app = self.launchNoJournalApp()

        self.tapDayHomeSourcesEntry(in: app)
        let audioRow = app.buttons["source.row.audio"]
        XCTAssertTrue(audioRow.waitForExistence(timeout: 5))
        audioRow.tap()

        let valueBlock = app.staticTexts["audioEnrollment.value"]
        XCTAssertTrue(valueBlock.waitForExistence(timeout: 5))
        XCTAssertEqual(valueBlock.label, "what you say and the sound around you, on this device until you connect a journal. turn it on only when you want to share audio.")
        let turnOnAudio = app.buttons["turn on audio"]
        XCTAssertTrue(turnOnAudio.waitForExistence(timeout: 5))
        XCTAssertTrue(turnOnAudio.isEnabled)
    }

    @MainActor
    func testNoJournalSourcesShowsSimplifiedSheet() {
        let app = self.launchNoJournalApp()

        self.tapDayHomeSourcesEntry(in: app)

        XCTAssertTrue(app.buttons["source.row.audio"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["sources.connectBanner"].exists)
        XCTAssertFalse(app.staticTexts["sources.trustLine"].exists)
        XCTAssertFalse(app.staticTexts["nothing is on right now"].exists)
    }

    @MainActor
    func testConnectEntryOpensTheSetupDoorsAndPairFlow() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-reset-on-this-phone"])
        self.openStandaloneOnThisPhoneBrowse(in: app)

        // One setup view behind every no-journal entry: this one opens the same sheet as the pill.
        app.buttons["onThisPhone.connectJournalButton"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["journalLives.sheet"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["connectJournal.sheet"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["journalSetup.newDoor"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["journalSetup.haveOneDoor"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "journalSetup.setOneUp").count, 1)
        app.buttons["journalSetup.setOneUp"].tap()
        self.checkComputerPicker(in: app)

        app.buttons["journalLives.ownJournal"].tap()
        self.assertSinglePairFlowMarker(in: app)
    }

    /// A pasted code's wait is the connecting screen a link's is, not a disabled button under a
    /// how-to line that no longer applies, and a silent link's wait ends on paste promptly. The
    /// flow opens on paste. A scanned code takes the same path once its request is out. The link
    /// names four unreachable private addresses. Their dials start 0.5 s apart, each bounded at
    /// 5 s, so the attempt fails in about 6.5 s, before the eight seconds the "still trying"
    /// caption waits for: no silent link holds the wait that long any more (historically the
    /// dials ran sequentially, taking about 20 s). The caption's timer and text are covered in
    /// PairFlowViewTests.
    @MainActor
    func testPastedLinkAttemptShowsTheWaitingScreenAndASilentLinkEndsOnPaste() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-reset-on-this-phone"])
        self.openStandaloneOnThisPhoneBrowse(in: app)
        app.buttons["onThisPhone.connectJournalButton"].tap()
        app.buttons["journalLives.ownJournal"].tap()
        self.assertSinglePairFlowMarker(in: app)

        let field = app.descendants(matching: .any)["pairFlow.pasteField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the pairing link field never appeared")
        field.tap()
        field.typeText("https://go.solstone.app/p#0M0G86WY18004AGA0012P2G008P0M0025PGV5GYMWQV0E60H48SM8NB6EY4DXBDYXZ5FXENY04HMASW9NF6YY")
        let connectButton = app.buttons["pairFlow.connect"]
        connectButton.tap()

        let title = app.staticTexts["pairFlow.title"]
        let connecting = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "connecting…"),
            object: title
        )
        XCTAssertEqual(XCTWaiter().wait(for: [connecting], timeout: 5), .completed, "the request went out and the screen never read connecting")
        self.attachShot(of: app, named: "1-paste-connecting")
        XCTAssertFalse(connectButton.exists, "the pasted-link controls stayed up while the request was out")
        XCTAssertEqual(app.segmentedControls.count, 0)
        XCTAssertFalse(field.exists, "the paste field stayed up while the request was out")
        XCTAssertFalse(app.staticTexts["pairing..."].exists)
        XCTAssertFalse(app.buttons["pairing..."].exists)

        XCTAssertTrue(field.waitForExistence(timeout: 15), "a silent link's wait never ended on paste")
        XCTAssertNotEqual(title.label, "connecting…", "the screen still read connecting after the attempt failed")
        XCTAssertTrue(connectButton.exists, "the paste controls did not come back after the attempt failed")
        self.attachShot(of: app, named: "2-paste-silent-link-failed")

        app.navigationBars.buttons.firstMatch.tap()
    }

    @MainActor
    func testStandaloneOnThisPhoneViewHasNoAskBar() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-on-this-phone"])
        self.openStandaloneOnThisPhoneBrowse(in: app)
        XCTAssertFalse(app.buttons["dayHome.askBar"].exists)
    }

    @MainActor
    func testSeededNoJournalTodayShowsOnThisPhoneSurface() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-on-this-phone"])

        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 10))
        self.assertDayHomeGreeting(in: app)
        XCTAssertFalse(app.buttons["dayHome.askBar"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["askPreview.sheet"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["chat.surface"].exists)
        let status = app.buttons["dayHome.statusPill"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertFalse(status.label.contains("not paired"), status.label)
        XCTAssertTrue(status.label.contains("on this device") || status.label.contains("waiting"), status.label)
        XCTAssertFalse(app.navigationBars["on this device"].exists)
    }

    @MainActor
    func testJournalLivesSheetShowsTheDoorsAndDismisses() throws {
        let app = self.launchNoJournalApp(extraArguments: [
            "--ui-test-seed-on-this-phone",
            "--ui-test-open-pane=journalSetup",
        ])
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        XCTAssertTrue(app.descendants(matching: .any)["journalLives.sheet"].waitForExistence(timeout: 5))

        // The doors, the data line once, and nothing about a future device or a second promise.
        XCTAssertTrue(app.descendants(matching: .any)["journalMark"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["journalSetup.newDoor"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["journalSetup.haveOneDoor"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["journalSetup.dataLine"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["journalLives.promise"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["journalLives.onYourPhone"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["journalLives.cachedLine"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["journalLives.ownJournal.current"].exists)

        app.buttons["done"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["journalLives.sheet"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].exists)
    }

    @MainActor
    func testJournalLivesConnectReachesPairFlow() throws {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-on-this-phone"])
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        let journalSetup = app.buttons["dayHome.journalSetup"]
        let deckSurface = app.scrollViews["dayHome.surface"]
        let safeBottomY = app.windows.firstMatch.frame.maxY - 60
        for _ in 0..<6 where !(journalSetup.exists && journalSetup.isHittable && journalSetup.frame.maxY < safeBottomY) {
            deckSurface.swipeUp()
        }
        XCTAssertTrue(journalSetup.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(journalSetup.frame.height, 44)
        journalSetup.tap()

        // On compact phones, "i already have a journal" opens Connect directly with no two-door loop.
        XCTAssertFalse(app.descendants(matching: .any)["journalLives.sheet"].exists)
        self.assertSinglePairFlowMarker(in: app)
    }

    @MainActor
    func testAudioMagicMomentShownPersistsAcrossRelaunch() {
        let app = self.launchNoJournalApp(extraArguments: [
            "--ui-test-seed-audio-magic",
            "--ui-test-seed-audio-magic-duration=185",
        ])
        self.openStandaloneOnThisPhoneBrowse(in: app)

        XCTAssertTrue(app.descendants(matching: .any)["magicMoment.card"].waitForExistence(timeout: 10))
        let duration = app.staticTexts["magicMoment.duration"]
        XCTAssertTrue(duration.waitForExistence(timeout: 5))
        XCTAssertEqual(duration.label, "3m 5s")

        app.terminate()
        app.launchArguments = ["--ui-test", "--ui-test-no-journal"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        self.assertDayHomeRoot(in: app)
        self.openStandaloneOnThisPhoneBrowse(in: app)
        XCTAssertFalse(app.descendants(matching: .any)["magicMoment.card"].waitForExistence(timeout: 2))
    }

    @MainActor
    func testAudioMagicMomentDurationTracksSeededDuration() {
        let app = self.launchNoJournalApp(extraArguments: [
            "--ui-test-seed-audio-magic",
            "--ui-test-seed-audio-magic-duration=242",
        ])
        self.openStandaloneOnThisPhoneBrowse(in: app)

        XCTAssertTrue(app.descendants(matching: .any)["magicMoment.card"].waitForExistence(timeout: 10))
        let duration = app.staticTexts["magicMoment.duration"]
        XCTAssertTrue(duration.waitForExistence(timeout: 5))
        XCTAssertEqual(duration.label, "4m 2s")
    }

    @MainActor
    func testAudioEnrollmentPermissionDeniedDoesNotShowMagicMoment() throws {
        let app = self.launchNoJournalApp(extraArguments: [
            "--ui-test-reset-on-this-phone",
            "--ui-test-reset-audio-l5",
            "--ui-test-observer-permission-denied",
        ])
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        self.tapDayHomeSourcesEntry(in: app)
        let audioRow = app.buttons["source.row.audio"]
        XCTAssertTrue(audioRow.waitForExistence(timeout: 5))
        audioRow.tap()

        let turnOnAudio = app.buttons["turn on audio"]
        XCTAssertTrue(turnOnAudio.waitForExistence(timeout: 5))
        turnOnAudio.tap()
        XCTAssertTrue(app.staticTexts["microphone access is required to take in audio"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["open settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["turn on audio"].exists)

        self.dismissPresentedSheet(in: app, untilMissingElementID: "audioEnrollment.value")
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["magicMoment.card"].waitForExistence(timeout: 2))
    }

    @MainActor
    func testSeededOnThisPhoneSummaryHidesNeedsAttentionBanner() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-on-this-phone"])
        self.openStandaloneOnThisPhoneBrowse(in: app)
        let needsAttention = app.descendants(matching: .any)["onThisPhone.status.needsAttention"]

        XCTAssertFalse(needsAttention.waitForExistence(timeout: 2))
    }

    /// What is waiting goes into the journal and is removed there, so neither the row nor its page drops it.
    @MainActor
    func testAWaitingItemHasNoDrop() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-on-this-phone"])
        self.openStandaloneOnThisPhoneBrowse(in: app)
        let row = self.seedAudioRow(in: app)
        let surface = app.descendants(matching: .any)["onThisPhone.surface"]
        self.scrollToElement(row, in: surface)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "seed mobile audio row")
        self.scrollClearOfTheBottom(row, in: surface)

        self.swipeToDrop(row)
        XCTAssertFalse(app.descendants(matching: .any)["onThisPhone.swipe.drop.confirm"].waitForExistence(timeout: 2))
        XCTAssertTrue(row.exists, "a swipe shouldn't open the page")

        row.tap()
        XCTAssertTrue(app.buttons["journalSetup.prerequisite.connectJournal"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["onThisPhone.drop.button"].exists)
    }

    @MainActor
    func testItemThatNeedsAttentionDropsFromItsPage() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-import-ox"])
        self.openStandaloneOnThisPhoneBrowse(in: app)
        let exactRow = app.descendants(matching: .any)[Self.needsAttentionRowID]
        self.scrollToElement(exactRow, in: app.descendants(matching: .any)["onThisPhone.surface"])
        XCTAssertTrue(exactRow.waitForExistence(timeout: 10))
        exactRow.firstMatch.tap()

        let dropButton = app.buttons["onThisPhone.drop.button"]
        XCTAssertTrue(dropButton.waitForExistence(timeout: 5))
        XCTAssertFalse(
            app.buttons["journalSetup.prerequisite.connectJournal"].exists,
            "a journal wouldn't take it, so the page shouldn't say it's waiting for one"
        )
        for _ in 0..<4 where !dropButton.isHittable {
            app.swipeUp()
        }
        dropButton.tap()
        self.tapConfirm("onThisPhone.drop.confirm", in: app)

        XCTAssertTrue(app.descendants(matching: .any)["onThisPhone.drop.snackbar"].waitForExistence(timeout: 5))
        XCTAssertTrue(exactRow.waitForNonExistence(timeout: 2))
    }

    @MainActor
    func testItemDetailConnectReturnsToItemDetailOnBack() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-on-this-phone"])
        self.openStandaloneOnThisPhoneBrowse(in: app)
        let row = self.seedAudioRow(in: app)
        let surface = app.descendants(matching: .any)["onThisPhone.surface"]
        self.scrollToElement(row, in: surface)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "seed mobile audio row")
        row.tap()

        let connectButton = app.buttons["journalSetup.prerequisite.connectJournal"]
        XCTAssertTrue(connectButton.waitForExistence(timeout: 5))
        for _ in 0..<4 where !(connectButton.exists && connectButton.isHittable) {
            app.swipeUp()
        }
        XCTAssertTrue(connectButton.waitForExistence(timeout: 5))
        connectButton.tap()

        let pasteField = app.descendants(matching: .any)["pairFlow.pasteField"].firstMatch
        XCTAssertTrue(pasteField.waitForExistence(timeout: 10))
        let backButton = app.navigationBars.buttons["BackButton"]
        if backButton.waitForExistence(timeout: 2) {
            backButton.tap()
        } else {
            app.navigationBars.buttons.firstMatch.tap()
        }

        XCTAssertTrue(
            connectButton.waitForExistence(timeout: 5),
            "Back from Connect opened inside item detail must return to item detail"
        )
    }

    @MainActor
    func testItemThatNeedsAttentionSwipesToDropThenUndo() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-import-ox"])
        self.openStandaloneOnThisPhoneBrowse(in: app)
        let exactRow = app.descendants(matching: .any)[Self.needsAttentionRowID]
        let row = exactRow.firstMatch
        let surface = app.descendants(matching: .any)["onThisPhone.surface"]
        self.scrollToElement(row, in: surface)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        self.scrollClearOfTheBottom(row, in: surface)

        self.swipeToDrop(row)
        self.tapConfirm("onThisPhone.swipe.drop.confirm", in: app)

        XCTAssertTrue(app.descendants(matching: .any)["onThisPhone.drop.snackbar"].waitForExistence(timeout: 5))
        XCTAssertTrue(exactRow.waitForNonExistence(timeout: 0.5))

        let undoButton = app.descendants(matching: .any)["onThisPhone.drop.undo"]
        XCTAssertTrue(undoButton.waitForExistence(timeout: 5))
        undoButton.tap()

        XCTAssertTrue(exactRow.waitForExistence(timeout: 3))
        XCTAssertFalse(app.descendants(matching: .any)["onThisPhone.drop.snackbar"].waitForExistence(timeout: 2))
    }

    @MainActor
    func testOnThisPhoneNotBackedUpNudgeOpensTheSetupSheet() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-on-this-phone"])
        self.openStandaloneOnThisPhoneBrowse(in: app)

        XCTAssertTrue(app.staticTexts["onThisPhone.notBackedUp"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts.matching(identifier: "onThisPhone.notBackedUp").count, 1)
        app.buttons["onThisPhone.connectJournal"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["journalLives.sheet"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["journalLives.ownJournal"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["askPreview.sheet"].exists)
    }

    @MainActor
    func testMagicMomentSecondaryButtonOpensTheSetupSheetDirectly() {
        let app = self.launchNoJournalApp(extraArguments: ["--ui-test-seed-audio-magic"])
        self.openStandaloneOnThisPhoneBrowse(in: app)

        XCTAssertTrue(app.descendants(matching: .any)["magicMoment.card"].waitForExistence(timeout: 10))
        app.buttons["magicMoment.connectJournal"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["journalLives.sheet"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["journalLives.ownJournal"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["askPreview.sheet"].exists)
    }

    @MainActor
    func testAgedBacklogNudgeDismissalPersistsAcrossSeededLaunches() {
        let app = self.launchNoJournalApp(extraArguments: [
            "--ui-test-seed-aged-backlog",
            "--ui-test-reset-nudge-dismissal",
        ])
        self.openStandaloneOnThisPhoneBrowse(in: app)
        let text = "51 memories are on this device. connect a journal whenever you're ready."

        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 10))
        app.buttons["onThisPhone.agedBacklog.dismiss"].tap()
        XCTAssertFalse(app.staticTexts["onThisPhone.agedBacklog"].waitForExistence(timeout: 2))

        app.terminate()
        app.launchArguments = ["--ui-test", "--ui-test-no-journal", "--ui-test-seed-aged-backlog"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        self.assertDayHomeRoot(in: app)
        self.openStandaloneOnThisPhoneBrowse(in: app)
        XCTAssertFalse(app.staticTexts["onThisPhone.agedBacklog"].waitForExistence(timeout: 2))
    }
}

@MainActor
private extension NoJournalShellTests {
    func launchNoJournalApp(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-no-journal"]
        app.launchArguments.append(contentsOf: extraArguments)
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        self.assertDayHomeRoot(in: app)
        return app
    }

    func assertDayHomeRoot(in app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 10))
    }

    func dismissPresentedSheet(in app: XCUIApplication, untilMissingElementID missingElementID: String) {
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
        top.press(forDuration: 0.1, thenDragTo: bottom)
        XCTAssertTrue(app.descendants(matching: .any)[missingElementID].waitForNonExistence(timeout: 5))
    }

    /// The seeded import the journal couldn't take.
    static let needsAttentionRowID = "onThisPhone.row.00000000-0000-0000-0000-000000090003"

    func scrollClearOfTheBottom(_ row: XCUIElement, in surface: XCUIElement) {
        for _ in 0..<3 where row.frame.maxY > surface.frame.maxY - 8 {
            surface.swipeUp()
        }
        XCTAssertTrue(row.isHittable)
    }

    func swipeToDrop(_ row: XCUIElement) {
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).press(
            forDuration: 0.05,
            thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5))
        )
    }

    /// A confirmation can carry its button twice. The second one is the one that takes the tap.
    func tapConfirm(_ identifier: String, in app: XCUIApplication) {
        let buttons = app.descendants(matching: .any).matching(identifier: identifier)
        XCTAssertTrue(buttons.firstMatch.waitForExistence(timeout: 5), identifier)
        (buttons.count > 1 ? buttons.element(boundBy: 1) : buttons.firstMatch).tap()
    }

    func seedAudioRow(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
            "onThisPhone.row.transfer:mobile-segment:",
            ":audio"
        )).firstMatch
    }

    func scrollToElement(_ element: XCUIElement, in surface: XCUIElement) {
        if element.waitForExistence(timeout: 1) {
            return
        }
        for _ in 0..<5 {
            surface.swipeUp()
            if element.waitForExistence(timeout: 1) {
                return
            }
        }
    }

    func attachShot(of app: XCUIApplication, named name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        self.add(shot)
    }

    func checkComputerPicker(in app: XCUIApplication) {
        let share = app.buttons["journalSetup.shareLink"]
        XCTAssertTrue(app.buttons["journalSetup.computer.macos"].waitForExistence(timeout: 5))
        XCTAssertFalse(share.exists)
        XCTAssertFalse(app.buttons["journalSetup.openPage"].exists)
        for fragment in ["macos", "windows", "linux"] {
            app.buttons["journalSetup.computer." + fragment].tap()
            XCTAssertTrue(app.staticTexts["https://solstone.app/install#" + fragment].waitForExistence(timeout: 5))
            XCTAssertTrue(share.exists)
            XCTAssertTrue(app.buttons["journalSetup.openPage"].exists)
        }
        self.attachShot(of: app, named: "computer-selected")
        app.buttons["journalSetup.dismiss"].tap()
        XCTAssertTrue(share.waitForNonExistence(timeout: 5))
    }

    func assertSinglePairFlowMarker(
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        // The identifier, not the words: the title follows the tab, and the simulator's scan tab
        // hands over to paste on its own because it has no camera.
        let marker = "pairFlow.title"
        XCTAssertTrue(app.staticTexts[marker].waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertEqual(
            app.staticTexts.matching(NSPredicate(format: "identifier == %@", marker)).count,
            1,
            file: file,
            line: line
        )
    }
}
