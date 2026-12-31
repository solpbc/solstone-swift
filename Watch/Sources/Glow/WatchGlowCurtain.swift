// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os
import SwiftUI
import WatchKit

private let watchGlowControllerLog = Logger(subsystem: "app.solstone.swift", category: "watch-glow")

nonisolated enum WatchHomeScrollPhase: Equatable, Sendable {
    case idle
    case interacting
    case decelerating
    case animating
}

/// Guards upward top-edge Digital Crown entry so cancelled finger pull-downs and upward
/// momentum return-scrolls from `watchHome.panel` never launch Glow unexpectedly.
nonisolated struct WatchHomeTopOverscrollGate: Sendable {
    static let triggerThreshold: CGFloat = 14

    private(set) var isAtTop = true
    private(set) var settledAtTop = true
    private(set) var phase: WatchHomeScrollPhase = .idle
    private(set) var suppressUntilSettled = false

    mutating func suppressAfterFingerDrag() {
        self.suppressUntilSettled = true
    }

    mutating func updatePhase(_ nextPhase: WatchHomeScrollPhase, relativeOffset: CGFloat) {
        self.phase = nextPhase
        self.updatePositionState(relativeOffset: relativeOffset)
    }

    /// Updates scroll offset and returns `true` only when an active user-driven upward
    /// scroll began while settled at the top of Home and crossed the overscroll trigger.
    mutating func updateOffset(_ relativeOffset: CGFloat, isTouching: Bool) -> Bool {
        self.updatePositionState(relativeOffset: relativeOffset)
        guard !isTouching,
              self.phase == .interacting,
              self.settledAtTop,
              !self.suppressUntilSettled,
              relativeOffset <= -Self.triggerThreshold
        else { return false }
        self.suppressUntilSettled = true
        return true
    }

    private mutating func updatePositionState(relativeOffset: CGFloat) {
        self.isAtTop = relativeOffset <= 2
        if relativeOffset > 4 {
            self.settledAtTop = false
        }
        if self.phase == .idle && relativeOffset >= -1 && relativeOffset <= 2 {
            self.settledAtTop = true
            self.suppressUntilSettled = false
        }
    }
}

/// Coordinates Watch Glow lifecycle, the last-used mode, first-use guide gating, race-safe
/// ordinary-capture handoff, per-window note tracking, rollover, and owner error surfacing.
@MainActor
@Observable
final class WatchGlowController {
    static let lastModeKey = "watch.glow.lastMode"
    /// How long after a wake the screen still counts as waking, so the tap that woke it does nothing else.
    @ObservationIgnored var wakeGrace = Duration.milliseconds(700)

    var motion = WatchGlowCurtainMotion()
    /// Always the drawing picked on the iPhone.
    private(set) var scene = WatchGlowScene.stars
    /// True while the screen is dimmed and for a moment after it wakes.
    private(set) var ignoresTouches = false
    private(set) var isSessionOpen = false
    private(set) var showingGuide = false
    private(set) var guideIsReplay = false
    @ObservationIgnored private var startsWhenGuideLeaves = false
    private(set) var voiceAvailable = false
    private(set) var micPillState: WatchGlowMicPillState?
    var showingDeniedHelp = false
    private(set) var isVoicePaper = false
    @ObservationIgnored let liveSignal = WatchGlowLiveSignal()
    var signal: WatchGlowVoiceSignal {
        get { self.liveSignal.value }
        set {
            self.liveSignal.value = newValue
            if self.isVoicePaper != newValue.paper {
                self.isVoicePaper = newValue.paper
            }
        }
    }
    private(set) var previewPaper = false
    private(set) var began = Date()
    var activeErrorMessage: String?

    let taps: WatchGlowTapSession
    let recorder: WatchGlowAudioRecorder
    let wordsStore: WatchGlowWordsStore
    let outbox: WatchGlowOutbox
    let wristMonitor: WatchGlowWristMonitor

    @ObservationIgnored private let captureModel: WatchCaptureModel
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private let monotonicSeconds: @Sendable () -> Double
    @ObservationIgnored private let playHaptic: @MainActor (WKHapticType) -> Void

    @ObservationIgnored private var openGeneration: UInt64 = 0
    @ObservationIgnored private var voiceStartGeneration: UInt64 = 0
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var awaitingHoldGeneration: UInt64?
    @ObservationIgnored private var inheritedWasCaptureActive = false
    @ObservationIgnored private var hasActiveHold = false
    @ObservationIgnored private var wasCaptureActive = false
    @ObservationIgnored private var closedInForeground = true
    @ObservationIgnored private var activeSessionID: String?
    @ObservationIgnored private var noteIDsByWindow: [Int: [String]] = [:]
    @ObservationIgnored private var hasSavedNote = false
    @ObservationIgnored private var saidStorageIsFull = false
    @ObservationIgnored private var lastNoteAtMsByWindow: [Int: Int] = [:]
    @ObservationIgnored private var onsetCounter = 0
    @ObservationIgnored private var lastTouchAt = 0.0
    @ObservationIgnored private var wakeTask: Task<Void, Never>?

    init(
        captureModel: WatchCaptureModel,
        wordsStore: WatchGlowWordsStore,
        outbox: WatchGlowOutbox,
        recorder: WatchGlowAudioRecorder? = nil,
        wristMonitor: WatchGlowWristMonitor = WatchGlowWristMonitor(),
        catalogue: WatchGlowQuickNotes? = nil,
        defaults: UserDefaults = .standard,
        clock: any ObserverClock = SystemObserverClock(),
        monotonicSeconds: @escaping @Sendable () -> Double = WatchCaptureMonotonicClock.seconds,
        playHaptic: @escaping @MainActor (WKHapticType) -> Void = { WKInterfaceDevice.current().play($0) }
    ) {
        self.captureModel = captureModel
        self.wordsStore = wordsStore
        self.outbox = outbox
        self.recorder = recorder ?? WatchGlowAudioRecorder(
            outbox: outbox,
            clock: clock,
            monotonicSeconds: monotonicSeconds
        )
        self.wristMonitor = wristMonitor
        self.defaults = defaults
        self.clock = clock
        self.monotonicSeconds = monotonicSeconds
        self.playHaptic = playHaptic
        self.taps = WatchGlowTapSession(catalogue: catalogue, wordsStore: wordsStore)
    }

    var guideSeen: Bool {
        get { self.defaults.bool(forKey: WatchGlowWordsStore.guideSeenKey) }
        set { self.defaults.set(newValue, forKey: WatchGlowWordsStore.guideSeenKey) }
    }

    /// The mode the owner last chose. A microphone that is denied or lost also shows the notes,
    /// but that isn't a choice, so it never changes this.
    private var opensInTapMode: Bool {
        get { self.defaults.string(forKey: Self.lastModeKey) == "tap" }
        set { self.defaults.set(newValue ? "tap" : "voice", forKey: Self.lastModeKey) }
    }

    var isPresented: Bool {
        self.motion.open || self.showingGuide
    }

    func usePickedScene(_ picked: String?) {
        let next = WatchGlowScene(picked: picked)
        if self.scene != next { self.scene = next }
    }

    /// The owner is touching the watch, so they are looking at it.
    func noteOwnerTouch() {
        self.lastTouchAt = self.monotonicSeconds()
        self.wristMonitor.markViewing()
    }

    var reveal: Double {
        max(0, self.motion.position)
    }

    /// Opens Watch Glow immediately (e.g. VoiceOver `open a glow`, upward top-edge Crown, or debug launch).
    func openFromHome() {
        guard !self.isPresented else { return }
        self.preparePreviewForReveal()
        self.motion.openNow(at: self.monotonicSeconds())
        self.handleOpenStateTransition(opened: true)
    }

    /// Opens the read-only guide replay from Home's below-the-fold details panel (night, mic OFF).
    func openGuideReplay() {
        guard !self.isPresented else { return }
        self.began = self.clock.now()
        self.previewPaper = false
        self.signal = .silentNight
        self.showingGuide = true
        self.guideIsReplay = true
        self.motion.openNow(at: self.monotonicSeconds())
        self.noteOwnerTouch()
        self.wristMonitor.start { [weak self] in
            self?.close(isForeground: false, animated: false)
        }
    }

    /// Updates curtain motion from a finger drag or Digital Crown turn, handling open/close edges.
    func updateMotion(_ change: (inout WatchGlowCurtainMotion) -> Void) {
        let before = self.motion
        change(&self.motion)
        if !before.open && before.position <= 0 && self.motion.position > 0 {
            self.preparePreviewForReveal()
        }
        guard self.motion.open != before.open else { return }
        self.handleOpenStateTransition(opened: self.motion.open)
    }

    /// Owner tapped `got it` on the guide card.
    func confirmGuide() {
        guard self.showingGuide, !self.ignoresTouches else { return }
        self.noteOwnerTouch()
        if self.guideIsReplay {
            self.close(isForeground: true, animated: true)
            return
        }
        self.guideSeen = true
        self.guideIsReplay = false
        self.startsWhenGuideLeaves = true
        self.showingGuide = false
    }

    /// The guide has left the screen. Only now can the owner see the paper that says the
    /// microphone is on, so only now does it open.
    func guideDidLeave() {
        guard self.startsWhenGuideLeaves else { return }
        self.startsWhenGuideLeaves = false
        guard self.motion.open else { return }
        self.startLiveCaptureSession()
    }

    /// A tap on the drawing in voice mode. The tap that woke the screen does nothing else.
    func voiceTapped(at point: CGPoint, inTheMiddle: Bool) {
        guard !self.ignoresTouches else { return }
        self.noteOwnerTouch()
        self.taps.ripple(at: point, time: self.monotonicSeconds())
        if inTheMiddle { self.enterTapMode() }
    }

    /// Switches from voice mode to tap mode (center tap or VoiceOver action).
    func enterTapMode() {
        guard self.isSessionOpen, !self.showingGuide, !self.taps.active else { return }
        self.opensInTapMode = true
        self.voiceStartGeneration &+= 1
        self.recorder.pauseForTapMode()
        self.signal = .silentNight
        self.previewPaper = false
        self.taps.enter()
        self.playHaptic(.click)
    }

    /// Returns from tap mode to voice mode when the microphone is still available.
    func returnToVoice() {
        guard self.isSessionOpen, !self.showingGuide, self.taps.active, self.voiceAvailable else { return }
        self.opensInTapMode = false
        let generation = self.openGeneration
        self.voiceStartGeneration &+= 1
        let voiceGen = self.voiceStartGeneration
        self.taps.leave()
        self.previewPaper = true
        self.playHaptic(.click)
        self.openTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.openGeneration == generation,
                  self.voiceStartGeneration == voiceGen,
                  self.isSessionOpen,
                  !self.taps.active
            else { return }
            let audioState = await self.recorder.startVoice()
            guard self.openGeneration == generation, self.isSessionOpen else {
                return
            }
            if self.taps.active || self.voiceStartGeneration != voiceGen {
                if audioState == .listening {
                    self.recorder.pauseForTapMode()
                    self.signal = .silentNight
                    self.previewPaper = false
                    self.voiceAvailable = true
                } else {
                    self.applyAudioStateAfterStart(audioState)
                }
                return
            }
            self.applyAudioStateAfterStart(audioState)
        }
    }

    /// Enqueues a tapped note into the current window, rolling over cleanly at 5 min, midnight,
    /// or the 256-note per-window ceiling.
    @discardableResult
    func recordTappedNote(_ selection: WatchGlowTapSelection) -> WatchGlowTappedNoteEnvelope? {
        guard self.isSessionOpen, let sessionID = self.activeSessionID else { return nil }
        let now = self.clock.now()
        _ = self.recorder.rollWindowIfNeeded(at: now, force: false)
        var windowIndex = self.recorder.currentWindowIndex
        if (self.noteIDsByWindow[windowIndex]?.count ?? 0) >= WatchGlowRelayValidator.maxNotesPerWindow {
            _ = self.recorder.rollWindowIfNeeded(at: now, force: true)
            windowIndex = self.recorder.currentWindowIndex
        }
        let openedAt = self.recorder.currentWindowOpenedAt
            ?? WatchGlowRelayValidator.timestampString(from: now)
        let rawAtMs = self.recorder.currentWindowElapsedMs()
        let prevAtMs = self.lastNoteAtMsByWindow[windowIndex] ?? 0
        let atMs = min(WatchGlowRelayValidator.maxWindowDurationMs, max(prevAtMs, rawAtMs))
        let noteID = UUID().uuidString.lowercased()
        let envelope = WatchGlowTappedNoteEnvelope(
            id: noteID,
            sessionID: sessionID,
            windowIndex: windowIndex,
            openedAt: openedAt,
            tappedAt: WatchGlowRelayValidator.timestampString(from: now),
            atMs: atMs,
            text: selection.text,
            category: selection.category,
            parts: selection.parts,
            word: selection.word,
            viaRecent: selection.viaRecent
        )
        do {
            try self.outbox.enqueueNote(envelope)
            self.hasSavedNote = true
            self.noteIDsByWindow[windowIndex, default: []].append(noteID)
            self.lastNoteAtMsByWindow[windowIndex] = atMs
            return envelope
        } catch {
            watchGlowControllerLog.error("watch glow note enqueue failed: \(String(describing: error), privacy: .public)")
            self.reportStorageError(error, lost: true)
            return nil
        }
    }

    /// Closes Watch Glow cleanly from swipe-up, reverse Crown, wrist-down, withdrawal, or backgrounding.
    func close(isForeground: Bool, animated: Bool) {
        self.closedInForeground = isForeground
        self.openGeneration &+= 1
        self.voiceStartGeneration &+= 1
        let wasSessionOpen = self.isSessionOpen
        let wasGuide = self.showingGuide
        self.isSessionOpen = false
        self.showingGuide = false
        self.startsWhenGuideLeaves = false
        self.guideIsReplay = false
        self.wristMonitor.stop()
        self.signal = .silentNight
        self.previewPaper = false
        self.micPillState = nil
        self.showingDeniedHelp = false
        self.taps.endGlow()

        if animated {
            self.motion.closeAnimated(at: self.monotonicSeconds())
        } else {
            self.motion.resetClosed()
        }

        guard wasSessionOpen else {
            if wasGuide {
                self.activeSessionID = nil
            }
            return
        }

        if self.awaitingHoldGeneration != nil {
            // Let `openTask`'s post-await stale-generation check issue the single `releaseGlow`
            // with the real `wasActive` returned by `holdForGlow()` (or pass it to a newer open).
            return
        }

        let closingWindow = self.recorder.currentWindowIndex
        let expectedNoteIDs = self.consumeNoteIDs(forWindow: closingWindow)
        _ = self.recorder.closeSession(expectedNoteIDs: expectedNoteIDs, now: self.clock.now())
        self.activeSessionID = nil
        self.noteIDsByWindow = [:]
        self.lastNoteAtMsByWindow = [:]

        if self.hasActiveHold {
            let shouldResume = self.wasCaptureActive || self.inheritedWasCaptureActive
            self.hasActiveHold = false
            self.wasCaptureActive = false
            self.inheritedWasCaptureActive = false
            self.captureModel.releaseGlow(shouldResume: shouldResume, isForeground: isForeground)
        }
    }

    func reportOpenFailure() {
        self.activeErrorMessage = AppStrings.ios_glow_state_openfailed()
        self.close(isForeground: true, animated: false)
    }

    /// Tries again to queue what was said in an earlier glow and couldn't be saved.
    func retryUnsavedVoice() {
        self.recorder.retryUnsavedPieces()
    }

    /// `lost` is false when what couldn't be saved is kept and will be tried again. The owner hears
    /// about that only when storage is full, which is theirs to fix, and once in a glow.
    func reportStorageError(_ error: any Error, lost: Bool) {
        let nsError = error as NSError
        let isOutOfSpace = (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError)
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC))
            || nsError.userInfo[NSUnderlyingErrorKey].flatMap { ($0 as? NSError) }.map {
                ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC))
                    || ($0.domain == NSCocoaErrorDomain && $0.code == NSFileWriteOutOfSpaceError)
            } == true
        if isOutOfSpace {
            guard lost || !self.saidStorageIsFull else { return }
            self.saidStorageIsFull = true
            self.activeErrorMessage = self.hasSavedNote || self.recorder.hasSavedVoice
                ? AppStrings.ios_glow_watch_state_savefailed_storagefull()
                : AppStrings.ios_glow_state_savefailed_storagefull()
        } else if lost {
            self.activeErrorMessage = AppStrings.ios_glow_state_savefailed_generic()
        }
    }

    /// The screen dims when the wrist drops, when a hand covers the watch, and when nobody has
    /// touched it for a while. The first two end the glow; the last one doesn't.
    func handleLuminanceReducedChanged(_ reducedLuminance: Bool) {
        self.wakeTask?.cancel()
        if reducedLuminance {
            self.ignoresTouches = true
            guard self.isPresented else { return }
            self.wristMonitor.checkOnDim(secondsSinceTouch: self.monotonicSeconds() - self.lastTouchAt)
        } else {
            self.noteOwnerTouch()
            self.wakeTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: self?.wakeGrace ?? .zero) } catch { return }
                self?.ignoresTouches = false
            }
        }
    }

    func waitForOpenTaskForTesting() async {
        await self.openTask?.value
    }

    func waitForWakeForTesting() async {
        await self.wakeTask?.value
    }

    func queuedNoteIDs(forWindow windowIndex: Int) -> [String] {
        self.noteIDsByWindow[windowIndex] ?? []
    }

    private func preparePreviewForReveal() {
        self.began = self.clock.now()
        // Paper means the microphone is about to listen, so a glow that opens on the notes stays on night.
        self.previewPaper = self.guideSeen && !self.opensInTapMode
    }

    private func handleOpenStateTransition(opened: Bool) {
        if opened {
            self.noteOwnerTouch()
            self.began = self.clock.now()
            self.playHaptic(.click)
            if !self.guideSeen {
                // First-use card stays on night with mic OFF and NEVER calls holdForGlow().
                self.showingGuide = true
                self.guideIsReplay = false
                self.previewPaper = false
                self.signal = .silentNight
                self.wristMonitor.start { [weak self] in
                    self?.close(isForeground: false, animated: false)
                }
            } else {
                self.startLiveCaptureSession()
            }
        } else {
            self.close(isForeground: true, animated: false)
        }
    }

    private func startLiveCaptureSession() {
        self.openGeneration &+= 1
        let generation = self.openGeneration
        self.isSessionOpen = true
        self.closedInForeground = true
        self.hasSavedNote = false
        self.saidStorageIsFull = false
        self.noteIDsByWindow = [:]
        self.lastNoteAtMsByWindow = [:]
        self.micPillState = nil
        self.showingDeniedHelp = false
        self.voiceAvailable = false
        self.signal = .silentNight
        self.previewPaper = !self.opensInTapMode
        self.taps.syncWithWordsStore()
        if self.opensInTapMode {
            // Already in tap mode when the hold below resolves, so the microphone never opens.
            self.taps.enter()
        }

        let sessionID = UUID().uuidString.lowercased()
        self.activeSessionID = sessionID

        self.recorder.consumeWindowNoteIDs = { [weak self] closingWindowIndex in
            self?.consumeNoteIDs(forWindow: closingWindowIndex) ?? []
        }
        self.recorder.onLevel = { [weak self] level in
            self?.handleAudioLevel(level)
        }
        self.recorder.onStorageError = { [weak self] error, lost in
            self?.reportStorageError(error, lost: lost)
        }
        self.recorder.onStateChanged = { [weak self] state in
            self?.handleRecorderStateChanged(state)
        }
        self.wristMonitor.start { [weak self] in
            self?.close(isForeground: false, animated: false)
        }

        self.voiceStartGeneration &+= 1
        let voiceGen = self.voiceStartGeneration
        self.awaitingHoldGeneration = generation
        self.openTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let wasActive = await self.captureModel.holdForGlow()
            if self.awaitingHoldGeneration == generation {
                self.awaitingHoldGeneration = nil
            }
            guard self.openGeneration == generation, self.isSessionOpen else {
                // If a newer Glow open generation now owns or awaits the hold, pass `wasActive`
                // forward instead of releasing the hold underneath it.
                if self.awaitingHoldGeneration != nil || self.hasActiveHold {
                    self.inheritedWasCaptureActive = self.inheritedWasCaptureActive || wasActive
                } else {
                    let shouldResume = wasActive || self.inheritedWasCaptureActive
                    self.inheritedWasCaptureActive = false
                    self.captureModel.releaseGlow(shouldResume: shouldResume, isForeground: self.closedInForeground)
                }
                return
            }
            self.hasActiveHold = true
            self.wasCaptureActive = wasActive || self.inheritedWasCaptureActive
            self.inheritedWasCaptureActive = false
            self.recorder.openSession(sessionID: sessionID, openedAt: self.clock.now())
            if self.taps.active || self.voiceStartGeneration != voiceGen {
                // Owner already entered tap mode while holdForGlow() awaited: never open the mic.
                self.signal = .silentNight
                self.previewPaper = false
                if self.recorder.currentPermissionStatus == .denied {
                    self.voiceAvailable = false
                    self.micPillState = .denied
                } else {
                    self.voiceAvailable = true
                }
                return
            }
            let audioState = await self.recorder.startVoice()
            guard self.openGeneration == generation, self.isSessionOpen else {
                return
            }
            if self.taps.active || self.voiceStartGeneration != voiceGen {
                if audioState == .listening {
                    self.recorder.pauseForTapMode()
                    self.signal = .silentNight
                    self.previewPaper = false
                    self.voiceAvailable = true
                } else {
                    self.applyAudioStateAfterStart(audioState)
                }
                return
            }
            self.applyAudioStateAfterStart(audioState)
        }
    }

    private func applyAudioStateAfterStart(_ state: WatchGlowAudioState) {
        switch state {
        case .listening:
            self.voiceAvailable = true
            self.micPillState = nil
            self.showingDeniedHelp = false
            self.previewPaper = true
            self.signal = WatchGlowVoiceSignal(paper: true, level: 0, onsetSeq: self.onsetCounter)
        case .denied:
            self.voiceAvailable = false
            self.micPillState = .denied
            self.previewPaper = false
            self.signal = .silentNight
            self.taps.enter()
        case .unavailable:
            self.voiceAvailable = false
            self.micPillState = .unavailable
            self.previewPaper = false
            self.signal = .silentNight
            self.taps.enter()
        case .lost:
            self.handleMicrophoneLostTransition()
        case .idle, .pausedForTap:
            break
        }
    }

    private func handleRecorderStateChanged(_ state: WatchGlowAudioState) {
        guard self.isSessionOpen else { return }
        if state == .lost {
            self.handleMicrophoneLostTransition()
        }
    }

    private func handleMicrophoneLostTransition() {
        self.voiceAvailable = false
        self.micPillState = .lost
        self.previewPaper = false
        self.signal = .silentNight
        if !self.taps.active {
            self.taps.enter()
        }
    }

    private func handleAudioLevel(_ level: WatchGlowAudioLevel) {
        guard self.isSessionOpen, !self.taps.active, self.recorder.state == .listening else { return }
        if level.onset {
            self.onsetCounter &+= 1
        }
        self.signal = WatchGlowVoiceSignal(
            paper: true,
            level: level.level,
            onsetSeq: self.onsetCounter
        )
    }

    private func consumeNoteIDs(forWindow windowIndex: Int) -> [String] {
        let ids = self.noteIDsByWindow.removeValue(forKey: windowIndex) ?? []
        self.lastNoteAtMsByWindow.removeValue(forKey: windowIndex)
        return ids
    }
}

/// Hosts Watch Glow above the permanently mounted `WatchSunArcRoot` without ever unmounting
/// `WatchSunArcBackground` or `WatchSceneLifecycleObserver`.
struct WatchGlowCurtain<HomeContent: View>: View {
    let controller: WatchGlowController
    let watchGlowSupported: Bool
    @ViewBuilder let homeContent: (
        _ onOpenGlow: @escaping () -> Void,
        _ onShowGuide: @escaping () -> Void,
        _ onScrollPhaseChanged: @escaping (WatchHomeScrollPhase, CGFloat) -> Void,
        _ onScrollOffsetChanged: @escaping (CGFloat) -> Void
    ) -> HomeContent

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var overscrollGate = WatchHomeTopOverscrollGate()
    @State private var crown = 0.0
    @State private var previousCrown = 0.0
    @State private var dragActiveFromHome = false
    @GestureState private var pulling = false
    @GestureState private var closing = false
    @FocusState private var crownFocused: Bool

    private var interactive: Bool { self.scenePhase != .background }
    private var touching: Bool { self.pulling || self.closing }

    var body: some View {
        // Glow draws edge to edge, so the inner reader ignores the safe area. Home doesn't: it gets
        // these insets back, which keep its control off the bottom edge and its text off the clock.
        GeometryReader { safeArea in
            self.curtain(homeInsets: safeArea.safeAreaInsets)
        }
    }

    private func curtain(homeInsets: EdgeInsets) -> some View {
        GeometryReader { box in
            let height = max(1, box.size.height)
            let reveal = self.controller.reveal
            let showingStage = self.controller.isPresented || (self.watchGlowSupported && reveal > 0)
            let noteFitsSMILe = !self.reducedMotion && !self.typeSize.isAccessibilitySize
                && (self.controller.taps.confirmation.map { WatchSmileNoteLayout.fitsInSMILe($0, size: box.size) } ?? true)
            let takeCrownFocus = showingStage && !self.controller.taps.active && !self.controller.showingGuide

            ZStack {
                if showingStage {
                    WatchGlowStageView(
                        scene: self.controller.scene,
                        liveSignal: self.controller.liveSignal,
                        isVoicePaper: self.controller.isVoicePaper,
                        previewPaper: self.controller.previewPaper,
                        taps: self.controller.taps.waves,
                        choosing: self.controller.taps.active || self.controller.showingGuide,
                        note: self.controller.taps.confirmation,
                        noteSeq: self.controller.taps.noteSeq,
                        noteUsesSMILe: noteFitsSMILe,
                        began: self.controller.began,
                        running: self.interactive && showingStage,
                        dim: self.isLuminanceReduced,
                        reduced: self.reducedMotion,
                        wordsProvider: { [wordsStore = self.controller.wordsStore] in
                            wordsStore.allWords.map(\.word)
                        },
                        onOpenFailure: {
                            self.controller.reportOpenFailure()
                        }
                    )
                    .accessibilityHidden(true)
                }

                // Keep WatchSunArcRoot mounted unconditionally so WatchSunArcBackground never
                // unmounts or flickers black across Glow open/close transitions.
                self.homeContent(
                    { self.controller.openFromHome() },
                    { self.controller.openGuideReplay() },
                    { phase, relativeOffset in
                        self.overscrollGate.updatePhase(phase, relativeOffset: relativeOffset)
                    },
                    { relativeOffset in
                        let triggered = self.overscrollGate.updateOffset(
                            relativeOffset,
                            isTouching: self.touching || self.dragActiveFromHome
                        )
                        guard triggered,
                              self.watchGlowSupported,
                              self.interactive,
                              !self.controller.isPresented,
                              self.controller.reveal == 0
                        else { return }
                        self.controller.openFromHome()
                    }
                )
                .safeAreaPadding(homeInsets)
                .frame(width: box.size.width, height: height, alignment: .top)
                // Home stays mounted under an open glow. Disabled, its scroll view lets go of the
                // Digital Crown, so the list or the guide on top can scroll with it.
                .disabled(reveal >= 1)
                .offset(y: self.reducedMotion ? 0 : reveal * height)
                .opacity(reveal >= 1 ? 0 : (self.reducedMotion ? 1 - reveal : 1))
                .allowsHitTesting(!self.controller.isPresented && reveal == 0)
                .accessibilityHidden(self.controller.isPresented)

                if self.controller.isSessionOpen && !self.controller.showingGuide && !self.controller.taps.active {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { point in
                            guard self.interactive else { return }
                            self.controller.voiceTapped(
                                at: point,
                                inTheMiddle: hypot(point.x / box.size.width - 0.5, point.y / height - 0.5) < 0.32
                            )
                        }
                        .accessibilityElement()
                        .accessibilityLabel(AppStrings.ios_glow_watch_mode_tap_a11y())
                        .accessibilityIdentifier("watchGlow.voice")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { self.controller.enterTapMode() }
                        .accessibilityAction(named: AppStrings.ios_glow_close_a11y()) {
                            self.controller.close(isForeground: true, animated: true)
                        }
                }
            }
            .frame(width: box.size.width, height: height)
            .clipped()
            .contentShape(Rectangle())
            // Keep `.focusable(false)` while closed so WatchHomeView's ScrollView keeps native Crown scrolling.
            .focusable(takeCrownFocus)
            .focused(self.$crownFocused)
            .digitalCrownRotation(
                self.$crown,
                from: -10_000,
                through: 10_000,
                sensitivity: .low,
                isContinuous: true,
                isHapticFeedbackEnabled: false,
                onChange: { event in
                    self.handleCrownTurn(event)
                },
                onIdle: {
                    self.controller.motion.idle()
                }
            )
            .digitalCrownAccessory(.hidden)
            .simultaneousGesture(self.homePullDownGesture(height: height))
            .simultaneousGesture(self.closeSwipeGesture(height: height))
            .overlay(alignment: .top) {
                if self.controller.taps.active {
                    WatchGlowTapPanel(
                        session: self.controller.taps,
                        size: box.size,
                        topInset: homeInsets.top,
                        voiceAvailable: self.controller.voiceAvailable,
                        micPillState: self.controller.micPillState,
                        showingDeniedHelp: Binding(
                            get: { self.controller.showingDeniedHelp },
                            set: { self.controller.showingDeniedHelp = $0 }
                        ),
                        noteUsesSMILe: noteFitsSMILe,
                        onSelect: { selection in
                            self.controller.recordTappedNote(selection) != nil
                        },
                        onReturnToVoice: {
                            self.previousCrown = self.crown
                            self.controller.returnToVoice()
                        },
                        onClose: {
                            self.controller.close(isForeground: true, animated: true)
                        }
                    )
                    .overlay(alignment: .bottom) {
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.78)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: height * 0.09)
                        .allowsHitTesting(false)
                    }
                    .contentShape(Rectangle())
                    // Alongside the list, not over it: a tap there still reaches the button under it.
                    .simultaneousGesture(self.closeSwipeGesture(height: height))
                    .allowsHitTesting(!self.controller.ignoresTouches)
                    .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                        guard self.interactive, self.controller.isSessionOpen else { return }
                        self.controller.noteOwnerTouch()
                        let p = tap.location
                        let top = p.y < 24 && (self.controller.taps.isAtRoot || p.x > box.size.width - 54)
                        if self.controller.voiceAvailable && (top || p.x < 12 || p.x > box.size.width - 12) {
                            self.previousCrown = self.crown
                            self.controller.returnToVoice()
                        } else {
                            self.controller.taps.ripple(at: p, time: WatchCaptureMonotonicClock.seconds())
                        }
                    })
                    .frame(height: height * reveal, alignment: .top)
                    .clipped()
                }
            }
            .onChange(of: takeCrownFocus) { _, shouldFocus in
                self.crownFocused = shouldFocus
                if shouldFocus {
                    self.previousCrown = self.crown
                }
            }
            .onChange(of: self.touching) { _, down in
                if down {
                    self.controller.noteOwnerTouch()
                } else {
                    self.dragActiveFromHome = false
                    self.crownFocused = takeCrownFocus
                    // `onEnded` carries the finger's speed, so it settles the curtain first. Whatever
                    // is still dragging after it was cancelled, as when watchOS takes an edge swipe.
                    Task { @MainActor in
                        guard !self.touching, self.controller.motion.dragging else { return }
                        self.controller.updateMotion {
                            $0.release(velocity: nil, at: WatchCaptureMonotonicClock.seconds())
                        }
                    }
                }
            }
        }
        .ignoresSafeArea()
        .sheet(isPresented: Binding(
            get: { self.controller.showingGuide },
            set: { shown in
                // The sheet's own close button. `got it` has already cleared `showingGuide`.
                guard !shown, self.controller.showingGuide else { return }
                self.controller.close(isForeground: true, animated: true)
            }
        ), onDismiss: { self.controller.guideDidLeave() }) {
            WatchGlowGuideCard { self.controller.confirmGuide() }
        }
        .task(id: self.controller.motion.moving) {
            while !Task.isCancelled && self.controller.motion.moving {
                do { try await Task.sleep(for: .milliseconds(16)) }
                catch { return }
                self.controller.motion.tick(WatchCaptureMonotonicClock.seconds())
            }
        }
        .onChange(of: self.watchGlowSupported) { _, supported in
            if !supported, self.controller.isPresented || self.controller.reveal > 0 {
                self.controller.close(isForeground: true, animated: false)
                self.previousCrown = self.crown
            }
        }
        .onChange(of: self.scenePhase) { _, newPhase in
            // `.inactive` (e.g. OS mic permission prompt) must NOT close Glow; only `.background` closes.
            if newPhase == .background {
                self.controller.close(isForeground: false, animated: false)
                self.previousCrown = self.crown
            }
        }
        .onChange(of: self.isLuminanceReduced) { _, reducedLuminance in
            self.controller.handleLuminanceReducedChanged(reducedLuminance)
        }
        .onDisappear {
            // watchOS also calls this when the guide's sheet covers the curtain. The microphone is
            // never on behind the guide, so there is nothing to close.
            guard !self.controller.showingGuide else { return }
            self.controller.close(isForeground: false, animated: false)
        }
        .alert(
            "",
            isPresented: Binding(
                get: { self.controller.activeErrorMessage != nil },
                set: { if !$0 { self.controller.activeErrorMessage = nil } }
            )
        ) {
            Button(AppStrings.ios_glow_guide_mobile_cta(), role: .cancel) {
                self.controller.activeErrorMessage = nil
            }
        } message: {
            if let message = self.controller.activeErrorMessage {
                Text(verbatim: message)
            }
        }
    }

    private func handleCrownTurn(_ event: DigitalCrownEvent) {
        let delta = (event.offset - self.previousCrown).remainder(dividingBy: 20_000)
        self.previousCrown = event.offset
        guard self.interactive,
              !self.touching,
              self.controller.isPresented,
              !self.controller.taps.active,
              !self.controller.showingGuide
        else { return }
        self.controller.noteOwnerTouch()
        self.controller.updateMotion {
            $0.turn(delta, velocity: event.velocity, at: WatchCaptureMonotonicClock.seconds())
        }
    }

    /// Downward-only pull gesture from the top of Home so upward scrolling to `watchHome.panel`
    /// stays completely native inside `WatchHomeView`'s `ScrollView`.
    private func homePullDownGesture(height: Double) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .updating(self.$pulling) { _, state, _ in state = true }
            .onChanged { event in
                guard self.watchGlowSupported,
                      self.interactive,
                      !self.controller.isPresented,
                      self.overscrollGate.isAtTop
                else { return }
                if !self.dragActiveFromHome {
                    guard event.translation.height > 10,
                          abs(event.translation.height) > abs(event.translation.width) * 1.35
                    else { return }
                    self.dragActiveFromHome = true
                    self.overscrollGate.suppressAfterFingerDrag()
                }
                self.controller.updateMotion {
                    $0.drag(max(0, event.translation.height) / height, at: WatchCaptureMonotonicClock.seconds())
                }
            }
            .onEnded { event in
                guard self.dragActiveFromHome else { return }
                self.dragActiveFromHome = false
                self.overscrollGate.suppressAfterFingerDrag()
                self.controller.updateMotion {
                    $0.release(velocity: event.velocity.height / height, at: WatchCaptureMonotonicClock.seconds())
                }
            }
    }

    /// How far up from the bottom edge a swipe can start and still close the notes.
    private var closeEdge: Double { 44 }

    /// A swipe up closes the glow: from anywhere in voice mode, or from the bottom edge over the
    /// notes, where a swipe that starts higher scrolls the list.
    private func closeSwipeGesture(height: Double) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating(self.$closing) { _, state, _ in state = true }
            .onChanged { event in
                guard self.closes(event, height: height) else { return }
                self.controller.updateMotion {
                    $0.drag(event.translation.height / height, at: WatchCaptureMonotonicClock.seconds())
                }
            }
            .onEnded { event in
                guard self.closes(event, height: height) else { return }
                self.controller.updateMotion {
                    $0.release(velocity: event.velocity.height / height, at: WatchCaptureMonotonicClock.seconds())
                }
            }
    }

    private func closes(_ event: DragGesture.Value, height: Double) -> Bool {
        self.interactive
            && self.controller.isPresented
            && !self.controller.showingGuide
            && event.startLocation.y >= (self.controller.taps.active ? height - self.closeEdge : 0)
            && (self.controller.motion.dragging
                || event.translation.height < 0 && abs(event.translation.height) > abs(event.translation.width))
    }
}
