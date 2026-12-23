// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneSPL
import WebKit
import XCTest
@testable import solstone_swift

@MainActor
final class JournalContinuityTests: XCTestCase {
    private let entryURL = URL(string: "http://127.0.0.1:54321/")!

    private func message(_ type: String, _ continuity: JournalContinuity, sequence: Any, _ more: [String: Any] = [:]) -> [String: Any] {
        ["type": type, "id": "m", "version": 1, "session": continuity.session, "sequence": sequence]
            .merging(more) { _, new in new }
    }

    func testOnlyTheCurrentDocumentsNewMessagesCount() async {
        let continuity = JournalContinuity(visibility: .visible, availability: .available)
        var settled: [JournalContinuity.Settled] = []
        continuity.onSettled = { state, answers in
            XCTAssertEqual(answers, 1)
            settled.append(state)
        }
        let done = self.message("continuity.settled", continuity, sequence: 2, ["answers": 1, "state": "content"])
        let early = await continuity.receive(done, from: "a")
        XCTAssertNil(early, "a page that never said it takes part was heard")

        let state = await continuity.receive(self.message("continuity.ready", continuity, sequence: 1), from: "a")
        XCTAssertEqual(state?["session"] as? String, continuity.session)
        XCTAssertEqual(state?["sequence"] as? Int, 1)
        XCTAssertEqual(state?["visibility"] as? String, "visible")
        XCTAssertEqual(state?["availability"] as? String, "available")

        let first = await continuity.receive(done, from: "a")
        XCTAssertNotNil(first)
        let repeated = await continuity.receive(done, from: "a")
        XCTAssertNil(repeated, "a repeated message was heard twice")
        let foreign = await continuity.receive(self.message("continuity.settled", continuity, sequence: 3, ["answers": 1, "state": "content"]), from: "b")
        XCTAssertNil(foreign, "another document was heard")

        // A document's own count starts again, and the one before it is no longer heard.
        _ = await continuity.receive(self.message("continuity.ready", continuity, sequence: 1), from: "b")
        let replaced = await continuity.receive(self.message("continuity.settled", continuity, sequence: 9, ["answers": 1, "state": "error"]), from: "a")
        XCTAssertNil(replaced)
        let next = await continuity.receive(self.message("continuity.settled", continuity, sequence: 2, ["answers": 1, "state": "locked"]), from: "b")
        XCTAssertNotNil(next)
        XCTAssertEqual(settled, [.content, .locked])
    }

    func testAMalformedMessageChangesNothing() async {
        let continuity = JournalContinuity(visibility: .visible, availability: .available)
        continuity.onSettled = { _, _ in XCTFail("a malformed message was heard") }
        continuity.onWake = { _ in
            XCTFail("a malformed message woke the journal")
            return .init(accepted: true, restored: true)
        }
        _ = await continuity.receive(self.message("continuity.ready", continuity, sequence: 1), from: "a")
        let settled: [String: Any] = ["answers": 1, "state": "content"]
        for changed: [String: Any] in [
            ["version": 2], ["version": true], ["session": "other"], ["id": ""], ["id": String(repeating: "x", count: 129)],
            ["sequence": 0], ["sequence": 1.5], ["sequence": "3"], ["sequence": true],
            ["answers": 0], ["answers": 2], ["answers": true], ["state": "done"], ["type": "continuity.later"],
        ] {
            let bad = self.message("continuity.settled", continuity, sequence: 2, settled).merging(changed) { _, new in new }
            let reply = await continuity.receive(bad, from: "a")
            XCTAssertNil(reply, "\(changed)")
        }
        let wake = await continuity.receive(self.message("continuity.wake", continuity, sequence: 2, ["reason": "bored"]), from: "a")
        XCTAssertNil(wake)
    }

    func testOnlyAPageOnScreenMayWakeTheJournal() async {
        let continuity = JournalContinuity(visibility: .preparing, availability: .available)
        var wakes: [JournalContinuity.WakeReason] = []
        continuity.onWake = { reason in
            wakes.append(reason)
            return .init(accepted: true, restored: reason == .refused)
        }
        _ = await continuity.receive(self.message("continuity.ready", continuity, sequence: 1), from: "a")
        var sequence = 1
        for visibility in [JournalContinuity.Visibility.preparing, .hidden, .visible] {
            continuity.show(as: visibility)
            sequence += 1
            let reply = await continuity.receive(self.message("continuity.wake", continuity, sequence: sequence, ["reason": "refused"]), from: "a")
            XCTAssertEqual(reply?["accepted"] as? Bool, visibility == .visible)
            XCTAssertEqual(reply?["restored"] as? Bool, visibility == .visible)
        }
        XCTAssertEqual(wakes, [.refused])

        continuity.show(as: .retired)
        let last = await continuity.receive(self.message("continuity.ready", continuity, sequence: 1), from: "b")
        XCTAssertNil(last, "a retired page was heard")
        let sequenceAtEnd = continuity.sequence
        continuity.show(as: .visible)
        continuity.note(availability: .unavailable)
        XCTAssertEqual(continuity.sequence, sequenceAtEnd, "a retired page came back")
    }

    func testOnlyTheDocumentOnScreenTakesPart() async {
        let continuity = JournalContinuity(visibility: .visible, availability: .available)
        XCTAssertFalse(continuity.isTakingPart)
        _ = await continuity.receive(self.message("continuity.ready", continuity, sequence: 1), from: "a")
        XCTAssertTrue(continuity.isTakingPart)

        // Cancelled, so the document that was there still is.
        continuity.navigationStarted()
        XCTAssertFalse(continuity.isTakingPart)
        continuity.navigationEnded(continuity.navigation, on: "a")
        XCTAssertTrue(continuity.isTakingPart)

        // Replaced by a page that never says it is ready.
        continuity.navigationStarted()
        let first = continuity.navigation
        continuity.navigationStarted()
        continuity.navigationEnded(first, on: "a")
        XCTAssertFalse(continuity.isTakingPart, "an answer about an earlier navigation counted")
        continuity.navigationEnded(continuity.navigation, on: "b")
        XCTAssertFalse(continuity.isTakingPart)
        _ = await continuity.receive(self.message("continuity.ready", continuity, sequence: 1), from: "b")
        XCTAssertTrue(continuity.isTakingPart)
        continuity.documentEnded()
        XCTAssertFalse(continuity.isTakingPart)
    }

    func testEachTimeAPageIsShownNeedsItsOwnAnswer() {
        let continuity = JournalContinuity(visibility: .visible, availability: .available)
        let first = continuity.show(as: .visible)
        let second = continuity.show(as: .visible)
        XCTAssertGreaterThan(second, first)
        continuity.note(availability: .available)
        XCTAssertEqual(continuity.sequence, second, "nothing changed")
    }

    func testThePageHearsTheStateItStartsWithAndEachChange() async throws {
        let (webView, host, continuity) = try self.page()
        defer { host.teardown(controller: webView.configuration.userContentController) }
        try await self.load(in: webView)
        let types = try await webView.evaluateJavaScript("solstoneJournalHost.types.filter((t) => t.startsWith('continuity.')).join()") as? String
        XCTAssertEqual(types, "continuity.ready,continuity.settled,continuity.wake")
        let isFrozen = try await webView.evaluateJavaScript("Object.isFrozen(solstoneJournalHost.continuity) && solstoneJournalHost.continuity.visibility") as? String
        XCTAssertEqual(isFrozen, "visible")

        // Told to nobody until the page has said it takes part.
        continuity.note(availability: .unavailable)
        let reply = try await self.send("{type: 'continuity.ready', sequence: 1}", in: webView)
        XCTAssertTrue(reply.contains(#""availability":"unavailable""#), reply)
        continuity.note(availability: .available)
        continuity.show(as: .hidden)
        let heard = try await self.heard(2, in: webView)
        XCTAssertEqual(heard, ["visible/available/3", "hidden/available/4"])

        // A later document starts from the present state, and the old one's messages are over.
        let old = try await webView.evaluateJavaScript("solstoneDashboardDocument") as? String
        try await self.load(in: webView)
        let started = try await webView.evaluateJavaScript("solstoneJournalHost.continuity.visibility + solstoneJournalHost.continuity.sequence") as? String
        XCTAssertEqual(started, "hidden4")
        _ = try await self.send("{type: 'continuity.ready', sequence: 1}", in: webView)
        XCTAssertNotEqual(continuity.documentID, old)
        let current = continuity.documentID
        let packet: [String: Any] = ["documentId": try XCTUnwrap(old), "message": self.message("continuity.ready", continuity, sequence: 50)]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: packet), as: UTF8.self)
        guard case .failure = await host.handle(packet: text) else { return XCTFail("the old document was heard") }
        XCTAssertEqual(continuity.documentID, current)
    }

    func testAChildFrameAndAPageWithoutTheHandshakeGetNothing() async throws {
        let (webView, host, continuity) = try self.page()
        defer { host.teardown(controller: webView.configuration.userContentController) }
        try await self.load(in: webView, "<iframe srcdoc='<p>frame</p>'></iframe>")
        let frame = try await webView.callAsyncJavaScript("""
            const frame = document.querySelector('iframe').contentWindow;
            const message = {type: 'continuity.ready', id: 'f', version: 1, session, sequence: 1};
            try {
              await frame.webkit.messageHandlers.journalImport.postMessage(JSON.stringify({documentId: solstoneDashboardDocument, message}));
              return 'answered';
            } catch (_) { return 'refused'; }
            """, arguments: ["session": continuity.session], contentWorld: .page) as? String
        XCTAssertEqual(frame, "refused")
        XCTAssertNil(continuity.documentID)

        let (plain, plainHost, _) = try self.page(offersHandshake: false)
        defer { plainHost.teardown(controller: plain.configuration.userContentController) }
        try await self.load(in: plain)
        let offered = try await plain.evaluateJavaScript("'continuity' in solstoneJournalHost || solstoneJournalHost.types.some((t) => t.startsWith('continuity.'))") as? Bool
        XCTAssertEqual(offered, false)
    }

    private func page(offersHandshake: Bool = true) throws -> (WKWebView, JournalImportHost, JournalContinuity) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let host = try XCTUnwrap(JournalImportHost(entryURL: self.entryURL, intake: nil))
        let continuity = JournalContinuity(visibility: .visible, availability: .available)
        if offersHandshake { host.continuity = continuity }
        host.install(in: configuration.userContentController)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        host.attach(to: webView)
        return (webView, host, continuity)
    }

    private func load(in webView: WKWebView, _ body: String = "") async throws {
        webView.loadHTMLString("""
            <!doctype html><title>journal</title><script>
            window.heard = [];
            addEventListener('solstone-journal-continuity', ({detail}) => heard.push([detail.visibility, detail.availability, detail.sequence].join('/')));
            </script>\(body)
            """, baseURL: self.entryURL)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            if !webView.isLoading, (try? await webView.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
        }
        XCTFail("the page never loaded")
    }

    private func send(_ message: String, in webView: WKWebView) async throws -> String {
        try await webView.callAsyncJavaScript("""
            const {session, version} = solstoneJournalHost.continuity;
            return JSON.stringify(await solstoneJournalHost.send({id: 'm', version, session, ...\(message)}));
            """, contentWorld: .page) as? String ?? ""
    }

    private func heard(_ count: Int, in webView: WKWebView) async throws -> [String] {
        var heard: [String] = []
        for _ in 0..<100 where heard.count < count {
            try await Task.sleep(for: .milliseconds(20))
            heard = try await webView.evaluateJavaScript("window.heard") as? [String] ?? []
        }
        return heard
    }
}
