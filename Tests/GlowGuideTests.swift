// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import Foundation
import SwiftUI
import UIKit
import XCTest

nonisolated final class GlowGuideTests: XCTestCase {
    private func makeScratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glow-guide-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor
    private func makeController(
        root: URL,
        suiteName: String,
        initialTyping: Bool = false,
        recordPermission: @escaping @MainActor () -> AVAudioApplication.recordPermission = { .undetermined },
        onMicRequest: @escaping @MainActor () async -> Bool = { false }
    ) throws -> (GlowController, GlowLibrary) {
        let isolationRoot = root.appendingPathComponent("iso", isDirectory: true)
        try FileManager.default.createDirectory(at: isolationRoot, withIntermediateDirectories: true)
        let clock = MockObserverClock()
        let uploader = MobileSegmentUploader(
            store: MobileSegmentStore(rootURL: root.appendingPathComponent("obs", isDirectory: true)),
            clock: clock
        )
        let engine = MobileSegmentEngine(uploader: uploader, clock: clock)
        let observer = ObserverManager(
            recorder: MockObserverRecorder(),
            mobileSegmentEngine: engine,
            journalEvents: uploader.journalEvents,
            clock: clock,
            liveActivity: MockObserverLiveActivity(),
            defaults: UserDefaults(suiteName: suiteName)!
        )
        let mirror = TransferStatusMirror()
        let transferEngine = TransferEngine(
            spool: TransferSpool(rootURL: root.appendingPathComponent("spool", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline")),
            statusMirror: mirror,
            maxConcurrent: 1,
            glowCapability: { _ in false }
        )
        let session = GlowSession(
            engine: transferEngine,
            mirror: mirror,
            draftRoot: root.appendingPathComponent("drafts", isDirectory: true),
            isolationRoot: isolationRoot
        )
        let library = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true)))
        let key = library.guideKey
        UserDefaults.standard.removeObject(forKey: key)
        self.addTeardownBlock { UserDefaults.standard.removeObject(forKey: key) }

        let controller = GlowController(
            session: session,
            library: library,
            observer: observer,
            home: nil,
            initialTyping: initialTyping,
            recordPermission: recordPermission,
            requestMicPermission: onMicRequest,
            cameraAuthorizationStatus: { .denied },
            requestCameraPermission: { false },
            sceneActiveOverride: { true },
            dismiss: {}
        )
        return (controller, library)
    }

    // MARK: - Camera state mapping

    @MainActor
    func testCameraStateMappingCoversMutedDualAndSingleFallbacks() {
        var prefs = GlowPreferences()
        prefs.bubbleMuted = false
        prefs.cameraLayout = .front
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: true), .front)
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: false), .front)

        prefs.cameraLayout = .rear
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: true), .rear)
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: false), .rear)

        prefs.cameraLayout = .frontAboveRear
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: true), .both)
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: false), .front)

        prefs.cameraLayout = .rearAboveFront
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: true), .both)
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: false), .rear)

        prefs.bubbleMuted = true
        prefs.cameraLayout = .rearAboveFront
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: true), .off)
        XCTAssertEqual(GlowGuideModel.cameraState(controls: prefs, supportsDualCamera: false), .off)
    }

    // MARK: - Tile sequence, count, and camera/idiom forwarding

    func testTileSequencesBranchByPlatformDualCapabilityAndCameraState() {
        for isPad in [false, true] {
            let expectedOpen: GlowGuideScene = isPad ? .openIpad : .openPhone
            for supportsDual in [false, true] {
                let expectedSwitch: GlowGuideScene = supportsDual ? .camSwitchDual : .camSwitchSingle
                for camera in [GlowGuideCamera.front, .rear, .both] {
                    let model = GlowGuideModel(isPad: isPad, supportsDualCamera: supportsDual, camera: camera)
                    XCTAssertEqual(
                        model.tiles.map(\.scene),
                        [expectedOpen, .modeMobile, expectedSwitch, .camMove, .camPinch, .closePhone]
                    )
                    XCTAssertEqual(model.tiles.count, 6)
                    XCTAssertEqual(model.tiles[0].camera, camera)
                    XCTAssertEqual(model.tiles[1].camera, camera)
                    XCTAssertEqual(model.tiles[5].camera, camera)
                    XCTAssertTrue(model.tiles.allSatisfy { $0.isPad == isPad })
                }

                let offModel = GlowGuideModel(isPad: isPad, supportsDualCamera: supportsDual, camera: .off)
                XCTAssertEqual(
                    offModel.tiles.map(\.scene),
                    [expectedOpen, .modeMobile, .camOpenOff, .closePhone]
                )
                XCTAssertEqual(offModel.tiles.count, 4)
                XCTAssertTrue(offModel.tiles.allSatisfy { $0.camera == .off && $0.isPad == isPad })
            }
        }
    }

    // MARK: - Responsive grid columns and width bounds

    func testGridColumnsAndFirstUseWidthBounds() {
        for width: CGFloat in [0, 320, 560, 561, 900] {
            XCTAssertEqual(GlowGuideLayout.columnCount(isPad: false, width: width, tileCount: 6), 2)
            XCTAssertEqual(GlowGuideLayout.columnCount(isPad: false, width: width, tileCount: 4), 2)
        }

        XCTAssertEqual(GlowGuideLayout.columnCount(isPad: true, width: 560, tileCount: 6), 2)
        XCTAssertEqual(GlowGuideLayout.columnCount(isPad: true, width: 561, tileCount: 6), 3)
        XCTAssertEqual(GlowGuideLayout.columnCount(isPad: true, width: 561, tileCount: 5), 3)
        XCTAssertEqual(GlowGuideLayout.columnCount(isPad: true, width: 561, tileCount: 4), 2)
        XCTAssertEqual(GlowGuideLayout.columnCount(isPad: true, width: 1200, tileCount: 4), 2)

        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: false, containerWidth: 0), 0)
        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: false, containerWidth: 31), 0)
        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: false, containerWidth: 280), 248)
        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: false, containerWidth: 388), 356)
        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: false, containerWidth: 1000), 356)

        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: true, containerWidth: 0), 0)
        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: true, containerWidth: 47), 0)
        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: true, containerWidth: 500), 452)
        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: true, containerWidth: 728), 680)
        XCTAssertEqual(GlowGuideLayout.firstUseMaxWidth(isPad: true, containerWidth: 1200), 680)
    }

    // MARK: - Playback initial focus and state transitions

    func testInitialActiveIndexAndMountOffsetByContext() {
        let model = GlowGuideModel(isPad: false, supportsDualCamera: true, camera: .front)
        let firstUse = GlowGuidePlayback(context: .firstUse, tiles: model.tiles)
        XCTAssertEqual(firstUse.activeIndex, 1)
        XCTAssertFalse(firstUse.userPaused)
        XCTAssertEqual(
            firstUse.elapsed,
            model.tiles[1].scene.duration * GlowGuidePlayback.initialMountOffsetFraction,
            accuracy: 0.0001
        )
        XCTAssertNotEqual(model.tiles[0].scene.duration, model.tiles[1].scene.duration)

        let replay = GlowGuidePlayback(context: .replay, tiles: model.tiles)
        XCTAssertEqual(replay.activeIndex, 0)
        XCTAssertFalse(replay.userPaused)
        XCTAssertEqual(
            replay.elapsed,
            model.tiles[0].scene.duration * GlowGuidePlayback.initialMountOffsetFraction,
            accuracy: 0.0001
        )

        let single = GlowGuidePlayback(context: .firstUse, tiles: [model.tiles[0]])
        XCTAssertEqual(single.activeIndex, 0)

        let empty = GlowGuidePlayback(context: .firstUse, tiles: [])
        XCTAssertEqual(empty.activeIndex, 0)
        XCTAssertEqual(empty.elapsed, 0)
    }

    func testSelectHoverPauseAndReduceMotionTransitions() {
        let model = GlowGuideModel(isPad: false, supportsDualCamera: true, camera: .front)
        var playback = GlowGuidePlayback(context: .firstUse, tiles: model.tiles)

        for i in model.tiles.indices {
            XCTAssertEqual(playback.isStatic(for: i, reduceMotion: false), i != 1)
            XCTAssertTrue(playback.isStatic(for: i, reduceMotion: true))
        }

        XCTAssertTrue(playback.isPlaying(reduceMotion: false, scenePhase: .active, visible: true))
        XCTAssertFalse(playback.isPlaying(reduceMotion: true, scenePhase: .active, visible: true))
        XCTAssertFalse(playback.isPlaying(reduceMotion: false, scenePhase: .inactive, visible: true))
        XCTAssertFalse(playback.isPlaying(reduceMotion: false, scenePhase: .background, visible: true))
        XCTAssertFalse(playback.isPlaying(reduceMotion: false, scenePhase: .active, visible: false))

        // Pause toggle preserves elapsed and stops playback.
        playback.togglePause(reduceMotion: false, currentElapsed: 1.5)
        XCTAssertTrue(playback.userPaused)
        XCTAssertEqual(playback.elapsed, 1.5, accuracy: 0.0001)
        XCTAssertFalse(playback.isPlaying(reduceMotion: false, scenePhase: .active, visible: true))

        // Hovering a different tile switches and resets elapsed while preserving userPaused.
        playback.hoverTile(3, isHovering: true, tiles: model.tiles)
        XCTAssertEqual(playback.activeIndex, 3)
        XCTAssertEqual(playback.elapsed, 0)
        XCTAssertTrue(playback.userPaused)

        // Hovering the already-active tile or exiting hover leaves state unchanged.
        playback.elapsed = 0.05
        playback.hoverTile(3, isHovering: true, tiles: model.tiles)
        XCTAssertEqual(playback.elapsed, 0.05, accuracy: 0.0001)
        playback.hoverTile(3, isHovering: false, tiles: model.tiles)
        XCTAssertEqual(playback.activeIndex, 3)
        XCTAssertEqual(playback.elapsed, 0.05, accuracy: 0.0001)
        XCTAssertTrue(playback.userPaused)

        // Tapping the already-active tile resets elapsed and unpauses when Reduce Motion is off.
        playback.selectTile(3, tiles: model.tiles, reduceMotion: false)
        XCTAssertEqual(playback.activeIndex, 3)
        XCTAssertEqual(playback.elapsed, 0)
        XCTAssertFalse(playback.userPaused)

        // Tapping under Reduce Motion updates activeIndex and resets elapsed without clearing userPaused.
        playback.togglePause(reduceMotion: false, currentElapsed: 0.4)
        playback.selectTile(2, tiles: model.tiles, reduceMotion: true)
        XCTAssertEqual(playback.activeIndex, 2)
        XCTAssertEqual(playback.elapsed, 0)
        XCTAssertTrue(playback.userPaused)
        XCTAssertFalse(playback.isPlaying(reduceMotion: true, scenePhase: .active, visible: true))

        // togglePause under Reduce Motion is a no-op.
        playback.togglePause(reduceMotion: true, currentElapsed: 0.9)
        XCTAssertTrue(playback.userPaused)
        XCTAssertEqual(playback.elapsed, 0)

        // Out-of-bounds indices are ignored.
        playback.selectTile(-1, tiles: model.tiles, reduceMotion: false)
        playback.selectTile(model.tiles.count, tiles: model.tiles, reduceMotion: false)
        playback.hoverTile(model.tiles.count, isHovering: true, tiles: model.tiles)
        XCTAssertEqual(playback.activeIndex, 2)

        // Reconcile preserves elapsed when neither activeIndex nor active scene changes.
        playback.selectTile(1, tiles: model.tiles, reduceMotion: false)
        playback.elapsed = 1.25
        let rearModel = GlowGuideModel(isPad: false, supportsDualCamera: true, camera: .rear)
        XCTAssertFalse(playback.reconcile(from: model.tiles, to: rearModel.tiles))
        XCTAssertEqual(playback.activeIndex, 1)
        XCTAssertEqual(playback.elapsed, 1.25, accuracy: 0.0001)

        // Reconcile resets elapsed when active tile's scene changes at the same index.
        playback.selectTile(2, tiles: model.tiles, reduceMotion: false)
        playback.elapsed = 0.9
        let offModel = GlowGuideModel(isPad: false, supportsDualCamera: true, camera: .off)
        XCTAssertTrue(playback.reconcile(from: model.tiles, to: offModel.tiles))
        XCTAssertEqual(playback.activeIndex, 2)
        XCTAssertEqual(playback.elapsed, 0)

        // Reconcile clamps activeIndex and resets elapsed when tile list shrinks past activeIndex.
        playback.selectTile(5, tiles: model.tiles, reduceMotion: false)
        playback.elapsed = 0.7
        XCTAssertTrue(playback.reconcile(from: model.tiles, to: offModel.tiles))
        XCTAssertEqual(playback.activeIndex, 0)
        XCTAssertEqual(playback.elapsed, 0)

        // Reconcile handles empty tile list cleanly.
        playback.selectTile(1, tiles: offModel.tiles, reduceMotion: false)
        playback.elapsed = 0.4
        XCTAssertTrue(playback.reconcile(from: offModel.tiles, to: []))
        XCTAssertEqual(playback.activeIndex, 0)
        XCTAssertEqual(playback.elapsed, 0)
        XCTAssertFalse(playback.reconcile(from: [], to: []))
    }

    @MainActor
    func testClockGuardsPausedRedrawsResumesWithoutJumpAndClampsDelta() {
        let clock = GlowGuideClock(elapsed: 0.5)
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)

        // First tick while playing establishes anchor without jumping.
        let n0 = clock.tick(at: t0, isPlaying: true, duration: 5.0)
        XCTAssertEqual(n0, 0.1, accuracy: 0.0001)
        XCTAssertEqual(clock.elapsed, 0.5, accuracy: 0.0001)

        // Normal step advances smoothly.
        _ = clock.tick(at: t0.addingTimeInterval(0.05), isPlaying: true, duration: 5.0)
        XCTAssertEqual(clock.elapsed, 0.55, accuracy: 0.0001)

        // Large jump clamps to maxFrameDelta.
        _ = clock.tick(at: t0.addingTimeInterval(12.0), isPlaying: true, duration: 5.0)
        XCTAssertEqual(clock.elapsed, 0.55 + GlowGuidePlayback.maxFrameDelta, accuracy: 0.0001)
        let beforePause = clock.elapsed

        // Paused redraws do not advance elapsed and clear lastDate.
        _ = clock.tick(at: t0.addingTimeInterval(12.04), isPlaying: false, duration: 5.0)
        _ = clock.tick(at: t0.addingTimeInterval(15.0), isPlaying: false, duration: 5.0)
        XCTAssertEqual(clock.elapsed, beforePause, accuracy: 0.0001)

        // First tick after resuming advances by 0, not maxFrameDelta.
        _ = clock.tick(at: t0.addingTimeInterval(20.0), isPlaying: true, duration: 5.0)
        XCTAssertEqual(clock.elapsed, beforePause, accuracy: 0.0001)

        // Negative delta is ignored.
        _ = clock.tick(at: t0.addingTimeInterval(19.0), isPlaying: true, duration: 5.0)
        XCTAssertEqual(clock.elapsed, beforePause, accuracy: 0.0001)

        // Reset clears anchor so first tick advances by 0.
        clock.reset(to: 0)
        _ = clock.tick(at: t0.addingTimeInterval(25.0), isPlaying: true, duration: 5.0)
        XCTAssertEqual(clock.elapsed, 0, accuracy: 0.0001)

        // Zero and negative durations return 0 without NaN.
        let zeroResult = clock.tick(at: t0.addingTimeInterval(26.0), isPlaying: true, duration: 0)
        XCTAssertEqual(zeroResult, 0)
        XCTAssertFalse(zeroResult.isNaN)
        let negativeResult = clock.tick(at: t0.addingTimeInterval(27.0), isPlaying: true, duration: -2.0)
        XCTAssertEqual(negativeResult, 0)
        XCTAssertFalse(negativeResult.isNaN)

        // Elapsed wraps modulo duration across a loop boundary.
        clock.reset(to: 4.99)
        let preWrap = clock.tick(at: t0.addingTimeInterval(30.0), isPlaying: true, duration: 5.0)
        XCTAssertEqual(preWrap, 4.99 / 5.0, accuracy: 0.0001)
        let postWrap = clock.tick(at: t0.addingTimeInterval(30.03), isPlaying: true, duration: 5.0)
        XCTAssertEqual(clock.elapsed, 0.02, accuracy: 0.0001)
        XCTAssertEqual(postWrap, 0.02 / 5.0, accuracy: 0.0001)
    }

    func testModeMobileMicAccessibilitySnapshotReflectsPausedPhase() {
        let model = GlowGuideModel(isPad: false, supportsDualCamera: true, camera: .front)
        var playback = GlowGuidePlayback(context: .firstUse, tiles: model.tiles)
        let dur = model.tiles[1].scene.duration

        // While playing (even in night phase), snapshot stays false (no 60fps churn).
        XCTAssertFalse(playback.isModeMobileMicMuted(tiles: model.tiles, reduceMotion: false))

        // Paused during night -> muted.
        playback.togglePause(reduceMotion: false, currentElapsed: dur * 0.40)
        XCTAssertTrue(playback.isModeMobileMicMuted(tiles: model.tiles, reduceMotion: false))

        // Under Reduce Motion -> static (mic on).
        XCTAssertFalse(playback.isModeMobileMicMuted(tiles: model.tiles, reduceMotion: true))

        // Hovering away to another tile while paused -> mode-mobile is static (mic on).
        playback.hoverTile(0, isHovering: true, tiles: model.tiles)
        XCTAssertFalse(playback.isModeMobileMicMuted(tiles: model.tiles, reduceMotion: false))

        // Selecting mode-mobile resets to elapsed 0 and unpauses -> mic on.
        playback.selectTile(1, tiles: model.tiles, reduceMotion: false)
        XCTAssertFalse(playback.isModeMobileMicMuted(tiles: model.tiles, reduceMotion: false))

        // Paused during day -> mic on.
        playback.togglePause(reduceMotion: false, currentElapsed: dur * 0.80)
        XCTAssertFalse(playback.isModeMobileMicMuted(tiles: model.tiles, reduceMotion: false))
    }

    // MARK: - Scene metadata and timing boundaries

    func testScenesHavePositiveMetricsAndUniqueIdentifiers() {
        var seen = Set<String>()
        for scene in GlowGuideScene.allCases {
            XCTAssertGreaterThan(scene.duration, 0)
            XCTAssertGreaterThan(scene.viewBox.width, 0)
            XCTAssertGreaterThan(scene.viewBox.height, 0)
            XCTAssertTrue(seen.insert(scene.identifier).inserted, "duplicate identifier: \(scene.identifier)")
        }
    }

    func testModeMobileTimingBoundaries() {
        XCTAssertFalse(GlowGuideTiming.isModeMobileNight(t: 0.2299))
        XCTAssertTrue(GlowGuideTiming.isModeMobileNight(t: 0.23))
        XCTAssertTrue(GlowGuideTiming.isModeMobileNight(t: 0.6399))
        XCTAssertFalse(GlowGuideTiming.isModeMobileNight(t: 0.64))

        XCTAssertEqual(GlowGuideTiming.modeMobileKeyboardProgress(t: 0.0), 0)
        XCTAssertEqual(GlowGuideTiming.modeMobileKeyboardProgress(t: 0.2299), 0)
        XCTAssertGreaterThan(GlowGuideTiming.modeMobileKeyboardProgress(t: 0.26), 0)
        XCTAssertEqual(GlowGuideTiming.modeMobileKeyboardProgress(t: 0.30), 1, accuracy: 0.0001)
        XCTAssertGreaterThan(GlowGuideTiming.modeMobileKeyboardProgress(t: 0.67), 0)
        XCTAssertEqual(GlowGuideTiming.modeMobileKeyboardProgress(t: 0.70), 0, accuracy: 0.0001)
        XCTAssertEqual(GlowGuideTiming.modeMobileKeyboardProgress(t: 0.95), 0)
    }

    // MARK: - Refused access

    private static let allowed = GlowGuideAccess(microphoneDenied: false, cameraBlocked: false)
    private static let micOff = GlowGuideAccess(microphoneDenied: true, cameraBlocked: false)
    private static let cameraBlocked = GlowGuideAccess(microphoneDenied: false, cameraBlocked: true)
    private static let times = stride(from: 0.0, through: 1.0, by: 0.01).map { $0 } + [0.2299, 0.23, 0.6399, 0.64, 0.83]

    func testARefusedMicrophoneNeverPaintsADaySky() {
        for scene in GlowGuideScene.allCases {
            for isStatic in [true, false] {
                for t in Self.times {
                    XCTAssertEqual(GlowGuideTiming.sky(scene: scene, t: t, isStatic: isStatic, access: Self.micOff), .night,
                                   "\(scene) static=\(isStatic) t=\(t)")
                    let expected: GlowGuideSky = scene != .modeMobile ? .day
                        : (isStatic ? .split : (GlowGuideTiming.isModeMobileNight(t: t) ? .night : .day))
                    XCTAssertEqual(GlowGuideTiming.sky(scene: scene, t: t, isStatic: isStatic, access: Self.allowed), expected)
                }
            }
        }
    }

    func testAccessNoticeRestsInTheStillFrameAndFollowsTheTap() {
        for (scene, access, shows, hidden) in [
            (GlowGuideScene.modeMobile, Self.micOff, 0.70, 0.40),
            (GlowGuideScene.camOpenOff, Self.cameraBlocked, 0.50, 0.10),
        ] {
            XCTAssertTrue(GlowGuideTiming.showsAccessNotice(scene: scene, t: 0, isStatic: true, access: access))
            XCTAssertTrue(GlowGuideTiming.showsAccessNotice(scene: scene, t: shows, isStatic: false, access: access))
            XCTAssertFalse(GlowGuideTiming.showsAccessNotice(scene: scene, t: hidden, isStatic: false, access: access))
        }
        for scene in GlowGuideScene.allCases {
            for t in Self.times {
                XCTAssertFalse(GlowGuideTiming.showsAccessNotice(scene: scene, t: t, isStatic: false, access: Self.allowed))
                XCTAssertFalse(GlowGuideTiming.showsAccessNotice(scene: scene, t: t, isStatic: true, access: Self.allowed))
            }
        }
    }

    func testABlockedCameraNeverOpensAndASwitchedOffOneStillDoes() {
        XCTAssertFalse(GlowGuideTiming.camOpenOffShowsOutline(isStatic: true, access: Self.cameraBlocked))
        XCTAssertTrue(GlowGuideTiming.camOpenOffShowsOutline(isStatic: true, access: Self.allowed))
        for t in Self.times {
            XCTAssertFalse(GlowGuideTiming.camOpenOffShowsOpenCamera(t: t, isStatic: false, access: Self.cameraBlocked))
        }
        XCTAssertTrue(GlowGuideTiming.camOpenOffShowsOpenCamera(t: 0.5, isStatic: false, access: Self.allowed))
    }

    func testCameraReminderIsOnlyGivenForACameraThatCanBeTurnedOn() {
        let reminder = AppStrings.ios_glow_guide_footer_camerasoff()
        let off = GlowGuideModel(isPad: false, supportsDualCamera: true, camera: .off)
        XCTAssertTrue(off.footerLines.contains(reminder))
        for status in [AVAuthorizationStatus.denied, .restricted] {
            for setting in GlowGuideCamera.allCases {
                let blocked = GlowGuideModel(isPad: false, supportsDualCamera: true, camera: setting, cameraAccess: status)
                XCTAssertTrue(blocked.access.cameraBlocked)
                XCTAssertFalse(blocked.footerLines.contains(reminder))
            }
        }
    }

    // MARK: - Copy-key wiring (no string literal pinning)

    func testGuideReflectsBlockedInputsWithoutAssumingAPermissionAnswer() {
        for pad in [true, false] {
            for setting in GlowGuideCamera.allCases {
                func guide(_ micDenied: Bool, _ camera: AVAuthorizationStatus) -> GlowGuideModel {
                    GlowGuideModel(isPad: pad, supportsDualCamera: true, camera: setting,
                                   microphoneDenied: micDenied, cameraAccess: camera)
                }
                XCTAssertEqual(guide(false, .notDetermined), guide(false, .authorized))
                let muted = guide(true, .authorized)
                XCTAssertTrue(muted.access.microphoneDenied)
                XCTAssertEqual(muted.camera, setting)
                XCTAssertEqual(muted.lead, setting == .off
                    ? AppStrings.ios_glow_guide_mobile_body_micdeniedcamerasoff()
                    : AppStrings.ios_glow_guide_mobile_body_micdenied())
                for access in [AVAuthorizationStatus.denied, .restricted] {
                    let blocked = guide(false, access)
                    XCTAssertEqual(blocked.camera, .off)
                    XCTAssertTrue(blocked.tiles.allSatisfy { $0.camera == .off })
                    XCTAssertTrue(blocked.lead.contains(access == .restricted
                        ? AppStrings.ios_glow_settings_cameras_restricted()
                        : AppStrings.ios_glow_settings_cameras_denied()))
                    XCTAssertEqual(guide(true, access).lead, AppStrings.ios_glow_guide_mobile_body_typingonly())
                }
            }
        }
    }

    func testCopyKeyWiringMatchesCatalogAccessorsAndResolvesDistinctValues() {
        let hexKeyPattern = try! NSRegularExpression(pattern: #"^m[0-9a-f]{8,}$"#)
        func assertResolved(_ value: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertFalse(value.isEmpty, "expected non-empty localized value", file: file, line: line)
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            XCTAssertNil(hexKeyPattern.firstMatch(in: value, range: range), "value fell back to raw key", file: file, line: line)
        }

        let leads = GlowGuideCamera.allCases.map {
            GlowGuideModel(isPad: false, supportsDualCamera: true, camera: $0).lead
        }
        XCTAssertEqual(Set(leads).count, GlowGuideCamera.allCases.count)
        leads.forEach { assertResolved($0) }

        let phoneDual = GlowGuideModel(isPad: false, supportsDualCamera: true, camera: .front)
        let phoneSingle = GlowGuideModel(isPad: false, supportsDualCamera: false, camera: .front)
        let padDual = GlowGuideModel(isPad: true, supportsDualCamera: true, camera: .front)
        let phoneOff = GlowGuideModel(isPad: false, supportsDualCamera: true, camera: .off)

        XCTAssertEqual(phoneDual.title, AppStrings.ios_glow_guide_mobile_title())
        XCTAssertEqual(phoneDual.cta, AppStrings.ios_glow_guide_mobile_cta())
        XCTAssertEqual(phoneDual.pauseLabel, AppStrings.ios_glow_guide_motion_pause_a11y())
        XCTAssertEqual(phoneDual.playLabel, AppStrings.ios_glow_guide_motion_play_a11y())
        XCTAssertEqual(phoneDual.micOnLabel, AppStrings.ios_glow_guide_mic_on_a11y())
        XCTAssertEqual(phoneDual.micMutedLabel, AppStrings.ios_glow_guide_mic_muted_a11y())
        XCTAssertNotEqual(phoneDual.pauseLabel, phoneDual.playLabel)
        XCTAssertNotEqual(phoneDual.micOnLabel, phoneDual.micMutedLabel)

        XCTAssertEqual(phoneDual.tiles[0].caption, AppStrings.ios_glow_guide_tile_open_caption_iphone())
        XCTAssertEqual(padDual.tiles[0].caption, AppStrings.ios_glow_guide_tile_open_caption_ipad())
        XCTAssertNotEqual(phoneDual.tiles[0].caption, padDual.tiles[0].caption)

        XCTAssertEqual(phoneDual.tiles[1].caption, AppStrings.ios_glow_guide_tile_mode_caption_ios())
        XCTAssertEqual(phoneDual.tiles[2].caption, AppStrings.ios_glow_guide_tile_cameraswitch_caption_dual())
        XCTAssertEqual(phoneSingle.tiles[2].caption, AppStrings.ios_glow_guide_tile_cameraswitch_caption_single())
        XCTAssertNotEqual(phoneDual.tiles[2].caption, phoneSingle.tiles[2].caption)

        XCTAssertEqual(phoneDual.tiles[5].caption, AppStrings.ios_glow_guide_tile_finish_caption_iphone())
        XCTAssertEqual(padDual.tiles[5].caption, AppStrings.ios_glow_guide_tile_finish_caption_ipad())
        XCTAssertNotEqual(phoneDual.tiles[5].caption, padDual.tiles[5].caption)

        XCTAssertEqual(phoneOff.tiles[2].title, AppStrings.ios_glow_guide_tile_cameraon_title())
        XCTAssertEqual(phoneOff.tiles[2].caption, AppStrings.ios_glow_guide_tile_cameraon_caption())

        XCTAssertEqual(phoneDual.footerLines, [
            AppStrings.ios_glow_guide_footer_shortcuts_iphone(),
            AppStrings.ios_glow_guide_footer_ios(),
        ])
        XCTAssertEqual(padDual.footerLines, [
            AppStrings.ios_glow_guide_footer_shortcuts_ipad(),
            AppStrings.ios_glow_guide_footer_ios(),
        ])
        XCTAssertEqual(phoneOff.footerLines, [
            AppStrings.ios_glow_guide_footer_shortcuts_iphone(),
            AppStrings.ios_glow_guide_footer_camerasoff(),
            AppStrings.ios_glow_guide_footer_ios(),
        ])

        for isPad in [false, true] {
            for dual in [false, true] {
                for camera in GlowGuideCamera.allCases {
                    let model = GlowGuideModel(isPad: isPad, supportsDualCamera: dual, camera: camera)
                    assertResolved(model.title)
                    assertResolved(model.lead)
                    assertResolved(model.cta)
                    assertResolved(model.pauseLabel)
                    assertResolved(model.playLabel)
                    assertResolved(model.micOnLabel)
                    assertResolved(model.micMutedLabel)
                    for tile in model.tiles {
                        assertResolved(tile.title)
                        assertResolved(tile.caption)
                    }
                    for line in model.footerLines {
                        assertResolved(line)
                    }
                }
            }
        }
    }

    // MARK: - GlowController Return key command and guide acceptance lifecycle

    @MainActor
    func testGlowControllerReturnCommandScopedToActiveGuideAndIdempotent() async throws {
        let root = try self.makeScratch()
        let suiteName = "glow-guide-\(UUID().uuidString)"
        self.addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        var micStatus: AVAudioApplication.recordPermission = .undetermined
        var micRequests = 0
        let (controller, library) = try self.makeController(
            root: root,
            suiteName: suiteName,
            recordPermission: { micStatus }
        ) {
            micRequests += 1
            micStatus = .denied
            return false
        }
        controller.loadViewIfNeeded()

        func returnCommands(_ vc: GlowController) -> [UIKeyCommand] {
            (vc.keyCommands ?? []).filter { $0.input == "\r" }
        }

        XCTAssertFalse(controller.isShowingGuide)
        XCTAssertFalse(controller.canBecomeFirstResponder)
        XCTAssertTrue(returnCommands(controller).isEmpty)

        controller.presentGuide()
        XCTAssertTrue(controller.isShowingGuide)
        XCTAssertTrue(controller.canBecomeFirstResponder)
        XCTAssertFalse(controller.started)
        XCTAssertFalse(library.guideSeen)
        let commands = returnCommands(controller)
        XCTAssertEqual(commands.count, 1)
        XCTAssertFalse(commands[0].wantsPriorityOverSystemBehavior)

        // Accepting once marks guideSeen, clears guide, drops Return command, and fires request once.
        controller.acceptGuide()
        controller.acceptGuide()
        XCTAssertFalse(controller.isShowingGuide)
        XCTAssertFalse(controller.canBecomeFirstResponder)
        XCTAssertTrue(library.guideSeen)
        XCTAssertTrue(returnCommands(controller).isEmpty)

        let deadline = Date().addingTimeInterval(2)
        while (micRequests == 0 || controller.isRequestingPermission) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(micRequests, 1)
    }

    @MainActor
    func testGlowControllerEndBeforeAcceptLeavesGuideUnseenAndBlocksAccept() async throws {
        let root = try self.makeScratch()
        let suiteName = "glow-guide-end-\(UUID().uuidString)"
        self.addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        var micRequests = 0
        let (controller, library) = try self.makeController(
            root: root,
            suiteName: suiteName,
            onMicRequest: {
                micRequests += 1
                return false
            }
        )
        controller.loadViewIfNeeded()
        controller.presentGuide()
        XCTAssertTrue(controller.isShowingGuide)

        controller.end()
        XCTAssertTrue(controller.isFinished)
        XCTAssertFalse(controller.canBecomeFirstResponder)
        XCTAssertTrue((controller.keyCommands ?? []).filter { $0.input == "\r" }.isEmpty)
        XCTAssertFalse(library.guideSeen)

        controller.acceptGuide()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(library.guideSeen)
        XCTAssertEqual(micRequests, 0)
    }
}
