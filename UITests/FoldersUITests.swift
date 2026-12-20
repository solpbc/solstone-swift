// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

/// Structural and behavioral UI tests for the Folders source on iPhone and iPad.
/// Asserts navigation, state structure, and controls via accessibility identifiers only.
final class FoldersUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test"] + extra
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        return app
    }

    private func tapDeckTile(_ identifier: String, in app: XCUIApplication) {
        let tile = app.buttons[identifier]
        XCTAssertTrue(tile.waitForExistence(timeout: 10), "\(identifier) missing")
        for _ in 0..<4 where !tile.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(tile.isHittable, "\(identifier) not hittable")
        tile.tap()
    }

    func testFoldersTileOpensListAndPushesFolderDetailAndControls() {
        let app = self.launch(["--ui-test-folders-state", "populated"])

        self.tapDeckTile("dayHome.tile.folders", in: app)

        let listPage = app.descendants(matching: .any)["folders.page"]
        XCTAssertTrue(listPage.waitForExistence(timeout: 8), "folders list page did not appear")
        XCTAssertTrue(app.buttons["folders.addFolder"].waitForExistence(timeout: 5))

        let activeRow = app.buttons["folders.row.reading-pdfs-11111111"]
        XCTAssertTrue(activeRow.waitForExistence(timeout: 5))
        activeRow.tap()

        let detail = app.descendants(matching: .any)["folders.detail.reading-pdfs-11111111"]
        XCTAssertTrue(detail.waitForExistence(timeout: 8), "folder detail page did not push")
        XCTAssertTrue(app.buttons["folders.detail.pause"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["folders.detail.checkNow"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["folders.detail.honesty"].exists)

        // Pausing switches from pause/honesty to resume, omitting the honesty line.
        app.buttons["folders.detail.pause"].tap()
        XCTAssertTrue(app.buttons["folders.detail.resume"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["folders.detail.honesty"].exists)

        // Resuming restores pause & honesty line.
        app.buttons["folders.detail.resume"].tap()
        XCTAssertTrue(app.buttons["folders.detail.pause"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testUnpairedFoldersKeepExistingControlsWithoutOfferingNewSetup() {
        let app = self.launch(["--ui-test-no-journal", "--ui-test-folders-state", "populated"])
        self.tapDeckTile("dayHome.tile.folders", in: app)
        let elements = app.descendants(matching: .any)
        XCTAssertTrue(elements["journalSetup.prerequisite"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["folders.addFolder"].exists)
        let row = app.buttons["folders.row.reading-pdfs-11111111"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let pause = app.buttons["folders.detail.pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["folders.detail.bringInOlder"].exists)
        pause.tap()
        XCTAssertTrue(app.buttons["folders.detail.resume"].waitForExistence(timeout: 5))
        let toggle = app.switches["folders.detail.toggle"]
        XCTAssertTrue(toggle.isEnabled)
        toggle.tap()
        XCTAssertTrue(elements["folders.detail.offReason"].waitForExistence(timeout: 5))
        XCTAssertFalse(toggle.isEnabled)
        XCTAssertFalse(app.buttons["folders.detail.confirm"].exists)
    }

    @MainActor
    func testUnpairedUnfinishedFolderCanStillBeRemoved() {
        let app = self.launch(["--ui-test-no-journal", "--ui-test-folders-state", "photos-setup"])
        self.tapDeckTile("dayHome.tile.folders", in: app)
        let row = app.buttons["folders.row.trip-photos-setup"]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        XCTAssertTrue(app.buttons["folders.detail.remove"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.descendants(matching: .any)["journalSetup.prerequisite"].exists)
        XCTAssertFalse(app.buttons["folders.detail.confirm"].exists)
        XCTAssertFalse(app.buttons["folders.detail.photos.interpretation.mixed"].exists)
    }

    func testFoldersAttentionStateShowsRechooseControl() {
        let app = self.launch(["--ui-test-folders-state", "attention"])

        self.tapDeckTile("dayHome.tile.folders", in: app)

        let row = app.buttons["folders.row.field-docs-33333333"]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()

        XCTAssertTrue(app.buttons["folders.detail.rechoose"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testPadSplitShowsDeckBesideFoldersListAndDetail() throws {
        try XCTSkipUnless(self.isPadDevice(), "iPad split assertion runs on iPad lane")
        let app = self.launch(["--ui-test-folders-state", "populated"])
        try XCTSkipUnless(self.isPadShapedWindow(app), "iPad split assertion runs on iPad lane")

        self.tapDeckTile("dayHome.tile.folders", in: app)

        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].exists, "deck column should remain visible on iPad")
        XCTAssertTrue(app.descendants(matching: .any)["folders.page"].waitForExistence(timeout: 8))

        let row = app.buttons["folders.row.reading-pdfs-11111111"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()

        XCTAssertTrue(app.descendants(matching: .any)["folders.detail.reading-pdfs-11111111"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].exists, "deck column should remain visible beside pushed folder detail")
    }

    @MainActor
    private func scrollToElement(_ element: XCUIElement, in container: XCUIElement, maxSwipes: Int = 8) -> Bool {
        if element.exists && element.isHittable { return true }
        for _ in 0..<maxSwipes {
            container.swipeUp()
            if element.exists && element.isHittable { return true }
        }
        return element.exists
    }

    @MainActor
    private func detailContainer(_ id: String, in app: XCUIApplication) -> XCUIElement {
        let scroll = app.scrollViews["folders.detail.\(id)"]
        return scroll.exists ? scroll : app
    }

    @MainActor
    func testLegacyJournalHidesFolderPhotoControlsAndKeepsPhotosKindSwitch() {
        let app = self.launch(["--ui-test-folders-state", "photos-legacy"])
        self.tapDeckTile("dayHome.tile.folders", in: app)

        let row = app.buttons["folders.row.field-notes-legacy"]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()

        XCTAssertTrue(app.descendants(matching: .any)["folders.detail.field-notes-legacy"].waitForExistence(timeout: 8))
        let detail = self.detailContainer("field-notes-legacy", in: app)
        let photosKind = app.switches["folders.detail.kind.photos"]
        XCTAssertTrue(self.scrollToElement(photosKind, in: detail), "legacy photos kind switch must remain visible")
        XCTAssertFalse(app.descendants(matching: .any)["folders.detail.photos.section"].exists, "folder photo section must stay hidden without folder_photos capability")
    }

    @MainActor
    func testFolderPhotosSetupAndSteadyStatesExposeExpectedControls() {
        let setupApp = self.launch(["--ui-test-folders-state", "photos-setup"])
        self.tapDeckTile("dayHome.tile.folders", in: setupApp)
        let setupRow = setupApp.buttons["folders.row.trip-photos-setup"]
        XCTAssertTrue(setupRow.waitForExistence(timeout: 8))
        setupRow.tap()

        XCTAssertTrue(setupApp.descendants(matching: .any)["folders.detail.trip-photos-setup"].waitForExistence(timeout: 8))
        let setupDetail = self.detailContainer("trip-photos-setup", in: setupApp)
        let mixed = setupApp.buttons["folders.detail.photos.interpretation.mixed"]
        XCTAssertTrue(self.scrollToElement(mixed, in: setupDetail), "setup must show mixed/personal interpretation controls")
        XCTAssertTrue(setupApp.buttons["folders.detail.photos.interpretation.personal"].exists)
        let keepOriginals = setupApp.switches["folders.detail.photos.keepOriginals"]
        XCTAssertTrue(self.scrollToElement(keepOriginals, in: setupDetail), "setup must show keep-originals toggle")
        XCTAssertFalse(setupApp.switches["folders.detail.photos.optIn"].exists, "new setup must not show existing-folder opt-in toggle")
        XCTAssertFalse(setupApp.buttons["folders.detail.photos.scanOlder"].exists)

        let app = self.launch(["--ui-test-folders-state", "photos-states"])
        self.tapDeckTile("dayHome.tile.folders", in: app)

        // Existing folder opt-in OFF shows only the opt-in switch until enabled.
        let offRow = app.buttons["folders.row.project-files-off"]
        XCTAssertTrue(offRow.waitForExistence(timeout: 8))
        offRow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["folders.detail.project-files-off"].waitForExistence(timeout: 8))
        let offDetail = self.detailContainer("project-files-off", in: app)
        let optInSwitch = app.switches["folders.detail.photos.optIn"]
        XCTAssertTrue(self.scrollToElement(optInSwitch, in: offDetail))
        XCTAssertFalse(app.buttons["folders.detail.photos.interpretation.mixed"].exists)
        self.tapBackToFolders(in: app)

        // Existing folder opted-in future-only exposes scan older photos + open in journal.
        let futureRow = app.buttons["folders.row.studio-docs-future"]
        XCTAssertTrue(futureRow.waitForExistence(timeout: 8))
        futureRow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["folders.detail.studio-docs-future"].waitForExistence(timeout: 8))
        let futureDetail = self.detailContainer("studio-docs-future", in: app)
        let scanOlder = app.buttons["folders.detail.photos.scanOlder"]
        XCTAssertTrue(self.scrollToElement(scanOlder, in: futureDetail))
        XCTAssertTrue(self.scrollToElement(app.buttons["folders.detail.photos.openJournal"], in: futureDetail))
        self.tapBackToFolders(in: app)

        // Fresh new-photos-only (range=none) folder exposes status + open in journal, never scanOlder.
        let freshRow = app.buttons["folders.row.camera-drop-newonly"]
        XCTAssertTrue(freshRow.waitForExistence(timeout: 8))
        freshRow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["folders.detail.camera-drop-newonly"].waitForExistence(timeout: 8))
        let freshDetail = self.detailContainer("camera-drop-newonly", in: app)
        XCTAssertTrue(self.scrollToElement(app.descendants(matching: .any)["folders.detail.photos.status"], in: freshDetail))
        XCTAssertFalse(app.buttons["folders.detail.photos.scanOlder"].exists)
        XCTAssertTrue(self.scrollToElement(app.buttons["folders.detail.photos.openJournal"], in: freshDetail))
        self.tapBackToFolders(in: app)

        // Rich steady personal + originals + recognized export notice + open in journal.
        let richRow = app.buttons["folders.row.family-archive-rich"]
        let listScroll = app.scrollViews["folders.page"].exists ? app.scrollViews["folders.page"] : app
        XCTAssertTrue(self.scrollToElement(richRow, in: listScroll))
        richRow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["folders.detail.family-archive-rich"].waitForExistence(timeout: 8))
        let richDetail = self.detailContainer("family-archive-rich", in: app)
        XCTAssertTrue(self.scrollToElement(app.descendants(matching: .any)["folders.detail.photos.status"], in: richDetail))
        XCTAssertTrue(self.scrollToElement(app.descendants(matching: .any)["folders.detail.photos.exportNotice"], in: richDetail))
        XCTAssertTrue(self.scrollToElement(app.buttons["folders.detail.photos.openJournal"], in: richDetail))
    }

    @MainActor
    private func tapBackToFolders(in app: XCUIApplication) {
        let labeled = app.navigationBars.buttons["folders"]
        if labeled.waitForExistence(timeout: 4) && labeled.isHittable {
            labeled.tap()
        } else {
            let fallback = app.navigationBars.buttons.element(boundBy: 0)
            if fallback.waitForExistence(timeout: 4) {
                fallback.tap()
            }
        }
        XCTAssertTrue(app.descendants(matching: .any)["folders.page"].waitForExistence(timeout: 8))
    }
}
