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
/// Reporting from `updateUIView` is always dispatched asynchronously so SwiftUI
/// state is never mutated synchronously during a view update pass.
struct NoticeSceneAnchor: UIViewRepresentable {
    var active: Bool
    var onReport: @MainActor (_ id: String, _ present: Bool, _ isKey: Bool) -> Void

    func makeUIView(context: Context) -> NoticeSceneProbe {
        let view = NoticeSceneProbe()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        let active = self.active
        let onReport = self.onReport
        view.onWindow = { [weak view] in
            guard let view else { return }
            Self.report(view, active: active, onReport: onReport)
        }
        return view
    }

    func updateUIView(_ uiView: NoticeSceneProbe, context: Context) {
        Self.applyUpdate(to: uiView, active: self.active, onReport: self.onReport)
    }

    static func applyUpdate(
        to uiView: NoticeSceneProbe,
        active: Bool,
        onReport: @escaping @MainActor (_ id: String, _ present: Bool, _ isKey: Bool) -> Void
    ) {
        uiView.onWindow = { [weak uiView] in
            guard let uiView else { return }
            Self.report(uiView, active: active, onReport: onReport)
        }
        uiView.scheduleReport()
    }

    static func report(
        _ view: NoticeSceneProbe,
        active: Bool,
        onReport: @MainActor (String, Bool, Bool) -> Void
    ) {
        let (sceneID, isKeyWindow): (String?, Bool) = view.windowStateOverride?()
            ?? (view.window?.windowScene?.session.persistentIdentifier, view.window?.isKeyWindow == true)
        let next: NoticeSceneProbe.Report
        if let id = sceneID, !id.isEmpty {
            view.lastSceneID = id
            let isKey = isKeyWindow && active
            next = NoticeSceneProbe.Report(id: id, present: true, active: active, isKey: isKey)
        } else {
            let last = view.lastSceneID
            guard !last.isEmpty else { return }
            view.lastSceneID = ""
            next = NoticeSceneProbe.Report(id: last, present: false, active: false, isKey: false)
        }
        guard view.lastReported != next else { return }
        view.lastReported = next
        onReport(next.id, next.present, next.isKey)
    }
}

final class NoticeSceneProbe: UIView {
    struct Report: Equatable {
        var id: String
        var present: Bool
        var active: Bool
        var isKey: Bool
    }

    var onWindow: @MainActor () -> Void = {}
    var windowStateOverride: (@MainActor () -> (sceneID: String?, isKeyWindow: Bool))?
    var lastSceneID = ""
    var lastReported: Report?
    private var reportTask: Task<Void, Never>?

    func scheduleReport() {
        self.reportTask?.cancel()
        self.reportTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.onWindow()
        }
    }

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
        self.scheduleReport()
    }

    @objc private func windowKeyDidChange(_ notification: Notification) {
        self.onWindow()
    }
}
