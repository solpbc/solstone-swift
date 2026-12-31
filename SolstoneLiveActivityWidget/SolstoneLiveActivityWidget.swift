// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct SolstoneLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        SolstoneLiveActivityWidget()
        ObserverCaptureControlWidget()
        OpenJournalControlWidget()
        ObserverStatusSmallWidget()
        ObserverStatusMediumWidget()
        ObserverStatusAccessoryCircularWidget()
    }
}

struct SolstoneLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ObserverActivityAttributes.self) { context in
            SolstoneLiveActivityContentView(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: Self.presentation(of: context).glyph)
                        .foregroundStyle(Color.solOrange)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(Self.presentation(of: context).label(mode: context.state.mode))
                        .font(.custom("Comfortaa-Bold", size: 16, relativeTo: .subheadline))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if Self.presentation(of: context) == .live {
                        Button(intent: ObserverCaptureIntent(value: false)) {
                            Label(Self.stopButtonTitle, systemImage: "stop.fill")
                                .labelStyle(.iconOnly)
                                .foregroundStyle(.white)
                                .padding(8)
                                .background(Color.solOrange, in: Circle())
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 2) {
                        Self.timerLabel(for: context)
                            .font(.subheadline.monospacedDigit())
                        if Self.presentation(of: context) == .live, let backlog = Self.backlogLabel() {
                            Text(backlog.visual).accessibilityLabel(backlog.spoken)
                                .font(.caption)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            } compactLeading: {
                Image(systemName: Self.presentation(of: context).glyph)
                    .foregroundStyle(Color.solOrange)
            } compactTrailing: {
                Self.timerLabel(for: context)
                    .font(.caption2.monospacedDigit())
            } minimal: {
                Image(systemName: Self.presentation(of: context).glyph)
                    .foregroundStyle(Color.solOrange)
            }
        }
        // 🔒 Gives the paired Apple Watch a layout of our own.
        //
        // An iPhone Live Activity ALREADY appears in the watch's Smart Stack automatically, since
        // watchOS 11 — and there is no way to opt out. Without this, the system composites the
        // card from the Dynamic Island's compact leading and trailing views, which for us is a
        // bare `waveform` glyph next to an unlabelled timer. So the owner has always been seeing
        // a watch card we never designed. `.small` is the watchOS family; `.medium` is iOS/macOS.
        .supplementalActivityFamilies([.small])
    }

    fileprivate static let stopButtonTitle = AppStrings.ios_liveactivity_stopbuttontitle()
    fileprivate static let unavailableLabel = AppStrings.ios_liveactivity_unavailablelabel()

    fileprivate static func presentation(
        of context: ActivityViewContext<ObserverActivityAttributes>
    ) -> ObserverActivityPresentation {
        ObserverActivityPresentation(state: context.state, isStale: context.isStale)
    }

    /// The running timer, and **nothing at all** once the session is over.
    ///
    /// ⚠ The ended message belongs to `ObserverActivityPresentation` alone. The Lock Screen
    /// layout stacks the two, so rendering it here as well printed "audio ended" twice.
    @ViewBuilder
    fileprivate static func timerLabel(
        for context: ActivityViewContext<ObserverActivityAttributes>
    ) -> some View {
        if Self.presentation(of: context) == .live {
            Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                .latinDigits()
        }
    }

    fileprivate static func backlogLabel() -> (visual: String, spoken: String)? {
        guard let snapshot = AppGroupMirror().widgetSnapshot(), snapshot.backlogKnown || snapshot.backlogMinimum else {
            return (Self.unavailableLabel, Self.unavailableLabel)
        }
        let count = snapshot.backlogCount
        if snapshot.backlogKnown {
            guard count > 0 else { return nil }
            let words = AppStrings.ios_home_waitingtosynccount(count)
            return (words, words)
        }
        guard count > 0 else { return (Self.unavailableLabel, Self.unavailableLabel) }
        return (AppStrings.ios_folders_waitingcount(max(2, count), "\(count)+"),
                AppStrings.ios_home_waitingtosyncatleast(count))
    }
}

/// The Live Activity's presented content, branched by the surface it is rendering on.
///
/// ⚠ **`@Environment(\.activityFamily)` is read HERE, inside the rendered view — not on the
/// `Widget` struct.** Hoisting it up to the widget makes it evaluate `.medium` unconditionally,
/// which silently disables the watch layout while looking correct.
struct SolstoneLiveActivityContentView: View {
    @Environment(\.activityFamily) private var activityFamily

    let context: ActivityViewContext<ObserverActivityAttributes>

    var body: some View {
        switch self.activityFamily {
        case .small:
            self.watchLayout
        case .medium:
            self.lockScreenLayout
        @unknown default:
            self.lockScreenLayout
        }
    }
}

private extension ObserverActivityPresentation {
    /// 🔒 **One glyph for capture, whatever the mode.** The subtitle collapses to one neutral word so
    /// that the Lock Screen never advertises *what kind* of session is on
    /// (`ObserverLiveActivitySubtitleTests`), and a glyph per mode would leak what the words withhold.
    ///
    /// `waveform` is the app's own glyph for this source (`SourceKind.glyph`). ⛔ The ended one is not
    /// an error symbol: ending is a normal outcome and usually one the owner asked for.
    var glyph: String {
        switch self {
        case .live: "waveform"
        case .closedWhileOn: "arrow.up.forward.app"
        case .ended: "waveform.slash"
        }
    }

    func label(mode: String) -> String {
        switch self {
        case .live: observerModeLabel(for: mode)
        case .closedWhileOn: AppStrings.ios_liveactivity_closedlabel()
        case .ended: AppStrings.ios_liveactivity_stalelabel()
        }
    }

    /// A tap on the watch doesn't open the app that knows, so the closed card names the iPhone there.
    func watchLabel(mode: String) -> String {
        self == .closedWhileOn ? AppStrings.ios_liveactivity_closedlabel_watch() : self.label(mode: mode)
    }
}

private extension SolstoneLiveActivityContentView {
    var presentation: ObserverActivityPresentation {
        SolstoneLiveActivityWidget.presentation(of: self.context)
    }

    /// iPhone Lock Screen and macOS. Unchanged from what shipped before the watch branch existed.
    var lockScreenLayout: some View {
        HStack(spacing: 12) {
            Image(systemName: self.presentation.glyph)
                .font(.title2)
                .foregroundStyle(Color.solOrange)
            VStack(alignment: .leading, spacing: 4) {
                Text(AppStrings.ios_push_test_title())
                    .font(.custom("Comfortaa-Bold", size: 18, relativeTo: .headline))
                Text(self.presentation.label(mode: self.context.state.mode))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                SolstoneLiveActivityWidget.timerLabel(for: self.context)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                if self.presentation == .live, let backlog = SolstoneLiveActivityWidget.backlogLabel() {
                    Text(backlog.visual).accessibilityLabel(backlog.spoken)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if self.presentation == .live {
                Button(intent: ObserverCaptureIntent(value: false)) {
                    Label(SolstoneLiveActivityWidget.stopButtonTitle, systemImage: "stop.fill")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(Color.solOrange, in: Circle())
                }
            }
        }
        .padding()
    }

    /// Apple Watch, in the Smart Stack.
    ///
    /// ⛔ **No wordmark and no backlog line.** The Smart Stack already attributes the card to the
    /// app, so repeating "solstone" inside it spends the only two lines this card has on
    /// something the owner can already see. The backlog count is a Lock-Screen-sized detail; at
    /// this width it truncates into nonsense.
    ///
    /// ⛔ **And no stop control yet.** The Lock Screen card has one, and watchOS 11+ does support
    /// intent-backed buttons in the Smart Stack — but whether an `AppIntent` fires from a
    /// *mirrored* Live Activity on the watch is not something we have verified on a device, and a
    /// dead stop button on a listening indicator is worse than no button. The control lands with
    /// the relevance work, where it gets device verification.
    var watchLayout: some View {
        HStack(spacing: 8) {
            Image(systemName: self.presentation.glyph)
                .font(.title3)
                .foregroundStyle(Color.solOrange)
            VStack(alignment: .leading, spacing: 1) {
                Text(self.presentation.watchLabel(mode: self.context.state.mode))
                    .font(.headline)
                    .lineLimit(self.presentation == .closedWhileOn ? 2 : 1)
                    .minimumScaleFactor(0.8)
                SolstoneLiveActivityWidget.timerLabel(for: self.context)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}
