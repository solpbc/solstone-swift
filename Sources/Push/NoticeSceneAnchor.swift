// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit

struct NoticeSceneIDKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    var noticeSceneID: String {
        get { self[NoticeSceneIDKey.self] }
        set { self[NoticeSceneIDKey.self] = newValue }
    }
}

/// Reports the scene identity and whether its window is key. A tap that arrives
/// before any scene is key waits until this reports an eligible scene.
struct NoticeSceneAnchor: UIViewRepresentable {
    var active: Bool
    var onReport: @MainActor (_ id: String, _ present: Bool, _ isKey: Bool) -> Void

    func makeUIView(context: Context) -> NoticeSceneProbe {
        let view = NoticeSceneProbe()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onWindow = { [weak view] in
            guard let view else { return }
            Self.report(view, active: self.active, onReport: self.onReport)
        }
        return view
    }

    func updateUIView(_ uiView: NoticeSceneProbe, context: Context) {
        let active = self.active
        let onReport = self.onReport
        uiView.onWindow = { [weak uiView] in
            guard let uiView else { return }
            Self.report(uiView, active: active, onReport: onReport)
        }
        Self.report(uiView, active: active, onReport: onReport)
    }

    private static func report(
        _ view: NoticeSceneProbe,
        active: Bool,
        onReport: @MainActor (String, Bool, Bool) -> Void
    ) {
        if let id = view.window?.windowScene?.session.persistentIdentifier, !id.isEmpty {
            view.lastSceneID = id
            let isKey = view.window?.isKeyWindow == true && active
            onReport(id, true, isKey)
            return
        }
        let last = view.lastSceneID
        guard !last.isEmpty else { return }
        view.lastSceneID = ""
        onReport(last, false, false)
    }
}

final class NoticeSceneProbe: UIView {
    var onWindow: @MainActor () -> Void = {}
    var lastSceneID = ""

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if let oldWindow = self.window, oldWindow !== newWindow {
            NotificationCenter.default.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: oldWindow)
            NotificationCenter.default.removeObserver(self, name: UIWindow.didResignKeyNotification, object: oldWindow)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIWindow.didResignKeyNotification, object: nil)
        if let window = self.window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(self.windowKeyDidChange(_:)),
                name: UIWindow.didBecomeKeyNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(self.windowKeyDidChange(_:)),
                name: UIWindow.didResignKeyNotification,
                object: window
            )
        }
        let onWindow = self.onWindow
        Task { @MainActor in
            onWindow()
        }
    }

    @objc private func windowKeyDidChange(_ notification: Notification) {
        self.onWindow()
    }
}
