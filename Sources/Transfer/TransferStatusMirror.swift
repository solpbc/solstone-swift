// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation

nonisolated struct TransferCounters: Codable, Equatable, Sendable {
    var queuedCount: Int
    var attentionCount: Int
    var inFlightCount: Int
    var deliveredCount: Int
    var droppedCount: Int

    static let empty = TransferCounters(
        queuedCount: 0,
        attentionCount: 0,
        inFlightCount: 0,
        deliveredCount: 0,
        droppedCount: 0
    )
}

/// Runtime status for one `sourceKey`. Counters and timestamps are rebuilt in
/// memory and are not persisted as derived state.
nonisolated struct TransferSourceStatusSnapshot: Codable, Equatable, Sendable {
    var queuedCount: Int
    var attentionCount: Int
    var inFlightCount: Int
    var deliveredCount: Int
    var droppedCount: Int
    var lastDeliveredAt: Date?
    var lastErrorDetail: String?
    var recentErrorCount: Int
    var bytesPerSecond: Double
    /// Of `attentionCount`, the refusals the engine is pacing: nothing sends them until a new
    /// connection's round offers them again, so a drain has nothing to wait for on their account.
    /// They stay in `attentionCount`, which is what the owner sees as held.
    var refusalPacedCount = 0
    /// Of `attentionCount`, saved imports waiting for owner preview & confirmation in the journal.
    var readyToReviewCount = 0
    /// Of `attentionCount`, saved imports whose waiting copy in the journal expired while local bytes remain.
    var reviewExpiredCount = 0
    /// `true` when the journal refused this device's pairing (`401`/`403`) on this source,
    /// holding queued items in place until a new connection or pairing change clears the hold.
    var authHeld = false
    /// Total queued payload bytes across non-conflicted, non-auth-held items for this source.
    var queuedBytes: Int64 = 0
    /// Live in-flight bytes already sent for this source (confirmed resumable chunks + single-POST `didSendBodyData`).
    var inFlightBytesSent: Int64 = 0
    /// When `lastErrorDetail` happened, and the times of the errors since the source's last delivery.
    var lastErrorAt: Date?
    var errorTimesSinceDelivery: [Date]?
    /// Of `queuedCount` on `"glow"`, items originating on Apple Watch (gated by `"glow_watch"`).
    var watchGlowQueuedCount = 0
    /// Of `watchGlowQueuedCount`, items with sound from a Garmin watch (gated by `"glow_opus"`).
    var opusGlowQueuedCount = 0
    /// Of `attentionCount` on `"glow"`, items the owner can usefully send again.
    var retryableGlowCount = 0
}

/// Live confirmed progress for a resumable import upload.
nonisolated struct TransferResumableProgress: Codable, Equatable, Sendable {
    var bytesSent: Int64
    var bytesTotal: Int64
    var phase: TransferResumablePhase
    var isResuming: Bool
    var chunkBytes: Int

    init(
        bytesSent: Int64,
        bytesTotal: Int64,
        phase: TransferResumablePhase,
        isResuming: Bool = false,
        chunkBytes: Int = ResumableImportDefaults.chunkBytes
    ) {
        self.bytesSent = bytesSent
        self.bytesTotal = bytesTotal
        self.phase = phase
        self.isResuming = isResuming
        self.chunkBytes = chunkBytes
    }
}

/// In-memory status for one queued, attention, or in-flight item. The manifest
/// is the stable item contract; convenience properties forward common fields.
nonisolated struct TransferItemSnapshot: Codable, Equatable, Sendable {
    var manifest: TransferManifest
    var state: TransferRuntimeState
    var attempts: Int
    /// The journal turned this item away for its own envelope and nothing it was refused under
    /// has changed: the round on a new connection skips it until a day has passed, the app or
    /// journal is updated, or the owner retries it. Decided by the engine; screens read it and
    /// never work it out themselves.
    var refusalPaced: Bool
    /// Live confirmed resumable progress for queued/in-flight resumable import items.
    var resumableProgress: TransferResumableProgress? = nil

    var itemID: UUID {
        self.manifest.itemID
    }

    var sourceKey: String {
        self.manifest.sourceKey
    }

    var createdAt: Date {
        self.manifest.createdAt
    }

    var nextAttemptAt: Date? {
        self.manifest.nextAttemptAt
    }
}

/// Transfer status is rebuilt from durable queued and attention items plus the
/// current process's in-flight work. Across relaunch, queued and attention
/// items are rebuilt from disk and in-flight starts empty. Runtime-only fields,
/// including lastDeliveredAt, lastErrorDetail, recentErrorCount, throughput,
/// deliveredCount, droppedCount, and attempts, reset on relaunch. A restored
/// item may have a persisted nextAttemptAt while its attempts value is 0.
nonisolated struct TransferStatusSnapshot: Codable, Equatable, Sendable {
    var counters: TransferCounters
    var paused: Bool
    var policyPaused: Bool
    var backoffPendingCount: Int
    var soonestNextAttemptAt: Date?
    var endpointHeld: Bool
    var lastEventSummary: String?
    var lastUpdatedAt: Date
    var sources: [String: TransferSourceStatusSnapshot]
    var aggregateBytesPerSecond: Double
    var heldItemIDs: Set<UUID> = []
    var resumableProgressByItemID: [UUID: TransferResumableProgress] = [:]
    var advertisedResumableThresholdBytes: Int64 = ResumableImportDefaults.thresholdBytes
    var aggregateByteWindow: TransferByteWindow = TransferByteWindow()
    /// Monotonic engine snapshot sequence; `0` denotes an unsequenced test fixture snapshot.
    var sequence: UInt64 = 0
}

@MainActor
@Observable
final class TransferStatusMirror {
    private(set) var queueReady = false

    func didStartQueue(_ snapshot: TransferStatusSnapshot) {
        self.apply(snapshot: snapshot)
        self.queueReady = true
    }

    private(set) var queuedCount = 0
    private(set) var attentionCount = 0
    private(set) var inFlightCount = 0
    private(set) var deliveredCount = 0
    private(set) var droppedCount = 0
    private(set) var paused = false
    private(set) var policyPaused = false
    private(set) var backoffPendingCount = 0
    private(set) var soonestNextAttemptAt: Date?
    private(set) var endpointHeld = false
    private(set) var lastEventSummary: String?
    private(set) var lastUpdatedAt: Date?
    private(set) var sources: [String: TransferSourceStatusSnapshot] = [:]
    private(set) var aggregateBytesPerSecond = 0.0
    private(set) var applyCount = 0
    private(set) var heldItemIDs: Set<UUID> = []
    private(set) var resumableProgressByItemID: [UUID: TransferResumableProgress] = [:]
    private(set) var advertisedResumableThresholdBytes: Int64 = ResumableImportDefaults.thresholdBytes
    private(set) var aggregateByteWindow = TransferByteWindow()
    @ObservationIgnored private var lastAppliedSequence: UInt64 = 0

    func apply(snapshot: TransferStatusSnapshot) {
        if snapshot.sequence > 0 {
            guard snapshot.sequence > self.lastAppliedSequence else { return }
            self.lastAppliedSequence = snapshot.sequence
        }
        self.queuedCount = snapshot.counters.queuedCount
        self.attentionCount = snapshot.counters.attentionCount
        self.inFlightCount = snapshot.counters.inFlightCount
        self.deliveredCount = snapshot.counters.deliveredCount
        self.droppedCount = snapshot.counters.droppedCount
        self.paused = snapshot.paused
        self.policyPaused = snapshot.policyPaused
        self.backoffPendingCount = snapshot.backoffPendingCount
        self.soonestNextAttemptAt = snapshot.soonestNextAttemptAt
        self.endpointHeld = snapshot.endpointHeld
        self.lastEventSummary = snapshot.lastEventSummary
        self.lastUpdatedAt = snapshot.lastUpdatedAt
        self.sources = snapshot.sources
        self.aggregateBytesPerSecond = snapshot.aggregateBytesPerSecond
        self.heldItemIDs = snapshot.heldItemIDs
        self.resumableProgressByItemID = snapshot.resumableProgressByItemID
        self.advertisedResumableThresholdBytes = snapshot.advertisedResumableThresholdBytes
        self.aggregateByteWindow = snapshot.aggregateByteWindow
        self.applyCount += 1
    }
}

/// A transfer error that is still news: it happened in the last 15 minutes and no delivery on its
/// source succeeded at or after it. Decided when it is shown, never when the engine last updated,
/// so an old error ages out even when nothing else happens.
nonisolated struct TransferRecentError: Equatable, Sendable {
    static let window: TimeInterval = 15 * 60

    let detail: String
    let at: Date
    /// Errors in the window after the source's last delivery, this one included.
    let count: Int

    static func evaluate(_ status: TransferSourceStatusSnapshot, now: Date) -> TransferRecentError? {
        guard let detail = status.lastErrorDetail, let at = status.lastErrorAt else { return nil }
        let floor = now.addingTimeInterval(-Self.window)
        func isRecent(_ time: Date) -> Bool {
            // A time a little past `now` is a fresh error read by a slower clock, not an old one.
            guard time >= floor else { return false }
            guard let delivered = status.lastDeliveredAt else { return true }
            return time > delivered
        }
        guard isRecent(at) else { return nil }
        let count = (status.errorTimesSinceDelivery ?? [at]).filter(isRecent).count
        return TransferRecentError(detail: detail, at: at, count: max(1, count))
    }
}
