// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

/// Captures simulator screenshots of folder photo-selection states (legacy vs `folder_photos`,
/// setup, future-only, fresh new-photos-only, scanning, post-scan review, choose, and rich steady)
/// for visual design review on iPhone and iPad.
final class FolderPhotosShotTests: XCTestCase {
    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }

    @MainActor
    private func launch(_ state: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-folders-state", state]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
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
    private func openFoldersList(in app: XCUIApplication) {
        let tile = app.buttons["dayHome.tile.folders"]
        XCTAssertTrue(tile.waitForExistence(timeout: 12), "folders tile missing")
        for _ in 0..<4 where !tile.isHittable {
            app.swipeUp()
        }
        tile.tap()
        XCTAssertTrue(app.descendants(matching: .any)["folders.page"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func scrollTo(_ element: XCUIElement, in container: XCUIElement, maxSwipes: Int = 20) {
        for _ in 0..<maxSwipes where !(element.exists && element.isHittable) {
            container.swipeUp()
        }
    }

    @MainActor
    private func openRow(_ id: String, in app: XCUIApplication) -> XCUIElement {
        let row = app.buttons["folders.row.\(id)"]
        let list = app.scrollViews["folders.page"].exists ? app.scrollViews["folders.page"] : app
        self.scrollTo(row, in: list, maxSwipes: 5)
        XCTAssertTrue(row.waitForExistence(timeout: 8), "row \(id) missing")
        row.tap()
        let detail = app.scrollViews["folders.detail.\(id)"]
        XCTAssertTrue(app.descendants(matching: .any)["folders.detail.\(id)"].waitForExistence(timeout: 10))
        return detail.exists ? detail : app
    }

    @MainActor
    private func navigateBack(in app: XCUIApplication) {
        let labeled = app.navigationBars.buttons["folders"]
        if labeled.waitForExistence(timeout: 4) && labeled.isHittable {
            labeled.tap()
        } else {
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.waitForExistence(timeout: 5) {
                back.tap()
            }
        }
        XCTAssertTrue(app.descendants(matching: .any)["folders.page"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testCaptureFolderPhotosLegacyAndSetupShots() {
        let legacy = self.launch("photos-legacy")
        self.openFoldersList(in: legacy)
        let legacyDetail = self.openRow("field-notes-legacy", in: legacy)
        self.scrollTo(legacy.switches["folders.detail.kind.photos"], in: legacyDetail)
        self.attach(legacy, "fp-01-legacy-no-capability")

        let setup = self.launch("photos-setup")
        self.openFoldersList(in: setup)
        let setupDetail = self.openRow("trip-photos-setup", in: setup)
        self.scrollTo(setup.switches["folders.detail.photos.keepOriginals"], in: setupDetail)
        self.attach(setup, "fp-02-new-setup")
    }

    @MainActor
    func testCaptureFolderPhotosSteadyAndReviewShots() {
        let app = self.launch("photos-states")
        self.openFoldersList(in: app)

        var detail = self.openRow("project-files-off", in: app)
        self.scrollTo(app.switches["folders.detail.photos.optIn"], in: detail)
        self.attach(app, "fp-03-existing-opt-in-off")
        self.navigateBack(in: app)

        detail = self.openRow("studio-docs-future", in: app)
        self.scrollTo(app.buttons["folders.detail.photos.openJournal"], in: detail)
        self.attach(app, "fp-04-existing-future-only")
        self.navigateBack(in: app)

        detail = self.openRow("camera-drop-newonly", in: app)
        self.scrollTo(app.buttons["folders.detail.photos.openJournal"], in: detail)
        self.attach(app, "fp-05-fresh-range-none")
        self.navigateBack(in: app)

        detail = self.openRow("studio-docs-scanning", in: app)
        self.scrollTo(app.descendants(matching: .any)["folders.detail.photos.status"], in: detail)
        self.attach(app, "fp-06-scanning-older")
        self.navigateBack(in: app)

        detail = self.openRow("studio-docs-scanned", in: app)
        self.scrollTo(app.buttons["folders.detail.photos.openJournal"], in: detail)
        self.attach(app, "fp-07-older-scanned-review")
        self.navigateBack(in: app)

        detail = self.openRow("trip-photos-choose", in: app)
        self.scrollTo(app.buttons["folders.detail.photos.openJournal"], in: detail)
        self.attach(app, "fp-08-choose-initial")
        self.navigateBack(in: app)

        detail = self.openRow("family-archive-rich", in: app)
        self.scrollTo(app.buttons["folders.detail.photos.openJournal"], in: detail)
        self.attach(app, "fp-09-steady-rich-personal-originals")
    }
}
