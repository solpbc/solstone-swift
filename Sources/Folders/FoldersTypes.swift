// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import SolstoneMobile
import SolstonePhotosCore

typealias RecognizedExportHint = PhotoRecognizedExportHint

nonisolated enum FolderConstants {
    /// Maximum bytes of a file whose content is eligible for device ingest (64 MiB).
    static let maxContentBytes: UInt64 = 64 * 1024 * 1024
    /// Maximum bytes of a note eligible for edit tracking (4 MiB).
    static let maxNoteBytes: UInt64 = 4 * 1024 * 1024
    /// Default maximum pixel count for images sent to the journal.
    static let maxImagePixels: UInt64 = 67_108_864
    /// Quiet wait (1 hour) before a saved revision of an already-sent document or transcript is sent again.
    static let documentRevisionCooldownMs: Int64 = 60 * 60 * 1_000
    /// Five-minute segment window duration in milliseconds.
    static let windowMs: Int64 = 300_000
    /// Minimum age after last modification before hashing/reading a newly written file.
    static let settleMs: Int64 = 2_000
    /// Maximum companion content files per protocol-v3 folder segment upload
    /// (64 files total including the activity JSONL).
    static let maxUploadContentParts: Int = 63
    /// Maximum preview items sent to `POST /app/devices/ingest/folder/estimate`.
    static let maxEstimateItems: Int = 50_000
    /// Maximum UTF-8 bytes for a relative path in the activity JSONL.
    static let maxRelativePathBytes: Int = 1_024
    /// Wire source identifier for folder ingest.
    static let wireSource = "folder"
    /// Capability name advertised in `/api/system/status`.
    static let capability = "folder"
    /// Legacy capability name advertised in `/api/system/status` for shared folder-photo selection.
    static let folderPhotosCapability = PhotoCollectionContract.folderPhotosCapability
    /// Current capability name advertised in `/api/system/status` for shared folder-photo selection.
    static let folderPhotosV2Capability = PhotoCollectionContract.folderPhotosV2Capability
    /// Backoff schedule for transient delivery failures.
    static let retryMs: [Int64] = [30_000, 120_000, 600_000, 1_800_000]
    /// Most names a folder remembers a note leaving, enough for a big folder moved out and back.
    static let maxLeftNames: Int = 10_000
    /// Most iCloud downloads one check makes for one folder; the next check carries on.
    static let maxCloudDownloadsPerCheck: Int = 16
    /// Time one check may spend downloading from iCloud, so delivery keeps moving between checks.
    static let cloudDownloadBudgetSeconds: TimeInterval = 20
    /// Longest wait for one file's iCloud download.
    static let cloudDownloadTimeoutSeconds: TimeInterval = 30
    /// Pause after a failed iCloud download (offline, Low Data Mode, iCloud unavailable).
    static let cloudDownloadBackoffSeconds: TimeInterval = 120
    /// How long one file whose download failed is set aside before it is tried again.
    static let cloudFileRetrySeconds: TimeInterval = 1_800
    /// Foreground check cadence while iCloud files are still to come (seconds).
    static let cloudDownloadPollSeconds: TimeInterval = 10
}

/// Owner-chosen file kinds to bring in from a folder. All six default on.
nonisolated struct FolderKinds: Codable, Equatable, Hashable, Sendable {
    var notes: Bool = true
    var documents: Bool = true
    var transcripts: Bool = true
    var screenshots: Bool = true
    var photos: Bool = true
    var other: Bool = true

    static let allOn = FolderKinds()

    var anySelected: Bool {
        self.notes || self.documents || self.transcripts || self.screenshots || self.photos || self.other
    }

    func isEnabled(for kind: FolderFileKind) -> Bool {
        switch kind {
        case .note: self.notes
        case .document: self.documents
        case .transcript: self.transcripts
        case .screenshot: self.screenshots
        case .photo: self.photos
        case .other: self.other
        }
    }

    /// Names of enabled kinds in stable UI and wire order.
    var enabledNames: [String] {
        var out: [String] = []
        if self.notes { out.append("notes") }
        if self.documents { out.append("documents") }
        if self.transcripts { out.append("transcripts") }
        if self.screenshots { out.append("screenshots") }
        if self.photos { out.append("photos") }
        if self.other { out.append("other") }
        return out
    }
}

/// Deterministic kind assigned to a file on the device.
nonisolated enum FolderFileKind: String, Codable, Equatable, Hashable, Sendable {
    case note
    case document
    case transcript
    case screenshot
    case photo
    case other

    /// Kinds a text file can move between as it grows or shrinks.
    var isText: Bool { self == .note || self == .document || self == .transcript }

    /// Wire `kind_hint` sent on protocol-v3 folder activity lines and estimate items.
    var kindHint: String? {
        switch self {
        case .note: "notes"
        case .document: "documents"
        case .transcript: "transcripts"
        case .screenshot: "screenshots"
        case .photo: "photos"
        case .other: nil
        }
    }
}

/// Whether a file's bytes leave the device, only its metadata goes, or it is skipped.
nonisolated enum FolderDeliveryMode: String, Codable, Equatable, Hashable, Sendable {
    case content
    case metadataOnly = "metadata_only"
    case ignore
}

/// Activity verb recorded for a file event inside a five-minute window.
nonisolated enum FolderActivityVerb: String, Codable, Equatable, Hashable, Sendable {
    case added
    case edited
    case revised
    case renamed
    case removed

    /// Canonical wire `event` string for protocol-v3 folder activity JSONL.
    var wireEvent: String {
        switch self {
        case .added: "added"
        case .edited, .revised: "changed"
        case .renamed: "renamed"
        case .removed: "removed"
        }
    }
}

/// Lifecycle mode of one configured folder.
nonisolated enum FolderMode: String, Codable, Equatable, Hashable, Sendable {
    /// Picked, not yet confirmed. Nothing leaves the device.
    case settingUp = "setting_up"
    /// Active: scans and sends five-minute segments.
    case on
    /// Paused individually: keeps tracking changes locally without skipping,
    /// and holds delivery until resumed.
    case paused
    /// Turned off: stops tracking and drops unsent queue; already-delivered journal material stays.
    case off
}

/// Fatal folder-level condition that puts a folder into `needs attention`.
nonisolated enum FolderAttention: String, Codable, Equatable, Hashable, Sendable {
    case bookmarkInvalid = "bookmark_invalid"
    case providerRefused = "provider_refused"
    case unreadable
}

/// Existing source that overlaps a candidate folder.
nonisolated enum FolderOverlapTarget: Codable, Equatable, Hashable, Sendable {
    case obsidian(name: String)
    case folder(id: String, name: String)
}

/// Outcome of validating a newly chosen folder URL before setup begins.
nonisolated enum FolderPathCheckResult: Equatable, Sendable {
    case ready(name: String, label: String, canonicalPath: String, isCloudProvider: Bool)
    case alreadyAdded(folderID: String, name: String)
    case overlaps(name: String, label: String, canonicalPath: String, isCloudProvider: Bool, target: FolderOverlapTarget)
    case refusedLocal
    case refusedProvider
}

/// One facet available on the paired journal.
nonisolated struct FolderFacet: Codable, Equatable, Hashable, Identifiable, Sendable {
    var name: String
    var title: String
    var color: String?

    var id: String { self.name }
}

/// Availability of the journal's facet list.
nonisolated enum FolderFacetsAvailability: String, Codable, Equatable, Sendable {
    case ready
    case unpaired
    case offline
    /// The journal answered but does not offer folders yet.
    case needsJournalUpdate
}

/// How far back to bring in existing files during setup or `bring in older files`.
nonisolated enum FolderBackfillRange: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case last30Days
    case last6Months
    case lastYear
    case everything
    case fromToday

    var id: String { self.rawValue }

    func startMs(nowMs: Int64, timeZone: TimeZone) -> Int64 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(nowMs) / 1_000))
        let start: Date?
        switch self {
        case .last30Days: start = calendar.date(byAdding: .day, value: -30, to: today)
        case .last6Months: start = calendar.date(byAdding: .month, value: -6, to: today)
        case .lastYear: start = calendar.date(byAdding: .year, value: -1, to: today)
        case .fromToday: start = today
        case .everything: return Int64.min
        }
        return Int64((start ?? today).timeIntervalSince1970 * 1_000)
    }
}

/// Supported file-type table published by `GET /app/devices/ingest/folder/supported`,
/// with local ruleset-8 defaults used until the paired journal answers.
nonisolated struct FolderSupportedList: Codable, Equatable, Sendable {
    var noteExtensions: Set<String>
    var documentExtensions: Set<String>
    var transcriptExtensions: Set<String>
    var acceptedImageExtensions: Set<String>
    var convertibleImageExtensions: Set<String>
    var maxContentBytes: UInt64
    var maxNoteBytes: UInt64
    var maxImagePixels: UInt64
    var documentRevisionCooldownMs: Int64
    var rulesetVersion: Int
    var noteStructuredWords: Int
    var noteHeadingLevels: Int
    var noteLongWords: Int
    var fromJournal: Bool

    static let `default` = FolderSupportedList(
        noteExtensions: ["md", "markdown", "txt", "log"],
        documentExtensions: ["pdf"],
        transcriptExtensions: ["vtt", "srt"],
        acceptedImageExtensions: ["png", "jpg", "jpeg", "webp"],
        convertibleImageExtensions: ["heic", "heif", "tif", "tiff", "gif", "bmp"],
        maxContentBytes: FolderConstants.maxContentBytes,
        maxNoteBytes: FolderConstants.maxNoteBytes,
        maxImagePixels: FolderConstants.maxImagePixels,
        documentRevisionCooldownMs: FolderConstants.documentRevisionCooldownMs,
        rulesetVersion: 8,
        noteStructuredWords: 1_500,
        noteHeadingLevels: 2,
        noteLongWords: 5_000,
        fromJournal: false
    )
}

/// One item sent to `POST /app/devices/ingest/folder/estimate`.
nonisolated struct FolderEstimateItem: Codable, Equatable, Sendable {
    var path: String
    var at: String
    var fileType: String?
    var kindHint: String?
    var contentHash: String?
    var hasContent: Bool

    enum CodingKeys: String, CodingKey {
        case path
        case at
        case fileType = "file_type"
        case kindHint = "kind_hint"
        case contentHash = "content_hash"
        case hasContent = "has_content"
    }
}

/// Non-money backfill work estimate (segments, days, thoughts).
nonisolated struct FolderBackfillEstimate: Codable, Equatable, Sendable {
    var segments: Int
    var days: Int
    var thoughts: Int
    var alreadyInJournal: Int
    var fromJournal: Bool
}

/// Preview counts and date range shown before confirmation.
nonisolated struct FolderPreviewSummary: Codable, Equatable, Sendable {
    func confirmationRange(for selection: FolderBackfillRange) -> FolderBackfillRange? {
        guard !self.failed, self.range == selection else { return nil }
        return self.totalItems == 0 ? .fromToday : selection
    }

    var range: FolderBackfillRange
    var totalItems: Int = 0
    var contentItems: Int = 0
    var contentBytes: UInt64 = 0
    var metadataOnlyItems: Int = 0
    var notes: Int = 0
    var documents: Int = 0
    var transcripts: Int = 0
    var screenshots: Int = 0
    var photos: Int = 0
    var other: Int = 0
    var oldestMs: Int64? = nil
    var newestMs: Int64? = nil
    var unreadable: Int = 0
    var placeholdersSkipped: Int = 0
    /// Files in range that are only in iCloud and would come in as content once downloaded.
    /// Counted in the totals above only when the owner chose to download from iCloud.
    var cloudItems: Int = 0
    var cloudBytes: UInt64 = 0
    var excludedPackages: [String] = []
    var failed: Bool = false
    var estimate: FolderBackfillEstimate? = nil
}

/// Platform metadata attached to a folder activity line.
nonisolated struct FolderPlatformMetadata: Codable, Equatable, Sendable {
    var sizeBytes: UInt64 = 0
    var modifiedMs: Int64 = 0
    var createdMs: Int64? = nil
    var extensionLower: String? = nil
    var originURL: String? = nil
    var referrerURL: String? = nil
    var downloadedBy: String? = nil
    var sourceApp: String? = nil
    var whereFroms: [String]? = nil
    var quarantine: String? = nil
    var xattrs: [String: String]? = nil
}

/// Five-minute segment window aligned to the owner's local calendar.
nonisolated struct FolderWindow: Codable, Equatable, Hashable, Comparable, Sendable {
    var day: String
    var segment: String

    static func < (lhs: FolderWindow, rhs: FolderWindow) -> Bool {
        if lhs.day != rhs.day {
            return lhs.day < rhs.day
        }
        return lhs.segment < rhs.segment
    }
}

/// Timestamp paired with its local UTC offset in seconds.
nonisolated struct FolderStamp: Equatable, Sendable {
    var ms: Int64
    var offsetSeconds: Int

    var date: Date {
        Date(timeIntervalSince1970: Double(self.ms) / 1_000.0)
    }

    func rfc3339() -> String {
        Self.formatRFC3339(ms: self.ms, offsetSeconds: self.offsetSeconds)
    }

    func window() -> FolderWindow {
        let localSec = self.localSecondsFloor()
        let dayIndex = Self.floorDiv(localSec, 86_400)
        let secOfDay = Self.floorMod(localSec, 86_400)
        let alignedSec = (secOfDay / 300) * 300
        let (year, month, day) = Self.civilFromDays(dayIndex)
        let hour = alignedSec / 3_600
        let minute = (alignedSec % 3_600) / 60
        let second = alignedSec % 60
        return FolderWindow(
            day: String(format: "%04d%02d%02d", year, month, day),
            segment: String(format: "%02d%02d%02d_300", hour, minute, second)
        )
    }

    func windowEndMs() -> Int64 {
        let localSec = self.localSecondsFloor()
        let secOfDay = Self.floorMod(localSec, 86_400)
        let alignedSec = (secOfDay / 300) * 300
        let dayStartLocalSec = localSec - secOfDay
        let endLocalSec = dayStartLocalSec + alignedSec + 300
        let endUtcSec = endLocalSec - Int64(self.offsetSeconds)
        return endUtcSec * 1_000
    }

    private func localSecondsFloor() -> Int64 {
        Self.floorDiv(self.ms, 1_000) + Int64(self.offsetSeconds)
    }

    static func formatRFC3339(ms: Int64, offsetSeconds: Int) -> String {
        let utcSec = Self.floorDiv(ms, 1_000)
        let localSec = utcSec + Int64(offsetSeconds)
        let dayIndex = Self.floorDiv(localSec, 86_400)
        let secOfDay = Self.floorMod(localSec, 86_400)
        let (year, month, day) = Self.civilFromDays(dayIndex)
        let hour = secOfDay / 3_600
        let minute = (secOfDay % 3_600) / 60
        let second = secOfDay % 60
        if offsetSeconds == 0 {
            return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", year, month, day, hour, minute, second)
        }
        let sign = offsetSeconds < 0 ? "-" : "+"
        let absOff = abs(offsetSeconds)
        let offH = absOff / 3_600
        let offM = (absOff % 3_600) / 60
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d%@%02d:%02d",
            year, month, day, hour, minute, second, sign, offH, offM
        )
    }

    private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        let r = a % b
        return (r != 0 && (r < 0) != (b < 0)) ? q - 1 : q
    }

    private static func floorMod(_ a: Int64, _ b: Int64) -> Int64 {
        a - Self.floorDiv(a, b) * b
    }

    /// Howard Hinnant's civil-from-days algorithm (days since 1970-01-01).
    private static func civilFromDays(_ zInput: Int64) -> (Int, Int, Int) {
        let z = zInput + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        let year = y + (m <= 2 ? 1 : 0)
        return (Int(year), Int(m), Int(d))
    }
}

/// Clock abstraction for deterministic five-minute windowing and cool-down tests.
nonisolated protocol FolderClock: Sendable {
    var timeZone: TimeZone { get }
    func nowMs() -> Int64
    func offsetSeconds(at ms: Int64) -> Int
}

nonisolated extension FolderClock {
    func now() -> FolderStamp {
        let ms = self.nowMs()
        return FolderStamp(ms: ms, offsetSeconds: self.offsetSeconds(at: ms))
    }

    func stamp(at ms: Int64) -> FolderStamp {
        FolderStamp(ms: ms, offsetSeconds: self.offsetSeconds(at: ms))
    }
}

nonisolated struct SystemFolderClock: FolderClock {
    var timeZone: TimeZone

    init(timeZone: TimeZone = .autoupdatingCurrent) {
        self.timeZone = timeZone
    }

    func nowMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000.0).rounded(.towardZero))
    }

    func offsetSeconds(at ms: Int64) -> Int {
        self.timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(ms) / 1_000.0))
    }
}

/// Stable file identity used for rename detection across safe-saves and moves.
nonisolated struct FolderFileIdentity: Codable, Equatable, Hashable, Sendable {
    var documentIdentifier: UInt64?
    var device: UInt64?
    var inode: UInt64?

    func matches(_ other: FolderFileIdentity) -> Bool {
        if let lhsDoc = self.documentIdentifier, let rhsDoc = other.documentIdentifier, lhsDoc != 0 {
            return lhsDoc == rhsDoc
        }
        if let ld = self.device, let li = self.inode,
           let rd = other.device, let ri = other.inode, li != 0 {
            return ld == rd && li == ri
        }
        return false
    }
}

/// One queued event inside a five-minute folder segment.
nonisolated struct FolderPendingEvent: Codable, Equatable, Sendable {
    var id: String
    var relPath: String
    var previousPath: String? = nil
    var verb: FolderActivityVerb
    var alreadyThere: Bool? = nil
    var kind: FolderFileKind
    var delivery: FolderDeliveryMode
    var eventMs: Int64
    var observedMs: Int64
    var offsetSeconds: Int
    var window: FolderWindow
    var windowEndMs: Int64
    var metadata: FolderPlatformMetadata
    var contentHash: String? = nil
    var notePayload: String? = nil
    var fallbackDetails: Bool?
    var isRevision: Bool = false
    var backfill: Bool = false
    var retryAtMs: Int64? = nil
    var tries: Int = 0

    /// The paths this change names: the file's own, and the one it was renamed from.
    var paths: [String] { [self.relPath] + (self.previousPath.map { [$0] } ?? []) }

    /// The name a removal or a rename leaves with no file.
    var nameLeft: String? { self.verb == .removed ? self.relPath : self.previousPath }

    /// Whether this has its place among the changes at its paths. The journal ignores a note change
    /// older than the one it holds, but a removal takes away whatever note is there, so any file's
    /// has its place, and so does the rename that says which name to remove. Text queued as a note
    /// keeps its place whatever it turns out to be.
    var isOrdered: Bool {
        self.kind == .note || self.notePayload != nil || self.verb == .removed || self.verb == .renamed
    }

    /// Whether this reads its file when it goes, so it can only go while the file has the same bytes.
    var needsItsFile: Bool { self.delivery == .content && self.notePayload == nil }

    var isPhotoContent: Bool { self.kind == .photo && self.delivery == .content }

    /// Whether this puts a document where a note may have been. The journal lets go of the note's
    /// text then, so any still waiting at that name goes first.
    var replacesNote: Bool { self.kind.isText && self.kind != .note && self.needsItsFile && self.verb != .removed }

    /// Whether an earlier version queued this as a note without having read it. It would go as one
    /// whatever its file turns out to be.
    var isUnreadNote: Bool { self.kind == .note && self.needsItsFile }

    /// This change without what it carried.
    var asDetails: FolderPendingEvent {
        var details = self
        details.delivery = .metadataOnly
        details.contentHash = nil
        details.notePayload = nil
        return details
    }

    /// A rename, and what it carried in a line of its own.
    func splitRename(in folderID: String) -> (rename: FolderPendingEvent, content: FolderPendingEvent) {
        var rename = self.asDetails
        rename.backfill = false
        var content = self
        content.id = folderEventID(folderID: folderID, relPath: self.relPath, verb: .edited, eventMs: self.eventMs)
        content.verb = .edited
        content.previousPath = nil
        return (rename, content)
    }

    /// Whether this says only that a file is there or was saved, because its kind wasn't known.
    var isOfUnknownKind: Bool {
        self.kind == .other && self.delivery == .metadataOnly && (self.verb == .added || self.verb == .edited)
    }
}

/// The text a waiting note change holds, and the file type it was read as.
nonisolated struct FolderWaitingText: Hashable, Sendable {
    var extensionLower: String?
    var text: String

    init?(_ event: FolderPendingEvent) {
        guard event.kind == .note, event.delivery == .content, let text = event.notePayload else { return nil }
        self.extensionLower = event.metadata.extensionLower
        self.text = text
    }

    /// What this list says it is, or `nil` when that can't be told.
    func kind(by supported: FolderSupportedList) -> FolderFileKind? {
        let bytes = Data(self.text.utf8)
        return FoldersClassifier.classifyFile(
            extensionLower: self.extensionLower,
            sizeBytes: UInt64(bytes.count),
            isScreenshot: false,
            noteBytes: bytes,
            kinds: .allOn,
            supported: supported
        )?.0
    }
}

/// Durable per-file record held per configured folder.
nonisolated struct FolderTrackedFile: Codable, Equatable, Sendable {
    var relPath: String
    var identity: FolderFileIdentity? = nil
    var sizeBytes: UInt64
    var mtimeMs: Int64
    var contentHash: String? = nil
    var kind: FolderFileKind
    var delivery: FolderDeliveryMode
    /// True once the journal acknowledged this file (so a later local deletion
    /// emits `removed` rather than silently dropping).
    var deliveredToJournal: Bool = false
    /// True when the file existed before `spanFromMs` and was excluded by the owner's range choice.
    var excludedBeforeSpan: Bool = false
    var lastSentHash: String? = nil
    /// Baseline note text last acknowledged for detecting reverted edits.
    var lastNoteText: String? = nil
    /// The time of the last note change the journal acknowledged. It ignores a change older
    /// than the one it holds.
    var lastNoteMs: Int64? = nil
    /// Timestamp when an already-delivered document/transcript was saved with a new hash.
    var pendingRevisionSaveMs: Int64? = nil
    var pendingRevisionHash: String? = nil
    /// True when this app downloaded the file from iCloud to read it, so the download
    /// is removed again once the journal has it.
    var fetchedFromCloud: Bool? = nil
    /// True when a previously delivered file fell under a retired software-package prefix.
    /// Omitted from disk when false/nil.
    var excludedSoftwarePackage: Bool? = nil

    var isExcludedSoftwarePackage: Bool { self.excludedSoftwarePackage == true }

    /// Lists saved before `lastNoteMs` have only the file time that was sent.
    mutating func fillLastNoteMs() {
        if self.kind == .note && self.deliveredToJournal && self.lastNoteMs == nil {
            self.lastNoteMs = self.mtimeMs
        }
    }

    /// Have the next look read the file, whatever size and time it has.
    mutating func readAgain() {
        self.fillLastNoteMs()
        self.contentHash = nil
        if !self.needsKindCheck { self.mtimeMs = 0 }
    }

    /// Have the next look say what kind of file this is before its bytes go. The hash stays, so that
    /// what is waiting for the same bytes keeps its place and its time.
    mutating func checkKindAgain() { self.mtimeMs = -1 }
    var needsKindCheck: Bool { self.mtimeMs == -1 }
}

/// Only a complete listing can prove absence. The ledger already stores tracked
/// names, so remember just the exceptions, including whole deferred subtrees.
nonisolated struct FolderInventory: Codable, Equatable, Sendable {
    struct Sight: Codable, Equatable, Sendable {
        var alreadyThere: Bool?
        var atMs: Int64
    }

    var through: Int64?
    private(set) var skipped: Set<String> = []
    var settling: [String: Sight] = [:]
    private var skippedLower: Set<String> = []

    enum CodingKeys: String, CodingKey {
        case through, skipped, settling
    }

    init(through: Int64? = nil, skipped: Set<String> = [], settling: [String: Sight] = [:]) {
        self.through = through
        self.skipped = skipped
        self.settling = settling
        self.skippedLower = Set(skipped.map(FolderSoftwarePackages.asciiLower))
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.through = try c.decodeIfPresent(Int64.self, forKey: .through)
        let decodedSkipped = try c.decodeIfPresent(Set<String>.self, forKey: .skipped) ?? []
        self.skipped = decodedSkipped
        self.settling = try c.decodeIfPresent([String: Sight].self, forKey: .settling) ?? [:]
        self.skippedLower = Set(decodedSkipped.map(FolderSoftwarePackages.asciiLower))
    }

    static func == (lhs: FolderInventory, rhs: FolderInventory) -> Bool {
        lhs.through == rhs.through && lhs.skipped == rhs.skipped && lhs.settling == rhs.settling
    }

    mutating func addSkipped(_ path: String) {
        if self.skipped.insert(path).inserted {
            self.skippedLower.insert(FolderSoftwarePackages.asciiLower(path))
        }
    }

    mutating func addSkipped<S: Sequence>(_ paths: S) where S.Element == String {
        for path in paths {
            self.addSkipped(path)
        }
    }

    private func isSkipped(_ path: String) -> Bool {
        if self.skippedLower.isEmpty { return false }
        if self.skippedLower.contains("") { return true }
        let lower = FolderSoftwarePackages.asciiLower(path)
        if self.skippedLower.contains(lower) { return true }
        let utf8 = lower.utf8
        var i = utf8.endIndex
        while i > utf8.startIndex {
            i = utf8.index(before: i)
            if utf8[i] == 0x2F, i > utf8.startIndex {
                if self.skippedLower.contains(String(decoding: utf8[..<i], as: UTF8.self)) {
                    return true
                }
            }
        }
        return false
    }

    func sight(_ path: String, modified: Int64, now: Int64, known: Bool = false) -> Sight {
        if let first = settling[path] { return first }
        if known || self.isSkipped(path) {
            return Sight(alreadyThere: true, atMs: min(modified, now))
        }
        guard let through else { return Sight(alreadyThere: nil, atMs: min(modified, now)) }
        return Sight(alreadyThere: false, atMs: modified < through ? now : min(modified, now))
    }

    mutating func coverPrefix(_ prefix: String) {
        let target = FolderSoftwarePackages.asciiLower(prefix)
        self.skipped = self.skipped.filter { FolderSoftwarePackages.asciiLower($0) != target }
        self.skippedLower.remove(target)
    }

    func recording<File>(
        _ paths: Set<String>, deferred: Set<String>, files: [String: File], now: Int64,
        complete: Bool, waiting: [String: Sight] = [:]
    ) -> Self {
        var next = complete ? Self(through: now) : self
        next.addSkipped(deferred)
        for path in paths {
            next.settling[path] = waiting[path]
            if files[path] == nil && waiting[path] == nil { next.addSkipped(path) }
        }
        return next
    }
}

/// Durable record for one configured folder. Holds ZERO journal identity.
nonisolated struct FolderRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var displayLabel: String
    /// Security-scoped bookmark data obtained from the system Files picker.
    var bookmarkData: Data?
    /// Canonical filesystem path fallback for tests and overlap matching.
    var canonicalPath: String
    var isCloudProvider: Bool = false
    var mode: FolderMode = .settingUp
    var pausedBeforeSetup: Bool?
    var canDeliver: Bool { mode == .on || (mode == .settingUp && pausedBeforeSetup != true) }

    mutating func applyKindChoices() {
        let selected = kinds
        if !selected.other {
            // What is dropped below is news if the owner turns its kind on again.
            for event in pending where event.delivery == .content && !selected.isEnabled(for: event.kind) {
                files[event.relPath]?.readAgain()
                // The journal may have one that was tried, so undoing it is news too.
                if event.kind == .note && event.tries > 0 { files[event.relPath]?.lastNoteText = nil }
            }
        }
        pending = pending.compactMap { event in
            if selected.isEnabled(for: event.kind) { return event }
            return selected.other ? event.asDetails : nil
        }
        if var refused = self.refusedFiles {
            refused = refused.filter { relPath in
                guard let tracked = self.files[relPath] else { return selected.anySelected }
                return selected.isEnabled(for: tracked.kind)
            }
            self.refusedFiles = refused.isEmpty ? nil : refused
        }
        refreshBackfillProgress()
    }

    /// Count what is still marked for this import, including any details waiting after a refusal.
    mutating func refreshBackfillProgress() {
        let remaining = pending.count(where: \.backfill)
        backfillTotal = remaining > 0 ? backfillDone + remaining : 0
        if remaining == 0 { backfillDone = 0 }
    }

    /// An earlier version kept a file's change after the file became a note, or could only go as
    /// details. Its bytes are gone, so it could never go, and held everything else in its window.
    mutating func dropStaleChanges() {
        // Only a document taken in whole has anything to wait for.
        for (path, file) in self.files
        where file.pendingRevisionSaveMs != nil && (file.kind == .note || file.delivery != .content) {
            self.files[path]?.pendingRevisionSaveMs = nil
            self.files[path]?.pendingRevisionHash = nil
        }
        for (path, file) in self.files where file.kind != .note {
            // The journal has had the document since, so it no longer holds this text.
            if let text = file.lastNoteText, file.lastSentHash != folderSHA256Hex(Data(text.utf8)) {
                self.files[path]?.lastNoteText = nil
            }
        }
        let folderID = self.id
        let files = self.files
        let texts = self.pending.filter { $0.notePayload != nil }
        self.pending = self.pending.flatMap { event -> [FolderPendingEvent] in
            if event.isUnreadNote {
                // Newer text waiting at its name takes its place, unless the journal may have this one.
                let isReplaced = event.tries == 0
                    && texts.contains { $0.relPath == event.relPath && $0.eventMs >= event.eventMs }
                let isKept = files[event.relPath] != nil && !isReplaced
                guard event.verb == .renamed else { return isKept ? [event] : [] }
                let (rename, content) = event.splitRename(in: folderID)
                return isKept ? [rename, content] : [rename]
            }
            guard event.needsItsFile, let hash = event.contentHash, let file = files[event.relPath] else { return [event] }
            return (file.kind == .note || file.delivery != .content) && file.contentHash != hash ? [] : [event]
        }
        // The rest are held until the next look says what they are.
        for event in self.pending where event.isUnreadNote {
            self.files[event.relPath]?.fillLastNoteMs()
            self.files[event.relPath]?.checkKindAgain()
        }
    }

    /// An earlier version gave a note put back with its old time that time, even with its removal
    /// still waiting. It goes after the removal now, so it needs a later one, and so does every
    /// change to it since.
    mutating func dateAfterRemovals(clock: any FolderClock) {
        var last: [String: Int64] = [:]
        var nextMs = clock.nowMs()
        for i in self.pending.indices {
            let event = self.pending[i]
            if event.verb == .removed {
                last[event.relPath] = event.eventMs
            } else if event.notePayload != nil, event.verb != .renamed,
                      let lastMs = last[event.relPath], event.eventMs <= lastMs
            {
                let stamp = clock.stamp(at: nextMs)
                self.pending[i].id = folderEventID(folderID: self.id, relPath: event.relPath, verb: event.verb, eventMs: nextMs)
                self.pending[i].eventMs = nextMs
                self.pending[i].offsetSeconds = stamp.offsetSeconds
                self.pending[i].window = stamp.window()
                self.pending[i].windowEndMs = stamp.windowEndMs()
                last[event.relPath] = nextMs
                nextMs += 1
            }
        }
    }

    /// Drop waiting changes that something newer replaces. Says whether one was part of the first import.
    mutating func dropChanges(where isReplaced: (FolderPendingEvent) -> Bool) -> Bool {
        let dropped = self.pending.filter(isReplaced)
        guard !dropped.isEmpty else { return false }
        self.pending.removeAll(where: isReplaced)
        return dropped.contains(where: \.backfill)
    }

    /// Drop what waits for the bytes of a file that isn't taken in any more. Says whether anything did.
    mutating func stopTakingIn(_ relPath: String) -> Bool {
        guard self.files[relPath]?.pendingRevisionSaveMs != nil
            || self.pending.contains(where: { $0.relPath == relPath && $0.needsItsFile })
        else { return false }
        _ = self.dropChanges { $0.relPath == relPath && $0.needsItsFile }
        self.files[relPath]?.pendingRevisionSaveMs = nil
        self.files[relPath]?.pendingRevisionHash = nil
        // The same bytes are news if they come back.
        self.files[relPath]?.readAgain()
        return true
    }

    /// Waiting note text that turns out to be a transcript or a document goes by the owner's choice
    /// for that kind. Every rename keeps its place. Says whether anything changed.
    mutating func sortWaitingText(by kindOf: (FolderWaitingText) -> FolderFileKind?) -> Bool {
        var sorted: [FolderPendingEvent] = []
        var didChange = false
        for var event in self.pending {
            guard let text = FolderWaitingText(event), let kind = kindOf(text),
                  kind == .transcript || kind == .document
            else {
                sorted.append(event)
                continue
            }
            didChange = true
            // An older change says nothing about the file as it is now.
            var file = self.files[event.relPath]
            if file?.contentHash != event.contentHash { file = nil }
            if event.verb == .renamed {
                // The journal still has the note at its old name. The text goes in a line of its own.
                let (rename, content) = event.splitRename(in: self.id)
                sorted.append(rename)
                event = content
            }
            event.kind = kind
            if self.kinds.isEnabled(for: kind) {
                sorted.append(event)
            } else if self.kinds.other {
                sorted.append(event.asDetails)
                file?.delivery = .metadataOnly
                file?.contentHash = nil
            } else {
                // The same bytes are news if the owner turns that kind on.
                file?.readAgain()
            }
            file?.kind = kind
            if let file { self.files[event.relPath] = file }
        }
        guard didChange else { return false }
        self.pending = sorted
        for path in Set(sorted.lazy.filter { $0.kind != .note && $0.notePayload != nil }.map(\.relPath)) {
            guard let file = self.files[path], file.contentHash != nil, file.contentHash == file.lastSentHash else { continue }
            _ = self.dropUndoneText(at: path)
        }
        self.refreshBackfillProgress()
        return true
    }

    /// Whether this waits for the next look to say what kind of file it is.
    func waitsForItsKind(_ event: FolderPendingEvent) -> Bool {
        event.needsItsFile && self.files[event.relPath]?.needsKindCheck == true
    }

    /// Have the next look read the files that wait as details only because their kind wasn't known, if
    /// this list takes it, and the documents that can be chats by it. Says whether there are any.
    mutating func readUnknownKindsAgain(by supported: FolderSupportedList) -> Bool {
        let paths = self.pending.filter { event in
            event.isOfUnknownKind && FoldersClassifier.couldBeContent(
                extensionLower: event.metadata.extensionLower,
                sizeBytes: event.metadata.sizeBytes,
                kinds: self.kinds,
                supported: supported
            )
        }.map(\.relPath)
        for path in paths { self.files[path]?.readAgain() }

        // To a list that doesn't know chats, a long one is a document.
        let documents = Set(self.pending.filter {
            $0.kind == .document && $0.notePayload == nil && $0.verb != .removed && $0.verb != .renamed
        }.map(\.relPath))
        let maybeChats = self.files.values.filter { file in
            guard file.kind == .document, documents.contains(file.relPath) || file.pendingRevisionSaveMs != nil,
                  let ext = FoldersClassifier.extensionLower(for: file.relPath), supported.transcriptExtensions.contains(ext),
                  let limit = FoldersClassifier.classificationLimit(extensionLower: ext, supported: supported)
            else { return false }
            return file.sizeBytes <= limit
        }.map(\.relPath)
        for path in maybeChats { self.files[path]?.checkKindAgain() }
        return !paths.isEmpty || !maybeChats.isEmpty
    }

    /// Whether the journal may have text of this file that is still waiting here.
    func hasTriedText(at relPath: String) -> Bool {
        self.pending.contains { $0.relPath == relPath && $0.tries > 0 && ($0.notePayload != nil || $0.isUnreadNote) }
    }

    /// This file is back to what the journal has, so no text waiting for it is news, whatever kind it
    /// waits as. Once some was tried, all of it goes. A rename loses only its text. Says whether
    /// anything dropped was part of the first import.
    mutating func dropUndoneText(at relPath: String) -> Bool {
        guard !self.hasTriedText(at: relPath) else { return false }
        for i in self.pending.indices
            where self.pending[i].relPath == relPath && self.pending[i].verb == .renamed && self.pending[i].notePayload != nil
        {
            self.pending[i] = self.pending[i].asDetails
        }
        return self.dropChanges { $0.relPath == relPath && $0.notePayload != nil }
    }

    var returning: Bool = false
    var kinds: FolderKinds = .allOn
    var facet: FolderFacet? = nil
    var overlap: FolderOverlapTarget? = nil
    var spanFromMs: Int64? = nil
    var inventory: FolderInventory?
    var files: [String: FolderTrackedFile] = [:]
    var pending: [FolderPendingEvent] = []
    var backfillTotal: Int = 0
    var backfillDone: Int = 0
    var itemsTakenIn: Int = 0
    var lastTakenInMs: Int64? = nil
    var lastCheckedMs: Int64? = nil
    var fallbackToDetails: Int = 0
    var cantRead: Int = 0
    /// Relative paths whose content or event the paired journal permanently refused.
    /// Omitted from disk when nil/empty.
    var refusedFiles: Set<String>? = nil
    var attention: FolderAttention? = nil
    /// Owner's choice to download files that are only in iCloud. `nil` = never chosen (off).
    var downloadsFromCloud: Bool? = nil
    /// Relative paths whose iCloud download this app asked for and has not read yet.
    var cloudRequested: [String]? = nil
    /// Files from the most recent check that are only in iCloud and would come in once downloaded.
    var cloudWaiting: Int? = nil
    /// True when this folder uses the shared journal-guided photo selection path.
    /// Defaults to `true` on brand-new folders when `folder_photos` is listed, `false` on pre-upgrade folders.
    var photoPathOptedIn: Bool = false
    /// True once a historical photo range wider than `"none"` has been confirmed on the journal.
    var photoHistoryOptedIn: Bool = false
    /// True while the journal is awaiting the owner's initial range choice (`choose` / `awaiting_range`).
    /// Omitted from disk when nil/false.
    var photoAwaitingInitialRange: Bool? = nil
    /// Forward-only opt-in to keep supported original photo files (up to 64 MiB); default `false`.
    var keepOriginals: Bool = false
    /// Safe default `.mixed`; owner may choose `.personalPhotoCollection`.
    var photoInterpretation: FolderPhotoInterpretation = .mixed
    /// When a file last left each name a note can have, once the journal has heard of it. The journal
    /// skips a change with a time it has already had, so a note put back there needs a later one.
    var leftNames: [String: Int64]? = nil
    /// True while no look has seen the whole folder since it opted in, so which photos were already
    /// there isn't known. `nil` once one has, and in a list saved by an earlier version.
    var photoInventoryOwed: Bool? = nil
    /// Owner opt-in to include software packages for this folder. Default off (`nil`).
    var includeSoftwarePackages: Bool? = nil
    /// Sorted relative paths of non-empty software packages left out while the switch is off.
    var excludedPackages: [String]? = nil
    /// Silent software caches (`__pycache__`) and empty excluded packages left out while off.
    var silentExcludedPackages: [String]? = nil
    /// Previously excluded prefixes awaiting span/arrival coverage after flipping ON.
    var softwareSpanPrefixes: [String]? = nil
    /// Photo-side copy of newly uncovered software prefixes decoupled from folder-side scans.
    var photoUncoveredSoftwarePrefixes: [String]? = nil

    var downloadsFromCloudOn: Bool { self.downloadsFromCloud == true }
    var sharedPhotoPathActive: Bool { self.photoPathOptedIn && self.kinds.photos }
    var includesSoftwarePackages: Bool { self.includeSoftwarePackages == true }
    var excludedPackagesList: [String] { self.excludedPackages ?? [] }
    var silentExcludedPackagesList: [String] { self.silentExcludedPackages ?? [] }
    var softwareSpanPrefixSet: Set<String> { Set(self.softwareSpanPrefixes ?? []) }
    var photoUncoveredSoftwarePrefixList: [String] { self.photoUncoveredSoftwarePrefixes ?? [] }

    /// When a file last left each name, whether or not the journal has heard yet.
    var timesLeft: [String: Int64] {
        var times = self.leftNames ?? [:]
        for event in self.pending {
            guard let name = event.nameLeft else { continue }
            times[name] = max(times[name] ?? event.eventMs, event.eventMs)
        }
        return times
    }

    /// Remember the names these changes left, until the journal has something there again.
    mutating func rememberLeftNames(_ events: [FolderPendingEvent], noteExtensions: Set<String>) {
        var names = self.leftNames ?? [:]
        for event in events {
            if event.verb != .removed { names[event.relPath] = nil }
            if let name = event.nameLeft,
               let ext = FoldersClassifier.extensionLower(for: (name as NSString).lastPathComponent), noteExtensions.contains(ext)
            {
                names[name] = event.eventMs
            }
        }
        if names.count > FolderConstants.maxLeftNames {
            let newest = names.sorted { $0.value > $1.value }.prefix(FolderConstants.maxLeftNames)
            names = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        self.leftNames = names.isEmpty ? nil : names
    }

    mutating func addRefusedFiles<S: Sequence>(_ paths: S) where S.Element == String {
        var set = self.refusedFiles ?? []
        let before = set.count
        for path in paths {
            set.insert(path)
        }
        if set.count != before {
            self.refusedFiles = set
        }
    }

    @discardableResult
    mutating func clearRefusedFile(_ relPath: String) -> Bool {
        guard var set = self.refusedFiles, set.remove(relPath) != nil else { return false }
        self.refusedFiles = set.isEmpty ? nil : set
        return true
    }

    @discardableResult
    mutating func moveRefusedFile(from oldRel: String, to newRel: String) -> Bool {
        guard var set = self.refusedFiles, set.remove(oldRel) != nil else { return false }
        set.insert(newRel)
        self.refusedFiles = set
        return true
    }

    /// Leave only the details of waiting photos to send, except for the changes in `kept`. Says
    /// whether there were any.
    @discardableResult
    mutating func downgradePendingPhotoContentToMetadataOnly(except kept: Set<String> = []) -> Bool {
        var changed = false
        for i in self.pending.indices where self.pending[i].isPhotoContent && !kept.contains(self.pending[i].id) {
            self.pending[i].delivery = .metadataOnly
            self.pending[i].contentHash = nil
            self.pending[i].notePayload = nil
            changed = true
        }
        return changed
    }

    init(
        id: String,
        name: String,
        displayLabel: String,
        bookmarkData: Data?,
        canonicalPath: String,
        isCloudProvider: Bool = false,
        mode: FolderMode = .settingUp,
        pausedBeforeSetup: Bool? = nil,
        returning: Bool = false,
        kinds: FolderKinds = .allOn,
        facet: FolderFacet? = nil,
        overlap: FolderOverlapTarget? = nil,
        spanFromMs: Int64? = nil,
        files: [String: FolderTrackedFile] = [:],
        pending: [FolderPendingEvent] = [],
        backfillTotal: Int = 0,
        backfillDone: Int = 0,
        itemsTakenIn: Int = 0,
        lastTakenInMs: Int64? = nil,
        lastCheckedMs: Int64? = nil,
        fallbackToDetails: Int = 0,
        cantRead: Int = 0,
        refusedFiles: Set<String>? = nil,
        attention: FolderAttention? = nil,
        downloadsFromCloud: Bool? = nil,
        cloudRequested: [String]? = nil,
        cloudWaiting: Int? = nil,
        photoPathOptedIn: Bool = false,
        photoHistoryOptedIn: Bool = false,
        keepOriginals: Bool = false,
        photoInterpretation: FolderPhotoInterpretation = .mixed,
        includeSoftwarePackages: Bool? = nil,
        excludedPackages: [String]? = nil,
        silentExcludedPackages: [String]? = nil,
        softwareSpanPrefixes: [String]? = nil,
        photoUncoveredSoftwarePrefixes: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.displayLabel = displayLabel
        self.bookmarkData = bookmarkData
        self.canonicalPath = canonicalPath
        self.isCloudProvider = isCloudProvider
        self.mode = mode
        self.pausedBeforeSetup = pausedBeforeSetup
        self.returning = returning
        self.kinds = kinds
        self.facet = facet
        self.overlap = overlap
        self.spanFromMs = spanFromMs
        self.files = files
        self.pending = pending
        self.backfillTotal = backfillTotal
        self.backfillDone = backfillDone
        self.itemsTakenIn = itemsTakenIn
        self.lastTakenInMs = lastTakenInMs
        self.lastCheckedMs = lastCheckedMs
        self.fallbackToDetails = fallbackToDetails
        self.cantRead = cantRead
        self.refusedFiles = (refusedFiles?.isEmpty == false) ? refusedFiles : nil
        self.attention = attention
        self.downloadsFromCloud = downloadsFromCloud
        self.cloudRequested = cloudRequested
        self.cloudWaiting = cloudWaiting
        self.photoPathOptedIn = photoPathOptedIn
        self.photoHistoryOptedIn = photoHistoryOptedIn
        self.keepOriginals = keepOriginals
        self.photoInterpretation = photoInterpretation
        self.includeSoftwarePackages = includeSoftwarePackages
        self.excludedPackages = excludedPackages
        self.silentExcludedPackages = silentExcludedPackages
        self.softwareSpanPrefixes = softwareSpanPrefixes
        self.photoUncoveredSoftwarePrefixes = photoUncoveredSoftwarePrefixes
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case displayLabel
        case bookmarkData
        case canonicalPath
        case isCloudProvider
        case mode
        case pausedBeforeSetup
        case returning
        case kinds
        case facet
        case overlap
        case spanFromMs, inventory
        case files
        case pending
        case backfillTotal
        case backfillDone
        case itemsTakenIn
        case lastTakenInMs
        case lastCheckedMs
        case fallbackToDetails
        case cantRead
        case refusedFiles
        case attention
        case downloadsFromCloud
        case cloudRequested
        case cloudWaiting
        case photoPathOptedIn
        case photoHistoryOptedIn
        case photoAwaitingInitialRange
        case keepOriginals
        case photoInterpretation
        case leftNames
        case photoInventoryOwed
        case includeSoftwarePackages
        case excludedPackages
        case silentExcludedPackages
        case softwareSpanPrefixes
        case photoUncoveredSoftwarePrefixes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.displayLabel = try c.decode(String.self, forKey: .displayLabel)
        self.bookmarkData = try c.decodeIfPresent(Data.self, forKey: .bookmarkData)
        self.canonicalPath = try c.decode(String.self, forKey: .canonicalPath)
        self.isCloudProvider = try c.decodeIfPresent(Bool.self, forKey: .isCloudProvider) ?? false
        self.mode = try c.decodeIfPresent(FolderMode.self, forKey: .mode) ?? .settingUp
        self.pausedBeforeSetup = try c.decodeIfPresent(Bool.self, forKey: .pausedBeforeSetup)
        self.returning = try c.decodeIfPresent(Bool.self, forKey: .returning) ?? false
        self.kinds = try c.decodeIfPresent(FolderKinds.self, forKey: .kinds) ?? .allOn
        self.facet = try c.decodeIfPresent(FolderFacet.self, forKey: .facet)
        self.overlap = try c.decodeIfPresent(FolderOverlapTarget.self, forKey: .overlap)
        self.spanFromMs = try c.decodeIfPresent(Int64.self, forKey: .spanFromMs)
        self.inventory = try c.decodeIfPresent(FolderInventory.self, forKey: .inventory)
        self.files = try c.decodeIfPresent([String: FolderTrackedFile].self, forKey: .files) ?? [:]
        self.pending = try c.decodeIfPresent([FolderPendingEvent].self, forKey: .pending) ?? []
        self.backfillTotal = try c.decodeIfPresent(Int.self, forKey: .backfillTotal) ?? 0
        self.backfillDone = try c.decodeIfPresent(Int.self, forKey: .backfillDone) ?? 0
        self.itemsTakenIn = try c.decodeIfPresent(Int.self, forKey: .itemsTakenIn) ?? 0
        self.lastTakenInMs = try c.decodeIfPresent(Int64.self, forKey: .lastTakenInMs)
        self.lastCheckedMs = try c.decodeIfPresent(Int64.self, forKey: .lastCheckedMs)
        self.fallbackToDetails = try c.decodeIfPresent(Int.self, forKey: .fallbackToDetails) ?? 0
        self.cantRead = try c.decodeIfPresent(Int.self, forKey: .cantRead) ?? 0
        let decodedRefused = try c.decodeIfPresent(Set<String>.self, forKey: .refusedFiles)
        self.refusedFiles = (decodedRefused?.isEmpty == false) ? decodedRefused : nil
        self.attention = try c.decodeIfPresent(FolderAttention.self, forKey: .attention)
        self.downloadsFromCloud = try c.decodeIfPresent(Bool.self, forKey: .downloadsFromCloud)
        self.cloudRequested = try c.decodeIfPresent([String].self, forKey: .cloudRequested)
        self.cloudWaiting = try c.decodeIfPresent(Int.self, forKey: .cloudWaiting)
        // Backwards-compatible defaults for pre-upgrade ledger.json files:
        self.photoPathOptedIn = try c.decodeIfPresent(Bool.self, forKey: .photoPathOptedIn) ?? false
        self.photoHistoryOptedIn = try c.decodeIfPresent(Bool.self, forKey: .photoHistoryOptedIn) ?? false
        self.photoAwaitingInitialRange = try c.decodeIfPresent(Bool.self, forKey: .photoAwaitingInitialRange)
        self.keepOriginals = try c.decodeIfPresent(Bool.self, forKey: .keepOriginals) ?? false
        self.photoInterpretation = try c.decodeIfPresent(FolderPhotoInterpretation.self, forKey: .photoInterpretation) ?? .mixed
        self.leftNames = try c.decodeIfPresent([String: Int64].self, forKey: .leftNames)
        self.photoInventoryOwed = try c.decodeIfPresent(Bool.self, forKey: .photoInventoryOwed)
        self.includeSoftwarePackages = try c.decodeIfPresent(Bool.self, forKey: .includeSoftwarePackages)
        self.excludedPackages = try c.decodeIfPresent([String].self, forKey: .excludedPackages)
        self.silentExcludedPackages = try c.decodeIfPresent([String].self, forKey: .silentExcludedPackages)
        self.softwareSpanPrefixes = try c.decodeIfPresent([String].self, forKey: .softwareSpanPrefixes)
        self.photoUncoveredSoftwarePrefixes = try c.decodeIfPresent([String].self, forKey: .photoUncoveredSoftwarePrefixes)
    }
}

/// On-disk ledger under Application Support/Folders/ledger.json. Zero journal identity.
nonisolated struct FolderLedger: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var v: Int = FolderLedger.currentVersion
    var folders: [FolderRecord] = []
    /// Folder IDs awaiting durable `POST .../folder/photos/configure { turn_off: true }` flush.
    var pendingPhotoTurnOffs: Set<String> = []

    init(
        v: Int = FolderLedger.currentVersion,
        folders: [FolderRecord] = [],
        pendingPhotoTurnOffs: Set<String> = []
    ) {
        self.v = v
        self.folders = folders
        self.pendingPhotoTurnOffs = pendingPhotoTurnOffs
    }

    enum CodingKeys: String, CodingKey {
        case v
        case folders
        case pendingPhotoTurnOffs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.v = try c.decode(Int.self, forKey: .v)
        self.folders = try c.decodeIfPresent([FolderRecord].self, forKey: .folders) ?? []
        self.pendingPhotoTurnOffs = try c.decodeIfPresent(Set<String>.self, forKey: .pendingPhotoTurnOffs) ?? []
    }
}

/// One content file included in a staged five-minute segment delivery.
nonisolated struct FolderStagedContentFile: Equatable, Sendable {
    var eventID: String
    var relPath: String
    var kind: FolderFileKind
    var extensionLower: String?
    var contentHash: String?
    var notePayload: String?
    var isRevision: Bool
    var needsImageConvert: Bool
}

/// One staged five-minute segment ready to send to `POST /app/devices/ingest`.
nonisolated struct FolderSegmentDelivery: Equatable, Sendable {
    var folderID: String
    var folderName: String
    var facet: String?
    var kinds: FolderKinds
    var window: FolderWindow
    var events: [FolderPendingEvent]
    var contentFiles: [FolderStagedContentFile]
}

/// Outcome of delivering one five-minute folder segment to the journal.
nonisolated enum FolderDeliveryOutcome: Equatable, Sendable {
    /// Segment accepted (`ok`, `duplicate` or `collision`).
    case delivered
    /// The owner removed this segment from the journal (`segment_removed`). Settled here like one it accepted,
    /// but nothing went in.
    case removedInJournal
    /// Segment accepted (`200 ok`), with specific relative paths whose content was refused.
    case deliveredWithRefusedContent([String])
    /// Every content file failed per-file validation (`400 folder_file_invalid`).
    case allFilesRefused([String])
    /// Permanent contract rejection (`400 folder_invalid`).
    case invalidPermanent
    /// Transient error, offline, capability absent, pairing changed, `503 journal_read_failed`, or `400 folder_ahead`.
    case hold
    /// Nothing was sent: iOS had called time and nothing else kept the app running. Not a try.
    case timeCalled

    /// Whether the journal took something in.
    var tookSomethingIn: Bool {
        switch self {
        case .delivered, .deliveredWithRefusedContent: true
        case .removedInJournal, .allFilesRefused, .invalidPermanent, .hold, .timeCalled: false
        }
    }
}

/// Deterministic SHA-256 hex digest helper.
nonisolated func folderSHA256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

nonisolated func folderEventID(folderID: String, relPath: String, verb: FolderActivityVerb, eventMs: Int64) -> String {
    let raw = "\(folderID):\(relPath):\(verb.rawValue):\(eventMs)"
    return folderSHA256Hex(Data(raw.utf8))
}
