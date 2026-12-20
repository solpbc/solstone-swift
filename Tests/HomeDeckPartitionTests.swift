// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class HomeDeckPartitionTests: XCTestCase {
    private static func item(_ route: SourceRoute, _ state: SourceState) -> HomeDeckItem {
        let kind: SourceKind = switch route {
        case .audio: .observer
        case .location: .location
        case .screencast: .screencast
        case .watch: .watch
        case .calendar: .calendar
        case .safari: .safari
        case .obsidian: .obsidian
        case .screenshots: .screenshots
        case .photos: .photos
        case .folders: .folders
        }
        return HomeDeckItem(
            route: route,
            source: Source(
                id: route.id,
                displayName: route.id,
                kind: kind,
                state: state,
                isJournalPaired: true,
                activeSubtext: "on",
                attention: state == .needsAttention ? SourceAttention(message: "fix") : nil,
                pendingStatus: .nonePending
            )
        )
    }

    func testFreshZeroActiveInstallShowsOnlyHighTouchTiles() {
        let items = [
            Self.item(.audio, .off),
            Self.item(.location, .off),
            Self.item(.screencast, .off),
            Self.item(.calendar, .readyToSetUp),
            Self.item(.obsidian, .readyToSetUp),
            Self.item(.folders, .off),
            Self.item(.safari, .readyToSetUp),
            Self.item(.watch, .readyToSetUp),
        ]
        let result = HomeDeckPartition.partition(items)
        XCTAssertEqual(result.primaryTiles.map(\.route), [.audio, .screencast])
        XCTAssertTrue(result.quietFoldRows.isEmpty)
        let local = HomeDeckPartition.partition(items, localStart: true)
        XCTAssertEqual(local.primaryTiles.map(\.route), [.audio, .location, .screencast])
        XCTAssertTrue(local.quietFoldRows.isEmpty)
    }

    func testQuietFoldTruthTableAndFaultPromotion() {
        // (activeHighTouch=0, healthyBg=1, faultedBg=0) -> no fold
        let oneBg = HomeDeckPartition.partition([
            Self.item(.audio, .off),
            Self.item(.location, .active),
            Self.item(.screencast, .off),
        ])
        XCTAssertEqual(oneBg.primaryTiles.map(\.route), [.audio, .location, .screencast])
        XCTAssertTrue(oneBg.quietFoldRows.isEmpty)

        // (activeHighTouch=2, healthyBg=1, faultedBg=2, total=5) -> NEVER creates awkward running quietly (1)
        let singleHealthyWithFaults = HomeDeckPartition.partition([
            Self.item(.audio, .active),
            Self.item(.location, .active),
            Self.item(.screencast, .active),
            Self.item(.calendar, .needsAttention),
            Self.item(.folders, .needsAttention),
        ])
        XCTAssertEqual(singleHealthyWithFaults.primaryTiles.map(\.route), [.audio, .location, .screencast, .calendar, .folders])
        XCTAssertTrue(singleHealthyWithFaults.quietFoldRows.isEmpty)

        // (activeHighTouch=2, healthyBg=2, faultedBg=0, total=4) -> <= 4 active stays unfolded
        let fourActive = HomeDeckPartition.partition([
            Self.item(.audio, .active),
            Self.item(.location, .active),
            Self.item(.screencast, .active),
            Self.item(.calendar, .paused),
        ])
        XCTAssertEqual(fourActive.primaryTiles.map(\.route), [.audio, .location, .screencast, .calendar])
        XCTAssertTrue(fourActive.quietFoldRows.isEmpty)

        // (activeHighTouch=2, healthyBg=2, faultedBg=1, total=5) -> folds 2 healthy bg, promotes faulted bg
        let fiveActiveWithFault = HomeDeckPartition.partition([
            Self.item(.audio, .active),
            Self.item(.location, .active),
            Self.item(.screencast, .active),
            Self.item(.calendar, .active),
            Self.item(.folders, .needsAttention),
        ])
        XCTAssertEqual(fiveActiveWithFault.primaryTiles.map(\.route), [.audio, .screencast, .folders])
        XCTAssertEqual(fiveActiveWithFault.quietFoldRows.map(\.route), [.location, .calendar])

        // (activeHighTouch=0, runningBg=3, promotedBg=0) -> > 2 running bg folds all 3
        let threeRunningBg = HomeDeckPartition.partition([
            Self.item(.audio, .off),
            Self.item(.location, .active),
            Self.item(.screencast, .off),
            Self.item(.calendar, .active),
            Self.item(.obsidian, .active),
        ])
        XCTAssertEqual(threeRunningBg.primaryTiles.map(\.route), [.audio, .screencast])
        XCTAssertEqual(threeRunningBg.quietFoldRows.map(\.route), [.location, .calendar, .obsidian])

        // Paused / enrolling background feeders are NOT "running quietly" and stay promoted on primary deck
        let pausedAndEnrollingPromoted = HomeDeckPartition.partition([
            Self.item(.audio, .active),
            Self.item(.location, .active),
            Self.item(.screencast, .active),
            Self.item(.calendar, .active),
            Self.item(.obsidian, .paused),
            Self.item(.folders, .enrolling),
        ])
        XCTAssertEqual(pausedAndEnrollingPromoted.primaryTiles.map(\.route), [.audio, .screencast, .obsidian, .folders])
        XCTAssertEqual(pausedAndEnrollingPromoted.quietFoldRows.map(\.route), [.location, .calendar])

        // (activeHighTouch=2, healthyBg=3, faultedBg=1) -> faulted bg ALWAYS promoted out of quiet fold
        let sixActiveWithFault = HomeDeckPartition.partition([
            Self.item(.audio, .active),
            Self.item(.location, .active),
            Self.item(.screencast, .active),
            Self.item(.calendar, .active),
            Self.item(.obsidian, .active),
            Self.item(.safari, .needsAttention),
        ])
        XCTAssertEqual(sixActiveWithFault.primaryTiles.map(\.route), [.audio, .screencast, .safari])
        XCTAssertEqual(sixActiveWithFault.quietFoldRows.map(\.route), [.location, .calendar, .obsidian])
    }

    func testHomeImportSummaryDeduplicatesLocalAndCatalogReviewsAndEnforcesTapPrecedence() {
        let localItem = ShareImportActiveItem(
            id: UUID(),
            filename: "dayone.zip",
            phase: .readyToReview(kind: "preview", importID: "20261204_140500"),
            createdAt: Date(),
            byteCount: 1024,
            hasLocalCopy: true,
            isUnadopted: false
        )
        let duplicateRemote = SourcesCatalogPayload.StagedReview(
            id: "20261204_140500",
            source: "day_one",
            displayName: "Day One",
            fileName: "dayone.zip",
            days: 10,
            thoughts: 25,
            href: "/app/import/20261204_140500"
        )
        let secondRemote = SourcesCatalogPayload.StagedReview(
            id: "20261204_150000",
            source: "google_takeout",
            displayName: "Google Takeout",
            fileName: "takeout.zip",
            days: nil,
            thoughts: nil,
            href: "/app/import/20261204_150000"
        )
        let malformedRemote = SourcesCatalogPayload.StagedReview(
            id: "../bad",
            source: "x",
            displayName: "Bad",
            fileName: "bad.zip",
            days: nil,
            thoughts: nil,
            href: "//evil.com/x"
        )

        // 1. Same importID in local + remote counts ONCE and jumps straight to /app/import/<id>.
        let dedupSummary = HomeImportSummary.build(
            localReadyToReviewCount: 1,
            localReviewExpiredCount: 0,
            localActiveItems: [localItem],
            catalogWaiting: .init(repairsCount: 0, stagedReviews: [duplicateRemote], activeUploadsCount: 0),
            canUseCatalog: true
        )
        XCTAssertEqual(dedupSummary.liveReadyToReviewCount, 1)
        XCTAssertEqual(dedupSummary.statusPillReviewCount, 1)
        XCTAssertTrue(dedupSummary.remoteOnlyStagedReviews.isEmpty)
        XCTAssertEqual(
            HomeImportTileTapAction.resolve(
                canOpenJournal: true,
                isPairingRefused: false,
                localFailedCount: 0,
                localInFlightCount: 0,
                localPendingCount: 0,
                localReviewExpiredCount: 0,
                summary: dedupSummary
            ),
            .openJournalReview(path: "/app/import/20261204_140500")
        )

        // 2. Single remote-only staged review jumps directly.
        let remoteOnlySummary = HomeImportSummary.build(
            localReadyToReviewCount: 0,
            localReviewExpiredCount: 0,
            localActiveItems: [],
            catalogWaiting: .init(repairsCount: 0, stagedReviews: [secondRemote], activeUploadsCount: 0),
            canUseCatalog: true
        )
        XCTAssertEqual(
            HomeImportTileTapAction.resolve(
                canOpenJournal: true,
                isPairingRefused: false,
                localFailedCount: 0,
                localInFlightCount: 0,
                localPendingCount: 0,
                localReviewExpiredCount: 0,
                summary: remoteOnlySummary
            ),
            .openJournalReview(path: "/app/import/20261204_150000")
        )

        // 3. Malformed remote ID never jumps directly; falls back to ImportView.
        let malformedSummary = HomeImportSummary.build(
            localReadyToReviewCount: 0,
            localReviewExpiredCount: 0,
            localActiveItems: [],
            catalogWaiting: .init(repairsCount: 0, stagedReviews: [malformedRemote], activeUploadsCount: 0),
            canUseCatalog: true
        )
        XCTAssertEqual(
            HomeImportTileTapAction.resolve(
                canOpenJournal: true,
                isPairingRefused: false,
                localFailedCount: 0,
                localInFlightCount: 0,
                localPendingCount: 0,
                localReviewExpiredCount: 0,
                summary: malformedSummary
            ),
            .openImportPane
        )

        // 4. Local fault, active upload, queued upload, expired review, or 2+ reviews ALWAYS open ImportView.
        XCTAssertEqual(
            HomeImportTileTapAction.resolve(
                canOpenJournal: true,
                isPairingRefused: false,
                localFailedCount: 1,
                localInFlightCount: 0,
                localPendingCount: 0,
                localReviewExpiredCount: 0,
                summary: remoteOnlySummary
            ),
            .openImportPane
        )
        XCTAssertEqual(
            HomeImportTileTapAction.resolve(
                canOpenJournal: true,
                isPairingRefused: false,
                localFailedCount: 0,
                localInFlightCount: 1,
                localPendingCount: 0,
                localReviewExpiredCount: 0,
                summary: remoteOnlySummary
            ),
            .openImportPane
        )
        XCTAssertEqual(
            HomeImportTileTapAction.resolve(
                canOpenJournal: true,
                isPairingRefused: false,
                localFailedCount: 0,
                localInFlightCount: 0,
                localPendingCount: 0,
                localReviewExpiredCount: 1,
                summary: remoteOnlySummary
            ),
            .openImportPane
        )
        let twoReviewsSummary = HomeImportSummary.build(
            localReadyToReviewCount: 1,
            localReviewExpiredCount: 0,
            localActiveItems: [localItem],
            catalogWaiting: .init(repairsCount: 0, stagedReviews: [duplicateRemote, secondRemote], activeUploadsCount: 0),
            canUseCatalog: true
        )
        XCTAssertEqual(twoReviewsSummary.liveReadyToReviewCount, 2)
        XCTAssertEqual(
            HomeImportTileTapAction.resolve(
                canOpenJournal: true,
                isPairingRefused: false,
                localFailedCount: 0,
                localInFlightCount: 0,
                localPendingCount: 0,
                localReviewExpiredCount: 0,
                summary: twoReviewsSummary
            ),
            .openImportPane
        )

        // 5. Pre-hydration race (readyToReviewCount == 1 before liveActiveItems loads) does not double-count.
        let preHydration = HomeImportSummary.build(
            localReadyToReviewCount: 1,
            localReviewExpiredCount: 0,
            localActiveItems: [],
            catalogWaiting: .init(repairsCount: 0, stagedReviews: [duplicateRemote], activeUploadsCount: 0),
            canUseCatalog: true
        )
        XCTAssertEqual(preHydration.liveReadyToReviewCount, 1)
        XCTAssertEqual(preHydration.statusPillReviewCount, 1)

        // 6. Remote active uploads surface cleanly when idle locally.
        let remoteUploadSignal = HomeImportTileSignal.resolve(
            failedCount: 0,
            readyToReviewCount: 0,
            reviewExpiredCount: 0,
            inFlightCount: 0,
            pendingCount: 0,
            activeItems: [],
            isOfflineOrUnpaired: false,
            remoteOnlyStagedReviews: [],
            remoteActiveUploadsCount: 2
        )
        if case .sending = remoteUploadSignal {} else {
            XCTFail("expected .sending for remote active uploads, got \(remoteUploadSignal)")
        }

        // 7. Expired local reviews never masquerade as readyToReview on tile or status pill.
        let expiredItem = ShareImportActiveItem(
            id: UUID(),
            filename: "old.zip",
            phase: .reviewExpired,
            createdAt: Date(),
            byteCount: 1024,
            hasLocalCopy: true,
            isUnadopted: false
        )
        let expiredOnlySummary = HomeImportSummary.build(
            localReadyToReviewCount: 0,
            localReviewExpiredCount: 1,
            localActiveItems: [expiredItem],
            catalogWaiting: .init(repairsCount: 0, stagedReviews: [], activeUploadsCount: 0),
            canUseCatalog: true
        )
        XCTAssertEqual(expiredOnlySummary.liveReadyToReviewCount, 0)
        XCTAssertEqual(expiredOnlySummary.statusPillReviewCount, 0)

        let expiredOnlySignal = HomeImportTileSignal.resolve(
            failedCount: 0,
            readyToReviewCount: 0,
            reviewExpiredCount: 1,
            inFlightCount: 0,
            pendingCount: 0,
            activeItems: [expiredItem],
            isOfflineOrUnpaired: false
        )
        XCTAssertEqual(expiredOnlySignal, .reviewExpired(detail: "old.zip"))
        XCTAssertEqual(expiredOnlySignal.statusWord, AppStrings.ios_app_importexpired())

        // 8. Mixed local expired + remote live review uses ONLY the remote live review for readyToReview.
        let mixedSummary = HomeImportSummary.build(
            localReadyToReviewCount: 0,
            localReviewExpiredCount: 1,
            localActiveItems: [expiredItem],
            catalogWaiting: .init(repairsCount: 0, stagedReviews: [secondRemote], activeUploadsCount: 0),
            canUseCatalog: true
        )
        XCTAssertEqual(mixedSummary.liveReadyToReviewCount, 1)
        XCTAssertEqual(mixedSummary.statusPillReviewCount, 1)
        let mixedSignal = HomeImportTileSignal.resolve(
            failedCount: 0,
            readyToReviewCount: 0,
            reviewExpiredCount: 1,
            inFlightCount: 0,
            pendingCount: 0,
            activeItems: [expiredItem],
            isOfflineOrUnpaired: false,
            remoteOnlyStagedReviews: mixedSummary.remoteOnlyStagedReviews
        )
        XCTAssertEqual(mixedSignal, .readyToReview(detail: secondRemote.preferredTitle))

        // 9. Active/waiting/remote uploads outrank expired local reviews.
        let waitingOverExpired = HomeImportTileSignal.resolve(
            failedCount: 0,
            readyToReviewCount: 0,
            reviewExpiredCount: 1,
            inFlightCount: 0,
            pendingCount: 1,
            activeItems: [expiredItem],
            isOfflineOrUnpaired: false
        )
        if case .waiting = waitingOverExpired {} else {
            XCTFail("expected .waiting to outrank .reviewExpired, got \(waitingOverExpired)")
        }
        let remoteOverExpired = HomeImportTileSignal.resolve(
            failedCount: 0,
            readyToReviewCount: 0,
            reviewExpiredCount: 1,
            inFlightCount: 0,
            pendingCount: 0,
            activeItems: [expiredItem],
            isOfflineOrUnpaired: false,
            remoteActiveUploadsCount: 1
        )
        if case .sending = remoteOverExpired {} else {
            XCTFail("expected remote .sending to outrank .reviewExpired, got \(remoteOverExpired)")
        }
    }

    func testPhoneJournalSheetHandoffDefersForEveryOpenSheetOnPhoneOnly() {
        let sourcesActive = PhoneJournalSheetHandoff.activeSheet(
            presentedPaneIsStatus: false,
            showingSources: true,
            showingJournalLives: false
        )
        XCTAssertEqual(sourcesActive, .sources)
        XCTAssertEqual(
            PhoneJournalSheetHandoff.decision(isPhoneShell: true, activeSheet: sourcesActive),
            .dismissSheetFirst(.sources)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.decision(isPhoneShell: false, activeSheet: sourcesActive),
            .presentJournalNow
        )

        let statusActive = PhoneJournalSheetHandoff.activeSheet(
            presentedPaneIsStatus: true,
            showingSources: false,
            showingJournalLives: false
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.decision(isPhoneShell: true, activeSheet: statusActive),
            .dismissSheetFirst(.status)
        )

        let livesActive = PhoneJournalSheetHandoff.activeSheet(
            presentedPaneIsStatus: false,
            showingSources: false,
            showingJournalLives: true
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.decision(isPhoneShell: true, activeSheet: livesActive),
            .dismissSheetFirst(.journalLives)
        )

        let recoveryActive = PhoneJournalSheetHandoff.activeSheet(
            presentedPaneIsStatus: false,
            showingSources: false,
            showingJournalLives: false,
            showingNoticeRecovery: true
        )
        XCTAssertEqual(recoveryActive, .noticeRecovery)
        XCTAssertEqual(
            PhoneJournalSheetHandoff.decision(isPhoneShell: true, activeSheet: recoveryActive),
            .dismissSheetFirst(.noticeRecovery)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.decision(isPhoneShell: false, activeSheet: recoveryActive),
            .presentJournalNow
        )

        // Child sheets take precedence over recovery so a blocked recovery state never stalls handoff.
        let journalWithRecovery = PhoneJournalSheetHandoff.activeSheet(
            presentedPaneIsStatus: false,
            showingSources: false,
            showingJournalLives: false,
            showingNoticeRecovery: true,
            presentedPaneIsJournal: true
        )
        XCTAssertEqual(journalWithRecovery, .journal)
        XCTAssertEqual(
            PhoneJournalSheetHandoff.decision(isPhoneShell: true, activeSheet: journalWithRecovery),
            .presentJournalNow
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.recoveryDecision(isPhoneShell: true, activeSheet: .journal),
            .dismissSheetFirst(.journal)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.recoveryDecision(isPhoneShell: true, activeSheet: .status),
            .dismissSheetFirst(.status)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.recoveryDecision(isPhoneShell: true, activeSheet: .sources),
            .dismissSheetFirst(.sources)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.recoveryDecision(isPhoneShell: true, activeSheet: .journalLives),
            .dismissSheetFirst(.journalLives)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.recoveryDecision(isPhoneShell: true, activeSheet: .noticeRecovery),
            .presentJournalNow
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.recoveryDecision(isPhoneShell: true, activeSheet: .none),
            .presentJournalNow
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.recoveryDecision(isPhoneShell: false, activeSheet: .journal),
            .presentJournalNow
        )

        XCTAssertEqual(
            PhoneJournalSheetHandoff.sourcesDecision(isPhoneShell: true, activeSheet: .noticeRecovery),
            .dismissSheetFirst(.noticeRecovery)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.sourcesDecision(isPhoneShell: false, activeSheet: .noticeRecovery),
            .dismissSheetFirst(.noticeRecovery)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.sourcesDecision(isPhoneShell: true, activeSheet: .journal),
            .dismissSheetFirst(.journal)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.sourcesDecision(isPhoneShell: true, activeSheet: .status),
            .dismissSheetFirst(.status)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.sourcesDecision(isPhoneShell: true, activeSheet: .journalLives),
            .dismissSheetFirst(.journalLives)
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.sourcesDecision(isPhoneShell: true, activeSheet: .sources),
            .presentJournalNow
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.sourcesDecision(isPhoneShell: true, activeSheet: .none),
            .presentJournalNow
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.sourcesDecision(isPhoneShell: false, activeSheet: .journal),
            .presentJournalNow
        )

        let noneActive = PhoneJournalSheetHandoff.activeSheet(
            presentedPaneIsStatus: false,
            showingSources: false,
            showingJournalLives: false
        )
        XCTAssertEqual(
            PhoneJournalSheetHandoff.decision(isPhoneShell: true, activeSheet: noneActive),
            .presentJournalNow
        )
    }
}
