// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import ReplayKit
import SwiftUI
import UIKit

struct ScreencastPickerView: UIViewRepresentable {
    nonisolated static let preferredExtension = "app.solstone.swift.broadcast"

    let onWillOpen: @MainActor @Sendable () -> Void

    /// Home and Screen detail each need the picker only for the duration of a tap.
    static func open(
        makePicker: () -> RPSystemBroadcastPickerView = { RPSystemBroadcastPickerView(frame: .zero) },
        onWillOpen: () -> Void
    ) -> Bool {
        let picker = makePicker()
        picker.preferredExtension = preferredExtension
        guard let button = broadcastButton(in: picker) else { return false }
        onWillOpen()
        button.sendActions(for: .touchUpInside)
        return true
    }

    private static func broadcastButton(in view: UIView) -> UIButton? {
        for subview in view.subviews {
            if let button = subview as? UIButton { return button }
            if let button = broadcastButton(in: subview) { return button }
        }
        return nil
    }

    // The first-use sheet exposes the native picker for a direct tap.
    func makeCoordinator() -> Coordinator {
        Coordinator(onWillOpen: self.onWillOpen)
    }

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: .zero)
        picker.preferredExtension = Self.preferredExtension
        context.coordinator.attach(to: picker)
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        if uiView.preferredExtension != Self.preferredExtension {
            uiView.preferredExtension = Self.preferredExtension
        }
        context.coordinator.attach(to: uiView)
    }

    @MainActor
    final class Coordinator: NSObject {
        private let onWillOpen: @MainActor @Sendable () -> Void
        private weak var attachedButton: UIButton?

        init(onWillOpen: @escaping @MainActor @Sendable () -> Void) {
            self.onWillOpen = onWillOpen
        }

        func attach(to picker: RPSystemBroadcastPickerView) {
            guard let button = ScreencastPickerView.broadcastButton(in: picker) else { return }
            button.frame = picker.bounds
            button.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            guard button !== self.attachedButton else { return }
            self.attachedButton?.removeTarget(self, action: #selector(self.handleTap), for: .touchUpInside)
            button.addTarget(self, action: #selector(self.handleTap), for: .touchUpInside)
            self.attachedButton = button
        }

        @objc private func handleTap() {
            self.onWillOpen()
        }
    }
}

enum ScreencastCaptureSignalSource: String, Sendable {
    case trait
    case screenNotification
}

/// Observes `UITraitSceneCaptureState` transitions on its enclosing scene and display-level
/// `UIScreen.capturedDidChangeNotification` edges (which also fire while backgrounded), without
/// firing on initial mount.
struct ScreencastCaptureStateObserver: UIViewRepresentable {
    let onChange: @MainActor (ScreencastCaptureSignalSource) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: self.onChange)
    }

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.onChange = { [weak coordinator = context.coordinator] source in
            coordinator?.onChange(source)
        }
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        context.coordinator.onChange = self.onChange
    }

    @MainActor
    final class Coordinator {
        var onChange: @MainActor (ScreencastCaptureSignalSource) -> Void

        init(onChange: @escaping @MainActor (ScreencastCaptureSignalSource) -> Void) {
            self.onChange = onChange
        }
    }

    @MainActor
    final class ObserverView: UIView {
        var onChange: (@MainActor (ScreencastCaptureSignalSource) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            self.registerForTraitChanges([UITraitSceneCaptureState.self]) { (view: Self, previous: UITraitCollection) in
                guard previous.sceneCaptureState != .unspecified,
                      view.traitCollection.sceneCaptureState != .unspecified,
                      previous.sceneCaptureState != view.traitCollection.sceneCaptureState
                else { return }
                view.onChange?(.trait)
            }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(self.handleScreenCapturedChanged),
                name: UIScreen.capturedDidChangeNotification,
                object: nil
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc private func handleScreenCapturedChanged() {
            self.onChange?(.screenNotification)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }
}
