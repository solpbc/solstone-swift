// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Observation
import SwiftUI
import UIKit

/// Pure geometry, threshold, and gesture-decision math for the full-screen phone journal.
/// Kept UIKit-free so every rule can be exercised directly in unit tests.
nonisolated enum PhoneJournalGestureMath: Sendable {
    static let pillHitExpansion: CGFloat = 14
    static let minimumBottomSystemExclusion: CGFloat = 20

    static let openDistanceFraction: CGFloat = 0.18
    static let openFlickVelocity: CGFloat = -450
    static let openFlickMinimumDistance: CGFloat = 20

    static let closeDistanceFraction: CGFloat = 0.22
    static let closeFlickVelocity: CGFloat = 550
    static let closeFlickMinimumDistance: CGFloat = 24

    /// A finger that paused longer than this before lifting loses its flick velocity.
    static let pauseVelocityResetDelay: Duration = .milliseconds(90)
    /// Staying inside touch slop for this long counts as a long press (text selection), never a pull.
    static let longPressCutoff: Duration = .milliseconds(350)
    /// Touch distance that ends the long-press clock without waiting for a web probe response.
    static let touchSlop: CGFloat = 8
    /// Grace distance while awaiting an async DOM probe verdict before failing closed.
    static let pendingProbeGraceDistance: CGFloat = 24
    /// Home's Glow pull-down ignores downward pulls for this window after the journal closes.
    static let glowCooldownDuration: Duration = .milliseconds(700)

    /// Vertical-to-horizontal ratio required to treat a drag as vertical pull intent.
    static let verticalConeRatio: CGFloat = 1.25

    static let maxScrimOpacity: Double = 0.2
    static let raiseCornerRadius: CGFloat = 30
    static let maxLowerCornerRadius: CGFloat = 34
    static let raiseCatchUpDistance: CGFloat = 50

    static let openAnimationDuration: TimeInterval = 0.28
    static let closeAnimationDuration: TimeInterval = 0.22
    static let crossFadeDuration: TimeInterval = 0.18

    /// Expands the Home journal pill frame by 14 pt on every side, clamped strictly above
    /// the bottom system edge (Home indicator / Control Center strip).
    static func swipeUpHitRect(
        pillFrame: CGRect,
        windowBounds: CGRect,
        bottomSafeAreaInset: CGFloat
    ) -> CGRect {
        guard pillFrame.width > 0, pillFrame.height > 0,
              windowBounds.width > 0, windowBounds.height > 0 else {
            return .zero
        }
        let expanded = pillFrame.insetBy(dx: -Self.pillHitExpansion, dy: -Self.pillHitExpansion)
        let minX = max(windowBounds.minX, expanded.minX)
        let maxX = min(windowBounds.maxX, expanded.maxX)
        let minY = max(windowBounds.minY, expanded.minY)
        let systemExclusion = max(max(0, bottomSafeAreaInset), Self.minimumBottomSystemExclusion)
        let maxY = min(expanded.maxY, windowBounds.maxY - systemExclusion)
        guard maxX > minX, maxY > minY else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func isVerticalUpward(translation: CGPoint) -> Bool {
        translation.y < 0 && abs(translation.y) > abs(translation.x) * Self.verticalConeRatio
    }

    static func isVerticalDownward(translation: CGPoint) -> Bool {
        translation.y > 0 && translation.y > abs(translation.x) * Self.verticalConeRatio
    }

    static func effectiveVelocity(
        rawVelocityY: CGFloat,
        sinceLastMovement: Duration
    ) -> CGFloat {
        sinceLastMovement > Self.pauseVelocityResetDelay ? 0 : rawVelocityY
    }

    static func shouldCommitOpen(
        translationY: CGFloat,
        velocityY: CGFloat,
        containerHeight: CGFloat,
        sinceLastMovement: Duration = .zero
    ) -> Bool {
        guard containerHeight > 0 else { return false }
        let distance = max(0, -translationY)
        if distance > containerHeight * Self.openDistanceFraction {
            return true
        }
        let v = Self.effectiveVelocity(rawVelocityY: velocityY, sinceLastMovement: sinceLastMovement)
        return v <= Self.openFlickVelocity && distance > Self.openFlickMinimumDistance
    }

    static func shouldCommitClose(
        translationY: CGFloat,
        velocityY: CGFloat,
        containerHeight: CGFloat,
        sinceLastMovement: Duration = .zero
    ) -> Bool {
        guard containerHeight > 0 else { return false }
        let distance = max(0, translationY)
        if distance > containerHeight * Self.closeDistanceFraction {
            return true
        }
        let v = Self.effectiveVelocity(rawVelocityY: velocityY, sinceLastMovement: sinceLastMovement)
        return v >= Self.closeFlickVelocity && distance > Self.closeFlickMinimumDistance
    }

    /// Top Y offset while dragging upward from `startY` on Home. Smoothly catches up to the
    /// finger over the first 50 pt so the rising edge meets the thumb instead of lagging below it.
    static func raiseOffsetY(
        startY: CGFloat,
        translationY: CGFloat,
        containerHeight: CGFloat
    ) -> CGFloat {
        guard containerHeight > 0 else { return 0 }
        let upward = max(0, -translationY)
        let catchUp = min(1, upward / Self.raiseCatchUpDistance)
        let top = containerHeight - max(0, containerHeight - startY) * catchUp - upward
        return min(containerHeight, max(0, top))
    }

    static func lowerOffsetY(translationY: CGFloat, containerHeight: CGFloat) -> CGFloat {
        guard containerHeight > 0 else { return 0 }
        return min(containerHeight, max(0, translationY))
    }

    static func lowerCornerRadius(offsetY: CGFloat) -> CGFloat {
        min(Self.maxLowerCornerRadius, max(0, offsetY) / 2)
    }

    static func scrimOpacity(offsetY: CGFloat, containerHeight: CGFloat) -> Double {
        guard containerHeight > 0 else { return 0 }
        let progress = max(0, min(1, 1 - Double(offsetY / containerHeight)))
        return Self.maxScrimOpacity * progress
    }

    /// Delay until an ease-out fall from `startOffsetY` to `endOffsetY` over `duration` carries
    /// the sheet's top edge past `thresholdY` (the bottom of Home's journal button).
    static func easeOutCrossingDelay(
        from startOffsetY: CGFloat,
        to endOffsetY: CGFloat,
        thresholdY: CGFloat,
        duration: TimeInterval
    ) -> Duration {
        guard duration > 0, endOffsetY > startOffsetY, thresholdY > startOffsetY else { return .zero }
        if thresholdY >= endOffsetY {
            return .milliseconds(Int((duration * 1000).rounded()))
        }
        let fraction = Double((thresholdY - startOffsetY) / (endOffsetY - startOffsetY))
        let u = 1.0 - sqrt(max(0.0, 1.0 - fraction))
        return .milliseconds(max(0, Int((u * duration * 1000).rounded())))
    }
}

/// What sits directly behind the full-screen phone journal when it closes.
nonisolated enum PhoneJournalReturnTarget: Equatable, Sendable {
    case home
    case underlay

    var closeAccessibilityIdentifier: String {
        switch self {
        case .home: "shell.showHome"
        case .underlay: "shell.journal.close"
        }
    }

    func closeSpokenLabel() -> String {
        switch self {
        case .home: AppStrings.ios_shell_showhome()
        case .underlay: AppStrings.ios_contentview_close()
        }
    }
}

/// Pure fresh-touch + long-press + keyboard-first decision state for one page/cover pull touch.
nonisolated struct PhoneJournalPullTouchState: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        case pending
        case allowed
        case denied
        case claimed
        case consumedKeyboard
    }

    let token: UInt64
    let startTime: ContinuousClock.Instant
    private(set) var passedSlopBeforeLongPress = false
    private(set) var verdict: Verdict

    init(token: UInt64, startTime: ContinuousClock.Instant, initialVerdict: Verdict = .pending) {
        self.token = token
        self.startTime = startTime
        self.verdict = initialVerdict
    }

    /// Stops the long-press clock as soon as the finger moves past touch slop within 0.35 s,
    /// without waiting for an async page probe. Holding inside slop for 0.35 s denies the touch.
    mutating func noteMovement(distanceFromStart: CGFloat, now: ContinuousClock.Instant) {
        guard self.verdict == .pending || self.verdict == .allowed else { return }
        if !self.passedSlopBeforeLongPress {
            let elapsed = self.startTime.duration(to: now)
            if elapsed >= PhoneJournalGestureMath.longPressCutoff {
                self.verdict = .denied
                return
            }
            if distanceFromStart >= PhoneJournalGestureMath.touchSlop {
                self.passedSlopBeforeLongPress = true
            }
        }
        if self.verdict == .pending, distanceFromStart > PhoneJournalGestureMath.pendingProbeGraceDistance {
            self.verdict = .denied
        }
    }

    mutating func applyProbeResult(token: UInt64, allowed: Bool, now: ContinuousClock.Instant) {
        guard token == self.token, self.verdict == .pending else { return }
        if !self.passedSlopBeforeLongPress,
           self.startTime.duration(to: now) >= PhoneJournalGestureMath.longPressCutoff {
            self.verdict = .denied
            return
        }
        self.verdict = allowed ? .allowed : .denied
    }

    enum ClaimDecision: Equatable, Sendable {
        case wait
        case deny
        case dismissKeyboard
        case startPull
    }

    mutating func evaluateClaim(
        translation: CGPoint,
        now: ContinuousClock.Instant,
        keyboardVisible: Bool,
        nativeStillAtTop: Bool
    ) -> ClaimDecision {
        let distance = hypot(translation.x, translation.y)
        self.noteMovement(distanceFromStart: distance, now: now)

        switch self.verdict {
        case .denied, .consumedKeyboard:
            return .deny
        case .claimed:
            return .startPull
        case .pending:
            guard PhoneJournalGestureMath.isVerticalDownward(translation: translation) else {
                if distance >= PhoneJournalGestureMath.touchSlop {
                    self.verdict = .denied
                    return .deny
                }
                return .wait
            }
            return .wait
        case .allowed:
            guard PhoneJournalGestureMath.isVerticalDownward(translation: translation) else {
                if distance >= PhoneJournalGestureMath.touchSlop {
                    self.verdict = .denied
                    return .deny
                }
                return .wait
            }
            if !self.passedSlopBeforeLongPress,
               self.startTime.duration(to: now) >= PhoneJournalGestureMath.longPressCutoff {
                self.verdict = .denied
                return .deny
            }
            guard nativeStillAtTop else {
                self.verdict = .denied
                return .deny
            }
            if keyboardVisible {
                self.verdict = .consumedKeyboard
                return .dismissKeyboard
            }
            self.verdict = .claimed
            return .startPull
        }
    }
}

/// Owns the full-screen phone journal's phase, visual offset, close epoch, and transition timers.
@Observable
@MainActor
final class PhoneJournalController {
    enum Phase: Equatable {
        case closed
        case peekingUp
        case opening
        case open
        case draggingDown
        case closingLayer
        case closing
    }

    enum OpenStyle: Equatable {
        case slide
        case fade
        case immediate
    }

    private(set) var phase: Phase = .closed
    private(set) var offsetY: CGFloat = 0
    private(set) var fadeOpacity: Double = 0
    private(set) var isUsingCrossFade = false
    private(set) var containerHeight: CGFloat = 0
    private(set) var homePillBottomY: CGFloat = 0
    private(set) var isFallingClearOfHomePill = false
    /// Stored so observers of `hidesHomePill` only invalidate when the boolean actually flips,
    /// not on every `offsetY` frame during a drag.
    private(set) var hidesHomePill = false
    /// Observable flag true while pull-down or VoiceOver Escape is waiting on the page to close
    /// an in-page layer, so SwiftUI blocks new pull recognizers during Escape waits too.
    private(set) var isAwaitingLayerClose = false
    private(set) var returnTarget: PhoneJournalReturnTarget = .home
    /// Monotonically incremented on every close completion so SwiftUI cannot coalesce a
    /// `.closing -> .closed -> .opening` transition and skip `dismantleUIView` on `InAppJournalView`.
    private(set) var openEpoch: UInt64 = 0

    @ObservationIgnored var onWillBeginAnimatedClose: ((PhoneJournalReturnTarget, Bool) -> Void)?
    @ObservationIgnored var onDidCompleteClose: ((PhoneJournalReturnTarget, Bool) -> Void)?
    /// Returns true when the journal page currently has an open in-page `layer` (dialog, glance,
    /// share sheet, or photo) that pull-down or VoiceOver Escape should close before Home.
    @ObservationIgnored var isLayerOpenNow: () -> Bool = { false }
    /// Runs the one-step page script to close an open `layer` (never undoing a `link` or stopping
    /// a `move`). When nil, pull-down and Escape go straight to closing the journal.
    @ObservationIgnored var onTryCloseOpenLayer: (() async -> PhoneJournalLayerCloseOutcome)?
    @ObservationIgnored private var transitionTask: Task<Void, Never>?
    @ObservationIgnored private var pillClearTask: Task<Void, Never>?
    @ObservationIgnored private var layerCloseTask: Task<Void, Never>?
    @ObservationIgnored private var dragBeganWithLayer = false
    @ObservationIgnored private var pendingCloseFromUserAction = false
    @ObservationIgnored private var pendingCloseTarget: PhoneJournalReturnTarget = .home
    @ObservationIgnored private var lastDragStartY: CGFloat = 0
    @ObservationIgnored private var lastDragMoveTime: ContinuousClock.Instant = .now
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    /// True whenever the real `InAppJournalView` should remain mounted.
    var isJournalMounted: Bool {
        switch self.phase {
        case .opening, .open, .draggingDown, .closingLayer, .closing: true
        case .closed, .peekingUp: false
        }
    }

    /// True whenever the journal logically counts as open (matching former `presentedPane == .journal`).
    var isOpen: Bool {
        switch self.phase {
        case .opening, .open, .draggingDown, .closingLayer: true
        case .closed, .peekingUp, .closing: false
        }
    }

    /// True during any phase other than `.closed`.
    var isActive: Bool {
        self.phase != .closed
    }

    /// True once the full-screen journal is at rest covering the shell underneath.
    var isSettledOpen: Bool {
        self.phase == .open
    }

    /// True while the full-screen journal is opening or at rest covering the shell underneath,
    /// so assistive tech cannot reach controls behind it during or after the open transition.
    var hidesUnderlyingFromAccessibility: Bool {
        self.phase == .opening || self.phase == .open
    }

    /// True from the very first frame the journal bar is visible on screen until settled closed,
    /// so Home's journal button hides immediately and the mark never shows twice.
    var showsJournalBar: Bool {
        switch self.phase {
        case .closed:
            false
        case .peekingUp:
            !self.isUsingCrossFade
        case .opening, .open, .draggingDown, .closingLayer, .closing:
            true
        }
    }

    /// Pure rule for `hidesHomePill`: hides from the first frame the sheet rises, and returns as
    /// soon as a falling sheet's top edge has passed below Home's journal button.
    var computedHidesHomePill: Bool {
        switch self.phase {
        case .closed:
            return false
        case .peekingUp:
            return !self.isUsingCrossFade && !self.isFallingClearOfHomePill
        case .opening, .open:
            return true
        case .draggingDown, .closingLayer:
            if self.isUsingCrossFade || self.homePillBottomY <= 0 { return true }
            return self.offsetY < self.homePillBottomY
        case .closing:
            return self.isUsingCrossFade || !self.isFallingClearOfHomePill
        }
    }

    private func syncHidesHomePill() {
        let next = self.computedHidesHomePill
        if next != self.hidesHomePill {
            self.hidesHomePill = next
        }
    }

    func updateHomePillBottomY(_ bottomY: CGFloat) {
        guard bottomY > 0, bottomY.isFinite else { return }
        self.homePillBottomY = bottomY
        self.syncHidesHomePill()
    }

    var cornerRadius: CGFloat {
        guard !self.isUsingCrossFade else { return 0 }
        switch self.phase {
        case .peekingUp:
            return PhoneJournalGestureMath.raiseCornerRadius
        case .draggingDown, .closingLayer, .closing:
            return PhoneJournalGestureMath.lowerCornerRadius(offsetY: self.offsetY)
        case .opening:
            return self.offsetY > 0 ? PhoneJournalGestureMath.raiseCornerRadius : 0
        case .open, .closed:
            return 0
        }
    }

    var scrimOpacity: Double {
        switch self.phase {
        case .closed:
            return 0
        case .peekingUp:
            return self.isUsingCrossFade ? 0 : PhoneJournalGestureMath.scrimOpacity(offsetY: self.offsetY, containerHeight: self.containerHeight)
        case .opening, .open, .draggingDown, .closingLayer, .closing:
            if self.isUsingCrossFade {
                return PhoneJournalGestureMath.maxScrimOpacity * self.fadeOpacity
            }
            return PhoneJournalGestureMath.scrimOpacity(offsetY: self.offsetY, containerHeight: self.containerHeight)
        }
    }

    func updateContainerHeight(_ height: CGFloat) {
        guard height > 0, height.isFinite else { return }
        let changed = self.containerHeight > 0 && abs(self.containerHeight - height) > 1
        self.containerHeight = height
        if changed,
           self.phase == .peekingUp || self.phase == .opening || self.phase == .draggingDown || self.phase == .closingLayer || self.phase == .closing
        {
            self.settleForInterruption()
        }
    }

    // MARK: - Interactive swipe-up from Home

    func beginPeekUp(startY: CGFloat, prefersCrossFade: Bool) {
        guard self.phase == .closed else { return }
        self.cancelTransitionTask()
        self.isFallingClearOfHomePill = false
        self.isUsingCrossFade = prefersCrossFade
        self.returnTarget = .home
        self.lastDragStartY = startY
        self.lastDragMoveTime = self.now()
        self.phase = .peekingUp
        if prefersCrossFade {
            self.offsetY = 0
            self.fadeOpacity = 0
        } else {
            self.offsetY = self.containerHeight
            self.fadeOpacity = 1
        }
        self.syncHidesHomePill()
    }

    func updatePeekUp(translationY: CGFloat) {
        guard self.phase == .peekingUp else { return }
        self.lastDragMoveTime = self.now()
        guard !self.isUsingCrossFade else {
            self.offsetY = 0
            self.fadeOpacity = 0
            self.syncHidesHomePill()
            return
        }
        self.offsetY = PhoneJournalGestureMath.raiseOffsetY(
            startY: self.lastDragStartY,
            translationY: translationY,
            containerHeight: self.containerHeight
        )
        self.syncHidesHomePill()
    }

    func endPeekUp(
        translationY: CGFloat,
        velocityY: CGFloat,
        cancelled: Bool,
        onCommit: () -> Void
    ) {
        guard self.phase == .peekingUp else { return }
        let sinceMove = self.lastDragMoveTime.duration(to: self.now())
        let shouldCommit = !cancelled && PhoneJournalGestureMath.shouldCommitOpen(
            translationY: translationY,
            velocityY: velocityY,
            containerHeight: self.containerHeight,
            sinceLastMovement: sinceMove
        )
        if shouldCommit {
            onCommit()
            // If `onCommit` did not open the journal (for example, a handoff was pending),
            // let the sheet fall back so Home is never left covered by an empty peek.
            if self.phase == .peekingUp {
                self.cancelPeekUp()
            }
        } else {
            self.cancelPeekUp()
        }
    }

    private func cancelPeekUp() {
        self.cancelTransitionTask()
        if self.isUsingCrossFade {
            self.phase = .closed
            self.offsetY = 0
            self.fadeOpacity = 0
            self.isFallingClearOfHomePill = false
            self.syncHidesHomePill()
            return
        }
        let startY = self.offsetY
        let height = self.containerHeight
        self.scheduleHomePillReturnForFall(
            from: startY,
            to: height,
            duration: PhoneJournalGestureMath.closeAnimationDuration
        )
        withAnimation(.easeOut(duration: PhoneJournalGestureMath.closeAnimationDuration)) {
            self.offsetY = height
        }
        self.syncHidesHomePill()
        self.transitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(PhoneJournalGestureMath.closeAnimationDuration * 1000)))
            guard !Task.isCancelled, let self, self.phase == .peekingUp else { return }
            self.phase = .closed
            self.offsetY = 0
            self.fadeOpacity = 0
            self.isFallingClearOfHomePill = false
            self.syncHidesHomePill()
        }
    }

    // MARK: - Open

    /// Synchronously finalizes an in-flight `.closing` transition before a new open writes
    /// `journalInitialPath` / `journalSocialJoinRequest` or calls `journalPageKeeper.journalOpened()`.
    func finalizeClosingIfNeeded() {
        guard self.phase == .closing else { return }
        self.finalizeCloseImmediately()
    }

    /// Opens the phone journal. If it is already `.open`, preserves `returnTarget`, cancels any
    /// in-flight Escape layer-close wait, and avoids re-animating so deep links / notices navigate
    /// in place. If it is `.closingLayer`, cancels the wait, preserves `returnTarget`, and settles
    /// smoothly back from its current offset. If it is mid-`.closing`, finalizes the pending close
    /// (and increments `openEpoch`) first before opening cleanly.
    func open(
        returnTarget: PhoneJournalReturnTarget,
        prefersCrossFade: Bool,
        animated: Bool
    ) {
        if self.phase == .open {
            self.cancelLayerCloseTask()
            return
        }
        if self.phase == .closingLayer {
            self.cancelLayerCloseTask()
            self.isUsingCrossFade = prefersCrossFade
            if animated {
                self.snapBackToOpen()
            } else {
                self.cancelTransitionTask()
                self.offsetY = 0
                self.fadeOpacity = 1
                self.phase = .open
                self.syncHidesHomePill()
            }
            return
        }
        if self.phase == .closing {
            self.finalizeCloseImmediately()
        }
        self.cancelTransitionTask()
        self.isFallingClearOfHomePill = false

        let alreadyVisibleOnScreen = self.showsJournalBar
        let alreadyRising = self.phase == .peekingUp || self.phase == .opening
        if !alreadyRising {
            self.returnTarget = returnTarget
        }
        self.isUsingCrossFade = prefersCrossFade

        let style: OpenStyle = !animated ? .immediate : (prefersCrossFade ? .fade : .slide)
        switch style {
        case .immediate:
            self.offsetY = 0
            self.fadeOpacity = 1
            self.phase = .open
            self.syncHidesHomePill()
        case .fade:
            self.offsetY = 0
            if !alreadyVisibleOnScreen {
                self.fadeOpacity = 0
            }
            self.phase = .opening
            self.syncHidesHomePill()
            if alreadyVisibleOnScreen {
                withAnimation(.easeInOut(duration: PhoneJournalGestureMath.crossFadeDuration)) {
                    self.fadeOpacity = 1
                }
                self.scheduleOpenSettle(after: PhoneJournalGestureMath.crossFadeDuration)
            } else {
                // Mount one initial frame at opacity 0 before animating so SwiftUI does not coalesce the fade-in.
                self.transitionTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !Task.isCancelled, let self, self.phase == .opening else { return }
                    withAnimation(.easeInOut(duration: PhoneJournalGestureMath.crossFadeDuration)) {
                        self.fadeOpacity = 1
                    }
                    try? await Task.sleep(for: .milliseconds(Int(PhoneJournalGestureMath.crossFadeDuration * 1000)))
                    guard !Task.isCancelled, self.phase == .opening else { return }
                    self.offsetY = 0
                    self.fadeOpacity = 1
                    self.phase = .open
                    self.syncHidesHomePill()
                }
            }
        case .slide:
            if !alreadyRising, self.containerHeight <= 0 {
                self.offsetY = 0
                self.fadeOpacity = 1
                self.phase = .open
                self.syncHidesHomePill()
                return
            }
            if !alreadyRising {
                self.offsetY = self.containerHeight
            }
            self.fadeOpacity = 1
            self.phase = .opening
            self.syncHidesHomePill()
            if alreadyVisibleOnScreen {
                withAnimation(.spring(response: PhoneJournalGestureMath.openAnimationDuration, dampingFraction: 0.92, blendDuration: 0)) {
                    self.offsetY = 0
                }
                self.scheduleOpenSettle(after: PhoneJournalGestureMath.openAnimationDuration)
            } else {
                // Mount one initial frame at containerHeight before animating so tap-to-open visibly slides up.
                self.transitionTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !Task.isCancelled, let self, self.phase == .opening else { return }
                    withAnimation(.spring(response: PhoneJournalGestureMath.openAnimationDuration, dampingFraction: 0.92, blendDuration: 0)) {
                        self.offsetY = 0
                    }
                    try? await Task.sleep(for: .milliseconds(Int(PhoneJournalGestureMath.openAnimationDuration * 1000)))
                    guard !Task.isCancelled, self.phase == .opening else { return }
                    self.offsetY = 0
                    self.fadeOpacity = 1
                    self.phase = .open
                    self.syncHidesHomePill()
                }
            }
        }
    }

    private func scheduleOpenSettle(after seconds: TimeInterval) {
        self.transitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard !Task.isCancelled, let self, self.phase == .opening else { return }
            self.offsetY = 0
            self.fadeOpacity = 1
            self.phase = .open
            self.syncHidesHomePill()
        }
    }

    // MARK: - Interactive pull-down close

    func beginDragDown(prefersCrossFade: Bool) {
        guard self.phase == .open || self.phase == .opening, !self.isAwaitingLayerClose else { return }
        self.cancelTransitionTask()
        self.dragBeganWithLayer = self.isLayerOpenNow()
        self.isFallingClearOfHomePill = false
        self.isUsingCrossFade = prefersCrossFade
        self.lastDragMoveTime = self.now()
        self.offsetY = 0
        self.fadeOpacity = 1
        self.phase = .draggingDown
        self.syncHidesHomePill()
    }

    func updateDragDown(translationY: CGFloat) {
        guard self.phase == .draggingDown else { return }
        self.lastDragMoveTime = self.now()
        guard !self.isUsingCrossFade else {
            self.offsetY = 0
            self.fadeOpacity = 1
            self.syncHidesHomePill()
            return
        }
        self.offsetY = PhoneJournalGestureMath.lowerOffsetY(
            translationY: translationY,
            containerHeight: self.containerHeight
        )
        self.syncHidesHomePill()
    }

    func endDragDown(translationY: CGFloat, velocityY: CGFloat, cancelled: Bool) {
        guard self.phase == .draggingDown else { return }
        let beganWithLayer = self.dragBeganWithLayer
        self.dragBeganWithLayer = false
        let sinceMove = self.lastDragMoveTime.duration(to: self.now())
        let shouldClose = !cancelled && PhoneJournalGestureMath.shouldCommitClose(
            translationY: translationY,
            velocityY: velocityY,
            containerHeight: self.containerHeight,
            sinceLastMovement: sinceMove
        )
        guard shouldClose else {
            self.snapBackToOpen()
            return
        }
        if (beganWithLayer || self.isLayerOpenNow()), let tryClose = self.onTryCloseOpenLayer {
            let prefersCrossFade = self.isUsingCrossFade
            self.phase = .closingLayer
            self.syncHidesHomePill()
            self.cancelLayerCloseTask()
            self.isAwaitingLayerClose = true
            self.layerCloseTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self, self.phase == .closingLayer else { return }
                let outcome = await tryClose()
                guard !Task.isCancelled else { return }
                self.layerCloseTask = nil
                self.isAwaitingLayerClose = false
                guard self.phase == .closingLayer else { return }
                switch outcome {
                case .closedLayer, .alreadyGone:
                    self.snapBackToOpen()
                case .timedOutOrUnavailable:
                    self.commitClose(fromUserAction: true, prefersCrossFade: prefersCrossFade, animated: true)
                }
            }
            return
        }
        self.commitClose(fromUserAction: true, prefersCrossFade: self.isUsingCrossFade, animated: true)
    }

    /// Handles VoiceOver's two-finger scrub (`.accessibilityAction(.escape)`). Closes an open
    /// in-page `layer` first when one is present (never undoing a `link` or stopping a `move`),
    /// falling back to closing the journal if the page is stuck or has no open layer.
    func handleEscapeClose(prefersCrossFade: Bool) {
        guard self.phase == .open || self.phase == .opening, !self.isAwaitingLayerClose else { return }
        if self.isLayerOpenNow(), let tryClose = self.onTryCloseOpenLayer {
            self.isAwaitingLayerClose = true
            self.layerCloseTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self, self.phase == .open || self.phase == .opening else { return }
                let outcome = await tryClose()
                guard !Task.isCancelled else { return }
                self.layerCloseTask = nil
                self.isAwaitingLayerClose = false
                guard self.phase == .open || self.phase == .opening else { return }
                switch outcome {
                case .closedLayer, .alreadyGone:
                    break
                case .timedOutOrUnavailable:
                    self.commitClose(fromUserAction: true, prefersCrossFade: prefersCrossFade, animated: true)
                }
            }
            return
        }
        self.commitClose(fromUserAction: true, prefersCrossFade: prefersCrossFade, animated: true)
    }

    private func snapBackToOpen() {
        self.cancelTransitionTask()
        if self.isUsingCrossFade {
            self.offsetY = 0
            self.fadeOpacity = 1
            self.phase = .open
            self.syncHidesHomePill()
            return
        }
        self.phase = .opening
        withAnimation(.spring(response: 0.24, dampingFraction: 0.9, blendDuration: 0)) {
            self.offsetY = 0
        }
        self.syncHidesHomePill()
        self.scheduleOpenSettle(after: 0.24)
    }

    // MARK: - Close

    /// Closes the phone journal. When animated, notifies `onWillBeginAnimatedClose` immediately
    /// (setting `keeper.isClosing = true` without flashing a lock cover mid-slide) and unmounts
    /// `InAppJournalView` + increments `openEpoch` once the slide/fade finishes.
    func commitClose(
        fromUserAction: Bool,
        prefersCrossFade: Bool,
        animated: Bool
    ) {
        guard self.phase != .closed else { return }
        if self.phase == .peekingUp {
            self.cancelTransitionTask()
            self.phase = .closed
            self.offsetY = 0
            self.fadeOpacity = 0
            self.syncHidesHomePill()
            return
        }
        if self.phase == .closing {
            if !animated {
                self.finalizeCloseImmediately()
            }
            return
        }

        self.cancelTransitionTask()
        self.isUsingCrossFade = prefersCrossFade
        self.pendingCloseFromUserAction = fromUserAction
        self.pendingCloseTarget = self.returnTarget

        if !animated {
            self.onWillBeginAnimatedClose?(self.pendingCloseTarget, self.pendingCloseFromUserAction)
            self.finalizeCloseImmediately()
            return
        }

        self.onWillBeginAnimatedClose?(self.pendingCloseTarget, self.pendingCloseFromUserAction)
        let startOffsetY = self.offsetY
        self.phase = .closing
        if prefersCrossFade {
            self.syncHidesHomePill()
            withAnimation(.easeInOut(duration: PhoneJournalGestureMath.crossFadeDuration)) {
                self.fadeOpacity = 0
            }
            self.scheduleCloseFinalize(after: PhoneJournalGestureMath.crossFadeDuration)
        } else {
            let targetY = max(self.containerHeight, 1)
            self.scheduleHomePillReturnForFall(
                from: startOffsetY,
                to: targetY,
                duration: PhoneJournalGestureMath.closeAnimationDuration
            )
            withAnimation(.easeOut(duration: PhoneJournalGestureMath.closeAnimationDuration)) {
                self.offsetY = targetY
            }
            self.syncHidesHomePill()
            self.scheduleCloseFinalize(after: PhoneJournalGestureMath.closeAnimationDuration)
        }
    }

    private func scheduleCloseFinalize(after seconds: TimeInterval) {
        self.transitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard !Task.isCancelled, let self, self.phase == .closing else { return }
            self.finalizeCloseImmediately()
        }
    }

    private func finalizeCloseImmediately() {
        self.cancelTransitionTask()
        let wasMounted = self.isJournalMounted
        let target = self.pendingCloseTarget
        let fromUser = self.pendingCloseFromUserAction
        self.openEpoch &+= 1
        self.phase = .closed
        self.offsetY = 0
        self.fadeOpacity = 0
        self.isFallingClearOfHomePill = false
        self.returnTarget = .home
        self.pendingCloseFromUserAction = false
        self.syncHidesHomePill()
        if wasMounted {
            self.onDidCompleteClose?(target, fromUser)
        }
    }

    // MARK: - Interruptions & fold/resize

    /// Synchronously settles any transient animation or drag with zero animation so app-switcher
    /// snapshots never capture a mid-drag frame and lock covers take effect immediately.
    func settleForInterruption() {
        self.cancelTransitionTask()
        self.isFallingClearOfHomePill = false
        switch self.phase {
        case .closed, .open:
            self.syncHidesHomePill()
        case .peekingUp:
            self.phase = .closed
            self.offsetY = 0
            self.fadeOpacity = 0
            self.syncHidesHomePill()
        case .opening, .draggingDown, .closingLayer:
            self.offsetY = 0
            self.fadeOpacity = 1
            self.phase = .open
            self.syncHidesHomePill()
        case .closing:
            self.finalizeCloseImmediately()
        }
    }

    /// Called before `reshape()` reads `isOpen` so folding/unfolding never moves a half-dragged
    /// or closing journal.
    func settleForReshape() {
        self.settleForInterruption()
    }

    /// Resets the phone journal controller when moving cleanly to two sides (`nav.goToJournal()`),
    /// without invoking close cleanup, Glow cooldown, or focus dismissal.
    func resetForTwoSides() {
        self.cancelTransitionTask()
        self.isFallingClearOfHomePill = false
        self.phase = .closed
        self.offsetY = 0
        self.fadeOpacity = 0
        self.returnTarget = .home
        self.pendingCloseFromUserAction = false
        self.syncHidesHomePill()
    }

    private func scheduleHomePillReturnForFall(
        from startOffsetY: CGFloat,
        to endOffsetY: CGFloat,
        duration: TimeInterval
    ) {
        self.pillClearTask?.cancel()
        self.pillClearTask = nil
        guard self.homePillBottomY > 0 else {
            self.isFallingClearOfHomePill = false
            self.syncHidesHomePill()
            return
        }
        if startOffsetY >= self.homePillBottomY {
            self.isFallingClearOfHomePill = true
            self.syncHidesHomePill()
            return
        }
        self.isFallingClearOfHomePill = false
        let delay = PhoneJournalGestureMath.easeOutCrossingDelay(
            from: startOffsetY,
            to: endOffsetY,
            thresholdY: self.homePillBottomY,
            duration: duration
        )
        if delay <= .zero {
            self.isFallingClearOfHomePill = true
            self.syncHidesHomePill()
            return
        }
        self.syncHidesHomePill()
        self.pillClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.isFallingClearOfHomePill = true
            self.syncHidesHomePill()
        }
    }

    private func cancelLayerCloseTask() {
        self.layerCloseTask?.cancel()
        self.layerCloseTask = nil
        self.isAwaitingLayerClose = false
    }

    private func cancelTransitionTask() {
        self.transitionTask?.cancel()
        self.transitionTask = nil
        self.pillClearTask?.cancel()
        self.pillClearTask = nil
        self.cancelLayerCloseTask()
        self.dragBeganWithLayer = false
    }
}

/// Observes keyboard visibility scoped to the overlay's own `UIWindow`, so multi-window
/// narrow windows do not treat another window's keyboard as covering this journal.
@Observable
@MainActor
final class WindowKeyboardObserver {
    private(set) var isVisible = false
    @ObservationIgnored weak var window: UIWindow?
    @ObservationIgnored private let target: NotificationTarget

    init() {
        let target = NotificationTarget()
        self.target = target
        target.onShow = { [weak self] endFrame in
            self?.handleShow(endFrame: endFrame)
        }
        target.onHide = { [weak self] in
            self?.isVisible = false
        }
        target.start()
    }

    private func handleShow(endFrame: CGRect?) {
        guard let endFrame, endFrame.height > 1 else {
            self.isVisible = false
            return
        }
        guard let window = self.window else {
            self.isVisible = true
            return
        }
        let frameInWindow = window.convert(endFrame, from: nil)
        let intersection = window.bounds.intersection(frameInWindow)
        self.isVisible = !intersection.isNull && intersection.height > 1
    }

    private final class NotificationTarget: NSObject {
        var onShow: (@MainActor (CGRect?) -> Void)?
        var onHide: (@MainActor () -> Void)?

        func start() {
            let center = NotificationCenter.default
            center.addObserver(
                self,
                selector: #selector(self.keyboardWillShow(_:)),
                name: UIResponder.keyboardWillShowNotification,
                object: nil
            )
            center.addObserver(
                self,
                selector: #selector(self.keyboardDidHide(_:)),
                name: UIResponder.keyboardWillHideNotification,
                object: nil
            )
            center.addObserver(
                self,
                selector: #selector(self.keyboardDidHide(_:)),
                name: UIResponder.keyboardDidHideNotification,
                object: nil
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc private func keyboardWillShow(_ notification: Notification) {
            let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            MainActor.assumeIsolated {
                self.onShow?(endFrame)
            }
        }

        @objc private func keyboardDidHide(_ notification: Notification) {
            MainActor.assumeIsolated {
                self.onHide?()
            }
        }
    }
}

/// Captures a weak reference to `DayHomeView`'s enclosing `UIScrollView` without intercepting touches,
/// matching `GlowPullDownBridge`'s `enclosingScrollView(of:)` discovery pattern.
@MainActor
final class HomeScrollViewBox {
    weak var scrollView: UIScrollView?
}

struct HomeScrollViewAnchor: UIViewRepresentable {
    let box: HomeScrollViewBox

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onHierarchyChange = { [weak view, weak box = self.box] in
            guard let view, let box else { return }
            box.scrollView = Self.enclosingScrollView(of: view)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        self.box.scrollView = Self.enclosingScrollView(of: uiView)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: ()) {
        uiView.onHierarchyChange = nil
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

    final class AnchorView: UIView {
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
}

/// Non-intercepting ancestor `UIPanGestureRecognizer` that turns an upward vertical swipe
/// starting on Home's journal pill (plus its clamped 14 pt apron) into an interactive raise
/// of the full-screen phone journal, while leaving taps, `.glass` feedback, and all non-Home
/// screens untouched.
struct PhoneJournalOpenGestureHost: UIViewRepresentable {
    let isAllowed: Bool
    let pillFrameInWindow: CGRect
    let prefersCrossFade: Bool
    let homeScrollBox: HomeScrollViewBox
    let controller: PhoneJournalController
    let onCommitOpen: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            homeScrollBox: self.homeScrollBox,
            controller: self.controller,
            onCommitOpen: self.onCommitOpen
        )
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        view.onHierarchyChange = { [weak view] in
            guard let view else { return }
            coordinator.attachIfNeeded(from: view)
        }
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isAllowed = self.isAllowed
        coordinator.pillFrameInWindow = self.pillFrameInWindow
        coordinator.prefersCrossFade = self.prefersCrossFade
        coordinator.onCommitOpen = self.onCommitOpen
        coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        uiView.onHierarchyChange = nil
        coordinator.detach()
    }

    final class ProbeView: UIView {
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

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isAllowed = false
        var pillFrameInWindow: CGRect = .zero
        var prefersCrossFade = false
        var onCommitOpen: () -> Void

        private let homeScrollBox: HomeScrollViewBox
        private let controller: PhoneJournalController
        private weak var attachedView: UIView?
        private var pan: UIPanGestureRecognizer?
        private var multiTouchObserver: PassiveMultiTouchObserver?
        private var startY: CGFloat = 0
        private var isTracking = false

        init(
            homeScrollBox: HomeScrollViewBox,
            controller: PhoneJournalController,
            onCommitOpen: @escaping () -> Void
        ) {
            self.homeScrollBox = homeScrollBox
            self.controller = controller
            self.onCommitOpen = onCommitOpen
        }

        func attachIfNeeded(from probe: UIView) {
            guard let target = probe.window?.rootViewController?.view ?? probe.superview else { return }
            guard target !== self.attachedView else { return }
            self.detach()
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(self.handlePan(_:)))
            recognizer.maximumNumberOfTouches = 1
            recognizer.delaysTouchesBegan = false
            recognizer.cancelsTouchesInView = true
            recognizer.delegate = self
            target.addGestureRecognizer(recognizer)
            let multiTouch = PassiveMultiTouchObserver { [weak self] in
                self?.interruptActiveTracking()
            }
            target.addGestureRecognizer(multiTouch)
            self.attachedView = target
            self.pan = recognizer
            self.multiTouchObserver = multiTouch
        }

        func detach() {
            if let view = self.attachedView {
                if let pan = self.pan { view.removeGestureRecognizer(pan) }
                if let multiTouch = self.multiTouchObserver { view.removeGestureRecognizer(multiTouch) }
            }
            self.pan = nil
            self.multiTouchObserver = nil
            self.attachedView = nil
            if self.isTracking {
                self.isTracking = false
                self.controller.settleForInterruption()
            }
        }

        private func interruptActiveTracking() {
            guard self.isTracking else { return }
            self.isTracking = false
            self.controller.settleForInterruption()
            if let pan = self.pan, pan.isEnabled {
                pan.isEnabled = false
                pan.isEnabled = true
            }
        }

        private func canAcceptTouch(at locationInWindow: CGPoint, in window: UIWindow) -> Bool {
            guard self.isAllowed,
                  window.rootViewController?.presentedViewController == nil,
                  self.controller.phase == .closed else {
                return false
            }
            let hitRect = PhoneJournalGestureMath.swipeUpHitRect(
                pillFrame: self.pillFrameInWindow,
                windowBounds: window.bounds,
                bottomSafeAreaInset: window.safeAreaInsets.bottom
            )
            return hitRect.contains(locationInWindow)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let window = gestureRecognizer.view?.window else { return false }
            let location = touch.location(in: window)
            guard self.canAcceptTouch(at: location, in: window) else { return false }
            self.startY = location.y
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view,
                  let window = view.window,
                  self.isAllowed,
                  window.rootViewController?.presentedViewController == nil,
                  self.controller.phase == .closed else {
                return false
            }
            let translation = pan.translation(in: view)
            return PhoneJournalGestureMath.isVerticalUpward(translation: translation)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Recognize alongside DayHomeView's ScrollView only while resolving direction in the
            // +14 pt apron; once our upward pan begins, we cancel the scroll view's pan.
            if let scrollView = self.homeScrollBox.scrollView,
               otherGestureRecognizer === scrollView.panGestureRecognizer {
                return !self.isTracking
            }
            return false
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view, let window = view.window else { return }
            let translation = recognizer.translation(in: view)
            let velocity = recognizer.velocity(in: view)

            switch recognizer.state {
            case .began:
                self.isTracking = true
                // Stop DayHomeView's scroll view from scrolling underneath while the journal rises.
                if let scrollPan = self.homeScrollBox.scrollView?.panGestureRecognizer, scrollPan.isEnabled {
                    scrollPan.isEnabled = false
                    scrollPan.isEnabled = true
                }
                self.controller.updateContainerHeight(window.bounds.height)
                self.controller.beginPeekUp(startY: self.startY, prefersCrossFade: self.prefersCrossFade)
                self.controller.updatePeekUp(translationY: translation.y)
            case .changed:
                guard self.isTracking else { return }
                if recognizer.numberOfTouches > 1 {
                    self.isTracking = false
                    self.controller.settleForInterruption()
                    recognizer.isEnabled = false
                    recognizer.isEnabled = true
                    return
                }
                self.controller.updatePeekUp(translationY: translation.y)
            case .ended, .cancelled, .failed:
                guard self.isTracking else { return }
                self.isTracking = false
                let cancelled = recognizer.state != .ended
                self.controller.endPeekUp(
                    translationY: translation.y,
                    velocityY: velocity.y,
                    cancelled: cancelled,
                    onCommit: self.onCommitOpen
                )
            default:
                break
            }
        }
    }
}
