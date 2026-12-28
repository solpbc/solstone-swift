// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import CoreMedia
import Foundation
import XCTest

/// Screen never stays on "setting up" past its deadline, and the export says what the broadcast
/// extension last did. Measured on a device: an earlier session's runtime was on disk, nothing of
/// the new attempt reached the app, and it read "waiting for the system sheet" for twenty minutes
/// under a live red pill.
@MainActor
final class ScreencastStartingResolutionTests: XCTestCase {
    private var tempDirectory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var clock: MockObserverClock!

    override func setUp() {
        super.setUp()
        self.suiteName = "app.solstone.swift.tests.\(UUID().uuidString)"
        self.defaults = UserDefaults(suiteName: self.suiteName)
        self.tempDirectory = URL(fileURLWithPath: "/var/tmp")
            .appendingPathComponent("screencast_starting_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        self.clock = MockObserverClock(now: Date(timeIntervalSince1970: 1_780_480_800))
    }

    override func tearDown() {
        if let tempDirectory = self.tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        if let suiteName = self.suiteName {
            self.defaults?.removePersistentDomain(forName: suiteName)
        }
        self.defaults = nil
        self.clock = nil
        super.tearDown()
    }

    private final class StartAssertion: BackgroundTaskAsserting {
        var allowed = true
        var ends = 0
        var expire: (@MainActor () -> Void)?
        func begin(expirationHandler: @escaping @MainActor () -> Void) -> Bool {
            self.expire = expirationHandler
            return self.allowed
        }
        func end() { self.ends += 1 }
    }

    private var captured: Bool? = false

    private func makeHarness(assertion: StartAssertion = StartAssertion()) -> (engine: MobileSegmentEngine, manager: ScreencastManager) {
        let store = MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment", isDirectory: true))
        let uploader = MobileSegmentUploader(store: store, clock: self.clock)
        let engine = MobileSegmentEngine(uploader: uploader, clock: self.clock)
        let manager = ScreencastManager(
            engine: engine,
            uploader: uploader,
            clock: self.clock,
            defaults: self.defaults,
            rootURLProvider: { self.tempDirectory },
            systemCapture: { self.captured },
            startAssertion: assertion,
            darwin: StubScreencastDarwin()
        )
        return (engine, manager)
    }

    private func runtime(
        sessionID: UUID,
        state: MobileSegmentScreencastRuntimeState,
        startedAt: Date,
        lastSeenAt: Date,
        segmentID: UUID? = nil,
        revision: Int64 = 1
    ) -> MobileSegmentScreencastRuntimeRecord {
        MobileSegmentScreencastRuntimeRecord(
            revision: revision,
            sessionID: sessionID,
            state: state,
            startedAt: startedAt,
            lastSeenAt: lastSeenAt,
            currentSegmentID: segmentID,
            currentHandoffRevision: nil,
            acceptedFrameCount: 0,
            droppedFrameCount: 0
        )
    }

    private func write(_ runtime: MobileSegmentScreencastRuntimeRecord) throws {
        let url = MobileSegmentScreencastPaths.url(root: self.tempDirectory, relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        try MobileSegmentScreencastJSONStore.write(runtime, to: url)
    }

    private func write(_ heartbeat: MobileSegmentScreencastHeartbeat) throws {
        let url = MobileSegmentScreencastPaths.url(root: self.tempDirectory, relativePath: MobileSegmentScreencastPaths.heartbeatRelativePath())
        try MobileSegmentScreencastJSONStore.write(heartbeat, to: url)
    }

    private var events: JournalEventStore {
        JournalEventStore(rootURL: JournalEventStore.directory(inAppGroupRoot: self.tempDirectory))
    }

    /// The event store is written off the main actor.
    private func eventSection(containing needle: String) async -> String {
        let deadline = ContinuousClock.now + .seconds(2)
        var section = self.events.diagnosticSection(now: self.clock.now())
        while !section.contains(needle), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            section = self.events.diagnosticSection(now: self.clock.now())
        }
        return section
    }

    func testPickerReturnBeforeCountdownDoesNotCancelAndTimerAloneCannotConfirmVideo() async throws {
        let (_, manager) = self.makeHarness()
        manager.beginStarting()
        await manager.reconcileScreencast(reason: .foreground)
        guard case .starting = manager.state else { return XCTFail("cancelled during countdown") }
        let session = UUID()
        let segment = UUID()
        let start = self.clock.now()
        try self.write(self.runtime(sessionID: session, state: .writerOpen, startedAt: start, lastSeenAt: start, segmentID: segment))
        try writeLiveness(root: self.tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: start, acceptedFrameCount: 0)
        await manager.reconcileScreencast(reason: .darwinNotification)
        guard case .starting = manager.state else { return XCTFail("timer alone confirmed screen") }
        self.clock.advance(by: 21)
        try writeLiveness(root: self.tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: self.clock.now(), acceptedFrameCount: 0)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .needsAttention(.noVideo))
        try writeLiveness(root: self.tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: self.clock.now(), acceptedFrameCount: 1)
        XCTAssertTrue(manager.watchdogNeedsReconcile())
        await manager.reconcileScreencast(reason: .livenessWatchdog)
        guard case .active(let current, _, _) = manager.state else { return XCTFail("missed first video in liveness") }
        XCTAssertEqual(current, session)
    }

    func testDelayedLaunchWithNoFramesStaysVisibleAfterStop() async throws {
        let (_, manager) = self.makeHarness()
        for awake in [true, false] {
            manager.beginStarting()
            self.clock.advance(by: 4)
            let id = UUID()
            let segment = UUID()
            let launched = self.clock.now()
            self.clock.advance(by: 16)
            if awake {
                try self.write(self.runtime(sessionID: id, state: .writerOpen, startedAt: launched, lastSeenAt: launched, segmentID: segment))
                try writeLiveness(root: self.tempDirectory, sessionID: id, segmentID: segment, lastSeenAt: self.clock.now(), acceptedFrameCount: 0)
                await manager.reconcileScreencast(reason: .startingTimeout)
                XCTAssertEqual(manager.state, .needsAttention(.noVideo))
            }
            self.clock.advance(by: 1)
            var stopped = self.runtime(sessionID: id, state: .finalized, startedAt: launched, lastSeenAt: self.clock.now(), segmentID: segment)
            stopped.sessionHasVideo = false
            try self.write(stopped)
            await manager.reconcileScreencast(reason: .foreground)
            XCTAssertEqual(manager.state, .needsAttention(.noVideo))
        }
        manager.beginStarting()
        self.clock.advance(by: 21)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .off)
    }

    func testStoppedSessionIsOffImmediatelyEvenAfterUploadMovedItsFile() async throws {
        let store = MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment"))
        let uploader = MobileSegmentUploader(store: store, clock: self.clock)
        let engine = MobileSegmentEngine(uploader: uploader, clock: self.clock)
        let manager = ScreencastManager(
            engine: engine, uploader: uploader, clock: self.clock, defaults: self.defaults,
            rootURLProvider: { self.tempDirectory }, darwin: StubScreencastDarwin()
        )
        let id = UUID()
        let handoff = try await engine.startScreencast(at: self.clock.now(), sessionID: id)
        manager.state = .active(sessionID: id, segmentID: handoff.segmentID, startedAt: self.clock.now())
        let file = uploader.activeScreencastURL(segmentID: handoff.segmentID)
        try writeFragmentedMovie(to: file)
        self.clock.advance(by: 3)
        await uploader.finalizeActiveSegment(segmentID: handoff.segmentID, endedAt: self.clock.now())
        XCTAssertEqual(uploader.screencastResolution(segmentID: handoff.segmentID)?.state, .finalizedArtifact)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try self.write(self.runtime(sessionID: id, state: .finalized, startedAt: handoff.startedAt, lastSeenAt: self.clock.now(), segmentID: handoff.segmentID))
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .off)
        XCTAssertFalse(engine.currentScreencastSources.contains(.screencast))
    }

    func testPriorFailureCannotConsumeNewStartAndMissedFirstFrameWakeRecovers() async throws {
        let assertion = StartAssertion()
        let (_, manager) = self.makeHarness(assertion: assertion)
        let start = self.clock.now()
        try self.write(self.runtime(sessionID: UUID(), state: .failed, startedAt: start, lastSeenAt: start))
        manager.notePickerWillOpen()
        self.captured = true
        manager.receiveScenePhase(.background)
        assertion.expire?()
        XCTAssertEqual(assertion.ends, 1)
        await manager.reconcileScreencast(reason: .foreground)
        guard case .starting = manager.state else { return XCTFail("old failure consumed the next start") }
        self.clock.advance(by: 21)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
        XCTAssertEqual(assertion.ends, 1)

        let id = UUID()
        let segment = UUID()
        var live = self.runtime(sessionID: id, state: .writerOpen, startedAt: start, lastSeenAt: self.clock.now(), segmentID: segment)
        live.sessionHasVideo = true
        try self.write(live)
        try writeLiveness(root: self.tempDirectory, sessionID: id, segmentID: segment, lastSeenAt: self.clock.now())
        XCTAssertTrue(manager.watchdogNeedsReconcile())
        await manager.reconcileScreencast(reason: .livenessWatchdog)
        guard case .active(let active, _, _) = manager.state else { return XCTFail("missed late video") }
        XCTAssertEqual(active, id)
    }

    func testDeniedBackgroundTimeAndEmptyFinalWindowUseEvidenceForTheWholeSession() async throws {
        let assertion = StartAssertion()
        assertion.allowed = false
        let (engine, manager) = self.makeHarness(assertion: assertion)
        let start = self.clock.now()
        for recorded in [false, true] {
            manager.beginStarting()
            manager.receiveScenePhase(.background)
            let id = UUID()
            _ = try await engine.startScreencast(at: self.clock.now(), sessionID: id)
            self.clock.advance(by: 305)
            var stopped = self.runtime(sessionID: id, state: .finalized, startedAt: self.clock.now().addingTimeInterval(-5), lastSeenAt: self.clock.now())
            stopped.launchedAt = start
            stopped.sessionHasVideo = recorded
            try self.write(stopped)
            self.clock.advance(by: 30)
            await manager.reconcileScreencast(reason: .foreground)
            XCTAssertFalse(engine.currentScreencastSources.contains(.screencast))
            XCTAssertEqual(manager.state, recorded ? .off : .needsAttention(.noVideo))
        }
        XCTAssertEqual(assertion.ends, 0)
    }

    func testEmptyWriterDeathAfterDeadlineDropsOnlyScreen() async throws {
        let (engine, manager) = self.makeHarness()
        try await engine.startLocation(tier: .balanced, accuracy: .full)
        let id = UUID()
        let start = self.clock.now()
        manager.beginStarting()
        let held = try await engine.startScreencast(at: start, sessionID: id)
        let segment = held.segmentID
        try self.write(self.runtime(sessionID: id, state: .writerOpen, startedAt: start, lastSeenAt: start, segmentID: segment))
        self.clock.advance(by: 21)
        try writeLiveness(root: self.tempDirectory, sessionID: id, segmentID: segment, lastSeenAt: self.clock.now(), acceptedFrameCount: 0)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .needsAttention(.noVideo))
        XCTAssertFalse(manager.watchdogNeedsReconcile())
        self.clock.advance(by: 15)
        XCTAssertTrue(manager.watchdogNeedsReconcile())
        await manager.reconcileScreencast(reason: .livenessWatchdog)
        XCTAssertEqual(engine.currentScreencastSources, [.location])
        XCTAssertFalse(manager.watchdogNeedsReconcile())
    }

    private final class BlockingMove: FileManager, @unchecked Sendable {
        var blocked = true
        var attempts = 0
        override func moveItem(at srcURL: URL, to dstURL: URL) throws {
            if srcURL.lastPathComponent == "screen.mp4.part" {
                self.attempts += 1
                if self.blocked { throw CocoaError(.fileWriteNoPermission) }
            }
            try super.moveItem(at: srcURL, to: dstURL)
        }
    }

    func testFailedMovieMoveStaysRetryableInFinalizeAndReconcile() async throws {
        let files = BlockingMove()
        let store = MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment"), fileManager: files)
        let uploader = MobileSegmentUploader(store: store, clock: self.clock)
        let engine = MobileSegmentEngine(uploader: uploader, clock: self.clock)
        let handoff = try await engine.startScreencast(at: self.clock.now(), sessionID: UUID())
        let id = handoff.segmentID
        let active = store.segmentDirectoryURL(.active, segmentID: id)
        let part = MobileSegmentScreencastPaths.screenPartURL(inSegmentDirectory: active)
        try writeFragmentedMovie(to: part)
        let bytes = try Data(contentsOf: part)
        self.clock.advance(by: 25)
        await uploader.finalizeActiveSegment(segmentID: id, endedAt: self.clock.now())
        try await uploader.reconcileActiveSegments()
        XCTAssertEqual(files.attempts, 2)
        XCTAssertFalse(try store.readManifest(in: active).screencast.state.isTerminal)
        XCTAssertEqual(try Data(contentsOf: part), bytes)
        let manager = ScreencastManager(
            engine: engine, uploader: uploader, clock: self.clock, defaults: self.defaults,
            rootURLProvider: { self.tempDirectory }, darwin: StubScreencastDarwin()
        )
        let diagnostic = ScreencastFixtures.diagnostic(sessionID: handoff.sessionID, reason: .writerFailure, segmentID: id)
        try MobileSegmentScreencastJSONStore.write(diagnostic, to: MobileSegmentScreencastPaths.screenDiagnosticURL(inSegmentDirectory: active))
        try self.write(self.runtime(sessionID: handoff.sessionID, state: .failed, startedAt: handoff.startedAt, lastSeenAt: self.clock.now(), segmentID: id))
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .needsAttention(.finalizeFailed))
        XCTAssertFalse(engine.currentScreencastSources.contains(.screencast))
        XCTAssertFalse(try store.readManifest(in: active).screencast.state.isTerminal)
        XCTAssertEqual(try Data(contentsOf: part), bytes)
        let beforeRetry = files.attempts
        files.blocked = false
        await manager.reconcileScreencast(reason: .foreground)
        await manager.reconcileScreencast(reason: .foreground)
        let pending = store.segmentDirectoryURL(.pending, segmentID: id)
        XCTAssertEqual(try Data(contentsOf: store.screenURL(in: pending)), bytes)
        XCTAssertEqual(files.attempts, beforeRetry + 1)
    }

    // MARK: - "setting up" resolves at its deadline

    /// An earlier session's finished runtime is all that is on disk: a dismissed sheet, or a
    /// broadcast that never reached the extension.
    func testExpiredStartingWithOnlyAnEarlierSessionOnDiskReadsOff() async throws {
        let (engine, manager) = self.makeHarness()
        let earlier = UUID()
        self.defaults.set(earlier.uuidString, forKey: "screencast.lastSessionID")
        self.defaults.set(4, forKey: "screencast.lastProcessedRuntimeRevision")
        try self.write(self.runtime(
            sessionID: earlier,
            state: .finalized,
            startedAt: self.clock.now().addingTimeInterval(-90_000),
            lastSeenAt: self.clock.now().addingTimeInterval(-86_400),
            revision: 4
        ))

        manager.beginStarting()
        await manager.reconcileScreencast(reason: .foreground)
        guard case .starting = manager.state else {
            return XCTFail("inside the deadline the sheet may still be open: \(manager.state)")
        }

        self.clock.advance(by: 21)
        await manager.reconcileScreencast(reason: .foreground)

        XCTAssertEqual(manager.state, .off)
        XCTAssertNil(self.defaults.object(forKey: "screencast.startingDeadline"))
        XCTAssertNil(manager.systemEndedAt, "nothing began, so nothing ended")
        XCTAssertFalse(engine.currentScreencastSources.contains(.screencast))
        let section = await self.eventSection(containing: "screencast start_timed_out")
        XCTAssertTrue(section.contains("screencast start_timed_out"), section)
        XCTAssertTrue(section.contains("thisAttempt=false"), section)
        XCTAssertFalse(section.contains("ended_before_adopted"), section)
    }

    /// The timeout task wakes on a monotonic clock and may land a hair before the wall-clock deadline.
    func testStartingTimeoutResolvesEvenJustBeforeTheDeadline() async throws {
        let (_, manager) = self.makeHarness()
        let earlier = UUID()
        self.defaults.set(earlier.uuidString, forKey: "screencast.lastSessionID")
        try self.write(self.runtime(
            sessionID: earlier,
            state: .finalized,
            startedAt: self.clock.now().addingTimeInterval(-90_000),
            lastSeenAt: self.clock.now().addingTimeInterval(-86_400)
        ))

        manager.beginStarting()
        self.clock.advance(by: 19.999)
        await manager.reconcileScreencast(reason: .startingTimeout)

        XCTAssertEqual(manager.state, .off)
    }

    /// The extension launched for this attempt and stopped before the app took it up.
    func testExpiredStartingWithThisAttemptsDeadSessionReadsEndedAndKeepsItsHeartbeat() async throws {
        let (engine, manager) = self.makeHarness()
        let sessionID = UUID()

        manager.beginStarting()
        let launchedAt = self.clock.now().addingTimeInterval(3)
        try self.write(self.runtime(sessionID: sessionID, state: .writerOpen, startedAt: launchedAt, lastSeenAt: launchedAt.addingTimeInterval(2)))
        try self.write(MobileSegmentScreencastHeartbeat(
            sessionID: sessionID,
            launchedAt: launchedAt,
            lastSeenAt: launchedAt.addingTimeInterval(4),
            footprintBytes: 48 * 1_048_576,
            availableBytes: 2 * 1_048_576
        ))
        self.clock.advance(by: 60)
        await manager.reconcileScreencast(reason: .foreground)

        XCTAssertEqual(manager.state, .off)
        XCTAssertEqual(manager.systemEndedAt, self.clock.now())
        XCTAssertFalse(engine.currentScreencastSources.contains(.screencast), "a dead session is never started")
        let section = await self.eventSection(containing: "screencast ended_before_adopted")
        XCTAssertTrue(section.contains("screencast ended_before_adopted"), section)
        XCTAssertTrue(section.contains("footprint=48.0MB"), section)
        XCTAssertTrue(section.contains("headroom=2.0MB"), section)

        // Once only: the next reconcile finds screen off and changes nothing.
        let endedAt = manager.systemEndedAt
        self.clock.advance(by: 5)
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .off)
        XCTAssertEqual(manager.systemEndedAt, endedAt)
    }

    /// Nothing from the extension ever reached disk: the timeout still settles it and says so.
    func testStartingTimeoutWithNoRuntimeAtAllLeavesATrace() async throws {
        let (_, manager) = self.makeHarness()
        manager.beginStarting()
        self.clock.advance(by: 20)
        await manager.reconcileScreencast(reason: .startingTimeout)

        XCTAssertEqual(manager.state, .off)
        let section = await self.eventSection(containing: "screencast start_timed_out")
        XCTAssertTrue(section.contains("runtime=none"), section)
        XCTAssertTrue(section.contains("trigger=startingTimeout"), section)
    }

    /// The timeout belongs to its own attempt: one that began since is left to its own deadline.
    func testAnEarlierAttemptsTimeoutLeavesANewAttemptAlone() async throws {
        let (_, manager) = self.makeHarness()
        manager.beginStarting()
        guard case .starting(_, let firstDeadline) = manager.state else { return XCTFail("\(manager.state)") }
        self.clock.advance(by: 15)
        manager.beginStarting()
        self.clock.advance(by: 5)
        manager.resolveExpiredStarting(timedOutDeadline: firstDeadline, trigger: .startingTimeout)

        guard case .starting = manager.state else {
            return XCTFail("the newer attempt keeps its own deadline: \(manager.state)")
        }
    }

    /// A clean stop from the red pill before the app took the session up just reads off.
    func testExpiredStartingWithThisAttemptsFinishedSessionReadsOffWithoutEnded() async throws {
        let (_, manager) = self.makeHarness()
        let sessionID = UUID()

        manager.beginStarting()
        let launchedAt = self.clock.now().addingTimeInterval(3)
        try self.write(self.runtime(sessionID: sessionID, state: .finalized, startedAt: launchedAt, lastSeenAt: launchedAt.addingTimeInterval(10)))
        self.clock.advance(by: 60)
        await manager.reconcileScreencast(reason: .foreground)

        XCTAssertEqual(manager.state, .off)
        XCTAssertNil(manager.systemEndedAt)
        let section = await self.eventSection(containing: "screencast start_timed_out")
        XCTAssertFalse(section.contains("ended_before_adopted"), section)
    }

    /// A dead session from before this attempt is not this attempt's death, however unadopted.
    func testExpiredStartingWithAnOlderUnadoptedDeadSessionReadsOffWithoutEnded() async throws {
        let (_, manager) = self.makeHarness()
        let older = UUID()
        try self.write(self.runtime(
            sessionID: older,
            state: .writerOpen,
            startedAt: self.clock.now().addingTimeInterval(-3_600),
            lastSeenAt: self.clock.now().addingTimeInterval(-3_500)
        ))

        manager.beginStarting()
        self.clock.advance(by: 21)
        await manager.reconcileScreencast(reason: .foreground)

        XCTAssertEqual(manager.state, .off)
        XCTAssertNil(manager.systemEndedAt)
        let section = await self.eventSection(containing: "screencast start_timed_out")
        XCTAssertFalse(section.contains("ended_before_adopted"), section)
    }

    /// The dead-session path returns early from the pass; "setting up" still resolves after it.
    func testExpiredStartingResolvesAfterTheDeadSessionPath() async throws {
        let (engine, manager) = self.makeHarness()
        let held = UUID()
        _ = try await engine.startScreencast(at: self.clock.now(), sessionID: held)
        self.defaults.set(held.uuidString, forKey: "screencast.lastSessionID")
        try self.write(self.runtime(
            sessionID: held,
            state: .writerOpen,
            startedAt: self.clock.now(),
            lastSeenAt: self.clock.now()
        ))
        manager.state = .needsAttention(.finalizeFailed)

        self.clock.advance(by: 60)
        manager.beginStarting()
        self.clock.advance(by: 30)
        await manager.reconcileScreencast(reason: .foreground)

        XCTAssertEqual(manager.state, .off)
        XCTAssertFalse(engine.currentScreencastSources.contains(.screencast))
        XCTAssertNil(manager.systemEndedAt, "the held session began before this attempt")
        let section = await self.eventSection(containing: "screencast start_timed_out")
        XCTAssertTrue(section.contains("thisAttempt=false"), section)
    }

    /// A new session still beating past the deadline is taken up, never dropped.
    func testExpiredStartingWithALiveSessionBecomesActive() async throws {
        let (_, manager) = self.makeHarness()
        let sessionID = UUID()
        let segmentID = UUID()

        manager.beginStarting()
        self.clock.advance(by: 25)
        try self.write(self.runtime(sessionID: sessionID, state: .writerOpen, startedAt: self.clock.now(), lastSeenAt: self.clock.now(), segmentID: segmentID))
        try writeLiveness(root: self.tempDirectory, sessionID: sessionID, segmentID: segmentID, lastSeenAt: self.clock.now())
        await manager.reconcileScreencast(reason: .foreground)

        guard case .active(let active, _, _) = manager.state else {
            return XCTFail("expected active, got \(manager.state)")
        }
        XCTAssertEqual(active, sessionID)
    }

    /// "Setting up" gave up, then the broadcast arrived anyway (the system started it late): it is
    /// taken up from off, so a share the owner can see in the status bar is never left unrecorded.
    func testABroadcastArrivingAfterSettingUpGaveUpIsStillTakenUp() async throws {
        let (_, manager) = self.makeHarness()
        manager.beginStarting()
        self.clock.advance(by: 21)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .off)

        self.clock.advance(by: 30)
        let sessionID = UUID()
        let segmentID = UUID()
        try self.write(self.runtime(sessionID: sessionID, state: .writerOpen, startedAt: self.clock.now(), lastSeenAt: self.clock.now(), segmentID: segmentID))
        try writeLiveness(root: self.tempDirectory, sessionID: sessionID, segmentID: segmentID, lastSeenAt: self.clock.now())
        await manager.reconcileScreencast(reason: .darwinNotification)

        guard case .active(let active, _, _) = manager.state else {
            return XCTFail("expected active, got \(manager.state)")
        }
        XCTAssertEqual(active, sessionID)
    }

    /// The app ended while setting up; on relaunch past the deadline, this attempt's death is still told.
    func testRelaunchPastTheDeadlineStillTellsThisAttemptsDeath() async throws {
        let sessionID = UUID()
        let deadline = self.clock.now().addingTimeInterval(-600)
        let attemptStartedAt = deadline.addingTimeInterval(-ScreencastManager.startingTimeoutSeconds)
        self.defaults.set(deadline, forKey: "screencast.startingDeadline")
        let launchedAt = attemptStartedAt.addingTimeInterval(4)
        try self.write(self.runtime(sessionID: sessionID, state: .broadcastStarted, startedAt: launchedAt, lastSeenAt: launchedAt))

        let (_, manager) = self.makeHarness()

        XCTAssertEqual(manager.state, .off)
        XCTAssertNil(self.defaults.object(forKey: "screencast.startingDeadline"))
        XCTAssertEqual(manager.systemEndedAt, self.clock.now())
        let section = await self.eventSection(containing: "screencast ended_before_adopted")
        XCTAssertTrue(section.contains("screencast ended_before_adopted"), section)
    }

    // MARK: - the extension's heartbeat

    /// A literal record as an older or newer extension may write it, independent of the struct under test.
    func testHeartbeatDecodesWithoutItsOptionalReadings() throws {
        let literal = """
        {"schemaVersion":1,"sessionID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","launchedAt":"2026-12-11T14:18:03Z","lastSeenAt":"2026-12-11T14:18:05Z"}
        """
        let url = self.tempDirectory.appendingPathComponent("heartbeat.json")
        try Data(literal.utf8).write(to: url)
        let decoded = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastHeartbeat.self, from: url)
        XCTAssertNil(decoded.footprintBytes)
        XCTAssertNil(decoded.availableBytes)
        XCTAssertEqual(decoded.lastSeenAt.timeIntervalSince(decoded.launchedAt), 2)
    }

    func testProcessMemoryReadsThisProcess() {
        XCTAssertGreaterThan(MobileSegmentScreencastProcessMemory.footprintBytes() ?? 0, 0)
    }

    /// The extension's session writes its heartbeat from launch, before any window opens.
    func testBroadcastSessionWritesHeartbeatBeforeAnyWindow() throws {
        let sessionID = UUID()
        let start = self.clock.now()
        let session = ScreencastBroadcastSession(
            rootURL: self.tempDirectory,
            writer: HeartbeatTestWriter(),
            clock: { start }
        )
        session.broadcastStarted(sessionID: sessionID)

        let url = MobileSegmentScreencastPaths.url(root: self.tempDirectory, relativePath: MobileSegmentScreencastPaths.heartbeatRelativePath())
        let heartbeat = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastHeartbeat.self, from: url)
        XCTAssertEqual(heartbeat.sessionID, sessionID)
        XCTAssertEqual(heartbeat.launchedAt, start)
        XCTAssertNotNil(heartbeat.footprintBytes)
    }

    // MARK: - diagnostics export

    func testExportPrintsNothingForANeverUsedScreen() {
        let (_, manager) = self.makeHarness()
        XCTAssertEqual(manager.diagnosticLines(captured: false), [])
    }

    func testExportShowsTheSessionAndItsLastHeartbeat() throws {
        let (_, manager) = self.makeHarness()
        let sessionID = UUID()
        try self.write(self.runtime(
            sessionID: sessionID,
            state: .writerOpen,
            startedAt: self.clock.now().addingTimeInterval(-1_400),
            lastSeenAt: self.clock.now().addingTimeInterval(-1_300)
        ))
        try self.write(MobileSegmentScreencastHeartbeat(
            sessionID: sessionID,
            launchedAt: self.clock.now().addingTimeInterval(-1_400),
            lastSeenAt: self.clock.now().addingTimeInterval(-1_290),
            footprintBytes: 48 * 1_048_576,
            availableBytes: nil
        ))
        manager.beginStarting()

        let lines = manager.diagnosticLines(captured: true)
        XCTAssertEqual(lines.count, 2, "\(lines)")
        XCTAssertTrue(lines[0].contains("state=starting(deadline in 20s)"), lines[0])
        XCTAssertTrue(lines[0].contains("captured=true"), lines[0])
        XCTAssertTrue(lines[1].contains("state=writerOpen"), lines[1])
        XCTAssertTrue(lines[1].contains("session=\(sessionID.uuidString.prefix(8))"), lines[1])
        XCTAssertTrue(lines[1].contains("lastSession=false"), lines[1])
        XCTAssertTrue(lines[1].contains("heartbeat=1290s ago"), lines[1])
        XCTAssertTrue(lines[1].contains("alive=110s"), lines[1])
        XCTAssertTrue(lines[1].contains("footprint=48.0MB"), lines[1])
    }

    func testExportSaysWhenTheRuntimeHasNoHeartbeat() throws {
        let (_, manager) = self.makeHarness()
        try self.write(self.runtime(sessionID: UUID(), state: .broadcastStarted, startedAt: self.clock.now(), lastSeenAt: self.clock.now()))
        let runtimeLine = manager.diagnosticLines(captured: nil).last ?? ""
        XCTAssertTrue(runtimeLine.contains("heartbeat=none"), runtimeLine)
        XCTAssertFalse(runtimeLine.contains("hidden="), runtimeLine)
    }

    func testLaunchRecordDecodeExportAndTimeoutDetail() async throws {
        // Literal JSON with and without optional fields.
        let minimal = Data(#"{"initializedAt":"2026-12-17T10:00:00Z","schemaVersion":1}"#.utf8)
        let decodedMinimal = try MobileSegmentScreencastJSONStore.decoder().decode(MobileSegmentScreencastLaunchRecord.self, from: minimal)
        XCTAssertEqual(decodedMinimal.schemaVersion, 1)
        XCTAssertNil(decodedMinimal.pid)
        XCTAssertNil(decodedMinimal.bundleVersion)

        let full = Data(#"{"bundleVersion":"194","initializedAt":"2026-12-17T10:00:00Z","pid":4242,"schemaVersion":1}"#.utf8)
        let decodedFull = try MobileSegmentScreencastJSONStore.decoder().decode(MobileSegmentScreencastLaunchRecord.self, from: full)
        XCTAssertEqual(decodedFull.pid, 4242)
        XCTAssertEqual(decodedFull.bundleVersion, "194")

        // Absent launch and runtime while off/unenrolled returns [].
        let (_, manager) = self.makeHarness()
        XCTAssertEqual(manager.diagnosticLines(captured: false), [])

        // Start timeout without launch.json omits launch=.
        manager.beginStarting()
        self.clock.advance(by: ScreencastManager.startingTimeoutSeconds)
        await manager.reconcileScreencast(reason: .startingTimeout)
        let withoutLaunch = await self.eventSection(containing: "screencast start_timed_out")
        XCTAssertFalse(withoutLaunch.contains("launch="), withoutLaunch)

        // Write launch.json with no runtime -> header line only, both unenrolled and enrolled.
        let launchURL = MobileSegmentScreencastPaths.url(
            root: self.tempDirectory,
            relativePath: MobileSegmentScreencastPaths.launchRelativePath()
        )
        try MobileSegmentScreencastJSONStore.write(
            MobileSegmentScreencastLaunchRecord(initializedAt: self.clock.now().addingTimeInterval(-12), pid: 77, bundleVersion: "194"),
            to: launchURL
        )
        let unenrolledLines = manager.diagnosticLines(captured: false)
        XCTAssertEqual(unenrolledLines.count, 1, "\(unenrolledLines)")
        XCTAssertTrue(unenrolledLines[0].contains("launch=12s ago"), unenrolledLines[0])
        XCTAssertFalse(unenrolledLines[0].contains("screen runtime:"), unenrolledLines[0])

        self.defaults.set(true, forKey: "screencast.enrolled")
        let enrolledLines = manager.diagnosticLines(captured: true)
        XCTAssertEqual(enrolledLines.count, 1, "\(enrolledLines)")
        XCTAssertTrue(enrolledLines[0].contains("launch=12s ago"), enrolledLines[0])

        // Start timeout with launch.json includes launch=.
        manager.beginStarting()
        self.clock.advance(by: ScreencastManager.startingTimeoutSeconds)
        await manager.reconcileScreencast(reason: .startingTimeout)
        let withLaunch = await self.eventSection(containing: "launch=32s ago")
        XCTAssertTrue(withLaunch.contains("launch=32s ago"), withLaunch)
    }

    func testHiddenFrameCountSurfacesInExportAndNoVideoDetail() async throws {
        let (_, manager) = self.makeHarness()
        let sessionID = UUID()
        let segmentID = UUID()
        manager.beginStarting()
        var rec = self.runtime(
            sessionID: sessionID,
            state: .writerOpen,
            startedAt: self.clock.now(),
            lastSeenAt: self.clock.now().addingTimeInterval(19),
            segmentID: segmentID
        )
        rec.launchedAt = self.clock.now()
        rec.hiddenFrameCount = 5
        rec.lastHiddenReason = "futurePTS"
        try self.write(rec)
        try self.write(MobileSegmentScreencastHeartbeat(
            sessionID: sessionID,
            launchedAt: self.clock.now(),
            lastSeenAt: self.clock.now().addingTimeInterval(19),
            footprintBytes: nil,
            availableBytes: nil
        ))

        self.clock.advance(by: ScreencastManager.startingTimeoutSeconds)
        let lines = manager.diagnosticLines(captured: true)
        XCTAssertTrue(lines.last?.contains("hidden=5(futurePTS)") == true, "\(lines)")

        await manager.reconcileScreencast(reason: .startingTimeout)
        let section = await self.eventSection(containing: "hidden=5(futurePTS)")
        XCTAssertTrue(section.contains("hidden=5(futurePTS)"), section)
        XCTAssertEqual(self.defaults.string(forKey: "screencast.lastAttentionReason"), "noVideo")
        XCTAssertNotNil(self.defaults.object(forKey: "screencast.lastAttentionAt"))
    }

    private func settleStop(_ manager: ScreencastManager, reason: ScreencastReconcileReason, prompt: Bool = false) async {
        let deadline = clock.now().addingTimeInterval(0.25)
        let tick = Task { @MainActor in
            if reason == .captureStateChanged {
                await manager.receiveCaptureStateChanged(false)
            } else {
                await manager.reconcileScreencast(reason: reason)
            }
        }
        for _ in 0..<1000 {
            if clock.hasSleeper(at: deadline) { break }
            await Task.yield()
        }
        guard clock.hasSleeper(at: deadline) else {
            tick.cancel()
            return XCTFail("missing stop resample")
        }
        if prompt { manager.receiveScenePhase(.inactive) }
        clock.advance(by: 0.25)
        await tick.value
    }

    func testLateWriterAfterUnconfirmedKeepsWatchingForVideo() async throws {
        let (_, manager) = makeHarness()
        manager.notePickerWillOpen()
        clock.advance(by: 4)
        captured = true
        await manager.receiveCaptureStateChanged(true)
        clock.advance(by: 8)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
        clock.advance(by: 1)
        let session = UUID()
        let segment = UUID()
        let now = clock.now()
        var live = runtime(sessionID: session, state: .writerOpen, startedAt: now, lastSeenAt: now, segmentID: segment)
        live.launchedAt = now
        try write(live)
        try writeLiveness(root: tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: now, acceptedFrameCount: 0)
        await manager.reconcileScreencast(reason: .darwinNotification)
        XCTAssertEqual(manager.state, .needsAttention(.noVideo))
        try writeLiveness(root: tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: now, acceptedFrameCount: 1)
        XCTAssertTrue(manager.watchdogNeedsReconcile())
        await manager.reconcileScreencast(reason: .livenessWatchdog)
        guard case .active = manager.state else { return XCTFail("missed late video") }
    }

    func testMissingHandoffStopSheetAndRetryRemainInExportWithoutFiles() async {
        let (_, manager) = makeHarness()
        manager.receiveScenePhase(.active)
        XCTAssertTrue(manager.diagnosticLines(captured: false).isEmpty)
        manager.notePickerWillOpen()
        clock.advance(by: 5)
        captured = true
        await manager.receiveCaptureStateChanged(true)
        clock.advance(by: 6)
        await manager.receiveCaptureStateChanged(true)
        clock.advance(by: 2)
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
        manager.notePickerWillOpen()
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
        captured = false
        await settleStop(manager, reason: .captureStateChanged)
        XCTAssertEqual(manager.state, .off)
        manager.notePickerWillOpen()
        clock.advance(by: 2)
        captured = true
        await manager.receiveCaptureStateChanged(true)
        clock.advance(by: 1)
        captured = false
        await settleStop(manager, reason: .captureStateChanged)
        manager.notePickerWillOpen()
        clock.advance(by: 21)
        await manager.reconcileScreencast(reason: .foreground)
        let (_, restored) = makeHarness()
        XCTAssertEqual(restored.state, .off)
        let lines = restored.diagnosticLines(captured: false)
        XCTAssertEqual(lines.filter { $0.hasPrefix("screen attempt:") }.count, 3)
        XCTAssertTrue(lines.contains { $0.contains("outcome=unconfirmed") && $0.contains("on=5000ms") && $0.contains("off=13000ms") })
        XCTAssertTrue(lines.contains { $0.contains("outcome=stoppedBeforeConfirmation") })
        for _ in 0..<8 { restored.notePickerWillOpen() }
        XCTAssertEqual(restored.diagnosticLines(captured: false).filter { $0.hasPrefix("screen attempt:") }.count, 5)
    }

    func testLiveWriterStopSheetPreservesWarningAndLaterVideo() async throws {
        let (_, manager) = makeHarness()
        manager.receiveScenePhase(.active)
        manager.notePickerWillOpen()
        clock.advance(by: 4)
        captured = true
        let start = clock.now()
        let session = UUID()
        let segment = UUID()
        var live = runtime(sessionID: session, state: .writerOpen, startedAt: start, lastSeenAt: start, segmentID: segment)
        live.launchedAt = start
        live.sessionHasVideo = false
        try write(live)
        try writeLiveness(root: tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: start, acceptedFrameCount: 0)
        await manager.receiveCaptureStateChanged(true)
        clock.advance(by: 8)
        try writeLiveness(root: tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: clock.now(), acceptedFrameCount: 0)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .needsAttention(.noVideo))
        manager.notePickerWillOpen()
        clock.advance(by: 21)
        try writeLiveness(root: tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: clock.now(), acceptedFrameCount: 0)
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .needsAttention(.noVideo))
        manager.receiveScenePhase(.background)
        clock.advance(by: 2)
        var stopped = runtime(sessionID: session, state: .finalized, startedAt: start, lastSeenAt: clock.now(), segmentID: segment, revision: 2)
        stopped.launchedAt = start
        stopped.sessionHasVideo = true
        stopped.firstVideoAt = clock.now()
        try write(stopped)
        captured = false
        manager.receiveScenePhase(.active)
        await settleStop(manager, reason: .foreground)
        XCTAssertEqual(manager.state, .off)
        let attempts = manager.diagnosticLines(captured: false).filter { $0.hasPrefix("screen attempt:") }
        XCTAssertEqual(attempts.count, 1)
        XCTAssertTrue(attempts.contains { $0.contains("outcome=video") && $0.contains("video=35000ms") })
    }

    func testFirstCaptureSampleAtTimerExpiryGetsItsOwnGrace() async {
        let (_, manager) = makeHarness()
        manager.notePickerWillOpen()
        clock.advance(by: 20)
        captured = true
        await manager.reconcileScreencast(reason: .startingTimeout)
        guard case .starting(_, let deadline) = manager.state else { return XCTFail("skipped capture grace") }
        XCTAssertEqual(deadline, clock.now().addingTimeInterval(8))
        clock.advance(by: 8)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
        // The capture trait goes false just before the stop prompt makes
        // the scene inactive. The user then cancels the prompt.
        manager.receiveScenePhase(.active)
        captured = false
        await settleStop(manager, reason: .livenessWatchdog, prompt: true)
        captured = true
        await manager.receiveCaptureStateChanged(true)
        manager.receiveScenePhase(.active)
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
        captured = false
        XCTAssertTrue(manager.watchdogNeedsReconcile())
        await settleStop(manager, reason: .livenessWatchdog)
        XCTAssertEqual(manager.state, .off)
    }

    func testFirstDiskEvidenceAfterBackgroundBelongsOnlyToThePickerWindow() async throws {
        let (_, manager) = makeHarness()
        manager.receiveScenePhase(.active)
        for late in [false, true] {
            manager.notePickerWillOpen()
            clock.advance(by: 4)
            captured = true
            await manager.receiveCaptureStateChanged(true)
            clock.advance(by: 8)
            await manager.reconcileScreencast(reason: .startingTimeout)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            manager.receiveScenePhase(.background)
            clock.advance(by: late ? 3600 : 1)
            let start = clock.now()
            clock.advance(by: 10)
            var completed = runtime(sessionID: UUID(), state: .finalized, startedAt: start, lastSeenAt: clock.now())
            completed.launchedAt = start
            completed.sessionHasVideo = true
            completed.firstVideoAt = start
            try write(completed)
            captured = false
            manager.receiveScenePhase(.active)
            await settleStop(manager, reason: .foreground)
            let attempt = try XCTUnwrap(manager.diagnosticLines(captured: false).first { $0.hasPrefix("screen attempt:") })
            XCTAssertEqual(attempt.contains("outcome=video"), !late)
            XCTAssertEqual(attempt.contains("video="), !late)
        }
    }

    func testExistingCaptureAndExpiredPickerCannotClaimOtherSharing() async {
        let (_, manager) = makeHarness()
        captured = true
        manager.notePickerWillOpen()
        await manager.receiveCaptureStateChanged(true)
        clock.advance(by: 21)
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .off)
        captured = false
        manager.notePickerWillOpen()
        clock.advance(by: 21)
        captured = true
        await manager.receiveCaptureStateChanged(true)
        XCTAssertEqual(manager.state, .off)
    }

    func testForegroundSampleWithoutNotificationAndExpiredRelaunchPreferRealVideo() async throws {
        let (_, manager) = makeHarness()
        manager.notePickerWillOpen()
        clock.advance(by: 4)
        captured = true
        await manager.reconcileScreencast(reason: .foreground)
        let launch = clock.now()
        let url = MobileSegmentScreencastPaths.url(root: tempDirectory, relativePath: MobileSegmentScreencastPaths.launchRelativePath())
        try MobileSegmentScreencastJSONStore.write(MobileSegmentScreencastLaunchRecord(initializedAt: launch), to: url)
        // Relaunch after the grace period. Advancing the first process's clock
        // would wake its timeout and let both managers adopt the same segment.
        clock = MockObserverClock(now: launch.addingTimeInterval(9))
        var live = runtime(sessionID: UUID(), state: .writerOpen, startedAt: launch, lastSeenAt: clock.now(), segmentID: UUID())
        live.launchedAt = launch
        live.sessionHasVideo = true
        live.firstVideoAt = launch.addingTimeInterval(1)
        try write(live)
        captured = nil
        let (_, restored) = makeHarness()
        await restored.reconcileScreencast(reason: .launch)
        guard case .active = restored.state else { return XCTFail("late video missed") }
        let lines = restored.diagnosticLines(captured: nil)
        XCTAssertTrue(lines.contains { $0.contains("init=4000ms") && $0.contains("broadcast=4000ms") && $0.contains("video=5000ms") })
    }

    func testCaptureStateGraceExtensionAssertionReleaseAndAttentionPersistence() async throws {
        let assertion = StartAssertion()
        let (_, manager) = self.makeHarness(assertion: assertion)
        let startedAt = self.clock.now()
        manager.notePickerWillOpen()
        self.clock.advance(by: 19)
        self.captured = true
        let extendedNow = self.clock.now()
        let expectedExtended = extendedNow.addingTimeInterval(ScreencastManager.startingCaptureGraceSeconds)
        await manager.receiveCaptureStateChanged(true)
        XCTAssertEqual(manager.state, .starting(startedAt: startedAt, deadline: expectedExtended))
        let (_, restored) = self.makeHarness()
        XCTAssertEqual(restored.state, manager.state)
        restored.clearStarting()

        // Backgrounding acquires assertion; returning to .active releases it.
        manager.receiveScenePhase(.background)
        XCTAssertEqual(assertion.ends, 0)
        manager.receiveScenePhase(.active)
        XCTAssertEqual(assertion.ends, 1)

        // Finalized with sessionHasVideo == false persists noVideo attention.
        let sessionA = UUID()
        var noVideoRuntime = self.runtime(sessionID: sessionA, state: .finalized, startedAt: extendedNow, lastSeenAt: extendedNow)
        noVideoRuntime.launchedAt = extendedNow
        noVideoRuntime.sessionHasVideo = false
        try self.write(noVideoRuntime)
        await manager.reconcileScreencast(reason: .darwinNotification)
        XCTAssertEqual(manager.state, .needsAttention(.noVideo))
        XCTAssertEqual(self.defaults.string(forKey: "screencast.lastAttentionReason"), "noVideo")
        XCTAssertNotNil(self.defaults.object(forKey: "screencast.lastAttentionAt"))

        // receiveCaptureStateChanged reconciles when awaited, and confirmVideo clears persisted attention.
        let sessionB = UUID()
        let segmentB = UUID()
        var activeRuntime = MobileSegmentScreencastRuntimeRecord(
            revision: 2,
            sessionID: sessionB,
            state: .writerOpen,
            startedAt: extendedNow,
            lastSeenAt: extendedNow,
            currentSegmentID: segmentB,
            currentHandoffRevision: 1,
            acceptedFrameCount: 1,
            droppedFrameCount: 0
        )
        activeRuntime.launchedAt = extendedNow
        activeRuntime.sessionHasVideo = true
        try self.write(activeRuntime)
        await manager.receiveCaptureStateChanged(true)
        XCTAssertEqual(manager.state, .active(sessionID: sessionB, segmentID: segmentB, startedAt: extendedNow))
        XCTAssertNil(self.defaults.string(forKey: "screencast.lastAttentionReason"))
        XCTAssertNil(self.defaults.object(forKey: "screencast.lastAttentionAt"))

        let attempts = manager.diagnosticLines(captured: true).filter { $0.hasPrefix("screen attempt:") }
        XCTAssertEqual(attempts.count, 1)
        XCTAssertTrue(attempts.contains { $0.contains("outcome=finalized") })

        // Negative twin: finalized with sessionHasVideo == nil (e.g. early age-signal exit)
        // settles to .off without clearing previously persisted attention.
        manager.persistAttention(.noVideo)
        let sessionNil = UUID()
        let nilDone = self.runtime(sessionID: sessionNil, state: .finalized, startedAt: extendedNow, lastSeenAt: extendedNow, revision: 1)
        try self.write(nilDone)
        await manager.reconcileScreencast(reason: .darwinNotification)
        XCTAssertEqual(manager.state, .off)
        XCTAssertEqual(self.defaults.string(forKey: "screencast.lastAttentionReason"), "noVideo")
        XCTAssertNotNil(self.defaults.object(forKey: "screencast.lastAttentionAt"))

        // Clean finalized with sessionHasVideo == true clears persisted attention.
        var cleanDone = self.runtime(sessionID: sessionB, state: .finalized, startedAt: extendedNow, lastSeenAt: extendedNow, segmentID: segmentB, revision: 3)
        cleanDone.sessionHasVideo = true
        try self.write(cleanDone)
        await manager.reconcileScreencast(reason: .darwinNotification)
        XCTAssertEqual(manager.state, .off)
        XCTAssertNil(self.defaults.string(forKey: "screencast.lastAttentionReason"))
        XCTAssertNil(self.defaults.object(forKey: "screencast.lastAttentionAt"))
    }
}

private final class HeartbeatTestWriter: ScreencastBroadcastWriting, @unchecked Sendable {
    var acceptedFrameCount = 0
    var droppedFrameCount = 0
    func open(rootURL: URL, handoff: MobileSegmentScreencastHandoffRecord, now: Date) throws {}
    func appendVideo(_ sampleBuffer: CMSampleBuffer, now: Date) {}
    func finish(now: Date) -> ScreencastBroadcastWriterOutcome { .completed }
    func writeLiveness(now: Date, force: Bool) throws {}
}
