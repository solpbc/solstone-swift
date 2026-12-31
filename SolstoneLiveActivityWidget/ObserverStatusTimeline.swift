// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import Foundation
import WidgetKit

nonisolated struct ObserverStatusTimelineEntry: TimelineEntry, Sendable {
    let date: Date
    let snapshot: AppGroupMirror.Snapshot?
    let sourceKind: SourceKind?
    let isPlaceholder: Bool

    func countAge(_ presentation: ObserverStatusPresentation) -> String? {
        guard let counted = snapshot?.countedAt else { return nil }
        switch presentation {
        case .caughtUp, .waitingToSync: break
        default: guard presentation.count != nil else { return nil }
        }
        let when = Calendar.current.isDate(counted, inSameDayAs: date)
            ? counted.formatted(date: .omitted, time: .shortened)
            : counted.formatted(.dateTime.month(.abbreviated).day())
        return AppStrings.ios_widget_countasof(when)
    }

    var timeline: Timeline<Self> {
        let refresh = date.addingTimeInterval(30 * 60)
        guard let snapshot, let counted = snapshot.countedAt,
              let midnight = Calendar.current.dateInterval(of: .day, for: date)?.end,
              midnight <= refresh, Calendar.current.isDate(counted, inSameDayAs: date)
        else { return Timeline(entries: [self], policy: .after(refresh)) }

        // Never predict a source's state across midnight. A new read can
        // see a recording heartbeat without showing an expired indicator.
        let live = snapshot.session != .notLive || snapshot.sourceStates.values.contains(.active)
        if live { return Timeline(entries: [self], policy: .after(midnight)) }
        let tomorrow = Self(date: midnight, snapshot: snapshot, sourceKind: sourceKind, isPlaceholder: false)
        return Timeline(entries: [self, tomorrow], policy: .after(refresh))
    }
}

nonisolated struct ObserverStatusSmallTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in _: Context) -> ObserverStatusTimelineEntry {
        ObserverStatusTimelineEntry(
            date: Date(),
            snapshot: nil,
            sourceKind: .observer,
            isPlaceholder: true
        )
    }

    func snapshot(
        for configuration: ObserverWidgetConfigurationIntent,
        in _: Context
    ) async -> ObserverStatusTimelineEntry {
        await ObserverStatusTimelineEntry.current(sourceKind: configuration.source.sourceKind)
    }

    func timeline(
        for configuration: ObserverWidgetConfigurationIntent,
        in _: Context
    ) async -> Timeline<ObserverStatusTimelineEntry> {
        let entry = await ObserverStatusTimelineEntry.current(sourceKind: configuration.source.sourceKind)
        return entry.timeline
    }
}

nonisolated struct ObserverStatusStaticTimelineProvider: TimelineProvider {
    func placeholder(in _: Context) -> ObserverStatusTimelineEntry {
        ObserverStatusTimelineEntry(
            date: Date(),
            snapshot: nil,
            sourceKind: nil,
            isPlaceholder: true
        )
    }

    func getSnapshot(
        in _: Context,
        completion: @escaping @Sendable (ObserverStatusTimelineEntry) -> Void
    ) {
        Task {
            completion(await ObserverStatusTimelineEntry.current(sourceKind: nil))
        }
    }

    func getTimeline(
        in _: Context,
        completion: @escaping @Sendable (Timeline<ObserverStatusTimelineEntry>) -> Void
    ) {
        Task {
            let entry = await ObserverStatusTimelineEntry.current(sourceKind: nil)
            completion(entry.timeline)
        }
    }
}

private extension ObserverStatusTimelineEntry {
    static func current(sourceKind: SourceKind?) async -> Self {
        let snapshot = await MainActor.run { AppGroupMirror().widgetSnapshot() }
        return Self(date: Date(), snapshot: snapshot, sourceKind: sourceKind, isPlaceholder: false)
    }
}

