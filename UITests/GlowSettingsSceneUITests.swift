// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

nonisolated final class GlowSettingsSceneUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        self.add(shot)
    }

    @MainActor
    private func waitForSelection(
        selected: XCUIElement,
        unselected: XCUIElement,
        context: String,
        timeout: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if selected.isSelected && !unselected.isSelected { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(selected.isSelected, "expected \(selected.identifier) selected after \(context)", file: file, line: line)
        XCTAssertFalse(unselected.isSelected, "expected \(unselected.identifier) unselected after \(context)", file: file, line: line)
    }

    @MainActor
    private func openGlowSettings(in app: XCUIApplication, waitForPreviews: Bool = true) {
        let row = app.descendants(matching: .any)["shell.shelf.glow"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "glow row missing in settings")
        row.tap()
        let stars = app.buttons["glow.settings.scene.stars"]
        let garden = app.buttons["glow.settings.scene.garden"]
        XCTAssertTrue(stars.waitForExistence(timeout: 10), "stars scene button missing")
        XCTAssertTrue(garden.waitForExistence(timeout: 10), "garden scene button missing")
        XCTAssertGreaterThan(stars.frame.height, 100, "stars card should include the rendered preview")
        XCTAssertGreaterThan(garden.frame.height, 100, "garden card should include the rendered preview")
        if waitForPreviews {
            let ready = app.descendants(matching: .any)["glow.settings.previewsReady"]
            XCTAssertTrue(ready.waitForExistence(timeout: 20), "glow preview canvases never reported visible")
        }
    }

    @MainActor
    private func popGlowSettings(in app: XCUIApplication) {
        if self.isPadShapedWindow(app) {
            let back = app.navigationBars.buttons["BackButton"]
            XCTAssertTrue(back.waitForExistence(timeout: 10), "iPad back button missing")
            back.tap()
        } else {
            let back = app.descendants(matching: .any)["shell.pane.shelf"].navigationBars.buttons.firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 10), "shelf back button missing")
            back.tap()
        }
    }

    @MainActor
    func testTappingAnywhereOnSceneCardSwitchesAndPersists() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-glow", "--ui-test-open-pane=shelf"]
        app.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))

        let platform = self.isPadShapedWindow(app) ? "ipad" : "iphone"
        self.openGlowSettings(in: app)

        let stars = app.buttons["glow.settings.scene.stars"]
        let garden = app.buttons["glow.settings.scene.garden"]
        self.waitForSelection(selected: stars, unselected: garden, context: "initial load")
        self.attach(app, "glow-settings-\(platform)-01-stars")

        let taps: [(XCUIElement, XCUIElement, CGVector, String)] = [
            (garden, stars, CGVector(dx: 0.5, dy: 0.35), "garden preview center"),
            (stars, garden, CGVector(dx: 0.2, dy: 0.25), "stars preview upper-left"),
            (garden, stars, CGVector(dx: 0.8, dy: 0.65), "garden preview lower-right"),
            (stars, garden, CGVector(dx: 0.15, dy: 0.88), "stars label left margin"),
            (garden, stars, CGVector(dx: 0.85, dy: 0.88), "garden label right margin"),
            (stars, garden, CGVector(dx: 0.5, dy: 0.88), "stars label center"),
        ]
        for (target, other, offset, label) in taps {
            target.coordinate(withNormalizedOffset: offset).tap()
            self.waitForSelection(selected: target, unselected: other, context: label)
        }

        // Four rapid alternating short presses on the preview center.
        let quickSequence: [(XCUIElement, XCUIElement, String)] = [
            (garden, stars, "quick tap 1 -> garden"),
            (stars, garden, "quick tap 2 -> stars"),
            (garden, stars, "quick tap 3 -> garden"),
            (stars, garden, "quick tap 4 -> stars"),
        ]
        for (target, other, label) in quickSequence {
            target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(forDuration: 0.01)
            self.waitForSelection(selected: target, unselected: other, context: label)
        }

        // Double-tapping the preview selects garden and leaves it selected (non-default for persistence).
        garden.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).doubleTap()
        self.waitForSelection(selected: garden, unselected: stars, context: "double tap garden preview")
        self.attach(app, "glow-settings-\(platform)-02-garden")

        // Pop back and reopen to confirm the non-default garden choice persisted.
        self.popGlowSettings(in: app)
        self.openGlowSettings(in: app, waitForPreviews: false)
        self.waitForSelection(
            selected: app.buttons["glow.settings.scene.garden"],
            unselected: app.buttons["glow.settings.scene.stars"],
            context: "reopening glow settings"
        )
    }
}
