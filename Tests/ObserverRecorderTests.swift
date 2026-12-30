// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import os
import XCTest

nonisolated final class ObserverRecorderTests: XCTestCase {
    func testValidatedTapFormatRejectsZeroSampleRate() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 0, channels: 1, interleaved: false)

        XCTAssertNil(LiveObserverRecorder.validatedTapFormat(format))
    }

    func testValidatedTapFormatRejectsZeroChannels() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 0, interleaved: false)

        XCTAssertNil(LiveObserverRecorder.validatedTapFormat(format))
    }

    func testValidatedTapFormatAcceptsValidFormat() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)

        let validated = LiveObserverRecorder.validatedTapFormat(format)

        XCTAssertNotNil(validated)
        XCTAssertEqual(validated?.sampleRate, 48_000)
        XCTAssertEqual(validated?.channelCount, 1)
    }

    func testTapWriterAccumulatesDurationOffMainActor() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("chunk.m4a")
        let settings = ObserverRecorderTestSupport.aacSettings()
        let writer = ObserverTapWriter()
        // Hand the file to the box in a nested scope so the box holds the only strong ref;
        // finalizeAndReset then releases it and AVAudioFile flushes to disk.
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            _ = writer.swap(to: file, url: url)
        }

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
        buffer.frameLength = 1600

        // Synchronous, no await — compiles ONLY because write is nonisolated.
        writer.write(buffer)
        writer.write(buffer)

        let chunk = writer.finalizeAndReset()
        XCTAssertNotNil(chunk)
        XCTAssertEqual(chunk?.duration ?? 0, 0.2, accuracy: 0.0001) // 2 * 1600/16000
        XCTAssertEqual(chunk?.url, url)

        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        XCTAssertGreaterThan(size, 0)
        let fileSeconds = try ObserverRecorderTestSupport.fileDurationSeconds(url)
        XCTAssertEqual(fileSeconds, 0.2, accuracy: 0.03)
    }

    func testAVAudioFileWriteOf48kBufferInto16kFileStretchesDuration() throws {
        let url = try ObserverRecorderTestSupport.makeTempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var phase = 0.0
        let buffer = ObserverRecorderTestSupport.sineBuffer(
            sampleRate: 48_000,
            channels: 1,
            frames: 48_000,
            hertz: 1_000,
            phase: &phase
        )
        do {
            let file = try AVAudioFile(forWriting: url, settings: ObserverRecorderTestSupport.aacSettings())
            try file.write(from: buffer)
        } catch {
            return XCTFail(
                "unconverted 48 kHz write into 16 kHz file threw (\(error)). Stop and report — do not catch and write the source buffer."
            )
        }
        let seconds = try ObserverRecorderTestSupport.fileDurationSeconds(url)
        XCTAssertEqual(seconds, 3.0, accuracy: 0.45, "platform must still produce the 3× lie so the writer fix is the thing that removes it")
        XCTAssertFalse((0.85...1.15).contains(seconds), "unconverted write already yields ~1 s; this AC cannot certify conversion")
    }

    func testTapWriterResamples48kMonoTo16kFileDurationAndPitch() throws {
        let (writer, url) = try ObserverRecorderTestSupport.openWriter()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var phase = 0.0
        writer.write(
            ObserverRecorderTestSupport.sineBuffer(
                sampleRate: 48_000,
                channels: 1,
                frames: 48_000,
                hertz: 1_000,
                phase: &phase
            )
        )
        let chunk = writer.finalizeAndReset()
        XCTAssertEqual(chunk?.duration ?? 0, 1.0, accuracy: 0.001)
        try ObserverRecorderTestSupport.assertConvertedFile(url, wallClock: 1.0, expectedHz: 1_000)
    }

    func testTapWriterResamplesProductionCadence48kTap() throws {
        let (writer, url) = try ObserverRecorderTestSupport.openWriter()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var phase = 0.0
        for _ in 0..<46 {
            writer.write(
                ObserverRecorderTestSupport.sineBuffer(
                    sampleRate: 48_000,
                    channels: 1,
                    frames: 1_024,
                    hertz: 1_000,
                    phase: &phase
                )
            )
        }
        writer.write(
            ObserverRecorderTestSupport.sineBuffer(
                sampleRate: 48_000,
                channels: 1,
                frames: 896,
                hertz: 1_000,
                phase: &phase
            )
        )
        let chunk = writer.finalizeAndReset()
        XCTAssertEqual(chunk?.duration ?? 0, 1.0, accuracy: 0.001)
        try ObserverRecorderTestSupport.assertConvertedFile(url, wallClock: 1.0, expectedHz: 1_000)
    }

    func testTapWriterDownmixes48kStereoTo16kMono() throws {
        let (writer, url) = try ObserverRecorderTestSupport.openWriter()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var phase = 0.0
        writer.write(
            ObserverRecorderTestSupport.sineBuffer(
                sampleRate: 48_000,
                channels: 2,
                frames: 48_000,
                hertz: 1_000,
                phase: &phase
            )
        )
        let chunk = writer.finalizeAndReset()
        XCTAssertEqual(chunk?.duration ?? 0, 1.0, accuracy: 0.001)
        try ObserverRecorderTestSupport.assertConvertedFile(url, wallClock: 1.0, expectedHz: 1_000)
    }

    func testTapWriterDownmixes16kStereoToMono() throws {
        // Unconverted AVAudioFile.write of 16 kHz stereo into this 16 kHz mono
        // file throws (ExtAudioFileWrite -50), measured 2026-08-17 on the CI
        // sim. A fallback write(source) therefore cannot produce a 1 s file;
        // only a successful downmix can.
        let (writer, out) = try ObserverRecorderTestSupport.openWriter()
        defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
        var writePhase = 0.0
        writer.write(
            ObserverRecorderTestSupport.sineBuffer(
                sampleRate: 16_000,
                channels: 2,
                frames: 16_000,
                hertz: 1_000,
                phase: &writePhase
            )
        )
        let chunk = writer.finalizeAndReset()
        XCTAssertEqual(chunk?.duration ?? 0, 1.0, accuracy: 0.001)
        try ObserverRecorderTestSupport.assertConvertedFile(out, wallClock: 1.0, expectedHz: 1_000)
    }

    func testTapWriterHandlesMidChunkRateChange() throws {
        let (writer, url) = try ObserverRecorderTestSupport.openWriter()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var phase48 = 0.0
        var phase8 = 0.0
        writer.write(
            ObserverRecorderTestSupport.sineBuffer(
                sampleRate: 48_000,
                channels: 1,
                frames: 48_000,
                hertz: 1_000,
                phase: &phase48
            )
        )
        writer.write(
            ObserverRecorderTestSupport.sineBuffer(
                sampleRate: 8_000,
                channels: 1,
                frames: 8_000,
                hertz: 400,
                phase: &phase8
            )
        )
        let chunk = writer.finalizeAndReset()
        XCTAssertEqual(chunk?.duration ?? 0, 2.0, accuracy: 0.001)
        let seconds = try ObserverRecorderTestSupport.fileDurationSeconds(url)
        XCTAssertEqual(seconds, 2.0, accuracy: 0.30)
        let samples = try ObserverRecorderTestSupport.decodedSamples(url)
        let first = ObserverRecorderTestSupport.dominantHertz(samples: Array(samples.prefix(samples.count / 2)), sampleRate: 16_000)
        let second = ObserverRecorderTestSupport.dominantHertz(samples: Array(samples.suffix(samples.count / 2)), sampleRate: 16_000)
        XCTAssertEqual(first, 1_000, accuracy: 120)
        XCTAssertEqual(second, 400, accuracy: 80)
    }

    func testTapWriterSkipsBufferWhenConversionFails() throws {
        let url = try ObserverRecorderTestSupport.makeTempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var phase = 0.0
        let buffer = ObserverRecorderTestSupport.sineBuffer(
            sampleRate: 48_000,
            channels: 1,
            frames: 48_000,
            hertz: 1_000,
            phase: &phase
        )
        do {
            let control = try AVAudioFile(forWriting: url, settings: ObserverRecorderTestSupport.aacSettings())
            try control.write(from: buffer)
        } catch {
            return XCTFail(
                "control unconverted write threw (\(error)). Stop and report — do not certify fail-closed on a format write already rejects."
            )
        }
        let grown = try ObserverRecorderTestSupport.fileDurationSeconds(url)
        XCTAssertGreaterThan(grown, 1.5)

        let (writer, out) = try ObserverRecorderTestSupport.openWriter()
        defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
        writer.convertOverride = { source, _ in
            _ = source
            return nil
        }
        var failPhase = 0.0
        writer.write(
            ObserverRecorderTestSupport.sineBuffer(
                sampleRate: 48_000,
                channels: 1,
                frames: 48_000,
                hertz: 1_000,
                phase: &failPhase
            )
        )
        XCTAssertTrue(writer.hasFaulted)

        // Second write must be dropped due to latched fault
        writer.write(
            ObserverRecorderTestSupport.sineBuffer(
                sampleRate: 48_000,
                channels: 1,
                frames: 48_000,
                hertz: 1_000,
                phase: &failPhase
            )
        )
        XCTAssertTrue(writer.hasFaulted)
        let chunk = writer.finalizeAndReset()
        XCTAssertEqual(chunk?.duration ?? 0, 0, accuracy: 0.0001)
        if let written = try? AVAudioFile(forReading: out) {
            XCTAssertEqual(written.length, 0)
        }
    }

    func testTapWriterThrottlesMeterToOneSecondAndEmitsSynchronouslyOnQueuePath() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let queue = PhoneAudioPCMQueue(sourceFormat: format, segmentID: UUID(), sessionID: UUID())
        let writer = ObserverTapWriter()
        let callerThreadID = ObjectIdentifier(Thread.current)
        let events = OSAllocatedUnfairLock<[(duration: TimeInterval, sameThread: Bool)]>(initialState: [])
        writer.onMeter = { _, duration in
            let sameThread = ObjectIdentifier(Thread.current) == callerThreadID
            events.withLock { $0.append((duration, sameThread)) }
        }
        writer.setQueue(queue)

        let quarterSecond = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000)!
        quarterSecond.frameLength = 4_000

        // 0.25 s, 0.50 s, 0.75 s stay silent under the 1.0 s throttle.
        for _ in 0..<3 {
            writer.write(quarterSecond)
        }
        XCTAssertEqual(events.withLock { $0.count }, 0)

        // 1.00 s emits synchronously on the caller thread.
        writer.write(quarterSecond)
        let afterOneSecond = events.withLock { $0 }
        XCTAssertEqual(afterOneSecond.count, 1)
        XCTAssertEqual(afterOneSecond[0].duration, 1.0, accuracy: 0.001)
        XCTAssertTrue(afterOneSecond[0].sameThread)

        // 1.25 s, 1.50 s, 1.75 s stay silent; 2.00 s emits again.
        for _ in 0..<3 {
            writer.write(quarterSecond)
        }
        XCTAssertEqual(events.withLock { $0.count }, 1)

        writer.write(quarterSecond)
        let afterTwoSeconds = events.withLock { $0 }
        XCTAssertEqual(afterTwoSeconds.count, 2)
        XCTAssertEqual(afterTwoSeconds[1].duration, 2.0, accuracy: 0.001)
        XCTAssertTrue(afterTwoSeconds[1].sameThread)
    }

    func testTapWriterThrottlesMeterToOneSecondAndEmitsSynchronouslyOnFilePath() throws {
        let (writer, url) = try ObserverRecorderTestSupport.openWriter()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let callerThreadID = ObjectIdentifier(Thread.current)
        let events = OSAllocatedUnfairLock<[(duration: TimeInterval, sameThread: Bool)]>(initialState: [])
        writer.onMeter = { _, duration in
            let sameThread = ObjectIdentifier(Thread.current) == callerThreadID
            events.withLock { $0.append((duration, sameThread)) }
        }

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let quarterSecond = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000)!
        quarterSecond.frameLength = 4_000

        for _ in 0..<3 {
            writer.write(quarterSecond)
        }
        XCTAssertEqual(events.withLock { $0.count }, 0)

        writer.write(quarterSecond)
        let afterOneSecond = events.withLock { $0 }
        XCTAssertEqual(afterOneSecond.count, 1)
        XCTAssertEqual(afterOneSecond[0].duration, 1.0, accuracy: 0.001)
        XCTAssertTrue(afterOneSecond[0].sameThread)

        for _ in 0..<3 {
            writer.write(quarterSecond)
        }
        XCTAssertEqual(events.withLock { $0.count }, 1)

        writer.write(quarterSecond)
        let afterTwoSeconds = events.withLock { $0 }
        XCTAssertEqual(afterTwoSeconds.count, 2)
        XCTAssertEqual(afterTwoSeconds[1].duration, 2.0, accuracy: 0.001)
        XCTAssertTrue(afterTwoSeconds[1].sameThread)
        _ = writer.finalizeAndReset()
    }

    @MainActor
    func testEnsureActiveRecordSessionActivatesFromColdCategory() throws {
        let spy = SpyAudioSession(category: .soloAmbient)

        let didActivate = try ObserverAudioActivator.ensureActiveRecordSession(spy)

        XCTAssertTrue(didActivate)
        XCTAssertEqual(spy.setCategoryCalls, [.record])
        XCTAssertEqual(spy.setActiveCalls, [true])
    }

    @MainActor
    func testEnsureActiveRecordSessionReusesActivePlayAndRecordSession() throws {
        let spy = SpyAudioSession(category: .playAndRecord)

        let didActivate = try ObserverAudioActivator.ensureActiveRecordSession(spy)

        XCTAssertFalse(didActivate)
        XCTAssertTrue(spy.setCategoryCalls.isEmpty)
        XCTAssertEqual(spy.setActiveCalls, [true])
    }

    @MainActor
    func testEnsureActiveRecordSessionReusesRecordSession() throws {
        let spy = SpyAudioSession(category: .record)

        let didActivate = try ObserverAudioActivator.ensureActiveRecordSession(spy)

        XCTAssertFalse(didActivate)
        XCTAssertTrue(spy.setCategoryCalls.isEmpty)
        XCTAssertEqual(spy.setActiveCalls, [true])
    }

    // An interruption pauses the engine. A segment rotation inside it hands the segment
    // over and leaves the engine for the end of the interruption to start.
    @MainActor
    func testRotationLeavesAPausedEngineForResume() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ObserverRecorderRotation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = AVAudioEngine()
        let recorder = LiveObserverRecorder(
            engine: engine,
            captureNode: engine.mainMixerNode,
            session: SpyAudioSession(category: .record),
            journalEventsDirectory: directory.appendingPathComponent("events", isDirectory: true)
        )
        let sessionID = UUID()
        func audioURL(_ name: String) -> URL {
            directory.appendingPathComponent(name, isDirectory: true).appendingPathComponent("audio.m4a")
        }

        _ = try await recorder.start(url: audioURL("a"), segmentID: UUID(), sessionID: sessionID, mode: .meeting)
        XCTAssertTrue(engine.isRunning)

        _ = try await recorder.rotate(to: audioURL("b"), segmentID: UUID(), sessionID: sessionID)
        XCTAssertTrue(engine.isRunning, "a running engine keeps running across a rotation")

        await recorder.pause()
        _ = try await recorder.rotate(to: audioURL("c"), segmentID: UUID(), sessionID: sessionID)
        XCTAssertFalse(engine.isRunning, "a rotation must not start a paused engine")

        try await recorder.resume()
        XCTAssertTrue(engine.isRunning)

        await recorder.pause()
        let empty = try await recorder.stop()
        XCTAssertEqual(empty?.duration ?? -1, 0, accuracy: 0.5)
    }

    /// The input can lose its format between segments, for example when an accessory disconnects.
    private final class ChangingInput: AVAudioMixerNode {
        var isUsable = true
        private var tap: AVAudioNodeTapBlock?

        override func installTap(
            onBus bus: AVAudioNodeBus, bufferSize: AVAudioFrameCount, format: AVAudioFormat?, block: @escaping AVAudioNodeTapBlock
        ) {
            self.tap = block
        }

        override func removeTap(onBus bus: AVAudioNodeBus) { self.tap = nil }

        /// Hands the recorder this much sound, without the Mac's sound output.
        func deliver(seconds: Double) throws {
            let tap = try XCTUnwrap(self.tap)
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            for _ in 0..<Int((seconds * 10).rounded()) {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
                buffer.frameLength = 4_800
                let samples = try XCTUnwrap(buffer.floatChannelData?[0])
                for index in 0..<4_800 { samples[index] = sinf(Float(index) * 0.05) * 0.2 }
                tap(buffer, AVAudioTime(hostTime: mach_absolute_time()))
            }
        }

        override func outputFormat(forBus bus: AVAudioNodeBus) -> AVAudioFormat {
            self.isUsable ? super.outputFormat(forBus: bus) : AVAudioFormat(standardFormatWithSampleRate: 4_000, channels: 1)!
        }
    }

    /// The live recorder, with the permission prompt answered.
    private final class PermittedRecorder: ObserverRecording {
        let live: LiveObserverRecorder
        init(_ live: LiveObserverRecorder) { self.live = live }

        var onMeter: (@Sendable (Float, TimeInterval) -> Void)? {
            get { self.live.onMeter }
            set { self.live.onMeter = newValue }
        }
        var onInterruption: (@Sendable (ObserverInterruptionEvent) -> Void)? {
            get { self.live.onInterruption }
            set { self.live.onInterruption = newValue }
        }
        var onEngineFault: (@Sendable (ObserverEngineFault) -> Void)? {
            get { self.live.onEngineFault }
            set { self.live.onEngineFault = newValue }
        }
        var onPhoneAudioFault: (@Sendable (PhoneAudioWriterFault) -> Void)? {
            get { self.live.onPhoneAudioFault }
            set { self.live.onPhoneAudioFault = newValue }
        }
        func requestPermission() async -> Bool { true }
        func start(url: URL, segmentID: UUID, sessionID: UUID, mode: ObserverMode) async throws -> ObserverRecordingStartResult {
            try await self.live.start(url: url, segmentID: segmentID, sessionID: sessionID, mode: mode)
        }
        func rotate(to url: URL, segmentID: UUID, sessionID: UUID) async throws -> ObserverRecordedChunk? {
            try await self.live.rotate(to: url, segmentID: segmentID, sessionID: sessionID)
        }
        func stop() async throws -> ObserverRecordedChunk? { try await self.live.stop() }
        func pause() async { await self.live.pause() }
        func resume() async throws { try await self.live.resume() }
        func restart() async throws { try await self.live.restart() }
    }

    /// Counts how often the microphone is turned on.
    private final class CountingEngine: AVAudioEngine {
        var starts = 0
        override func start() throws {
            self.starts += 1
            try super.start()
        }
    }

    /// The live recorder, manager and segment engine together, with a stand-in input.
    @MainActor
    private struct LiveSession {
        let engine = CountingEngine()
        let input = ChangingInput()
        let store: MobileSegmentStore
        let uploader: MobileSegmentUploader
        let segments: MobileSegmentEngine
        let recorder: PermittedRecorder
        let liveActivity = MockObserverLiveActivity()
        let manager: ObserverManager
        /// Every state the rest of the app was told about.
        let states = States()

        final class States {
            var seen: [ObserverState] = []
        }

        init(in directory: URL, transfer: TransferEngine? = nil) throws {
            self.engine.attach(self.input)
            self.engine.connect(
                self.input, to: self.engine.mainMixerNode,
                format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)
            )
            self.store = MobileSegmentStore(rootURL: directory.appendingPathComponent("MobileSegment", isDirectory: true))
            self.uploader = MobileSegmentUploader(transferEngine: transfer, store: self.store)
            self.segments = MobileSegmentEngine(uploader: self.uploader)
            self.recorder = PermittedRecorder(LiveObserverRecorder(
                engine: self.engine,
                captureNode: self.input,
                session: SpyAudioSession(category: .record),
                journalEventsDirectory: directory.appendingPathComponent("events", isDirectory: true)
            ))
            self.manager = ObserverManager(
                recorder: self.recorder,
                mobileSegmentEngine: self.segments,
                journalEvents: self.uploader.journalEvents,
                liveActivity: self.liveActivity,
                defaults: try XCTUnwrap(UserDefaults(suiteName: directory.lastPathComponent)),
                onSessionStateChanged: { [states] in states.seen.append($0) }
            )
        }

        /// What became of the sound of each finished segment, by segment.
        func finishedSound() throws -> [String: MobileSegmentSourceResolution] {
            let kept = try [MobileSegmentLifecycle.pending, .failed].flatMap { try self.store.list($0) }
            return try Dictionary(uniqueKeysWithValues: kept.compactMap {
                let audio = try self.store.readManifest(in: $0).audio
                return audio.state == .notDeclared ? nil : ($0.lastPathComponent, audio)
            })
        }
    }

    private func sessionDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ObserverRecorderSession-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults().removePersistentDomain(forName: directory.lastPathComponent)
        }
        return directory
    }

    /// The input disappears at a segment change, alone and with the owner stopping or a route change at the same moment.
    @MainActor
    func testLosingTheInputAtASegmentChangeEndsTheSessionOnce() async throws {
        for meanwhile in ["nothing", "stop", "route change", "start", "start while closing"] {
            let session = try LiveSession(in: self.sessionDirectory())
            let (engine, input, store) = (session.engine, session.input, session.store)
            let (segments, recorder, manager) = (session.segments, session.recorder, session.manager)
            let liveActivity = session.liveActivity
            let (held, gate) = AsyncStream<Void>.makeStream()
            if ["stop", "start while closing"].contains(meanwhile) { liveActivity.onEndCall = { for await _ in held { break } } }
            let started = await manager.startSession(mode: .meeting)
            XCTAssertEqual(started, .started, meanwhile)
            try input.deliver(seconds: 1)
            let first = try XCTUnwrap(segments.currentSegmentID)

            input.isUsable = false
            let rolled = Task { await segments.finishCurrentAndMaybeOpenNext(nextSources: [.audio], at: Date()) }
            await Task.yield()
            switch meanwhile {
            case "stop":
                let stopping = Task { await manager.stopSession() }
                for _ in 0..<400 where liveActivity.endCalls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
                liveActivity.onEndCall = nil
                gate.yield()
                _ = await stopping.value
                XCTAssertEqual(segments.state, .idle, "a stop ends once both segments are closed")
            case "route change": recorder.onEngineFault?(.configurationChange)
            case "start":
                let extra = await manager.startSession(mode: .meeting)
                XCTAssertEqual(extra, .alreadyRunning, "sound is on, and only its segment changes")
            case "start while closing":
                // The recorder has stopped, and the engine still holds both segments.
                for _ in 0..<400 where liveActivity.endCalls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertEqual(liveActivity.endCalls.count, 1)
                let early = await manager.startSession(mode: .meeting)
                if case .refused(.error) = early {} else { XCTFail("it started, \(early)") }
                XCTAssertFalse(engine.isRunning)
                liveActivity.onEndCall = nil
                gate.yield()
            default: break
            }
            await rolled.value
            // A route change arrives on its own.
            try await Task.sleep(for: .milliseconds(50))

            XCTAssertFalse(engine.isRunning, "nothing keeps recording, \(meanwhile)")
            XCTAssertFalse(PhoneAudioWriterLease.isHeld(first), meanwhile)
            XCTAssertEqual(segments.state, .idle, meanwhile)
            XCTAssertEqual(try store.list(.active).count, 0, meanwhile)
            let kept = try [MobileSegmentLifecycle.pending, .failed].flatMap { try store.list($0) }
            XCTAssertEqual(kept.map(\.lastPathComponent), [first.uuidString], "one clip, under its own name, \(meanwhile)")
            if let directory = kept.first {
                let audio = try store.readManifest(in: directory).audio
                XCTAssertEqual(audio.state, .finalizedArtifact, meanwhile)
                XCTAssertEqual(audio.durationS ?? 0, 1, accuracy: 0.01, meanwhile)
                XCTAssertTrue(store.fileExists(store.audioURL(in: directory)), meanwhile)
                let outcomes = try FileManager.default.contentsOfDirectory(atPath: store.outcomesDirectory(in: directory).path)
                XCTAssertEqual(outcomes.count, 1, "its sound is accounted for once, \(meanwhile), \(outcomes)")
            }

            input.isUsable = true
            let again = await manager.startSession(mode: .meeting)
            XCTAssertEqual(again, .started, "the next session starts, \(meanwhile)")
            _ = await manager.stopSession()
            XCTAssertFalse(engine.isRunning)
        }
    }

    /// The owner stops, and the segment changes before the recorder has closed.
    @MainActor
    func testASegmentChangeAfterAStopLeavesTheMicrophoneOffAndTheClipInItsSegment() async throws {
        for label in ["five minutes", "five minutes with location on", "location stops", "location starts"] {
            let session = try LiveSession(in: self.sessionDirectory())
            let started = await session.manager.startSession(mode: .meeting)
            XCTAssertEqual(started, .started, label)
            if ["five minutes with location on", "location stops"].contains(label) {
                try await session.segments.startLocation(tier: .balanced, accuracy: .full)
            }
            try session.input.deliver(seconds: 1)
            let recorded = try XCTUnwrap(session.segments.currentSegmentID)
            let starts = session.engine.starts

            let stopping = Task { await session.manager.stopSession() }
            await Task.yield()
            XCTAssertEqual(session.manager.state, .stopping, label)
            XCTAssertEqual(session.segments.currentSegmentID, recorded, "the segment is still open, \(label)")
            switch label {
            case "location stops": await session.segments.stopLocation()
            case "location starts": try await session.segments.startLocation(tier: .balanced, accuracy: .full)
            default: await session.segments.finishCurrentAndMaybeOpenNext(nextSources: session.segments.currentSources, at: Date())
            }
            let stopped = await stopping.value
            XCTAssertEqual(stopped, .stopped, label)
            XCTAssertEqual(session.manager.state, .idle, label)
            XCTAssertEqual(session.liveActivity.endCalls.count, 1, label)
            XCTAssertEqual(session.states.seen.last, .idle, label)
            XCTAssertEqual(session.states.seen.count, 2, "on, then off, and no error between, \(label)")
            XCTAssertEqual(session.engine.starts, starts, "nothing turned the microphone on, \(label)")
            XCTAssertFalse(session.engine.isRunning, label)
            // Where location is still on, its segment goes on without sound, and closes without a failure.
            await session.segments.stopLocation()
            XCTAssertEqual(session.segments.state, .idle, label)
            XCTAssertEqual(try session.store.list(.active).count, 0, label)
            XCTAssertEqual(try session.store.list(.failed).count, 0, label)
            let sound = try session.finishedSound().filter { $0.value.state != .noArtifact }
            XCTAssertEqual(sound.mapValues(\.state), [recorded.uuidString: .finalizedArtifact], label)
            XCTAssertEqual(sound[recorded.uuidString]?.durationS ?? 0, 1, accuracy: 0.01, label)

            let again = await session.manager.startSession(mode: .meeting)
            XCTAssertEqual(again, .started, label)
            _ = await session.manager.stopSession()
        }
    }

    /// Location starts while the recorder is still getting ready, which changes the segment under it.
    @MainActor
    func testASegmentChangeWhileSoundStartsRecordsInTheNewSegment() async throws {
        for label in ["kept on", "stopped too", "fails later"] {
            let stops = label == "stopped too"
            let session = try LiveSession(in: self.sessionDirectory())
            let starting = Task { await session.manager.startSession(mode: .meeting) }
            func isGettingReady() -> Bool {
                session.segments.currentSegmentID.map { PhoneAudioWriterLease.isHeld($0) } ?? false
            }
            for _ in 0..<1000 where !isGettingReady() { await Task.yield() }
            XCTAssertEqual(session.manager.state, .starting, label)
            let first = try XCTUnwrap(session.segments.currentSegmentID)
            let stopping = stops ? Task { await session.manager.stopSession() } : nil
            // Not in a task of its own: it reaches the recorder before the start can go on.
            try await session.segments.startLocation(tier: .balanced, accuracy: .full)
            let started = await starting.value
            let stopped = await stopping?.value

            if stops {
                XCTAssertEqual(started, .refused(.cancelled))
                XCTAssertEqual(stopped, .stopped)
                XCTAssertEqual(session.engine.starts, 0, "the microphone never came on")
                XCTAssertEqual(session.segments.currentSources, [.location])
            } else {
                XCTAssertEqual(started, .started)
                XCTAssertTrue(session.engine.isRunning)
                let second = try XCTUnwrap(session.segments.currentSegmentID)
                XCTAssertNotEqual(second, first)
                XCTAssertEqual(session.segments.currentSources, [.audio, .location])
                try session.input.deliver(seconds: 1)
                if label == "fails later", case .active(let running) = session.manager.state {
                    session.recorder.onPhoneAudioFault?(PhoneAudioWriterFault(
                        segmentID: second, sessionID: running.sessionID, reason: "test"
                    ))
                    for _ in 0..<400 where session.liveActivity.endCalls.isEmpty || session.manager.state == .stopping {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    guard case .error = session.manager.state else { return XCTFail("a fault of the new clip ends the session") }
                } else {
                    let ended = await session.manager.stopSession()
                    XCTAssertEqual(ended, .stopped)
                }
                let sound = try session.finishedSound()
                XCTAssertEqual(sound.mapValues(\.state), [second.uuidString: .finalizedArtifact])
                XCTAssertEqual(sound[second.uuidString]?.durationS ?? 0, 1, accuracy: 0.01)
            }
            XCTAssertFalse(session.engine.isRunning, label)
            await session.segments.stopLocation()
            XCTAssertEqual(session.segments.state, .idle, label)
            XCTAssertEqual(try session.store.list(.active).count, 0, "nothing is left open, \(label)")
            XCTAssertEqual(try session.store.list(.failed).count, 0, "nothing failed, \(label)")
            let again = await session.manager.startSession(mode: .meeting)
            XCTAssertEqual(again, .started, label)
            _ = await session.manager.stopSession()
        }
    }

    /// A session whose first finished segment waits in its hand-over until `open` is called.
    @MainActor
    private func heldSession() async throws -> (session: LiveSession, isHeld: () -> Bool, open: () -> Void) {
        let directory = self.sessionDirectory()
        let transfer = TransferEngine(
            spool: TransferSpool(rootURL: directory.appendingPathComponent("spool", isDirectory: true)),
            transport: TransferTransport(),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline"))
        )
        await transfer.pause()
        try await transfer.initialize()
        let session = try LiveSession(in: directory, transfer: transfer)
        let (held, gate) = AsyncStream<Void>.makeStream()
        var isHeld = false
        session.uploader.onBeforeTransferEnqueue = { _ in
            guard !isHeld else { return }
            isHeld = true
            for await _ in held { break }
        }
        return (session, { isHeld }, { gate.yield() })
    }

    /// Sound is turned on while location runs. The segment changes again before the recorder is asked to start.
    @MainActor
    func testASegmentChangeBeforeTheRecorderIsAskedLetsItStartInTheSegmentOpenByThen() async throws {
        for label in ["location stops", "screen sharing starts", "sound stops too"] {
            let (session, isHeld, open) = try await self.heldSession()
            let segments = session.segments
            try await segments.startLocation(tier: .balanced, accuracy: .full)
            segments.recordLocationFix(LocationFix(
                t: Date(), lat: 37.3349, lon: -122.0090, hAcc: 12, alt: nil, vAcc: nil, speed: nil, course: nil, stationary: false
            ))
            let starting = Task { await session.manager.startSession(mode: .meeting) }
            for _ in 0..<400 where !isHeld() { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(isHeld(), label)
            XCTAssertEqual(session.manager.state, .starting, label)
            let between = try XCTUnwrap(segments.currentSegmentID)
            XCTAssertFalse(PhoneAudioWriterLease.isHeld(between), "the recorder waits for its segment, \(label)")
            switch label {
            case "location stops": await segments.stopLocation()
            // Refused for now. The segment that comes next has it.
            case "screen sharing starts": _ = try? await segments.startScreencast(at: Date())
            default: break
            }
            let stopping = label == "sound stops too" ? Task { await session.manager.stopSession() } : nil
            await Task.yield()
            open()
            let started = await starting.value
            if let stopping {
                let stopped = await stopping.value
                XCTAssertEqual(started, .refused(.cancelled), label)
                XCTAssertEqual(stopped, .stopped, label)
                XCTAssertEqual(session.engine.starts, 0, label)
                XCTAssertEqual(segments.currentSources, [.location], label)
            } else {
                XCTAssertEqual(started, .started, label)
                XCTAssertTrue(session.engine.isRunning, label)
                let first = try XCTUnwrap(segments.currentSegmentID)
                XCTAssertNotEqual(first, between, label)
                XCTAssertEqual(
                    segments.currentSources,
                    label == "location stops" ? [.audio] : [.audio, .location, .screencast], label
                )
                XCTAssertTrue(PhoneAudioWriterLease.isHeld(first), "it writes into the segment that is open, \(label)")
                try session.input.deliver(seconds: 1)
                // The next change moves the recording on, so the engine knows about the sound.
                await segments.finishCurrentAndMaybeOpenNext(
                    nextSources: segments.currentSources, at: Date().addingTimeInterval(300)
                )
                let second = try XCTUnwrap(segments.currentSegmentID)
                XCTAssertNotEqual(second, first, label)
                XCTAssertTrue(PhoneAudioWriterLease.isHeld(second), label)
                XCTAssertFalse(PhoneAudioWriterLease.isHeld(first), label)
                let stopped = await session.manager.stopSession()
                XCTAssertEqual(stopped, .stopped, label)
                try await segments.stopScreencast(at: Date())
            }
            await segments.stopLocation()
            XCTAssertFalse(session.engine.isRunning, label)
            XCTAssertEqual(segments.state, .idle, label)
            XCTAssertEqual(try session.store.list(.active).count, 0, label)
            XCTAssertEqual(try session.store.list(.failed).count, 0, "location doesn't wait for sound that never was, \(label)")
        }
    }

    /// There is no input, so sound can't start: with location already on, and with location starting at the same moment.
    @MainActor
    func testASoundStartThatFailsLeavesNoSegmentMarkedAsFailed() async throws {
        for locationIsOn in [true, false] {
            let session = try LiveSession(in: self.sessionDirectory())
            session.input.isUsable = false
            if locationIsOn { try await session.segments.startLocation(tier: .balanced, accuracy: .full) }
            let starting = Task { await session.manager.startSession(mode: .meeting) }
            if !locationIsOn {
                for _ in 0..<1000 where session.segments.currentSegmentID == nil { await Task.yield() }
                try await session.segments.startLocation(tier: .balanced, accuracy: .full)
            }
            let started = await starting.value
            if case .refused(.error) = started {} else { XCTFail("it started, \(started)") }
            XCTAssertEqual(session.engine.starts, 0)
            XCTAssertEqual(session.segments.currentSources, [.location], "location on before: \(locationIsOn)")
            await session.segments.stopLocation()
            XCTAssertEqual(session.segments.state, .idle)
            XCTAssertEqual(try session.store.list(.active).count, 0)
            XCTAssertEqual(try session.store.list(.failed).count, 0, "location on before: \(locationIsOn)")
            session.input.isUsable = true
            let again = await session.manager.startSession(mode: .meeting)
            XCTAssertEqual(again, .started)
            _ = await session.manager.stopSession()
        }
    }

    /// Off at the moment the segment changes, then on again while the two segments are still being closed.
    @MainActor
    func testSoundTurnedOnAgainAfterAStopThatASegmentChangeJoinedStarts() async throws {
        let (session, isHeld, open) = try await self.heldSession()
        let first = await session.manager.startSession(mode: .meeting)
        XCTAssertEqual(first, .started)
        try session.input.deliver(seconds: 1)
        let stopping = Task { await session.manager.stopSession() }
        await Task.yield()
        let changing = Task { await session.segments.finishCurrentAndMaybeOpenNext(nextSources: [.audio], at: Date()) }
        for _ in 0..<400 where !isHeld() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(isHeld())
        let starting = Task { await session.manager.startSession(mode: .meeting) }
        await Task.yield()
        XCTAssertEqual(session.manager.state, .stopping)
        open()
        await changing.value
        let stopped = await stopping.value
        let started = await starting.value
        XCTAssertEqual(stopped, .stopped)
        XCTAssertEqual(started, .started)
        XCTAssertTrue(session.engine.isRunning)
        _ = await session.manager.stopSession()
        XCTAssertEqual(session.segments.state, .idle)
        XCTAssertEqual(try session.store.list(.failed).count, 0)
    }

    @MainActor
    func testRotationWithoutAUsableInputStopsTheLiveRecorder() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ObserverRecorderInput-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = AVAudioEngine()
        let input = ChangingInput()
        engine.attach(input)
        engine.connect(input, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let recorder = LiveObserverRecorder(
            engine: engine,
            captureNode: input,
            session: SpyAudioSession(category: .record),
            journalEventsDirectory: directory.appendingPathComponent("events", isDirectory: true)
        )
        func audioURL(_ name: String) -> URL {
            directory.appendingPathComponent(name, isDirectory: true).appendingPathComponent("audio.m4a")
        }
        let first = UUID()
        let next = UUID()
        let sessionID = UUID()
        _ = try await recorder.start(url: audioURL("a"), segmentID: first, sessionID: sessionID, mode: .meeting)
        XCTAssertTrue(engine.isRunning)
        XCTAssertTrue(PhoneAudioWriterLease.isHeld(first))
        try input.deliver(seconds: 1)

        input.isUsable = false
        do {
            _ = try await recorder.rotate(to: audioURL("b"), segmentID: next, sessionID: sessionID)
            XCTFail("a rotation without an input must fail")
        } catch let failure as PhoneAudioRotationHandoffFailure {
            XCTAssertEqual(failure.stage, .inputFormat)
            XCTAssertEqual(failure.priorChunk?.duration ?? 0, 1, accuracy: 0.01, "the clip so far is handed over")
        }
        XCTAssertFalse(engine.isRunning, "nothing keeps recording behind the error")
        XCTAssertFalse(PhoneAudioWriterLease.isHeld(first))
        XCTAssertFalse(PhoneAudioWriterLease.isHeld(next))

        input.isUsable = true
        _ = try await recorder.start(url: audioURL("c"), segmentID: UUID(), sessionID: UUID(), mode: .meeting)
        XCTAssertTrue(engine.isRunning, "the next session starts")
        _ = try await recorder.stop()
    }

    /// A restart or a resume that waits for a segment change must not turn the microphone back on after a newer stop or pause.
    @MainActor
    func testAStopOrPauseDuringASegmentChangeBeatsAWaitingRestartOrResume() async throws {
        for restarts in [true, false] {
            for newer in ["stop", "stop that waits first", "pause"] {
                let label = "\(restarts ? "restart" : "resume"), \(newer)"
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ObserverRecorderNewer-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let engine = CountingEngine()
                let input = ChangingInput()
                engine.attach(input)
                engine.connect(input, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
                let recorder = LiveObserverRecorder(
                    engine: engine,
                    captureNode: input,
                    session: SpyAudioSession(category: .record),
                    journalEventsDirectory: directory.appendingPathComponent("events", isDirectory: true)
                )
                func audioURL(_ name: String) -> URL {
                    directory.appendingPathComponent(name, isDirectory: true).appendingPathComponent("audio.m4a")
                }
                let sessionID = UUID()
                _ = try await recorder.start(url: audioURL("a"), segmentID: UUID(), sessionID: sessionID, mode: .meeting)
                try input.deliver(seconds: 1)
                let starts = engine.starts

                var rolled = false
                let roll = Task {
                    let chunk = try await recorder.rotate(to: audioURL("b"), segmentID: UUID(), sessionID: sessionID)
                    rolled = true
                    return chunk
                }
                await Task.yield()
                func wake() -> Task<Bool, Never> {
                    Task {
                        do {
                            if restarts { try await recorder.restart() } else { try await recorder.resume() }
                            return true
                        } catch { return false }
                    }
                }
                func stop() -> Task<Void, Never> { Task { _ = try? await recorder.stop() } }
                let waking: Task<Bool, Never>
                var stopping: Task<Void, Never>?
                switch newer {
                case "stop":
                    waking = wake()
                    await Task.yield()
                    stopping = stop()
                    await Task.yield()
                case "stop that waits first":
                    stopping = stop()
                    await Task.yield()
                    waking = wake()
                    await Task.yield()
                default:
                    waking = wake()
                    await Task.yield()
                    await recorder.pause()
                }
                XCTAssertFalse(rolled, "all of it came during the segment change, \(label)")
                let chunk = try await roll.value
                XCTAssertEqual(chunk?.duration ?? 0, 1, accuracy: 0.01, label)
                let woke = await waking.value
                await stopping?.value
                XCTAssertFalse(engine.isRunning, label)
                XCTAssertEqual(engine.starts, starts, "the microphone never came back on, \(label)")
                if newer == "pause" {
                    XCTAssertFalse(woke, label)
                    try await recorder.resume()
                    XCTAssertTrue(engine.isRunning, "the end of the new interruption resumes it, \(label)")
                    _ = try await recorder.stop()
                    XCTAssertFalse(engine.isRunning, label)
                }
            }
        }
    }

    /// The input is lost at a segment change, and a usable one is there again before the recorder has closed. A
    /// restart or a resume asked for before, during or after that must not turn the microphone back on.
    @MainActor
    func testARestartOrResumeAroundALostInputLeavesTheMicrophoneOff() async throws {
        for restarts in [true, false] {
            for moment in ["before", "during", "after"] {
                let label = "\(restarts ? "restart" : "resume"), \(moment)"
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ObserverRecorderLost-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let engine = AVAudioEngine()
                let input = ChangingInput()
                engine.attach(input)
                engine.connect(input, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
                let recorder = LiveObserverRecorder(
                    engine: engine,
                    captureNode: input,
                    session: SpyAudioSession(category: .record),
                    journalEventsDirectory: directory.appendingPathComponent("events", isDirectory: true)
                )
                func audioURL(_ name: String) -> URL {
                    directory.appendingPathComponent(name, isDirectory: true).appendingPathComponent("audio.m4a")
                }
                let sessionID = UUID()
                _ = try await recorder.start(url: audioURL("a"), segmentID: UUID(), sessionID: sessionID, mode: .meeting)
                try input.deliver(seconds: 1)
                func wake() -> Task<Bool, Never> {
                    Task {
                        do {
                            if restarts { try await recorder.restart() } else { try await recorder.resume() }
                            return true
                        } catch { return false }
                    }
                }

                input.isUsable = false
                let roll = Task { try await recorder.rotate(to: audioURL("b"), segmentID: UUID(), sessionID: sessionID) }
                await Task.yield()
                var waking: Task<Bool, Never>?
                if moment == "before" { waking = wake() }
                for _ in 0..<1000 where engine.isRunning { await Task.yield() }
                XCTAssertFalse(engine.isRunning, "closing has begun, \(label)")
                input.isUsable = true
                if moment == "during" { waking = wake() }
                do {
                    _ = try await roll.value
                    XCTFail("the change must fail, \(label)")
                } catch {}
                let woke = await (waking ?? wake()).value
                XCTAssertFalse(woke, label)
                XCTAssertFalse(engine.isRunning, label)

                _ = try await recorder.start(url: audioURL("c"), segmentID: UUID(), sessionID: UUID(), mode: .meeting)
                XCTAssertTrue(engine.isRunning, "the next session starts, \(label)")
                _ = try await recorder.stop()
            }
        }
    }

    @MainActor
    func testStopDoesNotDeactivateSessionItDidNotActivate() async {
        let spy = SpyAudioSession(category: .playAndRecord)
        let recorder = LiveObserverRecorder(
            session: spy,
            journalEventsDirectory: FileManager.default.temporaryDirectory
        )

        _ = try? await recorder.stop()

        XCTAssertFalse(spy.setActiveCalls.contains(false))
    }

    @MainActor
    func testEngineConfigurationChangeObserverEmitsFault() async {
        let center = NotificationCenter()
        let engine = AVAudioEngine()
        let recorder = LiveObserverRecorder(
            engine: engine,
            session: SpyAudioSession(category: .record),
            notificationCenter: center,
            journalEventsDirectory: FileManager.default.temporaryDirectory
        )
        let faults = OSAllocatedUnfairLock<[ObserverEngineFault]>(initialState: [])
        recorder.onEngineFault = { fault in
            faults.withLock { $0.append(fault) }
        }

        recorder.installEngineFaultObservers()
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        try? await Task.sleep(for: .milliseconds(40))

        let received = faults.withLock { $0 }
        XCTAssertEqual(received.count, 1)
        guard case .configurationChange? = received.first else {
            return XCTFail("Expected configuration-change fault")
        }
    }

    @MainActor
    func testMediaServicesResetObserverEmitsFaultWithoutObjectFilter() async {
        let center = NotificationCenter()
        let engine = AVAudioEngine()
        let recorder = LiveObserverRecorder(
            engine: engine,
            session: SpyAudioSession(category: .record),
            notificationCenter: center,
            journalEventsDirectory: FileManager.default.temporaryDirectory
        )
        let faults = OSAllocatedUnfairLock<[ObserverEngineFault]>(initialState: [])
        recorder.onEngineFault = { fault in
            faults.withLock { $0.append(fault) }
        }

        recorder.installEngineFaultObservers()
        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(40))

        let received = faults.withLock { $0 }
        XCTAssertEqual(received.count, 1)
        guard case .mediaServicesReset? = received.first else {
            return XCTFail("Expected media-services-reset fault")
        }
    }

    func testParseInterruptionNotificationAbsentReason() {
        let userInfo: [AnyHashable: Any] = [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
        ]
        let event = parseObserverInterruption(userInfo: userInfo)
        XCTAssertEqual(event, .began(.absent))
        if case .began(let reason) = event {
            XCTAssertTrue(reason.holdsMicrophone)
        } else {
            XCTFail("expected began")
        }
    }

    func testParseInterruptionNotificationDefaultReason() {
        let userInfo: [AnyHashable: Any] = [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
            AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.default.rawValue
        ]
        let event = parseObserverInterruption(userInfo: userInfo)
        XCTAssertEqual(event, .began(.default))
        if case .began(let reason) = event {
            XCTAssertTrue(reason.holdsMicrophone)
        } else {
            XCTFail("expected began")
        }
    }

    func testParseInterruptionNotificationBuiltInMicMutedReason() {
        let userInfo: [AnyHashable: Any] = [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
            AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.builtInMicMuted.rawValue
        ]
        let event = parseObserverInterruption(userInfo: userInfo)
        XCTAssertEqual(event, .began(.other(raw: AVAudioSession.InterruptionReason.builtInMicMuted.rawValue)))
        if case .began(let reason) = event {
            XCTAssertFalse(reason.holdsMicrophone)
        } else {
            XCTFail("expected began")
        }
    }

    func testParseInterruptionNotificationUnknownRawReason() {
        let userInfo: [AnyHashable: Any] = [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
            AVAudioSessionInterruptionReasonKey: UInt(99)
        ]
        let event = parseObserverInterruption(userInfo: userInfo)
        XCTAssertEqual(event, .began(.other(raw: 99)))
        if case .began(let reason) = event {
            XCTAssertFalse(reason.holdsMicrophone)
        } else {
            XCTFail("expected began")
        }
    }

    func testParseInterruptionNotificationNonUIntReasonBecomesOther() {
        let userInfo: [AnyHashable: Any] = [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
            AVAudioSessionInterruptionReasonKey: "not_a_uint"
        ]
        let event = parseObserverInterruption(userInfo: userInfo)
        XCTAssertEqual(event, .began(.other(raw: UInt.max)))
        if case .began(let reason) = event {
            XCTAssertFalse(reason.holdsMicrophone)
        } else {
            XCTFail("expected began")
        }
    }

    func testParseInterruptionNotificationEndedIgnoresReason() {
        let userInfo: [AnyHashable: Any] = [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.default.rawValue
        ]
        let event = parseObserverInterruption(userInfo: userInfo)
        XCTAssertEqual(event, .ended)
    }

    func testParseInterruptionNotificationMissingTypeIsNil() {
        let emptyUserInfo: [AnyHashable: Any] = [:]
        XCTAssertNil(parseObserverInterruption(userInfo: emptyUserInfo))
        XCTAssertNil(parseObserverInterruption(userInfo: nil))
    }
}

@MainActor
private final class SpyAudioSession: ObserverAudioSession {
    var categoryValue: AVAudioSession.Category
    private(set) var setCategoryCalls: [AVAudioSession.Category] = []
    private(set) var setActiveCalls: [Bool] = []

    init(category: AVAudioSession.Category) {
        self.categoryValue = category
    }

    var category: AVAudioSession.Category {
        self.categoryValue
    }

    func setCategory(
        _ category: AVAudioSession.Category,
        mode _: AVAudioSession.Mode,
        options _: AVAudioSession.CategoryOptions
    ) throws {
        self.setCategoryCalls.append(category)
        self.categoryValue = category
    }

    func setActive(_ active: Bool, options _: AVAudioSession.SetActiveOptions) throws {
        self.setActiveCalls.append(active)
    }
}

private enum ObserverRecorderTestSupport {
    static func aacSettings() -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
    }

    static func makeTempURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("chunk.m4a")
    }

    static func openWriter() throws -> (ObserverTapWriter, URL) {
        let url = try makeTempURL()
        let writer = ObserverTapWriter()
        do {
            let file = try AVAudioFile(forWriting: url, settings: aacSettings())
            _ = writer.swap(to: file, url: url)
        }
        return (writer, url)
    }

    static func sineBuffer(
        sampleRate: Double,
        channels: AVAudioChannelCount,
        frames: AVAudioFrameCount,
        hertz: Double,
        phase: inout Double
    ) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let step = 2.0 * Double.pi * hertz / sampleRate
        for frame in 0..<Int(frames) {
            let sample = Float(sin(phase)) * 0.5
            phase += step
            for channel in 0..<Int(channels) {
                buffer.floatChannelData?[channel][frame] = sample
            }
        }
        return buffer
    }

    static func fileDurationSeconds(_ url: URL) throws -> TimeInterval {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        XCTAssertEqual(rate, 16_000, accuracy: 0.1)
        return Double(file.length) / rate
    }

    static func decodedSamples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let count = Int(buffer.frameLength)
        guard let channel = buffer.floatChannelData?[0], count > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: count))
    }

    static func dominantHertz(samples: [Float], sampleRate: Double) -> Double {
        var crossings = 0
        for index in 1..<samples.count {
            if samples[index - 1] <= 0, samples[index] > 0 {
                crossings += 1
            }
        }
        let seconds = Double(samples.count) / sampleRate
        guard seconds > 0 else { return 0 }
        return Double(crossings) / seconds
    }

    static func assertConvertedFile(_ url: URL, wallClock: TimeInterval, expectedHz: Double) throws {
        let seconds = try fileDurationSeconds(url)
        XCTAssertEqual(seconds, wallClock, accuracy: wallClock * 0.15)
        XCTAssertFalse(
            (wallClock * 2.55...wallClock * 3.45).contains(seconds),
            "file duration \(seconds) is the 3× lie, not a resample"
        )
        let samples = try decodedSamples(url)
        let peak = samples.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.05, "decoded file is silence")
        let hz = dominantHertz(samples: samples, sampleRate: 16_000)
        XCTAssertEqual(hz, expectedHz, accuracy: 120)
        XCTAssertFalse((250...450).contains(hz), "peak \(hz) Hz is the truncate signature (~333 Hz), not resampled 1 kHz")
    }
}
