// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Network
import os
import SolstoneSPL
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import solstone_swift

/// What a content rule added to a page that is already loaded does to that page's traffic.
@MainActor
final class JournalPageFenceTests: XCTestCase {
    private static let blockEverything = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#

    func testARuleAddedToALoadedPageStopsItsRequestsAndRemovingItResumesTheSameDocument() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }

        let directory = FileManager.default.temporaryDirectory.appending(path: "page-fence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: directory))
        let compiled = try await ruleStore.compileContentRuleList(
            forIdentifier: "page-fence",
            encodedContentRuleList: Self.blockEverything
        )
        let rules = try XCTUnwrap(compiled)

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        let window = Self.window(holding: webView)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))))

        // The page must be seen asking before its silence can mean anything.
        try await self.waitUntil { server.count(of: "/ping") >= 5 && server.count(of: "/events") >= 1 }
        XCTAssertGreaterThanOrEqual(server.count(of: "/ping"), 5)
        XCTAssertGreaterThanOrEqual(server.count(of: "/events"), 1)
        let origin = try await webView.evaluateJavaScript("performance.timeOrigin") as? Double

        // A reply already on its way must still arrive.
        _ = try await webView.evaluateJavaScript("""
            window.inFlight = 'waiting';
            fetch('/slow').then((r) => r.text()).then((t) => { window.inFlight = t; }, () => { window.inFlight = 'cut'; });
            true;
            """)
        try await self.waitUntil { server.count(of: "/slow") == 1 }
        XCTAssertEqual(server.count(of: "/slow"), 1)

        let fencedAt = ContinuousClock.now
        webView.configuration.userContentController.add(rules)
        try await Task.sleep(for: .milliseconds(300))
        let settled = server.total
        let settling = server.lastArrival.map { fencedAt.duration(to: $0) }
        print("page-fence: last request arrived \(String(describing: settling)) after the rule was added")

        // Everything a page can use to reach the port, including a stream that has to reconnect.
        server.dropStreams()
        _ = try await webView.evaluateJavaScript("""
            window.fenced = [];
            fetch('/after-fetch').then(() => window.fenced.push('answered'), () => window.fenced.push('failed'));
            new Image().src = '/after-image';
            navigator.sendBeacon('/after-beacon', 'x');
            new EventSource('/after-events');
            try { new WebSocket('ws://' + location.host + '/after-socket'); } catch (_) {}
            const frame = document.createElement('iframe'); frame.src = '/after-frame'; document.body.append(frame);
            true;
            """)
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(server.total, settled, "a fenced page reached the port: \(server.paths.dropFirst(settled))")
        let outcome = try await webView.evaluateJavaScript("window.fenced.join()") as? String
        XCTAssertEqual(outcome, "failed")
        let inFlight = try await webView.evaluateJavaScript("window.inFlight") as? String
        XCTAssertEqual(inFlight, "ok", "the rule cut a reply that was already on its way")

        _ = try? await webView.evaluateJavaScript("window.location.href = '/after-navigation'; true;")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(server.total, settled, "a fenced page navigated: \(server.paths.dropFirst(settled))")
        let fencedOrigin = try await webView.evaluateJavaScript("performance.timeOrigin") as? Double
        XCTAssertEqual(fencedOrigin, origin, "the refused navigation replaced the document")

        webView.configuration.userContentController.remove(rules)
        try await self.waitUntil { server.total > settled + 3 }
        XCTAssertGreaterThan(server.total, settled + 3, "the page never resumed")
        let resumedOrigin = try await webView.evaluateJavaScript("performance.timeOrigin") as? Double
        XCTAssertEqual(resumedOrigin, origin)
    }

    func testAPageGetsItsCookieBackBeforeItsFirstRequest() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence(writeCookie: { webView in
            try? await Task.sleep(for: .milliseconds(400))
            guard let cookie = LoopbackCapability.process.httpCookie() else { return }
            await webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            server.mark()
        })
        let isReady = await fence.prepare()
        XCTAssertTrue(isReady)
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        var retired = 0
        fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
        let origin = try await webView.evaluateJavaScript("performance.timeOrigin") as? Double

        await fence.block()
        XCTAssertTrue(fence.isBlocked(webView))
        XCTAssertEqual(retired, 0, "a page that was blocked must be kept")
        let settled = server.total
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(server.total, settled)

        await fence.open(port: Int(port))
        XCTAssertFalse(fence.isBlocked(webView))
        try await self.waitUntil { server.total > settled + 2 }
        XCTAssertEqual(server.totalAtMark, settled, "the page asked before its cookie was back")
        XCTAssertGreaterThan(server.total, settled + 2)
        XCTAssertTrue(server.cookies.dropFirst(settled).allSatisfy { $0 }, "a request went out without the cookie")
        let resumed = try await webView.evaluateJavaScript("performance.timeOrigin") as? Double
        XCTAssertEqual(resumed, origin)
    }

    func testABlockThatArrivesDuringTheCookieWriteWins() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence(writeCookie: { _ in try? await Task.sleep(for: .milliseconds(400)) })
        await fence.prepare()
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        fence.add(webView, port: Int(port), handlers: .init())
        await fence.block()
        var loadMayStart = false
        let waitingLoad = Task {
            loadMayStart = await fence.waitUntilOpen(webView)
        }

        let opening = Task { await fence.open(port: Int(port)) }
        try await Task.sleep(for: .milliseconds(100))
        await fence.block()
        await opening.value
        XCTAssertTrue(fence.isBlocked(webView), "an overtaken opening reopened the page")
        XCTAssertFalse(loadMayStart, "a load went ahead on a page that is still blocked")
        let settled = server.total
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(server.total, settled)
        await fence.open(port: Int(port))
        await waitingLoad.value
        XCTAssertTrue(loadMayStart)
    }

    func testOnlyAPageBlockedPartwayThroughLoadingIsReloaded() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence()
        await fence.prepare()
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        var isLoading = true
        var reloads = 0
        fence.add(webView, port: Int(port), handlers: .init(isLoading: { isLoading }, reload: { reloads += 1 }))

        await fence.block()
        isLoading = false
        await fence.block()
        XCTAssertEqual(reloads, 0, "a blocked page must not be reloaded")
        await fence.open(port: Int(port))
        XCTAssertEqual(reloads, 1)

        await fence.block()
        await fence.open(port: Int(port))
        XCTAssertEqual(reloads, 1, "a finished page was reloaded")
    }

    func testAnOvertakenOpeningTouchesNoOtherPage() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let gate = CookieGate()
        let fence = JournalPageFence(writeCookie: { _ in await gate.write() })
        await fence.prepare()
        let (first, firstWindow) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(firstWindow) }
        let (second, secondWindow) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(secondWindow) }
        for webView in [first, second] { fence.add(webView, port: Int(port), handlers: .init()) }
        await fence.block()

        let opening = Task { await fence.open(port: Int(port)) }
        try await self.waitUntil { gate.writes == 1 }
        await fence.block()
        gate.releaseAll()
        await opening.value
        XCTAssertEqual(gate.writes, 1, "an overtaken opening went on to the next page")
        XCTAssertTrue(fence.isBlocked(first))
        XCTAssertTrue(fence.isBlocked(second))
        let settled = server.total
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(server.total, settled)
    }

    func testAPageOnAnotherPortIsRetiredWithoutTheCookie() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        let fence = JournalPageFence(writeCookie: { _ in XCTFail("a page on the old port was given the cookie") })
        await fence.prepare()
        var retired = 0
        fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
        await fence.block()
        await fence.open(port: Int(port) + 1)
        XCTAssertEqual(retired, 1)
        await fence.open(port: Int(port))
        XCTAssertEqual(retired, 1, "a retired page must be forgotten")
    }

    /// A failed request looks the same whether the page was blocked or nothing answered, so each
    /// way of getting no answer without a block must end in retiring the page.
    func testOnlyAnAnsweringPortProvesThatAPageIsBlocked() async throws {
        let blocksNothing = #"[{"trigger":{"url-filter":"never-asked-for"},"action":{"type":"block"}}]"#
        enum Port: CaseIterable { case answers, hangsUp, isGone }
        for state in Port.allCases {
            let server = try FenceServer()
            let port = try await server.start()
            defer { server.stop() }
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            let rules = try await Self.compile(blocksNothing)
            let fence = JournalPageFence(compileRules: { rules })
            await fence.prepare()
            var retired = 0
            fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
            switch state {
            case .answers: break
            case .hangsUp: server.hangUp()
            case .isGone: server.stop()
            }
            await fence.block()
            XCTAssertEqual(retired, 1, "a page that was never blocked passed as blocked: \(state)")
        }
    }

    func testAPageThatCannotBeShownToBeBlockedInTimeIsRetired() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        for fence in [JournalPageFence(compileRules: { nil }), JournalPageFence(proofLimit: .zero)] {
            await fence.prepare()
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            var retired = 0
            fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
            await fence.block()
            XCTAssertEqual(retired, 1)
        }

        let fence = JournalPageFence()
        await fence.prepare()
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        var retired = 0
        fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
        await fence.block()
        fence.retireUnproven(during: fence.beginClosing())
        XCTAssertEqual(retired, 0, "a page shown to be blocked was retired for lack of time")
        await fence.open(port: Int(port))
        fence.retireUnproven(during: fence.beginClosing())
        XCTAssertEqual(retired, 1, "an open page was left to be suspended")
    }

    /// Opening and blocking are both decided at once and carried out a moment later. Whatever was
    /// decided last must win, however late the earlier work gets to run.
    func testLateWorkFromAnOvertakenDecisionDoesNothing() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence()
        await fence.prepare()
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        var retired = 0
        fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
        await fence.block()

        // An opening whose task has not begun when the app leaves again.
        let opening = fence.beginOpening(port: Int(port))
        let closing = fence.beginClosing()
        await opening.value
        XCTAssertTrue(fence.isBlocked(webView), "an opening ran after pages were closed again")

        // Blocking and running out of time that come due only after the app is back.
        await fence.open(port: Int(port))
        XCTAssertFalse(fence.isBlocked(webView))
        await fence.block(during: closing, afterHiding: true)
        fence.retireUnproven(during: closing)
        XCTAssertFalse(fence.isBlocked(webView), "a late block stranded a page that was open again")
        XCTAssertEqual(retired, 0, "a late expiry ended a page that was open again")

        // The same, with the return coming while the page is still being given time to save.
        let next = fence.beginClosing()
        let blocking = Task { await fence.block(during: next, afterHiding: true) }
        try await Task.sleep(for: .milliseconds(50))
        await fence.open(port: Int(port))
        await blocking.value
        XCTAssertFalse(fence.isBlocked(webView), "a late block stranded a page that was open again")
        let asked = server.total
        try await self.waitUntil { server.total > asked + 2 }
        XCTAssertGreaterThan(server.total, asked + 2)
    }

    /// The bridge is still up here, so only the page itself being ended can explain the silence.
    func testARetiredPageStopsForGoodEvenWhileSomethingHoldsIt() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence()
        await fence.prepare()
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        try await self.waitUntil { server.count(of: "/events") >= 1 }
        fence.add(webView, port: Int(port), handlers: .init())

        fence.retireAll()
        try await Task.sleep(for: .milliseconds(300))
        let settled = server.total
        server.dropStreams()
        await fence.open(port: Int(port))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(server.total, settled, "a retired page asked again: \(server.paths.dropFirst(settled))")
        XCTAssertEqual(webView.url?.absoluteString, "about:blank")
    }

    func testAPageWithNoViewIsNeverOpenedAgain() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence()
        await fence.prepare()
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        fence.add(webView, port: Int(port), handlers: .init())
        fence.finish(webView)
        await fence.block()
        await fence.open(port: Int(port))
        try await Task.sleep(for: .milliseconds(300))
        let settled = server.total
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(server.total, settled)
    }

    func testALoadWaitingForAPageThatIsRetiredNeverStarts() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence.shared
        await fence.prepare()
        for isRetired in [true, false] {
            await fence.block()
            let asked = server.total
            let controller = UIHostingController(rootView: JournalWebView(
                url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/")),
                reloadToken: 0,
                pairingOwnerID: nil,
                reconnectLocation: JournalWebReconnectLocation(),
                loadState: .constant(.loading),
                diagnosticLog: DiagnosticLog()
            ))
            let window = Self.window(holding: controller.view)
            defer { Self.close(window) }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(server.total, asked, "a page loaded while pages were blocked")
            if isRetired { fence.retireAll() }
            await fence.open(port: Int(port))
            if isRetired {
                try await Task.sleep(for: .seconds(1))
                XCTAssertEqual(server.total, asked, "a retired page started its old load")
            } else {
                try await self.waitUntil { server.total > asked }
                XCTAssertGreaterThan(server.total, asked, "a waiting page never loaded")
            }
        }
        fence.retireAll()
    }

    func testAPageMaySendWhatItSavesOnBeingHiddenBeforeItIsBlocked() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence(hideLimit: .seconds(2))
        await fence.prepare()
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        fence.add(webView, port: Int(port), handlers: .init())

        let blocking = Task { await fence.block(during: fence.beginClosing(), afterHiding: true) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(fence.isBlocked(webView))
        webView.removeFromSuperview()
        await blocking.value
        XCTAssertTrue(fence.isBlocked(webView))
        try await self.waitUntil(timeout: .seconds(2)) { server.count(of: "/saved") == 1 }
        XCTAssertEqual(server.count(of: "/saved"), 1, "the page's last save was blocked")
    }

    func testAPortIsOursOnlyWhileItsConnectionsArriveHere() async throws {
        let server = try FenceServer()
        let port = Int(try await server.start())
        let isOurs = await LoopbackPort.isServedByThisApp(port)
        XCTAssertTrue(isOurs)
        server.stop()
        try await Task.sleep(for: .milliseconds(200))
        let isStillOurs = await LoopbackPort.isServedByThisApp(port)
        XCTAssertFalse(isStillOurs)
    }

    private static func compile(_ rules: String) async throws -> WKContentRuleList {
        let directory = FileManager.default.temporaryDirectory.appending(path: "page-fence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        let compiled = try await store.compileContentRuleList(forIdentifier: "page-fence", encodedContentRuleList: rules)
        return try XCTUnwrap(compiled)
    }

    private func loadedPage(server: FenceServer, port: UInt16) async throws -> (WKWebView, UIWindow) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        let window = Self.window(holding: webView)
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))))
        let asked = server.count(of: "/ping")
        try await self.waitUntil { server.count(of: "/ping") >= asked + 5 }
        XCTAssertGreaterThanOrEqual(server.count(of: "/ping"), asked + 5, "the page never started asking")
        return (webView, window)
    }

    private static func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private static func window(holding view: UIView) -> UIWindow {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            .map(UIWindow.init(windowScene:)) ?? UIWindow(frame: view.frame)
        let controller = UIViewController()
        controller.view.addSubview(view)
        window.frame = view.frame
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return window
    }

    private func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

/// Holds every cookie write until told otherwise.
@MainActor
private final class CookieGate {
    private(set) var writes = 0
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func write() async {
        self.writes += 1
        if self.isOpen { return }
        await withCheckedContinuation { self.waiting.append($0) }
    }

    func releaseAll() {
        self.isOpen = true
        self.waiting.forEach { $0.resume() }
        self.waiting = []
    }
}

/// A plain listener that records every request line it is sent.
/// A loopback listener that writes down every request and whether it carried the cookie.
nonisolated final class FenceServer: @unchecked Sendable {
    private struct State {
        var paths: [String] = []
        var cookies: [Bool] = []
        var loads: [String] = []
        var totalAtMark: Int?
        var lastArrival: ContinuousClock.Instant?
        var streams: [NWConnection] = []
        var startup: CheckedContinuation<UInt16, any Error>?
        var hangsUp = false
    }

    static let page = """
        <!doctype html><html><body><script>
        setInterval(() => fetch('/ping').catch(() => {}), 50);
        new EventSource('/events');
        document.addEventListener('visibilitychange', () => { if (document.hidden) fetch('/saved'); });
        </script></body></html>
        """

    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.solstone.swift.tests.page-fence")
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var paths: [String] { self.state.withLockUnchecked { $0.paths } }
    var total: Int { self.paths.count }
    var lastArrival: ContinuousClock.Instant? { self.state.withLockUnchecked { $0.lastArrival } }
    /// Whether each request carried the capability cookie, in the order they came.
    var cookies: [Bool] { self.state.withLockUnchecked { $0.cookies } }
    var totalAtMark: Int? { self.state.withLockUnchecked { $0.totalAtMark } }
    func mark() { self.state.withLockUnchecked { $0.totalAtMark = $0.paths.count } }
    func count(of path: String) -> Int { self.paths.filter { $0 == path }.count }
    /// Without the `HEAD` requests that check a block.
    func loads(of path: String) -> Int { self.state.withLockUnchecked { $0.loads.filter { $0 == path }.count } }

    private let page: String

    init(page: String = FenceServer.page) throws {
        self.page = page
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        self.listener = try NWListener(using: parameters)
        self.listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffered: Data())
        }
        self.listener.stateUpdateHandler = { [weak self] update in
            guard let self else { return }
            switch update {
            case .ready:
                self.takeStartup()?.resume(returning: self.listener.port?.rawValue ?? 0)
            case .failed(let error):
                self.takeStartup()?.resume(throwing: error)
            default:
                break
            }
        }
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            self.state.withLockUnchecked { $0.startup = continuation }
            self.listener.start(queue: self.queue)
        }
    }

    /// Accept from now on, but never answer.
    func hangUp() { self.state.withLockUnchecked { $0.hangsUp = true } }

    func stop() {
        self.listener.cancel()
        self.dropStreams()
    }

    func dropStreams() {
        let streams = self.state.withLockUnchecked { state in
            defer { state.streams = [] }
            return state.streams
        }
        streams.forEach { $0.cancel() }
    }

    private func takeStartup() -> CheckedContinuation<UInt16, any Error>? {
        self.state.withLockUnchecked { state in
            defer { state.startup = nil }
            return state.startup
        }
    }

    private func receive(on connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, ended, error in
            guard let self else { return connection.cancel() }
            let request = buffered + (data ?? Data())
            guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if ended || error != nil { return connection.cancel() }
                return self.receive(on: connection, buffered: request)
            }
            let text = String(decoding: request, as: UTF8.self)
            let line = text.split(separator: "\r\n").first ?? ""
            let parts = line.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : "unreadable"
            self.state.withLockUnchecked {
                $0.paths.append(path)
                if parts.first == "GET" { $0.loads.append(path) }
                $0.cookies.append(text.contains(LoopbackCapability.process.cookieHeaderValue))
                $0.lastArrival = ContinuousClock.now
            }
            if self.state.withLockUnchecked({ $0.hangsUp }) { return connection.cancel() }
            self.answer(path, on: connection)
        }
    }

    private func answer(_ path: String, on connection: NWConnection) {
        if path == "/events" {
            self.state.withLockUnchecked { $0.streams.append(connection) }
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\n\r\nretry: 100\n\ndata: open\n\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            return
        }
        let isPage = path == "/" || path.hasPrefix("/app/")
        let body = isPage ? self.page : "ok"
        let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        self.queue.asyncAfter(deadline: .now() + (path == "/slow" ? 1.5 : 0)) {
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
