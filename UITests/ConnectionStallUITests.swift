// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

nonisolated final class ConnectionStallUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testStalledPaneWithScreenBacklog() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-stall=stalled",
            "--ui-test-open-pane=status",
            "--ui-test-seed-screen-backlog",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let pillProbe = app.descendants(matching: .any)["dayHome.statusPill.state.stalled"]
        XCTAssertTrue(pillProbe.waitForExistence(timeout: 10))

        let leadProbe = app.descendants(matching: .any)["shell.pane.status.leadState.stalled"]
        XCTAssertTrue(leadProbe.waitForExistence(timeout: 10))

        let reason = app.descendants(matching: .any)["shell.pane.status.stall.reason"]
        let tryAgain = app.descendants(matching: .any)["shell.pane.status.stall.tryAgain"]
        let pairAgain = app.descendants(matching: .any)["shell.pane.status.stall.pairAgain"]

        self.scrollToElement(reason, in: app)
        XCTAssertTrue(reason.exists)
        self.scrollToElement(tryAgain, in: app)
        XCTAssertTrue(tryAgain.exists)
        self.scrollToElement(pairAgain, in: app)
        XCTAssertTrue(pairAgain.exists)

        XCTAssertLessThan(reason.frame.minY, tryAgain.frame.minY)
        XCTAssertLessThan(tryAgain.frame.minY, pairAgain.frame.minY)

        XCTAssertTrue(tryAgain.isEnabled)
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status.degraded"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.checkConnection"].exists)
    }

    @MainActor
    func testStalledConnectedPaneWithScreenBacklog() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-stall=stalled-connected",
            "--ui-test-open-pane=status",
            "--ui-test-seed-screen-backlog",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let pillProbe = app.descendants(matching: .any)["dayHome.statusPill.state.stalled"]
        XCTAssertTrue(pillProbe.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["dayHome.statusPill.state.syncing"].exists)

        let tryAgain = app.descendants(matching: .any)["shell.pane.status.stall.tryAgain"]
        self.scrollToElement(tryAgain, in: app)
        XCTAssertTrue(tryAgain.exists)
        XCTAssertFalse(tryAgain.isEnabled)

        let checkConnection = app.descendants(matching: .any)["shell.pane.status.checkConnection"]
        self.scrollToElement(checkConnection, in: app)
        XCTAssertTrue(checkConnection.exists)
    }

    @MainActor
    func testFreshLaunchConnectingState() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-stall=fresh",
            "--ui-test-open-pane=status",
            "--ui-test-reset-on-this-phone",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let pillProbe = app.descendants(matching: .any)["dayHome.statusPill.state.connecting"]
        XCTAssertTrue(pillProbe.waitForExistence(timeout: 10))

        let leadProbe = app.descendants(matching: .any)["shell.pane.status.leadState.connecting"]
        XCTAssertTrue(leadProbe.waitForExistence(timeout: 10))

        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.stall.reason"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.stall.tryAgain"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.stall.pairAgain"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.checkConnection"].exists)
    }

    @MainActor
    func testPhoneSheetPairAgainNavigation() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-stall=stalled",
            "--ui-test-open-pane=status",
            "--ui-test-seed-screen-backlog",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try XCTSkipIf(self.isPadShapedWindow(app), "the phone shell's presentation; iPad routes this opener to the pane root")

        let pairAgain = app.descendants(matching: .any)["shell.pane.status.stall.pairAgain"]
        self.scrollToElement(pairAgain, in: app, requireHittable: true)
        XCTAssertTrue(pairAgain.waitForExistence(timeout: 5))
        pairAgain.tap()

        let title = app.staticTexts["pairFlow.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))

        let backButton = app.navigationBars.buttons["BackButton"].exists
            ? app.navigationBars.buttons["BackButton"]
            : app.navigationBars.buttons.firstMatch
        backButton.tap()
        XCTAssertFalse(title.exists)

        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status.heading"].exists)
        self.scrollToElement(pairAgain, in: app)
        XCTAssertTrue(pairAgain.exists)
        XCTAssertFalse(app.buttons["get started"].exists)
    }

    @MainActor
    func testARefusedPairingSaysSoAndOffersPairAgain() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-stall=refused",
            "--ui-test-open-pane=status",
            "--ui-test-seed-screen-backlog",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        XCTAssertTrue(app.descendants(matching: .any)["dayHome.statusPill.state.refused"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status.leadState.refused"].waitForExistence(timeout: 10))
        let pairAgain = app.descendants(matching: .any)["shell.pane.status.pairAgain"].firstMatch
        XCTAssertTrue(pairAgain.waitForExistence(timeout: 10))
        XCTAssertTrue(pairAgain.isHittable, "the one action sits under the lead, with no scroll")
        for stallRow in ["reason", "tryAgain", "pairAgain"] {
            XCTAssertFalse(app.descendants(matching: .any)["shell.pane.status.stall.\(stallRow)"].exists)
        }

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "status-refused"
        shot.lifetime = .keepAlways
        self.add(shot)

        pairAgain.tap()
        XCTAssertTrue(app.staticTexts["pairFlow.title"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testARefusedPairingLeavesHomesControlsInReach() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-stall=refused", "--ui-test-seed-screen-backlog"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        XCTAssertTrue(app.descendants(matching: .any)["dayHome.statusPill.state.refused"].waitForExistence(timeout: 10))
        let pill = app.descendants(matching: .any)["dayHome.statusPill"].firstMatch
        XCTAssertTrue(pill.isHittable)
        let menu = app.descendants(matching: .any)["dayHome.yourSolstoneEntry"].firstMatch
        XCTAssertTrue(menu.isHittable)

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "home-refused"
        shot.lifetime = .keepAlways
        self.add(shot)

        pill.tap()
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.status.pairAgain"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testTheJournalViewOffersPairAgainToARefusedDevice() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test", "--ui-test-stall=refused", "--ui-test-open-pane=journal"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let pairAgain = app.buttons["journal.pairAgain"]
        XCTAssertTrue(pairAgain.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["shell.pane.journal.waiting"].exists)

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "journal-refused"
        shot.lifetime = .keepAlways
        self.add(shot)

        pairAgain.tap()
        XCTAssertTrue(app.staticTexts["pairFlow.title"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testPersistenceAcrossRelaunch() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-no-journal",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        app.terminate()

        app.launchArguments = [
            "--ui-test",
            "--ui-test-stall=stalled",
            "--ui-test-seed-screen-backlog",
        ]
        app.launch()
        XCTAssertTrue(
            app.descendants(matching: .any)["dayHome.statusPill.state.stalled"].waitForExistence(timeout: 5)
        )
    }

    @MainActor
    func testStalledLargeBacklogConcatenatesCountOnce() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test",
            "--ui-test-stall=stalled",
            "--ui-test-seed-large-backlog",
            "--ui-test-seed-large-backlog-count=42",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let pillButton = app.buttons["dayHome.statusPill"]
        XCTAssertTrue(pillButton.waitForExistence(timeout: 10))

        // The stalled pill renders before the seeded backlog's count reaches it, reading
        // "not connected" until then. Wait for the count before counting it.
        let showsCount = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "42", "42"),
            object: pillButton
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [showsCount], timeout: 10),
            .completed,
            "The stalled pill never showed the waiting count: '\(pillButton.label)' / '\(String(describing: pillButton.value))'"
        )

        let labelString: String = {
            if let str = pillButton.label as String? { return str }
            return ""
        }()
        let valueString: String = {
            if let str = pillButton.value as? String { return str }
            if let num = pillButton.value as? NSNumber { return num.stringValue }
            return ""
        }()
        let combined = labelString + " " + valueString
        let count = combined.components(separatedBy: "42").count - 1
        XCTAssertEqual(count, 1, "Expected '42' to appear exactly once in combined label and value: '\(combined)'")
    }

    @MainActor
    func scrollToElement(_ element: XCUIElement, in app: XCUIApplication, requireHittable: Bool = false) {
        func isReady() -> Bool {
            guard requireHittable else { return true }
            // `isHittable` records a failure, rather than answering false, for an element with
            // no point on screen. Ask it only once the element's frame is in the window.
            guard let frame = try? element.snapshot().frame else { return false }
            let windowFrame = app.windows.firstMatch.frame
            let center = CGPoint(x: frame.midX, y: frame.midY)
            guard windowFrame.insetBy(dx: 0, dy: 16).contains(center) else { return false }
            return element.isHittable
        }
        if element.waitForExistence(timeout: 2) {
            if requireHittable {
                self.waitForFrameToSettle(element)
            }
            if isReady() {
                return
            }
        }
        let scrollContainer = app.collectionViews.firstMatch.exists
            ? app.collectionViews.firstMatch
            : app.scrollViews.firstMatch
        XCTAssertTrue(scrollContainer.waitForExistence(timeout: 10))
        let start = scrollContainer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        let end = scrollContainer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        for _ in 1...10 {
            start.press(forDuration: 0.05, thenDragTo: end)
            if element.waitForExistence(timeout: 1), isReady() {
                return
            }
        }
    }

    /// Waits for whatever carries `element` to stop moving. A sheet that is still presenting
    /// already lists its rows, before they have a point on screen. Settled means two samples
    /// in a row share one non-empty frame, or the element has left the tree.
    @MainActor
    func waitForFrameToSettle(_ element: XCUIElement, timeout: TimeInterval = 10) {
        let sampler = FrameSampler()
        let settled = NSPredicate { _, _ in
            MainActor.assumeIsolated {
                guard let frame = try? element.snapshot().frame else { return true }
                defer { sampler.last = frame }
                return !frame.isEmpty && frame == sampler.last
            }
        }
        let expectation = XCTNSPredicateExpectation(predicate: settled, object: nil)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: timeout),
            .completed,
            "\(element) never settled; last frame \(String(describing: sampler.last))"
        )
    }
}

@MainActor
private final class FrameSampler {
    var last: CGRect?
}
