// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum WatchComplicationMark: String, CaseIterable, Codable, Equatable, Sendable {
    case healthy
    case attention
    case paused
    case connecting

    // Legacy on-disk bytes from the sun/cloud/bang vocabulary. Shipped watches
    // still hold those strings. decodeIfPresent throws on an unrecognized raw
    // value and the loader would then render the offline mark. Delete these
    // three alias arms once the fleet no longer writes or holds sun, cloud, or bang.
    nonisolated init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw {
        case "healthy", "sun":
            self = .healthy
        case "attention", "bang":
            self = .attention
        case "paused", "cloud":
            self = .paused
        case "connecting":
            self = .connecting
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "unrecognized watch complication mark: \(raw)"
                )
            )
        }
    }
}

nonisolated struct WatchComplicationSnapshot: Codable, Equatable, Sendable {
    static let widgetKind = "SolstoneWatchStatus"
    static let fileName = "watch-complication-snapshot.json"

    let stateWord: String
    let role: WatchFaceColorRole
    let mark: WatchComplicationMark
    let showsElapsed: Bool
    let isSessionRunning: Bool
    let sessionStartedAt: Date?
    let handoffLine: String?
    let handoffSubtext: String?
    let handoffRole: WatchFaceColorRole?
    let trustLine: String?
    let lastVerifiedAudioAt: Date?

    init(
        stateWord: String,
        role: WatchFaceColorRole,
        mark: WatchComplicationMark,
        showsElapsed: Bool,
        isSessionRunning: Bool? = nil,
        sessionStartedAt: Date?,
        handoffLine: String?,
        handoffSubtext: String?,
        handoffRole: WatchFaceColorRole?,
        trustLine: String?,
        lastVerifiedAudioAt: Date? = nil
    ) {
        self.stateWord = stateWord
        self.role = role
        self.mark = mark
        self.showsElapsed = showsElapsed
        self.isSessionRunning = isSessionRunning ?? showsElapsed
        self.sessionStartedAt = sessionStartedAt
        self.handoffLine = handoffLine
        self.handoffSubtext = handoffSubtext
        self.handoffRole = handoffRole
        self.trustLine = trustLine
        self.lastVerifiedAudioAt = lastVerifiedAudioAt
    }

    init(presentation: WatchCaptureOwnerPresentation, isReachable: Bool) {
        let model = watchFaceModel(for: presentation, isReachable: isReachable)
        self.init(
            stateWord: model.stateWord,
            role: model.stateColorRole,
            mark: Self.mark(for: presentation.status),
            showsElapsed: model.showsElapsed,
            isSessionRunning: presentation.isSessionRunning,
            sessionStartedAt: presentation.sessionStartedAt,
            handoffLine: model.compactHandoff?.line,
            handoffSubtext: model.compactHandoff?.subtext,
            handoffRole: model.compactHandoff?.role,
            trustLine: model.trustLine,
            lastVerifiedAudioAt: presentation.lastVerifiedAudioAt
        )
    }

    private enum CodingKeys: String, CodingKey {
        case stateWord
        case role
        case mark
        case showsElapsed
        case isSessionRunning
        case sessionStartedAt
        case handoffLine
        case handoffSubtext
        case handoffRole
        case trustLine
        case lastVerifiedAudioAt
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let role = try container.decode(WatchFaceColorRole.self, forKey: .role)
        let showsElapsed = try container.decode(Bool.self, forKey: .showsElapsed)

        self.stateWord = try container.decode(String.self, forKey: .stateWord)
        self.role = role
        self.mark = try container.decodeIfPresent(WatchComplicationMark.self, forKey: .mark)
            ?? Self.mark(forLegacyRole: role)
        self.showsElapsed = showsElapsed
        self.isSessionRunning = try container.decodeIfPresent(Bool.self, forKey: .isSessionRunning) ?? showsElapsed
        self.sessionStartedAt = try container.decodeIfPresent(Date.self, forKey: .sessionStartedAt)
        self.handoffLine = try container.decodeIfPresent(String.self, forKey: .handoffLine)
        self.handoffSubtext = try container.decodeIfPresent(String.self, forKey: .handoffSubtext)
        self.handoffRole = try container.decodeIfPresent(WatchFaceColorRole.self, forKey: .handoffRole)
        self.trustLine = try container.decodeIfPresent(String.self, forKey: .trustLine)
        self.lastVerifiedAudioAt = try container.decodeIfPresent(Date.self, forKey: .lastVerifiedAudioAt)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.stateWord, forKey: .stateWord)
        try container.encode(self.role, forKey: .role)
        try container.encode(self.mark, forKey: .mark)
        try container.encode(self.showsElapsed, forKey: .showsElapsed)
        // Only write `isSessionRunning` when it diverges from `showsElapsed` (an interrupted
        // running session) so on-disk snapshots stay byte-identical for normal on/off states.
        if self.isSessionRunning != self.showsElapsed {
            try container.encode(self.isSessionRunning, forKey: .isSessionRunning)
        }
        try container.encodeIfPresent(self.sessionStartedAt, forKey: .sessionStartedAt)
        try container.encodeIfPresent(self.handoffLine, forKey: .handoffLine)
        try container.encodeIfPresent(self.handoffSubtext, forKey: .handoffSubtext)
        try container.encodeIfPresent(self.handoffRole, forKey: .handoffRole)
        try container.encodeIfPresent(self.trustLine, forKey: .trustLine)
        try container.encodeIfPresent(self.lastVerifiedAudioAt, forKey: .lastVerifiedAudioAt)
    }

    /// Whether this snapshot changes what the published timeline shows.
    ///
    /// Relay counts alone do not reload. Verified audio does: the timeline schedules its unknown
    /// entry from `lastVerifiedAudioAt`, so a capture that stops reloading on verification shows
    /// the card as unknown two segments after the last reload, and its Smart Stack relevance
    /// window lapses at the same moment. These reloads happen while the app holds an active
    /// audio session, which WidgetKit does not count against the widget's reload budget.
    func requiresTimelineReload(comparedTo prior: WatchComplicationSnapshot?) -> Bool {
        guard let prior else { return true }
        return self.stateWord != prior.stateWord
            || self.role != prior.role
            || self.mark != prior.mark
            || self.showsElapsed != prior.showsElapsed
            || self.isSessionRunning != prior.isSessionRunning
            || self.sessionStartedAt != prior.sessionStartedAt
            || self.trustLine != prior.trustLine
            || self.lastVerifiedAudioAt != prior.lastVerifiedAudioAt
    }
}

nonisolated struct WatchComplicationTimelinePoint: Equatable, Sendable {
    let date: Date
    let snapshot: WatchComplicationSnapshot?
}

/// The Smart Stack relevance window for a live capture, or `nil` when the card should not
/// promote itself.
///
/// Anchored to `lastVerifiedAudioAt`, not to `now`: an old active snapshot left behind by a
/// capture crash still reads `showsElapsed == true`, and opening a window from `now` would let
/// it keep earning relevance forever even though the timeline correctly renders it unknown.
/// Past the same audio-verification horizon the timeline uses, there is nothing to promote.
nonisolated func watchComplicationRelevanceWindow(
    snapshot: WatchComplicationSnapshot?,
    now: Date,
    segmentDurationSeconds: TimeInterval = WatchCaptureTiming.segmentDurationSeconds
) -> ClosedRange<Date>? {
    guard let snapshot, snapshot.showsElapsed,
          let lastVerifiedAudioAt = snapshot.lastVerifiedAudioAt
    else { return nil }
    let horizon = lastVerifiedAudioAt.addingTimeInterval(segmentDurationSeconds * 2)
    guard now < horizon else { return nil }
    return now...horizon
}

nonisolated func watchComplicationTimelinePoints(
    snapshot: WatchComplicationSnapshot?,
    now: Date,
    segmentDurationSeconds: TimeInterval = WatchCaptureTiming.segmentDurationSeconds
) -> [WatchComplicationTimelinePoint] {
    guard let snapshot else {
        return [WatchComplicationTimelinePoint(date: now, snapshot: nil)]
    }
    guard snapshot.showsElapsed else {
        return [WatchComplicationTimelinePoint(date: now, snapshot: snapshot)]
    }
    guard let lastVerifiedAudioAt = snapshot.lastVerifiedAudioAt else {
        return [WatchComplicationTimelinePoint(date: now, snapshot: nil)]
    }

    let unconfirmedAt = lastVerifiedAudioAt.addingTimeInterval(segmentDurationSeconds * 2)
    guard now < unconfirmedAt else {
        return [WatchComplicationTimelinePoint(date: now, snapshot: nil)]
    }
    return [
        WatchComplicationTimelinePoint(date: now, snapshot: snapshot),
        WatchComplicationTimelinePoint(date: unconfirmedAt, snapshot: nil),
    ]
}

private extension WatchComplicationSnapshot {
    nonisolated static func mark(for status: WatchCaptureRuntimeStatus) -> WatchComplicationMark {
        switch status {
        case .active:
            .healthy
        case .off:
            .paused
        case .enrolling:
            .connecting
        case .needsAttention:
            .attention
        }
    }

    nonisolated static func mark(forLegacyRole role: WatchFaceColorRole) -> WatchComplicationMark {
        switch role {
        case .live:
            .healthy
        case .calm, .flight:
            .paused
        case .alert:
            .attention
        }
    }
}

nonisolated func watchComplicationMarkAssetName(for snapshot: WatchComplicationSnapshot?) -> String {
    guard let snapshot else {
        return "MarkOffline"
    }

    switch snapshot.mark {
    case .healthy:
        return "MarkHealthy"
    case .attention:
        return "MarkAttention"
    case .paused:
        return "MarkPaused"
    case .connecting:
        return "MarkConnecting"
    }
}

nonisolated func watchComplicationInlineText(for snapshot: WatchComplicationSnapshot?) -> String {
    AppStrings.ios_watch_watchcomplicationinlinetext2(watchComplicationInlineMessage(for: snapshot))
}

/// The inline text without the app's name, for a slot too short for both.
nonisolated func watchComplicationInlineMessage(for snapshot: WatchComplicationSnapshot?) -> String {
    guard let snapshot else {
        return SourceVocabulary.watchComplicationUnknownInline
    }
    return snapshot.handoffLine ?? snapshot.stateWord
}
