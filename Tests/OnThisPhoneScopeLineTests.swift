// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import XCTest

nonisolated final class OnThisPhoneScopeLineTests: XCTestCase {
    @MainActor
    func testOfflineWithEmptyBacklogSuppressesScopeLine() {
        let migration = OnThisPhoneMigration(onThisPhone: 0, needsAttention: 0)

        XCTAssertNil(onThisPhoneScopeLine(state: .linkedOffline, migration: migration, showsAwaitingWords: false, asksToPairAgain: false))
    }

    @MainActor
    func testOfflineWithPendingBacklogShowsOfflineScopeLine() {
        let migration = OnThisPhoneMigration(onThisPhone: 1, needsAttention: 0)

        XCTAssertEqual(
            onThisPhoneScopeLine(state: .linkedOffline, migration: migration, showsAwaitingWords: false, asksToPairAgain: false),
            SourceVocabulary.onThisPhoneScopeOfflinePaired
        )
    }

    @MainActor
    func testOfflineWithNeedsAttentionBacklogShowsOfflineScopeLine() {
        let migration = OnThisPhoneMigration(onThisPhone: 0, needsAttention: 1)

        XCTAssertEqual(
            onThisPhoneScopeLine(state: .linkedOffline, migration: migration, showsAwaitingWords: false, asksToPairAgain: false),
            SourceVocabulary.onThisPhoneScopeOfflinePaired
        )
    }

    @MainActor
    func testARefusedDeviceIsNotToldItWillReconnect() {
        let migration = OnThisPhoneMigration(onThisPhone: 1, needsAttention: 0)

        XCTAssertEqual(
            onThisPhoneScopeLine(state: .linkedOffline, migration: migration, showsAwaitingWords: false, asksToPairAgain: true),
            SourceVocabulary.rePairSubline
        )
    }

    @MainActor
    func testScopeOnlyPromisesAutomaticDeliveryWhenNothingIsHeld() {
        func scope(held: Bool = false, stalled: Bool = false, known: Bool = true,
                   status: ConnectionSyncStatus = .connectedWaiting) -> String? {
            onThisPhoneScopeLine(state: .linkedOnline, migration: .init(onThisPhone: 1, needsAttention: 0),
                showsAwaitingWords: false, asksToPairAgain: false, isStalled: stalled,
                hasHeldItems: held, waitingIsKnown: known, status: status)
        }
        XCTAssertEqual(scope(held: true, stalled: true), SourceVocabulary.onThisPhoneScopeOfflinePaired)
        XCTAssertNil(scope(held: true))
        XCTAssertEqual(scope(), AppStrings.ios_app_onthisphonescopewaiting())
        XCTAssertEqual(scope(known: false, status: .connectedTransferring), AppStrings.ios_app_onthisphonescopewaiting())
        XCTAssertEqual(scope(status: .connectedTransferring), SourceVocabulary.onThisPhoneScopeConnected)
    }

    @MainActor
    func testDeliveredRowsAndAScreenshotStillWaiting() {
        let waiting = WaitingSnapshot(screenshotsCount: 1)
        func scope(_ status: ConnectionSyncStatus) -> String? {
            onThisPhoneScopeLine(state: .linkedOnline, migration: .init(onThisPhone: 0, needsAttention: 0),
                                 showsAwaitingWords: false, asksToPairAgain: false,
                                 hasWaiting: waiting.total > 0, status: status)
        }
        XCTAssertEqual(scope(.connectedWaiting), AppStrings.ios_app_onthisphonescopewaiting())
        XCTAssertEqual(scope(.connectedTransferring), SourceVocabulary.onThisPhoneScopeConnected)
    }

    @MainActor
    func testOnlineShowsConnectedScopeLine() {
        let migration = OnThisPhoneMigration(onThisPhone: 0, needsAttention: 0)

        XCTAssertEqual(
            onThisPhoneScopeLine(state: .linkedOnline, migration: migration, showsAwaitingWords: false, asksToPairAgain: false),
            SourceVocabulary.onThisPhoneScopeConnected
        )
    }

    @MainActor
    func testOnlineAwaitingWordsSuppressesScopeLine() {
        let migration = OnThisPhoneMigration(onThisPhone: 0, needsAttention: 0)

        XCTAssertNil(onThisPhoneScopeLine(state: .linkedOnline, migration: migration, showsAwaitingWords: true, asksToPairAgain: false))
    }

    @MainActor
    func testOnlineWithOnlyNeedsAttentionItemsSuppressesScopeLineAndNegativeTwin() {
        let refusedOnly = OnThisPhoneMigration(onThisPhone: 0, needsAttention: 1)
        XCTAssertNil(
            onThisPhoneScopeLine(
                state: .linkedOnline,
                migration: refusedOnly,
                showsAwaitingWords: false,
                asksToPairAgain: false,
                hasHeldItems: false,
                hasWaiting: false,
                status: .connectedIdle
            )
        )

        // Negative twin: active transfer still shows the connected scope line.
        let transferring = OnThisPhoneMigration(onThisPhone: 1, needsAttention: 0)
        XCTAssertEqual(
            onThisPhoneScopeLine(
                state: .linkedOnline,
                migration: transferring,
                showsAwaitingWords: false,
                asksToPairAgain: false,
                hasHeldItems: false,
                hasWaiting: true,
                status: .connectedTransferring
            ),
            SourceVocabulary.onThisPhoneScopeConnected
        )
        XCTAssertEqual(
            onThisPhoneScopeLine(
                state: .linkedOnline,
                migration: refusedOnly,
                showsAwaitingWords: false,
                asksToPairAgain: false,
                hasHeldItems: false,
                hasWaiting: true,
                status: .connectedTransferring
            ),
            SourceVocabulary.onThisPhoneScopeConnected
        )
    }

    @MainActor
    func testNoJournalAndNilShowDefaultScopeLine() {
        let migration = OnThisPhoneMigration(onThisPhone: 0, needsAttention: 0)

        XCTAssertEqual(
            onThisPhoneScopeLine(state: .noJournal, migration: migration, showsAwaitingWords: false, asksToPairAgain: false),
            SourceVocabulary.onThisPhoneScope
        )
        XCTAssertEqual(
            onThisPhoneScopeLine(state: nil, migration: migration, showsAwaitingWords: false, asksToPairAgain: false),
            SourceVocabulary.onThisPhoneScope
        )
    }
}
