// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum TransferManifestSchema {
    static let current = "solstone.transfer.item/1"
}

nonisolated struct TransferManifest: Codable, Equatable, Sendable {
    var schemaVersion: String
    var itemID: UUID
    var source: String
    var createdAt: Date
    var priority: TransferPriorityInputs
    var payloadParts: [TransferPayloadPartDescriptor]
    var endpoint: TransferEndpointDescriptor
    var observerIngest: TransferObserverIngestMetadata?
    var meta: JSONValue
    var diskState: TransferDiskState
    var nextAttemptAt: Date?
    var saveThenStart: TransferSaveThenStartState?
    var attention: TransferAttentionInfo?
    var appVersion: String?
    var retryCount: Int
    var lastRetriedAt: Date?

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case itemID
        case source
        case createdAt
        case priority
        case payloadParts
        case endpoint
        case observerIngest
        case meta
        case diskState
        case nextAttemptAt
        case saveThenStart
        case attention
        case appVersion
        case retryCount
        case lastRetriedAt
    }

    init(
        schemaVersion: String = TransferManifestSchema.current,
        itemID: UUID,
        source: String,
        createdAt: Date,
        priority: TransferPriorityInputs,
        payloadParts: [TransferPayloadPartDescriptor],
        endpoint: TransferEndpointDescriptor,
        observerIngest: TransferObserverIngestMetadata? = nil,
        meta: JSONValue = .object([:]),
        diskState: TransferDiskState = .queued,
        nextAttemptAt: Date? = nil,
        saveThenStart: TransferSaveThenStartState? = nil,
        attention: TransferAttentionInfo? = nil,
        appVersion: String? = nil,
        retryCount: Int = 0,
        lastRetriedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.itemID = itemID
        self.source = source
        self.createdAt = createdAt
        self.priority = priority
        self.payloadParts = payloadParts
        self.endpoint = endpoint
        self.observerIngest = observerIngest
        self.meta = meta
        self.diskState = diskState
        self.nextAttemptAt = nextAttemptAt
        self.saveThenStart = saveThenStart
        self.attention = attention
        self.appVersion = appVersion
        self.retryCount = retryCount
        self.lastRetriedAt = lastRetriedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(String.self, forKey: .schemaVersion)
        self.itemID = try container.decode(UUID.self, forKey: .itemID)
        self.source = try container.decode(String.self, forKey: .source)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.priority = try container.decode(TransferPriorityInputs.self, forKey: .priority)
        self.payloadParts = try container.decode([TransferPayloadPartDescriptor].self, forKey: .payloadParts)
        self.endpoint = try container.decode(TransferEndpointDescriptor.self, forKey: .endpoint)
        self.observerIngest = try container.decodeIfPresent(TransferObserverIngestMetadata.self, forKey: .observerIngest)
        self.meta = try container.decode(JSONValue.self, forKey: .meta)
        self.diskState = try container.decode(TransferDiskState.self, forKey: .diskState)
        self.nextAttemptAt = try container.decodeIfPresent(Date.self, forKey: .nextAttemptAt)
        self.saveThenStart = try container.decodeIfPresent(TransferSaveThenStartState.self, forKey: .saveThenStart)
        self.attention = try container.decodeIfPresent(TransferAttentionInfo.self, forKey: .attention)
        self.appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion)
        self.retryCount = try container.decodeIfPresent(Int.self, forKey: .retryCount) ?? 0
        self.lastRetriedAt = try container.decodeIfPresent(Date.self, forKey: .lastRetriedAt)
    }

    /// Grouping key for per-source Transfer status. Producers set
    /// `priority.sourceKey` equal to `source`; an empty priority source key
    /// falls back to `source`.
    var sourceKey: String {
        self.priority.sourceKey.isEmpty ? self.source : self.priority.sourceKey
    }

    /// The id the source keeps its own copy under, where that isn't the item's id.
    var producerID: UUID? {
        switch self.sourceKey {
        case ObserverAudioTransferSource.watch: self.observerIngest?.sessionID
        case ObserverAudioTransferSource.mobileSegment: self.observerIngest?.segmentID
        default: nil
        }
    }

    /// A Garmin clip's id says which clip it is, so a fuller copy of the same clip comes under the same id. Every
    /// other id means one thing only.
    var idNamesItsContent: Bool {
        self.observerIngest?.platform != "garmin"
    }

    func replacingDiskState(_ state: TransferDiskState) -> TransferManifest {
        var copy = self
        copy.diskState = state
        return copy
    }

    func replacingNextAttemptAt(_ date: Date?) -> TransferManifest {
        var copy = self
        copy.nextAttemptAt = date
        return copy
    }

    func validated(for state: TransferDiskState) throws -> TransferManifest {
        let manifest = try self.validatedForScan()
        guard manifest.diskState == state else {
            throw TransferManifestError.stateMismatch(expected: state, actual: manifest.diskState)
        }
        return manifest
    }

    func validatedForScan(expectedDiskState: TransferDiskState? = nil) throws -> TransferManifest {
        guard self.schemaVersion == TransferManifestSchema.current else {
            throw TransferManifestError.unsupportedSchema(self.schemaVersion)
        }
        guard !self.payloadParts.isEmpty
                || (self.diskState == .attention && expectedDiskState != .queued)
        else {
            throw TransferManifestError.emptyPayload
        }
        return self
    }
}

/// `meta.screenshot` on one observer ingest. Absent for every other source, and then the key
/// is not on the wire.
nonisolated struct TransferScreenshotMeta: Codable, Equatable, Sendable {
    var v: Int
    var capturedAt: String
    var takenFrom: String

    enum CodingKeys: String, CodingKey {
        case v
        case capturedAt = "captured_at"
        case takenFrom = "taken_from"
    }
}

/// `meta.photo` on one library photo copy. Absent for every other source, and then the key is
/// not on the wire. `cloudID` is sent only when the library has one; `senderOriginalSHA256` is
/// sent only when an unmodified original digest was already accessible on device.
nonisolated struct TransferPhotoMeta: Codable, Equatable, Sendable {
    var v: Int
    var assetID: String
    var cloudID: String?
    var senderOriginalSHA256: String?

    init(
        v: Int,
        assetID: String,
        cloudID: String?,
        senderOriginalSHA256: String? = nil
    ) {
        self.v = v
        self.assetID = assetID
        self.cloudID = cloudID
        self.senderOriginalSHA256 = senderOriginalSHA256
    }

    enum CodingKeys: String, CodingKey {
        case v
        case assetID = "asset_id"
        case cloudID = "cloud_id"
        case senderOriginalSHA256 = "sender_original_sha256"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.v = try container.decode(Int.self, forKey: .v)
        self.assetID = try container.decode(String.self, forKey: .assetID)
        self.cloudID = try container.decodeIfPresent(String.self, forKey: .cloudID)
        self.senderOriginalSHA256 = try container.decodeIfPresent(String.self, forKey: .senderOriginalSHA256)
    }
}

nonisolated struct TransferObserverIngestMetadata: Codable, Equatable, Sendable {
    var platform: String
    var segment: String
    var day: String
    var startedAt: Date
    var durationS: TimeInterval
    var sources: [String]
    var chunkIndex: Int?
    var sessionID: UUID?
    var modeRawValue: String?
    var segmentID: UUID?
    var batteryLevel: Double?
    var batteryState: String?
    var lowPowerMode: Bool?
    var powerSampledAt: Date?
    /// The wire format used for this persisted observer ingest item. `nil`
    /// marks a v2 persisted item.
    var ingestProtocolVersion: Int?
    var tz: String?
    var utcOffsetSeconds: Int?
    var screenshot: TransferScreenshotMeta?
    var photo: TransferPhotoMeta?
    /// The segment name this item was stored under before the spool rewrote it into the form the
    /// wire takes (a 12-hour clock written by an older build). Phone only: the request body
    /// builder copies the wire fields one by one and never reads this. `nil` for every item that
    /// was not rewritten, and then the key is not encoded at all.
    var segmentRepairedFrom: String?

    init(
        platform: String = "ios",
        segment: String,
        day: String,
        startedAt: Date,
        durationS: TimeInterval,
        sources: [String],
        chunkIndex: Int? = nil,
        sessionID: UUID? = nil,
        modeRawValue: String? = nil,
        segmentID: UUID? = nil,
        batteryLevel: Double? = nil,
        batteryState: String? = nil,
        lowPowerMode: Bool? = nil,
        powerSampledAt: Date? = nil,
        ingestProtocolVersion: Int? = nil,
        tz: String? = nil,
        utcOffsetSeconds: Int? = nil,
        screenshot: TransferScreenshotMeta? = nil,
        photo: TransferPhotoMeta? = nil,
        segmentRepairedFrom: String? = nil
    ) {
        self.platform = platform
        self.segment = segment
        self.day = day
        self.startedAt = startedAt
        self.durationS = durationS
        self.sources = sources
        self.chunkIndex = chunkIndex
        self.sessionID = sessionID
        self.modeRawValue = modeRawValue
        self.segmentID = segmentID
        self.batteryLevel = batteryLevel
        self.batteryState = batteryState
        self.lowPowerMode = lowPowerMode
        self.powerSampledAt = powerSampledAt
        self.ingestProtocolVersion = ingestProtocolVersion
        self.tz = tz
        self.utcOffsetSeconds = utcOffsetSeconds
        self.screenshot = screenshot
        self.photo = photo
        self.segmentRepairedFrom = segmentRepairedFrom
    }
}

nonisolated enum TransferManifestError: Error, Equatable, Sendable {
    case unsupportedSchema(String)
    case stateMismatch(expected: TransferDiskState, actual: TransferDiskState)
    case emptyPayload
    case invalidRelativePath(String)
    case missingPayload(String)
}

nonisolated struct TransferPriorityInputs: Codable, Equatable, Sendable {
    var basePriority: TransferBasePriority
    /// Grouping key for per-source Transfer status. Producers set this equal to
    /// `TransferManifest.source`.
    var sourceKey: String
    var userInitiated: Bool

    init(
        basePriority: TransferBasePriority = .normal,
        sourceKey: String,
        userInitiated: Bool = false
    ) {
        self.basePriority = basePriority
        self.sourceKey = sourceKey
        self.userInitiated = userInitiated
    }
}

nonisolated enum TransferBasePriority: String, Codable, Equatable, Sendable, Comparable, CaseIterable {
    case high
    case normal
    case low

    private var rank: Int {
        switch self {
        case .high: 0
        case .normal: 1
        case .low: 2
        }
    }

    static func < (lhs: TransferBasePriority, rhs: TransferBasePriority) -> Bool {
        lhs.rank < rhs.rank
    }
}

nonisolated struct TransferPayloadPartDescriptor: Codable, Equatable, Sendable {
    var partID: String
    var kind: TransferPayloadKind
    var relativePath: String
    var filename: String
    var contentType: String
    var byteCount: Int?
    var contentHash: String?
    var requiredForDispatch: Bool

    init(
        partID: String,
        kind: TransferPayloadKind,
        relativePath: String,
        filename: String,
        contentType: String,
        byteCount: Int? = nil,
        contentHash: String? = nil,
        requiredForDispatch: Bool = true
    ) {
        self.partID = partID
        self.kind = kind
        self.relativePath = relativePath
        self.filename = filename
        self.contentType = contentType
        self.byteCount = byteCount
        self.contentHash = contentHash
        self.requiredForDispatch = requiredForDispatch
    }
}

nonisolated enum TransferPayloadKind: String, Codable, Equatable, Sendable {
    case audio
    case location
    case screen
    case file
    case text
}

nonisolated struct TransferEndpointDescriptor: Codable, Equatable, Sendable {
    var destinationKind: TransferDestinationKind
    var path: String
    var startPath: String?
    var destination: String?

    init(
        destinationKind: TransferDestinationKind,
        path: String,
        startPath: String? = nil,
        destination: String? = nil
    ) {
        self.destinationKind = destinationKind
        self.path = path
        self.startPath = startPath
        self.destination = destination
    }
}

nonisolated enum TransferDestinationKind: String, Codable, Equatable, Sendable {
    case glow
    case observerIngest = "observer_ingest"
    case saveThenStart = "save_then_start"
}

nonisolated enum TransferDiskState: String, Codable, Equatable, Sendable {
    case queued
    case attention
}

nonisolated enum TransferImportReviewState: String, Codable, Equatable, Sendable {
    case readyToReview = "ready_to_review"
    case reviewExpired = "review_expired"
}

nonisolated enum TransferResumablePhase: String, Codable, Equatable, Sendable {
    case sending
    case paused
    case checking
}

nonisolated struct TransferResumableUploadState: Codable, Equatable, Sendable {
    var uploadID: String?
    var remoteOffset: Int64
    var totalBytes: Int64
    var chunkBytes: Int?
    var interruptedChunkBytes: Int?
    var uploadInstanceID: String?
    var wholeFileSHA256: String?
    var phase: TransferResumablePhase
    var expiresAt: String?

    init(
        uploadID: String? = nil,
        remoteOffset: Int64 = 0,
        totalBytes: Int64,
        chunkBytes: Int? = nil,
        uploadInstanceID: String? = nil,
        wholeFileSHA256: String? = nil,
        phase: TransferResumablePhase = .sending,
        expiresAt: String? = nil
    ) {
        self.uploadID = uploadID
        self.remoteOffset = remoteOffset
        self.totalBytes = totalBytes
        self.chunkBytes = chunkBytes
        self.uploadInstanceID = uploadInstanceID
        self.wholeFileSHA256 = wholeFileSHA256
        self.phase = phase
        self.expiresAt = expiresAt
    }
}

nonisolated struct TransferSaveThenStartState: Codable, Equatable, Sendable {
    var phase: TransferSaveThenStartPhase
    var savedPath: String?
    var savedTimestamp: String?
    var savedInstanceID: String?
    var recommendedAction: String?
    var serverSource: String?
    var lastStartReasonCode: String?
    var resumable: TransferResumableUploadState?

    init(
        phase: TransferSaveThenStartPhase,
        savedPath: String? = nil,
        savedTimestamp: String? = nil,
        savedInstanceID: String? = nil,
        recommendedAction: String? = nil,
        serverSource: String? = nil,
        lastStartReasonCode: String? = nil,
        resumable: TransferResumableUploadState? = nil
    ) {
        self.phase = phase
        self.savedPath = savedPath
        self.savedTimestamp = savedTimestamp
        self.savedInstanceID = savedInstanceID
        self.recommendedAction = recommendedAction
        self.serverSource = serverSource
        self.lastStartReasonCode = lastStartReasonCode
        self.resumable = resumable
    }
}

nonisolated enum TransferSaveThenStartPhase: String, Codable, Equatable, Sendable {
    case savePending = "save_pending"
    case startPending = "start_pending"
}

nonisolated enum TransferRecommendedAction: String, Codable, Equatable, Sendable {
    case start
    case doNotStart = "do_not_start"
}

nonisolated struct TransferAttentionInfo: Codable, Equatable, Sendable {
    var reason: String
    var shortDetail: String
    var movedAt: Date
    /// The journal's own `reason_code` for a refusal, exactly as the journal sent it (bounded).
    /// Only the code is kept: the journal's `detail` text is never stored, because some details
    /// carry device identifiers or forwarded library errors. `nil` for every other attention
    /// reason, and for records stored before this field existed.
    var journalReasonCode: String?
    /// Present only for a settled refusal, one the journal gave from the item's own envelope,
    /// and for a large file the journal had no room for. Decided when the refusal was received. It records what the refusal was made under, and
    /// while all of it still holds the round on each new connection skips the item for a day.
    /// `nil` for every other attention, and for refusals stored before this field existed.
    var refusedUnder: TransferRefusalConditions?
    /// Non-nil when a saved import is waiting for owner preview & confirmation in the journal
    /// (`.readyToReview`) or when that staged copy expired (`.reviewExpired`).
    var importReviewState: TransferImportReviewState?
    /// The `kind` returned with `409 import_preview_required` (e.g. `body_confirmation_required`, `plan_failed`).
    var importPreviewKind: String?
    /// Validated ASCII `YYYYMMDD_HHMMSS` journal import ID when known.
    var importID: String?
    /// Journal instance ID where the waiting copy was saved, used to scope reconciliation safely.
    var savedInstanceID: String?
    /// Explicit retryability hint for journal refusals. `nil` falls back to default attention retryability.
    var retryable: Bool?

    enum CodingKeys: String, CodingKey {
        case reason
        case shortDetail
        case movedAt
        case journalReasonCode
        case refusedUnder
        case importReviewState
        case importPreviewKind
        case importID
        case savedInstanceID
        case retryable
    }

    /// A `refusedUnder` that cannot be read is dropped rather than failing the record: an
    /// unreadable manifest is skipped by the spool's scan, and pacing must never be able to
    /// hide an item. Without it the item is offered on every connection, or once a day if the journal had no room for it.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.reason = try container.decode(String.self, forKey: .reason)
        self.shortDetail = try container.decode(String.self, forKey: .shortDetail)
        self.movedAt = try container.decode(Date.self, forKey: .movedAt)
        self.journalReasonCode = try container.decodeIfPresent(String.self, forKey: .journalReasonCode)
        self.refusedUnder = (try? container.decodeIfPresent(TransferRefusalConditions.self, forKey: .refusedUnder)) ?? nil
        self.importReviewState = (try? container.decodeIfPresent(TransferImportReviewState.self, forKey: .importReviewState)) ?? nil
        self.importPreviewKind = try container.decodeIfPresent(String.self, forKey: .importPreviewKind)
        self.importID = try container.decodeIfPresent(String.self, forKey: .importID)
        self.savedInstanceID = try container.decodeIfPresent(String.self, forKey: .savedInstanceID)
        self.retryable = try container.decodeIfPresent(Bool.self, forKey: .retryable)
    }

    init(
        reason: String,
        shortDetail: String,
        movedAt: Date,
        journalReasonCode: String? = nil,
        refusedUnder: TransferRefusalConditions? = nil,
        importReviewState: TransferImportReviewState? = nil,
        importPreviewKind: String? = nil,
        importID: String? = nil,
        savedInstanceID: String? = nil,
        retryable: Bool? = nil
    ) {
        self.reason = reason
        self.shortDetail = shortDetail
        self.movedAt = movedAt
        self.journalReasonCode = journalReasonCode
        self.refusedUnder = refusedUnder
        self.importReviewState = importReviewState
        self.importPreviewKind = importPreviewKind
        self.importID = importID
        self.savedInstanceID = savedInstanceID
        self.retryable = retryable
    }
}

nonisolated extension TransferAttentionInfo {
    var isReadyToReview: Bool {
        self.importReviewState == .readyToReview
    }

    var isReviewExpired: Bool {
        self.importReviewState == .reviewExpired
    }

    var isImportReview: Bool {
        self.importReviewState != nil
    }

    /// True when the journal's answer was about itself or this device, not about what the item holds: it is being
    /// restored, out of room or an older version, or this device isn't linked to it. The item is still waiting.
    var isWaitingOnJournal: Bool {
        self.journalReasonCode.map(TransferReasonCodes.aboutJournalOrDevice.contains) ?? false
    }

    /// True when the journal had no room for the item. It can get room again, so the item is offered about once a day.
    var isOutOfRoom: Bool {
        self.journalReasonCode == TransferReasonCodes.insufficientJournalSpace
    }

    /// True when only the owner can start the item again on this journal: never on reconnect, after a day, or after
    /// an update. Starting over can mean sending the whole file, or sending one the owner discarded in the journal.
    var suppressesAutoRetry: Bool {
        self.isImportReview
            || self.journalReasonCode == TransferReasonCodes.importPreviewRequired
            || self.journalReasonCode == TransferReasonCodes.wholeFileChecksumMismatch
            || self.journalReasonCode == TransferReasonCodes.uploadNotFound
            || self.journalReasonCode == TransferReasonCodes.chunkChecksumMismatch
            || self.retryable == false
    }

    /// True when an owner-initiated retry (`try now` / `send again to review`) makes sense.
    var isRetryableAttention: Bool {
        if self.isReadyToReview { return false }
        if self.isReviewExpired { return true }
        if let retryable = self.retryable { return retryable }
        // This journal holds the ID with other content, or removed it, so asking again now gains nothing.
        // The automatic round on a new connection still offers it, in case a journal takes it.
        if self.journalReasonCode == TransferReasonCodes.glowConflict { return false }
        if self.journalReasonCode == TransferReasonCodes.importPreviewRequired {
            return self.importPreviewKind == "source_changed" || self.importPreviewKind == "already_running"
        }
        return true
    }

    /// The "why" an owner reads. A journal refusal reads as the journal's own words, without the
    /// internal reason token in front of it; an item stored before refusals were parsed can still
    /// carry the journal's JSON envelope, so its `error` sentence is shown instead of the JSON.
    /// Stored JSON is never shown: a body cut short, or one with no `error`, reads as the generic
    /// line, because its other fields can carry the journal's view of this device.
    /// Owner-facing failure line with optional file size context for resumable upload faults.
    func ownerFailureReason(totalBytes: Int64?) -> String {
        if self.reason == TransferAttentionReason.resumableFaultCode {
            switch self.journalReasonCode {
            case TransferReasonCodes.insufficientJournalSpace:
                if let totalBytes, totalBytes > 0 {
                    return AppStrings.ios_app_importfaultspace(ImportByteFormat.bytes(totalBytes))
                }
            case TransferReasonCodes.wholeFileChecksumMismatch,
                 TransferReasonCodes.chunkChecksumMismatch:
                return AppStrings.ios_app_importfaultintegrity()
            case TransferReasonCodes.uploadNotFound:
                return AppStrings.ios_app_importfaultexpired()
            case TransferReasonCodes.localFileUnreadable:
                return AppStrings.ios_app_importfaultunreadable()
            default:
                break
            }
        }
        return self.ownerFailureReason
    }

    var ownerFailureReason: String {
        if self.reason == TransferAttentionReason.importReviewRequiredCode || self.isImportReview {
            return self.shortDetail
        }
        if self.reason == TransferAttentionReason.resumableFaultCode {
            switch self.journalReasonCode {
            case TransferReasonCodes.attachedNoteUpdateRequired:
                return AppStrings.ios_share_updatejournal()
            case TransferReasonCodes.wholeFileChecksumMismatch,
                 TransferReasonCodes.chunkChecksumMismatch:
                return AppStrings.ios_app_importfaultintegrity()
            case TransferReasonCodes.uploadNotFound:
                return AppStrings.ios_app_importfaultexpired()
            case TransferReasonCodes.localFileUnreadable:
                return AppStrings.ios_app_importfaultunreadable()
            default:
                break
            }
            let detail = self.shortDetail.trimmingCharacters(in: Self.storedBodyPadding)
            guard !detail.isEmpty, !detail.hasPrefix("reason_code=") else {
                return SourceVocabulary.onThisPhoneFailureReasonServer
            }
            return detail
        }
        guard self.reason == TransferAttentionReason.httpClientErrorCode else {
            switch self.reason {
            case "missing_payload":
                return AppStrings.ios_transfer_missingpayload()
            case "payload_unreadable":
                return AppStrings.ios_transfer_payloadunreadable()
            default:
                return SourceVocabulary.onThisPhoneFailureReasonUnknown
            }
        }
        let detail = self.shortDetail.trimmingCharacters(in: Self.storedBodyPadding)
        guard !detail.isEmpty else { return SourceVocabulary.onThisPhoneFailureReasonServer }
        if detail.hasPrefix("reason_code=") || detail.range(of: #"^http \d{3}$"#, options: .regularExpression) != nil {
            return SourceVocabulary.onThisPhoneFailureReasonServer
        }
        if detail.hasPrefix("{") || detail.hasPrefix("[") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(detail.utf8)) as? [String: Any],
                  let sentence = object["error"] as? String,
                  !sentence.isEmpty
            else {
                return SourceVocabulary.onThisPhoneFailureReasonServer
            }
            return sentence
        }
        return detail
    }

    private static let storedBodyPadding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
}
