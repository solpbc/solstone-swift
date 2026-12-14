// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class WatchLinkTests: XCTestCase {
    @MainActor private lazy var session = MockWatchConnectivitySession()

    @MainActor
    func testAppliedStatusesKeepTheFirstReceiptOfAStoppedItselfSession() async throws {
        let suite = "watch-link-stopped-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var clock = Date(timeIntervalSince1970: 1_793_199_600)
        let first = clock
        let watchLink = WatchLink(
            session: self.session,
            receiver: nil,
            facts: Self.facts(),
            phoneSessionHistoryStore: Self.historyStore(),
            stoppedItselfClock: WatchStoppedItselfClock(defaults: defaults),
            now: { clock }
        )
        func status(phase: WatchStatusContext.Phase, session: String?, stopped: Bool) -> WatchStatusContext {
            WatchStatusContext(
                phase: phase,
                sessionID: session,
                startedAt: nil,
                asOf: clock,
                seq: 1,
                queuedCount: 0,
                transferringCount: 0,
                confirmingCount: 0,
                confirmingHearBackSeconds: 0,
                audioTerminalReason: stopped ? .audioInterrupted : nil,
                audioTerminalDisposition: stopped ? .detectedStoppedItself : nil
            )
        }

        self.session.deliverApplicationContext(status(phase: .idle, session: "S", stopped: true).applicationContext())
        await self.yieldToMainActor()
        clock = clock.addingTimeInterval(3_600)
        self.session.deliverApplicationContext(status(phase: .idle, session: nil, stopped: false).applicationContext())
        await self.yieldToMainActor()
        clock = clock.addingTimeInterval(3_600)
        let republished = status(phase: .idle, session: "S", stopped: true)
        self.session.deliverApplicationContext(republished.applicationContext())
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.stoppedItselfRecord?.since, first)
        XCTAssertEqual(
            WatchStoppedItselfClock.since(context: republished, historyEntries: [], record: watchLink.stoppedItselfRecord),
            first
        )
        XCTAssertEqual(WatchStoppedItselfClock(defaults: defaults).record?.since, first)
    }

    @MainActor
    func testDismissingStoppedItselfClearsHomeAndDetailAcrossRelaunchAndResurfacesOnNewStop() async throws {
        let suite = "watch-link-dismiss-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let t0 = Date(timeIntervalSince1970: 1_793_199_600)
        var clock = t0
        let watchLink = WatchLink(
            session: self.session,
            receiver: nil,
            facts: Self.facts(),
            phoneSessionHistoryStore: Self.historyStore(),
            stoppedItselfClock: WatchStoppedItselfClock(defaults: defaults),
            now: { clock }
        )

        func stopped(session: String?, asOf: Date) -> WatchStatusContext {
            WatchStatusContext(
                phase: .idle,
                sessionID: session,
                startedAt: nil,
                asOf: asOf,
                seq: 1,
                queuedCount: 0,
                transferringCount: 0,
                confirmingCount: 0,
                confirmingHearBackSeconds: 0,
                audioTerminalReason: .audioInterrupted,
                audioTerminalDisposition: .detectedStoppedItself
            )
        }

        // 1. Named sessionID: dismiss clears both Home and Detail even when historyEntries has terminalAt.
        let s1 = stopped(session: "history-session", asOf: t0)
        self.session.deliverApplicationContext(s1.applicationContext())
        await self.yieldToMainActor()
        watchLink.dismissStoppedItself()

        let reloadedRecord = WatchStoppedItselfClock(defaults: defaults).record
        XCTAssertEqual(reloadedRecord?.dismissed, true)
        let historyEntry = Self.historyEntry(now: t0)
        let dismissedSince = WatchStoppedItselfClock.since(
            context: s1,
            historyEntries: [historyEntry],
            record: reloadedRecord
        )
        XCTAssertEqual(dismissedSince, .distantPast)
        XCTAssertEqual(
            watchRecordingStatus(context: s1, now: t0.addingTimeInterval(10), lastReceivedAt: nil, stoppedItselfSince: dismissedSince),
            .idle
        )

        // Newer sessionID resurfaces .stoppedItself.
        clock = t0.addingTimeInterval(60)
        let s2 = stopped(session: "S2", asOf: clock)
        self.session.deliverApplicationContext(s2.applicationContext())
        await self.yieldToMainActor()
        XCTAssertEqual(watchLink.stoppedItselfRecord?.dismissed, false)
        let resurfacedSince = WatchStoppedItselfClock.since(context: s2, historyEntries: [], record: watchLink.stoppedItselfRecord)
        if case .stoppedItself = watchRecordingStatus(context: s2, now: clock.addingTimeInterval(5), lastReceivedAt: nil, stoppedItselfSince: resurfacedSince) {
            // expected
        } else {
            XCTFail("Expected newer stopped-itself session to resurface")
        }

        // 2. Nil sessionID: dismiss suppresses matching asOf and resurfaces on newer asOf.
        clock = t0.addingTimeInterval(120)
        let nilStop1 = stopped(session: nil, asOf: clock)
        self.session.deliverApplicationContext(nilStop1.applicationContext())
        await self.yieldToMainActor()
        watchLink.dismissStoppedItself()
        XCTAssertEqual(
            WatchStoppedItselfClock.since(context: nilStop1, historyEntries: [], record: watchLink.stoppedItselfRecord),
            .distantPast
        )

        clock = t0.addingTimeInterval(180)
        let nilStop2 = stopped(session: nil, asOf: clock)
        self.session.deliverApplicationContext(nilStop2.applicationContext())
        await self.yieldToMainActor()
        XCTAssertEqual(watchLink.stoppedItselfRecord?.dismissed, false)
        XCTAssertEqual(
            WatchStoppedItselfClock.since(context: nilStop2, historyEntries: [], record: watchLink.stoppedItselfRecord),
            clock
        )

        // 3. Backward-compatible decoding of legacy record lacking `dismissed` key.
        let legacyJSON = try JSONEncoder().encode([
            "firstReceivedAt": t0.timeIntervalSinceReferenceDate,
            "firstAsOf": t0.timeIntervalSinceReferenceDate,
        ])
        let decoded = try JSONDecoder().decode(WatchStoppedItselfRecord.self, from: legacyJSON)
        XCTAssertFalse(decoded.dismissed)
    }

    @MainActor
    func testResetUninstalledWatchAppClearsUpdateAlertAndSurvivesStaleCachedContext() async throws {
        let suite = "watch-link-uninstalled-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let t0 = Date(timeIntervalSince1970: 1_793_199_600)
        var clock = t0
        let facts = WatchSourceFacts(defaults: defaults)
        self.session.isSupported = true
        self.session.isPaired = true
        self.session.isWatchAppInstalled = false
        self.session.activationState = .activated

        let envelope = try WatchRelayDiagnosticsEnvelope.makeEncoder().encode(
            WatchRelayDiagnosticsEnvelope(
                generatedAt: t0,
                diagnostics: .available(Self.historyPayload(entries: []))
            )
        )
        let staleStatus = WatchStatusContext(
            phase: .idle,
            sessionID: nil,
            startedAt: nil,
            asOf: t0,
            seq: 1,
            queuedCount: 0,
            transferringCount: 0,
            diagnosticsEnvelope: envelope
        )
        self.session.receivedApplicationContext = staleStatus.applicationContext()

        let link1 = WatchLink(
            session: self.session,
            receiver: nil,
            facts: facts,
            phoneSessionHistoryStore: Self.historyStore(),
            stoppedItselfClock: WatchStoppedItselfClock(defaults: defaults),
            now: { clock }
        )
        link1.activate()
        XCTAssertTrue(facts.snapshot.hasCheckedIn)
        XCTAssertNotNil(link1.watchDiagnosticsEnvelopeResult.payload)

        // Owner confirms watch app was removed: clears check-in & diagnostics immediately.
        clock = t0.addingTimeInterval(30)
        link1.resetUninstalledWatchApp()
        XCTAssertFalse(facts.snapshot.hasCheckedIn)
        XCTAssertNil(link1.watchDiagnosticsEnvelopeResult.payload)
        XCTAssertNil(link1.watchStatus)

        // Relaunch with the same sticky receivedApplicationContext still ignores stale cache.
        let reloadedFacts = WatchSourceFacts(defaults: defaults)
        let link2 = WatchLink(
            session: self.session,
            receiver: nil,
            facts: reloadedFacts,
            phoneSessionHistoryStore: Self.historyStore(),
            stoppedItselfClock: WatchStoppedItselfClock(defaults: defaults),
            now: { clock }
        )
        link2.activate()
        XCTAssertFalse(reloadedFacts.snapshot.hasCheckedIn)
        XCTAssertNil(link2.watchDiagnosticsEnvelopeResult.payload)

        // Reinstalling the watch app clears the uninstall reset cleanly.
        self.session.emitWatchState(isPaired: true, isWatchAppInstalled: true, activationState: .activated)
        await self.yieldToMainActor()
        XCTAssertNil(reloadedFacts.uninstalledResetAt)
    }

    @MainActor
    func testWatchStateIsSurfacedAtInit() {
        self.session.isSupported = true
        self.session.isPaired = true
        self.session.isWatchAppInstalled = true
        self.session.activationState = .activated

        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())

        XCTAssertTrue(watchLink.isSupported)
        XCTAssertTrue(watchLink.isPaired)
        XCTAssertTrue(watchLink.isWatchAppInstalled)
        XCTAssertEqual(watchLink.activationState, .activated)
    }

    @MainActor
    func testActivateInvokesSessionActivation() async {
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())

        watchLink.activate()
        await self.yieldToMainActor()

        XCTAssertEqual(self.session.activateCallCount, 1)
    }

    @MainActor
    func testActivationRefreshesWatchState() async {
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())

        watchLink.activate()
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.activationState, .activated)
    }

    @MainActor
    func testReachabilityTransitionIsSurfaced() async {
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())
        XCTAssertEqual(watchLink.isReachable, false)

        self.session.emitReachability(true)
        await self.yieldToMainActor()
        XCTAssertEqual(watchLink.isReachable, true)

        self.session.emitReachability(false)
        await self.yieldToMainActor()
        XCTAssertEqual(watchLink.isReachable, false)
    }

    @MainActor
    func testWatchStateTransitionIsSurfaced() async {
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())
        XCTAssertFalse(watchLink.isPaired)
        XCTAssertFalse(watchLink.isWatchAppInstalled)
        XCTAssertEqual(watchLink.activationState, .notActivated)

        self.session.emitWatchState(
            isPaired: true,
            isWatchAppInstalled: true,
            activationState: .activated
        )
        await self.yieldToMainActor()

        XCTAssertTrue(watchLink.isPaired)
        XCTAssertTrue(watchLink.isWatchAppInstalled)
        XCTAssertEqual(watchLink.activationState, .activated)

        self.session.emitWatchState(
            isPaired: true,
            isWatchAppInstalled: false,
            activationState: .inactive
        )
        await self.yieldToMainActor()

        XCTAssertTrue(watchLink.isPaired)
        XCTAssertFalse(watchLink.isWatchAppInstalled)
        XCTAssertEqual(watchLink.activationState, .inactive)
    }

    @MainActor
    func testDeliveredApplicationContextUpdatesWatchStatus() async {
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())
        let status = Self.status(seq: 1)

        self.session.deliverApplicationContext(status.applicationContext())
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.watchStatus, status)
    }

    @MainActor
    func testDeliveredApplicationContextMergesTerminalHistoryAndExportsIt() async throws {
        let store = Self.historyStore()
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: store)
        let now = Date()
        let entry = Self.historyEntry(now: now)
        let payload = Self.historyPayload(entries: [entry])
        let envelope = WatchRelayDiagnosticsEnvelope(
            generatedAt: now,
            diagnostics: .available(payload)
        )
        let data = try WatchRelayDiagnosticsEnvelope.makeEncoder().encode(envelope)
        let status = WatchStatusContext(
            phase: .idle,
            sessionID: nil,
            startedAt: nil,
            asOf: now,
            seq: 1,
            queuedCount: 0,
            transferringCount: 0,
            diagnosticsEnvelope: data
        )

        self.session.deliverApplicationContext(status.applicationContext())
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.watchStatus?.seq, status.seq)
        let rawSnapshot = store.readSnapshot(asOf: now)
        let phoneHistory = WatchPipelineInputReader.phoneSessionHistoryInput(from: rawSnapshot)
        let export = WatchPipelineReducer.reduce(Self.pipelineInput(phoneSessionHistory: phoneHistory)).diagnosticsExportText
        XCTAssertTrue(export.contains("outcome: audio-clock-stalled / detected-stopped-itself"))
    }

    @MainActor
    func testOmittedDiagnosticsEnvelopePreservesPriorAvailableEnvelope() async throws {
        let store = Self.historyStore()
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: store)
        let now = Date()
        let entry = Self.historyEntry(now: now)
        let payload = Self.historyPayload(entries: [entry])
        let envelope = WatchRelayDiagnosticsEnvelope(
            generatedAt: now,
            diagnostics: .available(payload)
        )
        let data = try WatchRelayDiagnosticsEnvelope.makeEncoder().encode(envelope)
        let statusWithEnvelope = WatchStatusContext(
            phase: .observing,
            sessionID: "session-1",
            startedAt: now,
            asOf: now,
            seq: 1,
            queuedCount: 0,
            transferringCount: 0,
            diagnosticsEnvelope: data
        )

        self.session.deliverApplicationContext(statusWithEnvelope.applicationContext())
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.watchStatus?.seq, 1)
        XCTAssertNotNil(watchLink.watchDiagnosticsEnvelopeResult.payload)

        // Deliver status with omitted envelope (diagnosticsEnvelope: nil)
        let statusWithoutEnvelope = WatchStatusContext(
            phase: .observing,
            sessionID: "session-1",
            startedAt: now,
            asOf: now.addingTimeInterval(15),
            seq: 2,
            queuedCount: 1,
            transferringCount: 0,
            diagnosticsEnvelope: nil
        )

        self.session.deliverApplicationContext(statusWithoutEnvelope.applicationContext())
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.watchStatus?.seq, 2)
        XCTAssertEqual(watchLink.watchStatus?.queuedCount, 1)
        XCTAssertNotNil(watchLink.watchDiagnosticsEnvelopeResult.payload, "Prior available diagnostics must be preserved when incoming status omits envelope")

        // Deliver status with unavailable envelope blob
        let unavailableData = WatchRelayDiagnosticsEnvelope.unavailableData(generatedAt: now.addingTimeInterval(30), reason: "temporary error")
        let statusWithUnavailable = WatchStatusContext(
            phase: .observing,
            sessionID: "session-1",
            startedAt: now,
            asOf: now.addingTimeInterval(30),
            seq: 3,
            queuedCount: 2,
            transferringCount: 0,
            diagnosticsEnvelope: unavailableData
        )

        self.session.deliverApplicationContext(statusWithUnavailable.applicationContext())
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.watchStatus?.seq, 3)
        XCTAssertEqual(watchLink.watchStatus?.queuedCount, 2)
        XCTAssertNotNil(watchLink.watchDiagnosticsEnvelopeResult.payload, "Unavailable blob must not clobber prior available diagnostics")

        // Deliver later status with a new available envelope
        let laterEntry = Self.historyEntry(now: now.addingTimeInterval(45))
        let laterPayload = Self.historyPayload(entries: [entry, laterEntry])
        let laterEnvelope = WatchRelayDiagnosticsEnvelope(
            generatedAt: now.addingTimeInterval(45),
            diagnostics: .available(laterPayload)
        )
        let laterData = try WatchRelayDiagnosticsEnvelope.makeEncoder().encode(laterEnvelope)
        let statusWithLaterEnvelope = WatchStatusContext(
            phase: .idle,
            sessionID: nil,
            startedAt: nil,
            asOf: now.addingTimeInterval(45),
            seq: 4,
            queuedCount: 0,
            transferringCount: 0,
            diagnosticsEnvelope: laterData
        )

        self.session.deliverApplicationContext(statusWithLaterEnvelope.applicationContext())
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.watchStatus?.seq, 4)
        XCTAssertEqual(watchLink.watchStatus?.phase, .idle)
        if case let .available(entries)? = watchLink.watchDiagnosticsEnvelopeResult.payload?.sessionHistoryWindow {
            XCTAssertEqual(entries.count, 2)
        } else {
            XCTFail("Expected 2 entries in replaced diagnostics payload")
        }
    }

    @MainActor
    func testAboutWatchFactsRequireFreshDiagnosticsOnEligibleSession() async throws {
        self.session.isPaired = true
        self.session.isWatchAppInstalled = true
        self.session.activationState = .activated
        let link = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())
        let now = Date()
        let envelope = WatchRelayDiagnosticsEnvelope(
            generatedAt: now,
            diagnostics: .available(Self.historyPayload(entries: []))
        )
        let data = try WatchRelayDiagnosticsEnvelope.makeEncoder().encode(envelope)
        func status(seq: Int, diagnostics: Data?) -> WatchStatusContext {
            WatchStatusContext(
                phase: .idle,
                sessionID: nil,
                startedAt: nil,
                asOf: now,
                seq: seq,
                queuedCount: 0,
                transferringCount: 0,
                diagnosticsEnvelope: diagnostics
            )
        }

        self.session.deliverApplicationContext(status(seq: 1, diagnostics: data).applicationContext())
        await self.yieldToMainActor()
        XCTAssertEqual(link.aboutWatchFacts?.marketingVersion, "0.1")
        XCTAssertEqual(link.aboutWatchFacts?.build, "1")
        XCTAssertEqual(link.aboutWatchFacts?.osVersion, "26")

        self.session.emitWatchState(isPaired: false, isWatchAppInstalled: true, activationState: .activated)
        await self.yieldToMainActor()
        XCTAssertNil(link.aboutWatchFacts)

        self.session.emitWatchState(isPaired: true, isWatchAppInstalled: true, activationState: .activated)
        await self.yieldToMainActor()
        self.session.deliverApplicationContext(status(seq: 2, diagnostics: nil).applicationContext())
        await self.yieldToMainActor()
        XCTAssertNotNil(link.watchDiagnosticsEnvelopeResult.payload)
        XCTAssertNil(link.aboutWatchFacts, "retained diagnostics are not fresh eligibility")

        self.session.deliverApplicationContext(status(seq: 3, diagnostics: data).applicationContext())
        await self.yieldToMainActor()
        XCTAssertNotNil(link.aboutWatchFacts)

        self.session.emitWatchState(isPaired: true, isWatchAppInstalled: false, activationState: .inactive)
        await self.yieldToMainActor()
        XCTAssertNil(link.aboutWatchFacts)

        self.session.emitWatchState(isPaired: true, isWatchAppInstalled: true, activationState: .activated)
        await self.yieldToMainActor()
        self.session.emitActivationChanged(false)
        await self.yieldToMainActor()
        XCTAssertNil(link.aboutWatchFacts)

        self.session.deliverApplicationContext(status(seq: 4, diagnostics: data).applicationContext())
        await self.yieldToMainActor()
        XCTAssertNil(link.aboutWatchFacts)
        self.session.emitActivationChanged(true)
        await self.yieldToMainActor()
        self.session.deliverApplicationContext(status(seq: 5, diagnostics: data).applicationContext())
        await self.yieldToMainActor()
        XCTAssertNotNil(link.aboutWatchFacts)
    }

    @MainActor
    func testActivateRecoversReceivedApplicationContext() async {
        let status = Self.status(seq: 2)
        self.session.receivedApplicationContext = status.applicationContext()
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())

        watchLink.activate()
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.watchStatus, status)
        XCTAssertEqual(
            watchRecordingStatus(
                context: watchLink.watchStatus,
                now: Date(timeIntervalSince1970: 1_020),
                lastReceivedAt: nil
            ),
            .observing
        )
    }

    @MainActor
    func testCachedDiagnosticsDoNotEstablishAboutEligibility() async throws {
        self.session.isPaired = true
        self.session.isWatchAppInstalled = true
        self.session.activationState = .activated

        let now = Date()
        let envelope = WatchRelayDiagnosticsEnvelope(
            generatedAt: now,
            diagnostics: .available(Self.historyPayload(entries: []))
        )
        let data = try WatchRelayDiagnosticsEnvelope.makeEncoder().encode(envelope)
        func status(seq: Int) -> WatchStatusContext {
            WatchStatusContext(
                phase: .idle,
                sessionID: nil,
                startedAt: nil,
                asOf: now,
                seq: seq,
                queuedCount: 0,
                transferringCount: 0,
                diagnosticsEnvelope: data
            )
        }

        self.session.receivedApplicationContext = status(seq: 1).applicationContext()
        let link = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())

        link.activate()
        XCTAssertNil(link.aboutWatchFacts)

        self.session.deliverApplicationContext(status(seq: 2).applicationContext())
        await self.yieldToMainActor()

        XCTAssertEqual(link.aboutWatchFacts?.marketingVersion, "0.1")
    }

    @MainActor
    func testReachabilityDoesNotAffectWatchStatus() async {
        let status = Self.status(seq: 3)
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore())
        self.session.deliverApplicationContext(status.applicationContext())
        await self.yieldToMainActor()

        self.session.emitReachability(true)
        await self.yieldToMainActor()
        self.session.emitReachability(false)
        await self.yieldToMainActor()

        XCTAssertEqual(watchLink.watchStatus, status)
    }

    @MainActor
    func testReachabilityCannotMakeMissingContextObserving() {
        self.session.isSupported = true
        self.session.isPaired = true
        self.session.isWatchAppInstalled = true
        self.session.activationState = .activated
        self.session.isReachable = true
        let facts = WatchSourceFacts(defaults: Self.defaults())
        facts.noteStatusContextCheckedIn()
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: facts, phoneSessionHistoryStore: Self.historyStore())

        let recordingStatus = watchRecordingStatus(
            context: watchLink.watchStatus,
            now: Date(timeIntervalSince1970: 1_020),
            lastReceivedAt: nil
        )
        let readiness = watchSessionReadiness(
            isSupported: watchLink.isSupported,
            activationState: watchLink.activationState,
            activationFailed: watchLink.activationFailed
        ) {
            watchActivatedReadiness(
                isPaired: watchLink.isPaired,
                isWatchAppInstalled: watchLink.isWatchAppInstalled,
                facts: facts.snapshot
            )
        }
        let presentation = phoneWatchSourcePresentation(
            lane: phoneWatchSourceLane(
                session: readiness,
                flow: WatchInstalledFlowInput(
                    stuck: .none,
                    recordingStatus: recordingStatus,
                    waiting: WatchPipelineReducer.waitingBreakdown(Self.pipelineInput())
                )
            )
        )

        XCTAssertEqual(recordingStatus, .noContext)
        XCTAssertEqual(presentation.state, .off)
        XCTAssertEqual(presentation.subtext, SourceVocabulary.watchStatusUnknownSubtext)
        XCTAssertEqual(presentation.statusReason, SourceVocabulary.watchStatusUnknownReason)
    }

    @MainActor
    func testWatchAppInstalledFlipRecomputesInstalledNeverOpenedWithoutRelaunch() async {
        self.session.isSupported = true
        self.session.isPaired = true
        self.session.isWatchAppInstalled = false
        self.session.activationState = .activated
        let facts = WatchSourceFacts(defaults: Self.defaults())
        let watchLink = WatchLink(session: self.session, receiver: nil, facts: facts, phoneSessionHistoryStore: Self.historyStore())

        XCTAssertEqual(Self.readiness(link: watchLink, facts: facts), .activated(.readyToSetUp(.installApp)))

        self.session.emitWatchState(isPaired: true, isWatchAppInstalled: true, activationState: .activated)
        await self.yieldToMainActor()

        XCTAssertEqual(Self.readiness(link: watchLink, facts: facts), .activated(.installedNeverOpened))
    }

    @MainActor
    func testACKQueueSnapshotClassifiesOutstandingUserInfoTransfersAndConservesCounts() {
        let duplicatedID = UUID()
        let singleID = UUID()
        self.session.seedOutstandingUserInfoTransfer(recognizedType: .watchSegmentACK, segmentID: duplicatedID)
        self.session.seedOutstandingUserInfoTransfer(recognizedType: .watchSegmentACK, segmentID: duplicatedID)
        self.session.seedOutstandingUserInfoTransfer(recognizedType: .watchSegmentACK, segmentID: singleID)
        self.session.seedOutstandingUserInfoTransfer(recognizedType: .watchSegmentACK, idState: .missing)
        self.session.seedOutstandingUserInfoTransfer(recognizedType: .watchSegmentACK, idState: .unparseable)
        self.session.seedOutstandingUserInfoTransfer(recognizedType: nil)

        let snapshot = WatchLink(session: self.session, receiver: nil, facts: Self.facts(), phoneSessionHistoryStore: Self.historyStore()).iPhoneACKQueueSnapshot

        XCTAssertEqual(snapshot.total, 6)
        XCTAssertEqual(snapshot.recognizedACK, 5)
        XCTAssertEqual(snapshot.parseableACK, 3)
        XCTAssertEqual(snapshot.distinctIdentities, 2)
        XCTAssertEqual(snapshot.duplicateExtras, 1)
        XCTAssertEqual(snapshot.malformedOrMissing, 2)
        XCTAssertEqual(snapshot.nonACK, 1)
        XCTAssertEqual(snapshot.identityCounts[duplicatedID], 2)
        XCTAssertEqual(snapshot.identityCounts[singleID], 1)
        XCTAssertTrue(snapshot.hasConsistentCounts)
        XCTAssertEqual(snapshot.total, snapshot.recognizedACK + snapshot.nonACK)
        XCTAssertEqual(snapshot.recognizedACK, snapshot.parseableACK + snapshot.malformedOrMissing)
        XCTAssertEqual(snapshot.parseableACK, snapshot.distinctIdentities + snapshot.duplicateExtras)
    }

    @MainActor
    func testNoteStuckLogsEachKindIndependentlyAndOnlyOnTransitionToTrue() {
        let log = DiagnosticLog()
        let watchLink = WatchLink(
            session: self.session,
            receiver: nil,
            facts: Self.facts(),
            phoneSessionHistoryStore: Self.historyStore(),
            diagnosticLog: log
        )
        let now = Date(timeIntervalSince1970: 2_000)
        let bothStuck = Self.pipelineInput(
            now: now,
            watchStatus: Self.status(seq: 1, queuedCount: 1, asOf: now),
            oldestNonTerminalReceivedAt: now.addingTimeInterval(-600),
            pendingCount: 1,
            lastReceivedAt: now.addingTimeInterval(-600),
            isJournalReachable: true
        )

        XCTAssertTrue(WatchPipelineReducer.isRelayStuck(bothStuck))
        XCTAssertTrue(WatchPipelineReducer.isHandoffStuck(bothStuck))
        XCTAssertFalse(WatchPipelineReducer.isOrphanStuck(bothStuck))
        XCTAssertEqual(WatchPipelineReducer.stuckState(bothStuck), WatchPipelineStuck.none)
        XCTAssertEqual(WatchPipelineReducer.diagnosticStuck(bothStuck), .handoff)

        watchLink.noteStuck(bothStuck)
        XCTAssertEqual(log.events.count, 2)
        XCTAssertEqual(
            Set(log.events.map(\.detail)),
            ["kind=handoff", "kind=relay"]
        )
        XCTAssertTrue(log.events.allSatisfy { event in
            event.category == .upload
                && event.severity == .warning
                && event.message == "needs attention"
        })

        watchLink.noteStuck(bothStuck)
        XCTAssertEqual(log.events.count, 2)

        let recovered = Self.pipelineInput(now: now)
        XCTAssertFalse(WatchPipelineReducer.isRelayStuck(recovered))
        XCTAssertFalse(WatchPipelineReducer.isHandoffStuck(recovered))
        XCTAssertFalse(WatchPipelineReducer.isOrphanStuck(recovered))

        watchLink.noteStuck(recovered)
        XCTAssertEqual(log.events.count, 2)

        let relayOnly = Self.pipelineInput(
            now: now,
            watchStatus: Self.status(seq: 1, queuedCount: 1, asOf: now),
            lastReceivedAt: now.addingTimeInterval(-600)
        )
        XCTAssertTrue(WatchPipelineReducer.isRelayStuck(relayOnly))
        XCTAssertFalse(WatchPipelineReducer.isHandoffStuck(relayOnly))
        XCTAssertFalse(WatchPipelineReducer.isOrphanStuck(relayOnly))

        watchLink.noteStuck(relayOnly)
        XCTAssertEqual(log.events.count, 3)
        XCTAssertEqual(log.events.last?.detail, "kind=relay")
        XCTAssertEqual(log.events.last?.message, "needs attention")
        XCTAssertFalse(log.events.contains { $0.message == "waiting" })

        // A screen whose clock lags reads the same watch as not yet stuck. It must not
        // re-arm the edge for the screen whose clock is current.
        let lagging = Self.pipelineInput(
            now: now.addingTimeInterval(-30),
            watchStatus: Self.status(seq: 1, queuedCount: 1, asOf: now.addingTimeInterval(-30)),
            lastReceivedAt: now.addingTimeInterval(-600)
        )
        XCTAssertFalse(WatchPipelineReducer.isRelayStuck(lagging))
        watchLink.noteStuck(lagging)
        watchLink.noteStuck(relayOnly)
        XCTAssertEqual(log.events.count, 3)
    }

    @MainActor
    private func yieldToMainActor() async {
        try? await Task.sleep(for: .milliseconds(20))
    }

    @MainActor
    private static func readiness(link: WatchLink, facts: WatchSourceFacts) -> WatchSessionReadiness {
        watchSessionReadiness(
            isSupported: link.isSupported,
            activationState: link.activationState,
            activationFailed: link.activationFailed
        ) {
            watchActivatedReadiness(
                isPaired: link.isPaired,
                isWatchAppInstalled: link.isWatchAppInstalled,
                facts: facts.snapshot
            )
        }
    }

    private static func status(
        seq: Int,
        queuedCount: Int = 0,
        asOf: Date = Date(timeIntervalSince1970: 1_015)
    ) -> WatchStatusContext {
        WatchStatusContext(
            phase: .observing,
            sessionID: "session-\(seq)",
            startedAt: Date(timeIntervalSince1970: 1_000),
            asOf: asOf,
            seq: seq,
            queuedCount: queuedCount,
            transferringCount: 0
        )
    }

    private static func pipelineInput(
        now: Date = Date(timeIntervalSince1970: 1_020),
        watchStatus: WatchStatusContext? = nil,
        oldestNonTerminalReceivedAt: Date? = nil,
        pendingCount: Int = 0,
        lastReceivedAt: Date? = nil,
        isJournalReachable: Bool = true,
        phoneSessionHistory: DiagnosticAvailability<WatchPhoneSessionHistoryInput> = .unavailable(reason: "not provided")
    ) -> WatchPipelineInput {
        WatchPipelineInput(
            now: now,
            watchStatus: watchStatus,
            lifetimeReceived: 0,
            lifetimeHanded: 0,
            nonTerminalCount: 0,
            lastHandedAt: nil,
            oldestNonTerminalReceivedAt: oldestNonTerminalReceivedAt,
            lastLedgerError: nil,
            pendingCount: pendingCount,
            failedCount: 0,
            inFlightCount: 0,
            lastUploadAt: nil,
            lastUploadError: nil,
            lastReceivedAt: lastReceivedAt,
            lastStagingError: nil,
            isPaired: true,
            isWatchAppInstalled: true,
            activationState: .activated,
            isReachable: true,
            isJournalReachable: isJournalReachable,
            phoneSessionHistory: phoneSessionHistory
        )
    }

    private static func historyEntry(now: Date) -> WatchCaptureSessionHistoryEntry {
        WatchCaptureSessionHistoryEntry(
            sessionID: "history-session",
            startedAt: now.addingTimeInterval(-120),
            terminalAt: now,
            terminalReason: .audioClockStalled,
            terminalDisposition: .detectedStoppedItself,
            startRefusalReason: nil,
            settingsRoute: nil,
            audioArmed: true,
            audioSessionIsActive: true,
            locationArmed: false,
            segmentsProduced: 1,
            batteryLevelAtEnd: nil,
            batteryStateAtEnd: nil,
            lowPowerModeEnabledAtEnd: nil,
            thermalStateAtEnd: nil,
            lastVerifiedAudioAt: nil,
            lastAudioCurrentTime: nil,
            zeroAudioCurrentTimeObservationCount: nil,
            locationAdvisory: nil,
            persistenceAdvisory: nil
        )
    }

    private static func historyPayload(entries: [WatchCaptureSessionHistoryEntry]) -> WatchRelayDiagnosticsPayload {
        WatchRelayDiagnosticsPayload(
            watchAppMarketingVersion: .available("0.1"),
            watchAppBuild: .available("1"),
            watchOSVersion: .available("26"),
            activationState: "activated",
            isCompanionAppInstalled: .available(true),
            isReachable: true,
            iOSDeviceNeedsUnlockAfterRebootForReachability: .available(false),
            hasContentPending: false,
            watchBatteryLevel: .available(0.5),
            watchBatteryState: .available("unplugged"),
            watchLowPowerModeEnabled: .available(false),
            watchThermalState: .available("nominal"),
            manifestSummary: .unavailable(reason: "not provided"),
            appleQueue: .unavailable(reason: "not provided"),
            lastFacts: .unavailable(reason: "not provided"),
            observedFileTransfers: [],
            omittedObservationCount: 0,
            sessionHistoryWindow: .available(entries),
            lifetimeSessionsStarted: .available(entries.count),
            sessionHistoryCounterEpoch: .available("epoch"),
            sessionHistoryDepth: entries.count
        )
    }

    @MainActor
    private static func historyStore() -> WatchPhoneSessionHistoryStore {
        WatchPhoneSessionHistoryStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent(WatchPhoneSessionHistoryStore.historyFileName),
            clock: Date.init
        )
    }

    @MainActor
    private static func defaults() -> UserDefaults {
        let suite = "WatchLinkTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @MainActor
    private static func facts() -> WatchSourceFacts {
        WatchSourceFacts(defaults: Self.defaults())
    }
}
