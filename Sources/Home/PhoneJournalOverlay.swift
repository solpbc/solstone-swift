// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

/// Passive touch observer that detects a second finger anywhere on the host view and cancels an
/// in-flight single-finger journal drag without delaying or swallowing any touches.
final class PassiveMultiTouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let onMultiTouch: @MainActor () -> Void

    init(onMultiTouch: @escaping @MainActor () -> Void) {
        self.onMultiTouch = onMultiTouch
        super.init(target: nil, action: nil)
        self.cancelsTouchesInView = false
        self.delaysTouchesBegan = false
        self.delaysTouchesEnded = false
        self.delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let activeCount = event.allTouches?.filter {
            $0.phase != .ended && $0.phase != .cancelled
        }.count ?? touches.count
        self.noteTouchesBegan(activeCount: activeCount)
    }

    /// Evaluates active touch count on touch-down; stays `.possible` on a single finger so UIKit
    /// continues delivering a later second finger during an in-flight drag. Returns `true` when
    /// the sequence fails (second finger detected).
    @discardableResult
    func noteTouchesBegan(activeCount: Int) -> Bool {
        if activeCount > 1 {
            self.onMultiTouch()
            self.state = .failed
            return true
        }
        return false
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        let remaining = event.allTouches?.filter {
            $0.phase != .ended && $0.phase != .cancelled && !touches.contains($0)
        }.count ?? 0
        self.noteTouchesFinished(remainingActiveCount: remaining)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        let remaining = event.allTouches?.filter {
            $0.phase != .ended && $0.phase != .cancelled && !touches.contains($0)
        }.count ?? 0
        self.noteTouchesFinished(remainingActiveCount: remaining)
    }

    /// Returns `true` when no active touches remain and the recognizer ends the touch sequence.
    @discardableResult
    func noteTouchesFinished(remainingActiveCount: Int) -> Bool {
        if remainingActiveCount == 0 {
            self.state = .failed
            return true
        }
        return false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

/// Full-screen phone journal presentation hosted in-tree above `shellLayers` on one-side windows.
/// Owns the top bar (grab handle, top-left X, journal mark), opaque drag-up peek surface,
/// bar and non-web-cover pull-down recognizers, and VoiceOver modal/escape semantics.
struct PhoneJournalOverlay<Content: View>: View {
    let controller: PhoneJournalController
    let journalIdentity: JournalIdentity
    let usesSunArcHeaderGround: Bool
    let isDeviceLockEnabled: Bool
    let prefersCrossFade: Bool
    let isExternallyBlocked: Bool
    let keyboard: WindowKeyboardObserver
    let pullBridge: JournalPagePullBridge
    let onRequestClose: () -> Void
    var onRequestEscapeClose: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    @AccessibilityFocusState private var headingFocused: Bool
    @State private var externalBlockBox = PhoneJournalBoolBox()
    @State private var prefersCrossFadeBox = PhoneJournalBoolBox()
    @State private var measuredSafeAreaInsets = EdgeInsets()

    var body: some View {
        ZStack(alignment: .top) {
            if self.controller.scrimOpacity > 0 {
                Color.black
                    .opacity(self.controller.scrimOpacity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            if self.controller.showsJournalBar {
                let sheetShape = UnevenRoundedRectangle(
                    topLeadingRadius: self.controller.cornerRadius,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: self.controller.cornerRadius,
                    style: .continuous
                )
                let sheetOffsetY = self.controller.isUsingCrossFade ? 0 : self.controller.offsetY
                let sheetOpacity = self.controller.isUsingCrossFade ? self.controller.fadeOpacity : 1

                // Opaque sheet ground runs to the bottom of the screen even behind the keyboard
                // (ignoring both container and keyboard safe areas) so Home never shows through
                // around floating keyboard corners while the page itself still ends above the keyboard.
                Color.deckGround
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(sheetShape)
                    .shadow(
                        color: Color.black.opacity(self.controller.cornerRadius > 0 ? 0.18 : 0),
                        radius: 20,
                        y: -6
                    )
                    .offset(y: sheetOffsetY)
                    .opacity(sheetOpacity)
                    .ignoresSafeArea(.all)
                    .accessibilityHidden(true)

                self.sheetSurface(safeAreaInsets: self.measuredSafeAreaInsets)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(sheetShape)
                    .offset(y: sheetOffsetY)
                    .opacity(sheetOpacity)
                    .ignoresSafeArea(.container, edges: .all)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("shell.pane.journal")
                    .accessibilityAction(.escape) {
                        if let onRequestEscapeClose = self.onRequestEscapeClose {
                            onRequestEscapeClose()
                        } else {
                            self.onRequestClose()
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            GeometryReader { proxy in
                let fullHeight = proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
                Color.clear
                    .onAppear {
                        self.measuredSafeAreaInsets = proxy.safeAreaInsets
                        self.controller.updateContainerHeight(fullHeight)
                    }
                    .onChange(of: fullHeight) { _, next in
                        if abs(self.controller.containerHeight - next) > 1 {
                            self.pullBridge.cancelActiveDrag()
                        }
                        self.controller.updateContainerHeight(next)
                    }
                    .onChange(of: proxy.safeAreaInsets) { _, next in
                        self.measuredSafeAreaInsets = next
                    }
            }
            .ignoresSafeArea(.keyboard)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .background {
            PhoneJournalWindowObserver(keyboard: self.keyboard)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onAppear {
            self.externalBlockBox.value = self.isExternallyBlocked
            self.prefersCrossFadeBox.value = self.prefersCrossFade
            self.wirePullBridge()
        }
        .onChange(of: self.isExternallyBlocked) { _, blocked in
            self.externalBlockBox.value = blocked
        }
        .onChange(of: self.prefersCrossFade) { _, prefers in
            self.prefersCrossFadeBox.value = prefers
        }
        .onChange(of: self.controller.isJournalMounted) { wasMounted, isMounted in
            if !wasMounted, isMounted {
                self.headingFocused = true
            }
        }
        .allowsHitTesting(self.controller.isActive && self.controller.showsJournalBar)
    }

    private func sheetSurface(safeAreaInsets: EdgeInsets) -> some View {
        VStack(spacing: 0) {
            PhoneJournalHeaderBar(
                safeAreaInsets: safeAreaInsets,
                journalIdentity: self.journalIdentity,
                returnTarget: self.controller.returnTarget,
                usesSunArcGround: self.controller.isJournalMounted && self.usesSunArcHeaderGround,
                headingFocused: self.$headingFocused,
                onClose: self.onRequestClose
            )
            .overlay {
                PhoneJournalPullAreaHost(
                    allowsInsideWebView: false,
                    allowsInsideScrollView: true,
                    appliesLongPressCutoff: false,
                    isBlocked: self.isExternallyBlocked || !self.controller.isOpen || self.controller.isAwaitingLayerClose,
                    keyboard: self.keyboard,
                    prefersCrossFade: self.prefersCrossFade,
                    controller: self.controller,
                    onDismissKeyboard: { self.dismissKeyboard() },
                    onMultiTouchInterrupt: { self.pullBridge.cancelActiveDrag() }
                )
            }

            ZStack {
                if self.controller.isJournalMounted {
                    self.content()
                        .id(self.controller.openEpoch)
                        .environment(\.phoneJournalBarOwnedByHost, true)
                        .environment(\.phoneJournalPullBridge, self.pullBridge)
                        .overlay {
                            // Default pull-down on non-scrolling native covers (unlock panel, waiting,
                            // error, refused, checking, awaiting confirmation, probing); bails on any
                            // WKWebView (handled by JournalPagePullBridge) or UIScrollView.
                            PhoneJournalPullAreaHost(
                                allowsInsideWebView: false,
                                allowsInsideScrollView: false,
                                appliesLongPressCutoff: true,
                                isBlocked: self.isExternallyBlocked || !self.controller.isOpen || self.controller.isAwaitingLayerClose,
                                keyboard: self.keyboard,
                                prefersCrossFade: self.prefersCrossFade,
                                controller: self.controller,
                                onDismissKeyboard: { self.dismissKeyboard() },
                                onMultiTouchInterrupt: { self.pullBridge.cancelActiveDrag() }
                            )
                        }
                } else {
                    self.peekBody
                }
            }
            // Restore horizontal and bottom hardware safe areas inside the edge-to-edge sheet so
            // native covers stay clear of Dynamic Island / home indicator, while `InAppJournalView`
            // keeps `.ignoresSafeArea(.container, edges: .bottom)` for the web view.
            .safeAreaPadding(
                EdgeInsets(
                    top: 0,
                    leading: safeAreaInsets.leading,
                    bottom: self.keyboard.isVisible ? 0 : safeAreaInsets.bottom,
                    trailing: safeAreaInsets.trailing
                )
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.deckGround)
    }

    /// Opaque ground shown while dragging up before commit: zero readable frames of a locked or
    /// unverified journal, and zero biometric/passcode prompt on an abandoned drag.
    private var peekBody: some View {
        ZStack {
            Color.deckGround
            if self.isDeviceLockEnabled {
                VStack(spacing: 16) {
                    Image(systemName: "lock.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(AppStrings.ios_dashboard_heading())
                        .font(.headline)
                        .foregroundStyle(.primary)
                }
                .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func wirePullBridge() {
        self.pullBridge.isKeyboardVisible = { [weak keyboard = self.keyboard] in
            keyboard?.isVisible ?? false
        }
        self.pullBridge.isExternallyBlocked = { [weak controller = self.controller, weak box = self.externalBlockBox] in
            guard let controller else { return true }
            return !controller.isOpen || controller.isAwaitingLayerClose || (box?.value ?? false)
        }
        self.pullBridge.onDismissKeyboard = { [weak bridge = self.pullBridge] in
            Self.resignFirstResponder()
            bridge?.noteKeyboardDismissedByPull()
        }
        self.pullBridge.onBeginDragDown = { [weak controller = self.controller, weak crossFadeBox = self.prefersCrossFadeBox] in
            controller?.beginDragDown(prefersCrossFade: crossFadeBox?.value ?? false)
        }
        self.pullBridge.onUpdateDragDown = { [weak controller = self.controller] dy in
            controller?.updateDragDown(translationY: dy)
        }
        self.pullBridge.onEndDragDown = { [weak controller = self.controller] dy, vy, cancelled in
            controller?.endDragDown(translationY: dy, velocityY: vy, cancelled: cancelled)
        }
        self.pullBridge.onInterruptDrag = { [weak controller = self.controller] in
            controller?.settleForInterruption()
        }
    }

    private func dismissKeyboard() {
        Self.resignFirstResponder()
        self.pullBridge.noteKeyboardDismissedByPull()
    }

    private static func resignFirstResponder() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

/// Top bar of the full-screen phone journal: subtle grab handle above the mark, top-left X
/// (`>= 44x44`, never pushed off at AX5 or clipped by landscape Dynamic Island), and the journal's mark.
struct PhoneJournalHeaderBar: View {
    let safeAreaInsets: EdgeInsets
    let journalIdentity: JournalIdentity
    let returnTarget: PhoneJournalReturnTarget
    let usesSunArcGround: Bool
    var headingFocused: AccessibilityFocusState<Bool>.Binding
    let onClose: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                // Decorative grab handle: 36 x 5 pt, 3 pt below the top safe area, faint.
                // Omitted at accessibility text sizes so the mark always wins if they would crowd.
                if !self.dynamicTypeSize.isAccessibilitySize {
                    Capsule()
                        .fill(Color.secondary.opacity(0.35))
                        .frame(width: 36, height: 5)
                        .padding(.top, 3)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }

                HStack(spacing: 8) {
                    Button(action: self.onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(width: 44, height: 44)
                    .layoutPriority(1)
                    .accessibilityLabel(self.returnTarget.closeSpokenLabel())
                    .accessibilityIdentifier(self.returnTarget.closeAccessibilityIdentifier)

                    Spacer(minLength: 4)

                    HStack(spacing: 8) {
                        JournalMarkCompactChips(identity: self.journalIdentity)
                        JournalMarkInlineWords(words: self.journalIdentity.words)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .accessibilityShowsLargeContentViewer()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(self.journalIdentity.spokenValue)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("shell.pane.journal.heading")
                    .accessibilityFocused(self.headingFocused)

                    Spacer(minLength: 4)

                    // Mirrors the leading button width so the mark stays visually centered when room permits.
                    Color.clear
                        .frame(width: 44, height: 44)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .padding(.leading, self.safeAreaInsets.leading + 10)
                .padding(.trailing, self.safeAreaInsets.trailing + 10)
                .padding(.top, self.dynamicTypeSize.isAccessibilitySize ? 4 : 8)
                .padding(.bottom, 4)
                .frame(minHeight: 52)
            }
            .padding(.top, self.safeAreaInsets.top)

            Color.journalHairline
                .frame(height: 1 / max(1, self.displayScale))
                .accessibilityHidden(true)
        }
        .background {
            if self.usesSunArcGround {
                SunArcGroundFill()
            } else {
                Color.deckGround
            }
        }
    }
}

/// Attaches a non-intercepting pull-down recognizer to either the header bar or the overlay's
/// non-web body area without blocking button taps, `WKWebView`, or `UIScrollView` interactions.
private struct PhoneJournalPullAreaHost: UIViewRepresentable {
    let allowsInsideWebView: Bool
    let allowsInsideScrollView: Bool
    let appliesLongPressCutoff: Bool
    let isBlocked: Bool
    let keyboard: WindowKeyboardObserver
    let prefersCrossFade: Bool
    let controller: PhoneJournalController
    let onDismissKeyboard: () -> Void
    var onMultiTouchInterrupt: () -> Void = {}

    func makeCoordinator() -> Coordinator {
        Coordinator(
            keyboard: self.keyboard,
            controller: self.controller,
            onDismissKeyboard: self.onDismissKeyboard,
            onMultiTouchInterrupt: self.onMultiTouchInterrupt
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
        coordinator.allowsInsideWebView = self.allowsInsideWebView
        coordinator.allowsInsideScrollView = self.allowsInsideScrollView
        coordinator.appliesLongPressCutoff = self.appliesLongPressCutoff
        coordinator.isBlocked = self.isBlocked
        coordinator.prefersCrossFade = self.prefersCrossFade
        coordinator.onDismissKeyboard = self.onDismissKeyboard
        coordinator.onMultiTouchInterrupt = self.onMultiTouchInterrupt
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
        var allowsInsideWebView = false
        var allowsInsideScrollView = false
        var appliesLongPressCutoff = false
        var isBlocked = false
        var prefersCrossFade = false
        var onDismissKeyboard: () -> Void
        var onMultiTouchInterrupt: () -> Void

        private let keyboard: WindowKeyboardObserver
        private let controller: PhoneJournalController
        private weak var probeView: UIView?
        private weak var attachedView: UIView?
        private var pan: UIPanGestureRecognizer?
        private var multiTouchObserver: PassiveMultiTouchObserver?
        private var touchStartTime: ContinuousClock.Instant = .now
        private var passedSlopBeforeLongPress = false
        private var longPressExpired = false
        private var consumedKeyboard = false
        private var isDragging = false

        init(
            keyboard: WindowKeyboardObserver,
            controller: PhoneJournalController,
            onDismissKeyboard: @escaping () -> Void,
            onMultiTouchInterrupt: @escaping () -> Void
        ) {
            self.keyboard = keyboard
            self.controller = controller
            self.onDismissKeyboard = onDismissKeyboard
            self.onMultiTouchInterrupt = onMultiTouchInterrupt
        }

        func attachIfNeeded(from probe: UIView) {
            self.probeView = probe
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
                self?.interruptActiveDrag()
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
            self.probeView = nil
            if self.isDragging {
                self.isDragging = false
                self.controller.settleForInterruption()
            }
        }

        private func interruptActiveDrag() {
            self.onMultiTouchInterrupt()
            guard self.isDragging else { return }
            self.isDragging = false
            self.controller.settleForInterruption()
            if let pan = self.pan, pan.isEnabled {
                pan.isEnabled = false
                pan.isEnabled = true
            }
        }

        private func touchHitsExcludedView(_ touch: UITouch) -> Bool {
            var current = touch.view
            while let view = current {
                if !self.allowsInsideWebView, view is WKWebView {
                    return true
                }
                if !self.allowsInsideScrollView, view is UIScrollView {
                    return true
                }
                if view is UIControl, !self.allowsInsideScrollView {
                    return true
                }
                current = view.superview
            }
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard !self.isBlocked,
                  let probe = self.probeView,
                  let window = probe.window,
                  window.rootViewController?.presentedViewController == nil,
                  probe.bounds.width > 0, probe.bounds.height > 0,
                  probe.bounds.contains(touch.location(in: probe)) else {
                return false
            }
            guard !self.touchHitsExcludedView(touch) else { return false }
            self.touchStartTime = ContinuousClock.now
            self.passedSlopBeforeLongPress = false
            self.longPressExpired = false
            self.consumedKeyboard = false
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view,
                  let window = view.window,
                  !self.isBlocked,
                  window.rootViewController?.presentedViewController == nil else {
                return false
            }
            if self.appliesLongPressCutoff, !self.passedSlopBeforeLongPress {
                if self.touchStartTime.duration(to: ContinuousClock.now) >= PhoneJournalGestureMath.longPressCutoff {
                    self.longPressExpired = true
                    return false
                }
                self.passedSlopBeforeLongPress = true
            }
            guard !self.longPressExpired else { return false }
            return PhoneJournalGestureMath.isVerticalDownward(translation: pan.translation(in: view))
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let translation = recognizer.translation(in: view)
            let velocity = recognizer.velocity(in: view)

            switch recognizer.state {
            case .began:
                if self.keyboard.isVisible {
                    self.consumedKeyboard = true
                    self.onDismissKeyboard()
                    return
                }
                self.isDragging = true
                self.controller.beginDragDown(prefersCrossFade: self.prefersCrossFade)
                self.controller.updateDragDown(translationY: translation.y)
            case .changed:
                if self.consumedKeyboard { return }
                guard self.isDragging else { return }
                if recognizer.numberOfTouches > 1 {
                    self.isDragging = false
                    self.controller.settleForInterruption()
                    recognizer.isEnabled = false
                    recognizer.isEnabled = true
                    return
                }
                self.controller.updateDragDown(translationY: translation.y)
            case .ended, .cancelled, .failed:
                let wasConsumed = self.consumedKeyboard
                self.consumedKeyboard = false
                if wasConsumed { return }
                guard self.isDragging else { return }
                self.isDragging = false
                self.controller.endDragDown(
                    translationY: translation.y,
                    velocityY: velocity.y,
                    cancelled: recognizer.state != .ended
                )
            default:
                break
            }
        }
    }
}

/// Mutable reference box so closures wired once into `JournalPagePullBridge` read live flags.
@MainActor
private final class PhoneJournalBoolBox {
    var value = false
}

/// Keeps `WindowKeyboardObserver.window` bound to the overlay's own `UIWindow`.
private struct PhoneJournalWindowObserver: UIViewRepresentable {
    let keyboard: WindowKeyboardObserver

    func makeUIView(context: Context) -> WindowSpyView {
        let view = WindowSpyView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onWindowChange = { [weak keyboard = self.keyboard] window in
            keyboard?.window = window
        }
        return view
    }

    func updateUIView(_ uiView: WindowSpyView, context: Context) {
        self.keyboard.window = uiView.window
    }

    final class WindowSpyView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            self.onWindowChange?(self.window)
        }
    }
}

/// Hides the enclosing `UINavigationController`'s view tree (navigation bar, root view, and
/// every value or value-less pushed destination) from assistive tech without removing or
/// collapsing the navigation bar visually, so a pushed page's title bar never jumps under a falling sheet.
struct NavigationBarAccessibilityHider: UIViewRepresentable {
    let hidden: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        view.onHierarchyChange = { [weak view] in
            guard let view else { return }
            coordinator.apply(from: view)
        }
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.hidden = self.hidden
        context.coordinator.apply(from: uiView)
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        uiView.onHierarchyChange = nil
        coordinator.restore()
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
    final class Coordinator {
        var hidden = false
        private weak var navigationController: UINavigationController?

        func apply(from view: UIView) {
            let nav = Self.enclosingNavigationController(of: view)
            if let previous = self.navigationController, previous !== nav {
                previous.view.accessibilityElementsHidden = false
                previous.navigationBar.accessibilityElementsHidden = false
            }
            self.navigationController = nav
            nav?.view.accessibilityElementsHidden = self.hidden
            nav?.navigationBar.accessibilityElementsHidden = self.hidden
        }

        func restore() {
            self.navigationController?.view.accessibilityElementsHidden = false
            self.navigationController?.navigationBar.accessibilityElementsHidden = false
            self.navigationController = nil
        }

        private static func enclosingNavigationController(of view: UIView) -> UINavigationController? {
            var responder: UIResponder? = view
            while let current = responder {
                if let nav = current as? UINavigationController {
                    return nav
                }
                if let vc = current as? UIViewController, let nav = vc.navigationController {
                    return nav
                }
                responder = current.next
            }
            return nil
        }
    }
}
