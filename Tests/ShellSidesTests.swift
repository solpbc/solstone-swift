// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SwiftUI
import XCTest

/// How a window is shared between Home and the journal, at the sizes real windows have.
@MainActor
final class ShellSidesTests: XCTestCase {
    private func plan(
        _ width: CGFloat, _ height: CGFloat, crease: CGRect? = nil, size: DynamicTypeSize = .large
    ) -> ShellSides? {
        ShellSides.plan(
            window: ShellWindow(size: CGSize(width: width, height: height), crease: crease), dynamicTypeSize: size
        )
    }

    func testTwoSidesNeedAWindowWideAndTallEnough() {
        XCTAssertNil(self.plan(659, 900))
        XCTAssertNotNil(self.plan(660, 900))
        XCTAssertNil(self.plan(900, 479))
        XCTAssertNotNil(self.plan(900, 480))
        XCTAssertNil(self.plan(0, 0), "a window not measured yet")
    }

    func testEveryPhoneHasOneSideUprightAndOnItsSide() {
        for (width, height) in [(320, 568), (375, 667), (393, 852), (402, 874), (440, 956), (466, 678)] as [(CGFloat, CGFloat)] {
            XCTAssertNil(self.plan(width, height), "\(width) × \(height)")
            XCTAssertNil(self.plan(height, width), "\(height) × \(width)")
        }
    }

    func testHomeGrowsWithTheWindowBetweenItsLimits() {
        for (width, height, home) in [
            (660, 900, 320), (756, 1158, 320), (757, 900, 321), (820, 1180, 384), (840, 900, 404),
            (1032, 1376, 404), (1158, 756, 404), (1180, 820, 404), (1376, 1032, 404),
        ] as [(CGFloat, CGFloat, CGFloat)] {
            XCTAssertEqual(
                self.plan(width, height), ShellSides(home: home, gap: 0, right: width - home), "\(width) × \(height)"
            )
        }
    }

    func testTheSidesMeetOnACreaseFromTopToBottom() {
        XCTAssertEqual(
            self.plan(951, 669, crease: CGRect(x: 475.5, y: 0, width: 0, height: 669)),
            ShellSides(home: 475.5, gap: 0, right: 475.5)
        )
        XCTAssertEqual(
            self.plan(951, 669, crease: CGRect(x: 465.5, y: 0, width: 20, height: 669)),
            ShellSides(home: 465.5, gap: 20, right: 465.5),
            "half open, nothing is drawn on the crease"
        )
    }

    func testACreaseFromSideToSideMovesNothing() {
        XCTAssertEqual(
            self.plan(669, 951, crease: CGRect(x: 0, y: 465, width: 669, height: 20)), self.plan(669, 951)
        )
    }

    func testTheShapeHoldsWhileTheAppIsInTheBackground() {
        let wide = ShellWindow(size: CGSize(width: 1180, height: 820)), narrow = ShellWindow(size: CGSize(width: 390, height: 820))
        let two = ShellSides.plan(window: wide, dynamicTypeSize: .large)
        XCTAssertNotNil(two)
        func settled(_ last: ShellSides?, _ window: ShellWindow, _ phase: ScenePhase) -> ShellSides? {
            ShellSides.settled(from: last, window: window, dynamicTypeSize: .large, scenePhase: phase)
        }
        XCTAssertEqual(settled(two, narrow, .background), two)
        XCTAssertNil(settled(nil, wide, .background))
        for phase in [ScenePhase.inactive, .active] {
            XCTAssertNil(settled(two, narrow, phase))
            XCTAssertEqual(settled(nil, wide, phase), two)
        }
        XCTAssertEqual(settled(two, ShellWindow(), .active), two, "nothing has been laid out yet")
    }

    /// The journal keeps 340 of it, and Home never takes more than 404.
    func testHomeGrowsForLargerTextUntilTwoTilesFit() {
        for (width, height, size, home) in [
            (744, 1133, .large, 320), (744, 1133, .xLarge, 348), (744, 1133, .xxLarge, 380), (756, 1158, .xLarge, 348),
            (688, 900, .xLarge, 348), (720, 900, .xxLarge, 380), (820, 1180, .xLarge, 384), (1376, 1032, .xxLarge, 404),
        ] as [(CGFloat, CGFloat, DynamicTypeSize, CGFloat)] {
            XCTAssertEqual(
                self.plan(width, height, size: size), ShellSides(home: home, gap: 0, right: width - home), "\(width) at \(size)"
            )
        }
        XCTAssertNil(self.plan(687, 900, size: .xLarge), "the journal would get 339")
        XCTAssertNil(self.plan(719, 900, size: .xxLarge))
        XCTAssertNil(self.plan(744, 1133, size: .xxxLarge), "two tiles need 412")
    }

    func testHomeNeverGrowsPastACrease() {
        let crease = CGRect(x: 360, y: 0, width: 0, height: 700)
        XCTAssertEqual(self.plan(720, 700, crease: crease, size: .xLarge)?.home, 360)
        XCTAssertNil(self.plan(720, 700, crease: crease, size: .xxLarge))
        XCTAssertEqual(
            self.plan(951, 669, crease: CGRect(x: 475.5, y: 0, width: 0, height: 669), size: .xxxLarge)?.home, 475.5
        )
    }

    /// The tiles are laid out by the same numbers, so Home is never given two sides and one column.
    func testTwoSidesAlwaysHoldTwoTiles() {
        for size in DynamicTypeSize.allCases {
            for width in stride(from: CGFloat(660), through: 1400, by: 1) {
                guard let sides = self.plan(width, 900, size: size) else { continue }
                let layout = deckLayout(columnWidth: sides.home, dynamicTypeSize: size, besideJournal: true)
                XCTAssertEqual(layout.columnCount, 2, "\(width) at \(size)")
                XCTAssertGreaterThanOrEqual(sides.right, ShellSides.journalMinimum)
            }
        }
    }

    /// One side as soon as Home can't hold two tiles across, and never two again above that.
    func testLargeTextGoesToOneSideWhereTwoTilesNoLongerFit() {
        let sizes = DynamicTypeSize.allCases
        for (width, height) in [(756, 1158), (820, 1180), (1376, 1032)] as [(CGFloat, CGFloat)] {
            let shared = sizes.map { self.plan(width, height, size: $0) != nil }
            XCTAssertTrue(shared[sizes.firstIndex(of: .large)!])
            XCTAssertEqual(shared, shared.sorted { $0 && !$1 }, "\(width)")
            XCTAssertFalse(shared.last!)
        }
        for (width, height) in [(744, 1133), (1376, 1032)] as [(CGFloat, CGFloat)] {
            XCTAssertNotNil(self.plan(width, height, size: .xxLarge), "\(width)")
            XCTAssertNil(self.plan(width, height, size: .xxxLarge), "\(width)")
        }
    }

    func testTheRightSideAloneComesUpAsItDoesOnAPhone() {
        func right(rested: Bool = true, top: Bool, root: ShellDestination, pushed: Bool = false, busy: Bool = false) -> OneSideAlone {
            OneSideAlone.right(journalRested: rested, hasTop: top, root: root, hasPushedPages: pushed, isBusy: busy)
        }
        XCTAssertEqual(right(top: false, root: .status), .journal)
        XCTAssertEqual(right(top: false, root: .status, busy: true), .home)
        XCTAssertEqual(right(top: true, root: .status), .status)
        XCTAssertEqual(right(top: true, root: .status, pushed: true), .page)
        XCTAssertEqual(right(top: true, root: .status, busy: true), .page)
        XCTAssertEqual(right(top: true, root: .source(.audio)), .page)
        XCTAssertEqual(right(rested: false, top: false, root: .status), .status)
        XCTAssertEqual(right(rested: false, top: false, root: .journalSetup), .page)
    }
}

/// What is open, and which side stays, while Home and the journal are side by side.
@MainActor
final class ShellTwoSidesTests: XCTestCase {
    private func paired() -> ShellNavModel {
        let nav = ShellNavModel()
        nav.arrange(twoSides: true, isPaired: true)
        return nav
    }

    func testNothingIsOnTopOfTheJournalAtRest() {
        let nav = self.paired()
        XCTAssertTrue(nav.journalRests)
        XCTAssertFalse(nav.hasTop)
        XCTAssertNil(nav.topRoot(isPaired: true))
        XCTAssertFalse(nav.takeJournalFocus(), "at rest it leaves the focus where it is")
    }

    func testWithNoJournalTheRightSideShowsWhatItAlwaysDid() {
        let nav = ShellNavModel()
        nav.arrange(twoSides: true, isPaired: false)
        XCTAssertFalse(nav.journalRests)
        XCTAssertEqual(nav.topRoot(isPaired: false), .journalSetup)
    }

    /// One side alone shows the page that rested on the right as if it had been opened.
    func testThePageThatRestedWithNoJournalRestsAgain() {
        let nav = ShellNavModel()
        nav.arrange(twoSides: true, isPaired: false)
        nav.arrange(twoSides: false, isPaired: false)
        nav.selectFromDeck(.journalSetup)
        nav.paneStack = [.pairFlow]
        nav.arrange(twoSides: true, isPaired: false)
        nav.restAgain(on: .journalSetup)
        XCTAssertNil(nav.paneRoot, "it rests under itself")
        XCTAssertEqual(nav.paneStack, [.pairFlow])

        nav.selectFromDeck(.source(.audio))
        nav.restAgain(on: .journalSetup)
        XCTAssertEqual(nav.paneRoot, .source(.audio))

        let paired = self.paired()
        paired.selectFromDeck(.status)
        paired.restAgain(on: .status)
        XCTAssertEqual(paired.paneRoot, .status, "the journal rests there, and status is on top of it")
    }

    func testAChoiceOnHomeReplacesWhatIsOnTop() {
        let nav = self.paired()
        nav.selectFromDeck(.status)
        nav.paneStack = [.onThisDevice]
        nav.selectFromDeck(.source(.audio))
        XCTAssertEqual(nav.topRoot(isPaired: true), .source(.audio))
        XCTAssertTrue(nav.paneStack.isEmpty)
        nav.closeTop()
        XCTAssertNil(nav.topRoot(isPaired: true))
    }

    /// The menu, the settings page and a tile all ask for the journal by its destination.
    func testAskingForTheJournalTakesAwayWhatIsOnTop() {
        let ways: [(ShellNavModel) -> Void] = [
            { $0.selectFromDeck(.journal) }, { $0.paneStack.append(.journal) }, { $0.goToJournal() },
        ]
        for ask in ways {
            let nav = self.paired()
            nav.selectFromDeck(.status)
            nav.paneStack = [.onThisDevice]
            ask(nav)
            XCTAssertFalse(nav.hasTop)
            XCTAssertEqual(nav.lastTouched, .right)
            XCTAssertTrue(nav.takeJournalFocus())
            XCTAssertFalse(nav.takeJournalFocus(), "once for each visit")
        }
    }

    func testAJournalOpenedWithOneSideRestsWhenThereIsRoom() {
        let nav = ShellNavModel()
        nav.arrange(twoSides: false, isPaired: true)
        nav.selectFromDeck(.journal)
        nav.arrange(twoSides: true, isPaired: true)
        XCTAssertFalse(nav.hasTop)
    }

    func testARecordATileOpenedKeepsTheTileUnderIt() {
        let nav = self.paired()
        nav.selectFromDeck(.webTile("one"))
        nav.paneStack.append(.journalRecord("/app/people/ada"))
        XCTAssertEqual(nav.topRoot(isPaired: true), .webTile("one"))
        XCTAssertEqual(nav.paneStack, [.journalRecord("/app/people/ada")])
    }

    /// Pairing is done before the owner has been asked whether the mark is theirs.
    func testPairingStaysOnTopUntilItsMarkIsConfirmed() {
        let nav = ShellNavModel()
        nav.arrange(twoSides: true, isPaired: false)
        nav.selectFromDeck(.journalSetup)
        nav.paneStack = [.pairFlow]
        nav.arrange(twoSides: true, isPaired: true)
        nav.retirePairFlowOnPairing(isPaired: true, journalSendConfirmed: false)
        XCTAssertEqual(nav.topRoot(isPaired: true), .journalSetup)
        XCTAssertEqual(nav.paneStack, [.pairFlow])
        nav.retirePairFlowOnPairing(isPaired: true, journalSendConfirmed: true)
        nav.paneStack.removeAll()
        XCTAssertFalse(nav.hasTop)
    }

    // MARK: - Home tucked away

    func testTuckingHomeAwayClosesWhatIsOnTopAndBringingItBackOpensNothing() {
        let nav = self.paired()
        nav.selectFromDeck(.status)
        nav.hideHome()
        XCTAssertTrue(nav.homeHidden)
        XCTAssertFalse(nav.hasTop)
        nav.showHome()
        XCTAssertFalse(nav.homeHidden)
        XCTAssertFalse(nav.hasTop)
    }

    func testATileKeepsItsPlaceWhenItTakesTheWholeWindow() {
        let nav = self.paired()
        nav.selectFromDeck(.webTile("one"))
        nav.toggleHomeBesideTile()
        XCTAssertTrue(nav.homeHidden)
        XCTAssertEqual(nav.paneRoot, .webTile("one"))
        nav.toggleHomeBesideTile()
        XCTAssertFalse(nav.homeHidden)
    }

    func testWithOneSideThereIsNoHomeToTuckAway() {
        let nav = ShellNavModel()
        nav.arrange(twoSides: false, isPaired: true)
        nav.selectFromDeck(.status)
        nav.toggleHome()
        nav.toggleHomeBesideTile()
        XCTAssertFalse(nav.homeHidden)
        XCTAssertEqual(nav.paneRoot, .status)
    }

    // MARK: - Room for only one side

    func testNothingTouchedKeepsHome() {
        XCTAssertEqual(self.paired().keepOneSide(), .home)
    }

    func testTheSideTouchedLastStays() {
        let nav = self.paired()
        nav.touched(.right)
        XCTAssertEqual(nav.keepOneSide(), .right)
        nav.touched(.home)
        XCTAssertEqual(nav.keepOneSide(), .home)
        nav.selectFromDeck(.status)
        XCTAssertEqual(nav.keepOneSide(), .right, "opening something from Home counts as the right side")
    }

    func testHomeTuckedAwayStaysSoAndTheJournalStays() {
        let nav = self.paired()
        nav.hideHome()
        nav.touched(.home)
        XCTAssertEqual(nav.keepOneSide(), .right)
        nav.arrange(twoSides: false, isPaired: true)
        nav.returnToTwoSides(from: .right)
        nav.arrange(twoSides: true, isPaired: true)
        XCTAssertTrue(nav.homeHidden)
    }

    func testWhatWasOnTopWaitsWhileHomeHasTheWindow() {
        let nav = self.paired()
        nav.selectFromDeck(.status)
        nav.paneStack = [.onThisDevice]
        nav.touched(.home)
        XCTAssertEqual(nav.keepOneSide(), .home)
        XCTAssertTrue(nav.isTopParked)
        XCTAssertEqual(nav.paneRoot, .status)
        nav.returnToTwoSides(from: .home)
        XCTAssertFalse(nav.isTopParked)
        XCTAssertEqual(nav.paneStack, [.onThisDevice])
    }

    func testAChoiceOnHomeReplacesWhatWaits() {
        let nav = self.paired()
        nav.selectFromDeck(.status)
        nav.touched(.home)
        _ = nav.keepOneSide()
        nav.selectFromDeck(.source(.audio))
        XCTAssertFalse(nav.isTopParked)
        XCTAssertEqual(nav.paneRoot, .source(.audio))
    }

    func testAWaitingTileThatItsLockClosesIsGone() {
        let nav = self.paired()
        var isRemoved = false
        XCTAssertTrue(nav.presentTileInPane("one", collapsed: false, overJournal: false) { isRemoved = true })
        nav.touched(.home)
        _ = nav.keepOneSide()
        XCTAssertFalse(isRemoved, "waiting isn't closing")
        nav.dismissPresentedTile()
        XCTAssertFalse(nav.hasTop)
    }
}
