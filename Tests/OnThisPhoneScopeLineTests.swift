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
