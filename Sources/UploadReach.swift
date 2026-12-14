// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstonePhotosCore

@MainActor
func uploadTotals(
    mobileSegment: MobileSegmentTransferHolder,
    watch: WatchUploaderHolder,
    share: ShareTransferHolder,
    calendar: CalendarTransferHolder? = nil,
    safari: SafariSourceModel? = nil,
    obsidian: ObsidianTransferHolder? = nil,
    screenshotsPending: Int = 0,
    photosPending: Int = 0,
    foldersPending: Int = 0,
    glowPending: Int = 0,
    glowFailed: Int = 0
) -> (failed: Int, pending: Int) {
    (
        failed: mobileSegment.failedCount + watch.failedCount + share.failedCount + (calendar?.failedCount ?? 0)
            + (safari?.failedCount ?? 0) + (obsidian?.failedCount ?? 0) + glowFailed,
        pending: mobileSegment.pendingCount + watch.pendingCount + share.pendingCount + (calendar?.pendingCount ?? 0)
            + (safari?.waitingCount ?? 0) + (obsidian?.pendingCount ?? 0) + screenshotsPending + photosPending
            + foldersPending + glowPending
    )
}

/// What the background drain and finish-syncing wait on: `uploadTotals` less the refusals the
/// engine is pacing and the source files no drain sends: those held until the journal takes
/// them, and items held while a source is paused, auth-held, or cannot read. The owner's held
/// count stays `uploadTotals`.
@MainActor
func sendableUploadTotals(
    mobileSegment: MobileSegmentTransferHolder,
    watch: WatchUploaderHolder,
    share: ShareTransferHolder,
    calendar: CalendarTransferHolder? = nil,
    safari: SafariSourceModel? = nil,
    obsidian: ObsidianTransferHolder? = nil,
    screenshotsPending: Int = 0,
    screenshotsUnsendable: Int = 0,
    photosPending: Int = 0,
    photosUnsendable: Int = 0,
    foldersPending: Int = 0,
    foldersUnsendable: Int = 0,
    glowPending: Int = 0,
    glowFailed: Int = 0,
    glowRefusalPaced: Int = 0,
    glowUnsendable: Int = 0
) -> (failed: Int, pending: Int) {
    let totals = uploadTotals(
        mobileSegment: mobileSegment,
        watch: watch,
        share: share,
        calendar: calendar,
        safari: safari,
        obsidian: obsidian,
        screenshotsPending: screenshotsPending,
        photosPending: photosPending,
        foldersPending: foldersPending,
        glowPending: glowPending,
        glowFailed: glowFailed
    )
    let paced = mobileSegment.refusalPacedCount + watch.refusalPacedCount + share.refusalPacedCount
        + (calendar?.refusalPacedCount ?? 0) + (safari?.refusalPacedCount ?? 0)
        + (obsidian?.refusalPacedCount ?? 0) + glowRefusalPaced
    let held = share.unsendableCount + (calendar?.unsendableCount ?? 0) + (safari?.unsendableCount ?? 0)
        + (obsidian?.unsendableCount ?? 0) + screenshotsUnsendable + photosUnsendable + foldersUnsendable
        + glowUnsendable
    return (failed: max(0, totals.failed - paced), pending: max(0, totals.pending - held))
}

@MainActor
func captureUploadTotals(
    mobileSegment: MobileSegmentTransferHolder,
    watch: WatchUploaderHolder,
    calendar: CalendarTransferHolder? = nil,
    obsidian: ObsidianTransferHolder? = nil
) -> (failed: Int, pending: Int) {
    (
        failed: mobileSegment.failedCount + watch.failedCount + (calendar?.failedCount ?? 0) + (obsidian?.failedCount ?? 0),
        pending: mobileSegment.pendingCount + watch.pendingCount + (calendar?.pendingCount ?? 0) + (obsidian?.pendingCount ?? 0)
    )
}

nonisolated struct TransferBackoffStatus: Equatable, Sendable {
    var backoffPendingCount: Int
    var endpointHeld: Bool
}

@MainActor
func uploadBackoff(mirror: TransferStatusMirror) -> TransferBackoffStatus {
    TransferBackoffStatus(
        backoffPendingCount: mirror.backoffPendingCount,
        endpointHeld: mirror.endpointHeld
    )
}

@MainActor
func uploadInFlight(
    mobileSegment: MobileSegmentTransferHolder,
    watch: WatchUploaderHolder,
    share: ShareTransferHolder,
    calendar: CalendarTransferHolder? = nil
) -> Int {
    mobileSegment.inFlightCount + watch.inFlightCount + share.inFlightCount + (calendar?.inFlightCount ?? 0)
}

@MainActor
func uploadFailedTotal(
    mobileSegment: MobileSegmentTransferHolder,
    watch: WatchUploaderHolder,
    share: ShareTransferHolder
) -> Int {
    uploadTotals(
        mobileSegment: mobileSegment,
        watch: watch,
        share: share
    ).failed
}

nonisolated func lastSyncedAt(_ dates: [Date?]) -> Date? {
    dates.compactMap { $0 }.max()
}

@MainActor
func lastSyncedAt(
    mobileSegment: MobileSegmentTransferHolder,
    watch: WatchUploaderHolder,
    share: ShareTransferHolder
) -> Date? {
    lastSyncedAt([
        mobileSegment.lastUploadAt,
        watch.lastUploadAt,
        share.lastUploadAt,
    ])
}

@MainActor
func lastCaptureSyncedAt(
    mobileSegment: MobileSegmentTransferHolder,
    watch: WatchUploaderHolder
) -> Date? {
    lastSyncedAt([
        mobileSegment.lastUploadAt,
        watch.lastUploadAt,
    ])
}

/// Send-queue items being sent now, of every source. A drain that counted only some sources
/// would end while another source's upload is still out.
@MainActor
func uploadInFlight(mirror: TransferStatusMirror) -> Int {
    mirror.inFlightCount
}

/// Active transfers across all send-queue sources plus direct folder uploads.
@MainActor
func activeTransferCount(mirror: TransferStatusMirror, foldersInFlight: Int = 0) -> Int {
    mirror.inFlightCount + foldersInFlight
}

/// Aggregate throughput across all send-queue sources, evaluated at `now` so
/// completed transfers decay to zero once `TransferByteWindow.windowSeconds` elapses
/// even when no further transfer-engine transition fires.
@MainActor
func aggregateTransferBytesPerSecond(mirror: TransferStatusMirror, now: Date = Date()) -> Double {
    if !mirror.aggregateByteWindow.isEmpty {
        return mirror.aggregateByteWindow.bytesPerSecond(now: now)
    }
    guard mirror.aggregateBytesPerSecond > 0, let updatedAt = mirror.lastUpdatedAt else {
        return 0
    }
    return now.timeIntervalSince(updatedAt) < TransferByteWindow.windowSeconds
        ? mirror.aggregateBytesPerSecond
        : 0
}

/// Queued and remaining sendable payload bytes across all send-queue sources (excluding
/// unsendable/sourceGate-blocked sources) plus direct deliverable folder content bytes.
@MainActor
func sendableUploadBytes(
    mirror: TransferStatusMirror,
    excludedSourceKeys: Set<String> = [],
    foldersSendableBytes: Int64 = 0
) -> (totalBytes: Int64, remainingBytes: Int64) {
    var total: Int64 = max(0, foldersSendableBytes)
    var sent: Int64 = 0
    for (sourceKey, status) in mirror.sources {
        guard !excludedSourceKeys.contains(sourceKey), !status.authHeld else { continue }
        let sourceTotal = max(Int64(0), status.queuedBytes)
        let sourceSent = min(max(Int64(0), status.inFlightBytesSent), sourceTotal)
        total &+= sourceTotal
        sent &+= sourceSent
    }
    return (totalBytes: total, remainingBytes: max(0, total - sent))
}

@MainActor
func sendableUploadBytes(
    mirror: TransferStatusMirror,
    share: ShareTransferHolder? = nil,
    calendar: CalendarTransferHolder? = nil,
    safari: SafariSourceModel? = nil,
    obsidian: ObsidianTransferHolder? = nil,
    screenshotsPending: Int = 0,
    screenshotsUnsendable: Int = 0,
    photosPending: Int = 0,
    photosUnsendable: Int = 0,
    foldersSendableBytes: Int64 = 0
) -> (totalBytes: Int64, remainingBytes: Int64) {
    var excluded: Set<String> = []
    if let share, share.isPairingRefused || (share.pendingCount > 0 && share.pendingCount <= share.unsendableCount) {
        excluded.insert(ObserverAudioTransferSource.share)
    }
    if let calendar, calendar.pendingCount > 0 && calendar.pendingCount <= calendar.unsendableCount {
        excluded.insert(CalendarTransfer.sourceKey)
    }
    if let safari, safari.waitingCount > 0 && !safari.hasSendableBacklog {
        excluded.insert("browser")
    }
    if let obsidian, obsidian.pendingCount > 0 && obsidian.pendingCount <= obsidian.unsendableCount {
        excluded.insert(ObsidianTransfer.sourceKey)
    }
    if screenshotsPending > 0 && screenshotsPending <= screenshotsUnsendable {
        excluded.insert(ScreenshotsWire.sourceKey)
    }
    if photosPending > 0 && photosPending <= photosUnsendable {
        excluded.insert(PhotosLibraryWire.sourceKey)
    }
    return sendableUploadBytes(
        mirror: mirror,
        excludedSourceKeys: excluded,
        foldersSendableBytes: foldersSendableBytes
    )
}
