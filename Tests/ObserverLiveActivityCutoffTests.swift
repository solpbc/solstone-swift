// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import ActivityKit
import Foundation
import UserNotifications
import XCTest

@MainActor
final class ObserverLiveActivityCutoffTests: XCTestCase {
    func testWarningPrecedesSelfEndWithFinalContentAtCutoff() async {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
        let sessionID = UUID()

        await activity.start(mode: .meeting, sessionID: sessionID, startedAt: Self.startDate)
        await self.waitForSleeper(in: clock)

        clock.advance(by: 6)
        await self.drainTasks()
        let warningsBeforeLead = scheduler.warnings
        let endsBeforeLead = port.ends
        XCTAssertTrue(warningsBeforeLead.isEmpty)
        XCTAssertTrue(endsBeforeLead.isEmpty)

        clock.advance(by: 1)
        await self.waitForSleeper(in: clock)
        let warningSessions = scheduler.warnings
        let endsBeforeCutoff = port.ends
        XCTAssertEqual(warningSessions, port.requests.map(\.id))
        XCTAssertTrue(endsBeforeCutoff.isEmpty)

        clock.advance(by: 3)
        await self.waitForEnd(in: port)

        let endCalls = port.ends
        XCTAssertEqual(endCalls.count, 1)
        XCTAssertEqual(endCalls.first?.sessionID, sessionID.uuidString)
        XCTAssertEqual(endCalls.first?.contentState.startedAt, Self.startDate)
        XCTAssertEqual(endCalls.first?.contentState.mode, ObserverMode.meeting.rawValue)
        XCTAssertEqual(endCalls.first?.staleDate, clock.now())
        XCTAssertEqual(endCalls.first?.contentState.closedWhileOn, true, "audio went on, so the card can't say it ended")

        guard let warning = scheduler.warnings.first else { return XCTFail("Missing warning") }
        await activity.recover(sessionID: sessionID, warningID: warning)
        XCTAssertEqual(port.requests.count, 2)
        XCTAssertEqual(port.liveIDs.count, 1)
        XCTAssertFalse(port.liveIDs.contains(warning))
        await activity.endAll()
    }

    /// iOS must not call the card over in the moment before our own last content arrives, and its limit is eight hours.
    func testTheCardOutlastsOurCutoffAndNotTheLimit() async throws {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let activity = ObserverLiveActivity(
            clock: clock, port: port, warningScheduler: FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        )
        await activity.start(mode: .meeting, sessionID: UUID(), startedAt: Self.startDate)

        let request = port.requests.first
        let staleDate = try XCTUnwrap(request?.staleDate)
        let cutoff = ObserverLiveActivityCutoffPolicy.default.maximumActivityDuration.components.seconds
        XCTAssertGreaterThan(staleDate.timeIntervalSince(Self.startDate), TimeInterval(cutoff))
        XCTAssertLessThan(staleDate.timeIntervalSince(Self.startDate), 8 * 3600)
        XCTAssertNil(request?.contentState.closedWhileOn)
        await activity.endAll()
    }

    func testAudioThatEndsAfterTheCardClosedSaysItEnded() async throws {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let activity = self.makeActivity(
            clock: clock, port: port, scheduler: FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        )
        let sessionID = UUID()
        try port.seed(sessionID: sessionID.uuidString, contentState: ObserverActivityAttributes.ContentState(
            startedAt: Self.startDate, mode: ObserverMode.meeting.rawValue, closedWhileOn: true
        ))

        await activity.end(sessionID: sessionID, reason: .system)

        let endCalls = port.ends
        XCTAssertEqual(endCalls.count, 1)
        XCTAssertNil(endCalls.first?.contentState.closedWhileOn)
    }

    func testTheCardTellsItsThreeStatesApart() throws {
        let live = ObserverActivityAttributes.ContentState(startedAt: Self.startDate, mode: ObserverMode.meeting.rawValue)
        var closed = live
        closed.closedWhileOn = true
        XCTAssertEqual(ObserverActivityPresentation(state: live, isStale: false), .live)
        XCTAssertEqual(ObserverActivityPresentation(state: live, isStale: true), .ended, "the app is gone, and audio with it")
        for isStale in [false, true] {
            XCTAssertEqual(ObserverActivityPresentation(state: closed, isStale: isStale), .closedWhileOn)
        }

        // A card made before the app was updated.
        let earlier = Data(#"{"startedAt":735316800,"mode":"meeting"}"#.utf8)
        let decoded = try JSONDecoder().decode(ObserverActivityAttributes.ContentState.self, from: earlier)
        XCTAssertNil(decoded.closedWhileOn)
    }

    func testACardTheOwnerSwipedAwayGetsNoWarning() async throws {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
        let sessionID = UUID()
        await activity.start(mode: .meeting, sessionID: sessionID, startedAt: Self.startDate)
        await self.waitForSleeper(in: clock)

        port.remove(try XCTUnwrap(port.requests.first?.id), state: .dismissed)
        clock.advance(by: 7)
        await self.waitForSleeper(in: clock)

        let warningSessions = scheduler.warnings
        XCTAssertEqual(warningSessions, [])
    }

    /// An owner who turns capture off gets the card removed; the eight-hour cutoff leaves it
    /// readable.
    ///
    /// ⚠ This is the assertion whose absence shipped the defect. Both paths called
    /// `activity.end(_:dismissalPolicy:)` with `.default`, so turning audio off left a card on
    /// the Lock Screen for up to four hours advertising a session that was over. The policy is
    /// invisible to every other test because they all drive the fake port, and the real policy
    /// lived inside the system port where nothing asserted it.
    func testDismissalFollowsWhoEndedTheActivity() async {
        XCTAssertEqual(ObserverActivityEndReason.owner.dismissalPolicy, .immediate)
        XCTAssertEqual(ObserverActivityEndReason.system.dismissalPolicy, .default)

        // owner stop
        let ownerClock = MockObserverClock(now: Self.startDate)
        let ownerPort = FakeObserverLiveActivityPort()
        let ownerActivity = self.makeActivity(
            clock: ownerClock,
            port: ownerPort,
            scheduler: FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        )
        let ownerSession = UUID()
        await ownerActivity.start(mode: .meeting, sessionID: ownerSession, startedAt: Self.startDate)
        await self.waitForSleeper(in: ownerClock)
        await ownerActivity.end(sessionID: ownerSession, reason: .owner)
        let ownerEnds = ownerPort.ends
        XCTAssertEqual(ownerEnds.count, 1)
        XCTAssertEqual(ownerEnds.first?.reason, .owner)

        // the app's own pre-ceiling cutoff
        let cutoffClock = MockObserverClock(now: Self.startDate)
        let cutoffPort = FakeObserverLiveActivityPort()
        let cutoffActivity = self.makeActivity(
            clock: cutoffClock,
            port: cutoffPort,
            scheduler: FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        )
        let cutoffSession = UUID()
        await cutoffActivity.start(mode: .meeting, sessionID: cutoffSession, startedAt: Self.startDate)
        await self.waitForSleeper(in: cutoffClock)
        cutoffClock.advance(by: 7)
        await self.waitForSleeper(in: cutoffClock)
        cutoffClock.advance(by: 3)
        await self.waitForEnd(in: cutoffPort)
        let cutoffEnds = cutoffPort.ends
        XCTAssertEqual(cutoffEnds.count, 1)
        XCTAssertEqual(cutoffEnds.first?.reason, .system)
    }

    func testNormalEndCancelsPendingWarningAndCutoff() async {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
        let sessionID = UUID()

        await activity.start(mode: .meeting, sessionID: sessionID, startedAt: Self.startDate)
        await self.waitForSleeper(in: clock)
        clock.advance(by: 6)
        await self.drainTasks()

        await activity.end(sessionID: sessionID, reason: .owner)
        clock.advance(by: 4)
        await self.drainTasks()

        let warningSessions = scheduler.warnings
        let endCalls = port.ends
        XCTAssertTrue(warningSessions.isEmpty)
        XCTAssertEqual(endCalls.count, 1)
    }

    func testOpenAfterCutoffRestoresStopAndOriginalTimeWithOrWithoutAlerts() async throws {
        for permission: UNAuthorizationStatus in [.authorized, .denied, .notDetermined] {
            let clock = MockObserverClock(now: Self.startDate)
            let port = FakeObserverLiveActivityPort()
            let scheduler = FakeObserverLiveActivityWarningScheduler(
                isAuthorized: SystemObserverLiveActivityWarningScheduler.allowsWarning(permission)
            )
            let activity = ObserverLiveActivity(clock: clock, port: port, warningScheduler: scheduler)
            let session = UUID()
            await activity.start(mode: .meeting, sessionID: session, startedAt: Self.startDate)
            let first = try XCTUnwrap(port.requests.first)
            await activity.recover(sessionID: session, warningID: nil)
            XCTAssertEqual(port.requests.count, 1)
            await self.waitForSleeper(in: clock)
            clock.advance(by: 26_100)
            await self.waitForSleeper(in: clock)
            XCTAssertEqual(scheduler.warnings, permission == .authorized ? [first.id] : [])
            clock.advance(by: 900)
            await self.waitForEnd(in: port)
            XCTAssertEqual(port.cards[first.id], .ended)

            port.enabled = false
            await activity.recover(sessionID: session, warningID: nil)
            XCTAssertTrue(port.liveIDs.isEmpty)
            port.enabled = true
            await activity.recover(sessionID: session, warningID: nil)
            let new = try XCTUnwrap(port.requests.last)
            XCTAssertEqual(port.requests.count, 2)
            XCTAssertEqual(port.liveIDs, [new.id])
            XCTAssertEqual(new.sessionID, session.uuidString)
            XCTAssertEqual(new.contentState, first.contentState)
            XCTAssertEqual(ObserverActivityPresentation(state: new.contentState, isStale: false), .live)
            XCTAssertGreaterThan(try XCTUnwrap(new.staleDate), clock.now())
            await activity.recover(sessionID: session, warningID: first.id)
            XCTAssertEqual(port.liveIDs, [new.id])
            XCTAssertEqual(port.requests.count, 2)
            await self.waitForSleeper(in: clock)
            clock.advance(by: 26_100)
            await self.waitForSleeper(in: clock)
            XCTAssertEqual(scheduler.warnings, permission == .authorized ? [first.id, new.id] : [])
            await activity.end(sessionID: session, reason: .owner)
            XCTAssertEqual(port.ends.last?.id, new.id)
            XCTAssertEqual(port.cards[first.id], .ended)
            XCTAssertTrue(port.liveIDs.isEmpty)
        }
    }

    func testRemovalBeforeOrAfterTheWarningCannotBecomeACutoff() async throws {
        for removed: ActivityState? in [.dismissed, .ended, nil] {
            for beforeWarning in [true, false] {
                let clock = MockObserverClock(now: Self.startDate)
                let port = FakeObserverLiveActivityPort()
                let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
                let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
                let session = UUID()
                await activity.start(mode: .meeting, sessionID: session, startedAt: Self.startDate)
                let id = try XCTUnwrap(port.requests.first?.id)
                await self.waitForSleeper(in: clock)
                if beforeWarning { scheduler.duringAuthorization = { port.remove(id, state: removed) } }
                clock.advance(by: 7)
                await self.waitForSleeper(in: clock)
                XCTAssertEqual(scheduler.warnings, beforeWarning ? [] : [id])
                if !beforeWarning { port.remove(id, state: removed) }
                await activity.recover(sessionID: session, warningID: id)
                clock.advance(by: 3)
                await self.waitForCutoff(in: port)
                await activity.recover(sessionID: session, warningID: nil)
                await activity.recover(sessionID: session, warningID: id)
                XCTAssertEqual(port.requests.count, 1)
                XCTAssertTrue(port.ends.isEmpty)
                await activity.start(mode: .meeting, sessionID: UUID(), startedAt: clock.now())
                XCTAssertEqual(port.liveIDs.count, 1)
                await activity.endAll()
            }
        }
    }

    func testCurrentWarningRenewsOnceAndCannotReplaceANewerCard() async throws {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
        let session = UUID()
        await activity.start(mode: .meeting, sessionID: session, startedAt: Self.startDate)
        await self.waitForSleeper(in: clock)
        clock.advance(by: 7)
        await self.waitForSleeper(in: clock)
        let warning = try XCTUnwrap(scheduler.warnings.first)
        port.enabled = false
        await activity.recover(sessionID: session, warningID: warning)
        XCTAssertEqual(port.liveIDs, [warning])
        port.enabled = true
        await activity.recover(sessionID: session, warningID: warning)
        await activity.recover(sessionID: session, warningID: nil)
        await activity.recover(sessionID: session, warningID: warning)
        XCTAssertEqual(port.requests.count, 2)
        let current = try XCTUnwrap(port.requests.last)
        XCTAssertEqual(port.liveIDs, [current.id])
        XCTAssertEqual(current.contentState.startedAt, Self.startDate)
        let next = UUID()
        await activity.start(mode: .meeting, sessionID: next, startedAt: clock.now())
        await activity.recover(sessionID: next, warningID: warning)
        XCTAssertEqual(port.requests.count, 3)
        await activity.endAll()
    }

    func testOpenAndWarningOnlyRestoreTheSameActiveSessionAfterAnInFlightCutoff() async throws {
        enum DuringClose: CaseIterable { case running, stopping, stopped, cleanup, replaced }
        for change in DuringClose.allCases {
            let clock = MockObserverClock(now: Self.startDate)
            let port = FakeObserverLiveActivityPort()
            let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
            let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
            let session = UUID()
            let (stream, release) = AsyncStream<Void>.makeStream()
            port.onCutoff = { for await _ in stream { break } }
            await activity.start(mode: .meeting, sessionID: session, startedAt: Self.startDate)
            await self.waitForSleeper(in: clock)
            clock.advance(by: 7)
            await self.waitForSleeper(in: clock)
            let id = try XCTUnwrap(scheduler.warnings.first)
            clock.advance(by: 3)
            await self.waitForCutoff(in: port)
            let next = UUID()
            var active = true
            let open = Task { await activity.recover(sessionID: session, warningID: nil) { active } }
            let tap = Task { await activity.recover(sessionID: session, warningID: id) { active } }
            await self.drainTasks()
            XCTAssertEqual(port.requests.count, 1)
            switch change {
            case .running: break
            case .stopping: active = false
            case .stopped: await activity.end(sessionID: session, reason: .owner)
            case .cleanup: await activity.endAll()
            case .replaced: await activity.start(mode: .meeting, sessionID: next, startedAt: clock.now())
            }
            release.finish()
            await open.value
            await tap.value
            let expected = change == .running ? session : (change == .replaced ? next : nil)
            XCTAssertEqual(port.requests.count, expected == nil ? 1 : 2)
            let live = port.requests.filter { port.liveIDs.contains($0.id) }
            XCTAssertEqual(live.map(\.sessionID), [expected?.uuidString].compactMap { $0 })
            await activity.endAll()
        }
    }

    func testEndAllUsesEachActivitiesFinalContent() async throws {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
        let sessionID = UUID()
        let contentState = ObserverActivityAttributes.ContentState(
            startedAt: Self.startDate.addingTimeInterval(-12),
            mode: ObserverMode.meeting.rawValue
        )
        try port.seed(sessionID: sessionID.uuidString, contentState: contentState)

        await activity.endAll()

        let endCalls = port.ends
        XCTAssertEqual(endCalls.count, 1)
        XCTAssertEqual(endCalls.first?.contentState, contentState)
        XCTAssertEqual(endCalls.first?.staleDate, Self.startDate)
    }

    func testNotificationsUnavailableSkipsWarningAndStillSelfEnds() async {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: false)
        let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
        let sessionID = UUID()

        await activity.start(mode: .meeting, sessionID: sessionID, startedAt: Self.startDate)
        await self.waitForSleeper(in: clock)
        clock.advance(by: 7)
        await self.waitForSleeper(in: clock)
        clock.advance(by: 3)
        await self.waitForEnd(in: port)

        let warningSessions = scheduler.warnings
        let endCalls = port.ends
        XCTAssertTrue(warningSessions.isEmpty)
        XCTAssertEqual(endCalls.count, 1)
    }
}

private extension ObserverLiveActivityCutoffTests {
    static let startDate = Date(timeIntervalSince1970: 1_713_624_000)

    func makeActivity(
        clock: MockObserverClock,
        port: FakeObserverLiveActivityPort,
        scheduler: FakeObserverLiveActivityWarningScheduler
    ) -> ObserverLiveActivity {
        ObserverLiveActivity(
            clock: clock,
            policy: ObserverLiveActivityCutoffPolicy(
                maximumActivityDuration: .seconds(10),
                warningLeadTime: .seconds(3),
                skipWarningWhenNotificationsAreUnavailable: true
            ),
            port: port,
            warningScheduler: scheduler
        )
    }

    func waitForSleeper(in clock: MockObserverClock) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if clock.pendingSleeperCount > 0 {
                return
            }
            await Task.yield()
        }
        XCTFail("Expected cutoff task to begin sleeping")
    }

    func waitForCutoff(in port: FakeObserverLiveActivityPort) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if port.cutoffAttempts > 0 { return }
            await Task.yield()
        }
        XCTFail("Expected the cutoff check")
    }

    func waitForEnd(in port: FakeObserverLiveActivityPort) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if !port.ends.isEmpty { return }
            await Task.yield()
        }
        XCTFail("Expected the card to be ended")
    }

    func drainTasks() async {
        for _ in 0..<10 {
            await Task.yield()
        }
    }
}

@MainActor
private final class FakeObserverLiveActivityPort: ObserverLiveActivityPort {
    struct Request {
        let id: String
        let sessionID: String
        let contentState: ObserverActivityAttributes.ContentState
        let staleDate: Date?
    }

    struct EndCall {
        let id: String
        let sessionID: String
        let contentState: ObserverActivityAttributes.ContentState
        let staleDate: Date?
        let reason: ObserverActivityEndReason
    }

    var enabled = true
    var onCutoff: (() async -> Void)?
    private(set) var cutoffAttempts = 0
    private(set) var cards: [String: ActivityState] = [:]
    private(set) var requests: [Request] = []
    private(set) var ends: [EndCall] = []
    var liveIDs: Set<String> { Set(self.cards.filter { $0.value == .active }.keys) }

    func request(
        attributes: ObserverActivityAttributes,
        content: ActivityContent<ObserverActivityAttributes.ContentState>
    ) throws -> String {
        guard self.enabled else { throw CocoaError(.userCancelled) }
        let id = UUID().uuidString
        self.cards[id] = .active
        self.requests.append(Request(id: id, sessionID: attributes.sessionID,
                                     contentState: content.state, staleDate: content.staleDate))
        return id
    }

    func isLive(_ id: String) -> Bool { self.cards[id] == .active }

    func remove(_ id: String, state: ActivityState?) {
        self.cards[id] = state
    }

    func end(
        sessionID: String, cardID: String?, staleDate: Date,
        reason: ObserverActivityEndReason, closedWhileOn: Bool
    ) async -> Bool {
        if closedWhileOn { self.cutoffAttempts += 1 }
        guard let card = self.requests.first(where: {
            $0.sessionID == sessionID && (cardID == nil || $0.id == cardID)
        }), !closedWhileOn || self.isLive(card.id) else { return false }
        if closedWhileOn { await self.onCutoff?() }
        var state = card.contentState
        state.closedWhileOn = closedWhileOn ? true : nil
        self.cards[card.id] = reason == .owner ? .dismissed : .ended
        self.ends.append(EndCall(id: card.id, sessionID: sessionID, contentState: state,
                                 staleDate: staleDate, reason: reason))
        return true
    }

    func endAll(staleDate: Date, reason: ObserverActivityEndReason) async {
        for card in self.requests where self.isLive(card.id) {
            _ = await self.end(sessionID: card.sessionID, cardID: card.id, staleDate: staleDate,
                               reason: reason, closedWhileOn: false)
        }
    }

    func seed(sessionID: String, contentState: ObserverActivityAttributes.ContentState) throws {
        _ = try self.request(attributes: .init(sessionID: sessionID), content: .init(state: contentState, staleDate: nil))
    }
}

@MainActor
private final class FakeObserverLiveActivityWarningScheduler: ObserverLiveActivityWarningScheduling {
    let authorized: Bool
    var duringAuthorization: (() -> Void)?
    private(set) var warnings: [String] = []

    init(isAuthorized: Bool) {
        self.authorized = isAuthorized
    }

    @MainActor
    func isAuthorizedForAlerts() async -> Bool {
        self.duringAuthorization?()
        return self.authorized
    }

    @MainActor
    func scheduleWarning(for cardID: String) async {
        self.warnings.append(cardID)
    }
}
