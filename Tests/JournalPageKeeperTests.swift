// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneSPL
import SwiftUI
import WebKit
import XCTest
@testable import solstone_swift

@MainActor
final class JournalPageKeeperTests: XCTestCase {
    /// Speaks the handshake, asks for things all the time, and has a place to type.
    private static let page = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head><body style="height:4000px"><textarea id="draft"></textarea><script>
        window.marker = Math.random();
        window.answerWith = 'content';
        window.told = [];
        const host = window.solstoneJournalHost;
        let count = 0;
        const say = (type, more) => host.send({ type, id: type + count, version: 1, session: host.continuity.session, sequence: ++count, ...more });
        const settle = (sequence) => { if (window.answerWith) say('continuity.settled', { answers: sequence, state: window.answerWith }); };
        window.settle = settle;
        addEventListener('solstone-journal-continuity', ({ detail }) => {
            window.told.push(detail.visibility);
            window.last = detail.sequence;
            if (detail.visibility === 'visible') settle(detail.sequence);
        });
        say('continuity.ready').then((state) => { window.isReady = true; settle(state.sequence); });
        setInterval(() => fetch('/ping').catch(() => {}), 50);
        new EventSource('/events');
        </script></body></html>
        """

    @MainActor
    @Observable
    final class Shell {
        var isOpen = true
        var isOpenAbove = false
        var path = "/"
        var openID = UUID()
        var joinRequest: PendingSocialJoinState.OpenRequest?
        let keeper: JournalPageKeeper
        let location = JournalWebReconnectLocation()
        @ObservationIgnored let pending = PendingJournalOpenState()

        init(keeper: JournalPageKeeper) { self.keeper = keeper }

        func open(_ path: String = "/") {
            self.path = path
            self.openID = UUID()
            self.keeper.journalOpened()
            self.pending.noteNavigation()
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

    private struct ShellView: View {
        let shell: Shell

        var body: some View {
            ZStack {
                if self.shell.isOpen { self.pane }
                if self.shell.isOpenAbove { self.pane }
            }
            .modifier(KeptJournalPageGuard(keeper: self.shell.keeper))
        }

        private var pane: some View {
            InAppJournalView(
                presentation: .detail,
                path: self.shell.path,
                socialJoinRequest: self.shell.joinRequest,
                openID: self.shell.openID,
                sharedReconnectLocation: self.shell.location,
                sharedPageKeeper: self.shell.keeper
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

        init(page: String, keeper: JournalPageKeeper) async throws {
            let server = try FenceServer(page: page)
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
            self.shell = shell
            let root = ShellView(shell: shell)
                .environment(appConfig)
                .environment(tunnel)
                .environment(PairFlowRouter())
                .environment(DiagnosticLog())
                .environment(shell.pending)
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
        try await self.waitUntil { webView.url?.path == "/app/import/" && stage.keeper.loadState == .loaded && !stage.keeper.isCovered }
        XCTAssertEqual(webView.url?.path, "/app/import/")
        XCTAssertFalse(stage.keeper.isCovered)
        XCTAssertTrue(stage.webViews.first === webView)

        try await self.waitForReady(webView)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        stage.shell.open()
        try await self.waitUntil { stage.webViews.count == 1 && !stage.keeper.isCovered }
        XCTAssertEqual(webView.url?.path, "/app/import/", "closing sent the page somewhere")
        XCTAssertEqual(stage.keeper.loadState, .loaded)
        XCTAssertEqual(stage.server.loads(of: "/app/import/"), 1)
        XCTAssertEqual(stage.server.loads(of: "/"), 1)
    }

    func testAPageThatTakesNoPartIsNotKept() async throws {
        let stage = try await self.stage(page: "<!doctype html><script>window.marker = Math.random(); window.isReady = true;</script>")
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

    func testClosingEndsTheUnlockOfAKeptPage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        let stage = try await self.stage(keeper: JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: preference) }))
        defer { stage.end() }
        await stage.keeper.admission.unlock()
        _ = try await self.readyPage(on: stage)
        XCTAssertTrue(stage.keeper.admission.admitted)
        stage.shell.close()
        try await self.waitUntil { stage.keeper.hasHiddenPage }
        XCTAssertTrue(stage.keeper.hasHiddenPage)
        XCTAssertFalse(stage.keeper.admission.admitted)
        stage.shell.open()
        try await self.waitUntil { !stage.keeper.isCovered }
        XCTAssertTrue(stage.keeper.admission.covered, "a kept page came back unlocked")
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

    private func stage(page: String = JournalPageKeeperTests.page, keeper: JournalPageKeeper? = nil) async throws -> Stage {
        try await Stage(page: page, keeper: keeper ?? JournalPageKeeper(keepsPages: true))
    }

    private func isStalled(_ keeper: JournalPageKeeper) -> Bool {
        if case .stalled = keeper.reveal { return true }
        return false
    }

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
