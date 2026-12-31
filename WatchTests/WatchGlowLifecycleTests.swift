// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import CoreMotion
import Foundation
import os
import WatchKit
import XCTest

nonisolated final class WatchGlowLifecycleTests: XCTestCase {
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-glow-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor
    private func makeCaptureModel(
        root: URL,
        clock: WatchGlowManualClock,
        fileWriter: any WatchFileWriting = FoundationWatchFileWriter()
    ) throws -> (WatchCaptureModel, WatchGlowStubOrdinaryAudioRecorder) {
        let capturePaths = WatchCaptureStoragePaths(rootURL: root.appendingPathComponent("capture", isDirectory: true))
        let storage = WatchCaptureStorageActor(paths: capturePaths, fileWriter: fileWriter)
        let session = WatchGlowStubConnectivitySession()
        session.activationState = .activated
        let relaySender = WatchRelaySender(paths: capturePaths, storageActor: storage, session: session, clock: { clock.now() })
        let env = WatchGlowStubEnvironmentProvider()
        let collector = WatchRelayDiagnosticsCollector(
            paths: capturePaths,
            storageActor: storage,
            session: session,
            environmentProvider: env
        )
        let audioRecorder = WatchGlowStubOrdinaryAudioRecorder()
        let model = WatchCaptureModel(
            paths: capturePaths,
            storageActor: storage,
            relaySender: relaySender,
            session: session,
            diagnosticsCollector: collector,
            environmentProvider: env,
            audioRecorder: audioRecorder,
            audioSession: WatchGlowStubAudioSession(),
            locationProvider: WatchGlowStubLocationProvider(),
            clock: clock,
            complicationRootURL: { root.appendingPathComponent("complication", isDirectory: true) },
            reloadComplicationTimelines: {},
            reloadCaptureControls: {},
            playMicrophoneLiveHaptic: {}
        )
        return (model, audioRecorder)
    }

    @MainActor
    func testClosingWhilePermissionPromptAwaitsCancelsMicAndResumesOrdinaryCapture() async throws {
        let root = try self.scratch()
        let suite = "watch-glow-life-race-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)

        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_850_000))
        let (captureModel, ordinaryRecorder) = try self.makeCaptureModel(root: root, clock: clock)
        await captureModel.settled()
        captureModel.start()
        await captureModel.settled()
        XCTAssertEqual(captureModel.presentation.status, .active)

        let session = WatchGlowStubConnectivitySession()
        session.activationState = .activated
        let outbox = WatchGlowOutbox(
            directoryURL: root.appendingPathComponent("outbox", isDirectory: true),
            session: session,
            clock: clock
        )
        let wordsStore = WatchGlowWordsStore(
            directoryURL: root.appendingPathComponent("words", isDirectory: true),
            defaults: defaults
        )
        let pcmEngine = WatchGlowCountingPCMEngine()
        var permContinuation: CheckedContinuation<WatchMicrophonePermission, Never>?
        let recorder = WatchGlowAudioRecorder(
            activeRootURL: root.appendingPathComponent("active", isDirectory: true),
            outbox: outbox,
            audioSession: WatchGlowStubAudioSession(),
            pcmEngine: pcmEngine,
            permissionStatus: { .notDetermined },
            requestPermission: {
                await withCheckedContinuation { continuation in
                    permContinuation = continuation
                }
            },
            clock: clock
        )
        let controller = WatchGlowController(
            captureModel: captureModel,
            wordsStore: wordsStore,
            outbox: outbox,
            recorder: recorder,
            defaults: defaults,
            clock: clock,
            playHaptic: { _ in }
        )

        controller.openFromHome()
        for _ in 0..<20 where permContinuation == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(permContinuation, "startVoice must suspend on microphone permission prompt")
        XCTAssertTrue(captureModel.glowHolding)
        XCTAssertEqual(pcmEngine.startCount, 0)

        // Close Glow BEFORE permission resolves -> must release hold and resume ordinary capture!
        controller.close(isForeground: true, animated: false)
        permContinuation?.resume(returning: .granted)
        await controller.waitForOpenTaskForTesting()
        await captureModel.settled()

        XCTAssertEqual(pcmEngine.startCount, 0, "microphone must NEVER open after mid-await close")
        XCTAssertFalse(captureModel.glowHolding)
        XCTAssertEqual(captureModel.presentation.status, .active, "ordinary capture must resume when wasActive == true")
        XCTAssertTrue(ordinaryRecorder.isRecording)
    }

    @MainActor
    func testWristDownDuringFirstUseGuideClosesWithoutMarkingSeenOrHoldingCapture() async throws {
        let root = try self.scratch()
        let suite = "watch-glow-guide-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_850_000))
        let (captureModel, _) = try self.makeCaptureModel(root: root, clock: clock)
        await captureModel.settled()
        captureModel.start()
        await captureModel.settled()

        let session = WatchGlowStubConnectivitySession()
        session.activationState = .activated
        let outbox = WatchGlowOutbox(
            directoryURL: root.appendingPathComponent("outbox", isDirectory: true),
            session: session,
            clock: clock
        )
        let wordsStore = WatchGlowWordsStore(
            directoryURL: root.appendingPathComponent("words", isDirectory: true),
            defaults: defaults
        )
        let controller = WatchGlowController(
            captureModel: captureModel,
            wordsStore: wordsStore,
            outbox: outbox,
            defaults: defaults,
            clock: clock,
            playHaptic: { _ in }
        )

        controller.openFromHome()
        XCTAssertTrue(controller.showingGuide)
        XCTAssertFalse(controller.isSessionOpen)
        XCTAssertFalse(captureModel.glowHolding, "guide card must NEVER hold ordinary capture")
        XCTAssertEqual(captureModel.presentation.status, .active)

        // Wrist down while guide is shown closes cleanly without setting guideSeen = true.
        controller.close(isForeground: false, animated: false)
        XCTAssertFalse(controller.showingGuide)
        XCTAssertFalse(controller.guideSeen)
        XCTAssertFalse(defaults.bool(forKey: WatchGlowWordsStore.guideSeenKey))
        XCTAssertEqual(captureModel.presentation.status, .active)
    }

    @MainActor
    func testNoteTrackingScopesPerWindowAndRollsCleanlyAt5MinAnd256NoteCeiling() async throws {
        let root = try self.scratch()
        let suite = "watch-glow-rollover-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)

        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_850_000))
        let monoLock = OSAllocatedUnfairLock<Double>(initialState: 1_000.0)
        let (captureModel, _) = try self.makeCaptureModel(root: root, clock: clock)
        await captureModel.settled()

        let session = WatchGlowStubConnectivitySession()
        session.activationState = .activated
        let outbox = WatchGlowOutbox(
            directoryURL: root.appendingPathComponent("outbox", isDirectory: true),
            session: session,
            clock: clock
        )
        let wordsStore = WatchGlowWordsStore(
            directoryURL: root.appendingPathComponent("words", isDirectory: true),
            defaults: defaults
        )
        let pcmEngine = WatchGlowCountingPCMEngine()
        let recorder = WatchGlowAudioRecorder(
            activeRootURL: root.appendingPathComponent("active", isDirectory: true),
            outbox: outbox,
            audioSession: WatchGlowStubAudioSession(),
            pcmEngine: pcmEngine,
            permissionStatus: { .granted },
            clock: clock,
            monotonicSeconds: { monoLock.withLock { $0 } }
        )
        let controller = WatchGlowController(
            captureModel: captureModel,
            wordsStore: wordsStore,
            outbox: outbox,
            recorder: recorder,
            defaults: defaults,
            clock: clock,
            monotonicSeconds: { monoLock.withLock { $0 } },
            playHaptic: { _ in }
        )

        controller.openFromHome()
        await controller.waitForOpenTaskForTesting()
        XCTAssertTrue(controller.isSessionOpen)

        let selection = WatchGlowTapSelection(
            text: "i feel calm",
            category: .feel,
            parts: ["feel", "calm"],
            word: nil,
            viaRecent: false
        )

        // Tap 256 notes in window 0, then note #257 must roll window 0 and land in window 1 at atMs 0!
        for index in 0..<WatchGlowRelayValidator.maxNotesPerWindow {
            monoLock.withLock { $0 += 0.05 }
            clock.advance(by: 0.05)
            let note = try XCTUnwrap(controller.recordTappedNote(selection))
            XCTAssertEqual(note.windowIndex, 0, "note \(index) stays in window 0")
        }
        monoLock.withLock { $0 += 1.0 }
        clock.advance(by: 1.0)
        let overflowNote = try XCTUnwrap(controller.recordTappedNote(selection))
        XCTAssertEqual(overflowNote.windowIndex, 1, "note #257 must force rollover to window 1")
        XCTAssertEqual(overflowNote.atMs, 0, "window 1 must reset per-window lastNoteAtMs cleanly")

        // Verify window 0 emitted a non-final seal with all 256 note IDs.
        let sealTransfers = session.transferredFiles.filter {
            $0.metadata[WatchGlowRelayKind.metadataKey] as? String == WatchGlowRelayKind.seal
        }
        XCTAssertEqual(sealTransfers.count, 1)
        let w0Seal = try WatchGlowRelayValidator.validateSealData(try Data(contentsOf: sealTransfers[0].url))
        XCTAssertEqual(w0Seal.windowIndex, 0)
        XCTAssertFalse(w0Seal.isFinal)
        XCTAssertEqual(w0Seal.expectedNoteIDs.count, WatchGlowRelayValidator.maxNotesPerWindow)

        // Close session -> emits final seal for window 1 with only overflowNote.id.
        controller.close(isForeground: true, animated: false)
        let finalSeals = session.transferredFiles.filter {
            $0.metadata[WatchGlowRelayKind.metadataKey] as? String == WatchGlowRelayKind.seal
        }
        XCTAssertEqual(finalSeals.count, 2)
        let w1Seal = try WatchGlowRelayValidator.validateSealData(try Data(contentsOf: finalSeals[1].url))
        XCTAssertEqual(w1Seal.windowIndex, 1)
        XCTAssertTrue(w1Seal.isFinal)
        XCTAssertEqual(w1Seal.expectedNoteIDs, [overflowNote.id])
    }

    @MainActor
    private struct GlowRig {
        let controller: WatchGlowController
        let pcmEngine: WatchGlowCountingPCMEngine
        let clock: WatchGlowManualClock
        let session: WatchGlowStubConnectivitySession
        let seconds: OSAllocatedUnfairLock<Double>
    }

    @MainActor
    private func makeRig(permission: WatchMicrophonePermission = .granted) async throws -> GlowRig {
        let root = try self.scratch()
        let suite = "watch-glow-rig-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        self.addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)
        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_850_000))
        let seconds = OSAllocatedUnfairLock<Double>(initialState: 1_000)
        let (captureModel, _) = try self.makeCaptureModel(root: root, clock: clock)
        await captureModel.settled()
        let session = WatchGlowStubConnectivitySession()
        session.activationState = .activated
        let outbox = WatchGlowOutbox(
            directoryURL: root.appendingPathComponent("outbox", isDirectory: true), session: session, clock: clock
        )
        let pcmEngine = WatchGlowCountingPCMEngine()
        let controller = WatchGlowController(
            captureModel: captureModel,
            wordsStore: WatchGlowWordsStore(
                directoryURL: root.appendingPathComponent("words", isDirectory: true), defaults: defaults
            ),
            outbox: outbox,
            recorder: WatchGlowAudioRecorder(
                activeRootURL: root.appendingPathComponent("active", isDirectory: true),
                outbox: outbox,
                audioSession: WatchGlowStubAudioSession(),
                pcmEngine: pcmEngine,
                permissionStatus: { permission },
                clock: clock,
                monotonicSeconds: { seconds.withLock { $0 } }
            ),
            defaults: defaults,
            clock: clock,
            monotonicSeconds: { seconds.withLock { $0 } },
            playHaptic: { _ in }
        )
        return GlowRig(controller: controller, pcmEngine: pcmEngine, clock: clock, session: session, seconds: seconds)
    }

    @MainActor
    func testTapAfterMidnightKeepsShortOpeningVoiceOnItsOwnDay() async throws {
        let rig = try await self.makeRig()
        let glow = rig.controller
        let midnight = Calendar.current.startOfDay(for: rig.clock.now())
        rig.clock.setNow(midnight.addingTimeInterval(-1))
        glow.openFromHome()
        await glow.waitForOpenTaskForTesting()
        glow.recorder.ingestPCMBuffer(Data(repeating: 1, count: 32_000), rms: 0.2)
        rig.seconds.withLock { $0 += 1 }
        rig.clock.setNow(midnight)
        glow.enterTapMode()
        let note = try XCTUnwrap(glow.recordTappedNote(WatchGlowTapSelection(
            text: "i feel calm", category: .feel, parts: ["feel", "calm"], word: nil, viaRecent: false
        )))
        XCTAssertEqual(note.windowIndex, 1)
        XCTAssertEqual(note.openedAt, note.tappedAt)
        let file = try XCTUnwrap(rig.session.transferredFiles.first {
            $0.metadata[WatchGlowRelayKind.metadataKey] as? String == WatchGlowRelayKind.seal
        })
        let first = try WatchGlowRelayValidator.validateSealData(Data(contentsOf: file.url))
        XCTAssertFalse(first.isFinal)
        XCTAssertEqual(first.durationMs, 3_000)
        XCTAssertEqual(first.expectedClipIDs.count, 1)
        XCTAssertNotEqual(first.openedAt.prefix(10), note.openedAt.prefix(10))
        glow.close(isForeground: true, animated: false)
    }

    @MainActor
    func testGlowReopensInTheModeTheOwnerLeftAndNotesNeverOpenTheMicrophone() async throws {
        let rig = try await self.makeRig()
        let glow = rig.controller

        glow.openFromHome()
        await glow.waitForOpenTaskForTesting()
        XCTAssertFalse(glow.taps.active, "the first glow opens in voice")
        XCTAssertEqual(rig.pcmEngine.startCount, 1)
        glow.enterTapMode()
        glow.close(isForeground: true, animated: false)

        glow.openFromHome()
        XCTAssertTrue(glow.taps.active)
        XCTAssertFalse(glow.previewPaper, "paper means the microphone is listening")
        await glow.waitForOpenTaskForTesting()
        XCTAssertTrue(glow.taps.active)
        XCTAssertEqual(rig.pcmEngine.startCount, 1, "a glow that opens on the notes never opens the microphone")
        XCTAssertTrue(glow.voiceAvailable, "return to voice stays offered")

        glow.returnToVoice()
        await glow.waitForOpenTaskForTesting()
        glow.close(isForeground: true, animated: false)
        glow.openFromHome()
        await glow.waitForOpenTaskForTesting()
        XCTAssertFalse(glow.taps.active)
        XCTAssertEqual(rig.pcmEngine.startCount, 3)
        glow.close(isForeground: true, animated: false)
    }

    @MainActor
    func testADeniedMicrophoneShowsTheNotesWithoutChangingTheRememberedMode() async throws {
        let rig = try await self.makeRig(permission: .denied)
        rig.controller.openFromHome()
        await rig.controller.waitForOpenTaskForTesting()
        XCTAssertTrue(rig.controller.taps.active)
        rig.controller.close(isForeground: true, animated: false)
        rig.controller.openFromHome()
        XCTAssertFalse(rig.controller.taps.active, "still opens for voice, so a granted microphone works again")
        rig.controller.close(isForeground: true, animated: false)
    }

    @MainActor
    func testAHandOverTheWatchClosesTheGlowAndTheIdleDimDoesNot() async throws {
        let rig = try await self.makeRig()
        let glow = rig.controller
        let held = WatchGlowWristPose.Gravity(x: 0.1, y: -0.4, z: -0.9)

        glow.openFromHome()
        await glow.waitForOpenTaskForTesting()
        glow.wristMonitor.ingest(held)
        rig.seconds.withLock { $0 += 15 }
        glow.handleLuminanceReducedChanged(true)
        XCTAssertTrue(glow.isSessionOpen, "the idle dim leaves the glow open")

        glow.handleLuminanceReducedChanged(false)
        rig.seconds.withLock { $0 += 4 }
        glow.wristMonitor.ingest(held)
        glow.handleLuminanceReducedChanged(true)
        XCTAssertFalse(glow.isSessionOpen, "a dim this soon after a wake, with the watch still, is a hand")
    }

    func testRaisingTheWatchToSpeakIsNotACover() {
        let viewing = WatchGlowWristPose.Gravity(x: 0.1, y: -0.4, z: -0.9)
        let atTheMouth = WatchGlowWristPose.Gravity(x: 0.1, y: -0.85, z: -0.5)
        XCTAssertFalse(WatchGlowWristPose.isCovered(current: atTheMouth, viewing: viewing, secondsSinceTouch: 3))
        XCTAssertTrue(WatchGlowWristPose.isCovered(current: viewing, viewing: viewing, secondsSinceTouch: 3))
        XCTAssertFalse(WatchGlowWristPose.isCovered(current: viewing, viewing: viewing, secondsSinceTouch: 15))
    }

    @MainActor
    func testTheTapThatWakesTheScreenDoesNothingElse() async throws {
        let rig = try await self.makeRig()
        let glow = rig.controller
        glow.openFromHome()
        await glow.waitForOpenTaskForTesting()
        glow.wakeGrace = .zero
        rig.seconds.withLock { $0 += 15 }
        glow.handleLuminanceReducedChanged(true)
        glow.voiceTapped(at: .zero, inTheMiddle: true)
        XCTAssertFalse(glow.taps.active)
        glow.handleLuminanceReducedChanged(false)
        glow.voiceTapped(at: .zero, inTheMiddle: true)
        XCTAssertFalse(glow.taps.active, "watchOS can deliver the waking tap just after the screen wakes")
        await glow.waitForWakeForTesting()
        glow.voiceTapped(at: .zero, inTheMiddle: true)
        XCTAssertTrue(glow.taps.active)
        glow.close(isForeground: true, animated: false)
    }

    @MainActor
    func testTheMicrophoneWaitsUntilTheGuideHasLeft() async throws {
        let rig = try await self.makeRig()
        let glow = rig.controller
        glow.guideSeen = false
        glow.openFromHome()
        glow.confirmGuide()
        XCTAssertFalse(glow.isSessionOpen, "the guide still covers the paper")
        glow.guideDidLeave()
        XCTAssertTrue(glow.isSessionOpen)
        await glow.waitForOpenTaskForTesting()
        glow.close(isForeground: true, animated: false)

        glow.guideSeen = false
        glow.openFromHome()
        glow.confirmGuide()
        glow.close(isForeground: false, animated: false)
        glow.guideDidLeave()
        XCTAssertFalse(glow.isSessionOpen, "a glow closed on the way out of the guide stays closed")
    }

    func testAnUnhurriedOrCancelledSwipeUpClosesButACancelledPullNeverOpens() {
        func open() -> WatchGlowCurtainMotion {
            var motion = WatchGlowCurtainMotion()
            motion.openNow(at: 0)
            return motion
        }
        var unhurried = open()
        unhurried.drag(-0.3, at: 1)
        unhurried.release(velocity: -0.3, at: 1.4)
        XCTAssertFalse(unhurried.open)

        var cancelled = open()
        cancelled.drag(-0.2, at: 1)
        cancelled.release(velocity: nil, at: 1.2)
        XCTAssertFalse(cancelled.open)

        var brushed = open()
        brushed.drag(-0.06, at: 1)
        brushed.release(velocity: -0.2, at: 1.2)
        XCTAssertTrue(brushed.open, "a brush of the glass leaves the glow open")

        var pull = WatchGlowCurtainMotion()
        pull.drag(0.8, at: 1)
        pull.release(velocity: nil, at: 1.2)
        XCTAssertFalse(pull.open, "a cancelled pull never opens the microphone")
    }

    func testAnOrdinaryVoiceMovesTheDrawingAndARoomDoesNot() {
        var room = WatchGlowVoiceMeter()
        var loudestRoom = 0.0
        for step in 0..<200 {
            loudestRoom = max(loudestRoom, room.ingest(rms: 0.0026 + 0.0004 * Float(step % 3), seconds: 0.1).level)
        }
        XCTAssertLessThan(loudestRoom, 0.18, "a steady hum must not draw waves")

        // Speech at arm's length without automatic gain: about 0.015 of full scale.
        let voice = room.ingest(rms: 0.015, seconds: 0.1)
        XCTAssertGreaterThan(voice.level, 0.3)
        XCTAssertTrue(voice.onset)
    }

    @MainActor
    func testMicInterruptionFlipsToTapModeAndStorageErrorsSurfaceCorrectNotice() async throws {
        let root = try self.scratch()
        let suite = "watch-glow-errors-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)

        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_850_000))
        let (captureModel, _) = try self.makeCaptureModel(root: root, clock: clock)
        await captureModel.settled()

        let session = WatchGlowStubConnectivitySession()
        session.activationState = .activated
        let outbox = WatchGlowOutbox(
            directoryURL: root.appendingPathComponent("outbox", isDirectory: true),
            session: session,
            clock: clock
        )
        let wordsStore = WatchGlowWordsStore(
            directoryURL: root.appendingPathComponent("words", isDirectory: true),
            defaults: defaults
        )
        let center = NotificationCenter()
        let recorder = WatchGlowAudioRecorder(
            activeRootURL: root.appendingPathComponent("active", isDirectory: true),
            outbox: outbox,
            audioSession: WatchGlowStubAudioSession(),
            pcmEngine: WatchGlowCountingPCMEngine(),
            permissionStatus: { .granted },
            clock: clock,
            notificationCenter: center
        )
        let controller = WatchGlowController(
            captureModel: captureModel,
            wordsStore: wordsStore,
            outbox: outbox,
            recorder: recorder,
            defaults: defaults,
            clock: clock,
            playHaptic: { _ in }
        )

        controller.openFromHome()
        await controller.waitForOpenTaskForTesting()
        XCTAssertTrue(controller.voiceAvailable)
        XCTAssertFalse(controller.taps.active)

        // Post AVAudioSession interruption began -> flips paper -> night + tap mode with `.lost` pill!
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(controller.voiceAvailable)
        XCTAssertTrue(controller.taps.active)
        XCTAssertEqual(controller.micPillState, .lost)

        // Storage errors distinguish ENOSPC / out-of-space from generic save failures.
        let full = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        controller.reportStorageError(full, lost: true)
        XCTAssertEqual(controller.activeErrorMessage, AppStrings.ios_glow_state_savefailed_storagefull())

        controller.reportStorageError(CocoaError(.fileWriteUnknown), lost: true)
        XCTAssertEqual(controller.activeErrorMessage, AppStrings.ios_glow_state_savefailed_generic())

        // What is kept is tried again without the owner, unless storage is full, and that is said once.
        controller.activeErrorMessage = nil
        controller.reportStorageError(CocoaError(.fileWriteUnknown), lost: false)
        XCTAssertNil(controller.activeErrorMessage)
        controller.reportStorageError(full, lost: false)
        XCTAssertNil(controller.activeErrorMessage, "already said in this glow")
        // Something said in this glow is saved, and the owner is told so.
        let restarted = await recorder.startVoice()
        XCTAssertEqual(restarted, .listening)
        recorder.ingestPCMBuffer(Data(repeating: 0x11, count: 32_000 * 60), rms: 0.2)
        XCTAssertTrue(recorder.hasSavedVoice)
        controller.reportStorageError(full, lost: true)
        XCTAssertEqual(controller.activeErrorMessage, AppStrings.ios_glow_watch_state_savefailed_storagefull())

        controller.reportOpenFailure()
        XCTAssertEqual(controller.activeErrorMessage, AppStrings.ios_glow_state_openfailed())
        XCTAssertFalse(controller.isSessionOpen)
    }

    @MainActor
    func testEnteringTapModeDuringStartVoiceOrReturnToVoiceNeverLeavesMicLive() async throws {
        let root = try self.scratch()
        let suite = "watch-glow-tap-race-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)

        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_850_000))
        let (captureModel, _) = try self.makeCaptureModel(root: root, clock: clock)
        await captureModel.settled()

        let session = WatchGlowStubConnectivitySession()
        session.activationState = .activated
        let outbox = WatchGlowOutbox(
            directoryURL: root.appendingPathComponent("outbox", isDirectory: true),
            session: session,
            clock: clock
        )
        let wordsStore = WatchGlowWordsStore(
            directoryURL: root.appendingPathComponent("words", isDirectory: true),
            defaults: defaults
        )
        let pcmEngine = WatchGlowCountingPCMEngine()
        var permContinuation: CheckedContinuation<WatchMicrophonePermission, Never>?
        var permState: WatchMicrophonePermission = .notDetermined
        let recorder = WatchGlowAudioRecorder(
            activeRootURL: root.appendingPathComponent("active", isDirectory: true),
            outbox: outbox,
            audioSession: WatchGlowStubAudioSession(),
            pcmEngine: pcmEngine,
            permissionStatus: { permState },
            requestPermission: {
                await withCheckedContinuation { continuation in
                    permContinuation = continuation
                }
            },
            clock: clock
        )
        let controller = WatchGlowController(
            captureModel: captureModel,
            wordsStore: wordsStore,
            outbox: outbox,
            recorder: recorder,
            defaults: defaults,
            clock: clock,
            playHaptic: { _ in }
        )

        // Race 1: Enter tap mode while startVoice() awaits permission -> mic must stay stopped on night.
        controller.openFromHome()
        for _ in 0..<20 where permContinuation == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(permContinuation)
        controller.enterTapMode()
        XCTAssertTrue(controller.taps.active)

        permState = .granted
        permContinuation?.resume(returning: .granted)
        permContinuation = nil
        await controller.waitForOpenTaskForTesting()

        XCTAssertTrue(controller.taps.active, "must remain in tap mode after permission resolves")
        XCTAssertFalse(controller.previewPaper, "must stay on night while in tap mode")
        XCTAssertFalse(controller.signal.paper, "must not flip to paper while in tap mode")
        XCTAssertEqual(recorder.state, .pausedForTap, "mic must be pausedForTap, never listening in tap mode")
        XCTAssertFalse(pcmEngine.isRunning, "mic engine must be stopped when in tap mode")
        XCTAssertTrue(controller.voiceAvailable)

        // Race 2: Tap returnToVoice and immediately re-enter tap mode before startVoice task runs.
        controller.returnToVoice()
        controller.enterTapMode()
        await controller.waitForOpenTaskForTesting()
        XCTAssertTrue(controller.taps.active)
        XCTAssertFalse(controller.previewPaper)
        XCTAssertEqual(recorder.state, .pausedForTap)
        XCTAssertFalse(pcmEngine.isRunning)

        controller.close(isForeground: true, animated: false)
    }

    @MainActor
    func testRapidCloseReopenDuringHoldAndStalePermissionReturnNeverClobberNewerSession() async throws {
        let root = try self.scratch()
        let suite = "watch-glow-reopen-race-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)

        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_850_000))
        let (captureModel, ordinaryRecorder) = try self.makeCaptureModel(root: root, clock: clock)
        await captureModel.settled()
        captureModel.start()
        await captureModel.settled()
        XCTAssertEqual(captureModel.presentation.status, .active)

        let session = WatchGlowStubConnectivitySession()
        session.activationState = .activated
        let outbox = WatchGlowOutbox(
            directoryURL: root.appendingPathComponent("outbox", isDirectory: true),
            session: session,
            clock: clock
        )
        let wordsStore = WatchGlowWordsStore(
            directoryURL: root.appendingPathComponent("words", isDirectory: true),
            defaults: defaults
        )
        let pcmEngine = WatchGlowCountingPCMEngine()
        var stalePermissionContinuation: CheckedContinuation<WatchMicrophonePermission, Never>?
        var permissionStatusToReturn: WatchMicrophonePermission = .notDetermined
        let recorder = WatchGlowAudioRecorder(
            activeRootURL: root.appendingPathComponent("active", isDirectory: true),
            outbox: outbox,
            audioSession: WatchGlowStubAudioSession(),
            pcmEngine: pcmEngine,
            permissionStatus: { permissionStatusToReturn },
            requestPermission: {
                await withCheckedContinuation { continuation in
                    stalePermissionContinuation = continuation
                }
            },
            clock: clock
        )
        let controller = WatchGlowController(
            captureModel: captureModel,
            wordsStore: wordsStore,
            outbox: outbox,
            recorder: recorder,
            defaults: defaults,
            clock: clock,
            playHaptic: { _ in }
        )

        // Part A: Open #1 suspends on permission prompt -> close -> Open #2 starts with granted permission ->
        // stale permission return from Open #1 must NEVER clobber Open #2's `.listening` state or hold.
        controller.openFromHome()
        for _ in 0..<20 where stalePermissionContinuation == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(stalePermissionContinuation)
        controller.close(isForeground: true, animated: false)
        permissionStatusToReturn = .granted
        controller.openFromHome()
        await controller.waitForOpenTaskForTesting()
        XCTAssertEqual(recorder.state, .listening)
        XCTAssertTrue(captureModel.glowHolding)

        stalePermissionContinuation?.resume(returning: .granted)
        stalePermissionContinuation = nil
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(controller.isSessionOpen, "open #2 must remain active")
        XCTAssertTrue(captureModel.glowHolding, "stale open #1 must NEVER release open #2's hold")
        XCTAssertEqual(recorder.state, .listening, "stale permission return must NEVER clobber open #2's listening state")

        // Close open #2 -> resumes ordinary capture cleanly.
        controller.close(isForeground: true, animated: false)
        await captureModel.settled()
        XCTAssertFalse(captureModel.glowHolding)
        XCTAssertEqual(captureModel.presentation.status, .active)
        XCTAssertTrue(ordinaryRecorder.isRecording)

        // Part B: Rapid open -> close -> reopen WHILE stop finalization is suspended mid-await
        // AFTER `presentation.status` has already flipped `.off`!
        let gate = WatchGlowAsyncPauseGate()
        let pausingWriter = WatchGlowPausingFileWriter(gate: gate)
        let partBRoot = root.appendingPathComponent("part-b", isDirectory: true)
        try FileManager.default.createDirectory(at: partBRoot, withIntermediateDirectories: true)
        let (pausingCaptureModel, pausingOrdinaryRecorder) = try self.makeCaptureModel(
            root: partBRoot,
            clock: clock,
            fileWriter: pausingWriter
        )
        await pausingCaptureModel.settled()
        pausingCaptureModel.start()
        await pausingCaptureModel.settled()
        XCTAssertEqual(pausingCaptureModel.presentation.status, .active)

        let pausingOutbox = WatchGlowOutbox(
            directoryURL: partBRoot.appendingPathComponent("outbox", isDirectory: true),
            session: session,
            clock: clock
        )
        let pausingRecorder = WatchGlowAudioRecorder(
            activeRootURL: partBRoot.appendingPathComponent("active", isDirectory: true),
            outbox: pausingOutbox,
            audioSession: WatchGlowStubAudioSession(),
            pcmEngine: WatchGlowCountingPCMEngine(),
            permissionStatus: { .granted },
            clock: clock
        )
        let pausingController = WatchGlowController(
            captureModel: pausingCaptureModel,
            wordsStore: wordsStore,
            outbox: pausingOutbox,
            recorder: pausingRecorder,
            defaults: defaults,
            clock: clock,
            playHaptic: { _ in }
        )

        // Arm the pause gate before Open #1 triggers `engine.stop()` -> stop transitions status `.off`
        // and blocks inside storage finalization (`awaitLifecycleSettled()` still pending).
        await gate.arm()
        pausingController.openFromHome()
        await gate.waitUntilPaused()
        pausingController.close(isForeground: true, animated: false)
        // Open #2 enters `holdForGlow()` while stop #1 is still blocked inside `awaitLifecycleSettled()`.
        pausingController.openFromHome()
        try await Task.sleep(for: .milliseconds(25))
        await gate.release()
        await pausingController.waitForOpenTaskForTesting()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(pausingController.isSessionOpen)
        XCTAssertTrue(pausingCaptureModel.glowHolding)
        XCTAssertEqual(pausingRecorder.state, .listening)

        pausingController.close(isForeground: true, animated: false)
        await pausingCaptureModel.settled()
        XCTAssertFalse(pausingCaptureModel.glowHolding)
        XCTAssertEqual(pausingCaptureModel.presentation.status, .active, "heldCaptureWasActive must survive mid-stop reopen")
        XCTAssertTrue(pausingOrdinaryRecorder.isRecording)
    }

    func testHomeTopOverscrollGateBlocksCancelledDragAndReturnBounceAllowsSettledCrownUp() {
        var gate = WatchHomeTopOverscrollGate()

        // 1. Cancelled finger pull-down spring-back must NEVER trigger Glow after finger lifts.
        gate.suppressAfterFingerDrag()
        gate.updatePhase(.animating, relativeOffset: -22)
        XCTAssertFalse(gate.updateOffset(-22, isTouching: false))
        gate.updatePhase(.decelerating, relativeOffset: -18)
        XCTAssertFalse(gate.updateOffset(-18, isTouching: false))
        gate.updatePhase(.interacting, relativeOffset: -18)
        XCTAssertFalse(gate.updateOffset(-18, isTouching: false), "suppressed until settled idle at top")
        // Settle idle at 0 -> gate clears cleanly.
        gate.updatePhase(.idle, relativeOffset: 0)
        XCTAssertTrue(gate.settledAtTop)
        XCTAssertFalse(gate.suppressUntilSettled)

        // 2. Returning upward from watchHome.panel (offset > 4) with momentum rubber-band bounce must NEVER open Glow.
        gate.updatePhase(.interacting, relativeOffset: 40)
        XCTAssertFalse(gate.updateOffset(40, isTouching: false))
        XCTAssertFalse(gate.settledAtTop)
        gate.updatePhase(.decelerating, relativeOffset: -24)
        XCTAssertFalse(gate.updateOffset(-24, isTouching: false), "momentum bounce from details panel must never open Glow")
        gate.updatePhase(.interacting, relativeOffset: -20)
        XCTAssertFalse(gate.updateOffset(-20, isTouching: false), "still not settled at top since last scroll down")
        gate.updatePhase(.idle, relativeOffset: 0)
        XCTAssertTrue(gate.settledAtTop)

        // 3. Intentional upward Digital Crown turn starting while settled at top DOES trigger once, then suppresses.
        gate.updatePhase(.interacting, relativeOffset: -8)
        XCTAssertFalse(gate.updateOffset(-8, isTouching: false), "below 14 pt threshold")
        XCTAssertFalse(gate.updateOffset(-18, isTouching: true), "finger touch uses pull-down drag, not overscroll")
        XCTAssertTrue(gate.updateOffset(-16, isTouching: false), "intentional settled upward Crown turn opens Glow")
        XCTAssertFalse(gate.updateOffset(-22, isTouching: false), "must not double-fire while already triggered")
    }

    // Kept nonisolated (no @MainActor) so removing `nonisolated` from
    // `WatchGlowWristMonitor.makeDeviceMotionHandler` fails to compile in addition to
    // verifying off-main gravity extraction and forwarding at runtime.
    func testWristMonitorMotionHandlerRunsOffMainThreadWithoutTrapping() throws {
        let queue = OperationQueue()
        queue.name = "test.watch.glow.wrist.off-main"
        queue.maxConcurrentOperationCount = 1

        let expected = WatchGlowWristPose.Gravity(x: 0.1, y: -0.2, z: -0.95)
        let received = OSAllocatedUnfairLock<[WatchGlowWristPose.Gravity]>(initialState: [])
        let handler = WatchGlowWristMonitor.makeDeviceMotionHandler { sample in
            received.withLock { $0.append(sample) }
        }
        let sampleMotion = StubDeviceMotion(gravity: CMAcceleration(x: expected.x, y: expected.y, z: expected.z))
        let transfer = UnsafeMotionHandlerTransfer(handler: handler, motion: sampleMotion)

        let ranOffMain = self.expectation(description: "CMDeviceMotionHandler executes off MainActor")
        queue.addOperation {
            XCTAssertFalse(Thread.isMainThread)
            transfer.invokeNil()
            transfer.invokeWithMotion()
            ranOffMain.fulfill()
        }
        self.wait(for: [ranOffMain], timeout: 2.0)

        let delivered = received.withLock { $0 }
        XCTAssertEqual(delivered, [expected], "off-main handler must ignore nil and forward gravity")
    }

    // Kept nonisolated (no @MainActor) so removing `nonisolated` from
    // `LiveWatchGlowAVAudioEngine.makeTapBlock` fails to compile in addition to
    // verifying off-main audio conversion and RMS calculation at runtime.
    func testLiveAVAudioEngineTapBlockRunsOffMainThreadAndConvertsTo16kMono() throws {
        for channels in [AVAudioChannelCount(1), AVAudioChannelCount(2)] {
            let hardwareFormat = try XCTUnwrap(
                AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: 48_000,
                    channels: channels,
                    interleaved: false
                )
            )
            let frameCount: AVAudioFrameCount = 960 // 20 ms at 48 kHz
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: hardwareFormat, frameCapacity: frameCount))
            buffer.frameLength = frameCount
            let floatChannels = try XCTUnwrap(buffer.floatChannelData)
            for ch in 0..<Int(channels) {
                for i in 0..<Int(frameCount) {
                    floatChannels[ch][i] = Float(0.5 * sin(2.0 * .pi * 440.0 * Double(i) / 48_000.0))
                }
            }

            let captured = OSAllocatedUnfairLock<(Data, Float)?>(initialState: nil)
            let tapBlock = try LiveWatchGlowAVAudioEngine.makeTapBlock(hardwareFormat: hardwareFormat) { pcm, rms in
                captured.withLock { $0 = (pcm, rms) }
            }

            let done = self.expectation(description: "AVAudioNodeTapBlock executes off MainActor (\(channels)ch)")
            let audioTime = AVAudioTime(sampleTime: 0, atRate: 48_000)
            let nonisolatedBuffer = UnsafeAudioBufferTransfer(buffer: buffer, time: audioTime, tapBlock: tapBlock)
            DispatchQueue.global(qos: .userInitiated).async {
                XCTAssertFalse(Thread.isMainThread)
                nonisolatedBuffer.invoke()
                done.fulfill()
            }
            self.wait(for: [done], timeout: 2.0)

            let result = try XCTUnwrap(captured.withLock { $0 })
            XCTAssertFalse(result.0.isEmpty, "converted 16 kHz mono PCM must be non-empty (\(channels)ch)")
            XCTAssertEqual(result.0.count % GlowWAVCodec.bytesPerSample, 0)
            XCTAssertGreaterThan(result.1, 0.1, "sine wave RMS must be clearly audible (\(channels)ch)")
            XCTAssertLessThanOrEqual(result.1, 1.0)
        }
    }
}

private nonisolated final class StubDeviceMotion: CMDeviceMotion, @unchecked Sendable {
    private let stubGravity: CMAcceleration

    init(gravity: CMAcceleration) {
        self.stubGravity = gravity
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("unused")
    }

    override var gravity: CMAcceleration {
        self.stubGravity
    }
}

private nonisolated final class UnsafeMotionHandlerTransfer: @unchecked Sendable {
    private let handler: CMDeviceMotionHandler
    private let motion: CMDeviceMotion

    init(handler: @escaping CMDeviceMotionHandler, motion: CMDeviceMotion) {
        self.handler = handler
        self.motion = motion
    }

    func invokeNil() {
        self.handler(nil, nil)
    }

    func invokeWithMotion() {
        self.handler(self.motion, nil)
    }
}

private nonisolated final class UnsafeAudioBufferTransfer: @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer
    private let time: AVAudioTime
    private let tapBlock: AVAudioNodeTapBlock

    init(buffer: AVAudioPCMBuffer, time: AVAudioTime, tapBlock: @escaping AVAudioNodeTapBlock) {
        self.buffer = buffer
        self.time = time
        self.tapBlock = tapBlock
    }

    func invoke() {
        self.tapBlock(self.buffer, self.time)
    }
}

@MainActor
private final class WatchGlowCountingPCMEngine: WatchGlowPCMInputEngine {
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var isRunning = false

    func start(onBuffer: @escaping @Sendable (_ pcm16kMono: Data, _ rms: Float) -> Void) throws {
        self.startCount += 1
        self.isRunning = true
    }

    func stop() {
        self.stopCount += 1
        self.isRunning = false
    }
}

private actor WatchGlowAsyncPauseGate {
    private var armed = false
    private var paused = false
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arm() {
        self.armed = true
        self.paused = false
    }

    func pauseOnceIfArmed() async {
        guard self.armed else { return }
        self.armed = false
        self.paused = true
        let waiters = self.pauseWaiters
        self.pauseWaiters.removeAll()
        for w in waiters { w.resume() }
        await withCheckedContinuation { continuation in
            self.releaseWaiters.append(continuation)
        }
    }

    func waitUntilPaused() async {
        if self.paused { return }
        await withCheckedContinuation { continuation in
            self.pauseWaiters.append(continuation)
        }
    }

    func release() {
        self.paused = false
        let waiters = self.releaseWaiters
        self.releaseWaiters.removeAll()
        for w in waiters { w.resume() }
    }
}

private nonisolated final class WatchGlowPausingFileWriter: WatchFileWriting {
    private let base = FoundationWatchFileWriter()
    private let gate: WatchGlowAsyncPauseGate

    init(gate: WatchGlowAsyncPauseGate) {
        self.gate = gate
    }

    func createDirectory(at url: URL) async throws { try await self.base.createDirectory(at: url) }
    func createFileIfNeeded(at url: URL) async throws { try await self.base.createFileIfNeeded(at: url) }
    func fileExists(at url: URL) async -> Bool { await self.base.fileExists(at: url) }
    func itemKind(at url: URL) async throws -> WatchCaptureStorageItemKind { try await self.base.itemKind(at: url) }
    func fileSize(at url: URL) async throws -> Int64 { try await self.base.fileSize(at: url) }
    func fileFingerprint(at url: URL) async throws -> WatchCaptureStorageFileFingerprint? { try await self.base.fileFingerprint(at: url) }
    func readData(from url: URL) async throws -> Data { try await self.base.readData(from: url) }
    func writeData(_ data: Data, to url: URL, options: Data.WritingOptions) async throws {
        await self.gate.pauseOnceIfArmed()
        try await self.base.writeData(data, to: url, options: options)
    }
    func appendLine(_ line: Data, to url: URL) async throws { try await self.base.appendLine(line, to: url) }
    func atomicReplaceFile(at url: URL, with data: Data) async throws {
        await self.gate.pauseOnceIfArmed()
        try await self.base.atomicReplaceFile(at: url, with: data)
    }
    func removeItem(at url: URL) async throws { try await self.base.removeItem(at: url) }
    func moveItem(at sourceURL: URL, to destinationURL: URL) async throws {
        await self.gate.pauseOnceIfArmed()
        try await self.base.moveItem(at: sourceURL, to: destinationURL)
    }
    func contentsOfDirectory(at url: URL) async throws -> [URL] { try await self.base.contentsOfDirectory(at: url) }
}
