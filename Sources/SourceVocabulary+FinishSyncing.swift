// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

extension SourceVocabulary {
    nonisolated static let finishSyncingCardHeadline = AppStrings.ios_app_finishsyncingcardheadline()
    nonisolated static let finishSyncingCardBody = AppStrings.ios_app_backgroundsynccardbody()
    nonisolated static let finishSyncingButton = AppStrings.ios_app_finishsyncingbutton()
    nonisolated static let finishSyncingInProgressHeadline = AppStrings.ios_app_finishsyncinginprogressheadline()
    nonisolated static let finishSyncingInProgress = AppStrings.ios_app_finishsyncinginprogress()
    nonisolated static let finishSyncingCompletedHeadline = AppStrings.ios_app_finishsyncingcompletedheadline()
    nonisolated static let finishSyncingCompleted = AppStrings.ios_app_finishsyncingcompleted()
    nonisolated static let finishSyncingPausedHeadline = AppStrings.ios_app_finishsyncingpausedheadline()
    nonisolated static let finishSyncingInterruptedFallback = AppStrings.ios_app_finishsyncinginterruptedfallback()
    nonisolated static let finishSyncingUnavailableUnavailable = AppStrings.ios_app_finishsyncingunavailableunavailable()
    nonisolated static let finishSyncingUnavailableNotPermitted = AppStrings.ios_app_finishsyncingunavailablenotpermitted()
    nonisolated static let finishSyncingUnavailableTooManyPending = AppStrings.ios_app_finishsyncingunavailabletoomanypending()
    nonisolated static let finishSyncingUnavailableImmediateIneligible = AppStrings.ios_app_finishsyncingunavailableimmediateineligible()
    nonisolated static let finishSyncingUnavailableFallback = AppStrings.ios_app_finishsyncingunavailablefallback()
    nonisolated static let finishSyncingUnavailableBody = AppStrings.ios_app_finishsyncingunavailablebody()

    nonisolated static let finishSyncingSystemTitle = AppStrings.ios_app_finishsyncingsystemtitle()
    nonisolated static let finishSyncingSystemDoneTitle = AppStrings.ios_app_finishsyncingsystemdonetitle()
    nonisolated static let finishSyncingSystemDoneSubtitle = AppStrings.ios_app_finishsyncingsystemdonesubtitle()
    nonisolated static let finishSyncingSystemPausedTitle = AppStrings.ios_app_finishsyncingsystempausedtitle()
    nonisolated static let finishSyncingSystemPausedFallback = AppStrings.ios_app_finishsyncingsystempausedfallback()
    nonisolated static let finishSyncingSystemChecking = AppStrings.ios_app_finishsyncingsystemchecking()

    nonisolated static func finishSyncingSystemByteSubtitle(sent: String, total: String) -> String {
        AppStrings.ios_app_finishsyncingsystembytesubtitle(sent, total)
    }

    nonisolated static func finishSyncingSystemSubtitle(remaining: Int) -> String {
        AppStrings.ios_plural_sourcevocabularyfinishsyncing_n36(remaining, "\(remaining)")
    }

    nonisolated static let standingSyncFootnote = AppStrings.ios_app_standingsyncfootnote_native()
}
