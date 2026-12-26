// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import SolstoneSPL
import WebKit

/// A port the app's bridge has bound, for as long as that bridge has it. A later bridge at the same
/// port is another one.
@MainActor
final class JournalBoundPort {
    let port: Int
    /// The journal behind it. A page of another one never gets the key.
    fileprivate let journal: String
    fileprivate let key: LoopbackCapability
    /// Ends the link behind the port, so that its bridge refuses everything at once. True once it
    /// has. Done when it returns.
    nonisolated let endLink: @Sendable () -> Bool
    /// The app is done with it for good. No page may use it again.
    fileprivate var isGivenUp = false

    init(port: Int, journal: String, key: LoopbackCapability, endLink: @escaping @Sendable () -> Bool) {
        self.port = port
        self.journal = journal
        self.key = key
        self.endLink = endLink
    }

    fileprivate func endLinkElsewhere() async -> Bool {
        await Task.detached(priority: .userInitiated) { [endLink] in endLink() }.value
    }
}

/// Keeps a loaded journal page off its loopback port while the app may not hold that port.
///
/// The page's cookie is scoped to `127.0.0.1`, not to a port. A page still running after its
/// bridge stopped would send that cookie to whatever listens there next, so every page is blocked
/// before the port is released, and opened again only once the port is known to be ours and the
/// cookie is back in place. The cookie is taken away for as long as the port may not be ours,
/// because a block doesn't stop everything: WebKit checks a font when its style is read, and
/// fetches it when it is first drawn. An image left until it is near the screen may do the same.
/// So what a blocked page has yet to fetch that way is held back too, until the page is opened.
@MainActor
final class JournalPageFence {
    static let shared = JournalPageFence()

    /// What the fence needs from the view that shows a page.
    struct Handlers {
        /// A load has been handed to WebKit and has not finished.
        var isLoading: @MainActor () -> Bool = { false }
        /// The block cut into a load. The page may ask again, and may be missing files.
        var reload: @MainActor () -> Void = {}
        /// The page wanted to load itself again while it was blocked, and now it can.
        var reloadInPlace: @MainActor () -> Void = {}
        /// The page is being ended for good. Drop it and everything attached to it.
        var retire: @MainActor () -> Void = {}
        /// Runs before `retire` when the page ends through no doing of the owner's or the journal's:
        /// it is at another port now, or could not be shown to be silent in time.
        var keepPlace: @MainActor () -> Void = {}
    }

    /// One stretch of pages being kept off the port. Work begun in it ends with it.
    struct Closing: Equatable {
        fileprivate let id: UInt64
    }

    /// One decision to let a kept page ask again. Putting the page away or deciding again ends it.
    struct Release {
        fileprivate let page: UInt64
        fileprivate let visit: UInt64
    }

    /// A page being asked whether it still waits for something.
    private struct Asking {
        let task: Task<Bool, Never>
        /// The ended pages it speaks for too. One that is ended later may have sent more.
        let strays: Set<UInt64>
    }

    private struct Page {
        let id: UInt64
        weak var webView: WKWebView?
        weak var store: WKHTTPCookieStore?
        let port: Int
        /// The journal it was loaded from.
        let journal: String?
        let handlers: Handlers
        /// Numbers this stretch of being blocked. Nil while the page may ask.
        var blockID: UInt64?
        var hasRules = false
        /// Seen to be blocked. It stays so until the page is opened.
        var isProven = false
        /// Has nothing left unanswered since it was blocked.
        var isQuiet = false
        /// When it last got its cookie back because it was refused.
        var lastRestore: ContinuousClock.Instant?
        /// Finding out whether it has.
        var asking: Asking?
        /// Kept behind a closed journal. Opening the port doesn't open it; a release does.
        var isHeld = false
        /// Numbers the last time this page was put away or taken out again.
        var visit: UInt64 = 0
        /// No view shows this page any more, so it may never ask again.
        var isFinished = false
        var needsReload = false
        /// It is the page that wants to be loaded again. Nothing the owner did there is to be lost by it.
        var reloadsItself = false
    }

    /// The page can't see or reach what runs here.
    private static let world = WKContentWorld.world(name: "journal-page-fence")
    /// The one address a blocked page may still ask for. See `marks`.
    nonisolated static let markPath = "/?\(UUID().uuidString.lowercased())"
    private static let blockEverything = """
        [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"^http://127\\\\.0\\\\.0\\\\.1:[0-9]+/\\\\?\(markPath.dropFirst(2))$"},"action":{"type":"ignore-previous-rules"}}]
        """

    /// The longest a page can hold up the release of its port.
    private let proofLimit: Duration
    /// How long saves already on their way may take to leave before the port is given up.
    private let drainLimit: Duration
    /// The longest a page gets to send what it saves as it is hidden.
    private let hideLimit: Duration
    /// The longest the journal gets to answer what a page had asked before the app left the front.
    private let replyLimit: Duration
    /// The shortest time between two restored cookies.
    private let restoreSpacing: Duration
    private let compileRules: @MainActor () async -> WKContentRuleList?
    /// Replaceable so a test can hold a cookie write up.
    var writeCookie: @MainActor (WKWebView, LoopbackCapability) async -> Void
    /// Replaceable so a test can hold it up. It has asked by the time it returns.
    var deleteCookie: @MainActor (WKHTTPCookieStore, @escaping @MainActor () -> Void) -> Void = JournalPageFence.deleteCapabilityCookie
    private let portAnswers: @MainActor (Int, Duration) async -> Bool
    /// Replaceable so a test can have it miss.
    var isOurs: @MainActor (Int) async -> Bool = { await LoopbackPort.isServedByThisApp($0) }
    /// Replaceable so a test can hold it up.
    var connections: @MainActor (Int) async -> Int = { await LoopbackPort.connectionsFromElsewhere(to: $0) }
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
    /// Every store the cookie may be in, those of pages that have since ended included.
    private let stores = NSHashTable<WKHTTPCookieStore>.weakObjects()
    /// The stores shown to be without the cookie since pages were last to be blocked.
    private let emptied = NSHashTable<WKHTTPCookieStore>.weakObjects()
    /// Pages that were ended. They may never ask again, whoever still holds them.
    private let retired = NSHashTable<WKWebView>.weakObjects()
    /// A page that was ended with something perhaps still waiting to be sent to its port.
    private struct Stray {
        let id: UInt64
        weak var store: WKHTTPCookieStore?
        let port: Int
    }

    private var strays: [Stray] = []
    /// The app's bridge at each port. The next one there takes its place.
    private var bridges: [Int: JournalBoundPort] = [:]
    /// iOS is about to suspend the app, so nothing waits for an answer any more.
    private var isOutOfTime = false
    /// The pairing is over, so nothing more may go to that journal.
    private var isPairingOver = false

    init(
        proofLimit: Duration = .milliseconds(500),
        drainLimit: Duration = .seconds(2),
        hideLimit: Duration = .milliseconds(500),
        replyLimit: Duration = .seconds(5),
        restoreSpacing: Duration = .seconds(10),
        compileRules: @escaping @MainActor () async -> WKContentRuleList? = JournalPageFence.compileBlockingRules,
        writeCookie: @escaping @MainActor (WKWebView, LoopbackCapability) async -> Void = JournalPageFence.writeCapabilityCookie,
        portAnswers: @escaping @MainActor (Int, Duration) async -> Bool = JournalPageFence.portAnswers
    ) {
        self.proofLimit = proofLimit
        self.drainLimit = drainLimit
        self.hideLimit = hideLimit
        self.replyLimit = replyLimit
        self.restoreSpacing = restoreSpacing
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
        var page = Page(
            id: self.nextID(), webView: webView, store: webView.configuration.websiteDataStore.httpCookieStore,
            port: port, journal: self.bridges[port]?.journal, handlers: handlers
        )
        if self.closing != nil {
            page.blockID = self.nextID()
            // It is new, and has asked for nothing.
            page.isQuiet = true
            if let rules = self.rules {
                webView.configuration.userContentController.add(rules)
                page.hasRules = true
            }
        }
        self.pages[ObjectIdentifier(webView)] = page
        let store = webView.configuration.websiteDataStore.httpCookieStore
        // A store first seen while pages are blocked has never been given the cookie.
        if self.closing != nil, !self.stores.contains(store) { self.emptied.add(store) }
        self.stores.add(store)
    }

    /// Waits until this page may ask the journal for something. False means the page was ended
    /// while it waited, so the load that was waiting must not start.
    func waitUntilOpen(_ webView: WKWebView) async -> Bool {
        let key = ObjectIdentifier(webView)
        guard let id = self.pages[key]?.id else { return !self.retired.contains(webView) }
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
        if self.closing == nil { self.emptied.removeAllObjects() }
        let closing = self.closing ?? Closing(id: self.nextID())
        self.closing = closing
        return closing
    }

    /// Keeps a page that nobody is looking at from asking for anything, whether or not the port
    /// is ours. It first gets a moment to send what it saves on being hidden.
    func hold(_ webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        guard self.pages[key] != nil else { return }
        let visit = self.nextID()
        self.pages[key]?.isHeld = true
        self.pages[key]?.visit = visit
        self.wakeWaiting()
        Task {
            await self.waitForHiding(webView)
            guard let page = self.pages[key], page.visit == visit, page.blockID == nil else { return }
            await self.blockAndProve([key])
        }
    }

    /// Decides now that the page is being shown again. It may ask only once `finish` says so.
    func beginRelease(_ webView: WKWebView) -> Release? {
        let key = ObjectIdentifier(webView)
        guard let page = self.pages[key] else { return nil }
        let visit = self.nextID()
        self.pages[key]?.isHeld = false
        self.pages[key]?.visit = visit
        return Release(page: page.id, visit: visit)
    }

    /// Returns true once the page has its cookie and may ask, and false if it was ended, put away
    /// or decided about again meanwhile.
    func finish(_ release: Release, of webView: WKWebView) async -> Bool {
        let key = ObjectIdentifier(webView)
        while self.stands(release, for: key) {
            if self.closing != nil {
                await withCheckedContinuation { self.waiting.append($0) }
                continue
            }
            let decision = self.decision
            let hasKey = await self.giveKey(to: webView)
            guard self.stands(release, for: key) else { return false }
            guard self.decision == decision else { continue }
            guard hasKey else {
                self.retire(key, reason: "no-key")
                return false
            }
            if self.pages[key]?.blockID != nil { self.unblock(key) }
            return true
        }
        return false
    }

    /// Writes the cookie for a page that isn't being opened by the fence, unless the page may not
    /// ask. The cookie is taken only from pages that are blocked already, so one written here is
    /// always there to be taken.
    func writeCookieIfOpen(_ webView: WKWebView) async {
        guard !self.isBlocked(webView), !self.retired.contains(webView) else { return }
        self.stores.add(webView.configuration.websiteDataStore.httpCookieStore)
        _ = await self.giveKey(to: webView)
    }

    /// Writes the key of the bridge that is at the page's port now. Which one that is, is looked up
    /// only here. False if there is none for it, as for a page of another journal.
    private func giveKey(to webView: WKWebView) async -> Bool {
        guard let page = self.pages[ObjectIdentifier(webView)] else { return false }
        var key = LoopbackCapability.standIn
        if let bridge = self.bridges[page.port] { key = bridge.journal == page.journal && !bridge.isGivenUp ? bridge.key : nil }
        guard let key else { return false }
        await self.writeCookie(webView, key)
        return true
    }

    /// The page was refused for want of its cookie. Writes it again. True if it may simply try
    /// again. A page that is refused with its cookie in place is refused for something else, so
    /// this helps at most once in a while.
    ///
    /// A page that is blocked asked in the moment before. It gets its cookie when it is opened, so
    /// that is what it waits for.
    func restoreCookie(of webView: WKWebView) async -> Bool {
        let key = ObjectIdentifier(webView)
        guard let page = self.pages[key], !page.isHeld else { return false }
        // Being shown again meanwhile changes nothing. Being put away does.
        let isSame = { self.pages[key].map { $0.id == page.id && !$0.isHeld } == true }
        if page.blockID != nil || self.closing != nil {
            while isSame(), self.closing != nil || self.isBlocked(webView) {
                await withCheckedContinuation { self.waiting.append($0) }
            }
            guard isSame() else { return false }
        } else {
            if let last = page.lastRestore, last.duration(to: .now) < self.restoreSpacing { return false }
            self.pages[key]?.lastRestore = .now
        }
        let decision = self.decision
        guard await self.giveKey(to: webView), let current = self.pages[key] else { return false }
        return isSame() && current.blockID == nil && self.decision == decision
    }

    /// The page is about to load itself again. While it is blocked that could only fail, and leave
    /// the owner with nothing. True if it is blocked: it is then loaded again once it is opened.
    func putOffReload(of webView: WKWebView) -> Bool {
        let key = ObjectIdentifier(webView)
        guard self.pages[key]?.blockID != nil else { return false }
        journalWebLog.notice("a blocked journal page wants to be loaded again, which has to wait")
        self.pages[key]?.reloadsItself = true
        return true
    }

    private func stands(_ release: Release, for key: ObjectIdentifier) -> Bool {
        self.pages[key]?.id == release.page && self.pages[key]?.visit == release.visit
    }

    /// Ends one page for good.
    func retire(_ webView: WKWebView) {
        self.retire(ObjectIdentifier(webView), reason: "ended")
    }

    /// Blocks every page and returns once each one is shown to be blocked or has been retired.
    /// Call before releasing the port. Whatever a page is still waiting for by then is given up.
    func block() async {
        await self.block(during: self.beginClosing())
    }

    /// With `afterHiding`, a page first gets a moment to send what it saves on being hidden, and
    /// the journal gets one to answer it.
    func block(during closing: Closing, afterHiding: Bool = false) async {
        guard self.closing == closing else { return }
        self.prune()
        if afterHiding {
            let hidings = self.pages.values.filter { $0.blockID == nil && !$0.isFinished }.compactMap(\.webView).map { webView in
                Task { await self.waitForHiding(webView) }
            }
            for hiding in hidings { await hiding.value }
            // Opened again meanwhile, so the pages are wanted.
            guard self.closing == closing else { return }
        }

        await self.blockAndProve(Array(self.pages.keys), during: closing)
        if afterHiding {
            await self.waitForReplies(during: closing)
            guard self.closing == closing else { return }
        }
        await self.emptyQueues(during: closing)
    }

    /// What the pages had asked for gets a while to be answered. Over as soon as nothing is open.
    private func waitForReplies(during closing: Closing) async {
        let deadline = ContinuousClock.now + self.replyLimit
        var quietSince = ContinuousClock.now
        while self.closing == closing, !self.isOutOfTime, !self.pages.isEmpty, ContinuousClock.now < deadline {
            for port in Set(self.pages.values.map(\.port)) where await LoopbackPort.connectionsFromElsewhere(to: port) > 0 {
                quietSince = .now
            }
            if quietSince.duration(to: .now) >= Self.quietTime { return }
            await Self.pause(for: .milliseconds(100))
        }
    }

    /// Returns once nothing that pages had asked for is still waiting, however long the journal
    /// takes to answer, or once pages are opened again. The link stays as it is.
    func waitUntilNothingWaits(during closing: Closing) async {
        var pause: Duration = .milliseconds(50)
        while self.closing == closing {
            self.prune()
            // Nobody could ask these, because their port wasn't shown to be the app's.
            let unasked = Set(self.pages.values.filter { !$0.isQuiet }.map(\.port))
            let ports = unasked.union(self.strays.map(\.port))
            guard !ports.isEmpty else { return }
            await Self.pause(for: pause)
            pause = min(pause * 2, .seconds(2))
            for port in ports {
                if !unasked.contains(port), await self.connections(port) > 0 { continue }
                await self.emptyQueue(of: port) { self.closing == closing }
            }
        }
    }

    /// iOS is about to suspend the app, and nothing after this returns is sure to run. Ends every
    /// page not shown to be blocked, and watches its port for a moment. If anything still uses the
    /// port, its link is ended too, and the bridge refuses what is left while the port is still
    /// the app's. That takes about half a second. With every page shown to be blocked and nothing
    /// waiting it takes no time.
    ///
    /// Does nothing if pages have been opened since.
    func endInTime(during closing: Closing) {
        guard self.closing == closing else { return }
        self.retireUnproven(during: closing)
        let ports = Set(self.strays.map(\.port))
        guard !ports.isEmpty else { return }
        var ended: Set<Int> = []
        let deadline = ContinuousClock.now + Self.lastLimit
        var quietSince = ContinuousClock.now
        repeat {
            let looked = ContinuousClock.now
            for port in ports where LoopbackPort.countFromElsewhere(to: port) > 0 {
                quietSince = .now
                if !ended.contains(port), self.bridges[port]?.endLink() ?? true {
                    journalWebLog.notice("time is up with something still waiting for the port, its link is ended")
                    ended.insert(port)
                }
            }
            if quietSince.duration(to: looked) >= Self.quietTime {
                self.strays.removeAll { ports.contains($0.port) }
                return
            }
            // Nothing here needs the main thread: WebKit sends from another process, and the
            // bridge answers from threads of its own.
            usleep(10_000)
        } while ContinuousClock.now < deadline
        journalWebLog.error("something may still be waiting for the port as the app is suspended")
    }

    /// The app's bridge has bound its port, and keeps it until it is given up.
    func bound(_ bridge: JournalBoundPort) {
        self.bridges[bridge.port] = bridge
        self.isPairingOver = false
    }

    /// Blocks every page, for a port that is about to be let go for good. True once nothing is
    /// waiting for it any more. If that can't be shown in a few seconds it is false, and its link
    /// has been ended. The port must then be kept. Asking again touches only what is on it.
    ///
    /// iOS can take the port of a bridge that is kept, and the next one can be given it. What is
    /// on the port is the next one's then, and the old one has nothing left to hold.
    func giveUp(_ bridge: JournalBoundPort) async -> Bool {
        let port = bridge.port
        let isCurrent = { @MainActor in self.bridges[port] === bridge }
        guard isCurrent() else { return true }
        let isFirst = !bridge.isGivenUp
        bridge.isGivenUp = true
        if isFirst { await self.block() }
        if isCurrent(), !isFirst || self.closing == nil {
            // Its pages may have been opened again meanwhile. The port goes all the same.
            self.retirePages(because: "port-given-up", decides: false) { $0.port == port }
            await self.waitForRetired()
            await self.emptyQueue(of: port, isUrgent: true, while: isCurrent)
        }
        guard isCurrent() else { return true }
        guard self.isEmpty(port) else {
            // Kept, it may only refuse.
            if !(await bridge.endLinkElsewhere()) { journalWebLog.error("the link of a port that is kept has not ended") }
            return false
        }
        self.bridges[port] = nil
        return true
    }

    private func isEmpty(_ port: Int) -> Bool {
        !self.strays.contains { $0.port == port } && !self.pages.values.contains { $0.port == port && !$0.isQuiet }
    }

    /// Returns once nothing the pages had asked for can still be sent, or after a few seconds.
    /// With pages opened again meanwhile, it leaves everything alone from that moment.
    func emptyQueues(during closing: Closing) async {
        await self.waitForRetired()
        // All at once, so that several take no longer than one.
        let queues = Set(self.pages.values.map(\.port) + self.strays.map(\.port)).map { port in
            Task { await self.emptyQueue(of: port) { self.closing == closing } }
        }
        for queue in queues { await queue.value }
    }

    /// A stopped page asks for nothing more, but what it had asked for is with WebKit's network
    /// process. Most of it is dropped there. A save marked to outlive its page isn't, even if the
    /// page is ended: if it is waiting for a free connection, it goes out whenever it gets one.
    /// By then the port has to be the app's still.
    ///
    /// It gets a while to leave by itself, unless the pairing is over. If the port is being given
    /// up, its link is then ended early, with the port still ours: the bridge answers what is in
    /// front, then what was waiting.
    /// The link carries the app's own transfers too, so the app going to the background is no reason
    /// to end it, as long as there is time left. See `endInTime`.
    private func emptyQueue(of port: Int, isUrgent: Bool = false, while isCurrent: @escaping @MainActor () -> Bool) async {
        guard !self.isEmpty(port), isCurrent() else { return }
        let began = ContinuousClock.now
        let ending = Task {
            while !Task.isCancelled, isCurrent() {
                if let bridge = self.bridges[port], bridge.isGivenUp,
                   isUrgent || self.isPairingOver || self.isOutOfTime || began.duration(to: .now) >= self.drainLimit {
                    journalWebLog.notice("the link is ended to empty the queue of its port")
                    if await bridge.endLinkElsewhere() { return }
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { ending.cancel() }
        if !self.isOutOfTime, await self.isOurs(port), isCurrent() { await self.endRequests(on: port) }

        // Ended pages have nothing to ask with. WebKit sends what is waiting as soon as a
        // connection is free, so a while without any means there is nothing.
        let hasEnded = isUrgent || self.isPairingOver || self.isOutOfTime
        let deadline = max(ContinuousClock.now, hasEnded ? began : began + self.drainLimit) + Self.endLimit
        var quietSince = ContinuousClock.now
        var known: Set<UInt64> = []
        while isCurrent() {
            let ended = Set(self.strays.filter { $0.port == port }.map(\.id))
            guard !ended.isEmpty else { return }
            // One ended since the last look gets all of that time too.
            if !ended.isSubset(of: known) { quietSince = .now }
            known = ended
            // The silence counts up to the look, not to its answer, which may come late.
            let looked = ContinuousClock.now
            if await self.connections(port) > 0 { quietSince = .now }
            // Overtaken while it looked, so what it saw says nothing about now.
            guard isCurrent() else { return }
            if quietSince.duration(to: looked) >= Self.quietTime {
                self.strays.removeAll { known.contains($0.id) }
            } else if ContinuousClock.now >= deadline {
                journalWebLog.notice("something may still be waiting for the port")
                return
            }
            await Self.pause(for: .milliseconds(25))
        }
    }

    /// How long what is left may take once the link has been ended.
    private static let endLimit: Duration = .milliseconds(700)
    private static let quietTime: Duration = .milliseconds(300)
    /// How long the last moment before a suspension may take if something is still waiting.
    private static let lastLimit: Duration = .milliseconds(1_500)

    /// WebKit asks again by itself for anything cut off without an answer, whatever blocks the
    /// page, and what is left is cut off when the bridge stops or iOS takes its listener. So each
    /// page gives it up first. The page sees it fail, as it would have, and can tell no more from
    /// that about what became of it.
    ///
    /// An answer to a page's marks means that all it had asked for before is gone.
    private func endRequests(on port: Int) async {
        // One whose old document is still there may add to the queue.
        let isAlone = !self.retired.allObjects.contains { $0.isLoading }
        let limit = self.drainLimit + Self.endLimit
        var endings: [(key: ObjectIdentifier, blockID: UInt64, asking: Asking)] = []
        for (key, page) in self.pages where page.port == port {
            guard page.isProven, !page.isQuiet, let blockID = page.blockID, let webView = page.webView else { continue }
            // Another close may be asking already, and stopping the page again would cut that off.
            if let asking = page.asking {
                endings.append((key, blockID, asking))
                continue
            }
            webView.stopLoading()
            let task = Task {
                let began = ContinuousClock.now
                let isDone = await self.ask(webView, Self.marks(port: port, limit: limit), limit: limit) {
                    self.pages[key]?.blockID == blockID
                }
                if !isDone {
                    // Close to the limit means that the page said nothing at all.
                    let waited = Int(began.duration(to: .now) / .milliseconds(1))
                    journalWebLog.notice("a journal page could not say that it waits for nothing: ms=\(waited, privacy: .public)")
                }
                return isDone
            }
            // Pages with the same store share its queue.
            let strays = isAlone ? self.strays.filter { $0.port == port && $0.store != nil && $0.store === page.store } : []
            let asking = Asking(task: task, strays: Set(strays.map(\.id)))
            self.pages[key]?.asking = asking
            endings.append((key, blockID, asking))
        }
        for ending in endings {
            let isDone = await ending.asking.task.value
            guard let page = self.pages[ending.key], page.blockID == ending.blockID, !page.isQuiet else { continue }
            self.pages[ending.key]?.asking = nil
            guard isDone else { self.retire(ending.key, reason: "requests-open", keepsPlace: true); continue }
            self.pages[ending.key]?.isQuiet = true
            self.strays.removeAll { ending.asking.strays.contains($0.id) }
        }
    }

    /// With `closing`, the port is being given up, so the cookie goes too. Not for a page that is
    /// only put away: the port is ours, and other pages are using the cookie.
    private func blockAndProve(_ keys: [ObjectIdentifier], during closing: Closing? = nil) async {
        var proofs: [(key: ObjectIdentifier, blockID: UInt64, task: Task<Bool, Never>)] = []
        for key in keys {
            guard let page = self.pages[key], let webView = page.webView else { continue }
            guard let rules = self.rules, !page.isFinished else {
                self.retire(key, reason: page.isFinished ? "finished" : "rules-unavailable", keepsPlace: !page.isFinished)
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
            proofs.append((key, blockID, Task { await self.showsBlocked(webView, port: page.port) { self.pages[key]?.blockID == blockID } }))
        }
        for proof in proofs {
            let isShown = await proof.task.value
            guard let page = self.pages[proof.key], page.blockID == proof.blockID, !page.isProven else { continue }
            if isShown {
                self.pages[proof.key]?.isProven = true
            } else {
                self.retire(proof.key, reason: "block-unproven", keepsPlace: true)
            }
        }
        guard let closing, self.closing == closing else { return }
        // Only now, with the port still the app's. A request sent just before the block would be
        // refused by the app's own bridge if its cookie were gone, and a page that is refused loads
        // itself again, with all that was typed into it.
        // In a task of its own: the check that finds the journal gone gives the port up from a task it
        // has just cancelled, where the stream would end at once, as if the time were up.
        await Task { for await _ in self.takeCookies(during: closing) where self.hasTakenCookies { break } }.value
        // Opened again meanwhile, so the cookie is wanted.
        guard self.closing == closing else { return }
        self.retirePages(because: "cookie-unproven", decides: false) { !self.isWithoutCookie($0) }
    }

    private var hasTakenCookies: Bool { self.stores.allObjects.allSatisfy(self.emptied.contains) }

    private func isWithoutCookie(_ page: Page) -> Bool {
        guard let webView = page.webView else { return true }
        return self.emptied.contains(webView.configuration.websiteDataStore.httpCookieStore)
    }

    /// Asks every store to drop the cookie before it returns, so one written later is never the
    /// one that is taken. Yields as each has done so, and ends when there is no more time.
    private func takeCookies(during closing: Closing) -> AsyncStream<Void> {
        let (taken, continuation) = AsyncStream.makeStream(of: Void.self)
        for store in self.stores.allObjects where !self.emptied.contains(store) {
            self.deleteCookie(store) { [weak self, weak store] in
                if let self, let store, self.closing == closing { self.emptied.add(store) }
                continuation.yield()
            }
        }
        continuation.yield()
        Task { [proofLimit] in
            try? await Task.sleep(for: proofLimit)
            continuation.finish()
        }
        return taken
    }

    /// A page that was ended still has its old document for a moment, and what that had asked for.
    func waitForRetired() async {
        let deadline = ContinuousClock.now + self.proofLimit
        while self.retired.allObjects.contains(where: { $0.isLoading }), ContinuousClock.now < deadline {
            await Self.pause(for: .milliseconds(5))
        }
    }

    /// Waits also in a task that has been cancelled, where a plain sleep would return at once.
    private static func pause(for duration: Duration) async {
        await Task.detached { try? await Task.sleep(for: duration) }.value
    }

    /// There is no time left to show that a page is blocked. Ends every page not shown to be,
    /// unless pages have been opened since.
    func retireUnproven(during closing: Closing) {
        guard self.closing == closing else { return }
        self.isOutOfTime = true
        // Too late to hear whether it is gone, but not to ask.
        _ = self.takeCookies(during: closing)
        self.retirePages(because: "out-of-time") { !$0.isProven || !$0.isQuiet || !self.isWithoutCookie($0) }
    }

    /// Ends every page, for a pairing that is over.
    func retireAll() {
        self.isPairingOver = true
        self.retirePages(because: "pairing-ended", keepsPlace: false) { _ in true }
    }

    /// The app has moved to `port`. Nothing will answer a page on another port there again.
    func retirePages(notOn port: Int) {
        self.retirePages(because: "port-changed") { $0.port != port }
    }

    private func retirePages(
        because reason: StaticString, decides: Bool = true, keepsPlace: Bool = true, where isOver: (Page) -> Bool
    ) {
        if decides { self.decision &+= 1 }
        self.prune()
        for key in Array(self.pages.keys) {
            guard let page = self.pages[key], isOver(page) else { continue }
            self.retire(key, reason: reason, keepsPlace: keepsPlace)
        }
    }

    /// The app holds `port`, as of now. Pages on it get their cookie and then their requests
    /// back. Anything decided after this call wins, even before the returned task has begun.
    @discardableResult
    func beginOpening(port: Int) -> Task<Void, Never> {
        self.retirePages(notOn: port)
        self.closing = nil
        self.isOutOfTime = false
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
            let hasKey = await self.giveKey(to: webView)
            guard self.decision == decision else { return }
            guard let current = self.pages[key], current.id == page.id, current.blockID == blockID,
                  !current.isHeld else { continue }
            guard hasKey else {
                self.retire(key, reason: "no-key")
                continue
            }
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
        self.pages[key]?.isQuiet = false
        self.pages[key]?.asking = nil
        self.pages[key]?.needsReload = false
        self.pages[key]?.reloadsItself = false
        // After the rules are gone, so what was held back can be fetched.
        webView.evaluateJavaScript(Self.giveBack, in: nil, in: Self.world, completionHandler: nil)
        self.wakeWaiting()
        if page.needsReload {
            page.handlers.reload()
        } else if page.reloadsItself {
            page.handlers.reloadInPlace()
        } else {
            Self.recheckAccess(webView)
        }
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
    private func retire(_ key: ObjectIdentifier, reason: StaticString, keepsPlace: Bool = false) {
        guard let page = self.pages.removeValue(forKey: key) else { return }
        journalWebLog.notice("journal page retired: \(reason, privacy: .public)")
        if let webView = page.webView {
            if !page.hasRules, let rules = self.rules {
                webView.configuration.userContentController.add(rules)
            }
            self.retired.add(webView)
            if keepsPlace { page.handlers.keepPlace() }
            page.handlers.retire()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.stopLoading()
            if let blank = URL(string: "about:blank") { webView.load(URLRequest(url: blank)) }
        }
        self.noteStray(page)
        self.wakeWaiting()
    }

    private func prune() {
        self.pages.values.filter { $0.webView == nil }.forEach(self.noteStray)
        self.pages = self.pages.filter { $0.value.webView != nil }
    }

    /// The page is gone, and something of it may not be. While the port is the app's that is as it
    /// should be, so nothing is done about it until the port is given up.
    private func noteStray(_ page: Page) {
        guard !page.isQuiet else { return }
        // It takes the place of an earlier one, so nothing seen or asked before now speaks for it.
        self.strays.removeAll { $0.port == page.port && $0.store === page.store }
        self.strays.append(Stray(id: self.nextID(), store: page.store, port: page.port))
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
    ///
    /// It holds back what would get past the block first, and counts for nothing if any is left.
    private func showsBlocked(_ webView: WKWebView, port: Int, while isCurrent: @escaping @MainActor () -> Bool) async -> Bool {
        // Nothing goes to a port that isn't shown to be the app's. One look can miss it.
        var isOurs = await self.isOurs(port)
        if !isOurs, isCurrent() { isOurs = await self.isOurs(port) }
        guard isOurs else { return false }
        async let answers = self.answers(port, while: isCurrent)
        let failed = await self.ask(
            webView,
            Self.holdBack + """
            try {
                await fetch('/', { method: 'HEAD', cache: 'no-store', credentials: 'omit' });
                return false;
            } catch (error) {
                return error instanceof TypeError;
            }
            """,
            limit: self.proofLimit,
            while: isCurrent
        )
        let isAnswering = await answers
        return failed && isAnswering
    }

    private func answers(_ port: Int, while isCurrent: @MainActor () -> Bool) async -> Bool {
        guard isCurrent() else { return false }
        return await self.portAnswers(port, self.proofLimit)
    }

    /// Takes the fonts nothing has drawn yet, and the images nothing has scrolled to, out of the
    /// page. Neither shows, so nothing on it moves. A frame can't be looked into, so a page with
    /// one can't be shown to be blocked.
    private static let holdBack = """
        if (window.length > 0) { return false; }
        const undrawn = () => {
            document.documentElement.getBoundingClientRect();
            return [...document.fonts].filter((font) => font.status === 'unloaded');
        };
        const bare = (family) => family.replace(/^["']|["']$/g, '').toLowerCase();
        const families = new Set(undrawn().map((font) => bare(font.family)));
        const held = (globalThis.heldBack ??= { fonts: [], images: [] });
        const holdFonts = (owner) => {
            for (let index = owner.cssRules.length - 1; index >= 0; index -= 1) {
                const rule = owner.cssRules[index];
                if (rule instanceof CSSFontFaceRule) {
                    if (!families.has(bare(rule.style.getPropertyValue('font-family')))) { continue; }
                    held.fonts.push([owner, index, rule.cssText]);
                    owner.deleteRule(index);
                } else if (rule.styleSheet) {
                    holdFonts(rule.styleSheet);
                } else if (rule.cssRules && !(rule instanceof CSSStyleRule)) {
                    holdFonts(rule);
                }
            }
        };
        if (families.size > 0) { [...document.styleSheets, ...document.adoptedStyleSheets].forEach(holdFonts); }
        for (const image of document.querySelectorAll('img[loading="lazy" i]')) {
            if (image.complete) { continue; }
            held.images.push([image, image.getAttribute('src'), image.getAttribute('srcset')]);
            image.removeAttribute('srcset');
            image.removeAttribute('src');
        }
        if (undrawn().length > 0) { return false; }

        """

    private static let giveBack = """
        (() => {
            const held = globalThis.heldBack;
            globalThis.heldBack = undefined;
            for (const [owner, index, text] of held?.fonts.reverse() ?? []) {
                owner.insertRule(text, Math.min(index, owner.cssRules.length));
            }
            for (const [image, src, srcset] of held?.images ?? []) {
                // The page may have given it another picture since.
                if (image.hasAttribute('src') || image.hasAttribute('srcset')) { continue; }
                if (srcset !== null) { image.setAttribute('srcset', srcset); }
                if (src !== null) { image.setAttribute('src', src); }
            }
        })()
        """

    /// Joins the back of the page's queues, while the port is the app's. An answer means that all
    /// in front has been sent, and WebKit doesn't send a save twice. WebKit keeps a queue of its
    /// own for requests without credentials, so there is one for each. The bridge answers both by
    /// itself. If there is none in time, WebKit is first made to drop them.
    ///
    /// A page still waiting for its first document has only that one load to give up.
    private static func marks(port: Int, limit: Duration) -> String {
        """
        const address = 'http://127.0.0.1:\(port)';
        if (location.origin !== address) { return true; }
        const signal = AbortSignal.timeout(\(Int(limit / .milliseconds(1)) - 100));
        const mark = (credentials) => fetch(address + '\(Self.markPath)', {
            method: 'HEAD', mode: 'same-origin', credentials, cache: 'no-store', redirect: 'error',
            referrerPolicy: 'no-referrer', priority: 'low', signal,
        });
        const results = await Promise.allSettled([mark('same-origin'), mark('omit')]);
        // The answer to this comes after WebKit has dropped what was given up.
        await globalThis.cookieStore?.getAll();
        return results.every((result) => result.status === 'fulfilled');
        """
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
    private func ask(
        _ webView: WKWebView,
        _ script: String,
        limit: Duration,
        while isCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        let asked = Task { @MainActor in
            // It runs later than it was made. A page that was opened meanwhile, and may be in view,
            // is left alone.
            guard isCurrent() else { return false }
            let result = try? await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: Self.world)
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

    private static func deleteCapabilityCookie(_ store: WKHTTPCookieStore, done: @escaping @MainActor () -> Void) {
        // Whatever its value, it is found by its name and address.
        guard let cookie = LoopbackCapability.fresh().httpCookie() else { return done() }
        store.delete(cookie) { done() }
    }

    private static func writeCapabilityCookie(_ webView: WKWebView, key: LoopbackCapability) async {
        guard let cookie = key.httpCookie() else { return }
        await webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
    }
}
