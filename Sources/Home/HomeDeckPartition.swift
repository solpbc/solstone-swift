// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// Categorizes local device sources for the Active-Only + Quiet Fold Home deck.
nonisolated struct HomeDeckItem: Identifiable, Equatable, Sendable {
    let route: SourceRoute
    let source: Source

    var id: String { self.route.id }
}

nonisolated struct HomeDeckPartition: Equatable, Sendable {
    /// Sources rendered as full tiles on the primary Home deck grid:
    /// high-touch interactive sources (`audio`, `screen`), any promoted `.needsAttention`
    /// background feeders, and healthy active background feeders while the deck stays small.
    let primaryTiles: [HomeDeckItem]
    /// Healthy active steady background feeders tucked into the collapsible
    /// `running quietly (N)` fold below the primary deck grid.
    let quietFoldRows: [HomeDeckItem]

    static func isHighTouch(_ route: SourceRoute) -> Bool {
        switch route {
        case .audio, .screencast:
            true
        case .location, .calendar, .obsidian, .screenshots, .photos, .folders, .safari, .watch:
            false
        }
    }

    static func isActiveOnDevice(_ state: SourceState) -> Bool {
        switch state {
        case .off, .readyToSetUp:
            false
        case .enrolling, .checking, .active, .paused, .needsAttention:
            true
        }
    }

    /// Partitions local device sources into primary deck tiles and `running quietly (N)` rows.
    ///
    /// Rules:
    /// - High-touch interactive tiles (`audio`, `screen`) ALWAYS appear in `primaryTiles`,
    ///   even when `.off` or `.readyToSetUp`.
    /// - Steady background feeders stay hidden inside `+ add more` while `.off` or `.readyToSetUp`.
    /// - Any steady background feeder that is NOT quietly running (`.needsAttention`, `.paused`,
    ///   `.enrolling`, `.checking`) ALWAYS stays promoted in `primaryTiles` so `"running quietly (N)"`
    ///   and its green status dot are strictly truthful (never folded, never duplicated into a top banner).
    /// - Actively running steady background feeders (`.active`) tuck into `quietFoldRows` if and only if:
    ///   `runningBackground.count >= 2 && (runningBackground.count > 2 || totalActiveSources >= 5)`.
    static func partition(_ items: [HomeDeckItem], localStart: Bool = false) -> HomeDeckPartition {
        func primary(_ item: HomeDeckItem) -> Bool {
            Self.isHighTouch(item.route)
                || (localStart && item.route == .location && !Self.isActiveOnDevice(item.source.state))
        }

        var highTouch: [HomeDeckItem] = []
        var activeHighTouchCount = 0
        var promotedBackground: [HomeDeckItem] = []
        var runningBackground: [HomeDeckItem] = []

        for item in items {
            if primary(item) {
                highTouch.append(item)
                if Self.isActiveOnDevice(item.source.state) {
                    activeHighTouchCount += 1
                }
                continue
            }
            guard Self.isActiveOnDevice(item.source.state) else {
                continue
            }
            if item.source.state == .active {
                runningBackground.append(item)
            } else {
                promotedBackground.append(item)
            }
        }

        let totalActiveSources = activeHighTouchCount + promotedBackground.count + runningBackground.count
        let shouldFoldRunningBackground = runningBackground.count >= 2
            && (runningBackground.count > 2 || totalActiveSources >= 5)

        if shouldFoldRunningBackground {
            return HomeDeckPartition(
                primaryTiles: highTouch + promotedBackground,
                quietFoldRows: runningBackground
            )
        }

        // Preserve canonical ordering on the primary grid when unfolded (high-touch + visible background).
        var unfoldedPrimary: [HomeDeckItem] = []
        for item in items {
            if primary(item) || Self.isActiveOnDevice(item.source.state) {
                unfoldedPrimary.append(item)
            }
        }
        return HomeDeckPartition(primaryTiles: unfoldedPrimary, quietFoldRows: [])
    }
}

/// Shared, deduplicated live import summary consumed identically by `DayHomeView`,
/// `StatusPane`, `HomeImportTile`, and `ImportView`.
nonisolated struct HomeImportSummary: Equatable, Sendable {
    /// Staged journal reviews from `GET /app/sources/api/catalog` that do NOT already appear
    /// in this device's local `ShareTransferHolder.reviewItems`.
    let remoteOnlyStagedReviews: [SourcesCatalogPayload.StagedReview]
    /// Total distinct live staged reviews (local `.readyToReview` + deduplicated remote reviews).
    let liveReadyToReviewCount: Int
    /// Total live staged reviews surfaced on the status pill (excludes expired local holds).
    let statusPillReviewCount: Int
    /// Active journal-wide uploads reported by the catalog (0 when unpaired/unconfirmed).
    let remoteActiveUploadsCount: Int
    /// Non-nil ONLY when there is a single distinct live staged review with a valid `/app/import/<id>` path.
    let singleLiveReviewDetailPath: String?

    static func build(
        localReadyToReviewCount: Int,
        localReviewExpiredCount: Int,
        localActiveItems: [ShareImportActiveItem],
        catalogWaiting: SourcesCatalogPayload.Waiting?,
        canUseCatalog: Bool
    ) -> HomeImportSummary {
        let localReadyItems = localActiveItems.filter {
            if case .readyToReview = $0.phase { return true }
            return false
        }
        let localReadyIDs = Set(localReadyItems.compactMap { ShareImportID.validated($0.importID) })

        let catalogReviews: [SourcesCatalogPayload.StagedReview] = canUseCatalog
            ? (catalogWaiting?.stagedReviews ?? [])
            : []

        var seenRemoteIDs = Set<String>()
        var remoteOnly: [SourcesCatalogPayload.StagedReview] = []
        for review in catalogReviews {
            let normalizedID = ShareImportID.validated(review.id) ?? review.id
            guard !localReadyIDs.contains(normalizedID),
                  seenRemoteIDs.insert(normalizedID).inserted
            else { continue }
            remoteOnly.append(review)
        }

        // Guard against the brief pre-hydration window where `readyToReviewCount > 0` before
        // `liveActiveItems` finishes loading its `importID`s from disk.
        let effectiveLocalReadyCount = max(localReadyToReviewCount, localReadyItems.count)
        let effectiveRemoteOnlyCount: Int
        if localReadyToReviewCount > 0 && localReadyItems.isEmpty {
            // We know local has at least `localReadyToReviewCount` items but don't yet have their IDs;
            // avoid double-counting against `catalogReviews`.
            effectiveRemoteOnlyCount = max(0, remoteOnly.count - localReadyToReviewCount)
        } else {
            effectiveRemoteOnlyCount = remoteOnly.count
        }

        let liveReadyTotal = effectiveLocalReadyCount + effectiveRemoteOnlyCount
        let pillReviewTotal = liveReadyTotal
        let remoteUploads = canUseCatalog ? max(0, catalogWaiting?.activeUploadsCount ?? 0) : 0

        let singlePath: String?
        if liveReadyTotal == 1 {
            if effectiveLocalReadyCount == 1, localReadyItems.count == 1,
               let id = localReadyItems.first?.importID
            {
                singlePath = ShareImportID.detailPath(for: id)
            } else if effectiveLocalReadyCount == 0, remoteOnly.count == 1 {
                singlePath = remoteOnly.first?.validatedDetailPath
            } else {
                singlePath = nil
            }
        } else {
            singlePath = nil
        }

        return HomeImportSummary(
            remoteOnlyStagedReviews: remoteOnly,
            liveReadyToReviewCount: liveReadyTotal,
            statusPillReviewCount: pillReviewTotal,
            remoteActiveUploadsCount: remoteUploads,
            singleLiveReviewDetailPath: singlePath
        )
    }
}

nonisolated enum HomeImportTileTapAction: Equatable, Sendable {
    case openImportPane
    case openJournalReview(path: String)

    /// Tap precedence for the Home `import` tile:
    /// Jump directly to `/app/import/<id>` ONLY when paired + mark-confirmed + not refused,
    /// no local `needs attention` fault, no active/queued local upload, no expired local review,
    /// and exactly one distinct live staged review has a valid `/app/import/<id>` path.
    /// Otherwise open `ImportView` so local retry/cancel/remove controls are never bypassed.
    static func resolve(
        canOpenJournal: Bool,
        isPairingRefused: Bool,
        localFailedCount: Int,
        localInFlightCount: Int,
        localPendingCount: Int,
        localReviewExpiredCount: Int,
        summary: HomeImportSummary
    ) -> HomeImportTileTapAction {
        guard canOpenJournal,
              !isPairingRefused,
              localFailedCount == 0,
              localInFlightCount == 0,
              localPendingCount == 0,
              localReviewExpiredCount == 0,
              summary.liveReadyToReviewCount == 1,
              let path = summary.singleLiveReviewDetailPath
        else {
            return .openImportPane
        }
        return .openJournalReview(path: path)
    }
}

/// Pure coordinator for iPhone modal-sheet handoffs into `InAppJournalView`.
/// SwiftUI cannot present two `.sheet`s from `RootShellView` simultaneously, so any open
/// sheet (`status`, `sources`, `journalLives`) must dismiss first and trigger the journal
/// open inside its `onDismiss` callback.
nonisolated enum PhoneJournalSheetHandoff: Equatable, Sendable {
    enum ActiveSheet: Equatable, Sendable {
        case none
        case journal
        case noticeRecovery
        case status
        case sources
        case journalLives
    }

    @MainActor
    enum PendingDestination: Equatable, Sendable {
        case path(String)
        case socialJoin(PendingSocialJoinState.OpenRequest)
        case journalSetup
        case status
        case sources
        case noticeRecovery
        case retryNotice
    }

    enum Decision: Equatable, Sendable {
        case presentJournalNow
        case dismissSheetFirst(ActiveSheet)
    }

    static func activeSheet(
        presentedPaneIsStatus: Bool,
        showingSources: Bool,
        showingJournalLives: Bool,
        showingNoticeRecovery: Bool = false,
        presentedPaneIsJournal: Bool = false
    ) -> ActiveSheet {
        if presentedPaneIsStatus { return .status }
        if showingSources { return .sources }
        if showingJournalLives { return .journalLives }
        if presentedPaneIsJournal { return .journal }
        if showingNoticeRecovery { return .noticeRecovery }
        return .none
    }

    static func decision(
        isPhoneShell: Bool,
        activeSheet: ActiveSheet
    ) -> Decision {
        guard isPhoneShell else {
            return .presentJournalNow
        }
        switch activeSheet {
        case .none, .journal:
            return .presentJournalNow
        case .noticeRecovery, .status, .sources, .journalLives:
            return .dismissSheetFirst(activeSheet)
        }
    }

    /// Presents `NoticeRecoverySheet` directly unless another phone sheet is already up.
    static func recoveryDecision(
        isPhoneShell: Bool,
        activeSheet: ActiveSheet
    ) -> Decision {
        guard isPhoneShell else {
            return .presentJournalNow
        }
        switch activeSheet {
        case .none, .noticeRecovery:
            return .presentJournalNow
        case .journal, .status, .sources, .journalLives:
            return .dismissSheetFirst(activeSheet)
        }
    }

    /// Presents `SourcesView` directly unless another sheet is already up.
    /// `NoticeRecoverySheet` is a modal `.sheet` on both iPhone and iPad.
    static func sourcesDecision(
        isPhoneShell: Bool,
        activeSheet: ActiveSheet
    ) -> Decision {
        switch activeSheet {
        case .none, .sources:
            return .presentJournalNow
        case .noticeRecovery:
            return .dismissSheetFirst(.noticeRecovery)
        case .journal, .status, .journalLives:
            return isPhoneShell ? .dismissSheetFirst(activeSheet) : .presentJournalNow
        }
    }
}
