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
        // WebKit works it out again on each read, and rounds it.
        XCTAssertEqual(try XCTUnwrap(fencedOrigin), try XCTUnwrap(origin), accuracy: 2, "the refused navigation replaced the document")

        webView.configuration.userContentController.remove(rules)
        try await self.waitUntil { server.total > settled + 3 }
        XCTAssertGreaterThan(server.total, settled + 3, "the page never resumed")
        let resumedOrigin = try await webView.evaluateJavaScript("performance.timeOrigin") as? Double
        XCTAssertEqual(try XCTUnwrap(resumedOrigin), try XCTUnwrap(origin), accuracy: 2)
    }

    func testAPageGetsItsCookieBackBeforeItsFirstRequest() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence(writeCookie: { webView, _ in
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
        XCTAssertEqual(try XCTUnwrap(resumed), try XCTUnwrap(origin), accuracy: 2)
    }

    /// A request the page sent just before the block may arrive after it. Without its cookie the
    /// app's own bridge would refuse it, and the page would load itself again.
    func testTheCookieIsTakenOnlyOnceThePageIsBlocked() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        var proof: CheckedContinuation<Void, Never>?
        let fence = JournalPageFence(portAnswers: { _, _ in
            await withCheckedContinuation { proof = $0 }
            return true
        })
        await fence.prepare()
        var asked = 0
        let delete = fence.deleteCookie
        fence.deleteCookie = { store, done in
            asked += 1
            delete(store, done)
        }
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        var retired = 0
        fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
        await fence.writeCookieIfOpen(webView)
        // What was on its way before it had one.
        try await Task.sleep(for: .milliseconds(150))
        let sent = server.cookies.count
        let blocking = Task { await fence.block() }
        try await self.waitUntil { proof != nil }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked, 0, "the cookie was taken from a page not shown to be blocked")
        proof?.resume()
        await blocking.value
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(retired, 0)
        let left = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertFalse(left.contains { LoopbackCapability.process.cookieHeaderValue.hasPrefix($0.name + "=") }, "it still has its cookie")
        let refused = zip(server.paths, server.cookies).dropFirst(sent).filter { $0.0 != "/" && !$0.1 }.map(\.0)
        XCTAssertEqual(refused, [], "a request went out without its cookie")
    }

    func testABlockThatArrivesDuringTheCookieWriteWins() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence(writeCookie: { _, _ in try? await Task.sleep(for: .milliseconds(400)) })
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
        let fence = JournalPageFence(writeCookie: { _, _ in await gate.write() })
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
        let fence = JournalPageFence(writeCookie: { _, _ in XCTFail("a page on the old port was given the cookie") })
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

    func testABlockThatStartsAfterPagesWereOpenedAgainBlocksNothing() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence()
        await fence.prepare()
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        fence.add(webView, port: Int(port), handlers: .init())
        let closing = fence.beginClosing()
        await fence.open(port: Int(port))
        await fence.block(during: closing)
        XCTAssertFalse(fence.isBlocked(webView), "a page in use was blocked with nothing due to open it")
        let asked = server.total
        try await self.waitUntil { server.total > asked }
        XCTAssertGreaterThan(server.total, asked)
    }

    /// WebKit checks a font against the block when its style is read, not when it is fetched, so
    /// what the page has yet to draw or scroll to must be out of its reach as well.
    func testWhatAPageFirstDrawsAfterTheBlockIsNotFetchedUntilItIsOpened() async throws {
        let server = try FenceServer(page: """
            <!doctype html><html><head><style>
            @font-face { font-family: Late; src: url('/late.woff2') format('woff2'); }
            @media all { @font-face { font-family: "Later On"; src: url('/later.woff2') format('woff2'); } }
            p { color: black; }
            </style></head><body><p id="one">words</p><p id="two">words</p><div style="height:20000px"></div>
            <img id="far" loading="lazy" width="50" height="50" src="/far.png">
            <script>setInterval(() => fetch('/ping').catch(() => {}), 50);</script></body></html>
            """)
        let port = try await server.start()
        defer { server.stop() }
        let late = ["/late.woff2", "/later.woff2", "/far.png"]
        let draw = """
            document.getElementById('one').style.fontFamily = 'Late';
            document.getElementById('two').style.fontFamily = '"Later On"';
            document.getElementById('far').scrollIntoView();
            document.body.offsetHeight
            """
        // Put away first, as a closed page is, or blocked straight from use.
        for isPutAway in [false, true] {
            let fence = JournalPageFence()
            await fence.prepare()
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            fence.add(webView, port: Int(port), handlers: .init())
            if isPutAway {
                fence.hold(webView)
                try await self.waitUntil { fence.isBlocked(webView) }
                try await Task.sleep(for: .milliseconds(300))
            }
            await fence.block()
            XCTAssertTrue(fence.isBlocked(webView), "the page was ended instead of blocked")
            for path in late { XCTAssertEqual(server.count(of: path), 0, "\(path) was fetched before it was needed") }
            let asked = server.total
            _ = try await webView.evaluateJavaScript(draw)
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertEqual(server.total, asked, "\(server.paths.dropFirst(asked)) got past the block, put away \(isPutAway)")

            let release = isPutAway ? fence.beginRelease(webView) : nil
            await fence.open(port: Int(port))
            if let release { _ = await fence.finish(release, of: webView) }
            try await self.waitUntil { server.count(of: "/far.png") > 0 }
            XCTAssertGreaterThan(server.count(of: "/far.png"), 0, "the image was not given back, put away \(isPutAway)")
            // The rules are back too. WebKit loads no new font on a page whose requests were
            // ended, so what uses one is drawn in the next font it names until the page loads again.
            let rules = try await webView.evaluateJavaScript("[...document.styleSheets].map((sheet) => sheet.cssRules.length).join()") as? String
            XCTAssertEqual(rules, "3", "put away \(isPutAway)")
            webView.reload()
            try await self.waitUntil { !webView.isLoading && server.loads(of: "/") > 1 }
            _ = try await webView.evaluateJavaScript(draw)
            try await self.waitUntil { late.allSatisfy { server.count(of: $0) > 0 } }
            for path in late { XCTAssertGreaterThan(server.count(of: path), 0, "\(path) never loads again, put away \(isPutAway)") }
            XCTAssertFalse(server.cookies.dropFirst(asked).contains(false), "a request went out before the cookie was back")
            fence.retireAll()
            server.forget()
        }
    }

    /// The page may be opened again, or ended, while the app looks whether the port is its own. The
    /// proof isn't asked of a page in use, and nothing is taken out of it.
    func testAPageOpenedAgainWhileItsPortIsLookedAtIsLeftAlone() async throws {
        for moment in ["opened again", "ended"] {
            let server = try FenceServer(page: """
                <!doctype html><html><head><style>
                @font-face { font-family: Late; src: url('/late.woff2') format('woff2'); }
                p { color: black; }
                </style></head><body><p>words</p><div style="height:20000px"></div>
                <img id="far" loading="lazy" width="50" height="50" src="/far.png">
                <script>setInterval(() => fetch('/ping').catch(() => {}), 50);</script></body></html>
                """)
            let port = try await server.start()
            defer { server.stop() }
            let fence = JournalPageFence()
            await fence.prepare()
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            var retired = 0
            fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
            var look: CheckedContinuation<Void, Never>?
            fence.isOurs = { _ in
                if look == nil { await withCheckedContinuation { look = $0 } }
                return true
            }
            let blocking = Task { await fence.block() }
            try await self.waitUntil { look != nil }
            XCTAssertTrue(fence.isBlocked(webView), moment)
            if moment == "ended" { fence.retire(webView) } else { await fence.open(port: Int(port)) }
            XCTAssertFalse(fence.isBlocked(webView), moment)
            try XCTUnwrap(look).resume()
            await blocking.value
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(server.heads, 0, "\(moment): the proof was asked for all the same")
            if moment == "opened again" {
                let picture = try await webView.evaluateJavaScript("document.getElementById('far').getAttribute('src') ?? ''") as? String
                XCTAssertEqual(picture, "/far.png", "a picture was taken out of a page in use")
                let rules = try await webView.evaluateJavaScript("[...document.styleSheets].map((sheet) => sheet.cssRules.length).join()") as? String
                XCTAssertEqual(rules, "2", "a font was taken out of a page in use")
            }
            XCTAssertEqual(retired, moment == "ended" ? 1 : 0, moment)
            fence.retireAll()
        }
    }

    /// The cookie leaves with the block and comes back only with the port, whatever is on its way.
    func testTheCookieIsGoneBeforeThePortIs() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let name = try XCTUnwrap(LoopbackCapability.process.httpCookie()).name
        func hasCookie(_ webView: WKWebView) async -> Bool {
            await webView.configuration.websiteDataStore.httpCookieStore.allCookies().contains { $0.name == name && $0.domain == "127.0.0.1" }
        }
        let fence = JournalPageFence()
        await fence.prepare()
        // Two pages with a store each.
        let (first, firstWindow) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(firstWindow) }
        let (second, secondWindow) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(secondWindow) }
        for webView in [first, second] { fence.add(webView, port: Int(port), handlers: .init()) }
        for turn in 1...10 {
            // Writes that were asked for just before, and an opening that was overtaken.
            let opening = fence.beginOpening(port: Int(port))
            let writes = [first, second].map { webView in Task { await fence.writeCookieIfOpen(webView) } }
            if turn.isMultiple(of: 2) { await Task.yield() }
            await fence.block()
            for webView in [first, second] {
                let isLeft = await hasCookie(webView)
                XCTAssertFalse(isLeft, "turn \(turn): the cookie outlived the block")
            }
            await opening.value
            for write in writes { await write.value }
            await fence.writeCookieIfOpen(first)
            for webView in [first, second] {
                let isBack = await hasCookie(webView)
                XCTAssertFalse(isBack, "turn \(turn): a late write put the cookie back")
            }
            await fence.open(port: Int(port))
            for webView in [first, second] {
                let isBack = await hasCookie(webView)
                XCTAssertTrue(isBack, "turn \(turn): the page was opened without its cookie")
            }
        }

        // A page made while the port is being given up only waits its turn.
        let blocking = Task { await fence.block() }
        try await self.waitUntil { fence.isBlocked(first) }
        let newcomer = WKWebView(frame: .zero, configuration: {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            return configuration
        }())
        fence.add(newcomer, port: Int(port), handlers: .init(retire: { XCTFail("a page that had asked for nothing was ended") }))
        await blocking.value
        XCTAssertTrue(fence.isBlocked(newcomer))

        // A page that has ended is never given it again, nor a load.
        fence.retire(first)
        await fence.open(port: Int(port))
        await fence.writeCookieIfOpen(first)
        let isBack = await hasCookie(first)
        XCTAssertFalse(isBack)
        let mayLoad = await fence.waitUntilOpen(first)
        XCTAssertFalse(mayLoad)
    }

    func testAPageWhoseCookieCannotBeTakenInTimeIsEnded() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        for isOpenedMeanwhile in [false, true] {
            let fence = JournalPageFence(proofLimit: .milliseconds(isOpenedMeanwhile ? 1_500 : 500))
            await fence.prepare()
            var isAsked = false
            fence.deleteCookie = { _, _ in isAsked = true }
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            fence.add(webView, port: Int(port), handlers: .init())
            let blocking = Task { await fence.block() }
            if isOpenedMeanwhile {
                try await self.waitUntil { isAsked }
                await fence.open(port: Int(port))
            }
            await blocking.value
            XCTAssertTrue(isAsked)
            let address = try await webView.evaluateJavaScript("document.URL") as? String
            if isOpenedMeanwhile {
                XCTAssertEqual(address, "http://127.0.0.1:\(port)/", "a page in use was ended for an earlier block")
            } else {
                XCTAssertEqual(address, "about:blank", "the old document was still there when the port was let go")
                let asked = server.total
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertEqual(server.total, asked)
            }
            fence.retireAll()
        }
    }

    /// The check that finds the journal gone gives the port up from a task it has just cancelled.
    /// A page ended there is loaded again, without what was typed into it.
    func testAPageIsKeptWhenThePortIsGivenUpFromACancelledTask() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence()
        await fence.prepare()
        let deleteCookie = fence.deleteCookie
        fence.deleteCookie = { store, isDone in
            deleteCookie(store) {
                Task {
                    try? await Task.sleep(for: .milliseconds(100))
                    isDone()
                }
            }
        }
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        var retired = 0
        fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await fence.block()
        }.value
        XCTAssertEqual(retired, 0, "a page that let go of its cookie in time was ended")
        XCTAssertTrue(fence.isBlocked(webView))
        fence.retireAll()
    }

    /// The journal's own settings page saves this way when it is hidden.
    func testASaveStillWaitingItsTurnIsSentWhileThePortIsHeld() async throws {
        for turn in 1...6 {
            // WebKit queues what is sent without credentials apart from the rest.
            let credentials = turn.isMultiple(of: 2) ? "omit" : "same-origin"
            try await self.withWaitingSaves("ask(6, 8, 'save', '\(credentials)')", sent: 6) { fence, _, server in
                XCTAssertEqual(server.saves("/save"), 0, "WebKit no longer stops at six connections")
                // Ending the page must not matter, before the block or after.
                if turn > 4 { fence.retireAll() }
                await fence.block()
                if turn > 2 { fence.retireAll() }
            } after: { server, _ in
                XCTAssertEqual(server.saves("/save"), 8, "turn \(turn)")
                // A page that has ended has nothing to ask with.
                XCTAssertEqual(server.marks, turn > 4 ? 0 : 2, "turn \(turn)")
                XCTAssertFalse(server.markCookies.contains(true) && turn <= 4, "turn \(turn)")
            }
        }
    }

    /// More of them than WebKit has connections, and a journal that doesn't answer.
    func testSavesNobodyAnswersLeaveWhileThePortIsHeld() async throws {
        for ending in ["given up", "ended", "out of time", "stuck in a script"] {
            for turn in 1...3 {
                let clock = ContinuousClock.now
                try await self.withWaitingSaves("ask(0, 14, 'hang')", sent: 6) { fence, webView, server in
                    var isGivenUp = false
                    switch ending {
                    case "ended":
                        fence.retireAll()
                        isGivenUp = await fence.giveUp(server)
                    case "out of time":
                        // iOS calls time while a disconnect is at work.
                        let giving = Task { await fence.giveUp(server) }
                        try await Task.sleep(for: .milliseconds(turn == 1 ? 20 : turn * 60))
                        // This joins the close that is under way.
                        fence.retireUnproven(during: fence.beginClosing())
                        isGivenUp = await giving.value
                    case "stuck in a script":
                        webView.evaluateJavaScript("{ const end = Date.now() + 4000; while (Date.now() < end) {} }", completionHandler: nil)
                        try await Task.sleep(for: .milliseconds(50))
                        isGivenUp = await fence.giveUp(server)
                    default:
                        isGivenUp = await fence.giveUp(server)
                    }
                    // On a machine under load WebKit may not be done in time. The port is kept then,
                    // and asked about again, as the app does.
                    var asks = 1
                    while !isGivenUp, asks < 5 {
                        try await Task.sleep(for: .milliseconds(500))
                        isGivenUp = await fence.giveUp(server)
                        asks += 1
                    }
                    if asks > 1 { print("fence-cut: \(ending) \(turn) was let go after \(asks) asks") }
                    XCTAssertTrue(isGivenUp, "\(ending) \(turn)")
                    XCTAssertGreaterThanOrEqual(server.linkEnds, 1, "\(ending) \(turn)")
                } after: { server, took in
                    print("fence-cut: \(ending) \(turn) opened \(server.accepted), read \(server.saves("/hang")) of 14 in \(Int(took / .milliseconds(1))) ms, marks \(server.marks)")
                    XCTAssertGreaterThanOrEqual(server.accepted, 14, "\(ending) \(turn): some are still waiting")
                    if ending == "out of time" { XCTAssertLessThan(took, .seconds(4), "\(turn)") }
                }
                XCTAssertLessThan(clock.duration(to: .now), .seconds(12))
            }
        }
    }

    /// Opened and blocked again and again, with saves waiting each time.
    func testSavesLeaveInTimeWhenPagesAreOpenedAndBlockedInQuickSuccession() async throws {
        try await self.withWaitingSaves("ask(6, 4, 'save')", sent: 6) { fence, webView, server in
            for turn in 1...6 {
                let closing = fence.beginClosing()
                let blocking = Task { await fence.block(during: closing) }
                try await Task.sleep(for: .milliseconds(turn * 12))
                await fence.open(port: server.port)
                _ = try? await webView.evaluateJavaScript("ask(6, 4, 'save'); 0")
                await blocking.value
            }
            await fence.block()
        } after: { server, _ in
            XCTAssertGreaterThanOrEqual(server.saves("/save"), 4)
        }
    }

    func testOnlyConnectionsFromElsewhereAreCounted() async throws {
        try await self.withWaitingSaves("ask(6, 0, 'save')", sent: 6) { fence, _, server in
            let before = await LoopbackPort.connectionsFromElsewhere(to: server.port)
            XCTAssertGreaterThanOrEqual(before, 6)
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let own = Task { try await session.data(from: XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/slow"))) }
            try await self.waitUntil { server.count(of: "/slow") == 1 }
            let during = await LoopbackPort.connectionsFromElsewhere(to: server.port)
            XCTAssertEqual(during, before)
            _ = try await own.value
            await fence.block()
        } after: { _, _ in }
    }

    /// The link carries uploads and the other windows too. Going to the background is no reason to
    /// end it, and neither is one page ending. With no time left, something still waiting is.
    func testTheLinkIsEndedOnlyWithItsPortOrTheLastOfTheTime() async throws {
        for ending in ["background", "out of time", "one page ended", "given up"] {
            try await self.withWaitingSaves("ask(0, 14, 'hang')", sent: 6) { fence, webView, server in
                switch ending {
                case "background":
                    await fence.block(during: fence.beginClosing(), afterHiding: true)
                case "one page ended":
                    fence.retire(webView)
                    try await Task.sleep(for: .seconds(1))
                case "given up":
                    let isGivenUp = await fence.giveUp(server)
                    XCTAssertTrue(isGivenUp)
                default:
                    break
                }
                XCTAssertEqual(server.linkEnds, ending == "given up" ? 1 : 0, ending)
                guard ending != "given up" else { return }
                // iOS suspends the app as soon as this returns.
                let began = ContinuousClock.now
                fence.endInTime(during: fence.beginClosing())
                let took = began.duration(to: .now)
                print("fence-time: \(ending) took \(Int(took / .milliseconds(1))) ms")
                XCTAssertLessThan(took, .milliseconds(1_600), ending)
                XCTAssertEqual(server.linkEnds, 1, ending)
            } after: { server, _ in
                XCTAssertGreaterThanOrEqual(server.accepted, 14, "\(ending): some are still waiting")
            }
        }
    }

    /// Nothing is waiting, so a link that uploads may be using stays.
    func testNothingIsEndedInTheLastMomentIfNothingWaits() async throws {
        try await self.withWaitingSaves("0", sent: 0) { fence, webView, server in
            let closing = fence.beginClosing()
            await fence.block(during: closing)
            var began = ContinuousClock.now
            fence.endInTime(during: closing)
            XCTAssertLessThan(began.duration(to: .now), .milliseconds(100))
            XCTAssertEqual(server.linkEnds, 0)
            XCTAssertTrue(fence.isBlocked(webView), "a page shown to be blocked was ended")
            // Opened since, so the moment that is up isn't this one's.
            await fence.open(port: server.port)
            _ = try await webView.evaluateJavaScript("ask(0, 3, 'hang'); 0")
            try await self.waitUntil { server.saves("/hang") == 3 }
            began = .now
            fence.endInTime(during: closing)
            XCTAssertLessThan(began.duration(to: .now), .milliseconds(100))
            XCTAssertEqual(server.linkEnds, 0)
            let address = try await webView.evaluateJavaScript("location.pathname") as? String
            XCTAssertEqual(address, "/")
            let isGivenUp = await fence.giveUp(server)
            XCTAssertTrue(isGivenUp)
        } after: { _, _ in }

        // Called before the page could be shown to be blocked, so it goes. It asks for nothing.
        try await self.withWaitingSaves("0", sent: 0) { fence, webView, server in
            let began = ContinuousClock.now
            fence.endInTime(during: fence.beginClosing())
            XCTAssertLessThan(began.duration(to: .now), .milliseconds(600))
            XCTAssertEqual(server.linkEnds, 0, "an idle page had the link ended")
            try await self.waitUntil { webView.url?.absoluteString == "about:blank" }
            XCTAssertEqual(webView.url?.absoluteString, "about:blank")
        } after: { _, _ in }
    }

    /// Nobody told the fence that this page was over.
    func testAPageThatJustGoesAwayIsWaitedForToo() async throws {
        let server = try FenceServer(page: Self.savingPage)
        let port = try await server.start()
        let fence = JournalPageFence(drainLimit: .milliseconds(300))
        await fence.prepare()
        fence.bind(server)
        weak var gone: WKWebView?
        do {
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            fence.add(webView, port: Int(port), handlers: .init())
            _ = try await webView.evaluateJavaScript("clearInterval(timer); ask(0, 14, 'hang'); 0")
            try await self.waitUntil { server.saves("/hang") == 6 }
            gone = webView
            webView.removeFromSuperview()
            Self.close(window)
        }
        try await self.waitUntil { gone == nil }
        XCTAssertNil(gone, "something else still holds the page, so this proves nothing")
        let isGivenUp = await fence.giveUp(server)
        XCTAssertTrue(isGivenUp)
        XCTAssertEqual(server.linkEnds, 1)
        server.stop()
        let standIn = try await self.takeOver(port)
        server.dropConnections()
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(standIn.total, 0)
        standIn.stop()
    }

    /// iOS can take the port of a bridge that is kept, and then give it to the next one.
    func testAPortBoundAgainIsNoLongerTheOldBridges() async throws {
        for moment in ["asked while it was bound", "asked after its pages opened"] {
            let server = try FenceServer(page: Self.savingPage)
            let port = try await server.start()
            defer { server.stop() }
            let fence = JournalPageFence(drainLimit: .milliseconds(300))
            await fence.prepare()
            // The fence doesn't know this page. Its request keeps the port from ever falling quiet.
            let (stranger, strangerWindow) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(strangerWindow) }
            _ = try await stranger.evaluateJavaScript("clearInterval(timer); ask(1, 0, 'none'); 0")
            try await self.waitUntil { server.saves("/hang") == 1 }
            let (old, oldWindow) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(oldWindow) }
            fence.add(old, port: Int(port), handlers: .init())
            fence.retire(old)
            let first = fence.bound(port: Int(port)) { true }

            var asking: Task<Bool, Never>?
            if moment == "asked while it was bound" {
                asking = Task { await fence.giveUp(first) }
                try await Task.sleep(for: .milliseconds(200))
            } else {
                let isGivenUp = await fence.giveUp(first)
                XCTAssertFalse(isGivenUp)
            }
            let ends = OSAllocatedUnfairLock(initialState: 0)
            let second = fence.bound(port: Int(port)) { ends.withLock { $0 += 1 }; return true }
            await fence.open(port: Int(port))
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            fence.add(webView, port: Int(port), handlers: .init())
            for ask in 1...2 {
                let isGivenUp = if let asking { await asking.value } else { await fence.giveUp(first) }
                XCTAssertTrue(isGivenUp, "\(moment), \(ask): the old bridge still waits for the new one's port")
                asking = nil
            }
            XCTAssertFalse(fence.isBlocked(webView), "\(moment): the new bridge's page was blocked")
            let address = try await webView.evaluateJavaScript("location.port") as? String
            XCTAssertEqual(address, "\(port)", "\(moment): the new bridge's page was ended")
            XCTAssertEqual(ends.withLock { $0 }, 0, "\(moment): the new bridge's link was ended")
            // It gives the port up by itself, and only once.
            stranger.stopLoading()
            strangerWindow.rootViewController = nil
            fence.retireAll()
            server.endLink()
            let isGivenUp = await fence.giveUp(second)
            XCTAssertTrue(isGivenUp, moment)
        }
    }

    // MARK: - A key for each bridge

    private static func keys(in webView: WKWebView) async -> [String] {
        await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            .filter { $0.name == LoopbackCapability.cookieName }.map { "\($0.name)=\($0.value)" }
    }

    /// The same journal is reached again on the same port. The page carries on as it was, with the
    /// new bridge's key, and a page of any other journal gets nothing.
    func testAKeptPageGetsTheNextBridgesKeyAndNoOtherPageDoes() async throws {
        let server = try FenceServer(page: Self.savingPage)
        let port = Int(try await server.start())
        defer { server.stop() }
        let fence = JournalPageFence()
        await fence.prepare()
        let (first, second, other) = (LoopbackCapability.fresh(), LoopbackCapability.fresh(), LoopbackCapability.fresh())
        fence.bound(JournalBoundPort(port: port, journal: "one", key: first) { true })
        let (webView, window) = try await self.loadedPage(server: server, port: UInt16(port))
        defer { Self.close(window) }
        var retired = 0
        fence.add(webView, port: port, handlers: .init(retire: { retired += 1 }))
        await fence.writeCookieIfOpen(webView)
        var keys = await Self.keys(in: webView)
        XCTAssertEqual(keys, [first.cookieHeaderValue])
        _ = try await webView.evaluateJavaScript("window.typed = 'made up'; 0")

        await fence.block()
        keys = await Self.keys(in: webView)
        XCTAssertEqual(keys, [])
        fence.bound(JournalBoundPort(port: port, journal: "one", key: second) { true })
        await fence.open(port: port)
        keys = await Self.keys(in: webView)
        XCTAssertEqual(keys, [second.cookieHeaderValue])
        let typed = try await webView.evaluateJavaScript("typed") as? String
        XCTAssertEqual(typed, "made up", "it was loaded again")
        XCTAssertEqual(retired, 0)

        // Another journal is at the port now. Nobody has said yet that this page is over.
        await fence.block()
        fence.bound(JournalBoundPort(port: port, journal: "two", key: other) { true })
        // The page asks for its cookie while it is blocked, which has to wait until it is decided.
        var isRestored: Bool?
        Task { isRestored = await fence.restoreCookie(of: webView) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(isRestored)
        await fence.open(port: port)
        XCTAssertEqual(retired, 1, "a page of another journal was opened")
        try await self.waitUntil { isRestored != nil }
        XCTAssertEqual(isRestored, false)
        await fence.writeCookieIfOpen(webView)
        keys = await Self.keys(in: webView)
        XCTAssertEqual(keys, [], "it was given the other journal's key")
    }

    /// The same for a page that was put away and is shown again, or that asks for its cookie back.
    func testAPagePutAwayIsNotShownOnAnotherJournalsBridge() async throws {
        let server = try FenceServer(page: Self.savingPage)
        let port = Int(try await server.start())
        defer { server.stop() }
        let fence = JournalPageFence()
        await fence.prepare()
        let (first, other) = (LoopbackCapability.fresh(), LoopbackCapability.fresh())
        fence.bound(JournalBoundPort(port: port, journal: "one", key: first) { true })
        let (webView, window) = try await self.loadedPage(server: server, port: UInt16(port))
        defer { Self.close(window) }
        var retired = 0
        fence.add(webView, port: port, handlers: .init(retire: { retired += 1 }))
        await fence.writeCookieIfOpen(webView)
        fence.bound(JournalBoundPort(port: port, journal: "two", key: other) { true })
        let isRestored = await fence.restoreCookie(of: webView)
        XCTAssertFalse(isRestored, "it was told to try again")
        XCTAssertEqual(retired, 0)
        let release = try XCTUnwrap(fence.beginRelease(webView))
        let isShown = await fence.finish(release, of: webView)
        XCTAssertFalse(isShown, "it was shown again")
        XCTAssertEqual(retired, 1)
        let keys = await Self.keys(in: webView)
        XCTAssertFalse(keys.contains(other.cookieHeaderValue))
    }

    /// A write of the cookie is still under way when its bridge goes. It is of no use after.
    func testAWriteThatEndsLateLeavesNoKeyOfTheNextBridge() async throws {
        let gate = CookieGate()
        var written: [LoopbackCapability] = []
        let fence = JournalPageFence(writeCookie: { webView, key in
            await gate.write()
            written.append(key)
            if let cookie = key.httpCookie() { await webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) }
        })
        await fence.prepare()
        let server = try FenceServer(page: Self.savingPage)
        let port = Int(try await server.start())
        defer { server.stop() }
        let (first, second) = (LoopbackCapability.fresh(), LoopbackCapability.fresh())
        fence.bound(JournalBoundPort(port: port, journal: "one", key: first) { true })
        let (webView, window) = try await self.loadedPage(server: server, port: UInt16(port))
        defer { Self.close(window) }
        fence.add(webView, port: port, handlers: .init())
        let writing = Task { await fence.writeCookieIfOpen(webView) }
        try await self.waitUntil { gate.writes == 1 }
        fence.retireAll()
        fence.bound(JournalBoundPort(port: port, journal: "two", key: second) { true })
        gate.releaseAll()
        await writing.value
        await fence.open(port: port)
        await fence.writeCookieIfOpen(webView)
        XCTAssertEqual(written, [first])
        let keys = await Self.keys(in: webView)
        XCTAssertFalse(keys.contains(second.cookieHeaderValue))
    }

    // MARK: - Background time

    /// Stands in for iOS.
    @MainActor
    private final class BackgroundTime {
        var timeCalled: (@MainActor () -> Void)?
        var given = true
        private(set) var asked = 0
        private(set) var returned: [Int] = []

        var system: JournalPageBackgroundTime.System {
            .init(
                begin: { [self] timeCalled in
                    self.asked += 1
                    guard self.given else { return nil }
                    self.timeCalled = timeCalled
                    return self.asked
                },
                end: { [self] in self.returned.append($0) }
            )
        }
    }

    func testNothingIsLeftWhenIOSCallsTime() async throws {
        for (moment, delay) in [("at once", 0), ("before the pages are hidden", 60), ("in the reply time", 700), ("much later", 2_500), ("no time given", 0)] {
            try await self.withWaitingSaves("ask(0, 14, 'hang')", sent: 6) { fence, _, server in
                let ios = BackgroundTime()
                ios.given = moment != "no time given"
                let time = JournalPageBackgroundTime(fence: fence, system: ios.system)
                time.appLeft()
                if ios.given {
                    if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                    XCTAssertEqual(server.linkEnds, 0, "\(moment): the link was ended with time left")
                    XCTAssertEqual(ios.returned, [], "\(moment): the time was given back with saves still waiting")
                    try XCTUnwrap(ios.timeCalled)()
                }
                // All of it is done by now, without another turn of the main thread.
                XCTAssertEqual(server.linkEnds, 1, moment)
                XCTAssertGreaterThanOrEqual(server.accepted, 14, "\(moment): some are still waiting")
                XCTAssertEqual(ios.returned, ios.given ? [1] : [], moment)
                XCTAssertEqual(ios.asked, 1, "\(moment): it asked for more time")
                await time.disconnectAfterPages {}
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertEqual(ios.returned.count, ios.given ? 1 : 0, "\(moment): the time was given back twice")
                XCTAssertEqual(ios.asked, 1, moment)
            } after: { _, _ in }
        }
    }

    /// The cookie is taken once a page is shown to be blocked, and iOS may call time before that.
    func testTheCookieIsAskedForWhenTimeIsCalledDuringTheProof() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        var proof: CheckedContinuation<Void, Never>?
        let fence = JournalPageFence(proofLimit: .seconds(5), portAnswers: { _, _ in
            await withCheckedContinuation { proof = $0 }
            return true
        })
        await fence.prepare()
        fence.bind(server)
        var asked = 0
        let delete = fence.deleteCookie
        fence.deleteCookie = { store, done in
            asked += 1
            delete(store, done)
        }
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        var retired = 0
        fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
        await fence.writeCookieIfOpen(webView)
        let ios = BackgroundTime()
        let time = JournalPageBackgroundTime(fence: fence, system: ios.system)
        time.appLeft()
        try await self.waitUntil { proof != nil }
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(retired, 0)
        try XCTUnwrap(ios.timeCalled)()
        // Before the call returns, because the app may be suspended then.
        XCTAssertGreaterThan(asked, 0, "the app is suspended with the cookie still there")
        XCTAssertEqual(retired, 1, "a page not shown to be blocked was left")
        XCTAssertEqual(ios.returned, [1])
        proof?.resume()
        await time.disconnectAfterPages {}
        let left = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertFalse(left.contains { LoopbackCapability.process.cookieHeaderValue.hasPrefix($0.name + "=") }, "it still has its cookie")
    }

    /// An app suspended in the middle of its disconnect still has the old session on its return.
    func testBackgroundTimeOutlastsTheDisconnectThatWaitedForThePages() async throws {
        for moment in ["nothing waits", "time called"] {
            try await self.withWaitingSaves("0", sent: 0) { fence, webView, _ in
                let ios = BackgroundTime()
                let time = JournalPageBackgroundTime(fence: fence, system: ios.system)
                time.appLeft()
                var disconnecting: CheckedContinuation<Void, Never>?
                let leaving = Task {
                    await time.disconnectAfterPages { await withCheckedContinuation { disconnecting = $0 } }
                }
                try await self.waitUntil { disconnecting != nil }
                XCTAssertTrue(fence.isBlocked(webView), "it was cut with the pages still open")
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertEqual(ios.returned, [], "the time was given back in the middle of the disconnect")
                if moment == "time called" {
                    try XCTUnwrap(ios.timeCalled)()
                    XCTAssertEqual(ios.returned, [1], "iOS doesn't wait for a disconnect")
                }
                disconnecting?.resume()
                await leaving.value
                XCTAssertEqual(ios.returned, [1], moment)
            } after: { _, _ in }
        }
    }

    func testBackgroundTimeIsHeldUntilTheLastSaveIsAnsweredAndNoLonger() async throws {
        try await self.withWaitingSaves("ask(0, 14, 'hang')", sent: 6) { fence, _, server in
            let ios = BackgroundTime()
            let time = JournalPageBackgroundTime(fence: fence, system: ios.system)
            time.appLeft()
            await time.disconnectAfterPages {}
            // The pages have had their moment. This is well past it.
            try await Task.sleep(for: .seconds(1))
            XCTAssertEqual(ios.returned, [])
            XCTAssertEqual(server.linkEnds, 0)
            // The journal answers at last.
            server.endLink()
            try await self.waitUntil { !ios.returned.isEmpty }
            XCTAssertEqual(ios.returned, [1])
            XCTAssertEqual(server.linkEnds, 1, "the app ended the link itself")
        } after: { server, _ in XCTAssertGreaterThanOrEqual(server.accepted, 14) }

        // With nothing waiting, it is over as soon as the pages are hidden.
        try await self.withWaitingSaves("0", sent: 0) { fence, _, server in
            let ios = BackgroundTime()
            let time = JournalPageBackgroundTime(fence: fence, system: ios.system)
            let began = ContinuousClock.now
            time.appLeft()
            try await self.waitUntil { !ios.returned.isEmpty }
            XCTAssertLessThan(began.duration(to: .now), .seconds(3))
            XCTAssertEqual(server.linkEnds, 0)
        } after: { _, _ in }
    }

    /// The check that a port is the app's can miss, and then nobody has asked its page. That page
    /// may still have saves waiting, so the time is held until it was asked or iOS calls time.
    func testBackgroundTimeIsHeldForAPageNobodyCouldAsk() async throws {
        for moment in ["one look misses", "it is never seen again"] {
            try await self.withWaitingSaves("ask(0, 14, 'hang')", sent: 6) { fence, _, server in
                var missed = 0
                fence.isOurs = { port in
                    // The proof has been sent by then, so the pages wait for their replies.
                    guard server.heads > 0, moment != "one look misses" || missed == 0 else {
                        return await LoopbackPort.isServedByThisApp(port)
                    }
                    missed += 1
                    return false
                }
                let ios = BackgroundTime()
                let time = JournalPageBackgroundTime(fence: fence, system: ios.system)
                time.appLeft()
                await time.disconnectAfterPages {}
                try await Task.sleep(for: .seconds(1))
                // Asked again soon, even with its connections still open.
                XCTAssertGreaterThan(missed, moment == "one look misses" ? 0 : 1, "\(moment): it was looked at once only")
                XCTAssertEqual(ios.returned, [], "\(moment): the time was given back with saves still waiting")
                XCTAssertEqual(server.linkEnds, 0, "\(moment): the link was ended with time left")
                guard ios.returned.isEmpty else { return }
                if moment == "one look misses" {
                    // The journal answers at last.
                    server.endLink()
                    try await self.waitUntil { !ios.returned.isEmpty }
                } else {
                    try XCTUnwrap(ios.timeCalled)()
                }
                XCTAssertEqual(ios.returned, [1], moment)
                XCTAssertEqual(server.linkEnds, 1, moment)
                XCTAssertGreaterThanOrEqual(server.accepted, 14, "\(moment): some are still waiting")
            } after: { _, _ in }
        }
    }

    /// Whoever has the port instead of the app gets nothing at all, and the page is ended, at the
    /// latest when iOS calls time. One look that misses costs the owner nothing.
    func testNothingIsSentToAPortThatIsNotShownToBeOurs() async throws {
        for moment in ["lost before the app leaves", "lost while it waits for replies", "one look misses"] {
            let server = try FenceServer(page: Self.savingPage)
            let port = try await server.start()
            let fence = JournalPageFence(drainLimit: .milliseconds(300), replyLimit: .seconds(1))
            await fence.prepare()
            fence.bind(server)
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            var retired = 0
            fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
            _ = try await webView.evaluateJavaScript("clearInterval(timer); ask(0, 1, 'hang'); 0")
            try await self.waitUntil { server.saves("/hang") == 1 }
            try await Task.sleep(for: .milliseconds(150))

            var standIn: FenceServer?
            var looks = 0
            fence.isOurs = { port in
                looks += 1
                if moment == "one look misses", looks == 1 { return false }
                // The stand-in runs in this process too, so only the test can tell them apart.
                guard standIn == nil else { return false }
                return await LoopbackPort.isServedByThisApp(port)
            }
            let lose = {
                server.stop()
                standIn = try await self.takeOver(port)
                server.dropConnections()
            }
            let ios = BackgroundTime()
            let time = JournalPageBackgroundTime(fence: fence, system: ios.system)
            let asked = server.total
            if moment == "lost before the app leaves" { try await lose() }
            time.appLeft()
            switch moment {
            case "lost before the app leaves":
                try await self.waitUntil { !ios.returned.isEmpty }
                XCTAssertEqual(retired, 1, "\(moment): a page not shown to be blocked was left")
            case "lost while it waits for replies":
                // The app has checked the block, on a port that was still its own.
                try await self.waitUntil { server.total > asked }
                try await Task.sleep(for: .milliseconds(200))
                try await lose()
                try await Task.sleep(for: .seconds(2))
                XCTAssertEqual(ios.returned, [], "\(moment): the time was given back with a page nobody could ask")
                XCTAssertEqual(retired, 0, moment)
                try XCTUnwrap(ios.timeCalled)()
                XCTAssertEqual(retired, 1, "\(moment): the app is suspended with the page still there")
            default:
                try await self.waitUntil { !ios.returned.isEmpty }
                XCTAssertEqual(retired, 0, "\(moment): the owner's page was ended for it")
            }
            XCTAssertEqual(ios.returned, [1], moment)
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertEqual(standIn?.total ?? 0, 0, "\(moment): it reached whoever has the port now")
            XCTAssertEqual(standIn?.marks ?? 0, 0, moment)
            XCTAssertEqual(standIn?.accepted ?? 0, 0, "\(moment): something connected to it")
            fence.retireAll()
            server.stop()
            standIn?.stop()
        }
    }

    /// iOS calls time on an earlier trip to the background, with the app in front or away again.
    func testAnEarlierTripsTimeDoesNotTouchALaterOne() async throws {
        try await self.withWaitingSaves("ask(0, 3, 'hang')", sent: 3) { fence, webView, server in
            let ios = BackgroundTime()
            let time = JournalPageBackgroundTime(fence: fence, system: ios.system)
            time.appLeft()
            let first = try XCTUnwrap(ios.timeCalled)
            await fence.open(port: server.port)
            first()
            XCTAssertEqual(server.linkEnds, 0, "it was ended with the app in front")
            XCTAssertEqual(ios.returned, [1])
            XCTAssertFalse(fence.isBlocked(webView))

            time.appLeft()
            let second = try XCTUnwrap(ios.timeCalled)
            // Back for a moment with the journal out of reach, so its pages were never opened.
            time.appLeft()
            let began = ContinuousClock.now
            first()
            second()
            XCTAssertLessThan(began.duration(to: .now), .milliseconds(100), "an earlier trip held the app up")
            XCTAssertEqual(server.linkEnds, 0, "an earlier trip's time ended this one")
            XCTAssertEqual(ios.returned, [1, 2])
            try XCTUnwrap(ios.timeCalled)()
            XCTAssertEqual(server.linkEnds, 1)
            XCTAssertEqual(ios.returned, [1, 2, 3])
        } after: { _, _ in }
    }

    /// Several ports that are still waited for take no longer than one.
    func testSeveralPortsShareOneLimit() async throws {
        let fence = JournalPageFence(drainLimit: .milliseconds(300))
        await fence.prepare()
        var servers: [FenceServer] = []
        for _ in 1...4 {
            let server = try FenceServer(page: Self.savingPage)
            let port = try await server.start()
            fence.bind(server)
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            fence.add(webView, port: Int(port), handlers: .init())
            _ = try await webView.evaluateJavaScript("clearInterval(timer); ask(0, 8, 'hang'); 0")
            try await self.waitUntil { server.saves("/hang") == 6 }
            fence.retire(webView)
            servers.append(server)
        }
        let closing = fence.beginClosing()
        let began = ContinuousClock.now
        fence.retireUnproven(during: closing)
        await fence.emptyQueues(during: closing)
        XCTAssertLessThan(began.duration(to: .now), .milliseconds(1_700))
        XCTAssertEqual(servers.map(\.linkEnds), [0, 0, 0, 0])
        servers.forEach { $0.stop(); $0.dropConnections() }
    }

    /// Another window's requests are none of this page's business, and neither are those of pages
    /// that were opened again while a close was still at work.
    func testNothingIsCutWhileAPageMayStillUseThePort() async throws {
        // The cuts would begin after 200 ms.
        let overtaken = [60, 190, 205, 220, 260].map { ("overtaken after \($0) ms", $0) }
        for (moment, delay) in [("one page ended", 0), ("late", 0), ("time called too late", 0)] + overtaken {
            let server = try FenceServer(page: Self.savingPage)
            let port = try await server.start()
            let fence = JournalPageFence(drainLimit: .milliseconds(200))
            await fence.prepare()
            fence.bind(server)
            let store = WKWebsiteDataStore.nonPersistent()
            let (gone, goneWindow) = try await self.loadedPage(server: server, port: port, store: store)
            let (kept, keptWindow) = try await self.loadedPage(server: server, port: port, store: store)
            defer { Self.close(goneWindow); Self.close(keptWindow) }
            for webView in [gone, kept] {
                fence.add(webView, port: Int(port), handlers: .init())
                _ = try await webView.evaluateJavaScript("clearInterval(timer); 0")
            }
            // With no connection left, only a cut lets a close finish.
            _ = try await gone.evaluateJavaScript(delay > 0 ? "ask(0, 7, 'hang'); 0" : "ask(3, 2, 'hang'); 0")
            try await self.waitUntil { server.saves("/hang") == (delay > 0 ? 6 : 5) }

            switch moment {
            case "one page ended", "late":
                if moment == "late" { await fence.block(); await fence.open(port: Int(port)) }
                fence.retire(gone)
            case "time called too late":
                let closing = fence.beginClosing()
                await fence.open(port: Int(port))
                fence.retireUnproven(during: closing)
                await fence.emptyQueues(during: closing)
            default:
                let closing = fence.beginClosing()
                let blocking = Task { await fence.block(during: closing) }
                try await Task.sleep(for: .milliseconds(delay))
                let opening = fence.beginOpening(port: Int(port))
                server.dropConnections()
                await opening.value
                await blocking.value
            }
            // This outlasts every limit.
            _ = try await kept.evaluateJavaScript("""
                window.told = '';
                for (const method of ['GET', 'PUT']) {
                    fetch('/slow?' + method, { method, body: method === 'PUT' ? 'made up' : undefined })
                        .then((reply) => reply.text()).then((text) => { told += text; }, () => { told += 'cut'; });
                }
                0
                """)
            var told: String?
            let deadline = ContinuousClock.now + .seconds(6)
            while told?.count ?? 0 < 4, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
                told = try await kept.evaluateJavaScript("told") as? String
            }
            XCTAssertEqual(told, "okok", moment)
            XCTAssertEqual(server.linkEnds, 0, moment)
            XCTAssertFalse(fence.isBlocked(kept), moment)
            fence.retireAll()
            server.stop()
        }
    }

    /// A page's marks speak for all that waits in the queue of its store, and for nothing else.
    func testAnEndedPagesSavesAreSpokenForOnlyByItsOwnStore() async throws {
        for (name, isShared) in [("one store", true), ("two stores", false)] {
            let server = try FenceServer(page: Self.savingPage)
            let port = try await server.start()
            let fence = JournalPageFence(drainLimit: .milliseconds(300))
            await fence.prepare()
            fence.bind(server)
            let store = WKWebsiteDataStore.nonPersistent()
            let (gone, goneWindow) = try await self.loadedPage(server: server, port: port, store: store)
            let (kept, keptWindow) = try await self.loadedPage(server: server, port: port, store: isShared ? store : nil)
            defer { Self.close(goneWindow); Self.close(keptWindow) }
            for webView in [gone, kept] {
                fence.add(webView, port: Int(port), handlers: .init())
                _ = try await webView.evaluateJavaScript("clearInterval(timer); 0")
            }
            try await Task.sleep(for: .milliseconds(100))
            server.forget()
            _ = try await gone.evaluateJavaScript("ask(0, 14, 'hang'); 0")
            try await self.waitUntil { server.saves("/hang") == 6 }
            fence.retire(gone)
            try await self.waitUntil { gone.url?.absoluteString == "about:blank" }
            let isGivenUp = await fence.giveUp(server)
            guard isGivenUp else {
                XCTFail("\(name): the port was kept")
                continue
            }
            server.stop()
            let standIn = try await self.takeOver(port)
            server.dropConnections()
            fence.retireAll()
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertEqual(standIn.total, 0, "\(name): it reached whoever has the port now")
            standIn.stop()
        }
    }

    /// What a look at the port saw says nothing about a page that is ended while it looks. That page
    /// may have sent something since.
    func testALookAtThePortDoesNotSpeakForAPageEndedSince() async throws {
        for moment in ["in the same closing", "opened and closed again"] {
            let server = try FenceServer()
            let port = Int(try await server.start())
            defer { server.stop() }
            let fence = JournalPageFence(drainLimit: .milliseconds(300))
            await fence.prepare()
            fence.bind(server)
            var count = 0
            var looks = 0
            var look: CheckedContinuation<Void, Never>?
            fence.connections = { _ in
                let seen = count
                looks += 1
                // The second is made when the port has been silent long enough, and held up.
                if looks == 1 { try? await Task.sleep(for: .milliseconds(320)) }
                if looks == 2 { await withCheckedContinuation { look = $0 } }
                return seen
            }
            let early = WKWebView(), late = WKWebView()
            for webView in [early, late] { fence.add(webView, port: port, handlers: .init()) }
            fence.retire(early)
            var closing = fence.beginClosing()
            let emptying = Task { [closing] in await fence.emptyQueues(during: closing) }
            try await self.waitUntil { look != nil }
            if moment == "opened and closed again" {
                await fence.open(port: port)
                closing = fence.beginClosing()
            }
            fence.retire(late)
            count = 1
            try XCTUnwrap(look).resume()
            await emptying.value
            try await self.expectWaiting(fence, during: closing, moment) { count = 0 }
        }
    }

    /// A look says what it saw when it was made. One whose answer comes late is no silence, however
    /// long that took.
    func testOneSlowLookIsNoSilence() async throws {
        let server = try FenceServer()
        let port = Int(try await server.start())
        defer { server.stop() }
        let fence = JournalPageFence(drainLimit: .milliseconds(300))
        await fence.prepare()
        fence.bind(server)
        var count = 0
        fence.connections = { _ in
            let seen = count
            if seen == 0 {
                // What was waiting is on its way before this one has its answer.
                count = 1
                try? await Task.sleep(for: .milliseconds(400))
            }
            return seen
        }
        let webView = WKWebView()
        fence.add(webView, port: port, handlers: .init())
        fence.retire(webView)
        let closing = fence.beginClosing()
        await fence.emptyQueues(during: closing)
        XCTAssertEqual(count, 1, "nobody looked")
        try await self.expectWaiting(fence, during: closing, "one look") {
            fence.connections = { _ in 0 }
        }
    }

    /// A page's marks speak for the pages of its store that were ended before it was asked, and for
    /// none that is ended while they are out.
    func testAPagesMarksDoNotSpeakForAPageEndedSince() async throws {
        let server = try FenceServer(page: Self.savingPage)
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence(drainLimit: .milliseconds(500))
        await fence.prepare()
        fence.bind(server)
        let store = WKWebsiteDataStore.nonPersistent()
        let (asked, askedWindow) = try await self.loadedPage(server: server, port: port, store: store)
        let (late, lateWindow) = try await self.loadedPage(server: server, port: port, store: store)
        defer { Self.close(askedWindow); Self.close(lateWindow) }
        for webView in [asked, late] {
            fence.add(webView, port: Int(port), handlers: .init())
            _ = try await webView.evaluateJavaScript("clearInterval(timer); 0")
        }
        try await Task.sleep(for: .milliseconds(100))
        server.forget()
        // Only this one is blocked, and shown to be.
        fence.hold(asked)
        try await self.waitUntil { server.total > 0 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(fence.isBlocked(asked))
        XCTAssertFalse(fence.isBlocked(late))
        var count = 0
        fence.connections = { _ in count }
        server.markDelay = 0.4
        let closing = fence.beginClosing()
        let emptying = Task { await fence.emptyQueues(during: closing) }
        try await self.waitUntil { server.marks > 0 }
        XCTAssertGreaterThan(server.marks, 0, "nobody was asked")
        fence.retire(late)
        count = 1
        await emptying.value
        XCTAssertTrue(fence.isBlocked(asked), "it was ended, so its marks weren't answered")
        try await self.expectWaiting(fence, during: closing, "marks") { count = 0 }
    }

    /// Something may still be waiting, until the port falls silent.
    private func expectWaiting(
        _ fence: JournalPageFence,
        during closing: JournalPageFence.Closing,
        _ moment: String,
        fallSilent: @MainActor () -> Void
    ) async throws {
        var isOver = false
        let waiting = Task {
            await fence.waitUntilNothingWaits(during: closing)
            isOver = true
        }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(isOver, "\(moment): the page ended last was forgotten")
        fallSilent()
        try await self.waitUntil { isOver }
        XCTAssertTrue(isOver, "\(moment): it never ended")
        await waiting.value
    }

    /// Something the app can't stop keeps a connection open. It is neither waited for for ever nor
    /// let go of, and what is kept has no link.
    func testAPortThatNeverFallsQuietIsKeptWithoutItsLink() async throws {
        for isPairingOver in [false, true] {
            let server = try FenceServer(page: Self.savingPage)
            let port = try await server.start()
            defer { server.stop() }
            let fence = JournalPageFence(drainLimit: .seconds(1))
            await fence.prepare()
            // The fence doesn't know this page, which stands in for another app.
            let (stranger, strangerWindow) = try await self.loadedPage(server: server, port: port)
            _ = try await stranger.evaluateJavaScript("clearInterval(timer); ask(1, 0, 'none'); 0")
            try await self.waitUntil { server.saves("/hang") == 1 }
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(strangerWindow); Self.close(window) }
            // It takes three tries here. It isn't taken for ended before the session says so.
            server.bridge = fence.bound(port: Int(port)) { server.countLinkEnd() && server.linkEnds > 2 }
            fence.add(webView, port: Int(port), handlers: .init())
            if isPairingOver { fence.retireAll() } else { fence.retire(webView) }

            for turn in 1...2 {
                let began = ContinuousClock.now
                let isGivenUp = await fence.giveUp(server)
                let took = began.duration(to: .now)
                print("fence-limit: pairing over \(isPairingOver), turn \(turn), \(Int(took / .milliseconds(1))) ms")
                XCTAssertFalse(isGivenUp, "it let go of a port that was still in use")
                XCTAssertGreaterThanOrEqual(server.linkEnds, turn + 2)
                // Nothing more may go to a journal that is no longer paired, so it gets no second.
                if isPairingOver || turn == 2 { XCTAssertLessThan(took, .milliseconds(1_600)) } else { XCTAssertGreaterThan(took, .seconds(1)) }
                XCTAssertLessThan(took, .seconds(4))
            }
            // The next connection has its pages at another port meanwhile. They aren't touched.
            let next = try FenceServer(page: Self.savingPage)
            let nextPort = try await next.start()
            defer { next.stop() }
            fence.bind(next)
            await fence.open(port: Int(nextPort))
            let (newer, newerWindow) = try await self.loadedPage(server: next, port: nextPort)
            defer { Self.close(newerWindow) }
            fence.add(newer, port: Int(nextPort), handlers: .init())
            let isGivenUp = await fence.giveUp(server)
            XCTAssertFalse(isGivenUp)
            XCTAssertFalse(fence.isBlocked(newer), "asking again blocked the next connection's page")
            XCTAssertEqual(next.linkEnds, 0)

            // What it was waiting for is answered.
            server.endLink()
            let isGivenUpNow = await fence.giveUp(server)
            XCTAssertTrue(isGivenUpNow)
            fence.retireAll()
        }
    }

    /// The app came back while it was being disconnected. The port goes all the same.
    func testAPortGoesEvenIfItsPagesAreOpenedAgainMeanwhile() async throws {
        for delay in [20, 60, 120, 200] {
            try await self.withWaitingSaves("ask(0, 14, 'hang')", sent: 6) { fence, webView, server in
                let giving = Task { await fence.giveUp(server) }
                try await Task.sleep(for: .milliseconds(delay))
                await fence.open(port: server.port)
                let isGivenUp = await giving.value
                XCTAssertTrue(isGivenUp, "\(delay)")
                XCTAssertEqual(server.linkEnds, 1, "\(delay)")
                let address = try await webView.evaluateJavaScript("document.URL") as? String
                XCTAssertEqual(address, "about:blank", "\(delay): a page can still ask")
            } after: { _, _ in }
        }
    }

    /// Loads a page, has it ask for things until WebKit has no connection left, runs `body`, and
    /// then hands the port to someone else, who must get nothing at all.
    private func withWaitingSaves(
        _ script: String,
        sent: Int,
        _ body: @MainActor (JournalPageFence, WKWebView, FenceServer) async throws -> Void,
        after check: @MainActor (FenceServer, Duration) -> Void,
        standIn judge: @MainActor (Int) -> Void = { XCTAssertEqual($0, 0, "it reached whoever has the port now") }
    ) async throws {
        let server = try FenceServer(page: Self.savingPage)
        let port = try await server.start()
        let fence = JournalPageFence(drainLimit: .milliseconds(300), replyLimit: .seconds(1))
        await fence.prepare()
        fence.bind(server)
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        fence.add(webView, port: Int(port), handlers: .init())
        try await self.waitUntil { server.total > 0 }
        _ = try await webView.evaluateJavaScript("clearInterval(timer); 0")
        try await Task.sleep(for: .milliseconds(100))
        server.forget()
        _ = try await webView.evaluateJavaScript("\(script); 0")
        try await self.waitUntil { server.saves("/hang") >= sent }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(server.saves("/hang"), sent)

        let began = ContinuousClock.now
        try await body(fence, webView, server)
        let took = began.duration(to: .now)
        // Someone else has the port before anything is cut off, so whatever is left does reach them.
        server.stop()
        let standIn = try await self.takeOver(port)
        server.dropConnections()
        let marks = server.marks
        // One that comes late has nothing left to ask.
        fence.retireAll()
        try await Task.sleep(for: .milliseconds(800))
        judge(standIn.total)
        XCTAssertEqual(standIn.marks, 0)
        XCTAssertEqual(server.marks, marks)
        check(server, took)
        standIn.stop()
    }

    /// The port is free a moment after its listener has been told to stop.
    private func takeOver(_ port: UInt16) async throws -> FenceServer {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            do {
                let server = try FenceServer(port: port)
                _ = try await server.start()
                return server
            } catch where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    private static let savingPage = """
        <!doctype html><html><body><script>
        const timer = setInterval(() => fetch('/ping').catch(() => {}), 50);
        window.ask = (reads, saves, name, credentials = 'same-origin') => {
            for (let i = 0; i < reads; i += 1) { fetch('/hang?' + i, { credentials }).catch(() => {}); }
            for (let i = 0; i < saves; i += 1) {
                fetch(`/${name}?${i}`, {
                    method: 'PUT', body: '{"typed":"made up"}', keepalive: true, credentials,
                    headers: { 'Content-Type': 'application/json' }, priority: i % 2 ? 'low' : 'auto',
                }).catch(() => {});
            }
        };
        </script></body></html>
        """

    /// The bridge cuts off what is unanswered as it stops, and WebKit asks for that again by
    /// itself, past the block. A page gives it up first, but not before a reply had its chance.
    func testWhatIsUnansweredIsGivenUpBeforeThePortIs() async throws {
        let server = try FenceServer(page: """
            <!doctype html><html><body><script>
            window.failed = 0;
            setInterval(() => fetch('/ping').catch(() => {}), 50);
            new EventSource('/events');
            window.ask = () => {
                // With the stream and the slow one this is all WebKit sends to one place at a time.
                for (let i = 0; i < 2; i += 1) {
                    fetch('/hang?' + i).catch(() => { window.failed += 1; });
                    fetch('/hang?sent' + i, { method: 'POST', body: 'x' }).catch(() => { window.failed += 1; });
                }
                fetch('/slow').then((reply) => reply.text()).then((text) => { window.slow = text; });
            };
            </script></body></html>
            """)
        let port = try await server.start()
        defer { server.stop() }
        for turn in 1...12 {
            // Leaving the app gives a reply its chance. Giving up the connection can't.
            let isLeaving = turn.isMultiple(of: 2)
            let isMoving = turn > 8
            let fence = JournalPageFence(replyLimit: .milliseconds(2_500))
            await fence.prepare()
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            fence.add(webView, port: Int(port), handlers: .init())
            _ = try await webView.evaluateJavaScript("ask(); 0")
            try await self.waitUntil { server.paths.filter { $0.hasPrefix("/hang") }.count == 4 && server.count(of: "/slow") == 1 }
            XCTAssertEqual(server.count(of: "/slow"), 1, "turn \(turn): it was never asked")
            if isMoving {
                webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/hang/page"))))
                try await self.waitUntil { server.count(of: "/hang/page") == 1 }
            }
            await fence.block(during: fence.beginClosing(), afterHiding: isLeaving)
            XCTAssertTrue(fence.isBlocked(webView), "turn \(turn): the page was ended instead")
            let asked = server.total
            server.dropConnections()
            try await Task.sleep(for: .milliseconds(1_200))
            XCTAssertEqual(server.total, asked, "turn \(turn): \(server.paths.dropFirst(asked)) was asked for again")
            let failed = try await webView.evaluateJavaScript("failed") as? Int
            XCTAssertEqual(failed, 4, "turn \(turn): the page wasn't told")
            let slow = try await webView.evaluateJavaScript("window.slow ?? ''") as? String
            // Going to another page gives up what this one had asked, as it does in any browser.
            XCTAssertEqual(slow, isLeaving && !isMoving ? "ok" : "", "turn \(turn)")

            // It carries on from there.
            await fence.open(port: Int(port))
            try await self.waitUntil { server.count(of: "/ping") > 0 && server.total > asked }
            XCTAssertGreaterThan(server.total, asked)
            XCTAssertFalse(server.paths.dropFirst(asked).contains { $0.hasPrefix("/hang") }, "turn \(turn): it was sent again later")
            fence.retireAll()
            server.forget()
        }
    }

    /// Its owner left before the journal had answered. It is kept, and loads when it is opened.
    func testAPageStillWaitingForItsFirstDocumentIsKept() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        for isLeaving in [false, true] {
            let fence = JournalPageFence(replyLimit: .milliseconds(200))
            await fence.prepare()
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
            let window = Self.window(holding: webView)
            defer { Self.close(window) }
            var reloads = 0
            fence.add(webView, port: Int(port), handlers: .init(
                isLoading: { true },
                reload: { reloads += 1 },
                retire: { XCTFail("the page was ended, leaving \(isLeaving)") }
            ))
            webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/hang/first"))))
            try await self.waitUntil { server.total == 1 }
            await fence.block(during: fence.beginClosing(), afterHiding: isLeaving)
            XCTAssertTrue(fence.isBlocked(webView))
            for _ in 1...4 {
                server.dropConnections()
                try await Task.sleep(for: .milliseconds(200))
            }
            // The fence asks for "/" itself, to see that the port still answers.
            XCTAssertEqual(server.paths.filter { $0 != "/" }, ["/hang/first"], "it was asked for again, leaving \(isLeaving)")
            XCTAssertEqual(server.loads(of: "/"), 0)
            await fence.open(port: Int(port))
            XCTAssertEqual(reloads, 1, "leaving \(isLeaving)")
            fence.add(webView, port: Int(port), handlers: .init())
            fence.retireAll()
            server.forget()
        }
    }

    /// iOS can call time while the page is still waiting for its replies.
    func testRunningOutOfTimeWhileRepliesArePendingEndsThePage() async throws {
        let server = try FenceServer(page: """
            <!doctype html><html><body><script>
            setInterval(() => fetch('/ping').catch(() => {}), 50);
            window.ask = () => { for (let i = 0; i < 4; i += 1) { fetch('/hang?' + i, { method: i % 2 ? 'POST' : 'GET' }).catch(() => {}); } };
            </script></body></html>
            """)
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence(replyLimit: .seconds(3))
        await fence.prepare()
        let (webView, window) = try await self.loadedPage(server: server, port: port)
        defer { Self.close(window) }
        var retired = 0
        fence.add(webView, port: Int(port), handlers: .init(retire: { retired += 1 }))
        _ = try await webView.evaluateJavaScript("ask(); 0")
        try await self.waitUntil { server.paths.filter { $0.hasPrefix("/hang") }.count == 4 }
        let closing = fence.beginClosing()
        let blocking = Task { await fence.block(during: closing, afterHiding: true) }
        try await self.waitUntil { fence.isBlocked(webView) }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(retired, 0, "it was ended while there was still time")

        fence.retireUnproven(during: closing)
        await fence.emptyQueues(during: closing)
        XCTAssertEqual(retired, 1)
        let asked = server.total
        server.dropConnections()
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(server.total, asked, "\(server.paths.dropFirst(asked)) was asked for again")
        await blocking.value
        XCTAssertEqual(server.total, asked)
        XCTAssertEqual(retired, 1)
    }

    func testWaitingForAPageSaysWhetherItIsStillThere() async throws {
        let server = try FenceServer()
        let port = try await server.start()
        defer { server.stop() }
        let fence = JournalPageFence()
        await fence.prepare()
        for isRetired in [true, false] {
            let (webView, window) = try await self.loadedPage(server: server, port: port)
            defer { Self.close(window) }
            fence.add(webView, port: Int(port), handlers: .init())
            await fence.block()
            let waiting = Task { await fence.waitUntilOpen(webView) }
            try await Task.sleep(for: .milliseconds(50))
            if isRetired { fence.retireAll() } else { await fence.open(port: Int(port)) }
            let isThere = await waiting.value
            XCTAssertEqual(isThere, !isRetired)
            await fence.open(port: Int(port))
        }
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
        let fence = JournalPageFence(hideLimit: .seconds(2), replyLimit: .milliseconds(50))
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

    private func loadedPage(
        server: FenceServer,
        port: UInt16,
        store: WKWebsiteDataStore? = nil
    ) async throws -> (WKWebView, UIWindow) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store ?? .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        let window = Self.window(holding: webView)
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))))
        let asked = server.count(of: "/ping")
        // Another page may be asking too, so this one has to have loaded.
        try await self.waitUntil { webView.url != nil && !webView.isLoading && server.count(of: "/ping") >= asked + 5 }
        XCTAssertFalse(webView.isLoading, "the page never loaded")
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

private extension JournalPageFence {
    func bind(_ server: FenceServer) {
        server.bridge = self.bound(port: server.port) { server.endLink() }
    }

    func giveUp(_ server: FenceServer) async -> Bool {
        guard let bridge = server.bridge else { return false }
        return await self.giveUp(bridge)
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
        var methods: [String] = []
        var cookies: [Bool] = []
        var key = LoopbackCapability.process
        var loads: [String] = []
        var totalAtMark: Int?
        var lastArrival: ContinuousClock.Instant?
        var streams: [NWConnection] = []
        var startup: CheckedContinuation<UInt16, any Error>?
        var hangsUp = false
        var ignoresMarks = false
        var markDelay = 0.0
        var redirects = false
        var saysItWaits = true
        var pageStatus = 200
        var isOutOfReach = false
        var delay: TimeInterval = 0
        var capabilities: [String] = []
        var statusReads = 0
        var lock = Lock.off
        var lockReads = 0
        var markCookies: [Bool] = []
        var page = ""
        var openingPage: String?
        var connections: [NWConnection] = []
        var accepted = 0
        var linkEnds = 0
        var refusesKeys = false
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
    /// What was asked for from `count` on, without the app's own `HEAD` that checks a block.
    func asked(since count: Int) -> [String] {
        self.state.withLockUnchecked { state in
            zip(state.paths, state.methods).dropFirst(count).filter { $0.1 != "HEAD" }.map(\.0)
        }
    }
    var total: Int { self.paths.count }
    var heads: Int { self.state.withLockUnchecked { $0.methods.filter { $0 == "HEAD" }.count } }
    var port: Int { Int(self.listener.port?.rawValue ?? 0) }
    var lastArrival: ContinuousClock.Instant? { self.state.withLockUnchecked { $0.lastArrival } }
    /// In seconds.
    var markDelay: Double {
        get { self.state.withLockUnchecked { $0.markDelay } }
        set { self.state.withLockUnchecked { $0.markDelay = newValue } }
    }
    /// Leaves a page's marks unanswered, so it can never be shown that it waits for nothing.
    var ignoresMarks: Bool {
        get { self.state.withLockUnchecked { $0.ignoresMarks } }
        set { self.state.withLockUnchecked { $0.ignoresMarks = newValue } }
    }

    /// Sends whatever is asked on to `/ping`.
    var redirects: Bool {
        get { self.state.withLockUnchecked { $0.redirects } }
        set { self.state.withLockUnchecked { $0.redirects = newValue } }
    }

    /// The key this port's requests should carry.
    var key: LoopbackCapability {
        get { self.state.withLockUnchecked { $0.key } }
        set { self.state.withLockUnchecked { $0.key = newValue } }
    }

    /// Whether each request carried that key, in the order they came.
    var cookies: [Bool] { self.state.withLockUnchecked { $0.cookies } }
    var totalAtMark: Int? { self.state.withLockUnchecked { $0.totalAtMark } }
    func mark() { self.state.withLockUnchecked { $0.totalAtMark = $0.paths.count } }
    func count(of path: String) -> Int { self.paths.filter { $0 == path }.count }
    /// Without the `HEAD` requests that check a block.
    func loads(of path: String) -> Int { self.state.withLockUnchecked { $0.loads.filter { $0 == path }.count } }

    init(page: String = FenceServer.page, port: UInt16 = 0) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        self.listener = try NWListener(using: parameters)
        self.page = page
        self.listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.state.withLockUnchecked {
                $0.connections.append(connection)
                $0.accepted += 1
            }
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

    /// What a journal says of its own pages when they know how to wait to be looked at.
    var saysItWaits: Bool {
        get { self.state.withLockUnchecked { $0.saysItWaits } }
        set { self.state.withLockUnchecked { $0.saysItWaits = newValue } }
    }

    /// What each page is served with.
    var pageStatus: Int {
        get { self.state.withLockUnchecked { $0.pageStatus } }
        set { self.state.withLockUnchecked { $0.pageStatus = newValue } }
    }

    /// Cuts every connection, answered or not, and goes on listening.
    func dropConnections() {
        let connections = self.state.withLockUnchecked { state in
            defer { state.connections = [] }
            return state.connections
        }
        connections.forEach { $0.cancel() }
    }

    func forget() {
        self.state.withLockUnchecked {
            $0.paths = []
            $0.methods = []
            $0.cookies = []
            $0.loads = []
            $0.accepted = 0
        }
    }

    /// What `/` answers with instead, if anything.
    var openingPage: String? {
        get { self.state.withLockUnchecked { $0.openingPage } }
        set { self.state.withLockUnchecked { $0.openingPage = newValue } }
    }

    /// The document every page address answers with.
    var page: String {
        get { self.state.withLockUnchecked { $0.page } }
        set { self.state.withLockUnchecked { $0.page = newValue } }
    }

    /// What `/api/system/status` lists. Reads of it are counted apart from everything else.
    var capabilities: [String] {
        get { self.state.withLockUnchecked { $0.capabilities } }
        set { self.state.withLockUnchecked { $0.capabilities = newValue } }
    }
    /// How often the fence has asked whether the queue is empty. Not among `paths`.
    var marks: Int { self.markCookies.count }
    var markCookies: [Bool] { self.state.withLockUnchecked { $0.markCookies } }
    /// A connection can be cut before its request is read, so this counts what was opened.
    var accepted: Int { self.state.withLockUnchecked { $0.accepted } }
    func saves(_ path: String) -> Int { self.paths.filter { $0.hasPrefix(path) }.count }
    var statusReads: Int { self.state.withLockUnchecked { $0.statusReads } }

    /// What the journal says of its lock when it is asked. Counted apart from everything else.
    enum Lock { case off, pin, missing, failing, silent, garbled, notALock }
    var lock: Lock {
        get { self.state.withLockUnchecked { $0.lock } }
        set { self.state.withLockUnchecked { $0.lock = newValue } }
    }
    var lockReads: Int { self.state.withLockUnchecked { $0.lockReads } }

    private func answerLock(on connection: NWConnection) {
        let lock = self.state.withLockUnchecked { state in
            state.lockReads += 1
            return state.lock
        }
        let (status, body) = switch lock {
        case .off: ("200 OK", #"{"enabled":false,"revision":"off"}"#)
        case .pin: ("200 OK", #"{"enabled":true,"revision":"made-up-2","journal_id":"made-up","timeout_seconds":60}"#)
        case .missing: ("404 Not Found", "no such page")
        case .failing: ("500 Made up", #"{"enabled":false,"revision":"off"}"#)
        case .garbled: ("200 OK", #"{"enabled":fal"#)
        case .notALock: ("200 OK", #"{"enabled":0,"revision":"off"}"#)
        case .silent: ("", "")
        }
        guard !status.isEmpty else { return }
        // It may be kept, so that a read that would take a kept one is found out.
        let reply = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nCache-Control: max-age=600\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    /// How long each page takes to be answered.
    var delay: TimeInterval {
        get { self.state.withLockUnchecked { $0.delay } }
        set { self.state.withLockUnchecked { $0.delay = newValue } }
    }

    /// What the bridge does without its link: it fails what is waiting for the journal, and
    /// answers all that comes after by itself.
    @discardableResult
    func endLink() -> Bool {
        let connections = self.state.withLockUnchecked { state in
            defer { state.connections = [] }
            state.linkEnds += 1
            return state.connections
        }
        connections.forEach(self.failRequest)
        return true
    }

    /// The app's side of this port, for a fence that is told of it.
    @MainActor var bridge: JournalBoundPort?

    func countLinkEnd() -> Bool { self.state.withLockUnchecked { $0.linkEnds += 1 }; return true }
    var linkEnds: Int { self.state.withLockUnchecked { $0.linkEnds } }

    private func failRequest(on connection: NWConnection) {
        let reply = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    /// The link answers for the journal's pages that it can't reach it, as it does in words.
    var isOutOfReach: Bool {
        get { self.state.withLockUnchecked { $0.isOutOfReach } }
        set { self.state.withLockUnchecked { $0.isOutOfReach = newValue } }
    }

    /// What the bridge says to a request without its key.
    var refusesKeys: Bool {
        get { self.state.withLockUnchecked { $0.refusesKeys } }
        set { self.state.withLockUnchecked { $0.refusesKeys = newValue } }
    }

    private func refuseKey(on connection: NWConnection) {
        let reply = "HTTP/1.1 403 Forbidden\r\nX-SPL-Loopback-Refused: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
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
            let key = self.key.cookieHeaderValue
            let line = text.split(separator: "\r\n").first ?? ""
            let parts = line.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : "unreadable"
            if path == "/api/system/status" { return self.answerStatus(on: connection) }
            if path == "/api/dashboard-lock" { return self.answerLock(on: connection) }
            if path == JournalPageFence.markPath {
                self.state.withLockUnchecked { $0.markCookies.append(text.contains(key)) }
                if self.ignoresMarks { return }
                let delay = self.markDelay
                guard delay > 0 else { return self.answer(path, on: connection) }
                return DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.answer(path, on: connection) }
            }
            self.state.withLockUnchecked {
                $0.paths.append(path)
                $0.methods.append(String(parts.first ?? ""))
                if parts.first == "GET" { $0.loads.append(path) }
                $0.cookies.append(text.contains(key))
                $0.lastArrival = ContinuousClock.now
            }
            if self.state.withLockUnchecked({ $0.hangsUp }) { return connection.cancel() }
            if self.linkEnds > 0 { return self.failRequest(on: connection) }
            if self.refusesKeys { return self.refuseKey(on: connection) }
            self.answer(path, on: connection)
        }
    }

    private func answerStatus(on connection: NWConnection) {
        let listed = self.state.withLockUnchecked { state in
            state.statusReads += 1
            return state.capabilities.map { "\"\($0)\"" }.joined(separator: ",")
        }
        let body = "{\"capabilities\":[\(listed)]}"
        let reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    /// One empty page.
    private static let pdf = """
        %PDF-1.4
        1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
        3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >> endobj
        trailer << /Root 1 0 R >>
        %%EOF
        """

    private func answer(_ path: String, on connection: NWConnection) {
        if path.hasPrefix("/hang") { return }
        if path == "/redirect" || (self.redirects && path != "/ping") {
            let reply = "HTTP/1.1 302 Found\r\nLocation: /ping\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            return connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
        if path == "/events" {
            self.state.withLockUnchecked { $0.streams.append(connection) }
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\n\r\nretry: 100\n\ndata: open\n\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            return
        }
        if path.hasPrefix("/app/import/api/note-asset/") || path == "/silent" {
            let pdf = path.hasSuffix("/1")
            let page = path == "/silent"
            let type = page ? "text/html" : pdf ? "application/pdf" : "image/png"
            let body = page ? Data("<html>silent</html>".utf8) : pdf ? Data(Self.pdf.utf8)
                : Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!
            let head = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Disposition: inline; filename*=UTF-8''sample\r\nContent-Security-Policy: default-src 'none'; sandbox\r\nX-Content-Type-Options: nosniff\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            self.queue.asyncAfter(deadline: .now() + (page ? 0.8 : 0)) {
                connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            }
            return
        }
        let isPage = path == "/" || path.hasPrefix("/app/")
        if isPage, self.isOutOfReach {
            let reply = "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nContent-Length: 19\r\nConnection: close\r\n\r\njournal unreachable"
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let files = [
            "/file.txt": ("text/plain", "ok"), "/slow-file.txt": ("text/plain", "ok"),
            "/file.pdf": ("application/pdf", Self.pdf),
            "/file.svg": ("image/svg+xml", "<svg xmlns='http://www.w3.org/2000/svg' width='90' height='90'><rect width='90' height='90' fill='#0f0'/></svg>"),
        ]
        let body = isPage ? (path == "/" ? self.openingPage : nil) ?? self.page : path == "/nothing" ? "" : files[path]?.1 ?? "ok"
        let marker = isPage && self.saysItWaits ? "; solstone-continuity=1" : ""
        // Shown in the page's place, and lets nothing run or be asked for, as the journal sends its pictures.
        let policy = files[path] != nil ? "Content-Security-Policy: default-src 'none'; sandbox\r\n" : ""
        let type = files[path]?.0 ?? "text/html; charset=utf-8\(marker)"
        let reply = "HTTP/1.1 \(isPage ? self.pageStatus : path == "/nothing" ? 204 : 200) Made up\r\nContent-Type: \(type)\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\(policy)"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        self.queue.asyncAfter(deadline: .now() + (path.hasPrefix("/slow") ? 1.5 : path == "/app/slow/" ? 1 : isPage ? self.delay : 0)) {
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
