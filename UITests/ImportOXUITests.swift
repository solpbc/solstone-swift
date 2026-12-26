// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

final class ImportOXUITests: XCTestCase {
    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        self.add(shot)
    }

    @MainActor
    private func platformTag(_ app: XCUIApplication) -> String {
        UITestsIsPadShapedWindow(app) ? "ipad" : "iphone"
    }

    @MainActor
    private func revealImportTile(in app: XCUIApplication) {
        let entry = app.buttons["dayHome.importEntry"]
        let surface = app.scrollViews["dayHome.surface"]
        XCTAssertTrue(surface.waitForExistence(timeout: 10))
        for _ in 0..<8 {
            if entry.exists {
                let footer = app.buttons["dayHome.openInJournal"]
                let bottom = footer.exists ? footer.frame.minY : app.frame.maxY - 34
                let nav = app.navigationBars.firstMatch
                let top = nav.exists ? nav.frame.maxY : app.frame.minY
                if entry.isHittable, entry.frame.minY >= top, entry.frame.maxY <= bottom {
                    return
                }
            }
            surface.swipeUp()
        }
    }

    /// Scrolls `element` until its whole frame sits between the navigation bar and the
    /// bottom inset. `isHittable` alone passes on a 1 pt sliver: a fling can leave a row's
    /// button under the navigation bar with only its top edge showing, and the tap then
    /// lands on that edge and opens nothing. A fling covers distance; a held drag, which
    /// carries no momentum, settles the element in the middle of the visible band.
    @MainActor
    private func scrollUntilVisible(
        _ element: XCUIElement,
        in container: XCUIElement,
        swipeUp: Bool = true,
        attempts: Int = 8
    ) {
        let app = XCUIApplication()
        for _ in 0..<attempts {
            guard element.exists else {
                if swipeUp {
                    container.swipeUp()
                } else {
                    container.swipeDown()
                }
                continue
            }
            let nav = app.navigationBars.firstMatch
            let top = nav.exists ? nav.frame.maxY : app.frame.minY
            let bottom = app.frame.maxY - 34
            let frame = element.frame
            if element.isHittable, frame.minY >= top, frame.maxY <= bottom {
                return
            }
            let shift = (top + bottom) / 2 - frame.midY
            if shift < -400 {
                container.swipeUp()
            } else if shift > 400 {
                container.swipeDown()
            } else {
                let start = container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                start.press(
                    forDuration: 0.1,
                    thenDragTo: start.withOffset(CGVector(dx: 0, dy: shift)),
                    withVelocity: .slow,
                    thenHoldForDuration: 0.3
                )
            }
        }
    }

    /// Verifies `more imports` is hidden when unpaired and when awaiting mark confirmation,
    /// while `files` remains live for offline queueing.
    @MainActor
    func testMoreImportsHiddenWhenUnpairedOrAwaitingMarkConfirmation() {
        let unpaired = XCUIApplication()
        unpaired.launchArguments += [
            "--ui-test",
            "--ui-test-no-journal",
            "--ui-test-reset-on-this-phone",
            "--ui-test-open-pane=import",
        ]
        unpaired.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        unpaired.launch()
        XCTAssertTrue(unpaired.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(unpaired.descendants(matching: .any)["shell.pane.import"].waitForExistence(timeout: 10))
        XCTAssertTrue(unpaired.buttons["import.pickFiles"].waitForExistence(timeout: 5))
        XCTAssertFalse(unpaired.buttons["import.moreImports"].exists)
        XCTAssertTrue(unpaired.staticTexts["import.recent.empty"].waitForExistence(timeout: 5))
        unpaired.terminate()

        let awaitingMark = XCUIApplication()
        awaitingMark.launchArguments += [
            "--ui-test",
            "--ui-test-awaiting-mark-confirmation",
            "--ui-test-reset-on-this-phone",
            "--ui-test-open-pane=import",
        ]
        awaitingMark.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        awaitingMark.launch()
        XCTAssertTrue(awaitingMark.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(awaitingMark.descendants(matching: .any)["shell.pane.import"].waitForExistence(timeout: 10))
        XCTAssertTrue(awaitingMark.buttons["import.pickFiles"].waitForExistence(timeout: 5))
        XCTAssertFalse(awaitingMark.buttons["import.moreImports"].exists)
    }

    /// Verifies the inline Import OX pane (waiting for your review, expired copy, on this device
    /// retryable + non-retryable attention + waiting, 24h recent receipts, unified remove confirm
    /// dialog) and captures screenshots of Home `import` tile and Import pane in the simulator's
    /// active appearance (run under both `simctl ui appearance light` and `dark`).
    @MainActor
    func testInlineImportOXFlowAndShots() {
        // 1. Review-only seed: Home tile shows orange `ready to review` with `export.zip`
        let reviewApp = XCUIApplication()
        reviewApp.launchArguments += [
            "--ui-test",
            "--ui-test-journal-mark",
            "--ui-test-seed-import-ox-review-only",
        ]
        reviewApp.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        reviewApp.launch()
        XCTAssertTrue(reviewApp.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(reviewApp.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15))
        let device = self.platformTag(reviewApp)
        self.revealImportTile(in: reviewApp)
        let tile = reviewApp.buttons["dayHome.importEntry"]
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        self.attach(reviewApp, "import-ox-home-review-\(device)")
        reviewApp.terminate()

        // 2. Full Import OX seed: Home tile (`needs attention`) + inline Import pane (all sections)
        let app = XCUIApplication()
        app.launchArguments += [
            "--ui-test",
            "--ui-test-journal-mark",
            "--ui-test-seed-import-ox",
        ]
        app.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15))
        self.revealImportTile(in: app)
        self.attach(app, "import-ox-home-attention-\(device)")

        self.tapDayHomeImportEntry(in: app)
        let importPane = app.descendants(matching: .any)["shell.pane.import"]
        XCTAssertTrue(importPane.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["import.moreImports"].waitForExistence(timeout: 5))
        let reviewHeading = app.staticTexts["import.section.waitingForReview"]
        XCTAssertTrue(reviewHeading.waitForExistence(timeout: 10))
        let openReviewBtn = app.buttons["import.review.open.00000000-0000-0000-0000-000000090001"]
        let sendAgainBtn = app.buttons["import.review.sendAgain.00000000-0000-0000-0000-000000090002"]
        self.scrollUntilVisible(openReviewBtn, in: importPane, swipeUp: true)
        XCTAssertTrue(openReviewBtn.waitForExistence(timeout: 5))
        XCTAssertTrue(sendAgainBtn.waitForExistence(timeout: 5))
        self.attach(app, "import-ox-pane-review-\(device)")

        // Scroll to reveal `on this device` + `recent`
        let retryBtn = app.buttons["import.onDevice.tryNow.00000000-0000-0000-0000-000000090004"]
        self.scrollUntilVisible(retryBtn, in: importPane, swipeUp: true)
        XCTAssertTrue(app.staticTexts["import.section.onThisDevice"].waitForExistence(timeout: 10))
        // Non-retryable `plan_failed` row must NOT show `try now`
        XCTAssertFalse(app.buttons["import.onDevice.tryNow.00000000-0000-0000-0000-000000090003"].exists)
        // Retryable `already_running` row MUST show `try now`
        XCTAssertTrue(retryBtn.waitForExistence(timeout: 5))
        self.attach(app, "import-ox-pane-ondevice-\(device)")

        let allHistoryBtn = app.buttons["import.recent.allHistory"]
        self.scrollUntilVisible(allHistoryBtn, in: importPane, swipeUp: true)
        XCTAssertTrue(app.staticTexts["import.section.recent"].waitForExistence(timeout: 10))
        XCTAssertTrue(allHistoryBtn.waitForExistence(timeout: 5))
        self.attach(app, "import-ox-pane-recent-\(device)")

        // Verify unified remove confirmation dialog works on review item
        let removeBtn = app.buttons["import.review.remove.00000000-0000-0000-0000-000000090001"]
        self.scrollUntilVisible(removeBtn, in: importPane, swipeUp: false)
        XCTAssertTrue(removeBtn.waitForExistence(timeout: 5))
        removeBtn.tap()
        let confirmBtn = app.buttons["import.remove.confirm"].firstMatch
        XCTAssertTrue(confirmBtn.waitForExistence(timeout: 5))
        confirmBtn.tap()
        XCTAssertTrue(removeBtn.waitForNonExistence(timeout: 5))

        app.terminate()
    }

    /// A shared file's own page under `on this device` while the journal holds it for review, and
    /// after that waiting copy expired. Captures both pages and the review's drop dialog.
    @MainActor
    func testSharedFilePageWhileItWaitsForReview() {
        let readyRow = "onThisPhone.row.00000000-0000-0000-0000-000000090001"
        let expiredRow = "onThisPhone.row.00000000-0000-0000-0000-000000090002"

        let app = self.launchOnThisDeviceWithImportOX()
        let device = self.platformTag(app)
        self.openItemPage(expiredRow, in: app)
        XCTAssertFalse(app.buttons["onThisPhone.review.open"].exists)
        self.attach(app, "shared-file-page-expired-\(device)")
        let sendAgain = app.buttons["onThisPhone.retry.button"]
        XCTAssertTrue(sendAgain.waitForExistence(timeout: 5))
        self.scrollUntilVisible(sendAgain, in: app.scrollViews.firstMatch)
        sendAgain.tap()
        // The page follows the item: once it is on its way again there is nothing to resend.
        XCTAssertTrue(sendAgain.waitForNonExistence(timeout: 10))
        self.attach(app, "shared-file-page-sent-again-\(device)")
        app.terminate()

        let review = self.launchOnThisDeviceWithImportOX()
        self.openItemPage(readyRow, in: review)
        let open = review.buttons["onThisPhone.review.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(open.isEnabled)
        XCTAssertFalse(review.buttons["onThisPhone.retry.button"].exists)
        self.attach(review, "shared-file-page-ready-\(device)")

        let drop = review.buttons["onThisPhone.drop.button"]
        self.scrollUntilVisible(drop, in: review.scrollViews.firstMatch)
        drop.tap()
        XCTAssertTrue(review.buttons["onThisPhone.drop.confirm"].firstMatch.waitForExistence(timeout: 5))
        self.attach(review, "shared-file-page-ready-drop-\(device)")
        review.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        XCTAssertTrue(review.buttons["onThisPhone.drop.confirm"].firstMatch.waitForNonExistence(timeout: 5))

        self.scrollUntilVisible(open, in: review.scrollViews.firstMatch, swipeUp: false)
        open.tap()
        XCTAssertTrue(review.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 10))
        review.terminate()

        // Dropped, it stays gone once the five seconds to undo are over.
        let dropped = self.launchOnThisDeviceWithImportOX()
        self.openItemPage(readyRow, in: dropped)
        self.scrollUntilVisible(dropped.buttons["onThisPhone.drop.button"], in: dropped.scrollViews.firstMatch)
        dropped.buttons["onThisPhone.drop.button"].tap()
        dropped.buttons["onThisPhone.drop.confirm"].firstMatch.tap()
        let row = dropped.descendants(matching: .any)[readyRow]
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        // The row can show for a moment while the list catches up. It must not stay.
        _ = row.waitForExistence(timeout: 8)
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        self.attach(dropped, "shared-file-list-after-drop-\(device)")
        dropped.terminate()
    }

    @MainActor
    private func launchOnThisDeviceWithImportOX() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "--ui-test",
            "--ui-test-journal-mark",
            "--ui-test-seed-import-ox",
            "--ui-test-open-pane=status",
        ]
        app.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        self.openOnThisPhoneFromStatus(in: app)
        return app
    }

    @MainActor
    private func openItemPage(_ rowID: String, in app: XCUIApplication) {
        let surface = app.descendants(matching: .any)["onThisPhone.surface"]
        let row = app.descendants(matching: .any)[rowID].firstMatch
        self.scrollUntilVisible(row, in: surface)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "row missing: \(rowID)")
        self.attach(app, "shared-file-list-\(rowID.suffix(5))-\(self.platformTag(app))")
        row.tap()
        XCTAssertTrue(app.buttons["onThisPhone.drop.button"].waitForExistence(timeout: 10), "item page missing")
    }

    /// Verifies a paused resumable large-file import renders live confirmed bytes on the Home
    /// `import` tile and Import pane, and supports cancel via confirmation dialog.
    @MainActor
    func testResumableImportProgressAndCancelFlow() {
        let app = XCUIApplication()
        app.launchArguments += [
            "--ui-test",
            "--ui-test-journal-mark",
            "--ui-test-seed-resumable-import",
        ]
        app.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15))
        let device = self.platformTag(app)
        self.revealImportTile(in: app)

        let tile = app.buttons["dayHome.importEntry"]
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        XCTAssertTrue(tile.label.contains("paused"), "Expected paused tile label, got: \(tile.label)")
        self.attach(app, "resumable-import-home-paused-\(device)")

        self.tapDayHomeImportEntry(in: app)
        let importPane = app.descendants(matching: .any)["shell.pane.import"]
        XCTAssertTrue(importPane.waitForExistence(timeout: 10))

        let itemID = "00000000-0000-0000-0000-000000091001"
        let progressText = app.staticTexts["import.onDevice.progress.\(itemID)"]
        self.scrollUntilVisible(progressText, in: importPane, swipeUp: true)
        XCTAssertTrue(progressText.waitForExistence(timeout: 10))
        XCTAssertTrue(progressText.label.contains("paused at"), "Expected paused detail, got: \(progressText.label)")
        XCTAssertTrue(progressText.label.contains("1.2 GB"), "Expected 1.2 GB confirmed offset, got: \(progressText.label)")

        let cancelBtn = app.buttons["import.onDevice.cancel.\(itemID)"]
        self.scrollUntilVisible(cancelBtn, in: importPane, swipeUp: true)
        XCTAssertTrue(cancelBtn.waitForExistence(timeout: 5))
        self.attach(app, "resumable-import-pane-paused-\(device)")

        cancelBtn.tap()
        let confirmCancelBtn = app.buttons["import.cancel.confirm"].firstMatch
        XCTAssertTrue(confirmCancelBtn.waitForExistence(timeout: 5))
        confirmCancelBtn.tap()
        XCTAssertTrue(cancelBtn.waitForNonExistence(timeout: 5))

        app.terminate()
    }
}
