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
