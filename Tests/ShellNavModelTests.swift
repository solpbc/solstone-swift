// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SwiftUI
import XCTest

@MainActor
final class ShellNavModelTests: XCTestCase {
    func testSelectFromDeckReplacesRootAndClearsStack() {
        let nav = ShellNavModel()
        nav.selectFromDeck(.source(.audio))
        nav.paneStack = [.shelfThisDevice, .shelfNotifications]
        XCTAssertEqual(nav.paneStack.count, 2)

        nav.selectFromDeck(.status)

        XCTAssertEqual(nav.paneRoot, .status)
        XCTAssertTrue(nav.paneStack.isEmpty)
    }

    func testDefaultPaneIsJournalSetupUnpairedAndStatusPaired() {
        XCTAssertEqual(ShellNavModel.defaultPane(isPaired: false), .journalSetup)
        XCTAssertEqual(ShellNavModel.defaultPane(isPaired: false, hasWaitingMemories: false), .journalSetup)
        XCTAssertEqual(ShellNavModel.defaultPane(isPaired: false, hasWaitingMemories: true), .status)
        XCTAssertEqual(ShellNavModel.defaultPane(isPaired: true), .status)
    }

    func testUnpairedDefaultAutoSwitchToStatusIsGuardedAgainstActiveNavigationAndPairing() {
        let nav = ShellNavModel()
        nav.updateUnpairedWaitingDefault(isPaired: false, hasWaitingMemories: false, pairFlowPresent: false)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .journalSetup)

        // While pairing is open, a background segment finishing must not swap the default pane.
        nav.updateUnpairedWaitingDefault(isPaired: false, hasWaitingMemories: true, pairFlowPresent: true)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .journalSetup)

        // While a detail is pushed onto the stack, do not swap the root underneath it.
        nav.paneStack = [.pairFlow]
        nav.updateUnpairedWaitingDefault(isPaired: false, hasWaitingMemories: true, pairFlowPresent: false)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .journalSetup)

        // Resting at default (paneRoot == nil, paneStack.isEmpty, !pairFlowPresent): 0 -> >0 flips to .status.
        nav.paneStack = []
        nav.updateUnpairedWaitingDefault(isPaired: false, hasWaitingMemories: true, pairFlowPresent: false)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .status)
        XCTAssertNil(nav.paneRoot)

        // Pushing onto .status holds .status even if the owner drops the last waiting item.
        nav.paneStack = [.onThisDevice]
        nav.updateUnpairedWaitingDefault(isPaired: false, hasWaitingMemories: false, pairFlowPresent: false)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .status)

        // Explicit deck selection is never overridden.
        nav.selectFromDeck(.source(.audio))
        nav.updateUnpairedWaitingDefault(isPaired: false, hasWaitingMemories: true, pairFlowPresent: false)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .source(.audio))

        // Pairing clears the unpaired latch.
        nav.updateUnpairedWaitingDefault(isPaired: true, hasWaitingMemories: true, pairFlowPresent: false)
        XCTAssertFalse(nav.unpairedDefaultedToStatus)
    }

    func testSetupModalGuardPreventsUnpairedDefaultFlipUntilPickerCloses() {
        let nav = ShellNavModel()
        nav.updateUnpairedWaitingDefault(isPaired: false, hasWaitingMemories: false, pairFlowPresent: false)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .journalSetup)

        // Opening JournalComputerPicker holds the resting .journalSetup pane even when waiting rises.
        nav.beginSetupModal()
        XCTAssertTrue(nav.hasActiveSetupModal)
        nav.updateUnpairedWaitingDefault(isPaired: false, hasWaitingMemories: true, pairFlowPresent: false)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .journalSetup)

        // Closing the picker allows the next observer pass to flip cleanly to .status.
        nav.endSetupModal()
        XCTAssertFalse(nav.hasActiveSetupModal)
        nav.updateUnpairedWaitingDefault(isPaired: false, hasWaitingMemories: true, pairFlowPresent: false)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .status)

        // Repeated endSetupModal never underflows.
        nav.endSetupModal()
        XCTAssertEqual(nav.setupModalCount, 0)
    }

    func testCompactPairFlowRootPromotesOnSplitAndClearsOnDismissOrPairing() {
        let nav = ShellNavModel()
        nav.selectFromDeck(.pairFlow)
        XCTAssertEqual(nav.paneRoot, .pairFlow)
        XCTAssertTrue(nav.paneStack.isEmpty)

        // Unfolding/rotating into split promotes .pairFlow onto paneStack above the resting default.
        nav.promotePairFlowRootForSplit()
        XCTAssertNil(nav.paneRoot)
        XCTAssertEqual(nav.paneStack, [.pairFlow])
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .journalSetup)

        // Non-pairFlow roots are unaffected by promotion.
        nav.selectFromDeck(.source(.audio))
        nav.promotePairFlowRootForSplit()
        XCTAssertEqual(nav.paneRoot, .source(.audio))
        XCTAssertTrue(nav.paneStack.isEmpty)

        // dismissPairFlowRootIfNeeded clears a bare .pairFlow root and ignores pushed stacks.
        nav.selectFromDeck(.pairFlow)
        nav.dismissPairFlowRootIfNeeded()
        XCTAssertNil(nav.paneRoot)

        nav.selectFromDeck(.journalSetup)
        nav.paneStack = [.pairFlow]
        nav.dismissPairFlowRootIfNeeded()
        XCTAssertEqual(nav.paneRoot, .journalSetup)
        XCTAssertEqual(nav.paneStack, [.pairFlow])

        // Pairing alone (before journal-mark confirmation) must NOT tear down .pairFlow.
        nav.selectFromDeck(.pairFlow)
        nav.retirePairFlowOnPairing(isPaired: true, journalSendConfirmed: false)
        XCTAssertEqual(nav.paneRoot, .pairFlow)

        // Confirmation without pairing also leaves .pairFlow untouched.
        nav.retirePairFlowOnPairing(isPaired: false, journalSendConfirmed: true)
        XCTAssertEqual(nav.paneRoot, .pairFlow)

        // Only once both paired AND journal-mark confirmed does .pairFlow retire cleanly.
        nav.retirePairFlowOnPairing(isPaired: true, journalSendConfirmed: true)
        XCTAssertNil(nav.paneRoot)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: true), .status)
    }

    /// The journal is somewhere the owner goes, never where the pane rests.
    func testDefaultPaneIsNeverTheJournal() {
        for paired in [true, false] {
            XCTAssertNotEqual(ShellNavModel.defaultPane(isPaired: paired), .journal)
            XCTAssertNotEqual(ShellNavModel().resolvedPaneRoot(isPaired: paired), .journal)
        }
    }

    func testResolvedRootFallsBackToDefaultAndNeverStoresIt() {
        let nav = ShellNavModel()
        XCTAssertNil(nav.paneRoot)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .journalSetup)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: true), .status)
        // Reading the default must not write it: pairing completing inside the
        // journal-setup pane has to move the default on its own.
        XCTAssertNil(nav.paneRoot)
    }

    func testResolvedRootPrefersTheDeckSelection() {
        let nav = ShellNavModel()
        nav.selectFromDeck(.import)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: true), .import)
        XCTAssertEqual(nav.resolvedPaneRoot(isPaired: false), .import)
    }

    /// Retention, not display: changing how the split is shown must not disturb
    /// either channel. This is the layer a collapse can actually be driven at.
    func testColumnVisibilityChangesRetainBothChannels() {
        let nav = ShellNavModel()
        nav.selectFromDeck(.source(.location))
        nav.paneStack = [.shelfThisDevice, .shelfHelp]
        let rootBefore = nav.paneRoot
        let stackBefore = nav.paneStack

        for visibility in [
            NavigationSplitViewVisibility.detailOnly,
            .doubleColumn,
            .all,
            .automatic,
            .detailOnly,
            .all,
        ] {
            nav.columnVisibility = visibility
            XCTAssertEqual(nav.paneRoot, rootBefore)
            XCTAssertEqual(nav.paneStack, stackBefore)
        }
    }

    func testTileDismissalPreservesTheJournalAndUnrelatedPanes() {
        let nav = ShellNavModel()
        nav.selectFromDeck(.webTile("one"))
        nav.paneStack = [.journal]
        nav.dismissWebTile("one")
        XCTAssertNil(nav.paneRoot)
        XCTAssertEqual(nav.paneStack, [.journal])
        nav.selectFromDeck(.journal)
        nav.paneStack = [.webTile("one"), .journal]
        nav.dismissWebTile("one")
        XCTAssertEqual(nav.paneRoot, .journal)
        XCTAssertEqual(nav.paneStack, [.journal])
        nav.selectFromDeck(.webTile("two"))
        nav.dismissWebTile("one")
        XCTAssertEqual(nav.paneRoot, .webTile("two"))
    }

    func testToggleDeckVisibilityChangesOnlyColumnVisibility() {
        let nav = ShellNavModel()
        nav.selectFromDeck(.source(.audio))
        nav.paneStack = [.shelfThisDevice]
        let rootBefore = nav.paneRoot
        let stackBefore = nav.paneStack

        nav.columnVisibility = .detailOnly
        nav.toggleDeckVisibility()
        XCTAssertEqual(nav.columnVisibility, .all)
        XCTAssertEqual(nav.paneRoot, rootBefore)
        XCTAssertEqual(nav.paneStack, stackBefore)

        for visibility in [
            NavigationSplitViewVisibility.all,
            .doubleColumn,
        ] {
            nav.columnVisibility = visibility
            nav.toggleDeckVisibility()
            XCTAssertEqual(nav.columnVisibility, .detailOnly)
            XCTAssertEqual(nav.paneRoot, rootBefore)
            XCTAssertEqual(nav.paneStack, stackBefore)
        }

        // This SDK canonicalizes `.automatic` to `.detailOnly` when it is
        // assigned to the binding. The toggle therefore follows the binding's
        // observable value, which is the only public state SwiftUI exposes.
        nav.columnVisibility = .automatic
        XCTAssertEqual(nav.columnVisibility, .detailOnly)
        nav.toggleDeckVisibility()
        XCTAssertEqual(nav.columnVisibility, .all)
        XCTAssertEqual(nav.paneRoot, rootBefore)
        XCTAssertEqual(nav.paneStack, stackBefore)
    }
}
