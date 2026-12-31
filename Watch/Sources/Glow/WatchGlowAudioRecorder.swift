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
/// `glw1samp` across tap mode, discards `< 1_000 ms` voice-to-tap stretches, and drops `< 3_000 ms`
/// no-tap accidental glows. A piece leaves the disk only once the outbox has it: one that couldn't
/// be saved, or that a crash left behind, is tried again.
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

    private nonisolated enum PieceOutcome {
        /// The outbox has it.
        case queued
        /// Still on disk, to be tried again.
        case kept(any Error)
        /// Gone: nothing in it, or nothing that could ever be sent.
        case dropped
    }

    private static let metaSuffix = ".meta.json"
    /// A piece the glow counts as said, whose save failed. Renaming needs no free space.
    private static let keptSuffix = ".kept.json"

    private(set) var state: WatchGlowAudioState = .idle
    private(set) var currentWindowIndex = 0
    private(set) var currentWindowOpenedAt: String?
    /// Whether anything said in this glow is in the outbox or kept for it.
    @ObservationIgnored private(set) var hasSavedVoice = false
    /// Kept pieces whose name couldn't be changed to say so.
    @ObservationIgnored private var keptUnmarked: Set<String> = []

    @ObservationIgnored var onLevel: (@MainActor (WatchGlowAudioLevel) -> Void)?
    /// `lost` is false when what couldn't be saved is kept and will be tried again.
    @ObservationIgnored var onStorageError: (@MainActor (_ error: any Error, _ lost: Bool) -> Void)?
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
    @ObservationIgnored private var activeChunkMetaURL: URL?
    @ObservationIgnored private var activeChunkHandle: FileHandle?
    @ObservationIgnored private var activeChunkSamples = 0
    @ObservationIgnored private var activeChunkAtMs = 0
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
        if self.activeChunkSamples > 0 { self.flushActiveChunkToOutbox() }
        self.resetSessionState()
        self.retryUnsavedPieces()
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
    func rollWindowIfNeeded(at now: Date? = nil, force: Bool = false, forTap: Bool = false) -> Bool {
        guard self.sessionID != nil, let windowOpenedDate else { return false }
        let currentDate = now ?? self.clock.now()
        let elapsedMs = Int(((self.monotonicSeconds() - self.windowStartMonotonic) * 1000).rounded(.down))
        let crossedMidnight = Self.dayKey(for: currentDate, timeZone: self.timeZone)
            != Self.dayKey(for: windowOpenedDate, timeZone: self.timeZone)
        // Crossing midnight alone doesn't make an accidental opening intentional.
        // A tap does, and belongs on the day it was made.
        let canSplit = forTap || self.currentWindowIndex > 0 || elapsedMs >= Self.minVoiceOnlyGlowMs
        guard force || elapsedMs >= Self.rolloverCeilingMs || (crossedMidnight && canSplit) else { return false }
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

        let accidental = self.currentWindowIndex == 0 && rawDurationMs < Self.minVoiceOnlyGlowMs
        if !hasNotes && (accidental || totalSamples == 0) {
            self.discardActiveChunkFile()
            self.removeClips(self.emittedWindowClipIDs)
            self.resetSessionState()
            return nil
        }

        if self.activeChunkSamples > 0 {
            self.flushActiveChunkToOutbox()
        } else {
            self.discardActiveChunkFile()
        }

        let finalDurationMs = self.sealedDuration(elapsedMs: rawDurationMs, hasNotes: hasNotes)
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
            // The phone puts the window together without its seal after a wait, so nothing is lost.
            watchGlowAudioLog.error("watch glow final seal enqueue failed: \(String(describing: error), privacy: .public)")
            self.onStorageError?(error, false)
        }
        self.resetSessionState()
        self.retryUnsavedPieces()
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

    /// Puts every piece still on disk into the outbox: one a crash left behind, or one whose save failed.
    /// Safe to repeat, because a piece always makes the same clip ids.
    @discardableResult
    static func recoverAbandonedRecordings(
        activeRootURL: URL = URL.applicationSupportDirectory.appendingPathComponent("WatchGlowAudioActive", isDirectory: true),
        outbox: WatchGlowOutbox
    ) -> Int {
        Self.recover(Self.pieces(in: activeRootURL), outbox: outbox)
    }

    /// The same for a running app, leaving out the piece being written.
    func retryUnsavedPieces() {
        let pieces = Self.pieces(in: self.activeRootURL)
            .filter { $0.lastPathComponent != self.activeChunkMetaURL?.lastPathComponent }
        Self.recover(pieces, outbox: self.outbox, alsoKept: self.keptUnmarked)
    }

    @discardableResult
    private static func recover(_ metaURLs: [URL], outbox: WatchGlowOutbox, alsoKept: Set<String> = []) -> Int {
        var count = 0
        for metaURL in metaURLs {
            let isKept = metaURL.lastPathComponent.hasSuffix(Self.keptSuffix) || alsoKept.contains(Self.stem(ofPiece: metaURL))
            if case .queued = Self.movePieceToOutbox(metaURL, outbox: outbox, dropsAccidental: !isKept) { count += 1 }
        }
        return count
    }

    private static func pieces(in root: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        return urls
            .filter { $0.lastPathComponent.hasSuffix(Self.metaSuffix) || $0.lastPathComponent.hasSuffix(Self.keptSuffix) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func stem(ofPiece metaURL: URL) -> String {
        metaURL.deletingPathExtension().deletingPathExtension().lastPathComponent
    }

    private static func pcmURL(ofPiece metaURL: URL) -> URL {
        metaURL.deletingLastPathComponent().appendingPathComponent("\(Self.stem(ofPiece: metaURL)).pcm", isDirectory: false)
    }

    /// A piece's name is its own, so its clip has the same id however often it is tried.
    private static func clipID(ofPiece metaURL: URL, slice: Int = 0) -> String {
        WatchGlowRelayID.uuidv4(seed: "watch-glow-clip:\(Self.stem(ofPiece: metaURL)):\(slice)").uuidString.lowercased()
    }

    /// The audio first: details left without it are cleaned up later, audio left without them is not.
    private static func deletePiece(_ metaURL: URL) {
        do {
            try FileManager.default.removeItem(at: Self.pcmURL(ofPiece: metaURL))
        } catch CocoaError.fileNoSuchFile {
        } catch {
            return
        }
        try? FileManager.default.removeItem(at: metaURL)
    }

    /// Deletes the piece only when the outbox has it, or when there is nothing in it to send.
    private static func movePieceToOutbox(
        _ metaURL: URL,
        outbox: WatchGlowOutbox,
        dropsAccidental: Bool
    ) -> PieceOutcome {
        let rawPCM: Data
        let meta: ActiveStretchMeta
        do {
            let metaData = try Data(contentsOf: metaURL)
            guard let decoded = try? JSONDecoder().decode(ActiveStretchMeta.self, from: metaData),
                  WatchGlowRelayValidator.isValidLowercaseUUIDv4(decoded.sessionID),
                  WatchGlowRelayValidator.parseTimestamp(decoded.openedAt) != nil
            else {
                Self.deletePiece(metaURL)
                return .dropped
            }
            meta = decoded
            rawPCM = try Data(contentsOf: Self.pcmURL(ofPiece: metaURL))
        } catch CocoaError.fileReadNoSuchFile {
            Self.deletePiece(metaURL)
            return .dropped
        } catch {
            watchGlowAudioLog.error("watch glow piece unreadable: \(String(describing: error), privacy: .public)")
            return .kept(error)
        }

        // Trim stray trailing odd byte from partial-frame crash writes.
        let pcm = rawPCM.prefix(rawPCM.count & ~1)
        let totalSamples = pcm.count / GlowWAVCodec.bytesPerSample
        guard totalSamples > 0, !dropsAccidental || Self.isMeant(meta, samples: totalSamples, outbox: outbox) else {
            Self.deletePiece(metaURL)
            return .dropped
        }

        var sampleCursor = 0
        var slice = 0
        var atMs = Self.clipAtMs(meta.clipAtMs, samples: totalSamples)
        while sampleCursor < totalSamples {
            let sliceSamples = min(totalSamples - sampleCursor, GlowWAVCodec.maxSamplesPerClip)
            let sliceDurationMs = Self.durationMs(sliceSamples)
            guard atMs + sliceDurationMs <= Self.maxWindowMs else { break }
            let byteStart = sampleCursor * GlowWAVCodec.bytesPerSample
            let byteEnd = byteStart + sliceSamples * GlowWAVCodec.bytesPerSample
            let offset = meta.sampleOffset + sampleCursor
            guard let wav = try? GlowWAVCodec.encode(pcm: pcm.subdata(in: byteStart..<byteEnd), sampleOffset: offset) else { break }
            let clipMeta = WatchGlowVoiceClipMeta(
                id: Self.clipID(ofPiece: metaURL, slice: slice),
                sessionID: meta.sessionID,
                windowIndex: meta.windowIndex,
                openedAt: meta.openedAt,
                atMs: atMs,
                sampleOffset: offset,
                durationMs: sliceDurationMs,
                byteCount: wav.count
            )
            do {
                try outbox.enqueueVoice(meta: clipMeta, wavData: wav)
            } catch let error as WatchGlowRelayValidationError {
                watchGlowAudioLog.error("watch glow clip refused: \(String(describing: error), privacy: .public)")
                break
            } catch {
                watchGlowAudioLog.error("watch glow clip not saved: \(String(describing: error), privacy: .public)")
                return .kept(error)
            }
            sampleCursor += sliceSamples
            slice += 1
            atMs += sliceDurationMs
        }
        Self.deletePiece(metaURL)
        return slice > 0 ? .queued : .dropped
    }

    /// Whether a piece a crash left behind was more than an accidental glow.
    private static func isMeant(_ meta: ActiveStretchMeta, samples: Int, outbox: WatchGlowOutbox) -> Bool {
        if meta.windowIndex > 0 || meta.sampleOffset > 0 || samples >= Self.minVoiceOnlyGlowSamples { return true }
        guard samples >= Self.minVoiceToTapStretchSamples else { return false }
        return meta.clipAtMs * 16 + samples >= Self.minVoiceOnlyGlowSamples
            || outbox.hasQueuedNote(forSessionID: meta.sessionID)
    }

    private static func durationMs(_ samples: Int) -> Int {
        max(1, (samples + 15) / 16)
    }

    private static func clipAtMs(_ atMs: Int, samples: Int) -> Int {
        min(max(0, atMs), max(0, Self.maxWindowMs - Self.durationMs(samples)))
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
        let metaURL = dir.appendingPathComponent("\(stem)\(Self.metaSuffix)", isDirectory: false)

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

        self.activeChunkMetaURL = metaURL
        self.activeChunkHandle = handle
        self.activeChunkSamples = 0
        self.activeChunkAtMs = clipAtMs
    }

    /// Hands the piece being written to the outbox. One that couldn't be saved still counts as said: the
    /// next piece follows on from it and the seal lists it, and it stays on disk to be tried again.
    private func flushActiveChunkToOutbox(reportsFailure: Bool = true) {
        guard self.sessionID != nil, let metaURL = self.activeChunkMetaURL, self.activeChunkSamples > 0 else {
            self.discardActiveChunkFile()
            return
        }
        try? self.activeChunkHandle?.synchronize()
        try? self.activeChunkHandle?.close()
        // A write that failed part-way can have left more on disk than was counted.
        let attributes = try? FileManager.default.attributesOfItem(atPath: Self.pcmURL(ofPiece: metaURL).path)
        let onDisk = ((attributes?[.size] as? Int) ?? 0) / GlowWAVCodec.bytesPerSample
        let samples = onDisk > 0 ? onDisk : self.activeChunkSamples
        self.detachActiveChunk()

        let outcome = Self.movePieceToOutbox(metaURL, outbox: self.outbox, dropsAccidental: false)
        if case .dropped = outcome {
            if reportsFailure { self.onStorageError?(CocoaError(.fileWriteUnknown), true) }
            return
        }
        let clipID = Self.clipID(ofPiece: metaURL)
        self.emittedWindowClipIDs.append(clipID)
        self.activeStretchEmittedClipIDs.append(clipID)
        self.totalWindowVoiceSamples += samples
        self.stretchSampleOffset += samples
        self.lastClipEndMs = Self.clipAtMs(self.activeChunkAtMs, samples: samples) + Self.durationMs(samples)
        self.hasSavedVoice = true
        if case .kept(let error) = outcome {
            let keptURL = metaURL.deletingLastPathComponent()
                .appendingPathComponent("\(Self.stem(ofPiece: metaURL))\(Self.keptSuffix)", isDirectory: false)
            do {
                try FileManager.default.moveItem(at: metaURL, to: keptURL)
            } catch {
                self.keptUnmarked.insert(Self.stem(ofPiece: metaURL))
                watchGlowAudioLog.error("watch glow kept piece not marked: \(String(describing: error), privacy: .public)")
            }
            if reportsFailure { self.onStorageError?(error, false) }
        } else {
            self.retryUnsavedPieces()
        }
    }

    private func discardCurrentStretch() {
        self.discardActiveChunkFile()
        self.removeClips(self.activeStretchEmittedClipIDs)
        self.emittedWindowClipIDs.removeAll(where: self.activeStretchEmittedClipIDs.contains)
        self.activeStretchEmittedClipIDs = []
    }

    /// Takes back clips the owner meant to drop, queued or still kept here.
    private func removeClips(_ clipIDs: [String]) {
        for clipID in clipIDs { self.outbox.removeUnackedItem(id: clipID) }
        for metaURL in Self.pieces(in: self.activeRootURL) where clipIDs.contains(Self.clipID(ofPiece: metaURL)) {
            Self.deletePiece(metaURL)
        }
    }

    private func discardActiveChunkFile() {
        try? self.activeChunkHandle?.close()
        if let metaURL = self.activeChunkMetaURL { Self.deletePiece(metaURL) }
        self.detachActiveChunk()
    }

    private func detachActiveChunk() {
        self.activeChunkHandle = nil
        self.activeChunkMetaURL = nil
        self.activeChunkSamples = 0
    }

    // Each voice-only window has to clear the journal's minimum independently.
    // Keep the actual clip lengths and timestamps, including a fraction of a second.
    private func sealedDuration(elapsedMs: Int, hasNotes: Bool) -> Int {
        let minimum = hasNotes ? 0 : Self.minVoiceOnlyGlowMs
        return min(Self.maxWindowMs, max(minimum, elapsedMs, self.lastClipEndMs))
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
        let durationMs = self.sealedDuration(elapsedMs: self.currentWindowElapsedMs(), hasNotes: !noteIDs.isEmpty)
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
                self.onStorageError?(error, false)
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
        // What the piece took in before this is good.
        self.flushActiveChunkToOutbox(reportsFailure: false)
        self.state = .lost
        self.onStateChanged?(.lost)
        watchGlowAudioLog.error("watch glow audio write failed: \(String(describing: error), privacy: .public)")
        self.onStorageError?(error, !self.hasSavedVoice)
    }

    private func deactivateAudioSession() {
        guard self.audioSessionActive else { return }
        try? self.audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        self.audioSessionActive = false
    }

    private func resetSessionState() {
        self.discardActiveChunkFile()
        self.sessionID = nil
        self.hasSavedVoice = false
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
