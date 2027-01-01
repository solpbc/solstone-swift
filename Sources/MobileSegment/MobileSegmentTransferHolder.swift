// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation

private struct MobileSegmentFacetTransferCounts: Equatable, Sendable {
    var pendingCount = 0
    var failedCount = 0

    static let empty = MobileSegmentFacetTransferCounts()
}

@MainActor
@Observable
final class MobileSegmentTransferHolder {
    let transferEngine: TransferEngine
    let mirror: TransferStatusMirror
    private let uploader: MobileSegmentUploader
    let sourceKey: String
    private var facetTransferCounts: [MobileSegmentSource: MobileSegmentFacetTransferCounts] = [:]
    private var primaryPendingTransferCounts: [MobileSegmentSource: Int] = [:]
    @ObservationIgnored
    private var facetSummaryRefreshTask: Task<Void, Never>?
    @ObservationIgnored
    private var facetSummaryRefreshApplyCount = -1
    @ObservationIgnored
    private var scheduledFacetSummaryRefreshApplyCount = -1

    init(
        transferEngine: TransferEngine,
        mirror: TransferStatusMirror,
        uploader: MobileSegmentUploader,
        sourceKey: String = ObserverAudioTransferSource.mobileSegment
    ) {
        self.transferEngine = transferEngine
        self.mirror = mirror
        self.uploader = uploader
        self.sourceKey = sourceKey
    }

    var pendingCount: Int {
        self.status.queuedCount + self.uploader.pendingCount
    }

    /// The queue must have started and no unchecked recording can still add to `pendingCount`.
    var waitingIsKnown: Bool {
        self.mirror.queueReady && self.uploader.uncheckedRecordings.isEmpty
    }

    /// No-double-count invariant: a segment is in exactly one of three states:
    /// store `pending/` before enqueue, store `failed/` (with or without a
    /// `failure.json` sidecar), or an engine item. The pending dir is removed
    /// only after enqueue returns; the engine records queued state only after
    /// `commitStagedItem` succeeds.
    var failedCount: Int {
        self.status.attentionCount + self.uploader.failedCount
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

    var lastError: String? {
        self.status.lastErrorDetail
    }

    /// The source's transfer error, only while it is still recent at `now`.
    func recentError(now: Date) -> TransferRecentError? {
        TransferRecentError.evaluate(self.status, now: now)
    }

    var lastUploadAt: Date? {
        self.status.lastDeliveredAt
    }

    var deliveredCount: Int {
        self.status.deliveredCount
    }

    /// The oldest not-yet-delivered item's creation time, and the most recently
    /// stuck (attention) item's reason, for the sync-state diagnostic export.
    /// Both need an actor hop (`TransferEngine.itemSnapshots` is not mirrored
    /// into the synchronous `TransferStatusMirror` snapshot the other counts
    /// above read from).
    func syncStateDetail() async -> SourceSyncStateDetail {
        await SourceSyncStateDetail.build(from: self.transferEngine, sourceKey: self.sourceKey)
    }

    func summary(for source: MobileSegmentSource) -> MobileSegmentSourceSummary {
        self.scheduleFacetSummaryRefreshIfNeeded()
        let storeSummary = self.uploader.summary(for: source)
        let transferCounts = self.facetTransferCounts[source] ?? .empty
        return MobileSegmentSourceSummary(
            pendingCount: storeSummary.pendingCount + transferCounts.pendingCount,
            failedCount: storeSummary.failedCount + transferCounts.failedCount,
            lastUploadAt: self.lastUploadAt
        )
    }

    /// A bundled part can be waiting without contributing a second item to the total.
    func deliveryLine(for source: MobileSegmentSource) -> String {
        let count = self.primaryPendingCount(for: source)
        if count == 0 {
            if self.summary(for: source).pendingCount > 0 { return AppStrings.ios_location_deliverywaitingline() }
            if !self.waitingIsKnown { return SafariVocabulary.unreadableCompact }
        }
        switch source {
        case .audio: return AudioDetailPresentation.deliverySummary(pending: count).line
        case .location: return LocationDetailPresentation.deliverySummary(pending: count).line
        case .screencast: return ScreencastDetailPresentation.deliverySummary(pending: count).line
        }
    }

    /// Queued sealed segments whose primary (owner-recognizable origin) source is `source`.
    /// Each queued segment is attributed to at most one source (screen > audio > location),
    /// so per-source waiting counts match the aggregate waiting count without duplicating bundled facets.
    func primaryPendingCount(for source: MobileSegmentSource) -> Int {
        self.scheduleFacetSummaryRefreshIfNeeded()
        return self.uploader.primaryPendingCount(for: source) + (self.primaryPendingTransferCounts[source] ?? 0)
    }

    func refreshFacetSummaries() async {
        let applyCount = self.mirror.applyCount
        let snapshots = await self.transferEngine.itemSnapshots(sourceKey: self.sourceKey)
        guard !Task.isCancelled else { return }
        self.applyFacetTransferCounts(from: snapshots)
        self.facetSummaryRefreshApplyCount = applyCount
        self.scheduledFacetSummaryRefreshApplyCount = -1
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

    private func scheduleFacetSummaryRefreshIfNeeded() {
        let applyCount = self.mirror.applyCount
        guard applyCount != self.facetSummaryRefreshApplyCount,
              applyCount != self.scheduledFacetSummaryRefreshApplyCount
        else { return }
        self.scheduledFacetSummaryRefreshApplyCount = applyCount
        self.facetSummaryRefreshTask?.cancel()
        self.facetSummaryRefreshTask = Task { [weak self] in
            await self?.refreshFacetSummaries()
        }
    }

    private func applyFacetTransferCounts(from snapshots: [TransferItemSnapshot]) {
        var counts: [MobileSegmentSource: MobileSegmentFacetTransferCounts] = [:]
        var primaryPending: [MobileSegmentSource: Int] = [:]
        for snapshot in snapshots {
            let sources = Set(snapshot.manifest.payloadParts.compactMap { MobileSegmentSource(payloadKind: $0.kind) })
            switch snapshot.state {
            case .queued, .dispatching, .held, .paused, .salvaged, .staged:
                if let primary = MobileSegmentSource.primary(among: sources) {
                    primaryPending[primary, default: 0] += 1
                }
            case .attention, .delivered, .dropped:
                break
            }
            for source in sources {
                switch snapshot.state {
                case .queued, .dispatching, .held, .paused, .salvaged, .staged:
                    counts[source, default: .empty].pendingCount += 1
                case .attention:
                    counts[source, default: .empty].failedCount += 1
                case .delivered, .dropped:
                    break
                }
            }
        }
        self.facetTransferCounts = counts
        self.primaryPendingTransferCounts = primaryPending
    }
}
