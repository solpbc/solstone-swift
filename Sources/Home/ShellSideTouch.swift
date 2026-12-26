// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Tells which of the window's two sides the owner uses, by touch or by an assistive
/// technology's focus. It only watches: every touch goes on to what it was meant for.
struct SideTouchReader: UIViewRepresentable {
    /// Where Home ends, from this view's leading edge.
    let boundary: CGFloat
    let onTouch: (ShellSide) -> Void

    func makeUIView(context _: Context) -> SideTouchView {
        let view = SideTouchView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: SideTouchView, context _: Context) {
        view.boundary = self.boundary
        view.onTouch = self.onTouch
    }

    static func dismantleUIView(_ view: SideTouchView, coordinator _: ()) {
        view.stop()
    }
}

final class SideTouchView: UIView {
    var boundary: CGFloat = 0
    var onTouch: ((ShellSide) -> Void)?
    private var recognizer: TouchDownWatcher?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        self.stop()
        // On the root view and not the window, so a touch in a sheet over it isn't counted.
        guard let root = self.window?.rootViewController?.view else { return }
        let recognizer = TouchDownWatcher { [weak self] touch in
            guard let self else { return }
            self.report(x: touch.location(in: self).x)
        }
        root.addGestureRecognizer(recognizer)
        self.recognizer = recognizer
        NotificationCenter.default.addObserver(
            self, selector: #selector(self.focusMoved(_:)),
            name: UIAccessibility.elementFocusedNotification, object: nil
        )
    }

    func stop() {
        if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
        self.recognizer = nil
        NotificationCenter.default.removeObserver(self, name: UIAccessibility.elementFocusedNotification, object: nil)
    }

    @objc private func focusMoved(_ notification: Notification) {
        guard let element = notification.userInfo?[UIAccessibility.focusedElementUserInfoKey] as? NSObject,
              self.window?.rootViewController?.presentedViewController == nil
        else { return }
        let here = UIAccessibility.convertToScreenCoordinates(self.bounds, in: self)
        let focused = element.accessibilityFrame
        guard !focused.isEmpty, here.contains(CGPoint(x: focused.midX, y: focused.midY)) else { return }
        self.report(x: focused.midX - here.minX)
    }

    private func report(x: CGFloat) {
        self.onTouch?(x < self.boundary ? .home : .right)
    }
}

/// Tells when the owner is in this window: by touch, by an assistive technology's focus, or because
/// the keyboard is on it. Two windows side by side are both active, so their scenes don't say it.
struct WindowUseReader: UIViewRepresentable {
    let onUse: () -> Void

    func makeUIView(context _: Context) -> WindowUseView {
        let view = WindowUseView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ view: WindowUseView, context _: Context) { view.onUse = self.onUse }

    static func dismantleUIView(_ view: WindowUseView, coordinator _: ()) { view.stop() }
}

final class WindowUseView: UIView {
    var onUse: (() -> Void)?
    private var recognizer: TouchDownWatcher?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        self.stop()
        guard let window = self.window, UIApplication.shared.supportsMultipleScenes else { return }
        let recognizer = TouchDownWatcher { [weak self] _ in self?.onUse?() }
        window.addGestureRecognizer(recognizer)
        self.recognizer = recognizer
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(self.becameKey), name: UIWindow.didBecomeKeyNotification, object: window)
        center.addObserver(
            self, selector: #selector(self.focusMoved(_:)), name: UIAccessibility.elementFocusedNotification, object: nil
        )
    }

    func stop() {
        if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
        self.recognizer = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func becameKey() { self.onUse?() }

    @objc private func focusMoved(_ notification: Notification) {
        guard let window = self.window,
              let focused = notification.userInfo?[UIAccessibility.focusedElementUserInfoKey] as? NSObject
        else { return }
        var element: NSObject? = focused
        while let next = element, !(next is UIView) {
            element = (next as? UIAccessibilityElement)?.accessibilityContainer as? NSObject
        }
        if let view = element as? UIView {
            if view.window === window { self.onUse?() }
            return
        }
        // Not every element says what holds it, but each says where it is.
        guard window.windowScene?.activationState == .foregroundActive else { return }
        let frame = focused.accessibilityFrame
        let here = UIAccessibility.convertToScreenCoordinates(window.bounds, in: window)
        if !frame.isEmpty, here.contains(CGPoint(x: frame.midX, y: frame.midY)) { self.onUse?() }
    }
}

/// Notes every touch that starts in a view without taking part in it: it never recognizes, so what
/// the touch was meant for is untouched.
final class TouchDownWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let onTouch: (UITouch) -> Void

    init(onTouch: @escaping (UITouch) -> Void) {
        self.onTouch = onTouch
        super.init(target: nil, action: nil)
        self.cancelsTouchesInView = false
        self.delaysTouchesBegan = false
        self.delaysTouchesEnded = false
        self.delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with _: UIEvent) {
        touches.first.map(self.onTouch)
        self.state = .failed
    }

    func gestureRecognizer(
        _: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer
    ) -> Bool { true }
}

/// Where an assistive technology's focus was before something opened on top of the journal.
@MainActor
final class ShellReturnFocus {
    private weak var element: NSObject?
    private var origin: ShellNavModel.FocusOrigin?

    func remember(in nav: ShellNavModel) {
        self.element = UIAccessibility.focusedElement(using: nil) as? NSObject
        self.origin = nav.focusOrigin
    }

    func restore(in nav: ShellNavModel) {
        guard let element = self.element else { return }
        self.element = nil
        guard self.origin == nav.focusOrigin else { return }
        UIAccessibility.post(notification: .layoutChanged, argument: element)
    }
}
