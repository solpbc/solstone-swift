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

    private struct Cases: Decodable {
        struct Case: Decodable {
            struct Message: Decodable {
                var type: String
                var id: String
                var version: Int
                var session: String
                var sequence: Int
                var answers: Int?
                var state: String?
                var reason: String?
            }

            var name: String
            var document: String
            var frame: String?
            var origin: String?
            var host_sequence: Int?
            var host_visibility: String?
            var seen_sequence: Int?
            var message: Message
            var accept: Bool
            var reveals: Bool?
        }

        var session: String
        var page_to_host: [Case]
    }

    func testTheAppAndTheJournalUseTheSameNames() throws {
        let url = try XCTUnwrap(Bundle(for: AppDelegate.self).url(forResource: "continuity-host-contract", withExtension: "json"))
        let contract = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(contract["messageVersion"] as? Int, JournalContinuity.version)
        XCTAssertEqual(contract["ready"] as? String, JournalContinuity.ready)
        XCTAssertEqual(contract["settled"] as? String, JournalContinuity.settled)
        XCTAssertEqual(contract["wake"] as? String, JournalContinuity.wake)
        XCTAssertEqual(contract["event"] as? String, JournalContinuity.event)
        XCTAssertEqual(contract["visibility"] as? [String], JournalContinuity.Visibility.allCases.map(\.rawValue))
        XCTAssertEqual(contract["availability"] as? [String], JournalContinuity.Availability.allCases.map(\.rawValue))
        XCTAssertEqual(contract["settledStates"] as? [String], JournalContinuity.Settled.allCases.map(\.rawValue))
        XCTAssertEqual(contract["wakeReasons"] as? [String], JournalContinuity.WakeReason.allCases.map(\.rawValue))
        XCTAssertEqual(contract["shellParameter"] as? String, JournalPreparation.marker.name)
        XCTAssertEqual(contract["shellParameterValue"] as? String, JournalPreparation.marker.value)
    }

    /// The journal keeps these cases and runs the page's half of them itself.
    func testTheSharedCasesHoldForTheApp() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "continuity-cases", withExtension: "json"))
        let cases = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: url))
        // Which frame, origin and document a message came from is settled before it gets this far.
        // The tests with a real page below cover those.
        let here = cases.page_to_host.filter { $0.frame == nil && $0.origin == nil && $0.document != "previous" }
        XCTAssertEqual(cases.page_to_host.count - here.count, 3)
        for item in here {
            let visibility = try XCTUnwrap(JournalContinuity.Visibility(rawValue: item.host_visibility ?? "visible"))
            let continuity = JournalContinuity(visibility: visibility, availability: .available, session: cases.session)
            while continuity.sequence < item.host_sequence ?? 1 { continuity.show(as: .visible) }
            let ticket = visibility == .visible ? continuity.sequence : .max
            var isRevealed = false
            continuity.onSettled = { state, answers in
                isRevealed = JournalPageKeeper.reveals(state, answers: answers, ticket: ticket)
            }
            if item.message.type != JournalContinuity.ready || item.seen_sequence != nil {
                let ready = self.message(JournalContinuity.ready, continuity, sequence: item.seen_sequence ?? 1)
                _ = await continuity.receive(ready, from: "current")
            }
            var message: [String: Any] = [
                "type": item.message.type, "id": item.message.id, "version": item.message.version,
                "session": item.message.session, "sequence": item.message.sequence, "future": true,
            ]
            message["answers"] = item.message.answers
            message["state"] = item.message.state
            message["reason"] = item.message.reason
            let reply = await continuity.receive(message, from: item.document)
            XCTAssertEqual(reply != nil, item.accept, item.name)
            XCTAssertEqual(isRevealed, item.reveals ?? false, item.name)
        }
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
        let later = await host.handle(packet: text.replacingOccurrences(of: "continuity.ready", with: "continuity.future"))
        XCTAssertEqual(later, .failure(.init(message: "unsupported")))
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

    /// The page can be lost after the app has taken a file and before it hears so.
    func testAFileHandedOverIsFollowedByIDAcrossALostPage() async throws {
        let intake = Intake()
        var picker: UIDocumentPickerViewController?
        let (webView, host, continuity) = try self.page(intake: intake) { picker = $0 as? UIDocumentPickerViewController; return true }
        defer { host.teardown(controller: webView.configuration.userContentController) }
        let body = """
            <script>
            window.solstoneImportContract = {version: solstoneJournalHost.version};
            window.rows = [];
            addEventListener('solstone-journal-host-status', ({detail}) => rows.push([detail.item, detail.name, detail.state].join('/')));
            </script>
            """
        try await self.load(in: webView, body)
        _ = try await self.send("{type: 'continuity.ready', sequence: 1}", in: webView)
        _ = try await webView.evaluateJavaScript("""
            void solstoneJournalHost.send({type: 'import.pick', id: 'pick', area: 'quick', accept: [], multiple: true, context: {}}); 0
            """)
        for _ in 0..<100 where picker == nil { try await Task.sleep(for: .milliseconds(20)) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("sample".utf8).write(to: file)
        // The next page takes this one's place before the answer can reach it.
        try await self.load(in: webView, body, before: { host.documentPicker(try XCTUnwrap(picker), didPickDocumentsAt: [file]) })

        let row = "\(ShareImportStore.itemIDString(intake.item))/\(file.lastPathComponent)"
        try await self.waitForRow("\(row)/waiting", in: webView)
        XCTAssertEqual(intake.taken, 1)

        // Nobody is looking, so nothing is followed.
        _ = try await self.send("{type: 'continuity.ready', sequence: 1}", in: webView)
        continuity.show(as: .hidden)
        try await Task.sleep(for: .milliseconds(600))
        let reads = intake.reads
        try await Task.sleep(for: .milliseconds(1_000))
        XCTAssertEqual(intake.reads, reads, "a hidden page kept asking about its file")

        intake.isDelivered = true
        continuity.show(as: .visible)
        try await self.waitForRow("\(row)/delivered", in: webView)

        // Done, so a page after this one isn't told of it again.
        try await self.load(in: webView, body)
        try await Task.sleep(for: .milliseconds(600))
        let rows = try await webView.evaluateJavaScript("rows") as? [String]
        XCTAssertEqual(rows, [])
        XCTAssertEqual(intake.taken, 1, "the file was handed over twice")
    }

    @MainActor
    private final class Intake: JournalImportIntake {
        let item = UUID()
        var taken = 0
        var reads = 0
        var isDelivered = false

        func take(_ providers: [any ShareItemProvider], names: [String], handoff: ShareImportHandoff) async -> JournalImportIntakeResult {
            self.taken += 1
            var result = JournalImportIntakeResult()
            result.accepted = [.init(item: self.item, name: names.first ?? "", size: nil)]
            return result
        }

        func state(of item: UUID) async -> JournalImportItemState {
            self.reads += 1
            return self.isDelivered ? .delivered(importID: "20261120_190754") : .waiting
        }
    }

    private func waitForRow(_ row: String, in webView: WKWebView) async throws {
        var rows: [String] = []
        for _ in 0..<250 where !rows.contains(row) {
            try await Task.sleep(for: .milliseconds(20))
            rows = (try? await webView.evaluateJavaScript("window.rows")) as? [String] ?? []
        }
        XCTAssertTrue(rows.contains(row), "\(rows)")
    }

    private func page(
        offersHandshake: Bool = true,
        intake: (any JournalImportIntake)? = nil,
        presentPicker: @escaping @MainActor (UIViewController) -> Bool = { _ in false }
    ) throws -> (WKWebView, JournalImportHost, JournalContinuity) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let host = try XCTUnwrap(JournalImportHost(entryURL: self.entryURL, intake: intake, presentPicker: presentPicker))
        let continuity = JournalContinuity(visibility: .visible, availability: .available)
        if offersHandshake { host.continuity = continuity }
        host.install(in: configuration.userContentController)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        host.attach(to: webView)
        return (webView, host, continuity)
    }

    private func load(in webView: WKWebView, _ body: String = "", before: () throws -> Void = {}) async throws {
        try before()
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
