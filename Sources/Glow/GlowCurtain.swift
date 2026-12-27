// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import Observation
import SwiftUI
import UIKit

struct GlowPresentation: Identifiable, Equatable {
    let id: UUID
    let initialTyping: Bool
    let isShortcutLaunch: Bool
}

nonisolated enum GlowDismissReason: Equatable, Sendable {
    case interactive
    case command
    case acquireFailed
    case deactivated
    case backgrounded
    case failure
    case dismantle
    case unlinked
    case interrupted

    /// System/lifecycle exits that must cover and detach synchronously without awaiting a frame.
    var isSynchronousExit: Bool {
        switch self {
        case .deactivated, .backgrounded, .dismantle, .unlinked:
            true
        case .interactive, .command, .acquireFailed, .failure, .interrupted:
            false
        }
    }
}

nonisolated struct GlowContainerMetrics: Equatable, Sendable {
    var width: CGFloat
    var height: CGFloat
    var safeTop: CGFloat
    var safeLeft: CGFloat
    var safeBottom: CGFloat
    var safeRight: CGFloat

    static let zero = GlowContainerMetrics(
        width: 0,
        height: 0,
        safeTop: 0,
        safeLeft: 0,
        safeBottom: 0,
        safeRight: 0
    )

    init(
        width: CGFloat,
        height: CGFloat,
        safeTop: CGFloat = 0,
        safeLeft: CGFloat = 0,
        safeBottom: CGFloat = 0,
        safeRight: CGFloat = 0
    ) {
        self.width = width.isFinite ? max(0, width) : 0
        self.height = height.isFinite ? max(0, height) : 0
        self.safeTop = safeTop.isFinite ? max(0, safeTop) : 0
        self.safeLeft = safeLeft.isFinite ? max(0, safeLeft) : 0
        self.safeBottom = safeBottom.isFinite ? max(0, safeBottom) : 0
        self.safeRight = safeRight.isFinite ? max(0, safeRight) : 0
    }

    init(size: CGSize, safeArea: UIEdgeInsets = .zero) {
        self.init(
            width: size.width,
            height: size.height,
            safeTop: safeArea.top,
            safeLeft: safeArea.left,
            safeBottom: safeArea.bottom,
            safeRight: safeArea.right
        )
    }

    var size: CGSize { CGSize(width: self.width, height: self.height) }

    var safeArea: UIEdgeInsets {
        UIEdgeInsets(
            top: self.safeTop,
            left: self.safeLeft,
            bottom: self.safeBottom,
            right: self.safeRight
        )
    }
}

struct GlowCurtainTranslationEffect: GeometryEffect {
    var offsetY: CGFloat

    var animatableData: CGFloat {
        get { self.offsetY }
        set { self.offsetY = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 0, y: self.offsetY))
    }
}

nonisolated enum GlowCurtainMath: Sendable {
    static let openThreshold: CGFloat = 76
    static let openVelocityThreshold: CGFloat = 420
    static let pullDeadzone: CGFloat = 6
    static let topTolerance: CGFloat = 2.0
    static let dismissProgressThreshold: CGFloat = 0.75
    static let dismissVelocityThreshold: CGFloat = -420
    static let maxSpringInitialVelocity: CGFloat = 15

    static func containerMetrics(
        safeAreaSize: CGSize,
        safeAreaInsets: EdgeInsets,
        layoutDirection: LayoutDirection = .leftToRight
    ) -> GlowContainerMetrics {
        let width = safeAreaSize.width.isFinite ? max(0, safeAreaSize.width) : 0
        let height = safeAreaSize.height.isFinite ? max(0, safeAreaSize.height) : 0
        let top = safeAreaInsets.top.isFinite ? max(0, safeAreaInsets.top) : 0
        let bottom = safeAreaInsets.bottom.isFinite ? max(0, safeAreaInsets.bottom) : 0
        let leading = safeAreaInsets.leading.isFinite ? max(0, safeAreaInsets.leading) : 0
        let trailing = safeAreaInsets.trailing.isFinite ? max(0, safeAreaInsets.trailing) : 0
        let safeLeft = layoutDirection == .rightToLeft ? trailing : leading
        let safeRight = layoutDirection == .rightToLeft ? leading : trailing
        return GlowContainerMetrics(
            width: width + safeLeft + safeRight,
            height: height + top + bottom,
            safeTop: top,
            safeLeft: safeLeft,
            safeBottom: bottom,
            safeRight: safeRight
        )
    }

    static func effectiveSafeAreaInsets(
        local: UIEdgeInsets,
        window: UIEdgeInsets,
        frameInWindow: CGRect,
        windowBounds: CGRect
    ) -> UIEdgeInsets {
        if local.top > 0 || local.left > 0 || local.bottom > 0 || local.right > 0 {
            return local
        }
        guard frameInWindow.width > 0, frameInWindow.height > 0,
              windowBounds.width > 0, windowBounds.height > 0 else {
            return local
        }
        let edgeTolerance: CGFloat = 1
        let top = abs(frameInWindow.minY - windowBounds.minY) <= edgeTolerance ? max(0, window.top) : 0
        let left = abs(frameInWindow.minX - windowBounds.minX) <= edgeTolerance ? max(0, window.left) : 0
        let bottom = abs(frameInWindow.maxY - windowBounds.maxY) <= edgeTolerance ? max(0, window.bottom) : 0
        let right = abs(frameInWindow.maxX - windowBounds.maxX) <= edgeTolerance ? max(0, window.right) : 0
        return UIEdgeInsets(top: top, left: left, bottom: bottom, right: right)
    }

    private static func intentVector(translation: CGPoint, velocity: CGPoint) -> CGPoint? {
        guard translation.x.isFinite, translation.y.isFinite,
              velocity.x.isFinite, velocity.y.isFinite else { return nil }
        if hypot(translation.x, translation.y) >= 1 {
            return translation
        }
        if hypot(velocity.x, velocity.y) > 0 {
            return velocity
        }
        return nil
    }

    static func isDownwardPullIntent(translation: CGPoint, velocity: CGPoint) -> Bool {
        guard let vector = self.intentVector(translation: translation, velocity: velocity) else { return false }
        return vector.y > 0 && vector.y >= abs(vector.x)
    }

    static func isUpwardDismissIntent(translation: CGPoint, velocity: CGPoint) -> Bool {
        guard let vector = self.intentVector(translation: translation, velocity: velocity) else { return false }
        return vector.y < 0 && abs(vector.y) >= abs(vector.x)
    }

    static func peekOffset(
        translationY: CGFloat,
        containerHeight: CGFloat,
        deadzone: CGFloat = pullDeadzone
    ) -> CGFloat {
        guard translationY.isFinite, containerHeight.isFinite, containerHeight > 0 else { return 0 }
        let adjusted = translationY - max(0, deadzone)
        guard adjusted > 0 else { return 0 }
        return min(containerHeight, adjusted)
    }

    static func isAtTop(
        contentOffsetY: CGFloat,
        adjustedTopInset: CGFloat,
        tolerance: CGFloat = topTolerance
    ) -> Bool {
        contentOffsetY <= -adjustedTopInset + tolerance
    }

    static func pinnedContentOffsetY(adjustedTopInset: CGFloat) -> CGFloat {
        -adjustedTopInset
    }

    static func shouldCommitOpen(offset: CGFloat, velocity: CGFloat, startedAtTop: Bool = true) -> Bool {
        guard offset.isFinite, velocity.isFinite else { return false }
        if startedAtTop {
            return offset >= self.openThreshold || velocity >= self.openVelocityThreshold
        }
        return offset >= self.openThreshold
    }

    static func shouldCommitDismiss(progress: CGFloat, velocity: CGFloat, cancelled: Bool) -> Bool {
        guard !cancelled else { return false }
        return progress < self.dismissProgressThreshold || velocity < self.dismissVelocityThreshold
    }

    static func shouldDismissImmediately(reason: GlowDismissReason, usesCrossFade: Bool) -> Bool {
        if usesCrossFade { return true }
        switch reason {
        case .deactivated, .backgrounded, .dismantle, .failure, .unlinked:
            return true
        case .interactive, .command, .acquireFailed, .interrupted:
            return false
        }
    }

    static func springInitialVelocity(pointsPerSecond: CGFloat, distance: CGFloat) -> CGFloat {
        guard pointsPerSecond.isFinite, distance.isFinite else { return 0 }
        let positive = max(0, pointsPerSecond)
        guard positive > 0 else { return 0 }
        let span = abs(distance)
        guard span > 1 else { return self.maxSpringInitialVelocity }
        return min(self.maxSpringInitialVelocity, positive / span)
    }

    static func showsNightGround(
        typing: Bool,
        permission: AVAudioApplication.recordPermission,
        micFailed: Bool
    ) -> Bool {
        typing || permission != .granted || micFailed
    }

    static func shouldShowMutedPeekPill(
        bubbleMuted: Bool,
        cameraStatus: AVAuthorizationStatus
    ) -> Bool {
        bubbleMuted || cameraStatus == .denied || cameraStatus == .restricted
    }
}

struct GlowCurtainEnvironment {
    var isGlowReady: Bool
    var isSceneActive: Bool
    var isBackground: Bool
    var isKeyScene: Bool
    var isShelfOpen: Bool
    var hasBlockingPresentation: Bool
    var bundle: GlowBundle?
    var revision: UUID?
    var containerMetrics: GlowContainerMetrics
    var isForegroundActiveForCommit: Bool = true
}

/// Owns the per-scene pre-warmed `GlowStage`, curtain translation offset, and
/// open/dismiss lifecycle so the stage stays stationary without reparenting.
@MainActor
@Observable
final class GlowCurtainCoordinator {
    enum Phase: Equatable {
        case closed
        case peeking
        case open(UUID)
        case dismissing(UUID)
    }

    private struct WarmKey: Equatable {
        let scene: GlowScene
        let revision: UUID
    }

    private struct IdleStateSnapshot: Equatable {
        let typing: Bool
        let pill: CGRect?
        let safeTop: CGFloat
        let safeBottom: CGFloat
        let safeLeft: CGFloat
        let safeRight: CGFloat
        let voice: Float
        let keys: Float
        let reduced: Bool

        init(typing: Bool, pill: CGRect?, safe: UIEdgeInsets, voice: Float, keys: Float, reduced: Bool) {
            self.typing = typing
            self.pill = pill
            self.safeTop = safe.top
            self.safeBottom = safe.bottom
            self.safeLeft = safe.left
            self.safeRight = safe.right
            self.voice = voice
            self.keys = keys
            self.reduced = reduced
        }
    }

    private final class PendingDismiss {
        let id: UUID
        let markCovered: () -> Void
        let waitForHidden: () async -> Void
        let onClearPresentation: (UUID) -> Void
        let onComplete: (UUID) -> Void
        var isFinalizing = false

        init(
            id: UUID,
            markCovered: @escaping () -> Void,
            waitForHidden: @escaping () async -> Void,
            onClearPresentation: @escaping (UUID) -> Void,
            onComplete: @escaping (UUID) -> Void
        ) {
            self.id = id
            self.markCovered = markCovered
            self.waitForHidden = waitForHidden
            self.onClearPresentation = onClearPresentation
            self.onComplete = onComplete
        }
    }

    let stage: GlowStage
    private(set) var phase: Phase = .closed
    private(set) var offset: CGFloat = 0
    private(set) var containerMetrics: GlowContainerMetrics = .zero
    private(set) var isCurtainCleared = false
    private(set) var isInteractiveSlide = false
    private(set) var isCancellingDismissSlide = false
    @ObservationIgnored private(set) var isCancellingPeek = false
    private(set) var stageVisible = false
    private(set) var isControllerBubbleVisible = false
    private(set) var isShowingGuide = false
    private(set) var isTyping = false
    private(set) var targetMode: GlowStartMode
    private(set) var peekPreferences: GlowPreferences
    private(set) var activePresentation: GlowPresentation?
    private(set) var warmedScene: GlowScene?
    private(set) var warmedRevision: UUID?
    var isPullBlocked = true

    @ObservationIgnored var onPullDownCommit: ((GlowStartMode, CGFloat) -> Void)?
    @ObservationIgnored var onForceEnd: ((GlowDismissReason) -> Void)?
    @ObservationIgnored var onClearPresentation: ((UUID) -> Void)?

    @ObservationIgnored private let recordPermission: @MainActor () -> AVAudioApplication.recordPermission
    @ObservationIgnored private let cameraAuthorizationStatus: @MainActor () -> AVAuthorizationStatus
    @ObservationIgnored private let loadPreferences: @MainActor () -> GlowPreferences
    @ObservationIgnored private let reducedMotionProvider: @MainActor () -> Bool
    @ObservationIgnored private let sceneRewarmDebounce: Duration
    @ObservationIgnored private let openFallbackDelay: Duration
    @ObservationIgnored private let dismissFallbackDelay: Duration
    @ObservationIgnored private let waitForCommit: @MainActor () async -> Void
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private var suppressPullUntil: ContinuousClock.Instant?

    @ObservationIgnored private var lastSafeArea: UIEdgeInsets = .zero
    @ObservationIgnored private var lastPeekPillFrame: CGRect?
    @ObservationIgnored private var lastIdleState: IdleStateSnapshot?
    @ObservationIgnored private var lastEnvironment: GlowCurtainEnvironment?
    @ObservationIgnored private var failedIdleKey: WarmKey?
    @ObservationIgnored private var transitionGeneration: UInt64 = 0
    @ObservationIgnored private var cancelSlideGeneration: UInt64 = 0
    @ObservationIgnored private var openFallbackTask: Task<Void, Never>?
    @ObservationIgnored private var dismissFallbackTask: Task<Void, Never>?
    @ObservationIgnored private var cancelSlideFallbackTask: Task<Void, Never>?
    @ObservationIgnored private var dismissFinalizeTask: Task<Void, Never>?
    @ObservationIgnored private var sceneRewarmTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDebounceScene: GlowScene?
    @ObservationIgnored private var recycleTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDismiss: PendingDismiss?

    var containerSize: CGSize { self.containerMetrics.size }
    var containerHeight: CGFloat { self.containerMetrics.height }
    var safeAreaInsets: UIEdgeInsets { self.containerMetrics.safeArea }
    var isActive: Bool {
        if case .closed = self.phase { return false }
        return true
    }
    var isOpen: Bool {
        if case .open = self.phase { return true }
        return false
    }
    var isDismissing: Bool {
        if case .dismissing = self.phase { return true }
        return false
    }
    var isFullyOpen: Bool {
        guard self.isOpen else { return false }
        if self.isCurtainCleared { return true }
        return self.containerHeight > 0 && self.offset >= self.containerHeight - 0.5
    }
    var isHomeHiddenOffscreen: Bool {
        self.isOpen && self.isCurtainCleared && !self.isInteractiveSlide && !self.isCancellingDismissSlide
    }
    func isCurtainTranslated(usesCrossFade: Bool) -> Bool {
        !usesCrossFade && (
            self.phase == .peeking
                || self.isDismissing
                || self.isCancellingDismissSlide
                || self.isOpen
        )
    }
    var hidesStatusBar: Bool { self.isOpen }
    var allowsHomeHitTesting: Bool {
        switch self.phase {
        case .closed, .peeking:
            true
        case .open, .dismissing:
            false
        }
    }
    var showsPeekPill: Bool {
        (self.phase == .peeking || self.isOpen) && !self.isControllerBubbleVisible && !self.isShowingGuide
    }
    var showsNightGround: Bool {
        GlowCurtainMath.showsNightGround(
            typing: self.targetMode == .keyboard,
            permission: self.recordPermission(),
            micFailed: false
        )
    }
    var showsMutedPeekPill: Bool {
        GlowCurtainMath.shouldShowMutedPeekPill(
            bubbleMuted: self.peekPreferences.bubbleMuted,
            cameraStatus: self.cameraAuthorizationStatus()
        )
    }

    var isPullSuppressed: Bool {
        guard let until = self.suppressPullUntil else { return false }
        return self.now() < until
    }

    /// Ignores downward Home pulls until `duration` has elapsed (for example right after the
    /// full-screen phone journal closes, so a double pull does not fall into Glow).
    func suppressPull(for duration: Duration) {
        let deadline = self.now().advanced(by: duration)
        if let existing = self.suppressPullUntil, existing >= deadline { return }
        self.suppressPullUntil = deadline
    }

    init(
        stage: GlowStage = GlowStage(),
        recordPermission: @escaping @MainActor () -> AVAudioApplication.recordPermission = { AVAudioApplication.shared.recordPermission },
        cameraAuthorizationStatus: @escaping @MainActor () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .video) },
        loadPreferences: @escaping @MainActor () -> GlowPreferences = { GlowPreferences.load() },
        reducedMotionProvider: @escaping @MainActor () -> Bool = { UIAccessibility.isReduceMotionEnabled },
        sceneRewarmDebounce: Duration = .milliseconds(350),
        openFallbackDelay: Duration = .milliseconds(650),
        dismissFallbackDelay: Duration = .milliseconds(650),
        waitForCommit: (@MainActor () async -> Void)? = nil,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.stage = stage
        self.recordPermission = recordPermission
        self.cameraAuthorizationStatus = cameraAuthorizationStatus
        self.loadPreferences = loadPreferences
        self.reducedMotionProvider = reducedMotionProvider
        self.sceneRewarmDebounce = sceneRewarmDebounce
        self.openFallbackDelay = openFallbackDelay
        self.dismissFallbackDelay = dismissFallbackDelay
        self.waitForCommit = waitForCommit ?? Self.defaultWaitForCommit
        self.now = now
        let initial = loadPreferences()
        self.peekPreferences = initial
        self.targetMode = initial.preferredMode
        self.attachIdleStageHandlers()
    }

    private static func defaultWaitForCommit() async {
        let hasActiveScene = UIApplication.shared.connectedScenes.contains { $0.activationState == .foregroundActive }
        guard hasActiveScene else { return }
        await DisplayCommitWaiter().wait()
    }

    func updateUnderlayMetrics(safeArea: UIEdgeInsets, peekPillFrame: CGRect?) {
        let changed = self.lastSafeArea != safeArea || self.lastPeekPillFrame != peekPillFrame
        guard changed else { return }
        self.lastSafeArea = safeArea
        self.lastPeekPillFrame = peekPillFrame
        if self.activePresentation == nil, self.stage.isMounted {
            self.sendIdleState(force: false)
        }
    }

    func setStageVisible(_ visible: Bool) {
        self.stageVisible = visible
    }

    func setControllerBubbleVisible(_ visible: Bool) {
        self.isControllerBubbleVisible = visible
    }

    func setShowingGuide(_ showing: Bool) {
        self.isShowingGuide = showing
    }

    func setTyping(_ typing: Bool) {
        self.isTyping = typing
        self.targetMode = typing ? .keyboard : .voice
    }

    func handlePreferencesChanged() {
        let prefs = self.loadPreferences()
        self.peekPreferences = prefs
        if self.activePresentation == nil, self.phase != .peeking {
            self.targetMode = prefs.preferredMode
        }
        if let env = self.lastEnvironment, self.activePresentation == nil {
            self.syncEnvironment(env)
        }
    }

    func syncEnvironment(_ env: GlowCurtainEnvironment) {
        self.lastEnvironment = env
        let priorHeight = self.containerMetrics.height
        if env.containerMetrics != self.containerMetrics {
            self.containerMetrics = env.containerMetrics
            if self.isOpen,
               !self.isInteractiveSlide,
               !self.isCancellingDismissSlide,
               (self.isCurtainCleared || priorHeight <= 0),
               env.containerMetrics.height > 0 {
                self.withoutAnimation { self.offset = env.containerMetrics.height }
            }
        }

        if env.isBackground {
            self.cancelWarmTimers()
            self.failedIdleKey = nil
            switch self.phase {
            case .open(let id):
                self.onForceEnd?(.backgrounded)
                if self.activePresentation != nil || self.phase != .closed || self.pendingDismiss != nil {
                    self.completeDismissSynchronously(id: id)
                }
            case .dismissing(let id):
                self.completeDismissSynchronously(id: id)
            case .closed, .peeking:
                self.resetIdleOffset()
                self.retireStage()
            }
            return
        }

        if !env.isGlowReady || env.bundle == nil {
            self.cancelWarmTimers()
            self.failedIdleKey = nil
            switch self.phase {
            case .open(let id):
                self.onForceEnd?(.unlinked)
                if self.activePresentation != nil || self.phase != .closed || self.pendingDismiss != nil {
                    self.completeDismissSynchronously(id: id)
                }
            case .dismissing(let id):
                self.completeDismissSynchronously(id: id)
            case .peeking, .closed:
                self.resetIdleOffset()
                self.retireStage()
            }
            return
        }

        // Do not disrupt an active or dismissing session; mid-session revision updates run inside GlowController.
        if self.activePresentation != nil || self.isOpen || self.isDismissing {
            return
        }

        guard env.isSceneActive, env.isKeyScene else {
            self.cancelWarmTimers()
            if self.phase == .peeking {
                self.resetIdleOffset()
            }
            self.retireStage()
            return
        }

        guard let bundle = env.bundle, let revision = env.revision,
              env.containerMetrics.width > 0, env.containerMetrics.height > 0 else {
            return
        }

        let desiredScene = self.peekPreferences.scene ?? .stars
        let desiredKey = WarmKey(scene: desiredScene, revision: revision)
        if self.failedIdleKey != nil, self.failedIdleKey != desiredKey {
            self.failedIdleKey = nil
        }

        if let priorScene = self.warmedScene, let priorRevision = self.warmedRevision,
           priorScene != desiredScene || priorRevision != revision {
            let sceneChanged = priorScene != desiredScene
            self.retireStage()
            if env.isShelfOpen || env.hasBlockingPresentation {
                self.sceneRewarmTask?.cancel()
                self.sceneRewarmTask = nil
                return
            }
            if sceneChanged, self.sceneRewarmDebounce > .zero {
                self.scheduleSceneRewarm(for: desiredScene)
                return
            }
        }

        if !self.stage.isMounted {
            guard self.failedIdleKey != desiredKey,
                  !env.isShelfOpen,
                  !env.hasBlockingPresentation else {
                self.sceneRewarmTask?.cancel()
                self.sceneRewarmTask = nil
                self.pendingDebounceScene = nil
                return
            }
            if self.sceneRewarmTask != nil {
                if self.pendingDebounceScene != desiredScene {
                    self.scheduleSceneRewarm(for: desiredScene)
                }
                return
            }
            self.mountWarmStage(scene: desiredScene, bundle: bundle, revision: revision)
        } else {
            self.sendIdleState(force: false)
        }
    }

    func beginPeek(mode: GlowStartMode? = nil) {
        guard self.phase == .closed || self.phase == .peeking else { return }
        self.transitionGeneration &+= 1
        self.openFallbackTask?.cancel()
        self.openFallbackTask = nil
        self.dismissFallbackTask?.cancel()
        self.dismissFallbackTask = nil
        self.clearCancelDismissSlide()
        self.cancelWarmTimers()
        self.failedIdleKey = nil
        self.peekPreferences = self.loadPreferences()
        self.targetMode = mode ?? self.peekPreferences.preferredMode
        self.phase = .peeking
        self.isCancellingPeek = false
        self.isCurtainCleared = false
        self.isControllerBubbleVisible = false
        self.isShowingGuide = false

        let nextDark = self.showsNightGround
        if self.stage.isVisible, self.stage.currentDark != nextDark {
            self.stage.hideUntilRendered()
            self.stageVisible = false
        }

        if let env = self.lastEnvironment, env.isGlowReady, let bundle = env.bundle, let revision = env.revision {
            let desiredScene = self.peekPreferences.scene ?? .stars
            if !self.stage.isMounted || self.warmedScene != desiredScene || self.warmedRevision != revision {
                self.mountWarmStage(scene: desiredScene, bundle: bundle, revision: revision)
            } else {
                self.stage.send(.lifecycle(.quiesced))
                self.sendIdleState(force: false)
            }
        } else if self.stage.isMounted {
            self.stage.send(.lifecycle(.quiesced))
            self.sendIdleState(force: false)
        }
    }

    func updatePeek(offset: CGFloat) {
        guard self.phase == .peeking else { return }
        let clamped = self.containerHeight > 0 ? min(self.containerHeight, max(0, offset)) : max(0, offset)
        self.offset = clamped
    }

    func cancelPeek(usesCrossFade: Bool = false) {
        guard self.phase == .peeking else { return }
        self.transitionGeneration &+= 1
        let generation = self.transitionGeneration
        if usesCrossFade || self.offset <= 0 {
            self.withoutAnimation {
                self.offset = 0
                self.phase = .closed
                self.isCancellingPeek = false
            }
            return
        }
        self.isCancellingPeek = true
        withAnimation(.interpolatingSpring(duration: 0.24, bounce: 0), completionCriteria: .logicallyComplete) {
            self.offset = 0
        } completion: { [weak self] in
            Task { @MainActor in
                guard let self, self.transitionGeneration == generation, self.phase == .peeking else { return }
                self.dismissFallbackTask?.cancel()
                self.dismissFallbackTask = nil
                self.isCancellingPeek = false
                self.phase = .closed
            }
        }
        let delay = self.dismissFallbackDelay
        self.dismissFallbackTask?.cancel()
        self.dismissFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.transitionGeneration == generation, self.phase == .peeking else { return }
            self.withoutAnimation {
                self.offset = 0
                self.isCancellingPeek = false
                self.phase = .closed
            }
        }
    }

    func commitOpen(
        id: UUID,
        mode: GlowStartMode,
        isShortcut: Bool,
        velocity: CGFloat,
        usesCrossFade: Bool
    ) {
        guard !self.isOpen, !self.isDismissing else { return }
        self.transitionGeneration &+= 1
        let generation = self.transitionGeneration
        self.cancelWarmTimers()
        self.openFallbackTask?.cancel()
        self.openFallbackTask = nil
        self.dismissFallbackTask?.cancel()
        self.dismissFallbackTask = nil
        self.clearCancelDismissSlide()
        self.failedIdleKey = nil
        self.peekPreferences = self.loadPreferences()
        self.targetMode = mode
        self.isTyping = (mode == .keyboard)
        self.isInteractiveSlide = false
        self.isCancellingPeek = false
        self.isControllerBubbleVisible = false
        self.isShowingGuide = false
        self.isCurtainCleared = false

        let nextDark = self.showsNightGround
        if self.stage.isMounted {
            if self.stage.isVisible, self.stage.currentDark != nextDark {
                self.stage.hideUntilRendered()
                self.stageVisible = false
            }
            self.sendIdleState(force: self.stage.currentDark != nextDark)
        }

        self.activePresentation = GlowPresentation(
            id: id,
            initialTyping: mode == .keyboard,
            isShortcutLaunch: isShortcut
        )
        let targetHeight = max(0, self.containerHeight)
        let markCleared = { [weak self] in
            guard let self, self.transitionGeneration == generation, self.phase == .open(id) else { return }
            self.openFallbackTask?.cancel()
            self.openFallbackTask = nil
            if self.containerHeight > 0, !self.isInteractiveSlide, !self.isCancellingDismissSlide,
               abs(self.offset - self.containerHeight) > 0.5 {
                self.withoutAnimation { self.offset = self.containerHeight }
            }
            self.isCurtainCleared = true
        }

        if usesCrossFade {
            withAnimation(.easeInOut(duration: 0.22), completionCriteria: .logicallyComplete) {
                self.phase = .open(id)
                self.offset = targetHeight
            } completion: {
                Task { @MainActor in markCleared() }
            }
        } else {
            self.phase = .open(id)
            let remaining = max(0, targetHeight - self.offset)
            if remaining <= 0.5 && targetHeight > 0 {
                self.offset = targetHeight
                self.isCurtainCleared = true
                return
            }
            let initialVelocity = GlowCurtainMath.springInitialVelocity(pointsPerSecond: velocity, distance: remaining)
            withAnimation(.interpolatingSpring(duration: 0.30, bounce: 0, initialVelocity: initialVelocity), completionCriteria: .logicallyComplete) {
                self.offset = targetHeight
            } completion: {
                Task { @MainActor in markCleared() }
            }
        }

        let fallback = self.openFallbackDelay
        self.openFallbackTask = Task { @MainActor in
            try? await Task.sleep(for: fallback)
            guard !Task.isCancelled else { return }
            markCleared()
        }
    }

    func updateDismissSlide(progress: CGFloat, usesCrossFade: Bool) {
        guard self.isOpen else { return }
        if self.isCancellingDismissSlide {
            self.clearCancelDismissSlide()
        }
        self.isInteractiveSlide = true
        guard !usesCrossFade, self.containerHeight > 0 else { return }
        let clamped = min(1, max(0, progress))
        self.withoutAnimation {
            self.offset = clamped * self.containerHeight
        }
    }

    func cancelDismissSlide(velocity: CGFloat, usesCrossFade: Bool) {
        guard self.isOpen else { return }
        self.isInteractiveSlide = false
        self.cancelSlideGeneration &+= 1
        self.cancelSlideFallbackTask?.cancel()
        self.cancelSlideFallbackTask = nil
        let targetHeight = max(0, self.containerHeight)
        guard !usesCrossFade, targetHeight > 0, self.offset < targetHeight - 0.5 else {
            self.isCancellingDismissSlide = false
            if !usesCrossFade, targetHeight > 0, self.offset != targetHeight {
                self.withoutAnimation { self.offset = targetHeight }
            }
            return
        }
        let slideGeneration = self.cancelSlideGeneration
        self.isCancellingDismissSlide = true
        let remaining = max(0, targetHeight - self.offset)
        let initialVelocity = GlowCurtainMath.springInitialVelocity(pointsPerSecond: velocity, distance: remaining)
        let settle = { [weak self] in
            guard let self, self.cancelSlideGeneration == slideGeneration,
                  self.isOpen, !self.isInteractiveSlide, self.isCancellingDismissSlide else { return }
            self.cancelSlideFallbackTask?.cancel()
            self.cancelSlideFallbackTask = nil
            self.isCancellingDismissSlide = false
            if self.containerHeight > 0, abs(self.offset - self.containerHeight) > 0.5 {
                self.withoutAnimation { self.offset = self.containerHeight }
            }
        }
        withAnimation(.interpolatingSpring(duration: 0.24, bounce: 0, initialVelocity: initialVelocity), completionCriteria: .logicallyComplete) {
            self.offset = targetHeight
        } completion: {
            Task { @MainActor in settle() }
        }
        let fallback = self.openFallbackDelay
        self.cancelSlideFallbackTask = Task { @MainActor in
            try? await Task.sleep(for: fallback)
            guard !Task.isCancelled else { return }
            settle()
        }
    }

    func beginDismiss(
        id: UUID,
        reason: GlowDismissReason,
        velocity: CGFloat,
        usesCrossFade: Bool,
        markCovered: @escaping () -> Void,
        waitForHidden: @escaping () async -> Void,
        onClearPresentation: @escaping (UUID) -> Void,
        onComplete: @escaping (UUID) -> Void
    ) {
        if case .dismissing(let currentID) = self.phase, currentID == id {
            if reason.isSynchronousExit {
                self.completeDismissSynchronously(id: id)
            }
            return
        }
        guard self.activePresentation?.id == id || self.phase == .open(id) else {
            onClearPresentation(id)
            return
        }

        self.transitionGeneration &+= 1
        let generation = self.transitionGeneration
        self.openFallbackTask?.cancel()
        self.openFallbackTask = nil
        self.dismissFallbackTask?.cancel()
        self.dismissFallbackTask = nil
        self.dismissFinalizeTask?.cancel()
        self.dismissFinalizeTask = nil
        self.clearCancelDismissSlide()
        self.cancelWarmTimers()
        self.isInteractiveSlide = false
        self.isCancellingPeek = false
        self.isCurtainCleared = false
        self.pendingDismiss = PendingDismiss(
            id: id,
            markCovered: markCovered,
            waitForHidden: waitForHidden,
            onClearPresentation: onClearPresentation,
            onComplete: onComplete
        )

        if reason.isSynchronousExit {
            self.completeDismissSynchronously(id: id)
            return
        }

        let immediate = GlowCurtainMath.shouldDismissImmediately(reason: reason, usesCrossFade: usesCrossFade)
        if immediate || self.offset <= 0.5 {
            self.withoutAnimation {
                self.phase = .dismissing(id)
                self.offset = 0
            }
            self.finalizeDismissAfterArrival(id: id, generation: generation)
            return
        }

        let distance = self.offset
        let initialVelocity = GlowCurtainMath.springInitialVelocity(pointsPerSecond: -velocity, distance: distance)
        self.phase = .dismissing(id)
        withAnimation(.interpolatingSpring(duration: 0.24, bounce: 0, initialVelocity: initialVelocity), completionCriteria: .removed) {
            self.offset = 0
        } completion: { [weak self] in
            Task { @MainActor in
                self?.finalizeDismissAfterArrival(id: id, generation: generation)
            }
        }

        let fallback = self.dismissFallbackDelay
        self.dismissFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: fallback)
            guard !Task.isCancelled else { return }
            self?.finalizeDismissAfterArrival(id: id, generation: generation)
        }
    }

    func completeDismissSynchronously(id: UUID) {
        self.transitionGeneration &+= 1
        self.openFallbackTask?.cancel()
        self.openFallbackTask = nil
        self.dismissFallbackTask?.cancel()
        self.dismissFallbackTask = nil
        self.dismissFinalizeTask?.cancel()
        self.dismissFinalizeTask = nil
        self.clearCancelDismissSlide()
        self.cancelWarmTimers()

        let pending = self.pendingDismiss
        self.pendingDismiss = nil
        self.withoutAnimation {
            self.offset = 0
            self.phase = .closed
            self.activePresentation = nil
            self.isCurtainCleared = false
            self.isInteractiveSlide = false
            self.isCancellingPeek = false
            self.isControllerBubbleVisible = false
            self.isShowingGuide = false
            self.targetMode = self.peekPreferences.preferredMode
        }
        pending?.markCovered()
        if let pending {
            pending.onClearPresentation(id)
        } else {
            self.onClearPresentation?(id)
        }
        self.attachIdleStageHandlers()
        self.retireStage()
        pending?.onComplete(id)
    }

    func teardown() {
        switch self.phase {
        case .open(let id), .dismissing(let id):
            self.onForceEnd?(.dismantle)
            if self.activePresentation != nil || self.phase != .closed || self.pendingDismiss != nil {
                self.completeDismissSynchronously(id: id)
            }
        case .peeking, .closed:
            self.transitionGeneration &+= 1
            self.clearCancelDismissSlide()
            self.cancelWarmTimers()
            self.resetIdleOffset()
            self.retireStage()
        }
    }

    func attachIdleStageHandlers() {
        self.stage.onVisible = { [weak self] in
            guard let self else { return }
            self.stageVisible = true
        }
        self.stage.onCover = { [weak self] in
            guard let self else { return }
            self.stageVisible = false
        }
        self.stage.onFailure = { [weak self] in
            guard let self else { return }
            if self.activePresentation == nil, let scene = self.warmedScene, let revision = self.warmedRevision {
                self.failedIdleKey = WarmKey(scene: scene, revision: revision)
            }
            self.stageVisible = false
            self.warmedScene = nil
            self.warmedRevision = nil
            self.lastIdleState = nil
            // Silent when hidden behind Home; only an active session surfaces an alert.
        }
    }

    private func finalizeDismissAfterArrival(id: UUID, generation: UInt64) {
        guard self.transitionGeneration == generation,
              let pending = self.pendingDismiss,
              pending.id == id,
              !pending.isFinalizing else { return }
        pending.isFinalizing = true
        self.dismissFallbackTask?.cancel()
        self.dismissFallbackTask = nil
        self.withoutAnimation {
            self.offset = 0
        }
        self.dismissFinalizeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.lastEnvironment?.isForegroundActiveForCommit != false {
                await self.waitForCommit()
            }
            guard !Task.isCancelled, self.transitionGeneration == generation else { return }
            pending.markCovered()
            await pending.waitForHidden()
            guard !Task.isCancelled, self.transitionGeneration == generation else { return }
            self.pendingDismiss = nil
            self.withoutAnimation {
                self.activePresentation = nil
                self.phase = .closed
                self.isCurtainCleared = false
                self.isInteractiveSlide = false
                self.isCancellingDismissSlide = false
                self.isCancellingPeek = false
                self.isControllerBubbleVisible = false
                self.isShowingGuide = false
            }
            pending.onClearPresentation(id)
            self.attachIdleStageHandlers()
            self.retireStage()
            let latest = self.loadPreferences()
            self.peekPreferences = latest
            self.targetMode = latest.preferredMode
            pending.onComplete(id)
            self.scheduleRecycle()
        }
    }

    private func mountWarmStage(scene: GlowScene, bundle: GlowBundle, revision: UUID) {
        self.sceneRewarmTask?.cancel()
        self.sceneRewarmTask = nil
        self.attachIdleStageHandlers()
        self.stageVisible = false
        self.warmedScene = scene
        self.warmedRevision = revision
        self.lastIdleState = nil
        self.stage.send(.lifecycle(.quiesced))
        self.sendIdleState(force: true)
        // Use the empty-word preview bundle so owner words are never retained before session isolation.
        self.stage.show(scene, bundle: bundle.preview)
    }

    private func sendIdleState(force: Bool) {
        let prefs = self.peekPreferences
        let snapshot = IdleStateSnapshot(
            typing: self.showsNightGround,
            pill: self.lastPeekPillFrame,
            safe: self.lastSafeArea,
            voice: prefs.voiceBrightness,
            keys: prefs.keyboardBrightness,
            reduced: self.reducedMotionProvider()
        )
        guard force || snapshot != self.lastIdleState else { return }
        self.lastIdleState = snapshot
        self.stage.send(.state(
            typing: snapshot.typing,
            pill: snapshot.pill,
            safe: self.lastSafeArea,
            keyboard: 0,
            voice: snapshot.voice,
            keys: snapshot.keys,
            reduced: snapshot.reduced
        ))
    }

    private func scheduleSceneRewarm(for scene: GlowScene) {
        self.sceneRewarmTask?.cancel()
        self.pendingDebounceScene = scene
        let delay = self.sceneRewarmDebounce
        self.sceneRewarmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.sceneRewarmTask = nil
            self.pendingDebounceScene = nil
            guard let env = self.lastEnvironment, self.activePresentation == nil else { return }
            self.syncEnvironment(env)
        }
    }

    private func scheduleRecycle() {
        self.recycleTask?.cancel()
        self.recycleTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.recycleTask = nil
            guard let env = self.lastEnvironment,
                  !env.isBackground,
                  env.isSceneActive,
                  env.isKeyScene,
                  env.isGlowReady,
                  self.activePresentation == nil else { return }
            self.syncEnvironment(env)
        }
    }

    private func retireStage() {
        if self.stage.isMounted {
            self.stage.close()
        }
        self.stageVisible = false
        self.warmedScene = nil
        self.warmedRevision = nil
        self.lastIdleState = nil
    }

    private func clearCancelDismissSlide() {
        self.cancelSlideGeneration &+= 1
        self.cancelSlideFallbackTask?.cancel()
        self.cancelSlideFallbackTask = nil
        self.isCancellingDismissSlide = false
    }

    private func resetIdleOffset() {
        self.transitionGeneration &+= 1
        self.dismissFallbackTask?.cancel()
        self.dismissFallbackTask = nil
        self.openFallbackTask?.cancel()
        self.openFallbackTask = nil
        self.clearCancelDismissSlide()
        self.withoutAnimation {
            self.offset = 0
            self.phase = .closed
            self.isCancellingPeek = false
        }
    }

    private func cancelWarmTimers() {
        self.sceneRewarmTask?.cancel()
        self.sceneRewarmTask = nil
        self.pendingDebounceScene = nil
        self.recycleTask?.cancel()
        self.recycleTask = nil
    }

    private func withoutAnimation(_ updates: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, updates)
    }
}

@MainActor
private final class DisplayCommitWaiter: NSObject {
    private var displayLink: CADisplayLink?
    private var timeoutTask: Task<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?
    private var selfRetain: DisplayCommitWaiter?

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    done.resume()
                    return
                }
                self.continuation = done
                self.selfRetain = self
                let link = CADisplayLink(target: self, selector: #selector(self.handleTick))
                link.add(to: .main, forMode: .common)
                self.displayLink = link
                self.timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(50))
                    self?.finish()
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.finish()
            }
        }
    }

    @objc private func handleTick() {
        self.finish()
    }

    private func finish() {
        guard let done = self.continuation else { return }
        self.continuation = nil
        self.displayLink?.invalidate()
        self.displayLink = nil
        self.timeoutTask?.cancel()
        self.timeoutTask = nil
        self.selfRetain = nil
        done.resume()
    }
}

private enum GlowGroundColor {
    static let day = UIColor(red: 254 / 255, green: 252 / 255, blue: 247 / 255, alpha: 1)
    static let night = UIColor(red: 2 / 255, green: 6 / 255, blue: 14 / 255, alpha: 1)
}

/// Hosts the stationary `GlowStage` (always `alpha == 1`), the opaque solid fallback ground
/// above it (crossfaded out once rendered), and the saved matte-dark camera capsule silhouette
/// shown during peek before capture begins.
final class GlowUnderlayView: UIView {
    private let fallbackView = UIView()
    private let peekPill = UIView()
    private let peekPillIcon = UIImageView(image: UIImage(systemName: "video.slash.fill"))
    private weak var stage: GlowStage?
    private var lastStageVisible = false
    private var preferences = GlowPreferences()
    private var showsMutedPill = false
    private var containerSafeArea: UIEdgeInsets = .zero
    var onMetricsChanged: ((UIEdgeInsets, CGRect?) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.isUserInteractionEnabled = false
        self.isAccessibilityElement = false
        self.accessibilityElementsHidden = true
        self.backgroundColor = GlowGroundColor.day

        self.fallbackView.isUserInteractionEnabled = false
        self.fallbackView.isAccessibilityElement = false
        self.fallbackView.accessibilityElementsHidden = true
        self.fallbackView.backgroundColor = GlowGroundColor.day
        self.fallbackView.alpha = 1
        self.addSubview(self.fallbackView)

        self.peekPill.isUserInteractionEnabled = false
        self.peekPill.isAccessibilityElement = false
        self.peekPill.accessibilityElementsHidden = true
        self.peekPill.clipsToBounds = true
        self.peekPill.backgroundColor = UIColor(white: 0.05, alpha: 1)
        self.peekPill.layer.borderColor = UIColor.white.withAlphaComponent(0.8).cgColor
        self.peekPill.isHidden = true
        self.peekPillIcon.tintColor = .systemGray
        self.peekPillIcon.contentMode = .center
        self.peekPillIcon.isUserInteractionEnabled = false
        self.peekPillIcon.isAccessibilityElement = false
        self.peekPill.addSubview(self.peekPillIcon)
        self.addSubview(self.peekPill)
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        stage: GlowStage,
        stageVisible: Bool,
        showsNightGround: Bool,
        showsPeekPill: Bool,
        showsMutedPill: Bool,
        preferences: GlowPreferences,
        safeAreaInsets: UIEdgeInsets = .zero,
        animateReveal: Bool
    ) {
        if self.stage !== stage {
            self.stage?.removeFromSuperview()
            self.stage = stage
            stage.isUserInteractionEnabled = false
            stage.isAccessibilityElement = false
            stage.accessibilityElementsHidden = true
            stage.isHidden = false
            stage.alpha = 1
            stage.frame = self.bounds
            self.insertSubview(stage, belowSubview: self.fallbackView)
        } else if stage.superview !== self {
            stage.isHidden = false
            stage.alpha = 1
            stage.frame = self.bounds
            self.insertSubview(stage, belowSubview: self.fallbackView)
        }

        let ground = showsNightGround ? GlowGroundColor.night : GlowGroundColor.day
        self.backgroundColor = ground
        self.fallbackView.backgroundColor = ground

        if stageVisible != self.lastStageVisible {
            self.lastStageVisible = stageVisible
            if stageVisible && animateReveal {
                UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
                    self.fallbackView.alpha = 0
                }
            } else {
                self.fallbackView.layer.removeAllAnimations()
                self.fallbackView.alpha = stageVisible ? 0 : 1
            }
        }

        let needsPillLayout = self.preferences != preferences
            || self.showsMutedPill != showsMutedPill
            || self.containerSafeArea != safeAreaInsets
            || self.peekPill.isHidden != !showsPeekPill
        self.preferences = preferences
        self.showsMutedPill = showsMutedPill
        self.containerSafeArea = safeAreaInsets
        self.peekPill.isHidden = !showsPeekPill
        if needsPillLayout {
            self.setNeedsLayout()
        }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.stage?.frame = self.bounds
        self.fallbackView.frame = self.bounds
        let fallbackSafeArea: UIEdgeInsets = if let window = self.window {
            GlowCurtainMath.effectiveSafeAreaInsets(
                local: self.safeAreaInsets,
                window: window.safeAreaInsets,
                frameInWindow: self.convert(self.bounds, to: window),
                windowBounds: window.bounds
            )
        } else {
            self.safeAreaInsets
        }
        let hasContainerSafeArea = self.containerSafeArea.top > 0
            || self.containerSafeArea.left > 0
            || self.containerSafeArea.bottom > 0
            || self.containerSafeArea.right > 0
        let effectiveSafeArea = hasContainerSafeArea ? self.containerSafeArea : fallbackSafeArea
        let area = self.bounds.inset(by: effectiveSafeArea).insetBy(dx: 12, dy: 12)
        if area.width > 0, area.height > 0 {
            let frame = PillGeometry(area: area).frame(
                width: self.preferences.bubbleWidth,
                muted: self.showsMutedPill,
                location: self.preferences.location
            )
            self.peekPill.frame = frame
            self.peekPill.layer.cornerRadius = frame.width / 2
            self.peekPill.layer.borderWidth = self.showsMutedPill ? 0 : 2.5
            self.peekPillIcon.frame = self.peekPill.bounds
            self.peekPillIcon.isHidden = !self.showsMutedPill
            self.onMetricsChanged?(effectiveSafeArea, frame)
        } else {
            self.onMetricsChanged?(effectiveSafeArea, nil)
        }
    }
}

struct GlowUnderlayRepresentable: UIViewRepresentable {
    let curtain: GlowCurtainCoordinator
    let usesCrossFade: Bool

    func makeUIView(context: Context) -> GlowUnderlayView {
        let view = GlowUnderlayView()
        let curtain = self.curtain
        view.onMetricsChanged = { safeArea, pillFrame in
            curtain.updateUnderlayMetrics(safeArea: safeArea, peekPillFrame: pillFrame)
        }
        return view
    }

    func updateUIView(_ uiView: GlowUnderlayView, context: Context) {
        let curtain = self.curtain
        uiView.onMetricsChanged = { safeArea, pillFrame in
            curtain.updateUnderlayMetrics(safeArea: safeArea, peekPillFrame: pillFrame)
        }
        uiView.configure(
            stage: curtain.stage,
            stageVisible: curtain.stageVisible,
            showsNightGround: curtain.showsNightGround,
            showsPeekPill: curtain.showsPeekPill,
            showsMutedPill: curtain.showsMutedPeekPill,
            preferences: curtain.peekPreferences,
            safeAreaInsets: curtain.safeAreaInsets,
            animateReveal: curtain.offset > 0 && !self.usesCrossFade
        )
    }
}

/// Physical top edge hairline plus subtle upward shadow drawn while Home slides over Glow.
struct GlowCurtainEdge: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let hairline = 1 / max(1, self.displayScale)
        Color.deckHairline
            .frame(height: hairline)
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.18)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 18)
                .offset(y: -hairline)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Attaches a `UIPanGestureRecognizer` to the enclosing `UIScrollView` inside `DayHomeView`
/// so pulling downward at rest-top drives the Glow curtain 1:1 without double-bounce.
struct GlowPullDownAnchor: View {
    @Environment(AppConfig.self) private var config
    @Environment(GlowCurtainCoordinator.self) private var curtain: GlowCurtainCoordinator?

    private var isEnabled: Bool {
        GlowFeature.enabled
            && self.config.journalSendConfirmed
            && self.config.glowSession != nil
            && self.config.glow.bundle != nil
            && self.curtain != nil
    }

    var body: some View {
        if let curtain = self.curtain, self.isEnabled {
            GlowPullDownBridge(curtain: curtain)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct GlowPullDownBridge: UIViewRepresentable {
    let curtain: GlowCurtainCoordinator

    func makeCoordinator() -> Coordinator {
        Coordinator(curtain: self.curtain)
    }

    func makeUIView(context: Context) -> GlowPullDownProbeView {
        let view = GlowPullDownProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        view.onHierarchyChange = { [weak view] in
            guard let view else { return }
            coordinator.attachIfNeeded(from: view)
        }
        return view
    }

    func updateUIView(_ uiView: GlowPullDownProbeView, context: Context) {
        context.coordinator.curtain = self.curtain
        let coordinator = context.coordinator
        uiView.onHierarchyChange = { [weak uiView] in
            guard let uiView else { return }
            coordinator.attachIfNeeded(from: uiView)
        }
        coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: GlowPullDownProbeView, coordinator: Coordinator) {
        uiView.onHierarchyChange = nil
        coordinator.detach()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var curtain: GlowCurtainCoordinator
        private weak var scrollView: UIScrollView?
        private var pan: UIPanGestureRecognizer?
        private var isPeeking = false
        private var didFireHaptic = false
        private var peekAnchorY: CGFloat?
        private var startedAtTop = false
        private var gestureAborted = false
        private var peekMode: GlowStartMode = .voice

        init(curtain: GlowCurtainCoordinator) {
            self.curtain = curtain
        }

        func attachIfNeeded(from view: UIView) {
            let found = Self.enclosingScrollView(of: view)
            guard found !== self.scrollView else { return }
            self.detach()
            guard let found else { return }
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(self.handlePan(_:)))
            recognizer.maximumNumberOfTouches = 1
            recognizer.cancelsTouchesInView = true
            recognizer.delegate = self
            found.addGestureRecognizer(recognizer)
            self.scrollView = found
            self.pan = recognizer
        }

        private var usesCrossFade: Bool {
            UIAccessibility.isReduceMotionEnabled || UIAccessibility.prefersCrossFadeTransitions
        }

        func detach() {
            if let pan = self.pan, let scrollView = self.scrollView {
                scrollView.removeGestureRecognizer(pan)
            }
            self.pan = nil
            self.scrollView = nil
            self.peekAnchorY = nil
            self.startedAtTop = false
            self.gestureAborted = false
            if self.isPeeking {
                self.isPeeking = false
                self.didFireHaptic = false
                self.curtain.cancelPeek(usesCrossFade: self.usesCrossFade)
            }
        }

        private static func enclosingScrollView(of view: UIView) -> UIScrollView? {
            var current = view.superview
            while let candidate = current {
                if let scrollView = candidate as? UIScrollView {
                    return scrollView
                }
                current = candidate.superview
            }
            return nil
        }

        func canBeginPull(in scrollView: UIScrollView) -> Bool {
            guard let window = scrollView.window,
                  window.isKeyWindow,
                  window.rootViewController?.presentedViewController == nil,
                  GlowController.current == nil,
                  !self.curtain.isPullBlocked,
                  !self.curtain.isPullSuppressed,
                  self.curtain.phase == .closed || (self.curtain.phase == .peeking && self.curtain.isCancellingPeek) else {
                return false
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var current = touch.view
            while let view = current {
                if view is UISwitch || view is UISlider {
                    return false
                }
                if view === self.scrollView {
                    break
                }
                current = view.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let scrollView = self.scrollView,
                  let window = scrollView.window,
                  self.canBeginPull(in: scrollView) else {
                return false
            }
            let translation = pan.translation(in: window)
            let velocity = pan.velocity(in: window)
            return GlowCurtainMath.isDownwardPullIntent(translation: translation, velocity: velocity)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if otherGestureRecognizer is UILongPressGestureRecognizer {
                return false
            }
            guard let scrollView = self.scrollView else { return false }
            if otherGestureRecognizer === scrollView.panGestureRecognizer {
                return true
            }
            if otherGestureRecognizer.view === scrollView,
               NSStringFromClass(type(of: otherGestureRecognizer)).contains("DelayedTouchesBegan") {
                return true
            }
            return false
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let window = self.scrollView?.window else {
                self.peekAnchorY = nil
                self.startedAtTop = false
                self.gestureAborted = false
                if self.isPeeking {
                    self.isPeeking = false
                    self.didFireHaptic = false
                    self.curtain.cancelPeek(usesCrossFade: self.usesCrossFade)
                }
                return
            }
            let translation = gesture.translation(in: window)
            let velocity = gesture.velocity(in: window)
            self.handlePanState(gesture.state, translationY: translation.y, velocityY: velocity.y)
        }

        func handlePanState(_ state: UIGestureRecognizer.State, translationY: CGFloat, velocityY: CGFloat) {
            guard let scrollView = self.scrollView, let window = scrollView.window else {
                self.peekAnchorY = nil
                self.startedAtTop = false
                self.gestureAborted = false
                if self.isPeeking {
                    self.isPeeking = false
                    self.didFireHaptic = false
                    self.curtain.cancelPeek(usesCrossFade: self.usesCrossFade)
                }
                return
            }
            let topOffset = GlowCurtainMath.pinnedContentOffsetY(adjustedTopInset: scrollView.adjustedContentInset.top)
            let height = self.curtain.containerHeight > 0 ? self.curtain.containerHeight : window.bounds.height
            let atTop = GlowCurtainMath.isAtTop(
                contentOffsetY: scrollView.contentOffset.y,
                adjustedTopInset: scrollView.adjustedContentInset.top
            )

            switch state {
            case .began:
                self.isPeeking = false
                self.didFireHaptic = false
                self.peekAnchorY = nil
                self.startedAtTop = false
                self.gestureAborted = false
                let interruptingCancel = self.curtain.phase == .peeking && self.curtain.isCancellingPeek
                if interruptingCancel || atTop {
                    self.startedAtTop = true
                    self.peekAnchorY = 0
                    let pull = GlowCurtainMath.peekOffset(translationY: translationY, containerHeight: height)
                    if pull > 0 {
                        self.startPeek(scrollView: scrollView, topOffset: topOffset, pull: pull)
                    }
                }
            case .changed:
                guard !self.gestureAborted else { return }
                if !self.isPeeking {
                    guard atTop else {
                        self.peekAnchorY = nil
                        self.startedAtTop = false
                        return
                    }
                    if self.peekAnchorY == nil {
                        guard velocityY >= 0 else { return }
                        self.peekAnchorY = translationY
                    }
                    let delta = translationY - (self.peekAnchorY ?? 0)
                    let pull = GlowCurtainMath.peekOffset(translationY: delta, containerHeight: height)
                    guard pull > 0 else { return }
                    self.startPeek(scrollView: scrollView, topOffset: topOffset, pull: pull)
                } else {
                    guard self.curtain.phase == .peeking, !self.curtain.isCancellingPeek else {
                        self.isPeeking = false
                        self.didFireHaptic = false
                        self.peekAnchorY = nil
                        self.startedAtTop = false
                        self.gestureAborted = true
                        return
                    }
                    let delta = translationY - (self.peekAnchorY ?? 0)
                    let pull = GlowCurtainMath.peekOffset(translationY: delta, containerHeight: height)
                    self.pinScrollView(scrollView, topOffset: topOffset)
                    self.curtain.updatePeek(offset: pull)
                    self.fireThresholdHapticIfNeeded(pull: pull)
                }
            case .ended, .cancelled, .failed:
                let aborted = self.gestureAborted
                self.gestureAborted = false
                guard !aborted, self.isPeeking else {
                    self.didFireHaptic = false
                    self.peekAnchorY = nil
                    self.startedAtTop = false
                    return
                }
                guard self.curtain.phase == .peeking, !self.curtain.isCancellingPeek else {
                    self.isPeeking = false
                    self.didFireHaptic = false
                    self.peekAnchorY = nil
                    self.startedAtTop = false
                    return
                }
                let wasEnded = state == .ended
                let anchor = self.peekAnchorY ?? 0
                let wasStartedAtTop = self.startedAtTop
                let pull = GlowCurtainMath.peekOffset(translationY: translationY - anchor, containerHeight: height)
                let mode = self.peekMode
                self.isPeeking = false
                self.peekAnchorY = nil
                self.startedAtTop = false
                self.pinScrollView(scrollView, topOffset: topOffset)
                if wasEnded, GlowCurtainMath.shouldCommitOpen(offset: pull, velocity: velocityY, startedAtTop: wasStartedAtTop) {
                    if !self.didFireHaptic {
                        self.didFireHaptic = true
                        if UserSettings.haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                    }
                    self.didFireHaptic = false
                    if let onCommit = self.curtain.onPullDownCommit {
                        onCommit(mode, velocityY)
                    } else {
                        self.curtain.cancelPeek(usesCrossFade: self.usesCrossFade)
                    }
                } else {
                    self.didFireHaptic = false
                    self.curtain.cancelPeek(usesCrossFade: self.usesCrossFade)
                }
            default:
                break
            }
        }

        private func startPeek(scrollView: UIScrollView, topOffset: CGFloat, pull: CGFloat) {
            guard self.canBeginPull(in: scrollView),
                  GlowCurtainMath.isAtTop(
                      contentOffsetY: scrollView.contentOffset.y,
                      adjustedTopInset: scrollView.adjustedContentInset.top
                  ) else {
                return
            }
            self.isPeeking = true
            // Cancel the scroll view's own pan so it neither double-bounces nor decelerates on release.
            if scrollView.panGestureRecognizer.isEnabled {
                scrollView.panGestureRecognizer.isEnabled = false
                scrollView.panGestureRecognizer.isEnabled = true
            }
            self.pinScrollView(scrollView, topOffset: topOffset)
            self.curtain.beginPeek()
            self.peekMode = self.curtain.targetMode
            self.curtain.updatePeek(offset: pull)
            self.fireThresholdHapticIfNeeded(pull: pull)
        }

        private func pinScrollView(_ scrollView: UIScrollView, topOffset: CGFloat) {
            if abs(scrollView.contentOffset.y - topOffset) > 0.01 {
                scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: topOffset), animated: false)
            }
        }

        private func fireThresholdHapticIfNeeded(pull: CGFloat) {
            guard !self.didFireHaptic, pull >= GlowCurtainMath.openThreshold else { return }
            self.didFireHaptic = true
            if UserSettings.haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        }
    }
}

final class GlowPullDownProbeView: UIView {
    var onHierarchyChange: (() -> Void)?

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        self.onHierarchyChange?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        self.onHierarchyChange?()
    }
}
