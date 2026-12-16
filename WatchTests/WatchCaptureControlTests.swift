// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import AVFoundation
import Foundation
import os
import WatchConnectivity
import XCTest

nonisolated final class WatchCaptureControlTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        self.temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchCaptureControlTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.temporaryDirectory)
        self.temporaryDirectory = nil
    }

    // MARK: - Snapshot encoding & ControlState

    @MainActor
    func testComplicationSnapshotPreChangeJSONDecodeAndConditionalEncoding() throws {
        // Exact pre-change payload (matches Tests/Fixtures/WatchCaptureStoragePreActor/empty.json):
        // omits `isSessionRunning`.
        let preChangeJSON = #"{"mark":"paused","role":{"calm":{}},"showsElapsed":false,"stateWord":"off","trustLine":"syncs only to your journal"}"#
        let decoded = try JSONDecoder().decode(WatchComplicationSnapshot.self, from: Data(preChangeJSON.utf8))
        XCTAssertFalse(decoded.showsElapsed)
        XCTAssertFalse(decoded.isSessionRunning)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let reencoded = try XCTUnwrap(String(data: encoder.encode(decoded), encoding: .utf8))
        XCTAssertEqual(reencoded, preChangeJSON)

        // Normal active snapshot also omits `isSessionRunning` because `isSessionRunning == showsElapsed`.
        let activeSnapshot = WatchComplicationSnapshot(
            presentation: WatchCaptureOwnerPresentation(
                status: .active,
                queuedCount: 0,
                isSessionRunning: true,
                sessionStartedAt: Date(timeIntervalSince1970: 1_776_144_000),
                lastVerifiedAudioAt: Date(timeIntervalSince1970: 1_776_144_000)
            ),
            isReachable: true
        )
        let activeJSON = try XCTUnwrap(String(data: encoder.encode(activeSnapshot), encoding: .utf8))
        XCTAssertFalse(activeJSON.contains("isSessionRunning"))

        // Interrupted running session (`showsElapsed == false, isSessionRunning == true`) writes
        // `isSessionRunning` and round-trips cleanly.
        let interruptedSnapshot = WatchComplicationSnapshot(
            presentation: WatchCaptureOwnerPresentation(
                status: .needsAttention(.unavailable(reason: "audio interrupted")),
                queuedCount: 0,
                isSessionRunning: true,
                sessionStartedAt: Date(timeIntervalSince1970: 1_776_144_000),
                lastVerifiedAudioAt: Date(timeIntervalSince1970: 1_776_144_000)
            ),
            isReachable: true
        )
        let interruptedData = try encoder.encode(interruptedSnapshot)
        let interruptedJSON = try XCTUnwrap(String(data: interruptedData, encoding: .utf8))
        XCTAssertTrue(interruptedJSON.contains("\"isSessionRunning\":true"))
        let roundTripped = try JSONDecoder().decode(WatchComplicationSnapshot.self, from: interruptedData)
        XCTAssertEqual(roundTripped, interruptedSnapshot)
        XCTAssertFalse(roundTripped.showsElapsed)
        XCTAssertTrue(roundTripped.isSessionRunning)

        let nonRunningAttention = WatchComplicationSnapshot(
            presentation: WatchCaptureOwnerPresentation(
                status: .needsAttention(.unavailable(reason: "audio interrupted")),
                queuedCount: 0,
                isSessionRunning: false,
                sessionStartedAt: Date(timeIntervalSince1970: 1_776_144_000),
                lastVerifiedAudioAt: Date(timeIntervalSince1970: 1_776_144_000)
            ),
            isReachable: true
        )
        XCTAssertTrue(interruptedSnapshot.requiresTimelineReload(comparedTo: nonRunningAttention))
    }

    @MainActor
    func testWatchCaptureControlStateHonestyAndHorizonBoundaries() {
        let verifiedAt = Date(timeIntervalSince1970: 1_776_144_000)
        let segmentSeconds: TimeInterval = 300
        let horizon = verifiedAt.addingTimeInterval(segmentSeconds * 2)

        XCTAssertEqual(WatchCaptureControlState.value(snapshot: nil, now: verifiedAt), WatchCaptureControlValue(isOn: false))

        let off = WatchComplicationSnapshot(
            presentation: WatchCaptureOwnerPresentation(status: .off, queuedCount: 0),
            isReachable: true
        )
        XCTAssertEqual(WatchCaptureControlState.value(snapshot: off, now: verifiedAt), WatchCaptureControlValue(isOn: false))

        let enrolling = WatchComplicationSnapshot(
            presentation: WatchCaptureOwnerPresentation(
                status: .enrolling,
                queuedCount: 0,
                isSessionRunning: false,
                lastVerifiedAudioAt: verifiedAt
            ),
            isReachable: true
        )
        XCTAssertEqual(WatchCaptureControlState.value(snapshot: enrolling, now: verifiedAt), WatchCaptureControlValue(isOn: false))

        let active = WatchComplicationSnapshot(
            presentation: WatchCaptureOwnerPresentation(
                status: .active,
                queuedCount: 0,
                isSessionRunning: true,
                sessionStartedAt: verifiedAt,
                lastVerifiedAudioAt: verifiedAt
            ),
            isReachable: true
        )
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: active, now: horizon.addingTimeInterval(-1), segmentDurationSeconds: segmentSeconds),
            WatchCaptureControlValue(isOn: true)
        )
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: active, now: horizon, segmentDurationSeconds: segmentSeconds),
            WatchCaptureControlValue(isOn: false)
        )
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: active, now: horizon.addingTimeInterval(1), segmentDurationSeconds: segmentSeconds),
            WatchCaptureControlValue(isOn: false)
        )

        let activeNoVerification = WatchComplicationSnapshot(
            presentation: WatchCaptureOwnerPresentation(
                status: .active,
                queuedCount: 0,
                isSessionRunning: true,
                sessionStartedAt: verifiedAt,
                lastVerifiedAudioAt: nil
            ),
            isReachable: true
        )
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: activeNoVerification, now: verifiedAt, segmentDurationSeconds: segmentSeconds),
            WatchCaptureControlValue(isOn: false)
        )

        let interrupted = WatchComplicationSnapshot(
            presentation: WatchCaptureOwnerPresentation(
                status: .needsAttention(.unavailable(reason: "interrupted")),
                queuedCount: 0,
                isSessionRunning: true,
                sessionStartedAt: verifiedAt,
                lastVerifiedAudioAt: verifiedAt
            ),
            isReachable: true
        )
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: interrupted, now: verifiedAt.addingTimeInterval(60), segmentDurationSeconds: segmentSeconds),
            WatchCaptureControlValue(isOn: true)
        )
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: interrupted, now: horizon, segmentDurationSeconds: segmentSeconds),
            WatchCaptureControlValue(isOn: false)
        )

        let interruptedNoVerification = WatchComplicationSnapshot(
            presentation: WatchCaptureOwnerPresentation(
                status: .needsAttention(.unavailable(reason: "interrupted")),
                queuedCount: 0,
                isSessionRunning: true,
                sessionStartedAt: verifiedAt,
                lastVerifiedAudioAt: nil
            ),
            isReachable: true
        )
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: interruptedNoVerification, now: verifiedAt, segmentDurationSeconds: segmentSeconds),
            WatchCaptureControlValue(isOn: false)
        )
    }

    // MARK: - WatchCaptureModel control adapter

    @MainActor
    func testControlToggleStartsThenStopsAndReloadsComplicationsAndControls() async throws {
        let rig = try self.makeRig()
        await rig.model.settled()
        let initialComplicationReloads = rig.complicationReloads
        let initialControlReloads = rig.controlReloads

        let started = await rig.model.toggleCaptureForControl()
        XCTAssertTrue(started)
        XCTAssertEqual(rig.model.presentation.status, .active)
        XCTAssertTrue(rig.model.isCaptureActiveForControl)
        XCTAssertGreaterThan(rig.complicationReloads, initialComplicationReloads)
        XCTAssertGreaterThan(rig.controlReloads, initialControlReloads)

        let liveSnapshot = try XCTUnwrap(loadWatchComplicationSnapshot(from: rig.complicationRoot))
        XCTAssertTrue(liveSnapshot.showsElapsed)
        XCTAssertTrue(liveSnapshot.isSessionRunning)
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: liveSnapshot, now: rig.clock.now()),
            WatchCaptureControlValue(isOn: true)
        )

        let reloadsBeforeStop = rig.controlReloads
        let stopped = await rig.model.toggleCaptureForControl()
        XCTAssertTrue(stopped)
        XCTAssertEqual(rig.model.presentation.status, .off)
        XCTAssertFalse(rig.model.isCaptureActiveForControl)
        XCTAssertGreaterThan(rig.controlReloads, reloadsBeforeStop)

        let offSnapshot = try XCTUnwrap(loadWatchComplicationSnapshot(from: rig.complicationRoot))
        XCTAssertFalse(offSnapshot.showsElapsed)
        XCTAssertFalse(offSnapshot.isSessionRunning)
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: offSnapshot, now: rig.clock.now()),
            WatchCaptureControlValue(isOn: false)
        )
        await rig.model.settled()
    }

    @MainActor
    func testInAppStartAndStopAlsoReloadCaptureControls() async throws {
        let rig = try self.makeRig()
        await rig.model.settled()
        let beforeStart = rig.controlReloads

        rig.model.start()
        await rig.model.settled()
        XCTAssertEqual(rig.model.presentation.status, .active)
        XCTAssertGreaterThan(rig.controlReloads, beforeStart)

        let beforeStop = rig.controlReloads
        rig.model.stop()
        await rig.model.settled()
        XCTAssertEqual(rig.model.presentation.status, .off)
        XCTAssertGreaterThan(rig.controlReloads, beforeStop)
    }

    @MainActor
    func testStartCaptureForControlDoesNotBlockOnReconcileMaintenance() async throws {
        let maintenanceGate = WatchControlAsyncGate()
        let root = self.temporaryDirectory.appendingPathComponent("maintenance-\(UUID().uuidString)", isDirectory: true)
        let storageRoot = root.appendingPathComponent("storage", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        let seedPaths = WatchCaptureStoragePaths(rootURL: storageRoot)
        let seedActor = WatchCaptureStorageActor(paths: seedPaths, fileWriter: FoundationWatchFileWriter())
        try await seedActor.prepareRoot()
        let baseDate = Date(timeIntervalSince1970: 1_776_144_000)
        // Seed 9 segments so launch maintenance hits its 8-segment checkpoint outside `withTransaction`.
        for index in 0..<9 {
            let startedAt = baseDate.addingTimeInterval(Double(index) * 300)
            let manifest = WatchSegmentManifest(
                id: UUID(),
                day: "20261216",
                segment: String(format: "12%02d00_300", index),
                startedAt: startedAt,
                duration: 300,
                sensors: [],
                partial: false,
                lost: false,
                gap: false,
                fixCount: 0,
                state: .queued,
                failureReason: nil
            )
            _ = try await seedActor.writeManifest(manifest, transactionClass: .captureSafety)
        }

        let rig = try self.makeRig(
            storageRoot: storageRoot,
            maintenanceCheckpoint: { await maintenanceGate.enterAndWait() }
        )
        await maintenanceGate.waitUntilEntered()

        let started = await rig.model.startCaptureForControl()
        XCTAssertTrue(started)
        XCTAssertEqual(rig.model.presentation.status, .active)
        let maintenanceStillHolding = await maintenanceGate.isHolding
        XCTAssertTrue(maintenanceStillHolding, "startCaptureForControl must not wait for background maintenance")

        await maintenanceGate.release()
        _ = await rig.model.stopCaptureForControl()
        await rig.model.settled()
    }

    @MainActor
    func testStartCaptureForControlQueuesBehindInFlightStop() async throws {
        let fileWriter = WatchControlTestFileWriter()
        let rig = try self.makeRig(fileWriter: fileWriter)
        await rig.model.settled()

        let initialStarted = await rig.model.startCaptureForControl()
        XCTAssertTrue(initialStarted)
        XCTAssertEqual(rig.recorder.startCount, 1)

        // Hold the finalized manifest write during stop so `.stopping` stays in flight.
        let stopGate = WatchControlAsyncGate()
        await fileWriter.blockNextManifestReplace(gate: stopGate)

        rig.model.stop()
        await stopGate.waitUntilEntered()

        let startTask = Task { @MainActor in
            await rig.model.startCaptureForControl()
        }
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(rig.recorder.startCount, 1)

        await stopGate.release()
        let restarted = await startTask.value
        XCTAssertTrue(restarted)
        XCTAssertEqual(rig.recorder.startCount, 2)
        XCTAssertEqual(rig.model.presentation.status, .active)

        _ = await rig.model.stopCaptureForControl()
        await rig.model.settled()
    }

    @MainActor
    func testStartCaptureForControlReturnsFalseWhenOwnerLeavesBeforeMicrophoneOpens() async throws {
        let fileWriter = WatchControlTestFileWriter()
        let rig = try self.makeRig(fileWriter: fileWriter)
        await rig.model.settled()

        let createDirGate = WatchControlAsyncGate()
        await fileWriter.blockNextSegmentDirectoryCreation(gate: createDirGate)

        let startTask = Task { @MainActor in
            await rig.model.startCaptureForControl()
        }
        await createDirGate.waitUntilEntered()

        // Owner lowers wrist / leaves app before mic opens.
        rig.model.handleOwnerLeft()
        await createDirGate.release()

        let succeeded = await startTask.value
        XCTAssertFalse(succeeded)
        XCTAssertNotEqual(rig.model.presentation.status, .active)
        let snapshot = try XCTUnwrap(loadWatchComplicationSnapshot(from: rig.complicationRoot))
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: snapshot, now: rig.clock.now()),
            WatchCaptureControlValue(isOn: false)
        )
        await rig.model.settled()
    }

    @MainActor
    func testStartCaptureForControlReturnsFalseOnPermissionDeniedOrRecorderFailure() async throws {
        let deniedRig = try self.makeRig()
        await deniedRig.model.settled()
        deniedRig.recorder.microphonePermission = .denied

        let deniedResult = await deniedRig.model.startCaptureForControl()
        XCTAssertFalse(deniedResult)
        let deniedSnapshot = try XCTUnwrap(loadWatchComplicationSnapshot(from: deniedRig.complicationRoot))
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: deniedSnapshot, now: deniedRig.clock.now()),
            WatchCaptureControlValue(isOn: false)
        )
        await deniedRig.model.settled()

        let failingRig = try self.makeRig()
        await failingRig.model.settled()
        failingRig.recorder.startError = WatchControlTestError.recorderFailed

        let failedResult = await failingRig.model.startCaptureForControl()
        XCTAssertFalse(failedResult)
        let failedSnapshot = try XCTUnwrap(loadWatchComplicationSnapshot(from: failingRig.complicationRoot))
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: failedSnapshot, now: failingRig.clock.now()),
            WatchCaptureControlValue(isOn: false)
        )
        await failingRig.model.settled()
    }

    @MainActor
    func testInterruptedSessionWithStaleVerificationResumesHonestlyOrFailsWithoutLiveAudio() async throws {
        let rig = try self.makeRig()
        await rig.model.settled()

        let startedBeforeInterruption = await rig.model.startCaptureForControl()
        XCTAssertTrue(startedBeforeInterruption)
        XCTAssertEqual(rig.model.presentation.status, .active)

        // Simulate audio interruption so the session holds in `.needsAttention(.audioInterrupted)`.
        rig.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
            ]
        )
        let becameInterrupted = await self.waitUntil {
            if case .needsAttention = rig.model.presentation.status, rig.model.presentation.isSessionRunning {
                return true
            }
            return false
        }
        XCTAssertTrue(becameInterrupted)

        // Keep audio session activation failing across the clock advance so the engine's
        // scheduled retry does not auto-resume before we exercise the stale-control path.
        rig.audioSession.setActiveError = WatchControlTestError.audioSessionFailed

        // Advance past 2 * segmentDurationSeconds (10 min) so Control Center reads `isOn == false`.
        rig.clock.advance(by: WatchCaptureTiming.segmentDurationSeconds * 2 + 60)
        await rig.model.settled()
        let staleInterruptedSnapshot = try XCTUnwrap(loadWatchComplicationSnapshot(from: rig.complicationRoot))
        XCTAssertTrue(staleInterruptedSnapshot.isSessionRunning)
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: staleInterruptedSnapshot, now: rig.clock.now()),
            WatchCaptureControlValue(isOn: false)
        )

        // When resuming audio fails, `startCaptureForControl()` MUST return `false` (never `true` without live audio).
        let failedResume = await rig.model.startCaptureForControl()
        XCTAssertFalse(failedResume)
        if case .needsAttention = rig.model.presentation.status {
            // expected
        } else {
            XCTFail("expected interrupted session to remain in needsAttention after failed resume")
        }

        // When resuming audio succeeds, `lastVerifiedAudioAt` refreshes immediately so control reads `isOn == true`.
        rig.audioSession.setActiveError = nil
        let resumed = await rig.model.startCaptureForControl()
        XCTAssertTrue(resumed)
        XCTAssertEqual(rig.model.presentation.status, .active)
        let resumedSnapshot = try XCTUnwrap(loadWatchComplicationSnapshot(from: rig.complicationRoot))
        XCTAssertEqual(resumedSnapshot.lastVerifiedAudioAt, rig.clock.now())
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: resumedSnapshot, now: rig.clock.now().addingTimeInterval(1)),
            WatchCaptureControlValue(isOn: true)
        )

        // Interrupt again and verify toggle stops the interrupted session cleanly.
        rig.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
            ]
        )
        let interruptedAgain = await self.waitUntil {
            if case .needsAttention = rig.model.presentation.status, rig.model.presentation.isSessionRunning {
                return true
            }
            return false
        }
        XCTAssertTrue(interruptedAgain)

        let stoppedInterrupted = await rig.model.toggleCaptureForControl()
        XCTAssertTrue(stoppedInterrupted)
        XCTAssertEqual(rig.model.presentation.status, .off)
        XCTAssertFalse(rig.model.presentation.isSessionRunning)
        await rig.model.settled()
    }

    @MainActor
    func testControlIntentRecoversFromTransientComplicationSnapshotWriteFailure() async throws {
        let fileWriter = WatchControlTestFileWriter()
        let rig = try self.makeRig(fileWriter: fileWriter)
        await rig.model.settled()

        await fileWriter.failNextActiveComplicationSnapshotWriteOnce()
        let started = await rig.model.startCaptureForControl()
        XCTAssertTrue(started)
        let injectedFailures = await fileWriter.injectedComplicationFailureCount
        XCTAssertEqual(injectedFailures, 1, "must inject a real failure on the active complication snapshot write")

        let snapshot = try XCTUnwrap(loadWatchComplicationSnapshot(from: rig.complicationRoot))
        XCTAssertTrue(snapshot.showsElapsed)
        XCTAssertTrue(snapshot.isSessionRunning)
        XCTAssertEqual(
            WatchCaptureControlState.value(snapshot: snapshot, now: rig.clock.now()),
            WatchCaptureControlValue(isOn: true)
        )

        _ = await rig.model.stopCaptureForControl()
        await rig.model.settled()
    }

    @MainActor
    func testWatchAppDependencyResolvesAndIntentsDelegateToController() async throws {
        let spy = WatchCaptureControllingSpy()
        WatchCaptureDependencyTestBox.reset()
        AppDependencyManager.shared.add(dependency: spy as any WatchCaptureControlling)

        XCTAssertEqual(WatchCaptureControlIntent.supportedModes, [.foreground(.immediate)])
        XCTAssertEqual(WatchToggleCaptureIntent.supportedModes, [.foreground(.immediate)])

        _ = try await WatchCaptureControllingDependencyResolutionIntent()(donate: false)
        XCTAssertEqual(
            WatchCaptureDependencyTestBox.resolvedIdentifier,
            ObjectIdentifier(spy)
        )

        try await WatchCaptureIntentExecution.performSetValue(true, controller: spy)
        XCTAssertEqual(spy.startCalls, 1)
        XCTAssertTrue(spy.isCaptureActiveForControl)

        try await WatchCaptureIntentExecution.performToggle(controller: spy)
        XCTAssertEqual(spy.toggleCalls, 1)
        XCTAssertFalse(spy.isCaptureActiveForControl)

        try await WatchCaptureIntentExecution.performSetValue(false, controller: spy)
        XCTAssertEqual(spy.stopCalls, 1)

        spy.nextResult = false
        do {
            try await WatchCaptureIntentExecution.performSetValue(true, controller: spy)
            XCTFail("expected notAllowed error when start fails")
        } catch {
            // expected
        }
        do {
            try await WatchCaptureIntentExecution.performToggle(controller: spy)
            XCTFail("expected notAllowed error when toggle fails")
        } catch {
            // expected
        }
    }

    // MARK: - Helpers

    @MainActor
    private final class WatchControlRig {
        let model: WatchCaptureModel
        let recorder: WatchControlStubAudioRecorder
        let audioSession: WatchControlStubAudioSession
        let clock: WatchControlManualClock
        let notificationCenter: NotificationCenter
        let complicationRoot: URL
        var complicationReloads = 0
        var controlReloads = 0

        init(
            model: WatchCaptureModel,
            recorder: WatchControlStubAudioRecorder,
            audioSession: WatchControlStubAudioSession,
            clock: WatchControlManualClock,
            notificationCenter: NotificationCenter,
            complicationRoot: URL
        ) {
            self.model = model
            self.recorder = recorder
            self.audioSession = audioSession
            self.clock = clock
            self.notificationCenter = notificationCenter
            self.complicationRoot = complicationRoot
        }
    }

    @MainActor
    private func makeRig(
        storageRoot providedStorageRoot: URL? = nil,
        fileWriter: any WatchFileWriting = FoundationWatchFileWriter(),
        maintenanceCheckpoint: @escaping @Sendable () async -> Void = { await Task.yield() }
    ) throws -> WatchControlRig {
        let root = self.temporaryDirectory.appendingPathComponent("rig-\(UUID().uuidString)", isDirectory: true)
        let storageRoot = providedStorageRoot ?? root.appendingPathComponent("storage", isDirectory: true)
        let complicationRoot = root.appendingPathComponent("complication", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: complicationRoot, withIntermediateDirectories: true)

        let paths = WatchCaptureStoragePaths(rootURL: storageRoot)
        let storageActor = WatchCaptureStorageActor(
            paths: paths,
            fileWriter: fileWriter,
            defaultMaintenanceCheckpoint: maintenanceCheckpoint
        )
        let session = WatchControlStubConnectivitySession()
        let relaySender = WatchRelaySender(paths: paths, storageActor: storageActor, session: session)
        let environmentProvider = WatchControlStubEnvironmentProvider()
        let collector = WatchRelayDiagnosticsCollector(
            paths: paths,
            storageActor: storageActor,
            session: session,
            environmentProvider: environmentProvider
        )
        let recorder = WatchControlStubAudioRecorder()
        let audioSession = WatchControlStubAudioSession()
        let locationProvider = WatchControlStubLocationProvider()
        let notificationCenter = NotificationCenter()
        let clock = WatchControlManualClock(now: Date(timeIntervalSince1970: 1_776_144_000))

        var rigBox: WatchControlRig?
        let model = WatchCaptureModel(
            paths: paths,
            storageActor: storageActor,
            relaySender: relaySender,
            session: session,
            diagnosticsCollector: collector,
            environmentProvider: environmentProvider,
            audioRecorder: recorder,
            audioSession: audioSession,
            locationProvider: locationProvider,
            notificationCenter: notificationCenter,
            clock: clock,
            complicationRootURL: { complicationRoot },
            reloadComplicationTimelines: { rigBox?.complicationReloads += 1 },
            reloadCaptureControls: { rigBox?.controlReloads += 1 },
            playMicrophoneLiveHaptic: {}
        )
        let rig = WatchControlRig(
            model: model,
            recorder: recorder,
            audioSession: audioSession,
            clock: clock,
            notificationCenter: notificationCenter,
            complicationRoot: complicationRoot
        )
        rigBox = rig
        return rig
    }

    @MainActor
    private func waitUntil(
        timeoutIterations: Int = 200,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        for _ in 0..<timeoutIterations {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

@MainActor
private enum WatchCaptureDependencyTestBox {
    private(set) static var resolvedIdentifier: ObjectIdentifier?

    static func record(_ controller: any WatchCaptureControlling) {
        self.resolvedIdentifier = ObjectIdentifier(controller)
    }

    static func reset() {
        self.resolvedIdentifier = nil
    }
}

private struct WatchCaptureControllingDependencyResolutionIntent: AppIntent {
    static var title: LocalizedStringResource { "watch capture controller dependency resolution" }

    @Dependency private var captureController: any WatchCaptureControlling

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let controller = self.captureController
        await MainActor.run {
            WatchCaptureDependencyTestBox.record(controller)
        }
        return .result(value: "resolved")
    }
}

private enum WatchControlTestError: Error {
    case recorderFailed
    case audioSessionFailed
    case complicationWriteFailed
}

@MainActor
private final class WatchCaptureControllingSpy: WatchCaptureControlling {
    var isCaptureActiveForControl = false
    var nextResult = true
    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    private(set) var toggleCalls = 0

    func startCaptureForControl() async -> Bool {
        self.startCalls += 1
        if self.nextResult { self.isCaptureActiveForControl = true }
        return self.nextResult
    }

    func stopCaptureForControl() async -> Bool {
        self.stopCalls += 1
        if self.nextResult { self.isCaptureActiveForControl = false }
        return self.nextResult
    }

    func toggleCaptureForControl() async -> Bool {
        self.toggleCalls += 1
        if !self.nextResult { return false }
        self.isCaptureActiveForControl.toggle()
        return true
    }
}

@MainActor
private final class WatchControlStubAudioRecorder: WatchAudioRecording {
    var url: URL?
    var currentTime: TimeInterval = 5
    var isRecording = false
    var microphonePermission: WatchMicrophonePermission = .granted
    weak var eventSink: (any WatchAudioRecorderEventSink)?
    var startError: (any Error)?
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func requestPermission() async -> WatchMicrophonePermission {
        self.microphonePermission
    }

    func start(url: URL, source: WatchCaptureSourceToken) throws {
        if let startError { throw startError }
        self.startCount += 1
        self.url = url
        self.isRecording = true
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("watch-audio".utf8).write(to: url)
    }

    func stop() throws -> TimeInterval {
        self.stopCount += 1
        self.isRecording = false
        return self.currentTime
    }
}

@MainActor
private final class WatchControlStubAudioSession: WatchAudioSessionControlling {
    var hasSuitableInput = true
    var setActiveError: (any Error)?

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {}

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        if active, let setActiveError {
            throw setActiveError
        }
    }
}

@MainActor
private final class WatchControlStubLocationProvider: WatchLocationProviding {
    var onFix: (@MainActor @Sendable (WatchLocationFix) -> Void)?
    var onAuthorizationChanged: (@MainActor @Sendable (WatchLocationAuthorization) -> Void)?
    var onFailure: (@MainActor @Sendable (any Error) -> Void)?
    var authorizationStatus: WatchLocationAuthorization = .denied

    func requestWhenInUseAuthorization() {}
    func start() throws {}
    func stop() {}
}

nonisolated private final class WatchControlManualClock: ObserverClock, @unchecked Sendable {
    private struct Sleeper {
        let id: UUID
        let wakeAt: Date
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Date
        var sleepers: [Sleeper] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(now: Date) {
        self.state = OSAllocatedUnfairLock(initialState: State(now: now))
    }

    func now() -> Date {
        self.state.withLock { $0.now }
    }

    func advance(by seconds: TimeInterval) {
        let due: [CheckedContinuation<Void, any Error>] = self.state.withLock { state in
            state.now = state.now.addingTimeInterval(seconds)
            let ready = state.sleepers.filter { $0.wakeAt <= state.now }
            state.sleepers.removeAll { $0.wakeAt <= state.now }
            return ready.map(\.continuation)
        }
        for continuation in due {
            continuation.resume()
        }
    }

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        let seconds = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1e18
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case resume, cancel, wait }
                let action: Action = self.state.withLock { state in
                    if Task.isCancelled { return .cancel }
                    let wakeAt = state.now.addingTimeInterval(seconds)
                    if wakeAt <= state.now {
                        return .resume
                    }
                    state.sleepers.append(Sleeper(id: id, wakeAt: wakeAt, continuation: continuation))
                    return .wait
                }
                switch action {
                case .resume:
                    continuation.resume()
                case .cancel:
                    continuation.resume(throwing: CancellationError())
                case .wait:
                    break
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = self.state.withLock { state in
                guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else {
                    return nil
                }
                return state.sleepers.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }
}

@MainActor
private final class WatchControlStubConnectivitySession: WatchConnectivitySession {
    var isSupported = true
    var isReachable = false
    var isPaired = false
    var isWatchAppInstalled = false
    var activationState: WCSessionActivationState = .notActivated
    var hasContentPending = false
    var receivedApplicationContext: [String: Any] = [:]
    var outstandingFileTransfers: [WatchConnectivityFileTransferObservation] = []
    var outstandingUserInfoTransferSnapshots: [WatchConnectivityUserInfoTransferSnapshot] = []
    var isCompanionAppInstalledForDiagnostics: DiagnosticAvailability<Bool> = .unavailable(reason: "test")
    var iOSDeviceNeedsUnlockAfterRebootForDiagnostics: DiagnosticAvailability<Bool> = .unavailable(reason: "test")
    var onActivationChanged: (@Sendable (Bool) -> Void)?
    var onReachabilityChanged: (@Sendable (Bool) -> Void)?
    var onWatchStateChanged: (@Sendable () -> Void)?
    var onReceiveFile: ((URL, [String: Any]) -> Void)?
    var onReceiveUserInfo: (([String: Any]) -> Void)?
    var onReceiveApplicationContext: (([String: Any]) -> Void)?
    var onFileTransferFinished: ((WatchConnectivityFileTransferCompletion) -> Void)?
    var onSessionEvent: (() -> Void)?

    func activate() {}
    func transferFile(_ url: URL, metadata: [String: Any]) {}
    func transferUserInfo(_ userInfo: [String: Any]) {}
    func sendMessage(_ message: [String: Any]) {}
    func updateApplicationContext(_ applicationContext: [String: Any]) throws {
        self.receivedApplicationContext = applicationContext
    }
}

@MainActor
private final class WatchControlStubEnvironmentProvider: WatchRelayDiagnosticsEnvironmentProviding {
    func snapshot() -> WatchRelayDiagnosticsEnvironmentSnapshot {
        WatchRelayDiagnosticsEnvironmentSnapshot(
            watchAppMarketingVersion: .unavailable(reason: "test"),
            watchAppBuild: .unavailable(reason: "test"),
            watchOSVersion: .unavailable(reason: "test"),
            watchBatteryLevel: .unavailable(reason: "test"),
            watchBatteryState: .unavailable(reason: "test"),
            watchLowPowerModeEnabled: .unavailable(reason: "test"),
            watchThermalState: .unavailable(reason: "test")
        )
    }

    func sampleSegmentPower() throws -> WatchSegmentPowerSample {
        WatchSegmentPowerSample(
            level: .unavailable(reason: "test"),
            state: .unavailable(reason: "test"),
            lowPowerModeEnabled: false
        )
    }
}

private actor WatchControlAsyncGate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    var isHolding: Bool {
        self.entered && !self.released
    }

    func enterAndWait() async {
        self.entered = true
        for waiter in self.enteredWaiters { waiter.resume() }
        self.enteredWaiters.removeAll()
        if self.released { return }
        await withCheckedContinuation { continuation in
            self.releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if self.entered { return }
        await withCheckedContinuation { continuation in
            self.enteredWaiters.append(continuation)
        }
    }

    func release() {
        self.released = true
        for waiter in self.releaseWaiters { waiter.resume() }
        self.releaseWaiters.removeAll()
    }
}

private actor WatchControlTestFileWriter: WatchFileWriting {
    private let base = FoundationWatchFileWriter()
    private var manifestReplaceGate: WatchControlAsyncGate?
    private var segmentCreateDirGate: WatchControlAsyncGate?
    private var failNextActiveComplicationWrite = false
    private(set) var injectedComplicationFailureCount = 0

    func blockNextManifestReplace(gate: WatchControlAsyncGate) {
        self.manifestReplaceGate = gate
    }

    func blockNextSegmentDirectoryCreation(gate: WatchControlAsyncGate) {
        self.segmentCreateDirGate = gate
    }

    func failNextActiveComplicationSnapshotWriteOnce() {
        self.failNextActiveComplicationWrite = true
    }

    func createDirectory(at url: URL) async throws {
        if let gate = self.segmentCreateDirGate,
           url.lastPathComponent.contains("_")
        {
            self.segmentCreateDirGate = nil
            await gate.enterAndWait()
        }
        try await self.base.createDirectory(at: url)
    }

    func createFileIfNeeded(at url: URL) async throws {
        try await self.base.createFileIfNeeded(at: url)
    }

    func fileExists(at url: URL) async -> Bool {
        await self.base.fileExists(at: url)
    }

    func itemKind(at url: URL) async throws -> WatchCaptureStorageItemKind {
        try await self.base.itemKind(at: url)
    }

    func fileSize(at url: URL) async throws -> Int64 {
        try await self.base.fileSize(at: url)
    }

    func fileFingerprint(at url: URL) async throws -> WatchCaptureStorageFileFingerprint? {
        try await self.base.fileFingerprint(at: url)
    }

    func readData(from url: URL) async throws -> Data {
        try await self.base.readData(from: url)
    }

    func writeData(_ data: Data, to url: URL, options: Data.WritingOptions) async throws {
        if url.lastPathComponent == WatchComplicationSnapshot.fileName,
           self.failNextActiveComplicationWrite,
           let snapshot = try? JSONDecoder().decode(WatchComplicationSnapshot.self, from: data),
           snapshot.showsElapsed
        {
            self.failNextActiveComplicationWrite = false
            self.injectedComplicationFailureCount += 1
            throw WatchControlTestError.complicationWriteFailed
        }
        if url.lastPathComponent == "manifest.json", let gate = self.manifestReplaceGate {
            self.manifestReplaceGate = nil
            await gate.enterAndWait()
        }
        try await self.base.writeData(data, to: url, options: options)
    }

    func appendLine(_ line: Data, to url: URL) async throws {
        try await self.base.appendLine(line, to: url)
    }

    func atomicReplaceFile(at url: URL, with data: Data) async throws {
        try await self.base.atomicReplaceFile(at: url, with: data)
    }

    func removeItem(at url: URL) async throws {
        try await self.base.removeItem(at: url)
    }

    func moveItem(at sourceURL: URL, to destinationURL: URL) async throws {
        try await self.base.moveItem(at: sourceURL, to: destinationURL)
    }

    func contentsOfDirectory(at url: URL) async throws -> [URL] {
        try await self.base.contentsOfDirectory(at: url)
    }
}
