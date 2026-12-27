// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import WebKit
import XCTest
@testable import solstone_swift

@MainActor
final class PhoneJournalBackTests: XCTestCase {
    private let entryURL = URL(string: "http://127.0.0.1:54321/")!

    func testPackagedBackContractMatchesExpectedNamesAndProvenanceSHA256() throws {
        let bundle = Bundle(for: AppDelegate.self)
        let contractURL = try XCTUnwrap(bundle.url(forResource: "back-host-contract", withExtension: "json"))
        let contractData = try Data(contentsOf: contractURL)
        let contract = try XCTUnwrap(JournalBackContract.packaged(bundle: bundle))

        XCTAssertEqual(contract.version, 2)
        XCTAssertEqual(contract.capability, "solstoneJournalHost")
        XCTAssertEqual(contract.messageVersion, 1)
        XCTAssertEqual(contract.state, "back.state")
        XCTAssertEqual(contract.states, JournalBackState.allCases.map(\.rawValue))
        XCTAssertEqual(contract.read, "solstoneJournalBackState")
        XCTAssertEqual(contract.undo, "solstoneJournalBack")
        XCTAssertEqual(contract.statusCapability, "dashboard_back")
        XCTAssertTrue(contract.topFrameOnly)
        XCTAssertEqual(contract.unsupported, "unsupported")

        let provenanceURL = try XCTUnwrap(bundle.url(forResource: "back-host-contract.provenance", withExtension: "txt"))
        let provenanceText = try String(contentsOf: provenanceURL, encoding: .utf8)
        let expectedSHA = provenanceText
            .split(separator: "\n")
            .first(where: { $0.hasPrefix("sha256: ") })
            .map { String($0.dropFirst("sha256: ".count)).trimmingCharacters(in: .whitespacesAndNewlines) }
        let actualSHA = SHA256.hash(data: contractData).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(actualSHA, expectedSHA)
    }

    func testHostAdvertisesBackStateAcceptsDuplicatesAndAllowsPreparingAndHiddenPages() async throws {
        let (webView, host, continuity) = try self.makePage(visibility: .preparing)
        defer { host.teardown(controller: webView.configuration.userContentController) }
        try await self.load(
            in: webView,
            body: #"<iframe srcdoc="<p>subframe</p>"></iframe>"#
        )

        let types = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        XCTAssertTrue(types.contains("back.state"), "types=\(types)")
        let frameHost = try await webView.evaluateJavaScript(
            "typeof document.querySelector('iframe').contentWindow.solstoneJournalHost"
        ) as? String
        XCTAssertEqual(frameHost, "undefined")

        // Preparing page is allowed to report back.state.
        let preparingReply = try await self.sendBackState("layer", id: "back:1", in: webView)
        XCTAssertEqual(preparingReply, "{}")
        XCTAssertEqual(host.backState, .layer)

        // Hidden page is allowed to repeat the same state harmlessly, then clear it.
        continuity.show(as: .hidden)
        let duplicateReply = try await self.sendBackState("layer", id: "back:2", in: webView)
        XCTAssertEqual(duplicateReply, "{}")
        XCTAssertEqual(host.backState, .layer)

        let clearReply = try await self.sendBackState("none", id: "back:3", in: webView)
        XCTAssertEqual(clearReply, "{}")
        XCTAssertEqual(host.backState, .none)

        // Visible page accepts all four contract states.
        continuity.show(as: .visible)
        for (index, state) in JournalBackState.allCases.enumerated() {
            let reply = try await self.sendBackState(state.rawValue, id: "back:v\(index)", in: webView)
            XCTAssertEqual(reply, "{}")
            XCTAssertEqual(host.backState, state)
        }

        // Malformed back.state messages are refused and leave state untouched.
        _ = try await self.sendBackState("layer", id: "back:good", in: webView)
        XCTAssertEqual(host.backState, .layer)
        let docID = try await self.documentID(in: webView)
        let badMessages: [[String: Any]] = [
            ["type": "back.state", "id": "", "version": 1, "state": "none"],
            ["type": "back.state", "id": "b1", "version": 2, "state": "none"],
            ["type": "back.state", "id": "b2", "version": true, "state": "none"],
            ["type": "back.state", "id": "b3", "version": 1, "state": "dialog"],
            ["type": "back.state", "id": "b4", "version": 1],
        ]
        for bad in badMessages {
            let packet = try self.packet(documentID: docID, message: bad)
            guard case .failure = await host.handle(packet: packet) else {
                return XCTFail("expected refusal for malformed back.state: \(bad)")
            }
            XCTAssertEqual(host.backState, .layer)
        }

        // Retired page messages are refused.
        continuity.show(as: .retired)
        let retiredPacket = try self.packet(
            documentID: docID,
            message: ["type": "back.state", "id": "back:retired", "version": 1, "state": "none"]
        )
        guard case .failure = await host.handle(packet: retiredPacket) else {
            return XCTFail("retired page back.state should be refused")
        }
        XCTAssertEqual(host.backState, .layer)
    }

    func testLateBackStateFromOldDocumentChangesNothingAndDoesNotResetCurrentDocumentState() async throws {
        let intake = StubImportIntake()
        let (webView, host, _) = try self.makePage(visibility: .visible, intake: intake)
        defer { host.teardown(controller: webView.configuration.userContentController) }

        // Document 1 opens a layer.
        try await self.load(in: webView)
        let oldDocID = try await self.documentID(in: webView)
        _ = try await self.sendBackState("layer", id: "back:old-1", in: webView)
        XCTAssertEqual(host.backState, .layer)

        // Document 2 starts: old state is forgotten.
        host.backNavigationStarted()
        XCTAssertEqual(host.backState, .none)
        // A card on this page takes the drop below as its own. Without one the page picks it itself,
        // as a general import, and the drop is gone before this test asks for it.
        try await self.load(
            in: webView,
            body: "<script>window.addEventListener('\(host.contract.drop)', event => event.preventDefault());</script>"
        )
        let newDocID = try await self.documentID(in: webView)
        XCTAssertNotEqual(newDocID, oldDocID)

        // Establish live state on document 2: host.ready + pending drop token + back.state = link.
        let readyPacket = try self.packet(documentID: newDocID, message: ["type": "host.ready"])
        guard case .success = await host.handle(packet: readyPacket) else {
            return XCTFail("host.ready on doc 2 failed")
        }
        let dropDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("back-drop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dropDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dropDir) }
        let dropFile = dropDir.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: dropFile)
        let dropProvider = try XCTUnwrap(NSItemProvider(contentsOf: dropFile))
        let dropToken = try XCTUnwrap(host.offerDrop([dropProvider]))
        _ = try await self.sendBackState("link", id: "back:new-1", in: webView)
        XCTAssertEqual(host.backState, .link)
        XCTAssertEqual(host.backDocumentID, newDocID)

        // A late back.state from document 1 arrives: must be refused, change no backState,
        // and must NOT reset document 2's documentID or pending drop.
        let stalePacket = try self.packet(
            documentID: oldDocID,
            message: ["type": "back.state", "id": "back:stale", "version": 1, "state": "layer"]
        )
        guard case .failure = await host.handle(packet: stalePacket) else {
            return XCTFail("stale back.state from old document should be refused")
        }
        XCTAssertEqual(host.backState, .link)
        XCTAssertEqual(host.backDocumentID, newDocID)

        // Document 2's pending drop is still intact because the late message ran before the documentID switch.
        let pickPacket = try self.packet(
            documentID: newDocID,
            message: [
                "type": host.contract.pick,
                "id": "drop-pick-1",
                "area": "quick",
                "multiple": true,
                "accept": [],
                "context": [:],
                "drop": dropToken,
            ]
        )
        guard case .success(let pickJSON) = await host.handle(packet: pickPacket) else {
            return XCTFail("doc 2 pick with existing drop token should succeed")
        }
        let pickReply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(pickJSON.utf8)) as? [String: Any])
        XCTAssertEqual(pickReply["outcome"] as? String, "queued", "stale back.state cleared doc 2 pending drop")
        XCTAssertEqual(intake.takenCount, 1)
    }

    func testPullDownClosesOpenLayerAloneAndNextPullGoesHome() async throws {
        let (webView, host, _) = try self.makePage(visibility: .visible)
        defer { host.teardown(controller: webView.configuration.userContentController) }

        try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))
        _ = try await self.sendBackState("layer", id: "back:1", in: webView)
        XCTAssertEqual(host.backState, .layer)

        let (controller, closeCounter) = self.makeWiredController(host: host)

        // First pull down past 22%: closes layer alone, journal settles back open.
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)

        try await self.waitUntil { controller.phase == .open }
        XCTAssertEqual(closeCounter.willCloseCount, 0)
        XCTAssertEqual(closeCounter.didCloseCount, 0)
        try await self.assertUndoCalls(["layer"], in: webView)
        XCTAssertEqual(host.backState, .none)

        // Second pull down past 22%: goes straight home without calling solstoneJournalBack again.
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)

        try await self.waitUntil { closeCounter.didCloseCount == 1 }
        XCTAssertEqual(controller.phase, .closed)
        try await self.assertUndoCalls(["layer"], in: webView)
    }

    func testPullDownLayerClosesItselfMidDragWithLinkBehindNeverUndoesLinkAndStaysOpen() async throws {
        let (webView, host, _) = try self.makePage(visibility: .visible)
        defer { host.teardown(controller: webView.configuration.userContentController) }

        try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "link"))
        _ = try await self.sendBackState("layer", id: "back:1", in: webView)

        let (controller, closeCounter) = self.makeWiredController(host: host)

        // Finger starts pulling while the layer is open.
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)

        // Layer closes by itself while the finger is still down, leaving a link behind it.
        // The page's back.state message has not reached the app yet.
        _ = try await webView.evaluateJavaScript("window.__backState = 'link'; true;")
        XCTAssertEqual(host.backState, .layer)

        // Finger lifts past 22%: must NOT undo the link, must stay open.
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
        try await self.waitUntil { controller.phase == .open }

        try await self.assertUndoCalls([], in: webView, "pull-down must never undo a link")
        XCTAssertEqual(closeCounter.willCloseCount, 0)
        XCTAssertEqual(closeCounter.didCloseCount, 0)
        XCTAssertEqual(host.backState, .link)

        // Next pull goes home and still never undoes the link.
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)

        try await self.waitUntil { closeCounter.didCloseCount == 1 }
        XCTAssertEqual(controller.phase, .closed)
        try await self.assertUndoCalls([], in: webView)
    }

    /// Falsifies `dragBeganWithLayer`: even when `back.state: 'link'` reaches the host *before*
    /// `endDragDown` (so `isLayerOpenNow()` is already `false` on release), the pull that began
    /// while the layer was open still settles back open and never undoes the link.
    func testPullDownKeepsJournalOpenWhenLayerClosesAndReportsLinkBeforeFingerLifts() async throws {
        let (webView, host, _) = try self.makePage(visibility: .visible)
        defer { host.teardown(controller: webView.configuration.userContentController) }

        try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "link"))
        _ = try await self.sendBackState("layer", id: "back:d1", in: webView)
        XCTAssertEqual(host.backState, .layer)

        let (controller, closeCounter) = self.makeWiredController(host: host)

        // Finger starts pulling while the layer is open.
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)

        // Layer closes AND pushes `back.state: 'link'` to the host before finger lifts.
        _ = try await webView.evaluateJavaScript("window.__backState = 'link'; true;")
        _ = try await self.sendBackState("link", id: "back:d2", in: webView)
        XCTAssertEqual(host.backState, .link)
        XCTAssertFalse(controller.isLayerOpenNow())

        // Lifting still settles open (owner meant the layer) and never calls solstoneJournalBack().
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
        try await self.waitUntil { controller.phase == .open }
        XCTAssertEqual(closeCounter.willCloseCount, 0)
        XCTAssertEqual(closeCounter.didCloseCount, 0)
        try await self.assertUndoCalls([], in: webView)

        // The next pull starts with `backState == .link` and goes straight Home.
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
        try await self.waitUntil { closeCounter.didCloseCount == 1 }
        XCTAssertEqual(controller.phase, .closed)
        try await self.assertUndoCalls([], in: webView)
    }

    func testPullDownLayerClosesItselfMidDragWithMoveBehindNeverStopsLoadAndStaysOpen() async throws {
        let (webView, host, _) = try self.makePage(visibility: .visible)
        defer { host.teardown(controller: webView.configuration.userContentController) }

        try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "move"))
        _ = try await self.sendBackState("layer", id: "back:1", in: webView)

        let (controller, closeCounter) = self.makeWiredController(host: host)

        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)

        // Layer vanishes while finger is down, leaving an in-flight page load ('move') behind it.
        _ = try await webView.evaluateJavaScript("window.__backState = 'move'; true;")
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
        try await self.waitUntil { controller.phase == .open }

        try await self.assertUndoCalls([], in: webView, "pull-down must never stop a loading move")
        XCTAssertEqual(closeCounter.willCloseCount, 0)
        XCTAssertEqual(closeCounter.didCloseCount, 0)
        XCTAssertEqual(host.backState, .move)

        // Next pull goes home without stopping the loading page.
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)

        try await self.waitUntil { closeCounter.didCloseCount == 1 }
        XCTAssertEqual(controller.phase, .closed)
        try await self.assertUndoCalls([], in: webView)
    }

    func testVoiceOverEscapeClosesLayerAndNeverUndoesLinkOrMoveWhenLayerVanishes() async throws {
        // 1. Open layer closes on first Escape, second Escape goes home.
        do {
            let (webView, host, _) = try self.makePage(visibility: .visible)
            defer { host.teardown(controller: webView.configuration.userContentController) }
            try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))
            _ = try await self.sendBackState("layer", id: "back:e1", in: webView)
            let (controller, closeCounter) = self.makeWiredController(host: host)

            controller.handleEscapeClose(prefersCrossFade: true)
            try await self.waitUntil { host.backState == .none && !controller.isAwaitingLayerClose }
            XCTAssertEqual(controller.phase, .open)
            XCTAssertEqual(closeCounter.willCloseCount, 0)
            try await self.assertUndoCalls(["layer"], in: webView)

            controller.handleEscapeClose(prefersCrossFade: true)
            try await self.waitUntil { closeCounter.didCloseCount == 1 }
            XCTAssertEqual(controller.phase, .closed)
            try await self.assertUndoCalls(["layer"], in: webView)
        }

        // 2. Layer vanishes leaving 'link' or 'move' before Escape runs: never calls back(), stays open, next goes home.
        for underlying in ["link", "move"] {
            let (webView, host, _) = try self.makePage(visibility: .visible)
            defer { host.teardown(controller: webView.configuration.userContentController) }
            try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: underlying))
            _ = try await self.sendBackState("layer", id: "back:e-\(underlying)", in: webView)
            let (controller, closeCounter) = self.makeWiredController(host: host)

            // Layer closes by itself before Escape runs; cached host state is still .layer.
            _ = try await webView.evaluateJavaScript("window.__backState = '\(underlying)'; true;")
            controller.handleEscapeClose(prefersCrossFade: true)

            let expectedState = try XCTUnwrap(JournalBackState(rawValue: underlying))
            try await self.waitUntil { host.backState == expectedState && !controller.isAwaitingLayerClose }
            XCTAssertEqual(controller.phase, .open, "Escape must stay open when layer vanished over \(underlying)")
            XCTAssertEqual(closeCounter.willCloseCount, 0)
            try await self.assertUndoCalls([], in: webView, "Escape must never undo \(underlying)")

            controller.handleEscapeClose(prefersCrossFade: true)
            try await self.waitUntil { closeCounter.didCloseCount == 1 }
            XCTAssertEqual(controller.phase, .closed)
            try await self.assertUndoCalls([], in: webView)
        }
    }

    func testCloseButtonAlwaysGoesHomeEvenWhenLayerIsOpenAndNeverCallsBack() async throws {
        let (webView, host, _) = try self.makePage(visibility: .visible)
        defer { host.teardown(controller: webView.configuration.userContentController) }
        try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))
        _ = try await self.sendBackState("layer", id: "back:x1", in: webView)

        let (controller, closeCounter) = self.makeWiredController(host: host)
        // X calls commitClose directly — never layer close.
        controller.commitClose(fromUserAction: true, prefersCrossFade: false, animated: false)

        XCTAssertEqual(controller.phase, .closed)
        XCTAssertEqual(closeCounter.willCloseCount, 1)
        XCTAssertEqual(closeCounter.didCloseCount, 1)
        try await self.assertUndoCalls([], in: webView)
    }

    func testPullDownAndEscapeIgnoreLinkMoveAndPrePINPageWithoutBackFunctions() async throws {
        // Link and move go straight home without calling solstoneJournalBack.
        for state in ["link", "move"] {
            let (webView, host, _) = try self.makePage(visibility: .visible)
            defer { host.teardown(controller: webView.configuration.userContentController) }
            try await self.load(in: webView, body: Self.mockBackScript(initialState: state, nextAfterLayer: "none"))
            _ = try await self.sendBackState(state, id: "back:\(state)", in: webView)

            let (pullController, pullClose) = self.makeWiredController(host: host)
            pullController.beginDragDown(prefersCrossFade: true)
            pullController.updateDragDown(translationY: 240)
            pullController.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
            try await self.waitUntil { pullClose.didCloseCount == 1 }
            try await self.assertUndoCalls([], in: webView, "pull-down must ignore \(state)")

            let (escController, escClose) = self.makeWiredController(host: host)
            escController.handleEscapeClose(prefersCrossFade: true)
            try await self.waitUntil { escClose.didCloseCount == 1 }
            try await self.assertUndoCalls([], in: webView, "Escape must ignore \(state)")
        }

        // Pre-PIN or older journal: neither function exists on window.
        // Seed `host.backState` to `.layer` first so `refreshBackState()` must actively clear it.
        let (webView, host, _) = try self.makePage(visibility: .visible)
        defer { host.teardown(controller: webView.configuration.userContentController) }
        try await self.load(in: webView)
        _ = try await self.sendBackState("layer", id: "back:seed-prepin", in: webView)
        XCTAssertEqual(host.backState, .layer)
        host.refreshBackState()
        try await self.waitUntil { host.backState == .none }
        XCTAssertEqual(host.backState, .none)

        let directOutcome = await host.closeOpenLayerIfPresent(timeout: .milliseconds(500))
        XCTAssertEqual(directOutcome, .alreadyGone)

        let (controller, closeCounter) = self.makeWiredController(host: host)
        controller.beginDragDown(prefersCrossFade: true)
        controller.updateDragDown(translationY: 240)
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
        try await self.waitUntil { closeCounter.didCloseCount == 1 }
        XCTAssertEqual(controller.phase, .closed)
    }

    func testStuckPageTimeoutFallsBackToGoingHomeAndSecondDragOrLateCallbackCannotInterfere() async throws {
        // 1. Pull-down times out and closes Home; a second drag mid-wait is ignored and cannot cancel the timeout.
        do {
            let (webView, host, _) = try self.makePage(visibility: .visible)
            defer { host.teardown(controller: webView.configuration.userContentController) }
            try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))
            _ = try await self.sendBackState("layer", id: "back:stuck1", in: webView)
            var lateCallback: (@MainActor (Any?, (any Error)?) -> Void)?
            host.evaluateLayerCloseScript = { _, _, completion in
                lateCallback = completion
            }

            let (controller, closeCounter) = self.makeWiredController(host: host, timeout: .milliseconds(120))
            controller.beginDragDown(prefersCrossFade: false)
            controller.updateDragDown(translationY: 240)
            controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
            XCTAssertEqual(controller.phase, .closingLayer)
            XCTAssertTrue(controller.isAwaitingLayerClose)

            // Re-entrant drag mid-wait must be ignored and must not jump offsetY or cancel the timeout.
            controller.beginDragDown(prefersCrossFade: false)
            controller.updateDragDown(translationY: 12)
            XCTAssertEqual(controller.offsetY, 240)
            controller.endDragDown(translationY: 12, velocityY: 0, cancelled: false)
            XCTAssertEqual(controller.phase, .closingLayer)

            try await self.waitUntil(timeout: .seconds(2)) { closeCounter.didCloseCount == 1 }
            XCTAssertEqual(controller.phase, .closed)

            // A late callback arriving after timeout on the kept page must not mutate `host.backState`.
            XCTAssertEqual(host.backState, .layer)
            lateCallback?([true, "none"], nil)
            XCTAssertEqual(host.backState, .layer)
        }

        // 2. Escape times out and closes Home.
        do {
            let (webView, host, _) = try self.makePage(visibility: .visible)
            defer { host.teardown(controller: webView.configuration.userContentController) }
            try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))
            _ = try await self.sendBackState("layer", id: "back:stuck2", in: webView)
            host.evaluateLayerCloseScript = { _, _, _ in }

            let (controller, closeCounter) = self.makeWiredController(host: host, timeout: .milliseconds(80))
            controller.handleEscapeClose(prefersCrossFade: true)

            try await self.waitUntil(timeout: .seconds(2)) { closeCounter.didCloseCount == 1 }
            XCTAssertEqual(controller.phase, .closed)
        }

        // 3. Tapping X right after endDragDown (before layerCloseTask starts) cancels it before JS ever runs.
        do {
            let (webView, host, _) = try self.makePage(visibility: .visible)
            defer { host.teardown(controller: webView.configuration.userContentController) }
            try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))
            _ = try await self.sendBackState("layer", id: "back:stuck3", in: webView)
            var jsEvaluations = 0
            host.evaluateLayerCloseScript = { _, _, _ in
                jsEvaluations += 1
            }

            let (controller, closeCounter) = self.makeWiredController(host: host, timeout: .seconds(10))
            controller.beginDragDown(prefersCrossFade: true)
            controller.updateDragDown(translationY: 240)
            controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
            // Synchronous X before the spawned task gets its first MainActor turn:
            controller.commitClose(fromUserAction: true, prefersCrossFade: true, animated: false)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(controller.phase, .closed)
            XCTAssertEqual(closeCounter.didCloseCount, 1)
            XCTAssertEqual(jsEvaluations, 0, "cancelling before first turn must never execute close-layer JS")
        }
    }

    /// Matches real `solstone-journal` async closes (`router.js` glance `undo(-1)` / `modal_layer.js`
    /// `requestAnimationFrame` reconcile) where `solstoneJournalBackState()` still reads `'layer'`
    /// synchronously after `solstoneJournalBack()` returns `true`, and `back.state: 'none'` arrives
    /// asynchronously one frame later — including when an in-flight `back.state` overlaps `closeEpoch`.
    func testAsyncLayerCloseAndInterleavedBackStateConvergeCleanly() async throws {
        let (webView, host, _) = try self.makePage(visibility: .visible)
        defer { host.teardown(controller: webView.configuration.userContentController) }

        let asyncCloseScript = """
        <script>
        window.__backState = 'layer';
        window.__undoCalls = [];
        window.solstoneJournalBackState = () => window.__backState;
        window.solstoneJournalBack = () => {
          window.__undoCalls.push(window.__backState);
          if (window.__backState !== 'layer') return false;
          // Stays 'layer' synchronously (like history.back() / modal_layer rAF), clears next frame.
          setTimeout(() => {
            window.__backState = 'none';
            window.solstoneJournalHost.send({ type: 'back.state', id: 'back:async-done', version: 1, state: 'none' });
          }, 30);
          return true;
        };
        </script>
        """
        try await self.load(in: webView, body: asyncCloseScript)
        _ = try await self.sendBackState("layer", id: "back:a1", in: webView)
        XCTAssertEqual(host.backState, .layer)

        let (controller, closeCounter) = self.makeWiredController(host: host)

        // Start a concurrent back.state message that overlaps with closeOpenLayerIfPresent so its
        // closeEpoch mismatches, verifying handleBackState reconciles via refreshBackState().
        let docID = try await self.documentID(in: webView)
        let overlappingPacket = try self.packet(
            documentID: docID,
            message: ["type": "back.state", "id": "back:overlap", "version": 1, "state": "layer"]
        )
        let overlapTask = Task { await host.handle(packet: overlappingPacket) }

        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)

        _ = await overlapTask.value
        try await self.waitUntil { controller.phase == .open && host.backState == .none }
        XCTAssertEqual(closeCounter.didCloseCount, 0)
        try await self.assertUndoCalls(["layer"], in: webView)

        // Next pull goes straight home cleanly.
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 240)
        controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
        try await self.waitUntil { closeCounter.didCloseCount == 1 }
        XCTAssertEqual(controller.phase, .closed)
        try await self.assertUndoCalls(["layer"], in: webView)

        // Deterministic closeEpoch-mismatch convergence: a `back.state: 'none'` packet enters while
        // `closeOpenLayerIfPresent` is still awaiting its `[true, 'layer']` completion; when the
        // completion finishes (bumping `backCloseEpoch` and setting `.layer`), the mismatched
        // `handleBackState` reconciles via `refreshBackState()` so `host.backState` never wedges.
        _ = try await webView.evaluateJavaScript("window.__backState = 'layer'; true;")
        _ = try await self.sendBackState("layer", id: "back:a2", in: webView)
        XCTAssertEqual(host.backState, .layer)
        var capturedCompletion: (@MainActor (Any?, (any Error)?) -> Void)?
        host.evaluateLayerCloseScript = { _, _, completion in
            capturedCompletion = completion
        }
        let closeTask = Task { await host.closeOpenLayerIfPresent(timeout: .seconds(2)) }
        try await self.waitUntil { capturedCompletion != nil }

        _ = try await webView.evaluateJavaScript("window.__backState = 'none'; true;")
        let nonePacket = try self.packet(
            documentID: docID,
            message: ["type": "back.state", "id": "back:mid-close-none", "version": 1, "state": "none"]
        )
        let midCloseStateTask = Task { await host.handle(packet: nonePacket) }
        // Yield once so `handleBackState` captures the pre-completion `closeEpoch` and awaits `documentCheck`.
        await Task.yield()
        // Now complete the layer close with `[true, 'layer']` (bumping `backCloseEpoch` and leaving `.layer`).
        capturedCompletion?([true, "layer"], nil)
        let closeOutcome = await closeTask.value
        XCTAssertEqual(closeOutcome, .closedLayer)
        _ = await midCloseStateTask.value
        try await self.waitUntil { host.backState == .none }
        XCTAssertEqual(host.backState, .none)

        // Reverse ordering: `handleBackState("none")` COMPLETES *before* `capturedCompletion` fires
        // `[true, "layer"]`. The earlier script completion must NOT revert `host.backState` back to `.layer`.
        _ = try await webView.evaluateJavaScript("window.__backState = 'layer'; true;")
        _ = try await self.sendBackState("layer", id: "back:a3", in: webView)
        XCTAssertEqual(host.backState, .layer)
        capturedCompletion = nil
        let closeTask2 = Task { await host.closeOpenLayerIfPresent(timeout: .seconds(2)) }
        try await self.waitUntil { capturedCompletion != nil }

        _ = try await webView.evaluateJavaScript("window.__backState = 'none'; true;")
        let earlyNoneReply = try await self.sendBackState("none", id: "back:early-none", in: webView)
        XCTAssertEqual(earlyNoneReply, "{}")
        XCTAssertEqual(host.backState, .none)

        // Now the stale `[true, "layer"]` completion arrives after `back.state: 'none'` already committed.
        capturedCompletion?([true, "layer"], nil)
        let closeOutcome2 = await closeTask2.value
        XCTAssertEqual(closeOutcome2, .closedLayer)
        try await self.waitUntil { host.backState == .none }
        // Give refreshBackState() a turn to confirm it also stays `.none` and never reverts to `.layer`.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(host.backState, .none)
    }

    /// Re-entrant external `open(...)` (deep link / notice / shortcut) during an in-flight Escape
    /// or `.closingLayer` wait cancels the wait cleanly, preserves `returnTarget`, and never lets a
    /// navigation-aborted layer close dismiss the newly navigated journal.
    func testExternalOpenDuringInFlightLayerCloseCancelsWaitAndPreservesReturnTarget() async throws {
        // 1. External open during Escape wait + `backNavigationStarted()` must NOT close the journal.
        do {
            let (webView, host, _) = try self.makePage(visibility: .visible)
            defer { host.teardown(controller: webView.configuration.userContentController) }
            try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))
            _ = try await self.sendBackState("layer", id: "back:ext1", in: webView)
            var pendingCompletion: (@MainActor (Any?, (any Error)?) -> Void)?
            host.evaluateLayerCloseScript = { _, _, completion in
                pendingCompletion = completion
            }

            let (controller, closeCounter) = self.makeWiredController(host: host, timeout: .seconds(2))
            controller.handleEscapeClose(prefersCrossFade: true)
            XCTAssertTrue(controller.isAwaitingLayerClose)
            try await self.waitUntil { pendingCompletion != nil }

            // Deep link / notice arrives while Escape is awaiting the page:
            controller.open(returnTarget: .home, prefersCrossFade: true, animated: true)
            XCTAssertFalse(controller.isAwaitingLayerClose)
            host.backNavigationStarted()
            pendingCompletion?([true, "none"], nil)
            try await Task.sleep(for: .milliseconds(50))

            XCTAssertEqual(controller.phase, .open)
            XCTAssertEqual(closeCounter.willCloseCount, 0)
            XCTAssertEqual(closeCounter.didCloseCount, 0)
        }

        // 2. External open during `.closingLayer` preserves `.underlay` and settles smoothly from current offset.
        do {
            let (webView, host, _) = try self.makePage(visibility: .visible)
            defer { host.teardown(controller: webView.configuration.userContentController) }
            try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))
            _ = try await self.sendBackState("layer", id: "back:ext2", in: webView)
            host.evaluateLayerCloseScript = { _, _, _ in }

            let controller = PhoneJournalController()
            controller.updateContainerHeight(852)
            controller.open(returnTarget: .underlay, prefersCrossFade: false, animated: false)
            XCTAssertEqual(controller.returnTarget, .underlay)
            controller.isLayerOpenNow = { [weak host] in host?.backState == .layer }
            controller.onTryCloseOpenLayer = { [weak host] in
                guard let host else { return .timedOutOrUnavailable }
                return await host.closeOpenLayerIfPresent(timeout: .seconds(2))
            }

            controller.beginDragDown(prefersCrossFade: false)
            controller.updateDragDown(translationY: 240)
            controller.endDragDown(translationY: 240, velocityY: 0, cancelled: false)
            XCTAssertEqual(controller.phase, .closingLayer)
            XCTAssertTrue(controller.isAwaitingLayerClose)

            controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
            XCTAssertEqual(controller.phase, .open)
            XCTAssertFalse(controller.isAwaitingLayerClose)
            XCTAssertEqual(controller.returnTarget, .underlay, "re-entrant open during .closingLayer must preserve underlay")
            XCTAssertEqual(controller.offsetY, 0)
        }
    }

    func testCrossOriginDocumentIsRejectedByRefreshAndCloseLayer() async throws {
        let (webView, host, _) = try self.makePage(visibility: .visible)
        defer { host.teardown(controller: webView.configuration.userContentController) }

        try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))
        _ = try await self.sendBackState("layer", id: "back:orig1", in: webView)
        XCTAssertEqual(host.backState, .layer)

        // Navigate the web view to a different origin exposing fake back functions.
        let foreignURL = URL(string: "http://127.0.0.1:54322/")!
        try await self.load(
            in: webView,
            body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"),
            baseURL: foreignURL
        )
        XCTAssertEqual(webView.url?.port, 54322)

        let outcome = await host.closeOpenLayerIfPresent(timeout: .milliseconds(300))
        XCTAssertEqual(outcome, .timedOutOrUnavailable)
        try await self.assertUndoCalls([], in: webView)

        host.refreshBackState()
        XCTAssertEqual(host.backState, .none)
    }

    func testRefreshBackStateRecoversLiveLayerAndKeeperHidesLayerBehindLockWaitingOrClosingCovers() async throws {
        let (webView, host, _) = try self.makePage(visibility: .visible)
        defer { host.teardown(controller: webView.configuration.userContentController) }
        try await self.load(in: webView, body: Self.mockBackScript(initialState: "layer", nextAfterLayer: "none"))

        // Simulate bfcache commit clearing cached state, then showing / refreshing reads live state.
        host.backNavigationStarted()
        XCTAssertEqual(host.backState, .none)
        host.refreshBackState()
        try await self.waitUntil { host.backState == .layer }
        XCTAssertEqual(host.backState, .layer)

        // Keeper reports isPageLayerOpen only when page is visible, loaded, not closing, and uncovered.
        let lockDir = FileManager.default.temporaryDirectory.appending(path: "phone-journal-back-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let pref = DashboardLockPreference(directory: lockDir, capability: { (true, "Face ID") }) { _ in true }
        let keeper = JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: pref) })
        let coordinator = JournalWebView.Coordinator(
            diagnosticLog: DiagnosticLog(),
            setState: { _ in }
        )
        coordinator.importHost = host
        let identity = JournalPageKeeper.Identity(web: "http://127.0.0.1:54321|", journal: "j1", ownerID: UUID())
        let container = JournalWebContainer(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        container.show(webView)
        keeper.note(.init(webView: webView, coordinator: coordinator, identity: identity))
        keeper.show(in: container)
        keeper.loadState = .loaded
        XCTAssertTrue(keeper.isPageLayerOpen)

        // Opaque offline/waiting cover (`container.isBehindCover == true`) must go home, never touch hidden page.
        container.isBehindCover = true
        XCTAssertFalse(keeper.isPageLayerOpen)
        let coveredOutcome = await keeper.tryCloseOpenPageLayer(timeout: .milliseconds(200))
        XCTAssertEqual(coveredOutcome, .timedOutOrUnavailable)
        try await self.assertUndoCalls([], in: webView)
        container.isBehindCover = false
        XCTAssertTrue(keeper.isPageLayerOpen)

        // Animated close in progress (`isClosing == true`) must never run layer close.
        keeper.journalClosed()
        XCTAssertTrue(keeper.isClosing)
        XCTAssertFalse(keeper.isPageLayerOpen)
        let closingOutcome = await keeper.tryCloseOpenPageLayer(timeout: .milliseconds(200))
        XCTAssertEqual(closingOutcome, .timedOutOrUnavailable)
        keeper.journalOpened()
        XCTAssertTrue(keeper.isPageLayerOpen)

        // Device lock enabled & not admitted -> covered: pull-down must go home, never touch layer behind lock.
        await pref.setEnabled(true)
        keeper.admission.revoke()
        XCTAssertTrue(keeper.admission.covered)
        XCTAssertFalse(keeper.isPageLayerOpen)
        let lockedOutcome = await keeper.tryCloseOpenPageLayer(timeout: .milliseconds(200))
        XCTAssertEqual(lockedOutcome, .timedOutOrUnavailable)

        // Loading / error overlay -> never reports a layer open.
        await pref.setEnabled(false)
        XCTAssertFalse(keeper.admission.covered)
        XCTAssertTrue(keeper.isPageLayerOpen)
        keeper.loadState = .loading
        XCTAssertFalse(keeper.isPageLayerOpen)
        keeper.loadState = .error(message: "offline")
        XCTAssertFalse(keeper.isPageLayerOpen)
    }

    // MARK: - Helpers

    @MainActor
    private final class CloseCounter {
        var willCloseCount = 0
        var didCloseCount = 0
    }

    @MainActor
    private final class StubImportIntake: JournalImportIntake {
        var takenCount = 0

        func take(_ providers: [any ShareItemProvider], names: [String], handoff: ShareImportHandoff) async -> JournalImportIntakeResult {
            self.takenCount += 1
            var result = JournalImportIntakeResult()
            result.accepted = names.map { .init(item: UUID(), name: $0, size: 5) }
            return result
        }

        func state(of item: UUID) async -> JournalImportItemState {
            .gone
        }
    }

    private func makeWiredController(
        host: JournalImportHost,
        timeout: Duration = .seconds(1)
    ) -> (PhoneJournalController, CloseCounter) {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(852)
        controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        let counter = CloseCounter()
        controller.isLayerOpenNow = { [weak host] in
            host?.backState == .layer
        }
        controller.onTryCloseOpenLayer = { [weak host] in
            guard let host else { return .timedOutOrUnavailable }
            return await host.closeOpenLayerIfPresent(timeout: timeout)
        }
        controller.onWillBeginAnimatedClose = { _, _ in
            counter.willCloseCount += 1
        }
        controller.onDidCompleteClose = { _, _ in
            counter.didCloseCount += 1
        }
        return (controller, counter)
    }

    private func makePage(
        visibility: JournalContinuity.Visibility,
        intake: (any JournalImportIntake)? = nil
    ) throws -> (WKWebView, JournalImportHost, JournalContinuity) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let host = try XCTUnwrap(JournalImportHost(entryURL: self.entryURL, intake: intake))
        let continuity = JournalContinuity(visibility: visibility, availability: .available)
        host.continuity = continuity
        host.backContract = try XCTUnwrap(JournalBackContract.packaged())
        host.install(in: configuration.userContentController)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        host.attach(to: webView)
        return (webView, host, continuity)
    }

    private func load(in webView: WKWebView, body: String = "", baseURL: URL? = nil) async throws {
        let token = UUID().uuidString
        let html = "<!doctype html><html data-load-token=\"\(token)\"><head><title>journal</title></head><body>\(body)</body></html>"
        webView.loadHTMLString(html, baseURL: baseURL ?? self.entryURL)
        try await self.waitUntil(timeout: .seconds(15)) {
            guard !webView.isLoading else { return false }
            let loadToken = try? await webView.evaluateJavaScript("document.documentElement.dataset.loadToken") as? String
            guard loadToken == token else { return false }
            let readyState = try? await webView.evaluateJavaScript("document.readyState") as? String
            return readyState == "complete"
        }
    }

    private func sendBackState(_ state: String, id: String, in webView: WKWebView) async throws -> String {
        try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type: 'back.state', id, version: 1, state}));",
            arguments: ["id": id, "state": state],
            contentWorld: .page
        ) as? String ?? ""
    }

    private func packet(documentID: String, message: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["documentId": documentID, "message": message])
        return String(decoding: data, as: UTF8.self)
    }

    private func undoCalls(in webView: WKWebView) async throws -> [String] {
        try await webView.evaluateJavaScript("window.__undoCalls || []") as? [String] ?? []
    }

    private func assertUndoCalls(
        _ expected: [String],
        in webView: WKWebView,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let calls = try await self.undoCalls(in: webView)
        XCTAssertEqual(calls, expected, message, file: file, line: line)
    }

    private func documentID(in webView: WKWebView) async throws -> String {
        let documentID = try await webView.evaluateJavaScript("window.solstoneDashboardDocument") as? String
        return try XCTUnwrap(documentID)
    }

    private static func mockBackScript(initialState: String, nextAfterLayer: String) -> String {
        """
        <script>
        window.__backState = '\(initialState)';
        window.__undoCalls = [];
        window.solstoneJournalBackState = () => window.__backState;
        window.solstoneJournalBack = () => {
          const before = window.__backState;
          window.__undoCalls.push(before);
          if (before === 'layer') {
            window.__backState = '\(nextAfterLayer)';
            return true;
          }
          if (before === 'link' || before === 'move') {
            window.__backState = 'none';
            return true;
          }
          return false;
        };
        </script>
        """
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        let isMet = await condition()
        XCTAssertTrue(isMet, "timed out waiting for condition")
    }
}
