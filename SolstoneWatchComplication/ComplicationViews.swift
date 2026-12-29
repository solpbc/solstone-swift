// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SwiftUI
import WidgetKit

struct SolstoneWatchComplicationEntry: TimelineEntry {
    let date: Date
    let snapshot: WatchComplicationSnapshot?
}

/// The fallback refresh floor for the one status widget.
///
/// 🔒 **This is a safety net, not the refresh path.** State changes reach the widget through
/// `WidgetCenter.reloadTimelines(ofKind:)` in `WatchCaptureModel`, in seconds. This floor exists
/// only so a *dropped* reload — budget exhausted, the post-launch throttle, or the app suspended
/// or killed before it fires — self-heals instead of freezing.
///
/// ⛔ The timeline used to be `policy: .never`, which has no clock fallback at all: WidgetKit
/// never asks again until the app asks it to. The owner-visible failure that allowed is the worst
/// one this product can ship — the card stuck reading `on` after a crash, with no mechanism to
/// ever correct itself.
///
/// ⚠ 30 minutes is chosen against the documented reload budget (roughly 40–70 per widget per
/// rolling 24h), which this floor alone consumes 48 of. Shortening it spends budget the
/// app-driven path needs and buys nothing in the common case.
nonisolated enum SolstoneWatchComplicationRefresh {
    static let reloadInterval: TimeInterval = 30 * 60

    static func nextReloadDate(after now: Date) -> Date {
        now.addingTimeInterval(self.reloadInterval)
    }
}

struct SolstoneWatchComplicationView: View {
    @Environment(\.widgetFamily) private var family

    let entry: SolstoneWatchComplicationEntry

    var body: some View {
        switch self.family {
        case .accessoryRectangular:
            self.rectangularView
        case .accessoryCircular:
            self.circularView
        case .accessoryInline:
            self.inlineView
        default:
            self.rectangularView
        }
    }
}

extension SolstoneWatchComplicationView {
    private var snapshot: WatchComplicationSnapshot? {
        self.entry.snapshot
    }

    var markAssetName: String {
        watchComplicationMarkAssetName(for: self.snapshot)
    }

    var rectangularView: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(self.markAssetName, bundle: #bundle)
                .resizable()
                .scaledToFit()
                .frame(width: 16, height: 16)
                .widgetAccentable()
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let snapshot = self.snapshot {
                    if snapshot.role == .alert, snapshot.handoffLine == nil {
                        // A problem that doesn't fit on one line takes the trust line's room instead of being cut off.
                        ViewThatFits(in: .horizontal) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(snapshot.stateWord)
                                    .font(.headline)
                                    .lineLimit(1)
                                // Only the problem's own width decides; this line can wrap.
                                self.rectangularDetail(for: snapshot)
                                    .frame(idealWidth: 0)
                            }
                            Text(snapshot.stateWord)
                                .font(.headline)
                                .lineLimit(4)
                                .minimumScaleFactor(0.7)
                        }
                    } else if snapshot.role == .alert, let handoffLine = snapshot.handoffLine {
                        self.rectangularAlertHandoff(for: snapshot, line: handoffLine)
                    } else if !snapshot.showsElapsed,
                              let handoffLine = snapshot.handoffLine,
                              let handoffSubtext = snapshot.handoffSubtext {
                        self.rectangularHandoff(for: snapshot, line: handoffLine, subtext: handoffSubtext)
                    } else {
                        self.rectangularHeadline(for: snapshot)
                        self.rectangularDetail(for: snapshot)
                    }
                } else {
                    // In some languages the "not" comes last, and cutting it off says the opposite.
                    ViewThatFits(in: .horizontal) {
                        self.oneLineHeadlines(SourceVocabulary.watchComplicationUnknownHeadline)
                        ViewThatFits(in: .horizontal) {
                            self.oneLineHeadlines(SourceVocabulary.watchComplicationUnknownInline)
                            Text(SourceVocabulary.watchComplicationUnknownInline)
                                .font(.headline.scaled(by: 0.8))
                                .lineLimit(2)
                                .minimumScaleFactor(0.85)
                        }
                    }

                    Text(SourceVocabulary.watchComplicationUnknownDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                }
            }
        }
        .containerBackground(.clear, for: .widget)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(self.accessibilityText)
    }

    /// For `ViewThatFits`: the text on one line, largest first.
    func oneLineHeadlines(_ text: String) -> some View {
        ForEach([1, 0.9, 0.8], id: \.self) { scale in
            Text(text)
                .font(.headline.scaled(by: scale))
                .lineLimit(1)
        }
    }

    @ViewBuilder
    func rectangularDetail(for snapshot: WatchComplicationSnapshot) -> some View {
        if snapshot.showsElapsed, let start = snapshot.sessionStartedAt {
            Text(start, style: .timer)
                .latinDigits()
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        } else if let handoffLine = snapshot.handoffLine {
            Text(handoffLine)
                .font(.caption2)
                .foregroundStyle(self.handoffColor(for: snapshot.handoffRole))
                .lineLimit(2)
                .minimumScaleFactor(0.75)
        } else if let trustLine = snapshot.trustLine {
            Text(trustLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
        }
    }

    func rectangularHeadline(for snapshot: WatchComplicationSnapshot) -> some View {
        Text(snapshot.stateWord)
            .font(.headline)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }

    /// Neither the problem nor `line` should be cut off, because the end of either can hold its meaning.
    /// A problem that doesn't fit on one line wraps into the subtext's room. `line` gets smaller
    /// first, then the problem, and if they still don't both fit, the problem stands alone.
    func rectangularAlertHandoff(for snapshot: WatchComplicationSnapshot, line: String) -> some View {
        ViewThatFits(in: .horizontal) {
            ZStack(alignment: .leading) {
                // Never seen: only the problem's own width decides, at the smallest size its line takes.
                Text(snapshot.stateWord)
                    .font(.headline.scaled(by: 0.8))
                    .lineLimit(1)
                    .hidden()
                Group {
                    if let subtext = snapshot.handoffSubtext {
                        self.rectangularHandoff(for: snapshot, line: line, subtext: subtext)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            self.rectangularHeadline(for: snapshot)
                            self.rectangularDetail(for: snapshot)
                        }
                    }
                }
                .frame(idealWidth: 0)
            }
            ViewThatFits(in: .vertical) {
                ForEach(Self.problemScales, id: \.self) { scale in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snapshot.stateWord)
                            .font(.headline.scaled(by: scale.problem))
                        Text(line)
                            .font(.caption2.scaled(by: scale.line))
                            .foregroundStyle(self.handoffColor(for: snapshot.handoffRole))
                    }
                }
                Text(snapshot.stateWord)
                    .font(.headline)
                    .lineLimit(4)
                    .minimumScaleFactor(0.7)
            }
        }
    }

    static var detailScales: [CGFloat] { [1, 0.875, 0.75] }

    struct ProblemScale: Hashable {
        let problem: CGFloat
        let line: CGFloat
    }

    static var problemScales: [ProblemScale] {
        self.detailScales.map { ProblemScale(problem: 1, line: $0) }
            + [0.9, 0.8, 0.7].map { ProblemScale(problem: $0, line: 0.75) }
    }

    /// The end of `line` can hold its meaning, such as "never reached". If it doesn't fit at the
    /// smallest size, it wraps into the subtext's room instead of being cut off. Where a script is
    /// too tall for that, both lines stay.
    func rectangularHandoff(for snapshot: WatchComplicationSnapshot, line: String, subtext: String) -> some View {
        let line = Text(line)
            .foregroundStyle(self.handoffColor(for: snapshot.handoffRole))

        func bothLines(scale: CGFloat) -> some View {
            VStack(alignment: .leading, spacing: 2) {
                // Only the line's own width decides, so the other two have no ideal width.
                self.rectangularHeadline(for: snapshot)
                    .frame(idealWidth: 0)
                line
                    .font(.caption2.scaled(by: scale))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75 / scale)
                Text(subtext)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(idealWidth: 0)
            }
        }

        return ViewThatFits(in: .horizontal) {
            ForEach(Self.detailScales, id: \.self) { bothLines(scale: $0) }
            ViewThatFits(in: .vertical) {
                ForEach(Self.detailScales, id: \.self) { scale in
                    VStack(alignment: .leading, spacing: 2) {
                        self.rectangularHeadline(for: snapshot)
                        line.font(.caption2.scaled(by: scale))
                    }
                }
                bothLines(scale: 0.75)
            }
        }
    }

    var circularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            Image(self.markAssetName, bundle: #bundle)
                .resizable()
                .scaledToFit()
                .padding(1)
                .widgetAccentable()
        }
        .containerBackground(.clear, for: .widget)
        .accessibilityLabel(self.accessibilityText)
    }

    var inlineView: some View {
        // Some languages end these messages with the "not", so the name goes before the end does.
        ViewThatFits(in: .horizontal) {
            Text(watchComplicationInlineText(for: self.snapshot))
            Text(watchComplicationInlineMessage(for: self.snapshot))
        }
        .accessibilityLabel(self.accessibilityText)
    }

    func handoffColor(for role: WatchFaceColorRole?) -> Color {
        guard let role else {
            return .primary
        }
        return WatchComplicationPalette.color(for: role)
    }

    var accessibilityText: String {
        guard let snapshot = self.snapshot else {
            return AppStrings.ios_frame_complicationviews_n154("\(SourceVocabulary.watchComplicationUnknownHeadline)", "\(SourceVocabulary.watchComplicationUnknownDetail)")
        }

        var parts = [AppStrings.ios_push_test_title(), snapshot.stateWord]
        if let handoffLine = snapshot.handoffLine {
            parts.append(handoffLine)
        }
        if let handoffSubtext = snapshot.handoffSubtext {
            parts.append(handoffSubtext)
        }
        return AppStrings.joinedComma(parts)
    }
}
