// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit

/// The status pill's states, per the shell contract.
///
/// The shipped pill rendered `connectionSyncStatus.statusLine` verbatim, which for a
/// transferring connection reads `connected · syncing` — two statuses at once, and
/// the word `connected` doing no work next to `syncing`. Here the pill
/// resolves to exactly one state and leads with the count while there is one.
nonisolated enum HomeStatusPillState: Equatable, Sendable {
    /// A journal, reachable, nothing waiting.
    case caughtUp
    /// A journal, reachable, nothing waiting, and 1+ saved imports await owner review.
    case importsReadyToReview(Int)
    /// A journal, reachable, nothing waiting, and 1+ imports need attention (avoids green `connected`).
    case importsNeedAttention
    /// A journal, reachable, nothing waiting, but something shared will not reach it.
    case journalGap
    /// Material is actively transferring right now (or briefly lingering after a transfer finished).
    case syncing
    /// Connected with sealed items queued to sync, not actively transferring right now.
    case waiting
    /// Connecting or reconnecting to the journal.
    case connecting
    /// No route to the journal right now.
    case offline
    /// No journal yet.
    case notPaired
    /// No response from the journal within stall window.
    case stalled
    /// The journal stopped accepting this device, so only a new pairing helps.
    case refused
    /// Paired and connected, but awaiting owner confirmation of the journal mark.
    case awaitingMarkConfirmation

    nonisolated static func resolve(
        isPaired: Bool,
        status: ConnectionSyncStatus,
        hasBacklog: Bool,
        syncingLingers: Bool = false,
        isStalled: Bool,
        asksToPairAgain: Bool = false,
        awaitingMarkConfirmation: Bool,
        hasJournalGap: Bool = false,
        importReadyToReviewCount: Int = 0,
        importNeedsAttentionCount: Int = 0
    ) -> HomeStatusPillState {
        guard isPaired else { return .notPaired }
        // The journal answered and refused, so "connecting" and "can't reach" would both be untrue.
        if asksToPairAgain { return .refused }
        if isStalled { return .stalled }
        switch status {
        case .connecting, .reconnecting, .unreachable:
            return .connecting
        case .offline:
            return .offline
        case .connectedIdle, .connectedWaiting, .connectedTransferring:
            if awaitingMarkConfirmation {
                return .awaitingMarkConfirmation
            }
            if hasBacklog {
                return status == .connectedTransferring ? .syncing : .waiting
            }
            if syncingLingers {
                return .syncing
            }
            if hasJournalGap { return .journalGap }
            if importNeedsAttentionCount > 0 { return .importsNeedAttention }
            if importReadyToReviewCount > 0 { return .importsReadyToReview(importReadyToReviewCount) }
            return .caughtUp
        }
    }

    /// The pill names the one thing the owner can do, then the count.
    var leadsWithAction: Bool {
        self == .awaitingMarkConfirmation || self == .refused
    }

    func composedText(backlog: WatchAwareBacklog) -> String {
        let count = backlog.knownCount
        if count > 0 {
            return AppStrings.ios_home_pillwaitingcount(count, self.label)
        } else {
            return self.label
        }
    }

    func accessibilityLabel(backlog: WatchAwareBacklog) -> String {
        self.composedText(backlog: backlog)
    }

    var accessibilityValue: String {
        self == .refused ? SourceVocabulary.rePairLine : SourceVocabulary.awaitingMarkConfirmationLine
    }

    func label(hasBacklog: Bool) -> String {
        switch self {
        case .caughtUp: SourceVocabulary.connectedLabel
        case .importsReadyToReview(let count): AppStrings.ios_app_importstatuspillready(count)
        case .importsNeedAttention: SourceVocabulary.connectedLabel
        case .journalGap: SourceVocabulary.journalGapHeadline
        case .syncing: SourceVocabulary.syncingLabel
        case .waiting: SourceVocabulary.waitingLabel
        case .connecting: SourceVocabulary.statusConnectingLabel
        case .offline: SourceVocabulary.statusOfflineLabel
        case .notPaired: SourceVocabulary.dayLocalityNoJournal
        case .stalled: hasBacklog ? SourceVocabulary.stallWaitingLabel : SourceVocabulary.stallNotConnectedLabel
        case .refused: SourceVocabulary.stallPairAgainLabel
        case .awaitingMarkConfirmation: SourceVocabulary.confirmTheMarkAction
        }
    }

    var label: String { self.label(hasBacklog: false) }

    func shouldPulse(reduceMotion: Bool) -> Bool {
        if reduceMotion { return false }
        if case .syncing = self { return true }
        return false
    }

    var uiTestStateName: String {
        switch self {
        case .caughtUp: "caughtUp"
        case .importsReadyToReview: "importsReadyToReview"
        case .importsNeedAttention: "importsNeedAttention"
        case .journalGap: "journalGap"
        case .syncing: "syncing"
        case .waiting: "waiting"
        case .connecting: "connecting"
        case .offline: "offline"
        case .notPaired: "notPaired"
        case .stalled: "stalled"
        case .refused: "refused"
        case .awaitingMarkConfirmation: "awaitingMarkConfirmation"
        }
    }
}

/// The pill's own dot. A live connection pulses; everything else is calm, so motion
/// is never decorative — it means material is moving right now.
struct HomeStatusDot: View {
    let state: HomeStatusPillState
    /// Straight on the sky, whose light grounds run from cream to a mid brown. No green or orange keeps
    /// 3:1 on all of them, so there the shape is drawn in the label color and the hue sits inside it.
    var isOnSky = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false
    /// Scales with the label it sits beside; a fixed 8 pt dot beside accessibility-
    /// sized text reads as a stray speck rather than as that text's state.
    @ScaledMetric(relativeTo: .subheadline) private var size: CGFloat = Self.baseSize
    static let baseSize: CGFloat = 8

    var body: some View {
        self.dotShape
            .frame(width: self.size, height: self.size)
            .opacity(self.shouldPulse && self.pulsing ? 0.35 : 1)
            .animation(
                self.shouldPulse
                    ? .easeInOut(duration: 1.1).repeatForever(autoreverses: true)
                    : nil,
                value: self.pulsing
            )
            // The ring stays while the color inside it pulses.
            .overlay { if self.isRinged { Circle().strokeBorder(Color.primary, lineWidth: self.size * 0.15) } }
            .onAppear { if self.shouldPulse { self.pulsing = true } }
            .onChange(of: self.shouldPulse) { _, should in
                self.pulsing = should
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var dotShape: some View {
        switch self.state {
        case .importsReadyToReview:
            ZStack {
                Circle().strokeBorder(self.tint, lineWidth: 1.5)
                Circle()
                    .fill(self.tint)
                    .frame(width: self.size * 0.42, height: self.size * 0.42)
            }
        case .importsNeedAttention:
            ZStack {
                Circle().strokeBorder(self.tint, lineWidth: 1.5)
                Capsule()
                    .fill(self.tint)
                    .frame(width: self.size * 0.65, height: 1.5)
            }
        default:
            Circle().fill(self.tint)
        }
    }

    private var shouldPulse: Bool {
        self.state.shouldPulse(reduceMotion: self.reduceMotion)
    }

    /// The green and the orange dot. All the others are drawn whole in the label color there.
    private var isRinged: Bool { self.isOnSky && (self.state == .caughtUp || self.state == .syncing) }

    private var tint: Color {
        switch self.state {
        case .caughtUp: .solSavedGreen
        case .syncing: .solOrange
        case .importsReadyToReview: self.isOnSky ? .primary : .solOrange
        case .waiting, .importsNeedAttention, .journalGap, .connecting, .offline, .notPaired, .stalled, .refused, .awaitingMarkConfirmation:
            self.isOnSky ? .primary : .secondary
        }
    }
}

/// The trailing toolbar control on home.
///
/// The count leads the words while there is one: it is the only number the shell
/// shows, and the thing an owner checks the pill *for*. `+` is the wrist's
/// "there may be more than this" flag — it is the flag itself, not a second number,
/// which is why no separate glyph rides beside it. (A `questionmark.circle` did, as a
/// declared placeholder; it read as a help affordance and is gone.)
struct HomeStatusPillLabel: View {
    let state: HomeStatusPillState
    let backlog: WatchAwareBacklog
    var countIsKnown: Bool = true
    /// Under the greeting there is no pill behind it, so nothing in it is gray there.
    var isOnSky = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private static let spacing: CGFloat = 6

    @MainActor
    static func notPairedText(backlog: WatchAwareBacklog, countIsKnown: Bool) -> String {
        LocalWaiting.title(backlog.knownCount, known: countIsKnown)
    }

    var body: some View {
        // Centre-aligned, not baseline-aligned: a baseline guide on a circle drifts
        // away from its label as the text scales, and at accessibility sizes the dot
        // ended up detached below the word it belongs to.
        HStack(alignment: .center, spacing: Self.spacing) {
            HomeStatusDot(state: self.state, isOnSky: self.isOnSky)
            if self.state.leadsWithAction {
                // The count comes last here, so at the largest sizes the words wrap rather than cut it off.
                TwoPartStatus(text: self.state.composedText(backlog: self.countIsKnown ? self.backlog : .known(0)))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(self.dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .minimumScaleFactor(0.8)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else if self.state == .notPaired {
                Text(Self.notPairedText(backlog: self.backlog, countIsKnown: self.countIsKnown))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(self.dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if let count = self.countText {
                    Text(count)
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                Text(self.state.label(hasBacklog: self.backlog.knownCount > 0))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(self.isOnSky || self.countText == nil || self.dynamicTypeSize.isAccessibilitySize ? .primary : .secondary)
                    .lineLimit(self.dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// What the pill says on most days, with a count of three digits or as many as there are now.
    static func everyday(count: Int = 0) -> [HomeStatusPillLabel] {
        [HomeStatusPillState.connecting, .offline, .waiting, .syncing].map {
            HomeStatusPillLabel(state: $0, backlog: .known(max(888, count)))
        } + [HomeStatusPillLabel(state: .caughtUp, backlog: .known(0))]
    }

    /// `pair again · 3 waiting` as `pair again ·` and `3 waiting`.
    nonisolated static func parts(of words: String) -> [String] {
        let parts = words.components(separatedBy: " · ")
        return parts.dropLast().map { $0 + " ·" } + parts.suffix(1)
    }

    /// Whether a bar with this much room shows all of the status on one line. What stands in a bar is
    /// cut to its height, and a second line loses the tails of its letters there.
    func fits(in room: CGFloat, dynamicTypeSize: DynamicTypeSize, bold: Bool) -> Bool {
        let words = self.state.leadsWithAction
            ? self.state.composedText(backlog: self.countIsKnown ? self.backlog : .known(0))
            : self.state == .notPaired
                ? Self.notPairedText(backlog: self.backlog, countIsKnown: self.countIsKnown)
                : self.state.label(hasBacklog: self.backlog.knownCount > 0)
        let count = self.state.leadsWithAction || self.state == .notPaired ? nil : self.countText
        return Self.fits(words, count: count, in: room, dynamicTypeSize: dynamicTypeSize, bold: bold)
    }

    /// What a row of this width leaves for a status when the greeting stands in it too. The system draws
    /// a greeting without room at three quarters of its size, then at six tenths, and then cuts it. The
    /// longest of the day's greetings counts, so that the status keeps its place from morning to night.
    nonisolated static func greetingBandsForLayout(language: String = AppStrings.language) -> [HomeGreetingBand] {
        var bands: [HomeGreetingBand] = [.morning, .afternoon, .evening]
        if isIndonesianCatalogLanguage(language) {
            bands.append(.lateAfternoon)
        }
        return bands
    }

    static func greetingsForLayout(language: String = AppStrings.language) -> [String] {
        Self.greetingBandsForLayout(language: language).map { band in
            switch band {
            case .morning: SourceVocabulary.greetingMorning
            case .afternoon: SourceVocabulary.greetingAfternoon
            case .lateAfternoon: SourceVocabulary.greetingLateAfternoon
            case .evening: SourceVocabulary.greetingEvening
            }
        }
    }

    static func room(
        besideGreetingIn width: CGFloat,
        dynamicTypeSize: DynamicTypeSize,
        language: String = AppStrings.language
    ) -> CGFloat {
        let greetings = Self.greetingsForLayout(language: language)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let font = ShellFont.navigationLargeTitle(compatibleWith: traits)
        let longest = greetings.map { HomeTileFit.width(of: $0, font: font) }.max() ?? 0
        // Before, between and after the two.
        return width - 36 - ceil(longest * 0.6)
    }

    static func fits(
        _ words: String, count: String? = nil, in room: CGFloat, dynamicTypeSize: DynamicTypeSize, bold: Bool = false
    ) -> Bool {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let size = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traits).pointSize
        var width = UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: HomeStatusDot.baseSize, compatibleWith: traits)
            + Self.spacing + HomeTileFit.width(of: words, font: .systemFont(ofSize: size, weight: bold ? .bold : .medium))
        if let count {
            let digits = UIFont.monospacedDigitSystemFont(ofSize: size, weight: bold ? .bold : .semibold)
            width += Self.spacing + HomeTileFit.width(of: count, font: digits)
        }
        return width <= room
    }

    /// Only shown when there is something waiting. `known(0)` is not a number worth
    /// putting on the pill — `connected` already says it, in words.
    private var countText: String? {
        guard self.countIsKnown else { return nil }
        return switch self.backlog {
        case .known(let count):
            count > 0 ? "\(count)" : nil
        case .partiallyUnknown(let known, _):
            "\(known)+"
        }
    }
}

/// A status and its count. A line ends after the dot between them, never inside either, unless one
/// of them is too long for a line of its own.
private struct TwoPartStatus: View {
    let text: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(self.text)
            Text(HomeStatusPillLabel.parts(of: self.text).joined(separator: "\n"))
            Text(self.text)
        }
    }
}

#if DEBUG
struct UITestStateProbe: View {
    let identifier: String

    var body: some View {
        if ProcessInfo.processInfo.arguments.contains("--ui-test") {
            Text("")
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityIdentifier(self.identifier)
        }
    }
}
#endif
