// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Observation
import os
import SwiftUI
import UIKit
import WebKit

/// Everything about the journal page that has to outlast the pane showing it.
///
/// Each scene has one, above its journal sheet and its detail pane. Closing the journal hands the
/// page back here, hidden and unable to ask for anything, and the next open shows that same page
/// once it has checked itself. A pane that isn't given one makes its own and keeps nothing.
@MainActor
@Observable
final class JournalPageKeeper {
    /// Which journal a page belongs to. A page is only ever shown for the one it was loaded for.
    struct Identity: Equatable {
        let web: String
        /// The paired journal, whatever port it is reached on.
        let journal: String?
        let ownerID: UUID?
    }

    enum Reveal: Equatable {
        case shown
        /// Covered until the page answers this ticket.
        case checking(ticket: Int)
        /// The page couldn't check itself, or hasn't answered. Still covered.
        case stalled(ticket: Int)
    }

    struct Page {
        let webView: WKWebView
        let coordinator: JournalWebView.Coordinator
        let identity: Identity
    }

    static let revealLimit: Duration = .seconds(8)
    /// A page that loses its process again this soon is left alone, with Try again.
    static let rebuildSpacing: Duration = .seconds(300)

    enum Preparation { case loading, ready }

    struct Rebuild {
        var place: JournalPagePlace?
        var hasStarted = false
        /// Whatever address the page is at now is of no use, because it is of another day.
        var startsOver = false
        /// The page wanted it itself, and its process is as good as ever.
        var isOwnWish = false
    }

    let keepsPages: Bool
    var loadState: JournalWebPresentation.LoadState = .loading
    var reloadToken = 0
    var previousWebMount: InAppJournalPresentation.WebMount?
    /// Rises when a page had to be ended, so SwiftUI builds a new one.
    private(set) var pageGeneration = 0
    private(set) var admission: DashboardAdmission
    private(set) var reveal: Reveal = .shown {
        didSet { self.container?.isCovered = self.reveal != .shown }
    }
    /// The pane showing the page. Another one that is on its way out must not act for it.
    @ObservationIgnored private(set) var presenter: UUID?
    @ObservationIgnored private(set) var page: Page?
    /// Numbers each check of the page. Hiding or losing the page, moving it to another pane,
    /// leaving the app and a newer check all end the one before.
    @ObservationIgnored private var check: UInt64 = 0
    /// Numbers what the page says of itself, and each wait for its next picture. Whatever is newer
    /// or keeps the page covered ends what an earlier answer began.
    @ObservationIgnored private var uncovering: UInt64 = 0
    /// The page may be seen, but its pane has no window or no size, or has just been moved.
    @ObservationIgnored private var awaitsPlace = false
    /// The open names another place, so the page now loaded must not be seen again.
    @ObservationIgnored private var awaitsReplacement = false
    /// The window is in the background, so nothing may lift the cover.
    @ObservationIgnored private var isAway = false
    /// The view the page is in, which can cover it at once, without waiting for SwiftUI.
    @ObservationIgnored private weak var container: JournalWebContainer?
    @ObservationIgnored private var isPageHidden = false
    @ObservationIgnored private var isCarried = false
    /// The journal has been closed and its pane is on its way out. What the shell resets for the
    /// next open must not send this page anywhere.
    @ObservationIgnored private(set) var isClosing = false
    /// Where the open that brought a kept page back thinks it is. The page itself stayed put.
    @ObservationIgnored private var returnedURL: URL?
    /// How often the page has been asked since it came back and has said nothing.
    @ObservationIgnored private var stalls = 0 {
        didSet {
            guard self.stalls == 0 else { return }
            self.hasAskedLate = false
            self.unprovedTicket = nil
            self.unprovedTries = 0
        }
    }
    /// The last showing for which the page said that it doesn't know its lock, and how often the
    /// owner has tried again over such an answer.
    @ObservationIgnored private var unprovedTicket: Int?
    @ObservationIgnored private var unprovedTries = 0
    /// The wait for a picture that ran out of time, and whether one that came after was made use of.
    @ObservationIgnored private var overdue: UInt64?
    @ObservationIgnored private var hasAskedLate = false
    /// Rises when a page is put away, so a pane that lost it to another can take it back.
    private(set) var vacancies = 0
    @ObservationIgnored private var revealDeadline: Task<Void, Never>?
    /// The page was opened out of sight and nobody has asked for it yet.
    @ObservationIgnored private(set) var preparation: Preparation?
    @ObservationIgnored private var preparationDeadline: Task<Void, Never>?
    /// The system has asked for memory back since the app was opened.
    @ObservationIgnored var hadMemoryWarning = false
    /// The journal hasn't refused this device, and the owner has confirmed that it is theirs.
    @ObservationIgnored var mayKeep = true
    /// What is on screen, or on its way, was asked for before the app was last away.
    @ObservationIgnored private var isFromBefore = false
    /// A page that takes no part was loaded again, to come with the PIN in front of it.
    @ObservationIgnored private var isLoadedForPIN = false
    /// And that was the page the journal was opened on. There is nothing more to load after it.
    @ObservationIgnored private var hasStartedOver = false
    /// The size a page out of any window is laid out for.
    @ObservationIgnored private var sizeOutOfSight: CGSize?
    /// A page that takes no part still runs, so what is typed into it can be saved from a reload.
    @ObservationIgnored private var olderPageResponds = false
    /// The page's web process died, and it is being put back where it was.
    @ObservationIgnored private(set) var rebuild: Rebuild?
    @ObservationIgnored private var lastRebuild: ContinuousClock.Instant?
    @ObservationIgnored private var unusedLimit = JournalPreparation.unusedLimit
    /// When the page now here was asked for, if that was before anyone wanted it. Kept until it
    /// has been seen.
    @ObservationIgnored private var start: JournalPreparation.Start?
    /// Where the owner left a page that is closed or has just ended. It outlives the page only if
    /// the system took the page or its port changed, and any lock or change of pairing ends it.
    @ObservationIgnored private var leftPlace: (place: JournalPagePlace, identity: Identity)?
    /// The page is about to end only because its journal is at another port.
    @ObservationIgnored private var keepsLeftPlace = false
    @ObservationIgnored private let fence: JournalPageFence
    @ObservationIgnored private let makeAdmission: @MainActor () -> DashboardAdmission
    @ObservationIgnored private let revealLimit: Duration

    init(
        keepsPages: Bool = false,
        fence: JournalPageFence = .shared,
        revealLimit: Duration = JournalPageKeeper.revealLimit,
        makeAdmission: @escaping @MainActor () -> DashboardAdmission = { DashboardAdmission() }
    ) {
        self.makeAdmission = makeAdmission
        self.admission = makeAdmission()
        self.keepsPages = keepsPages
        self.fence = fence
        self.revealLimit = revealLimit
    }

    /// A page is waiting here with no pane around it.
    var hasHiddenPage: Bool { self.page != nil && self.isPageHidden }

    /// True when the active, loaded, uncovered journal page currently reports an open in-page
    /// `layer` (such as a dialog, glance, share sheet, or photo) that iPhone pull-down or
    /// VoiceOver Escape should close before closing the journal itself.
    var isPageLayerOpen: Bool {
        guard let page = self.page,
              !self.isPageHidden,
              !self.isClosing,
              !self.isCovered,
              !self.admission.covered,
              self.container?.isBehindCover != true,
              self.loadState == .loaded,
              !page.coordinator.isTornDown
        else { return false }
        return page.coordinator.importHost?.backState == .layer
    }

    /// Asks the live journal page in one atomic script to close an open `layer` (never undoing a
    /// `link` or cancelling a `move`). Falls back to `.timedOutOrUnavailable` if covered or stuck.
    func tryCloseOpenPageLayer(timeout: Duration = .seconds(1)) async -> PhoneJournalLayerCloseOutcome {
        guard let page = self.page,
              !self.isPageHidden,
              !self.isClosing,
              !self.isCovered,
              !self.admission.covered,
              self.container?.isBehindCover != true,
              self.loadState == .loaded,
              !page.coordinator.isTornDown,
              let host = page.coordinator.importHost
        else { return .timedOutOrUnavailable }
        return await host.closeOpenLayerIfPresent(timeout: timeout)
    }

    // MARK: - Panes

    func present(as presenter: UUID) { self.presenter = presenter }

    func journalClosed() {
        self.isCarried = false
        // Closing it is leaving, even right after the window changed shape. If its pane is gone
        // already, that went as part of the move, and nothing else would end the unlock.
        if self.presenter == nil || self.isPageHidden { self.breakMove() } else { self.admission.endMove() }
        self.isClosing = !self.isPageHidden
    }

    func journalOpened() {
        self.isClosing = false
        self.isCarried = false
    }

    /// The page on screen was open before the window changed shape, and only came along. It isn't
    /// opened again, so nothing an open looks for first is looked for.
    var hasCarriedPage: Bool { self.isCarried && self.page != nil }

    /// The pane has gone. If it was the one showing the page, and the page isn't being kept, the
    /// next open starts from nothing.
    func leave(_ presenter: UUID) {
        guard self.presenter == presenter else { return }
        self.presenter = nil
        if self.page == nil { self.reset() }
    }

    /// The window is about to show the journal in another pane, because it now has room for two
    /// sides or no longer has. The owner isn't leaving the journal, so the unlock outlasts the pane.
    /// The page is still covered until it has checked its own lock.
    func beginMove(limit: Duration = DashboardAdmission.moveLimit) {
        guard self.presenter != nil, !self.isAway else { return }
        // Closed a moment ago, and its pane is still going. The next one may take the page first.
        guard !self.isClosing else { self.isCarried = false; self.admission.revoke(); return }
        self.isCarried = self.page != nil && (!self.isPageHidden || (self.isCarried && self.admission.isMoving))
        self.admission.beginMove(limit: limit, in: self.container?.window?.windowScene) { [weak self] in self?.moveEnded() }
    }

    /// The journal is no longer the one that was unlocked, or was closed on the way.
    func breakMove() {
        self.isCarried = false
        // A page that an invite's card hides is out of its pane, so its going can't end the unlock.
        guard self.admission.isMoving || self.isPageHidden else { return }
        self.admission.endMove()
        self.admission.revoke()
        // What was noted behind the unlock goes with it, as when the journal closes.
        if self.admission.covered { self.leftPlace = nil }
        if self.presenter == nil, self.page == nil { self.reset() }
    }

    /// With no pane to show it by now, the journal has been closed after all.
    private func moveEnded() {
        guard self.presenter == nil else { return }
        self.isCarried = false
        self.admission.revoke()
        if self.admission.covered { self.leftPlace = nil }
        if self.page == nil { self.reset() }
    }

    // MARK: - Pages

    func note(_ page: Page) {
        self.forgetPage()
        self.page = page
    }

    /// The next open goes back to where the owner was.
    var hasLeftPlace: Bool { self.leftPlace != nil }

    // MARK: - Before anyone asks

    /// Takes a page that is loading with nobody looking. It counts as a hidden page from the
    /// start, so an open finds it and covers it as it would any other.
    func prepare(
        _ page: Page,
        start: JournalPreparation.Start,
        settleLimit: Duration,
        unusedLimit: Duration
    ) {
        self.note(page)
        self.isPageHidden = true
        self.preparation = .loading
        self.start = start
        self.unusedLimit = unusedLimit
        self.reveal = .checking(ticket: .max)
        page.webView.accessibilityElementsHidden = true
        self.sizeOutOfSight = page.webView.bounds.size
        self.endPreparation(after: settleLimit, unless: .ready, because: "not-ready")
    }

    private func preparedPageSettled(_ state: JournalContinuity.Settled) {
        guard self.preparation == .loading, let page = self.page else { return }
        switch state {
        case .content, .empty, .locked:
            self.preparation = .ready
            // It has what it needs. From here it asks for nothing until it is opened.
            self.fence.hold(page.webView)
            self.endPreparation(after: self.unusedLimit, unless: nil, because: "unused")
            Task { @MainActor [weak self] in
                let name = try? await page.webView.evaluateJavaScript("window.JournalClock?.zone?.() ?? null") as? String
                guard let self, self.page?.webView === page.webView else { return }
                self.start?.zone = name.flatMap(TimeZone.init(identifier:))
            }
        case .error, .unverified:
            self.dropHiddenPage(because: "not-ready")
        }
    }

    private func endPreparation(after limit: Duration, unless done: Preparation?, because reason: StaticString) {
        self.preparationDeadline?.cancel()
        self.preparationDeadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self, let preparation = self.preparation, preparation != done else { return }
            self.dropHiddenPage(because: reason)
        }
    }

    /// Conditions changed while the page was still loading, so it isn't worth finishing.
    func abandonPreparation() {
        if self.preparation == .loading { self.dropHiddenPage(because: "conditions") }
    }

    /// The app moved to the background before anyone ever opened the prepared page, so drop it
    /// whether it is still loading or already ready. Owner-opened pages (visible or closed-kept,
    /// where `preparation == nil`) are untouched.
    func dropPreparedPageForBackground() {
        if self.preparation != nil { self.dropHiddenPage(because: "background") }
    }

    /// The page was prepared over a connection that is no longer the one in use, or for a journal
    /// that no longer says its pages can wait.
    func preparedLinkChanged() {
        if self.preparation != nil { self.dropHiddenPage(because: "connection-changed") }
    }

    /// The page is in this view now.
    func show(in container: JournalWebContainer) {
        let isMoving = self.container != nil && self.container !== container
        if isMoving { self.container?.letGoOfPage() }
        self.container = container
        container.isCovered = self.isCovered
        // A check begun in another pane was about that pane.
        if isMoving, self.isCovered, !self.isPageHidden { self.verify() }
        container.sceneLeft = { [weak self, weak container] in
            guard let container else { return }
            // A pane whose page has ended or moved on may still be drawing it.
            guard let self, self.container === container else {
                UIView.performWithoutAnimation { _ = container.endEditing(true) }
                return container.isCovered = true
            }
            self.sceneLeft()
        }
        container.placeFound = { [weak self, weak container] in
            guard let self, let container, self.container === container else { return }
            self.placeFound()
        }
        container.sceneReturned = { [weak self, weak container] in
            guard let self, let container, self.container === container else { return }
            self.sceneReturned()
        }
    }

    // MARK: - Leaving the app

    /// The window is going to the background, and the system is about to take its picture. Covers
    /// the page now, whatever locks are set and whether or not the page takes part. One that does
    /// is uncovered only by its own answer once the window is back.
    private func sceneLeft() {
        guard let page = self.page, !self.isPageHidden else { return }
        self.isAway = true
        self.isFromBefore = true
        self.isLoadedForPIN = false
        self.hasStartedOver = false
        self.voidReveal()
        self.reveal = .checking(ticket: .max)
        // Without animation, so the keyboard isn't in the picture either. What the page was asking
        // is above the cover, and could be answered before the page has checked its lock.
        UIView.performWithoutAnimation { _ = page.webView.endEditing(true) }
        page.coordinator.panels.dismiss()
        page.coordinator.importHost?.continuity?.show(as: .hidden)
    }

    private func sceneReturned() {
        self.isAway = false
        guard let page = self.page, !self.isPageHidden else { return }
        if self.rebuild?.hasStarted == false { return self.rebuildPage() }
        guard self.isCovered else { return }
        self.askAnew(page)
    }

    /// Nothing the page has said so far counts.
    private func askAnew(_ page: Page) {
        let continuity = page.coordinator.importHost?.continuity
        if continuity?.documentID != nil { return self.verify() }
        // It hasn't said that it takes part, which says nothing about its lock.
        let ticket = continuity?.show(as: .visible)
        switch page.coordinator.documentTakesPart {
        case nil: break // Nothing is here yet. See `pageReplaced`.
        case false?: self.verify()
        case true?:
            self.voidReveal()
            self.reveal = .checking(ticket: ticket ?? .max)
            self.startRevealDeadline()
        }
    }

    /// The kept page, if it belongs to this journal. One that doesn't is ended here.
    func take(for identity: Identity) -> Page? {
        guard let page = self.page else { return nil }
        guard page.identity == identity, !page.coordinator.isTornDown else {
            // Forgotten first: the pane that asked is about to make the page that replaces it.
            self.forgetPage()
            self.loadState = .loading
            self.end(page, because: "identity-changed")
            return nil
        }
        return page
    }

    /// The pane showing `webView` has gone. True if the page is kept; otherwise the caller ends it.
    func keep(_ webView: WKWebView, canReturn: Bool) -> Bool {
        guard let page = self.page, page.webView === webView else { return false }
        // One that still didn't know its lock after the owner tried again isn't kept, so opening the
        // journal again gives a new one. One that was only out of reach is, with what is typed there.
        var isGivenUp: Bool { if case .stalled = self.reveal { self.unprovedTries > 0 } else { false } }
        // On its way to another pane it always returns. An invite that it was opened with has led there.
        guard self.keepsPages, self.mayKeep, canReturn || self.admission.isMoving, !isGivenUp, self.loadState == .loaded, !page.coordinator.isTornDown,
              let continuity = page.coordinator.importHost?.continuity, continuity.isTakingPart
        else {
            self.reset()
            self.pageGeneration += 1
            return false
        }
        self.isPageHidden = true
        self.isAway = false
        self.isClosing = false
        self.returnedURL = nil
        self.awaitsReplacement = false
        self.stalls = 0
        self.voidReveal()
        let place = self.placeToKeep(of: page)
        self.forgetPlace()
        self.rebuild = nil
        // Covered from now on, so the first frame of the next open already is.
        self.reveal = .checking(ticket: .max)
        continuity.show(as: .hidden)
        // Closing the journal has always ended its unlock, and it still does.
        if !self.admission.isMoving { self.admission.revoke() }
        // Whatever was behind that unlock goes with it, except on the page itself.
        self.leftPlace = self.admission.covered ? nil : place.map { ($0, page.identity) }
        self.admission.settingsPresented = false
        page.coordinator.presentationEnded(of: webView)
        webView.endEditing(true)
        webView.accessibilityElementsHidden = true
        self.sizeOutOfSight = webView.bounds.size
        self.silence(webView)
        webView.removeFromSuperview()
        self.container?.letGoOfPage()
        self.container = nil
        self.fence.hold(webView)
        self.vacancies += 1
        return true
    }

    /// Synchronously finishes putting away a visible phone journal page when a phone close
    /// completes (including mid-`.closing` re-entry before SwiftUI dismantles the outgoing view).
    /// Keeps the page in the fence and revokes device-lock admission immediately so a synchronous
    /// re-open sees `isPageHidden == true`, runs lock verification, and never inherits an unlock.
    func finishVisiblePhoneClose() {
        if let page = self.page, !self.isPageHidden {
            let webView = page.webView
            let coordinator = page.coordinator
            if !self.keep(webView, canReturn: coordinator.isKeepable) {
                if !coordinator.isTornDown {
                    self.end(page, because: "phone-close")
                } else {
                    self.fence.finish(webView)
                }
            }
            return
        }
        if !self.admission.isMoving {
            self.admission.revoke()
        }
    }

    /// Closing the journal used to end the page and with it whatever it played. Now it has to stop,
    /// and nothing may start it meanwhile. That holds for sounds the page never put into its document
    /// as well.
    private func silence(_ webView: WKWebView) {
        webView.pauseAllMediaPlayback(completionHandler: nil)
        webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
    }

    /// The owner may play something again. What was asked to play meanwhile would start by itself
    /// now, so it is paused once more.
    private func endSilence(of webView: WKWebView) {
        webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        webView.pauseAllMediaPlayback(completionHandler: nil)
    }

    /// The page is in a pane again. It stays covered until it has its cookie and its requests
    /// back and says it has checked its own lock.
    ///
    /// Returns true if the page is to stay where it was left. An open that names a place of its
    /// own goes there instead, and the page that was left stays covered until it is gone.
    func returnToScreen(_ page: Page, for url: URL, wouldLoad: Bool) -> Bool {
        self.isClosing = false
        guard self.page?.webView === page.webView, self.isPageHidden else { return false }
        self.isPageHidden = false
        let left = self.leftPlace
        self.leftPlace = nil
        let preparation = self.preparation
        self.endedPreparation()
        page.coordinator.isUnseen = false
        if preparation == nil { self.endSilence(of: page.webView) }
        if preparation == .loading { return self.adoptLoadingPage(page, for: url) }
        // Prepared before the journal's midnight, so it is replaced and never told it was seen.
        let isStale = Self.isOrdinaryOpen(url) && self.start?.mayBeFromAnotherDay == true
        let staysPut = !isStale && (Self.isOrdinaryOpen(url) || !wouldLoad)
        self.awaitsReplacement = !staysPut
        self.returnedURL = staysPut ? url : nil
        if isStale {
            self.start = nil
            self.rebuild = Rebuild(hasStarted: true, startsOver: true)
            self.loadState = .loading
            self.reloadToken += 1
        }
        // Only a loaded page is kept, and nothing is loading now.
        if staysPut, self.loadState != .loaded { self.loadState = .loaded }
        // Nothing on it is noted anew until the owner moves, and it may have to be put back before.
        if staysPut, preparation == nil, !self.admission.covered, let left, left.identity == page.identity {
            page.coordinator.placeReader?.resume(left.place.mark)
        }
        if staysPut {
            page.coordinator.importHost?.refreshBackState()
        }
        self.verify()
        return staysPut
    }

    /// The owner opened the journal before the page prepared for them was ready. An ordinary open
    /// carries on with what is already on its way. Any other loads the place it names.
    private func adoptLoadingPage(_ page: Page, for url: URL) -> Bool {
        let staysPut = Self.isOrdinaryOpen(url) && page.coordinator.hasStartedLoading
        self.awaitsReplacement = !staysPut
        self.returnedURL = staysPut ? url : nil
        guard let continuity = page.coordinator.importHost?.continuity, continuity.documentID == nil else {
            self.verify()
            return staysPut
        }
        self.voidReveal()
        guard staysPut else {
            continuity.startNextDocument(as: .visible)
            return false
        }
        self.reveal = .checking(ticket: continuity.show(as: .visible))
        self.startRevealDeadline()
        return true
    }

    private func endedPreparation() {
        self.preparation = nil
        self.preparationDeadline?.cancel()
        self.preparationDeadline = nil
    }

    /// Whether this address is only what an open asked for, while a kept page stayed where it was.
    func hasReturned(for url: URL) -> Bool { self.returnedURL == url }

    static func isOrdinaryOpen(_ url: URL) -> Bool {
        (url.path.isEmpty || url.path == "/") && url.query == nil && url.fragment == nil
    }

    /// Covers the page and asks it to check itself again. One that takes no part is checked by
    /// the app.
    func verify() {
        guard let page = self.page else { return }
        let continuity = page.coordinator.importHost?.continuity
        let isOlder = continuity?.documentID == nil
        guard !isOlder || page.coordinator.documentTakesPart == false else { return }
        self.voidReveal()
        // Nothing can answer this one. The real ticket is the state sent once the page may ask.
        self.reveal = .checking(ticket: .max)
        let webView = page.webView
        let fence = self.fence
        let check = self.check
        // Decided here and not in the task, which may start after the page is put away again.
        guard let release = fence.beginRelease(webView) else { return self.stall(.max) }
        if self.awaitsReplacement {
            // The load that replaces it reports its own progress and failures.
            continuity?.startNextDocument(as: .visible)
        } else {
            self.startRevealDeadline()
        }
        if isOlder { self.noteWhetherItResponds(webView) }
        Task { @MainActor [weak self] in
            guard self?.check == check, await fence.finish(release, of: webView),
                  let self, self.check == check, !self.awaitsReplacement else { return }
            await self.fitToPane(webView)
            guard self.check == check else { return }
            self.voidReveal()
            let ticket = continuity?.show(as: .visible)
            self.reveal = .checking(ticket: isOlder ? .max : ticket ?? .max)
            self.startRevealDeadline()
            if isOlder { await self.checkOlderPage(webView) }
        }
    }

#if DEBUG
    func noteSizeOutOfSight() { self.sizeOutOfSight = self.page?.webView.bounds.size }
#endif

    /// The pane may have another size than the one the page was laid out for with nobody looking,
    /// and what the page offers depends on that. So it takes on the new size before it is told
    /// that it is on screen.
    private func fitToPane(_ webView: WKWebView) async {
        guard let size = self.sizeOutOfSight else { return }
        webView.window?.layoutIfNeeded()
        // A pane that is only being made isn't in the window yet, and until it is the page has its
        // old size. It gets no frames there either, so this waits for the pane as well.
        guard webView.window == nil || webView.isWaitingForPane || webView.bounds.size != size else {
            return self.sizeOutOfSight = nil
        }
        let check = self.check
        // Once more if the pane came meanwhile with another width.
        for _ in 0..<2 {
            let width = webView.bounds.width
            _ = try? await webView.callAsyncJavaScript("""
                const frame = () => new Promise(requestAnimationFrame);
                let isOver = false;
                const settle = async () => {
                    while (!isOver && Math.abs(document.documentElement.clientWidth - width) > 1) { await frame(); }
                    await frame();
                    await frame();
                };
                await Promise.race([settle(), new Promise((done) => setTimeout(done, 2000))]);
                isOver = true;
                """, arguments: ["width": Double(width)], contentWorld: .defaultClient)
            guard self.check == check else { return }
            if webView.bounds.width == width { break }
        }
        self.sizeOutOfSight = nil
    }

    private func checkOlderPage(_ webView: WKWebView) async {
        let check = self.check
        var pause = Duration.milliseconds(200)
        while self.check == check {
            let verdict = await self.verdict(on: webView)
            guard self.check == check, !self.isAway else { return }
            switch verdict {
            case .mayBeSeen: return self.uncover()
            case .lacksPIN where !self.hasStartedOver: return self.loadForPIN()
            case .lacksPIN, .unknown: break
            }
            // Not asked for ever. The connection coming back or the owner starts it again.
            guard case .checking = self.reveal else { return }
            try? await Task.sleep(for: pause)
            pause *= 2
        }
    }

    /// A file has no lock to ask and may run no script, so the app asks the journal itself.
    /// A file can't show that its journal is from before there was a lock, but a page of it can.
    private func verdict(on webView: WKWebView) async -> JournalOlderPage.Verdict {
        guard let coordinator = self.page?.coordinator, !coordinator.documentIsPage else {
            return await JournalOlderPage.verdict(on: webView, isFresh: self.hasStartedOver)
        }
        // The request carries the app's key. The port may be another app's by now, and the page may
        // have been closed while that was looked at.
        let check = self.check
        guard let port = webView.url?.port, await self.fence.isOurs(port), self.check == check else { return .unknown }
        switch await AuthenticatedHomeClient().fetchDashboardPIN(localPort: port) {
        case .off where coordinator.documentIsFile: return .mayBeSeen
        // The journal is within reach again if this was the link's word that it wasn't.
        case .off, .on, .notThere: return .lacksPIN
        case nil: return .unknown
        }
    }

    /// The journal has a PIN that this page can't be shown to ask for. A journal with a PIN sends
    /// its pages locked, so it is loaded once more, still covered, and asked in the same way. A file
    /// never has a lock, and a page may not either. What is loaded then is the page the journal was
    /// opened on.
    private func loadForPIN() {
        journalWebLog.notice("older journal page doesn't have the PIN it needs, loading it once more")
        self.hasStartedOver = self.isLoadedForPIN || self.page?.coordinator.documentIsFile == true
        self.isLoadedForPIN = true
        self.voidReveal()
        self.reveal = .checking(ticket: .max)
        self.awaitsReplacement = true
        // What came may only be the link's word that it had no journal, in place of a page being
        // put back where it was.
        self.rebuild = Rebuild(place: self.hasStartedOver ? nil : self.rebuild?.place, startsOver: self.hasStartedOver)
        self.loadAgain()
    }

    private func noteWhetherItResponds(_ webView: WKWebView) {
        self.olderPageResponds = false
        Task { @MainActor [weak self] in
            let responds = await JournalOlderPage.isResponding(webView)
            guard let self, self.page?.webView === webView else { return }
            self.olderPageResponds = responds
        }
    }

    /// The open only named a place within the page that was left, so nothing replaces it.
    func pageStayed(in webView: WKWebView) {
        guard self.page?.webView === webView, self.awaitsReplacement else { return }
        self.awaitsReplacement = false
        if !self.isPageHidden, self.isCovered { self.verify() }
    }

    func pageSettled(_ state: JournalContinuity.Settled, answers: Int, from webView: WKWebView) {
        guard self.page?.webView === webView else { return }
        if self.preparation != nil { return self.preparedPageSettled(state) }
        guard !self.isPageHidden, !self.isAway else { return }
        let ticket: Int
        switch self.reveal {
        case .shown: return
        case .checking(let waiting), .stalled(let waiting): ticket = waiting
        }
        guard answers >= ticket else { return }
        journalWebLog.notice("covered journal page answered: \(state.rawValue, privacy: .public)")
        self.uncovering &+= 1
        guard Self.reveals(state, answers: answers, ticket: ticket) else {
            self.revealDeadline?.cancel()
            self.revealDeadline = nil
            self.stall(ticket)
            // It works, and most likely goes on asking the journal itself. So it isn't taken for one
            // that says nothing.
            self.stalls = min(self.stalls, 1)
            self.unprovedTicket = ticket
            return
        }
        // Nothing typed before a lock is put back behind it.
        if state == .locked { self.forgetPlace() }
        if let place = self.rebuild?.place, place.mark != nil, state == .content || state == .empty,
           !self.admission.covered, let reader = self.page?.coordinator.placeReader {
            let check = self.check
            let answer = self.uncovering
            // The limit goes on running meanwhile.
            Task { @MainActor [weak self] in
                _ = await reader.putBack(place)
                guard let self, self.check == check, self.uncovering == answer else { return }
                self.uncover()
            }
            return
        }
        // `locked` is the page's own lock, on screen and holding everything else back.
        self.uncover()
    }

    /// The page may be seen once it has drawn itself as it is now. Until then its web view goes on
    /// showing the last picture, from before it knew of a PIN or from the page it has replaced.
    private func uncover() {
        self.uncovering &+= 1
        guard let webView = self.page?.webView else { return }
        let uncovering = self.uncovering
        guard webView.canBeDrawn, let window = webView.window else { return self.waitForPlace() }
        if self.revealDeadline == nil { self.startRevealDeadline() }
        Task { @MainActor [weak self] in
            let hasDrawn = await webView.hasDrawnAgain()
            guard let self, let page = self.page, page.webView === webView, self.isCovered,
                  !self.isPageHidden, !self.isAway else { return }
            if hasDrawn, self.overdue == uncovering, self.uncovering == uncovering &+ 1 { return self.drewLate(page) }
            guard self.uncovering == uncovering else { return }
            // That picture may not be the one in its new place.
            guard webView.window === window, webView.canBeDrawn else { return self.waitForPlace() }
            if hasDrawn { self.uncoverDrawnPage() }
        }
    }

    /// Too late to show the page, whose answer may no longer hold. But it works after all, so it is
    /// asked anew without the owner having to. Once, and it costs them no try of their own.
    private func drewLate(_ page: Page) {
        self.overdue = nil
        guard !self.hasAskedLate, case .stalled = self.reveal else { return }
        self.stalls = max(self.stalls - 1, 0)
        self.hasAskedLate = true
        self.askAnew(page)
    }

    /// Where the page is isn't its own doing, so its time doesn't run meanwhile.
    private func waitForPlace() {
        self.uncovering &+= 1
        self.awaitsPlace = true
        self.revealDeadline?.cancel()
        self.revealDeadline = nil
        self.placeFound()
    }

    /// The pane may have come into a window or have a size now. That can take any time, and a PIN
    /// may have been set since the page answered, so it is asked anew.
    private func placeFound() {
        guard self.awaitsPlace, let page = self.page, page.webView.canBeDrawn, self.isCovered, !self.isPageHidden,
              !self.isAway else { return }
        self.awaitsPlace = false
        self.askAnew(page)
    }

    /// Every page that was covered is seen from here on, except one prepared before the journal's
    /// midnight. That one is loaded afresh first, still covered.
    private func uncoverDrawnPage() {
        self.revealDeadline?.cancel()
        self.revealDeadline = nil
        if let start = self.start, start.mayBeFromAnotherDay {
            journalWebLog.notice("prepared journal page may be from another day, loading it once more")
            self.rebuild = Rebuild(startsOver: true)
            self.reveal = .checking(ticket: .max)
            // Leaving the app and coming back before the new one is here mustn't show the old one.
            self.awaitsReplacement = true
            return self.loadAgain()
        }
        journalWebLog.notice("covered journal page has drawn itself and is shown")
        self.start = nil
        self.rebuild = nil
        self.stalls = 0
        self.isFromBefore = false
        self.isLoadedForPIN = false
        self.hasStartedOver = false
        self.reveal = .shown
        // A page that came while the one before it was still being checked was last told that nobody
        // is looking. It would wait for ever before it asks for anything.
        if let continuity = self.page?.coordinator.importHost?.continuity, continuity.visibility == .hidden {
            continuity.show(as: .visible)
        }
        self.page?.coordinator.importHost?.refreshBackState()
    }

    /// Whether what the page says lets it be seen. Only an answer to this showing does, never one
    /// to an earlier showing or to being prepared, and never one that doesn't know its lock.
    nonisolated static func reveals(_ state: JournalContinuity.Settled, answers: Int, ticket: Int) -> Bool {
        answers >= ticket && state != .unverified
    }

    private func stall(_ ticket: Int) {
        self.uncovering &+= 1
        if case .checking = self.reveal { self.stalls += 1 }
        self.reveal = .stalled(ticket: ticket)
    }

    /// The journal is within reach again, so a page that couldn't check itself can.
    func connectionReturned() {
        if self.rebuild?.hasStarted == false, !self.isAway { return self.startRebuild() }
        if case .stalled = self.reveal { self.verify() }
    }

    /// The owner pressed Try again over a page that hasn't answered. The page is asked once more
    /// first, because loading it afresh would lose anything typed into it. False means it has had
    /// that chance and should be loaded again.
    ///
    /// Nothing typed into a page that takes no part is kept elsewhere, so as long as it runs it is
    /// only asked. Closing the journal ends it. A file has nothing to lose, and gives way to the page
    /// the journal was opened on.
    func askAgain() -> Bool {
        guard case .stalled(let ticket) = self.reveal, let coordinator = self.page?.coordinator else { return false }
        if coordinator.importHost?.continuity?.documentID != nil {
            if self.unprovedTicket == ticket {
                // It answers, so what is typed there is worth a few tries. It may never get any
                // further, though, for one if part of it didn't load.
                guard self.unprovedTries < 3 else { return false }
                self.unprovedTries += 1
            } else {
                guard self.stalls < 2 else { return false }
            }
        } else {
            let mayHoldWords = self.olderPageResponds && !self.isLoadedForPIN && coordinator.documentIsPage
            guard coordinator.documentTakesPart == false, self.stalls < 2 || mayHoldWords else { return false }
        }
        self.verify()
        return true
    }

    var isCovered: Bool { self.reveal != .shown }

    /// A load has begun. With the app in front, what comes of it is as fresh as any first open.
    func loadStarted(in webView: WKWebView) {
        if self.page?.webView === webView, !self.isAway { self.isFromBefore = false }
    }

    /// Another document has taken the page's place. Fresh from the journal, it covers itself until
    /// it has checked its lock, as on any first open. One asked for before the app was away may be
    /// from before a PIN was set, so it has to say how it stands.
    func pageReplaced(in webView: WKWebView) {
        guard self.page?.webView === webView else { return }
        // What was prepared has gone, and this was asked for by the owner.
        if self.awaitsReplacement { self.start = nil }
        self.awaitsReplacement = false
        self.rebuild?.hasStarted = true
        // What was noted on the page before this one went with it, because this one may ask for the
        // PIN first. Anything to be put back is in `rebuild` by now.
        self.page?.coordinator.placeReader?.forget()
        // Whoever was let in before isn't now, so nothing of theirs is put back.
        if self.page?.coordinator.documentIsRefused == true { self.forgetPlace() }
        guard !self.isPageHidden, !self.isAway, self.isCovered else { return }
        self.voidReveal()
        self.hasAskedLate = false
        // Judged by the page that came and not by the one before it. The journal may have been put
        // back to an older one since, whose page can't say when it is ready. That one opens as it
        // always has, with nothing put back into it.
        if self.rebuild != nil || self.isFromBefore, let coordinator = self.page?.coordinator, coordinator.documentTakesPart == true,
           let continuity = coordinator.importHost?.continuity {
            // Covered until it has its data, so it can be put back where it was unseen.
            // It was last told that it is away if it came as the owner was coming back.
            let ticket = continuity.visibility == .visible ? continuity.sequence : continuity.show(as: .visible)
            self.reveal = .checking(ticket: ticket)
            self.startRevealDeadline()
            return
        }
        if self.isFromBefore || self.isLoadedForPIN || self.page?.coordinator.documentIsPage == false { return self.verify() }
        self.uncover()
    }

    // MARK: - Losing the page's process

    /// The page on screen has lost its process. True if it is to be put back where it was, which
    /// happens once and then not again for a while. Call `rebuildPage` once the page has been
    /// cleared away.
    func processEnded(_ webView: WKWebView) -> Bool {
        guard let page = self.page, page.webView === webView, !self.isPageHidden, !page.coordinator.isTornDown else { return false }
        let place = self.placeToKeep(of: page)
        self.forgetPlace()
        self.awaitsReplacement = false
        self.returnedURL = nil
        self.stalls = 0
        self.voidReveal()
        if let last = self.lastRebuild, last.duration(to: .now) < Self.rebuildSpacing {
            self.rebuild = nil
            self.reveal = .shown
            return false
        }
        self.rebuild = Rebuild(place: place)
        self.reveal = .checking(ticket: .max)
        return true
    }

    func rebuildPage() {
        guard self.rebuild != nil else { return }
        self.loadState = .loading
        // Nobody is looking while the window is away, and there is nothing to load while the
        // journal is out of reach. It starts when that is over.
        if !self.isAway, self.page?.coordinator.importHost?.continuity?.availability != .unavailable { self.startRebuild() }
    }

    /// The page wanted to load itself again while it was kept from asking. It is loaded now, and
    /// goes back to where it was. Covered until it is there, and until it has checked its lock.
    func reloadInPlace(_ webView: WKWebView) {
        guard let page = self.page, page.webView === webView, !page.coordinator.isTornDown else { return }
        // Something else is loading it already.
        guard self.rebuild == nil, !self.awaitsReplacement else { return }
        let place = self.placeToKeep(of: page)
        self.forgetPlace()
        self.stalls = 0
        self.voidReveal()
        self.rebuild = Rebuild(place: place, isOwnWish: true)
        self.reveal = .checking(ticket: .max)
        // The old page still runs and could answer first. It isn't to be seen again.
        self.awaitsReplacement = true
        self.rebuildPage()
    }

    private func startRebuild() {
        if self.rebuild?.isOwnWish == true {
            journalWebLog.notice("journal page wanted to be loaded again, loading it once more")
        } else {
            journalWebLog.notice("journal page lost its process, loading it once more")
            self.lastRebuild = .now
        }
        self.loadAgain()
    }

    private func loadAgain() {
        self.start = nil
        self.rebuild?.hasStarted = true
        self.page?.coordinator.importHost?.continuity?.startNextDocument(as: .visible)
        self.loadState = .loading
        self.reloadToken += 1
    }

    /// Whether the app may note where the owner is on this page: only one that is on screen, can
    /// speak for itself and has no lock in front of it.
    func mayNotePlace(of webView: WKWebView) -> Bool {
        guard let page = self.page, page.webView === webView else { return false }
        return !self.isPageHidden && !self.isAway && !self.isCovered && self.rebuild == nil && !self.admission.covered
            && page.coordinator.importHost?.continuity?.isTakingPart == true
    }

    /// Whoever is looking may no longer be the one who was there.
    func forgetPlace() {
        self.page?.coordinator.placeReader?.forget()
        self.rebuild?.place = nil
        self.leftPlace = nil
    }

    private func placeToKeep(of page: Page) -> JournalPagePlace? {
        guard !self.admission.covered else { return nil }
        // It is on its way back there.
        if let place = self.rebuild?.place { return place }
        guard !self.awaitsReplacement else { return nil }
        return JournalPagePlace(
            url: page.webView.backForwardList.currentItem?.url ?? page.webView.url,
            mark: page.coordinator.placeReader?.mark
        )
    }

    /// The system wants a page back that nobody is looking at: it ended the page's process, or
    /// asked for memory. True if there was one. The next open of a page the owner had closed goes
    /// back to where it was. One that was only prepared is gone, and isn't prepared again.
    @discardableResult
    func giveUpHiddenPage(_ webView: WKWebView? = nil, because reason: StaticString) -> Bool {
        let leftPlace = self.leftPlace
        guard self.dropHiddenPage(webView, because: reason) else { return false }
        self.leftPlace = leftPlace
        return true
    }

    /// This page is about to end wherever it is, and nobody has done anything to deserve it. The
    /// next one goes back to where it was.
    func keepPlace(of webView: WKWebView) {
        guard let page = self.page, page.webView === webView else { return }
        if !self.isPageHidden { self.leftPlace = self.placeToKeep(of: page).map { ($0, page.identity) } }
        self.keepsLeftPlace = self.leftPlace != nil
    }

    /// Where the page that ended goes, for an ordinary open of the same journal by the same owner
    /// with no lock in between. It is given once.
    func takeLeftPlace(for identity: Identity, url: URL) -> JournalPagePlace? {
        defer { self.leftPlace = nil }
        guard self.page == nil, !self.admission.covered, let left = self.leftPlace,
              left.identity.journal == identity.journal, left.identity.ownerID != nil, left.identity.ownerID == identity.ownerID,
              Self.isOrdinaryOpen(url) else { return nil }
        return left.place
    }

    /// The page now loading is for a place the owner left. It stays covered until it is there.
    func reopen(at place: JournalPagePlace) {
        self.rebuild = Rebuild(place: place, hasStarted: true)
        self.reveal = .checking(ticket: .max)
    }

    /// The page has ended by itself: retired, refused or lost its process.
    func pageEnded(_ webView: WKWebView) {
        guard self.page?.webView === webView else { return }
        let leftPlace = self.keepsLeftPlace ? self.leftPlace : nil
        defer { self.leftPlace = leftPlace }
        guard !self.isPageHidden else { return self.reset() }
        self.forgetPage()
        self.loadState = .loading
        // The pane fills this in again with the journal it can reach now.
        self.previousWebMount = nil
        self.pageGeneration += 1
    }

    /// The page nobody has asked for yet can't be shown what came back for it.
    func dropAnsweredPage(_ webView: WKWebView, _ answer: JournalPreparation.Answer) {
        journalWebLog.notice(
            "prepared journal page not used: status=\(answer.status, privacy: .public) page=\(answer.isPage, privacy: .public) marker=\(answer.hasMarker, privacy: .public)"
        )
        self.dropHiddenPage(webView, because: answer.isAccepted ? "connection-changed" : answer.refusal)
    }

    /// Ends a page that no pane is showing. A page on screen has its own ways to end. False if
    /// there was no such page, or it isn't the one named.
    @discardableResult
    func dropHiddenPage(_ webView: WKWebView? = nil, because reason: StaticString) -> Bool {
        guard self.hasHiddenPage, let page = self.page, webView == nil || webView === page.webView else { return false }
        self.reset()
        self.end(page, because: reason)
        return true
    }

    /// The journal no longer accepts this device, so its page ends even while it is on screen.
    /// Nothing is left to read or to type into, and it is kept from asking before it is ended, so
    /// what was being typed isn't sent either.
    func endPage(because reason: StaticString) {
        if !self.dropHiddenPage(because: reason), let page = self.page { self.end(page, because: reason) }
        self.forgetPlace()
    }

    private func end(_ page: Page, because reason: StaticString) {
        journalWebLog.notice("kept journal page dropped: \(reason, privacy: .public)")
        self.fence.retire(page.webView)
    }

    private func forgetPage() {
        // Its pane draws the old document for a moment longer. If that was covered, it stays so,
        // and if it was out of the window, it doesn't come back.
        self.container?.pageEnded()
        self.container = nil
        self.forgetPlace()
        self.endedPreparation()
        self.start = nil
        self.keepsLeftPlace = false
        self.rebuild = nil
        self.page = nil
        self.isPageHidden = false
        self.isAway = false
        self.isFromBefore = false
        self.isLoadedForPIN = false
        self.hasStartedOver = false
        self.sizeOutOfSight = nil
        self.isClosing = false
        self.returnedURL = nil
        self.awaitsReplacement = false
        self.stalls = 0
        self.voidReveal()
        if self.isCovered { self.reveal = .shown }
    }

    private func reset() {
        self.forgetPage()
        self.loadState = .loading
        self.reloadToken = 0
        self.previousWebMount = nil
        self.lastRebuild = nil
        // A new admission each time, so nothing about the last opening carries over. A page that
        // can't come along in a move starts over in the next pane, which is still the same opening.
        if !self.admission.isMoving { self.admission = self.makeAdmission() }
    }

    /// Whatever was still being checked no longer counts.
    private func voidReveal() {
        self.check &+= 1
        self.uncovering &+= 1
        self.awaitsPlace = false
        self.revealDeadline?.cancel()
        self.revealDeadline = nil
    }

    /// A page that was given up on and then answers after all gets a limit for its picture as well.
    private func startRevealDeadline() {
        let limit = self.revealLimit
        self.revealDeadline?.cancel()
        self.revealDeadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self else { return }
            self.revealDeadline = nil
            let ticket: Int
            switch self.reveal {
            case .shown: return
            case .checking(let waiting), .stalled(let waiting): ticket = waiting
            }
            if self.page?.webView.canBeDrawn == false { return self.waitForPlace() }
            let waiting = self.uncovering
            self.stall(ticket)
            self.overdue = waiting
        }
    }
}

extension WKWebView {
    private static let corner = CGRect(x: 0, y: 0, width: 1, height: 1)

    var canBeDrawn: Bool { self.window != nil && self.bounds.contains(Self.corner) }

    /// True once the page as it is now has taken the place of its last picture. The page's own frames
    /// can't tell, because it may be given the next one before the last has arrived. A snapshot
    /// "after screen updates" is taken only once what the page has drawn since is up. One point of a
    /// corner is enough, and nothing is kept of it. It can also be taken when the page's process goes,
    /// which whoever asks is told of and has to look out for.
    ///
    /// A page that is stuck draws nothing, and then this may not return, so whoever asks needs a
    /// limit of its own.
    func hasDrawnAgain() async -> Bool {
        let corner = WKSnapshotConfiguration()
        corner.rect = Self.corner
        corner.snapshotWidth = 1
        corner.afterScreenUpdates = true
        // Of nothing at all, a snapshot is given at once.
        guard self.canBeDrawn, let picture = try? await self.takeSnapshot(configuration: corner) else { return false }
        return picture.cgImage != nil
    }
}

/// Holds the page's web view for one pane. The page can move to another pane while this one is
/// still going away, so a pane acts for the page only while the page is in it.
final class JournalWebContainer: UIView {
    var sceneLeft: () -> Void = {}
    var sceneReturned: () -> Void = {}
    /// Called often: whenever this view is laid out in a window.
    var placeFound: () -> Void = {}
    private let cover = UIView()
    private weak var observedScene: UIWindowScene?

    /// The page while the lock keeps it out of the window. It is still this view's.
    private var pageOutside: WKWebView?
    private var hasPageEnded = false
    private var loadingObservation: NSKeyValueObservation?

    var webView: WKWebView? {
        self.pageInside ?? self.pageOutside
    }

    private var pageInside: WKWebView? {
        self.subviews.lazy.compactMap { $0 as? WKWebView }.first
    }

    var isCovered = false {
        didSet {
            self.cover.isHidden = !self.isCovered
            self.bringSubviewToFront(self.cover)
            self.hideFromAssistiveTech()
            self.placePage()
        }
    }

    /// Something outside this view lies over the page: a lock, or a card about the connection.
    var isBehindCover = false {
        didSet { self.hideFromAssistiveTech() }
    }

    /// The owner has opened something of the app's on top of the resting journal.
    var isUnderPage = false

    /// The app's own lock lies over the page. The journal shows a lock page of its own then, as an
    /// open dialog, and VoiceOver goes into that however the web view is hidden. It never gets to
    /// the app's unlock button, so the page is taken out of the window instead.
    /// Under a card about the connection it stays, with the keyboard and what is being typed.
    var isBehindLock = false {
        didSet { self.placePage() }
    }

    /// Outside the window a page takes itself for hidden, so it stays while it loads and until it
    /// has checked itself. It also stays under a picker or an alert, which are found through it
    /// and have an unlock panel of their own.
    private func placePage() {
        guard !self.hasPageEnded, let webView = self.webView else { return }
        if self.isBehindLock, !self.isCovered, !webView.isLoading, !self.hasPanelAbove {
            guard webView.superview === self else { return }
            self.pageOutside = webView
            webView.removeFromSuperview()
        } else if webView === self.pageOutside {
            self.show(webView)
        }
    }

    private var hasPanelAbove: Bool {
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let controller = next as? UIViewController { return controller.presentedViewController != nil }
            responder = next
        }
        return false
    }

    /// Optional pull-down bridge kept attached to whichever `WKWebView` this container currently shows.
    weak var pullBridge: JournalPagePullBridge? {
        didSet {
            if let old = oldValue, old !== self.pullBridge {
                old.detach(owner: self)
            }
            if let webView = self.webView, !self.hasPageEnded {
                self.pullBridge?.attach(to: webView, owner: self)
            }
        }
    }

    /// Another view shows the page now, or nobody does.
    func letGoOfPage() {
        self.pullBridge?.detach(owner: self)
        self.pageOutside = nil
        self.loadingObservation = nil
    }

    /// The page is still this view's to clear away, and is never put back into the window. Ending
    /// it loads an empty document, which would look like a page that has to be there to load.
    func pageEnded() {
        self.pullBridge?.detach(owner: self)
        self.hasPageEnded = true
        self.loadingObservation = nil
    }

    /// Assistive tech must not read what can't be seen.
    private func hideFromAssistiveTech() {
        self.webView?.accessibilityElementsHidden = self.isCovered || self.isBehindCover
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.cover.frame = self.bounds
        self.cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.cover.backgroundColor = UIColor(Color.deckGround)
        self.cover.isHidden = true
        self.addSubview(self.cover)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func show(_ webView: WKWebView) {
        webView.fill(pane: self)
        // Only ever hides it. Whether a page that was kept may be read is the keeper's to say.
        if self.isCovered || self.isBehindCover { webView.accessibilityElementsHidden = true }
        self.pageOutside = nil
        self.hasPageEnded = false
        self.insertSubview(webView, belowSubview: self.cover)
        self.pullBridge?.attach(to: webView, owner: self)
        // A load can begin and end without this view being drawn again.
        self.loadingObservation = webView.observe(\.isLoading) { [weak self] _, _ in
            Task { @MainActor in self?.placePage() }
        }
    }

    /// Only the background counts. Control Center, banners and system prompts make a window
    /// inactive without leaving it, and never cover the page here.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        // The page inside may only be told of the window after this.
        self.setNeedsLayout()
        guard let scene = self.window?.windowScene, scene !== self.observedScene else { return }
        let center = NotificationCenter.default
        center.removeObserver(self)
        self.observedScene = scene
        center.addObserver(self, selector: #selector(self.leave), name: UIScene.didEnterBackgroundNotification, object: scene)
        center.addObserver(self, selector: #selector(self.comeBack), name: UIScene.willEnterForegroundNotification, object: scene)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.pageInside?.fillIfWaiting(pane: self)
        if self.window != nil { self.placeFound() }
    }

    @objc private func leave() { self.sceneLeft() }
    @objc private func comeBack() { self.sceneReturned() }
}

/// Ends a page kept behind a closed journal when the reason to keep it is gone.
struct KeptJournalPageGuard: ViewModifier {
    let keeper: JournalPageKeeper
    @Environment(AppConfig.self) private var appConfig
    @Environment(TunnelManager.self) private var tunnelManager

    func body(content: Content) -> some View {
        content
            .onChange(of: self.appConfig.deviceID) { _, _ in self.end(because: "journal-changed") }
            .onChange(of: self.appConfig.journalSendConfirmed) { _, isConfirmed in
                if !isConfirmed { self.end(because: "not-confirmed") }
            }
            // It may have been refused before this view was there to see it.
            .onChange(of: self.tunnelManager.state.asksToPairAgain, initial: true) { _, isRefused in
                if isRefused {
                    self.keeper.breakMove()
                    self.keeper.endPage(because: "refused")
                }
            }
            // Either may have changed while the page was open, with nothing hidden to end.
            .onChange(of: self.mayKeep, initial: true) { _, mayKeep in self.keeper.mayKeep = mayKeep }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                self.keeper.hadMemoryWarning = true
                self.keeper.giveUpHiddenPage(because: "memory")
            }
    }

    private var mayKeep: Bool {
        self.appConfig.journalSendConfirmed && !self.tunnelManager.state.asksToPairAgain
    }

    private func end(because reason: StaticString) {
        self.keeper.breakMove()
        self.keeper.dropHiddenPage(because: reason)
        self.keeper.forgetPlace()
    }
}

extension WKWebView {
    /// What is up in the window now belongs to a page on top of the journal, and what this one asks
    /// can't be seen in its place.
    var isUnderPage: Bool { (self.superview as? JournalWebContainer)?.isUnderPage ?? false }
}
