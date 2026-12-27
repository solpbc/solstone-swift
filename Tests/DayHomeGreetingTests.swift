// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SwiftUI
import XCTest

nonisolated final class DayHomeGreetingTests: XCTestCase {
    func testGreetingBucketsByHour() {
        XCTAssertEqual(greeting(forHour: 9), "good morning")
        XCTAssertEqual(greeting(forHour: 11), "good morning")
        XCTAssertEqual(greeting(forHour: 12), "good afternoon")
        XCTAssertEqual(greeting(forHour: 14), "good afternoon")
        XCTAssertEqual(greeting(forHour: 16), "good afternoon")
        XCTAssertEqual(greeting(forHour: 17), "good evening")
        XCTAssertEqual(greeting(forHour: 20), "good evening")
        XCTAssertEqual(greeting(forHour: 2), "good evening")
        XCTAssertEqual(greeting(forHour: 0), "good evening")
        XCTAssertEqual(greeting(forHour: 23), "good evening")

        for loc in ["en-US", "de"] {
            XCTAssertEqual(greetingBand(forHour: 4, language: loc), .evening)
            XCTAssertEqual(greetingBand(forHour: 5, language: loc), .morning)
            XCTAssertEqual(greetingBand(forHour: 11, language: loc), .morning)
            XCTAssertEqual(greetingBand(forHour: 12, language: loc), .afternoon)
            XCTAssertEqual(greetingBand(forHour: 14, language: loc), .afternoon)
            XCTAssertEqual(greetingBand(forHour: 15, language: loc), .afternoon)
            XCTAssertEqual(greetingBand(forHour: 16, language: loc), .afternoon)
            XCTAssertEqual(greetingBand(forHour: 17, language: loc), .evening)
            XCTAssertEqual(greetingBand(forHour: 18, language: loc), .evening)
            XCTAssertEqual(greetingBand(forHour: 23, language: loc), .evening)
        }
        for loc in ["id", "id-ID", "in-ID", "id_ID"] {
            XCTAssertEqual(greetingBand(forHour: 4, language: loc), .evening)
            XCTAssertEqual(greetingBand(forHour: 5, language: loc), .morning)
            XCTAssertEqual(greetingBand(forHour: 11, language: loc), .morning)
            XCTAssertEqual(greetingBand(forHour: 12, language: loc), .afternoon)
            XCTAssertEqual(greetingBand(forHour: 14, language: loc), .afternoon)
            XCTAssertEqual(greetingBand(forHour: 15, language: loc), .lateAfternoon)
            XCTAssertEqual(greetingBand(forHour: 16, language: loc), .lateAfternoon)
            XCTAssertEqual(greetingBand(forHour: 17, language: loc), .lateAfternoon)
            XCTAssertEqual(greetingBand(forHour: 18, language: loc), .evening)
            XCTAssertEqual(greetingBand(forHour: 23, language: loc), .evening)
        }
    }

    func testDeleteActionsAreDistinctFromImportRemove() throws {
        XCTAssertEqual(GlowAttentionCopy.deleteAction, AppStrings.ios_glow_delete_action())
        XCTAssertEqual(GlowAttentionCopy.confirmTitle(count: 1), AppStrings.ios_glow_remove_title())
        XCTAssertEqual(GlowAttentionCopy.confirmTitle(count: 3), AppStrings.ios_glow_remove_title_count(3, "3"))
        XCTAssertEqual(GlowAttentionCopy.confirmBody(count: 2), AppStrings.ios_glow_remove_body(2))
        XCTAssertEqual(SafariAttentionCopy.deleteAction, AppStrings.ios_safari_delete_action())
        XCTAssertEqual(SafariAttentionCopy.confirmTitle(count: 1), AppStrings.ios_safari_remove_title())
        XCTAssertEqual(SafariAttentionCopy.confirmTitle(count: 3), AppStrings.ios_safari_remove_title_count(3, "3"))
        XCTAssertEqual(SafariAttentionCopy.confirmBody(count: 2), AppStrings.ios_safari_delete_body_count(2))
        XCTAssertEqual(ImportRemoveDialogPresentation.action, AppStrings.ios_app_importremoveaction())

        let localImport = ShareImportActiveItem(
            id: UUID(),
            filename: "notes.zip",
            phase: .waiting,
            createdAt: Date(),
            byteCount: 1024,
            hasLocalCopy: true,
            isUnadopted: false
        )
        XCTAssertEqual(
            ImportRemoveDialogPresentation.body(for: localImport),
            AppStrings.ios_app_importremovebodylocal()
        )
        XCTAssertNotEqual(GlowAttentionCopy.deleteAction, ImportRemoveDialogPresentation.action)
        XCTAssertNotEqual(SafariAttentionCopy.deleteAction, ImportRemoveDialogPresentation.action)
        XCTAssertNotEqual(SafariAttentionCopy.confirmBody(count: 2), ImportRemoveDialogPresentation.body(for: localImport))

        let missingSentinel = "__MISSING_LOCALIZATION__"
        func localeValue(_ id: String, _ locale: String) throws -> String {
            let key = "m" + id.utf8.map { String(format: "%02x", $0) }.joined()
            let path = try XCTUnwrap(Bundle.main.path(forResource: locale, ofType: "lproj"), "missing \(locale).lproj")
            let bundle = try XCTUnwrap(Bundle(path: path), "unable to load \(locale).lproj")
            let value = bundle.localizedString(forKey: key, value: missingSentinel, table: nil)
            XCTAssertNotEqual(value, missingSentinel, "missing \(locale) key for \(id)")
            XCTAssertFalse(value.isEmpty, "empty \(locale) value for \(id)")
            return value
        }
        XCTAssertNotEqual(
            try localeValue("ios.app.greetingafternoon", "id"),
            try localeValue("ios.app.greetinglateafternoon", "id")
        )
        for loc in ["id", "ja", "ko"] {
            XCTAssertNotEqual(
                try localeValue("ios.glow.delete.action", loc),
                try localeValue("ios.app.importremoveaction", loc)
            )
            XCTAssertNotEqual(
                try localeValue("ios.safari.delete.action", loc),
                try localeValue("ios.app.importremoveaction", loc)
            )
        }
    }

    func testDayHomeJournalStateFromPairingAndSyncStatus() {
        XCTAssertEqual(dayHomeJournalState(isPaired: false, status: .connectedIdle), .noJournal)
        XCTAssertEqual(dayHomeJournalState(isPaired: false, status: .offline), .noJournal)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .connectedIdle), .linkedOnline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .connectedWaiting), .linkedOnline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .connectedTransferring), .linkedOnline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .offline), .linkedOffline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .connecting), .linkedOffline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .reconnecting), .linkedOffline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .unreachable), .linkedOffline)
    }

    func testPairedJournalDoorOpensTheJournalInEveryConnectionState() {
        XCTAssertFalse(DayHomeJournalState.noJournal.opensJournal)
        XCTAssertTrue(DayHomeJournalState.linkedOffline.opensJournal)
        XCTAssertTrue(DayHomeJournalState.linkedOnline.opensJournal)
    }

    func testActivePeriodicRefreshGateSkipsInitialMountAndRefreshesOnReturnFromInactiveOrBackground() {
        var gate = ActivePeriodicRefreshGate()
        // Initial active mount must not trigger an extra redundant refresh during cold launch.
        XCTAssertFalse(gate.handleScenePhase(.active))
        XCTAssertFalse(gate.hasLeftActive)

        // Leaving active marks the gate without refreshing.
        XCTAssertFalse(gate.handleScenePhase(.inactive))
        XCTAssertTrue(gate.hasLeftActive)
        XCTAssertFalse(gate.handleScenePhase(.background))

        // Returning to active refreshes immediately once.
        XCTAssertTrue(gate.handleScenePhase(.active))

        // Mounting directly in background also refreshes upon first transition to active.
        var backgroundMount = ActivePeriodicRefreshGate()
        XCTAssertFalse(backgroundMount.handleScenePhase(.background))
        XCTAssertTrue(backgroundMount.handleScenePhase(.active))
    }

    func testAppStringsFormatRenderedFastPathMatchesFormattedSemantics() {
        let en = Locale(identifier: "en-US")
        let de = Locale(identifier: "de")

        // Zero-arg plain string (no '%') returns directly.
        XCTAssertEqual(AppStrings.formatRendered("all caught up", language: "en-US", locale: en, []), "all caught up")
        XCTAssertEqual(AppStrings.formatRendered("alles aktuell", language: "de", locale: de, []), "alles aktuell")

        // Zero-arg string containing '%%' still unescapes identically to String(format:).
        XCTAssertEqual(AppStrings.formatRendered("100%% synced", language: "en-US", locale: en, []), "100% synced")
        XCTAssertEqual(AppStrings.formatRendered("100%% bereit", language: "de", locale: de, []), "100% bereit")

        // en-US marker protection keeps literal '%@' in substituted owner strings intact.
        XCTAssertEqual(
            AppStrings.formatRendered("connected to %1$@", language: "en-US", locale: en, ["my %@ journal"]),
            "connected to my %@ journal"
        )

        // Non-en-US formatting path renders arguments with the target locale.
        XCTAssertEqual(
            AppStrings.formatRendered("%1$@ von %2$@", language: "de", locale: de, ["3", "5"]),
            "3 von 5"
        )

        // Integer-arg and mixed [Int64, String] cardinal formatting parity.
        XCTAssertEqual(
            AppStrings.formatRendered("%1$lld items", language: "en-US", locale: en, [Int64(4)]),
            "4 items"
        )
        XCTAssertEqual(
            AppStrings.formatRendered("%2$@ minutes", language: "en-US", locale: en, [Int64(7), "7"]),
            "7 minutes"
        )

        // Smoke check real AppStrings lookup through cached bundle/language/locale.
        XCTAssertFalse(AppStrings.ios_home_done().isEmpty)
        XCTAssertTrue(AppStrings.ios_about_relative_minute(5).contains("5"))
    }
}
