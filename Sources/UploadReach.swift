// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import SolstonePhotosCore

/// What can be said of a connected journal once no count shows anything waiting.
nonisolated enum WaitingQuiet: Equatable, Sendable {
    /// Everything this device had for the journal is in it.
    case caughtUp
    /// Nothing waits, and nothing is known to have gone in from here yet.
    case nothingYet
    /// This device keeps something, or can't tell.
    case holding
}

/// A single read of what this device holds. A mobile interval can have three
/// parts, but contributes just one to the total. Glow has no status row.
nonisolated struct WaitingSnapshot: Equatable, Sendable {
    var mobileAggregateCount = 0
    var audioCount = 0
    var locationCount = 0
    var screencastCount = 0
    var watchCount = 0
    var calendarCount = 0
    var obsidianCount = 0
    var screenshotsCount = 0
    var photosCount = 0
    var foldersCount = 0
    var hiddenFolders = 0
    var safariCount = 0
    var glowCount = 0
    var importCount = 0
    var failed = 0
    var mobileKnown = true
    var safariKnown = true
    var keepsGlow = false
    /// A folder keeps something no count here shows.
    var foldersHoldMore = false
    var photosHoldMore = false
    /// An active source holds a permanently refused or unreadable item.
    var hasRefusedItem = false
    /// Obsidian is on and keeps notes that aren't in the send queue yet.
    var obsidianHoldsMore = false
    /// Screenshots is waiting for setup confirmation or its list cannot be read yet.
    var screenshotsHoldMore = false
    /// Calendar is waiting for setup confirmation or its store cannot be read yet.
    var calendarHoldsMore = false
    /// The paired journal is known to have taken something in from this device.
    var journalHasTakenIn = false
    /// The same, for what came from a watch.
    var journalHasTakenInFromWatch = false

    var total: Int {
        mobileAggregateCount + watchCount + calendarCount + obsidianCount + screenshotsCount
            + photosCount + foldersCount + safariCount + glowCount + importCount
    }

    var isKnown: Bool { mobileKnown && safariKnown }
    var backlog: WatchAwareBacklog { WatchAwareBacklog(total, known: isKnown) }
    var hasPendingFolderFiles: Bool { foldersCount + hiddenFolders > 0 }
    var keepsMore: Bool {
        keepsGlow || hiddenFolders > 0 || foldersHoldMore || photosHoldMore || obsidianHoldsMore
            || screenshotsHoldMore || calendarHoldsMore
    }
    var quiet: WaitingQuiet {
        if keepsMore || !isKnown { return .holding }
        return journalHasTakenIn && failed == 0 && !hasRefusedItem ? .caughtUp : .nothingYet
    }
    /// Nothing is kept back, and what came from a watch is known to have gone in too.
    var canSayWatchCaughtUp: Bool { quiet == .caughtUp && journalHasTakenInFromWatch }
    var fullPending: Int { total + hiddenFolders }
    var heldTotals: (failed: Int, pending: Int) { (failed, fullPending) }
    var confirmationCount: Int? { isKnown ? fullPending : nil }
    var canConfirmDelivery: Bool { quiet == .caughtUp && fullPending == 0 && failed == 0 }

    var rows: [WaitingRow] {
        [
            WaitingRow(source: .audio, count: audioCount),
            WaitingRow(source: .location, count: locationCount),
            WaitingRow(source: .screencast, count: screencastCount),
            WaitingRow(source: .watch, count: watchCount),
            WaitingRow(source: .calendar, count: calendarCount),
            WaitingRow(source: .obsidian, count: obsidianCount),
            WaitingRow(source: .screenshots, count: screenshotsCount),
            WaitingRow(source: .photos, count: photosCount),
            WaitingRow(source: .folders, count: foldersCount),
            WaitingRow(source: .safari, count: safariCount),
            WaitingRow(source: .import, count: importCount),
        ].filter { $0.count > 0 }
    }

    /// On this device lists these separately, beside glow and the individual item rows.
    var withoutItemRows: [WaitingRow] {
        [
            WaitingRow(source: .screenshots, count: screenshotsCount),
            WaitingRow(source: .folders, count: foldersCount),
            WaitingRow(source: .safari, count: safariCount),
            WaitingRow(source: .photos, count: photosCount),
        ].filter { $0.count > 0 || ($0.source == .safari && !safariKnown) }
    }
}

/// Read through to the observed holders on the main actor. Never cache a total
/// across a change to knowledge, a folder window closing or a watch handoff.
@MainActor
@Observable
final class WaitingSources {
    private let read: @MainActor () -> WaitingSnapshot

    private let mobileSegment: MobileSegmentTransferHolder

    var current: WaitingSnapshot { self.read() }

    /// Asking for the primary sources schedules a queue scan. Only Status needs it.
    var statusRows: [WaitingRow] {
        var value = self.current
        if value.mobileAggregateCount > 0 {
            value.audioCount = self.mobileSegment.primaryPendingCount(for: .audio)
            value.locationCount = self.mobileSegment.primaryPendingCount(for: .location)
            value.screencastCount = self.mobileSegment.primaryPendingCount(for: .screencast)
        }
        return value.rows
    }

    init(
        mobileSegment: MobileSegmentTransferHolder,
        watch: WatchUploaderHolder,
        share: ShareTransferHolder,
        calendar: CalendarTransferHolder? = nil,
        safari: SafariSourceModel? = nil,
        obsidian: ObsidianTransferHolder? = nil,
        screenshots: @escaping @MainActor () -> Int = { 0 },
        photos: @escaping @MainActor () -> Int = { 0 },
        folders: @escaping @MainActor () -> (shown: Int, full: Int) = { (0, 0) },
        foldersHoldMore: @escaping @MainActor () -> Bool = { false },
        photosHoldMore: @escaping @MainActor () -> Bool = { false },
        hasRefusedItem: @escaping @MainActor () -> Bool = { false },
        obsidianHoldsMore: @escaping @MainActor () -> Bool = { false },
        screenshotsHoldMore: @escaping @MainActor () -> Bool = { false },
        calendarHoldsMore: @escaping @MainActor () -> Bool = { false },
        glow: @escaping @MainActor () -> (pending: Int, failed: Int) = { (0, 0) },
        keepsGarminGlow: @escaping @MainActor () -> Bool = { false },
        journalHasTakenIn: @escaping @MainActor () -> Bool = { false },
        journalHasTakenInFromWatch: @escaping @MainActor () -> Bool = { false }
    ) {
        self.mobileSegment = mobileSegment
        self.read = {
            let files = folders()
            let glows = glow()
            var result = uploadInventory(
                mobileSegment: mobileSegment, watch: watch, share: share, calendar: calendar,
                safari: safari, obsidian: obsidian, screenshotsPending: screenshots(),
                photosPending: photos(), foldersPending: files.shown,
                glowPending: glows.pending, glowFailed: glows.failed
            )
            result.hiddenFolders = files.full - files.shown
            result.mobileKnown = mobileSegment.waitingIsKnown
            result.safariKnown = safari?.waitingIsKnown != false
            result.keepsGlow = watch.keepsGlow || keepsGarminGlow()
            result.foldersHoldMore = foldersHoldMore()
            result.photosHoldMore = photosHoldMore()
            result.hasRefusedItem = hasRefusedItem()
            result.obsidianHoldsMore = obsidianHoldsMore()
            result.screenshotsHoldMore = screenshotsHoldMore()
            result.calendarHoldsMore = calendarHoldsMore()
            result.journalHasTakenIn = journalHasTakenIn()
            result.journalHasTakenInFromWatch = journalHasTakenInFromWatch()
            return result
        }
    }
}

@MainActor
private func uploadInventory(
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
) -> WaitingSnapshot {
    WaitingSnapshot(
        mobileAggregateCount: mobileSegment.pendingCount,
        watchCount: watch.pendingCount,
        calendarCount: calendar?.pendingCount ?? 0,
        obsidianCount: obsidian?.pendingCount ?? 0,
        screenshotsCount: screenshotsPending,
        photosCount: photosPending,
        foldersCount: foldersPending,
        safariCount: safari?.waitingCount ?? 0,
        glowCount: glowPending,
        importCount: share.pendingCount,
        failed: mobileSegment.failedCount + watch.failedCount + share.failedCount + (calendar?.failedCount ?? 0)
            + (safari?.failedCount ?? 0) + (obsidian?.failedCount ?? 0) + glowFailed
    )
}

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
    uploadInventory(
        mobileSegment: mobileSegment, watch: watch, share: share, calendar: calendar,
        safari: safari, obsidian: obsidian, screenshotsPending: screenshotsPending,
        photosPending: photosPending, foldersPending: foldersPending,
        glowPending: glowPending, glowFailed: glowFailed
    ).heldTotals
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
