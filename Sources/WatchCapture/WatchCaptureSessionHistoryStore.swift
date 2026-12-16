// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated struct WatchCaptureLivenessEvidence: Codable, Equatable, Sendable {
    let audioCurrentTime: Double?
    let zeroAudioCurrentTimeObservationCount: Int?
}

/// How long an owner start took to reach each step, in milliseconds from the instant the
/// start was admitted, on a monotonic clock. A step the start never reached stays nil.
nonisolated struct WatchCaptureStartTiming: Codable, Equatable, Sendable {
    var executorBeganMs: Int?
    var sessionMintedMs: Int?
    var audioSessionActiveMs: Int?
    var locationReadyMs: Int?
    var directoryReadyMs: Int?
    var powerSampledMs: Int?
    /// Cumulative transaction queue time during mint, directory reservation and first write.
    var storageWaitMs: Int?
    var manifestWrittenMs: Int?
    var recordingMs: Int?
    var runningMs: Int?

    enum CodingKeys: String, CodingKey {
        case executorBeganMs = "q"
        case sessionMintedMs = "m"
        case audioSessionActiveMs = "a"
        case locationReadyMs = "g"
        case directoryReadyMs = "d"
        case powerSampledMs = "p"
        case storageWaitMs = "w"
        case manifestWrittenMs = "s"
        case recordingMs = "r"
        case runningMs = "l"
    }

    init(
        executorBeganMs: Int? = nil,
        sessionMintedMs: Int? = nil,
        audioSessionActiveMs: Int? = nil,
        locationReadyMs: Int? = nil,
        directoryReadyMs: Int? = nil,
        powerSampledMs: Int? = nil,
        storageWaitMs: Int? = nil,
        manifestWrittenMs: Int? = nil,
        recordingMs: Int? = nil,
        runningMs: Int? = nil
    ) {
        self.executorBeganMs = executorBeganMs
        self.sessionMintedMs = sessionMintedMs
        self.audioSessionActiveMs = audioSessionActiveMs
        self.locationReadyMs = locationReadyMs
        self.directoryReadyMs = directoryReadyMs
        self.powerSampledMs = powerSampledMs
        self.storageWaitMs = storageWaitMs
        self.manifestWrittenMs = manifestWrittenMs
        self.recordingMs = recordingMs
        self.runningMs = runningMs
    }

    /// The number of steps reached; the fuller of two timings for one session has more.
    var reachedStepCount: Int {
        [self.executorBeganMs, self.sessionMintedMs, self.audioSessionActiveMs,
         self.manifestWrittenMs, self.recordingMs, self.runningMs].compactMap { $0 }.count
    }

    /// The more complete of two timings for one session; on a tie, the first.
    static func fuller(_ lhs: WatchCaptureStartTiming?, _ rhs: WatchCaptureStartTiming?) -> WatchCaptureStartTiming? {
        guard let lhs else { return rhs }
        guard let rhs else { return lhs }
        // Compare original milestones first so additional detail never outranks live audio.
        if lhs.reachedStepCount != rhs.reachedStepCount {
            return rhs.reachedStepCount > lhs.reachedStepCount ? rhs : lhs
        }
        return rhs.detailCount > lhs.detailCount ? rhs : lhs
    }

    private var detailCount: Int {
        [self.locationReadyMs, self.directoryReadyMs, self.powerSampledMs, self.storageWaitMs]
            .compactMap { $0 }.count
    }

    /// One technical line for the diagnostics export, steps in the order the start takes them.
    var exportText: String {
        let steps: [(String, Int?)] = [
            ("queued", self.executorBeganMs),
            ("minted", self.sessionMintedMs),
            ("audio", self.audioSessionActiveMs),
            ("location", self.locationReadyMs),
            ("directory", self.directoryReadyMs),
            ("power", self.powerSampledMs),
            ("storageWait", self.storageWaitMs),
            ("manifest", self.manifestWrittenMs),
            ("recording", self.recordingMs),
            ("running", self.runningMs),
        ]
        return steps.compactMap { name, value in value.map { "\(name)=\($0)ms" } }.joined(separator: " ")
    }
}

/// The outcome of minting an owner session's counter and first history row together.
nonisolated enum WatchCaptureSessionMintResult: Equatable, Sendable {
    case minted
    case counterUnreadable
    case counterWriteFailed(String)
    case historyWriteFailed(String, counterRevertFailure: String?)
}

nonisolated struct WatchCaptureSessionHistoryEntry: Codable, Equatable, Sendable {
    let sessionID: String
    let startedAt: Date
    var terminalAt: Date?
    var terminalReason: WatchCaptureTerminalReason?
    var terminalDisposition: WatchCaptureTerminalDisposition?
    var startRefusalReason: WatchCaptureStartRefusalReason?
    var settingsRoute: WatchCaptureSettingsRoute?
    var audioArmed: Bool
    var audioSessionIsActive: Bool
    var locationArmed: Bool
    var segmentsProduced: Int
    var batteryLevelAtEnd: Double?
    var batteryStateAtEnd: String?
    var lowPowerModeEnabledAtEnd: Bool?
    var thermalStateAtEnd: String?
    var lastVerifiedAudioAt: Date?
    var lastAudioCurrentTime: Double?
    var zeroAudioCurrentTimeObservationCount: Int?
    var lastObservedAt: Date? = nil
    var locationAdvisory: WatchCaptureLocationAdvisory?
    var persistenceAdvisory: WatchCapturePersistenceAdvisory?
    var startTiming: WatchCaptureStartTiming? = nil

    enum CodingKeys: String, CodingKey {
        case sessionID = "id"
        case startedAt = "sa"
        case terminalAt = "ta"
        case terminalReason = "tr"
        case terminalDisposition = "td"
        case startRefusalReason = "sr"
        case settingsRoute = "rt"
        case audioArmed = "aa"
        case audioSessionIsActive = "as"
        case locationArmed = "la"
        case segmentsProduced = "sp"
        case batteryLevelAtEnd = "bl"
        case batteryStateAtEnd = "bs"
        case lowPowerModeEnabledAtEnd = "lp"
        case thermalStateAtEnd = "th"
        case lastVerifiedAudioAt = "lv"
        case lastAudioCurrentTime = "ac"
        case zeroAudioCurrentTimeObservationCount = "zc"
        case lastObservedAt = "oa"
        case locationAdvisory = "lo"
        case persistenceAdvisory = "pe"
        case startTiming = "st"
    }

    init(
        sessionID: String,
        startedAt: Date,
        terminalAt: Date?,
        terminalReason: WatchCaptureTerminalReason?,
        terminalDisposition: WatchCaptureTerminalDisposition?,
        startRefusalReason: WatchCaptureStartRefusalReason?,
        settingsRoute: WatchCaptureSettingsRoute?,
        audioArmed: Bool,
        audioSessionIsActive: Bool,
        locationArmed: Bool,
        segmentsProduced: Int,
        batteryLevelAtEnd: Double?,
        batteryStateAtEnd: String?,
        lowPowerModeEnabledAtEnd: Bool?,
        thermalStateAtEnd: String?,
        lastVerifiedAudioAt: Date?,
        lastAudioCurrentTime: Double?,
        zeroAudioCurrentTimeObservationCount: Int?,
        lastObservedAt: Date? = nil,
        locationAdvisory: WatchCaptureLocationAdvisory?,
        persistenceAdvisory: WatchCapturePersistenceAdvisory?,
        startTiming: WatchCaptureStartTiming? = nil
    ) {
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.terminalAt = terminalAt
        self.terminalReason = terminalReason
        self.terminalDisposition = terminalDisposition
        self.startRefusalReason = startRefusalReason
        self.settingsRoute = settingsRoute
        self.audioArmed = audioArmed
        self.audioSessionIsActive = audioSessionIsActive
        self.locationArmed = locationArmed
        self.segmentsProduced = segmentsProduced
        self.batteryLevelAtEnd = batteryLevelAtEnd
        self.batteryStateAtEnd = batteryStateAtEnd
        self.lowPowerModeEnabledAtEnd = lowPowerModeEnabledAtEnd
        self.thermalStateAtEnd = thermalStateAtEnd
        self.lastVerifiedAudioAt = lastVerifiedAudioAt
        self.lastAudioCurrentTime = lastAudioCurrentTime
        self.zeroAudioCurrentTimeObservationCount = zeroAudioCurrentTimeObservationCount
        self.lastObservedAt = lastObservedAt
        self.locationAdvisory = locationAdvisory
        self.persistenceAdvisory = persistenceAdvisory
        self.startTiming = startTiming
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionID = try container.decode(String.self, forKey: .sessionID)
        self.startedAt = try container.decode(Date.self, forKey: .startedAt)
        self.terminalAt = try container.decodeIfPresent(Date.self, forKey: .terminalAt)
        self.terminalReason = try container.decodeIfPresent(WatchCaptureTerminalReason.self, forKey: .terminalReason)
        self.terminalDisposition = try container.decodeIfPresent(WatchCaptureTerminalDisposition.self, forKey: .terminalDisposition)
        // A refusal reason from a newer watch build reads as absent rather than failing the row.
        let startRefusalRawValue = try container.decodeIfPresent(String.self, forKey: .startRefusalReason)
        self.startRefusalReason = startRefusalRawValue.flatMap(WatchCaptureStartRefusalReason.init(rawValue:))
        let settingsRouteRawValue = try container.decodeIfPresent(String.self, forKey: .settingsRoute)
        self.settingsRoute = settingsRouteRawValue.flatMap(WatchCaptureSettingsRoute.init(rawValue:))
        self.audioArmed = try container.decode(Bool.self, forKey: .audioArmed)
        self.audioSessionIsActive = try container.decode(Bool.self, forKey: .audioSessionIsActive)
        self.locationArmed = try container.decode(Bool.self, forKey: .locationArmed)
        self.segmentsProduced = try container.decode(Int.self, forKey: .segmentsProduced)
        self.batteryLevelAtEnd = try container.decodeIfPresent(Double.self, forKey: .batteryLevelAtEnd)
        self.batteryStateAtEnd = try container.decodeIfPresent(String.self, forKey: .batteryStateAtEnd)
        self.lowPowerModeEnabledAtEnd = try container.decodeIfPresent(Bool.self, forKey: .lowPowerModeEnabledAtEnd)
        self.thermalStateAtEnd = try container.decodeIfPresent(String.self, forKey: .thermalStateAtEnd)
        self.lastVerifiedAudioAt = try container.decodeIfPresent(Date.self, forKey: .lastVerifiedAudioAt)
        self.lastAudioCurrentTime = try container.decodeIfPresent(Double.self, forKey: .lastAudioCurrentTime)
        self.zeroAudioCurrentTimeObservationCount = try container.decodeIfPresent(Int.self, forKey: .zeroAudioCurrentTimeObservationCount)
        self.lastObservedAt = try container.decodeIfPresent(Date.self, forKey: .lastObservedAt)
        self.locationAdvisory = try container.decodeIfPresent(WatchCaptureLocationAdvisory.self, forKey: .locationAdvisory)
        self.persistenceAdvisory = try container.decodeIfPresent(WatchCapturePersistenceAdvisory.self, forKey: .persistenceAdvisory)
        self.startTiming = try container.decodeIfPresent(WatchCaptureStartTiming.self, forKey: .startTiming)
    }

    var isComplete: Bool {
        self.terminalAt != nil || self.startRefusalReason != nil
    }
}

nonisolated struct WatchCaptureSessionHistoryCounter: Codable, Equatable, Sendable {
    let epoch: String
    let lifetimeSessionsStarted: Int
}

nonisolated enum WatchCaptureSessionHistoryReadResult: Equatable, Sendable {
    case available([WatchCaptureSessionHistoryEntry])
    case unreadable
}
