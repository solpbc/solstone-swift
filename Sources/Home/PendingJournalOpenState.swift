// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation

@MainActor
@Observable
final class PendingJournalOpenState {
    struct Request: Equatable {
        let id = UUID()
        let path: String
        let preserveIfVisible: Bool

        init(path: String, preserveIfVisible: Bool = false) {
            self.path = path
            self.preserveIfVisible = preserveIfVisible
        }
    }

    var request: Request?
    var showsInvalidLinkNotice = false
    /// Monotonic token incremented on every explicit journal open so an already-mounted
    /// `WKWebView` navigates in place even when reopening the same URL after in-page browsing.
    private(set) var navigationToken = 0
    /// Monotonic counter incremented when the phone journal sheet or iPad journal pane closes
    /// so the underlying screen can restore VoiceOver focus via `@AccessibilityFocusState`.
    private(set) var dismissCount = 0

    func open(path: String = "/", preserveIfVisible: Bool = false) {
        self.request = Request(path: path, preserveIfVisible: preserveIfVisible)
    }

    func noteNavigation() {
        self.navigationToken &+= 1
    }

    func noteDismissal() {
        self.dismissCount &+= 1
    }

    func consume(pairingPresented: Bool) -> Request? {
        guard !pairingPresented, let request = self.request else { return nil }
        self.request = nil
        return request
    }
}

nonisolated enum JournalForegroundAction: Equatable, Sendable {
    /// Keep the already-visible journal mounted on its current page.
    case preserveCurrent(dismissPhoneWebTileCover: Bool)
    /// Pop pushed Web Tile entries from the split detail stack to reveal the mounted journal root.
    case popToMountedJournalRoot
    /// Open the journal immediately.
    case openNow(path: String, dismissPhoneWebTileCover: Bool)
    /// Dismiss an anchored phone Web Tile cover first, then defer opening the journal so UIKit
    /// does not collide on simultaneous `.fullScreenCover` dismissal and `.sheet` presentation.
    case dismissPhoneCoverThenDeferOpen(path: String)
}

nonisolated enum DeferredJournalOpenOutcome: Equatable, Sendable {
    case cancelled
    case superseded
    case requeueForPairing
    case openNow(path: String)
}

nonisolated enum JournalForegroundRouting {
    static func decide(
        path: String,
        preserveIfVisible: Bool,
        isPhoneShell: Bool,
        presentedPaneIsJournal: Bool,
        presentedPaneIsNil: Bool,
        showingSources: Bool,
        showingJournalLives: Bool,
        paneRoot: ShellDestination?,
        paneStack: [ShellDestination],
        resolvedPaneRoot: ShellDestination,
        hasSocialJoinRequest: Bool,
        phoneWebTileShowing: Bool,
        phoneWebTileCoverAnchored: Bool
    ) -> JournalForegroundAction {
        if isPhoneShell {
            let dismissCover = phoneWebTileShowing
            let collapsedTopIsJournal: Bool = if let paneRoot {
                (paneStack.last ?? paneRoot) == .journal
            } else {
                !paneStack.isEmpty && paneStack.last == .journal
            }
            let journalVisible = !hasSocialJoinRequest
                && !showingSources
                && !showingJournalLives
                && (presentedPaneIsJournal || (presentedPaneIsNil && collapsedTopIsJournal))
            if preserveIfVisible && journalVisible {
                return .preserveCurrent(dismissPhoneWebTileCover: dismissCover)
            }
            if phoneWebTileCoverAnchored {
                return .dismissPhoneCoverThenDeferOpen(path: path)
            }
            return .openNow(path: path, dismissPhoneWebTileCover: dismissCover)
        }

        // Split/iPad: never invoke phone-cover `ownerClosed()` on bare `isShowing`.
        let topIsJournal = (paneStack.isEmpty && resolvedPaneRoot == .journal)
            || paneStack.last == .journal
        if preserveIfVisible && !hasSocialJoinRequest && topIsJournal {
            return .preserveCurrent(dismissPhoneWebTileCover: false)
        }
        let onlyWebTilesAboveJournal = !paneStack.isEmpty && paneStack.allSatisfy { destination in
            if case .webTile = destination { return true }
            return false
        }
        if preserveIfVisible && !hasSocialJoinRequest && resolvedPaneRoot == .journal && onlyWebTilesAboveJournal {
            return .popToMountedJournalRoot
        }
        return .openNow(path: path, dismissPhoneWebTileCover: false)
    }

    static func resolveDeferredOpen(
        path: String,
        isCancelled: Bool,
        hasPendingJournalRequest: Bool,
        hasPendingSocialJoin: Bool,
        pairingBlocked: Bool
    ) -> DeferredJournalOpenOutcome {
        if isCancelled {
            return .cancelled
        }
        if hasPendingJournalRequest || hasPendingSocialJoin {
            return .superseded
        }
        if pairingBlocked {
            return .requeueForPairing
        }
        return .openNow(path: path)
    }
}
