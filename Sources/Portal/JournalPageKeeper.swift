// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Observation
import os
import SwiftUI
import UIKit
import WebKit

nonisolated private let journalPageKeeperLog = Logger(subsystem: "app.solstone.swift", category: "journal-web")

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

    let keepsPages: Bool
    var loadState: JournalWebPresentation.LoadState = .loading
    var reloadToken = 0
    var previousWebMount: InAppJournalPresentation.WebMount?
    /// Rises when a page had to be ended, so SwiftUI builds a new one.
    private(set) var pageGeneration = 0
    private(set) var admission: DashboardAdmission
    private(set) var reveal: Reveal = .shown
    /// The pane showing the page. Another one that is on its way out must not act for it.
    @ObservationIgnored private(set) var presenter: UUID?
    @ObservationIgnored private var page: Page?
    @ObservationIgnored private var isPageHidden = false
    /// The journal has been closed and its pane is on its way out. What the shell resets for the
    /// next open must not send this page anywhere.
    @ObservationIgnored private(set) var isClosing = false
    /// Where the open that brought a kept page back thinks it is. The page itself stayed put.
    @ObservationIgnored private var returnedURL: URL?
    /// How often the page has been asked since it came back and hasn't said it is ready.
    @ObservationIgnored private var stalls = 0
    /// Rises when a page is put away, so a pane that lost it to another can take it back.
    private(set) var vacancies = 0
    @ObservationIgnored private var revealDeadline: Task<Void, Never>?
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

    // MARK: - Panes

    func present(as presenter: UUID) { self.presenter = presenter }

    func journalClosed() { self.isClosing = !self.isPageHidden }

    func journalOpened() { self.isClosing = false }

    /// The pane has gone. If it was the one showing the page, and the page isn't being kept, the
    /// next open starts from nothing.
    func leave(_ presenter: UUID) {
        guard self.presenter == presenter else { return }
        self.presenter = nil
        if self.page == nil { self.reset() }
    }

    // MARK: - Pages

    func note(_ page: Page) {
        self.forgetPage()
        self.page = page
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
        guard self.keepsPages, canReturn, self.loadState == .loaded, !page.coordinator.isTornDown,
              let continuity = page.coordinator.importHost?.continuity, continuity.isTakingPart
        else {
            self.reset()
            self.pageGeneration += 1
            return false
        }
        self.isPageHidden = true
        self.isClosing = false
        self.returnedURL = nil
        self.stalls = 0
        self.voidReveal()
        // Covered from now on, so the first frame of the next open already is.
        self.reveal = .checking(ticket: .max)
        continuity.show(as: .hidden)
        // Closing the journal has always ended its unlock, and it still does.
        self.admission.revoke()
        self.admission.settingsPresented = false
        page.coordinator.presentationEnded(of: webView)
        webView.endEditing(true)
        webView.accessibilityElementsHidden = true
        webView.removeFromSuperview()
        self.fence.hold(webView)
        self.vacancies += 1
        return true
    }

    /// The page is in a pane again. It stays covered until it has its cookie and its requests
    /// back and says it has checked its own lock.
    ///
    /// Returns true if the page is to stay where it was left. An open that names a place of its
    /// own goes there instead.
    func returnToScreen(_ page: Page, for url: URL) -> Bool {
        self.isClosing = false
        guard self.page?.webView === page.webView, self.isPageHidden else { return false }
        self.isPageHidden = false
        page.webView.accessibilityElementsHidden = false
        let staysPut = Self.isOrdinaryOpen(url)
        self.returnedURL = staysPut ? url : nil
        // Only a loaded page is kept, and nothing is loading now.
        if staysPut, self.loadState != .loaded { self.loadState = .loaded }
        self.verify()
        return staysPut
    }

    /// Whether this address is only what an open asked for, while a kept page stayed where it was.
    func hasReturned(for url: URL) -> Bool { self.returnedURL == url }

    static func isOrdinaryOpen(_ url: URL) -> Bool {
        (url.path.isEmpty || url.path == "/") && url.query == nil && url.fragment == nil
    }

    /// Covers the page and asks it to check itself again.
    func verify() {
        guard let page = self.page, let continuity = page.coordinator.importHost?.continuity,
              continuity.documentID != nil else { return }
        self.voidReveal()
        // Nothing can answer this one. The real ticket is the state sent once the page may ask.
        self.reveal = .checking(ticket: .max)
        self.startRevealDeadline()
        let webView = page.webView
        let fence = self.fence
        Task { @MainActor [weak self] in
            guard await fence.release(webView), let self else { return }
            guard self.page?.webView === webView, !self.isPageHidden, self.isCovered else { return }
            self.voidReveal()
            self.reveal = .checking(ticket: continuity.show(as: .visible))
            self.startRevealDeadline()
        }
    }

    func pageSettled(_ state: JournalContinuity.Settled, answers: Int, from webView: WKWebView) {
        guard self.page?.webView === webView, !self.isPageHidden else { return }
        let ticket: Int
        switch self.reveal {
        case .shown: return
        case .checking(let waiting), .stalled(let waiting): ticket = waiting
        }
        guard answers >= ticket else { return }
        self.revealDeadline?.cancel()
        self.revealDeadline = nil
        if state == .unverified { return self.stall(ticket) }
        // `locked` is the page's own lock, on screen and holding everything else back.
        self.stalls = 0
        self.reveal = .shown
    }

    private func stall(_ ticket: Int) {
        if case .checking = self.reveal { self.stalls += 1 }
        self.reveal = .stalled(ticket: ticket)
    }

    /// The journal is within reach again, so a page that couldn't check itself can.
    func connectionReturned() {
        if case .stalled = self.reveal { self.verify() }
    }

    /// The owner pressed Try again over a page that hasn't answered. The page is asked once more
    /// first, because loading it afresh would lose anything typed into it. False means it has had
    /// that chance and should be loaded again.
    func askAgain() -> Bool {
        guard case .stalled = self.reveal, self.stalls < 2 else { return false }
        self.verify()
        return true
    }

    var isCovered: Bool { self.reveal != .shown }

    /// Another document has taken the page's place, fresh from the journal. It covers itself
    /// until it has checked its lock, as on any first open.
    func pageReplaced(in webView: WKWebView) {
        guard self.page?.webView === webView, !self.isPageHidden, self.isCovered else { return }
        self.voidReveal()
        self.reveal = .shown
    }

    /// The page has ended by itself: retired, refused or lost its process.
    func pageEnded(_ webView: WKWebView) {
        guard self.page?.webView === webView else { return }
        guard !self.isPageHidden else { return self.reset() }
        self.forgetPage()
        self.loadState = .loading
        // The pane fills this in again with the journal it can reach now.
        self.previousWebMount = nil
        self.pageGeneration += 1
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

    private func end(_ page: Page, because reason: StaticString) {
        journalPageKeeperLog.notice("kept journal page dropped: \(reason, privacy: .public)")
        self.fence.retire(page.webView)
    }

    private func forgetPage() {
        self.page = nil
        self.isPageHidden = false
        self.isClosing = false
        self.returnedURL = nil
        self.stalls = 0
        self.voidReveal()
        if self.isCovered { self.reveal = .shown }
    }

    private func reset() {
        self.forgetPage()
        self.loadState = .loading
        self.reloadToken = 0
        self.previousWebMount = nil
        // A new admission each time, so nothing about the last opening carries over.
        self.admission = self.makeAdmission()
    }

    private func voidReveal() {
        self.revealDeadline?.cancel()
        self.revealDeadline = nil
    }

    private func startRevealDeadline() {
        let limit = self.revealLimit
        self.revealDeadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self, case .checking(let ticket) = self.reveal else { return }
            self.stall(ticket)
        }
    }
}

/// Holds the page's web view for one pane. The page can move to another pane while this one is
/// still going away, so a pane acts for the page only while the page is in it.
final class JournalWebContainer: UIView {
    var webView: WKWebView? {
        self.subviews.lazy.compactMap { $0 as? WKWebView }.first
    }

    func show(_ webView: WKWebView) {
        webView.frame = self.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.addSubview(webView)
    }
}

/// Ends a page kept behind a closed journal when the reason to keep it is gone.
struct KeptJournalPageGuard: ViewModifier {
    let keeper: JournalPageKeeper
    @Environment(AppConfig.self) private var appConfig
    @Environment(TunnelManager.self) private var tunnelManager

    func body(content: Content) -> some View {
        content
            .onChange(of: self.appConfig.deviceID) { _, _ in self.keeper.dropHiddenPage(because: "journal-changed") }
            .onChange(of: self.appConfig.journalSendConfirmed) { _, isConfirmed in
                if !isConfirmed { self.keeper.dropHiddenPage(because: "not-confirmed") }
            }
            .onChange(of: self.tunnelManager.state.asksToPairAgain) { _, isRefused in
                if isRefused { self.keeper.dropHiddenPage(because: "refused") }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                self.keeper.dropHiddenPage(because: "memory")
            }
    }
}
