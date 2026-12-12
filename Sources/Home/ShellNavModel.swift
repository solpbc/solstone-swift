// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

/// The iPad shell's two navigation channels.
///
/// The leading column is permanently the deck; everything variable lives in the
/// detail column. Two channels reach it:
///
///   `paneRoot`  is the replace channel. A tap in the deck replaces what the pane
///                 shows and clears anything pushed on top of it.
///   `paneStack` is the push channel. A link inside the pane adds to the stack.
///
/// `selectFromDeck(_:)` is the writer that replaces `paneRoot`. A deck tap
/// clears the stack. `adoptDefaultRoot(isPaired:)` is the other writer: it
/// fills a nil root without clearing pushes, so a collapsed shell can keep
/// showing them.
@Observable
@MainActor
final class ShellNavModel {
    /// What the detail column shows at the root of its stack. `nil` means no deck
    /// selection has been made yet and the computed default stands in; the default
    /// is never written here. See `resolvedPaneRoot(isPaired:)`.
    private(set) var paneRoot: ShellDestination? {
        didSet { checkTileDestination() }
    }

    /// Pushed above `paneRoot`. Settable because it is the detail column's
    /// `NavigationStack(path:)` binding.
    var paneStack: [ShellDestination] = [] {
        didSet { checkTileDestination() }
    }

    /// The split's column visibility. Settable because it is the split's binding;
    /// the system sidebar toggle writes through it.
    var columnVisibility: NavigationSplitViewVisibility = .all

    init() {}

    /// Replace the pane root from the deck, discarding anything pushed above it.
    ///
    /// Takes an optional so that returning to the deck, which the collapsed shell
    /// does on a back navigation, stays inside this method.
    func selectFromDeck(_ destination: ShellDestination?) {
        self.paneRoot = destination
        self.paneStack.removeAll()
    }

    // The path owns the tile at either width. Catch a pop or replacement in
    // the write itself, before a reload can complete and supersede its owner.
    @ObservationIgnored private var tile: (id: String, removed: () -> Void)?

    var hasPresentedTile: Bool { tile != nil }

    private func checkTileDestination() {
        guard let tile else { return }
        let destination = ShellDestination.webTile(tile.id)
        guard paneRoot != destination, !paneStack.contains(destination) else { return }
        self.tile = nil
        tile.removed()
    }

    /// A collapsed detail keeps its tile in the path across a reload. Only
    /// a phone-width shell without a tile in its path needs a cover.
    func presentTileInPane(_ id: String, collapsed: Bool, overJournal: Bool,
                           removed: @escaping () -> Void) -> Bool {
        let prior = tile.map { ShellDestination.webTile($0.id) }
        guard !collapsed || prior != nil else { return false }
        tile = nil
        let destination = ShellDestination.webTile(id)
        if let prior, let index = paneStack.firstIndex(of: prior) {
            paneStack = Array(paneStack.prefix(index)) + [destination]
        } else if prior == nil, overJournal {
            paneStack.append(destination)
        } else {
            selectFromDeck(destination)
        }
        tile = (id, removed)
        return true
    }

    func dismissPresentedTile() {
        if let tile { dismissWebTile(tile.id) }
    }

    /// A lock or an abandoned reload can retire a tile without a navigation
    /// gesture. Keep unrelated destinations, including a journal record above it.
    func dismissWebTile(_ tileID: String) {
        if tile?.id == tileID { tile = nil }
        let retired = ShellDestination.webTile(tileID)
        if paneRoot == retired { paneRoot = nil }
        if paneStack.contains(retired) { paneStack.removeAll { $0 == retired } }
    }

    /// Show an existing push after the shell collapses, before the owner has chosen a root.
    ///
    /// A nil root with a push is the iPad detail's default pane plus that push.
    /// The collapsed stack only renders a root, so this pins the default and leaves the push.
    func adoptDefaultRoot(isPaired: Bool) {
        guard self.paneRoot == nil, !self.paneStack.isEmpty else { return }
        self.paneRoot = Self.defaultPane(isPaired: isPaired)
    }

    /// Swap between the full split and its detail column without disturbing
    /// either navigation channel.
    func toggleDeckVisibility() {
        if self.columnVisibility == .detailOnly {
            self.columnVisibility = .all
        } else {
            self.columnVisibility = .detailOnly
        }
    }

    /// What the pane shows before the owner has chosen anything.
    ///
    /// Journal setup when there is no journal to show yet, status once there is.
    /// Never the journal itself: the pane is a resting state, not a destination
    /// the owner asked for.
    nonisolated static func defaultPane(isPaired: Bool) -> ShellDestination {
        isPaired ? .status : .journalSetup
    }

    /// The pane root to render: the deck's selection when there is one, otherwise
    /// the computed default.
    ///
    /// Computed rather than stored so that pairing completing inside the
    /// journal-setup pane moves the default on its own, with no second writer.
    func resolvedPaneRoot(isPaired: Bool) -> ShellDestination {
        self.paneRoot ?? Self.defaultPane(isPaired: isPaired)
    }
}
