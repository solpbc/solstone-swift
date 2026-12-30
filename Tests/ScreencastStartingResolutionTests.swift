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

    private actor SpyAlertScheduler: ScreencastUnconfirmedAlertScheduling {
        var authorized: Bool
        var postCount = 0
        var clearCount = 0
        var authChecks = 0
        private var suspendNextAuth = false
        private var authEntered = false
        private var authEnteredWaiter: CheckedContinuation<Void, Never>?
        private var authGate: CheckedContinuation<Bool, Never>?

        init(authorized: Bool = true) {
            self.authorized = authorized
        }

        func setAuthorized(_ value: Bool) {
            self.authorized = value
        }

        func armAuthSuspension() {
            self.suspendNextAuth = true
            self.authEntered = false
        }

        func waitForAuthEntered() async {
            if self.authEntered { return }
            await withCheckedContinuation { continuation in
                self.authEnteredWaiter = continuation
            }
        }

        func resumeAuth(_ value: Bool) {
            let gate = self.authGate
            self.authGate = nil
            gate?.resume(returning: value)
        }

        func isAuthorizedForAlerts() async -> Bool {
            self.authChecks += 1
            if self.suspendNextAuth {
                self.suspendNextAuth = false
                self.authEntered = true
                let waiter = self.authEnteredWaiter
                self.authEnteredWaiter = nil
                waiter?.resume()
                return await withCheckedContinuation { continuation in
                    self.authGate = continuation
                }
            }
            return self.authorized
        }

        func postAlert() async {
            self.postCount += 1
        }

        func clearAlert() async {
            self.clearCount += 1
        }
    }

    private var captured: Bool? = false

    private func makeHarness(
        assertion: StartAssertion = StartAssertion(),
        alertScheduler: SpyAlertScheduler = SpyAlertScheduler(authorized: false)
    ) -> (engine: MobileSegmentEngine, manager: ScreencastManager) {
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
            alertScheduler: alertScheduler,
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
        revision: Int64 = 1,
        acceptedFrameCount: Int = 0
    ) -> MobileSegmentScreencastRuntimeRecord {
        MobileSegmentScreencastRuntimeRecord(
            revision: revision,
            sessionID: sessionID,
            state: state,
            startedAt: startedAt,
            lastSeenAt: lastSeenAt,
            currentSegmentID: segmentID,
            currentHandoffRevision: nil,
            acceptedFrameCount: acceptedFrameCount,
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
        XCTAssertEqual(deadline, clock.now().addingTimeInterval(5))
        clock.advance(by: 5)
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

    private func waitForSleeper(at target: Date) async -> Bool {
        await self.waitUntil { self.clock.hasSleeper(at: target) }
    }

    private func waitForState(_ expected: ScreencastManager.State, on manager: ScreencastManager) async -> Bool {
        await self.waitUntil { manager.state == expected }
    }

    private func settleAsyncTasks(turns: Int = 40) async {
        for _ in 0..<turns {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(20))
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ predicate: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await predicate()
    }

    func testPostCaptureGraceIsFiveSecondsWhileCancelledPickerSettlesAtTwenty() async {
        let scheduler = SpyAlertScheduler(authorized: true)
        let (_, manager) = self.makeHarness(alertScheduler: scheduler)
        manager.receiveScenePhase(.active)

        let t0 = self.clock.now()
        manager.notePickerWillOpen()
        self.clock.advance(by: 4)
        self.captured = true
        await manager.receiveCaptureStateChanged(true)
        XCTAssertEqual(manager.state, .starting(startedAt: t0, deadline: t0.addingTimeInterval(9)))

        self.clock.advance(by: 4.9)
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .starting(startedAt: t0, deadline: t0.addingTimeInterval(9)))

        self.clock.advance(by: 0.1)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))

        // Negative twin: cancelled picker without capture onset settles quietly at 20 s.
        self.captured = false
        manager.notePickerWillOpen()
        let t1 = self.clock.now()
        self.clock.advance(by: 19)
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .starting(startedAt: t1, deadline: t1.addingTimeInterval(20)))
        self.clock.advance(by: 1)
        await manager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(manager.state, .off)
        let posts = await scheduler.postCount
        XCTAssertEqual(posts, 0)
    }

    func testBackgroundCountdownPollDetectsCaptureOnAndPostsSingleAlertAtTenSeconds() async {
        let assertion = StartAssertion()
        let scheduler = SpyAlertScheduler(authorized: true)
        let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
        manager.receiveScenePhase(.active)

        let t0 = self.clock.now()
        manager.notePickerWillOpen()
        manager.receiveScenePhase(.background)
        XCTAssertEqual(assertion.ends, 0)

        let poll1 = t0.addingTimeInterval(1)
        let hasPoll1 = await self.waitForSleeper(at: poll1)
        XCTAssertTrue(hasPoll1, "expected 1 s background capture poll")
        self.clock.advance(by: 1)
        await self.settleAsyncTasks()
        XCTAssertEqual(manager.state, .starting(startedAt: t0, deadline: t0.addingTimeInterval(20)))

        let poll2 = t0.addingTimeInterval(2)
        let hasPoll2 = await self.waitForSleeper(at: poll2)
        XCTAssertTrue(hasPoll2)
        self.clock.advance(by: 1)
        await self.settleAsyncTasks()

        let poll3 = t0.addingTimeInterval(3)
        let hasPoll3 = await self.waitForSleeper(at: poll3)
        XCTAssertTrue(hasPoll3)
        self.captured = true
        self.clock.advance(by: 1)
        let detected = await self.waitForState(.starting(startedAt: t0, deadline: t0.addingTimeInterval(8)), on: manager)
        XCTAssertTrue(detected)

        // Capture onset recorded at t0 + 3 s -> 5 s grace deadline at t0 + 8 s.
        XCTAssertEqual(manager.state, .starting(startedAt: t0, deadline: t0.addingTimeInterval(8)))
        let graceSleeper = await self.waitForSleeper(at: t0.addingTimeInterval(8))
        XCTAssertTrue(graceSleeper)

        self.clock.advance(by: 5)
        let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
        XCTAssertTrue(enteredUnconfirmed)
        XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
        XCTAssertEqual(assertion.ends, 0, "startAssertion must stay alive until 10 s alert deadline")
        let postsAtFive = await scheduler.postCount
        XCTAssertEqual(postsAtFive, 0)

        // Alert timer fires at captureOn + 10 s = t0 + 13 s.
        let alertSleeper = await self.waitForSleeper(at: t0.addingTimeInterval(13))
        XCTAssertTrue(alertSleeper)
        self.clock.advance(by: 5)
        let delivered = await self.waitUntil { await scheduler.postCount == 1 && assertion.ends == 1 }
        XCTAssertTrue(delivered)

        let postsAtTen = await scheduler.postCount
        XCTAssertEqual(postsAtTen, 1)
        XCTAssertEqual(assertion.ends, 1)
        let attemptLine = manager.diagnosticLines(captured: true).first { $0.hasPrefix("screen attempt:") }
        XCTAssertTrue(attemptLine?.contains("on=3000ms") == true)
        XCTAssertTrue(attemptLine?.contains("alerted=true") == true)

        // Negative twins: alreadyCaptured == true or nil must not spin a 1 s background poll.
        for initialCapture in [true as Bool?, nil as Bool?] {
            let localAssertion = StartAssertion()
            let (_, other) = self.makeHarness(assertion: localAssertion, alertScheduler: SpyAlertScheduler(authorized: true))
            self.captured = initialCapture
            other.receiveScenePhase(.active)
            other.notePickerWillOpen()
            other.receiveScenePhase(.background)
            await self.settleAsyncTasks(turns: 10)
            XCTAssertFalse(self.clock.hasSleeper(at: self.clock.now().addingTimeInterval(1)))
            other.clearStarting()
        }

        // .inactive (system broadcast sheet / app switcher) also polls and cancels cleanly on .active.
        do {
            self.captured = false
            let (_, inactiveManager) = self.makeHarness(alertScheduler: SpyAlertScheduler(authorized: true))
            inactiveManager.receiveScenePhase(.inactive)
            let tInactive = self.clock.now()
            inactiveManager.notePickerWillOpen()
            let hasInactivePoll = await self.waitForSleeper(at: tInactive.addingTimeInterval(1))
            XCTAssertTrue(hasInactivePoll, "expected 1 s capture poll while .inactive")
            self.captured = true
            self.clock.advance(by: 1)
            let inactiveDetected = await self.waitForState(.starting(startedAt: tInactive, deadline: tInactive.addingTimeInterval(6)), on: inactiveManager)
            XCTAssertTrue(inactiveDetected)
            XCTAssertEqual(inactiveManager.state, .starting(startedAt: tInactive, deadline: tInactive.addingTimeInterval(6)))
            inactiveManager.clearStarting()

            self.captured = false
            let (_, cancelManager) = self.makeHarness(alertScheduler: SpyAlertScheduler(authorized: true))
            cancelManager.receiveScenePhase(.inactive)
            let tCancel = self.clock.now()
            cancelManager.notePickerWillOpen()
            let hasPollBeforeActive = await self.waitForSleeper(at: tCancel.addingTimeInterval(1))
            XCTAssertTrue(hasPollBeforeActive)
            cancelManager.receiveScenePhase(.active)
            await self.settleAsyncTasks(turns: 10)
            self.captured = true
            self.clock.advance(by: 1)
            await self.settleAsyncTasks(turns: 10)
            // Poll cancelled on returning to .active, so deadline remains the 20 s picker timeout.
            XCTAssertEqual(cancelManager.state, .starting(startedAt: tCancel, deadline: tCancel.addingTimeInterval(20)))
            cancelManager.clearStarting()
        }
    }

    func testStartingTimeoutJitterToleranceIsScopedToTimeoutAndBoundedToHalfSecond() async {
        // 1) .startingTimeout waking at +20.05 s enters 5 s capture grace.
        let (_, jitterManager) = self.makeHarness()
        jitterManager.notePickerWillOpen()
        self.clock.advance(by: 20.05)
        self.captured = true
        await jitterManager.reconcileScreencast(reason: .startingTimeout)
        guard case .starting(_, let deadline) = jitterManager.state else {
            return XCTFail("expected capture grace on 50 ms timeout jitter")
        }
        XCTAssertEqual(deadline.timeIntervalSince(self.clock.now()), 5, accuracy: 0.001)
        jitterManager.clearStarting()

        // 2) Negative twin: .startingTimeout past the 0.5 s jitter cap (+20.6 s) settles to .off.
        self.captured = false
        let (_, pastCapManager) = self.makeHarness()
        pastCapManager.notePickerWillOpen()
        self.clock.advance(by: 20.6)
        self.captured = true
        await pastCapManager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(pastCapManager.state, .off)

        // 3) Negative twin: receiveCaptureStateChanged(true) at +20.2 s (inside 0.5 s window)
        // must NOT receive timeout jitter tolerance and settles to .off.
        self.captured = false
        let (_, lateEdgeManager) = self.makeHarness()
        lateEdgeManager.notePickerWillOpen()
        self.clock.advance(by: 20.2)
        self.captured = true
        await lateEdgeManager.receiveCaptureStateChanged(true)
        XCTAssertEqual(lateEdgeManager.state, .off)

        // 4) Background poll waking past deadline (+20.05 s) yields cleanly to startingTimeoutTask
        // (with 0.5 s jitter tolerance) instead of rejecting the edge and settling to .off.
        self.defaults.removePersistentDomain(forName: self.suiteName)
        self.clock = MockObserverClock(now: self.clock.now())
        self.captured = false
        let (_, pollBoundaryManager) = self.makeHarness()
        pollBoundaryManager.receiveScenePhase(.active)
        let tPoll = self.clock.now()
        pollBoundaryManager.notePickerWillOpen()
        pollBoundaryManager.receiveScenePhase(.background)
        let hasTimeoutTick = await self.waitForSleeper(at: tPoll.addingTimeInterval(20))
        XCTAssertTrue(hasTimeoutTick)
        let hasPollTick = await self.waitForSleeper(at: tPoll.addingTimeInterval(1))
        XCTAssertTrue(hasPollTick)
        self.captured = true
        self.clock.advance(by: 20.05)
        let enteredGrace = await self.waitUntil {
            if case .starting(_, let deadline) = pollBoundaryManager.state {
                return abs(deadline.timeIntervalSince(self.clock.now()) - 5) < 0.01
            }
            return false
        }
        XCTAssertTrue(enteredGrace, "poll exiting at >= deadline must preserve startingTimeout jitter grace")
        pollBoundaryManager.clearStarting()
    }

    func testBackgroundAlertSuppressionConditions() async throws {
        let baseDate = self.clock.now()
        func resetSubcase() {
            try? FileManager.default.removeItem(at: self.tempDirectory.appendingPathComponent("MobileSegment"))
            self.defaults.removePersistentDomain(forName: self.suiteName)
            self.clock = MockObserverClock(now: baseDate)
            self.captured = false
        }

        // (a) Unauthorized -> no alert, assertion ends, diagnostic omits alerted=.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: false)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            let hasAlert = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasAlert)
            self.clock.advance(by: 5)
            let finished = await self.waitUntil { await scheduler.authChecks >= 1 && assertion.ends == 1 }
            XCTAssertTrue(finished)
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 0)
            XCTAssertEqual(assertion.ends, 1)
            let line = try XCTUnwrap(manager.diagnosticLines(captured: true).first { $0.hasPrefix("screen attempt:") })
            XCTAssertFalse(line.contains("alerted="))
            manager.dismissAttention()
        }

        // (b) Stays active or inactive past captureOn + 10 s -> no alert.
        for phase in [ScreencastScenePhase.active, ScreencastScenePhase.inactive] {
            resetSubcase()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(phase)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 12)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            await self.settleAsyncTasks()
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 0)
            manager.dismissAttention()
        }

        // (c) Returns to active before captureOn + 10 s -> cancels timer, ends assertion, 0 posts.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            let hasAlert = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasAlert)
            self.clock.advance(by: 3)
            manager.receiveScenePhase(.active)
            XCTAssertEqual(assertion.ends, 1)
            self.clock.advance(by: 5)
            await self.settleAsyncTasks()
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 0)
            manager.dismissAttention()
        }

        // (d) Late video confirms before captureOn + 10 s -> .active, 0 posts, ends assertion.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            let alertTarget = self.clock.now().addingTimeInterval(5)
            let hasAlert = await self.waitForSleeper(at: alertTarget)
            XCTAssertTrue(hasAlert)

            self.clock.advance(by: 2)
            let session = UUID()
            let segment = UUID()
            let now = self.clock.now()
            var live = self.runtime(sessionID: session, state: .writerOpen, startedAt: now, lastSeenAt: now, segmentID: segment, acceptedFrameCount: 1)
            live.launchedAt = now
            live.sessionHasVideo = true
            try self.write(live)
            try writeLiveness(root: self.tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: now, acceptedFrameCount: 1)

            self.clock.advance(by: 3)
            let confirmed = await self.waitUntil {
                if case .active = manager.state { return assertion.ends == 1 }
                return false
            }
            XCTAssertTrue(confirmed)
            guard case .active = manager.state else { return XCTFail("expected late video to confirm active") }
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 0)
            XCTAssertEqual(assertion.ends, 1)
        }

        // (e) Capture stops in background before captureOn + 10 s -> .off, 0 posts, ends assertion.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            let hasAlert = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasAlert)

            self.clock.advance(by: 2)
            self.captured = false
            await self.settleStop(manager, reason: .captureStateChanged)
            XCTAssertEqual(manager.state, .off)
            XCTAssertEqual(assertion.ends, 1)
            self.clock.advance(by: 5)
            await self.settleAsyncTasks()
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 0)
        }

        // (f) Stayed foreground past captureOn + 10 s, then backgrounded -> 0 posts.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            self.clock.advance(by: 6) // captureOn + 11 s in foreground
            manager.receiveScenePhase(.background)
            await self.settleAsyncTasks()
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 0)
            manager.dismissAttention()
        }
    }

    func testBackgroundAlertSuspendedAuthRacesPreventPhantomPost() async throws {
        enum Interruption {
            case foreground
            case dismiss
            case backgroundStop
            case lateVideo
        }

        let baseDate = self.clock.now()
        for interruption in [Interruption.foreground, .dismiss, .backgroundStop, .lateVideo] {
            try? FileManager.default.removeItem(at: self.tempDirectory.appendingPathComponent("MobileSegment"))
            self.defaults.removePersistentDomain(forName: self.suiteName)
            self.clock = MockObserverClock(now: baseDate)
            self.captured = false
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            await scheduler.armAuthSuspension()
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            let hasAlert = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasAlert)

            self.clock.advance(by: 5)
            await scheduler.waitForAuthEntered()

            switch interruption {
            case .foreground:
                manager.receiveScenePhase(.active)
            case .dismiss:
                manager.dismissAttention()
            case .backgroundStop:
                self.captured = false
                await self.settleStop(manager, reason: .captureStateChanged)
            case .lateVideo:
                let session = UUID()
                let segment = UUID()
                let now = self.clock.now()
                var live = self.runtime(sessionID: session, state: .writerOpen, startedAt: now, lastSeenAt: now, segmentID: segment, acceptedFrameCount: 1)
                live.launchedAt = now
                live.sessionHasVideo = true
                try self.write(live)
                try writeLiveness(root: self.tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: now, acceptedFrameCount: 1)
            }

            await scheduler.resumeAuth(true)
            let ended = await self.waitUntil { assertion.ends >= 1 }
            XCTAssertTrue(ended, "expected assertion end for interruption \(interruption)")
            await self.settleAsyncTasks()

            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 0, "expected zero posts for interruption \(interruption)")
            let line = manager.diagnosticLines(captured: self.captured).first { $0.hasPrefix("screen attempt:") }
            XCTAssertFalse(line?.contains("alerted=true") == true)
            XCTAssertGreaterThanOrEqual(assertion.ends, 1)
            manager.dismissAttention()
        }
    }

    func testEarlyStartAssertionExpiryConcurrentRaceAndAlertClearingLifecycle() async throws {
        let baseDate = self.clock.now()
        func resetSubcase() {
            try? FileManager.default.removeItem(at: self.tempDirectory.appendingPathComponent("MobileSegment"))
            self.defaults.removePersistentDomain(forName: self.suiteName)
            self.clock = MockObserverClock(now: baseDate)
            self.captured = false
        }

        // Subcase A: Early expiry in background unconfirmed with no video -> posts once & ends assertion.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))

            self.clock.advance(by: 2)
            assertion.expire?()
            let posted = await self.waitUntil { await scheduler.postCount == 1 && assertion.ends == 1 }
            XCTAssertTrue(posted)
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 1)
            XCTAssertEqual(assertion.ends, 1)

            // Foreground return clears delivered alert.
            manager.receiveScenePhase(.active)
            let cleared = await self.waitUntil { await scheduler.clearCount == 1 }
            XCTAssertTrue(cleared)
            let clearsAfterActive = await scheduler.clearCount
            XCTAssertEqual(clearsAfterActive, 1)
            manager.dismissAttention()
        }

        // Subcase A2: Synchronous duplicate .background immediately after assertion.expire?()
        // (before the expiry Task runs) must not cancel the expiry task or strand the expired assertion,
        // both before and after captureOn + 10 s.
        for extraAdvance in [2.0, 6.0] {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)

            self.clock.advance(by: extraAdvance)
            assertion.expire?()
            // Immediate synchronous duplicate .background before any await / task start:
            manager.receiveScenePhase(.background)
            let posted = await self.waitUntil { await scheduler.postCount == 1 && assertion.ends == 1 }
            XCTAssertTrue(posted, "expected expiry alert delivery for extraAdvance=\(extraAdvance)")
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 1)
            XCTAssertEqual(assertion.ends, 1)
            manager.dismissAttention()
        }

        // Subcase A3: Backgrounding right at/past the 5 s grace deadline (while still .starting,
        // before captureOn + 10 s) still acquires startAssertion and delivers the alert at 10 s.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            // Advance past the 5 s deadline without letting startingTimeoutTask resolve first,
            // then enter .background right at captureOn + 5.05 s (< captureOn + 10 s).
            self.clock.advance(by: 5.05)
            manager.receiveScenePhase(.background)
            await manager.reconcileScreencast(reason: .startingTimeout)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            XCTAssertEqual(assertion.ends, 0)
            let alertAt = self.clock.now().addingTimeInterval(4.95)
            let hasAlert = await self.waitForSleeper(at: alertAt)
            XCTAssertTrue(hasAlert)
            self.clock.advance(by: 4.95)
            let delivered = await self.waitUntil { await scheduler.postCount == 1 && assertion.ends == 1 }
            XCTAssertTrue(delivered)
            manager.dismissAttention()
        }

        // Subcase B: Early expiry when late live video is already on disk -> .active, 0 posts, ends assertion.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))

            let session = UUID()
            let segment = UUID()
            let now = self.clock.now()
            var live = self.runtime(sessionID: session, state: .writerOpen, startedAt: now, lastSeenAt: now, segmentID: segment, acceptedFrameCount: 1)
            live.launchedAt = now
            live.sessionHasVideo = true
            try self.write(live)
            try writeLiveness(root: self.tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: now, acceptedFrameCount: 1)

            assertion.expire?()
            let active = await self.waitUntil {
                if case .active = manager.state { return assertion.ends == 1 }
                return false
            }
            XCTAssertTrue(active)
            guard case .active = manager.state else { return XCTFail("expected .active on early expiry with video on disk") }
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 0)
            XCTAssertEqual(assertion.ends, 1)
        }

        // Subcase B2: Early expiry when runtime is .writerOpen with video BUT screen.mp4 is already
        // finalized on disk must NOT promote to .active, still suppresses the unconfirmed alert, and ends assertion.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)

            let session = UUID()
            let segment = UUID()
            let now = self.clock.now()
            var live = self.runtime(sessionID: session, state: .writerOpen, startedAt: now, lastSeenAt: now, segmentID: segment, acceptedFrameCount: 1)
            live.launchedAt = now
            live.sessionHasVideo = true
            try self.write(live)
            try writeLiveness(root: self.tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: now, acceptedFrameCount: 1)
            let screenURL = MobileSegmentScreencastPaths.url(
                root: self.tempDirectory,
                relativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: segment)
            )
            try FileManager.default.createDirectory(at: screenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("mp4".utf8).write(to: screenURL)

            assertion.expire?()
            await self.settleAsyncTasks()
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed), "finalized screen.mp4 must not promote to .active")
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 0)
            XCTAssertEqual(assertion.ends, 1)
            manager.dismissAttention()
        }

        // Subcase C: Early expiry racing concurrently with 10 s timer suspended in isAuthorizedForAlerts() -> posts at most once.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            await scheduler.armAuthSuspension()
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            let hasAlert = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasAlert)
            self.clock.advance(by: 5)
            await scheduler.waitForAuthEntered()

            // Fire assertion expiry while timer is suspended inside isAuthorizedForAlerts().
            // UIKit requires endBackgroundTask synchronously before the expiration handler returns.
            assertion.expire?()
            XCTAssertEqual(assertion.ends, 1, "startAssertion must end synchronously on in-flight expiry")
            await scheduler.resumeAuth(true)
            await self.settleAsyncTasks()

            let posts = await scheduler.postCount
            XCTAssertLessThanOrEqual(posts, 1)
            XCTAssertEqual(assertion.ends, 1)

            // Verify dismissAttention clears state cleanly.
            manager.dismissAttention()
            await self.settleAsyncTasks()
        }

        // Subcase C2: Cancelled suspended alert flight cannot block a subsequent attempt's alert
        // delivery or clobber its active startAssertion when the zombie continuation later resumes.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            await scheduler.armAuthSuspension()
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace1 = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace1)
            self.clock.advance(by: 5)
            let enteredUnconfirmed1 = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed1)
            let hasAlert1 = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasAlert1)
            self.clock.advance(by: 5)
            await scheduler.waitForAuthEntered()

            // Return to foreground (cancels flight #1 and ends assertion #1), then start attempt #2 and re-background
            // while flight #1's XPC authorization continuation is STILL suspended.
            manager.receiveScenePhase(.active)
            XCTAssertEqual(assertion.ends, 1)
            self.captured = false
            manager.dismissAttention()
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace2 = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace2)
            self.clock.advance(by: 5)
            let enteredUnconfirmed2 = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed2)
            XCTAssertEqual(manager.state, .needsAttention(.unconfirmed))
            let hasAlert2 = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasAlert2)

            // Attempt #2's own alert timer fires and posts once while zombie flight #1 is STILL suspended.
            self.clock.advance(by: 5)
            let delivered2 = await self.waitUntil { await scheduler.postCount == 1 && assertion.ends == 2 }
            XCTAssertTrue(delivered2)
            let postsAfterAlert2 = await scheduler.postCount
            XCTAssertEqual(postsAfterAlert2, 1)
            XCTAssertEqual(assertion.ends, 2)

            // Now resume zombie flight #1's suspended continuation: must NOT post a second alert
            // and must NOT double-end startAssertion.
            await scheduler.resumeAuth(true)
            await self.settleAsyncTasks()
            let postsAfterZombieResume = await scheduler.postCount
            XCTAssertEqual(postsAfterZombieResume, 1)
            XCTAssertEqual(assertion.ends, 2)
            manager.dismissAttention()
        }

        // Subcase C3: A duplicate .background phase delivery while an active alert delivery is
        // suspended at now >= captureOn + 10 s must not cancel the flight or end startAssertion.
        do {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            await scheduler.armAuthSuspension()
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed)
            let hasAlert = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasAlert)
            self.clock.advance(by: 5)
            await scheduler.waitForAuthEntered()

            manager.receiveScenePhase(.background)
            XCTAssertEqual(assertion.ends, 0, "duplicate .background at now >= alertAt must keep active delivery and assertion alive")

            await scheduler.resumeAuth(true)
            let delivered = await self.waitUntil { await scheduler.postCount == 1 && assertion.ends == 1 }
            XCTAssertTrue(delivered)
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 1)
            XCTAssertEqual(assertion.ends, 1)
            manager.dismissAttention()
        }

        // Subcase D: Verify beginStarting, dismiss, stop, and late video confirmation each clear a posted alert.
        for exitPath in ["beginStarting", "dismiss", "stop", "confirmVideo"] {
            resetSubcase()
            let assertion = StartAssertion()
            let scheduler = SpyAlertScheduler(authorized: true)
            let (_, manager) = self.makeHarness(assertion: assertion, alertScheduler: scheduler)
            manager.receiveScenePhase(.active)
            manager.notePickerWillOpen()
            self.clock.advance(by: 4)
            self.captured = true
            await manager.receiveCaptureStateChanged(true)
            manager.receiveScenePhase(.background)
            let hasGrace = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasGrace, exitPath)
            self.clock.advance(by: 5)
            let enteredUnconfirmed = await self.waitForState(.needsAttention(.unconfirmed), on: manager)
            XCTAssertTrue(enteredUnconfirmed, exitPath)
            let hasAlert = await self.waitForSleeper(at: self.clock.now().addingTimeInterval(5))
            XCTAssertTrue(hasAlert, exitPath)
            self.clock.advance(by: 5)
            let delivered = await self.waitUntil { await scheduler.postCount == 1 && assertion.ends == 1 }
            XCTAssertTrue(delivered, exitPath)
            let posts = await scheduler.postCount
            XCTAssertEqual(posts, 1, exitPath)

            switch exitPath {
            case "beginStarting":
                manager.beginStarting()
            case "dismiss":
                manager.dismissAttention()
            case "stop":
                self.captured = false
                await self.settleStop(manager, reason: .captureStateChanged)
            case "confirmVideo":
                let session = UUID()
                let segment = UUID()
                let now = self.clock.now()
                var live = self.runtime(sessionID: session, state: .writerOpen, startedAt: now, lastSeenAt: now, segmentID: segment, acceptedFrameCount: 1)
                live.launchedAt = now
                live.sessionHasVideo = true
                try self.write(live)
                try writeLiveness(root: self.tempDirectory, sessionID: session, segmentID: segment, lastSeenAt: now, acceptedFrameCount: 1)
                await manager.reconcileScreencast(reason: .darwinNotification)
            default:
                break
            }
            let cleared = await self.waitUntil { await scheduler.clearCount == 1 }
            XCTAssertTrue(cleared, "expected clearAlert on \(exitPath)")
            let clears = await scheduler.clearCount
            XCTAssertEqual(clears, 1, "expected clearAlert on \(exitPath)")
            manager.clearStarting()
            manager.dismissAttention()
        }
    }

    func testLegacyAttemptJSONDecodeAndPersistedAlertedNeverDoubleAlerts() async throws {
        // Literal pre-change Attempt JSON (no "alerted" key).
        let opened = self.clock.now()
        let captureOn = opened.addingTimeInterval(4)
        let legacyJSON = """
        [{"opened":\(opened.timeIntervalSinceReferenceDate),"alreadyCaptured":false,"captureOn":\(captureOn.timeIntervalSinceReferenceDate),"outcome":"unconfirmed"}]
        """
        self.defaults.set(Data(legacyJSON.utf8), forKey: "screencast.attempts")

        let scheduler1 = SpyAlertScheduler(authorized: true)
        let assertion1 = StartAssertion()
        self.captured = true
        self.clock.advance(by: 9) // captureOn + 5 s (just entered unconfirmed)
        let (_, restored) = self.makeHarness(assertion: assertion1, alertScheduler: scheduler1)
        XCTAssertEqual(restored.state, .needsAttention(.unconfirmed))
        let preAlertLine = try XCTUnwrap(restored.diagnosticLines(captured: true).first { $0.hasPrefix("screen attempt:") })
        XCTAssertFalse(preAlertLine.contains("alerted="))

        // Background before captureOn + 10 s -> fires alert once and persists alerted=true.
        restored.receiveScenePhase(.background)
        let hasAlertSleeper = await self.waitForSleeper(at: captureOn.addingTimeInterval(10))
        XCTAssertTrue(hasAlertSleeper)
        self.clock.advance(by: 5)
        let posted1 = await self.waitUntil { await scheduler1.postCount == 1 }
        XCTAssertTrue(posted1)
        let posts1 = await scheduler1.postCount
        XCTAssertEqual(posts1, 1)
        let postAlertLine = try XCTUnwrap(restored.diagnosticLines(captured: true).first { $0.hasPrefix("screen attempt:") })
        XCTAssertTrue(postAlertLine.contains("alerted=true"))

        // Rewind clock before captureOn + 10 s and simulate process relaunch with persisted alerted=true -> must NOT double-alert.
        self.clock = MockObserverClock(now: captureOn.addingTimeInterval(7))
        let scheduler2 = SpyAlertScheduler(authorized: true)
        let assertion2 = StartAssertion()
        let (_, relaunched) = self.makeHarness(assertion: assertion2, alertScheduler: scheduler2)
        XCTAssertEqual(relaunched.state, .needsAttention(.unconfirmed))
        relaunched.receiveScenePhase(.background)
        self.clock.advance(by: 10)
        await self.settleAsyncTasks()
        let posts2 = await scheduler2.postCount
        XCTAssertEqual(posts2, 0)

        // Foreground return on relaunched process still clears the previously delivered alert.
        relaunched.receiveScenePhase(.active)
        let cleared2 = await self.waitUntil { await scheduler2.clearCount == 1 }
        XCTAssertTrue(cleared2)
        let clears2 = await scheduler2.clearCount
        XCTAssertEqual(clears2, 1)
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
