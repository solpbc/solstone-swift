// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

/// Arbitrates pull-down-to-close on the live journal `WKWebView` with a native top/zoom/deceleration
/// gate, a 0.35 s long-press cutoff (stopped once the finger passes touch slop), and an isolated
/// `WKContentWorld` DOM probe via `callAsyncJavaScript` — installing no script message handlers.
@MainActor
final class JournalPagePullBridge: NSObject, UIGestureRecognizerDelegate {
    static let contentWorld = WKContentWorld.world(name: "journal-pull")

    /// Runs inside `contentWorld` on touch-down to verify the page is at its top and nothing
    /// under the finger owns the drag. Returns `true` only when every check passes; fails closed
    /// on any error or unrecognized state.
    nonisolated static let probeScript = """
    return (() => {
      try {
        const ct = (document.contentType || '').toLowerCase();
        if (!document.body || (ct && !ct.includes('html'))) return false;
        if (!allowZoomedKeyboard && window.visualViewport && window.visualViewport.scale > 1.01) return false;
        const rootScroll = document.scrollingElement ? document.scrollingElement.scrollTop : (window.scrollY || 0);
        if (rootScroll > 1) return false;
        if (document.fullscreenElement) return false;
        const isCoveredByPin = document.documentElement.hasAttribute('data-dashboard-covered');
        if (!isCoveredByPin && document.body.classList && document.body.classList.contains('has-managed-dialog')) return false;

        const isVisible = (el) => {
          if (!el || el.hidden) return false;
          let cur = el;
          while (cur && cur.nodeType === 1) {
            if (cur.hidden) return false;
            const cs = getComputedStyle(cur);
            if (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse') return false;
            cur = cur.parentElement;
          }
          const r = el.getBoundingClientRect();
          return r.width > 0 && r.height > 0;
        };

        const checkOverlay = (selector) => {
          let nodes;
          try { nodes = document.querySelectorAll(selector); } catch (_) { return false; }
          for (const node of nodes) {
            if (isCoveredByPin && node.id === 'dashboard-lock-screen') continue;
            if (isVisible(node)) return true;
          }
          return false;
        };
        if (checkOverlay('dialog[open], [data-convey-active-dialog], [role="dialog"], [role="alertdialog"], [aria-modal="true"], #status-pane:not([hidden]), #diagnostic-console.visible')) {
          return false;
        }
        if (checkOverlay(':popover-open')) return false;

        const sel = window.getSelection ? window.getSelection() : null;
        if (sel && !sel.isCollapsed) return false;

        const vv = window.visualViewport;
        const hitX = x + (vv ? (vv.offsetLeft || 0) : 0);
        const hitY = y + (vv ? (vv.offsetTop || 0) : 0);
        const hit = document.elementFromPoint(hitX, hitY);
        if (!hit) return false;

        const forbiddenSelector = 'input, textarea, select, [contenteditable="true"], [contenteditable=""], [role="slider"], [data-own], [data-panel-area], .leaflet-container, canvas, .pace-chart, [draggable="true"], #app-dock, .app-dock, iframe, video[controls], audio[controls]';
        if (hit.closest && hit.closest(forbiddenSelector)) return false;

        // Named full-page wrappers whose horizontal overflow should not steal a vertical downward pull.
        const pageWrapperSelector = '.entities-container, #thinkingRunsContent > section, .body-table-wrap, .body-days';

        const touchActionBlocksDown = (raw) => {
          if (!raw) return false;
          const tokens = raw.toLowerCase().trim().split(/\\s+/);
          if (tokens.includes('auto') || tokens.includes('manipulation')) return false;
          if (tokens.includes('none') || tokens.includes('pinch-zoom')) return true;
          if (tokens.includes('pan-y') || tokens.includes('pan-down')) return false;
          if (tokens.includes('pan-x') || tokens.includes('pan-left') || tokens.includes('pan-right') || tokens.includes('pan-up')) {
            return true;
          }
          return false;
        };

        let cur = hit;
        while (cur && cur !== document.documentElement) {
          const cs = getComputedStyle(cur);
          if (touchActionBlocksDown(cs.touchAction)) return false;

          const oy = cs.overflowY;
          const ox = cs.overflowX;
          const canScrollY = (oy === 'auto' || oy === 'scroll' || oy === 'overlay') && (cur.scrollHeight > cur.clientHeight + 1);
          const canScrollX = (ox === 'auto' || ox === 'scroll' || ox === 'overlay') && (cur.scrollWidth > cur.clientWidth + 1);

          if (canScrollY && cur.scrollTop > 1) return false;
          // Horizontal-only strips (photo/film strips, carousels) keep their touch, except named page wrappers
          // where the native vertical cone arbitrates vertical pull vs horizontal pan.
          if (canScrollX && !canScrollY && !(cur.matches && cur.matches(pageWrapperSelector))) return false;
          if (canScrollX && !(cur.matches && cur.matches(pageWrapperSelector))) {
            const snap = (cs.scrollSnapType || '').trim().toLowerCase();
            if (snap.startsWith('x') || snap.startsWith('inline') || cs.overscrollBehaviorX === 'contain') {
              return false;
            }
          }
          cur = cur.parentElement;
        }
        return true;
      } catch (_) {
        return false;
      }
    })();
    """

    private weak var webView: WKWebView?
    private weak var owner: AnyObject?
    private var touchObserver: JournalPullTouchObserver?
    private var panRecognizer: UIPanGestureRecognizer?

    private var touchToken: UInt64 = 0
    private var touchState: PhoneJournalPullTouchState?
    private var claimAnchorY: CGFloat = 0
    private var isDragging = false
    private var lastUnzoomedBeforeKeyboard = true
    private var autoZoomRestoreTask: Task<Void, Never>?

    private let now: @MainActor () -> ContinuousClock.Instant

    /// Read directly from `JournalWebView.Coordinator` so mid-session PDF/image navigation
    /// never depends on a SwiftUI re-render.
    var isDocumentFile: @MainActor () -> Bool = { false }
    var isKeyboardVisible: @MainActor () -> Bool = { false }
    var isExternallyBlocked: @MainActor () -> Bool = { false }
    var onDismissKeyboard: @MainActor () -> Void = {}
    var onBeginDragDown: @MainActor () -> Void = {}
    var onUpdateDragDown: @MainActor (CGFloat) -> Void = { _ in }
    var onEndDragDown: @MainActor (CGFloat, CGFloat, Bool) -> Void = { _, _, _ in }
    var onInterruptDrag: @MainActor () -> Void = {}

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
        super.init()
    }

    var attachedWebView: WKWebView? { self.webView }
    var panCancelsTouchesInView: Bool? { self.panRecognizer?.cancelsTouchesInView }

    func attach(to webView: WKWebView, owner: AnyObject? = nil) {
        if self.webView === webView, self.touchObserver != nil, self.panRecognizer != nil {
            self.owner = owner
            return
        }
        self.detach()
        self.webView = webView
        self.owner = owner

        let observer = JournalPullTouchObserver(
            onTouchDown: { [weak self, weak webView] touch, allTouchesCount in
                guard let self, let webView else { return }
                self.handleTouchDown(touch, allTouchesCount: allTouchesCount, in: webView)
            },
            onTouchMove: { [weak self] distance in
                self?.handleTouchMove(distanceFromStart: distance)
            },
            onMultiTouch: { [weak self] in
                self?.cancelActiveDrag()
            }
        )
        webView.addGestureRecognizer(observer)
        self.touchObserver = observer

        let pan = UIPanGestureRecognizer(target: self, action: #selector(self.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delaysTouchesBegan = false
        // Must remain false so WebKit continues receiving touches while the DOM probe is pending.
        pan.cancelsTouchesInView = false
        pan.delegate = self
        webView.addGestureRecognizer(pan)
        self.panRecognizer = pan
    }

    /// Detaches from the active web view. When `owner` is supplied, ignores stale detach calls
    /// from an outgoing container after a newer container has already claimed the bridge.
    func detach(owner: AnyObject? = nil) {
        if let owner, let currentOwner = self.owner, currentOwner !== owner {
            return
        }
        self.autoZoomRestoreTask?.cancel()
        self.autoZoomRestoreTask = nil
        self.cancelActiveDrag()
        if let webView = self.webView {
            if let observer = self.touchObserver {
                webView.removeGestureRecognizer(observer)
            }
            if let pan = self.panRecognizer {
                webView.removeGestureRecognizer(pan)
            }
        }
        self.touchObserver = nil
        self.panRecognizer = nil
        self.webView = nil
        self.owner = nil
        self.touchState = nil
        self.lastUnzoomedBeforeKeyboard = true
    }

    /// Restores WebKit input-focus auto-zoom back to `minimumZoomScale` after a bar or page pull
    /// dismisses the keyboard, without undoing intentional pinch-zoom that existed before the keyboard.
    func noteKeyboardDismissedByPull() {
        guard self.lastUnzoomedBeforeKeyboard, let webView = self.webView else { return }
        self.autoZoomRestoreTask?.cancel()
        self.autoZoomRestoreTask = Task { @MainActor [weak self, weak webView] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self, let webView, self.webView === webView, !self.isKeyboardVisible() else {
                return
            }
            let scrollView = webView.scrollView
            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            }
        }
    }

    /// Computes CSS visual-viewport coordinates for `document.elementFromPoint(x, y)`.
    static func cssViewportPoint(for locationInWebView: CGPoint, in webView: WKWebView) -> CGPoint {
        Self.cssViewportPoint(
            for: locationInWebView,
            adjustedContentInset: webView.scrollView.adjustedContentInset,
            zoomScale: webView.scrollView.zoomScale
        )
    }

    nonisolated static func cssViewportPoint(
        for locationInWebView: CGPoint,
        adjustedContentInset inset: UIEdgeInsets,
        zoomScale: CGFloat
    ) -> CGPoint {
        let scale = max(1, zoomScale)
        return CGPoint(
            x: (locationInWebView.x - inset.left) / scale,
            y: (locationInWebView.y - inset.top) / scale
        )
    }

    /// Directly evaluates `probeScript` at `locationInWebView` in `contentWorld` (exposed for runtime tests).
    func evaluateDOMProbe(
        at locationInWebView: CGPoint,
        in webView: WKWebView,
        allowZoomedKeyboard: Bool = false
    ) async -> Bool {
        let cssPoint = Self.cssViewportPoint(for: locationInWebView, in: webView)
        do {
            let result = try await webView.callAsyncJavaScript(
                Self.probeScript,
                arguments: [
                    "x": Double(cssPoint.x),
                    "y": Double(cssPoint.y),
                    "allowZoomedKeyboard": allowZoomedKeyboard
                ],
                in: nil,
                contentWorld: Self.contentWorld
            )
            return (result as? Bool) ?? false
        } catch {
            return false
        }
    }

    private func passesFastNativeGate(
        in webView: WKWebView,
        allTouchesCount: Int,
        keyboardVisible: Bool
    ) -> Bool {
        guard allTouchesCount == 1,
              !self.isExternallyBlocked(),
              !self.isDocumentFile(),
              webView.window?.rootViewController?.presentedViewController == nil else {
            return false
        }
        let scrollView = webView.scrollView
        // WebKit auto-zooms inputs with font size < 16px while the keyboard is up; allow that zoom
        // only while the keyboard is visible so a first page pull can still dismiss the keyboard.
        let zoomOK = keyboardVisible || scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
        guard !scrollView.isDecelerating,
              zoomOK,
              self.isNativeScrollAtTop(scrollView) else {
            return false
        }
        return true
    }

    private func isNativeScrollAtTop(_ scrollView: UIScrollView) -> Bool {
        scrollView.contentOffset.y <= -scrollView.adjustedContentInset.top + 2
    }

    private func handleTouchDown(_ touch: UITouch, allTouchesCount: Int, in webView: WKWebView) {
        self.touchToken &+= 1
        let token = self.touchToken
        let startTime = self.now()
        let keyboardVisible = self.isKeyboardVisible()
        if !keyboardVisible {
            let scrollView = webView.scrollView
            self.lastUnzoomedBeforeKeyboard = scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
        }

        guard self.passesFastNativeGate(
            in: webView,
            allTouchesCount: allTouchesCount,
            keyboardVisible: keyboardVisible
        ) else {
            self.touchState = PhoneJournalPullTouchState(token: token, startTime: startTime, initialVerdict: .denied)
            return
        }

        self.touchState = PhoneJournalPullTouchState(token: token, startTime: startTime, initialVerdict: .pending)
        let location = touch.location(in: webView)
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView else { return }
            let allowed = await self.evaluateDOMProbe(
                at: location,
                in: webView,
                allowZoomedKeyboard: keyboardVisible
            )
            self.touchState?.applyProbeResult(token: token, allowed: allowed, now: self.now())
        }
    }

    private func handleTouchMove(distanceFromStart: CGFloat) {
        self.touchState?.noteMovement(distanceFromStart: distanceFromStart, now: self.now())
    }

    func cancelActiveDrag() {
        let wasDragging = self.isDragging
        self.isDragging = false
        self.touchState = nil
        if let pan = self.panRecognizer, pan.isEnabled {
            pan.isEnabled = false
            pan.isEnabled = true
        }
        guard wasDragging else { return }
        self.onInterruptDrag()
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        !self.isDragging
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let webView = self.webView else { return }
        let translation = recognizer.translation(in: webView)
        let velocity = recognizer.velocity(in: webView)

        switch recognizer.state {
        case .began, .changed:
            if recognizer.numberOfTouches > 1 {
                self.cancelActiveDrag()
                self.touchState = nil
                return
            }
            if self.isDragging {
                self.onUpdateDragDown(max(0, translation.y - self.claimAnchorY))
                return
            }
            guard var state = self.touchState else { return }
            let keyboardVisible = self.isKeyboardVisible()
            let zoomOK = keyboardVisible || webView.scrollView.zoomScale <= webView.scrollView.minimumZoomScale + 0.01
            let decision = state.evaluateClaim(
                translation: translation,
                now: self.now(),
                keyboardVisible: keyboardVisible,
                nativeStillAtTop: self.isNativeScrollAtTop(webView.scrollView)
                    && zoomOK
                    && !self.isExternallyBlocked()
                    && webView.window?.rootViewController?.presentedViewController == nil
            )
            self.touchState = state
            switch decision {
            case .wait, .deny:
                break
            case .dismissKeyboard:
                let scrollView = webView.scrollView
                if scrollView.panGestureRecognizer.isEnabled {
                    scrollView.panGestureRecognizer.isEnabled = false
                    scrollView.panGestureRecognizer.isEnabled = true
                }
                self.onDismissKeyboard()
            case .startPull:
                self.isDragging = true
                self.claimAnchorY = max(0, translation.y)
                let scrollView = webView.scrollView
                // Cancel WebKit's own scroll pan so the page does not rubber-band while sliding down.
                if scrollView.panGestureRecognizer.isEnabled {
                    scrollView.panGestureRecognizer.isEnabled = false
                    scrollView.panGestureRecognizer.isEnabled = true
                }
                let topY = -scrollView.adjustedContentInset.top
                if abs(scrollView.contentOffset.y - topY) > 0.5 {
                    scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: topY), animated: false)
                }
                self.onBeginDragDown()
                self.onUpdateDragDown(0)
            }
        case .ended, .cancelled, .failed:
            let wasDragging = self.isDragging
            self.isDragging = false
            self.touchState = nil
            guard wasDragging else { return }
            let deltaY = max(0, translation.y - self.claimAnchorY)
            self.onEndDragDown(deltaY, velocity.y, recognizer.state != .ended)
        default:
            break
        }
    }
}

/// Passive touch observer that notifies `JournalPagePullBridge` on `touchesBegan` and `touchesMoved`
/// (to stop the 0.35 s long-press clock at touch slop) without ever delaying or cancelling touches.
private final class JournalPullTouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let onTouchDown: (UITouch, Int) -> Void
    private let onTouchMove: (CGFloat) -> Void
    private let onMultiTouch: () -> Void
    private weak var trackedTouch: UITouch?
    private var startLocation: CGPoint = .zero

    init(
        onTouchDown: @escaping (UITouch, Int) -> Void,
        onTouchMove: @escaping (CGFloat) -> Void,
        onMultiTouch: @escaping () -> Void
    ) {
        self.onTouchDown = onTouchDown
        self.onTouchMove = onTouchMove
        self.onMultiTouch = onMultiTouch
        super.init(target: nil, action: nil)
        self.cancelsTouchesInView = false
        self.delaysTouchesBegan = false
        self.delaysTouchesEnded = false
        self.delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let totalCount = event.allTouches?.filter {
            $0.phase != .ended && $0.phase != .cancelled
        }.count ?? touches.count
        if totalCount > 1 {
            self.trackedTouch = nil
            self.onMultiTouch()
            self.state = .failed
            return
        }
        guard let touch = touches.first, let view = self.view else {
            self.state = .failed
            return
        }
        self.trackedTouch = touch
        self.startLocation = touch.location(in: view)
        self.onTouchDown(touch, totalCount)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let tracked = self.trackedTouch, touches.contains(tracked), let view = self.view else { return }
        let current = tracked.location(in: view)
        let distance = hypot(current.x - self.startLocation.x, current.y - self.startLocation.y)
        self.onTouchMove(distance)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        self.trackedTouch = nil
        self.state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        self.trackedTouch = nil
        self.state = .failed
    }

    override func reset() {
        super.reset()
        self.trackedTouch = nil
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

private struct PhoneJournalBarOwnedByHostKey: EnvironmentKey {
    static let defaultValue = false
}

private struct DismissPhoneJournalHostKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

private struct PhoneJournalPullBridgeKey: EnvironmentKey {
    static let defaultValue: JournalPagePullBridge? = nil
}

extension EnvironmentValues {
    var phoneJournalBarOwnedByHost: Bool {
        get { self[PhoneJournalBarOwnedByHostKey.self] }
        set { self[PhoneJournalBarOwnedByHostKey.self] = newValue }
    }

    var dismissPhoneJournalHost: (@MainActor () -> Void)? {
        get { self[DismissPhoneJournalHostKey.self] }
        set { self[DismissPhoneJournalHostKey.self] = newValue }
    }

    var phoneJournalPullBridge: JournalPagePullBridge? {
        get { self[PhoneJournalPullBridgeKey.self] }
        set { self[PhoneJournalPullBridgeKey.self] = newValue }
    }
}
