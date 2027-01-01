// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import Foundation
import Observation
import os

nonisolated private let managerLog = Logger(subsystem: "app.solstone.swift", category: "observer")
private let observerWatchdogTickPeriod: Duration = .seconds(10)
private let observerWatchdogStrikeLimit = 2
private let observerLiveHeartbeatPeriod: Duration = .seconds(25)
private let observerLiveHeartbeatRetryPeriod: Duration = .seconds(5)

struct ObserverSession: Equatable, Sendable {
    let sessionID: UUID
    let mode: ObserverMode
    let startedAt: Date
    let currentChunkIndex: Int
}

enum ObserverState: Equatable, Sendable {
    case idle
    case starting
    case active(ObserverSession)
    case stopping
    case microphoneTaken
    case error(ObserverError)
}

nonisolated enum MicrophoneTakenPause: Equatable, Sendable {
    case holdingSession
    case stopped
}

enum ObserverSessionRefusalReason: Equatable, Sendable {
    case cancelled
    case error(ObserverError)
}

enum ObserverStartOutcome: Equatable, Sendable {
    case started
    case alreadyRunning
    case refused(ObserverSessionRefusalReason)
}

enum ObserverStopOutcome: Equatable, Sendable {
    case stopped
    case alreadyStopped
    case refused(ObserverSessionRefusalReason)
}

@MainActor
enum ObserverManagerDependencyRegistrationWitness {
    private(set) static var registrationCount = 0
    private(set) static var registeredIdentifier: ObjectIdentifier?
    private(set) static var resolvedIdentifier: ObjectIdentifier?

    static func recordRegistration(of manager: ObserverManager) {
        self.registrationCount += 1
        self.registeredIdentifier = ObjectIdentifier(manager)
    }

    static func recordResolution(of manager: ObserverManager) {
        self.resolvedIdentifier = ObjectIdentifier(manager)
    }
}

@MainActor
@Observable
final class ObserverManager {
    let sourcePause = ObserverSourcePauseState()
    var state: ObserverState = .idle {
        didSet {
            self.notifySustainingBackgroundIfNeeded()
            self.notifySessionStateChangedIfNeeded(from: oldValue)
            if case .error(let error) = self.state, oldValue != self.state {
                managerLog.error("observer: needs attention: \(String(describing: error), privacy: .public)")
            }
        }
    }
    private var microphoneHoldOpen = false
    /// Segment changes in progress. One that failed counts until the segment engine has closed both segments.
    private var segmentChangeCount = 0 {
        didSet {
            self.notifySustainingBackgroundIfNeeded()
        }
    }

    var isSustainingBackground: Bool {
        if self.segmentChangeCount > 0 {
            return true
        }
        switch self.state {
        case .starting, .active, .stopping:
            return true
        case .idle, .microphoneTaken, .error:
            return false
        }
    }

    @ObservationIgnored var onSustainingBackgroundChanged: (@MainActor (Bool) -> Void)? {
        didSet {
            self.lastReportedSustainingBackground = self.isSustainingBackground
        }
    }
    @ObservationIgnored private var lastReportedSustainingBackground = false

    var microphoneTakenPause: MicrophoneTakenPause? {
        switch self.state {
        case .microphoneTaken:
            .stopped
        case .active where self.microphoneHoldOpen:
            .holdingSession
        default:
            nil
        }
    }

    @ObservationIgnored private let recorder: any ObserverRecording
    @ObservationIgnored private let mobileSegmentEngine: MobileSegmentEngine
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private let liveActivity: any ObserverLiveActivitying
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let onLiveHeartbeat: (@MainActor () async -> Result<Void, AppGroupMirror.StorageError>)?
    @ObservationIgnored private let onSessionStateChanged: (@MainActor (ObserverState) -> Void)?
    @ObservationIgnored private let microphonePermissionProvider: @MainActor () -> AppGroupMirror.MicrophonePermissionSnapshot
    @ObservationIgnored private var lastPublishedLiveSession: ObserverSession?
    @ObservationIgnored private var stopCompletionWaiters: [CheckedContinuation<ObserverStopOutcome, Never>] = []
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var interruptionDeadlineTask: Task<Void, Never>?
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var interruptionStartedAt: Date?
    @ObservationIgnored private var beganReason: ObserverInterruptionBeganReason?
    @ObservationIgnored private var interruptionTapProgressSnapshot = 0
    @ObservationIgnored private var currentSessionID: UUID?
    @ObservationIgnored private var currentSegmentID: UUID?
    @ObservationIgnored private var startingSessionID: UUID?
    @ObservationIgnored private var startingSegmentID: UUID?
    @ObservationIgnored private var startGeneration = 0
    @ObservationIgnored private var interruptionCount = 0
    /// The sound route changed and the recorder has not restarted for it yet.
    @ObservationIgnored private var needsRestart = false
    @ObservationIgnored private var tapProgressCount = 0
    @ObservationIgnored private var watchdogAnchorCount = 0
    @ObservationIgnored private var watchdogStrikes = 0
    @ObservationIgnored private let journalEvents: JournalEventStore
    @ObservationIgnored private let diagnosticLog: DiagnosticLog?
    @ObservationIgnored private let ageGate: AgeSignalGate

    init(
        recorder: any ObserverRecording,
        mobileSegmentEngine: MobileSegmentEngine,
        journalEvents: JournalEventStore,
        diagnosticLog: DiagnosticLog? = nil,
        clock: any ObserverClock = SystemObserverClock(),
        liveActivity: any ObserverLiveActivitying = ObserverLiveActivity(),
        defaults: UserDefaults = .standard,
        ageGate: AgeSignalGate = .live,
        onLiveHeartbeat: (@MainActor () async -> Result<Void, AppGroupMirror.StorageError>)? = nil,
        onSessionStateChanged: (@MainActor (ObserverState) -> Void)? = nil,
        microphonePermissionProvider: @escaping @MainActor () -> AppGroupMirror.MicrophonePermissionSnapshot = {
            ObserverManager.liveMicrophonePermission()
        }
    ) {
        self.ageGate = ageGate
        self.recorder = recorder
        self.mobileSegmentEngine = mobileSegmentEngine
        self.journalEvents = journalEvents
        self.diagnosticLog = diagnosticLog
        self.clock = clock
        self.liveActivity = liveActivity
        self.defaults = defaults
        self.onLiveHeartbeat = onLiveHeartbeat
        self.onSessionStateChanged = onSessionStateChanged
        self.microphonePermissionProvider = microphonePermissionProvider
        self.mobileSegmentEngine.onAudioRotationFailureSettled = { [weak self] in
            self?.segmentChangeCount -= 1
        }
        self.mobileSegmentEngine.rotateAudio = { [weak self, weak recorder] url, nextSegmentID in
            guard let self, let recorder else { return nil }
            // Until the recorder is asked to start there is nothing to change. It starts in the segment open by then.
            let starting = self.startingSegmentID == nil ? nil : self.startingSessionID
            guard let sessionID = self.currentSessionID ?? starting else { return nil }
            self.segmentChangeCount += 1
            self.currentSegmentID = nextSegmentID
            do {
                let finished = try await recorder.rotate(to: url, segmentID: nextSegmentID, sessionID: sessionID)
                self.segmentChangeCount -= 1
                return finished
            } catch let error as PhoneAudioRotationHandoffFailure where error.stage == .closed {
                // A stop, or a start that failed, ends the session its own way.
                throw error
            } catch {
                let stage = (error as? PhoneAudioRotationHandoffFailure)?.stage.rawValue ?? "unknown"
                self.noteObserverDiagnostic(reason: "observer_rotation_failed_\(stage)")
                self.resetRuntime()
                self.state = .error(.unavailable(reason: AppStrings.ios_observer_audioinputunavailable()))
                await self.liveActivity.end(sessionID: sessionID, reason: .system)
                throw error
            }
        }
        self.recorder.onMeter = { [weak self] level, duration in
            Task { @MainActor [weak self] in
                self?.handleMeter(level: level, duration: duration)
            }
        }
        self.recorder.onInterruption = { [weak self] event in
            Task { @MainActor [weak self] in
                await self?.handleInterruption(event)
            }
        }
        self.recorder.onEngineFault = { [weak self] fault in
            Task { @MainActor [weak self] in
                await self?.handleEngineFault(fault)
            }
        }
        self.recorder.onPhoneAudioFault = { [weak self] fault in
            Task { @MainActor [weak self] in
                await self?.handlePhoneAudioFault(fault)
            }
        }
    }

    @ObservationIgnored private var glowHolding = false
    @ObservationIgnored private var resumeAfterGlow: ObserverMode?

    func holdForGlow() async -> Bool {
        guard !self.glowHolding, self.state != .starting, self.state != .stopping else { return false }
        self.glowHolding = true
        if case .active(let session) = self.state {
            self.resumeAfterGlow = session.mode
            guard await self.stopCapture(endReason: .owner) == .stopped else {
                await self.releaseGlow()
                return false
            }
        }
        return true
    }

    func releaseGlow() async {
        guard self.glowHolding else { return }
        self.glowHolding = false
        let mode = self.resumeAfterGlow
        self.resumeAfterGlow = nil
        if let mode { _ = await self.startSession(mode: mode) }
    }

    func startSession(mode: ObserverMode) async -> ObserverStartOutcome {
        while self.state == .stopping {
            _ = await self.awaitInFlightStop()
        }
        guard !self.glowHolding else { return .refused(.cancelled) }
        // Covers every way in: the app, a shortcut, a control, the live activity.
        guard self.ageGate.allowsActivity() else { return .refused(.cancelled) }
        switch self.state {
        case .idle, .error, .microphoneTaken:
            break
        case .starting, .active, .stopping:
            managerLog.info("observer: start skipped while active")
            return .alreadyRunning
        }
        // The engine is still closing the session a rotation ended, segment included.
        guard self.segmentChangeCount == 0 else {
            return .refused(.error(.unavailable(reason: AppStrings.ios_observer_audioinputunavailable())))
        }

        self.startGeneration &+= 1
        let startGeneration = self.startGeneration
        self.state = .starting
        managerLog.info("observer: session starting")

        let permissionGranted = await self.recorder.requestPermission()
        guard self.isCurrentStart(startGeneration) else {
            return .refused(.cancelled)
        }
        guard permissionGranted else {
            self.state = .error(.permissionDenied)
            return .refused(.error(.permissionDenied))
        }

        let sessionID = UUID()
        let startedAt = self.clock.now()
        self.startingSessionID = sessionID

        var didOpenAudioSegment = false
        do {
            let chunkURL = try await self.mobileSegmentEngine.startAudio(mode: mode)
            didOpenAudioSegment = true
            guard self.isCurrentStart(startGeneration) else {
                await self.mobileSegmentEngine.stopAudio(finalized: nil)
                return .refused(.cancelled)
            }
            guard let segmentID = self.mobileSegmentEngine.currentSegmentID else {
                throw ObserverError.unavailable(reason: AppStrings.ios_observer_startsession2())
            }
            self.startingSegmentID = segmentID

            try await self.recorder.start(url: chunkURL, segmentID: segmentID, sessionID: sessionID, mode: mode)
            guard self.isCurrentStart(startGeneration) else {
                if case .error(let error) = self.state {
                    return .refused(.error(error))
                }
                if let failure = await self.stopRecorder() {
                    return .refused(.error(failure))
                }
                return .refused(.cancelled)
            }

            self.currentSessionID = sessionID
            // The segment may have changed while the recorder started.
            self.currentSegmentID = self.mobileSegmentEngine.currentSegmentID
            self.startingSessionID = nil
            self.startingSegmentID = nil
            self.interruptionStartedAt = nil
            self.beganReason = nil
            self.interruptionTapProgressSnapshot = 0
            self.microphoneHoldOpen = false
            self.tapProgressCount = 0
            self.watchdogAnchorCount = 0
            self.watchdogStrikes = 0
            self.needsRestart = false
            self.sourcePause.isPaused = false
            self.state = .active(ObserverSession(
                sessionID: sessionID,
                mode: mode,
                startedAt: startedAt,
                currentChunkIndex: 0
            ))
            self.defaults.set(true, forKey: AudioStorageKey.enrolled)
            await self.liveActivity.start(mode: mode, sessionID: sessionID, startedAt: startedAt)
            guard self.isCurrentStart(startGeneration) else {
                if case .error(let error) = self.state {
                    return .refused(.error(error))
                }
                return .refused(.cancelled)
            }
            self.startHeartbeatTask(sessionID: sessionID)
            self.startWatchdogTask()
            return .started
        } catch let observerError as ObserverError {
            self.startingSessionID = nil
            self.startingSegmentID = nil
            guard self.isCurrentStart(startGeneration) else {
                if case .error(let error) = self.state {
                    return .refused(.error(error))
                }
                return .refused(.cancelled)
            }
            await self.releaseFailedAudioStart(didOpenAudioSegment)
            self.state = .error(observerError)
            return .refused(.error(observerError))
        } catch {
            self.startingSessionID = nil
            self.startingSegmentID = nil
            guard self.isCurrentStart(startGeneration) else {
                if case .error(let error) = self.state {
                    return .refused(.error(error))
                }
                return .refused(.cancelled)
            }
            await self.releaseFailedAudioStart(didOpenAudioSegment)
            if (error as NSError).code == AVAudioSession.ErrorCode.insufficientPriority.rawValue {
                self.state = .microphoneTaken
                return .refused(.error(.unavailable(reason: AppStrings.ios_observer_startsession())))
            }
            let observerError = Self.observerError(from: error)
            self.state = .error(observerError)
            return .refused(.error(observerError))
        }
    }

    func stopSession() async -> ObserverStopOutcome {
        self.resumeAfterGlow = nil
        if self.state == .microphoneTaken {
            self.resetRuntime()
            self.state = .idle
            return .stopped
        }
        return await self.stopCapture(endReason: .owner)
    }

    private func stopCapture(
        endReason: ObserverActivityEndReason,
        terminalState: ObserverState = .idle
    ) async -> ObserverStopOutcome {
        let wasActive: Bool
        switch self.state {
        case .idle, .microphoneTaken:
            await self.endStaleObserverActivities()
            return .alreadyStopped
        case .starting:
            wasActive = false
            self.startGeneration &+= 1
            self.state = .stopping
        case .active:
            wasActive = true
            self.startGeneration &+= 1
            self.state = .stopping
        case .stopping:
            return await self.awaitInFlightStop()
        case .error:
            return .alreadyStopped
        }

        self.cancelTasks()

        let failure = await self.stopRecorder()

        if wasActive, let sessionID = self.currentSessionID {
            await self.liveActivity.end(sessionID: sessionID, reason: endReason)
        }

        self.resetRuntime()
        self.state = terminalState
        let outcome: ObserverStopOutcome
        if let failure {
            outcome = .refused(.error(failure))
        } else {
            outcome = .stopped
        }
        self.resumeStopCompletionWaiters(with: outcome)
        return outcome
    }

    // iOS can launch us in the background and leave the rendered control untouched.
    // Reconcile both displays on first foreground, unless audio has already started.
    func clearStaleAudioStatusIfIdle(
        mirror: AppGroupMirror,
        controls: any ObserverCaptureControlReloading = ObserverCaptureControlCenterReloader()
    ) async {
        guard case .idle = self.state else { return }
        ObserverCaptureControlMirrorWriter.resetAfterExit(mirror: mirror, controls: controls)
        await self.endStaleObserverActivities()
    }

    func endStaleObserverActivities() async {
        await self.liveActivity.endAll()
    }

    func recoverLiveActivity(warningID: String? = nil) async {
        guard case .active(let session) = self.state else { return }
        await self.liveActivity.recover(sessionID: session.sessionID, warningID: warningID) {
            guard case .active(let current) = self.state else { return false }
            return current.sessionID == session.sessionID
        }
    }
}

extension ObserverManager {
    /// Whether the owner has ever set audio up.
    ///
    /// Written where `startSession` enters the running state, so it flips at the same
    /// moment `state` does — which is what keeps a view reading it in step without its
    /// own observation.
    var isEnrolled: Bool {
        self.defaults.bool(forKey: AudioStorageKey.enrolled)
    }
}

extension ObserverManager {
    static func liveMicrophonePermission() -> AppGroupMirror.MicrophonePermissionSnapshot {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            .granted
        case .denied:
            .denied
        case .undetermined:
            .undetermined
        @unknown default:
            .undetermined
        }
    }
}

@MainActor
enum ObserverManagerMirrorBridge {
    @discardableResult
    static func handleStateChange(
        _ state: ObserverState,
        mirror: AppGroupMirror,
        microphonePermission: () -> AppGroupMirror.MicrophonePermissionSnapshot = {
            ObserverManager.liveMicrophonePermission()
        },
        controls: any ObserverCaptureControlReloading = ObserverCaptureControlCenterReloader()
    ) -> Result<Void, AppGroupMirror.StorageError> {
        let session: AppGroupMirror.SessionState
        switch state {
        case .active(let activeSession):
            session = .live(mode: activeSession.mode, startedAt: activeSession.startedAt)
        case .idle, .starting, .stopping, .microphoneTaken, .error:
            session = .notLive
        }
        return ObserverCaptureControlMirrorWriter.update(
            session: session,
            microphonePermission: microphonePermission(),
            mirror: mirror,
            controls: controls
        )
    }
}

extension ObserverManager: ObserverSessionControlling {
    var isCaptureActive: Bool {
        switch self.state {
        case .starting, .active:
            true
        case .idle, .stopping, .microphoneTaken, .error:
            false
        }
    }

    var isCaptureStopping: Bool {
        self.state == .stopping
    }

    var currentMirrorSession: AppGroupMirror.SessionState {
        if case .active(let session) = self.state {
            return .live(mode: session.mode, startedAt: session.startedAt)
        }
        return .notLive
    }

    func currentMicrophonePermission() -> AppGroupMirror.MicrophonePermissionSnapshot {
        self.microphonePermissionProvider()
    }

    func startCaptureSession(mode: ObserverMode) async -> Bool {
        switch await self.startSession(mode: mode) {
        case .started, .alreadyRunning:
            true
        case .refused:
            false
        }
    }

    func stopCaptureSession() async -> Bool {
        switch await self.stopSession() {
        case .stopped, .alreadyStopped:
            true
        case .refused:
            false
        }
    }
}

private extension ObserverManager {
    /// Refreshes the App Group freshness timestamp while a session is live without mutating
    /// `@Observable` state or relying on `DayHomeView` remaining mounted.
    func startHeartbeatTask(sessionID: UUID) {
        self.heartbeatTask?.cancel()
        guard let onLiveHeartbeat = self.onLiveHeartbeat else {
            self.heartbeatTask = nil
            return
        }
        self.heartbeatTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var nextDelay = observerLiveHeartbeatPeriod
            while !Task.isCancelled {
                do {
                    try await self.clock.sleep(for: nextDelay)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      case .active(let activeSession) = self.state,
                      activeSession.sessionID == sessionID
                else {
                    return
                }
                let result = await onLiveHeartbeat()
                guard !Task.isCancelled,
                      case .active(let activeSession) = self.state,
                      activeSession.sessionID == sessionID
                else {
                    return
                }
                switch result {
                case .success:
                    nextDelay = observerLiveHeartbeatPeriod
                case .failure:
                    nextDelay = observerLiveHeartbeatRetryPeriod
                }
            }
        }
    }

    /// Counts tap progress for the stall watchdog. A session only ever ends when the
    /// owner stops it: quiet audio never stops a voice memo or a meeting.
    func handleMeter(level: Float, duration: TimeInterval) {
        guard case .active = self.state else { return }
        self.tapProgressCount += 1
        if self.microphoneHoldOpen && self.tapProgressCount != self.interruptionTapProgressSnapshot {
            self.microphoneHoldOpen = false
        }
    }

    func handleEngineFault(_ fault: ObserverEngineFault) async {
        guard case .active = self.state else { return }
        switch fault {
        case .configurationChange:
            self.needsRestart = true
            guard self.interruptionStartedAt == nil else { return }
            let asked = self.captureRequest
            do {
                try await self.recorder.restart()
                self.needsRestart = false
                managerLog.notice("observer: engine restart succeeded")
                self.noteObserverDiagnostic(
                    reason: "observer_configuration_change",
                    detail: JournalEventDetail(configurationRestartSuccesses: 1)
                )
                self.rearmWatchdog()
            } catch {
                guard self.isNewest(asked) else { return }
                managerLog.error("observer: engine restart failed: \(String(describing: error), privacy: .public)")
                self.noteObserverDiagnostic(
                    reason: "observer_configuration_change",
                    detail: JournalEventDetail(configurationRestartFailures: 1)
                )
                let stopOutcome = await self.stopCapture(endReason: .system, terminalState: .error(.audioSessionConflict))
                if stopOutcome == .alreadyStopped {
                    self.state = .error(.audioSessionConflict)
                }
            }
        case .mediaServicesReset:
            managerLog.error("observer: media services reset")
            self.noteObserverDiagnostic(reason: "observer_media_services_reset")
            let stopOutcome = await self.stopCapture(endReason: .system, terminalState: .error(.audioSessionConflict))
            if stopOutcome == .alreadyStopped {
                self.state = .error(.audioSessionConflict)
            }
        }
    }

    func handleInterruption(_ event: ObserverInterruptionEvent) async {
        guard case .active = self.state else { return }
        switch event {
        case .began(let reason):
            managerLog.notice("observer: interruption began")
            self.noteObserverDiagnostic(reason: "observer_interruption_began")
            self.beganReason = reason
            self.interruptionCount += 1
            self.interruptionStartedAt = self.clock.now()
            if reason.holdsMicrophone {
                self.microphoneHoldOpen = true
                self.interruptionTapProgressSnapshot = self.tapProgressCount
            } else {
                self.microphoneHoldOpen = false
            }
            await self.recorder.pause()
            self.armInterruptionDeadline()
            self.watchdogTask?.cancel()
            self.watchdogTask = nil
        case .ended:
            self.interruptionDeadlineTask?.cancel()
            self.interruptionDeadlineTask = nil
            guard self.interruptionStartedAt != nil else { return }
            let started = self.interruptionStartedAt!
            let interruptionDuration = self.clock.now().timeIntervalSince(started)
            managerLog.notice("observer: interruption ended duration=\(interruptionDuration, privacy: .public)")
            self.noteObserverDiagnostic(
                reason: "observer_interruption_ended",
                detail: JournalEventDetail(interruptionDuration: interruptionDuration)
            )
            let rebuild = self.needsRestart
            self.interruptionStartedAt = nil
            let asked = self.captureRequest
            if interruptionDuration <= 60 {
                do {
                    if rebuild {
                        try await self.recorder.restart()
                        self.needsRestart = false
                        managerLog.notice("observer: engine restart succeeded")
                        self.noteObserverDiagnostic(
                            reason: "observer_configuration_change",
                            detail: JournalEventDetail(configurationRestartSuccesses: 1)
                        )
                    } else {
                        try await self.recorder.resume()
                    }
                    self.microphoneHoldOpen = false
                    self.beganReason = nil
                    self.rearmWatchdog()
                    self.startWatchdogTask()
                } catch {
                    guard self.isNewest(asked) else { return }
                    if rebuild {
                        self.noteObserverDiagnostic(
                            reason: "observer_configuration_change",
                            detail: JournalEventDetail(configurationRestartFailures: 1)
                        )
                    }
                    managerLog.error("observer: resume after interruption failed: \(String(describing: error), privacy: .public)")
                    await self.endCaptureForInterruption(error: error)
                }
            } else {
                await self.endCaptureForInterruption(error: nil)
            }
        }
    }

    /// What a resume or a restart is asked under. The recorder may keep it waiting.
    private var captureRequest: [Int] { [self.startGeneration, self.interruptionCount] }

    /// Whether nothing newer came since: a stop, a new session, or another interruption, over by now or not. Whatever
    /// did decides what happens next.
    private func isNewest(_ request: [Int]) -> Bool {
        guard case .active = self.state else { return false }
        return request == self.captureRequest
    }

    func armInterruptionDeadline() {
        self.interruptionDeadlineTask?.cancel()
        self.interruptionDeadlineTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: .seconds(60))
            } catch {
                return
            }
            guard !Task.isCancelled, self.interruptionStartedAt != nil else { return }
            managerLog.error("observer: interruption end never delivered")
            self.noteObserverDiagnostic(reason: "observer_interruption_end_never_delivered")
            await self.endCaptureForInterruption(error: nil)
        }
    }

    private static func isClassifiedMicrophoneTakenError(_ error: Error) -> Bool {
        let code = (error as NSError).code
        return code == AVAudioSession.ErrorCode.insufficientPriority.rawValue
            || code == AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue
            || code == AVAudioSession.ErrorCode.cannotStartRecording.rawValue
    }

    private func endCaptureForInterruption(error: Error?) async {
        let holds = self.beganReason?.holdsMicrophone ?? false
        let entersPause: Bool
        if holds {
            if let error {
                entersPause = Self.isClassifiedMicrophoneTakenError(error)
            } else {
                entersPause = true
            }
        } else {
            entersPause = false
        }

        let terminalState: ObserverState = entersPause ? .microphoneTaken : .error(.audioSessionConflict)
        let stopOutcome = await self.stopCapture(endReason: .system, terminalState: terminalState)
        if stopOutcome == .alreadyStopped {
            self.state = terminalState
        }
    }

    func startWatchdogTask() {
        self.watchdogTask?.cancel()
        self.watchdogTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    try await self.clock.sleep(for: observerWatchdogTickPeriod)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                if await self.watchdogTick() {
                    return
                }
            }
        }
    }

    func watchdogTick() async -> Bool {
        guard case .active = self.state, self.interruptionStartedAt == nil else {
            self.watchdogStrikes = 0
            self.watchdogAnchorCount = self.tapProgressCount
            return false
        }
        if self.tapProgressCount != self.watchdogAnchorCount {
            self.watchdogAnchorCount = self.tapProgressCount
            self.watchdogStrikes = 0
            return false
        }
        self.watchdogStrikes += 1
        if self.watchdogStrikes >= observerWatchdogStrikeLimit {
            managerLog.error("observer: tap-write stall — stopping")
            self.noteObserverDiagnostic(reason: "observer_tap_write_stall")
            let stopOutcome = await self.stopCapture(endReason: .system, terminalState: .error(.audioSessionConflict))
            if stopOutcome == .alreadyStopped {
                self.state = .error(.audioSessionConflict)
            }
            return true
        }
        return false
    }

    func rearmWatchdog() {
        self.watchdogStrikes = 0
        self.watchdogAnchorCount = self.tapProgressCount
    }

    func cancelTasks() {
        self.heartbeatTask?.cancel()
        self.heartbeatTask = nil
        self.watchdogTask?.cancel()
        self.watchdogTask = nil
        self.interruptionDeadlineTask?.cancel()
        self.interruptionDeadlineTask = nil
    }

    private func noteObserverDiagnostic(reason: String, detail: JournalEventDetail? = nil) {
        self.diagnosticLog?.append(category: .diagnostics, message: reason, detail: reason)
        let events = self.journalEvents
        let now = self.clock.now()
        Task.detached {
            do {
                try events.recordDiagnostic(
                    segmentID: nil,
                    source: .audio,
                    reason: reason,
                    captureAt: nil,
                    now: now,
                    detail: detail
                )
            } catch {
                Logger(subsystem: "app.solstone.swift", category: "observer")
                    .error("observer diagnostic record failed reason=\(reason, privacy: .public)")
            }
        }
    }

    func handlePhoneAudioFault(_ fault: PhoneAudioWriterFault) async {
        if case .starting = self.state,
           fault.sessionID == self.startingSessionID,
           fault.segmentID == self.startingSegmentID {
            managerLog.error("observer: starting writer faulted: \(fault.reason, privacy: .public)")
            self.diagnosticLog?.append(category: .diagnostics, message: fault.reason, detail: fault.reason)
            self.startGeneration &+= 1
            self.startingSessionID = nil
            self.startingSegmentID = nil
            await self.releaseFailedAudioStart(true)
            self.state = .error(.unavailable(reason: AppStrings.ios_observer_audioinputunavailable()))
            return
        }

        guard case .active(let session) = self.state,
              fault.sessionID == session.sessionID,
              fault.segmentID == self.currentSegmentID else {
            managerLog.info("observer: ignoring stale audio writer fault")
            return
        }

        managerLog.error("observer: active writer faulted: \(fault.reason, privacy: .public)")
        self.diagnosticLog?.append(category: .diagnostics, message: fault.reason, detail: fault.reason)
        let terminalError: ObserverState = .error(.unavailable(reason: AppStrings.ios_observer_audioinputunavailable()))
        let stopOutcome = await self.stopCapture(endReason: .system, terminalState: terminalError)
        if stopOutcome == .alreadyStopped {
            self.state = terminalError
        }
    }

    func notifySustainingBackgroundIfNeeded() {
        let current = self.isSustainingBackground
        guard current != self.lastReportedSustainingBackground else { return }
        self.lastReportedSustainingBackground = current
        self.onSustainingBackgroundChanged?(current)
    }

    func notifySessionStateChangedIfNeeded(from oldValue: ObserverState) {
        switch self.state {
        case .active(let session):
            guard self.lastPublishedLiveSession != session else { return }
            self.lastPublishedLiveSession = session
            self.onSessionStateChanged?(self.state)
        case .starting, .stopping:
            break
        case .idle, .microphoneTaken:
            guard self.lastPublishedLiveSession != nil else { return }
            self.lastPublishedLiveSession = nil
            self.onSessionStateChanged?(self.state)
        case .error(let error):
            let wasLive = self.lastPublishedLiveSession != nil
            self.lastPublishedLiveSession = nil
            if wasLive || (error == .permissionDenied && oldValue != self.state) {
                self.onSessionStateChanged?(self.state)
            }
        }
    }

    func awaitInFlightStop() async -> ObserverStopOutcome {
        await withCheckedContinuation { continuation in
            self.stopCompletionWaiters.append(continuation)
        }
    }

    func resumeStopCompletionWaiters(with outcome: ObserverStopOutcome) {
        guard !self.stopCompletionWaiters.isEmpty else { return }
        let waiters = self.stopCompletionWaiters
        self.stopCompletionWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: outcome)
        }
    }

    func resetRuntime() {
        self.cancelTasks()
        self.microphoneHoldOpen = false
        self.beganReason = nil
        self.interruptionTapProgressSnapshot = 0
        self.interruptionStartedAt = nil
        self.currentSessionID = nil
        self.currentSegmentID = nil
        self.startingSessionID = nil
        self.startingSegmentID = nil
        self.needsRestart = false
        self.tapProgressCount = 0
        self.watchdogAnchorCount = 0
        self.watchdogStrikes = 0
    }

    func isCurrentStart(_ generation: Int) -> Bool {
        generation == self.startGeneration
    }

    /// Release a start that failed after the engine had already opened a segment. Stopping the
    /// recorder closes the writer and the audio session; handing its chunk to the engine resolves
    /// the segment, so nothing is left holding one that will never be finished.
    private func releaseFailedAudioStart(_ didOpenAudioSegment: Bool) async {
        guard didOpenAudioSegment else { return }
        _ = await self.stopRecorder()
    }

    /// Closes the recorder and hands its clip to the segment engine, which no-ops when it owns no audio.
    private func stopRecorder() async -> ObserverError? {
        var finalized: ObserverRecordedChunk?
        var failure: ObserverError?
        do {
            finalized = try await self.recorder.stop()
        } catch {
            failure = error as? ObserverError ?? Self.observerError(from: error)
        }
        if self.segmentChangeCount == 0 {
            await self.mobileSegmentEngine.stopAudio(finalized: finalized)
        } else {
            // A segment change that is still in progress now has the clip, and the engine closes both segments itself.
            await self.mobileSegmentEngine.finishSegment()
        }
        return failure
    }
}

extension ObserverManager {
    nonisolated static func observerError(from error: Error) -> ObserverError {
        if let observerError = error as? ObserverError {
            return observerError
        }
        managerLog.error("observer operation failed: \(String(describing: error), privacy: .public)")
        return .unavailable(reason: SourceVocabulary.audioAttentionNotRunning)
    }

    static func segmentString(for date: Date, durationSeconds: Double) -> String {
        ChunkSidecar.segmentString(for: date, durationSeconds: durationSeconds)
    }
}
