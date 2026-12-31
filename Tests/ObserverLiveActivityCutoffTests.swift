// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import ActivityKit
import Foundation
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
        let warningsBeforeLead = await scheduler.warningSessions()
        let endsBeforeLead = await port.endCalls()
        XCTAssertTrue(warningsBeforeLead.isEmpty)
        XCTAssertTrue(endsBeforeLead.isEmpty)

        clock.advance(by: 1)
        await self.waitForSleeper(in: clock)
        let warningSessions = await scheduler.warningSessions()
        let endsBeforeCutoff = await port.endCalls()
        XCTAssertEqual(warningSessions, [sessionID])
        XCTAssertTrue(endsBeforeCutoff.isEmpty)

        clock.advance(by: 3)
        await self.waitForEnd(in: port)

        let endCalls = await port.endCalls()
        XCTAssertEqual(endCalls.count, 1)
        XCTAssertEqual(endCalls.first?.sessionID, sessionID.uuidString)
        XCTAssertEqual(endCalls.first?.contentState.startedAt, Self.startDate)
        XCTAssertEqual(endCalls.first?.contentState.mode, ObserverMode.meeting.rawValue)
        XCTAssertEqual(endCalls.first?.staleDate, clock.now())
        XCTAssertEqual(endCalls.first?.contentState.closedWhileOn, true, "audio went on, so the card can't say it ended")
    }

    /// iOS must not call the card over in the moment before our own last content arrives, and its limit is eight hours.
    func testTheCardOutlastsOurCutoffAndNotTheLimit() async throws {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let activity = ObserverLiveActivity(
            clock: clock, port: port, warningScheduler: FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        )
        await activity.start(mode: .meeting, sessionID: UUID(), startedAt: Self.startDate)

        let request = await port.requests().first
        let staleDate = try XCTUnwrap(request?.staleDate)
        let cutoff = ObserverLiveActivityCutoffPolicy.default.maximumActivityDuration.components.seconds
        XCTAssertGreaterThan(staleDate.timeIntervalSince(Self.startDate), TimeInterval(cutoff))
        XCTAssertLessThan(staleDate.timeIntervalSince(Self.startDate), 8 * 3600)
        XCTAssertNil(request?.contentState.closedWhileOn)
        await activity.endAll()
    }

    func testAudioThatEndsAfterTheCardClosedSaysItEnded() async {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let activity = self.makeActivity(
            clock: clock, port: port, scheduler: FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        )
        let sessionID = UUID()
        await port.seed(sessionID: sessionID.uuidString, contentState: ObserverActivityAttributes.ContentState(
            startedAt: Self.startDate, mode: ObserverMode.meeting.rawValue, closedWhileOn: true
        ))

        await activity.end(sessionID: sessionID, reason: .system)

        let endCalls = await port.endCalls()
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

    func testACardTheOwnerSwipedAwayGetsNoWarning() async {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
        let sessionID = UUID()
        await activity.start(mode: .meeting, sessionID: sessionID, startedAt: Self.startDate)
        await self.waitForSleeper(in: clock)

        await port.dismiss(sessionID: sessionID.uuidString)
        clock.advance(by: 7)
        await self.waitForSleeper(in: clock)

        let warningSessions = await scheduler.warningSessions()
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
        let ownerEnds = await ownerPort.endCalls()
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
        let cutoffEnds = await cutoffPort.endCalls()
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

        let warningSessions = await scheduler.warningSessions()
        let endCalls = await port.endCalls()
        XCTAssertTrue(warningSessions.isEmpty)
        XCTAssertEqual(endCalls.count, 1)
    }

    func testRearmCreatesFreshActivityWithOriginalStartAnchor() async {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
        let sessionID = UUID()

        await activity.start(mode: .voiceMemo, sessionID: sessionID, startedAt: Self.startDate)
        await activity.end(sessionID: sessionID, reason: .owner)
        clock.advance(by: 1)
        await activity.start(mode: .voiceMemo, sessionID: sessionID, startedAt: Self.startDate)

        let requests = await port.requests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map(\.contentState.startedAt), [Self.startDate, Self.startDate])
        XCTAssertEqual(requests.map(\.contentState.mode), [ObserverMode.voiceMemo.rawValue, ObserverMode.voiceMemo.rawValue])
    }

    func testEndAllUsesEachActivitiesFinalContent() async {
        let clock = MockObserverClock(now: Self.startDate)
        let port = FakeObserverLiveActivityPort()
        let scheduler = FakeObserverLiveActivityWarningScheduler(isAuthorized: true)
        let activity = self.makeActivity(clock: clock, port: port, scheduler: scheduler)
        let sessionID = UUID()
        let contentState = ObserverActivityAttributes.ContentState(
            startedAt: Self.startDate.addingTimeInterval(-12),
            mode: ObserverMode.meeting.rawValue
        )
        await port.seed(sessionID: sessionID.uuidString, contentState: contentState)

        await activity.endAll()

        let endCalls = await port.endCalls()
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

        let warningSessions = await scheduler.warningSessions()
        let endCalls = await port.endCalls()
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
        for _ in 0..<100 {
            if clock.pendingSleeperCount > 0 {
                return
            }
            await Task.yield()
        }
        XCTFail("Expected cutoff task to begin sleeping")
    }

    func waitForEnd(in port: FakeObserverLiveActivityPort) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await !port.endCalls().isEmpty { return }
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

private actor FakeObserverLiveActivityPort: ObserverLiveActivityPort {
    struct Request: Equatable, Sendable {
        let sessionID: String
        let contentState: ObserverActivityAttributes.ContentState
        let staleDate: Date?
    }

    struct EndCall: Equatable, Sendable {
        let sessionID: String
        let contentState: ObserverActivityAttributes.ContentState
        let staleDate: Date?
        let reason: ObserverActivityEndReason
    }

    private var activities: [String: ActivityContent<ObserverActivityAttributes.ContentState>] = [:]
    private var recordedRequests: [Request] = []
    private var recordedEndCalls: [EndCall] = []

    func request(
        attributes: ObserverActivityAttributes,
        content: ActivityContent<ObserverActivityAttributes.ContentState>
    ) async throws {
        self.activities[attributes.sessionID] = content
        self.recordedRequests.append(Request(
            sessionID: attributes.sessionID,
            contentState: content.state,
            staleDate: content.staleDate
        ))
    }

    func content(
        sessionID: String
    ) async -> ActivityContent<ObserverActivityAttributes.ContentState>? {
        self.activities[sessionID]
    }

    func isShowing(sessionID: String) async -> Bool {
        self.activities[sessionID] != nil
    }

    func dismiss(sessionID: String) {
        self.activities.removeValue(forKey: sessionID)
    }

    func end(
        sessionID: String,
        content: ActivityContent<ObserverActivityAttributes.ContentState>,
        reason: ObserverActivityEndReason
    ) async {
        self.activities.removeValue(forKey: sessionID)
        self.recordedEndCalls.append(EndCall(
            sessionID: sessionID,
            contentState: content.state,
            staleDate: content.staleDate,
            reason: reason
        ))
    }

    func endAll(staleDate: Date, reason: ObserverActivityEndReason) async {
        for (sessionID, content) in self.activities {
            self.recordedEndCalls.append(EndCall(
                sessionID: sessionID,
                contentState: content.state,
                staleDate: staleDate,
                reason: reason
            ))
        }
        self.activities.removeAll()
    }

    func seed(sessionID: String, contentState: ObserverActivityAttributes.ContentState) {
        self.activities[sessionID] = ActivityContent(state: contentState, staleDate: nil)
    }

    func requests() -> [Request] {
        self.recordedRequests
    }

    func endCalls() -> [EndCall] {
        self.recordedEndCalls
    }
}

private actor FakeObserverLiveActivityWarningScheduler: ObserverLiveActivityWarningScheduling {
    private let authorized: Bool
    private var recordedWarningSessions: [UUID] = []

    init(isAuthorized: Bool) {
        self.authorized = isAuthorized
    }

    func isAuthorizedForAlerts() async -> Bool {
        self.authorized
    }

    func scheduleWarning(for sessionID: UUID) async {
        self.recordedWarningSessions.append(sessionID)
    }

    func warningSessions() -> [UUID] {
        self.recordedWarningSessions
    }
}
