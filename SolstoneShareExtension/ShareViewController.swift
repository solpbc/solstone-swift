// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SwiftUI
import UIKit

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    enum Screen: Equatable {
        case working
        case success(String)
        case failure(String)
    }

    private lazy var queue: ShareImportStore = {
        let store = ShareImportStore()
        if let container = try? AppGroupContainer.rootURL() {
            store.intake = SourceIntakeStore(containerRoot: container)
        }
        return store
    }()
    private lazy var coordinator = ShareImportCoordinator(queue: self.queue)
    private var intakeTask: Task<Void, Never>?
    private var hostingController: UIHostingController<ShareExtensionView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        self.render(.working)
        self.prepare()
    }

    private func prepare() {
        let items = (self.extensionContext?.inputItems ?? []).compactMap { ($0 as? NSExtensionItem).map(ShareExtensionItem.init) }
        guard !items.isEmpty else {
            self.complete()
            return
        }

        self.render(.working)
        self.intakeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var outcomes: [ShareExtensionItem.Outcome] = []
            for item in items {
                guard !Task.isCancelled else { return }
                outcomes += await self.coordinator.accept(item: item)
            }
            guard !Task.isCancelled else { return }
            let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
            if counts.saved > 0 { self.coordinator.saveCommitted() }
            let summary = ShareImportCopy.batchStatus(saved: counts.saved, failed: counts.failed)
            if counts.failed > 0 {
                let details = outcomes.compactMap { name, result -> String? in
                    guard case .failure(let failure) = result else { return nil }
                    let reason = counts.failed == 1 && counts.saved == 0 ? failure.message : failure.plainReason
                    return [name, reason].compactMap { $0 }.joined(separator: "\n")
                }
                self.render(.failure(([summary] + details).filter { !$0.isEmpty }.joined(separator: "\n\n")))
            } else if counts.saved > 0 {
                self.render(.success(summary))
            } else {
                self.complete()
            }
        }
    }

    private func render(_ screen: Screen) {
        let view = ShareExtensionView(
            screen: screen,
            onCancel: { [weak self] in
                self?.complete()
            },
            onAutoDismiss: { [weak self] in
                self?.complete()
            }
        )

        if let hostingController {
            hostingController.rootView = view
            return
        }

        let hostingController = UIHostingController(rootView: view)
        self.hostingController = hostingController
        self.addChild(hostingController)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(hostingController.view)
        NSLayoutConstraint.activate([
            hostingController.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            hostingController.view.topAnchor.constraint(equalTo: self.view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
        ])
        hostingController.didMove(toParent: self)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.intakeTask?.cancel()
    }

    private func complete() {
        self.intakeTask?.cancel()
        self.extensionContext?.completeRequest(returningItems: nil)
    }


}

private struct ShareExtensionView: View {
    let screen: ShareViewController.Screen
    let onCancel: @MainActor @Sendable () -> Void
    let onAutoDismiss: @MainActor @Sendable () -> Void

    var body: some View {
        VStack(spacing: 18) {
            switch self.screen {
            case .working:
                ProgressView()
                    .accessibilityLabel(SourceVocabulary.shareSendingProgress)
            case .success(let status):
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(Color.solSavedGreen)
                        .symbolEffect(.bounce)
                        .accessibilityHidden(true)
                    Text(status)
                        .font(.body)
                        .multilineTextAlignment(.center)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(status)
                .task {
                    if UIAccessibility.isVoiceOverRunning {
                        try? await Task.sleep(for: .seconds(3))
                    } else {
                        try? await Task.sleep(for: .seconds(0.9))
                    }
                    guard !Task.isCancelled else { return }
                    self.onAutoDismiss()
                }
            case .failure(let message):
                ScrollView {
                    Text(message)
                        .font(.body)
                        .multilineTextAlignment(.center)
                }
                Button(ShareImportCopy.dismiss, action: self.onCancel)
                    .buttonStyle(.bordered)
                    .accessibilityHint(AppStrings.ios_app_body())
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}
