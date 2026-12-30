// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

struct SourceRowView: View {
    let source: Source
    var otherDeviceCount = 0
    var isJournalPairedOverride: Bool? = nil
    let onTap: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption) private var quietDotSize: CGFloat = 10

    nonisolated static func isJournalGated(_ kind: SourceKind) -> Bool {
        switch kind {
        case .screenshots, .photos, .calendar, .safari, .folders:
            true
        case .observer, .location, .screencast, .watch, .obsidian:
            false
        }
    }

    nonisolated static func showsNeedsJournalCue(
        for source: Source,
        isJournalPaired: Bool? = nil
    ) -> Bool {
        let paired = isJournalPaired ?? source.isJournalPaired
        guard !paired, Self.isJournalGated(source.kind) else { return false }
        return source.state == .readyToSetUp || source.state == .off
    }

    private var showsNeedsJournal: Bool {
        Self.showsNeedsJournalCue(for: self.source, isJournalPaired: self.isJournalPairedOverride)
    }

    private var isAttentionCard: Bool {
        self.source.state == .needsAttention && self.otherDeviceCount == 0 && !self.showsNeedsJournal
    }

    var body: some View {
        let needsJournal = self.showsNeedsJournal
        let isAttention = self.isAttentionCard
        Button(action: self.onTap) {
            // Top-aligned, not centred: a row whose sub-line runs to three lines left
            // the glyph floating in the middle of the card, unattached to the name it
            // belongs to.
            HStack(alignment: .top, spacing: 14) {
                // The source's own glyph, not the state's. Every row was rendering
                // `state.symbol`, so five different sources showed the same power
                // icon and the list read as one repeated thing.
                Image(systemName: self.source.kind.glyph)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle((otherDeviceCount > 0 || needsJournal) ? Color.secondary : self.indicatorColor)
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 28, height: 24, alignment: .center)

                VStack(alignment: .leading, spacing: 5) {
                    ShellTitle(self.source.displayName)
                        .foregroundStyle(.primary)

                    VStack(alignment: .leading, spacing: 3) {
                        if otherDeviceCount > 0 {
                            SharedSourceHeading(count: otherDeviceCount)
                        } else if needsJournal {
                            HStack(spacing: 6) {
                                Circle()
                                    .strokeBorder(.secondary, lineWidth: 1.5)
                                    .frame(width: self.quietDotSize, height: self.quietDotSize)
                                    .accessibilityHidden(true)
                                Text(AppStrings.ios_addmore_needsjournal())
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            HStack(spacing: 6) {
                                HomeSourceStateDot(state: self.source.state)
                                Text(self.source.state.label)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(self.stateLabelColor)
                            }
                            if let rowSubtext = self.source.rowSubtext {
                                Text(rowSubtext)
                                    .font(.subheadline)
                                    .foregroundStyle(isAttention ? AnyShapeStyle(Color.inkSoft) : AnyShapeStyle(.secondary))
                            }
                        }
                    }
                }

                Spacer(minLength: 12)

                if !needsJournal {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .frame(height: 24)
                }
            }
            .padding(ShellMetrics.surfacePadding)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(ShellMetrics.cardShape)
            .background(isAttention ? Color.attentionSurface : Color.deckSurface, in: ShellMetrics.cardShape)
            .overlay {
                ShellMetrics.cardShape.stroke(
                    isAttention ? Color.attentionBorder : Color.deckHairline,
                    lineWidth: isAttention ? 1.25 : 0.5
                )
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppStrings.ios_frame_sourcerowview_n63(
            "\(self.source.displayName)",
            "\(otherDeviceCount > 0 ? SharedSourceCopy.heading(otherDeviceCount) : (needsJournal ? AppStrings.ios_addmore_needsjournal() : self.source.voiceOverText))"
        ))
        .accessibilityIdentifier("source.row.\(self.source.id)")
        .accessibilityAction {
            self.onTap()
        }
    }
}

private extension SourceRowView {
    var indicatorColor: Color {
        switch self.source.state {
        case .needsAttention:
            .attentionInk
        case .active, .enrolling, .readyToSetUp:
            .solOrange
        case .off, .paused, .checking:
            .secondary
        }
    }

    var stateLabelColor: Color {
        switch self.source.state {
        case .readyToSetUp:
            self.colorScheme == .dark ? .primary : .textOrangeAA
        case .needsAttention:
            .attentionInk
        case .off, .enrolling, .checking, .active, .paused:
            .primary
        }
    }
}
