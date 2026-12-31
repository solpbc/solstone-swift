// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneSPL
import SwiftUI
import WebKit
import XCTest
@testable import solstone_swift

/// The scene of another window. The system asks any scene that goes to the background for things
/// a plain object doesn't have, so this passes those on to a real one.
private final class OtherScene: NSObject {
    private let scene: UIScene

    init(like scene: UIScene) { self.scene = scene }

    override func forwardingTarget(for selector: Selector!) -> Any? { self.scene }
}

@MainActor
final class JournalPageKeeperTests: XCTestCase {
    /// Speaks the handshake, asks for things all the time, and has a place to type.
    private static let page = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head><body style="height:4000px"><textarea id="draft"></textarea><input type="search" id="journal-search-query"><script>
        window.marker = 1 + Math.random();
        window.answerWith = sessionStorage.getItem('answerWith') ?? 'content';
        window.told = [];
        // The number of each time it was told that it is on screen.
        window.shownAs = [];
        const host = window.solstoneJournalHost;
        let count = 0;
        let availability = host.continuity.availability;
        const say = (type, more) => host.send({ type, id: type + count, version: 1, session: host.continuity.session, sequence: ++count, ...more });
        // What the app last said: with the document, in its answer to `ready` or in a message. Only
        // something newer counts, as on the journal's own page.
        window.lastSaid = host.continuity;
        const learn = (state) => { if (state.sequence > window.lastSaid.sequence) window.lastSaid = state; };
        // More than one word is said one after the other.
        const settle = (sequence) => {
            for (const state of (window.answerWith ?? '').split(' ').filter(Boolean)) say('continuity.settled', { answers: sequence, state });
        };
        window.settle = settle;
        addEventListener('solstone-journal-continuity', ({ detail }) => {
            window.told.push(detail.visibility);
            window.last = detail.sequence;
            learn(detail);
            // A connection coming or going isn't the page being shown again.
            const isShown = detail.visibility === 'visible' && detail.availability === availability;
            availability = detail.availability;
            if (isShown) { window.shownAs.push(detail.sequence); fetch('/seen'); settle(detail.sequence); }
        });
        say('continuity.ready').then((state) => {
            window.isReady = true;
            learn(state);
            settle(state.sequence);
            if (state.visibility === 'visible') { window.shownAs.push(state.sequence); fetch('/seen'); }
        });
        setInterval(() => fetch('/ping').catch(() => {}), 50);
        new EventSource('/events');
        </script></body></html>
        """

    @MainActor
    @Observable
    final class Shell {
        var isOpen = true
        var isOpenAbove = false
        var scenePhase: ScenePhase = .active
        /// Whether anything ends a kept page once there is no more reason to keep it.
        var isGuarded = true
        var path = "/"
        var openID = UUID()
        var joinRequest: PendingSocialJoinState.OpenRequest?
        var preparation: JournalPreparation?
        let keeper: JournalPageKeeper
        let location = JournalWebReconnectLocation()
        @ObservationIgnored let pending = PendingJournalOpenState()
        @ObservationIgnored let nav = ShellNavModel()
        @ObservationIgnored let checks = InviteChecks()
        @ObservationIgnored private(set) lazy var invites = PendingSocialJoinState(
            store: MemoryHeldSocialJoinStore(), probeStatus: { [checks = self.checks] _ in await checks.answer() }
        )

        @ObservationIgnored var letsGoOfInvites = true

        init(keeper: JournalPageKeeper) { self.keeper = keeper }

        func letGoOfInvite(at path: String) {
            self.path = path
            self.joinRequest = nil
        }

        func open(_ path: String = "/") {
            self.path = path
            self.openID = UUID()
            self.keeper.journalOpened()
            self.nav.noteJournalNavigation()
            self.isOpen = true
        }

        /// The order the app's own shell does it in.
        func close() {
            self.isOpen = false
            self.keeper.journalClosed()
            self.path = "/"
            self.location.reset()
        }
    }

    @MainActor
    final class InviteChecks {
        private(set) var count = 0

        func answer() -> SocialJoinCapabilityStatus {
            self.count += 1
            return .supported
        }
    }

    private struct ShellView: View {
        let shell: Shell

        var body: some View {
            ZStack {
                if self.shell.isOpen { self.pane }
                if self.shell.isOpenAbove { self.pane }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { if self.shell.isGuarded { Color.clear.modifier(KeptJournalPageGuard(keeper: self.shell.keeper)) } }
            .background {
                if let preparation = self.shell.preparation {
                    InAppJournalView(
                        sharedReconnectLocation: self.shell.location,
                        sharedPageKeeper: self.shell.keeper,
                        preparation: preparation
                    )
                }
            }
            .environment(\.scenePhase, self.shell.scenePhase)
        }

        private var pane: some View {
            InAppJournalView(
                presentation: .detail,
                path: self.shell.path,
                socialJoinRequest: self.shell.joinRequest,
                openID: self.shell.openID,
                sharedReconnectLocation: self.shell.location,
                sharedPageKeeper: self.shell.keeper,
                onInviteSettled: { _, path in
                    if self.shell.letsGoOfInvites { self.shell.letGoOfInvite(at: path) }
                }
            )
        }
    }

    @MainActor
    private final class Stage {
        let server: FenceServer
        let shell: Shell
        let tunnel: TunnelManager
        let appConfig: AppConfig
        let window: UIWindow
        var keeper: JournalPageKeeper { self.shell.keeper }

        init(page: String, takesPart: Bool, keeper: JournalPageKeeper, isOpen: Bool) async throws {
            let server = try FenceServer(page: page)
            server.saysItWaits = takesPart
            self.server = server
            let port = try await server.start()
            let confirmation = JournalSendConfirmationStore.memory()
            let credentials = PairingCredentialStore(
                confirmationStore: confirmation, loadPairing: { nil }, savePairing: { _ in }, deletePairing: {}
            )
            let appConfig = AppConfig(confirmationStore: confirmation, store: credentials)
            appConfig.seedUITestPairing(deviceID: "journal-page-keeper-test")
            self.appConfig = appConfig
            let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
            self.tunnel = tunnel
            tunnel.forceConnected(port: Int(port), via: .lan)
            let shell = Shell(keeper: keeper)
            shell.isOpen = isOpen
            tunnel.forceNetworkStatus(isSatisfied: true, isWiFi: true)
            self.shell = shell
            let root = ShellView(shell: shell)
                .environment(appConfig)
                .environment(tunnel)
                .environment(PairFlowRouter())
                .environment(DiagnosticLog())
                .environment(shell.pending)
                .environment(shell.invites)
                .environment(shell.nav)
                .environment(ConnectionSyncModel(clock: SystemObserverClock()) {
                    ConnectionSyncInputs(
                        tunnelState: tunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                        confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
                    )
                })
                .environment(ConnectionStallMonitor(
                    store: InMemoryConnectionStallStore(), clock: SystemConnectionStallClock(), credentials: credentials
                ))
            let controller = UIHostingController(rootView: root)
            let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                self.window = UIWindow(windowScene: scene)
            } else {
                self.window = UIWindow(frame: frame)
            }
            self.window.frame = frame
            self.window.rootViewController = controller
            self.window.makeKeyAndVisible()
        }

        /// What Home does when a connection is up: reads the journal's status over it, once.
        func readStatus() {
            guard let identity = self.appConfig.sharedSources.currentIdentity, let active = self.tunnel.activeConnection else { return }
            self.appConfig.tilePins.update(
                identity: identity, connection: .init(identity: identity, port: active.port, epoch: active.epoch)
            )
        }

        /// The same address, reached again after the connection was lost.
        func reconnect() {
            guard let port = self.tunnel.activeConnection?.port else { return }
            self.tunnel.forceConnected(port: port, via: .lan)
            self.readStatus()
        }

        func end() {
            self.window.isHidden = true
            self.window.rootViewController = nil
            JournalPageFence.shared.retireAll()
            self.server.stop()
        }

        var webViews: [WKWebView] { Self.webViews(in: self.window) }

        private static func webViews(in view: UIView) -> [WKWebView] {
            ((view as? WKWebView).map { [$0] } ?? []) + view.subviews.flatMap(self.webViews(in:))
        }
    }

    // MARK: - Close and open again

    func testClosingAndOpeningAgainShowsTheSamePageAsItWasLeft() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        _ = try await webView.evaluateJavaScript("document.getElementById('draft').value = 'not sent'; scrollTo(0, 900); 0")

        for _ in 0..<2 {
            stage.shell.close()
            try await self.waitUntil { stage.keeper.hasHiddenPage && JournalPageFence.shared.isBlocked(webView) }
            XCTAssertTrue(stage.keeper.hasHiddenPage)
            XCTAssertTrue(stage.webViews.isEmpty)
            XCTAssertTrue(webView.accessibilityElementsHidden)
            let isAsking = try await self.isAsking(stage.server)
            XCTAssertFalse(isAsking, "a closed page kept asking")

            let asked = stage.server.total
            stage.shell.open()
            try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
            XCTAssertTrue(stage.webViews.first === webView)
            XCTAssertFalse(stage.keeper.isCovered)
            XCTAssertEqual(stage.keeper.loadState, .loaded)
            try await self.waitUntil { stage.server.total > asked }
            XCTAssertEqual(stage.server.cookies.dropFirst(asked).first, true, "it asked before it had its cookie")
        }
        let kept = try await webView.evaluateJavaScript("[marker, document.getElementById('draft').value, Math.round(scrollY)].join()") as? String
        XCTAssertEqual(kept, "\(marker),not sent,900")
        XCTAssertEqual(stage.server.loads(of: "/"), 1, "the page was loaded again")
        let told = try await webView.evaluateJavaScript("told.join()") as? String
        XCTAssertEqual(told, "hidden,visible,hidden,visible")
    }

    func testAnOpenThatNamesAPlaceGoesThereAndTheNextOrdinaryOpenStaysThere() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }

        stage.shell.open("/app/import/")
        try await self.waitUntil { webView.url?.path == "/app/import" && stage.keeper.loadState == .loaded && !stage.keeper.isCovered }
        XCTAssertEqual(webView.url?.path, "/app/import")
        XCTAssertFalse(stage.keeper.isCovered)
        XCTAssertTrue(stage.webViews.first === webView)

        try await self.waitForReady(webView)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.open()
        try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
        XCTAssertEqual(webView.url?.path, "/app/import", "closing sent the page somewhere")
        XCTAssertEqual(stage.keeper.loadState, .loaded)
        XCTAssertEqual(stage.server.loads(of: "/app/import/"), 1)
        XCTAssertEqual(stage.server.loads(of: "/"), 1)
    }

    func testThePageThatWasLeftIsNeverSeenOnTheWayToAnother() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage && JournalPageFence.shared.isBlocked(webView) }

        stage.shell.open("/app/slow/")
        try await self.waitUntil { stage.server.loads(of: "/app/slow/") == 1 }
        // The other page is on its way for a second. The one that was left is still loaded.
        for _ in 0..<10 {
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            XCTAssertTrue(container.isCovered)
            XCTAssertTrue(webView.accessibilityElementsHidden)
            try await Task.sleep(for: .milliseconds(50))
        }
        let left = try await webView.evaluateJavaScript("[marker, told.join()].join()") as? String
        XCTAssertEqual(left, "\(marker),hidden", "the page that was left was told it is shown")

        try await self.waitUntil { webView.url?.path == "/app/slow" && !stage.keeper.isCovered && !webView.accessibilityElementsHidden }
        XCTAssertEqual(webView.url?.path, "/app/slow")
        XCTAssertFalse(stage.keeper.isCovered)
        XCTAssertFalse(webView.accessibilityElementsHidden)
        try await self.waitForReady(webView)
        let started = try await webView.evaluateJavaScript("solstoneJournalHost.continuity.visibility") as? String
        XCTAssertEqual(started, "visible")
    }

    func testAnOpenThatNamesAPlaceWithinThePageKeepsThePage() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.open("/#add")
        try await self.waitUntil { webView.url?.fragment == "add" && !stage.keeper.isCovered }
        XCTAssertEqual(webView.url?.fragment, "add")
        XCTAssertFalse(stage.keeper.isCovered)
        let kept = try await webView.evaluateJavaScript("marker") as? Double
        XCTAssertEqual(kept, marker)
        XCTAssertEqual(stage.server.loads(of: "/"), 1)
    }

    /// The order that matters is the one within a single turn, before any task has begun.
    func testAPagePutAwayAgainAtOnceAsksForNothing() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage && JournalPageFence.shared.isBlocked(webView) }
        try await Task.sleep(for: .milliseconds(700))

        let gate = CookieGate()
        gate.hold()
        defer { gate.restore() }
        let page = try XCTUnwrap(stage.keeper.page)
        let asked = stage.server.total
        for _ in 0..<3 {
            Self.takeOut(page, of: stage.keeper)
            XCTAssertTrue(stage.keeper.keep(webView, canReturn: true))
        }
        gate.open()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(stage.server.total, asked, "a closed page asked for something")
        XCTAssertTrue(JournalPageFence.shared.isBlocked(webView))
        var told = try await webView.evaluateJavaScript("told.join()") as? String
        XCTAssertEqual(told, "hidden")

        // Out, away and out again, with the first release still waiting for its cookie.
        gate.hold()
        let container = Self.takeOut(page, of: stage.keeper)
        try await self.waitUntil { gate.waiting == 1 }
        XCTAssertTrue(stage.keeper.keep(webView, canReturn: true))
        XCTAssertEqual(stage.server.total, asked)
        let second = Self.takeOut(page, of: stage.keeper)
        // Without a window there is nothing to see, and then the page stays covered.
        stage.window.addSubview(second)
        defer { second.removeFromSuperview() }
        try await self.waitUntil { gate.waiting == 2 }
        XCTAssertTrue(second.isCovered)
        XCTAssertNil(container.webView)
        gate.open()
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(second.isCovered)
        told = try await webView.evaluateJavaScript("told.join()") as? String
        XCTAssertEqual(told, "hidden,visible", "it was told more than once")
        XCTAssertEqual(stage.server.cookies.dropFirst(asked).allSatisfy { $0 }, true)
    }

    /// Stands in for the pane, so nothing is left to when SwiftUI updates.
    @discardableResult
    private static func takeOut(_ page: JournalPageKeeper.Page, of keeper: JournalPageKeeper) -> JournalWebContainer {
        let container = JournalWebContainer(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        container.show(page.webView)
        keeper.show(in: container)
        _ = keeper.returnToScreen(page, for: URL(string: "http://127.0.0.1/")!, wouldLoad: false)
        return container
    }

    @MainActor
    private final class CookieGate {
        private let write = JournalPageFence.shared.writeCookie
        private var isOpen = true
        private var held: [CheckedContinuation<Void, Never>] = []
        private(set) var waiting = 0
        private var untilHeld: Int?

        init() {
            JournalPageFence.shared.writeCookie = { [write] webView, key in
                self.untilHeld = self.untilHeld.map { $0 - 1 }
                if !self.isOpen || self.untilHeld == 0 {
                    self.waiting += 1
                    await withCheckedContinuation { self.held.append($0) }
                }
                await write(webView, key)
            }
        }

        func hold() {
            self.isOpen = false
            self.waiting = 0
        }

        /// Holds one write alone, counted from the next.
        func holdOnly(_ number: Int) {
            self.untilHeld = number
            self.waiting = 0
        }

        func open() {
            self.isOpen = true
            self.untilHeld = nil
            let held = self.held
            self.held = []
            held.forEach { $0.resume() }
        }

        func restore() {
            self.open()
            JournalPageFence.shared.writeCookie = self.write
        }
    }

    func testAPageThatTakesNoPartIsNotKept() async throws {
        let stage = try await self.stage(page: "<!doctype html><script>window.marker = 1 + Math.random(); window.isReady = true;</script>")
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        stage.shell.close()
        try await self.waitUntil { stage.webViews.isEmpty }
        XCTAssertFalse(stage.keeper.hasHiddenPage)
        stage.shell.open()
        let (next, nextMarker) = try await self.readyPage(on: stage)
        XCTAssertFalse(next === webView)
        XCTAssertNotEqual(nextMarker, marker)
        XCTAssertFalse(stage.keeper.isCovered)
    }

    /// The journal has refused this device, or the owner no longer confirms that it is theirs.
    func testAPageOfAJournalThatIsNoLongerTheirsIsNotKept() async throws {
        for change in ["refused", "not confirmed"] {
            for moment in ["while open", "once closed"] {
                let name = "\(change) \(moment)"
                let stage = try await self.stage()
                defer { stage.end() }
                let (webView, _) = try await self.readyPage(on: stage)
                func lose() {
                    if change == "refused" { stage.tunnel.forceRefusedForTesting() } else { stage.appConfig.journalSendConfirmed = false }
                }
                if moment == "while open" {
                    lose()
                    try await Task.sleep(for: .milliseconds(100))
                    stage.shell.close()
                } else {
                    stage.shell.close()
                    try await self.waitUntil { stage.keeper.hasHiddenPage }
                    lose()
                }
                // Neither the app's keeper nor the page itself has any use of it from here.
                try await self.waitUntil { stage.keeper.page == nil && webView.navigationDelegate == nil }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertNil(stage.keeper.page, name)
                XCTAssertFalse(stage.keeper.hasHiddenPage, name)
                XCTAssertFalse(stage.keeper.hasLeftPlace, name)
                XCTAssertNil(webView.navigationDelegate, name)
                XCTAssertNil(webView.window, name)
            }
        }
    }

    func testAPageOpenedForAnInviteIsNotKept() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let coordinator = try XCTUnwrap(webView.navigationDelegate as? JournalWebView.Coordinator)
        coordinator.isKeepable = false
        stage.shell.close()
        try await self.waitUntil { stage.webViews.isEmpty }
        XCTAssertFalse(stage.keeper.hasHiddenPage)
        XCTAssertTrue(coordinator.isTornDown)
    }

    /// The lock and the cards about the connection lie over the page, which stays where it is.
    /// SwiftUI's own hiding stops at a web view, so assistive tech could still be given the page.
    /// The lock also takes the keyboard. A card about the connection doesn't, because a page may
    /// save when its field is left, and put the old words back if it can't.
    func testAPageBehindANativeCoverIsHiddenAndKeepsWhatIsBeingTyped() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        for (cover, isOlder) in [("locked", false), ("expired", false), ("failed", false), ("locked", true), ("expired", true), ("failed", true)] {
            let stage = try await self.stage(page: isOlder ? Self.olderPage : Self.page, takesPart: !isOlder, keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: preference) }))
            defer { stage.end() }
            await stage.keeper.admission.unlock()
            let (webView, _) = try await self.readyPage(on: stage)
            try await self.waitUntil { !stage.keeper.isCovered && !webView.accessibilityElementsHidden }
            XCTAssertFalse(webView.accessibilityElementsHidden, "\(cover): it couldn't be read while it was shown")
            XCTAssertTrue(Self.isTouched(webView, in: stage.window), "\(cover): it couldn't be tapped while it was shown")
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            _ = try await webView.evaluateJavaScript("""
                const draft = document.getElementById('draft');
                draft.value = 'half typed';
                draft.addEventListener('blur', () => { draft.value = 'put back'; });
                draft.focus();
                0
                """)
            webView.becomeFirstResponder()
            XCTAssertTrue(Self.holdsKeyboard(webView), "\(cover): it never had the keyboard, so losing it shows nothing")

            switch cover {
            case "locked": stage.keeper.admission.deviceLocked()
            case "expired":
                stage.keeper.admission.away(at: .now.addingTimeInterval(-86_400))
                stage.keeper.admission.returned()
                XCTAssertTrue(stage.keeper.admission.covered, "the unlock didn't run out")
            default: stage.keeper.loadState = .error(message: "made up")
            }
            try await self.waitUntil { webView.accessibilityElementsHidden }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(webView.accessibilityElementsHidden, "\(cover): it could be read through the cover")
            XCTAssertEqual(Self.holdsKeyboard(webView), cover == "failed", "\(cover): the keyboard")
            XCTAssertEqual(webView.window == nil, cover != "failed", "\(cover): VoiceOver goes into the page's own lock dialog as long as the page is in the window")
            let draft = "document.getElementById('draft').value"
            if cover == "failed" {
                let words = try await webView.evaluateJavaScript(draft) as? String
                XCTAssertEqual(words, "half typed", "the card cost the owner what was being typed")
                webView.endEditing(true)
                try await Task.sleep(for: .milliseconds(200))
                let left = try await webView.evaluateJavaScript(draft) as? String
                XCTAssertEqual(left, "put back", "leaving the field did nothing here, so this shows nothing")
            } else {
                let left = try await webView.evaluateJavaScript(draft) as? String
                XCTAssertEqual(left, "put back", "\(cover): the page never heard that its field was left")
            }
            XCTAssertFalse(Self.isTouched(webView, in: stage.window), "\(cover): it could be tapped through the cover")
            XCTAssertFalse(stage.keeper.isCovered, "\(cover): the page's own cover hid it, so this shows nothing")
            XCTAssertTrue(container.webView === webView, "\(cover): its pane lost it")
            XCTAssertEqual(stage.webViews, cover == "failed" ? [webView] : [], "\(cover): another web view is in the window")

            guard cover == "locked" else { continue }
            // Two covers at once: lifting one of them doesn't uncover the page.
            stage.keeper.loadState = .error(message: "made up")
            try await Task.sleep(for: .milliseconds(100))
            await stage.keeper.admission.unlock()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(stage.keeper.admission.covered)
            XCTAssertTrue(webView.accessibilityElementsHidden, "unlocking uncovered it behind the other card")
            stage.keeper.loadState = .loaded
            try await self.waitUntil { !webView.accessibilityElementsHidden && Self.isTouched(webView, in: stage.window) }
            XCTAssertFalse(webView.accessibilityElementsHidden, "it stayed hidden with nothing over it")
            XCTAssertTrue(Self.isTouched(webView, in: stage.window), "it couldn't be tapped with nothing over it")
            XCTAssertEqual(stage.server.loads(of: "/"), 1)
        }
    }

    /// The page is out of the window under the device lock. It has to come back as it was, at the
    /// size the pane has by then, and to be in sight when it must ask for the PIN.
    func testThePageComesBackAsItWasAfterTheDeviceLock() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var hasPasscode = true
        let preference = DashboardLockPreference(directory: directory, capability: { (hasPasscode, nil) }) { _ in true }
        await preference.setEnabled(true)
        for isOlder in [false, true] {
            hasPasscode = true
            preference.refresh()
            let stage = try await self.stage(page: isOlder ? Self.olderPage : Self.page, takesPart: !isOlder, keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: preference) }))
            defer { stage.end() }
            await stage.keeper.admission.unlock()
            let (webView, _) = try await self.readyPage(on: stage)
            try await self.waitUntil { !stage.keeper.isCovered && webView.window != nil && Self.isTouched(webView, in: stage.window) }
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            _ = try await webView.evaluateJavaScript("document.body.style.height = '4000px'; scrollTo(0, 900); 0")
            try await Task.sleep(for: .milliseconds(200))
            let look = "[marker, Math.round(scrollY), innerWidth, innerHeight, document.visibilityState].join()"
            let before = try await webView.evaluateJavaScript(look) as? String
            XCTAssertEqual(before?.contains(",900,"), true, "it never scrolled, so this shows less than it says")

            for round in 1...3 {
                stage.keeper.admission.deviceLocked()
                try await self.waitUntil { webView.window == nil }
                XCTAssertNil(webView.window, "round \(round)")
                XCTAssertTrue(container.webView === webView, "round \(round): its pane lost it")
                XCTAssertTrue(stage.webViews.isEmpty, "round \(round): another web view is in the window")
                await stage.keeper.admission.unlock()
                try await self.waitUntil { webView.window != nil && Self.isTouched(webView, in: stage.window) }
                XCTAssertTrue(webView.superview === container, "round \(round): it stayed away after the unlock")
                XCTAssertTrue(Self.isTouched(webView, in: stage.window), "round \(round): it couldn't be tapped after the unlock")
                XCTAssertFalse(webView.accessibilityElementsHidden, "round \(round)")
                XCTAssertEqual(webView.frame, container.bounds, "round \(round)")
            }
            var after: String?
            for _ in 0..<100 {
                after = try await webView.evaluateJavaScript(look) as? String
                if after == before { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(after, before)
            XCTAssertEqual(stage.server.loads(of: "/"), 1)

            // The device's passcode is taken away while it is locked, so the journal's PIN takes over.
            // This page never confirms it, so the cover of the handoff stays.
            guard !isOlder else { continue }
            _ = try await webView.callAsyncJavaScript("""
                window.solDashboardLock = { deviceUnlockVersion: 1, deviceState() { throw new Error('made up'); }, deviceScreenLocked() {} };
                await solstoneJournalHost.send({ type: 'dashboardLock.policy', id: 'p', version: 1, pinEnabled: true, timeoutSeconds: 300 });
                """, contentWorld: .page)
            stage.keeper.admission.deviceLocked()
            try await self.waitUntil { webView.window == nil }
            XCTAssertNil(webView.window)
            hasPasscode = false
            preference.refresh()
            try await self.waitUntil { stage.keeper.admission.pinHandoffPending && webView.window != nil }
            XCTAssertTrue(stage.keeper.admission.pinHandoffPending)
            XCTAssertTrue(stage.keeper.admission.covered)
            XCTAssertNotNil(webView.window, "the page that has to ask for the PIN can't be seen")
        }
    }

    /// With the lock on, every page starts behind it, and an older one may have a PIN of its own on
    /// top. It is in the window until it has checked itself, and neither may end at the card for a
    /// page that doesn't answer.
    func testAPageThatStartsOrReturnsBehindTheDeviceLockIsReadyAfterTheUnlock() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        for isOlder in [false, true] {
            let stage = try await self.stage(page: isOlder ? Self.olderPage : Self.page, takesPart: !isOlder, keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: preference) }))
            defer { stage.end() }
            try await self.waitUntil { stage.webViews.first?.superview is JournalWebContainer }
            let container = try XCTUnwrap(stage.webViews.first?.superview as? JournalWebContainer)
            let webView = try XCTUnwrap(container.webView)
            try await self.waitForReady(webView)
            let marker = try await webView.evaluateJavaScript("marker") as? Double
            XCTAssertTrue(stage.keeper.admission.covered)
            try await self.waitUntil { !stage.keeper.isCovered && webView.window == nil }
            XCTAssertFalse(stage.keeper.isCovered, "it never got to check itself")
            XCTAssertNil(webView.window, "it stayed in reach of VoiceOver behind the lock")

            // Away and back: it has to be in the window to check itself, and out again after.
            let scene = try XCTUnwrap(stage.window.windowScene)
            NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
            XCTAssertTrue(container.isCovered)
            XCTAssertTrue(webView.superview === container, "it would take itself for hidden and never answer")
            if isOlder { stage.server.lock = .pin }
            NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
            XCTAssertTrue(container.isCovered, "it was shown before anything was known of its lock")
            try await self.waitUntil { (!container.isCovered && webView.window == nil) || self.isStalled(stage.keeper) }
            XCTAssertFalse(self.isStalled(stage.keeper), "it didn't answer behind the lock")
            XCTAssertFalse(container.isCovered)
            XCTAssertNil(webView.window)

            // The pane is closed and opened behind the lock too.
            if !isOlder {
                stage.shell.close()
                try await self.waitUntil { stage.keeper.hasHiddenPage }
                XCTAssertNil(container.webView, "a pane that has gone still holds the page")
                stage.shell.open()
                try await self.waitUntil { !stage.keeper.hasHiddenPage && !stage.keeper.isCovered && webView.window == nil }
                XCTAssertFalse(stage.keeper.isCovered)
                XCTAssertNil(webView.window)
            }

            await stage.keeper.admission.unlock()
            try await self.waitUntil { webView.window != nil && Self.isTouched(webView, in: stage.window) }
            XCTAssertNotNil(webView.window)
            XCTAssertTrue(Self.isTouched(webView, in: stage.window), "it couldn't be tapped after the unlock")
            let now = try await webView.evaluateJavaScript("marker") as? Double
            XCTAssertEqual(now, marker, "it was loaded again")
            if isOlder {
                let asksForPIN = try await webView.evaluateJavaScript("root.hasAttribute('data-dashboard-covered') && screen.open") as? Bool
                XCTAssertEqual(asksForPIN, true, "the device's unlock opened a journal that asks for its own PIN")
            }
        }
    }

    /// The old pane may be drawn once more before it goes. A page that has ended under the lock
    /// must not come back into the window with that, whatever ended it.
    func testAPageThatEndsBehindTheDeviceLockNeverComesBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        for (end, isOlder) in [("at once", false), ("refused", false), ("refused", true), ("another port", false), ("another port", true)] {
            let name = "\(end), older: \(isOlder)"
            let stage = try await self.stage(page: isOlder ? Self.olderPage : Self.page, takesPart: !isOlder, keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: preference) }))
            defer { stage.end() }
            await stage.keeper.admission.unlock()
            let (webView, _) = try await self.readyPage(on: stage)
            try await self.waitUntil { !stage.keeper.isCovered && webView.window != nil }
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            stage.keeper.admission.deviceLocked()
            try await self.waitUntil { webView.window == nil }
            XCTAssertNil(webView.window, name)

            var other: FenceServer?
            defer { other?.stop() }
            switch end {
            case "at once": stage.keeper.endPage(because: "refused")
            case "refused": stage.tunnel.forceRefusedForTesting()
            default:
                let server = try FenceServer(page: isOlder ? Self.olderPage : Self.page)
                server.saysItWaits = !isOlder
                server.delay = 0.5
                other = server
                stage.tunnel.forceConnected(port: Int(try await server.start()), via: .lan)
            }
            if end != "at once" {
                try await self.waitUntil {
                    XCTAssertNil(webView.window, "\(name): it came back before it had ended")
                    return stage.keeper.page?.webView !== webView
                }
            }
            XCTAssertFalse(stage.keeper.page?.webView === webView, name)
            // Unlocked and drawn before the pane has been taken away.
            container.isBehindLock = false
            container.isCovered = false
            XCTAssertNil(webView.superview, "\(name): the ended page is back in the window")
            await stage.keeper.admission.unlock()
            for _ in 0..<40 {
                XCTAssertNil(webView.window, "\(name): the ended page came back later")
                try await Task.sleep(for: .milliseconds(20))
            }

            guard let other else { continue }
            // The page that takes its place is an ordinary one, and usable.
            try await self.waitUntil { stage.webViews.count == 1 && stage.keeper.loadState == .loaded && !stage.keeper.isCovered }
            let next = try XCTUnwrap(stage.webViews.first, name)
            XCTAssertFalse(next === webView, name)
            try await self.waitUntil { Self.isTouched(next, in: stage.window) }
            XCTAssertTrue(Self.isTouched(next, in: stage.window), name)
            XCTAssertEqual(other.loads(of: "/"), 1, name)
        }
    }

    /// Loading while the lock is up, the first time and again: the page is in the window until it is
    /// done, and out of it after, with no more than the load itself to say so.
    func testAPageThatLoadsBehindTheDeviceLockLeavesTheWindowWhenItIsDone() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        for isOlder in [false, true] {
            let stage = try await self.stage(page: isOlder ? Self.olderPage : Self.page, takesPart: !isOlder, keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: preference) }), isOpen: false)
            defer { stage.end() }
            stage.server.delay = 0.7
            stage.shell.open()
            for load in 1...2 {
                if load == 2 { stage.keeper.reloadToken += 1 }
                try await self.waitUntil { stage.webViews.first?.isLoading == true }
                let webView = try XCTUnwrap(stage.webViews.first, "older: \(isOlder), load \(load): a page that is loading isn't in the window")
                XCTAssertTrue(webView.isLoading, "older: \(isOlder), load \(load)")
                XCTAssertTrue(stage.keeper.admission.covered)
                try await self.waitUntil { !webView.isLoading && !stage.keeper.isCovered && webView.window == nil }
                XCTAssertFalse(webView.isLoading)
                XCTAssertNil(webView.window, "older: \(isOlder), load \(load): it stayed in the window")
                XCTAssertFalse(self.isStalled(stage.keeper), "older: \(isOlder), load \(load)")
                XCTAssertEqual(stage.server.loads(of: "/"), load, "older: \(isOlder)")
            }
            await stage.keeper.admission.unlock()
            try await self.waitUntil { stage.webViews.first.map { Self.isTouched($0, in: stage.window) } == true }
            XCTAssertEqual(stage.webViews.count, 1)
            XCTAssertFalse(stage.keeper.isCovered)
        }

        // The same without anything that draws the pane again.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let container = JournalWebContainer(frame: window.bounds)
        try XCTUnwrap(window.rootViewController?.view).addSubview(container)
        container.isBehindLock = true
        let bare = WKWebView(frame: .zero)
        bare.loadHTMLString("<p>made up</p>", baseURL: nil)
        container.show(bare)
        XCTAssertTrue(bare.superview === container, "it has only begun to load")
        try await self.waitUntil { !bare.isLoading && bare.superview == nil }
        XCTAssertNil(bare.superview, "nothing took it out of the window once it had loaded")
        XCTAssertTrue(container.webView === bare)
    }

    /// The unlock panel over a picker or an alert finds its window through the page.
    func testThePageStaysUnderAnAlertBehindTheDeviceLock() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: preference) }))
        defer { stage.end() }
        await stage.keeper.admission.unlock()
        let (webView, _) = try await self.readyPage(on: stage)
        try await self.waitUntil { !stage.keeper.isCovered && webView.window != nil }
        let scene = try XCTUnwrap(stage.window.windowScene)
        var top = try XCTUnwrap(stage.window.rootViewController)
        while let next = top.presentedViewController { top = next }
        let alert = UIAlertController(title: "made up", message: nil, preferredStyle: .alert)
        top.present(alert, animated: false)
        try await self.waitUntil { alert.viewIfLoaded?.window != nil }
        let windows = scene.windows.count
        stage.keeper.admission.deviceLocked()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNotNil(webView.window, "the panel over the alert can't be found without the page")
        XCTAssertEqual(scene.windows.count, windows + 1, "nothing covers the alert")
        await stage.keeper.admission.unlock()
        try await self.waitUntil { scene.windows.count == windows }
        XCTAssertEqual(scene.windows.count, windows)
        XCTAssertNotNil(webView.window)
        alert.dismiss(animated: false)
    }

    /// The journal stops accepting this device while its page is open and a field is half typed. The
    /// page saves whenever that field is left or the page goes away, as the journal's own do.
    func testAPageOfAJournalThatRefusesThisDeviceEndsAndSavesNothing() async throws {
        for (change, isOlder) in [("the field is left", false), ("refused", false), ("the field is left", true), ("refused", true)] {
            let stage = try await self.stage(page: isOlder ? Self.olderPage : Self.page, takesPart: !isOlder)
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            try await self.waitUntil { !stage.keeper.isCovered }
            _ = try await webView.evaluateJavaScript("""
                const draft = document.getElementById('draft');
                const save = (why) => fetch('/save?' + why, { method: 'PUT', keepalive: true, body: draft.value }).catch(() => {});
                draft.addEventListener('blur', () => save('blur'));
                draft.addEventListener('change', () => save('change'));
                addEventListener('pagehide', () => save('pagehide'));
                document.addEventListener('visibilitychange', () => save('visibility'));
                draft.focus();
                draft.value = 'made up words';
                0
                """)
            webView.becomeFirstResponder()
            XCTAssertTrue(Self.holdsKeyboard(webView), "it never had the keyboard, so losing it shows nothing")
            XCTAssertEqual(stage.server.saves("/save"), 0)
            guard change == "refused" else {
                webView.endEditing(true)
                try await self.waitUntil { stage.server.saves("/save") > 0 }
                XCTAssertGreaterThan(stage.server.saves("/save"), 0, "leaving the field saves nothing here, so the rest shows nothing")
                continue
            }

            stage.tunnel.forceRefusedForTesting()
            try await self.waitUntil { stage.webViews.isEmpty && stage.keeper.page == nil }
            XCTAssertTrue(stage.webViews.isEmpty, "the page is still there")
            XCTAssertNil(stage.keeper.page)
            XCTAssertFalse(stage.keeper.hasLeftPlace, "its place or words were kept for another visit")
            XCTAssertFalse(Self.holdsKeyboard(stage.window), "the keyboard is still up")
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(stage.server.saves("/save"), 0, "what was being typed was sent")
            XCTAssertTrue(stage.webViews.isEmpty, "another page was made while the journal refuses this device")
            XCTAssertEqual(stage.server.loads(of: "/"), 1, "the page was loaded again while the journal refuses this device")
            let left = try await webView.evaluateJavaScript("[location.href, document.querySelector('textarea')?.value ?? ''].join()") as? String
            XCTAssertEqual(left, "about:blank,", "its words are still in the old page")

            // Accepted again, it starts over.
            stage.tunnel.forceConnected(port: Int(stage.server.port), via: .lan)
            let (next, nextMarker) = try await self.readyPage(on: stage)
            XCTAssertFalse(next === webView)
            XCTAssertNotEqual(nextMarker, marker)
            let words = try await next.evaluateJavaScript("document.getElementById('draft').value") as? String
            XCTAssertEqual(words, "", "the words came back with the new page")
        }
    }

    /// The refusal came while no view was there to see it change.
    func testAPageKeptFromBeforeARefusalEndsWhenItsGuardComes() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.isGuarded = false
        try await Task.sleep(for: .milliseconds(200))
        stage.tunnel.forceRefusedForTesting()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(stage.keeper.page?.webView === webView, "something else saw the refusal, so this shows nothing")
        stage.shell.isGuarded = true
        try await self.waitUntil { stage.keeper.page == nil }
        XCTAssertNil(stage.keeper.page, "a page of a journal that refuses this device was kept")
        XCTAssertFalse(stage.keeper.hasLeftPlace)
    }

    /// The pane a page moves to is made before it is given a size. Laid out at that, the page would
    /// be seen as a sliver.
    func testAPageKeepsItsSizeUntilItsNewPaneHasOne() {
        let old = CGRect(x: 0, y: 0, width: 628, height: 1376)
        let first = JournalWebContainer(frame: old)
        let webView = WKWebView()
        first.show(webView)
        XCTAssertEqual(webView.frame, old)

        let second = JournalWebContainer()
        second.show(webView)
        XCTAssertEqual(webView.frame.size, old.size, "it was given the size of a pane that has none")
        second.frame = CGRect(x: 0, y: 0, width: 593, height: 1100)
        second.layoutIfNeeded()
        XCTAssertEqual(webView.frame, second.bounds)
        second.frame.size.width = 400
        second.layoutIfNeeded()
        XCTAssertEqual(webView.frame, second.bounds, "it no longer follows its pane")
    }

    /// A journal with a PIN takes its page's content away while it can't check the lock.
    func testThePlaceComesBackFromBehindTheJournalsOwnLock() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let reader = try self.reader(of: webView)
        _ = try await webView.evaluateJavaScript("""
            document.head.insertAdjacentHTML('beforeend', '<style>html[\(JournalPlaceReader.cover)] body { height: 0 !important; overflow: hidden }</style>');
            scrollTo(0, 2500); 0
            """)
        try await self.waitUntil { reader.mark?.scrollY == 2500 }

        for _ in 0..<2 {
            _ = try await webView.evaluateJavaScript("document.documentElement.toggleAttribute('\(JournalPlaceReader.cover)', true); 0")
            try await self.waitUntil { reader.mark?.scrollY == 0 }
            XCTAssertEqual(reader.mark?.scrollY, 0, "the covered page kept its place, so this shows nothing")
            _ = try await webView.evaluateJavaScript("document.documentElement.toggleAttribute('\(JournalPlaceReader.cover)', false); 0")
            try await self.waitUntil { reader.mark?.scrollY == 2500 }
            XCTAssertEqual(reader.mark?.scrollY, 2500)
        }
    }

    /// Home tucked away and brought back, or a tablet turned and turned back.
    func testThePlaceComesBackWithTheWidthItWasAt() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let reader = try self.reader(of: webView)
        // The wider page ends long before the place on the narrow one.
        _ = try await webView.evaluateJavaScript("""
            document.head.insertAdjacentHTML('beforeend', '<style>@media (min-width: 600px) { body { height: 1200px !important } }</style>');
            scrollTo(0, 2500); 0
            """)
        try await self.waitUntil { reader.mark?.scrollY == 2500 }
        let settled = Duration.milliseconds(JournalPlaceReader.settleTime + 200)

        for _ in 0..<2 {
            stage.window.frame.size.width = 800
            try await self.waitUntil { (reader.mark?.scrollY ?? .infinity) < 500 }
            XCTAssertLessThan(try XCTUnwrap(reader.mark?.scrollY), 500, "the wider page wasn't shorter")
            try await Task.sleep(for: settled)
            stage.window.frame.size.width = 390
            try await self.waitUntil { reader.mark?.scrollY == 2500 }
            XCTAssertEqual(reader.mark?.scrollY, 2500)
        }

        // Somewhere else by then, so that is the place.
        stage.window.frame.size.width = 800
        try await self.waitUntil { (reader.mark?.scrollY ?? .infinity) < 500 }
        try await Task.sleep(for: settled)
        _ = try await webView.evaluateJavaScript("scrollTo(0, 100); 0")
        try await self.waitUntil { reader.mark?.scrollY == 100 }
        stage.window.frame.size.width = 390
        try await Task.sleep(for: settled)
        let place = try await webView.evaluateJavaScript("Math.round(scrollY)") as? Int
        XCTAssertEqual(place, 100, "it went back although the owner had moved")
    }

    /// A page can come into a view that is covered already, and two covers can lie over it.
    func testAPageThatComesUnderACoverIsNotReadOut() {
        let container = JournalWebContainer()
        container.isBehindCover = true
        let webView = WKWebView()
        container.show(webView)
        XCTAssertTrue(webView.accessibilityElementsHidden, "it could be read when it came")
        container.isCovered = true
        container.isBehindCover = false
        XCTAssertTrue(webView.accessibilityElementsHidden, "it could be read through the page's own cover")
        container.isBehindCover = true
        container.isCovered = false
        XCTAssertTrue(webView.accessibilityElementsHidden, "it could be read behind the lock or a card")
        container.isBehindCover = false
        XCTAssertFalse(webView.accessibilityElementsHidden)
    }

    func testClosingEndsTheUnlockOfAKeptPage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: preference) }))
        defer { stage.end() }
        await stage.keeper.admission.unlock()
        let (webView, _) = try await self.readyPage(on: stage)
        XCTAssertTrue(stage.keeper.admission.admitted)
        try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        XCTAssertTrue(stage.keeper.hasHiddenPage)
        XCTAssertFalse(stage.keeper.admission.admitted)
        stage.shell.open()
        try await self.waitUntil { !stage.keeper.isCovered && webView.window == nil }
        XCTAssertFalse(stage.keeper.isCovered, "a page that comes back behind the lock never got to check itself")
        XCTAssertNil(webView.window, "a kept page came back in reach of VoiceOver behind the lock")
        XCTAssertFalse(stage.keeper.hasHiddenPage, "it counts as put away while its pane is open")
        XCTAssertTrue(stage.keeper.admission.covered, "a kept page came back unlocked")

        // What was noted behind the unlock ended with it, so a page that dies now starts over.
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        try Self.loseProcess(of: webView)
        try await self.waitUntil { stage.keeper.page == nil }
        stage.shell.open()
        await stage.keeper.admission.unlock()
        try await self.waitUntil { stage.webViews.count == 1 && stage.keeper.loadState == .loaded && !stage.keeper.isCovered }
        let next = try XCTUnwrap(stage.webViews.first)
        try await self.waitForReady(next)
        let back = try await next.evaluateJavaScript(Self.whereItIs) as? String
        XCTAssertEqual(back, "/,,0,0,0")
    }

    // MARK: - A window that changes shape

    private func unlockedStage() async throws -> (Stage, WKWebView, Double) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        let keeper = JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: preference) })
        let stage = try await self.stage(keeper: keeper, isOpen: false)
        await stage.keeper.admission.unlock()
        // A view with a name, so there is a place to keep or to lose.
        stage.shell.open("/app/home/")
        let (webView, marker) = try await self.readyPage(on: stage)
        // As strict as it can be set: any time away ends the unlock.
        stage.keeper.admission.interval = 0
        XCTAssertTrue(stage.keeper.admission.admitted)
        return (stage, webView, marker)
    }

    func testAWindowThatChangesShapeKeepsThePageAndItsUnlock() async throws {
        let (stage, webView, marker) = try await self.unlockedStage()
        defer { stage.end() }
        stage.keeper.beginMove()
        stage.shell.isOpen = false
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        XCTAssertTrue(stage.keeper.hasHiddenPage)
        XCTAssertTrue(stage.keeper.isCovered, "the page could be seen before it had checked its lock")
        stage.shell.isOpen = true
        try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
        XCTAssertTrue(stage.webViews.first === webView)
        let kept = try await webView.evaluateJavaScript("marker") as? Double
        XCTAssertEqual(kept, marker)
        XCTAssertTrue(stage.keeper.admission.admitted, "changing shape asked for the unlock again")

        try await self.waitUntil { !stage.keeper.admission.isMoving }
        XCTAssertFalse(stage.keeper.admission.isMoving)
        XCTAssertTrue(stage.keeper.admission.admitted)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        XCTAssertFalse(stage.keeper.admission.admitted, "closing no longer ended the unlock")
    }

    /// The new pane can take the page before the old one goes, and the old one going isn't leaving.
    func testAnOldPaneThatGoesLastDoesNotEndTheUnlock() async throws {
        let (stage, webView, _) = try await self.unlockedStage()
        defer { stage.end() }
        stage.keeper.beginMove()
        stage.shell.isOpenAbove = true
        try await Task.sleep(for: .milliseconds(200))
        stage.shell.isOpen = false
        try await self.waitUntil { !stage.keeper.admission.isMoving }
        XCTAssertTrue(stage.webViews.first === webView)
        XCTAssertTrue(stage.keeper.admission.admitted)
        stage.keeper.admission.returned(at: .now.addingTimeInterval(3600))
        XCTAssertTrue(stage.keeper.admission.admitted, "the pane that went was still counted as time away")
    }

    func testADeviceThatLocksBetweenPanesEndsTheUnlockAtOnce() async throws {
        for name in [UIApplication.protectedDataWillBecomeUnavailableNotification, UIScene.didEnterBackgroundNotification] {
            let (stage, _, _) = try await self.unlockedStage()
            defer { stage.end() }
            let scene = stage.window.windowScene
            XCTAssertNotNil(scene)
            stage.keeper.beginMove()
            stage.shell.isOpen = false
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            XCTAssertTrue(stage.keeper.admission.admitted)
            NotificationCenter.default.post(name: name, object: scene)
            XCTAssertFalse(stage.keeper.admission.admitted, "\(name.rawValue) went unnoticed between panes")
            stage.shell.isOpen = true
            try await self.waitUntil { !stage.keeper.hasHiddenPage }
            XCTAssertTrue(stage.keeper.admission.covered)
        }
    }

    func testClosingRightAfterTheWindowChangedShapeStillEndsTheUnlock() async throws {
        let (stage, _, _) = try await self.unlockedStage()
        defer { stage.end() }
        stage.keeper.beginMove()
        stage.shell.isOpen = false
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.isOpen = true
        try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        XCTAssertFalse(stage.keeper.admission.admitted, "the unlock outlasted the owner closing the journal")
    }

    /// The request for it goes once the journal is there, or every new pane would ask for it again.
    /// At rest that is at once. A journal that was opened over Home lets go of it when the window
    /// changes shape.
    func testAnAcceptedInviteIsNotOpenedAgainInTheNextPane() async throws {
        let invite = "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared/3lbkxqpbsmt2c"
        let path = try XCTUnwrap(SocialJoinLink.joinPath(for: invite))
        for rests in [true, false] {
            let stage = try await self.stage()
            defer { stage.end() }
            stage.shell.letsGoOfInvites = rests
            _ = try await self.readyPage(on: stage)
            stage.shell.joinRequest = .init(spaceRef: invite)
            stage.shell.open()
            try await self.waitUntil { stage.webViews.first?.url?.query?.hasPrefix("join=") == true }
            XCTAssertEqual(stage.shell.joinRequest == nil, rests)
            let (webView, marker) = try await self.readyPage(on: stage)
            try await self.waitUntil { !stage.keeper.isCovered }
            _ = try await webView.evaluateJavaScript("document.getElementById('draft').value = 'not sent'; 0")

            let asked = stage.server.total
            stage.shell.letGoOfInvite(at: path)
            stage.keeper.beginMove()
            stage.shell.isOpen = false
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            stage.shell.isOpen = true
            try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
            XCTAssertTrue(stage.webViews.first === webView)
            let kept = try await webView.evaluateJavaScript("[marker, document.getElementById('draft').value].join()") as? String
            XCTAssertEqual(kept, "\(marker),not sent")
            XCTAssertFalse(Self.asked(of: stage.server, since: asked).contains(SocialJoinLink.journalPath), "the invite was opened again")
        }
    }

    /// It is looked for when the journal is opened, and the window changing shape doesn't open it.
    func testAnInvitePutOffIsNotCheckedAgainInTheNextPane() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        try await self.waitUntil { !stage.keeper.isCovered }
        _ = try await webView.evaluateJavaScript("document.getElementById('draft').value = 'not sent'; 0")
        XCTAssertTrue(stage.shell.invites.enqueueJoin(
            spaceRef: "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared/3lbkxqpbsmt2c"
        ))

        stage.keeper.beginMove()
        stage.shell.isOpen = false
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.isOpen = true
        try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
        XCTAssertEqual(stage.shell.checks.count, 0)
        XCTAssertTrue(stage.webViews.first === webView)
        let kept = try await webView.evaluateJavaScript("[marker, document.getElementById('draft').value].join()") as? String
        XCTAssertEqual(kept, "\(marker),not sent")

        // Put away behind something else, and opened there without the shell's own open.
        try await self.waitUntil { !stage.keeper.admission.isMoving }
        XCTAssertTrue(stage.keeper.hasCarriedPage)
        stage.keeper.breakMove()
        stage.shell.isOpen = false
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.isOpen = true
        try await self.waitUntil { stage.shell.checks.count == 1 }
        XCTAssertEqual(stage.shell.checks.count, 1, "the journal was opened again, and the invite wasn't looked for")
    }

    /// The old pane went as part of the move, so it left the unlock alone, and there is no new one.
    func testClosingBetweenPanesEndsTheUnlockAtOnce() async throws {
        let (stage, webView, _) = try await self.unlockedStage()
        defer { stage.end() }
        stage.keeper.beginMove()
        stage.shell.isOpen = false
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        XCTAssertTrue(stage.keeper.admission.admitted)
        XCTAssertTrue(stage.keeper.hasLeftPlace)
        stage.keeper.journalClosed()
        XCTAssertFalse(stage.keeper.admission.admitted, "nothing was left to end the unlock")
        XCTAssertFalse(stage.keeper.hasLeftPlace)
        XCTAssertTrue(stage.keeper.page?.webView === webView, "the page itself is kept, as after closing")
        stage.keeper.journalOpened()
        stage.shell.isOpen = true
        try await self.waitUntil { !stage.keeper.hasHiddenPage }
        XCTAssertTrue(stage.keeper.admission.covered)
    }

    /// An invite's own card is up where the page was, so the page is out of sight already.
    func testPuttingTheJournalAwayWithItsPageHiddenEndsTheUnlock() async throws {
        for closes in [true, false] {
            let (stage, _, _) = try await self.unlockedStage()
            defer { stage.end() }
            stage.shell.close()
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            await stage.keeper.admission.unlock()
            XCTAssertTrue(stage.keeper.admission.admitted)
            if closes { stage.keeper.journalClosed() } else { stage.keeper.breakMove() }
            XCTAssertFalse(stage.keeper.admission.admitted, closes ? "closed" : "put away behind Home")
        }
    }

    /// The window changes shape while a journal that was just closed is still on its way out.
    func testAJournalThatIsClosingTakesNoUnlockToTheNextPane() async throws {
        let (stage, _, _) = try await self.unlockedStage()
        defer { stage.end() }
        stage.keeper.journalClosed()
        XCTAssertTrue(stage.keeper.isClosing)
        stage.keeper.beginMove()
        XCTAssertFalse(stage.keeper.admission.admitted)
        XCTAssertFalse(stage.keeper.admission.isMoving)
        XCTAssertFalse(stage.keeper.hasCarriedPage)
    }

    /// The owner gives this window the room of the one beside it, and that one goes.
    func testAnotherWindowThatGoesDoesNotEndTheUnlock() async throws {
        let (stage, _, _) = try await self.unlockedStage()
        defer { stage.end() }
        stage.keeper.beginMove()
        let scene = try XCTUnwrap(stage.window.windowScene)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: OtherScene(like: scene))
        XCTAssertTrue(stage.keeper.admission.admitted)
        XCTAssertTrue(stage.keeper.admission.isMoving)
    }

    func testAMoveThatEndsWithoutAPaneEndsTheUnlock() async throws {
        let (stage, webView, _) = try await self.unlockedStage()
        defer { stage.end() }
        stage.keeper.beginMove(limit: .milliseconds(400))
        stage.shell.isOpen = false
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        XCTAssertTrue(stage.keeper.admission.admitted)
        XCTAssertTrue(stage.keeper.hasLeftPlace)
        try await self.waitUntil { !stage.keeper.admission.isMoving }
        XCTAssertFalse(stage.keeper.admission.admitted)
        XCTAssertFalse(stage.keeper.hasLeftPlace, "what was noted behind the unlock outlasted it")
        XCTAssertTrue(stage.keeper.page?.webView === webView, "the page itself is kept, as after closing")
    }

    func testAPairingThatChangesOnTheWayEndsTheUnlock() async throws {
        let (stage, _, _) = try await self.unlockedStage()
        defer { stage.end() }
        stage.keeper.beginMove()
        stage.shell.isOpen = false
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.appConfig.seedUITestPairing(deviceID: "another-journal")
        try await self.waitUntil { !stage.keeper.admission.isMoving }
        XCTAssertFalse(stage.keeper.admission.admitted)
        XCTAssertNil(stage.keeper.page)
    }

    /// Without a lock there is nothing to hold, and a window that shows Home alone for a while
    /// leaves the place as closing the journal does.
    func testAMoveWithoutALockKeepsThePlace() async throws {
        let stage = try await self.stage(isOpen: false)
        defer { stage.end() }
        stage.shell.open("/app/home/")
        _ = try await self.readyPage(on: stage)
        stage.keeper.beginMove(limit: .milliseconds(300))
        stage.shell.isOpen = false
        try await self.waitUntil { stage.keeper.hasHiddenPage && !stage.keeper.admission.isMoving }
        XCTAssertTrue(stage.keeper.hasLeftPlace)
    }

    // MARK: - Two panes

    func testAPaneThatLostThePageToAnotherGetsItBack() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        stage.shell.isOpenAbove = true
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(stage.webViews.count, 1)
        XCTAssertTrue(stage.webViews.first === webView)
        XCTAssertFalse(stage.keeper.isCovered, "moving a page on screen covered it")

        stage.shell.isOpenAbove = false
        try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
        XCTAssertTrue(stage.webViews.first === webView)
        let kept = try await webView.evaluateJavaScript("marker") as? Double
        XCTAssertEqual(kept, marker)

        // The first pane goes while the second still has the page, as when the shell changes shape.
        stage.shell.isOpenAbove = true
        try await Task.sleep(for: .milliseconds(200))
        stage.shell.isOpen = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(stage.webViews.first === webView)
        XCTAssertFalse(stage.keeper.hasHiddenPage)
        XCTAssertFalse(JournalPageFence.shared.isBlocked(webView))
        XCTAssertEqual(stage.server.loads(of: "/"), 1)
    }

    // MARK: - Sound

    /// Closing the journal ends what it plays, whether that is part of the page or was only made by
    /// it. It stays silent, whatever asks for it, until the owner plays it in the open journal.
    func testAClosedJournalIsSilentUntilTheOwnerPlaysItAgain() async throws {
        for place in ["document.body.appendChild(document.createElement('audio'))", "new Audio()"] {
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            _ = try await webView.callAsyncJavaScript("""
                const rate = 8000, count = rate * 60, data = new DataView(new ArrayBuffer(44 + count * 2));
                const text = (at, letters) => [...letters].forEach((letter, i) => data.setUint8(at + i, letter.charCodeAt(0)));
                text(0, 'RIFF'); data.setUint32(4, 36 + count * 2, true); text(8, 'WAVEfmt ');
                data.setUint32(16, 16, true); data.setUint16(20, 1, true); data.setUint16(22, 1, true);
                data.setUint32(24, rate, true); data.setUint32(28, rate * 2, true);
                data.setUint16(32, 2, true); data.setUint16(34, 16, true);
                text(36, 'data'); data.setUint32(40, count * 2, true);
                for (let i = 0; i < count; i++) { data.setInt16(44 + i * 2, Math.round(60 * Math.sin(i / 4)), true); }
                window.sound = \(place);
                sound.loop = true;
                sound.src = URL.createObjectURL(new Blob([data.buffer], { type: 'audio/wav' }));
                sound.play().catch((error) => { window.whyNot = String(error); });
                """, contentWorld: .page)
            let isPlaying = try await self.startsPlaying(webView)
            let whyNot = try await webView.evaluateJavaScript("window.whyNot ?? 'no reason'") as? String ?? ""
            XCTAssertTrue(isPlaying, "\(place): it never played, so this shows nothing: \(whyNot)")

            stage.shell.close()
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            try await Task.sleep(for: .milliseconds(300))
            let isPaused = try await webView.evaluateJavaScript("sound.paused") as? Bool
            XCTAssertEqual(isPaused, true, "\(place): closed")
            let goesOn = try await self.isPlaying(webView)
            XCTAssertFalse(goesOn, "\(place): it went on after the journal was closed")
            // As Play in Control Center would.
            _ = try await webView.evaluateJavaScript("sound.play().catch(() => {}); 0")
            let startsClosed = try await self.isPlaying(webView)
            XCTAssertFalse(startsClosed, "\(place): it could be started with the journal closed")

            stage.shell.open()
            try await self.waitUntil { !stage.keeper.isCovered }
            XCTAssertFalse(stage.keeper.isCovered, place)
            let still = try await webView.evaluateJavaScript("marker") as? Double
            XCTAssertEqual(still, marker, "\(place): it is another page, so this shows nothing")
            let startsAlone = try await self.isPlaying(webView)
            XCTAssertFalse(startsAlone, "\(place): it went on by itself in the open journal")
            _ = try await webView.evaluateJavaScript("sound.play().catch(() => {}); 0")
            let playsAgain = try await self.startsPlaying(webView)
            XCTAssertTrue(playsAgain, "\(place): the owner can't play it any more")
        }
    }

    private func startsPlaying(_ webView: WKWebView) async throws -> Bool {
        for _ in 0..<20 { if try await self.isPlaying(webView) { return true } }
        return false
    }

    /// Whether the sound's own time moves. What it says of itself isn't enough.
    private func isPlaying(_ webView: WKWebView) async throws -> Bool {
        let first = try await webView.evaluateJavaScript("sound.currentTime") as? Double
        try await Task.sleep(for: .milliseconds(500))
        let then = try await webView.evaluateJavaScript("sound.currentTime") as? Double
        return try XCTUnwrap(first) != XCTUnwrap(then)
    }

    // MARK: - Showing it again

    func testAPageIsShownOnlyOnItsAnswerToThisReturn() async throws {
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(400)))
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        let earlier = try await webView.evaluateJavaScript("solstoneJournalHost.continuity.sequence") as? Int ?? 0
        _ = try await webView.evaluateJavaScript("answerWith = ''; 0")
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.open()
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertTrue(self.isStalled(stage.keeper), "it was shown without an answer")

        _ = try await webView.evaluateJavaScript("answerWith = 'content'; settle(\(max(earlier, 1))); 0")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(stage.keeper.isCovered, "an answer from an earlier visit showed it")
        _ = try await webView.evaluateJavaScript("answerWith = 'unverified'; settle(last); 0")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(stage.keeper.isCovered, "it was shown without knowing its lock")
        _ = try await webView.evaluateJavaScript("answerWith = 'locked'; settle(last); 0")
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered, "a late answer was not enough")

        // Try again asks the page once more before it gives up what is typed there.
        _ = try await webView.evaluateJavaScript("answerWith = ''; 0")
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.open()
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertTrue(stage.keeper.askAgain())
        XCTAssertFalse(self.isStalled(stage.keeper))
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertFalse(stage.keeper.askAgain())
        let still = try await webView.evaluateJavaScript("marker") as? Double
        XCTAssertEqual(still, marker)
        stage.keeper.reloadToken += 1
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered, "loading the page afresh left it covered")
    }

    /// A page that can't tell yet how it is locked works, and goes on asking the journal itself. So
    /// the owner's first three tries only ask it, because loading it afresh would lose what they
    /// typed. One that says nothing is given up on sooner.
    func testAPageThatStillAnswersIsOnlyAskedOnTheFirstThreeTries() async throws {
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(400)))
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        _ = try await webView.evaluateJavaScript("document.getElementById('draft').value = 'half typed'; answerWith = 'unverified'; 0")
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.open()
        try await self.waitUntil { self.isStalled(stage.keeper) }
        for round in 1...3 {
            XCTAssertTrue(stage.keeper.askAgain(), "try \(round): it would have been loaded again")
            try await self.waitUntil { self.isStalled(stage.keeper) }
            XCTAssertTrue(self.isStalled(stage.keeper), "try \(round): it was shown without knowing its lock")
        }
        // The journal answers it after all.
        _ = try await webView.evaluateJavaScript("answerWith = 'content'; settle(last); 0")
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered)
        let after = try await webView.evaluateJavaScript("[marker, document.getElementById('draft').value]") as? [Any]
        XCTAssertEqual(after?.first as? Double, marker)
        XCTAssertEqual(after?.last as? String, "half typed")

        // It gets its tries anew each time, but falls silent on the first one.
        _ = try await webView.evaluateJavaScript("answerWith = 'unverified'; 0")
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.open()
        try await self.waitUntil { self.isStalled(stage.keeper) }
        _ = try await webView.evaluateJavaScript("answerWith = ''; 0")
        XCTAssertTrue(stage.keeper.askAgain())
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertFalse(stage.keeper.askAgain(), "there would be no way out of it")

        // It says something after all, so it isn't given up on.
        _ = try await webView.evaluateJavaScript("answerWith = 'unverified'; settle(last); answerWith = 'content'; 0")
        var isAsked = false
        try await self.waitUntil {
            isAsked = isAsked || stage.keeper.askAgain()
            return isAsked
        }
        XCTAssertTrue(isAsked, "it answers, and would have been loaded again")
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered)
        let still = try await webView.evaluateJavaScript("[marker, document.getElementById('draft').value]") as? [Any]
        XCTAssertEqual(still?.first as? Double, marker)
        XCTAssertEqual(still?.last as? String, "half typed")
    }

    /// A page can work and never get any further, for one if part of it didn't load. The owner has
    /// two ways out of that, trying again until it is loaded afresh, and closing the journal after
    /// one try.
    func testAPageThatNeverKnowsItsLockCanBeLeft() async throws {
        for way in ["trying again", "closing"] {
            let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(400)))
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            _ = try await webView.evaluateJavaScript("answerWith = 'unverified'; 0")
            stage.shell.close()
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            stage.shell.open()
            try await self.waitUntil { self.isStalled(stage.keeper) }
            if way == "closing" {
                XCTAssertTrue(stage.keeper.askAgain())
                try await self.waitUntil { self.isStalled(stage.keeper) }
                stage.shell.close()
                try await self.waitUntil { stage.webViews.isEmpty }
                XCTAssertFalse(stage.keeper.hasHiddenPage, "the journal would open on the same page again")
                stage.shell.open()
            } else {
                for _ in 1...3 where stage.keeper.askAgain() {
                    try await self.waitUntil { self.isStalled(stage.keeper) }
                }
                XCTAssertFalse(stage.keeper.askAgain(), "there would be no way out of it")
                // As Try again does it.
                stage.keeper.reloadToken += 1
            }
            var now: Double?
            for _ in 0..<250 where now == nil || now == marker || stage.keeper.isCovered {
                try await Task.sleep(for: .milliseconds(20))
                now = try? await stage.webViews.first?.evaluateJavaScript("window.marker") as? Double
            }
            XCTAssertNotNil(now, way)
            XCTAssertNotEqual(now, marker, "\(way): it is still the page that can't be shown")
            XCTAssertFalse(stage.keeper.isCovered, "\(way): it is stuck behind the cover")
        }
    }

    /// Out of reach of the journal no page knows its lock. That says nothing against the page, so
    /// closing the journal then doesn't cost the owner what they typed.
    func testAPageThatWasOnlyOutOfReachKeepsItsWords() async throws {
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(400)))
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        let port = try XCTUnwrap(stage.tunnel.activeConnection?.port)
        _ = try await webView.evaluateJavaScript("document.getElementById('draft').value = 'half typed'; answerWith = 'unverified'; 0")
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.tunnel.forceDisconnectedForUITest()
        stage.shell.open()
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertTrue(self.isStalled(stage.keeper), "this has to be about a page that couldn't be shown")
        stage.shell.close()
        try await self.waitUntil { stage.webViews.isEmpty }
        XCTAssertTrue(stage.keeper.hasHiddenPage, "it was let go because there was no connection")

        _ = try? await webView.evaluateJavaScript("answerWith = 'content'; 0")
        stage.tunnel.forceConnected(port: port, via: .lan)
        stage.shell.open()
        try await self.waitUntil { !stage.webViews.isEmpty && !stage.keeper.isCovered && stage.keeper.loadState == .loaded }
        XCTAssertFalse(stage.keeper.isCovered)
        let after = try await stage.webViews.first?.evaluateJavaScript("[window.marker, document.getElementById('draft').value]") as? [Any]
        XCTAssertEqual(after?.first as? Double, marker, "it is another page")
        XCTAssertEqual(after?.last as? String, "half typed")
        XCTAssertEqual(stage.server.loads(of: "/"), 1)
    }

    /// A page that locks itself says so before it has drawn that. Its web view shows the last
    /// picture until then, which is of what the lock is to hold back.
    func testAPageThatLocksItselfIsSeenOnlyOnceItHasDrawnThat() async throws {
        for way in ["prepared", "closed", "away"] {
            let stage = try await self.stage(isOpen: way != "prepared")
            defer { stage.end() }
            if way == "prepared" {
                self.prepare(on: stage)
                try await self.waitUntil { stage.keeper.preparation == .ready }
            } else {
                _ = try await self.readyPage(on: stage)
            }
            let webView = try XCTUnwrap(stage.keeper.page?.webView)
            // On screen wherever the journal isn't.
            stage.window.rootViewController?.view.backgroundColor = UIColor(red: 0, green: 0, blue: 1, alpha: 1)
            _ = try await webView.evaluateJavaScript("""
                document.documentElement.style.background = document.body.style.background = 'rgb(255, 0, 0)';
                // The journal is asked about its lock first, and until that comes the page draws what it has.
                window.isDue = false;
                addEventListener('solstone-journal-continuity', async ({ detail }) => {
                    if (detail.visibility !== 'visible') { return; }
                    for (let frames = 0; frames < 5; frames += 1) { await new Promise(requestAnimationFrame); }
                    window.isDue = true;
                    settle(detail.sequence);
                });
                Object.defineProperty(window, 'answerWith', { get() {
                    if (!window.isDue) { return ''; }
                    window.isDue = false;
                    return 'locked';
                } });
                0
                """)
            // What the owner had there is still the page's own, behind its lock.
            let had = "[marker, document.getElementById('draft').value, Math.round(scrollY)].join()"
            if way != "prepared" {
                _ = try await webView.evaluateJavaScript("document.getElementById('draft').value = 'half typed'; scrollTo(0, 900); 0")
            }
            var before = try await webView.evaluateJavaScript(had) as? String
            // The page learns a moment later where it has been scrolled to.
            for _ in 0..<250 where way != "prepared" && before?.hasSuffix(",900") != true {
                try await Task.sleep(for: .milliseconds(20))
                before = try await webView.evaluateJavaScript(had) as? String
            }
            XCTAssertEqual(before?.hasSuffix(",half typed,900"), way != "prepared", way)
            let isTaken = try self.whenAnAnswerIsTaken(on: stage, """
                document.documentElement.style.background = document.body.style.background = 'rgb(0, 255, 0)';
                { const end = Date.now() + 700; while (Date.now() < end) {} }
                0
                """)
            let scene = try XCTUnwrap(stage.window.windowScene)
            if way != "prepared" {
                try await self.waitUntil { Self.isRed(Self.middle(of: stage.window)) }
                XCTAssertTrue(Self.isRed(Self.middle(of: stage.window)), "\(way): its picture can't be seen here, so this shows nothing")
            }
            switch way {
            case "prepared": stage.shell.open()
            case "closed":
                stage.shell.close()
                try await self.waitUntil { stage.keeper.hasHiddenPage }
                // The last picture from before may still be on screen. Once this one is, all that follow are of
                // the journal opened again.
                try await self.waitUntil { Self.isBlue(Self.middle(of: stage.window)) }
                XCTAssertTrue(Self.isBlue(Self.middle(of: stage.window)), "\(way): it never left the screen")
                stage.shell.open()
            default:
                NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
                XCTAssertTrue(stage.keeper.isCovered, way)
                try await Task.sleep(for: .milliseconds(200))
                NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
            }
            var pictures = 0
            var last: [UInt8] = []
            let end = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < end, !(!stage.keeper.isCovered && Self.isGreen(last)) {
                last = Self.middle(of: stage.window)
                pictures += 1
                XCTAssertFalse(Self.isRed(last), "\(way): what the lock holds back was on screen, picture \(pictures)")
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(isTaken(), "\(way): it was never late with its picture, so this shows nothing")
            XCTAssertFalse(stage.keeper.isCovered, "\(way): it was never shown")
            XCTAssertTrue(Self.isGreen(last), "\(way): its lock was never on screen: \(last)")
            XCTAssertEqual(stage.server.loads(of: "/"), 1, way)
            let after = try await webView.evaluateJavaScript(had) as? String
            XCTAssertEqual(after, before, "\(way): it cost the owner what was typed, or their place")
        }
    }

    /// An answer alone never shows a page, and neither does a picture that comes after the time is up.
    /// That one has the page asked anew, once, and only what it says then counts.
    func testAPageThatDrawsTooLateIsShownOnlyOnAnotherAnswer() async throws {
        for (word, isGivenUpOn) in [("locked", false), ("unverified", false), ("unverified", true)] {
            let name = word + (isGivenUpOn ? ", answered only after it was given up on" : "")
            let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(400)))
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            _ = try await webView.evaluateJavaScript("""
                document.getElementById('draft').value = 'half typed';
                window.answers = 0;
                window.isSilent = \(isGivenUpOn);
                window.word = '\(word)';
                Object.defineProperty(window, 'answerWith', { get() {
                    if (window.isSilent) { return ''; }
                    window.answers += 1;
                    return window.answers > 1 ? window.word : 'content';
                } });
                0
                """)
            let isTaken = try self.whenAnAnswerIsTaken(on: stage, "{ const end = Date.now() + 2000; while (Date.now() < end) {} } 0")
            stage.shell.close()
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            stage.shell.open()
            try await self.waitUntil { self.isStalled(stage.keeper) }
            XCTAssertTrue(self.isStalled(stage.keeper), "\(name): it was shown though it had drawn nothing since")
            if isGivenUpOn { _ = try await webView.evaluateJavaScript("window.isSilent = false; settle(last); 0") }
            try await self.waitUntil { isTaken() }
            XCTAssertTrue(isTaken(), "\(name): it was never late with its picture, so this shows nothing")
            // This waits for the page to be free again.
            for _ in 0..<250 where try await webView.evaluateJavaScript("answers") as? Int ?? 0 < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            if word == "unverified" {
                try await Task.sleep(for: .milliseconds(1000))
                XCTAssertTrue(self.isStalled(stage.keeper), "\(name): what it said before the time was up showed it")
                let asked = try await webView.evaluateJavaScript("answers") as? Int
                XCTAssertEqual(asked, 2, "\(name): it is asked over and over")
                _ = try await webView.evaluateJavaScript("window.word = 'locked'; 0")
                XCTAssertTrue(stage.keeper.askAgain(), "the owner lost a try of their own, and with it what was typed")
            }
            try await self.waitUntil { !stage.keeper.isCovered }
            XCTAssertFalse(stage.keeper.isCovered, "\(name): a page that works was left covered")
            let after = try await webView.evaluateJavaScript("[marker, document.getElementById('draft').value]") as? [Any]
            XCTAssertEqual(after?.first as? Double, marker)
            XCTAssertEqual(after?.last as? String, "half typed", "it cost the owner what was being typed")
        }
    }

    /// An open that names a place loads it over the page that was kept. If that takes longer to draw
    /// than the page is given, it is still shown without anyone pressing Try again.
    func testANewPageThatIsSlowToDrawIsShownInTheEnd() async throws {
        let slow = Self.page.replacingOccurrences(
            of: "</head>", with: "<script>{ const end = Date.now() + 1500; while (Date.now() < end) {} }</script></head>"
        )
        XCTAssertNotEqual(slow, Self.page)
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(400)))
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.server.page = slow
        stage.shell.open("/app/next/")
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertTrue(self.isStalled(stage.keeper), "it was never late, so this shows nothing")
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered, "a page that works was left covered")
        XCTAssertEqual(webView.url?.path, "/app/next")
        XCTAssertEqual(stage.server.loads(of: "/app/next/"), 1)
    }

    /// WebKit can fail to give a picture of a page that works, with its window and its size. Nothing then
    /// says what is on screen, so the page stays covered, and the owner can try again.
    func testAPageWhosePictureFailsStaysCovered() async throws {
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(2000)))
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        let take = try XCTUnwrap(class_getInstanceMethod(WKWebView.self, Selector(("takeSnapshotWithConfiguration:completionHandler:"))))
        var failures = 0
        let fail: @convention(block) (WKWebView, WKSnapshotConfiguration?, @convention(block) (UIImage?, NSError?) -> Void) -> Void = { _, _, answer in
            failures += 1
            answer(nil, NSError(domain: WKErrorDomain, code: WKError.unknown.rawValue))
        }
        let works = method_setImplementation(take, imp_implementationWithBlock(unsafeBitCast(fail, to: AnyObject.self)))
        defer { method_setImplementation(take, works) }
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.open()
        try await self.waitUntil { failures > 0 }
        XCTAssertGreaterThan(failures, 0, "it was asked for no picture, so this shows nothing")
        XCTAssertNotNil(webView.window, "it had no window, so this shows nothing")
        XCTAssertTrue(webView.canBeDrawn, "it had no size, so this shows nothing")
        try await self.waitUntil { self.isStalled(stage.keeper) || !stage.keeper.isCovered }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(stage.keeper.isCovered, "it was shown without a picture of it")
        XCTAssertTrue(self.isStalled(stage.keeper), "the owner can't try again")
        method_setImplementation(take, works)
        XCTAssertTrue(stage.keeper.askAgain())
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered, "a page that works was left covered")
        let after = try await webView.evaluateJavaScript("window.marker") as? Double
        XCTAssertEqual(after, marker, "it was loaded afresh")
    }

    /// WebKit shows some files with a view of its own. Those are seen again as well, as long as the
    /// journal has no PIN, and never without having asked it.
    func testAFileOfAnyKindIsShownAgain() async throws {
        for path in ["/file.pdf", "/file.svg"] {
            for lock in [FenceServer.Lock.off, .pin] {
                let what = "\(path), \(lock)"
                let stage = try await self.stage()
                defer { stage.end() }
                let (webView, _) = try await self.readyPage(on: stage)
                let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
                try await self.openFile(path, in: webView)
                XCTAssertFalse(container.isCovered, what)
                for round in 1...(lock == .off ? 2 : 1) {
                    try await self.leaveAndReturn(container) { stage.server.lock = lock }
                    try await self.waitUntil { !container.isCovered || self.isStalled(stage.keeper) }
                    XCTAssertFalse(container.isCovered, "\(what), round \(round)")
                }
                XCTAssertEqual(webView.url?.path, lock == .off ? path : "/", what)
                XCTAssertEqual(stage.server.loads(of: path), 1, "\(what): the file was loaded again")
            }
        }
    }

    /// A page can answer before its pane is in a window or has a size, or be moved to another window
    /// while it draws. It is asked anew in its place, however long that took, and nobody has to press
    /// Try again.
    func testAPageThatAnswersBeforeItHasAPlaceIsAskedAnewInIt() async throws {
        for (place, then) in [("no window", "locked"), ("no window", "unverified"), ("no size", "locked"), ("another window", "locked"), ("window lost", "locked")] {
            let name = "\(place), then \(then)"
            // How long it draws nothing after its first answer. Longer than it is given, if the window goes meanwhile.
            let pause = place == "another window" ? 500 : place == "window lost" ? 2500 : 0
            let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(1500)))
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            let root = try XCTUnwrap(stage.window.rootViewController)
            let scene = try XCTUnwrap(stage.window.windowScene)
            let frame = stage.window.frame
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            let other = UIWindow(windowScene: scene)
            other.frame = frame
            defer {
                other.isHidden = true
                other.rootViewController = nil
            }
            _ = try await webView.evaluateJavaScript("""
                window.answers = 0;
                window.word = 'content';
                Object.defineProperty(window, 'answerWith', { get() {
                    window.answers += 1;
                    return window.word;
                } });
                0
                """)
            let isTaken = try self.whenAnAnswerIsTaken(on: stage, """
                window.word = '\(then)';
                { const end = Date.now() + \(pause); while (Date.now() < end) {} }
                0
                """)
            NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
            XCTAssertTrue(stage.keeper.isCovered, name)
            switch place {
            case "no window": stage.window.rootViewController = nil
            case "no size":
                // The system gives a window its size back, and SwiftUI a pane.
                webView.frame = .zero
                XCTAssertTrue(webView.bounds.isEmpty, "it still has a size, so this shows nothing")
            default: break
            }
            NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
            try await self.waitUntil { isTaken() }
            XCTAssertTrue(isTaken(), "\(name): it should have answered by now")
            if pause > 0 { try await Task.sleep(for: .milliseconds(100)) }
            if place == "window lost" {
                stage.window.rootViewController = nil
                try await Task.sleep(for: .milliseconds(3000))
                XCTAssertTrue(stage.keeper.isCovered, "\(name): it was shown with nothing to see")
                XCTAssertFalse(self.isStalled(stage.keeper), "\(name): the page was blamed for its pane")
                stage.window.rootViewController = root
                stage.window.layoutIfNeeded()
            } else if place == "another window" {
                stage.window.rootViewController = nil
                other.rootViewController = root
                other.makeKeyAndVisible()
            } else {
                try await Task.sleep(for: .milliseconds(2500))
                XCTAssertTrue(webView.window == nil || webView.bounds.isEmpty, "\(name): it had a place all along, so this shows nothing")
                let answers = try await webView.evaluateJavaScript("answers") as? Int
                XCTAssertEqual(answers, 1, "\(name): it was asked with nothing to see")
                XCTAssertTrue(stage.keeper.isCovered, "\(name): it was shown with nothing to see")
                XCTAssertFalse(self.isStalled(stage.keeper), "\(name): the page was blamed for its pane")
                if place == "no size" {
                    webView.frame = container.bounds
                    container.setNeedsLayout()
                } else {
                    stage.window.rootViewController = root
                }
                stage.window.layoutIfNeeded()
            }
            try await self.waitUntil { !stage.keeper.isCovered || self.isStalled(stage.keeper) }
            if then == "unverified" {
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertTrue(self.isStalled(stage.keeper), "\(name): what it said long before showed it")
            } else {
                XCTAssertFalse(stage.keeper.isCovered, "\(name): a good page was left covered")
            }
            let after = try await webView.evaluateJavaScript("[marker, answers]") as? [Double]
            XCTAssertEqual(after?.first, marker, name)
            XCTAssertGreaterThan(after?.last ?? 0, 1, "\(name): it was not asked anew")
        }
    }

    /// Putting an owner back where they were takes a while, and so does a picture. A page that has
    /// said something else since is judged by that.
    func testALaterAnswerEndsWhatAnEarlierOneBegan() async throws {
        for (answers, isLost) in [("content unverified", true), ("content unverified", false), ("content locked", true)] {
            let name = "\(answers), \(isLost ? "lost" : "away")"
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, _) = try await self.readyPage(on: stage)
            let reader = try self.reader(of: webView)
            try await self.leaveSearchHalfTyped(webView, reader)
            let scene = try XCTUnwrap(stage.window.windowScene)
            if isLost {
                _ = try await webView.evaluateJavaScript("sessionStorage.setItem('answerWith', '\(answers)'); 0")
                try Self.loseProcess(of: webView)
                try await self.waitUntil { stage.server.loads(of: "/app/search/") == 1 && stage.keeper.loadState == .loaded }
                XCTAssertEqual(stage.server.loads(of: "/app/search/"), 1, name)
                try await self.waitForReady(webView)
            } else {
                _ = try await webView.evaluateJavaScript("answerWith = '\(answers)'; 0")
                NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
                NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
            }
            if answers.hasSuffix("locked") {
                try await self.waitUntil { !stage.keeper.isCovered }
                XCTAssertFalse(stage.keeper.isCovered, name)
                XCTAssertNil(reader.mark, "\(name): what was typed before the lock was kept")
            } else {
                try await self.waitUntil { self.isStalled(stage.keeper) }
                try await Task.sleep(for: .milliseconds(700))
                XCTAssertTrue(self.isStalled(stage.keeper), "\(name): an earlier answer showed it")
            }
        }
    }

    /// What is on screen now, without waiting for anything new.
    private static func middle(of window: UIWindow) -> [UInt8] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format).image { _ in
            let origin = CGPoint(x: -window.bounds.midX, y: -window.bounds.midY)
            window.drawHierarchy(in: CGRect(origin: origin, size: window.bounds.size), afterScreenUpdates: false)
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let picture = image.cgImage, let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return [] }
        context.draw(picture, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel
    }

    private static func isRed(_ pixel: [UInt8]) -> Bool { pixel.count == 4 && pixel[0] > 200 && pixel[1] < 80 && pixel[2] < 80 }
    private static func isBlue(_ pixel: [UInt8]) -> Bool { pixel.count == 4 && pixel[2] > 200 && pixel[0] < 80 && pixel[1] < 80 }
    private static func isGreen(_ pixel: [UInt8]) -> Bool { pixel.count == 4 && pixel[1] > 200 && pixel[0] < 140 && pixel[2] < 140 }

    func testAStalledPageIsAskedAgainWhenTheConnectionReturns() async throws {
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(400)))
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let port = try XCTUnwrap(stage.tunnel.activeConnection?.port)
        _ = try await webView.evaluateJavaScript("answerWith = ''; 0")
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.open()
        try await self.waitUntil { self.isStalled(stage.keeper) }
        _ = try await webView.evaluateJavaScript("answerWith = 'content'; 0")
        stage.tunnel.forceDisconnectedForUITest()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(stage.keeper.isCovered)
        stage.tunnel.forceConnected(port: port, via: .lan)
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered)
        XCTAssertEqual(stage.server.loads(of: "/"), 1)
    }

    // MARK: - A page that is stuck

    func testARefusedPageGetsItsCookieBackWithoutBeingLoadedAgain() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in await store.allCookies() { await store.deleteCookie(cookie) }
        try await self.waitUntil { stage.server.cookies.last == false }
        XCTAssertEqual(stage.server.cookies.last, false)

        let ask = "const { accepted, restored } = await say('continuity.wake', { reason: 'refused' }); return [accepted, restored].join();"
        let answer = try await webView.callAsyncJavaScript(ask, contentWorld: .page) as? String
        XCTAssertEqual(answer, "true,true")
        let asked = stage.server.total
        try await self.waitUntil { stage.server.total > asked + 3 }
        XCTAssertEqual(stage.server.cookies.last, true)
        XCTAssertEqual(stage.server.loads(of: "/"), 1)

        // Refused again straight away, so it isn't the cookie.
        for cookie in await store.allCookies() { await store.deleteCookie(cookie) }
        let again = try await webView.callAsyncJavaScript(ask, contentWorld: .page) as? String
        XCTAssertEqual(again, "false,false")

        // One that may not ask at all is told once it may.
        let fence = JournalPageFence.shared
        await fence.block()
        var isRestored: Bool?
        Task { isRestored = await fence.restoreCookie(of: webView) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(isRestored)
        await fence.open(port: try XCTUnwrap(stage.tunnel.activeConnection?.port))
        try await self.waitUntil { isRestored != nil }
        XCTAssertEqual(isRestored, true)
        // The owner leaving the app and coming back while it waits changes nothing.
        await fence.block()
        isRestored = nil
        Task { isRestored = await fence.restoreCookie(of: webView) }
        try await Task.sleep(for: .milliseconds(50))
        let scene = try XCTUnwrap(stage.window.windowScene)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(isRestored)
        await fence.open(port: try XCTUnwrap(stage.tunnel.activeConnection?.port))
        try await self.waitUntil { isRestored != nil }
        XCTAssertEqual(isRestored, true, "it was told no because it was shown again")
        // One that has ended meanwhile is told no.
        await fence.block()
        isRestored = nil
        Task { isRestored = await fence.restoreCookie(of: webView) }
        try await Task.sleep(for: .milliseconds(50))
        fence.retireAll()
        try await self.waitUntil { isRestored != nil }
        XCTAssertEqual(isRestored, false)
    }

    /// The link is lost and a request is refused in that moment, so the page loads itself again.
    /// Blocked as it is, that could only fail. It stays, and is loaded once the link is back: once,
    /// covered until it is there, and where the owner was. Not behind a lock.
    func testABlockedPageThatReloadsItselfComesBackWhereItWas() async throws {
        let fence = JournalPageFence.shared
        for moment in ["in front", "closed", "in the background", "now locked", "now refused", "now answered 401"] {
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
            let center = NotificationCenter.default
            let scene = try XCTUnwrap(stage.window.windowScene)
            if moment == "closed" {
                stage.shell.close()
                try await self.waitUntil { stage.keeper.hasHiddenPage && fence.isBlocked(webView) }
            }
            if moment == "in the background" { center.post(name: UIScene.didEnterBackgroundNotification, object: scene) }
            await fence.block()
            if moment == "now locked" { stage.server.page = Self.page.replacingOccurrences(of: "?? 'content'", with: "?? 'locked'") }
            if moment == "now refused" { stage.server.pageStatus = 403 }
            if moment == "now answered 401" { stage.server.pageStatus = 401 }
            let asked = stage.server.total
            _ = try? await webView.evaluateJavaScript("location.reload(); 0")
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(stage.server.total, asked, "\(moment): a blocked page asked for something")
            XCTAssertEqual(stage.keeper.loadState, .loaded, "\(moment): the page counts as failed")
            let still = try await webView.evaluateJavaScript("marker") as? Double
            XCTAssertEqual(still, marker, "\(moment): the page is gone")

            // The app is back before its link is.
            if moment == "in the background" { center.post(name: UIScene.willEnterForegroundNotification, object: scene) }
            if moment == "closed" { stage.shell.open() }
            try await Task.sleep(for: .milliseconds(100))
            await fence.open(port: stage.server.port)
            var wasSeen = false
            for _ in 0..<500 {
                if !stage.keeper.isCovered {
                    let shown = try? await webView.evaluateJavaScript("marker") as? Double
                    if let shown, shown == marker { wasSeen = true } else if shown != nil { break }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(stage.keeper.isCovered, moment)
            if moment != "in front" { XCTAssertFalse(wasSeen, "\(moment): the old page was shown again") }
            XCTAssertTrue(stage.webViews.first === webView, moment)
            let back = try await webView.evaluateJavaScript(Self.whereItIs) as? String
            XCTAssertEqual(back, moment.hasPrefix("now") ? "/app/search/,,0,0,0" : "/app/search/,not sent,1,3,900", moment)
            XCTAssertEqual(stage.server.loads(of: "/app/search/"), 1, "\(moment): it was loaded more than once")
            if moment.hasPrefix("now") {
                XCTAssertNil(try self.reader(of: webView).mark?.draft, "\(moment): what was typed is still held")
                XCTAssertFalse(stage.keeper.hasLeftPlace, moment)
            }
        }
    }

    /// The owner is back, and a new page comes while the app is still checking the one before it.
    /// That one had been told that nobody is looking. The new one has to hear that somebody is, or
    /// it waits for ever before it asks for anything.
    func testAPageThatComesWhileTheOldOneIsCheckedIsToldItIsSeen() async throws {
        // The check and the new page write their cookies at the same time, and either can be first.
        // Both orders have to end well, and the one named here has to have been tried.
        for _ in 0..<5 {
            if try await self.newPageComesWhileOneIsHeld() { return }
        }
        XCTFail("the old page's check was never the one held")
    }

    /// Returns true if the write that was held was the old page's check, and false if it was the
    /// new page's own.
    private func newPageComesWhileOneIsHeld() async throws -> Bool {
        let fence = JournalPageFence.shared
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        let gate = CookieGate()
        defer { gate.restore() }
        let center = NotificationCenter.default
        let scene = try XCTUnwrap(stage.window.windowScene)
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        await fence.block()
        center.post(name: UIScene.willEnterForegroundNotification, object: scene)
        try await Task.sleep(for: .milliseconds(100))
        stage.keeper.reloadToken += 1
        try await Task.sleep(for: .milliseconds(200))
        let seen = stage.server.count(of: "/seen")
        // The first is for opening the page. The second is one of the two.
        gate.holdOnly(2)
        await fence.open(port: stage.server.port)
        let isThere = { stage.server.loads(of: "/") == 2 && stage.keeper.loadState == .loaded && !stage.keeper.isCovered }
        try await self.waitUntil { gate.waiting == 1 }
        XCTAssertEqual(gate.waiting, 1, "nothing was held")
        for _ in 0..<150 where !isThere() { try await Task.sleep(for: .milliseconds(20)) }
        let heldTheCheck = isThere()
        if heldTheCheck {
            try await self.waitForReady(webView)
            XCTAssertEqual(gate.waiting, 1, "the old page's check was over too soon")
        }
        gate.open()
        try await self.waitUntil(isThere)
        try await self.waitForReady(webView)
        let next = try await webView.evaluateJavaScript("marker") as? Double
        XCTAssertNotEqual(next, marker)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(stage.keeper.isCovered)
        let visibility = try await webView.evaluateJavaScript("lastSaid.visibility") as? String
        XCTAssertEqual(visibility, "visible", "it is seen and doesn't know it")
        XCTAssertGreaterThan(stage.server.count(of: "/seen"), seen)
        return heldTheCheck
    }

    /// Loaded once more by the owner, a page can come back asking for its PIN after it is already
    /// on screen. What was typed before isn't kept for whoever is let in next.
    func testANewPageStartsWithNothingNotedFromTheOneBefore() async throws {
        for state in ["locked", "content"] {
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            let reader = try self.reader(of: webView)
            try await self.leaveSearchHalfTyped(webView, reader)
            stage.server.page = Self.page.replacingOccurrences(of: "?? 'content'", with: "?? '\(state)'")
            stage.keeper.reloadToken += 1
            var next: Double? = marker
            for _ in 0..<250 where next == marker || next == nil {
                try await Task.sleep(for: .milliseconds(20))
                next = try? await webView.evaluateJavaScript("marker") as? Double
            }
            XCTAssertNotEqual(next, marker, state)
            try await self.waitUntil { stage.keeper.loadState == .loaded && !stage.keeper.isCovered }
            XCTAssertFalse(stage.keeper.isCovered, state)
            XCTAssertNil(reader.mark?.draft, "\(state): what was typed on the page before is still held")
        }
    }

    /// The owner leaves and is back while the page is loading itself again. The old one still runs
    /// and could answer first. It isn't seen again, and the new one still goes back to where it was.
    func testThePageBeingReplacedIsNotSeenAgain() async throws {
        let fence = JournalPageFence.shared
        for moment in ["left and back", "ended"] {
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
            let center = NotificationCenter.default
            let scene = try XCTUnwrap(stage.window.windowScene)
            await fence.block()
            _ = try? await webView.evaluateJavaScript("location.reload(); 0")
            try await Task.sleep(for: .milliseconds(200))
            stage.server.delay = 1
            await fence.open(port: stage.server.port)
            try await self.waitUntil { stage.server.loads(of: "/app/search/") == 1 }
            // Only the pages are slow. The app asks the port itself too, and that has to be quick.
            stage.server.delay = 0
            center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
            await fence.block()
            let still = try await webView.evaluateJavaScript("marker") as? Double
            XCTAssertEqual(still, marker, "\(moment): the page was replaced too soon to test anything")
            if moment == "ended" { stage.server.ignoresMarks = true; await fence.open(port: stage.server.port); await fence.block() }
            stage.server.ignoresMarks = false
            stage.server.delay = 1
            center.post(name: UIScene.willEnterForegroundNotification, object: scene)
            await fence.open(port: stage.server.port)
            var wasSeen = false
            for _ in 0..<500 {
                if let current = stage.webViews.first, !stage.keeper.isCovered {
                    let shown = try? await current.evaluateJavaScript("marker") as? Double
                    if let shown, shown == marker { wasSeen = true } else if shown != nil { break }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(wasSeen, "\(moment): the page being replaced was seen")
            XCTAssertFalse(stage.keeper.isCovered, moment)
            let next = try XCTUnwrap(stage.webViews.first, moment)
            XCTAssertEqual(next === webView, moment != "ended", moment)
            let back = try await next.evaluateJavaScript(Self.whereItIs) as? String
            XCTAssertEqual(back, "/app/search/,not sent,1,3,900", moment)
        }
    }

    /// Lost for another reason while it waits, it is ended like any other.
    func testABlockedPageThatWantedAReloadIsStillEndedWithItsPairing() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
        await JournalPageFence.shared.block()
        _ = try? await webView.evaluateJavaScript("location.reload(); 0")
        try await Task.sleep(for: .milliseconds(200))
        JournalPageFence.shared.retireAll()
        XCTAssertFalse(stage.keeper.page?.webView === webView)
        XCTAssertFalse(stage.keeper.hasLeftPlace)
        XCTAssertNil(stage.keeper.rebuild)
    }

    // MARK: - Losing the page's process

    func testALostPageComesBackOnceWhereItWas() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        let reader = try self.reader(of: webView)
        try await self.type("elsewhere", in: webView)
        try await self.waitUntil { reader.mark != nil }
        XCTAssertNil(reader.mark?.draft, "a field outside Search was read")

        try await self.leaveSearchHalfTyped(webView, reader)
        try Self.loseProcess(of: webView)
        try await self.waitUntil { container.isCovered }
        XCTAssertTrue(container.isCovered)
        try await self.waitUntil { stage.server.loads(of: "/app/search/") == 1 && !container.isCovered && stage.keeper.loadState == .loaded }
        XCTAssertFalse(container.isCovered)
        XCTAssertTrue(stage.webViews.first === webView)
        // At once, so what is checked is what the owner first sees.
        let back = try await webView.evaluateJavaScript(Self.whereItIs) as? String
        XCTAssertEqual(back, "/app/search/,not sent,1,3,900")
        let next = try await webView.evaluateJavaScript("marker") as? Double
        XCTAssertNotEqual(next, marker)
        XCTAssertEqual(stage.server.loads(of: "/app/search/"), 1)
        XCTAssertFalse(stage.server.paths.contains { $0.contains("private") }, "the address it was at was kept")

        // Losing it again straight away is not answered with another load.
        let asked = stage.server.loads(of: "/app/search/") + stage.server.loads(of: "/")
        try Self.loseProcess(of: webView)
        try await self.waitUntil { stage.keeper.loadState != .loaded && !stage.keeper.isCovered }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(stage.server.loads(of: "/app/search/") + stage.server.loads(of: "/"), asked)
        XCTAssertNotEqual(stage.keeper.loadState, .loading)
        XCTAssertNil(reader.mark)

        // Try again starts from the page the journal was opened on, with nothing filled in.
        stage.keeper.reloadToken += 1
        try await self.waitUntil { stage.server.loads(of: "/") == 2 && stage.keeper.loadState == .loaded }
        try await self.waitForReady(webView)
        let fresh = try await webView.evaluateJavaScript(Self.whereItIs) as? String
        XCTAssertEqual(fresh, "/,,0,0,0")
    }

    func testNothingTypedIsPutBackBehindALock() async throws {
        for lock in ["page", "app"] {
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, _) = try await self.readyPage(on: stage)
            let reader = try self.reader(of: webView)
            try await self.leaveSearchHalfTyped(webView, reader)
            if lock == "page" {
                _ = try await webView.evaluateJavaScript("sessionStorage.setItem('answerWith', 'locked'); 0")
            } else {
                stage.keeper.forgetPlace()
                XCTAssertNil(reader.mark)
            }
            try Self.loseProcess(of: webView)
            try await self.waitUntil { stage.keeper.isCovered }
            try await self.waitUntil { !stage.keeper.isCovered && stage.keeper.loadState == .loaded }
            XCTAssertFalse(stage.keeper.isCovered, lock)
            try await self.waitForReady(webView)
            let text = try await webView.evaluateJavaScript("document.getElementById('journal-search-query').value") as? String
            XCTAssertEqual(text, "", lock)
            XCTAssertNil(reader.mark?.draft, lock)
        }

        // Coming back to a page that now asks for its PIN ends what was noted before it.
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let reader = try self.reader(of: webView)
        try await self.leaveSearchHalfTyped(webView, reader)
        let scene = try XCTUnwrap(webView.window?.windowScene)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertNotNil(reader.mark)
        _ = try await webView.evaluateJavaScript("answerWith = 'locked'; 0")
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertNil(reader.mark)
    }

    func testAPageLostInTheBackgroundWaitsForTheReturn() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        let scene = try XCTUnwrap(webView.window?.windowScene)
        try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        try Self.loseProcess(of: webView)
        try await self.waitUntil { stage.keeper.rebuild != nil }
        let asked = stage.server.total
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(stage.server.total, asked, "it was loaded with nobody looking")
        XCTAssertTrue(container.isCovered)

        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        try await self.waitUntil { !container.isCovered && stage.keeper.loadState == .loaded }
        XCTAssertFalse(container.isCovered)
        let back = try await webView.evaluateJavaScript(Self.whereItIs) as? String
        XCTAssertEqual(back, "/app/search/,not sent,1,3,900")
    }

    func testAClosedPageThatLosesItsProcessOpensWhereItWasLeft() async throws {
        for (change, expected) in [
            ("nothing", "/app/search/,not sent,1,3,900"), ("page lock", "/app/search/,,0,0,0"),
            ("another place", "/app/import/,,0,0,0"), ("another journal", "/,,0,0,0"), ("another owner", "/,,0,0,0"),
        ] {
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, _) = try await self.readyPage(on: stage)
            let identity = try XCTUnwrap(stage.keeper.page?.identity)
            try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
            if change == "page lock" { stage.server.page = Self.page.replacingOccurrences(of: "?? 'content'", with: "?? 'locked'") }
            stage.shell.close()
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            try Self.loseProcess(of: webView)
            try await self.waitUntil { stage.keeper.page == nil }
            XCTAssertNil(stage.keeper.page, change)
            let asked = stage.server.total
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(Self.asked(of: stage.server, since: asked), "", "\(change): it was loaded with nobody looking")
            if change == "another journal" {
                stage.appConfig.seedUITestPairing(deviceID: "another-journal")
                try await Task.sleep(for: .milliseconds(100))
            }
            if change == "another owner" {
                let entry = try XCTUnwrap(URL(string: "http://127.0.0.1/"))
                XCTAssertNil(stage.keeper.takeLeftPlace(for: .init(web: identity.web, journal: identity.journal, ownerID: UUID()), url: entry))
            }

            stage.shell.open(change == "another place" ? "/app/import/" : "/")
            try await self.waitUntil { stage.webViews.count == 1 && stage.keeper.loadState == .loaded && !stage.keeper.isCovered }
            XCTAssertFalse(stage.keeper.isCovered, change)
            let next = try XCTUnwrap(stage.webViews.first)
            XCTAssertFalse(next === webView, change)
            try await self.waitForReady(next)
            let back = try await next.evaluateJavaScript(Self.whereItIs) as? String
            XCTAssertEqual(back, expected, change)
            XCTAssertFalse(stage.server.paths.contains { $0.contains("private") }, "the address it was at was kept")

            // From here it is a page like any other.
            guard change == "nothing" else { continue }
            stage.shell.close()
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            stage.shell.open()
            try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
            XCTAssertTrue(stage.webViews.first === next)
        }
    }

    func testAPageGivenUpForMemoryOrANewPortComesBackWhereItWas() async throws {
        for (reason, isOpen, isLocked) in [("memory", false, false), ("port", false, false), ("port", true, false), ("port", true, true)] {
            let name = "\(reason), open \(isOpen), locked \(isLocked)"
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, _) = try await self.readyPage(on: stage)
            try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
            if !isOpen {
                stage.shell.close()
                try await self.waitUntil { stage.keeper.hasHiddenPage }
            }
            var server = stage.server
            if reason == "memory" {
                NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            } else {
                server = try FenceServer(page: isLocked ? Self.page.replacingOccurrences(of: "?? 'content'", with: "?? 'locked'") : Self.page)
                stage.tunnel.forceConnected(port: Int(try await server.start()), via: .lan)
            }
            defer { if server !== stage.server { server.stop() } }
            try await self.waitUntil { webView.url?.absoluteString == "about:blank" }
            XCTAssertEqual(webView.url?.absoluteString, "about:blank", name)
            if !isOpen {
                XCTAssertNil(stage.keeper.page, name)
                stage.shell.open()
            }
            try await self.waitUntil {
                stage.webViews.count == 1 && stage.webViews.first !== webView && stage.keeper.loadState == .loaded && !stage.keeper.isCovered
            }
            let next = try XCTUnwrap(stage.webViews.first, name)
            XCTAssertFalse(next === webView, name)
            XCTAssertFalse(stage.keeper.isCovered, name)
            try await self.waitForReady(next)
            let back = try await next.evaluateJavaScript(Self.whereItIs) as? String
            XCTAssertEqual(back, isLocked ? "/app/search/,,0,0,0" : "/app/search/,not sent,1,3,900", name)
            XCTAssertEqual(server.loads(of: "/app/search/"), 1, name)
        }
    }

    /// The app leaves, and the page can't be shown to be silent in time, so the app ends it. That
    /// is no doing of the owner's, and on return they are where they were, also if the journal then
    /// comes back at another port. Not behind a lock.
    func testAPageEndedToBeSafeComesBackWhereItWas() async throws {
        let fence = JournalPageFence.shared
        let delete = fence.deleteCookie
        defer { fence.deleteCookie = delete }
        for (cause, page, comesBack) in [
            ("marks unanswered", "open", "here"), ("marks unanswered", "closed", "here"), ("marks unanswered", "open", "elsewhere"),
            ("marks unanswered", "opened again", "here"), ("marks unanswered", "opened again", "locked"),
            ("marks unanswered", "open", "refused"),
            ("busy script", "open", "here"), ("busy script", "closed", "here"),
            ("cookie not cleared", "open", "here"), ("cookie not cleared", "closed", "here"),
            ("no time", "open", "here"), ("no time", "closed", "elsewhere"), ("no time", "open", "locked"),
        ] {
            let name = "\(cause), \(page), \(comesBack)"
            let isOpen = page != "closed"
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, _) = try await self.readyPage(on: stage)
            try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
            if page != "open" {
                stage.shell.close()
                try await self.waitUntil { stage.keeper.hasHiddenPage && fence.isBlocked(webView) }
            }
            if page == "opened again" {
                // Nothing is touched, so all the app knows is from before.
                stage.shell.open()
                try await self.waitUntil { !stage.keeper.isCovered }
            }
            switch cause {
            case "marks unanswered": stage.server.ignoresMarks = true
            case "busy script":
                // At once and not with a timer, which a page out of any window only gets to later. And
                // for longer than a closed page has in all: 5 s for replies, then 2.7 s to say that
                // it waits for nothing. One that says so in time is rightly kept.
                webView.evaluateJavaScript("{ const end = Date.now() + 12000; while (Date.now() < end) {} } 0") { _, _ in }
                try await Task.sleep(for: .milliseconds(50))
            case "cookie not cleared": fence.deleteCookie = { _, _ in }
            default: break
            }
            let center = NotificationCenter.default
            let scene = try XCTUnwrap(stage.window.windowScene)
            center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
            let hasTime = cause != "no time"
            let time = JournalPageBackgroundTime(fence: fence, system: .init(begin: { _ in hasTime ? 1 : nil }, end: { _ in }))
            time.appLeft()
            // The page itself may be too busy to say where it is.
            try await self.waitUntil { webView.navigationDelegate == nil }
            XCTAssertNil(webView.navigationDelegate, "\(name): the page was not ended")
            XCTAssertFalse(stage.keeper.page?.webView === webView, name)

            fence.deleteCookie = delete
            stage.server.ignoresMarks = false
            // The app is back before its link is.
            center.post(name: UIScene.willEnterForegroundNotification, object: scene)
            try await Task.sleep(for: .milliseconds(100))
            var server = stage.server
            let port: Int
            if comesBack == "refused" { server.pageStatus = 403 }
            if comesBack == "here" || comesBack == "refused" {
                port = server.port
                await fence.open(port: port)
            } else {
                server = try FenceServer(page: comesBack == "locked" ? Self.page.replacingOccurrences(of: "?? 'content'", with: "?? 'locked'") : Self.page)
                port = Int(try await server.start())
                stage.tunnel.forceConnected(port: port, via: .lan)
            }
            defer { if server !== stage.server { server.stop() } }
            if !isOpen {
                XCTAssertNil(stage.keeper.page, name)
                stage.shell.open()
            }
            try await self.waitUntil {
                stage.webViews.count == 1 && stage.webViews.first !== webView && stage.webViews.first?.url?.port == port
                    && stage.keeper.loadState == .loaded && !stage.keeper.isCovered
            }
            let next = try XCTUnwrap(stage.webViews.first, name)
            XCTAssertFalse(next === webView, name)
            XCTAssertFalse(stage.keeper.isCovered, name)
            try await self.waitForReady(next)
            let back = try await next.evaluateJavaScript(Self.whereItIs) as? String
            let isTheirs = comesBack != "locked" && comesBack != "refused"
            XCTAssertEqual(back, isTheirs ? "/app/search/,not sent,1,3,900" : "/app/search/,,0,0,0", name)
        }
    }

    /// A pairing that ends takes the place with it, whatever ended the page before.
    func testAPageEndedWithItsPairingLeavesNoPlace() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        XCTAssertTrue(stage.keeper.hasLeftPlace)
        JournalPageFence.shared.retireAll()
        XCTAssertNil(stage.keeper.page)
        XCTAssertFalse(stage.keeper.hasLeftPlace)
    }

    func testAPlaceIsAViewAndADayAndNothingElse() throws {
        for (path, expected) in [
            "/app/transcripts/20261223": "/app/transcripts/20261223",
            "/app/transcripts/20261223/": "/app/transcripts/20261223",
            "/app/transcripts/20261323": "/app/transcripts/",
            "/app/notifications/someone": "/app/notifications/",
            "/app/search/": "/app/search/",
            "/app/": nil, "/": nil, "/elsewhere/": nil, "/app/A%20b/": nil,
        ] as [String: String?] {
            XCTAssertEqual(JournalPagePlace.namedPath(path), expected, path)
        }
        let entry = try XCTUnwrap(URL(string: "http://127.0.0.1:1/app/connections/?invite=1#add"))
        let elsewhere = JournalPagePlace(url: URL(string: "http://127.0.0.1:1/app/search/?q=private#x"), mark: nil)
        XCTAssertEqual(elsewhere?.address(on: entry)?.absoluteString, "http://127.0.0.1:1/app/search/")
        let there = JournalPagePlace(url: entry, mark: .init(path: "/app/search/", scrollY: 9, draft: nil))
        XCTAssertEqual(there?.address(on: entry), entry)
        XCTAssertNil(there?.mark, "a mark from another view came along")
    }

    private static let whereItIs = """
        (() => {
          const field = document.getElementById('journal-search-query');
          return [location.pathname + location.search, field.value, field.selectionStart, field.selectionEnd, Math.round(scrollY)].join();
        })()
        """

    private func reader(of webView: WKWebView) throws -> JournalPlaceReader {
        try XCTUnwrap((webView.navigationDelegate as? JournalWebView.Coordinator)?.placeReader)
    }

    private func type(_ text: String, in webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
            const field = document.getElementById('journal-search-query');
            field.value = text;
            field.setSelectionRange(1, 3);
            field.dispatchEvent(new Event('input', { bubbles: true }));
            """, arguments: ["text": text], contentWorld: .page)
    }

    /// In Search, at an address that carries an earlier query, with something typed since.
    private func leaveSearchHalfTyped(_ webView: WKWebView, _ reader: JournalPlaceReader) async throws {
        _ = try await webView.evaluateJavaScript("history.pushState({}, '', '/app/search/?q=private'); scrollTo(0, 900); 0")
        try await self.type("not sent", in: webView)
        try await self.waitUntil { reader.mark?.draft?.text == "not sent" && reader.mark?.scrollY == 900 }
        XCTAssertEqual(reader.mark?.draft, .init(text: "not sent", selectionStart: 1, selectionEnd: 3))
    }

    /// The real thing: the process is killed, as the system does it, and WebKit tells the app.
    private static func loseProcess(of webView: WKWebView) throws {
        try XCTSkipUnless(webView.responds(to: NSSelectorFromString("_webProcessIdentifier")), "this WebKit doesn't name its process")
        let process = try XCTUnwrap((webView.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value)
        XCTAssertGreaterThan(process, 0)
        XCTAssertEqual(kill(process, SIGKILL), 0, "errno \(errno)")
    }

    // MARK: - Leaving the app

    func testThePageIsCoveredBeforeTheAppsPictureAndUntilItHasCheckedItself() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        let scene = try XCTUnwrap(webView.window?.windowScene)
        let center = NotificationCenter.default
        _ = try await webView.evaluateJavaScript("document.getElementById('draft').value = 'not sent'; document.getElementById('draft').focus(); 0")

        // Control Center and banners only make the window inactive.
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        XCTAssertFalse(container.isCovered)
        center.post(name: UIScene.didActivateNotification, object: scene)

        _ = try await webView.evaluateJavaScript("answerWith = ''; 0")
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        // At once: the system takes its picture as soon as the app has been told.
        XCTAssertTrue(container.isCovered)
        XCTAssertTrue(Self.isCoveringAll(of: container))
        XCTAssertTrue(webView.accessibilityElementsHidden)
        XCTAssertFalse(Self.holdsKeyboard(webView))
        try await Task.sleep(for: .milliseconds(100))

        center.post(name: UIScene.willEnterForegroundNotification, object: scene)
        center.post(name: UIScene.didActivateNotification, object: scene)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(container.isCovered, "it was shown before it had checked itself")
        let told = try await webView.evaluateJavaScript("told.join()") as? String
        XCTAssertEqual(told, "hidden,visible")

        XCTAssertTrue(webView.accessibilityElementsHidden, "it could be read through its cover")
        _ = try await webView.evaluateJavaScript("answerWith = 'locked'; settle(last); 0")
        try await self.waitUntil { !container.isCovered && !webView.accessibilityElementsHidden }
        XCTAssertFalse(container.isCovered)
        XCTAssertFalse(webView.accessibilityElementsHidden)
        let kept = try await webView.evaluateJavaScript("[marker, document.getElementById('draft').value].join()") as? String
        XCTAssertEqual(kept, "\(marker),not sent")
        XCTAssertEqual(stage.server.loads(of: "/"), 1)
    }

    func testAPageStillBeingOpenedAsTheAppLeavesIsNotToldItIsSeen() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let scene = try XCTUnwrap(webView.window?.windowScene)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage && JournalPageFence.shared.isBlocked(webView) }

        let gate = CookieGate()
        gate.hold()
        defer { gate.restore() }
        stage.shell.open()
        try await self.waitUntil { gate.waiting == 1 }
        XCTAssertEqual(gate.waiting, 1)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        gate.open()
        try await Task.sleep(for: .milliseconds(500))
        var told = try await webView.evaluateJavaScript("told.join()") as? String
        XCTAssertEqual(told?.contains("visible"), false, "it was told it is seen with the app in the background")
        XCTAssertTrue(stage.keeper.isCovered)

        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered)
        told = try await webView.evaluateJavaScript("told.filter(state => state === 'visible').length + ''") as? String
        XCTAssertEqual(told, "1")
    }

    func testAPageReplacedInTheBackgroundStaysCoveredAndIsToldOnReturn() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, marker) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        let scene = try XCTUnwrap(webView.window?.windowScene)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        stage.keeper.reloadToken += 1
        try await self.waitUntil { stage.server.loads(of: "/") == 2 && stage.keeper.loadState == .loaded }
        try await self.waitForReady(webView)
        XCTAssertTrue(container.isCovered, "a page that arrived in the background was uncovered there")
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        try await self.waitUntil { !container.isCovered }
        XCTAssertFalse(container.isCovered)
        let next = try await webView.evaluateJavaScript("marker") as? Double
        XCTAssertNotEqual(next, marker)
    }

    /// Its page has gone, and nothing acts for the pane any more. The old document may still be in it.
    func testAPaneWhosePageHasEndedStaysCovered() async throws {
        for moment in ["while away", "before leaving"] {
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, _) = try await self.readyPage(on: stage)
            let pane = try XCTUnwrap(webView.superview as? JournalWebContainer)
            let scene = try XCTUnwrap(webView.window?.windowScene)
            let center = NotificationCenter.default
            if moment == "while away" { center.post(name: UIScene.didEnterBackgroundNotification, object: scene) }
            JournalPageFence.shared.retireAll()
            if moment == "before leaving" { center.post(name: UIScene.didEnterBackgroundNotification, object: scene) }
            XCTAssertTrue(Self.isCoveringAll(of: pane), "\(moment): the old page could be seen")
            center.post(name: UIScene.willEnterForegroundNotification, object: scene)
            // Whatever comes next is in a pane of its own.
            for _ in 0..<40 {
                XCTAssertTrue(pane.window == nil || pane.webView !== webView || Self.isCoveringAll(of: pane), "\(moment): it was uncovered")
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// What a page asks in a panel is drawn above the cover.
    func testLeavingTheAppCancelsWhatThePageWasAsking() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let coordinator = try XCTUnwrap(stage.keeper.page?.coordinator)
        webView.evaluateJavaScript("setTimeout(() => { window.answer = String(confirm('Made up?')); }, 0); 0", completionHandler: nil)
        try await self.waitUntil { coordinator.panels.openAlert != nil }
        let alert = try XCTUnwrap(coordinator.panels.openAlert)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: try XCTUnwrap(webView.window?.windowScene))
        XCTAssertNil(coordinator.panels.openAlert)
        try await self.waitUntil { alert.presentingViewController == nil }
        XCTAssertNil(alert.presentingViewController)
        let answer = try await webView.evaluateJavaScript("answer") as? String
        XCTAssertEqual(answer, "false")
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: try XCTUnwrap(webView.window?.windowScene))
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered)
    }

    /// The journal's pages took part, and since the last one was loaded they no longer do.
    func testAPageThatNoLongerTakesPartIsUncoveredOnReturn() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        let scene = try XCTUnwrap(webView.window?.windowScene)
        stage.server.page = "<!doctype html><script>window.marker = 1; window.isReady = true;</script>"
        stage.server.saysItWaits = false
        webView.load(URLRequest(url: try XCTUnwrap(webView.url)))
        try await self.waitUntil { stage.server.loads(of: "/") == 2 && stage.keeper.loadState == .loaded && !webView.isLoading }
        try await self.waitForReady(webView)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertTrue(container.isCovered)
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        try await self.waitUntil { !container.isCovered }
        XCTAssertFalse(container.isCovered, "it waits for a page that can't answer")
    }

    /// An answer that leaves the page where it is, or a page the journal serves with an error, is no reason to show the page
    /// before it has checked its lock.
    func testAPageIsStillAskedAfterAnAnswerWithNothingToShow() async throws {
        for next in ["/nothing", "/app/failed/"] {
            let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(400)))
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            let scene = try XCTUnwrap(webView.window?.windowScene)
            if next != "/nothing" { stage.server.pageStatus = 500 }
            _ = try await webView.evaluateJavaScript("window.isReady = false; location.href = '\(next)'; 0")
            try await self.waitUntil { stage.server.loads(of: next) == 1 && !webView.isLoading }
            XCTAssertEqual(stage.server.loads(of: next), 1, next)
            if next == "/nothing" {
                try await Task.sleep(for: .milliseconds(300))
                let still = try await webView.evaluateJavaScript("marker") as? Double
                XCTAssertEqual(still, marker, "the page that asked for it has gone")
            } else {
                try await self.waitForReady(webView)
            }
            _ = try await webView.evaluateJavaScript("answerWith = 'unverified'; 0")
            NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
            XCTAssertTrue(container.isCovered, next)
            NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
            try await self.waitUntil {
                XCTAssertTrue(container.isCovered, "\(next): it was shown before it had checked its lock")
                return self.isStalled(stage.keeper) || !container.isCovered
            }
            XCTAssertTrue(self.isStalled(stage.keeper), next)
            _ = try await webView.evaluateJavaScript("answerWith = 'content'; 0")
            XCTAssertTrue(stage.keeper.askAgain(), next)
            try await self.waitUntil { !container.isCovered }
            XCTAssertFalse(container.isCovered, next)
        }
    }

    /// Slow to say anything isn't the same as not taking part.
    func testAPageThatIsSlowToSayItIsReadyStaysCovered() async throws {
        let slow = Self.page.replacingOccurrences(of: "say('continuity.ready')", with: "new Promise((go) => setTimeout(go, 900)).then(() => say('continuity.ready'))")
        XCTAssertNotEqual(slow, Self.page)
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(300)))
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        stage.server.page = slow
        try Self.loseProcess(of: webView)
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertTrue(self.isStalled(stage.keeper))
        XCTAssertTrue(stage.keeper.isCovered, "a page that hadn't checked its lock was shown")
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered, "it answered, and was left covered")
    }

    /// An older journal's page, which can never answer.
    /// Stands for a page of an older journal: it has a lock, and says nothing to the app.
    private static let olderPage = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>html[data-dashboard-covered] body > :not(#dashboard-lock-screen) { display: none !important }</style></head>
        <body><textarea id="draft"></textarea><p>made-up words</p>
        <dialog id="dashboard-lock-screen">made-up PIN screen<input id="dashboard-lock-pin"></dialog><script>
        window.marker = 1 + Math.random();
        window.isReady = true;
        const root = document.documentElement;
        const screen = document.getElementById('dashboard-lock-screen');
        // The PIN the page knows of, and the one its owner has been let in with.
        window.known = 'off';
        const grant = () => JSON.parse(localStorage.getItem('solstone:dashboard-grant:made-up') ?? 'null');
        const judge = () => {
            const isOpen = known === 'off' || grant()?.revision === known;
            root.toggleAttribute('data-dashboard-covered', !isOpen);
            if (!isOpen && !screen.open) { screen.showModal(); }
            if (isOpen && screen.open) { screen.close(); }
        };
        let pending = null;
        window.solDashboardLock = {
            get enabled() { return known !== 'off'; },
            get deviceEnabled() { return false; },
            refresh() {
                pending ??= (window.lateAnswer ?? fetch('/api/dashboard-lock', { cache: 'no-store' }).then((reply) => reply.json()))
                    .then((policy) => { known = policy.revision; judge(); }, () => {})
                    .finally(() => { pending = null; window.lateAnswer = undefined; });
                return pending;
            },
            heartbeat(revision) {
                if (revision === known) { return judge(); }
                root.setAttribute('data-dashboard-covered', '');
                if (!screen.open) { screen.showModal(); }
                this.refresh();
            },
        };
        window.letIn = (revision) => {
            known = revision;
            localStorage.setItem('solstone:dashboard-grant:made-up', JSON.stringify({ revision, activity: Date.now() }));
        };
        if (root.hasAttribute('data-dashboard-covered')) { screen.showModal(); }
        </script></body></html>
        """

    /// One of a journal from before there was a lock. All its own pages have this list.
    private static let pageWithoutALock = "<!doctype html><nav id=\"app-rail\"></nav><script>window.marker = 1 + Math.random(); window.isReady = true;</script>"

    /// What that journal sends once it has a PIN.
    private static let lockedOlderPage = JournalPageKeeperTests.olderPage
        .replacingOccurrences(of: "<!doctype html><html>", with: "<!doctype html><html data-dashboard-covered>")
        .replacingOccurrences(of: "window.known = 'off'", with: "window.known = 'made-up-2'")

    private func leaveAndReturn(_ container: JournalWebContainer, meanwhile: () async throws -> Void = {}) async throws {
        let scene = try XCTUnwrap(container.window?.windowScene)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertTrue(Self.isCoveringAll(of: container))
        XCTAssertTrue(container.webView?.accessibilityElementsHidden == true)
        try await meanwhile()
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        XCTAssertTrue(container.isCovered, "it was shown before anything was known of its lock")
    }

    /// Such a page can't say how it stands, so the journal is asked anew on each return.
    func testAnOlderPageIsShownOnlyOnceItsLockIsKnown() async throws {
        for (name, lock, letIn) in [
            ("no PIN", FenceServer.Lock.off, nil), ("a PIN set meanwhile", .pin, nil),
            ("a PIN the owner had given", .pin, "made-up-2"), ("another PIN than the one they had given", .pin, "made-up-1"),
            ("a PIN taken away", .off, "made-up-1"), ("an answer from before the PIN comes late", .pin, "late"),
        ] as [(String, FenceServer.Lock, String?)] {
            let stage = try await self.stage(page: Self.olderPage, takesPart: false)
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            _ = try await webView.evaluateJavaScript("""
                document.getElementById('draft').value = 'not sent';
                fetch('/api/dashboard-lock').catch(() => {});
                0
                """)
            try await self.waitUntil { stage.server.lockReads == 1 }
            if letIn == "late" {
                _ = try await webView.evaluateJavaScript("""
                    window.lateAnswer = new Promise((done) => setTimeout(() => done({ enabled: false, revision: 'off' }), 700));
                    solDashboardLock.refresh();
                    0
                    """)
            } else if let letIn {
                _ = try await webView.evaluateJavaScript("letIn('\(letIn)'); 0")
            }
            try await self.leaveAndReturn(container) { stage.server.lock = lock }
            // SwiftUI lets VoiceOver in a moment after the page is seen.
            try await self.waitUntil { !container.isCovered && !webView.accessibilityElementsHidden }
            XCTAssertFalse(container.isCovered, name)
            XCTAssertFalse(webView.accessibilityElementsHidden, name)
            XCTAssertGreaterThanOrEqual(stage.server.lockReads, 2, "\(name): the journal wasn't asked again")
            for moment in ["at once", "later"] {
                let isLocked = try await webView.evaluateJavaScript("root.hasAttribute('data-dashboard-covered') && screen.open") as? Bool
                XCTAssertEqual(isLocked, lock == .pin && letIn != "made-up-2", "\(name), \(moment): the words were shown")
                try await Task.sleep(for: .milliseconds(moment == "at once" ? 800 : 0))
            }
            let kept = try await webView.evaluateJavaScript("[marker, document.getElementById('draft').value].join()") as? String
            XCTAssertEqual(kept, "\(marker),not sent", name)
            XCTAssertEqual(stage.server.loads(of: "/"), 1, name)
        }
    }

    /// Its lock can't be reached from here, or there isn't one, so nothing on it can ask for the
    /// PIN. The journal sends a locked page instead, and that is what is shown.
    func testAnOlderPageThatCannotAskForThePINIsLoadedAgainStillCovered() async throws {
        for (name, breaking) in [
            ("no lock", "delete window.solDashboardLock; screen.remove(); 0"),
            ("its own files are missing", "solDashboardLock.refresh = () => undefined; 0"),
            ("the way in isn't there", "document.getElementById('dashboard-lock-pin').remove(); 0"),
        ] {
            let stage = try await self.stage(page: Self.olderPage, takesPart: false)
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            _ = try await webView.evaluateJavaScript("history.replaceState(null, '', '/#made-up'); \(breaking)")
            try await self.leaveAndReturn(container) {
                stage.server.lock = .pin
                stage.server.page = Self.lockedOlderPage
            }
            guard name != "the way in isn't there" else {
                // It is locked, and only the way out of that is missing. Nothing is lost for it.
                try await Task.sleep(for: .milliseconds(700))
                XCTAssertTrue(container.isCovered, name)
                XCTAssertEqual(stage.server.loads(of: "/"), 1, name)
                continue
            }
            try await self.waitUntil { !container.isCovered }
            XCTAssertFalse(container.isCovered, name)
            XCTAssertEqual(stage.server.loads(of: "/"), 2, name)
            let isLocked = try await webView.evaluateJavaScript("marker !== \(marker) && root.hasAttribute('data-dashboard-covered') && screen.open") as? Bool
            XCTAssertEqual(isLocked, true, "\(name): the words were shown")
        }
    }

    /// It is loaded again, and then the page the journal was opened on. If that doesn't bring the
    /// PIN either, it stays covered, and the
    /// owner's own try loads it afresh, because nothing was typed into it.
    func testAPageWithoutThePINIsNotLoadedOverAndOver() async throws {
        let stage = try await self.stage(
            page: "<!doctype html><p>made-up words</p><script>window.marker = 1 + Math.random(); window.isReady = true;</script>", takesPart: false,
            keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(800))
        )
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        try await self.leaveAndReturn(container) { stage.server.lock = .pin }
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertTrue(container.isCovered)
        XCTAssertEqual(stage.server.loads(of: "/"), 3)
        XCTAssertTrue(stage.keeper.askAgain())
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertFalse(stage.keeper.askAgain(), "there would be no way out of it")
        XCTAssertTrue(container.isCovered)
        XCTAssertEqual(stage.server.loads(of: "/"), 3, "it was loaded over and over")
        // As Try again does it. The journal sends a page that can ask now.
        stage.server.page = Self.lockedOlderPage
        stage.keeper.reloadToken += 1
        try await self.waitUntil { !container.isCovered }
        XCTAssertFalse(container.isCovered)
        XCTAssertEqual(stage.server.loads(of: "/"), 4)
        let isLocked = try await webView.evaluateJavaScript("root.hasAttribute('data-dashboard-covered') && screen.open") as? Bool
        XCTAssertEqual(isLocked, true)
    }

    /// The owner leaves again while that is on its way. What arrives meanwhile is asked on the return.
    func testLeavingWhileAPageIsLoadedForItsPINShowsNothing() async throws {
        let stage = try await self.stage(page: "<!doctype html><p>made-up words</p><script>window.marker = 1; window.isReady = true;</script>", takesPart: false)
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        try await self.leaveAndReturn(container) {
            stage.server.lock = .pin
            stage.server.page = Self.lockedOlderPage
            stage.server.delay = 0.6
        }
        try await self.waitUntil { stage.server.loads(of: "/") == 2 }
        try await self.leaveAndReturn(container) {
            try await Task.sleep(for: .seconds(1))
            XCTAssertTrue(container.isCovered)
        }
        try await self.waitUntil { !container.isCovered }
        XCTAssertFalse(container.isCovered)
        let isLocked = try await webView.evaluateJavaScript("root.hasAttribute('data-dashboard-covered') && screen.open") as? Bool
        XCTAssertEqual(isLocked, true, "the words were shown")
        XCTAssertLessThanOrEqual(stage.server.loads(of: "/"), 3)
    }

    /// A page of its own, such as one that shows a source, has no lock to ask for the PIN with. The
    /// page the journal was opened on does, and it also shows if there never was a lock.
    func testAPageOfItsOwnGivesWayToTheJournalsPage() async throws {
        for lock in [FenceServer.Lock.pin, .missing, .off] {
            let what = "\(lock)"
            let stage = try await self.stage(page: "<!doctype html><p>made-up words</p><script>window.marker = 1; window.isReady = true;</script>", takesPart: false)
            defer { stage.end() }
            let (webView, _) = try await self.readyPage(on: stage)
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            _ = try await webView.evaluateJavaScript("window.isReady = false; location.href = '/app/source/'; 0")
            try await self.waitUntil { webView.url?.path() == "/app/source/" && !webView.isLoading }
            try await self.waitForReady(webView)
            try await self.leaveAndReturn(container) {
                stage.server.lock = lock
                // Nothing on it shows what it is, but the app has just asked for it.
                let plain = "<!doctype html><p>made-up opening page</p><script>window.isReady = true;</script>"
                stage.server.openingPage = lock == .pin ? Self.lockedOlderPage : plain
            }
            try await self.waitUntil { !container.isCovered }
            XCTAssertFalse(container.isCovered, what)
            XCTAssertEqual(webView.url?.path(), lock == .off ? "/app/source/" : "/", what)
            guard lock == .pin else { continue }
            let isLocked = try await webView.evaluateJavaScript("root.hasAttribute('data-dashboard-covered') && screen.open") as? Bool
            XCTAssertEqual(isLocked, true, what)
        }
    }

    /// The page is loaded once more while the journal is out of reach, and what comes is the link's
    /// word for that. It gives way to the page as soon as the journal is back.
    func testTheWordThatTheJournalIsOutOfReachGivesWayToThePage() async throws {
        for lock in [FenceServer.Lock.off, .pin, .missing] {
            let what = "\(lock)"
            let stage = try await self.stage(
                page: Self.olderPage, takesPart: false,
                keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(500)), isOpen: false
            )
            defer { stage.end() }
            stage.shell.open("/app/search/")
            let (webView, _) = try await self.readyPage(on: stage)
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            stage.server.isOutOfReach = true
            stage.server.lock = .failing
            try Self.loseProcess(of: webView)
            try await self.waitUntil { stage.server.loads(of: "/app/search/") == 2 && self.isStalled(stage.keeper) }
            XCTAssertTrue(container.isCovered, what)
            stage.server.isOutOfReach = false
            stage.server.lock = lock
            stage.server.page = lock == .pin ? Self.lockedOlderPage : lock == .missing ? Self.pageWithoutALock : Self.olderPage
            stage.keeper.connectionReturned()
            try await self.waitUntil { !container.isCovered }
            XCTAssertFalse(container.isCovered, what)
            try await self.waitForReady(webView)
            XCTAssertEqual(webView.url?.path(), "/app/search/", what)
            XCTAssertEqual(stage.server.loads(of: "/app/search/"), 3, what)
            XCTAssertEqual(stage.server.loads(of: "/"), 0, "\(what): the owner's place was lost")
        }
    }

    /// The same with a page that takes part. It is put back where it was once there is a page.
    func testAPlaceIsKeptWhileTheJournalIsOutOfReach() async throws {
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(500)))
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
        stage.server.isOutOfReach = true
        stage.server.lock = .failing
        try Self.loseProcess(of: webView)
        try await self.waitUntil { stage.server.loads(of: "/app/search/") == 1 && self.isStalled(stage.keeper) }
        XCTAssertTrue(container.isCovered)
        stage.server.isOutOfReach = false
        stage.server.lock = .off
        stage.keeper.connectionReturned()
        try await self.waitUntil { !container.isCovered && stage.keeper.loadState == .loaded }
        XCTAssertFalse(container.isCovered)
        try await self.waitForReady(webView)
        let back = try await webView.evaluateJavaScript(Self.whereItIs) as? String
        XCTAssertEqual(back, "/app/search/,not sent,1,3,900")
    }

    func testOnlyAnUnlockedNoteCanShowItsSandboxedAttachment() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        for path in ["/silent", "/app/import/api/note-asset/20261223/120000/0", "/app/import/api/note-asset/20261223/120000/1"] {
            let admission = DashboardAdmission(preference: preference)
            let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { admission }))
            defer { stage.end() }
            await admission.unlock()
            let (webView, _) = try await self.readyPage(on: stage)
            try await self.waitUntil { admission.admitted && !admission.waitingForPage && Self.isTouched(webView, in: stage.window) }
            let host = try XCTUnwrap(admission.activeHost)
            var clock = Date()
            host.assetIdle = WebTileIdleWatch(now: { clock })
            _ = try await webView.callAsyncJavaScript("""
                window.solDashboardLock = { deviceUnlockVersion: 1, deviceState() {}, deviceScreenLocked() {} };
                await solstoneJournalHost.send({ type: 'dashboardLock.policy', id: 'p', version: 1, pinEnabled: true, timeoutSeconds: 300 });
                """, contentWorld: .page)
            XCTAssertTrue(admission.pinEnabled)
            if path == "/silent" {
                _ = try await webView.evaluateJavaScript("location.href = '/silent'; 0")
                try await self.waitUntil { admission.waitingForPage && stage.server.loads(of: path) == 1 }
                XCTAssertTrue(webView.isLoading)
                admission.handleScenePhase(.active)
                try await self.waitUntil { webView.url?.path == path && !webView.isLoading }
                XCTAssertEqual(webView.url?.path, path)
                try await self.waitUntil { admission.waitingForPage && !Self.isTouched(webView, in: stage.window) }
                XCTAssertTrue(admission.waitingForPage, "the old page answered for the silent page")
                XCTAssertFalse(Self.isTouched(webView, in: stage.window))
                continue
            }
            try await self.openFile(path, in: webView)
            try await self.waitUntil { !admission.waitingForPage && Self.isTouched(webView, in: stage.window) }
            XCTAssertFalse(admission.waitingForPage, path)
            XCTAssertTrue(Self.isTouched(webView, in: stage.window))
            XCTAssertFalse(stage.keeper.isCovered)
            XCTAssertTrue(webView.gestureRecognizers?.contains { $0 is TouchDownWatcher } == true)
            let scroll = webView.gestureRecognizers?.compactMap { $0 as? UIPanGestureRecognizer }
                .first { $0.allowedScrollTypesMask == .all && $0.allowedTouchTypes.isEmpty }
            XCTAssertNotNil(scroll)
            admission.applyPolicy(pinEnabled: true, timeoutSeconds: 0)
            clock.addTimeInterval(59)
            host.assetUsed()
            clock.addTimeInterval(59)
            host.tileUsed()
            clock.addTimeInterval(59)
            host.checkAssetIdle()
            XCTAssertTrue(admission.admitted)
            clock.addTimeInterval(1)
            host.checkAssetIdle()
            XCTAssertTrue(admission.covered)
            try await self.waitUntil { webView.window == nil }
            XCTAssertNil(webView.window)
            await admission.unlock()
            XCTAssertTrue(admission.admitted)
            admission.applyPolicy(pinEnabled: true, timeoutSeconds: 300)
            clock.addTimeInterval(299)
            host.checkAssetIdle()
            XCTAssertTrue(admission.admitted)
            clock.addTimeInterval(1)
            host.checkAssetIdle()
            XCTAssertTrue(admission.covered)
            await admission.unlock()
            admission.away(at: clock)
            admission.returned(at: clock.addingTimeInterval(300))
            XCTAssertTrue(admission.covered)
            await admission.unlock()
            admission.deviceLocked()
            try await self.waitUntil { webView.window == nil }
            XCTAssertTrue(admission.covered)
            await admission.unlock()
            try await self.waitUntil { Self.isTouched(webView, in: stage.window) }
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            try await self.leaveAndReturn(container) { stage.server.lock = .off }
            try await self.waitUntil { !container.isCovered }
            XCTAssertFalse(container.isCovered)
            stage.keeper.reloadToken += 1
            try await self.waitUntil { webView.url?.path == "/" && !admission.waitingForPage }
            XCTAssertEqual(webView.url?.path, "/")
            XCTAssertFalse(admission.waitingForPage)
            XCTAssertEqual(stage.server.loads(of: path), 1)
        }
    }

    func testAnAnsweredDashboardRemainsAdmittedAfterALateLoadFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        let admission = DashboardAdmission(preference: preference)
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { admission }))
        defer { stage.end() }
        await admission.unlock()
        let (webView, _) = try await self.readyPage(on: stage)
        let coordinator = try XCTUnwrap(stage.keeper.page?.coordinator)
        try await self.waitUntil { !admission.waitingForPage && Self.isTouched(webView, in: stage.window) }
        _ = try await webView.callAsyncJavaScript("""
            window.solDashboardLock = { deviceUnlockVersion: 1, deviceState() {}, deviceScreenLocked() {} };
            await solstoneJournalHost.send({ type: 'dashboardLock.policy', id: 'p', version: 1, pinEnabled: true, timeoutSeconds: 300 });
            """, contentWorld: .page)
        XCTAssertTrue(admission.pinEnabled)
        XCTAssertFalse(admission.waitingForPage)
        coordinator.webView(webView, didFail: nil, withError: URLError(.networkConnectionLost))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(admission.admitted)
        XCTAssertFalse(admission.waitingForPage)
    }

    func testNoteAssetNeedsAnExactResponseAndAnUninterruptedUnlock() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var passcode = true
        let preference = DashboardLockPreference(directory: directory, capability: { (passcode, nil) }) { _ in true }
        await preference.setEnabled(true)
        let admission = DashboardAdmission(preference: preference)
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { admission }))
        defer { stage.end() }
        await admission.unlock()
        let (webView, _) = try await self.readyPage(on: stage)
        try await self.waitUntil { !admission.waitingForPage && Self.isTouched(webView, in: stage.window) }
        let host = try XCTUnwrap(admission.activeHost)
        let path = "/app/import/api/note-asset/20261223/120000/0"
        let url = try XCTUnwrap(URL(string: path, relativeTo: webView.url)?.absoluteURL)
        func answer(_ asset: URL, type: String = "image/png", policy: String = "default-src 'none'; sandbox") throws -> URL? {
            let response = try XCTUnwrap(HTTPURLResponse(url: asset, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": type, "Content-Disposition": "inline", "Content-Security-Policy": policy,
            ]))
            return JournalPreparation.Answer(response).sandboxedNoteAsset
        }
        XCTAssertEqual(try answer(url), url)
        XCTAssertNil(try answer(url, policy: "default-src 'none'"))
        XCTAssertNil(try answer(url, type: "text/html"))
        XCTAssertNil(try answer(url, type: "image/svg+xml"))
        XCTAssertNil(try answer(url.deletingLastPathComponent()))
        try await self.openFile(path, in: webView)
        try await self.waitUntil { !admission.waitingForPage }
        XCTAssertFalse(admission.waitingForPage)
        host.dashboardNavigationStarted()
        host.dashboardNavigationFinished() // A cancelled load leaves the image in place.
        XCTAssertFalse(admission.waitingForPage)
        admission.applyPolicy(pinEnabled: true, timeoutSeconds: 60)
        passcode = false
        admission.handleScenePhase(.active)
        try await self.waitUntil { webView.url?.path == "/" }
        XCTAssertEqual(webView.url?.path, "/")
        XCTAssertEqual(stage.server.loads(of: path), 1)
    }

    private func openFile(_ path: String = "/file.txt", in webView: WKWebView) async throws {
        _ = try await webView.evaluateJavaScript("location.href = '\(path)'; 0")
        try await self.waitUntil { webView.url?.path == path && !webView.isLoading }
        XCTAssertEqual(webView.url?.path, path)
    }

    /// A picture or another file the owner opened from the journal, with the page behind it gone.
    func testAFileIsShownAgainOnlyIfThereIsNoPIN() async throws {
        let slow = Self.page.replacingOccurrences(
            of: "say('continuity.ready')",
            with: "new Promise((go) => setTimeout(go, 900)).then(() => { window.hasSpoken = true; return say('continuity.ready'); })"
        )
        XCTAssertNotEqual(slow, Self.page)
        for takesPart in [true, false] {
            for lock in [FenceServer.Lock.off, .pin, .missing] {
                let what = "\(lock), \(takesPart ? "a page that takes part" : "an older page")"
                let stage = try await self.stage(page: takesPart ? Self.page : Self.olderPage, takesPart: takesPart)
                defer { stage.end() }
                let (webView, _) = try await self.readyPage(on: stage)
                let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
                try await self.openFile(in: webView)
                XCTAssertFalse(container.isCovered, what)
                try await self.leaveAndReturn(container) {
                    stage.server.lock = lock
                    stage.server.page = takesPart ? slow : lock == .pin ? Self.lockedOlderPage : Self.pageWithoutALock
                }
                try await self.waitUntil { !container.isCovered }
                XCTAssertFalse(container.isCovered, what)
                XCTAssertEqual(stage.server.loads(of: "/file.txt"), 1, what)
                XCTAssertEqual(webView.url?.path, lock == .off ? "/file.txt" : "/", what)
                XCTAssertEqual(stage.server.loads(of: "/"), lock == .off ? 1 : 2, what)
                guard lock == .pin else { continue }
                let asks = try await webView.evaluateJavaScript(
                    takesPart ? "window.hasSpoken === true" : "root.hasAttribute('data-dashboard-covered') && screen.open"
                ) as? Bool
                XCTAssertEqual(asks, true, "\(what): it was shown before it could ask for its PIN")
                // Nothing leads back to the file from there.
                _ = try? await webView.evaluateJavaScript("history.back(); 0")
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertEqual(webView.url?.path, "/", "\(what): a step back showed the file")
                XCTAssertEqual(stage.server.loads(of: "/file.txt"), 1, what)
            }
        }
    }

    /// The app asks the journal about its PIN with a key of its own, so only on a port that is still
    /// the app's. It looks each time, because it can ask for a while.
    func testAFileIsNotAskedAboutOnAPortThatIsNoLongerOurs() async throws {
        let stage = try await self.stage(page: Self.olderPage, takesPart: false)
        let fence = JournalPageFence.shared
        let isOurs = fence.isOurs
        defer {
            fence.isOurs = isOurs
            stage.end()
        }
        let (webView, _) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        try await self.openFile(in: webView)
        let before = stage.server.lockReads
        try await self.leaveAndReturn(container) { stage.server.lock = .failing }
        try await self.waitUntil { stage.server.lockReads > before }
        XCTAssertGreaterThan(stage.server.lockReads, before, "it never asked, so this shows nothing")
        fence.isOurs = { _ in false }
        try await Task.sleep(for: .milliseconds(100))
        let asked = stage.server.lockReads
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(stage.server.lockReads, asked, "the key went to a port that isn't the app's")
        XCTAssertTrue(container.isCovered)

        fence.isOurs = isOurs
        stage.server.lock = .off
        try await self.waitUntil { !container.isCovered }
        XCTAssertFalse(container.isCovered, "it was never asked about again")
        XCTAssertEqual(webView.url?.path, "/file.txt")
    }

    /// Without an answer it stays covered. The owner's second try opens the journal's page.
    func testAFileStaysCoveredWithoutAnAnswer() async throws {
        for lock in [FenceServer.Lock.failing, .garbled, .notALock] {
            for isAnsweredLater in [true, false] {
                let what = "\(lock), answered later \(isAnsweredLater)"
                let stage = try await self.stage(
                    page: Self.olderPage, takesPart: false,
                    keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(500))
                )
                defer { stage.end() }
                let (webView, _) = try await self.readyPage(on: stage)
                let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
                try await self.openFile(in: webView)
                try await self.leaveAndReturn(container) { stage.server.lock = lock }
                try await self.waitUntil { self.isStalled(stage.keeper) }
                XCTAssertTrue(container.isCovered, what)
                XCTAssertTrue(stage.keeper.askAgain(), what)
                try await self.waitUntil { self.isStalled(stage.keeper) }
                XCTAssertTrue(container.isCovered, what)
                if isAnsweredLater {
                    stage.server.lock = .off
                    stage.keeper.connectionReturned()
                } else {
                    XCTAssertFalse(stage.keeper.askAgain(), "\(what): there would be no way out of it")
                    stage.keeper.reloadToken += 1
                }
                try await self.waitUntil { !container.isCovered }
                XCTAssertFalse(container.isCovered, what)
                XCTAssertEqual(webView.url?.path, isAnsweredLater ? "/file.txt" : "/", what)
                XCTAssertEqual(stage.server.loads(of: "/file.txt"), 1, "\(what): the file was loaded again")
            }
        }
    }

    /// However the page behind it ended, the app doesn't open the file again by itself.
    func testAFileIsNeverOpenedAgainUnasked() async throws {
        for (reason, path) in [("process", "/"), ("port", "/"), ("port", "/app/transcripts/20261223"), ("late", "/")] {
            let what = "\(reason), opened on \(path)"
            let stage = try await self.stage(page: Self.olderPage, takesPart: false, isOpen: false)
            defer { stage.end() }
            stage.shell.open(path)
            let (webView, _) = try await self.readyPage(on: stage)
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            let file = reason == "late" ? "/slow-file.txt" : "/file.txt"
            if reason == "late" {
                _ = try await webView.evaluateJavaScript("location.href = '\(file)'; 0")
                try await self.waitUntil { stage.server.loads(of: file) == 1 }
            } else {
                try await self.openFile(in: webView)
            }
            var server = stage.server
            defer { if server !== stage.server { server.stop() } }
            if reason == "process" {
                stage.server.lock = .pin
                stage.server.page = Self.lockedOlderPage
                try Self.loseProcess(of: webView)
            } else {
                try await self.leaveAndReturn(container) {
                    if reason == "port" {
                        server = try FenceServer(page: Self.lockedOlderPage)
                        server.saysItWaits = false
                        server.lock = .pin
                        stage.tunnel.forceConnected(port: Int(try await server.start()), via: .lan)
                    } else {
                        stage.server.lock = .pin
                        stage.server.page = Self.lockedOlderPage
                        try await self.waitUntil { webView.url?.path == file && !webView.isLoading }
                    }
                }
            }
            try await self.waitUntil {
                stage.webViews.count == 1 && stage.webViews.first?.url?.path == path && stage.keeper.loadState == .loaded && !stage.keeper.isCovered
            }
            let next = try XCTUnwrap(stage.webViews.first, what)
            XCTAssertEqual(next.url?.path, path, what)
            XCTAssertFalse(stage.keeper.isCovered, what)
            XCTAssertEqual(stage.server.loads(of: file), 1, what)
            if server !== stage.server { XCTAssertEqual(server.loads(of: file), 0, "\(what): the file was opened on the new port") }
            let isLocked = try await next.evaluateJavaScript("root.hasAttribute('data-dashboard-covered') && screen.open") as? Bool
            XCTAssertEqual(isLocked, true, what)
        }
    }

    /// Nothing that isn't an answer lets it through. What is typed there stays through any number
    /// of tries, and it is shown as soon as there is an answer.
    func testAnOlderPageWhoseLockIsNotKnownStaysCoveredAndKeepsWhatIsTyped() async throws {
        for lock in [FenceServer.Lock.failing, .silent, .garbled, .notALock, .missing] {
            let stage = try await self.stage(
                page: Self.olderPage, takesPart: false,
                keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(500))
            )
            defer { stage.end() }
            let (webView, marker) = try await self.readyPage(on: stage)
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            _ = try await webView.evaluateJavaScript("document.getElementById('draft').value = 'not sent'; 0")
            try await self.leaveAndReturn(container) { stage.server.lock = lock }
            for _ in 1...3 {
                try await self.waitUntil {
                    XCTAssertTrue(container.isCovered, "\(lock): it was shown without an answer")
                    return self.isStalled(stage.keeper)
                }
                XCTAssertTrue(self.isStalled(stage.keeper), "\(lock)")
                XCTAssertTrue(stage.keeper.askAgain(), "\(lock): it would have been loaded again")
            }
            // Nobody asks for ever.
            try await self.waitUntil { self.isStalled(stage.keeper) }
            try await Task.sleep(for: .milliseconds(300))
            let asked = stage.server.lockReads
            // Four tries of half a second each, and each waits longer before it asks once more.
            XCTAssertLessThanOrEqual(asked, 12, "\(lock): it was asked over and over")
            try await Task.sleep(for: .milliseconds(1_200))
            XCTAssertEqual(stage.server.lockReads, asked, "\(lock): it goes on asking")
            stage.server.lock = .off
            stage.keeper.connectionReturned()
            try await self.waitUntil { !container.isCovered }
            XCTAssertFalse(container.isCovered, "\(lock)")
            let kept = try await webView.evaluateJavaScript("[marker, document.getElementById('draft').value].join()") as? String
            XCTAssertEqual(kept, "\(marker),not sent", "\(lock)")
        }
    }

    /// From before journals had a lock at all, so there is nothing to wait for. The same goes for
    /// one whose first page is still on its way.
    func testAPageOfAJournalWithoutALockIsShownAgain() async throws {
        for arrives in ["before", "while away", "after the return"] {
            let stage = try await self.stage(page: Self.pageWithoutALock, takesPart: false, isOpen: false)
            defer { stage.end() }
            stage.server.lock = .missing
            if arrives != "before" { stage.server.delay = 0.6 }
            stage.shell.open()
            try await self.waitUntil { arrives == "before" ? stage.keeper.loadState == .loaded : stage.server.loads(of: "/") == 1 }
            let webView = try XCTUnwrap(stage.webViews.first)
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            if arrives == "before" { XCTAssertFalse(container.isCovered, "its first opening waits for something") }
            try await self.leaveAndReturn(container) {
                if arrives == "while away" { try await self.waitUntil { stage.keeper.loadState == .loaded } }
            }
            try await self.waitUntil { stage.keeper.loadState == .loaded && !container.isCovered }
            XCTAssertFalse(container.isCovered, arrives)
            XCTAssertEqual(stage.server.lockReads, 1, "\(arrives): it was asked for before the return, so its lock has to be known")
            XCTAssertEqual(stage.server.loads(of: "/"), 1, arrives)
        }
    }

    /// A page whose scripts are stuck can't be asked, and has nothing left to lose. The second
    /// try loads it afresh, and what comes is as fresh as any first open.
    func testAnOlderPageThatNoLongerRunsIsLoadedAgain() async throws {
        let stage = try await self.stage(
            page: Self.olderPage, takesPart: false,
            keeper: JournalPageKeeper(keepsPages: true, revealLimit: .milliseconds(500))
        )
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        webView.evaluateJavaScript("for (const end = Date.now() + 6000; Date.now() < end;) {}; 0", completionHandler: nil)
        try await self.leaveAndReturn(container)
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertTrue(stage.keeper.askAgain())
        try await self.waitUntil { self.isStalled(stage.keeper) }
        XCTAssertFalse(stage.keeper.askAgain(), "there would be no way out of it")
        XCTAssertTrue(container.isCovered)
        // As Try again does it.
        stage.keeper.reloadToken += 1
        try await self.waitUntil { !container.isCovered }
        XCTAssertFalse(container.isCovered, "it is stuck behind the cover")
        XCTAssertEqual(stage.server.loads(of: "/"), 2)
    }

    /// The document is here and has said nothing yet, so nothing is known of its lock.
    func testAPageThatHasNotSpokenYetStaysCoveredOnReturn() async throws {
        let slow = Self.page.replacingOccurrences(of: "say('continuity.ready')", with: "new Promise((go) => setTimeout(go, 900)).then(() => say('continuity.ready'))")
        XCTAssertNotEqual(slow, Self.page)
        let stage = try await self.stage(page: slow)
        defer { stage.end() }
        try await self.waitUntil { stage.webViews.count == 1 && stage.keeper.loadState == .loaded }
        let webView = try XCTUnwrap(stage.webViews.first)
        let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
        let isReady = try await webView.evaluateJavaScript("window.isReady === true") as? Bool
        XCTAssertEqual(isReady, false, "this has to be about a page that hasn't spoken")
        try await self.leaveAndReturn(container)
        try await self.waitUntil { !container.isCovered }
        XCTAssertFalse(container.isCovered)
        let hasSpoken = try await webView.evaluateJavaScript("window.isReady === true") as? Bool
        XCTAssertEqual(hasSpoken, true, "it was shown before it had said how it stands")
    }

    func testAPageStillOnItsWayIsCoveredWhileTheAppIsAway() async throws {
        for arrives in ["while away", "after the return"] {
            let stage = try await self.stage(isOpen: false)
            defer { stage.end() }
            stage.server.delay = 0.6
            stage.shell.open()
            try await self.waitUntil { stage.server.loads(of: "/") == 1 }
            let webView = try XCTUnwrap(stage.webViews.first)
            let container = try XCTUnwrap(webView.superview as? JournalWebContainer)
            let scene = try XCTUnwrap(webView.window?.windowScene)
            NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
            XCTAssertTrue(Self.isCoveringAll(of: container), arrives)
            if arrives == "while away" {
                try await self.waitUntil { stage.keeper.loadState == .loaded }
                try await self.waitForReady(webView)
                let visibility = try await webView.evaluateJavaScript("solstoneJournalHost.continuity.visibility") as? String
                XCTAssertEqual(visibility, "hidden")
                XCTAssertTrue(container.isCovered, "it was uncovered with the app away")
            }
            NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
            try await self.waitUntil { stage.keeper.loadState == .loaded && !container.isCovered }
            XCTAssertFalse(container.isCovered, arrives)
            try await self.waitForReady(webView)
            let visibility = try await webView.evaluateJavaScript("told.at(-1) ?? host.continuity.visibility") as? String
            XCTAssertEqual(visibility, "visible", arrives)
            XCTAssertEqual(stage.server.loads(of: "/"), 1, arrives)
        }
    }

    private static func isCoveringAll(of container: JournalWebContainer) -> Bool {
        guard let cover = container.subviews.last, !(cover is WKWebView), !cover.isHidden, cover.alpha == 1,
              cover.frame == container.bounds else { return false }
        var alpha: CGFloat = 0
        cover.backgroundColor?.resolvedColor(with: container.traitCollection).getRed(nil, green: nil, blue: nil, alpha: &alpha)
        return alpha == 1
    }

    private static func isTouched(_ webView: WKWebView, in window: UIWindow) -> Bool {
        window.layoutIfNeeded()
        return window.hitTest(CGPoint(x: window.bounds.midX, y: window.bounds.midY), with: nil)?.isDescendant(of: webView) == true
    }

    private static func holdsKeyboard(_ view: UIView) -> Bool {
        view.isFirstResponder || view.subviews.contains(where: self.holdsKeyboard)
    }

    // MARK: - Before anyone asks

    private func prepare(
        on stage: Stage,
        capabilities: [String] = [JournalPreparation.capability],
        paneSize: CGSize? = nil,
        quietDelay: Duration = .milliseconds(20),
        settleLimit: Duration = .seconds(10),
        unusedLimit: Duration = .seconds(60),
        // Without a known zone any quarter-hour can be midnight. Only day-change tests advance this clock.
        now: @escaping @MainActor () -> Date = { Date(timeIntervalSinceReferenceDate: 0) }
    ) {
        JournalPreparation.isSpent = false
        stage.server.capabilities = capabilities
        stage.shell.preparation = JournalPreparation(
            isOn: true, isQuiet: true, paneSize: paneSize, quietDelay: quietDelay,
            settleLimit: settleLimit, unusedLimit: unusedLimit, now: now
        )
        stage.readStatus()
    }

    func testTheFirstOpenFindsThePagePreparedForIt() async throws {
        let stage = try await self.stage(isOpen: false)
        defer { stage.end() }
        self.prepare(on: stage)
        try await self.waitUntil { stage.keeper.preparation == .ready }
        let webView = try XCTUnwrap(stage.keeper.page?.webView)
        try await self.waitUntil { JournalPageFence.shared.isBlocked(webView) }
        XCTAssertTrue(stage.webViews.isEmpty)
        XCTAssertTrue(webView.accessibilityElementsHidden)
        let isAsking = try await self.isAsking(stage.server)
        XCTAssertFalse(isAsking, "a page nobody asked for kept asking")
        XCTAssertEqual(stage.server.count(of: "/seen"), 0, "it was counted as seen")
        XCTAssertTrue(JournalPreparation.isSpent)
        XCTAssertEqual(stage.server.statusReads, 1, "preparing asked for the status itself")

        stage.shell.open()
        try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
        XCTAssertTrue(stage.webViews.first === webView)
        XCTAssertFalse(stage.keeper.isCovered)
        XCTAssertEqual(stage.keeper.loadState, .loaded)
        XCTAssertNil(stage.keeper.preparation)
        try await self.waitUntil { stage.server.count(of: "/seen") == 1 }
        XCTAssertEqual(stage.server.count(of: "/seen"), 1)
        XCTAssertEqual(stage.server.loads(of: "/"), 1)

        // From here it is a page like any other.
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        XCTAssertTrue(stage.keeper.hasHiddenPage)
    }

    /// A journal beside the deck has less than the window, and its page is laid out for that.
    func testAPageIsPreparedAtTheSizeItWillBeShown() async throws {
        for pane in [CGSize(width: 310, height: 700), nil] {
            let stage = try await self.stage(isOpen: false)
            defer { stage.end() }
            self.prepare(on: stage, paneSize: pane)
            try await self.waitUntil { stage.keeper.preparation == .ready }
            let webView = try XCTUnwrap(stage.keeper.page?.webView)
            XCTAssertEqual(Int(webView.frame.width), pane.map { Int($0.width) } ?? 390)
            let laidOut = try await webView.evaluateJavaScript("document.documentElement.clientWidth") as? Int
            XCTAssertEqual(laidOut, Int(webView.frame.width))
        }
    }

    /// The iPad was turned, or its columns moved, while the page waited. What it offers depends on
    /// its width, so it has the new one before it is told that it is on screen.
    func testAPageTakesOnTheSizeOfItsPaneBeforeItIsShown() async throws {
        let noting = Self.page.replacingOccurrences(of: "if (isShown) {", with: "if (isShown) { window.widthWhenShown = document.documentElement.clientWidth; ")
            .replacingOccurrences(of: "let count = 0;", with: "let count = 0; window.known = document.documentElement.clientWidth; addEventListener('resize', () => known = document.documentElement.clientWidth);")
        for isPrepared in [true, false] {
            let stage = try await self.stage(page: noting, isOpen: !isPrepared)
            defer { stage.end() }
            if isPrepared {
                self.prepare(on: stage, paneSize: CGSize(width: 820, height: 900))
                try await self.waitUntil { stage.keeper.preparation == .ready }
            } else {
                _ = try await self.readyPage(on: stage)
                stage.shell.close()
                try await self.waitUntil { stage.keeper.hasHiddenPage }
                stage.keeper.page?.webView.frame.size.width = 820
                stage.keeper.noteSizeOutOfSight()
            }
            let webView = try XCTUnwrap(stage.keeper.page?.webView)
            try await self.waitUntil { webView.bounds.width == 820 }
            let before = try await webView.evaluateJavaScript("document.documentElement.clientWidth") as? Int
            XCTAssertEqual(before, 820)
            stage.shell.open()
            try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
            XCTAssertTrue(stage.webViews.first === webView)
            let width = Int(webView.bounds.width)
            XCTAssertLessThan(width, 400)
            let told = try await webView.evaluateJavaScript("[widthWhenShown, known].join()") as? String
            XCTAssertEqual(told, "\(width),\(width)", "prepared \(isPrepared): it was shown before it had its size")
            XCTAssertEqual(stage.server.loads(of: "/"), 1)
        }
    }

    func testAnOpenThatComesFirstCarriesOnWithThePageOnItsWay() async throws {
        let stage = try await self.stage(isOpen: false)
        defer { stage.end() }
        stage.server.delay = 0.6
        self.prepare(on: stage)
        try await self.waitUntil { stage.server.loads(of: "/") == 1 }
        XCTAssertEqual(stage.keeper.preparation, .loading)
        let webView = stage.keeper.page?.webView
        stage.shell.open()
        try await self.waitUntil { stage.keeper.loadState == .loaded && !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered)
        XCTAssertTrue(stage.webViews.first === webView)
        try await self.waitUntil { stage.server.count(of: "/seen") == 1 }
        XCTAssertEqual(stage.server.count(of: "/seen"), 1)
        XCTAssertEqual(stage.server.loads(of: "/"), 1, "the page was asked for twice")
    }

    func testAnOpenThatNamesAPlaceLeavesThePreparedPageForIt() async throws {
        for isReady in [true, false] {
            let stage = try await self.stage(isOpen: false)
            defer { stage.end() }
            if !isReady { stage.server.delay = 0.6 }
            self.prepare(on: stage)
            try await self.waitUntil { isReady ? stage.keeper.preparation == .ready : stage.server.loads(of: "/") == 1 }
            stage.shell.open("/app/import/")
            try await self.waitUntil { stage.webViews.first?.url?.path == "/app/import" && !stage.keeper.isCovered }
            XCTAssertFalse(stage.keeper.isCovered, "ready \(isReady)")
            let webView = try XCTUnwrap(stage.webViews.first)
            try await self.waitForReady(webView)
            let visibility = try await webView.evaluateJavaScript("solstoneJournalHost.continuity.visibility") as? String
            XCTAssertEqual(visibility, "visible", "ready \(isReady)")
            try await self.waitUntil { stage.server.count(of: "/seen") > 0 }
            // It is asked again if it came before its pane could be drawn. A third time would show by now.
            try await Task.sleep(for: .milliseconds(300))
            let numbers = try await webView.evaluateJavaScript("shownAs") as? [Int] ?? []
            let told = "ready \(isReady), told as \(numbers)"
            try await self.waitUntil { stage.server.count(of: "/seen") >= numbers.count }
            XCTAssertTrue((1...2).contains(numbers.count), told)
            XCTAssertTrue(zip(numbers, numbers.dropFirst()).allSatisfy { $0 + 1 == $1 }, told)
            XCTAssertEqual(stage.server.count(of: "/seen"), numbers.count, told)
            XCTAssertEqual(stage.server.loads(of: "/app/import/"), 1, told)
        }
    }

    func testOnlyAPageWithTheMarkerItselfIsAccepted() throws {
        func answer(_ type: String?, status: Int = 200) throws -> JournalPreparation.Answer {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:1/"))
            return .init(try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: type.map { ["Content-Type": $0] }
            )))
        }
        for type in [
            "text/html; charset=utf-8; solstone-continuity=1", "text/html;solstone-continuity=1;charset=utf-8",
            "Text/HTML; Charset=UTF-8; Solstone-Continuity=1",
        ] {
            XCTAssertTrue(try answer(type).isAccepted, type)
            XCTAssertFalse(try answer(type, status: 304).isAccepted, type)
            XCTAssertFalse(try answer(type, status: 403).isAccepted, type)
        }
        for type in [
            nil, "", "text/html", "text/html; charset=utf-8", "text/html; solstone-continuity=2", "text/html; solstone-continuity=11",
            "text/html; solstone-continuity=", "text/html; solstone-continuity", "text/html; x-solstone-continuity=1",
            "text/html; solstone-continuity=1; solstone-continuity=1", "text/html; solstone-continuity=1; solstone-continuity=2",
            "text/plain; solstone-continuity=1", "text/html, text/plain; solstone-continuity=1", "solstone-continuity=1",
        ] {
            XCTAssertFalse(try answer(type).isAccepted, type ?? "none")
        }
    }

    /// The journal was put back to an older one after it said what it could do.
    func testAnOlderJournalsPageNeverRunsUnseen() async throws {
        let older = "<!doctype html><script>fetch('/seen'); window.isReady = true; window.marker = 1;</script>"
        let stage = try await self.stage(page: older, isOpen: false)
        defer { stage.end() }
        stage.server.saysItWaits = false
        self.prepare(on: stage)
        try await self.waitUntil { stage.server.loads(of: "/") == 1 && stage.keeper.page == nil }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(stage.keeper.page)
        XCTAssertEqual(stage.server.paths, ["/"], "it ran, or asked for something, with nobody looking")

        stage.shell.open()
        try await self.waitUntil { stage.server.count(of: "/seen") == 1 }
        XCTAssertEqual(stage.server.count(of: "/seen"), 1, "an ordinary open minded")
        XCTAssertFalse(stage.keeper.isCovered)
    }

    /// The journal was put back to an older one while a page of the newer one was open, closed,
    /// prepared or on its way. The page that comes can't say when it is ready, so it opens as it
    /// always has: seen at once, with nothing put back into it, and asked for once.
    func testAPageThatComesBackFromAnOlderJournalOpensAsItAlwaysHas() async throws {
        let older = """
            <!doctype html><html><body style="height:4000px"><input type="search" id="journal-search-query"><script>
            window.marker = 1; window.isReady = true; fetch('/older');
            </script></body></html>
            """
        for case let (name, isPrepared) in [("process lost", false), ("closed, process lost", false), ("prepared, another day", true), ("early open", true)] {
            // Long enough that waiting it out would fail the test.
            let stage = try await self.stage(
                keeper: JournalPageKeeper(keepsPages: true, revealLimit: .seconds(60)), isOpen: !isPrepared
            )
            defer { stage.end() }
            func rollBack() {
                stage.server.page = older
                stage.server.saysItWaits = false
            }
            var loads = 2
            if isPrepared {
                var clock = Date()
                if name == "early open" {
                    stage.server.delay = 0.6
                    rollBack()
                    loads = 1
                }
                self.prepare(on: stage, now: { clock })
                if name == "early open" {
                    try await self.waitUntil { stage.server.loads(of: "/") == 1 }
                } else {
                    try await self.waitUntil { stage.keeper.preparation == .ready }
                    clock += 86_400
                    rollBack()
                }
                XCTAssertEqual(stage.server.count(of: "/older"), 0, name)
                stage.shell.open()
            } else {
                let (webView, _) = try await self.readyPage(on: stage)
                try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
                rollBack()
                loads = 1
                if name.hasPrefix("closed") {
                    stage.shell.close()
                    try await self.waitUntil { stage.keeper.hasHiddenPage }
                    try Self.loseProcess(of: webView)
                    try await self.waitUntil { stage.keeper.page == nil }
                    stage.shell.open()
                } else {
                    try Self.loseProcess(of: webView)
                    try await self.waitUntil { stage.keeper.isCovered }
                }
            }
            try await self.waitUntil { stage.server.count(of: "/older") > 0 && !stage.keeper.isCovered && stage.keeper.loadState == .loaded }
            XCTAssertFalse(stage.keeper.isCovered, "\(name): the older page stayed covered")
            XCTAssertEqual(stage.keeper.loadState, .loaded, name)
            XCTAssertNil(stage.keeper.rebuild, name)
            let webView = try XCTUnwrap(stage.webViews.first, name)
            // What lay over the page goes a moment after the page's own cover.
            let limit = ContinuousClock.now + .seconds(1)
            while webView.accessibilityElementsHidden, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(webView.accessibilityElementsHidden, "\(name): it couldn't be read while it was shown")
            try await Task.sleep(for: .milliseconds(400))
            let text = try await webView.evaluateJavaScript("document.getElementById('journal-search-query').value + scrollY") as? String
            XCTAssertEqual(text, "0", "\(name): something was put back into it")
            XCTAssertEqual(stage.server.count(of: "/older"), 1, "\(name): it was loaded more than once")
            XCTAssertEqual(stage.server.loads(of: isPrepared ? "/" : "/app/search/"), loads, name)
        }
    }

    func testAPreparedPageIsDroppedAndNotTriedAgain() async throws {
        let silent = Self.page.replacingOccurrences(of: "?? 'content'", with: "?? ''")
        for reason in ["not ready", "unused", "network", "no longer able", "connection", "connection, ready", "journal, ready", "process, ready"] {
            let isReady = reason == "unused" || reason.hasSuffix("ready") && reason != "not ready"
            let stage = try await self.stage(page: isReady ? Self.page : silent, isOpen: false)
            defer { stage.end() }
            self.prepare(
                on: stage,
                capabilities: reason == "no longer able" ? [] : [JournalPreparation.capability],
                settleLimit: reason == "not ready" ? .milliseconds(400) : .seconds(10),
                unusedLimit: reason == "unused" ? .milliseconds(400) : .seconds(60)
            )
            if reason == "no longer able" {
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertEqual(stage.server.total, 0)
                XCTAssertFalse(JournalPreparation.isSpent)
                continue
            }
            try await self.waitUntil { stage.keeper.page != nil }
            let webView = try XCTUnwrap(stage.keeper.page?.webView, reason)
            if isReady, reason != "unused" { try await self.waitUntil { stage.keeper.preparation == .ready } }
            switch reason {
            case "network": stage.tunnel.forceNetworkStatus(isSatisfied: false, isWiFi: true)
            case "connection", "connection, ready": stage.reconnect()
            case "journal, ready":
                // Put back to one that can't say so, seen on the next read over the same connection.
                stage.server.capabilities = []
                stage.appConfig.tilePins.check()
            case "process, ready": try Self.loseProcess(of: webView)
            default: break
            }
            try await self.waitUntil { stage.keeper.page == nil && webView.url?.absoluteString == "about:blank" }
            XCTAssertNil(stage.keeper.page, reason)
            XCTAssertEqual(webView.url?.absoluteString, "about:blank", reason)

            let asked = stage.server.total
            stage.tunnel.forceNetworkStatus(isSatisfied: true, isWiFi: true)
            stage.shell.preparation?.isQuiet = false
            try await Task.sleep(for: .milliseconds(100))
            stage.shell.preparation?.isQuiet = true
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(Self.asked(of: stage.server, since: asked), "", "\(reason): it was tried again")
        }
    }

    /// A PIN was set, or its policy can't be read, after the page was prepared without one.
    func testAPreparedPageIsShownOnlyOnItsAnswerToTheOpen() async throws {
        let stage = try await self.stage(isOpen: false)
        defer { stage.end() }
        self.prepare(on: stage)
        try await self.waitUntil { stage.keeper.preparation == .ready }
        let webView = try XCTUnwrap(stage.keeper.page?.webView)
        _ = try await webView.evaluateJavaScript("answerWith = ''; window.before = host.continuity.sequence; 0")
        stage.shell.open()
        try await self.waitUntil { stage.server.count(of: "/seen") == 1 }
        for (answer, sequence) in [("content", "before"), ("unverified", "last")] {
            _ = try await webView.evaluateJavaScript("answerWith = '\(answer)'; settle(\(sequence)); 0")
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(stage.keeper.isCovered, "\(answer) for \(sequence) showed it")
            XCTAssertTrue(webView.accessibilityElementsHidden, "\(answer) for \(sequence) let it be read")
        }
        _ = try await webView.evaluateJavaScript("answerWith = 'locked'; settle(last); 0")
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertFalse(stage.keeper.isCovered)
        XCTAssertEqual(stage.server.loads(of: "/"), 1)
    }

    /// The wait belongs to one connection. Another one, even at the same address, starts it again.
    func testNothingIsPreparedOverAConnectionThatHasSinceChanged() async throws {
        let stage = try await self.stage(isOpen: false)
        defer { stage.end() }
        self.prepare(on: stage, quietDelay: .milliseconds(600))
        try await Task.sleep(for: .milliseconds(400))
        stage.reconnect()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(stage.keeper.page, "it was prepared on the word of the connection before")
        try await self.waitUntil { stage.keeper.preparation == .ready }
        XCTAssertEqual(stage.keeper.preparation, .ready)
        XCTAssertEqual(stage.server.loads(of: "/"), 1)
        XCTAssertEqual(stage.server.statusReads, 2)
    }

    /// The journal is in Kiritimati, where the day ends at 10:00 UTC.
    func testAPagePreparedBeforeTheJournalsMidnightIsNeverShownAfterIt() async throws {
        let zoned = Self.page.replacingOccurrences(
            of: "<script>", with: "<script>window.JournalClock = { zone: () => 'Pacific/Kiritimati' };</script><script>"
        )
        XCTAssertNotEqual(zoned, Self.page)
        func at(_ time: String) throws -> Date { try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-23T\(time):00Z")) }
        for (name, isReady, from, to, loads) in [
            ("ready", true, "09:58", "10:01", 2), ("on its way", false, "09:58", "10:01", 2), ("same day", true, "09:43", "09:46", 1),
        ] {
            let stage = try await self.stage(page: zoned, isOpen: false)
            defer { stage.end() }
            if !isReady { stage.server.delay = 0.6 }
            var clock = try at(from)
            self.prepare(on: stage, now: { clock })
            try await self.waitUntil { isReady ? stage.keeper.preparation == .ready : stage.server.loads(of: "/") == 1 }
            // The page's own word on its zone comes just after it is ready.
            try await Task.sleep(for: .milliseconds(200))
            clock = try at(to)
            stage.shell.open()
            try await self.waitUntil {
                XCTAssertTrue(stage.server.loads(of: "/") == loads || stage.keeper.isCovered, "\(name): yesterday's page was shown")
                return stage.server.loads(of: "/") == loads && stage.keeper.loadState == .loaded && !stage.keeper.isCovered
            }
            XCTAssertFalse(stage.keeper.isCovered, name)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(stage.server.loads(of: "/"), loads, name)
            if isReady { XCTAssertEqual(stage.server.count(of: "/seen"), 1, "\(name): the page that was replaced was told it was seen") }
        }
    }

    /// The new day's page is on its way as the app leaves and comes back.
    func testYesterdaysPageStaysCoveredThroughATripToTheBackground() async throws {
        // Opened once it was ready, and while it was still on its way.
        for isReady in [true, false] {
            let stage = try await self.stage(isOpen: false)
            defer { stage.end() }
            if !isReady { stage.server.delay = 0.6 }
            var clock = Date()
            self.prepare(on: stage, now: { clock })
            try await self.waitUntil { isReady ? stage.keeper.preparation == .ready : stage.server.loads(of: "/") == 1 }
            clock += 86_400
            stage.server.delay = 1
            stage.shell.open()
            try await self.waitUntil { stage.server.loads(of: "/") == 2 }
            XCTAssertEqual(stage.server.loads(of: "/"), 2)
            let webView = try XCTUnwrap(stage.webViews.first)
            let scene = try XCTUnwrap(webView.window?.windowScene)
            NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
            try await Task.sleep(for: .milliseconds(50))
            NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
            let old = try await webView.evaluateJavaScript("marker") as? Double
            try await self.waitUntil {
                XCTAssertTrue(stage.keeper.loadState == .loaded || stage.keeper.isCovered, "ready \(isReady): yesterday's page was shown")
                return stage.keeper.loadState == .loaded && !stage.keeper.isCovered
            }
            XCTAssertFalse(stage.keeper.isCovered)
            let next = try await webView.evaluateJavaScript("marker") as? Double
            XCTAssertNotEqual(next, old)
            XCTAssertEqual(stage.server.loads(of: "/"), 2)
        }
    }

    /// Preparing would take the place of where the owner was.
    func testNothingIsPreparedWhileAPlaceIsWaiting() async throws {
        let stage = try await self.stage()
        defer { stage.end() }
        let (webView, _) = try await self.readyPage(on: stage)
        try await self.leaveSearchHalfTyped(webView, try self.reader(of: webView))
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        try Self.loseProcess(of: webView)
        try await self.waitUntil { stage.keeper.page == nil }
        XCTAssertTrue(stage.keeper.hasLeftPlace)
        self.prepare(on: stage)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(stage.keeper.page, "a page was prepared")
        stage.shell.open()
        try await self.waitUntil { stage.webViews.count == 1 && stage.keeper.loadState == .loaded && !stage.keeper.isCovered }
        let next = try XCTUnwrap(stage.webViews.first)
        try await self.waitForReady(next)
        let back = try await next.evaluateJavaScript(Self.whereItIs) as? String
        XCTAssertEqual(back, "/app/search/,not sent,1,3,900")
    }

    func testWhetherTheDayMayHaveChanged() throws {
        func at(_ time: String) throws -> Date { try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-23T\(time)Z")) }
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Kathmandu")) // Midnight is at 18:15 UTC.
        for (from, to, zone, expected) in [
            ("18:14:59", "18:15:00", zone, true), ("18:15:00", "18:20:00", zone, false), ("00:00:00", "00:05:00", zone, false),
            // The clock was put back.
            ("12:05:00", "12:04:59", zone, true),
            // A zone that isn't known could have any quarter of an hour as its midnight.
            ("18:14:59", "18:15:00", nil, true), ("18:15:00", "18:29:59", nil, false),
        ] as [(String, String, TimeZone?, Bool)] {
            XCTAssertEqual(JournalPreparation.Start.mayDiffer(try at(from), try at(to), in: zone), expected, "\(from) \(to)")
        }
    }

    func testWhatMayBePreparedOver() {
        func path(_ isSatisfied: Bool = true, wifi: Bool = false, cellular: Bool = false, expensive: Bool = false, low: Bool = false) -> NetworkPathStatus {
            .init(isSatisfied: isSatisfied, isWiFi: wifi, isCellular: cellular, isExpensive: expensive, isConstrained: low)
        }
        XCTAssertTrue(JournalPreparation.allows(path(wifi: true)))
        XCTAssertTrue(JournalPreparation.allows(path(cellular: true, expensive: true)))
        for refused in [
            nil, path(), path(false, wifi: true), path(wifi: true, expensive: true), path(expensive: true),
            path(wifi: true, low: true), path(cellular: true, expensive: true, low: true),
        ] {
            XCTAssertFalse(JournalPreparation.allows(refused), "\(String(describing: refused))")
        }
        XCTAssertTrue(JournalPreparation.allows(lowPower: false, thermal: .fair))
        XCTAssertFalse(JournalPreparation.allows(lowPower: true, thermal: .nominal))
        XCTAssertFalse(JournalPreparation.allows(lowPower: false, thermal: .serious))
    }

    /// Moving to the background drops an unopened prepared page even after it reaches `.ready`,
    /// while strictly preserving any owner-opened page — whether visible or closed-kept.
    func testBackgroundDropsPreparedReadyPageWhilePreservingOwnerOpenedVisibleAndClosedKeptPages() async throws {
        // 1. Prepared `.ready` page is preserved by `!isAllowed` (`abandonPreparation`),
        //    dropped when the scene moves to `.background`, and not prepared again on return.
        do {
            let stage = try await self.stage(isOpen: false)
            defer { stage.end() }
            self.prepare(on: stage)
            try await self.waitUntil { stage.keeper.preparation == .ready }
            let preparedWebView = try XCTUnwrap(stage.keeper.page?.webView)
            XCTAssertEqual(stage.keeper.preparation, .ready)

            stage.keeper.abandonPreparation()
            XCTAssertEqual(stage.keeper.preparation, .ready, "abandonPreparation only drops .loading pages")
            XCTAssertTrue(stage.keeper.page?.webView === preparedWebView)

            stage.shell.scenePhase = .background
            try await self.waitUntil { stage.keeper.page == nil && preparedWebView.url?.absoluteString == "about:blank" }
            XCTAssertNil(stage.keeper.page, "background must drop a .ready prepared page")
            XCTAssertNil(stage.keeper.preparation)
            XCTAssertEqual(preparedWebView.url?.absoluteString, "about:blank")

            stage.shell.scenePhase = .active
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertNil(stage.keeper.page, "spent preparation must not run again on foreground return")
        }

        // 2. Owner-opened visible page (`preparation == nil`) is strictly preserved on `.background`.
        do {
            let stage = try await self.stage(isOpen: true)
            defer { stage.end() }
            let (visibleWebView, _) = try await self.readyPage(on: stage)
            stage.shell.preparation = JournalPreparation(isOn: true, isQuiet: true, quietDelay: .milliseconds(20))
            XCTAssertNil(stage.keeper.preparation)
            XCTAssertFalse(stage.keeper.hasHiddenPage)

            stage.shell.scenePhase = .background
            try await Task.sleep(for: .milliseconds(100))
            stage.keeper.dropPreparedPageForBackground()
            XCTAssertTrue(stage.keeper.page?.webView === visibleWebView, "background must never drop an owner-opened visible page")
            XCTAssertNil(stage.keeper.preparation)
            XCTAssertFalse(stage.keeper.hasHiddenPage)
        }

        // 3. Owner-opened closed-kept hidden page (`keepsPages == true, preparation == nil`) is strictly preserved on `.background`.
        do {
            let stage = try await self.stage(isOpen: true)
            defer { stage.end() }
            let (keptWebView, _) = try await self.readyPage(on: stage)
            stage.shell.preparation = JournalPreparation(isOn: true, isQuiet: true, quietDelay: .milliseconds(20))
            stage.shell.close()
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            XCTAssertTrue(stage.keeper.keepsPages)
            XCTAssertTrue(stage.keeper.hasHiddenPage)
            XCTAssertNil(stage.keeper.preparation)

            stage.shell.scenePhase = .background
            try await Task.sleep(for: .milliseconds(100))
            stage.keeper.dropPreparedPageForBackground()
            XCTAssertTrue(stage.keeper.hasHiddenPage, "background must never drop an owner-opened closed-kept page")
            XCTAssertTrue(stage.keeper.page?.webView === keptWebView)
            XCTAssertNil(stage.keeper.preparation)
            XCTAssertNotEqual(keptWebView.url?.absoluteString, "about:blank")
        }
    }

    // MARK: - Dropping it

    func testAHiddenPageIsDroppedWhenTheReasonToKeepItIsGone() async throws {
        for reason in ["memory", "journal", "port", "process"] {
            let stage = try await self.stage()
            defer { stage.end() }
            let (webView, _) = try await self.readyPage(on: stage)
            stage.shell.close()
            try await self.waitUntil { stage.keeper.hasHiddenPage }
            XCTAssertTrue(stage.keeper.hasHiddenPage, reason)
            switch reason {
            case "memory": NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            case "journal": stage.appConfig.seedUITestPairing(deviceID: "another-journal")
            case "port": JournalPageFence.shared.retirePages(notOn: 1)
            default:
                let coordinator = try XCTUnwrap(webView.navigationDelegate as? JournalWebView.Coordinator)
                coordinator.webViewWebContentProcessDidTerminate(webView)
            }
            try await self.waitUntil { !stage.keeper.hasHiddenPage && webView.url?.absoluteString == "about:blank" }
            XCTAssertFalse(stage.keeper.hasHiddenPage, reason)
            XCTAssertNil(webView.navigationDelegate, reason)
            XCTAssertEqual(webView.url?.absoluteString, "about:blank", reason)
            XCTAssertFalse(stage.keeper.isCovered, reason)
            XCTAssertEqual(stage.keeper.loadState, .loading, reason)
        }
    }

    // MARK: - Helpers

    private func stage(
        page: String = JournalPageKeeperTests.page,
        takesPart: Bool = true,
        keeper: JournalPageKeeper? = nil,
        isOpen: Bool = true
    ) async throws -> Stage {
        try await Stage(page: page, takesPart: takesPart, keeper: keeper ?? JournalPageKeeper(keepsPages: true), isOpen: isOpen)
    }

    /// The app asks the page which document it is before it takes an answer from it, so a page that
    /// is stuck already can't give one. This runs in the page at the moment its next answer is taken
    /// and before the app wants anything more of it. Tells whether that has happened.
    private func whenAnAnswerIsTaken(on stage: Stage, _ script: String) throws -> @MainActor () -> Bool {
        let page = try XCTUnwrap(stage.keeper.page)
        let continuity = try XCTUnwrap(page.coordinator.importHost?.continuity)
        let take = continuity.onSettled
        var isTaken = false
        continuity.onSettled = { [weak webView = page.webView] state, answers in
            if !isTaken {
                isTaken = true
                webView?.evaluateJavaScript(script) { _, _ in }
            }
            take(state, answers)
        }
        return { isTaken }
    }

    private func isStalled(_ keeper: JournalPageKeeper) -> Bool {
        if case .stalled = keeper.reveal { return true }
        return false
    }

    /// A random marker is `1 + Math.random()`: tests compare it as text too, and JavaScript and
    /// Swift write very small numbers differently.
    private func readyPage(on stage: Stage) async throws -> (WKWebView, Double) {
        try await self.waitUntil { stage.webViews.count == 1 && stage.keeper.loadState == .loaded }
        let webView = try XCTUnwrap(stage.webViews.first)
        try await self.waitForReady(webView)
        let marker = try await webView.evaluateJavaScript("window.marker") as? Double
        return (webView, try XCTUnwrap(marker))
    }

    private func waitForReady(_ webView: WKWebView) async throws {
        for _ in 0..<250 {
            if (try? await webView.evaluateJavaScript("window.isReady === true")) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("the page never became ready")
    }

    /// What was asked for since, without what the page asks by itself all the time and the app's
    /// check of a block. One of those can still be on its way when its page is gone.
    private static func asked(of server: FenceServer, since count: Int) -> String {
        server.asked(since: count).filter { $0 != "/ping" }.joined(separator: " ")
    }

    private func isAsking(_ server: FenceServer) async throws -> Bool {
        try await Task.sleep(for: .milliseconds(200))
        let total = server.total
        try await Task.sleep(for: .milliseconds(500))
        return server.total != total
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    }
}
