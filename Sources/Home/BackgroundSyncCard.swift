// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

/// Unified background-sync continuation card mounted across `StatusPane`, `OnThisPhoneView`,
/// and (when imports are involved) `ImportView`.
struct BackgroundSyncCard: View {
    let state: FinishSyncingCoordinator.CardState
    let accessibilityPrefix: String
    let onStart: () -> Void
    let onDismiss: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isHighlighted: Bool {
        self.state == .idle || self.state == .inProgress
    }

    var body: some View {
        if self.state != .hidden {
            VStack(alignment: .leading, spacing: 12) {
                switch self.state {
                case .hidden:
                    EmptyView()

                case .idle:
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "arrow.up.circle")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(Color.solOrangeAdaptive)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(SourceVocabulary.finishSyncingCardHeadline)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(SourceVocabulary.finishSyncingCardBody)
                                .font(.subheadline)
                                .foregroundStyle(Color.inkSoft)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }

                    Button {
                        self.onStart()
                    } label: {
                        Text(SourceVocabulary.finishSyncingButton)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(BrandProminentButtonStyle())
                    .accessibilityIdentifier("\(self.accessibilityPrefix).start")

                case .inProgress:
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(Color.solOrangeAdaptive)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(SourceVocabulary.finishSyncingInProgressHeadline)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(SourceVocabulary.finishSyncingInProgress)
                                .font(.subheadline)
                                .foregroundStyle(Color.inkSoft)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("\(self.accessibilityPrefix).inProgress")

                case .completed:
                    self.outcomeRow(
                        icon: "checkmark.circle.fill",
                        iconColor: Color.solSavedGreen,
                        headline: SourceVocabulary.finishSyncingCompletedHeadline,
                        bodyText: SourceVocabulary.finishSyncingCompleted
                    )
                    .accessibilityIdentifier("\(self.accessibilityPrefix).completed")

                case .paused:
                    self.outcomeRow(
                        icon: "pause.circle",
                        iconColor: .secondary,
                        headline: SourceVocabulary.finishSyncingPausedHeadline,
                        bodyText: SourceVocabulary.finishSyncingInterruptedFallback
                    )
                    .accessibilityIdentifier("\(self.accessibilityPrefix).paused")

                case .unavailable(let reason):
                    self.outcomeRow(
                        icon: "info.circle",
                        iconColor: .secondary,
                        headline: reason,
                        bodyText: SourceVocabulary.finishSyncingUnavailableBody
                    )
                    .accessibilityIdentifier("\(self.accessibilityPrefix).unavailable")
                }
            }
            .padding(ShellMetrics.surfacePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.deckSurface, in: ShellMetrics.cardShape)
            .overlay {
                ShellMetrics.cardShape.stroke(
                    self.isHighlighted ? Color.solOrange.opacity(0.45) : Color.deckHairline,
                    lineWidth: self.isHighlighted ? 1 : 0.5
                )
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(self.accessibilityPrefix)
            .animation(self.reduceMotion ? nil : .easeInOut(duration: 0.2), value: self.state)
            .onChange(of: self.state) { _, _ in
                AccessibilityNotification.LayoutChanged().post()
            }
        }
    }

    @ViewBuilder
    private func outcomeRow(
        icon: String,
        iconColor: Color,
        headline: String,
        bodyText: String
    ) -> some View {
        if self.dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: icon)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(iconColor)
                        .accessibilityHidden(true)
                    Spacer(minLength: 8)
                    self.dismissButton
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(headline)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(bodyText)
                        .font(.subheadline)
                        .foregroundStyle(Color.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(iconColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(headline)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(bodyText)
                        .font(.subheadline)
                        .foregroundStyle(Color.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                self.dismissButton
            }
        }
    }

    private var dismissButton: some View {
        Button {
            self.onDismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.footnote.weight(.bold))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(BrandQuietButtonStyle())
        .accessibilityLabel(AppStrings.ios_app_dismiss())
        .accessibilityIdentifier("\(self.accessibilityPrefix).dismiss")
    }
}
