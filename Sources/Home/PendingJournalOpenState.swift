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

    @ObservationIgnored weak var routes: PendingNotificationRouteState?
    @ObservationIgnored private var tileTask: Task<Void, Never>?
    private(set) var tileID: String?
    private(set) var request: Request?
    private(set) var awaitingFirstPairing: Request?
    @ObservationIgnored private weak var firstPairingWindow: ShellNavModel?

    func clear() {
        request = nil
        awaitingFirstPairing = nil
        firstPairingWindow = nil
        tileID = nil
        tileTask?.cancel()
        tileTask = nil
        showsInvalidLinkNotice = false
    }

    func waitForFirstPairing(_ link: Request, in window: ShellNavModel) {
        firstPairingWindow = window
        awaitingFirstPairing = link
    }

    func finishFirstPairing(paired: Bool) {
        guard let link = awaitingFirstPairing else { return }
        awaitingFirstPairing = nil
        firstPairingWindow = nil
        if paired { request = link }
    }

    func openTile(_ id: String) {
        routes?.supersede()
        tileID = id
    }

    /// Resolve the link when the shell is ready. Only then can the opener
    /// tell whether the owner still needs to connect a journal.
    func presentTileIfNeeded(_ open: @escaping @MainActor (String) async -> Void) -> Task<Void, Never>? {
        guard let id = tileID else { return nil }
        tileID = nil
        tileTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await open(id)
        }
        return tileTask
    }

    func invalidLink() {
        routes?.supersede()
        showsInvalidLinkNotice = true
    }

    var showsInvalidLinkNotice = false
    /// Monotonic counter incremented when the phone journal sheet or iPad journal pane closes
    /// so the underlying screen can restore VoiceOver focus via `@AccessibilityFocusState`.
    private(set) var dismissCount = 0

    func open(path: String = "/", preserveIfVisible: Bool = false) {
        routes?.supersede()
        self.request = Request(path: path, preserveIfVisible: preserveIfVisible)
    }

    func noteDismissal(in window: ShellNavModel, continuingToPairing: Bool = false) {
        if !continuingToPairing, firstPairingWindow === window {
            finishFirstPairing(paired: false)
        }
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
}
