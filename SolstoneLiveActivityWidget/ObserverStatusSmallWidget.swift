// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import WidgetKit

struct ObserverStatusSmallWidget: Widget {
    static let kind = "SolstoneObserverStatusSmall"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: Self.kind,
            intent: ObserverWidgetConfigurationIntent.self,
            provider: ObserverStatusSmallTimelineProvider()
        ) { entry in
            ObserverStatusSmallView(entry: entry).latinDigits()
        }
        .supportedFamilies([.systemSmall])
        .configurationDisplayName(AppStrings.ios_liveactivity_body4())
        .description(AppStrings.ios_liveactivity_body5())
    }
}

private struct ObserverStatusSmallView: View {
    let entry: ObserverStatusTimelineEntry

    var body: some View {
        if self.entry.isPlaceholder {
            self.placeholder
        } else {
            self.content
        }
    }

    private var presentation: ObserverStatusPresentation {
        ObserverStatusPresentations.small(snapshot: self.entry.snapshot, sourceKind: self.entry.sourceKind)
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "questionmark.circle")
                .font(.title2)
            Text(AppStrings.ios_app_audio())
                .font(.headline)
            Text(AppStrings.ios_liveactivity_waitingtosync())
                .font(.caption)
        }
        .redacted(reason: .placeholder)
        .padding(16)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: self.presentation.symbol)
                    .font(.title2)
                if let sourceName = self.sourceName {
                    Text(sourceName)
                        .font(.headline)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            Text(self.presentation.label)
                .font(.caption.weight(.semibold))
                .lineLimit(self.presentation.count == nil ? 2 : 1)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)

            if let count = self.presentation.countText {
                Text(count)
                    .accessibilityLabel(self.presentation.spokenCount ?? count)
                    .font(.title.monospacedDigit().weight(.bold))
                    .invalidatableContent()
            }
            if let age = self.entry.countAge(self.presentation) {
                Text(age)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .padding(16)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var sourceName: String? {
        switch self.entry.sourceKind {
        case .observer:
            // ⛔ Not "observer". That is the internal name for this source; the owner-facing
            // one has been `audio` since 2026-07-03, and this widget renders on a home screen.
            // ⚠ Not `onThisPhoneSourceName(for:)` — its parameter type is not in this target's
            // sources, so the member does not resolve here even though its file is.
            SourceVocabulary.onThisPhoneObserverAudioSourceLabel
        case .location:
            AppStrings.ios_location_sourcedisplayname()
        case .screencast:
            SourceVocabulary.screencastDisplayName
        case .watch, .calendar, .safari, .obsidian, .screenshots, .photos, .folders, nil:
            nil
        }
    }
}
