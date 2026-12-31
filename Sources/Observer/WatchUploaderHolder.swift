// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation

@MainActor
@Observable
final class WatchUploaderHolder {
    let transferEngine: TransferEngine
    private let mirror: TransferStatusMirror
    let sourceKey: String
    var removeStaging: (@MainActor @Sendable (UUID) -> Void)?

    init(
        transferEngine: TransferEngine,
        mirror: TransferStatusMirror,
        sourceKey: String = ObserverAudioTransferSource.watch
    ) {
        self.transferEngine = transferEngine
        self.mirror = mirror
        self.sourceKey = sourceKey
    }

    // A nil result means that the pending directory couldn't be checked.
    var pendingGlowPieces: Bool? = false
    var keepsGlow: Bool { self.pendingGlowPieces != false }
    var hasWatchGlow: Bool {
        self.pendingGlowPieces == true || (self.mirror.sources["glow"]?.watchGlowQueuedCount ?? 0) > 0
    }
    var queueReady: Bool { self.mirror.queueReady }

    var pendingCount: Int {
        self.status.queuedCount
    }

    var failedCount: Int {
        self.status.attentionCount
    }

    /// Held refusals the engine is pacing. Counted in `failedCount`; see `sendableUploadTotals`.
    var refusalPacedCount: Int {
        self.status.refusalPacedCount
    }

    var inFlightCount: Int {
        self.status.inFlightCount
    }

    var recentBytesPerSecond: Double {
        self.status.bytesPerSecond
    }

    var confirmedActiveTransferCount: Int {
        self.status.inFlightCount
    }

    var recentErrorCount: Int {
        self.status.recentErrorCount
    }

    var lastUploadAt: Date? {
        self.status.lastDeliveredAt
    }

    var lastError: String? {
        self.status.lastErrorDetail
    }

    /// The source's transfer error, only while it is still recent at `now`.
    func recentError(now: Date) -> TransferRecentError? {
        TransferRecentError.evaluate(self.status, now: now)
    }

    var deliveredCount: Int {
        self.status.deliveredCount
    }

    func syncStateDetail() async -> SourceSyncStateDetail {
        await SourceSyncStateDetail.build(from: self.transferEngine, sourceKey: self.sourceKey)
    }

    private var status: TransferSourceStatusSnapshot {
        self.mirror.sources[self.sourceKey] ?? TransferSourceStatusSnapshot(
            queuedCount: 0,
            attentionCount: 0,
            inFlightCount: 0,
            deliveredCount: 0,
            droppedCount: 0,
            lastDeliveredAt: nil,
            lastErrorDetail: nil,
            recentErrorCount: 0,
            bytesPerSecond: 0
        )
    }
}
