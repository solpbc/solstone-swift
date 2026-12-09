// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class SolstoneDeepLinkTests: XCTestCase {
    @MainActor
    func testObserverDeepLinkParses() {
        XCTAssertEqual(SolstoneDeepLink.parse(URL(string: "solstone://observer/stop")!), .observerStop)
        XCTAssertNil(SolstoneDeepLink.parse(URL(string: "solstone://observer/unknown")!))
        XCTAssertNil(SolstoneDeepLink.parse(URL(string: "solstone://random/thing")!))
    }

    @MainActor
    func testJournalDeepLinkParses() {
        for valid in [
            "solstone://journal",
            "solstone://journal/",
            "SOLSTONE://JOURNAL",
            "SolStone://Journal/",
        ] {
            XCTAssertEqual(SolstoneDeepLink.parse(valid), .journal, valid)
            XCTAssertEqual(SolstoneDeepLink.parse(URL(string: valid)!), .journal, valid)
        }
        for invalid in [
            "solstone://journal/open",
            "solstone://journal/agents",
            "solstone://journal//",
            "solstone://journal?x=1",
            "solstone://journal?",
            "solstone://journal#frag",
            "solstone://journal#",
            "solstone://user@journal",
            "solstone://user:pass@journal",
            "solstone://pair@journal",
            "solstone://journal:443",
            " solstone://journal",
            "solstone://journal ",
            "solstone://journal\n",
            "solstone://journals",
            "ſolstone://journal",
            "solſtone://journal",
        ] {
            XCTAssertNil(SolstoneDeepLink.parse(invalid), "expected nil for \(invalid)")
            if let url = URL(string: invalid) {
                XCTAssertNil(SolstoneDeepLink.parse(url), "expected nil for URL \(invalid)")
            }
        }
    }

    func testJournalForegroundRoutingPhoneAndIPadCases() {
        // Phone modal journal sheet already open -> preserve without reloading.
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/",
                preserveIfVisible: true,
                isPhoneShell: true,
                presentedPaneIsJournal: true,
                presentedPaneIsNil: false,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: nil,
                paneStack: [],
                resolvedPaneRoot: .status,
                hasSocialJoinRequest: false,
                phoneWebTileShowing: false,
                phoneWebTileCoverAnchored: false
            ),
            .preserveCurrent(dismissPhoneWebTileCover: false)
        )

        // Phone collapsed paneRoot == .journal (empty stack) with no covering sheet -> preserve.
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/",
                preserveIfVisible: true,
                isPhoneShell: true,
                presentedPaneIsJournal: false,
                presentedPaneIsNil: true,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: .journal,
                paneStack: [],
                resolvedPaneRoot: .journal,
                hasSocialJoinRequest: false,
                phoneWebTileShowing: false,
                phoneWebTileCoverAnchored: false
            ),
            .preserveCurrent(dismissPhoneWebTileCover: false)
        )

        // Phone pushed .journal on paneStack with no covering sheet -> preserve.
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/",
                preserveIfVisible: true,
                isPhoneShell: true,
                presentedPaneIsJournal: false,
                presentedPaneIsNil: true,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: .status,
                paneStack: [.journal],
                resolvedPaneRoot: .status,
                hasSocialJoinRequest: false,
                phoneWebTileShowing: false,
                phoneWebTileCoverAnchored: false
            ),
            .preserveCurrent(dismissPhoneWebTileCover: false)
        )

        // Phone pushed .journal covered by .status or .shelf (presentedPane != nil) -> NOT visible, open now.
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/",
                preserveIfVisible: true,
                isPhoneShell: true,
                presentedPaneIsJournal: false,
                presentedPaneIsNil: false,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: .status,
                paneStack: [.journal],
                resolvedPaneRoot: .status,
                hasSocialJoinRequest: false,
                phoneWebTileShowing: false,
                phoneWebTileCoverAnchored: false
            ),
            .openNow(path: "/", dismissPhoneWebTileCover: false)
        )

        // Phone Web Tile cover over already-visible journal sheet -> dismiss cover only (reveals journal without reload).
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/",
                preserveIfVisible: true,
                isPhoneShell: true,
                presentedPaneIsJournal: true,
                presentedPaneIsNil: false,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: nil,
                paneStack: [],
                resolvedPaneRoot: .status,
                hasSocialJoinRequest: false,
                phoneWebTileShowing: true,
                phoneWebTileCoverAnchored: true
            ),
            .preserveCurrent(dismissPhoneWebTileCover: true)
        )

        // Phone Web Tile cover over home deck -> dismiss cover then defer open (avoids UIKit sheet collision).
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/",
                preserveIfVisible: true,
                isPhoneShell: true,
                presentedPaneIsJournal: false,
                presentedPaneIsNil: true,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: nil,
                paneStack: [],
                resolvedPaneRoot: .status,
                hasSocialJoinRequest: false,
                phoneWebTileShowing: true,
                phoneWebTileCoverAnchored: true
            ),
            .dismissPhoneCoverThenDeferOpen(path: "/")
        )

        // iPad: tile root with pushed .journal on top and WebTileOpener.isShowing == true -> preserve without touching tile.
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/",
                preserveIfVisible: true,
                isPhoneShell: false,
                presentedPaneIsJournal: false,
                presentedPaneIsNil: true,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: .webTile("tl_0123456789abcdef01234567"),
                paneStack: [.journal],
                resolvedPaneRoot: .webTile("tl_0123456789abcdef01234567"),
                hasSocialJoinRequest: false,
                phoneWebTileShowing: false,
                phoneWebTileCoverAnchored: false
            ),
            .preserveCurrent(dismissPhoneWebTileCover: false)
        )

        // iPad: journal root with pushed .webTile on top -> pop tile to reveal mounted journal without reload.
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/",
                preserveIfVisible: true,
                isPhoneShell: false,
                presentedPaneIsJournal: false,
                presentedPaneIsNil: true,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: .journal,
                paneStack: [.webTile("tl_0123456789abcdef01234567")],
                resolvedPaneRoot: .journal,
                hasSocialJoinRequest: false,
                phoneWebTileShowing: false,
                phoneWebTileCoverAnchored: false
            ),
            .popToMountedJournalRoot
        )

        // Active social-join request or explicit non-preserving path always opens cleanly.
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/",
                preserveIfVisible: true,
                isPhoneShell: true,
                presentedPaneIsJournal: true,
                presentedPaneIsNil: false,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: nil,
                paneStack: [],
                resolvedPaneRoot: .status,
                hasSocialJoinRequest: true,
                phoneWebTileShowing: false,
                phoneWebTileCoverAnchored: false
            ),
            .openNow(path: "/", dismissPhoneWebTileCover: false)
        )
        XCTAssertEqual(
            JournalForegroundRouting.decide(
                path: "/app/open/tok",
                preserveIfVisible: false,
                isPhoneShell: true,
                presentedPaneIsJournal: true,
                presentedPaneIsNil: false,
                showingSources: false,
                showingJournalLives: false,
                paneRoot: nil,
                paneStack: [],
                resolvedPaneRoot: .status,
                hasSocialJoinRequest: false,
                phoneWebTileShowing: false,
                phoneWebTileCoverAnchored: false
            ),
            .openNow(path: "/app/open/tok", dismissPhoneWebTileCover: false)
        )

        // Deferred post-cover open resolution guards cancellation, newer links, and pairing presentation.
        XCTAssertEqual(
            JournalForegroundRouting.resolveDeferredOpen(
                path: "/",
                isCancelled: true,
                hasPendingJournalRequest: false,
                hasPendingSocialJoin: false,
                pairingBlocked: false
            ),
            .cancelled
        )
        XCTAssertEqual(
            JournalForegroundRouting.resolveDeferredOpen(
                path: "/",
                isCancelled: false,
                hasPendingJournalRequest: true,
                hasPendingSocialJoin: false,
                pairingBlocked: false
            ),
            .superseded
        )
        XCTAssertEqual(
            JournalForegroundRouting.resolveDeferredOpen(
                path: "/",
                isCancelled: false,
                hasPendingJournalRequest: false,
                hasPendingSocialJoin: true,
                pairingBlocked: false
            ),
            .superseded
        )
        XCTAssertEqual(
            JournalForegroundRouting.resolveDeferredOpen(
                path: "/",
                isCancelled: false,
                hasPendingJournalRequest: false,
                hasPendingSocialJoin: false,
                pairingBlocked: true
            ),
            .requeueForPairing
        )
        XCTAssertEqual(
            JournalForegroundRouting.resolveDeferredOpen(
                path: "/",
                isCancelled: false,
                hasPendingJournalRequest: false,
                hasPendingSocialJoin: false,
                pairingBlocked: false
            ),
            .openNow(path: "/")
        )
    }

    @MainActor
    func testPairingUniversalLinkStaysWithUniversalLinkRouter() {
        let url = URL(string: "https://go.solstone.app/p#?")!

        XCTAssertNil(SolstoneDeepLink.parse(url))
        XCTAssertNotNil(UniversalLinkRouter.route(url))
    }

    @MainActor
    func testUnknownCustomURLRoutingSemantics() {
        XCTAssertNil(SolstoneDeepLink.parse(URL(string: "solstone://location/unknown")!))
    }
}
