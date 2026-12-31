// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import WidgetKit

struct ObserverStatusAccessoryCircularWidget: Widget {
    static let kind = "SolstoneObserverStatusAccessoryCircular"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: ObserverStatusStaticTimelineProvider()) { entry in
            ObserverStatusAccessoryCircularView(entry: entry).latinDigits()
        }
        .supportedFamilies([.accessoryCircular])
        .configurationDisplayName(AppStrings.ios_app_status())
        .description(AppStrings.ios_liveactivity_body3())
    }
}

private struct ObserverStatusAccessoryCircularView: View {
    let entry: ObserverStatusTimelineEntry

    var body: some View {
        if self.entry.isPlaceholder {
            Image(systemName: "questionmark.circle")
                .redacted(reason: .placeholder)
        } else {
            self.content
        }
    }

    private var presentation: ObserverStatusPresentation {
        ObserverStatusPresentations.circular(snapshot: self.entry.snapshot)
    }

    private var content: some View {
        VStack(spacing: 1) {
            Image(systemName: self.presentation.symbol)
                .font(.caption)

            if let count = self.presentation.countText {
                Text(count)
                    .accessibilityLabel(self.presentation.spokenCount ?? count)
                    .font(.headline.monospacedDigit())
                    .invalidatableContent()
                Text(self.entry.date, style: .relative)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } else {
                Text(self.presentation.label)
                    .font(.caption2)
                    .lineLimit(3)
                    .minimumScaleFactor(0.7)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 7)
        .accessibilityLabel(self.presentation.spokenCount.map {
            AppStrings.joinedComma([self.presentation.label, $0])
        } ?? self.presentation.label)
    }
}
