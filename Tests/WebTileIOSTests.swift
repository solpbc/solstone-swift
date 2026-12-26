// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit
import Testing
import WebKit
@testable import solstone_swift

// The iPhone and iPad ways into a tile: the link, the dashboard bridge, and the tile's own
// admission. Every fixture here is made up.

private let tileA = "tl_0123456789abcdef01234567"

@MainActor
private final class NoIntake: JournalImportIntake {
    func take(_ providers: [any ShareItemProvider], names: [String], handoff: ShareImportHandoff) async -> JournalImportIntakeResult {
        JournalImportIntakeResult()
    }

    func state(of item: UUID) async -> JournalImportItemState { .gone }
}

@Suite("Web Tile on iPhone and iPad", .serialized)
@MainActor
struct WebTileIOSTests {
    private let documentID = UUID().uuidString.lowercased()

    private func host() throws -> JournalImportHost {
        let host = try #require(JournalImportHost(entryURL: URL(string: "http://127.0.0.1:54321/")!, intake: NoIntake()))
        host.tileContract = try #require(JournalTileContract.packaged())
        return host
    }

    private func packet(_ message: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["documentId": documentID, "message": message])
        return try #require(String(data: data, encoding: .utf8))
    }

    private func decode(_ reply: Result<String, JournalImportHost.Refusal>) throws -> [String: Any] {
        let text = try reply.get()
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func protectedDataLossReachesTheColdOpenerWithOrWithoutDeviceUnlock() async {
        let opener = WebTileOpener.shared
        let saved = opener.admission.preference
        defer { opener.admission.preference = saved }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        opener.admission.preference = preference
        for enabled in [false, true] {
            if enabled { await preference.setEnabled(true) }
            #expect(opener.admission.enabled == enabled)
            #expect(!opener.isShowing)
            let before = opener.flow.ticket
            NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
            #expect(opener.flow.ticket != before)
            #expect(!opener.admission.admitted)
        }
    }

    /// What the owner writes counts, and what the page makes look the same doesn't.
    @Test func aTilesPageCantPassForItsOwner() async throws {
        var inputs = 0
        let watch = WebTileInputWatch { _ in inputs += 1 }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        // Undo and redo go through the window.
        let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.isHidden = false
        window.addSubview(web)
        defer { window.isHidden = true }
        watch.watch(web)
        #expect(web.gestureRecognizers?.contains { $0 is TouchDownWatcher } == true)
        web.loadHTMLString("""
        <textarea id='t'></textarea><label id='l'><input type='checkbox' id='c'></label>
        <script>const real = []; addEventListener('beforeinput', event => { if (event.isTrusted) real.push(event.inputType); }, true);</script>
        """, baseURL: nil)
        for _ in 0..<300 {
            if (try? await web.evaluateJavaScript("typeof real === 'object' && !!document.getElementById('c')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        /// Everything sent up to here has arrived once this has.
        func settle() async throws { _ = try await web.callAsyncJavaScript("return true", contentWorld: WebTileInputWatch.world) }

        let made = try await web.callAsyncJavaScript("""
            const field = document.getElementById('t');
            field.focus();
            for (const event of [new KeyboardEvent('keydown', {key: 'a', bubbles: true}), new WheelEvent('wheel', {bubbles: true}),
                                 new InputEvent('beforeinput', {bubbles: true})]) field.dispatchEvent(event);
            document.getElementById('l').click();
            field.focus();
            document.execCommand('insertText', false, 'made');
            const later = (...command) => new Promise(done => setTimeout(() => { document.execCommand(...command); setTimeout(done, 600); }, 600));
            await later('insertText', false, 'later');
            await later('undo');
            await later('redo');
            return [typeof window.webkit?.messageHandlers?.[name], real, field.value];
            """, arguments: ["name": WebTileInputWatch.handlerName], contentWorld: .page) as? [Any]
        #expect(made?.first as? String == "undefined", "the tile's page can reach the count")
        #expect(made?[1] as? [String] == ["insertText", "insertText", "historyUndo", "historyRedo"], "the page's own text no longer looks real, so this proves nothing")
        try await settle()
        #expect(inputs == 0)

        // A keyboard hands a swiped word, a suggestion or dictated text to the web view like this.
        let keyboard = try #require(web.scrollView.subviews.lazy.compactMap { $0 as? any UIKeyInput }.first)
        keyboard.insertText("word")
        for _ in 0..<200 where inputs == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let text = try await web.evaluateJavaScript("document.getElementById('t').value") as? String
        #expect(text == "madelaterword")
        #expect(inputs == 1)
    }

    @Test func theFirstTileObservesTimeAwayBeforeItsCoverAppears() async {
        let opener = WebTileOpener.shared
        let saved = opener.admission.preference
        let interval = opener.admission.interval
        defer {
            opener.admission.revoke()
            opener.admission.preference = saved
            opener.admission.interval = interval
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in
            // System authentication itself moves the scene to inactive.
            opener.pendingScenePhaseChanged(.inactive)
            return true
        }
        opener.admission.preference = preference
        #expect(await preference.setEnabled(true))
        enum Event { case foreground, immediate, expired, shortTrip, stillAway }
        for event in [Event.foreground, .immediate, .expired, .shortTrip, .stillAway] {
            opener.admission.revoke()
            preference.journalInterval = (event == .foreground || event == .immediate) ? 0 : 60
            let proof = await opener.admit(entry: .card, journalLockOn: true)
            let shouldOpen = event == .foreground || event == .shortTrip || event == .stillAway
            let now = Date.now
            await exerciseDelayedTile(proof, shouldOpen: shouldOpen) {
                opener.pendingScenePhaseChanged(.active, at: now)
                guard event != .foreground else { return }
                opener.pendingScenePhaseChanged(.background, at: now)
                if event != .stillAway {
                    opener.pendingScenePhaseChanged(.active, at: now.addingTimeInterval(event == .expired ? 60 : 1))
                }
            }
            #expect(opener.admission.admitted == shouldOpen)
            if event == .stillAway {
                opener.admission.returned(at: now.addingTimeInterval(60))
                #expect(!opener.admission.admitted)
            }
        }
    }

    @Test func theFirstDashboardPackageObservesAnImmediateJournalLockWithoutDeviceUnlock() async {
        let opener = WebTileOpener.shared
        let saved = opener.admission.preference
        let interval = opener.admission.interval
        defer {
            opener.admission.preference = saved
            opener.admission.interval = interval
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in false }
        opener.admission.preference = preference
        for (lockOn, seconds) in [(true, 0), (true, 60), (false, 0)] {
            preference.journalInterval = seconds
            let proof = await opener.admit(entry: .dashboard, journalLockOn: lockOn)
            #expect(!opener.admission.enabled)
            await exerciseDashboardBackground(proof, lockOn: lockOn, interval: seconds)
        }
    }

    /// A window as the opener knows it. What it is asked for is noted.
    @MainActor
    private final class TileWindow {
        let nav = ShellNavModel()
        let keeper = JournalPageKeeper()
        private(set) var opened: [String] = []

        init(in opener: WebTileOpener) {
            self.nav.sceneID = UUID().uuidString
            self.nav.arrange(twoSides: true, isPaired: true)
            opener.add(.init(
                navigation: self.nav, journal: self.keeper,
                openJournal: { [weak self] in self?.opened.append($0) },
                showRecord: { [weak self] in self?.opened.append($0.journalPath) }
            ))
        }

        /// What the shell does in each window when a tile is shown.
        func show(from opener: WebTileOpener) {
            guard opener.isShowing(in: self.nav), let tileID = opener.tileId else { return }
            _ = self.nav.presentTileInPane(tileID, collapsed: false, overJournal: false) {}
        }
    }

    /// The page that locks doesn't say whether its button was pressed or its time ran out.
    @Test func aJournalThatRunsOutElsewhereLeavesTheTileInUse() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await pref.setEnabled(true)
        let opener = WebTileOpener.shared
        let config = opener.config, preference = opener.admission.preference
        opener.config = nil
        opener.admission.preference = pref
        let one = TileWindow(in: opener), two = TileWindow(in: opener)
        defer {
            opener.windowClosed(one.nav.sceneID)
            opener.windowClosed(two.nav.sceneID)
            opener.config = config
            opener.admission.revoke()
            opener.admission.preference = preference
        }
        await opener.open(tileId: tileA, title: "", entry: .card, in: one.nav)
        func locks(_ page: DashboardAdmission?, in sceneID: String? = nil) -> Bool {
            opener.admission.admitAfterEnable()
            opener.dashboardLocked(by: page, inScene: sceneID)
            return !opener.admission.admitted
        }
        let sheet = DashboardAdmission(preference: pref)
        opener.use(one.nav)
        #expect(!locks(two.keeper.admission), "another window's journal took the tile along")
        #expect(locks(one.keeper.admission))
        #expect(!locks(sheet, in: two.nav.sceneID), "a sheet in another window took the tile along")
        #expect(locks(sheet, in: one.nav.sceneID))
        #expect(locks(sheet), "nobody knows where this page is")
        opener.use(two.nav)
        #expect(locks(two.keeper.admission), "the owner locked the journal there")
        #expect(locks(sheet, in: two.nav.sceneID))
        opener.noteActivity()
        #expect(!locks(two.keeper.admission), "using the tile makes its window the last one used")
        opener.use(two.nav)
        opener.noteActivity(inScene: two.nav.sceneID)
        #expect(locks(two.keeper.admission), "a record left in another window counted for the tile")
        opener.noteActivity(inScene: one.nav.sceneID)
        #expect(!locks(two.keeper.admission))
    }

    @Test func aTileIsInTheWindowItWasAskedForIn() async throws {
        let opener = WebTileOpener.shared
        let config = opener.config
        opener.config = nil
        let one = TileWindow(in: opener), two = TileWindow(in: opener)
        defer {
            opener.windowClosed(one.nav.sceneID)
            opener.windowClosed(two.nav.sceneID)
            opener.config = config
        }
        two.nav.selectFromDeck(.status)

        // With no journal to ask, each open shows its one line in the tile's place.
        await opener.open(tileId: tileA, title: "", entry: .card, in: one.nav)
        [one, two].forEach { $0.show(from: opener) }
        #expect(one.nav.paneRoot == .webTile(tileA))
        #expect(two.nav.paneRoot == .status, "a tile opened in one window came up in the other")

        opener.openRecord(try #require(WebTileRecordPath("/app/one")))
        opener.manage()
        #expect(one.opened == ["/app/one", "/app/tiles/"])
        #expect(two.opened.isEmpty)
        #expect(one.nav.paneRoot == nil)
        #expect(!opener.isShowing)

        // Opened in the other one now, it leaves the first with nothing of it.
        await opener.open(tileId: tileA, title: "", entry: .card, in: one.nav)
        [one, two].forEach { $0.show(from: opener) }
        await opener.open(tileId: tileA, title: "", entry: .card, in: two.nav)
        [one, two].forEach { $0.show(from: opener) }
        #expect(one.nav.paneRoot == nil)
        #expect(!one.nav.hasPresentedTile)
        #expect(two.nav.paneRoot == .webTile(tileA))

        // The dashboard is known by its own unlock.
        _ = await opener.openFromDashboard(tileId: tileA, page: one.keeper.admission)
        #expect(opener.isShowing(in: two.nav), "a refused open moved the tile")

        opener.windowClosed(one.nav.sceneID)
        #expect(opener.isShowing(in: two.nav))
        opener.windowClosed(two.nav.sceneID)
        #expect(!opener.isShowing, "a tile outlasted its window, with nothing to close it")
    }

    /// Closed after the tap and before there is anything to show.
    @Test func aWindowThatClosesTakesAnOpenUnderWayWithIt() async {
        let opener = WebTileOpener.shared
        let config = opener.config
        opener.config = nil
        let one = TileWindow(in: opener), two = TileWindow(in: opener)
        defer {
            opener.windowClosed(two.nav.sceneID)
            opener.config = config
        }
        let ticket = opener.flow.ticket
        let open = Task { await opener.open(tileId: tileA, title: "", entry: .card, in: one.nav) }
        while opener.flow.ticket == ticket { await Task.yield() }
        opener.windowClosed(one.nav.sceneID)
        _ = await open.value
        #expect(!opener.isShowing, "a tile came up for a window that is gone")
    }

    @Test func whatNobodyAskedForInAWindowGoesToTheLastOneUsed() async {
        let opener = WebTileOpener.shared
        let config = opener.config
        opener.config = nil
        let one = TileWindow(in: opener), two = TileWindow(in: opener)
        defer {
            [one, two].forEach { opener.windowClosed($0.nav.sceneID) }
            opener.config = config
        }
        #expect(opener.isLastUsed(two.nav))
        opener.use(one.nav)
        #expect(opener.isLastUsed(one.nav))
        #expect(!opener.isLastUsed(two.nav))
        // The other window learns when it is its turn, to take what is still waiting.
        let three = TileWindow(in: opener)
        #expect(!opener.isLastUsed(one.nav))
        opener.windowClosed(three.nav.sceneID)
        #expect(opener.isLastUsed(one.nav))
        await opener.open(tileId: tileA, title: "", entry: .card)
        #expect(opener.isShowing(in: one.nav))

        // Its shell is built anew in the same scene.
        let again = TileWindow(in: opener)
        let shown = opener.shown
        opener.place(again.nav, inScene: one.nav.sceneID)
        #expect(opener.isShowing(in: again.nav))
        #expect(opener.shown == shown + 1)
        opener.windowClosed(again.nav.sceneID)
        #expect(!opener.isShowing)
    }

    @Test func aTileInNoPaneAfterAMoveIsAway() async {
        let opener = WebTileOpener.shared
        let saved = (opener.admission.preference, opener.admission.interval)
        defer {
            opener.dismissTile()
            (opener.admission.preference, opener.admission.interval) = saved
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        opener.admission.preference = preference
        opener.admission.interval = 0
        await opener.admission.unlock()
        #expect(opener.admission.admitted)
        opener.beginMove(limit: .milliseconds(50))
        #expect(opener.admission.isMoving)
        #expect(opener.admission.admitted, "going from one pane to another isn't leaving")
        for _ in 0..<100 where opener.admission.isMoving { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(!opener.admission.admitted)
    }

    @Test func tileLinksParse() {
        #expect(SolstoneDeepLink.parse(URL(string: "solstone://tile/\(tileA)")!) == .tile(tileA))
        #expect(SolstoneDeepLink.parse(URL(string: "solstone://tile/\(tileA)?x=1")!) == nil)
        #expect(SolstoneDeepLink.parse(URL(string: "solstone://tile/tl_UPPER")!) == nil)
        #expect(SolstoneDeepLink.parse(URL(string: "solstone://journal")!) == .journal)
    }

    @MainActor
    private final class TileWebViewDelegate: NSObject, WKNavigationDelegate {
        private var finishContinuation: CheckedContinuation<Void, Never>?

        func waitForFinish() async {
            await withCheckedContinuation { continuation in
                self.finishContinuation = continuation
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let continuation = self.finishContinuation
            self.finishContinuation = nil
            continuation?.resume()
        }
    }

    private func makeWebView(
        host: JournalImportHost,
        extraScripts: [WKUserScript] = [],
        delegate: TileWebViewDelegate? = nil
    ) -> WKWebView {
        let config = WKWebViewConfiguration()
        for script in extraScripts {
            config.userContentController.addUserScript(script)
        }
        host.install(in: config.userContentController)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: config)
        webView.navigationDelegate = delegate
        host.attach(to: webView)
        return webView
    }

    private func loadHTML(_ html: String, baseURL: URL, in webView: WKWebView, delegate: TileWebViewDelegate) async {
        webView.loadHTMLString(html, baseURL: baseURL)
        await delegate.waitForFinish()
    }

    @Test func theDashboardHearsOfTileOpenOnlyWhileTheJournalHasTiles() async throws {
        let entryURL = URL(string: "http://127.0.0.1:54321/")!
        let host = try host()
        var available = false
        host.tilesAvailable = { available }
        var opened: [String] = []
        host.openTileAction = { tileId, _ in
            opened.append(tileId)
            return .opened
        }
        // Only the journal's real-lock event closes a tile; its every-cover event doesn't.
        #expect(host.adapterScript.contains("'sol-dashboard-lock-engaged'"))
        #expect(!host.adapterScript.contains("sol-dashboard-locked"))

        let delegate = TileWebViewDelegate()
        let webView = self.makeWebView(host: host, delegate: delegate)
        defer { host.teardown(controller: webView.configuration.userContentController) }
        await self.loadHTML("<!doctype html><title>tiles</title>", baseURL: entryURL, in: webView, delegate: delegate)

        let initialTypes = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        #expect(!initialTypes.contains("tile.open"))
        let darkReply = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'tile.open', id:'t-0', tileId:'\(tileA)'}))",
            contentWorld: .page
        ) as? String
        #expect(darkReply == #"{"type":"unsupported","id":"t-0"}"#)
        #expect(opened.isEmpty)

        // Flip ON without reloading: live document exposes `tile.open` and routes send().
        available = true
        host.syncTilesAvailability()
        let liveOnTypes = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        #expect(liveOnTypes.contains("tile.open"))
        let openReply = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'tile.open', id:'t-1', tileId:'\(tileA)'}))",
            contentWorld: .page
        ) as? String
        #expect(openReply == #"{"id":"t-1","status":"opened","type":"tile.result"}"#)
        #expect(opened == [tileA])

        // Flip OFF without reloading: `tile.open` disappears again and send() refuses it.
        available = false
        host.syncTilesAvailability()
        let liveOffTypes = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        #expect(!liveOffTypes.contains("tile.open"))
        let offReply = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'tile.open', id:'t-2', tileId:'\(tileA)'}))",
            contentWorld: .page
        ) as? String
        #expect(offReply == #"{"type":"unsupported","id":"t-2"}"#)
        #expect(opened == [tileA])
    }

    @Test func provisionalNavigationFlipDeliversTileOpenOnCommitAndFinish() async throws {
        let entryURL = URL(string: "http://127.0.0.1:54321/")!
        let host = try host()
        var available = false
        host.tilesAvailable = { available }
        var opened: [String] = []
        host.openTileAction = { tileId, _ in
            opened.append(tileId)
            return .opened
        }

        let coordinator = JournalWebView.Coordinator(
            diagnosticLog: DiagnosticLog(),
            setState: { _ in }
        )
        coordinator.importHost = host
        let config = WKWebViewConfiguration()
        config.userContentController = WKUserContentController()
        host.install(in: config.userContentController)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: config)
        host.attach(to: webView)
        webView.navigationDelegate = coordinator
        defer {
            coordinator.teardown()
            host.teardown(controller: webView.configuration.userContentController)
        }

        // Flip after install(in:) while the provisional load starts on a page without solstoneImportContract.
        webView.loadHTMLString("<!doctype html><title>no-import-contract</title>", baseURL: entryURL)
        available = true
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if !webView.isLoading,
               let types = try? await webView.evaluateJavaScript("window.solstoneJournalHost ? window.solstoneJournalHost.types : []") as? [String],
               types.contains("tile.open")
            {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let hasImportContract = try await webView.evaluateJavaScript("typeof window.solstoneImportContract") as? String
        #expect(hasImportContract == "undefined")
        let types = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        #expect(types.contains("tile.open"))
        let reply = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'tile.open', id:'p-1', tileId:'\(tileA)'}))",
            contentWorld: .page
        ) as? String
        #expect(reply == #"{"id":"p-1","status":"opened","type":"tile.result"}"#)
        #expect(opened == [tileA])
    }

    @Test func syncTilesAvailabilityPreservesSiblingScriptsAcrossRepeatedFlipsAndReloads() async throws {
        let entryURL = URL(string: "http://127.0.0.1:54321/")!
        let host = try host()
        var available = false
        host.tilesAvailable = { available }

        let sibling = WKUserScript(
            source: "window.__siblingScriptRan = (window.__siblingScriptRan || 0) + 1;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
        let delegate = TileWebViewDelegate()
        let webView = self.makeWebView(host: host, extraScripts: [sibling], delegate: delegate)
        let controller = webView.configuration.userContentController
        defer { host.teardown(controller: controller) }

        let expectedCount = controller.userScripts.count
        #expect(expectedCount == 2)

        for next in [true, false, true] {
            available = next
            host.syncTilesAvailability()
            #expect(controller.userScripts.count == expectedCount)
        }

        // Reload while ON: both tile.open and sibling script must be present.
        await self.loadHTML("<!doctype html><title>reload-on</title>", baseURL: entryURL, in: webView, delegate: delegate)
        let onTypes = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        let siblingOn = try await webView.evaluateJavaScript("window.__siblingScriptRan") as? Int
        #expect(onTypes.contains("tile.open"))
        #expect(siblingOn == 1)

        // Flip OFF and reload: tile.open absent, sibling script still intact.
        available = false
        host.syncTilesAvailability()
        #expect(controller.userScripts.count == expectedCount)
        await self.loadHTML("<!doctype html><title>reload-off</title>", baseURL: entryURL, in: webView, delegate: delegate)
        let offTypes = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        let siblingOff = try await webView.evaluateJavaScript("window.__siblingScriptRan") as? Int
        #expect(!offTypes.contains("tile.open"))
        #expect(siblingOff == 1)
    }

    @Test func tileOpenNeverLeaksWhenContractMissingInIframeOrWrongOrigin() async throws {
        let entryURL = URL(string: "http://127.0.0.1:54321/")!

        // 1. tileContract == nil: even with tilesAvailable true and syncTilesAvailability(), no tile.open.
        let noTileHost = try host()
        noTileHost.tileContract = nil
        noTileHost.tilesAvailable = { true }
        let noTileDelegate = TileWebViewDelegate()
        let noTileWebView = self.makeWebView(host: noTileHost, delegate: noTileDelegate)
        defer { noTileHost.teardown(controller: noTileWebView.configuration.userContentController) }
        await self.loadHTML("<!doctype html><title>no-contract</title>", baseURL: entryURL, in: noTileWebView, delegate: noTileDelegate)
        noTileHost.syncTilesAvailability()
        let noTileTypes = try await noTileWebView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        #expect(!noTileTypes.contains("tile.open"))

        // 2. Embedded iframe never receives solstoneJournalHost even after syncTilesAvailability().
        let framedHost = try host()
        framedHost.tilesAvailable = { true }
        let framedDelegate = TileWebViewDelegate()
        let framedWebView = self.makeWebView(host: framedHost, delegate: framedDelegate)
        defer { framedHost.teardown(controller: framedWebView.configuration.userContentController) }
        await self.loadHTML(
            #"<!doctype html><iframe srcdoc="<p>child</p>"></iframe>"#,
            baseURL: entryURL,
            in: framedWebView,
            delegate: framedDelegate
        )
        framedHost.syncTilesAvailability()
        let frameHost = try await framedWebView.evaluateJavaScript("typeof document.querySelector('iframe').contentWindow.solstoneJournalHost") as? String
        #expect(frameHost == "undefined")

        // 3. Wrong origin never receives solstoneJournalHost or any syncTilesAvailability event.
        let otherHost = try host()
        otherHost.tilesAvailable = { true }
        let otherDelegate = TileWebViewDelegate()
        let otherWebView = self.makeWebView(host: otherHost, delegate: otherDelegate)
        defer { otherHost.teardown(controller: otherWebView.configuration.userContentController) }
        await self.loadHTML(
            """
            <!doctype html><title>elsewhere</title><script>
            window.__dispatchedEvents = [];
            const origDispatch = window.dispatchEvent.bind(window);
            window.dispatchEvent = function(event) {
                window.__dispatchedEvents.push(event && event.type ? String(event.type) : String(event));
                return origDispatch(event);
            };
            </script>
            """,
            baseURL: URL(string: "http://127.0.0.1:54322/")!,
            in: otherWebView,
            delegate: otherDelegate
        )
        otherHost.syncTilesAvailability()
        let foreignHost = try await otherWebView.evaluateJavaScript("typeof window.solstoneJournalHost") as? String
        let foreignEvents = try await otherWebView.evaluateJavaScript("window.__dispatchedEvents") as? [String] ?? ["missing"]
        #expect(foreignHost == "undefined")
        #expect(foreignEvents.isEmpty)
    }

    @Test func tileOpenAnswersWithItsResult() async throws {
        let host = try host()
        host.tilesAvailable = { true }
        var asked: [String] = []
        host.openTileAction = { tileId, _ in
            asked.append(tileId)
            return .opened
        }
        let reply = try decode(await host.handle(packet: packet(["type": "tile.open", "id": "o-1", "tileId": tileA])))
        #expect(reply["type"] as? String == "tile.result")
        #expect(reply["id"] as? String == "o-1")
        #expect(reply["status"] as? String == "opened")
        #expect(reply["reason"] == nil)

        let malformed = try decode(await host.handle(packet: packet(["type": "tile.open", "id": "o-2", "tileId": "../x"])))
        #expect(malformed["type"] as? String != "tile.result")
        #expect(asked == [tileA])

        // A page that wasn't told `tile.open` exists can't use it.
        host.tilesAvailable = { false }
        let dark = try decode(await host.handle(packet: packet(["type": "tile.open", "id": "o-3", "tileId": tileA])))
        #expect(dark["type"] as? String != "tile.result")
        #expect(asked == [tileA])
    }

    @Test func aTileFromAnUnlockedDashboardStartsUnlocked() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        let page = DashboardAdmission(preference: preference)
        let tile = DashboardAdmission(preference: preference)
        tile.admit(from: page)
        #expect(!tile.admitted, "a covered page can't hand its admission on")
        await page.unlock()
        tile.admit(from: page)
        #expect(tile.admitted)
        page.applyPolicy(pinEnabled: false, timeoutSeconds: 300)
        #expect(preference.journalInterval == 300)
    }

    /// While a window changes shape the tile can have several panes, and some never come on screen.
    @Test func aTileIsInThePaneThatCameOnScreenLast() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1000, height: 900))
        let panes = PagePanes()
        let page = UIView()
        let side = panes.makePane()
        side.frame = CGRect(x: 400, y: 0, width: 600, height: 900)
        window.addSubview(side)
        panes.show(page)
        #expect(page.superview === side)

        let alone = panes.makePane()
        #expect(page.superview === side, "it went to a pane that isn't on screen")
        alone.frame = CGRect(x: 0, y: 0, width: 590, height: 900)
        window.addSubview(alone)
        #expect(page.superview === alone)
        #expect(page.frame == alone.bounds)

        let stray = panes.makePane()
        side.removeFromSuperview()
        #expect(page.superview === alone)
        window.addSubview(stray)
        #expect(page.superview === stray)
        #expect(page.frame.size == alone.bounds.size, "it was drawn as a sliver")
        stray.removeFromSuperview()
        #expect(page.superview === alone, "it was left in a pane that is gone")
        alone.removeFromSuperview()
        #expect(page.superview === alone, "nobody else has it")
    }
}
