// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

@MainActor
final class ScreencastManagerTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var managers: [(ScreencastManager, MockObserverClock)] = []

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreencastManagerTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        self.suiteName = "ScreencastManagerTests.\(UUID().uuidString)"
        self.defaults = UserDefaults(suiteName: self.suiteName)
        self.defaults.removePersistentDomain(forName: self.suiteName)
    }

    override func tearDown() async throws {
        for (manager, clock) in self.managers {
            manager.stopObservingDarwin()
            manager.receiveScenePhase(.inactive)
            manager.cancelStarting()
            // This mock resumes canceled sleeps only when its time advances.
            clock.advance(by: ScreencastManager.startingTimeoutSeconds)
        }
        self.managers.removeAll()
        self.defaults.removePersistentDomain(forName: self.suiteName)
        self.defaults = nil
        self.suiteName = nil
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        try await super.tearDown()
    }

    @MainActor
    func testPickerTapOnlyEntersBoundedStarting() {
        let clock = MockObserverClock(now: ScreencastFixtures.start)
        let log = ScreencastCallLog()
        let manager = self.makeManager(clock: clock, callLog: log)

        manager.beginStarting()

        XCTAssertEqual(
            manager.state,
            .starting(startedAt: ScreencastFixtures.start, deadline: ScreencastFixtures.start.addingTimeInterval(20))
        )
        XCTAssertEqual(log.entries, [])
    }

    @MainActor
    func testPickerCancelLeavesNoActiveState() {
        let manager = self.makeManager()

        manager.beginStarting()
        manager.cancelStarting()

        XCTAssertEqual(manager.state, .off)
    }

    @MainActor
    func testAppGroupUnavailableSurfacesUnavailableNoBoundary() async {
        let log = ScreencastCallLog()
        let manager = self.makeManager(
            callLog: log,
            rootURLProvider: { throw AppGroupContainerError.unavailable(identifier: AppGroupContainer.identifier) }
        )

        await manager.reconcileScreencast(reason: .foreground)

        XCTAssertEqual(manager.state, .unavailable(.appGroupUnavailable))
        XCTAssertEqual(log.entries, [])
    }

    @MainActor
    func testStartingTimesOutToOff() async throws {
        let clock = MockObserverClock(now: ScreencastFixtures.start)
        let log = ScreencastCallLog()
        let manager = self.makeManager(clock: clock, callLog: log)

        manager.beginStarting()
        try await self.waitFor("starting timeout registration") {
            clock.pendingSleeperCount == 1
        }
        clock.advance(by: 20)
        try await self.waitFor("starting timeout reconciliation") {
            manager.state == .off
        }

        XCTAssertEqual(manager.state, .off)
    }

    @MainActor
    func testForegroundWhileStartingWaitsForCountdown() async {
        let clock = MockObserverClock(now: ScreencastFixtures.start)
        let log = ScreencastCallLog()
        let manager = self.makeManager(clock: clock, callLog: log)

        manager.beginStarting()
        await manager.reconcileScreencast(reason: .foreground)

        guard case .starting = manager.state else { return XCTFail("countdown can still be running") }
        clock.advance(by: 21)
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .off)
    }

    @MainActor
    func testForegroundWhileStartingWithFailedRuntimeSurfacesFinalizeFailed() async throws {
        let clock = MockObserverClock(now: ScreencastFixtures.start)
        let log = ScreencastCallLog()
        let manager = self.makeManager(clock: clock, callLog: log)

        manager.beginStarting()
        try self.write(
            ScreencastFixtures.runtime(state: .failed),
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )
        await manager.reconcileScreencast(reason: .foreground)

        XCTAssertEqual(manager.state, .needsAttention(.finalizeFailed))

        // The extension wrote no reason, and the export says so rather than nothing.
        let events = JournalEventStore(rootURL: JournalEventStore.directory(inAppGroupRoot: self.tempDirectory))
        let deadline = ContinuousClock.now + .seconds(2)
        while !events.diagnosticSection(now: clock.now()).contains("screencast failed_without_diagnostic"),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(events.diagnosticSection(now: clock.now()).contains("screencast failed_without_diagnostic"))
    }

    @MainActor
    func testRelaunchWhileStartingWithoutMarkerNoBoundary() {
        self.defaults.set(ScreencastFixtures.start.addingTimeInterval(-1), forKey: "screencast.startingDeadline")
        let clock = MockObserverClock(now: ScreencastFixtures.start)
        let log = ScreencastCallLog()

        let manager = self.makeManager(clock: clock, callLog: log)

        XCTAssertEqual(manager.state, .off)
        XCTAssertEqual(log.entries, [])
    }

    @MainActor
    func testFinalizedScreenRecordsClosingSegmentBeforeStopBoundary() async throws {
        let log = ScreencastCallLog()
        let engine = FakeScreencastEngine(sources: [.audio, .location, .screencast], callLog: log)
        let uploader = FakeScreencastUploader(callLog: log)
        let manager = self.makeManager(engine: engine, uploader: uploader)
        try self.write(ScreencastFixtures.runtime(state: .finalized, segmentID: ScreencastFixtures.segmentID), relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        try self.write(ScreencastFixtures.handoff(), relativePath: MobileSegmentScreencastPaths.handoffRelativePath())
        try self.writeScreenFile(segmentID: ScreencastFixtures.segmentID)

        await manager.reconcileScreencast(reason: .darwinNotification)

        XCTAssertEqual(log.entries, ["reconcileActiveSegments", "recordFinalized", "stopBoundary"])
        XCTAssertEqual(engine.currentScreencastSources, [.audio, .location])
        XCTAssertEqual(uploader.finalized, [ScreencastFixtures.segmentID])
        XCTAssertEqual(manager.state, .off)
    }

    @MainActor
    func testFinalizedScreenKeepsArtifactEndTimeButStopsSharedEngineNow() async throws {
        let log = ScreencastCallLog()
        let endedAt = ScreencastFixtures.start.addingTimeInterval(450)
        let reconciledAt = endedAt.addingTimeInterval(5)
        let engine = FakeScreencastEngine(sources: [.audio, .location, .screencast], callLog: log)
        let uploader = FakeScreencastUploader(callLog: log)
        let manager = self.makeManager(
            engine: engine,
            uploader: uploader,
            clock: MockObserverClock(now: reconciledAt)
        )
        try self.write(
            ScreencastFixtures.runtime(state: .finalized, segmentID: ScreencastFixtures.segmentID, lastSeenAt: endedAt),
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )
        try self.write(ScreencastFixtures.handoff(), relativePath: MobileSegmentScreencastPaths.handoffRelativePath())
        try self.writeScreenFile(segmentID: ScreencastFixtures.segmentID)

        await manager.reconcileScreencast(reason: .darwinNotification)

        XCTAssertEqual(uploader.finalizedDurationsBySegmentID[ScreencastFixtures.segmentID], 300)
        XCTAssertEqual(uploader.finalizedEndedAtBySegmentID[ScreencastFixtures.segmentID], endedAt)
        XCTAssertEqual(engine.stoppedAt, [reconciledAt])
        XCTAssertEqual(log.entries, ["reconcileActiveSegments", "recordFinalized", "stopBoundary"])
    }

    @MainActor
    func testRolloverHandlerPublishesNewHandoff() async throws {
        let darwin = StubScreencastDarwin()
        let engine = FakeScreencastEngine(
            sources: [.audio, .location, .screencast],
            handoff: ScreencastFixtures.handoff(sourceSet: [.audio, .location, .screencast])
        )
        let manager = self.makeManager(
            engine: engine,
            uploader: FakeScreencastUploader(),
            darwin: darwin
        )
        try self.write(ScreencastFixtures.handoff(sourceSet: [.audio, .location, .screencast]), relativePath: MobileSegmentScreencastPaths.handoffRelativePath())

        let result = engine.screencastRolloverHandler?(ScreencastFixtures.handoff(
            revision: 3,
            sourceSet: [.audio, .location, .screencast],
            segmentID: ScreencastFixtures.nextSegmentID
        ))
        XCTAssertEqual(result, true)

        let handoff = try self.readHandoff()
        XCTAssertEqual(handoff.segmentID, ScreencastFixtures.nextSegmentID)
        XCTAssertEqual(Set(handoff.sourceSet), [.audio, .location, .screencast])
        XCTAssertGreaterThan(handoff.revision, 1)
        XCTAssertEqual(darwin.postCallCount, 1)
        XCTAssertEqual(self.defaults.bool(forKey: "screencast.enrolled"), true)
        _ = manager
    }

    // MARK: - Acceptance Test K: Direct publishRolloverHandoff tests
    @MainActor
    func testPublishRolloverHandoffHealthyRootReturnsTrue() throws {
        let manager = self.makeManager()
        let record = ScreencastFixtures.handoff(
            revision: 5,
            sourceSet: [.audio, .location, .screencast],
            segmentID: ScreencastFixtures.nextSegmentID
        )

        let success = manager.publishRolloverHandoff(record)
        XCTAssertTrue(success)

        let onDisk = try self.readHandoff()
        XCTAssertGreaterThanOrEqual(onDisk.revision, 5)
        XCTAssertEqual(onDisk.segmentID, ScreencastFixtures.nextSegmentID)
    }

    @MainActor
    func testPublishRolloverHandoffFailureReturnsFalse() {
        let manager = self.makeManager(rootURLProvider: {
            throw AppGroupContainerError.unavailable(identifier: "unavailable.app.group")
        })
        let record = ScreencastFixtures.handoff(
            revision: 5,
            sourceSet: [.audio, .location, .screencast],
            segmentID: ScreencastFixtures.nextSegmentID
        )

        let success = manager.publishRolloverHandoff(record)
        XCTAssertFalse(success)

        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDirectory,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: handoffURL.path))
    }

    @MainActor
    func testStartBoundaryWritesEnrolled() async throws {
        let engine = FakeScreencastEngine(
            sources: [.audio, .location],
            handoff: ScreencastFixtures.handoff(sourceSet: [.audio, .location, .screencast])
        )
        let manager = self.makeManager(engine: engine, uploader: FakeScreencastUploader())
        try self.write(ScreencastFixtures.runtime(state: .broadcastStarted), relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())

        await manager.reconcileScreencast(reason: .darwinNotification)

        XCTAssertEqual(self.defaults.bool(forKey: "screencast.enrolled"), true)
    }

    @MainActor
    func testKeepLivePartWritesEnrolled() async throws {
        let engine = FakeScreencastEngine(sources: [.audio, .location, .screencast])
        let manager = self.makeManager(engine: engine, uploader: FakeScreencastUploader())
        try self.write(
            ScreencastFixtures.runtime(state: .finishing, segmentID: ScreencastFixtures.segmentID),
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )
        try self.write(
            ScreencastFixtures.handoff(sourceSet: [.audio, .location, .screencast], segmentID: ScreencastFixtures.segmentID),
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        try self.writePartFile(segmentID: ScreencastFixtures.segmentID)
        try self.writeLiveness(segmentID: ScreencastFixtures.segmentID, lastSeenAt: ScreencastFixtures.start.addingTimeInterval(5))

        await manager.reconcileScreencast(reason: .darwinNotification)

        XCTAssertEqual(self.defaults.bool(forKey: "screencast.enrolled"), true)
    }

    @MainActor
    func testDarwinObserverReceivesNotification() async throws {
        let darwin = StubScreencastDarwin()
        let log = ScreencastCallLog()
        let manager = self.makeManager(
            callLog: log,
            darwin: darwin
        )

        manager.startObservingDarwin()
        darwin.fire()
        try await self.waitFor("Darwin notification reconciliation") {
            log.entries == ["reconcileActiveSegments"]
        }

        XCTAssertEqual(darwin.startCallCount, 1)
        XCTAssertEqual(log.entries, ["reconcileActiveSegments"])
    }

    @MainActor
    func testEnrolledStatePersistsAcrossManagerInstances() {
        let firstManager = self.makeManager(defaults: self.defaults)
        firstManager.beginStarting()
        self.defaults.set(true, forKey: "screencast.enrolled")

        let secondManager = self.makeManager(defaults: self.defaults)

        XCTAssertTrue(secondManager.isEnrolled)
    }

    @MainActor
    func testEnrolledStateIsFalseByDefault() {
        let manager = self.makeManager(defaults: self.defaults)

        XCTAssertFalse(manager.isEnrolled)
    }

    @MainActor
    func testEnrolledDefaultsSuiteIsolation() {
        let customDefaults = self.defaults!
        customDefaults.set(true, forKey: "screencast.enrolled")

        let manager = ScreencastManager(
            engine: FakeScreencastEngine(),
            uploader: FakeScreencastUploader(),
            clock: MockObserverClock(now: ScreencastFixtures.start),
            defaults: customDefaults,
            rootURLProvider: { [root = self.tempDirectory!] in root },
            darwin: StubScreencastDarwin()
        )

        _ = manager
        XCTAssertNil(UserDefaults.standard.object(forKey: "screencast.enrolled"))
    }

    @MainActor
    func testMissedTerminalStateClosesRetainedBoundaryBeforeNewRecording() async throws {
        let log = ScreencastCallLog()
        let engine = FakeScreencastEngine(sources: [], callLog: log)
        let uploader = FakeScreencastUploader(callLog: log)
        let manager = self.makeManager(engine: engine, uploader: uploader)

        let session1 = UUID(uuidString: "00000000-0000-0000-0000-000000000111")!
        let segment1 = UUID(uuidString: "00000000-0000-0000-0000-000000000222")!
        try self.write(
            ScreencastFixtures.runtime(sessionID: session1, revision: 1, state: .broadcastStarted, segmentID: nil),
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )
        await manager.reconcileScreencast(reason: .darwinNotification)
        XCTAssertEqual(engine.currentScreencastSources, [.screencast])

        try self.write(
            ScreencastFixtures.handoff(sessionID: session1, revision: 2, segmentID: segment1),
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )

        let session2 = UUID(uuidString: "00000000-0000-0000-0000-000000000333")!
        try self.write(
            ScreencastFixtures.runtime(sessionID: session2, revision: 1, state: .broadcastStarted, segmentID: nil),
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )

        await manager.reconcileScreencast(reason: .darwinNotification)

        XCTAssertEqual(engine.currentScreencastSources, [.screencast])
        XCTAssertEqual(log.entries, ["reconcileActiveSegments", "startBoundary", "reconcileActiveSegments", "stopBoundary", "startBoundary"])
        let published = try MobileSegmentScreencastJSONStore.read(
            MobileSegmentScreencastHandoffRecord.self,
            from: MobileSegmentScreencastPaths.url(
                root: self.tempDirectory,
                relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
            )
        )
        XCTAssertEqual(published.sessionID, session2)
    }

    @MainActor
    func testStorageLowAttentionState() async throws {
        let log = ScreencastCallLog()
        let engine = FakeScreencastEngine(sources: [.screencast], callLog: log)
        let uploader = FakeScreencastUploader(callLog: log)
        let manager = self.makeManager(engine: engine, uploader: uploader)

        let diagnostic = ScreencastFixtures.diagnostic(reason: .storageLow, segmentID: ScreencastFixtures.segmentID)
        try self.write(diagnostic, relativePath: MobileSegmentScreencastPaths.screenDiagnosticRelativePath(segmentID: ScreencastFixtures.segmentID))
        try self.write(ScreencastFixtures.runtime(state: .failed, segmentID: ScreencastFixtures.segmentID), relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        try self.write(ScreencastFixtures.handoff(), relativePath: MobileSegmentScreencastPaths.handoffRelativePath())

        await manager.reconcileScreencast(reason: .darwinNotification)

        XCTAssertEqual(manager.state, .needsAttention(.storageLow))
        // A window that failed for lack of space is a failed window, its loss recorded,
        // never a window that simply had nothing in it.
        XCTAssertEqual(uploader.failures.map(\.segmentID), [ScreencastFixtures.segmentID])
        XCTAssertEqual(uploader.failures.first?.reason, "storage_low")
        XCTAssertTrue(uploader.noArtifacts.isEmpty)
    }

    @MainActor
    func testStorageLowSurvivesTheRecordFailingOnAFullDisk() async throws {
        let log = ScreencastCallLog()
        let engine = FakeScreencastEngine(sources: [.screencast], callLog: log)
        let uploader = FakeScreencastUploader(callLog: log)
        uploader.recordFailedError = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let manager = self.makeManager(engine: engine, uploader: uploader)

        let diagnostic = ScreencastFixtures.diagnostic(reason: .storageLow, segmentID: ScreencastFixtures.segmentID)
        try self.write(diagnostic, relativePath: MobileSegmentScreencastPaths.screenDiagnosticRelativePath(segmentID: ScreencastFixtures.segmentID))
        try self.write(ScreencastFixtures.runtime(state: .failed, segmentID: ScreencastFixtures.segmentID), relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        try self.write(ScreencastFixtures.handoff(), relativePath: MobileSegmentScreencastPaths.handoffRelativePath())

        await manager.reconcileScreencast(reason: .darwinNotification)

        XCTAssertEqual(manager.state, .needsAttention(.storageLow))
    }

    @MainActor
    func testDismissAttentionClearsStickyFaultAndIgnoresActiveOrStartingStates() async throws {
        let log = ScreencastCallLog()
        let engine = FakeScreencastEngine(sources: [.screencast], callLog: log)
        let uploader = FakeScreencastUploader(callLog: log)
        let manager = self.makeManager(engine: engine, uploader: uploader)

        let diagnostic = ScreencastFixtures.diagnostic(reason: .storageLow, segmentID: ScreencastFixtures.segmentID)
        let diagURL = MobileSegmentScreencastPaths.url(
            root: self.tempDirectory,
            relativePath: MobileSegmentScreencastPaths.screenDiagnosticRelativePath(segmentID: ScreencastFixtures.segmentID)
        )
        try self.write(diagnostic, relativePath: MobileSegmentScreencastPaths.screenDiagnosticRelativePath(segmentID: ScreencastFixtures.segmentID))
        try self.write(ScreencastFixtures.runtime(state: .failed, segmentID: ScreencastFixtures.segmentID), relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        try self.write(ScreencastFixtures.handoff(), relativePath: MobileSegmentScreencastPaths.handoffRelativePath())

        await manager.reconcileScreencast(reason: .darwinNotification)
        XCTAssertEqual(manager.state, .needsAttention(.storageLow))

        manager.dismissAttention()
        XCTAssertEqual(manager.state, .off)
        // Non-orphan diagnostic survives on disk for diagnosticLines export.
        XCTAssertTrue(FileManager.default.fileExists(atPath: diagURL.path))
        XCTAssertTrue(manager.diagnosticLines(captured: false).contains { $0.contains("diagnostic=storage_low") })

        // Subsequent reconcile must not re-raise the dismissed terminal session.
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .off)

        // Negative twin 1: dismissAttention is a strict no-op while .starting.
        manager.beginStarting()
        guard case .starting = manager.state else {
            return XCTFail("Expected .starting")
        }
        manager.dismissAttention()
        guard case .starting = manager.state else {
            return XCTFail("dismissAttention must be a no-op during .starting")
        }
        manager.cancelStarting()

        // Negative twin 2: live non-terminal broadcast in .needsAttention(.noVideo) is NOT
        // blacklisted in priorTerminal — late frames still adopt and transition to .active,
        // and dismissAttention is a strict no-op once .active.
        let liveSessionID = UUID()
        let liveSegmentID = UUID()
        let clock = MockObserverClock(now: ScreencastFixtures.start)
        let liveManager = self.makeManager(
            engine: FakeScreencastEngine(sources: [], callLog: log),
            uploader: FakeScreencastUploader(callLog: log),
            clock: clock
        )
        liveManager.beginStarting()
        let liveRuntime = MobileSegmentScreencastRuntimeRecord(
            revision: 1,
            sessionID: liveSessionID,
            state: .writerOpen,
            startedAt: ScreencastFixtures.start,
            lastSeenAt: ScreencastFixtures.start,
            currentSegmentID: liveSegmentID,
            currentHandoffRevision: 1,
            acceptedFrameCount: 0,
            droppedFrameCount: 0
        )
        try self.write(liveRuntime, relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        try self.write(
            ScreencastFixtures.handoff(sessionID: liveSessionID, segmentID: liveSegmentID),
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        try self.writePartFile(segmentID: liveSegmentID)
        clock.advance(by: ScreencastManager.startingTimeoutSeconds + 1)
        let zeroFrameLiveness = MobileSegmentScreencastSegmentLiveness(
            sessionID: liveSessionID,
            segmentID: liveSegmentID,
            handoffRevision: 1,
            lastSeenAt: clock.now(),
            acceptedFrameCount: 0,
            droppedFrameCount: 0
        )
        try self.write(
            zeroFrameLiveness,
            relativePath: MobileSegmentScreencastPaths.screenLivenessRelativePath(segmentID: liveSegmentID)
        )
        await liveManager.reconcileScreencast(reason: .startingTimeout)
        XCTAssertEqual(liveManager.state, .needsAttention(.noVideo))

        liveManager.dismissAttention()
        XCTAssertEqual(liveManager.state, .off)
        XCTAssertNotEqual(self.defaults.string(forKey: "screencast.priorTerminal"), liveSessionID.uuidString)

        // Late video frames arrive for the same live session: reconcile must still adopt them.
        var liveWithFrames = MobileSegmentScreencastRuntimeRecord(
            revision: 2,
            sessionID: liveSessionID,
            state: .writerOpen,
            startedAt: ScreencastFixtures.start,
            lastSeenAt: clock.now(),
            currentSegmentID: liveSegmentID,
            currentHandoffRevision: 1,
            acceptedFrameCount: 5,
            droppedFrameCount: 0
        )
        liveWithFrames.sessionHasVideo = true
        try self.write(liveWithFrames, relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        let activeFrameLiveness = MobileSegmentScreencastSegmentLiveness(
            sessionID: liveSessionID,
            segmentID: liveSegmentID,
            handoffRevision: 1,
            lastSeenAt: clock.now(),
            acceptedFrameCount: 5,
            droppedFrameCount: 0
        )
        try self.write(
            activeFrameLiveness,
            relativePath: MobileSegmentScreencastPaths.screenLivenessRelativePath(segmentID: liveSegmentID)
        )
        await liveManager.reconcileScreencast(reason: .darwinNotification)
        guard case .active(let activeSessionID, _, _) = liveManager.state else {
            return XCTFail("Expected live broadcast to transition to .active on late frames, got \(liveManager.state)")
        }
        XCTAssertEqual(activeSessionID, liveSessionID)

        // Strict no-op while .active.
        liveManager.dismissAttention()
        guard case .active(let stillActiveID, _, _) = liveManager.state else {
            return XCTFail("dismissAttention must be a no-op during .active")
        }
        XCTAssertEqual(stillActiveID, liveSessionID)
    }

    @MainActor
    func testUnavailableAppGroupRecoversToOffWhenRootReopensWithNoRuntime() async {
        var rootAvailable = false
        let root = self.tempDirectory!
        let manager = self.makeManager(rootURLProvider: {
            if !rootAvailable {
                throw NSError(domain: "AppGroupTest", code: 1)
            }
            return root
        })

        await manager.reconcileScreencast(reason: .launch)
        XCTAssertEqual(manager.state, .unavailable(.appGroupUnavailable))

        rootAvailable = true
        await manager.reconcileScreencast(reason: .manualRetry)
        XCTAssertEqual(manager.state, .off)

        // Also recovers from .unavailable when a prior dismissed runtime is still on disk.
        let dismissedSessionID = ScreencastFixtures.sessionID
        self.defaults.set(dismissedSessionID.uuidString, forKey: "screencast.priorTerminal")
        try? self.write(
            ScreencastFixtures.runtime(sessionID: dismissedSessionID, state: .failed, segmentID: ScreencastFixtures.segmentID),
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )
        rootAvailable = false
        await manager.reconcileScreencast(reason: .foreground)
        XCTAssertEqual(manager.state, .unavailable(.appGroupUnavailable))
        rootAvailable = true
        await manager.reconcileScreencast(reason: .manualRetry)
        XCTAssertEqual(manager.state, .off)
    }
}

private extension ScreencastManagerTests {
    @MainActor
    func makeManager(
        engine: FakeScreencastEngine = FakeScreencastEngine(),
        uploader: FakeScreencastUploader = FakeScreencastUploader(),
        clock: MockObserverClock = MockObserverClock(now: ScreencastFixtures.start),
        defaults: UserDefaults? = nil,
        callLog: ScreencastCallLog? = nil,
        rootURLProvider: (() throws -> URL)? = nil,
        darwin: any ScreencastDarwinNotifying = StubScreencastDarwin()
    ) -> ScreencastManager {
        let chosenEngine = callLog.map { FakeScreencastEngine(sources: engine.currentScreencastSources, handoff: engine.nextHandoff, callLog: $0) } ?? engine
        let chosenUploader = callLog.map { FakeScreencastUploader(callLog: $0) } ?? uploader
        let root = self.tempDirectory!
        let manager = ScreencastManager(
            engine: chosenEngine,
            uploader: chosenUploader,
            clock: clock,
            defaults: defaults ?? self.defaults,
            rootURLProvider: rootURLProvider ?? { root },
            darwin: darwin
        )
        self.managers.append((manager, clock))
        return manager
    }

    func write<T: Encodable>(_ value: T, relativePath: String) throws {
        let url = MobileSegmentScreencastPaths.url(root: self.tempDirectory, relativePath: relativePath)
        try MobileSegmentScreencastJSONStore.write(value, to: url)
    }

    func writeScreenFile(segmentID: UUID) throws {
        let url = MobileSegmentScreencastPaths.url(root: self.tempDirectory, relativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: segmentID))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("screen".utf8).write(to: url)
    }

    func writePartFile(segmentID: UUID) throws {
        let url = MobileSegmentScreencastPaths.url(root: self.tempDirectory, relativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: segmentID))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("part".utf8).write(to: url)
    }

    func writeLiveness(segmentID: UUID, lastSeenAt: Date) throws {
        let liveness = MobileSegmentScreencastSegmentLiveness(
            sessionID: ScreencastFixtures.sessionID,
            segmentID: segmentID,
            handoffRevision: 1,
            lastSeenAt: lastSeenAt,
            acceptedFrameCount: 1,
            droppedFrameCount: 0
        )
        try self.write(liveness, relativePath: MobileSegmentScreencastPaths.screenLivenessRelativePath(segmentID: segmentID))
    }

    func readHandoff() throws -> MobileSegmentScreencastHandoffRecord {
        let url = MobileSegmentScreencastPaths.url(
            root: self.tempDirectory,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        return try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastHandoffRecord.self, from: url)
    }

    @MainActor
    func waitFor(_ label: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(label)")
    }
}
