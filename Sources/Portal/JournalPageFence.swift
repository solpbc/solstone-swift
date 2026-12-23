// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import SolstoneSPL
import WebKit

nonisolated private let journalPageFenceLog = Logger(subsystem: "app.solstone.swift", category: "journal-web")

/// Keeps a loaded journal page off its loopback port while the app may not hold that port.
///
/// The page's cookie is scoped to `127.0.0.1`, not to a port. A page still running after its
/// bridge stopped would send that cookie to whatever listens there next, so every page is blocked
/// before the port is released, and opened again only once the port is known to be ours and the
/// cookie is back in place.
@MainActor
final class JournalPageFence {
    static let shared = JournalPageFence()

    /// What the fence needs from the view that shows a page.
    struct Handlers {
        /// A load has been handed to WebKit and has not finished.
        var isLoading: @MainActor () -> Bool = { false }
        /// The block cut into a load. The page may ask again, and may be missing files.
        var reload: @MainActor () -> Void = {}
        /// The page is being ended for good. Drop it and everything attached to it.
        var retire: @MainActor () -> Void = {}
    }

    /// One stretch of pages being kept off the port. Work begun in it ends with it.
    struct Closing: Equatable {
        fileprivate let id: UInt64
    }

    private struct Page {
        let id: UInt64
        weak var webView: WKWebView?
        let port: Int
        let handlers: Handlers
        /// Numbers this stretch of being blocked. Nil while the page may ask.
        var blockID: UInt64?
        var hasRules = false
        /// Seen to be blocked. It stays so until the page is opened.
        var isProven = false
        /// Kept behind a closed journal. Opening the port doesn't open it; `release` does.
        var isHeld = false
        /// No view shows this page any more, so it may never ask again.
        var isFinished = false
        var needsReload = false
    }

    private static let blockEverything = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#

    /// The longest a page can hold up the release of its port.
    private let proofLimit: Duration
    /// The longest a page gets to send what it saves as it is hidden.
    private let hideLimit: Duration
    private let compileRules: @MainActor () async -> WKContentRuleList?
    private let writeCookie: @MainActor (WKWebView) async -> Void
    private let portAnswers: @MainActor (Int, Duration) async -> Bool
    private var pages: [ObjectIdentifier: Page] = [:]
    private var rules: WKContentRuleList?
    private var compiling: Task<WKContentRuleList?, Never>?
    /// Set from the moment pages are to be blocked until the moment they may be opened. A page
    /// made meanwhile starts blocked.
    private var closing: Closing?
    /// Rises whenever what pages may do is decided again, so older work can tell it was overtaken.
    private var decision: UInt64 = 0
    private var lastID: UInt64 = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(
        proofLimit: Duration = .milliseconds(500),
        hideLimit: Duration = .milliseconds(500),
        compileRules: @escaping @MainActor () async -> WKContentRuleList? = JournalPageFence.compileBlockingRules,
        writeCookie: @escaping @MainActor (WKWebView) async -> Void = JournalPageFence.writeCapabilityCookie,
        portAnswers: @escaping @MainActor (Int, Duration) async -> Bool = JournalPageFence.portAnswers
    ) {
        self.proofLimit = proofLimit
        self.hideLimit = hideLimit
        self.compileRules = compileRules
        self.writeCookie = writeCookie
        self.portAnswers = portAnswers
    }

    /// Compiles the rules. A page loaded without them can only be retired, never blocked.
    @discardableResult
    func prepare() async -> Bool {
        if self.rules != nil { return true }
        let task = self.compiling ?? Task { await self.compileRules() }
        self.compiling = task
        let compiled = await task.value
        self.compiling = nil
        if self.rules == nil { self.rules = compiled }
        return self.rules != nil
    }

    func add(_ webView: WKWebView, port: Int, handlers: Handlers) {
        self.prune()
        var page = Page(id: self.nextID(), webView: webView, port: port, handlers: handlers)
        if self.closing != nil {
            page.blockID = self.nextID()
            if let rules = self.rules {
                webView.configuration.userContentController.add(rules)
                page.hasRules = true
            }
        }
        self.pages[ObjectIdentifier(webView)] = page
    }

    /// Waits until this page may ask the journal for something. False means the page was ended
    /// while it waited, so the load that was waiting must not start.
    func waitUntilOpen(_ webView: WKWebView) async -> Bool {
        let key = ObjectIdentifier(webView)
        guard let id = self.pages[key]?.id else { return true }
        while self.pages[key]?.id == id, self.isBlocked(webView) {
            await withCheckedContinuation { self.waiting.append($0) }
        }
        return self.pages[key]?.id == id
    }

    func isBlocked(_ webView: WKWebView) -> Bool {
        self.pages[ObjectIdentifier(webView)]?.blockID != nil
    }

    /// The view is gone. Something may still hold the web view, so it stays known here until it
    /// is released, and is silenced rather than opened if it is ever blocked.
    func finish(_ webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        self.pages[key]?.isFinished = true
        if self.isBlocked(webView) { self.retire(key, reason: "finished") }
    }

    /// Decides now that pages may not be opened. The blocking itself takes a moment, and by then
    /// something else may have been decided, so it is handed back what it belongs to.
    func beginClosing() -> Closing {
        self.decision &+= 1
        let closing = self.closing ?? Closing(id: self.nextID())
        self.closing = closing
        return closing
    }

    /// Keeps a page that nobody is looking at from asking for anything, whether or not the port
    /// is ours. It first gets a moment to send what it saves on being hidden.
    func hold(_ webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        guard let id = self.pages[key]?.id else { return }
        self.pages[key]?.isHeld = true
        Task {
            await self.waitForHiding(webView)
            guard let page = self.pages[key], page.id == id, page.isHeld, page.blockID == nil else { return }
            await self.blockAndProve([key])
        }
    }

    /// The page is being shown again. Returns true once it has its cookie and may ask, and false
    /// if it was ended or put away again meanwhile.
    func release(_ webView: WKWebView) async -> Bool {
        let key = ObjectIdentifier(webView)
        guard let id = self.pages[key]?.id else { return false }
        self.pages[key]?.isHeld = false
        repeat {
            guard await self.waitForPort(key, id: id) else { return false }
            let decision = self.decision
            await self.writeCookie(webView)
            guard let page = self.pages[key], page.id == id, !page.isHeld else { return false }
            guard self.decision == decision else { continue }
            if page.blockID != nil { self.unblock(key) }
            return true
        } while true
    }

    /// Waits while pages are closed. False if the page was ended or put away while it waited.
    private func waitForPort(_ key: ObjectIdentifier, id: UInt64) async -> Bool {
        while self.closing != nil, self.pages[key]?.id == id, self.pages[key]?.isHeld == false {
            await withCheckedContinuation { self.waiting.append($0) }
        }
        return self.pages[key]?.id == id && self.pages[key]?.isHeld == false
    }

    /// Ends one page for good.
    func retire(_ webView: WKWebView) {
        self.retire(ObjectIdentifier(webView), reason: "ended")
    }

    /// Blocks every page and returns once each one is shown to be blocked or has been retired.
    /// Call before releasing the port. A reply already on its way to a page still arrives.
    func block() async {
        await self.block(during: self.beginClosing())
    }

    /// With `afterHiding`, a page first gets a moment to send what it saves on being hidden.
    func block(during closing: Closing, afterHiding: Bool = false) async {
        guard self.closing == closing else { return }
        self.prune()
        guard !self.pages.isEmpty else { return }
        if afterHiding {
            let hidings = self.pages.values.filter { $0.blockID == nil && !$0.isFinished }.compactMap(\.webView).map { webView in
                Task { await self.waitForHiding(webView) }
            }
            for hiding in hidings { await hiding.value }
            // Opened again meanwhile, so the pages are wanted.
            guard self.closing == closing else { return }
        }

        await self.blockAndProve(Array(self.pages.keys))
    }

    private func blockAndProve(_ keys: [ObjectIdentifier]) async {
        var proofs: [(key: ObjectIdentifier, blockID: UInt64, task: Task<Bool, Never>)] = []
        for key in keys {
            guard let page = self.pages[key], let webView = page.webView else { continue }
            guard let rules = self.rules, !page.isFinished else {
                self.retire(key, reason: page.isFinished ? "finished" : "rules-unavailable")
                continue
            }
            if !page.hasRules {
                webView.configuration.userContentController.add(rules)
                self.pages[key]?.hasRules = true
            }
            let blockID = page.blockID ?? self.nextID()
            if page.blockID == nil {
                self.pages[key]?.blockID = blockID
                if page.handlers.isLoading() { self.pages[key]?.needsReload = true }
            }
            guard !page.isProven else { continue }
            proofs.append((key, blockID, Task { await self.showsBlocked(webView, port: page.port) }))
        }
        for proof in proofs {
            let isShown = await proof.task.value
            guard let page = self.pages[proof.key], page.blockID == proof.blockID, !page.isProven else { continue }
            if isShown {
                self.pages[proof.key]?.isProven = true
            } else {
                self.retire(proof.key, reason: "block-unproven")
            }
        }
    }

    /// There is no time left to show that a page is blocked. Ends every page not shown to be,
    /// unless pages have been opened since.
    func retireUnproven(during closing: Closing) {
        guard self.closing == closing else { return }
        self.retirePages(because: "out-of-time") { !$0.isProven }
    }

    /// Ends every page, for a pairing that is over.
    func retireAll() {
        self.retirePages(because: "pairing-ended") { _ in true }
    }

    /// The app has moved to `port`. Nothing will answer a page on another port there again.
    func retirePages(notOn port: Int) {
        self.retirePages(because: "port-changed") { $0.port != port }
    }

    private func retirePages(because reason: StaticString, where isOver: (Page) -> Bool) {
        self.decision &+= 1
        self.prune()
        for key in Array(self.pages.keys) {
            guard let page = self.pages[key], isOver(page) else { continue }
            self.retire(key, reason: reason)
        }
    }

    /// The app holds `port`, as of now. Pages on it get their cookie and then their requests
    /// back. Anything decided after this call wins, even before the returned task has begun.
    @discardableResult
    func beginOpening(port: Int) -> Task<Void, Never> {
        self.retirePages(notOn: port)
        self.closing = nil
        self.decision &+= 1
        let decision = self.decision
        return Task { await self.finishOpening(decision) }
    }

    func open(port: Int) async {
        await self.beginOpening(port: port).value
    }

    private func finishOpening(_ decision: UInt64) async {
        guard self.decision == decision else { return }
        for key in Array(self.pages.keys) {
            // Look the page up again each time: any of this can have changed during a wait.
            guard let page = self.pages[key], !page.isHeld, let blockID = page.blockID,
                  let webView = page.webView else { continue }
            await self.writeCookie(webView)
            guard self.decision == decision else { return }
            guard let current = self.pages[key], current.id == page.id, current.blockID == blockID,
                  !current.isHeld else { continue }
            self.unblock(key)
            guard self.decision == decision else { return }
        }
        self.wakeWaiting()
    }

    /// Only once the port is ours and the page's cookie is in place.
    private func unblock(_ key: ObjectIdentifier) {
        guard let page = self.pages[key], let webView = page.webView else { return }
        if let rules = self.rules { webView.configuration.userContentController.remove(rules) }
        self.pages[key]?.blockID = nil
        self.pages[key]?.hasRules = false
        self.pages[key]?.isProven = false
        self.pages[key]?.needsReload = false
        self.wakeWaiting()
        if page.needsReload { page.handlers.reload() } else { Self.recheckAccess(webView) }
    }

    private func nextID() -> UInt64 {
        self.lastID &+= 1
        return self.lastID
    }

    private func wakeWaiting() {
        let waiting = self.waiting
        self.waiting = []
        waiting.forEach { $0.resume() }
    }

    /// Blocks the page first, so nothing it runs on its way out can reach the port, then replaces
    /// its document. Stopping a load or dropping a reference would leave its scripts running.
    private func retire(_ key: ObjectIdentifier, reason: StaticString) {
        guard let page = self.pages.removeValue(forKey: key) else { return }
        journalPageFenceLog.notice("journal page retired: \(reason, privacy: .public)")
        if let webView = page.webView {
            if !page.hasRules, let rules = self.rules {
                webView.configuration.userContentController.add(rules)
            }
            page.handlers.retire()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.stopLoading()
            if let blank = URL(string: "about:blank") { webView.load(URLRequest(url: blank)) }
        }
        self.wakeWaiting()
    }

    private func prune() {
        self.pages = self.pages.filter { $0.value.webView != nil }
    }

    /// The page checks its lock as soon as it is back in view. If it was still blocked then, it
    /// is left covered with nothing due to clear it.
    private static func recheckAccess(_ webView: WKWebView) {
        webView.evaluateJavaScript("void window.solDashboardLock?.refresh?.()", completionHandler: nil)
    }

    /// Returns once the page has been told it is hidden and its own handlers have run.
    private func waitForHiding(_ webView: WKWebView) async {
        _ = await self.ask(
            webView,
            """
            if (document.visibilityState !== 'hidden') {
                await new Promise((done) => document.addEventListener('visibilitychange', done, { once: true }));
            }
            await new Promise((done) => {
                const channel = new MessageChannel();
                channel.port1.onmessage = done;
                channel.port2.postMessage(0);
            });
            return true;
            """,
            limit: self.hideLimit
        )
    }

    /// Asks from the page's own origin, without its cookie. The bridge refuses that itself,
    /// whatever the link is doing, so a page that isn't blocked gets an answer. Failing isn't
    /// enough: a listener that is dead or hangs up looks just like a block. So the app asks the
    /// same thing at the same time, and only counts the failure if the port did answer.
    private func showsBlocked(_ webView: WKWebView, port: Int) async -> Bool {
        async let answers = self.portAnswers(port, self.proofLimit)
        let failed = await self.ask(
            webView,
            """
            try {
                await fetch('/', { method: 'HEAD', cache: 'no-store', credentials: 'omit' });
                return false;
            } catch (error) {
                return error instanceof TypeError;
            }
            """,
            limit: self.proofLimit
        )
        let isAnswering = await answers
        return failed && isAnswering
    }

    /// Whether the port answers a request that carries no capability.
    private static func portAnswers(_ port: Int, within limit: Duration) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/") else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = limit / .seconds(1)
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "HEAD"
        return (try? await session.data(for: request)) != nil
    }

    /// False if the page says so, or if it doesn't answer in time. One that is suspended or gone
    /// may never answer.
    private func ask(_ webView: WKWebView, _ script: String, limit: Duration) async -> Bool {
        let asked = Task { @MainActor in
            let result = try? await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient)
            return result as? Bool ?? false
        }
        return await withCheckedContinuation { continuation in
            var continuation: CheckedContinuation<Bool, Never>? = continuation
            let finish: @MainActor (Bool) -> Void = { value in
                continuation?.resume(returning: value)
                continuation = nil
            }
            Task { @MainActor in finish(await asked.value) }
            Task { @MainActor in
                try? await Task.sleep(for: limit)
                finish(false)
            }
        }
    }

    /// Compiled again on each launch, in a temporary place, so nothing is left in the app's data.
    private static func compileBlockingRules() async -> WKContentRuleList? {
        let directory = FileManager.default.temporaryDirectory.appending(path: "journal-page-fence", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: directory) else { return nil }
        return try? await store.compileContentRuleList(
            forIdentifier: "journal-page-fence",
            encodedContentRuleList: self.blockEverything
        )
    }

    private static func writeCapabilityCookie(_ webView: WKWebView) async {
        guard let cookie = LoopbackCapability.process.httpCookie() else { return }
        await webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
    }
}
