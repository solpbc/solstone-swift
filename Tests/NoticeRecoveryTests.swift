// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import os
import Security
import UIKit
import WebKit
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
        XCTAssertEqual(old, .today)
        let noPage = NoticeRecovery.decide(open: .missing, list: .supported, ready: .unsupported)
        XCTAssertEqual(noPage, .today)
        let offline = NoticeRecovery.decide(open: .missing, list: .offline, ready: .unsupported)
        XCTAssertEqual(offline, .withheld(.offline))
        XCTAssertEqual(
            NoticeRecovery.decide(open: .notice(id: self.noticeID), list: .unsupported, ready: .unsupported),
            .withheld(.notYet)
        )
        XCTAssertEqual(
            NoticeRecovery.decide(open: .historyList, list: .unsupported, ready: .unsupported),
            .withheld(.notYet)
        )
    }

    @MainActor
    func testPathlessSealedTapOnOlderJournalRoutesToTodayWithoutRecoverySheet() {
        let html404 = self.probe(status: 404, body: "<html><body>Not Found</body></html>")
        XCTAssertEqual(html404, .unsupported)

        let state = PendingNotificationRouteState()
        state.accept(
            NoticeIntake(fingerprint: "fp-legacy-test", open: .missing, heldEnvelope: nil, displayTitle: "solstone"),
            pairingGeneration: 7,
            paired: true,
            intent: self.intent
        )
        state.noteProbe(intent: self.intent, list: html404, ready: html404)

        XCTAssertNil(state.notice)
        XCTAssertNil(state.surfaceLimitation)
        XCTAssertEqual(state.route, .today)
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
            pairingGeneration: 4,
            pairingBound: true,
            pairingFingerprint: nil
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
        XCTAssertFalse(NoticeRecovery.selectionMatches(
            pending: pending,
            selection: NoticeSelection(v: 1, intent: self.intent, id: nil),
            claimant: true,
            covered: false
        ))
        let withoutAnItem: [NoticeOpen] = [.historyList, .legacy(path: "/app/week"), .missing]
        for open in withoutAnItem {
            XCTAssertFalse(NoticeRecovery.selectionMatches(
                pending: self.notice(open: open),
                selection: NoticeSelection(v: 1, intent: self.intent, id: nil),
                claimant: true,
                covered: false
            ))
        }
    }

    func testCoveredScenePublishesVisibleFalseAndKeepsTheBanner() throws {
        var pending = self.notice(open: .notice(id: self.noticeID))
        pending.destination = .url("/app/notifications/\(self.noticeID)", limitation: nil)
        let visible = NoticeRecovery.hostState(
            pending: pending, claimant: true, covered: false,
            shellPath: "/app/notifications/\(self.noticeID)"
        )
        XCTAssertEqual(visible, HostState(visible: true, intent: self.intent, id: self.noticeID))
        XCTAssertEqual(NoticeRecovery.presentation(host: visible, incomingSealedID: self.noticeID), .quiet)
        let covered = NoticeRecovery.hostState(
            pending: pending, claimant: true, covered: true,
            shellPath: "/app/notifications/\(self.noticeID)"
        )
        XCTAssertFalse(covered.visible)
        XCTAssertNil(covered.id)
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
        XCTAssertNotNil(NoticeRecovery.selectionReadTimeMilliseconds(1))
        XCTAssertFalse(NoticeRecovery.keepReadingSelection(consumed: true, pageMatches: true, reads: 1))
        XCTAssertFalse(NoticeRecovery.keepReadingSelection(consumed: false, pageMatches: false, reads: 1))
        let pastHorizon = NoticeRecovery.selectionReadHorizonMilliseconds / 1_000 + 20
        XCTAssertNil(NoticeRecovery.selectionReadTimeMilliseconds(pastHorizon))
        XCTAssertFalse(NoticeRecovery.keepReadingSelection(consumed: false, pageMatches: true, reads: pastHorizon))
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
        XCTAssertNil(state.notice)
        XCTAssertEqual(state.surfaceLimitation, .missingPath)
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
        XCTAssertEqual(state.surfaceLimitation, .unpaired)
    }

    @MainActor
    func testPublishedHostIsWhatPresentationReads() {
        let host = PublishedNoticeHost()
        host.write(HostState(visible: true, intent: self.intent, id: self.noticeID))
        XCTAssertEqual(NoticeRecovery.presentation(host: host.read(), incomingSealedID: self.noticeID), .quiet)
        host.write(HostState(visible: false, intent: self.intent, id: self.noticeID))
        XCTAssertEqual(NoticeRecovery.presentation(host: host.read(), incomingSealedID: self.noticeID), .banner)
    }

    func testInAppNavigationFromTodayStaysVisibleWhileTheShellPathStaysRoot() {
        let today = NoticeRecovery.hostState(
            pending: nil, claimant: true, covered: false, shellPath: "/"
        )
        XCTAssertEqual(today, HostState(visible: true, intent: nil, id: nil))
        let coveredToday = NoticeRecovery.hostState(
            pending: nil, claimant: true, covered: true, shellPath: "/"
        )
        XCTAssertEqual(coveredToday, .idle)
        var pending = self.notice(open: .notice(id: self.noticeID))
        pending.destination = .url("/app/notifications/\(self.noticeID)", limitation: nil)
        let stillAtRoot = NoticeRecovery.hostState(
            pending: pending, claimant: true, covered: false, shellPath: "/"
        )
        XCTAssertTrue(stillAtRoot.visible)
        XCTAssertNil(stillAtRoot.intent)
        XCTAssertNil(stillAtRoot.id)
        let onTheNotice = NoticeRecovery.hostState(
            pending: pending, claimant: true, covered: false,
            shellPath: "/app/notifications/\(self.noticeID)"
        )
        XCTAssertEqual(onTheNotice.id, self.noticeID)
        let left = NoticeRecovery.hostState(
            pending: pending, claimant: true, covered: false,
            shellPath: "/app/notifications/\(self.noticeID)", pageLeft: true
        )
        XCTAssertTrue(left.visible)
        XCTAssertNil(left.id)
        let seeded = try? NoticeRecovery.script(for: .idle)
        XCTAssertEqual(seeded?.contains("visible:false"), true)
        XCTAssertEqual(seeded?.contains("id:null"), true)
        XCTAssertEqual(seeded?.contains(self.noticeID), false)
    }

    func testListAndLegacyRetireWhenThePageLoadsAndAFailureDoesNot() {
        XCTAssertTrue(NoticeRecovery.retiresOnNavigation(.historyList))
        XCTAssertTrue(NoticeRecovery.retiresOnNavigation(.legacy(path: "/app/week")))
        XCTAssertTrue(NoticeRecovery.retiresOnNavigation(.missing))
        XCTAssertFalse(NoticeRecovery.retiresOnNavigation(.notice(id: self.noticeID)))
    }

    @MainActor
    func testALockedLaunchHoldsTheTapUntilUnlockAndANewPairingDropsIt() {
        let state = PendingNotificationRouteState()
        state.accept(
            NoticeIntake(fingerprint: "one", open: nil, heldEnvelope: "sealed"),
            pairingGeneration: 4,
            paired: false,
            protectedAvailable: false,
            intent: self.intent
        )
        XCTAssertEqual(state.notice?.heldEnvelope, "sealed")
        XCTAssertEqual(state.notice?.pairingBound, false)
        XCTAssertNil(state.surfaceLimitation)
        state.notePairing(generation: 4, paired: false)
        XCTAssertEqual(state.notice?.heldEnvelope, "sealed")
        state.resolveUnlock(gate: .protectedUnavailable)
        XCTAssertEqual(state.notice?.pairingBound, false)
        state.resolveUnlock(
            gate: .paired(generation: 4, fingerprint: "pair-a"),
            read: { _ in .opened(.notice(id: self.noticeID)) }
        )
        XCTAssertEqual(state.notice?.open, .notice(id: self.noticeID))
        XCTAssertEqual(state.notice?.pairingFingerprint, "pair-a")
        XCTAssertNil(state.notice?.heldEnvelope)
        state.resolveUnlock(gate: .paired(generation: 5, fingerprint: "pair-b"))
        XCTAssertNil(state.notice)
        XCTAssertEqual(
            NoticeRecovery.classifyPairing(
                snapshotPaired: false, generation: 0, fingerprint: nil, protectedAvailable: false
            ),
            .protectedUnavailable
        )
        XCTAssertEqual(
            NoticeRecovery.classifyPairing(
                snapshotPaired: false, generation: 0, fingerprint: nil, protectedAvailable: true
            ),
            .unpaired
        )
    }

    func testAFailedPairingReadIsNotAnUnpair() {
        XCTAssertEqual(
            NoticeRecovery.classifyRefresh(
                protectedAvailable: false,
                snapshotPaired: false,
                generation: 0,
                fingerprint: nil,
                reload: .notNeeded
            ),
            .protectedUnavailable
        )
        XCTAssertEqual(
            NoticeRecovery.classifyRefresh(
                protectedAvailable: true,
                snapshotPaired: false,
                generation: 0,
                fingerprint: nil,
                reload: .unavailable
            ),
            .protectedUnavailable
        )
        XCTAssertEqual(
            NoticeRecovery.classifyRefresh(
                protectedAvailable: true,
                snapshotPaired: false,
                generation: 0,
                fingerprint: nil,
                reload: .absent
            ),
            .unpaired
        )
        XCTAssertEqual(
            NoticeRecovery.classifyRefresh(
                protectedAvailable: true,
                snapshotPaired: true,
                generation: 4,
                fingerprint: "pair-a",
                reload: .absent
            ),
            .paired(generation: 4, fingerprint: "pair-a")
        )
        XCTAssertEqual(
            NoticeRecovery.classifyRefresh(
                protectedAvailable: false,
                snapshotPaired: true,
                generation: 4,
                fingerprint: "pair-a",
                reload: .absent
            ),
            .paired(generation: 4, fingerprint: "pair-a")
        )
    }

    @MainActor
    func testATransientKeychainFailureOnActivationKeepsTheHeldTap() throws {
        let (store, _) = NoticeSelectionStore.memory()
        let state = PendingNotificationRouteState(selectionStore: store)
        state.accept(
            NoticeIntake(fingerprint: "one", open: nil, heldEnvelope: "sealed"),
            pairingGeneration: 0,
            paired: false,
            protectedAvailable: false,
            intent: self.intent
        )
        let failed = NoticeRecovery.classifyRefresh(
            protectedAvailable: true,
            snapshotPaired: false,
            generation: 0,
            fingerprint: nil,
            reload: .unavailable
        )
        XCTAssertEqual(failed, .protectedUnavailable)
        state.resolveUnlock(gate: failed)
        XCTAssertEqual(state.notice?.heldEnvelope, "sealed")
        XCTAssertNil(state.surfaceLimitation)
        XCTAssertNil(try store.load())
        let ready = NoticeRecovery.classifyRefresh(
            protectedAvailable: true,
            snapshotPaired: false,
            generation: 0,
            fingerprint: nil,
            reload: .present(generation: 4, fingerprint: "pair-a")
        )
        state.resolveUnlock(
            gate: ready,
            read: { _ in .opened(.notice(id: self.noticeID)) }
        )
        XCTAssertEqual(state.notice?.open, .notice(id: self.noticeID))
        XCTAssertEqual(state.notice?.pairingFingerprint, "pair-a")
        XCTAssertEqual(try store.load()?.id, self.noticeID)
        state.noteProbe(intent: self.intent, list: .supported, ready: .supported)
        state.reportShell(id: "phone", active: true, key: true)
        let shown = NoticeRecovery.hostState(
            pending: state.notice, claimant: true, covered: false,
            shellPath: "/app/notifications/\(self.noticeID)"
        )
        XCTAssertEqual(shown, HostState(visible: true, intent: self.intent, id: self.noticeID))
        XCTAssertTrue(state.consume(
            NoticeSelection(v: 1, intent: self.intent, id: self.noticeID),
            sceneID: "phone",
            covered: false
        ))
        XCTAssertNil(state.notice)
        XCTAssertNil(try store.load())
    }

    @MainActor
    func testALoadedListRetiresAndAFailedListStaysForRetry() {
        let state = PendingNotificationRouteState()
        state.storeSettingsOpen(pairingGeneration: 3, intent: self.intent)
        state.noteProbe(intent: self.intent, list: .supported, ready: .supported)
        XCTAssertTrue(state.notePageFailed())
        XCTAssertNotNil(state.notice)
        XCTAssertTrue(state.notePageLoaded())
        XCTAssertNil(state.notice)
        state.accept(
            NoticeIntake(fingerprint: "week", open: .legacy(path: "/app/week"), heldEnvelope: nil),
            pairingGeneration: 3,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.otherID
        )
        state.noteProbe(intent: self.otherID, list: .supported, ready: .supported)
        XCTAssertTrue(state.notePageLoaded())
        XCTAssertNil(state.notice)
        let manual = NoticeRecovery.hostState(
            pending: nil, claimant: true, covered: false, shellPath: "/app/notifications/"
        )
        XCTAssertTrue(manual.visible)
        XCTAssertNil(manual.intent)
        XCTAssertNil(manual.id)
        state.accept(
            NoticeIntake(fingerprint: "miss", open: .missing, heldEnvelope: nil),
            pairingGeneration: 3,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.intent
        )
        state.noteProbe(intent: self.intent, list: .supported, ready: .supported)
        state.reportShell(id: "phone", active: true, key: true)
        XCTAssertFalse(state.consume(
            NoticeSelection(v: 1, intent: self.intent, id: nil),
            sceneID: "phone",
            covered: false
        ))
        XCTAssertNotNil(state.notice)
        XCTAssertTrue(state.notePageLoaded())
        XCTAssertNil(state.notice)
        XCTAssertEqual(state.surfaceLimitation, .missingPath)
    }

    func testRestoreKeepsOnlyTheVerifiedNoticeForTheSamePairing() throws {
        let stored = StoredNoticeSelection(id: self.noticeID, intent: self.intent, pairing: "pair-a")
        let restored = NoticeRecovery.restore(stored, pairing: "pair-a", generation: 2)
        XCTAssertEqual(restored?.open, .notice(id: self.noticeID))
        XCTAssertEqual(restored?.pairingFingerprint, "pair-a")
        XCTAssertNil(NoticeRecovery.restore(stored, pairing: "pair-b", generation: 2))
        XCTAssertNil(NoticeRecovery.persistable(self.notice(open: .legacy(path: "/app/week"))))
        var verified = self.notice(open: .notice(id: self.noticeID))
        verified.pairingFingerprint = "pair-a"
        XCTAssertEqual(NoticeRecovery.persistable(verified)?.id, self.noticeID)
        var held = verified
        held.open = nil
        held.heldEnvelope = "sealed"
        held.pairingBound = false
        XCTAssertNil(NoticeRecovery.persistable(held))
        let data = try XCTUnwrap(NoticeRecovery.encodeSelection(stored))
        XCTAssertEqual(NoticeRecovery.decodeSelection(data), stored)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["path"] = "/app/secret"
        let bad = try JSONSerialization.data(withJSONObject: object)
        XCTAssertNil(NoticeRecovery.decodeSelection(bad))
    }

    @MainActor
    func testSelectionStoreRoundTripDropsARePairAndSurvivesALock() throws {
        let (store, _) = NoticeSelectionStore.memory()
        let state = PendingNotificationRouteState(selectionStore: store)
        state.accept(
            NoticeIntake(fingerprint: "one", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 2,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.intent
        )
        XCTAssertEqual(try store.load()?.id, self.noticeID)
        state.resolveUnlock(gate: .paired(generation: 2, fingerprint: "pair-b"))
        XCTAssertNil(state.notice)
        XCTAssertNil(try store.load())
        let again = PendingNotificationRouteState(selectionStore: store)
        again.accept(
            NoticeIntake(fingerprint: "two", open: .notice(id: self.otherID), heldEnvelope: nil),
            pairingGeneration: 2,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.intent
        )
        let relaunch = PendingNotificationRouteState(selectionStore: store)
        relaunch.resolveUnlock(gate: .paired(generation: 9, fingerprint: "pair-a"))
        XCTAssertEqual(relaunch.notice?.open, .notice(id: self.otherID))
        XCTAssertEqual(relaunch.notice?.intent, self.intent)
        let selection = NoticeSelection(v: 1, intent: self.intent, id: self.otherID)
        relaunch.reportShell(id: "phone", active: true, key: true)
        XCTAssertTrue(relaunch.consume(selection, sceneID: "phone", covered: false))
        XCTAssertNil(try store.load())
    }

    func testALockedSaveLeavesTheVerifiedNotice() throws {
        let held = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let locked = OSAllocatedUnfairLock(initialState: false)
        let seam = PushKeyStore.SecItemSeam(
            copy: { _ in
                let current = held.withLock { $0 }
                if let current { return (errSecSuccess, current) }
                return (errSecItemNotFound, nil)
            },
            add: { query in
                let data = query[kSecValueData as String] as? Data
                return held.withLock { current in
                    if current != nil { return errSecDuplicateItem }
                    current = data
                    return errSecSuccess
                }
            },
            delete: { _ in
                held.withLock { current in
                    current = nil
                    return errSecSuccess
                }
            },
            update: { _, attributes in
                if locked.withLock({ $0 }) { return errSecInteractionNotAllowed }
                let data = attributes[kSecValueData as String] as? Data
                return held.withLock { current in
                    guard current != nil else { return errSecItemNotFound }
                    guard let data else { return errSecParam }
                    current = data
                    return errSecSuccess
                }
            }
        )
        let durable = NoticeSelectionStore(seam: seam, prefix: "7QCG8V4M6H.")
        let first = StoredNoticeSelection(id: self.noticeID, intent: self.intent, pairing: "pair-a")
        try durable.save(first)
        locked.withLock { $0 = true }
        XCTAssertThrowsError(try durable.save(
            StoredNoticeSelection(id: self.otherID, intent: self.intent, pairing: "pair-a")
        )) { error in
            XCTAssertEqual(error as? NoticeSelectionStoreError, .interactionNotAllowed)
        }
        XCTAssertEqual(try durable.load()?.id, self.noticeID)
    }

    @MainActor
    func testALockedMissingSnapshotKeepsTheTapAndRelaunchRestoresOnlyTheVerifiedSelection() throws {
        let (store, _) = NoticeSelectionStore.memory()
        let first = PendingNotificationRouteState(selectionStore: store)
        first.accept(
            NoticeIntake(fingerprint: "one", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 2,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.intent
        )
        let lockedLaunch = PendingNotificationRouteState(selectionStore: store)
        let lockedGate = NoticeRecovery.classifyRefresh(
            protectedAvailable: false,
            snapshotPaired: false,
            generation: 0,
            fingerprint: nil,
            reload: .notNeeded
        )
        XCTAssertEqual(lockedGate, .protectedUnavailable)
        lockedLaunch.resolveUnlock(gate: lockedGate)
        XCTAssertNil(lockedLaunch.notice)
        XCTAssertEqual(try store.load()?.id, self.noticeID)
        lockedLaunch.accept(
            NoticeIntake(fingerprint: "two", open: nil, heldEnvelope: "sealed"),
            pairingGeneration: 0,
            paired: false,
            protectedAvailable: false,
            intent: self.otherID
        )
        XCTAssertEqual(lockedLaunch.notice?.heldEnvelope, "sealed")
        XCTAssertEqual(lockedLaunch.notice?.pairingBound, false)
        XCTAssertNil(lockedLaunch.surfaceLimitation)
        XCTAssertEqual(try store.load()?.id, self.noticeID)
        lockedLaunch.resolveUnlock(
            gate: .paired(generation: 4, fingerprint: "pair-a"),
            read: { _ in .opened(.notice(id: self.otherID)) }
        )
        XCTAssertEqual(lockedLaunch.notice?.open, .notice(id: self.otherID))
        XCTAssertEqual(try store.load()?.id, self.otherID)
        XCTAssertEqual(try store.load()?.intent, self.otherID)
        let beforeSelection = PendingNotificationRouteState(selectionStore: store)
        beforeSelection.resolveUnlock(gate: .paired(generation: 9, fingerprint: "pair-a"))
        XCTAssertEqual(beforeSelection.notice?.open, .notice(id: self.otherID))
        XCTAssertEqual(beforeSelection.notice?.intent, self.otherID)
        beforeSelection.reportShell(id: "phone", active: true, key: true)
        XCTAssertTrue(beforeSelection.consume(
            NoticeSelection(v: 1, intent: self.otherID, id: self.otherID),
            sceneID: "phone",
            covered: false
        ))
        let afterSelection = PendingNotificationRouteState(selectionStore: store)
        afterSelection.resolveUnlock(gate: .paired(generation: 9, fingerprint: "pair-a"))
        XCTAssertNil(afterSelection.notice)
        XCTAssertNil(try store.load())
        let replaced = PendingNotificationRouteState(selectionStore: store)
        replaced.accept(
            NoticeIntake(fingerprint: "three", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 4,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.intent
        )
        let rePaired = PendingNotificationRouteState(selectionStore: store)
        rePaired.resolveUnlock(gate: .paired(generation: 5, fingerprint: "pair-b"))
        XCTAssertNil(rePaired.notice)
        XCTAssertNil(try store.load())
    }

    func testHistoryLeadSplitsUnpairedOfflineAndAMissingCount() {
        XCTAssertEqual(
            NoticeRecovery.historyLead(pairingKnown: false, paired: false, reachable: false, probed: nil, unread: nil),
            .unknown
        )
        XCTAssertEqual(
            NoticeRecovery.historyLead(pairingKnown: true, paired: false, reachable: false, probed: nil, unread: nil),
            .unpaired
        )
        XCTAssertEqual(
            NoticeRecovery.historyLead(pairingKnown: true, paired: true, reachable: false, probed: nil, unread: 0),
            .offline
        )
        XCTAssertEqual(
            NoticeRecovery.historyLead(
                pairingKnown: true, paired: true, reachable: true,
                probed: .url("/app/notifications/", limitation: nil), unread: nil
            ),
            .ready(unread: nil)
        )
        XCTAssertEqual(
            NoticeRecovery.historyLead(
                pairingKnown: true, paired: true, reachable: true,
                probed: .url("/app/notifications/", limitation: nil), unread: 0
            ),
            .ready(unread: 0)
        )
        XCTAssertEqual(
            NoticeRecovery.historyLead(
                pairingKnown: true, paired: true, reachable: true,
                probed: .withheld(.notYet), unread: 4
            ),
            .older
        )
        XCTAssertEqual(
            NoticeRecovery.historyLead(
                pairingKnown: true, paired: true, reachable: true,
                probed: .withheld(.missingPath), unread: nil
            ),
            .ready(unread: nil)
        )
    }

    func testSettingsOffersOpenOnlyWhenTheJournalIsReady() {
        func door(
            pairingKnown: Bool = true,
            paired: Bool = true,
            reachable: Bool = true,
            list: ProbeClass? = nil,
            ready: ProbeClass? = nil
        ) -> (HistoryLead, HistoryControl) {
            let probed: Destination? = {
                guard let list, let ready else { return nil }
                return NoticeRecovery.decideSettings(list: list, ready: ready)
            }()
            let lead = NoticeRecovery.historyLead(
                pairingKnown: pairingKnown,
                paired: paired,
                reachable: reachable,
                probed: probed,
                unread: nil
            )
            return (lead, NoticeRecovery.historyControl(lead))
        }

        let unknown = door(pairingKnown: false, paired: false, reachable: false)
        XCTAssertEqual(unknown.0, .unknown)
        XCTAssertEqual(unknown.1, .none)

        let unpaired = door(paired: false, reachable: true)
        XCTAssertEqual(unpaired.0, .unpaired)
        XCTAssertEqual(unpaired.1, .pair)

        let noPort = door(reachable: false)
        XCTAssertEqual(noPort.0, .offline)
        XCTAssertEqual(noPort.1, .connection)

        let locked = door(list: .locked, ready: .supported)
        XCTAssertEqual(locked.0, .locked)
        XCTAssertEqual(locked.1, .none)
        XCTAssertEqual(door(list: .supported, ready: .locked).1, .none)

        let denied = door(list: .denied, ready: .supported)
        XCTAssertEqual(denied.0, .denied)
        XCTAssertEqual(denied.1, .none)

        let older = door(list: .supported, ready: .unsupported)
        XCTAssertEqual(older.0, .older)
        XCTAssertEqual(older.1, .none)

        let offline = door(list: .offline, ready: .supported)
        XCTAssertEqual(offline.0, .offline)
        XCTAssertEqual(offline.1, .connection)

        let ready = door(list: .supported, ready: .supported)
        XCTAssertEqual(ready.0, .ready(unread: nil))
        XCTAssertEqual(ready.1, .open)

        let closed: [HistoryLead] = [.unknown, .unpaired, .offline, .older, .locked, .denied]
        for lead in closed {
            XCTAssertNotEqual(NoticeRecovery.historyControl(lead), .open)
        }
        XCTAssertEqual(NoticeRecovery.historyControl(.ready(unread: 3)), .open)
    }

    func testALaterTapPresentsAgainAfterTheJournalCloses() {
        let key = "intent-1|/app/notifications/\(self.noticeID)"
        XCTAssertTrue(NoticeRecovery.shouldPresentNotice(
            key: key, appliedKey: nil, appliedSerial: -1, serial: 1,
            journalShowing: false, limitation: nil, pageFailed: false, failedAttempts: 0
        ))
        XCTAssertFalse(NoticeRecovery.shouldPresentNotice(
            key: key, appliedKey: key, appliedSerial: 1, serial: 1,
            journalShowing: false, limitation: nil, pageFailed: false, failedAttempts: 0
        ))
        XCTAssertFalse(NoticeRecovery.shouldPresentNotice(
            key: key, appliedKey: key, appliedSerial: 1, serial: 2,
            journalShowing: true, limitation: nil, pageFailed: false, failedAttempts: 0
        ))
        XCTAssertTrue(NoticeRecovery.shouldPresentNotice(
            key: key, appliedKey: key, appliedSerial: 1, serial: 2,
            journalShowing: false, limitation: nil, pageFailed: false, failedAttempts: 0
        ))
        XCTAssertFalse(NoticeRecovery.shouldPresentNotice(
            key: key, appliedKey: nil, appliedSerial: -1, serial: 1,
            journalShowing: false, limitation: .missingPath, pageFailed: false, failedAttempts: 0
        ))
        XCTAssertTrue(NoticeRecovery.shouldPresentNotice(
            key: key, appliedKey: key, appliedSerial: 1, serial: 1,
            journalShowing: true, limitation: nil, pageFailed: true, failedAttempts: 0
        ))
        XCTAssertFalse(NoticeRecovery.shouldPresentNotice(
            key: key, appliedKey: key, appliedSerial: 1, serial: 1,
            journalShowing: false, limitation: nil, pageFailed: true, failedAttempts: 2
        ))
    }

    func testRecoveryActionsKeepAWayBackAndDoNotUseADeadEnd() {
        XCTAssertEqual(NoticeRecovery.recoveryActions(.offline), [.retry, .connection])
        XCTAssertEqual(NoticeRecovery.recoveryActions(.locked), [.retry])
        XCTAssertEqual(NoticeRecovery.recoveryActions(.unpaired), [.pair])
        XCTAssertEqual(NoticeRecovery.recoveryActions(.notYet), [])
        XCTAssertEqual(NoticeRecovery.recoveryActions(.denied), [])
        XCTAssertEqual(NoticeRecovery.recoveryActions(.missingPath), [.history])
        XCTAssertEqual(NoticeRecovery.recoveryActions(.pageFailed), [.retry])
        XCTAssertFalse(NoticeRecovery.recoveryActions(.locked).contains(.history))
        XCTAssertFalse(NoticeRecovery.recoveryActions(.offline).contains(.history))
    }

    func testDisplayTitleDropsUnsafeAlertText() {
        XCTAssertEqual(NoticeRecovery.displayTitle("  your week is ready  "), "your week is ready")
        XCTAssertNil(NoticeRecovery.displayTitle("   "))
        XCTAssertNil(NoticeRecovery.displayTitle(String(repeating: "a", count: 81)))
        XCTAssertNil(NoticeRecovery.displayTitle("say \"hello\""))
        XCTAssertNil(NoticeRecovery.displayTitle("a\\b"))
        XCTAssertNil(NoticeRecovery.displayTitle("line\nbreak"))
    }

    func testUnreadTotalIsTheServerCountOnly() {
        let body = #"{"protocol_version":1,"unread_total":3}"#.data(using: .utf8)
        XCTAssertEqual(NoticeRecovery.unreadTotal(in: body), 3)
        XCTAssertEqual(NoticeRecovery.unreadTotal(in: #"{"protocol_version":1,"unread_total":0}"#.data(using: .utf8)), 0)
        XCTAssertNil(NoticeRecovery.unreadTotal(in: #"{"protocol_version":1}"#.data(using: .utf8)))
        XCTAssertNil(NoticeRecovery.unreadTotal(in: #"{"protocol_version":2,"unread_total":3}"#.data(using: .utf8)))
        XCTAssertNil(NoticeRecovery.unreadTotal(in: #"{"protocol_version":1,"unread_total":-1}"#.data(using: .utf8)))
    }

    @MainActor
    func testRetryOpenBumpsTheProbeAndKeepsTheNotice() {
        let state = PendingNotificationRouteState()
        state.accept(
            NoticeIntake(fingerprint: "one", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 3,
            paired: true,
            intent: self.intent
        )
        state.noteProbe(intent: self.intent, list: .offline, ready: .offline)
        XCTAssertEqual(state.notice?.destination, .withheld(.offline))
        let epoch = state.probeEpoch
        state.retryOpen()
        XCTAssertEqual(state.probeEpoch, epoch &+ 1)
        XCTAssertNil(state.notice?.destination)
        XCTAssertNil(state.notice?.shownLimitation)
        XCTAssertEqual(state.notice?.noticeID, self.noticeID)
    }

    @MainActor
    func testASecondTapKeepsTheIntentAndAsksToPresentAgain() {
        let state = PendingNotificationRouteState()
        let intake = NoticeIntake(fingerprint: "one", open: .notice(id: self.noticeID), heldEnvelope: nil)
        state.accept(intake, pairingGeneration: 3, paired: true, intent: self.intent)
        let firstSerial = state.presentSerial
        let intent = state.notice?.intent
        state.accept(intake, pairingGeneration: 3, paired: true, intent: self.otherID)
        XCTAssertEqual(state.notice?.intent, intent)
        XCTAssertGreaterThan(state.presentSerial, firstSerial)
        state.noteProbe(intent: intent ?? "", list: .locked, ready: .supported)
        XCTAssertEqual(state.notice?.shownLimitation, .locked)
        let epoch = state.probeEpoch
        let serial = state.presentSerial
        state.recheckHeldOpen()
        XCTAssertNil(state.notice?.destination)
        XCTAssertEqual(state.notice?.shownLimitation, .locked)
        XCTAssertEqual(state.probeEpoch, epoch &+ 1)
        XCTAssertEqual(state.presentSerial, serial)
        state.noteProbe(intent: intent ?? "", list: .supported, ready: .supported)
        let openedEpoch = state.probeEpoch
        state.recheckHeldOpen()
        XCTAssertEqual(state.probeEpoch, openedEpoch)
        XCTAssertEqual(state.notice?.destinationPath, "/app/notifications/\(self.noticeID)")
    }

    @MainActor
    func testLiveAcceptOpensTheStoredIdForThisPairing() {
        let state = PendingNotificationRouteState()
        state.accept(
            NoticeIntake(fingerprint: "local.1", open: .notice(id: self.noticeID), heldEnvelope: nil, displayTitle: "your week is ready"),
            pairingGeneration: 4,
            fingerprint: "pair-a"
        )
        XCTAssertEqual(state.notice?.noticeID, self.noticeID)
        XCTAssertEqual(state.notice?.pairingFingerprint, "pair-a")
        XCTAssertEqual(state.notice?.displayTitle, "your week is ready")
        XCTAssertEqual(
            NoticeRecovery.persistable(state.notice),
            StoredNoticeSelection(id: self.noticeID, intent: state.notice?.intent ?? "", pairing: "pair-a")
        )
    }

    @MainActor
    func testPairingAgainClearsTheUnpairedRecoveryWithoutDeletingAStoredId() {
        let state = PendingNotificationRouteState()
        state.accept(
            NoticeIntake(fingerprint: "one", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 1,
            paired: false
        )
        XCTAssertEqual(state.surfaceLimitation, .unpaired)
        XCTAssertNil(state.notice)
        state.notePairing(generation: 2, paired: true)
        XCTAssertNil(state.surfaceLimitation)
        XCTAssertNil(state.notice)
    }

    @MainActor
    func testALateWeeklySelectionIsReadBeforeBackAndDoesNotReplay() throws {
        let (store, _) = NoticeSelectionStore.memory()
        let state = PendingNotificationRouteState(selectionStore: store)
        state.accept(
            NoticeIntake(fingerprint: "week", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 4,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.intent
        )
        state.reportShell(id: "phone", active: true, key: true)
        state.noteProbe(intent: self.intent, list: .supported, ready: .supported)
        XCTAssertNotNil(try store.load())
        let page = "/app/notifications/\(self.noticeID)"
        XCTAssertTrue(NoticeRecovery.watchesSelection(NoticeRecovery.hostState(
            pending: state.notice, claimant: true, covered: false, shellPath: page
        )))
        XCTAssertFalse(NoticeRecovery.watchesSelection(NoticeRecovery.hostState(
            pending: state.notice, claimant: true, covered: true, shellPath: page
        )))
        let appeared = 4_000
        let back = 10_000
        var consumedAt: Int?
        var index = 0
        var clock = 0
        while let time = NoticeRecovery.selectionReadTimeMilliseconds(index) {
            if index > 0 {
                let delay = try XCTUnwrap(NoticeRecovery.selectionReadDelayMilliseconds(afterCompleted: index))
                clock += delay
                XCTAssertEqual(clock, time)
            }
            if time >= appeared && time < back {
                XCTAssertTrue(NoticeRecovery.watchesSelection(HostState(visible: true, intent: self.intent, id: self.noticeID)))
                XCTAssertTrue(state.consume(
                    NoticeSelection(v: 1, intent: self.intent, id: self.noticeID),
                    sceneID: "phone",
                    covered: false
                ))
                consumedAt = time
                break
            }
            index += 1
        }
        let seen = try XCTUnwrap(consumedAt)
        XCTAssertGreaterThanOrEqual(seen, appeared)
        XCTAssertLessThan(seen, back)
        XCTAssertNil(state.notice)
        XCTAssertNil(try store.load())
        var last = 0
        var cursor = 0
        while let time = NoticeRecovery.selectionReadTimeMilliseconds(cursor) {
            last = time
            cursor += 1
        }
        XCTAssertGreaterThanOrEqual(last, 30_000)
        XCTAssertLessThanOrEqual(last, 45_000)
        let restarted = PendingNotificationRouteState(selectionStore: store)
        restarted.resolveUnlock(gate: .paired(generation: 4, fingerprint: "pair-a"))
        XCTAssertNil(restarted.notice)
        XCTAssertNil(try store.load())
        XCTAssertFalse(NoticeRecovery.watchesSelection(.idle))
    }

    func testReloadPairingIsTheSameDecisionForANilAndAThrow() throws {
        XCTAssertEqual(
            try NoticeRecovery.reloadPairing(protected: false, snapshotPaired: false, read: { nil }),
            .notNeeded
        )
        XCTAssertEqual(
            try NoticeRecovery.reloadPairing(protected: true, snapshotPaired: true, read: { nil }),
            .notNeeded
        )
        XCTAssertEqual(
            try NoticeRecovery.reloadPairing(protected: true, snapshotPaired: false, read: { nil }),
            .absent
        )
        XCTAssertEqual(
            try NoticeRecovery.reloadPairing(protected: true, snapshotPaired: false, read: { (generation: 3, fingerprint: "pair-a") }),
            .present(generation: 3, fingerprint: "pair-a")
        )
        struct FailedRead: Error {}
        XCTAssertThrowsError(try NoticeRecovery.reloadPairing(protected: true, snapshotPaired: false) {
            throw FailedRead()
        })
    }

    @MainActor
    func testARetainedLocalTapIsNotSentToToday() {
        let routed = OSAllocatedUnfairLock(initialState: false)
        let router = NotificationTapRouter(
            onRoute: { _ in routed.withLock { $0 = true } },
            onNotice: { _ in routed.withLock { $0 = true } },
            retainColdTap: { _, _ in true }
        )
        router.intake(
            identifier: "solstone.notice.\(self.noticeID)",
            action: "default",
            deliveredAt: 1,
            categoryId: "",
            userInfo: ["solstone.open": "/app/today", "id": self.noticeID],
            title: "your week is ready"
        )
        XCTAssertFalse(routed.withLock { $0 })
    }

    func testBooleanValuesAreRejectedByRecoveryJSONParsers() {
        XCTAssertNil(NoticeRecovery.parseSelectionJSON(#"{"v":true,"intent":"\#(self.intent)","id":"\#(self.noticeID)"}"#))
        XCTAssertNil(NoticeRecovery.parseSelectionJSON(#"{"v":false,"intent":"\#(self.intent)","id":"\#(self.noticeID)"}"#))
        XCTAssertEqual(
            NoticeRecovery.parseSelectionJSON(#"{"v":1,"intent":"\#(self.intent)","id":"\#(self.noticeID)"}"#),
            NoticeSelection(v: 1, intent: self.intent, id: self.noticeID)
        )
        XCTAssertEqual(self.probe(status: 200, body: #"{"protocol_version":true}"#), .unsupported)
        XCTAssertEqual(self.probe(status: 200, body: #"{"protocol_version":1}"#), .supported)
        XCTAssertNil(NoticeRecovery.unreadTotal(in: Data(#"{"protocol_version":true,"unread_total":3}"#.utf8)))
        XCTAssertNil(NoticeRecovery.unreadTotal(in: Data(#"{"protocol_version":1,"unread_total":true}"#.utf8)))
        XCTAssertNil(NoticeRecovery.unreadTotal(in: Data(#"{"protocol_version":1,"unread_total":false}"#.utf8)))
        XCTAssertEqual(NoticeRecovery.unreadTotal(in: Data(#"{"protocol_version":1,"unread_total":0}"#.utf8)), 0)
        XCTAssertEqual(NoticeRecovery.unreadTotal(in: Data(#"{"protocol_version":1,"unread_total":1}"#.utf8)), 1)
    }

    func testPairedTestControlRequiresRegisteredReadyJournal() {
        XCTAssertTrue(NoticeRecovery.canOfferPairedTest(
            ownerEnabled: true,
            permissionDenied: false,
            paired: true,
            registered: true,
            historyLead: .ready(unread: 0)
        ))
        XCTAssertFalse(NoticeRecovery.canOfferPairedTest(
            ownerEnabled: true,
            permissionDenied: false,
            paired: true,
            registered: false,
            historyLead: .ready(unread: 0)
        ))
        for lead: HistoryLead in [.unknown, .unpaired, .offline, .older, .locked, .denied] {
            XCTAssertFalse(NoticeRecovery.canOfferPairedTest(
                ownerEnabled: true,
                permissionDenied: false,
                paired: true,
                registered: true,
                historyLead: lead
            ))
        }
        XCTAssertFalse(NoticeRecovery.canOfferPairedTest(
            ownerEnabled: false,
            permissionDenied: false,
            paired: true,
            registered: true,
            historyLead: .ready(unread: 2)
        ))
        XCTAssertFalse(NoticeRecovery.canOfferPairedTest(
            ownerEnabled: true,
            permissionDenied: true,
            paired: true,
            registered: true,
            historyLead: .ready(unread: 2)
        ))
        XCTAssertFalse(NoticeRecovery.canOfferPairedTest(
            ownerEnabled: true,
            permissionDenied: false,
            paired: false,
            registered: true,
            historyLead: .ready(unread: 2)
        ))
    }

    func testTestModeOffersLegacyBroadcastOnlyForConfirmedNoAPI() {
        struct Case {
            var owner: Bool = true
            var denied: Bool = false
            var paired: Bool = true
            var registered: Bool = true
            var lead: HistoryLead
            var list: ProbeClass?
            var ready: ProbeClass?
            var status: Int?
            var expected: NoticeTestMode
            var line: UInt = #line
        }
        let cases: [Case] = [
            // Ready journal uses paired /api/notifications/test.
            Case(lead: .ready(unread: 0), list: .supported, ready: .supported, status: 200, expected: .paired),
            // Explicit list HTTP 404 or 501 with no hold confirms no notifications API.
            Case(lead: .older, list: .unsupported, ready: .unsupported, status: 404, expected: .legacyBroadcast),
            Case(lead: .older, list: .unsupported, ready: .unsupported, status: 501, expected: .legacyBroadcast),
            // Malformed 200 maps to .unsupported but must NEVER fall back to legacy broadcast.
            Case(lead: .older, list: .unsupported, ready: .unsupported, status: 200, expected: .none),
            // API-only journal (list supported, ready.json absent) must NOT use legacy broadcast.
            Case(lead: .older, list: .supported, ready: .unsupported, status: 200, expected: .none),
            // Missing/uncertain probe or ready hold -> none.
            Case(lead: .older, list: nil, ready: nil, status: nil, expected: .none),
            Case(lead: .older, list: .unsupported, ready: .offline, status: 404, expected: .none),
            Case(lead: .older, list: .unsupported, ready: .locked, status: 404, expected: .none),
            // Non-ready, non-older leads never offer legacy broadcast.
            Case(lead: .unknown, list: .unsupported, ready: .unsupported, status: 404, expected: .none),
            Case(paired: false, lead: .unpaired, list: .unsupported, ready: .unsupported, status: 404, expected: .none),
            Case(lead: .offline, list: .unsupported, ready: .unsupported, status: 404, expected: .none),
            Case(lead: .locked, list: .unsupported, ready: .unsupported, status: 404, expected: .none),
            Case(lead: .denied, list: .unsupported, ready: .unsupported, status: 404, expected: .none),
            // Disabled, permission-denied, unpaired, or unregistered never offer legacy broadcast.
            Case(owner: false, lead: .older, list: .unsupported, ready: .unsupported, status: 404, expected: .none),
            Case(denied: true, lead: .older, list: .unsupported, ready: .unsupported, status: 404, expected: .none),
            Case(registered: false, lead: .older, list: .unsupported, ready: .unsupported, status: 404, expected: .none),
        ]
        for row in cases {
            XCTAssertEqual(
                NoticeRecovery.testMode(
                    ownerEnabled: row.owner,
                    permissionDenied: row.denied,
                    paired: row.paired,
                    registered: row.registered,
                    historyLead: row.lead,
                    listProbe: row.list,
                    readyProbe: row.ready,
                    listStatus: row.status
                ),
                row.expected,
                line: row.line
            )
        }
    }

    func testLocalAlertsCopyOmitsHistoryAndClearPromisesWhenJournalNotReady() {
        let readyOn = NoticeCopy.localStatus(
            historyLead: .ready(unread: 0),
            ownerEnabled: true,
            registration: .registered(token: "deadbeef"),
            device: "this iphone"
        )
        XCTAssertEqual(readyOn, AppStrings.ios_home_localon("this iphone"))
        let readyOff = NoticeCopy.localStatus(
            historyLead: .ready(unread: 0),
            ownerEnabled: false,
            registration: .idle,
            device: "this iphone"
        )
        XCTAssertEqual(readyOff, AppStrings.ios_home_localoff())
        XCTAssertFalse(NoticeCopy.showsLegacyPrivacyFooter(.ready(unread: 0)))
        XCTAssertEqual(NoticeCopy.testButtonLabel(.paired), AppStrings.ios_home_localtest())
        XCTAssertEqual(NoticeCopy.testSuccessMessage(.paired, device: "this iphone"), AppStrings.ios_home_testrequested("this iphone"))

        for lead: HistoryLead in [.older, .unknown, .unpaired, .offline, .locked, .denied] {
            let on = NoticeCopy.localStatus(historyLead: lead, ownerEnabled: true, registration: .registered(token: "deadbeef"), device: "this iphone")
            let off = NoticeCopy.localStatus(historyLead: lead, ownerEnabled: false, registration: .idle, device: "this iphone")
            XCTAssertEqual(on, AppStrings.ios_app_on())
            XCTAssertEqual(off, AppStrings.ios_app_off())
            XCTAssertFalse(on.localizedCaseInsensitiveContains("next sync"))
            XCTAssertFalse(off.localizedCaseInsensitiveContains("history"))
            XCTAssertTrue(NoticeCopy.showsLegacyPrivacyFooter(lead))
        }
        XCTAssertEqual(
            NoticeCopy.localStatus(historyLead: .older, ownerEnabled: true, registration: .registering, device: "this iphone"),
            AppStrings.ios_home_statustext2()
        )
        XCTAssertEqual(
            NoticeCopy.localStatus(historyLead: .older, ownerEnabled: true, registration: .failed(reason: "err"), device: "this iphone"),
            AppStrings.ios_home_statustext()
        )
        XCTAssertEqual(
            NoticeCopy.localStatus(historyLead: .older, ownerEnabled: true, registration: .idle, device: "this iphone"),
            AppStrings.ios_home_statustext3()
        )
        XCTAssertEqual(NoticeCopy.testButtonLabel(.legacyBroadcast), AppStrings.ios_home_body57())
        let legacySent = NoticeCopy.testSuccessMessage(.legacyBroadcast, device: "this iphone")
        XCTAssertEqual(legacySent, AppStrings.ios_home_message3())
        XCTAssertNotEqual(legacySent, AppStrings.ios_home_testrequested("this iphone"))
        XCTAssertNil(NoticeCopy.testSuccessMessage(.none, device: "this iphone"))
    }

    func testConnectingGraceWaitsWhileConnectingAndSkipsAfterErrorOrShownLimitation() {
        XCTAssertEqual(
            NoticeRecovery.connectingGraceMilliseconds(
                tunnelConnecting: true,
                tunnelDisconnected: false,
                hasShownLimitation: false
            ),
            NoticeRecovery.connectingGraceMilliseconds
        )
        XCTAssertEqual(
            NoticeRecovery.connectingGraceMilliseconds(
                tunnelConnecting: false,
                tunnelDisconnected: true,
                hasShownLimitation: false
            ),
            NoticeRecovery.launchConnectGraceMilliseconds
        )
        XCTAssertNil(NoticeRecovery.connectingGraceMilliseconds(
            tunnelConnecting: false,
            tunnelDisconnected: false,
            hasShownLimitation: false
        ))
        XCTAssertNil(NoticeRecovery.connectingGraceMilliseconds(
            tunnelConnecting: true,
            tunnelDisconnected: false,
            hasShownLimitation: true
        ))
        XCTAssertNil(NoticeRecovery.connectingGraceMilliseconds(
            tunnelConnecting: false,
            tunnelDisconnected: true,
            hasShownLimitation: true
        ))
    }

    @MainActor
    func testLimitationKeyChangesOnRepeatTapAndStaysStableOnBackgroundRecheck() {
        let state = PendingNotificationRouteState()
        let intake = NoticeIntake(fingerprint: "one", open: .notice(id: self.noticeID), heldEnvelope: nil)
        state.accept(intake, pairingGeneration: 3, paired: true, intent: self.intent)
        state.noteProbe(intent: self.intent, list: .offline, ready: .offline)
        let firstKey = NoticeRecovery.limitationKey(
            intent: state.notice?.intent,
            presentSerial: state.presentSerial,
            limitation: .offline
        )

        // Dismissing and rechecking keeps the same serial so the dismissed sheet stays quiet.
        state.recheckHeldOpen()
        state.noteProbe(intent: self.intent, list: .offline, ready: .offline)
        let recheckedKey = NoticeRecovery.limitationKey(
            intent: state.notice?.intent,
            presentSerial: state.presentSerial,
            limitation: .offline
        )
        XCTAssertEqual(firstKey, recheckedKey)

        // A repeat tap of the same notification bumps presentSerial so recovery can present again.
        state.accept(intake, pairingGeneration: 3, paired: true, intent: self.otherID)
        let repeatKey = NoticeRecovery.limitationKey(
            intent: state.notice?.intent,
            presentSerial: state.presentSerial,
            limitation: .offline
        )
        XCTAssertNotEqual(firstKey, repeatKey)

        // Repeat taps while unpaired also bump presentSerial so the sheet can re-present.
        let unpaired = PendingNotificationRouteState()
        unpaired.accept(intake, pairingGeneration: 0, paired: false)
        let unpairedFirst = NoticeRecovery.limitationKey(
            intent: unpaired.notice?.intent,
            presentSerial: unpaired.presentSerial,
            limitation: .unpaired
        )
        unpaired.accept(intake, pairingGeneration: 0, paired: false)
        let unpairedSecond = NoticeRecovery.limitationKey(
            intent: unpaired.notice?.intent,
            presentSerial: unpaired.presentSerial,
            limitation: .unpaired
        )
        XCTAssertNotEqual(unpairedFirst, unpairedSecond)
    }

    @MainActor
    func testCoveredIPadSceneReleasesClaimOnceItsSceneIDResolves() {
        let state = PendingNotificationRouteState()
        let visibleHost = HostState(visible: true, intent: self.intent, id: self.noticeID)

        // Initial mount before NoticeSceneAnchor resolves emits empty id (ignored).
        InAppJournalView.syncNoticeCover(route: state, sceneID: "", covered: true, hostState: .idle)
        state.reportShell(id: "ipad-covered", active: true, key: true)
        state.reportShell(id: "ipad-open", active: true, key: false)
        XCTAssertEqual(state.claimingSceneID(), "ipad-covered")

        // Once noticeSceneID resolves, syncNoticeScene reports covered and releases claim to ipad-open.
        InAppJournalView.syncNoticeScene(
            route: state,
            oldID: "",
            newID: "ipad-covered",
            covered: true,
            hostState: .idle
        )
        XCTAssertEqual(state.claimingSceneID(), "ipad-open")
        XCTAssertEqual(state.publishedHost.read(), .idle)

        // Moving the view to ipad-open clears ipad-covered's cover flag and publishes visible state if claiming.
        InAppJournalView.syncNoticeScene(
            route: state,
            oldID: "ipad-covered",
            newID: "ipad-open",
            covered: true,
            hostState: .idle
        )
        XCTAssertEqual(state.claimingSceneID(), "ipad-covered")

        // Uncovering ipad-covered via syncNoticeCover publishes its visible host state.
        InAppJournalView.syncNoticeCover(route: state, sceneID: "ipad-covered", covered: false, hostState: visibleHost)
        XCTAssertEqual(state.publishedHost.read(), visibleHost)
    }

    @MainActor
    func testTwoSceneCoverAndKeyHandoffClearsPublishedHostToIdle() {
        let state = PendingNotificationRouteState()
        let visibleHost = HostState(visible: true, intent: self.intent, id: self.noticeID)
        state.reportShell(id: "ipad-a", active: true, key: true)
        state.reportShell(id: "ipad-b", active: true, key: false)
        state.notePublished(visibleHost, from: "ipad-a")
        XCTAssertEqual(state.publishedHost.read(), visibleHost)

        // Covering ipad-a transfers claim to ipad-b (which has no journal mounted) and clears publishedHost to idle.
        InAppJournalView.syncNoticeCover(route: state, sceneID: "ipad-a", covered: true, hostState: .idle)
        XCTAssertEqual(state.claimingSceneID(), "ipad-b")
        XCTAssertEqual(state.publishedHost.read(), .idle)

        // Restoring ipad-a and handing key status to ipad-b also clears publishedHost to idle.
        InAppJournalView.syncNoticeCover(route: state, sceneID: "ipad-a", covered: false, hostState: visibleHost)
        XCTAssertEqual(state.claimingSceneID(), "ipad-a")
        XCTAssertEqual(state.publishedHost.read(), visibleHost)
        state.reportShell(id: "ipad-a", active: true, key: false)
        state.reportShell(id: "ipad-b", active: true, key: true)
        XCTAssertEqual(state.claimingSceneID(), "ipad-b")
        XCTAssertEqual(state.publishedHost.read(), .idle)

        // Dropping the publishing scene clears publishedHost to idle even when another scene claims.
        state.notePublished(visibleHost, from: "ipad-b")
        XCTAssertEqual(state.publishedHost.read(), visibleHost)
        state.dropScene(id: "ipad-b")
        XCTAssertEqual(state.claimingSceneID(), "ipad-a")
        XCTAssertEqual(state.publishedHost.read(), .idle)
    }

    @MainActor
    func testSpaBackURLChangeAfterArrivalMarksDepartureAndIgnoresEarlyURLs() {
        var loadedCount = 0
        var leftCount = 0
        let coordinator = JournalWebView.Coordinator(
            diagnosticLog: DiagnosticLog(),
            setState: { _ in }
        )
        let expected = "/app/notifications/\(self.noticeID)"
        coordinator.setExpectedNoticePath(expected)
        coordinator.onNoticePageLoaded = { loadedCount += 1 }
        coordinator.onNoticePageLeft = { leftCount += 1 }

        // A URL change before the target document has finished is not a departure.
        coordinator.noteObservedURL(path: "/app/notifications/")
        XCTAssertEqual(leftCount, 0)

        // Document finishes on the target notice.
        coordinator.noteDocumentFinished(path: expected)
        XCTAssertEqual(loadedCount, 1)
        XCTAssertEqual(leftCount, 0)

        // SPA Back (history.pushState) changes URL to history without firing didFinish.
        coordinator.noteObservedURL(path: "/app/notifications/")
        XCTAssertEqual(leftCount, 1)

        // Duplicate URL observations while departed do not fire repeatedly.
        coordinator.noteObservedURL(path: "/app/notifications/")
        XCTAssertEqual(leftCount, 1)
    }

    @MainActor
    func testWKWebViewPushStateBackTriggersObserveURLDeparture() async throws {
        let loaded = XCTestExpectation(description: "notice page finished loading")
        let departed = XCTestExpectation(description: "SPA pushState Back triggered departure")
        let coordinator = JournalWebView.Coordinator(
            diagnosticLog: DiagnosticLog(),
            setState: { _ in }
        )
        let expected = "/app/notifications/\(self.noticeID)"
        coordinator.setExpectedNoticePath(expected)
        coordinator.onNoticePageLoaded = { loaded.fulfill() }
        coordinator.onNoticePageLeft = { departed.fulfill() }

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: WKWebViewConfiguration())
        webView.navigationDelegate = coordinator
        coordinator.observeURL(of: webView)
        defer {
            coordinator.teardown()
            webView.stopLoading()
            webView.navigationDelegate = nil
        }

        let baseURL = try XCTUnwrap(URL(string: "http://127.0.0.1:7071\(expected)"))
        webView.loadHTMLString("<!doctype html><html><body>week</body></html>", baseURL: baseURL)
        await self.fulfillment(of: [loaded], timeout: 10)

        _ = try await webView.evaluateJavaScript("history.pushState(null, '', '/app/notifications/'); window.location.pathname;")
        await self.fulfillment(of: [departed], timeout: 5)
    }

    @MainActor
    func testWindowKeyNotificationReReportsSceneClaimState() {
        let probe = NoticeSceneProbe()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        var reports = 0
        probe.onWindow = { reports += 1 }
        window.addSubview(probe)
        let baseline = reports
        NotificationCenter.default.post(name: UIWindow.didBecomeKeyNotification, object: window)
        XCTAssertEqual(reports, baseline + 1)
        NotificationCenter.default.post(name: UIWindow.didResignKeyNotification, object: window)
        XCTAssertEqual(reports, baseline + 2)
        probe.removeFromSuperview()
        NotificationCenter.default.post(name: UIWindow.didBecomeKeyNotification, object: window)
        XCTAssertEqual(reports, baseline + 2)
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
            pairingGeneration: 7,
            pairingBound: true,
            pairingFingerprint: nil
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
        case .today:
            nil
        case .withheld(let limitation):
            limitation
        }
    }
}
