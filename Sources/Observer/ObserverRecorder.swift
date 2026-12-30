// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import Foundation
import os

nonisolated private let observerLog = Logger(subsystem: "app.solstone.swift", category: "observer")

nonisolated enum ObserverInterruptionBeganReason: Equatable, Sendable {
    case `default`
    case absent
    case other(raw: UInt)

    var holdsMicrophone: Bool {
        self == .default || self == .absent
    }
}

nonisolated enum ObserverInterruptionEvent: Equatable, Sendable {
    case began(ObserverInterruptionBeganReason)
    case ended
}

nonisolated func parseObserverInterruption(userInfo: [AnyHashable: Any]?) -> ObserverInterruptionEvent? {
    guard let userInfo,
          let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: typeValue)
    else { return nil }

    switch type {
    case .ended:
        return .ended
    case .began:
        guard let rawReason = userInfo[AVAudioSessionInterruptionReasonKey] else {
            return .began(.absent)
        }
        let uintReason: UInt?
        if let u = rawReason as? UInt {
            uintReason = u
        } else if let num = rawReason as? NSNumber {
            uintReason = num.uintValue
        } else {
            uintReason = nil
        }
        guard let uintReason else {
            return .began(.other(raw: UInt.max))
        }
        if uintReason == AVAudioSession.InterruptionReason.default.rawValue {
            return .began(.default)
        } else {
            return .began(.other(raw: uintReason))
        }
    @unknown default:
        return nil
    }
}

enum ObserverEngineFault: Sendable {
    case configurationChange
    case mediaServicesReset
}

nonisolated struct ObserverRecordedChunk: Sendable {
    let url: URL
    let duration: TimeInterval
}

struct ObserverRecordingStartResult: Sendable {
    let didActivateSession: Bool
}

@MainActor
protocol ObserverRecording: AnyObject {
    var onMeter: (@Sendable (Float, TimeInterval) -> Void)? { get set }
    var onInterruption: (@Sendable (ObserverInterruptionEvent) -> Void)? { get set }
    var onEngineFault: (@Sendable (ObserverEngineFault) -> Void)? { get set }
    var onPhoneAudioFault: (@Sendable (PhoneAudioWriterFault) -> Void)? { get set }

    func requestPermission() async -> Bool
    func start(url: URL, segmentID: UUID, sessionID: UUID, mode: ObserverMode) async throws -> ObserverRecordingStartResult
    func rotate(to url: URL, segmentID: UUID, sessionID: UUID) async throws -> ObserverRecordedChunk?
    func stop() async throws -> ObserverRecordedChunk?
    func pause() async
    func resume() async throws
    func restart() async throws
}

@MainActor
protocol ObserverAudioSession: AnyObject {
    var category: AVAudioSession.Category { get }
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

extension AVAudioSession: ObserverAudioSession {}

enum ObserverAudioActivator {
    /// Ensures a record-capable, active session before tapping.
    /// Returns true when THIS call established the record session (caller owns
    /// deactivation in stop()); false when it reused an existing record-capable
    /// session (e.g. an in-progress voice call) — which must never be torn down.
    @MainActor
    static func ensureActiveRecordSession(_ session: ObserverAudioSession) throws -> Bool {
        let category = session.category
        let alreadyRecordCapable = (category == .playAndRecord || category == .record)
        if !alreadyRecordCapable {
            try session.setCategory(.record, mode: .measurement, options: [])
        }
        try session.setActive(true, options: [])
        if alreadyRecordCapable {
            if category == .playAndRecord {
                observerLog.info("observer: reused active voice session")
            } else {
                observerLog.info("observer: reused active audio session")
            }
            return false
        }
        observerLog.info("observer: activated standalone session")
        return true
    }
}

@MainActor
final class LiveObserverRecorder: NSObject, ObserverRecording {
    var onMeter: (@Sendable (Float, TimeInterval) -> Void)? {
        get { self.tapState.onMeter }
        set { self.tapState.onMeter = newValue }
    }

    var onInterruption: (@Sendable (ObserverInterruptionEvent) -> Void)?
    var onEngineFault: (@Sendable (ObserverEngineFault) -> Void)?
    var onPhoneAudioFault: (@Sendable (PhoneAudioWriterFault) -> Void)?

    private let engine: AVAudioEngine
    private let captureNode: AVAudioNode?
    private let session: any ObserverAudioSession
    private let fileManager: FileManager
    private let notificationCenter: NotificationCenter
    private let clock: any ObserverClock
    private let journalEventsDirectory: URL
    private let tapState = ObserverTapWriter()

    private var writer: PhoneAudioFragmentWriter?
    private var workerTask: Task<Void, Never>?
    private var currentSegmentID: UUID?
    /// True between pause() and the next resume, restart, start or stop. An interruption
    /// pauses the engine, and only the end of that interruption may start it again.
    private var isPaused = false
    private var didActivateSession = false
    /// The start or segment change in progress. Everything else waits for it, so each clip is finished once.
    private var change: Task<ObserverRecordedChunk?, any Error>?
    /// The stop in progress. A segment change that comes meanwhile takes its clip.
    private var closing: Task<ObserverRecordedChunk?, any Error>?
    /// From the moment a start is asked for until a stop is. Outside that nothing may turn the microphone on.
    private var isOpen = false
    /// A pause that comes while a resume or a restart waits is newer, and wins.
    private var pauseCount = 0
    let microphone: MicrophoneReason
    private var interruptionObserver: NSObjectProtocol?
    private var configurationChangeObserver: NSObjectProtocol?
    private var mediaServicesResetObserver: NSObjectProtocol?

    init(
        engine: AVAudioEngine = AVAudioEngine(),
        captureNode: AVAudioNode? = nil,
        session: any ObserverAudioSession = AVAudioSession.sharedInstance(),
        fileManager: FileManager = .default,
        notificationCenter: NotificationCenter = .default,
        clock: any ObserverClock = SystemObserverClock(),
        journalEventsDirectory: URL,
        loopback: LoopbackGuard = .shared
    ) {
        self.engine = engine
        self.captureNode = captureNode
        self.microphone = MicrophoneReason(loopback: loopback)
        self.session = session
        self.fileManager = fileManager
        self.notificationCenter = notificationCenter
        self.clock = clock
        self.journalEventsDirectory = journalEventsDirectory
        super.init()
    }

    func requestPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    func start(url: URL, segmentID: UUID, sessionID: UUID, mode _: ObserverMode) async throws -> ObserverRecordingStartResult {
        await self.finishChange()
        guard self.writer == nil else { throw ObserverError.unavailable(reason: AppStrings.ios_observer_audioinputunavailable()) }
        self.isOpen = true
        do {
            _ = try await self.run {
                try await self.performStart(url: url, segmentID: segmentID, sessionID: sessionID)
                return nil
            }
        } catch {
            self.isOpen = false
            throw error
        }
        return ObserverRecordingStartResult(didActivateSession: self.didActivateSession)
    }

    private func performStart(url: URL, segmentID: UUID, sessionID: UUID) async throws {
        if let workerTask {
            _ = await workerTask.result
        }

        self.didActivateSession = try ObserverAudioActivator.ensureActiveRecordSession(self.session)
        guard let format = Self.validatedTapFormat(self.recordingFormat),
              Self.isValidRecordingFormat(format)
        else {
            self.deactivateOwnedSession()
            throw ObserverError.unavailable(reason: AppStrings.ios_observer_audioinputunavailable())
        }

        PhoneAudioWriterLease.acquire(segmentID)

        let writer: PhoneAudioFragmentWriter
        do {
            writer = try PhoneAudioFragmentWriter(
                url: url,
                segmentID: segmentID,
                sessionID: sessionID,
                sourceFormat: format,
                clock: self.clock,
                journalEventsDirectory: self.journalEventsDirectory,
                onPhoneAudioFault: self.onPhoneAudioFault
            )
            try await writer.start()
        } catch {
            PhoneAudioWriterLease.release(segmentID)
            self.deactivateOwnedSession()
            throw error
        }

        self.writer = writer
        self.currentSegmentID = segmentID
        self.isPaused = false
        self.workerTask = Task { await writer.runWorkerLoop() }
        self.tapState.setQueue(writer.queue)
        // A stop that came meanwhile is waiting, and closes this writer.
        guard self.isOpen else { throw ObserverError.unavailable(reason: AppStrings.ios_observer_audioinputunavailable()) }

        try self.installTap(format: format)
        self.installInterruptionObserver()
        self.installEngineFaultObservers()
        do {
            self.microphone.starts()
            if !self.engine.isRunning {
                self.engine.prepare()
                try self.engine.start()
            }
            self.microphone.runs()
            try await writer.checkStartup()
        } catch {
            _ = try? await self.performStop()
            throw error
        }
    }

    func rotate(to url: URL, segmentID: UUID, sessionID: UUID) async throws -> ObserverRecordedChunk? {
        await self.finishChange()
        guard self.isOpen else {
            // The clip a stop is closing belongs to the segment that ends here. The next one gets no sound.
            throw PhoneAudioRotationHandoffFailure(priorChunk: try? await self.closing?.value, stage: .closed)
        }
        return try await self.run {
            try await self.performRotation(to: url, segmentID: segmentID, sessionID: sessionID)
        }
    }

    private func run(
        _ work: @escaping @MainActor () async throws -> ObserverRecordedChunk?
    ) async throws -> ObserverRecordedChunk? {
        let change = Task { @MainActor in try await work() }
        self.change = change
        defer { self.change = nil }
        return try await change.value
    }

    private func performRotation(to url: URL, segmentID: UUID, sessionID: UUID) async throws -> ObserverRecordedChunk? {
        guard let format = Self.validatedTapFormat(self.recordingFormat),
              Self.isValidRecordingFormat(format)
        else {
            // The caller ends the session on any error here, so nothing may keep recording behind it.
            observerLog.error("observer: rotation found no usable input format")
            let priorChunk = try? await self.performStop()
            throw PhoneAudioRotationHandoffFailure(priorChunk: priorChunk, stage: .inputFormat)
        }

        self.engine.pause()
        self.tapState.setQueue(nil)
        let priorWriter = self.writer
        let priorSegmentID = self.currentSegmentID

        let priorChunk: ObserverRecordedChunk?
        do {
            priorChunk = try await priorWriter?.stop()
        } catch {
            observerLog.error("observer: rotation could not finish the prior segment: \(String(describing: error), privacy: .public)")
            _ = try? await self.performStop()
            throw PhoneAudioRotationHandoffFailure(priorChunk: nil, stage: .priorFinish)
        }

        if let priorSegmentID {
            PhoneAudioWriterLease.release(priorSegmentID)
        }

        PhoneAudioWriterLease.acquire(segmentID)

        let nextWriter: PhoneAudioFragmentWriter
        do {
            nextWriter = try PhoneAudioFragmentWriter(
                url: url,
                segmentID: segmentID,
                sessionID: sessionID,
                sourceFormat: format,
                clock: self.clock,
                journalEventsDirectory: self.journalEventsDirectory,
                onPhoneAudioFault: self.onPhoneAudioFault
            )
            try await nextWriter.start()
        } catch {
            observerLog.error("observer: rotation could not start the next writer: \(String(describing: error), privacy: .public)")
            PhoneAudioWriterLease.release(segmentID)
            _ = try? await self.performStop()
            throw PhoneAudioRotationHandoffFailure(priorChunk: priorChunk, stage: .writerStart)
        }

        self.writer = nextWriter
        self.currentSegmentID = segmentID
        self.workerTask = Task { await nextWriter.runWorkerLoop() }
        self.tapState.setQueue(nextWriter.queue)

        do {
            // While an interruption holds the engine paused, the next segment waits for
            // resume() or restart(). Starting the engine here is refused by the system
            // and would end a capture that the end of the interruption can continue.
            // A stop that came meanwhile closes the next segment without turning it on.
            if self.isOpen, !self.isPaused {
                self.engine.prepare()
                try self.engine.start()
            }
            try await nextWriter.checkStartup()
        } catch {
            observerLog.error("observer: rotation could not restart the engine: \(String(describing: error), privacy: .public)")
            _ = try? await self.performStop()
            throw PhoneAudioRotationHandoffFailure(priorChunk: priorChunk, stage: .engineRestart)
        }

        return priorChunk
    }

    func stop() async throws -> ObserverRecordedChunk? {
        self.isOpen = false
        if let closing { return try await closing.value }
        let closing = Task { @MainActor in
            await self.finishChange()
            return try await self.performStop()
        }
        self.closing = closing
        defer { self.closing = nil }
        return try await closing.value
    }

    private func performStop() async throws -> ObserverRecordedChunk? {
        self.isOpen = false
        self.microphone.stops()
        self.recordingNode.removeTap(onBus: 0)
        self.engine.stop()
        self.removeInterruptionObserver()
        self.removeEngineFaultObservers()

        self.tapState.setQueue(nil)
        self.isPaused = false
        let writer = self.writer
        let segmentID = self.currentSegmentID

        var stopError: (any Error)?
        let chunk: ObserverRecordedChunk?
        if let writer {
            do {
                chunk = try await writer.stop()
            } catch {
                stopError = error
                chunk = nil
            }
        } else {
            chunk = self.tapState.finalizeAndReset()
        }

        if let workerTask {
            _ = await workerTask.result
            self.workerTask = nil
        }

        let stoppedWriting: Bool
        if let writer { stoppedWriting = await writer.hasStoppedWriting }
        else { stoppedWriting = true }
        if stoppedWriting {
            self.writer = nil
            self.currentSegmentID = nil
            if let segmentID { PhoneAudioWriterLease.release(segmentID) }
        }

        if self.didActivateSession {
            try? self.session.setActive(false, options: [])
        }
        self.didActivateSession = false

        if let stopError {
            throw stopError
        }
        return chunk
    }

    func pause() async {
        self.pauseCount += 1
        self.isPaused = true
        self.microphone.stops()
        self.engine.pause()
    }

    func resume() async throws {
        try await self.waitForChange()
        self.microphone.starts()
        if !self.engine.isRunning {
            self.engine.prepare()
            try self.engine.start()
        }
        self.microphone.runs()
        self.isPaused = false
    }

    func restart() async throws {
        try await self.waitForChange()
        self.microphone.stops()
        self.recordingNode.removeTap(onBus: 0)
        self.engine.stop()
        let inputNode = self.recordingNode
        guard let format = Self.validatedTapFormat(self.recordingFormat),
              Self.isValidRecordingFormat(format)
        else {
            throw ObserverError.unavailable(reason: AppStrings.ios_observer_audioinputunavailable())
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format, block: self.tapState.makeTapBlock())
        self.microphone.starts()
        self.engine.prepare()
        try self.engine.start()
        self.microphone.runs()
        self.isPaused = false
    }

    /// Returns once the change's caller has its result, so a failure is known everywhere before anything else runs.
    private func finishChange() async {
        while let change = self.change {
            _ = await change.result
            await Task.yield()
        }
    }

    /// For a resume or a restart. Throws when the session is no longer open, also after a change that failed, or a
    /// newer pause came.
    private func waitForChange() async throws {
        let pauses = self.pauseCount
        await self.finishChange()
        guard self.isOpen, self.pauseCount == pauses else {
            throw ObserverError.unavailable(reason: AppStrings.ios_observer_audioinputunavailable())
        }
    }

    nonisolated static func validatedTapFormat(_ format: AVAudioFormat?) -> AVAudioFormat? {
        guard let format, format.sampleRate > 0, format.channelCount > 0 else { return nil }
        return format
    }

    nonisolated static func isValidRecordingFormat(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32
            && format.sampleRate >= 8_000 && format.sampleRate <= 192_000
            && format.channelCount >= 1 && format.channelCount <= 8
    }
}

private extension LiveObserverRecorder {
    var recordingNode: AVAudioNode { self.captureNode ?? self.engine.inputNode }
    var recordingFormat: AVAudioFormat {
        if let captureNode { return captureNode.outputFormat(forBus: 0) }
        return self.engine.inputNode.inputFormat(forBus: 0)
    }

    func deactivateOwnedSession() {
        if self.didActivateSession { try? self.session.setActive(false, options: []) }
        self.didActivateSession = false
    }

    func installTap(format: AVAudioFormat) throws {
        let inputNode = self.recordingNode
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format, block: self.tapState.makeTapBlock())
    }

    func installInterruptionObserver() {
        self.removeInterruptionObserver()
        self.interruptionObserver = self.notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: self.session,
            queue: nil
        ) { [weak self, microphone = self.microphone] notification in
            guard let event = parseObserverInterruption(userInfo: notification.userInfo) else { return }
            // On this thread. By the time the main actor hears of it the app may be suspended.
            if case .began = event { microphone.stops() }
            Task { @MainActor [weak self] in
                guard let handler = self?.onInterruption else { return }
                handler(event)
            }
        }
    }

    func removeInterruptionObserver() {
        if let interruptionObserver {
            self.notificationCenter.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
    }
}

extension LiveObserverRecorder {
    func installEngineFaultObservers() {
        self.removeEngineFaultObservers()
        self.configurationChangeObserver = self.notificationCenter.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: self.engine,
            queue: nil
        ) { [weak self, microphone = self.microphone] _ in
            microphone.stops()
            Task { @MainActor [weak self] in
                guard let handler = self?.onEngineFault else { return }
                handler(.configurationChange)
            }
        }
        self.mediaServicesResetObserver = self.notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { [weak self, microphone = self.microphone] _ in
            microphone.stops()
            Task { @MainActor [weak self] in
                guard let handler = self?.onEngineFault else { return }
                handler(.mediaServicesReset)
            }
        }
    }

    func removeEngineFaultObservers() {
        if let configurationChangeObserver {
            self.notificationCenter.removeObserver(configurationChangeObserver)
            self.configurationChangeObserver = nil
        }
        if let mediaServicesResetObserver {
            self.notificationCenter.removeObserver(mediaServicesResetObserver)
            self.mediaServicesResetObserver = nil
        }
    }
}

/// Tells the loopback guard while the microphone really runs, which is what keeps the app awake.
/// The short pause between two segments isn't told. After iOS has called time it counts again only
/// from the next start.
nonisolated final class MicrophoneReason: Sendable {
    private let loopback: LoopbackGuard
    /// The last is the newest. It hasn't begun before `runs`, and may have ended.
    private let reasons = OSAllocatedUnfairLock<[LoopbackGuard.Reason]>(initialState: [])

    init(loopback: LoopbackGuard) { self.loopback = loopback }

    /// Before the engine starts. If the system reports an end from here on, this start never counts.
    func starts() {
        let next = self.loopback.reason(.recording)
        self.reasons.withLock { $0.append(next) }
    }

    /// The engine has started.
    func runs() {
        let all = self.reasons.withLock { reasons in
            defer { reasons = Array(reasons.suffix(1)) }
            return reasons
        }
        all.last?.begin()
        for reason in all.dropLast() { reason.end() }
    }

    /// Before the engine stops, or as soon as the system says that it has.
    func stops() {
        let all = self.reasons.withLock { reasons in
            // The last one stays, so that a second end which comes at the same time waits as well.
            defer { reasons = Array(reasons.suffix(1)) }
            return reasons
        }
        for reason in all { reason.end() }
    }
}

nonisolated final class ObserverTapWriter: Sendable {
    private struct State {
        var queue: PhoneAudioPCMQueue?
        var file: AVAudioFile?
        var url: URL?
        var duration: TimeInterval = 0
        var lastReportedDuration: TimeInterval = 0
        var onMeter: (@Sendable (Float, TimeInterval) -> Void)?
        var cachedConverter: AVAudioConverter?
        var cachedSourceFormat: AVAudioFormat?
        var convertOverride: (@Sendable (AVAudioPCMBuffer, AVAudioFormat) -> AVAudioPCMBuffer?)?
        var hasFaulted: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    var hasFaulted: Bool {
        self.lock.withLockUnchecked { $0.hasFaulted }
    }

    var onMeter: (@Sendable (Float, TimeInterval) -> Void)? {
        get { self.lock.withLockUnchecked { $0.onMeter } }
        set { self.lock.withLockUnchecked { $0.onMeter = newValue } }
    }

    /// Test seam: fail conversion while still exposing the original buffer to `write`.
    /// Production never sets this. A `nil` return must not write the source buffer.
    var convertOverride: (@Sendable (AVAudioPCMBuffer, AVAudioFormat) -> AVAudioPCMBuffer?)? {
        get { self.lock.withLockUnchecked { $0.convertOverride } }
        set { self.lock.withLockUnchecked { $0.convertOverride = newValue } }
    }

    func setQueue(_ queue: PhoneAudioPCMQueue?) {
        self.lock.withLockUnchecked { state in
            state.queue = queue
            if queue != nil {
                state.hasFaulted = false
                state.duration = 0
                state.lastReportedDuration = 0
            }
        }
    }

    /// Installs a freshly created file as the active chunk target and returns the
    /// previously active chunk (if any) so the caller can hand it off (rotate).
    func swap(to file: AVAudioFile, url: URL) -> ObserverRecordedChunk? {
        self.lock.withLockUnchecked { state in
            let prior = Self.chunk(from: state)
            state.file = file
            state.url = url
            state.duration = 0
            state.lastReportedDuration = 0
            state.cachedConverter = nil
            state.cachedSourceFormat = nil
            state.hasFaulted = false
            return prior
        }
    }

    /// Finalizes and clears the active chunk (stop path).
    func finalizeAndReset() -> ObserverRecordedChunk? {
        self.lock.withLockUnchecked { state in
            let chunk = Self.chunk(from: state)
            state.queue = nil
            state.file = nil
            state.url = nil
            state.duration = 0
            state.lastReportedDuration = 0
            state.cachedConverter = nil
            state.cachedSourceFormat = nil
            state.hasFaulted = false
            return chunk
        }
    }

    /// Realtime write path — runs on AVFAudio's audio thread. Touches ZERO @MainActor state.
    func write(_ buffer: AVAudioPCMBuffer) {
        let pending: (@Sendable (Float, TimeInterval) -> Void, TimeInterval)? =
            self.lock.withLockUnchecked { state in
                if state.hasFaulted { return nil }

                if let queue = state.queue {
                    let pushResult = queue.push(buffer: buffer)
                    if case .faulted = pushResult {
                        state.hasFaulted = true
                        return nil
                    }
                    if case .closed = pushResult {
                        return nil
                    }
                    let sampleRate = buffer.format.sampleRate
                    if sampleRate > 0 {
                        state.duration += Double(buffer.frameLength) / sampleRate
                    }
                    let duration = state.duration
                    guard duration - state.lastReportedDuration >= 1.0 else { return nil }
                    state.lastReportedDuration = duration
                    guard let meter = state.onMeter else { return nil }
                    return (meter, duration)
                }

                guard let file = state.file else { return nil }
                let target = file.processingFormat
                let toWrite: AVAudioPCMBuffer
                if let override = state.convertOverride {
                    guard let converted = override(buffer, target) else {
                        state.hasFaulted = true
                        observerLog.error("observer buffer convert failed")
                        return nil
                    }
                    toWrite = converted
                } else if Self.matchesFileFormat(buffer.format, target) {
                    toWrite = buffer
                } else if let converted = Self.convert(buffer, to: target, state: &state) {
                    toWrite = converted
                } else {
                    state.hasFaulted = true
                    observerLog.error("observer buffer convert failed")
                    return nil
                }
                do {
                    try file.write(from: toWrite)
                    let sampleRate = target.sampleRate
                    if sampleRate > 0 {
                        state.duration += Double(toWrite.frameLength) / sampleRate
                    }
                    let duration = state.duration
                    guard duration - state.lastReportedDuration >= 1.0 else { return nil }
                    state.lastReportedDuration = duration
                    guard let meter = state.onMeter else { return nil }
                    return (meter, duration)
                } catch {
                    observerLog.error("observer buffer write failed: \(String(describing: error), privacy: .public)")
                    return nil
                }
            }
        if let (meter, duration) = pending {
            meter(0, duration)
        }
    }

    private static func matchesFileFormat(_ source: AVAudioFormat, _ target: AVAudioFormat) -> Bool {
        source.sampleRate == target.sampleRate
            && source.channelCount == target.channelCount
            && source.commonFormat == target.commonFormat
            && source.isInterleaved == target.isInterleaved
    }

    private static func convert(
        _ buffer: AVAudioPCMBuffer,
        to target: AVAudioFormat,
        state: inout State
    ) -> AVAudioPCMBuffer? {
        guard buffer.format.sampleRate > 0, buffer.format.channelCount > 0, buffer.frameLength > 0 else {
            return nil
        }
        let converter: AVAudioConverter
        if let cached = state.cachedConverter,
           let cachedFormat = state.cachedSourceFormat,
           cachedFormat.sampleRate == buffer.format.sampleRate,
           cachedFormat.channelCount == buffer.format.channelCount {
            converter = cached
        } else {
            guard let created = AVAudioConverter(from: buffer.format, to: target) else { return nil }
            state.cachedConverter = created
            state.cachedSourceFormat = buffer.format
            converter = created
        }
        converter.reset()
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(max(1, (Double(buffer.frameLength) * ratio).rounded(.up) + 64))
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var error: NSError?
        var provided = false
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if !provided {
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }
            outStatus.pointee = .endOfStream
            return nil
        }
        guard status != .error, error == nil, output.frameLength > 0 else { return nil }
        return output
    }

    /// Forms the tap block in a NONISOLATED context. This is load-bearing: forming
    /// the closure inside the @MainActor installTap method re-inserts the executor
    /// isolation check (verified in prep), so the block MUST be produced here.
    func makeTapBlock() -> AVAudioNodeTapBlock {
        { [self] buffer, _ in self.write(buffer) }
    }

    private static func chunk(from state: State) -> ObserverRecordedChunk? {
        guard let url = state.url else { return nil }
        return ObserverRecordedChunk(url: url, duration: state.duration)
    }
}
