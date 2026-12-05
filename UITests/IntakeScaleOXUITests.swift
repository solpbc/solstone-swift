// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import XCTest

/// End-to-end UI tests and simulator screenshot captures for Active-Only Home,
/// collapsible `running quietly`, fault promotion, live `import` tap precedence,
/// and Universal Searchable `+ add more` on iPhone and iPad.
final class IntakeScaleOXUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        self.continueAfterFailure = false
    }

    @MainActor
    private func platformTag(_ app: XCUIApplication) -> String {
        UITestsIsPadShapedWindow(app) ? "ipad" : "iphone"
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        self.add(shot)
    }

    @MainActor
    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test"] + extra
        app.launchEnvironment["UIPreferredContentSizeCategoryName"] = "UICTContentSizeCategoryL"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["dayHome.surface"].waitForExistence(timeout: 15))
        return app
    }

    @MainActor
    private func scrollToElement(
        _ element: XCUIElement,
        in container: XCUIElement,
        maxSwipes: Int = 10
    ) {
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable {
                return
            }
            container.swipeUp()
        }
    }

    @MainActor
    func testFreshZeroActiveDeckAndQuietFoldWithFaultPromotion() {
        // 1. Fresh 0-active install: audio, screen, import, + add more only; no quiet fold.
        let fresh = self.launch([
            "--ui-test-journal-mark",
            "--ui-test-reset-on-this-phone",
            "--ui-test-active-sources=none",
        ])
        let device = self.platformTag(fresh)
        XCTAssertTrue(fresh.buttons["dayHome.tile.audio"].waitForExistence(timeout: 10))
        XCTAssertTrue(fresh.buttons["dayHome.tile.screencast"].waitForExistence(timeout: 5))
        XCTAssertTrue(fresh.buttons["dayHome.importEntry"].waitForExistence(timeout: 5))
        XCTAssertTrue(fresh.buttons["dayHome.sourcesEntry"].waitForExistence(timeout: 5))
        XCTAssertFalse(fresh.buttons["dayHome.tile.location"].exists)
        XCTAssertFalse(fresh.buttons["dayHome.quietFold.toggle"].exists)
        self.attach(fresh, "p3a-home-fresh-\(device)")
        fresh.terminate()

        // 2. Small active deck (<= 4 active): location + calendar stay unfolded on Home.
        let small = self.launch([
            "--ui-test-journal-mark",
            "--ui-test-reset-on-this-phone",
            "--ui-test-active-sources=location,calendar",
        ])
        XCTAssertTrue(small.buttons["dayHome.tile.location"].waitForExistence(timeout: 10))
        XCTAssertTrue(small.buttons["dayHome.tile.calendar"].waitForExistence(timeout: 5))
        XCTAssertFalse(small.buttons["dayHome.quietFold.toggle"].exists)
        self.attach(small, "p3a-home-small-\(device)")
        small.terminate()

        // 3. Quiet fold (> 2 healthy background feeders) + automatic fault promotion (folders).
        let folded = self.launch([
            "--ui-test-journal-mark",
            "--ui-test-reset-on-this-phone",
            "--ui-test-intake-sample",
            "--ui-test-active-sources=location,calendar,obsidian,folders:attention",
        ])
        XCTAssertTrue(folded.buttons["dayHome.tile.folders"].waitForExistence(timeout: 10))
        XCTAssertFalse(folded.buttons["dayHome.tile.location"].exists)
        let foldToggle = folded.buttons["dayHome.quietFold.toggle"]
        let deckSurface = folded.scrollViews["dayHome.surface"]
        self.scrollToElement(foldToggle, in: deckSurface)
        XCTAssertTrue(foldToggle.waitForExistence(timeout: 10))
        self.attach(folded, "p3a-home-fold-collapsed-\(device)")

        foldToggle.tap()
        let locationRow = folded.buttons["dayHome.quietFold.row.location"]
        self.scrollToElement(locationRow, in: deckSurface)
        XCTAssertTrue(locationRow.waitForExistence(timeout: 10))
        XCTAssertTrue(folded.buttons["dayHome.quietFold.row.calendar"].exists)
        XCTAssertTrue(folded.buttons["dayHome.quietFold.row.obsidian"].exists)
        self.attach(folded, "p3a-home-fold-expanded-\(device)")

        locationRow.tap()
        XCTAssertTrue(folded.navigationBars["location"].waitForExistence(timeout: 10))
        folded.terminate()
    }

    @MainActor
    func testLiveImportTileTapPrecedenceAndCatalogReviews() {
        // 1. Single remote staged review with zero local faults/uploads -> 1-hop jump to journal.
        let single = self.launch([
            "--ui-test-journal-mark",
            "--ui-test-reset-on-this-phone",
            "--ui-test-sources-catalog=single-review",
        ])
        let device = self.platformTag(single)
        let importTile = single.buttons["dayHome.importEntry"]
        XCTAssertTrue(importTile.waitForExistence(timeout: 10))
        self.attach(single, "p3a-home-single-review-\(device)")
        importTile.tap()
        XCTAssertTrue(single.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 10))
        single.terminate()

        // 2. Two remote staged reviews -> opens ImportView with catalog review rows at top.
        let two = self.launch([
            "--ui-test-journal-mark",
            "--ui-test-reset-on-this-phone",
            "--ui-test-sources-catalog=two-reviews",
        ])
        let twoTile = two.buttons["dayHome.importEntry"]
        XCTAssertTrue(twoTile.waitForExistence(timeout: 10))
        twoTile.tap()
        XCTAssertTrue(two.descendants(matching: .any)["shell.pane.import"].waitForExistence(timeout: 10))
        XCTAssertTrue(two.staticTexts["import.section.waitingForReview"].waitForExistence(timeout: 10))
        XCTAssertTrue(two.buttons["import.catalogReview.open.20261204_140500"].waitForExistence(timeout: 5))
        XCTAssertTrue(two.buttons["import.catalogReview.open.20261204_150000"].waitForExistence(timeout: 5))
        self.attach(two, "p3a-import-two-reviews-\(device)")
        two.terminate()
    }

    @MainActor
    func testUniversalAddMoreSearchSelfCIDExclusionAndOneHopJournalHandoff() {
        let app = self.launch([
            "--ui-test-journal-mark",
            "--ui-test-reset-on-this-phone",
            "--ui-test-sources-catalog=populated",
        ])
        let device = self.platformTag(app)
        let isPad = UITestsIsPadShapedWindow(app)

        app.buttons["dayHome.sourcesEntry"].tap()
        let pane = app.descendants(matching: .any)["shell.pane.addMore"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["addMore.search"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["addMore.section.local"].waitForExistence(timeout: 5))
        self.attach(app, "p3a-addmore-top-\(device)")

        // Scroll to verify Section 2 (syncs), Section 3 (importers), Section 4 (other devices, self_cid excluded).
        let emailSync = app.buttons["addMore.sync.email"]
        self.scrollToElement(emailSync, in: pane)
        XCTAssertTrue(emailSync.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["addMore.sync.granola"].exists)
        self.attach(app, "p3a-addmore-syncs-\(device)")

        let browseAll = app.buttons["addMore.import.browseAll"]
        self.scrollToElement(browseAll, in: pane)
        XCTAssertTrue(browseAll.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["addMore.importer.day_one"].exists)

        let terminalOther = app.descendants(matching: .any)["addMore.otherDevice.terminal"]
        self.scrollToElement(terminalOther, in: pane)
        XCTAssertTrue(terminalOther.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["addMore.otherDevice.browsers"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["addMore.otherDevice.camera"].exists)
        // `audio` is only active on self_cid and available on this device -> must NOT appear in Section 4.
        XCTAssertFalse(app.descendants(matching: .any)["addMore.otherDevice.audio"].exists)
        // `watch` is available on iPhone (excluded from Section 4), unavailable on iPad (included on iPad).
        if isPad {
            XCTAssertTrue(app.descendants(matching: .any)["addMore.otherDevice.watch"].exists)
        } else {
            XCTAssertFalse(app.descendants(matching: .any)["addMore.otherDevice.watch"].exists)
        }
        // `obsidian` is active on MacBook Pro (never "this iphone").
        let obsidianOther = app.descendants(matching: .any)["addMore.otherDevice.obsidian"]
        self.scrollToElement(obsidianOther, in: pane)
        XCTAssertTrue(obsidianOther.waitForExistence(timeout: 5))
        XCTAssertFalse(obsidianOther.label.localizedCaseInsensitiveContains("this iphone"))
        self.attach(app, "p3a-addmore-otherdevices-\(device)")

        // Scroll back to top and search across synonyms & families: "wordpress" -> old blogs.
        for _ in 0..<8 {
            if app.textFields["addMore.search"].isHittable { break }
            pane.swipeDown()
        }
        let searchField = app.textFields["addMore.search"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))
        searchField.tap()
        searchField.typeText("wordpress")
        let oldBlogs = app.buttons["addMore.importer.old_blogs"]
        XCTAssertTrue(oldBlogs.waitForExistence(timeout: 5))
        self.attach(app, "p3a-addmore-search-wordpress-\(device)")

        // 1-hop handoff from AddMoreView into InAppJournalView (verifies showingSources sheet dismissal on iPhone!).
        oldBlogs.tap()
        XCTAssertTrue(app.descendants(matching: .any)["shell.pane.journal"].waitForExistence(timeout: 10))
        self.attach(app, "p3a-addmore-onehop-journal-\(device)")
        app.terminate()
    }

    @MainActor
    func testUniversalAddMoreOlderJournalAndUnpairedFallbacks() {
        // 1. 404 older journal fallback keeps local Section 1 + choose files instant and shows fallback links.
        let unsupported = self.launch([
            "--ui-test-journal-mark",
            "--ui-test-reset-on-this-phone",
            "--ui-test-sources-catalog=unsupported",
        ])
        let device = self.platformTag(unsupported)
        unsupported.buttons["dayHome.sourcesEntry"].tap()
        let pane = unsupported.descendants(matching: .any)["shell.pane.addMore"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        XCTAssertTrue(unsupported.buttons["source.row.audio"].waitForExistence(timeout: 5))
        let fallback = unsupported.descendants(matching: .any)["addMore.fallback.unsupported"]
        self.scrollToElement(fallback, in: pane)
        XCTAssertTrue(fallback.waitForExistence(timeout: 5))
        XCTAssertTrue(unsupported.buttons["addMore.fallback.openSources"].exists)
        XCTAssertTrue(unsupported.buttons["addMore.fallback.openImports"].exists)
        self.attach(unsupported, "p3a-addmore-fallback-404-\(device)")
        unsupported.terminate()

        // 2. Unpaired fallback keeps local Section 1 + choose files instant and shows connect button.
        let unpaired = self.launch(["--ui-test-no-journal", "--ui-test-reset-on-this-phone"])
        unpaired.buttons["dayHome.sourcesEntry"].tap()
        let unpairedPane = unpaired.descendants(matching: .any)["shell.pane.addMore"]
        XCTAssertTrue(unpairedPane.waitForExistence(timeout: 10))
        XCTAssertTrue(unpaired.buttons["source.row.audio"].waitForExistence(timeout: 5))
        let unpairedFallback = unpaired.descendants(matching: .any)["addMore.fallback.unpaired"]
        self.scrollToElement(unpairedFallback, in: unpairedPane)
        XCTAssertTrue(unpairedFallback.waitForExistence(timeout: 5))
        XCTAssertTrue(unpaired.buttons["addMore.fallback.connectJournal"].exists)
        unpaired.terminate()
    }
}
