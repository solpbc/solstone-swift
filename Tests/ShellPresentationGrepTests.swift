// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest

nonisolated final class ShellPresentationGrepTests: XCTestCase {
    func testTheShellMarkComesFromThePairingNotTheConnection() throws {
        let text = try Self.sourceText("Sources/RootShellView.swift")
        XCTAssertFalse(text.contains("JournalIdentityFetcher"))
        let body = try Self.slice(
            in: text,
            from: "private func refreshJournalMark() async {",
            to: "\n    private func applyDebugSeeds()"
        )
        XCTAssertTrue(body.contains("JournalMarkDerivation.mark(forCAChainPEM:"))
        XCTAssertFalse(body.contains("activeConnection"))
    }

    func testNoScreenChangedPostsInShellTree() throws {
        let needle = "UIAccessibility.post(notification: .screenChanged"
        let files = [
            "Sources/RootShellView.swift",
        ] + (try Self.relativeSwiftFiles(under: "Sources/Home"))
            + (try Self.relativeSwiftFiles(under: "Sources/Portal"))
        for relative in files {
            let text = try Self.sourceText(relative)
            XCTAssertFalse(text.contains(needle), relative)
            XCTAssertFalse(text.contains("UIAccessibility.Notification.screenChanged"), relative)
        }
    }

    /// The `if self.path.isEmpty` literal this used to pin is gone: the shell is a
    /// `NavigationSplitView` and the deck no longer owns a stack. The strip's real
    /// requirements survive here; that it appears only when the phone shell is at
    /// rest, and never on iPad, is covered behaviourally by
    /// `PaneHostUITests.testHitStripExistsOnlyOnRoot` and
    /// `PadSplitShellUITests.testHitStripIsAbsentOnPad`.
    func testHitStripExistsWithoutDeferringSystemGestures() throws {
        let text = try Self.sourceText("Sources/RootShellView.swift")
        XCTAssertTrue(text.contains("shell.hitStrip"))
        XCTAssertFalse(text.contains("preferredScreenEdgesDeferringSystemGestures"))
    }

    func testShelfUsesVerticalSizeClass() throws {
        let text = try Self.sourceText("Sources/Home/ShelfPane.swift")
        XCTAssertTrue(text.contains("@Environment(\\.verticalSizeClass)"))
        XCTAssertTrue(text.contains("verticalSizeClass == .compact"))
        XCTAssertTrue(text.contains("LazyVGrid"))
    }

    func testPanesCrossFadeWhenPreferred() throws {
        let text = try Self.sourceText("Sources/RootShellView.swift")
        XCTAssertTrue(text.contains("AccessibilityCrossFadePreference()"))
        XCTAssertTrue(text.contains("UIAccessibility.prefersCrossFadeTransitions"))
        XCTAssertTrue(text.contains("UIAccessibility.prefersCrossFadeTransitionsStatusDidChange"))
        XCTAssertFalse(text.contains("extension EnvironmentValues"))
        // The shelf drawer pushes the shell rather than floating over it (2026-09-01).
        // The cross-fade preference is honoured in two places and BOTH are asserted,
        // because either one alone still leaves sliding motion on screen: `pushes`
        // drops the shell's translation, and the panel's own transition becomes a
        // plain opacity fade rather than a move. Same guarantee as before — an owner
        // who prefers cross-fade gets no sliding motion anywhere in the drawer.
        XCTAssertTrue(text.contains("let pushes = isOpen && !fillsWindow && !self.prefersCrossFade"))
        XCTAssertTrue(text.contains(".offset(x: pushes ? panelWidth : 0)"))
        XCTAssertTrue(text.contains("self.prefersCrossFade ? .opacity : .move(edge: .leading)"))
        XCTAssertFalse(text.contains(".move(edge: .bottom)"))
        XCTAssertTrue(text.contains("self.reduceMotion || self.prefersCrossFade"))
        XCTAssertFalse(text.contains("--accessibility-prefers-cross-fade"))
    }

    func testReduceMotionOmitsStatusZoom() throws {
        let text = try Self.sourceText("Sources/RootShellView.swift")
        XCTAssertTrue(text.contains("@Environment(\\.accessibilityReduceMotion)"))
        XCTAssertTrue(text.contains("navigationTransition(.zoom(sourceID: HomeChromeID.status, in: self.homeChrome))"))
        let sheet = try Self.slice(
            in: text,
            from: "private var statusSheet: some View {",
            to: "\n    private func refreshJournalMark()"
        )
        XCTAssertTrue(sheet.contains("if self.reduceMotion"))
        XCTAssertTrue(sheet.contains(".navigationTransition(.zoom"))
    }

    func testApplyClearsPendingRoute() throws {
        let text = try Self.sourceText("Sources/RootShellView.swift")
        XCTAssertTrue(text.contains(".onAppear {"))
        XCTAssertTrue(text.contains("self.apply(route)"))
        XCTAssertTrue(text.contains(".onChange(of: self.pendingRoute.route)"))
        let apply = try Self.slice(
            in: text,
            from: "private func apply(_ route: NotificationRoute) {",
            to: "\n}\n\nprivate extension SourceState"
        )
        let today = try Self.slice(in: String(apply), from: "case .today:", to: "case .sources:")
        XCTAssertTrue(today.contains("self.pendingRoute.route = nil"))
        XCTAssertTrue(today.contains("self.presentedPane = nil"))
        let journal = try Self.slice(in: String(apply), from: "case .journal:", to: "        }")
        XCTAssertFalse(journal.contains("self.pendingRoute.route = nil"))
        XCTAssertFalse(journal.contains("self.presentedPane = nil"))
        XCTAssertTrue(journal.contains("self.openPendingNotice()"))
        XCTAssertTrue(apply.contains("case .sources:"))
        XCTAssertTrue(apply.contains("self.showingSources = true"))
        XCTAssertFalse(apply.contains("self.showingYourSolstone"))
    }

    func testJournalPaneUsesDelegateBackedWKWebViewAndPolicy() throws {
        let view = try Self.sourceText("Sources/Portal/InAppJournalView.swift")
        XCTAssertTrue(view.contains("struct JournalWebView: UIViewRepresentable"))
        XCTAssertTrue(view.contains("WKNavigationDelegate"))
        XCTAssertTrue(view.contains("WKUIDelegate"))
        XCTAssertTrue(view.contains("createWebViewWith"))
        XCTAssertTrue(view.contains("webView?.load(request)"))
        XCTAssertTrue(view.contains("didStartProvisionalNavigation"))
        XCTAssertTrue(view.contains("didReceiveServerRedirectForProvisionalNavigation"))
        XCTAssertTrue(view.contains("didFailProvisionalNavigation"))
        XCTAssertTrue(view.contains("didFail navigation"))
        XCTAssertTrue(view.contains("webViewWebContentProcessDidTerminate"))
        XCTAssertTrue(view.contains("decisionHandler(.cancel)"))
        XCTAssertTrue(view.contains("uiDelegate = nil"))
        XCTAssertFalse(view.contains("WKScriptMessageHandler"))
        XCTAssertFalse(view.contains("URLSchemeHandler"))
        XCTAssertFalse(view.contains("addScriptMessageHandler"))
        XCTAssertFalse(view.contains("navigationTitle(\"journal\")"))
        XCTAssertTrue(view.contains("JournalIdentity.select"))
        XCTAssertTrue(view.contains("JournalMarkCompactChips(identity:"))
        XCTAssertFalse(view.contains("WebPage("))
    }

    /// The journal's page reaches the app through exactly one handler: the import host, bound to
    /// the main frame and the journal's origin. Two others, each in a world of its own, hear only that
    /// something happened, never what. No other file installs one, except the dormant
    /// DASL tile host: it serves verified tiles, never the journal's page, in its own web view,
    /// binds its one handler only in a private isolated content world and its one scheme handler
    /// only to `tile:`, and nothing else in `Sources` references it.
    func testOnlyTheImportHostInstallsAScriptMessageHandler() throws {
        let host = try Self.sourceText("Sources/Portal/JournalImportHost.swift")
        XCTAssertEqual(host.components(separatedBy: "addScriptMessageHandler(").count - 1, 1)
        XCTAssertTrue(host.contains("forMainFrameOnly: true"))
        XCTAssertTrue(host.contains("frame.isMainFrame, sender == self.origin, current == self.origin"))
        XCTAssertFalse(host.contains("URLSchemeHandler"))
        let tileHostPath = "Sources/TileHost/SolstoneTileHost.swift"
        let tileHost = try Self.sourceText(tileHostPath)
        XCTAssertEqual(tileHost.components(separatedBy: "addScriptMessageHandler(").count - 1, 1)
        XCTAssertEqual(
            tileHost.components(separatedBy: "WKScriptMessageHandler").count,
            tileHost.components(separatedBy: "WKScriptMessageHandlerWithReply").count
        )
        XCTAssertTrue(tileHost.contains("addScriptMessageHandler(self, contentWorld: contentWorld, name: bridgeName)"))
        XCTAssertTrue(tileHost.contains("self.contentWorld = WKContentWorld.world(name: \"solstone-tile-"))
        XCTAssertEqual(tileHost.components(separatedBy: "setURLSchemeHandler(").count - 1, 1)
        XCTAssertTrue(tileHost.contains("config.setURLSchemeHandler(self, forURLScheme: \"tile\")"))
        // Notes that the page has moved. Its script is in a world of its own, which the page can't
        // see or call, and what it posts is empty.
        let placePath = "Sources/Portal/JournalPagePlace.swift"
        let place = try Self.sourceText(placePath)
        XCTAssertEqual(place.components(separatedBy: "WKScriptMessageHandler").count - 1, 1)
        XCTAssertEqual(place.components(separatedBy: "controller.add(").count - 1, 1)
        XCTAssertTrue(place.contains("controller.add(self, contentWorld: Self.world, name: Self.handlerName)"))
        XCTAssertTrue(place.contains("static let world = WKContentWorld.world(name: \"journal-place\")"))
        XCTAssertTrue(place.contains("forMainFrameOnly: true, in: Self.world"))
        XCTAssertTrue(place.contains("message.frameInfo.isMainFrame, message.webView === self.webView"))
        XCTAssertEqual(place.components(separatedBy: "postMessage(").count - 1, 1)
        XCTAssertTrue(place.contains(".postMessage(null)"))
        XCTAssertFalse(place.contains("message.body"))
        // Notes that the owner typed or scrolled in a tile, in its frames too. It is in a world of its
        // own as well, and what it posts is empty.
        let inputPath = "Sources/TileHost/WebTileView.swift"
        let input = try Self.sourceText(inputPath)
        XCTAssertEqual(input.components(separatedBy: "WKScriptMessageHandler").count - 1, 1)
        XCTAssertEqual(input.components(separatedBy: "controller.add(").count - 1, 1)
        XCTAssertTrue(input.contains("controller.add(self, contentWorld: Self.world, name: Self.handlerName)"))
        XCTAssertTrue(input.contains("static let world = WKContentWorld.world(name: \"solstone-tile-input\")"))
        XCTAssertTrue(input.contains("forMainFrameOnly: false, in: Self.world"))
        XCTAssertEqual(input.components(separatedBy: "postMessage(").count - 1, 1)
        XCTAssertTrue(input.contains("port.postMessage(null)"))
        XCTAssertFalse(input.contains("message.body"))
        // A record a tile opened is a page of the journal, and the only one that has it too.
        XCTAssertTrue(input.contains("openID: UUID(), isOverTile: true)"))
        let page = try Self.sourceText("Sources/Portal/InAppJournalView.swift")
        XCTAssertEqual(page.components(separatedBy: "WebTileInputWatch").count - 1, 1)
        XCTAssertTrue(page.contains("if self.isOverTile { WebTileInputWatch.shared.watch(webView) }"))
        XCTAssertTrue(page.contains("isOverTile: self.isOverTile,"))
        XCTAssertEqual(page.components(separatedBy: "var isOverTile = false").count - 1, 2)
        let exempt: Set<String> = ["Sources/Portal/JournalImportHost.swift", tileHostPath, placePath, inputPath]
        // Only Web Tiles and the ephemeral Glow stage construct a host. Neither installs handlers.
        let tileSessionPath = "Sources/TileHost/WebTileSession.swift"
        let stagePath = "Sources/Glow/GlowStage.swift"
        let stage = try Self.sourceText(stagePath)
        XCTAssertEqual(stage.components(separatedBy: "try SolstoneTileHost(").count - 1, 1)
        XCTAssertTrue(stage.contains("package: package, scope: scope, store: nil,"))
        XCTAssertTrue(stage.contains("TileScope(owner: UUID(), pin: UUID(),"))
        for path in try Self.relativeSwiftFiles(under: "Sources") where !exempt.contains(path) {
            let text = try Self.sourceText(path)
            XCTAssertFalse(text.contains("addScriptMessageHandler"), path)
            XCTAssertFalse(text.contains("WKScriptMessageHandler"), path)
            XCTAssertFalse(text.contains("setURLSchemeHandler"), path)
            if path != tileSessionPath && path != stagePath { XCTAssertFalse(text.contains("SolstoneTileHost"), path) }
        }
        XCTAssertEqual(try Self.sourceText(tileSessionPath).components(separatedBy: "try SolstoneTileHost(").count - 1, 1)
    }

    func testJournalPaneDisablesBackForwardGestures() throws {
        let text = try Self.sourceText("Sources/Portal/InAppJournalView.swift")
        XCTAssertTrue(text.contains("webView.allowsBackForwardNavigationGestures = false"))
    }

    /// The pane used to rest at `.fraction(0.93)`, deliberately leaving a sliver of
    /// the deck visible above it — an owner-reported defect: the pill that opens it
    /// runs edge to edge, and `.large` is the one detent that also renders that way,
    /// so the two widths match. `.large` reaches the top of the screen instead.
    func testJournalPaneReachesTopOfScreen() throws {
        let text = try Self.sourceText("Sources/RootShellView.swift")
        let sheet = try Self.slice(
            in: text,
            from: ".sheet(isPresented: self.isJournalPresented",
            to: ".sheet(isPresented: self.$showingSources"
        )
        XCTAssertTrue(sheet.contains(".presentationDetents([.large])"))
        XCTAssertFalse(sheet.contains(".fraction("))
    }

    func testDayHomeStatusPillIsButtonNotNavigationLink() throws {
        let text = try Self.sourceText("Sources/Home/DayHomeView.swift")
        let pill = try Self.slice(
            in: text,
            from: "private var statusPillButton: some View {",
            to: "\n    var statusPillAccessibilityValue"
        )
        XCTAssertTrue(pill.contains("Button(action: self.onOpenStatus)"))
        XCTAssertTrue(pill.contains("dayHome.statusPill"))
        XCTAssertTrue(pill.contains("HomeChromeID.status"))
        XCTAssertFalse(pill.contains("NavigationLink(value: ShellDestination.status)"))
    }

    private static func sourceText(_ relativePath: String) throws -> String {
        let url = StringLiteralGrepSupport.worktreeRoot().appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func relativeSwiftFiles(under relativePath: String) throws -> [String] {
        let root = StringLiteralGrepSupport.worktreeRoot()
        let directory = root.appendingPathComponent(relativePath, isDirectory: true)
        return try StringLiteralGrepSupport.swiftFiles(under: directory).map { url in
            String(url.path.dropFirst(root.path.count + 1))
        }
    }

    private static func slice(in text: String, from startToken: String, to endToken: String) throws -> Substring {
        let start = try XCTUnwrap(text.range(of: startToken))
        let remaining = text[start.lowerBound...]
        let end = try XCTUnwrap(remaining.range(of: endToken))
        return text[start.lowerBound..<end.lowerBound]
    }
}
