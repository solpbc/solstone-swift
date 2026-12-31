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

    func testTapRecordsToneAndSilenceThroughFragmentWriter() async throws {
        for (rate, channels, hz) in [(48_000, 1, 1_000), (48_000, 2, 1_000), (16_000, 2, 1_000), (16_000, 1, 0)] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate),
                                                    channels: AVAudioChannelCount(channels)))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("audio.m4a")
            let writer = try PhoneAudioFragmentWriter(
                url: url, segmentID: UUID(), sessionID: UUID(), sourceFormat: format,
                clock: SystemObserverClock(), journalEventsDirectory: root.appendingPathComponent("events")
            )
            try await writer.start()
            let tap = ObserverTapWriter()
            tap.setQueue(writer.queue)
            for start in stride(from: 0, to: rate, by: 1_024) {
                tap.write(try Self.signal(format, frames: min(1_024, rate - start), start: start, hz: hz))
            }
            tap.setQueue(nil)
            let chunk = try await writer.stop()
            XCTAssertEqual(writer.queue.admissionSnapshot.frames, Int64(rate))
            XCTAssertEqual(chunk.url, url)
            XCTAssertEqual(chunk.duration, 1, accuracy: 0.001)

            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
            XCTAssertEqual(file.processingFormat.channelCount, 1)
            XCTAssertEqual(file.length, 16_000, accuracy: 16)
            let decoded = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
            try file.read(into: decoded)
            XCTAssertEqual(Double(decoded.frameLength) / 16_000, 1, accuracy: 0.001)
            let samples = UnsafeBufferPointer(start: try XCTUnwrap(decoded.floatChannelData?[0]), count: Int(decoded.frameLength))
            let peak = try XCTUnwrap(samples.map { abs($0) }.max())
            if hz == 0 {
                XCTAssertLessThan(peak, 0.001)
            } else {
                XCTAssertGreaterThan(peak, 0.05)
                let crossings = zip(samples, samples.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }
                XCTAssertEqual(Double(crossings.count), Double(hz), accuracy: 120)
            }
        }
    }

    func testRateChangeFaultsWithoutAddingFramesToTheClip() throws {
        let original = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let changed = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let queue = PhoneAudioPCMQueue(sourceFormat: original, segmentID: UUID(), sessionID: UUID())
        let first = try Self.signal(original, frames: 1_024)
        let other = try Self.signal(changed, frames: 1_024, hz: 400)
        let fault = PhoneAudioWriterFault(segmentID: queue.segmentID, sessionID: queue.sessionID, reason: "audio_conversion_failed")

        XCTAssertEqual(queue.push(buffer: first), .success)
        XCTAssertEqual(queue.admissionSnapshot.frames, 1_024)
        XCTAssertEqual(queue.push(buffer: other), .faulted(fault))
        XCTAssertEqual(queue.push(buffer: first), .faulted(fault))
        XCTAssertEqual(queue.admissionSnapshot.frames, 1_024)
        let drained = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: original, frameCapacity: 3_072))
        XCTAssertEqual(queue.popIntoPCM(drained).frames, 1_024)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: try XCTUnwrap(drained.floatChannelData?[0]), count: 1_024)),
                       Array(UnsafeBufferPointer(start: try XCTUnwrap(first.floatChannelData?[0]), count: 1_024)))
        XCTAssertEqual(queue.popIntoPCM(drained).frames, 0)
    }

    private static func signal(_ format: AVAudioFormat, frames: Int, start: Int = 0, hz: Int = 1_000) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let data = try XCTUnwrap(buffer.floatChannelData)
        let step = 2 * Double.pi * Double(hz) / format.sampleRate
        for frame in 0..<frames {
            let sample = Float(sin(Double(start + frame) * step)) * 0.5
            for channel in 0..<Int(format.channelCount) { data[channel][frame] = sample }
        }
        return buffer
    }

    func testTapMetersOnlyAdmittedAudioSynchronouslyAndResetsForANewQueue() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let queue = PhoneAudioPCMQueue(sourceFormat: format, segmentID: UUID(), sessionID: UUID())
        let tap = ObserverTapWriter()
        let caller = ObjectIdentifier(Thread.current)
        let events = OSAllocatedUnfairLock(initialState: [TimeInterval]())
        tap.onMeter = { _, duration in
            XCTAssertEqual(ObjectIdentifier(Thread.current), caller)
            events.withLock { $0.append(duration) }
        }
        let quarter = try Self.signal(format, frames: 4_000, hz: 0)
        let callback = tap.makeTapBlock()
        let time = AVAudioTime(hostTime: mach_absolute_time())
        tap.setQueue(queue)
        for _ in 0..<3 { callback(quarter, time) }
        queue.closeAdmission()
        XCTAssertEqual(queue.push(buffer: quarter), .closed)
        callback(quarter, time)
        XCTAssertEqual(queue.admissionSnapshot.frames, 12_000)
        XCTAssertTrue(events.withLock { $0.isEmpty })
        queue.openAdmission()
        callback(quarter, time)
        XCTAssertEqual(events.withLock { $0 }, [1])
        for _ in 0..<3 { callback(quarter, time) }
        XCTAssertEqual(events.withLock { $0 }, [1])
        callback(quarter, time)
        XCTAssertEqual(events.withLock { $0 }, [1, 2])

        let next = PhoneAudioPCMQueue(sourceFormat: format, segmentID: UUID(), sessionID: UUID())
        tap.setQueue(next)
        callback(quarter, time)
        tap.setQueue(nil)
        for _ in 0..<4 { callback(quarter, time) }
        XCTAssertEqual(next.admissionSnapshot.frames, 4_000)
        XCTAssertEqual(events.withLock { $0 }, [1, 2])
        tap.setQueue(next)
        for _ in 0..<3 { callback(quarter, time) }
        XCTAssertEqual(events.withLock { $0 }, [1, 2])
        callback(quarter, time)
        XCTAssertEqual(events.withLock { $0 }, [1, 2, 1])
    }

    /// The first recording leaves the shared session's category at `.record`. That says nothing
    /// about who has it on, so every recording that turned the session on turns it off again.
    @MainActor
    func testEveryRecordingReleasesTheSessionItTurnedOn() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ObserverRecorderSession-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = AVAudioEngine()
        let spy = SpyAudioSession(category: .soloAmbient)
        let recorder = LiveObserverRecorder(
            engine: engine,
            captureNode: engine.mainMixerNode,
            session: spy,
            journalEventsDirectory: directory.appendingPathComponent("events", isDirectory: true)
        )
        func start(_ name: String) async throws {
            try await recorder.start(
                url: directory.appendingPathComponent(name, isDirectory: true).appendingPathComponent("audio.m4a"),
                segmentID: UUID(),
                sessionID: UUID(),
                mode: .meeting
            )
        }

        // iOS refuses the first start, which leaves the category behind too.
        spy.refusesActivation = true
        do {
            try await start("refused")
            XCTFail("the refused start must fail")
        } catch {}
        XCTAssertEqual(spy.setActiveCalls, [true])
        _ = try await recorder.stop()
        XCTAssertEqual(spy.setActiveCalls, [true], "a session that never came on isn't released")
        spy.refusesActivation = false

        for name in ["first", "second"] {
            // Playing a clip in between leaves the category at `.record` with the wrong mode.
            try await start(name)
            XCTAssertEqual(spy.category, .record)
            XCTAssertEqual(spy.mode, .measurement, name)
            _ = try await recorder.stop()
            try spy.setCategory(.record, mode: .default, options: [])
        }
        XCTAssertEqual(spy.setActiveCalls, [true, true, false, true, false])

        _ = try await recorder.stop()
        XCTAssertEqual(spy.setActiveCalls, [true, true, false, true, false], "a stop with nothing recording releases nothing")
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
        private(set) var tap: AVAudioNodeTapBlock?
        var changedFormat: AVAudioFormat?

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
            self.isUsable ? (changedFormat ?? super.outputFormat(forBus: bus)) : AVAudioFormat(standardFormatWithSampleRate: 4_000, channels: 1)!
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
        func start(url: URL, segmentID: UUID, sessionID: UUID, mode: ObserverMode) async throws {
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
    func testChangedRateFaultsAfterRestartButRecordsAfterStopAndStart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = AVAudioEngine()
        let input = ChangingInput()
        engine.attach(input)
        let original = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        engine.connect(input, to: engine.mainMixerNode, format: original)
        let recorder = LiveObserverRecorder(
            engine: engine, captureNode: input, session: SpyAudioSession(category: .record),
            journalEventsDirectory: directory.appendingPathComponent("events")
        )
        let faults = OSAllocatedUnfairLock(initialState: [PhoneAudioWriterFault]())
        let meters = OSAllocatedUnfairLock(initialState: [TimeInterval]())
        recorder.onPhoneAudioFault = { fault in faults.withLock { $0.append(fault) } }
        recorder.onMeter = { _, duration in meters.withLock { $0.append(duration) } }
        let segment = UUID()
        let session = UUID()
        let time = AVAudioTime(hostTime: mach_absolute_time())
        _ = try await recorder.start(url: directory.appendingPathComponent("a/audio.m4a"),
                                     segmentID: segment, sessionID: session, mode: .meeting)
        let first = try XCTUnwrap(input.tap)
        let quarter = try Self.signal(original, frames: 12_000)
        for _ in 0..<3 { first(quarter, time) }
        let changed = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        input.changedFormat = changed
        try await recorder.restart()
        let restarted = try XCTUnwrap(input.tap)
        let changedQuarter = try Self.signal(changed, frames: 2_000)
        restarted(changedQuarter, time)
        restarted(quarter, time)
        do {
            _ = try await recorder.stop()
            XCTFail("the changed rate must fault this clip")
        } catch ObserverError.unavailable {}
        let expected = PhoneAudioWriterFault(segmentID: segment, sessionID: session, reason: "audio_conversion_failed")
        XCTAssertEqual(faults.withLock { $0 }, [expected])
        XCTAssertTrue(meters.withLock { $0.isEmpty })
        XCTAssertNil(input.tap)
        XCTAssertFalse(PhoneAudioWriterLease.isHeld(segment))

        let next = UUID()
        let url = directory.appendingPathComponent("b/audio.m4a")
        _ = try await recorder.start(url: url, segmentID: next, sessionID: UUID(), mode: .meeting)
        let fresh = try XCTUnwrap(input.tap)
        for _ in 0..<3 { fresh(changedQuarter, time) }
        XCTAssertTrue(meters.withLock { $0.isEmpty })
        fresh(changedQuarter, time)
        XCTAssertEqual(meters.withLock { $0 }, [1])
        let chunk = try await recorder.stop()
        XCTAssertEqual(chunk?.duration ?? 0, 1, accuracy: 0.001)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 16_000, accuracy: 16)
        XCTAssertEqual(faults.withLock { $0 }, [expected])
        XCTAssertFalse(PhoneAudioWriterLease.isHeld(next))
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
        XCTAssertNil(input.tap)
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
    func testStopDoesNotDeactivateSessionItDidNotActivate() async throws {
        let spy = SpyAudioSession(category: .playAndRecord)
        let recorder = LiveObserverRecorder(
            session: spy,
            journalEventsDirectory: FileManager.default.temporaryDirectory
        )

        let chunk = try await recorder.stop()
        XCTAssertNil(chunk)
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
    private(set) var mode: AVAudioSession.Mode = .default
    private(set) var setActiveCalls: [Bool] = []
    var refusesActivation = false

    init(category: AVAudioSession.Category) {
        self.categoryValue = category
    }

    var category: AVAudioSession.Category {
        self.categoryValue
    }

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options _: AVAudioSession.CategoryOptions
    ) throws {
        self.categoryValue = category
        self.mode = mode
    }

    func setActive(_ active: Bool, options _: AVAudioSession.SetActiveOptions) throws {
        self.setActiveCalls.append(active)
        if active, self.refusesActivation { throw NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue) }
    }
}
