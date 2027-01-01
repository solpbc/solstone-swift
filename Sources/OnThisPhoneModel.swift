// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum OnThisPhoneSourceKind: Hashable, Sendable {
    case audio
    case location
    case screencast
    case share
    case calendar
    case obsidian

    var accessibilityID: String {
        switch self {
        case .audio:
            "audio"
        case .location:
            "location"
        case .screencast:
            "screencast"
        case .share:
            "share"
        case .calendar:
            "calendar"
        case .obsidian:
            "obsidian"
        }
    }
}

nonisolated enum OnThisPhoneAudioSource: Equatable, Sendable {
    case watch

    init?(sourceType: String) {
        switch sourceType {
        case "watch-audio":
            self = .watch
        default:
            return nil
        }
    }

    init?(idPrefix: String) {
        switch idPrefix {
        case "watch":
            self = .watch
        default:
            return nil
        }
    }

    var idPrefix: String {
        switch self {
        case .watch:
            "watch"
        }
    }

    var sourceLabel: String {
        switch self {
        case .watch:
            SourceVocabulary.onThisPhoneWatchAudioSourceLabel
        }
    }
}

nonisolated enum OnThisPhoneSendState: Equatable, Sendable {
    case savedOnThisPhone
    case sending
    case inYourJournal
    /// Saved in the journal, which is holding it until the owner previews and confirms it there.
    case readyToReview
    /// The journal let its waiting copy go before the owner reviewed it. This device still has the file.
    case reviewExpired
    case needsAttention

    var label: String {
        switch self {
        case .savedOnThisPhone:
            SourceVocabulary.sendStateSaved
        case .sending:
            SourceVocabulary.sendStateSending
        case .inYourJournal:
            SourceVocabulary.shareDeliveredProgress
        case .readyToReview:
            AppStrings.ios_app_importtilereadytoreview()
        case .reviewExpired:
            AppStrings.ios_app_importexpired()
        case .needsAttention:
            SourceVocabulary.needsAttention
        }
    }

    var stateID: String {
        switch self {
        case .savedOnThisPhone:
            "savedOnThisPhone"
        case .sending:
            "sending"
        case .inYourJournal:
            "inYourJournal"
        case .readyToReview:
            "readyToReview"
        case .reviewExpired:
            "reviewExpired"
        case .needsAttention:
            "needsAttention"
        }
    }

    static let summaryOrder: [OnThisPhoneSendState] = [
        .savedOnThisPhone,
        .sending,
        .inYourJournal,
        .readyToReview,
        .reviewExpired,
        .needsAttention,
    ]
}

nonisolated enum OnThisPhoneLocation: Equatable, Sendable {
    case pending
    case failed
    case delivered
}

nonisolated enum OnThisPhoneMobileSegmentFacet: String, Equatable, Sendable {
    case audio
    case location
    case screencast
}

nonisolated func onThisPhoneSendState(
    location: OnThisPhoneLocation,
    canRetry: Bool,
    isActivelyUploading: Bool
) -> OnThisPhoneSendState {
    switch location {
    case .delivered:
        .inYourJournal
    case .failed:
        canRetry ? .savedOnThisPhone : .needsAttention
    case .pending:
        isActivelyUploading ? .sending : .savedOnThisPhone
    }
}

nonisolated struct OnThisPhoneItem: Identifiable, Sendable, Equatable {
    let id: String
    let dropGroupID: String?
    let sourceKind: OnThisPhoneSourceKind
    private(set) var sendState: OnThisPhoneSendState
    let contentType: String?
    let filename: String?
    let bytes: Int64?
    let originApp: String?
    let basis: String?
    let itemTime: Date?
    let targetJournal: String?
    let stream: String?
    let day: String?
    let segment: String?
    let deliveredAt: Date?
    let rawFileURL: URL?
    let audioDurationS: Double?
    let locationFixCount: Int?
    let itemCount: Int?
    let vaultName: String?
    private(set) var failureReason: String?
    private(set) var failureAttemptCount: Int?
    let sourceLabel: String?
    private(set) var retryAvailable: Bool
    let lastAttemptAt: Date?
    /// The journal turned this away and it is not sent again on every reconnect: the transfer
    /// engine's own decision, carried through unchanged.
    let refusalPaced: Bool
    /// Nothing sends it again on this journal until the owner asks.
    let startsOnlyWithOwner: Bool
    /// It needs attention only because the journal can't take anything right now, or not from this device.
    let waitingOnJournal: Bool
    /// Validated ASCII `YYYYMMDD_HHMMSS` journal import ID for share items, when known.
    let importID: String?
    /// What the journal asked the owner to review, for a `.readyToReview` item.
    let importPreviewKind: String?

    init(
        id: String,
        dropGroupID: String? = nil,
        sourceKind: OnThisPhoneSourceKind,
        sendState: OnThisPhoneSendState,
        contentType: String?,
        filename: String?,
        bytes: Int64?,
        originApp: String?,
        basis: String?,
        itemTime: Date?,
        targetJournal: String?,
        stream: String?,
        day: String?,
        segment: String?,
        deliveredAt: Date?,
        rawFileURL: URL?,
        audioDurationS: Double? = nil,
        locationFixCount: Int? = nil,
        itemCount: Int? = nil,
        vaultName: String? = nil,
        failureReason: String? = nil,
        failureAttemptCount: Int? = nil,
        sourceLabel: String? = nil,
        retryAvailable: Bool = false,
        lastAttemptAt: Date? = nil,
        refusalPaced: Bool = false,
        startsOnlyWithOwner: Bool = false,
        waitingOnJournal: Bool = false,
        importID: String? = nil,
        importPreviewKind: String? = nil
    ) {
        self.id = id
        self.dropGroupID = dropGroupID
        self.sourceKind = sourceKind
        self.sendState = sendState
        self.contentType = contentType
        self.filename = filename
        self.bytes = bytes
        self.originApp = originApp
        self.basis = basis
        self.itemTime = itemTime
        self.targetJournal = targetJournal
        self.stream = stream
        self.day = day
        self.segment = segment
        self.deliveredAt = deliveredAt
        self.rawFileURL = rawFileURL
        self.audioDurationS = audioDurationS
        self.locationFixCount = locationFixCount
        self.itemCount = itemCount
        self.vaultName = vaultName
        self.failureReason = failureReason
        self.failureAttemptCount = failureAttemptCount
        self.sourceLabel = sourceLabel
        self.retryAvailable = retryAvailable
        self.lastAttemptAt = lastAttemptAt
        self.refusalPaced = refusalPaced
        self.startsOnlyWithOwner = startsOnlyWithOwner
        self.waitingOnJournal = waitingOnJournal
        self.importID = ShareImportID.validated(importID)
        self.importPreviewKind = importPreviewKind
    }

    /// What a drop of this row removes. Rows of one stretch share it, and so do a stretch before and after it
    /// moves into the queue. Nil for a row that can't be dropped.
    var dropID: UUID? {
        OnThisPhoneItemID(sourceKind: self.sourceKind, id: self.id)?.dropID
    }

    /// Whether this is only waiting to go into the journal. One with a problem of its own isn't, and the row or
    /// its page says so.
    var isWaitingToSend: Bool {
        switch self.sendState {
        case .savedOnThisPhone, .sending:
            !self.retryAvailable
        case .needsAttention:
            self.waitingOnJournal
        case .inYourJournal, .readyToReview, .reviewExpired:
            false
        }
    }

    /// Whether the owner can drop this row here. What is waiting goes into the journal, and is removed there.
    var canDrop: Bool {
        self.dropID != nil && !self.isWaitingToSend
    }

    /// Sending it again would get the same answer, so it isn't on its way into the journal.
    var isStoppedForGood: Bool {
        self.sendState == .needsAttention && !self.retryAvailable
    }

    /// The same item once it has left, for a page still open on it. What last went wrong with it is over.
    func left(forJournal: Bool) -> OnThisPhoneItem {
        var item = self
        if forJournal { item.sendState = .inYourJournal }
        item.retryAvailable = false
        item.failureReason = nil
        item.failureAttemptCount = nil
        return item
    }

    /// The kinds a drop of this row takes, its own included, in the order they are named.
    func dropKinds(among items: [OnThisPhoneItem]) -> [OnThisPhoneSourceKind] {
        guard let dropID = self.dropID else { return [self.sourceKind] }
        let kinds = Set(items.filter { $0.dropID == dropID }.map(\.sourceKind)).union([self.sourceKind])
        return [OnThisPhoneSourceKind.audio, .location, .screencast, .share].filter { kinds.contains($0) }
    }

    var hasLocalRaw: Bool {
        self.rawFileURL != nil
    }

    var rowTimestampText: String {
        (self.itemTime ?? self.deliveredAt)?.formatted(date: .omitted, time: .shortened).latinDigits ?? ""
    }

    private static func groupedCount(_ value: Int, locale: Locale) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value))?.latinDigits ?? String(value)
    }

    func countLabel(locale: Locale = .current) -> String? {
        guard let count = self.itemCount, count > 0 else { return nil }
        let display = Self.groupedCount(count, locale: locale)
        switch self.sourceKind {
        case .calendar:
            return AppStrings.ios_intake_count_events(count, display)
        case .obsidian:
            return AppStrings.ios_intake_count_notes(count, display)
        case .audio, .location, .screencast, .share:
            return nil
        }
    }

    var trimmedVaultName: String? {
        guard let trimmed = self.vaultName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    var rowDescriptorText: String {
        switch self.sourceKind {
        case .audio:
            let base = Self.formattedDuration(self.audioDurationS)
                ?? self.filename
                ?? SourceVocabulary.notProvided
            if self.sendState == .needsAttention, self.retryAvailable {
                return AppStrings.ios_frame_onthisphonemodel_n230("\(base)", "\(SourceVocabulary.onThisPhoneFailureRowHint)")
            }
            return base
        case .location:
            return self.locationFixCount.map {
                SourceVocabulary.onThisPhoneLocationRowLabel(count: $0)
            } ?? SourceVocabulary.notProvided
        case .screencast:
            return self.filename ?? SourceVocabulary.notProvided
        case .share:
            return self.filename ?? SourceVocabulary.notProvided
        case .calendar:
            return self.countLabel() ?? ""
        case .obsidian:
            return self.countLabel() ?? self.trimmedVaultName ?? ""
        }
    }

    /// What the notices call a drop that takes `kinds`.
    func dropDescriptor(kinds: [OnThisPhoneSourceKind]) -> String {
        if kinds.count > 1 { return self.withTime(SourceVocabulary.onThisPhoneDropKinds(kinds)) }
        switch self.sourceKind {
        case .audio:
            return Self.formattedDuration(self.audioDurationS).map(SourceVocabulary.onThisPhoneDropAudioDescriptor(duration:))
                ?? self.withTime(SourceVocabulary.onThisPhoneDropKinds([.audio]))
        case .location:
            return self.locationFixCount.map(SourceVocabulary.onThisPhoneDropLocationDescriptor(count:))
                ?? self.withTime(SourceVocabulary.onThisPhoneDropKinds([.location]))
        case .screencast:
            return SourceVocabulary.onThisPhoneDropScreencastDescriptor
        case .share:
            return self.filename ?? SourceVocabulary.notProvided
        case .calendar:
            return self.countLabel() ?? self.withTime(SourceVocabulary.onThisPhoneSourceName(for: .calendar))
        case .obsidian:
            return self.countLabel() ?? self.withTime(SourceVocabulary.onThisPhoneSourceName(for: .obsidian))
        }
    }

    private func withTime(_ name: String) -> String {
        let time = self.rowTimestampText
        return time.isEmpty ? name : AppStrings.ios_frame_onthisphonemodel_n230(name, time)
    }

    var voiceOverText: String {
        let sourceLabel = self.audioSource?.sourceLabel
            ?? SourceVocabulary.onThisPhoneSourceName(for: self.sourceKind)
        return AppStrings.ios_item_spoken(sourceLabel, self.rowPayloadText, self.sendState.label)
    }

    var audioSource: OnThisPhoneAudioSource? {
        guard let itemID = OnThisPhoneItemID(
            sourceKind: self.sourceKind,
            id: self.id
        ) else {
            return nil
        }
        switch itemID {
        case .transfer(itemID: _, source: let source):
            return source
        case .share, .mobileSegment, .mobileSegmentTransfer, .calendarTransfer, .obsidianTransfer:
            return nil
        }
    }

    var audioSourceBadgeLabel: String? {
        switch self.audioSource {
        case .some(.watch):
            SourceVocabulary.onThisPhoneWatchAudioSourceLabel
        case .none:
            nil
        }
    }

    var rowPayloadText: String {
        switch self.sourceKind {
        case .audio:
            return Self.formattedDuration(self.audioDurationS)
                ?? self.filename
                ?? SourceVocabulary.notProvided
        case .location:
            let countText = self.locationFixCount.map {
                SourceVocabulary.onThisPhoneLocationRowLabel(count: $0)
            } ?? SourceVocabulary.notProvided
            guard let itemTime else { return countText }
            return AppStrings.ios_frame_onthisphonemodel_n230("\(countText)", itemTime.formatted().latinDigits)
        case .screencast:
            return self.filename ?? SourceVocabulary.notProvided
        case .share:
            return self.filename ?? SourceVocabulary.notProvided
        case .calendar:
            return self.countLabel() ?? self.rowTimestampText
        case .obsidian:
            return self.countLabel() ?? self.trimmedVaultName ?? self.rowTimestampText
        }
    }

    /// Total for every `Double`: NaN, an infinity, or a value whose rounding does not fit in
    /// `Int` returns `nil` rather than trapping. Durations come from stored metadata and from
    /// segment keys a journal sends, so none of them is trusted to be in range.
    static func formattedDuration(_ duration: Double?) -> String? {
        guard let duration, duration.isFinite,
              let wholeSeconds = Int(exactly: duration.rounded())
        else { return nil }
        let totalSeconds = max(wholeSeconds, 0)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if minutes > 0 {
            return AppStrings.ios_app_formattedduration_native("\(minutes)", "\(seconds)")
        }
        return "\(seconds)s"
    }
}

nonisolated enum OnThisPhoneSourceResult: Equatable, Sendable {
    case loaded(items: [OnThisPhoneItem])
    case failed

    var count: Int? {
        switch self {
        case .loaded(let items):
            items.count
        case .failed:
            nil
        }
    }

    var items: [OnThisPhoneItem] {
        switch self {
        case .loaded(let items):
            items
        case .failed:
            []
        }
    }
}

nonisolated struct OnThisPhoneSourceSnapshot: Equatable, Sendable {
    let sourceKind: OnThisPhoneSourceKind
    let result: OnThisPhoneSourceResult
}

nonisolated struct OnThisPhoneAggregateSnapshot: Equatable, Sendable {
    let sources: [OnThisPhoneSourceSnapshot]
    let items: [OnThisPhoneItem]

    func filteringOutPending(_ pendingIDs: Set<UUID>) -> OnThisPhoneAggregateSnapshot {
        guard !pendingIDs.isEmpty else { return self }

        func isPending(_ item: OnThisPhoneItem) -> Bool {
            item.dropID.map { pendingIDs.contains($0) } == true
        }

        let filteredSources = self.sources.map { source in
            switch source.result {
            case .loaded(let items):
                OnThisPhoneSourceSnapshot(
                    sourceKind: source.sourceKind,
                    result: .loaded(items: items.filter { !isPending($0) })
                )
            case .failed:
                source
            }
        }

        return OnThisPhoneAggregateSnapshot(
            sources: filteredSources,
            items: self.items.filter { !isPending($0) }
        )
    }

    var sendStateSummary: [OnThisPhoneSendStateSummary] {
        OnThisPhoneSendState.summaryOrder.compactMap { state in
            let count = self.items.filter { $0.sendState == state }.count
            guard count > 0 else { return nil }
            return OnThisPhoneSendStateSummary(sendState: state, count: count)
        }
    }

    var failedSourceCount: Int {
        self.sources.filter { source in
            if case .failed = source.result {
                return true
            }
            return false
        }.count
    }
}

nonisolated struct OnThisPhoneSendStateSummary: Identifiable, Sendable, Equatable {
    let sendState: OnThisPhoneSendState
    let count: Int

    var id: String {
        self.sendState.stateID
    }
}

nonisolated enum OnThisPhoneItemSort {
    static func newestFirst(_ items: [OnThisPhoneItem]) -> [OnThisPhoneItem] {
        items.sorted { lhs, rhs in
            let lhsTime = self.timestamp(for: lhs)
            let rhsTime = self.timestamp(for: rhs)
            if lhsTime != rhsTime {
                return lhsTime > rhsTime
            }
            return lhs.id < rhs.id
        }
    }

    static func timestamp(for item: OnThisPhoneItem) -> Date {
        item.deliveredAt ?? item.itemTime ?? .distantPast
    }
}

nonisolated enum OnThisPhoneItemID: Equatable, Sendable {
    case share(UUID)
    case mobileSegment(segmentID: UUID, facet: OnThisPhoneMobileSegmentFacet)
    case transfer(itemID: UUID, source: OnThisPhoneAudioSource)
    case mobileSegmentTransfer(itemID: UUID, facet: OnThisPhoneMobileSegmentFacet)
    case calendarTransfer(UUID)
    case obsidianTransfer(UUID)

    init?(sourceKind: OnThisPhoneSourceKind, id: String) {
        switch sourceKind {
        case .calendar:
            let prefix = "transfer:\(ObserverAudioTransferSource.calendar):"
            guard id.hasPrefix(prefix), let itemID = UUID(uuidString: String(id.dropFirst(prefix.count))) else {
                return nil
            }
            self = .calendarTransfer(itemID)
        case .obsidian:
            let prefix = "transfer:obsidian:"
            guard id.hasPrefix(prefix), let itemID = UUID(uuidString: String(id.dropFirst(prefix.count))) else {
                return nil
            }
            self = .obsidianTransfer(itemID)
        case .share:
            guard let itemID = UUID(uuidString: id) else { return nil }
            self = .share(itemID)
        case .audio:
            if let mobile = Self.mobileSegmentID(from: id) {
                self = mobile
                return
            }
            if let transfer = Self.mobileSegmentTransferID(from: id) {
                self = transfer
                return
            }
            if let transfer = Self.transferID(from: id) {
                self = transfer
                return
            }
            return nil
        case .location, .screencast:
            if let mobile = Self.mobileSegmentID(from: id) {
                self = mobile
                return
            }
            if let transfer = Self.mobileSegmentTransferID(from: id) {
                self = transfer
                return
            }
            return nil
        }
    }

    /// Calendar events and Obsidian notes aren't removed one by one. They wait until the journal has them, or their
    /// source is switched off.
    var dropID: UUID? {
        switch self {
        case .share(let id), .mobileSegment(let id, _), .transfer(let id, _), .mobileSegmentTransfer(let id, _):
            id
        case .calendarTransfer, .obsidianTransfer:
            nil
        }
    }

    static func transferIDString(itemID: UUID, source: OnThisPhoneAudioSource) -> String {
        "transfer:\(source.idPrefix):\(itemID.uuidString)"
    }

    static func calendarTransferIDString(itemID: UUID) -> String {
        "transfer:\(ObserverAudioTransferSource.calendar):\(itemID.uuidString)"
    }

    static func obsidianTransferIDString(itemID: UUID) -> String {
        "transfer:obsidian:\(itemID.uuidString)"
    }

    static func mobileSegmentTransferIDString(itemID: UUID, facet: OnThisPhoneMobileSegmentFacet) -> String {
        "transfer:\(ObserverAudioTransferSource.mobileSegment):\(itemID.uuidString):\(facet.rawValue)"
    }

    static func mobileSegmentTransferDropGroupID(itemID: UUID) -> String {
        "transfer:\(ObserverAudioTransferSource.mobileSegment):\(itemID.uuidString)"
    }

    private static func transferID(from id: String) -> OnThisPhoneItemID? {
        let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0] == "transfer",
              let source = OnThisPhoneAudioSource(idPrefix: String(parts[1])),
              let itemID = UUID(uuidString: String(parts[2]))
        else {
            return nil
        }
        return .transfer(itemID: itemID, source: source)
    }

    private static func mobileSegmentTransferID(from id: String) -> OnThisPhoneItemID? {
        let parts = id.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts[0] == "transfer",
              parts[1] == Substring(ObserverAudioTransferSource.mobileSegment),
              let itemID = UUID(uuidString: String(parts[2])),
              let facet = OnThisPhoneMobileSegmentFacet(rawValue: String(parts[3]))
        else {
            return nil
        }
        return .mobileSegmentTransfer(itemID: itemID, facet: facet)
    }

    private static func mobileSegmentID(from id: String) -> OnThisPhoneItemID? {
        let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0] == "mobile-segment",
              let segmentID = UUID(uuidString: String(parts[1])),
              let facet = OnThisPhoneMobileSegmentFacet(rawValue: String(parts[2]))
        else {
            return nil
        }
        return .mobileSegment(segmentID: segmentID, facet: facet)
    }
}

nonisolated enum OnThisPhoneBacklogNudge {
    static func shouldShow(items: [OnThisPhoneItem], now: Date) -> Bool {
        guard items.count > 50 else { return false }
        // Prefer the item's local time; deliveredAt is a fallback for delivered share ledger entries.
        let itemTimes = items.compactMap { item in
            item.itemTime ?? item.deliveredAt
        }
        guard let oldest = itemTimes.min() else { return false }
        return oldest < now.addingTimeInterval(-7 * 24 * 60 * 60)
    }
}
