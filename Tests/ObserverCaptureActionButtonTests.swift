// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AppIntents
import Foundation
import os
import XCTest

@MainActor
private final class ActionButtonControlReloadSpy: ObserverCaptureControlReloading {
    private(set) var kinds: [String] = []

    func reloadControls(ofKind kind: String) {
        self.kinds.append(kind)
    }
}

@MainActor
private final class StubObserverSessionController: ObserverSessionControlling {
    var isCaptureActive = false
    var isCaptureStopping = false
    var currentMirrorSession: AppGroupMirror.SessionState = .notLive
    var permission: AppGroupMirror.MicrophonePermissionSnapshot = .granted
    var startResult = true
    var stopResult = true
    var startedAt = Date(timeIntervalSince1970: 1_776_144_500)

    private(set) var startCalls = 0
    private(set) var stopCalls = 0

    func currentMicrophonePermission() -> AppGroupMirror.MicrophonePermissionSnapshot {
        self.permission
    }

    func startCaptureSession(mode: ObserverMode) async -> Bool {
        self.startCalls += 1
        if self.startResult {
            self.isCaptureStopping = false
            self.isCaptureActive = true
            self.currentMirrorSession = .live(mode: mode, startedAt: self.startedAt)
        }
        return self.startResult
    }

    func stopCaptureSession() async -> Bool {
        self.stopCalls += 1
        if self.stopResult {
            self.isCaptureStopping = false
            self.isCaptureActive = false
            self.currentMirrorSession = .notLive
        }
        return self.stopResult
    }

    /// Audio comes on some other way: a second press, or the switch in the app.
    func audioCameOn() {
        self.isCaptureActive = true
        self.currentMirrorSession = .live(mode: .meeting, startedAt: self.startedAt)
    }
}

private enum ActionButtonTestError: Error, Equatable {
    case foregroundCancelled
}

nonisolated final class ObserverCaptureActionButtonTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ObserverCaptureActionButtonTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        self.suiteName = "ObserverCaptureActionButtonTests.\(UUID().uuidString)"
        UserDefaults(suiteName: self.suiteName)?.removePersistentDomain(forName: self.suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        self.tempDirectory = nil
        self.suiteName = nil
        super.tearDown()
    }

    @MainActor
    func testSessionStateCallbackFiresOnlyOnLiveEntryTerminalExitAndPermissionDenied() async throws {
        let recorder = MockObserverRecorder()
        let clock = MockObserverClock()
        let liveActivity = MockObserverLiveActivity()
        let defaults = UserDefaults(suiteName: self.suiteName)!
        let mirrorRoot = self.tempDirectory.appendingPathComponent("mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        let fixedNow = clock.now()
        let mirror = AppGroupMirror(rootURLProvider: { mirrorRoot }, now: { fixedNow }, reloadTimelines: {})
        let controls = ActionButtonControlReloadSpy()
        var recordedStates: [ObserverState] = []
        var micPermission: AppGroupMirror.MicrophonePermissionSnapshot = .granted
        var conflictStateContinuation: CheckedContinuation<Void, Never>?

        let uploader = MobileSegmentUploader(
            store: MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment", isDirectory: true)),
            clock: clock
        )
        let engine = MobileSegmentEngine(uploader: uploader, clock: clock)
        let manager = ObserverManager(
            recorder: recorder,
            mobileSegmentEngine: engine,
            journalEvents: uploader.journalEvents,
            clock: clock,
            liveActivity: liveActivity,
            defaults: defaults,
            onSessionStateChanged: { state in
                recordedStates.append(state)
                ObserverManagerMirrorBridge.handleStateChange(
                    state,
                    mirror: mirror,
                    microphonePermission: { micPermission },
                    controls: controls
                )
                if state == .error(.audioSessionConflict) {
                    conflictStateContinuation?.resume()
                    conflictStateContinuation = nil
                }
            },
            microphonePermissionProvider: { micPermission }
        )

        // Start: must not emit for `.starting`, only once `.active` is reached.
        let started = await manager.startSession(mode: .meeting)
        XCTAssertEqual(started, .started)
        XCTAssertEqual(recordedStates.count, 1)
        guard case .active(let session) = recordedStates.first else {
            return XCTFail("expected .active callback, got \(recordedStates)")
        }
        XCTAssertEqual(mirror.snapshot()?.session, .live(mode: .meeting, startedAt: session.startedAt))
        XCTAssertEqual(controls.kinds, [observerCaptureControlKind])

        // Hold stop in flight (`.stopping`) and verify no premature `.notLive` fires and concurrent callers wait.
        var stopEnteredContinuation: CheckedContinuation<Void, Never>?
        var releaseStopContinuation: CheckedContinuation<Void, Never>?
        recorder.onStopCall = {
            stopEnteredContinuation?.resume()
            stopEnteredContinuation = nil
            await withCheckedContinuation { continuation in
                releaseStopContinuation = continuation
            }
        }

        let stopEntered = Task { @MainActor in
            await withCheckedContinuation { continuation in
                stopEnteredContinuation = continuation
            }
        }
        let firstStopTask = Task { @MainActor in
            await manager.stopSession()
        }
        await stopEntered.value

        XCTAssertEqual(manager.state, .stopping)
        XCTAssertEqual(recordedStates.count, 1, "entering .stopping must not emit .notLive before teardown finishes")

        var concurrentToggleCompleted = false
        let concurrentToggle = Task { @MainActor in
            let ok = await self.press(manager)
            concurrentToggleCompleted = true
            return ok
        }
        await Task.yield()
        await Task.yield()
        XCTAssertFalse(concurrentToggleCompleted, "toggle during .stopping must await teardown completion")

        releaseStopContinuation?.resume()
        releaseStopContinuation = nil
        recorder.onStopCall = nil

        let stopOutcome = await firstStopTask.value
        let toggleStopOk = await concurrentToggle.value
        XCTAssertEqual(stopOutcome, .stopped)
        XCTAssertTrue(toggleStopOk)
        XCTAssertEqual(manager.state, .idle)
        XCTAssertEqual(recordedStates.count, 2)
        XCTAssertEqual(recordedStates.last, .idle)
        XCTAssertEqual(mirror.snapshot()?.session, .notLive)
        XCTAssertEqual(controls.kinds.count, 2)

        // Start after background system end (mediaServicesReset) also publishes terminal non-live state.
        let restarted = await manager.startSession(mode: .meeting)
        XCTAssertEqual(restarted, .started)
        XCTAssertEqual(recordedStates.count, 3)

        let conflictObserved = Task { @MainActor in
            await withCheckedContinuation { continuation in
                conflictStateContinuation = continuation
            }
        }
        recorder.emitEngineFault(.mediaServicesReset)
        await conflictObserved.value
        XCTAssertEqual(manager.state, .error(.audioSessionConflict))
        XCTAssertEqual(recordedStates.count, 4)
        XCTAssertEqual(recordedStates.last, .error(.audioSessionConflict))
        XCTAssertEqual(mirror.snapshot()?.session, .notLive)
        XCTAssertEqual(controls.kinds.count, 4)

        // Permission refusal from `.idle -> .starting -> .error(.permissionDenied)` notifies once.
        recorder.permissionGranted = false
        micPermission = .denied
        let refused = await manager.startCaptureSession(mode: .meeting)
        XCTAssertFalse(refused)
        XCTAssertEqual(recordedStates.last, .error(.permissionDenied))
        XCTAssertEqual(mirror.snapshot()?.microphonePermission, .denied)
    }

    @MainActor
    func testStartSessionDuringStoppingAwaitsTeardownThenStarts() async {
        let recorder = MockObserverRecorder()
        let clock = MockObserverClock()
        let liveActivity = MockObserverLiveActivity()
        let defaults = UserDefaults(suiteName: self.suiteName)!
        let uploader = MobileSegmentUploader(
            store: MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment2", isDirectory: true)),
            clock: clock
        )
        let engine = MobileSegmentEngine(uploader: uploader, clock: clock)
        let manager = ObserverManager(
            recorder: recorder,
            mobileSegmentEngine: engine,
            journalEvents: uploader.journalEvents,
            clock: clock,
            liveActivity: liveActivity,
            defaults: defaults
        )

        let initialStarted = await manager.startCaptureSession(mode: .meeting)
        XCTAssertTrue(initialStarted)

        var stopEnteredContinuation: CheckedContinuation<Void, Never>?
        var releaseStopContinuation: CheckedContinuation<Void, Never>?
        recorder.onStopCall = {
            stopEnteredContinuation?.resume()
            stopEnteredContinuation = nil
            await withCheckedContinuation { continuation in
                releaseStopContinuation = continuation
            }
        }
        let stopEntered = Task { @MainActor in
            await withCheckedContinuation { continuation in
                stopEnteredContinuation = continuation
            }
        }
        let stopTask = Task { @MainActor in
            await manager.stopSession()
        }
        await stopEntered.value

        let restartTask = Task { @MainActor in
            await manager.startCaptureSession(mode: .meeting)
        }
        await Task.yield()
        XCTAssertEqual(recorder.startCallCount, 1)

        releaseStopContinuation?.resume()
        releaseStopContinuation = nil
        recorder.onStopCall = nil

        let stopOutcome = await stopTask.value
        let restartSucceeded = await restartTask.value
        XCTAssertEqual(stopOutcome, .stopped)
        XCTAssertTrue(restartSucceeded)
        XCTAssertEqual(recorder.startCallCount, 2)
        if case .active = manager.state {
            // expected
        } else {
            XCTFail("expected active session after waiting for in-flight stop, got \(manager.state)")
        }
    }

    @MainActor
    func testToggleCaptureSessionStartsThenStopsAndHonorsRefusals() async {
        let recorder = MockObserverRecorder()
        let clock = MockObserverClock()
        let liveActivity = MockObserverLiveActivity()
        let defaults = UserDefaults(suiteName: self.suiteName)!
        let uploader = MobileSegmentUploader(
            store: MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment3", isDirectory: true)),
            clock: clock
        )
        let engine = MobileSegmentEngine(uploader: uploader, clock: clock)
        let manager = ObserverManager(
            recorder: recorder,
            mobileSegmentEngine: engine,
            journalEvents: uploader.journalEvents,
            clock: clock,
            liveActivity: liveActivity,
            defaults: defaults
        )

        // 1st press starts.
        let firstToggle = await self.press(manager)
        XCTAssertTrue(firstToggle)
        XCTAssertTrue(manager.isCaptureActive)
        if case .active = manager.state {} else { XCTFail("expected .active") }

        // 2nd press stops.
        let secondToggle = await self.press(manager)
        XCTAssertTrue(secondToggle)
        XCTAssertFalse(manager.isCaptureActive)
        XCTAssertEqual(manager.state, .idle)

        // Toggle while `.starting` cancels/stops cleanly.
        recorder.permissionDelay = .seconds(1)
        let startTask = Task { @MainActor in
            await manager.startSession(mode: .meeting)
        }
        for _ in 0..<100 where manager.state != .starting {
            await Task.yield()
        }
        XCTAssertEqual(manager.state, .starting)
        let cancelToggle = await self.press(manager)
        XCTAssertTrue(cancelToggle)
        XCTAssertEqual(manager.state, .idle)
        _ = await startTask.value
        recorder.permissionDelay = nil

        // Glow hold refuses start.
        let heldForGlow = await manager.holdForGlow()
        XCTAssertTrue(heldForGlow)
        let refusedDuringGlow = await self.press(manager)
        XCTAssertFalse(refusedDuringGlow)
        let stopsBefore = recorder.stopCallCount
        let stoppedDuringGlow = await manager.stopCaptureSession()
        XCTAssertTrue(stoppedDuringGlow)
        XCTAssertEqual(recorder.stopCallCount, stopsBefore, "the microphone is the glow's, so a stop leaves it alone")
        await manager.releaseGlow()

        // Age gate refusal refuses start.
        let ageSuite = "ObserverCaptureActionButtonTests.age.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: ageSuite)?.removePersistentDomain(forName: ageSuite) }
        let ageStore = AgeSignalStore(suiteName: ageSuite)
        ageStore.saveOutcome(.stopped)
        let gatedManager = ObserverManager(
            recorder: recorder,
            mobileSegmentEngine: engine,
            journalEvents: uploader.journalEvents,
            clock: clock,
            liveActivity: liveActivity,
            defaults: defaults,
            ageGate: AgeSignalGate(isEnabled: true, store: ageStore)
        )
        let refusedByAgeGate = await self.press(gatedManager)
        XCTAssertFalse(refusedByAgeGate)
    }

    /// "start or stop audio" with solstone in front. False when it was refused.
    @MainActor
    private func press(_ controller: any ObserverSessionControlling) async -> Bool {
        let root = self.tempDirectory.appendingPathComponent("press-mirror", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            try await ObserverCaptureIntentExecution.performToggle(
                controller: controller,
                isForeground: true,
                canContinueInForeground: true,
                continueInForeground: {},
                mirror: AppGroupMirror(rootURLProvider: { root }, reloadTimelines: {}),
                controls: ActionButtonControlReloadSpy()
            )
            return true
        } catch {
            return false
        }
    }

    /// What iOS shows the owner for an intent's error.
    private func words(_ error: any Error) -> String? {
        (error as? any CustomLocalizedStringResourceConvertible).map { String(localized: $0.localizedStringResource) }
    }

    @MainActor
    func testIntentExecutionContinueInForegroundCallSkipAndThrowPaths() async throws {
        let mirrorRoot = self.tempDirectory.appendingPathComponent("intent-mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        let mirror = AppGroupMirror(rootURLProvider: { mirrorRoot }, reloadTimelines: {})
        let controls = ActionButtonControlReloadSpy()

        // 1. Background + permission undetermined + canContinueInForeground == true -> calls continueInForeground once then starts.
        let controller = StubObserverSessionController()
        controller.permission = .undetermined
        let foregroundCalls = OSAllocatedUnfairLock(initialState: 0)
        try await ObserverCaptureIntentExecution.performToggle(
            controller: controller,
            isForeground: false,
            canContinueInForeground: true,
            continueInForeground: { foregroundCalls.withLock { $0 += 1 } },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(foregroundCalls.withLock { $0 }, 1)
        XCTAssertEqual(controller.startCalls, 1)
        XCTAssertEqual(mirror.snapshot()?.session, .live(mode: .meeting, startedAt: controller.startedAt))
        XCTAssertEqual(controls.kinds.count, 1)

        // 2. Second toggle stops WITHOUT calling continueInForeground (even if permission field is non-granted).
        try await ObserverCaptureIntentExecution.performToggle(
            controller: controller,
            isForeground: false,
            canContinueInForeground: true,
            continueInForeground: { foregroundCalls.withLock { $0 += 1 } },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(foregroundCalls.withLock { $0 }, 1)
        XCTAssertEqual(controller.startCalls, 1)
        XCTAssertEqual(controller.stopCalls, 1)
        XCTAssertEqual(mirror.snapshot()?.session, .notLive)
        XCTAssertEqual(controls.kinds.count, 2)

        // 3. The app can't be opened: no start, the mirror and controls are synced, and the owner is told to open it.
        let failingController = StubObserverSessionController()
        failingController.permission = .undetermined
        do {
            try await ObserverCaptureIntentExecution.performSetValue(
                true,
                controller: failingController,
                isForeground: false,
                canContinueInForeground: true,
                continueInForeground: { throw ActionButtonTestError.foregroundCancelled },
                mirror: mirror,
                controls: controls
            )
            XCTFail("expected a failed opening to throw")
        } catch {
            XCTAssertEqual(self.words(error), AppStrings.ios_intents_text3())
        }
        XCTAssertEqual(failingController.startCalls, 0)
        XCTAssertEqual(mirror.snapshot()?.session, .notLive)
        XCTAssertEqual(mirror.snapshot()?.microphonePermission, .undetermined)
        XCTAssertEqual(controls.kinds.count, 3)

        // 4. Microphone denied and the app can't be opened: no start, and the owner is told about the microphone.
        failingController.permission = .denied
        do {
            try await ObserverCaptureIntentExecution.performToggle(
                controller: failingController,
                isForeground: false,
                canContinueInForeground: false,
                continueInForeground: { XCTFail("must not invoke continueInForeground when unavailable") },
                mirror: mirror,
                controls: controls
            )
            XCTFail("expected a denied microphone to throw")
        } catch {
            XCTAssertEqual(self.words(error), AppStrings.ios_intents_text2())
        }
        XCTAssertEqual(failingController.startCalls, 0)
        XCTAssertEqual(mirror.snapshot()?.microphonePermission, .denied)
        XCTAssertEqual(controls.kinds.count, 4)

        // 5. iOS refuses the microphone to an app in the background, so a start opens the app even with the microphone allowed.
        let grantedController = StubObserverSessionController()
        let grantedForegroundCalls = OSAllocatedUnfairLock(initialState: 0)
        try await ObserverCaptureIntentExecution.performSetValue(
            true,
            controller: grantedController,
            isForeground: false,
            canContinueInForeground: true,
            continueInForeground: {
                let startsBeforeOpening = await grantedController.startCalls
                XCTAssertEqual(startsBeforeOpening, 0, "the app opens before the start")
                grantedForegroundCalls.withLock { $0 += 1 }
            },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(grantedForegroundCalls.withLock { $0 }, 1)
        XCTAssertEqual(grantedController.startCalls, 1)
        XCTAssertEqual(mirror.snapshot()?.session, .live(mode: .meeting, startedAt: grantedController.startedAt))

        // 5b. Already in foreground with undetermined permission skips continueInForeground and starts directly.
        let foregroundController = StubObserverSessionController()
        foregroundController.permission = .undetermined
        try await ObserverCaptureIntentExecution.performToggle(
            controller: foregroundController,
            isForeground: true,
            canContinueInForeground: true,
            continueInForeground: { XCTFail("must not invoke continueInForeground when already in foreground") },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(foregroundController.startCalls, 1)
        XCTAssertEqual(mirror.snapshot()?.session, .live(mode: .meeting, startedAt: foregroundController.startedAt))

        // 6. Refusal from controller still syncs mirror + reloads controls and throws.
        let refusedController = StubObserverSessionController()
        refusedController.permission = .granted
        refusedController.startResult = false
        let controlsBeforeRefusal = controls.kinds.count
        do {
            try await ObserverCaptureIntentExecution.performSetValue(
                true,
                controller: refusedController,
                isForeground: true,
                canContinueInForeground: false,
                continueInForeground: {},
                mirror: mirror,
                controls: controls
            )
            XCTFail("expected refusal to throw")
        } catch {
            XCTAssertEqual(self.words(error), AppStrings.ios_observer_startsession())
        }
        XCTAssertEqual(controls.kinds.count, controlsBeforeRefusal + 1)
        XCTAssertEqual(mirror.snapshot()?.session, .notLive)

        // 7. performSetValue(true) while already active is idempotent and skips continueInForeground even if permission is non-granted.
        let activeController = StubObserverSessionController()
        activeController.isCaptureActive = true
        activeController.currentMirrorSession = .live(mode: .meeting, startedAt: activeController.startedAt)
        activeController.permission = .undetermined
        let controlsBeforeIdempotentStart = controls.kinds.count
        try await ObserverCaptureIntentExecution.performSetValue(
            true,
            controller: activeController,
            isForeground: false,
            canContinueInForeground: true,
            continueInForeground: { XCTFail("must not invoke continueInForeground when already active") },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(activeController.startCalls, 1)
        XCTAssertEqual(mirror.snapshot()?.session, .live(mode: .meeting, startedAt: activeController.startedAt))
        XCTAssertEqual(controls.kinds.count, controlsBeforeIdempotentStart + 1)

        // 8. performSetValue(true) while `.stopping` with non-granted permission MUST invoke continueInForeground
        // because ObserverManager.startSession awaits stop teardown and starts a new session.
        let stoppingController = StubObserverSessionController()
        stoppingController.isCaptureStopping = true
        stoppingController.permission = .undetermined
        let stoppingForegroundCalls = OSAllocatedUnfairLock(initialState: 0)
        try await ObserverCaptureIntentExecution.performSetValue(
            true,
            controller: stoppingController,
            isForeground: false,
            canContinueInForeground: true,
            continueInForeground: { stoppingForegroundCalls.withLock { $0 += 1 } },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(stoppingForegroundCalls.withLock { $0 }, 1)
        XCTAssertEqual(stoppingController.startCalls, 1)
        XCTAssertEqual(mirror.snapshot()?.session, .live(mode: .meeting, startedAt: stoppingController.startedAt))

        // 9. performToggle while `.stopping` awaits stop and skips continueInForeground.
        let stoppingToggleController = StubObserverSessionController()
        stoppingToggleController.isCaptureStopping = true
        stoppingToggleController.permission = .undetermined
        try await ObserverCaptureIntentExecution.performToggle(
            controller: stoppingToggleController,
            isForeground: false,
            canContinueInForeground: true,
            continueInForeground: { XCTFail("toggle while stopping must not invoke continueInForeground") },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(stoppingToggleController.stopCalls, 1)
        XCTAssertEqual(stoppingToggleController.startCalls, 0)
        XCTAssertEqual(mirror.snapshot()?.session, .notLive)

        // 10. performSetValue(false) stops when active, is idempotent when idle, skips continueInForeground, and throws on stop refusal.
        let stopController = StubObserverSessionController()
        stopController.isCaptureActive = true
        stopController.currentMirrorSession = .live(mode: .meeting, startedAt: stopController.startedAt)
        stopController.permission = .undetermined
        let controlsBeforeStop = controls.kinds.count
        try await ObserverCaptureIntentExecution.performSetValue(
            false,
            controller: stopController,
            isForeground: false,
            canContinueInForeground: true,
            continueInForeground: { XCTFail("stopping must never invoke continueInForeground") },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(stopController.stopCalls, 1)
        XCTAssertEqual(mirror.snapshot()?.session, .notLive)
        XCTAssertEqual(controls.kinds.count, controlsBeforeStop + 1)

        // Idempotent performSetValue(false) when already idle.
        try await ObserverCaptureIntentExecution.performSetValue(
            false,
            controller: stopController,
            isForeground: false,
            canContinueInForeground: false,
            continueInForeground: { XCTFail("stopping idle must never invoke continueInForeground") },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(stopController.stopCalls, 2)
        XCTAssertEqual(stopController.startCalls, 0)
        XCTAssertEqual(mirror.snapshot()?.session, .notLive)
        XCTAssertEqual(controls.kinds.count, controlsBeforeStop + 2)

        // Stop refusal syncs mirror, reloads controls, and throws notAllowed.
        stopController.stopResult = false
        stopController.isCaptureActive = true
        stopController.currentMirrorSession = .live(mode: .meeting, startedAt: stopController.startedAt)
        do {
            try await ObserverCaptureIntentExecution.performSetValue(
                false,
                controller: stopController,
                isForeground: false,
                canContinueInForeground: false,
                continueInForeground: {},
                mirror: mirror,
                controls: controls
            )
            XCTFail("expected stop refusal to throw")
        } catch {
            // expected
        }
        XCTAssertEqual(controls.kinds.count, controlsBeforeStop + 3)
        XCTAssertEqual(mirror.snapshot()?.session, .live(mode: .meeting, startedAt: stopController.startedAt))
    }

    /// Opening the app takes a moment. Whatever turned audio on meanwhile, this press wanted it on.
    @MainActor
    func testAPressThatStartsNeverStopsAudioThatCameOnWhileTheAppOpened() async throws {
        let mirrorRoot = self.tempDirectory.appendingPathComponent("race-mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        let controller = StubObserverSessionController()

        try await ObserverCaptureIntentExecution.performToggle(
            controller: controller,
            isForeground: false,
            canContinueInForeground: true,
            continueInForeground: { await controller.audioCameOn() },
            mirror: AppGroupMirror(rootURLProvider: { mirrorRoot }, reloadTimelines: {}),
            controls: ActionButtonControlReloadSpy()
        )

        XCTAssertTrue(controller.isCaptureActive)
        XCTAssertEqual(controller.stopCalls, 0)
    }

    /// iOS can say the app can't be opened while it is already in front. With the microphone
    /// allowed, only the start itself can tell.
    @MainActor
    func testAStartIsStillTriedWhenTheAppCannotBeOpened() async throws {
        let mirrorRoot = self.tempDirectory.appendingPathComponent("cannot-open-mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        let mirror = AppGroupMirror(rootURLProvider: { mirrorRoot }, reloadTimelines: {})
        let controller = StubObserverSessionController()
        func press() async throws {
            try await ObserverCaptureIntentExecution.performToggle(
                controller: controller,
                isForeground: false,
                canContinueInForeground: false,
                continueInForeground: { XCTFail("must not invoke continueInForeground when unavailable") },
                mirror: mirror,
                controls: ActionButtonControlReloadSpy()
            )
        }

        controller.startResult = false
        do {
            try await press()
            XCTFail("expected the refused start to throw")
        } catch {
            XCTAssertEqual(self.words(error), AppStrings.ios_intents_text3())
        }
        XCTAssertEqual(controller.startCalls, 1)

        controller.startResult = true
        try await press()
        XCTAssertEqual(controller.startCalls, 2)
        XCTAssertTrue(controller.isCaptureActive)
    }

    /// The app opened and audio still didn't start. "open the solstone app" would be no help there.
    @MainActor
    func testAStartRefusedInTheOpenAppSaysWhatToDoNext() async throws {
        let mirrorRoot = self.tempDirectory.appendingPathComponent("refused-mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        let cases: [(AppGroupMirror.MicrophonePermissionSnapshot, String)] = [
            (.denied, AppStrings.ios_intents_text2()),
            (.granted, AppStrings.ios_observer_startsession()),
        ]
        for (permission, words) in cases {
            let controller = StubObserverSessionController()
            controller.permission = permission
            controller.startResult = false
            do {
                try await ObserverCaptureIntentExecution.performSetValue(
                    true,
                    controller: controller,
                    isForeground: false,
                    canContinueInForeground: true,
                    continueInForeground: {},
                    mirror: AppGroupMirror(rootURLProvider: { mirrorRoot }, reloadTimelines: {}),
                    controls: ActionButtonControlReloadSpy()
                )
                XCTFail("expected a refused start to throw")
            } catch {
                XCTAssertEqual(self.words(error), words)
            }
            XCTAssertEqual(controller.startCalls, 1)
        }
    }
}
