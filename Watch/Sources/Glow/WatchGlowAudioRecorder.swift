// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import Foundation
import Observation
import os

private let watchGlowAudioLog = Logger(subsystem: "app.solstone.swift", category: "watch-glow-audio")

nonisolated enum WatchGlowAudioState: Equatable, Sendable {
    case idle
    case listening
    case pausedForTap
    case denied
    case unavailable
    case lost
}

nonisolated struct WatchGlowAudioLevel: Equatable, Sendable {
    /// How far the voice stands above the room, from 0 to 1.
    let level: Double
    let onset: Bool
}

/// Turns microphone loudness into the level the drawing moves to.
///
/// Glow records in measurement mode, which has no automatic gain, so a voice at arm's length is a
/// small number: often under 0.02 of full scale. Loudness is judged in decibels above the room,
/// so an ordinary voice moves the drawing and a steady hum doesn't.
nonisolated struct WatchGlowVoiceMeter: Sendable {
    private static let floorRange = -62.0 ... -40.0
    private static let margin = 5.0
    private static let span = 18.0
    private static let floorRisePerSecond = 1.0

    private var floor: Double?
    private var smoothed = 0.0

    mutating func ingest(rms: Float, seconds: Double) -> WatchGlowAudioLevel {
        let decibels = 20 * log10(max(Double(rms), 1e-6))
        var floor = self.floor ?? decibels
        floor = decibels < floor
            ? floor + (decibels - floor) * 0.35
            : floor + Self.floorRisePerSecond * min(1, max(0, seconds))
        floor = min(Self.floorRange.upperBound, max(Self.floorRange.lowerBound, floor))
        self.floor = floor
        let level = min(1, max(0, (decibels - floor - Self.margin) / Self.span))
        let onset = level > 0.3 && level - self.smoothed > 0.18
        self.smoothed = self.smoothed * 0.72 + level * 0.28
        return WatchGlowAudioLevel(level: level, onset: onset)
    }
}

@MainActor
protocol WatchGlowPCMInputEngine: AnyObject {
    func start(onBuffer: @escaping @Sendable (_ pcm16kMono: Data, _ rms: Float) -> Void) throws
    func stop()
}

/// Live `AVAudioEngine` 16 kHz mono Int16 PCM capture engine with peak-preserving RMS metering.
@MainActor
final class LiveWatchGlowAVAudioEngine: WatchGlowPCMInputEngine {
    private var engine: AVAudioEngine?

    /// Forms both `AVAudioNodeTapBlock` and its nested `AVAudioConverterInputBlock` in a
    /// `nonisolated` context. Both Objective-C blocks are `NS_SWIFT_NONSENDABLE` and run on
    /// CoreAudio's realtime audio render thread; forming them inside `@MainActor` `start`
    /// inserts runtime MainActor executor checks that trap on the first audio buffer.
    nonisolated static func makeTapBlock(
        hardwareFormat: AVAudioFormat,
        onBuffer: @escaping @Sendable (_ pcm16kMono: Data, _ rms: Float) -> Void
    ) throws -> AVAudioNodeTapBlock {
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(GlowWAVCodec.sampleRate),
            channels: AVAudioChannelCount(GlowWAVCodec.channelCount),
            interleaved: true
        ), let converter = AVAudioConverter(from: hardwareFormat, to: targetFormat) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }

        let ratio = Double(GlowWAVCodec.sampleRate) / hardwareFormat.sampleRate
        return { buffer, _ in
            guard buffer.frameLength > 0 else { return }
            let capacity = max(1, AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64)
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
            var supplied = false
            var conversionError: NSError?
            let status = converter.convert(to: converted, error: &conversionError) { _, outStatus in
                if !supplied {
                    supplied = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                outStatus.pointee = .noDataNow
                return nil
            }
            guard status != .error, conversionError == nil, converted.frameLength > 0,
                  let channelData = converted.int16ChannelData
            else { return }
            let sampleCount = Int(converted.frameLength)
            let ptr = channelData[0]
            var sumSquares: Double = 0
            for index in 0..<sampleCount {
                let normalized = Double(ptr[index]) / 32768.0
                sumSquares += normalized * normalized
            }
            let rms = Float(sqrt(sumSquares / Double(sampleCount)))
            let pcm = Data(bytes: ptr, count: sampleCount * GlowWAVCodec.bytesPerSample)
            onBuffer(pcm, rms)
        }
    }

    func start(onBuffer: @escaping @Sendable (_ pcm16kMono: Data, _ rms: Float) -> Void) throws {
        self.stop()
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hardwareFormat = inputNode.outputFormat(forBus: 0)
        let tapBlock = try Self.makeTapBlock(hardwareFormat: hardwareFormat, onBuffer: onBuffer)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hardwareFormat, block: tapBlock)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
    }

    func stop() {
        guard let engine = self.engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }
}

/// Crash-durable streaming Watch Glow voice recorder.
///
/// Appends 16 kHz mono PCM_S16LE directly to disk, slices at <= 60 s (`960_000` samples), rolls
/// long glows at 5-minute (`297_000 ms` rollover reserve) or local-midnight boundaries, resets
/// `glw1samp` across tap mode, discards `< 1_000 ms` voice-to-tap stretches, drops `< 3_000 ms`
/// no-tap accidental glows, and recovers abandoned `.pcm` files cleanly on launch.
@MainActor
@Observable
final class WatchGlowAudioRecorder {
    static let rolloverCeilingMs = 297_000
    static let maxWindowMs = 300_000
    static let minVoiceToTapStretchSamples = 16_000 // 1,000 ms at 16 kHz
    static let minVoiceOnlyGlowMs = 3_000
    static let minVoiceOnlyGlowSamples = 48_000 // 3,000 ms at 16 kHz
    private static let meterIntervalSeconds = 1.0 / 25.0 // 25 Hz

    private nonisolated struct ActiveStretchMeta: Codable, Sendable {
        let v: Int
        let sessionID: String
        let windowIndex: Int
        let openedAt: String
        let clipAtMs: Int
        let sampleOffset: Int
    }

    private(set) var state: WatchGlowAudioState = .idle
    private(set) var currentWindowIndex = 0
    private(set) var currentWindowOpenedAt: String?

    @ObservationIgnored var onLevel: (@MainActor (WatchGlowAudioLevel) -> Void)?
    @ObservationIgnored var onStorageError: (@MainActor (any Error) -> Void)?
    @ObservationIgnored var onStateChanged: (@MainActor (WatchGlowAudioState) -> Void)?
    /// Called right before a 5-minute or local-midnight rollover emits a non-final seal, returning
    /// the note IDs already queued for the closing window so the seal lists them accurately.
    @ObservationIgnored var consumeWindowNoteIDs: (@MainActor (_ closingWindowIndex: Int) -> [String])?

    @ObservationIgnored private let activeRootURL: URL
    @ObservationIgnored private let outbox: WatchGlowOutbox
    @ObservationIgnored private let audioSession: any WatchAudioSessionControlling
    @ObservationIgnored private let pcmEngine: any WatchGlowPCMInputEngine
    @ObservationIgnored private let permissionStatus: @MainActor () -> WatchMicrophonePermission
    @ObservationIgnored private let requestPermissionBlock: @MainActor () async -> WatchMicrophonePermission
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private let monotonicSeconds: @Sendable () -> Double
    @ObservationIgnored private let notificationCenter: NotificationCenter

    @ObservationIgnored private var sessionID: String?
    @ObservationIgnored private var timeZone: TimeZone = .current
    @ObservationIgnored private var windowOpenedDate: Date?
    @ObservationIgnored private var windowStartMonotonic: Double = 0
    @ObservationIgnored private var lastClipEndMs = 0
    @ObservationIgnored private var emittedWindowClipIDs: [String] = []
    @ObservationIgnored private var totalWindowVoiceSamples = 0
    @ObservationIgnored private var windowHadAnyVoice = false

    @ObservationIgnored private var stretchIndex = 0
    @ObservationIgnored private var stretchSampleOffset = 0
    @ObservationIgnored private var currentStretchSamples = 0
    @ObservationIgnored private var activeChunkPCMURL: URL?
    @ObservationIgnored private var activeChunkMetaURL: URL?
    @ObservationIgnored private var activeChunkHandle: FileHandle?
    @ObservationIgnored private var activeChunkSamples = 0
    @ObservationIgnored private var activeChunkAtMs = 0
    @ObservationIgnored private var activeChunkSampleOffset = 0
    @ObservationIgnored private var activeStretchEmittedClipIDs: [String] = []

    @ObservationIgnored private var audioSessionActive = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastMeterEmitMonotonic: Double = 0
    @ObservationIgnored private var peakRMSInMeterWindow: Float = 0
    @ObservationIgnored private var meter = WatchGlowVoiceMeter()

    init(
        activeRootURL: URL = URL.applicationSupportDirectory.appendingPathComponent("WatchGlowAudioActive", isDirectory: true),
        outbox: WatchGlowOutbox,
        audioSession: any WatchAudioSessionControlling = LiveWatchAudioSessionController(),
        pcmEngine: any WatchGlowPCMInputEngine = LiveWatchGlowAVAudioEngine(),
        permissionStatus: @escaping @MainActor () -> WatchMicrophonePermission = LiveWatchAudioRecorder.liveMicrophonePermission,
        requestPermission: @escaping @MainActor () async -> WatchMicrophonePermission = {
            switch LiveWatchAudioRecorder.liveMicrophonePermission() {
            case .granted: return .granted
            case .denied: return .denied
            case .notDetermined:
                return await withCheckedContinuation { continuation in
                    AVAudioApplication.requestRecordPermission { granted in
                        continuation.resume(returning: granted ? .granted : .denied)
                    }
                }
            }
        },
        clock: any ObserverClock = SystemObserverClock(),
        monotonicSeconds: @escaping @Sendable () -> Double = WatchCaptureMonotonicClock.seconds,
        notificationCenter: NotificationCenter = .default
    ) {
        self.activeRootURL = activeRootURL
        self.outbox = outbox
        self.audioSession = audioSession
        self.pcmEngine = pcmEngine
        self.permissionStatus = permissionStatus
        self.requestPermissionBlock = requestPermission
        self.clock = clock
        self.monotonicSeconds = monotonicSeconds
        self.notificationCenter = notificationCenter
    }

    func openSession(sessionID: String, openedAt: Date? = nil, timeZone: TimeZone = .current) {
        self.resetSessionState()
        let start = openedAt ?? self.clock.now()
        self.sessionID = sessionID.lowercased()
        self.timeZone = timeZone
        self.currentWindowIndex = 0
        self.windowOpenedDate = start
        self.currentWindowOpenedAt = WatchGlowRelayValidator.timestampString(from: start, zone: timeZone)
        self.windowStartMonotonic = self.monotonicSeconds()
        self.state = .idle
    }

    func currentWindowElapsedMs() -> Int {
        guard self.sessionID != nil else { return 0 }
        let elapsed = max(0, Int(((self.monotonicSeconds() - self.windowStartMonotonic) * 1000).rounded(.down)))
        return min(Self.maxWindowMs, elapsed)
    }

    /// Checks whether the active window has reached the 5-minute rollover reserve or crossed local
    /// midnight (or `force == true`, e.g. at the 256-note ceiling). Safe to call before attaching a
    /// tapped note as well as during streaming voice.
    @discardableResult
    func rollWindowIfNeeded(at now: Date? = nil, force: Bool = false) -> Bool {
        guard self.sessionID != nil, let windowOpenedDate else { return false }
        let currentDate = now ?? self.clock.now()
        let elapsedMs = Int(((self.monotonicSeconds() - self.windowStartMonotonic) * 1000).rounded(.down))
        let crossedMidnight = Self.dayKey(for: currentDate, timeZone: self.timeZone)
            != Self.dayKey(for: windowOpenedDate, timeZone: self.timeZone)
        guard force || elapsedMs >= Self.rolloverCeilingMs || crossedMidnight else { return false }
        self.performWindowRollover(at: currentDate)
        return true
    }

    var currentPermissionStatus: WatchMicrophonePermission {
        self.permissionStatus()
    }

    /// Opens the Watch microphone for voice capture in the active Glow session.
    @discardableResult
    func startVoice() async -> WatchGlowAudioState {
        guard let startedSessionID = self.sessionID else {
            self.state = .unavailable
            return .unavailable
        }
        var permission = self.permissionStatus()
        if permission == .notDetermined {
            permission = await self.requestPermissionBlock()
            guard self.sessionID == startedSessionID else {
                // Stale return after close or a newer Glow session opened: never clobber live state.
                return .idle
            }
            guard !Task.isCancelled else {
                self.state = .idle
                return .idle
            }
        }
        guard permission == .granted else {
            self.state = .denied
            return .denied
        }
        guard self.audioSession.hasSuitableInput else {
            self.state = .unavailable
            return .unavailable
        }
        do {
            try self.audioSession.setCategory(.record, mode: .measurement, options: [])
            try self.audioSession.setActive(true, options: [])
            self.audioSessionActive = true
        } catch {
            self.state = .unavailable
            watchGlowAudioLog.error("watch glow audio session activation failed: \(String(describing: error), privacy: .public)")
            return .unavailable
        }

        // Fresh voice stretch always resets glw1samp to 0.
        self.stretchSampleOffset = 0
        self.currentStretchSamples = 0
        self.activeStretchEmittedClipIDs = []
        self.lastMeterEmitMonotonic = 0
        self.peakRMSInMeterWindow = 0
        self.meter = WatchGlowVoiceMeter()
        self.installInterruptionObservers()

        do {
            try self.pcmEngine.start { [weak self] pcm, rms in
                Task { @MainActor [weak self] in
                    self?.ingestPCMBuffer(pcm, rms: rms)
                }
            }
            self.state = .listening
            return .listening
        } catch {
            self.removeInterruptionObservers()
            self.deactivateAudioSession()
            self.state = .unavailable
            watchGlowAudioLog.error("watch glow audio engine start failed: \(String(describing: error), privacy: .public)")
            return .unavailable
        }
    }

    /// Stops the Watch microphone immediately when flipping to tap mode. Discards continuous voice
    /// stretches shorter than 1,000 ms (`16_000` samples) and resets `glw1samp` for the next voice turn.
    func pauseForTapMode() {
        self.pcmEngine.stop()
        self.removeInterruptionObservers()
        self.deactivateAudioSession()

        if self.currentStretchSamples < Self.minVoiceToTapStretchSamples {
            self.discardCurrentStretch()
        } else {
            self.flushActiveChunkToOutbox()
        }
        self.stretchSampleOffset = 0
        self.currentStretchSamples = 0
        self.activeStretchEmittedClipIDs = []
        self.state = .pausedForTap
    }

    /// Closes the Glow session, applying accidental-drop bounds and emitting the final window seal.
    /// Returns the emitted final seal, or `nil` if the glow was dropped as accidental/empty.
    @discardableResult
    func closeSession(expectedNoteIDs: [String], now: Date? = nil) -> WatchGlowSessionSeal? {
        self.pcmEngine.stop()
        self.removeInterruptionObservers()
        self.deactivateAudioSession()

        guard let sessionID = self.sessionID, let openedAt = self.currentWindowOpenedAt else {
            self.state = .idle
            return nil
        }

        let closeDate = now ?? self.clock.now()
        let rawDurationMs = max(0, Int(((self.monotonicSeconds() - self.windowStartMonotonic) * 1000).rounded(.down)))
        let totalSamples = self.totalWindowVoiceSamples + self.activeChunkSamples
        let hasNotes = !expectedNoteIDs.isEmpty

        if !hasNotes && (rawDurationMs < Self.minVoiceOnlyGlowMs || totalSamples == 0) {
            self.discardActiveChunkFile()
            for clipID in self.emittedWindowClipIDs {
                self.outbox.removeUnackedItem(id: clipID)
            }
            self.resetSessionState()
            return nil
        }

        if self.activeChunkSamples > 0 {
            self.flushActiveChunkToOutbox()
        } else {
            self.discardActiveChunkFile()
        }

        let finalDurationMs = min(Self.maxWindowMs, max(rawDurationMs, self.lastClipEndMs))
        let seal = WatchGlowSessionSeal(
            id: UUID().uuidString.lowercased(),
            sessionID: sessionID,
            windowIndex: self.currentWindowIndex,
            isFinal: true,
            openedAt: openedAt,
            closedAt: WatchGlowRelayValidator.timestampString(from: closeDate, zone: self.timeZone),
            durationMs: finalDurationMs,
            expectedNoteIDs: expectedNoteIDs,
            expectedClipIDs: self.emittedWindowClipIDs,
            hasVoice: !self.emittedWindowClipIDs.isEmpty
        )
        do {
            try self.outbox.enqueueSeal(seal)
        } catch {
            watchGlowAudioLog.error("watch glow final seal enqueue failed: \(String(describing: error), privacy: .public)")
            self.onStorageError?(error)
        }
        self.resetSessionState()
        return seal
    }

    /// Directly feeds a PCM buffer on MainActor (used by live tap callback and deterministic tests).
    func ingestPCMBuffer(_ pcm: Data, rms: Float) {
        guard self.state == .listening, self.sessionID != nil, !pcm.isEmpty else { return }
        let evenByteCount = pcm.count & ~1
        guard evenByteCount > 0 else { return }
        let aligned = evenByteCount == pcm.count ? pcm : pcm.prefix(evenByteCount)

        self.emitMeterSample(rms: rms)
        _ = self.rollWindowIfNeeded()

        var remainingOffset = 0
        while remainingOffset < aligned.count {
            let remainingInSlice = (aligned.count - remainingOffset) / GlowWAVCodec.bytesPerSample
            let roomInChunk = GlowWAVCodec.maxSamplesPerClip - self.activeChunkSamples
            let takeSamples = min(remainingInSlice, roomInChunk)
            let takeBytes = takeSamples * GlowWAVCodec.bytesPerSample
            let chunkSlice = aligned.subdata(in: remainingOffset..<(remainingOffset + takeBytes))
            do {
                try self.appendToActiveChunk(chunkSlice, sampleCount: takeSamples)
            } catch {
                self.handleStorageFailure(error)
                return
            }
            remainingOffset += takeBytes
            if self.activeChunkSamples >= GlowWAVCodec.maxSamplesPerClip {
                self.flushActiveChunkToOutbox()
                _ = self.rollWindowIfNeeded()
            }
        }
    }

    /// Recovers abandoned on-disk `.pcm` + `.meta.json` stretches left by a Watch crash.
    @discardableResult
    static func recoverAbandonedRecordings(
        activeRootURL: URL = URL.applicationSupportDirectory.appendingPathComponent("WatchGlowAudioActive", isDirectory: true),
        outbox: WatchGlowOutbox
    ) -> Int {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: activeRootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var recoveredCount = 0
        let metaURLs = urls.filter { $0.lastPathComponent.hasSuffix(".meta.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for metaURL in metaURLs {
            let pcmURL = metaURL.deletingPathExtension().deletingPathExtension().appendingPathExtension("pcm")
            defer {
                try? FileManager.default.removeItem(at: metaURL)
                try? FileManager.default.removeItem(at: pcmURL)
            }
            guard let metaData = try? Data(contentsOf: metaURL),
                  let meta = try? JSONDecoder().decode(ActiveStretchMeta.self, from: metaData),
                  WatchGlowRelayValidator.isValidLowercaseUUIDv4(meta.sessionID),
                  WatchGlowRelayValidator.parseTimestamp(meta.openedAt) != nil,
                  let rawPCM = try? Data(contentsOf: pcmURL)
            else { continue }

            // Trim stray trailing odd byte from partial-frame crash writes.
            let evenLength = rawPCM.count & ~1
            let totalSamples = evenLength / GlowWAVCodec.bytesPerSample
            let hasNotes = outbox.hasQueuedNote(forSessionID: meta.sessionID)
            let minSamples = hasNotes ? Self.minVoiceToTapStretchSamples : Self.minVoiceOnlyGlowSamples
            guard totalSamples >= minSamples else { continue }

            let trimmed = evenLength == rawPCM.count ? rawPCM : rawPCM.prefix(evenLength)
            var sampleCursor = 0
            var clipAtMs = max(0, meta.clipAtMs)
            while sampleCursor < totalSamples {
                let remaining = totalSamples - sampleCursor
                let sliceSamples = min(remaining, GlowWAVCodec.maxSamplesPerClip)
                let sliceDurationMs = max(1, (sliceSamples + 15) / 16)
                guard clipAtMs + sliceDurationMs <= Self.maxWindowMs else { break }
                let byteStart = sampleCursor * GlowWAVCodec.bytesPerSample
                let byteEnd = byteStart + sliceSamples * GlowWAVCodec.bytesPerSample
                let pcmSlice = trimmed.subdata(in: byteStart..<byteEnd)
                let offset = meta.sampleOffset + sampleCursor
                do {
                    let wav = try GlowWAVCodec.encode(pcm: pcmSlice, sampleOffset: offset)
                    let clipMeta = WatchGlowVoiceClipMeta(
                        id: UUID().uuidString.lowercased(),
                        sessionID: meta.sessionID,
                        windowIndex: meta.windowIndex,
                        openedAt: meta.openedAt,
                        atMs: clipAtMs,
                        sampleOffset: offset,
                        durationMs: sliceDurationMs,
                        byteCount: wav.count
                    )
                    try outbox.enqueueVoice(meta: clipMeta, wavData: wav)
                    recoveredCount += 1
                } catch {
                    watchGlowAudioLog.error("watch glow recovery enqueue failed: \(String(describing: error), privacy: .public)")
                    break
                }
                sampleCursor += sliceSamples
                clipAtMs += sliceDurationMs
            }
        }
        return recoveredCount
    }

    private func appendToActiveChunk(_ pcm: Data, sampleCount: Int) throws {
        if self.activeChunkHandle == nil {
            try self.openNewActiveChunk()
        }
        guard let handle = self.activeChunkHandle else { throw CocoaError(.fileWriteUnknown) }
        try handle.write(contentsOf: pcm)
        self.activeChunkSamples += sampleCount
        self.currentStretchSamples += sampleCount
        self.windowHadAnyVoice = true
    }

    private func openNewActiveChunk() throws {
        guard let sessionID = self.sessionID, let openedAt = self.currentWindowOpenedAt else {
            throw CocoaError(.fileWriteUnknown)
        }
        var dir = self.activeRootURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)

        let stem = "\(sessionID)-w\(self.currentWindowIndex)-s\(self.stretchIndex)"
        self.stretchIndex += 1
        let pcmURL = dir.appendingPathComponent("\(stem).pcm", isDirectory: false)
        let metaURL = dir.appendingPathComponent("\(stem).meta.json", isDirectory: false)

        let clockMs = max(0, Int(((self.monotonicSeconds() - self.windowStartMonotonic) * 1000).rounded(.down)))
        // Continuation slices (`stretchSampleOffset > 0`) MUST pin `atMs` exactly to `lastClipEndMs`
        // so `glw1samp` continuity holds under MainActor/tap clock jitter.
        let clipAtMs = self.stretchSampleOffset > 0
            ? min(Self.maxWindowMs, self.lastClipEndMs)
            : min(Self.maxWindowMs, max(clockMs, self.lastClipEndMs))
        let meta = ActiveStretchMeta(
            v: 1,
            sessionID: sessionID,
            windowIndex: self.currentWindowIndex,
            openedAt: openedAt,
            clipAtMs: clipAtMs,
            sampleOffset: self.stretchSampleOffset
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(meta).write(
            to: metaURL,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        try Data().write(
            to: pcmURL,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        let handle = try FileHandle(forWritingTo: pcmURL)
        _ = try handle.seekToEnd()

        self.activeChunkPCMURL = pcmURL
        self.activeChunkMetaURL = metaURL
        self.activeChunkHandle = handle
        self.activeChunkSamples = 0
        self.activeChunkAtMs = clipAtMs
        self.activeChunkSampleOffset = self.stretchSampleOffset
    }

    private func flushActiveChunkToOutbox() {
        guard let sessionID = self.sessionID,
              let openedAt = self.currentWindowOpenedAt,
              let pcmURL = self.activeChunkPCMURL,
              self.activeChunkSamples > 0
        else {
            self.discardActiveChunkFile()
            return
        }
        try? self.activeChunkHandle?.synchronize()
        try? self.activeChunkHandle?.close()
        self.activeChunkHandle = nil

        defer { self.discardActiveChunkFile() }

        guard let rawPCM = try? Data(contentsOf: pcmURL) else { return }
        let evenBytes = rawPCM.count & ~1
        guard evenBytes > 0 else { return }
        let pcm = evenBytes == rawPCM.count ? rawPCM : rawPCM.prefix(evenBytes)
        let sampleCount = evenBytes / GlowWAVCodec.bytesPerSample
        let durationMs = max(1, (sampleCount + 15) / 16)
        let atMs = self.activeChunkSampleOffset > 0
            ? self.lastClipEndMs
            : max(self.activeChunkAtMs, self.lastClipEndMs)
        let clampedAtMs = min(atMs, max(0, Self.maxWindowMs - durationMs))
        guard clampedAtMs + durationMs <= Self.maxWindowMs else { return }

        do {
            let wav = try GlowWAVCodec.encode(pcm: pcm, sampleOffset: self.activeChunkSampleOffset)
            let clipID = UUID().uuidString.lowercased()
            let meta = WatchGlowVoiceClipMeta(
                id: clipID,
                sessionID: sessionID,
                windowIndex: self.currentWindowIndex,
                openedAt: openedAt,
                atMs: clampedAtMs,
                sampleOffset: self.activeChunkSampleOffset,
                durationMs: durationMs,
                byteCount: wav.count
            )
            try self.outbox.enqueueVoice(meta: meta, wavData: wav)
            self.emittedWindowClipIDs.append(clipID)
            self.activeStretchEmittedClipIDs.append(clipID)
            self.totalWindowVoiceSamples += sampleCount
            self.stretchSampleOffset += sampleCount
            self.lastClipEndMs = clampedAtMs + durationMs
        } catch {
            watchGlowAudioLog.error("watch glow clip flush failed: \(String(describing: error), privacy: .public)")
            self.onStorageError?(error)
        }
    }

    private func discardCurrentStretch() {
        self.discardActiveChunkFile()
        for clipID in self.activeStretchEmittedClipIDs {
            self.outbox.removeUnackedItem(id: clipID)
            self.emittedWindowClipIDs.removeAll { $0 == clipID }
        }
        self.activeStretchEmittedClipIDs = []
    }

    private func discardActiveChunkFile() {
        try? self.activeChunkHandle?.close()
        self.activeChunkHandle = nil
        if let pcmURL = self.activeChunkPCMURL {
            try? FileManager.default.removeItem(at: pcmURL)
        }
        if let metaURL = self.activeChunkMetaURL {
            try? FileManager.default.removeItem(at: metaURL)
        }
        self.activeChunkPCMURL = nil
        self.activeChunkMetaURL = nil
        self.activeChunkSamples = 0
    }

    private func performWindowRollover(at now: Date) {
        guard let sessionID = self.sessionID, let openedAt = self.currentWindowOpenedAt else { return }
        if self.activeChunkSamples > 0 {
            self.flushActiveChunkToOutbox()
        } else {
            self.discardActiveChunkFile()
        }
        let closingWindowIndex = self.currentWindowIndex
        let noteIDs = self.consumeWindowNoteIDs?(closingWindowIndex) ?? []
        let durationMs = min(
            Self.maxWindowMs,
            max(
                self.lastClipEndMs,
                max(0, Int(((self.monotonicSeconds() - self.windowStartMonotonic) * 1000).rounded(.down)))
            )
        )
        if !noteIDs.isEmpty || !self.emittedWindowClipIDs.isEmpty {
            let seal = WatchGlowSessionSeal(
                id: UUID().uuidString.lowercased(),
                sessionID: sessionID,
                windowIndex: closingWindowIndex,
                isFinal: false,
                openedAt: openedAt,
                closedAt: WatchGlowRelayValidator.timestampString(from: now, zone: self.timeZone),
                durationMs: durationMs,
                expectedNoteIDs: noteIDs,
                expectedClipIDs: self.emittedWindowClipIDs,
                hasVoice: !self.emittedWindowClipIDs.isEmpty
            )
            do {
                try self.outbox.enqueueSeal(seal)
            } catch {
                watchGlowAudioLog.error("watch glow rollover seal enqueue failed: \(String(describing: error), privacy: .public)")
                self.onStorageError?(error)
            }
        }

        // Advance cleanly to the next window.
        self.currentWindowIndex += 1
        self.windowOpenedDate = now
        self.currentWindowOpenedAt = WatchGlowRelayValidator.timestampString(from: now, zone: self.timeZone)
        self.windowStartMonotonic = self.monotonicSeconds()
        self.lastClipEndMs = 0
        self.emittedWindowClipIDs = []
        self.totalWindowVoiceSamples = 0
        self.windowHadAnyVoice = false
        self.stretchSampleOffset = 0
        self.activeStretchEmittedClipIDs = []
    }

    private func emitMeterSample(rms: Float) {
        let clamped = min(1, max(0, rms))
        if clamped > self.peakRMSInMeterWindow {
            self.peakRMSInMeterWindow = clamped
        }
        let now = self.monotonicSeconds()
        guard now - self.lastMeterEmitMonotonic >= Self.meterIntervalSeconds else { return }
        let elapsed = self.lastMeterEmitMonotonic > 0 ? now - self.lastMeterEmitMonotonic : 0
        self.lastMeterEmitMonotonic = now
        let peak = self.peakRMSInMeterWindow
        self.peakRMSInMeterWindow = 0
        self.onLevel?(self.meter.ingest(rms: peak, seconds: elapsed))
    }

    private func installInterruptionObservers() {
        self.removeInterruptionObservers()
        self.observers.append(self.notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue),
                  type == .began
            else { return }
            Task { @MainActor [weak self] in
                self?.handleMicrophoneLost()
            }
        })
        self.observers.append(self.notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereLostNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMicrophoneLost()
            }
        })
        self.observers.append(self.notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMicrophoneLost()
            }
        })
    }

    private func removeInterruptionObservers() {
        for observer in self.observers {
            self.notificationCenter.removeObserver(observer)
        }
        self.observers = []
    }

    private func handleMicrophoneLost() {
        guard self.state == .listening else { return }
        self.pcmEngine.stop()
        self.removeInterruptionObservers()
        self.audioSessionActive = false
        if self.currentStretchSamples >= Self.minVoiceToTapStretchSamples {
            self.flushActiveChunkToOutbox()
        } else {
            self.discardCurrentStretch()
        }
        self.stretchSampleOffset = 0
        self.currentStretchSamples = 0
        self.activeStretchEmittedClipIDs = []
        self.state = .lost
        self.onStateChanged?(.lost)
    }

    private func handleStorageFailure(_ error: any Error) {
        self.pcmEngine.stop()
        self.removeInterruptionObservers()
        self.deactivateAudioSession()
        self.discardActiveChunkFile()
        self.state = .lost
        self.onStateChanged?(.lost)
        watchGlowAudioLog.error("watch glow audio write failed: \(String(describing: error), privacy: .public)")
        self.onStorageError?(error)
    }

    private func deactivateAudioSession() {
        guard self.audioSessionActive else { return }
        try? self.audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        self.audioSessionActive = false
    }

    private func resetSessionState() {
        self.discardActiveChunkFile()
        self.sessionID = nil
        self.currentWindowIndex = 0
        self.windowOpenedDate = nil
        self.currentWindowOpenedAt = nil
        self.windowStartMonotonic = 0
        self.lastClipEndMs = 0
        self.emittedWindowClipIDs = []
        self.totalWindowVoiceSamples = 0
        self.windowHadAnyVoice = false
        self.stretchSampleOffset = 0
        self.currentStretchSamples = 0
        self.activeStretchEmittedClipIDs = []
        self.state = .idle
    }

    private static func dayKey(for date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(comps.year ?? 0)-\(comps.month ?? 0)-\(comps.day ?? 0)"
    }
}
