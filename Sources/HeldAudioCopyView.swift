// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit

struct HeldAudioCopyView: View {
    let holder: MobileSegmentTransferHolder
    let available: Bool
    @State private var preparing = false
    @State private var copy: HeldAudioCopy?
    @State private var sharing = false
    @State private var failure: String?
    @AccessibilityFocusState private var messageFocused: Bool

    var body: some View {
        Group {
            if available || preparing || copy != nil || failure != nil {
                SourceDetailBlock(title: AppStrings.ios_heldaudio_title()) {
                    controls
                }
                .controlSize(.large)
            }
        }
        .task(id: preparing) {
            if preparing { await prepare() }
        }
        .sheet(isPresented: $sharing, onDismiss: discard) {
            if let copy {
                AudioShareSheet(copy: copy) { failed in
                    if failed { failure = AppStrings.ios_heldaudio_sharefailed() }
                    sharing = false
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if preparing {
            ProgressView(AppStrings.ios_heldaudio_busy())
        } else if let copy, copy.ready < copy.total {
            let summary = AppStrings.ios_heldaudio_partial(String(copy.ready), String(copy.total))
            Text(summary)
                .accessibilityIdentifier("audio.copy.partial")
                .accessibilityFocused($messageFocused)
                .onAppear { messageFocused = true }
            Button(AppStrings.ios_observer_share()) { sharing = true }
                .buttonStyle(BrandQuietButtonStyle())
                .accessibilityValue(summary)
                .accessibilityIdentifier("audio.copy.share")
            Button(AppStrings.ios_app_importcancelaction(), role: .cancel, action: discard)
                .buttonStyle(BrandQuietButtonStyle())
                .accessibilityIdentifier("audio.copy.cancel")
        } else if available {
            Text(AppStrings.ios_heldaudio_about())
                .font(.subheadline)
                .foregroundStyle(Color.inkSoft)
            Button(AppStrings.ios_heldaudio_save()) {
                failure = nil
                preparing = true
            }
            .buttonStyle(BrandQuietButtonStyle())
            .disabled(copy != nil)
            .accessibilityIdentifier("audio.copy.save")
        }
        if let failure {
            Text(failure)
                .accessibilityIdentifier("audio.copy.failure")
                .accessibilityFocused($messageFocused)
                .onAppear { messageFocused = true }
        }
    }

    private func discard() {
        copy?.remove()
        copy = nil
    }

    private func prepare() async {
        defer { preparing = false }
        let engine = holder.transferEngine
        let items = await engine.heldPhoneAudio()
        guard !items.isEmpty else {
            failure = AppStrings.ios_heldaudio_none()
            return
        }
        do {
            let result = try await HeldAudioCopy.prepare(engine: engine, items: items)
            guard !Task.isCancelled else { result.remove(); return }
            copy = result
            sharing = result.ready == result.total
        } catch {
            guard !Task.isCancelled else { return }
            let message: String
            if case AppleJournalZipWriter.WriterError.archiveTooLarge = error {
                message = AppStrings.ios_heldaudio_limit()
            } else {
                message = HeldAudioCopy.outOfSpace(error) ? AppStrings.ios_heldaudio_space() : AppStrings.ios_heldaudio_failed()
            }
            failure = AppStrings.ios_heldaudio_partial("0", String(items.count)) + "\n" + message
        }
    }
}

private struct AudioShareSheet: UIViewControllerRepresentable {
    let copy: HeldAudioCopy
    let finish: @MainActor (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [copy.archive], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, error in
            let failed = error != nil
            Task { @MainActor in finish(failed) }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
