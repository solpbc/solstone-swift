// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import WidgetKit

struct ObserverStatusMediumWidget: Widget {
    static let kind = "SolstoneObserverStatusMedium"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: ObserverStatusStaticTimelineProvider()) { entry in
            ObserverStatusMediumView(entry: entry).latinDigits()
        }
        .supportedFamilies([.systemMedium])
        .configurationDisplayName(AppStrings.ios_liveactivity_body7())
        .description(AppStrings.ios_liveactivity_body())
    }
}

private struct ObserverStatusMediumView: View {
    let entry: ObserverStatusTimelineEntry

    var body: some View {
        if self.entry.isPlaceholder {
            self.placeholder
        } else {
            self.content
        }
    }

    private var presentation: ObserverStatusPresentation {
        ObserverStatusPresentations.medium(snapshot: self.entry.snapshot)
    }

    private var placeholder: some View {
        HStack(spacing: 12) {
            Image(systemName: "questionmark.circle")
                .font(.title2)
            VStack(alignment: .leading, spacing: 6) {
                Text(AppStrings.ios_app_audio())
                    .font(.headline)
                Text(AppStrings.ios_liveactivity_waitingtosync())
                    .font(.caption)
            }
            Spacer()
        }
        .redacted(reason: .placeholder)
        .padding(16)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var content: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: self.presentation.symbol)
                .font(.title2)

            VStack(alignment: .leading, spacing: 6) {
                Text(self.presentation.label)
                    .font(.headline)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)

                self.sourceStates

                if let age = self.entry.countAge(self.presentation) {
                    Text(age)
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }

            Spacer(minLength: 0)

            if let count = self.presentation.countText {
                Text(count)
                    .accessibilityLabel(self.presentation.spokenCount ?? count)
                    .font(.title.monospacedDigit().weight(.bold))
                    .invalidatableContent()
            }
        }
        .padding(16)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var sourceStates: some View {
        HStack(spacing: 6) {
            ForEach(Self.sourceKinds, id: \.self) { sourceKind in
                if let state = self.entry.snapshot?.sourceStates[sourceKind] {
                    Image(systemName: state.symbol)
                        .font(.caption)
                        .accessibilityLabel(state.label)
                }
            }
        }
    }

    private static let sourceKinds: [SourceKind] = [.observer, .location, .screencast, .watch]
}
