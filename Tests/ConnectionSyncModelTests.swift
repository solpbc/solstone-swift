// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Observation
import XCTest

/// The runner around `ConnectionPresenter`: it reacts to input changes without waiting for a
/// tick, and wakes for the presenter's own deadlines. The timing rules themselves are in
/// `ConnectionPresenterTests`.
@MainActor
final class ConnectionSyncModelTests: XCTestCase {
    func testWindowlessLaunchTracksInputsButWaitsForActivationToRunTimers() async {
        let clock = MockObserverClock()
        let box = ObservableInputBox(Self.connected(heard: clock.now()))
        var samples = 0
        let model = ConnectionSyncModel(clock: clock) {
            samples += 1
            return box.inputs
        }
        let task = model.startParked()
        XCTAssertFalse(model.isJournalReachableNow)
        await Self.drain { samples > 1 }
        // Move past the launch grace while the timer is still parked.
        clock.advance(by: 1)
        box.inputs = Self.inputs(tunnelState: .error(.muxTeardown), reconnectCountdown: 1)
        await Self.drain { model.status == .reconnecting }
        XCTAssertEqual(model.status, .reconnecting)
        XCTAssertEqual(clock.pendingSleeperCount, 0)
        XCTAssertFalse(model.statusIsCurrent)
        model.setInBackground(false)
        await Self.drainUntilPendingSleeperCount(1, in: clock)
        clock.advance(by: 1)
        await Self.drain { model.statusIsCurrent }
        XCTAssertTrue(model.statusIsCurrent)
        await Self.cancel(task, advancing: clock)
    }

    func testAHardDropPublishesOnTheInputChangeWithoutAClockAdvance() async {
        let clock = MockObserverClock()
        let box = ObservableInputBox(Self.connected(heard: clock.now()))
        let model = ConnectionSyncModel(clock: clock) { box.inputs }
        XCTAssertEqual(model.status, .connectedIdle)
        let task = Task { await model.run() }
        await Self.drainUntilPendingSleeperCount(1, in: clock)

        clock.advance(by: 1)
        await Self.drainUntilPendingSleeperCount(1, in: clock)
        box.inputs = Self.inputs(tunnelState: .error(.muxTeardown), reconnectCountdown: 1)
        await Self.drain { model.status == .reconnecting }

        XCTAssertEqual(model.status, .reconnecting)
        await Self.cancel(task, advancing: clock)
    }

    func testTheTimerWithdrawsConnectedWhenTheLeaseRunsOut() async {
        let clock = MockObserverClock()
        let heard = clock.now()
        let model = ConnectionSyncModel(clock: clock) { Self.connected(heard: heard) }
        XCTAssertEqual(model.status, .connectedIdle)
        let task = Task { await model.run() }

        for _ in 0..<11 {
            await Self.drainUntilPendingSleeperCount(1, in: clock)
            clock.advance(by: 1)
        }
        await Self.drain { model.status != .connectedIdle }

        XCTAssertEqual(model.status, .unreachable)
        await Self.cancel(task, advancing: clock)
    }

    /// Nothing reads the status while the app is in the background, so the once-a-second
    /// timer stops there and starts again on the way back.
    func testTheTimerStopsInTheBackgroundAndResumesOnReturn() async {
        let clock = MockObserverClock()
        let box = ObservableInputBox(Self.connected(heard: clock.now()))
        let model = ConnectionSyncModel(clock: clock) { box.inputs }
        let task = Task { await model.run() }
        await Self.drainUntilPendingSleeperCount(1, in: clock)

        model.setInBackground(true)
        // The sleep in progress ends; no other starts.
        clock.advance(by: 1)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(clock.pendingSleeperCount, 0)

        // An input change is still seen at once.
        box.inputs = Self.inputs(tunnelState: .error(.muxTeardown), reconnectCountdown: 1)
        await Self.drain { model.status == .reconnecting }
        XCTAssertEqual(model.status, .reconnecting)

        model.setInBackground(false)
        await Self.drainUntilPendingSleeperCount(1, in: clock)
        XCTAssertEqual(clock.pendingSleeperCount, 1)
        await Self.cancel(task, advancing: clock)
    }

    /// Parked in the background, the shown status can outlive the journal going quiet. Nothing
    /// that acts on reachability may read that status as reachable until a foreground step.
    func testAParkedStatusIsNotReadAsReachable() async {
        let clock = MockObserverClock()
        let heard = clock.now()
        let box = ObservableInputBox(Self.connected(heard: heard))
        let model = ConnectionSyncModel(clock: clock) { box.inputs }
        let task = Task { await model.run() }
        await Self.drainUntilPendingSleeperCount(1, in: clock)
        XCTAssertTrue(model.isJournalReachableNow)

        model.setInBackground(true)
        // The sleep in progress ends while the journal is still fresh; then the timer parks.
        clock.advance(by: 1)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(clock.pendingSleeperCount, 0)
        clock.advance(by: 60)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.status, .connectedIdle, "parked: the shown status is not re-derived")
        XCTAssertFalse(model.isJournalReachableNow)

        model.setInBackground(false)
        XCTAssertFalse(model.isJournalReachableNow, "not current again until a foreground step")
        box.inputs = Self.connected(heard: clock.now())
        await Self.drain { model.isJournalReachableNow }
        XCTAssertTrue(model.isJournalReachableNow)
        await Self.cancel(task, advancing: clock)
    }

    func testCancellingInTheBackgroundEndsTheRun() async {
        let clock = MockObserverClock()
        let model = ConnectionSyncModel(clock: clock) { Self.connected(heard: clock.now()) }
        let task = Task { await model.run() }
        await Self.drainUntilPendingSleeperCount(1, in: clock)
        model.setInBackground(true)
        clock.advance(by: 1)
        await Self.drain { clock.pendingSleeperCount == 0 }
        await Self.cancel(task, advancing: clock)
    }

    func testForegroundHoldsTheLastStateWhileAFreshProbeAnswers() {
        let clock = MockObserverClock()
        let box = InputBox(Self.connected(heard: clock.now()))
        let model = ConnectionSyncModel(clock: clock) { box.inputs }
        XCTAssertEqual(model.status, .connectedIdle)

        clock.advance(by: 60)
        model.noteForeground()
        XCTAssertEqual(model.status, .connectedIdle)

        box.inputs = Self.connected(heard: clock.now())
        model.noteForeground()
        XCTAssertEqual(model.status, .connectedIdle)
    }

    func testRefreshNowShowsASeededStateWithoutHolding() {
        let clock = MockObserverClock()
        let box = InputBox(Self.inputs(tunnelState: .disconnected))
        let model = ConnectionSyncModel(clock: clock) { box.inputs }
        XCTAssertEqual(model.status, .connecting)

        model.refreshNow()
        XCTAssertEqual(model.status, .offline)

        box.inputs = Self.connected(heard: clock.now())
        model.refreshNow()
        XCTAssertEqual(model.status, .connectedIdle)
    }

    func testSyncingLingerIsPublishedForThePill() async {
        let clock = MockObserverClock()
        let box = ObservableInputBox(Self.connected(heard: clock.now(), confirmedTransferCount: 1, captureBacklog: 1))
        let model = ConnectionSyncModel(clock: clock) { box.inputs }
        let task = Task { await model.run() }
        await Self.drainUntilPendingSleeperCount(1, in: clock)

        box.inputs = Self.connected(heard: clock.now(), confirmedTransferCount: 0, captureBacklog: 0)
        await Self.drain { model.syncingLingers }
        XCTAssertTrue(model.syncingLingers)

        await Self.drainUntilPendingSleeperCount(1, in: clock)
        clock.advance(by: 1.5)
        await Self.drain { !model.syncingLingers }
        XCTAssertFalse(model.syncingLingers)

        await Self.cancel(task, advancing: clock)
    }

    func testCompletedTransferThroughputDecaysToCalmWaitingAfterByteWindow() async {
        let clock = MockObserverClock()
        let mirror = TransferStatusMirror()
        var window = TransferByteWindow()
        let t0 = clock.now()
        window.noteDelivered(bytes: 15_000, at: t0)
        mirror.apply(snapshot: TransferStatusSnapshot(
            counters: TransferCounters(queuedCount: 1, attentionCount: 0, inFlightCount: 0, deliveredCount: 1, droppedCount: 0),
            paused: false,
            policyPaused: false,
            backoffPendingCount: 1,
            soonestNextAttemptAt: t0.addingTimeInterval(60),
            endpointHeld: false,
            lastEventSummary: "delivered",
            lastUpdatedAt: t0,
            sources: [:],
            aggregateBytesPerSecond: window.bytesPerSecond(now: t0),
            aggregateByteWindow: window
        ))

        let model = ConnectionSyncModel(clock: clock) {
            Self.connected(
                heard: clock.now(),
                recentBytesPerSecond: aggregateTransferBytesPerSecond(mirror: mirror, now: clock.now()),
                captureBacklog: mirror.queuedCount
            )
        }
        XCTAssertEqual(model.status, .connectedTransferring)
        XCTAssertEqual(
            HomeStatusPillState.resolve(
                isPaired: true,
                status: model.status,
                hasBacklog: true,
                isStalled: false,
                awaitingMarkConfirmation: false
            ),
            .syncing
        )

        let task = Task { await model.run() }
        await Self.drainUntilPendingSleeperCount(1, in: clock)
        clock.advance(by: TransferByteWindow.windowSeconds + 1)
        await Self.drain { model.status == .connectedWaiting }

        XCTAssertEqual(aggregateTransferBytesPerSecond(mirror: mirror, now: clock.now()), 0)
        XCTAssertEqual(model.status, .connectedWaiting)
        XCTAssertEqual(
            HomeStatusPillState.resolve(
                isPaired: true,
                status: model.status,
                hasBacklog: true,
                isStalled: false,
                awaitingMarkConfirmation: false
            ),
            .waiting
        )

        await Self.cancel(task, advancing: clock)
    }

    // MARK: - helpers

    private static func drainUntilPendingSleeperCount(_ count: Int, in clock: MockObserverClock) async {
        await self.drain { clock.pendingSleeperCount >= count }
    }

    /// Bounded by time, not yields: the model's tasks run on a shared pool, which a busy host can starve.
    private static func drain(until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    private static func cancel(_ task: Task<Void, Never>, advancing clock: MockObserverClock) async {
        task.cancel()
        clock.advance(by: 10)
        await task.value
    }

    private final class InputBox {
        var inputs: ConnectionSyncInputs

        init(_ inputs: ConnectionSyncInputs) {
            self.inputs = inputs
        }
    }

    @Observable
    final class ObservableInputBox {
        var inputs: ConnectionSyncInputs

        init(_ inputs: ConnectionSyncInputs) {
            self.inputs = inputs
        }
    }

    private static func connected(
        heard: Date,
        confirmedTransferCount: Int = 0,
        recentBytesPerSecond: Double = 0,
        captureBacklog: Int = 0
    ) -> ConnectionSyncInputs {
        self.inputs(
            tunnelState: .connected(localPort: 42, via: .lan),
            confirmedTransferCount: confirmedTransferCount,
            recentBytesPerSecond: recentBytesPerSecond,
            backlogPending: captureBacklog,
            lastHeardAt: heard,
            captureBacklog: captureBacklog
        )
    }

    private static func inputs(
        tunnelState: TunnelState,
        reconnectCountdown: Int? = nil,
        isNetworkSatisfied: Bool? = true,
        confirmedTransferCount: Int = 0,
        recentBytesPerSecond: Double = 0,
        backlogPending: Int = 0,
        lastHeardAt: Date? = nil,
        captureBacklog: Int = 0
    ) -> ConnectionSyncInputs {
        ConnectionSyncInputs(
            tunnelState: tunnelState,
            reconnectCountdown: reconnectCountdown,
            isNetworkSatisfied: isNetworkSatisfied,
            confirmedTransferCount: confirmedTransferCount,
            recentBytesPerSecond: recentBytesPerSecond,
            backlogPending: backlogPending,
            backlogFailed: 0,
            lastHeardAt: lastHeardAt,
            captureBacklog: captureBacklog
        )
    }
}
