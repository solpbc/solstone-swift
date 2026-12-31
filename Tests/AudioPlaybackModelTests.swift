// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import XCTest

nonisolated final class AudioPlaybackModelTests: XCTestCase {
    @MainActor
    func testInitialIdleMirrorsPlayer() {
        let player = MockAudioPlayer(currentTime: 2, duration: 10)
        let model = AudioPlaybackModel(
            player: player,
            session: MockObserverAudioSession(category: .soloAmbient),
            ticks: { AsyncStream { $0.finish() } }
        )

        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.elapsed, 2)
        XCTAssertEqual(model.duration, 10)
        XCTAssertEqual(model.progressFraction, 0.2, accuracy: 0.0001)
    }

    @MainActor
    func testPlaySetsPlaybackSessionAndTickAdvancesElapsed() async throws {
        let player = MockAudioPlayer(currentTime: 0, duration: 10)
        let session = MockObserverAudioSession(category: .soloAmbient)
        let ticks = ManualTicks()
        let model = AudioPlaybackModel(player: player, session: session, ticks: { ticks.stream })

        try model.play()

        XCTAssertTrue(model.isPlaying)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.playCalls, 1)
        XCTAssertEqual(session.categoryCalls, [.playback])
        XCTAssertEqual(session.activeCalls, [ActiveCall(active: true, options: [])])

        await Task.yield()
        player.currentTime = 2
        await ticks.yieldAndWait(until: { model.elapsed == 2 })

        XCTAssertEqual(model.elapsed, 2)
        XCTAssertEqual(model.progressFraction, 0.2, accuracy: 0.0001)
    }

    @MainActor
    func testSeekClampsAndUpdatesCurrentTime() {
        let player = MockAudioPlayer(currentTime: 0, duration: 10)
        let model = AudioPlaybackModel(
            player: player,
            session: MockObserverAudioSession(category: .soloAmbient),
            ticks: { AsyncStream { $0.finish() } }
        )

        model.seek(to: 12)
        XCTAssertEqual(player.seekCalls, [10])
        XCTAssertEqual(model.elapsed, 10)
        XCTAssertEqual(model.progressFraction, 1)

        model.seek(to: -3)
        XCTAssertEqual(player.seekCalls, [10, 0])
        XCTAssertEqual(model.elapsed, 0)
        XCTAssertEqual(model.progressFraction, 0)

        model.progressFraction = 0.5
        XCTAssertEqual(player.seekCalls, [10, 0, 5])
        XCTAssertEqual(model.elapsed, 5)
    }

    @MainActor
    func testPauseDeactivatesAndRestoresSavedCategory() throws {
        let player = MockAudioPlayer(currentTime: 0, duration: 10)
        let session = MockObserverAudioSession(category: .soloAmbient)
        let model = AudioPlaybackModel(
            player: player,
            session: session,
            ticks: { AsyncStream { $0.finish() } }
        )

        try model.play()
        model.pause()

        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.pauseCalls, 1)
        XCTAssertEqual(session.activeCalls, [
            ActiveCall(active: true, options: []),
            ActiveCall(active: false, options: .notifyOthersOnDeactivation),
        ])
        XCTAssertEqual(session.categoryCalls, [.playback, .soloAmbient])
        XCTAssertEqual(session.category, .soloAmbient)
    }

    @MainActor
    func testStopForDisappearDeactivatesAndRestoresSavedCategory() throws {
        let player = MockAudioPlayer(currentTime: 0, duration: 10)
        let session = MockObserverAudioSession(category: .soloAmbient)
        let model = AudioPlaybackModel(
            player: player,
            session: session,
            ticks: { AsyncStream { $0.finish() } }
        )

        try model.play()
        model.stopForDisappear()

        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(session.activeCalls, [
            ActiveCall(active: true, options: []),
            ActiveCall(active: false, options: .notifyOthersOnDeactivation),
        ])
        XCTAssertEqual(session.categoryCalls, [.playback, .soloAmbient])
    }

    @MainActor
    func testFinishRestoresSessionAndLeavesModelNotPlaying() async throws {
        let player = MockAudioPlayer(currentTime: 0, duration: 5)
        let session = MockObserverAudioSession(category: .soloAmbient)
        let ticks = ManualTicks()
        let model = AudioPlaybackModel(player: player, session: session, ticks: { ticks.stream })

        try model.play()
        await Task.yield()
        player.currentTime = 5
        await ticks.yieldAndWait(until: { !model.isPlaying })

        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.pauseCalls, 1)
        XCTAssertEqual(model.elapsed, 5)
        XCTAssertEqual(session.activeCalls, [
            ActiveCall(active: true, options: []),
            ActiveCall(active: false, options: .notifyOthersOnDeactivation),
        ])
        XCTAssertEqual(session.categoryCalls, [.playback, .soloAmbient])
    }

    @MainActor
    func testPlayAfterFinishSeeksToZeroBeforePlaying() throws {
        let player = MockAudioPlayer(currentTime: 10, duration: 10)
        let model = AudioPlaybackModel(
            player: player,
            session: MockObserverAudioSession(category: .soloAmbient),
            ticks: { AsyncStream { $0.finish() } }
        )

        try model.play()

        XCTAssertEqual(player.seekCalls.first, 0)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(player.playCalls, 1)
    }

    @MainActor
    func testRepeatedPlayDoesNotDuplicateSessionSetup() throws {
        let player = MockAudioPlayer(currentTime: 0, duration: 10)
        let session = MockObserverAudioSession(category: .soloAmbient)
        let model = AudioPlaybackModel(
            player: player,
            session: session,
            ticks: { AsyncStream { $0.finish() } }
        )

        try model.play()
        try model.play()

        XCTAssertEqual(player.playCalls, 1)
        XCTAssertEqual(session.categoryCalls, [.playback])
        XCTAssertEqual(session.activeCalls, [ActiveCall(active: true, options: [])])
    }

    @MainActor
    func testPlayFailureRestoresSessionAndLeavesNotPlaying() {
        let player = MockAudioPlayer(currentTime: 0, duration: 10)
        player.playError = AudioPlaybackError.playbackFailed
        let session = MockObserverAudioSession(category: .soloAmbient)
        let model = AudioPlaybackModel(
            player: player,
            session: session,
            ticks: { AsyncStream { $0.finish() } }
        )

        XCTAssertThrowsError(try model.play())

        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.pauseCalls, 1)
        XCTAssertEqual(session.activeCalls, [
            ActiveCall(active: true, options: []),
            ActiveCall(active: false, options: .notifyOthersOnDeactivation),
        ])
        XCTAssertEqual(session.categoryCalls, [.playback, .soloAmbient])
    }

    // Leaving the page of a clip that was playing turned off the session of the recording that had
    // started meanwhile, and everything said after that was lost.
    @MainActor
    func testAClipNeverTurnsOffTheSessionARecordingTook() throws {
        let ways: [(String, (AudioPlaybackModel, MockAudioPlayer) -> Void)] = [
            ("paused", { model, _ in model.pause() }),
            ("page closed", { model, _ in model.stopForDisappear() }),
            ("reached its end", { model, player in
                player.currentTime = 10
                model.refreshFromPlayer()
            }),
        ]
        for (way, end) in ways {
            let player = MockAudioPlayer(currentTime: 0, duration: 10)
            let session = MockObserverAudioSession(category: .soloAmbient)
            let model = AudioPlaybackModel(player: player, session: session, ticks: { AsyncStream { $0.finish() } })
            try model.play()

            try ObserverAudioActivator.activate(session)
            XCTAssertFalse(model.isPlaying, way)
            XCTAssertFalse(player.isPlaying, way)
            let calls = session.activeCalls
            // Music must not be told to come back just as the microphone is taken.
            XCTAssertEqual(calls, [true, false, true].map { ActiveCall(active: $0, options: []) }, way)

            end(model, player)
            XCTAssertEqual(session.activeCalls, calls, way)
            XCTAssertEqual(session.category, .record, way)
        }
    }

    // On iPad two windows can each have a clip open.
    @MainActor
    func testOnlyOneClipPlaysSoNoneIsLeftHoldingTheSession() throws {
        let session = MockObserverAudioSession(category: .soloAmbient)
        let models = (0..<2).map { _ in
            AudioPlaybackModel(player: MockAudioPlayer(currentTime: 0, duration: 10), session: session, ticks: { AsyncStream { $0.finish() } })
        }
        try models[0].play()
        try models[1].play()
        XCTAssertEqual(models.map(\.isPlaying), [false, true])

        try ObserverAudioActivator.activate(session)
        XCTAssertEqual(models.map(\.isPlaying), [false, false])
        let calls = session.activeCalls
        models.forEach { $0.stopForDisappear() }
        XCTAssertEqual(session.activeCalls, calls)
        XCTAssertEqual(session.category, .record)
    }

    @MainActor
    func testAClipGivesWayToAGlowOnlyOnceItListens() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioPlaybackGlow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for startsTyping in [true, false] {
            let player = MockAudioPlayer(currentTime: 0, duration: 10)
            let session = MockObserverAudioSession(category: .soloAmbient)
            let model = AudioPlaybackModel(player: player, session: session, ticks: { AsyncStream { $0.finish() } })
            try model.play()

            let glow = GlowCapture(
                rear: AVCaptureVideoPreviewLayer(), front: AVCaptureVideoPreviewLayer(), microphone: nil, draftRoot: root,
                level: { _ in }, available: { _, _, _ in }, audible: {}, unavailable: { _ in }, failure: { _ in }
            )
            glow.start(front: true, split: false, muted: true, typing: startsTyping)
            if startsTyping {
                XCTAssertTrue(model.isPlaying, "a typed glow takes no microphone")
                glow.edit("", typing: false)
            }
            XCTAssertFalse(model.isPlaying)
            XCTAssertFalse(player.isPlaying)
            let calls = session.activeCalls
            XCTAssertEqual(calls, [true, false].map { ActiveCall(active: $0, options: []) })

            model.stopForDisappear()
            XCTAssertEqual(session.activeCalls, calls)
            _ = try await glow.finish()
        }
    }
}

@MainActor
private final class MockAudioPlayer: AudioPlaying {
    var isPlaying: Bool
    var currentTime: TimeInterval
    var duration: TimeInterval
    var playCalls = 0
    var pauseCalls = 0
    var seekCalls: [TimeInterval] = []
    var playError: Error?

    init(currentTime: TimeInterval, duration: TimeInterval, isPlaying: Bool = false) {
        self.currentTime = currentTime
        self.duration = duration
        self.isPlaying = isPlaying
    }

    func play() throws {
        if let playError {
            throw playError
        }
        self.playCalls += 1
        self.isPlaying = true
    }

    func pause() {
        self.pauseCalls += 1
        self.isPlaying = false
    }

    func seek(to time: TimeInterval) {
        self.seekCalls.append(time)
        self.currentTime = time
    }
}

private struct ActiveCall: Equatable {
    let active: Bool
    let options: AVAudioSession.SetActiveOptions
}

@MainActor
private final class MockObserverAudioSession: ObserverAudioSession {
    var category: AVAudioSession.Category
    private(set) var categoryCalls: [AVAudioSession.Category] = []
    private(set) var activeCalls: [ActiveCall] = []

    init(category: AVAudioSession.Category) {
        self.category = category
    }

    func setCategory(
        _ category: AVAudioSession.Category,
        mode _: AVAudioSession.Mode,
        options _: AVAudioSession.CategoryOptions
    ) throws {
        self.categoryCalls.append(category)
        self.category = category
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        self.activeCalls.append(ActiveCall(active: active, options: options))
    }
}

@MainActor
private final class ManualTicks: @unchecked Sendable {
    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        var captured: AsyncStream<Void>.Continuation?
        self.stream = AsyncStream { continuation in
            captured = continuation
        }
        self.continuation = captured!
    }

    /// The model hears a tick on a task of its own, and a busy machine can take a while to run that.
    func yieldAndWait(until condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                return XCTFail("The model did nothing with a tick for 10 seconds", file: file, line: line)
            }
            self.continuation.yield(())
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}
