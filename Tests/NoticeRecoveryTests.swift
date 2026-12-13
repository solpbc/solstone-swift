// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import XCTest

nonisolated final class NoticeRecoveryTests: XCTestCase {
    private let noticeID = "0123456789abcdef0123456789abcdef"
    private let otherID = "fedcba9876543210fedcba9876543210"
    private let intent = "00112233445566778899aabbccddeeff"

    func testMissingSealedOpenBecomesHistoryOnlyWhenBothProbesSucceed() {
        XCTAssertEqual(NoticeRecovery.classifyOpen(nil), .missing)
        XCTAssertEqual(NoticeRecovery.classifyOpen(""), .missing)
        XCTAssertEqual(NoticeRecovery.classifyOpen("/app/../x"), .missing)
        let both = NoticeRecovery.decide(open: .missing, list: .supported, ready: .supported)
        XCTAssertEqual(both, .url("/app/notifications/", limitation: .missingPath))
        let old = NoticeRecovery.decide(open: .missing, list: .unsupported, ready: .unsupported)
        XCTAssertEqual(old, .withheld(.notYet))
        let noPage = NoticeRecovery.decide(open: .missing, list: .supported, ready: .unsupported)
        XCTAssertEqual(noPage, .withheld(.notYet))
    }

    func testSealedNoticeIDWinsOverARawPath() {
        let raw = "/app/notifications/\(self.otherID)"
        let noticeID = self.noticeID
        let decision = NoticeRecovery.interpret(
            categoryId: "",
            userInfo: ["e": "env", "solstone.open": raw],
            readSeal: { _ in .opened(.notice(id: noticeID)) }
        )
        XCTAssertEqual(decision, .journal(open: .notice(id: self.noticeID), heldEnvelope: nil))
        XCTAssertEqual(
            NoticeRecovery.classifyOpen("/app/notifications/\(self.noticeID)"),
            .notice(id: self.noticeID)
        )
        XCTAssertEqual(NoticeRecovery.classifyOpen("/app/notifications/"), .historyList)
        XCTAssertEqual(NoticeRecovery.classifyOpen("/app/notifications"), .historyList)
        XCTAssertEqual(NoticeRecovery.classifyOpen("/app/health"), .legacy(path: "/app/health"))
    }

    func testRawPathWithoutASuccessfulUnsealIsNotAJournalRoute() {
        let ignored = NoticeRecovery.interpret(
            categoryId: "",
            userInfo: ["solstone.open": "/app/health"],
            readSeal: { _ in
                XCTFail("raw path must not be unsealed")
                return .rejected
            }
        )
        XCTAssertEqual(ignored, .local(.today))
        XCTAssertEqual(
            NotificationTapRouter.route(categoryId: "", userInfo: ["solstone.open": "/app/health"], isPaired: true),
            .today
        )
    }

    func testKeyUnavailableKeepsTheEnvelopeAndDoesNotFollowARawPath() {
        let decision = NoticeRecovery.interpret(
            categoryId: "",
            userInfo: ["e": "sealed", "solstone.open": "/app/health"],
            readSeal: { envelope in .keyUnavailable(envelope: envelope) }
        )
        XCTAssertEqual(decision, .journal(open: nil, heldEnvelope: "sealed"))
        let held = PendingNotice(
            intent: self.intent,
            fingerprint: "fp",
            open: nil,
            heldEnvelope: "sealed",
            destination: nil,
            shownLimitation: nil,
            pageFailed: false,
            pairingGeneration: 4
        )
        let stillLocked = NoticeRecovery.unsealHeld(held, read: .keyUnavailable(envelope: "sealed"))
        XCTAssertEqual(stillLocked?.heldEnvelope, "sealed")
        XCTAssertNil(stillLocked?.open)
        let opened = NoticeRecovery.unsealHeld(held, read: .opened(.legacy(path: "/app/week")))
        XCTAssertEqual(opened?.open, .legacy(path: "/app/week"))
        XCTAssertNil(opened?.heldEnvelope)
        XCTAssertNil(NoticeRecovery.unsealHeld(held, read: .rejected))
    }

    func testLocalCategoriesWinAndRetiredChatStaysToday() {
        let sources = NoticeRecovery.interpret(
            categoryId: NoticeRecovery.sourcesCategoryIdentifier,
            userInfo: ["e": "env", "solstone.open": "/app/health"],
            readSeal: { _ in .opened(.legacy(path: "/app/health")) }
        )
        XCTAssertEqual(sources, .local(.sources))
        XCTAssertEqual(
            NoticeRecovery.interpret(
                categoryId: NoticeRecovery.observerActivityRearmCategoryIdentifier,
                userInfo: ["solstone.open": "/app/health"],
                readSeal: { _ in .rejected }
            ),
            .local(.observerActivityRearm)
        )
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: "SOLSTONE_SOL_CHAT_REQUEST", userInfo: [:], readSeal: { _ in .rejected }),
            .local(.today)
        )
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: "SOLSTONE_SOL_CHAT_FOLD", userInfo: ["e": "env"], readSeal: { _ in .rejected }),
            .local(.today)
        )
    }

    func testFingerprintIdentityIgnoresTheClock() {
        let first = NoticeRecovery.fingerprint(identifier: "req", action: "com.apple.UNNotificationDefaultActionIdentifier", deliveredAt: 10)
        let sameLater = NoticeRecovery.fingerprint(identifier: "req", action: "com.apple.UNNotificationDefaultActionIdentifier", deliveredAt: 10)
        let other = NoticeRecovery.fingerprint(identifier: "other", action: "com.apple.UNNotificationDefaultActionIdentifier", deliveredAt: 10)
        XCTAssertEqual(first, sameLater)
        XCTAssertNotEqual(first, other)
        let stored = NoticeRecovery.accept(
            current: nil,
            fingerprint: first,
            open: .missing,
            heldEnvelope: nil,
            intent: self.intent,
            pairingGeneration: 1
        )
        let duplicate = NoticeRecovery.accept(
            current: stored,
            fingerprint: sameLater,
            open: .missing,
            heldEnvelope: nil,
            intent: self.otherID,
            pairingGeneration: 1
        )
        XCTAssertEqual(duplicate.intent, self.intent)
        let replaced = NoticeRecovery.accept(
            current: duplicate,
            fingerprint: other,
            open: .notice(id: self.noticeID),
            heldEnvelope: nil,
            intent: self.otherID,
            pairingGeneration: 1
        )
        XCTAssertEqual(replaced.intent, self.otherID)
        XCTAssertEqual(replaced.open, .notice(id: self.noticeID))
        let reopened = NoticeRecovery.accept(
            current: nil,
            fingerprint: first,
            open: .missing,
            heldEnvelope: nil,
            intent: self.noticeID,
            pairingGeneration: 1
        )
        XCTAssertEqual(reopened.intent, self.noticeID)
        let held = NoticeRecovery.accept(
            current: nil,
            fingerprint: first,
            open: nil,
            heldEnvelope: "sealed",
            intent: self.intent,
            pairingGeneration: 2
        )
        let unsealed = NoticeRecovery.accept(
            current: held,
            fingerprint: first,
            open: .notice(id: self.noticeID),
            heldEnvelope: nil,
            intent: self.otherID,
            pairingGeneration: 2
        )
        XCTAssertEqual(unsealed.intent, self.intent)
        XCTAssertEqual(unsealed.open, .notice(id: self.noticeID))
        XCTAssertNil(unsealed.heldEnvelope)
    }

    func testSelectionMismatchDoesNotMatchAndAClaimingMatchDoes() {
        let pending = self.notice(open: .notice(id: self.noticeID))
        let match = NoticeSelection(v: 1, intent: self.intent, id: self.noticeID)
        XCTAssertTrue(NoticeRecovery.selectionMatches(pending: pending, selection: match, claimant: true, covered: false))
        XCTAssertFalse(NoticeRecovery.selectionMatches(pending: pending, selection: match, claimant: false, covered: false))
        XCTAssertFalse(NoticeRecovery.selectionMatches(pending: pending, selection: match, claimant: true, covered: true))
        XCTAssertFalse(NoticeRecovery.selectionMatches(
            pending: pending,
            selection: NoticeSelection(v: 2, intent: self.intent, id: self.noticeID),
            claimant: true,
            covered: false
        ))
        XCTAssertFalse(NoticeRecovery.selectionMatches(
            pending: pending,
            selection: NoticeSelection(v: 1, intent: self.otherID, id: self.noticeID),
            claimant: true,
            covered: false
        ))
        XCTAssertFalse(NoticeRecovery.selectionMatches(
            pending: pending,
            selection: NoticeSelection(v: 1, intent: self.intent, id: self.otherID),
            claimant: true,
            covered: false
        ))
        let history = self.notice(open: .historyList)
        XCTAssertTrue(NoticeRecovery.selectionMatches(
            pending: history,
            selection: NoticeSelection(v: 1, intent: self.intent, id: nil),
            claimant: true,
            covered: false
        ))
    }

    func testCoveredScenePublishesVisibleFalseAndKeepsTheBanner() throws {
        let pending = self.notice(open: .notice(id: self.noticeID))
        let visible = NoticeRecovery.hostState(pending: pending, claimant: true, covered: false, pageMatches: true)
        XCTAssertEqual(visible, HostState(visible: true, intent: self.intent, id: self.noticeID))
        XCTAssertEqual(NoticeRecovery.presentation(host: visible, incomingSealedID: self.noticeID), .quiet)
        let covered = NoticeRecovery.hostState(pending: pending, claimant: true, covered: true, pageMatches: true)
        XCTAssertFalse(covered.visible)
        XCTAssertEqual(covered.id, self.noticeID)
        let script = try XCTUnwrap(NoticeRecovery.script(for: covered))
        XCTAssertTrue(script.contains("visible:false"))
        XCTAssertTrue(script.contains("window.__solstoneNoticeHost="))
        XCTAssertTrue(script.contains("solstone:notice-host"))
        XCTAssertEqual(NoticeRecovery.presentation(host: covered, incomingSealedID: self.noticeID), .banner)
        XCTAssertEqual(NoticeRecovery.presentation(host: visible, incomingSealedID: nil), .banner)
        XCTAssertEqual(NoticeRecovery.presentation(host: .idle, incomingSealedID: self.noticeID), .banner)
        let idle = try XCTUnwrap(NoticeRecovery.script(for: .idle))
        XCTAssertTrue(idle.contains("intent:null"))
        XCTAssertTrue(idle.contains("id:null"))
        XCTAssertNil(NoticeRecovery.script(for: HostState(visible: true, intent: "/app/secret", id: nil)))
    }

    func testSceneClaimWaitsUntilOneEligibleScene() {
        let coveredKey = SceneBid(id: "pad", active: true, covered: true, key: true)
        let waiting = SceneBid(id: "phone", active: false, covered: false, key: false)
        XCTAssertNil(NoticeRecovery.claimingScene([coveredKey, waiting]))
        let only = SceneBid(id: "phone", active: true, covered: false, key: false)
        XCTAssertEqual(NoticeRecovery.claimingScene([coveredKey, only]), "phone")
        let other = SceneBid(id: "pad", active: true, covered: false, key: false)
        XCTAssertNil(NoticeRecovery.claimingScene([only, other]))
        var keyed = other
        keyed.key = true
        XCTAssertEqual(NoticeRecovery.claimingScene([only, keyed]), "pad")
    }

    @MainActor
    func testAClosedSceneAndALiftedCoverReleaseTheClaim() {
        let state = PendingNotificationRouteState()
        state.reportShell(id: "pad", active: true, key: true)
        state.reportShell(id: "phone", active: true, key: false)
        XCTAssertEqual(state.claimingSceneID(), "pad")
        state.dropScene(id: "pad")
        XCTAssertEqual(state.claimingSceneID(), "phone")
        state.reportCovered(id: "phone", covered: true)
        XCTAssertNil(state.claimingSceneID())
        state.reportCovered(id: "phone", covered: false)
        XCTAssertEqual(state.claimingSceneID(), "phone")
        state.accept(
            NoticeIntake(fingerprint: "held", open: nil, heldEnvelope: "sealed"),
            pairingGeneration: 1,
            paired: true,
            intent: self.intent,
            read: { _ in .opened(.notice(id: self.noticeID)) }
        )
        XCTAssertEqual(state.notice?.intent, self.intent)
        XCTAssertEqual(state.notice?.open, .notice(id: self.noticeID))
        XCTAssertNil(state.notice?.heldEnvelope)
    }

    func testProbeClassesFailClosed() {
        XCTAssertEqual(self.probe(status: 500, body: nil), .offline)
        XCTAssertEqual(self.probe(status: 200, body: #"{"reason_code":"feature_unavailable"}"#), .offline)
        XCTAssertEqual(self.probe(status: 404, body: nil), .unsupported)
        XCTAssertEqual(self.probe(status: 501, body: nil), .unsupported)
        XCTAssertEqual(self.probe(status: 200, body: "<html>"), .unsupported)
        XCTAssertEqual(self.probe(status: 200, body: #"{"protocol_version":"1"}"#), .unsupported)
        XCTAssertEqual(self.probe(status: 200, body: #"{"protocol_version":1,"extra":true}"#), .supported)
        XCTAssertEqual(self.probe(status: 401, body: nil), .denied)
        XCTAssertEqual(self.probe(status: 403, body: nil), .denied)
        XCTAssertEqual(self.probe(status: 401, body: #"{"reason_code":"locked"}"#), .locked)
        XCTAssertEqual(self.probe(status: 423, body: nil), .locked)
        XCTAssertEqual(self.probe(status: 200, body: #"{"reason_code":"dashboard_locked"}"#), .locked)
        XCTAssertEqual(NoticeRecovery.classifyProbe(ProbeSample(transportFailed: true, status: nil, body: nil)), .offline)
        XCTAssertEqual(
            NoticeRecovery.classifyProbe(ProbeSample(transportFailed: false, status: 200, body: nil, bodyTruncated: true)),
            .offline
        )
        XCTAssertEqual(
            NoticeRecovery.classifyProbe(ProbeSample(transportFailed: false, status: 404, body: nil, bodyTruncated: true)),
            .unsupported
        )
        XCTAssertEqual(
            NoticeRecovery.classifyProbe(ProbeSample(transportFailed: false, status: 501, body: nil, bodyTruncated: true)),
            .unsupported
        )
        XCTAssertEqual(
            NoticeRecovery.classifyProbe(ProbeSample(transportFailed: false, status: 423, body: nil, bodyTruncated: true)),
            .locked
        )
        XCTAssertEqual(
            NoticeRecovery.classifyProbe(ProbeSample(transportFailed: false, status: 401, body: nil, bodyTruncated: true)),
            .denied
        )
        XCTAssertEqual(self.probe(status: 418, body: nil), .denied)
    }

    func testSelectionReadStopsWhenThePageConfirmsOrTheBoundIsSpent() {
        XCTAssertTrue(NoticeRecovery.keepReadingSelection(consumed: false, pageMatches: true, reads: 0))
        XCTAssertTrue(NoticeRecovery.keepReadingSelection(consumed: false, pageMatches: true, reads: 9))
        XCTAssertFalse(NoticeRecovery.keepReadingSelection(consumed: false, pageMatches: true, reads: 10))
        XCTAssertFalse(NoticeRecovery.keepReadingSelection(consumed: true, pageMatches: true, reads: 1))
        XCTAssertFalse(NoticeRecovery.keepReadingSelection(consumed: false, pageMatches: false, reads: 1))
        XCTAssertTrue(NoticeRecovery.retryFailedNoticeOpen(attempts: 0))
        XCTAssertTrue(NoticeRecovery.retryFailedNoticeOpen(attempts: 1))
        XCTAssertFalse(NoticeRecovery.retryFailedNoticeOpen(attempts: 2))
    }

    func testDestinationTableKeepsHoldsAndOpensLegacyPaths() {
        let legacy = NoticeOpen.legacy(path: "/app/week")
        let notice = NoticeOpen.notice(id: self.noticeID)
        XCTAssertEqual(NoticeRecovery.decide(open: legacy, list: .unsupported, ready: .unsupported), .url("/app/week", limitation: nil))
        XCTAssertEqual(NoticeRecovery.decide(open: legacy, list: .supported, ready: .unsupported), .url("/app/week", limitation: nil))
        XCTAssertEqual(NoticeRecovery.decide(open: notice, list: .supported, ready: .unsupported), .withheld(.notYet))
        XCTAssertEqual(NoticeRecovery.decide(open: .historyList, list: .unsupported, ready: .supported), .withheld(.notYet))
        XCTAssertEqual(NoticeRecovery.decide(open: notice, list: .supported, ready: .supported), .url("/app/notifications/\(self.noticeID)", limitation: nil))
        XCTAssertEqual(NoticeRecovery.decide(open: legacy, list: .supported, ready: .supported), .url("/app/week", limitation: nil))
        XCTAssertEqual(NoticeRecovery.decide(open: .historyList, list: .supported, ready: .supported), .url("/app/notifications/", limitation: nil))
        XCTAssertEqual(NoticeRecovery.decide(open: notice, list: .supported, ready: .locked), .withheld(.locked))
        XCTAssertEqual(NoticeRecovery.decide(open: notice, list: .supported, ready: .denied), .withheld(.denied))
        XCTAssertEqual(NoticeRecovery.decide(open: legacy, list: .offline, ready: .supported), .withheld(.offline))
        XCTAssertEqual(NoticeRecovery.decide(open: legacy, list: .supported, ready: .offline), .withheld(.offline))
        XCTAssertEqual(NoticeRecovery.decideSettings(list: .supported, ready: .supported), .url("/app/notifications/", limitation: nil))
        XCTAssertEqual(NoticeRecovery.decideSettings(list: .supported, ready: .unsupported), .withheld(.notYet))
        XCTAssertEqual(NoticeRecovery.decideSettings(list: .offline, ready: .supported), .withheld(.offline))
        XCTAssertNil(NoticeRecovery.decideSettings(list: .supported, ready: .supported).limitation)
    }

    func testPairingChangeDropsThePendingSelection() {
        let pending = self.notice(open: .legacy(path: "/app/week"))
        XCTAssertNotNil(NoticeRecovery.notePairing(pending, generation: 7, paired: true))
        XCTAssertNil(NoticeRecovery.notePairing(pending, generation: 8, paired: true))
        XCTAssertNil(NoticeRecovery.notePairing(pending, generation: 7, paired: false))
        XCTAssertNil(NoticeRecovery.notePairing(pending, generation: nil, paired: true))
    }

    func testHostScriptAssignsTheBridgeAndClearsIdle() throws {
        let script = try XCTUnwrap(NoticeRecovery.script(for: HostState(visible: true, intent: self.intent, id: self.noticeID)))
        XCTAssertTrue(script.hasPrefix("window.__solstoneNoticeHost={v:1,visible:true,intent:\"\(self.intent)\",id:\"\(self.noticeID)\"}"))
        XCTAssertTrue(script.contains("window.dispatchEvent(new Event(\"solstone:notice-host\"))"))
        let parsed = NoticeRecovery.parseSelectionJSON("{\"v\":1,\"intent\":\"\(self.intent)\",\"id\":\"\(self.noticeID)\"}")
        XCTAssertEqual(parsed, NoticeSelection(v: 1, intent: self.intent, id: self.noticeID))
        XCTAssertNil(NoticeRecovery.parseSelectionJSON("null"))
        XCTAssertNil(NoticeRecovery.parseSelectionJSON("{}"))
        XCTAssertEqual(
            NoticeRecovery.parseSelectionJSON("{\"v\":1}"),
            NoticeSelection(v: 1, intent: nil, id: nil)
        )
    }

    @MainActor
    func testDeniedKeepsThePendingSelectionUntilALaterProbe() {
        let state = PendingNotificationRouteState()
        state.accept(
            NoticeIntake(fingerprint: "one", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 3,
            paired: true,
            intent: self.intent
        )
        state.noteProbe(intent: self.intent, list: .supported, ready: .denied)
        XCTAssertEqual(state.notice?.destination, .withheld(.denied))
        state.noteProbe(intent: self.intent, list: .supported, ready: .supported)
        XCTAssertEqual(state.notice?.destination, .url("/app/notifications/\(self.noticeID)", limitation: nil))
        let selection = NoticeSelection(v: 1, intent: self.intent, id: self.noticeID)
        XCTAssertFalse(state.consume(selection, sceneID: "phone", covered: false))
        state.reportShell(id: "phone", active: true, key: true)
        XCTAssertTrue(state.consume(selection, sceneID: "phone", covered: false))
        XCTAssertNil(state.notice)
        state.accept(
            NoticeIntake(fingerprint: "one", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 3,
            paired: true,
            intent: self.otherID
        )
        XCTAssertEqual(state.notice?.intent, self.otherID)
    }

    @MainActor
    func testPageFailureMarksAChosenUrlAndLeavesAHoldAlone() {
        let state = PendingNotificationRouteState()
        state.accept(
            NoticeIntake(fingerprint: "one", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 3,
            paired: true,
            intent: self.intent
        )
        state.noteProbe(intent: self.intent, list: .offline, ready: .offline)
        XCTAssertFalse(state.notePageFailed())
        XCTAssertEqual(state.notice?.shownLimitation, .offline)
        XCTAssertEqual(state.notice?.pageFailed, false)
        XCTAssertEqual(state.notice?.destination, .withheld(.offline))
        state.noteProbe(intent: self.intent, list: .supported, ready: .supported)
        XCTAssertTrue(state.notePageFailed())
        XCTAssertEqual(state.notice?.pageFailed, true)
        XCTAssertEqual(state.notice?.shownLimitation, .pageFailed)
        XCTAssertEqual(
            state.notice?.destination,
            .url("/app/notifications/\(self.noticeID)", limitation: nil)
        )
        XCTAssertTrue(state.notePageLoaded())
        XCTAssertEqual(state.notice?.pageFailed, false)
        XCTAssertNil(state.notice?.shownLimitation)
        XCTAssertFalse(state.notePageLoaded())
        state.accept(
            NoticeIntake(fingerprint: "two", open: .missing, heldEnvelope: nil),
            pairingGeneration: 3,
            paired: true,
            intent: self.otherID
        )
        state.noteProbe(intent: self.otherID, list: .supported, ready: .supported)
        XCTAssertTrue(state.notePageFailed())
        XCTAssertTrue(state.notePageLoaded())
        XCTAssertEqual(state.notice?.shownLimitation, .missingPath)
        XCTAssertEqual(state.notice?.pageFailed, false)
    }

    @MainActor
    func testUnpairedTapDoesNotStoreAPath() {
        let state = PendingNotificationRouteState()
        state.accept(
            NoticeIntake(fingerprint: "one", open: .legacy(path: "/app/week"), heldEnvelope: nil),
            pairingGeneration: 1,
            paired: false
        )
        XCTAssertNil(state.notice)
        XCTAssertEqual(state.surfaceLimitation, .offline)
    }

    @MainActor
    func testPublishedHostIsWhatPresentationReads() {
        let host = PublishedNoticeHost()
        host.write(HostState(visible: true, intent: self.intent, id: self.noticeID))
        XCTAssertEqual(NoticeRecovery.presentation(host: host.read(), incomingSealedID: self.noticeID), .quiet)
        host.write(HostState(visible: false, intent: self.intent, id: self.noticeID))
        XCTAssertEqual(NoticeRecovery.presentation(host: host.read(), incomingSealedID: self.noticeID), .banner)
    }

    private func notice(open: NoticeOpen) -> PendingNotice {
        PendingNotice(
            intent: self.intent,
            fingerprint: "fp",
            open: open,
            heldEnvelope: nil,
            destination: nil,
            shownLimitation: nil,
            pageFailed: false,
            pairingGeneration: 7
        )
    }

    private func probe(status: Int, body: String?) -> ProbeClass {
        NoticeRecovery.classifyProbe(ProbeSample(
            transportFailed: false,
            status: status,
            body: body?.data(using: .utf8)
        ))
    }
}

private extension Destination {
    var limitation: Limitation? {
        switch self {
        case .url(_, let limitation):
            limitation
        case .withheld(let limitation):
            limitation
        }
    }
}
