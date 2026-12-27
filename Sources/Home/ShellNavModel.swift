// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

/// The shell's two navigation channels, and which of its two sides is in use.
///
/// Where the window has room, Home is on the left and the journal rests on the right.
/// Everything else opens on top of the journal, through two channels:
///
///   `paneRoot`  is the replace channel. A tap on Home replaces what is on top and
///                 clears anything pushed above it.
///   `paneStack` is the push channel. A link inside the page adds to the stack.
///
/// While the journal rests there it is neither a root nor a push: sending the owner to
/// `.journal` takes away what is on top of it. See `goToJournal()`.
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
        didSet { destinationsChanged() }
    }

    /// Pushed above `paneRoot`. Settable because it is the detail column's
    /// `NavigationStack(path:)` binding.
    var paneStack: [ShellDestination] = [] {
        didSet { destinationsChanged() }
    }

    /// The window has room for Home and the right side together.
    private(set) var hasTwoSides = false

    /// The journal is on the right: one is paired, and the window has room for both sides.
    private(set) var journalRests = false

    /// Home is tucked away and the right side has the window. It stays so while the window has
    /// room for only one side, and is so again when it has room for both.
    private(set) var homeHidden = false

    /// The side the owner touched last. Nothing touched counts as Home.
    private(set) var lastTouched: ShellSide = .home

    /// The window has room for one side, and that is Home. What was on top of the journal waits
    /// here, out of sight, for the window to have room again.
    private(set) var isTopParked = false

    /// Rises with every explicit open of this window's journal, so a web view that is already there
    /// navigates in place even when the same address is opened again after browsing. Another
    /// window's journal stays where it is.
    private(set) var journalNavigations = 0

    /// Rises each time the owner goes to the resting journal, so its pane can take the focus.
    private(set) var journalVisits = 0
    @ObservationIgnored private var focusedVisits = 0
    @ObservationIgnored private var isGoingToJournal = false

    /// The scene this window belongs to, once it is on screen.
    @ObservationIgnored var sceneID = ""

    /// Window-scoped hook used by `ShellMenuCommands` (`Cmd+2`) when the focused window is in
    /// one-side mode so the shortcut opens the full-screen phone journal instead of pushing.
    @ObservationIgnored var openPhoneJournalFromShortcut: (@MainActor () -> Void)? = nil

    /// Latched while the unpaired shell rests at its default pane (`paneRoot == nil`,
    /// `paneStack.isEmpty`, no active pairing flow) once local memories are waiting.
    private(set) var unpairedDefaultedToStatus: Bool = false

    /// Count of active unpaired setup modals (such as `JournalComputerPicker`) whose host view
    /// must not be unmounted underneath them by an automatic default-pane switch.
    private(set) var setupModalCount: Int = 0

    var hasActiveSetupModal: Bool {
        self.setupModalCount > 0
    }

    init() {}

    func beginSetupModal() {
        self.setupModalCount += 1
    }

    func endSetupModal() {
        self.setupModalCount = max(0, self.setupModalCount - 1)
    }

    /// When the shell widens from the compact phone stack into the two-column split while
    /// Connect (`.pairFlow`) was opened as `paneRoot`, promote it onto `paneStack` above the
    /// resting default pane so the detail `NavigationStack` always has a native `< Back`
    /// button and `dismiss()` pops cleanly.
    func promotePairFlowRootForSplit() {
        guard self.paneRoot == .pairFlow else { return }
        let tail = self.paneStack
        self.paneRoot = nil
        self.paneStack = [.pairFlow] + tail
    }

    /// Clears `.pairFlow` when it sits directly at `paneRoot` (with no pushed stack above it),
    /// where SwiftUI's `dismiss()` inside a split detail root would be a no-op.
    func dismissPairFlowRootIfNeeded() {
        guard self.paneRoot == .pairFlow, self.paneStack.isEmpty else { return }
        self.selectFromDeck(nil)
    }

    /// Retires an active `.pairFlow` root only once pairing AND journal-mark confirmation have
    /// completed — never on `isPaired` alone, because `reflectCommittedPairing` sets `isPaired`
    /// before `PairFlowView` asks `"is this your journal?"`.
    func retirePairFlowOnPairing(isPaired: Bool, journalSendConfirmed: Bool) {
        guard isPaired, journalSendConfirmed else { return }
        if self.paneRoot == .pairFlow {
            self.selectFromDeck(nil)
        } else if self.paneRoot == .journalSetup {
            // Setting up is done, and what is pushed above it closes itself.
            self.paneRoot = nil
        }
    }

    /// Replace the pane root from the deck, discarding anything pushed above it.
    ///
    /// Takes an optional so that returning to the deck, which the collapsed shell
    /// does on a back navigation, stays inside this method.
    func selectFromDeck(_ destination: ShellDestination?) {
        self.isTopParked = false
        if destination != nil { self.lastTouched = .right }
        self.paneRoot = destination
        self.paneStack.removeAll()
    }

    // MARK: - Two sides

    /// Something is open on top of the resting journal, or in the place of one.
    var hasTop: Bool { self.paneRoot != nil || !self.paneStack.isEmpty }

    /// What the right side draws above the resting journal, or in its place while there is none.
    func topRoot(isPaired: Bool) -> ShellDestination? {
        guard self.journalRests, !self.hasTop else { return self.resolvedPaneRoot(isPaired: isPaired) }
        return nil
    }

    /// Takes the owner to the resting journal, as it was left.
    func goToJournal() {
        self.selectFromDeck(nil)
        self.lastTouched = .right
        self.journalVisits += 1
    }

    /// True once for each visit. At rest the journal never takes the focus.
    func takeJournalFocus() -> Bool {
        guard self.focusedVisits != self.journalVisits else { return false }
        self.focusedVisits = self.journalVisits
        return true
    }

    func closeTop() {
        self.selectFromDeck(nil)
        self.lastTouched = .right
    }

    func noteJournalNavigation() { self.journalNavigations &+= 1 }

    /// The assistive focus goes from a page on top back to what opened it, as long as this is
    /// still the same. Going to the journal and tucking Home away have a place of their own for it.
    struct FocusOrigin: Equatable {
        let visit: Int
        let isHomeHidden: Bool
    }

    var focusOrigin: FocusOrigin { FocusOrigin(visit: self.journalVisits, isHomeHidden: self.homeHidden) }

    /// Another journal is paired in place of this one. What waits out of sight was opened over the
    /// old one, and a record of it is nothing the new one has.
    func journalReplaced() {
        if self.isTopParked { return self.selectFromDeck(nil) }
        let kept = self.paneStack.filter { if case .journalRecord = $0 { false } else { true } }
        if kept != self.paneStack { self.paneStack = kept }
    }

    func touched(_ side: ShellSide) {
        if self.lastTouched != side { self.lastTouched = side }
    }

    /// The owner tucks Home away. The journal gets the window, so nothing stays on top of it.
    func hideHome() {
        guard self.hasTwoSides else { return }
        self.closeTop()
        self.homeHidden = true
    }

    func showHome() {
        self.homeHidden = false
        self.lastTouched = .home
    }

    func toggleHome() {
        guard self.hasTwoSides else { return }
        if self.homeHidden { self.showHome() } else { self.hideHome() }
    }

    /// A web tile's own full screen. The tile stays.
    func toggleHomeBesideTile() {
        guard self.hasTwoSides else { return }
        self.homeHidden.toggle()
    }

    /// Tells the model what the window has room for, and whether there is a journal to rest there.
    func arrange(twoSides: Bool, isPaired: Bool) {
        self.hasTwoSides = twoSides
        self.journalRests = twoSides && isPaired
        if self.journalRests, self.paneRoot == .journal || self.paneStack.contains(.journal) { self.goToJournal() }
    }

    /// The window has room for only one side now. Returns the one that stays.
    func keepOneSide() -> ShellSide {
        let side: ShellSide = self.homeHidden ? .right : self.lastTouched
        self.isTopParked = side == .home && self.hasTop
        return side
    }

    /// The window has room for both sides again, and the owner was last on `side`.
    func returnToTwoSides(from side: ShellSide) {
        self.isTopParked = false
        self.lastTouched = side
    }

    /// With no journal, `page` rests on the right. One side alone can only show it as if the owner
    /// had opened it, and with both sides again it isn't on top of itself.
    func restAgain(on page: ShellDestination) {
        if !self.journalRests, self.paneRoot == page { self.paneRoot = nil }
    }

    /// Runs inside every write to either channel, so no caller can put a second journal over the
    /// one that rests there.
    private func destinationsChanged() {
        guard !self.isGoingToJournal else { return }
        if self.journalRests, self.paneRoot == .journal || self.paneStack.contains(.journal) {
            // Its own writes come back here before both channels are empty.
            self.isGoingToJournal = true
            self.goToJournal()
            self.isGoingToJournal = false
        }
        self.checkTileDestination()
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
        isTopParked = false
        lastTouched = .right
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
        self.paneRoot = Self.defaultPane(isPaired: isPaired, hasWaitingMemories: self.unpairedDefaultedToStatus)
    }

    /// Updates the unpaired resting default pane between `.journalSetup` (0 waiting) and
    /// `.status` (> 0 waiting), guarded so active navigation, pairing, or setup modals are
    /// never interrupted.
    func updateUnpairedWaitingDefault(
        isPaired: Bool,
        hasWaitingMemories: Bool,
        pairFlowPresent: Bool
    ) {
        guard !isPaired else {
            self.unpairedDefaultedToStatus = false
            return
        }
        guard self.paneRoot == nil,
              self.paneStack.isEmpty,
              !pairFlowPresent,
              !self.hasActiveSetupModal
        else {
            return
        }
        self.unpairedDefaultedToStatus = hasWaitingMemories
    }

    /// What the right side shows with no journal resting there and nothing chosen, and what
    /// lies under a page pushed before anything was chosen.
    ///
    /// Journal setup when there is no journal yet and nothing waiting; status once
    /// paired or once local memories are waiting. Never the journal itself, which
    /// rests on the right without being a destination. See `topRoot(isPaired:)`.
    nonisolated static func defaultPane(
        isPaired: Bool,
        hasWaitingMemories: Bool = false
    ) -> ShellDestination {
        (isPaired || hasWaitingMemories) ? .status : .journalSetup
    }

    /// The pane root to render: the deck's selection when there is one, otherwise
    /// the computed default.
    ///
    /// Computed rather than stored so that pairing completing inside the
    /// journal-setup pane moves the default on its own, with no second writer.
    func resolvedPaneRoot(
        isPaired: Bool,
        hasWaitingMemories: Bool = false
    ) -> ShellDestination {
        self.paneRoot ?? Self.defaultPane(
            isPaired: isPaired,
            hasWaitingMemories: hasWaitingMemories || self.unpairedDefaultedToStatus
        )
    }
}

/// Gives each window its own navigation. Two windows can have different widths, and then what is
/// open, which side was touched and whether Home is tucked away differ too.
struct ShellSceneNavigation: ViewModifier {
    @State private var nav = ShellNavModel()

    func body(content: Content) -> some View {
        content
            .environment(self.nav)
            .focusedSceneValue(self.nav)
    }
}
