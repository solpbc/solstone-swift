// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

/// Follows an owner's hands: scroll home, open a glow or its guide from there, then use the Digital
/// Crown and a swipe up. Each test starts at home, because what home was doing decides whether the
/// next screen gets the Crown.
final class WatchGestureUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }

    @MainActor
    func testCrownScrollsTheGuideOpenedFromHome() {
        let app = self.launch()
        let open = app.buttons["watchHome.glowGuideButton"]
        XCTAssertTrue(open.waitForExistence(timeout: 20))
        for _ in 0..<8 where !open.isHittable { XCUIDevice.shared.rotateDigitalCrown(delta: 0.5, velocity: .default) }
        open.tap()
        self.assertCrownMoves(app.buttons["watchGlow.guide.confirm"])
        app.buttons.matching(NSPredicate(format: "label ==[c] 'close'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["start"].waitForExistence(timeout: 6))
    }

    @MainActor
    func testCrownScrollsTheGuideOnTheFirstPull() {
        let app = self.launch(guideSeen: false)
        self.pullDown(app)
        let confirm = app.buttons["watchGlow.guide.confirm"]
        self.assertCrownMoves(confirm)
        for _ in 0..<8 where !confirm.isHittable { XCUIDevice.shared.rotateDigitalCrown(delta: 0.5, velocity: .default) }
        confirm.tap()
        let voice = app.buttons["watchGlow.voice"]
        XCTAssertTrue(voice.waitForExistence(timeout: 6), "`got it` opens the glow")
        XCTAssertFalse(voice.waitForNonExistence(timeout: 3), "and it stays open")
    }

    @MainActor
    func testCrownScrollsTheNotesAfterAPull() {
        let app = self.launch()
        self.pullDown(app)
        let voice = app.buttons["watchGlow.voice"]
        XCTAssertTrue(voice.waitForExistence(timeout: 6))
        voice.tap()
        self.assertCrownMoves(app.buttons["watchGlow.tap.returnToVoice"])
    }

    @MainActor
    func testAnUnhurriedSwipeUpClosesAVoiceGlow() {
        let app = self.launch()
        self.pullDown(app)
        XCTAssertTrue(app.buttons["watchGlow.voice"].waitForExistence(timeout: 6))
        self.assertSwipeUpReturnsHome(app)
    }

    @MainActor
    func testAnUnhurriedSwipeUpClosesTheNotes() {
        let app = self.launch()
        self.pullDown(app)
        let voice = app.buttons["watchGlow.voice"]
        XCTAssertTrue(voice.waitForExistence(timeout: 6))
        voice.tap()
        XCTAssertTrue(app.buttons["watchGlow.tap.choice.feel"].waitForExistence(timeout: 6))
        self.assertSwipeUpReturnsHome(app)
    }

    @MainActor
    private func launch(guideSeen: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--watch-glow-demo", "--watch-face-off", "--watch-glow-seed-words",
            "-watch.glow.guide.seen", guideSeen ? "YES" : "NO",
        ]
        app.launch()
        XCTAssertTrue(app.buttons["start"].waitForExistence(timeout: 20))
        return app
    }

    @MainActor
    private func pullDown(_ app: XCUIApplication) {
        self.drag(app, from: 0.25, to: 0.85, velocity: .default)
    }

    /// About a third of the face, from just inside the bottom edge, slowing down as a thumb does.
    @MainActor
    private func assertSwipeUpReturnsHome(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        self.drag(app, from: 0.94, to: 0.6, velocity: 200)
        XCTAssertTrue(
            app.buttons["start"].waitForExistence(timeout: 4), "the swipe left the glow open", file: file, line: line
        )
    }

    @MainActor
    private func drag(_ app: XCUIApplication, from: Double, to: Double, velocity: XCUIGestureVelocity) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from)).press(
            forDuration: 0.01,
            thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)),
            withVelocity: velocity,
            thenHoldForDuration: 0
        )
    }

    /// Turns the Crown toward the end of the content and waits for the element to move up.
    @MainActor
    private func assertCrownMoves(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 8), "it never opened", file: file, line: line)
        let start = element.frame.minY
        let moved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in MainActor.assumeIsolated { element.frame.minY < start - 8 } },
            object: nil
        )
        XCUIDevice.shared.rotateDigitalCrown(delta: 1, velocity: .default)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 4), .completed, "the Crown moved nothing", file: file, line: line)
    }
}
