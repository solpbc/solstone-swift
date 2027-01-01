// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum WatchSteadyVerdictKind: Equatable, Sendable {
    case stuck(WatchPipelineStuck)
    case stoppedItself(WatchNoticeCopy)
    case observing
    case receiving
    case watchWaiting
    case phoneSyncing
    case glowWaiting
    case caughtUp
    case quiet
}

nonisolated struct WatchSteadyVerdict: Equatable, Sendable {
    let kind: WatchSteadyVerdictKind
    let state: SourceState
    let headline: String
    let sentence: String
    let nextStep: String?
    let presenceLine: String?
    let todayLine: String?
    let detailsSummary: String
    let accessibilityLabel: String
}

extension WatchWaitingBreakdown {
    nonisolated var freshWatchWaitingCountOrNil: Int? {
        guard case let .reported(count, .fresh) = self.watch else {
            return nil
        }
        return max(0, count)
    }

    nonisolated var freshWatchWaitingCount: Int {
        self.freshWatchWaitingCountOrNil ?? 0
    }
}

nonisolated enum WatchSteadyVerdictReducer {
    /// `canSayCaughtUp`: the journal has taken something in from a watch, and the phone keeps nothing back.
    static func reduce(
        _ input: WatchPipelineInput,
        waiting: WatchWaitingBreakdown,
        facts: WatchSourceFacts.Snapshot,
        calendar: Calendar,
        canSayCaughtUp: Bool = false,
        queueReady: Bool = true,
        hasWatchGlow: Bool = false
    ) -> WatchSteadyVerdict {
        let recordingStatus = watchRecordingStatus(
            context: input.watchStatus,
            now: input.now,
            lastReceivedAt: input.lastReceivedAt,
            stoppedItselfSince: input.watchStoppedItselfSince
        )
        let detailsSummary = SourceVocabulary.watchSteadyDetailsSummary(
            watchWaiting: waiting.freshWatchWaitingCountOrNil,
            phoneWaiting: queueReady ? max(0, waiting.phone.count) : nil
        )
        let presenceLine = self.presenceLine(input: input, facts: facts)
        let todayLine = self.todayLine(input: input, calendar: calendar)

        if case .stoppedItself(let copy) = recordingStatus {
            return self.verdict(
                kind: .stoppedItself(copy),
                headline: copy.title,
                sentence: copy.body,
                nextStep: nil,
                presenceLine: presenceLine,
                todayLine: todayLine,
                detailsSummary: detailsSummary
            )
        }

        let stuck = WatchPipelineReducer.stuckState(input)
        if stuck != .none, let reason = stuck.reason {
            return self.verdict(
                kind: .stuck(stuck),
                headline: stuck == .watchAppUpdate ? reason : SourceVocabulary.watchStuckNoticeTitle,
                sentence: stuck == .watchAppUpdate ? SourceVocabulary.watchAppUpdateSentence : reason,
                nextStep: stuck.nextStep,
                presenceLine: presenceLine,
                todayLine: todayLine,
                detailsSummary: detailsSummary
            )
        }

        switch recordingStatus {
        case .stoppedItself:
            preconditionFailure("stopped-itself status should be handled before stuck or waiting")
        case .observing:
            return self.verdict(
                kind: .observing,
                headline: SourceVocabulary.watchSteadyObservingHeadline,
                sentence: SourceVocabulary.watchObservingSentence(
                    elapsedMinutes: self.elapsedMinutes(startedAt: input.watchStatus?.startedAt, now: input.now)
                ),
                nextStep: nil,
                presenceLine: presenceLine,
                todayLine: todayLine,
                detailsSummary: detailsSummary
            )
        case .noContextButReceiving:
            return self.verdict(
                kind: .receiving,
                headline: SourceVocabulary.watchSteadyReceivingHeadline,
                sentence: SourceVocabulary.watchReceivingNowSubtext,
                nextStep: nil,
                presenceLine: presenceLine,
                todayLine: todayLine,
                detailsSummary: detailsSummary
            )
        case .noContext, .idle:
            break
        }

        if case .some(.watch) = waiting.leading,
           waiting.freshWatchWaitingCount > 0 {
            return self.verdict(
                kind: .watchWaiting,
                headline: SourceVocabulary.watchSteadyWatchWaitingHeadline,
                sentence: SourceVocabulary.watchSteadyWatchWaitingSentence(waiting.freshWatchWaitingCount),
                nextStep: nil,
                presenceLine: presenceLine,
                todayLine: todayLine,
                detailsSummary: detailsSummary
            )
        }

        if case let .some(.phone(count)) = waiting.leading,
           count > 0 {
            return self.verdict(
                kind: .phoneSyncing,
                headline: SourceVocabulary.watchSteadyPhoneSyncingHeadline,
                sentence: queueReady ? SourceVocabulary.watchSteadyPhoneSyncingSentence(count)
                    : AppStrings.ios_home_waitingtosynccount(count),
                nextStep: nil,
                presenceLine: presenceLine,
                todayLine: todayLine,
                detailsSummary: detailsSummary
            )
        }

        if hasWatchGlow {
            return self.verdict(
                kind: .glowWaiting,
                headline: AppStrings.ios_app_onthisdevice(),
                sentence: AppStrings.ios_app_watchsteadyglowsentence(),
                nextStep: nil,
                presenceLine: presenceLine,
                todayLine: todayLine,
                detailsSummary: SourceVocabulary.watchSteadyDetailsSummary(
                    watchWaiting: waiting.freshWatchWaitingCountOrNil, phoneWaiting: nil
                )
            )
        }

        if queueReady, canSayCaughtUp,
           input.failedCount == 0,
           case .available = input.phoneLedgerSnapshot,
           waiting.freshWatchWaitingCountOrNil == 0,
           max(0, waiting.phone.count) == 0,
           facts.hasCheckedIn || input.lifetimeReceived > 0 || input.lifetimeHanded > 0 {
            return self.verdict(
                kind: .caughtUp,
                headline: SourceVocabulary.syncedHeadline,
                sentence: SourceVocabulary.watchSteadyCaughtUpSentence,
                nextStep: nil,
                presenceLine: presenceLine,
                todayLine: todayLine,
                detailsSummary: detailsSummary
            )
        }

        return self.verdict(
            kind: .quiet,
            headline: SourceVocabulary.watchSteadyQuietHeadline,
            sentence: SourceVocabulary.watchIdleNowSubtext,
            nextStep: nil,
            presenceLine: presenceLine,
            todayLine: todayLine,
            detailsSummary: detailsSummary
        )
    }
}

private extension WatchSteadyVerdictReducer {
    nonisolated static func verdict(
        kind: WatchSteadyVerdictKind,
        headline: String,
        sentence: String,
        nextStep: String?,
        presenceLine: String?,
        todayLine: String?,
        detailsSummary: String
    ) -> WatchSteadyVerdict {
        WatchSteadyVerdict(
            kind: kind,
            state: self.state(for: kind),
            headline: headline,
            sentence: sentence,
            nextStep: nextStep,
            presenceLine: presenceLine,
            todayLine: todayLine,
            detailsSummary: detailsSummary,
            accessibilityLabel: self.accessibilityLabel(
                headline: headline,
                sentence: sentence,
                nextStep: nextStep,
                presenceLine: presenceLine,
                todayLine: todayLine
            )
        )
    }

    nonisolated static func state(for kind: WatchSteadyVerdictKind) -> SourceState {
        switch kind {
        case .stuck, .stoppedItself:
            .needsAttention
        case .observing, .receiving:
            .active
        case .watchWaiting, .phoneSyncing, .glowWaiting, .caughtUp, .quiet:
            .off
        }
    }

    nonisolated static func accessibilityLabel(
        headline: String,
        sentence: String,
        nextStep: String?,
        presenceLine: String?,
        todayLine: String?
    ) -> String {
        AppStrings.joinedComma([headline, sentence, nextStep, presenceLine, todayLine].compactMap { $0 })
    }

    nonisolated static func elapsedMinutes(startedAt: Date?, now: Date) -> Int? {
        guard let startedAt else {
            return nil
        }
        let minutes = Int(max(0, now.timeIntervalSince(startedAt)) / 60)
        return minutes >= 1 ? minutes : nil
    }

    nonisolated static func presenceLine(
        input: WatchPipelineInput,
        facts: WatchSourceFacts.Snapshot
    ) -> String? {
        if input.isReachable {
            return SourceVocabulary.watchPresenceConnectedNow
        }

        if let lastHeardAt = self.mostRecent(input.lastReceivedAt, input.watchStatus?.asOf) {
            let age = max(0, input.now.timeIntervalSince(lastHeardAt))
            return SourceVocabulary.watchPresenceLastHeard(
                relative: WatchPipelineReducer.relativeText(secondsAgo: age)
            )
        }

        if facts.hasCheckedIn {
            return nil
        }
        return SourceVocabulary.watchPresenceNeverHeard
    }

    nonisolated static func mostRecent(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (.some(lhs), .some(rhs)):
            max(lhs, rhs)
        case let (.some(lhs), .none):
            lhs
        case let (.none, .some(rhs)):
            rhs
        case (.none, .none):
            nil
        }
    }

    nonisolated static func todayLine(input: WatchPipelineInput, calendar: Calendar) -> String? {
        guard case let .available(snapshot) = input.phoneLedgerSnapshot,
              let interval = calendar.dateInterval(of: .day, for: input.now)
        else {
            return nil
        }
        let handedToday = snapshot.entriesByID.values.filter { entry in
            guard let handedAt = entry.handedAt else {
                return false
            }
            return interval.contains(handedAt)
        }.count
        guard handedToday > 0 else {
            return nil
        }
        return SourceVocabulary.watchTodayHandedLine(handedToday)
    }
}

private extension WatchPipelineStuck {
    nonisolated var nextStep: String? {
        switch self {
        case .none, .watchAppUpdate:
            nil
        case .relay:
            SourceVocabulary.watchPipelineRelayStuckNextStep
        case .handoff:
            SourceVocabulary.watchPipelineHandoffStuckNextStep
        case .orphan:
            SourceVocabulary.watchPipelineOrphanStuckNextStep
        }
    }
}

/// The solstone version on the watch beside the one this iPhone has for it. The watch app ships
/// inside the iPhone app, so the iPhone's own build is the newest a watch can get from it.
nonisolated struct WatchAppVersions: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case current
        case behind
        case unknown
    }

    let watch: String?
    let latest: String?
    let state: State

    init(_ input: WatchPipelineInput) {
        let payload = input.watchDiagnostics.payload
        let watchBuild = payload?.watchAppBuild.value
        let latestBuild = input.iphoneAppBuild.value
        self.watch = Self.text(version: payload?.watchAppMarketingVersion.value, build: watchBuild)
        self.latest = Self.text(version: input.iphoneAppMarketingVersion.value, build: latestBuild)
        if let watch = watchBuild.flatMap({ Int($0) }), let latest = latestBuild.flatMap({ Int($0) }) {
            self.state = watch < latest ? .behind : .current
        } else {
            self.state = .unknown
        }
    }

    private static func text(version: String?, build: String?) -> String? {
        switch (version, build) {
        case let (version?, build?): "\(version) (\(build))"
        case let (version?, nil): version
        case let (nil, build?): build
        case (nil, nil): nil
        }
    }
}
