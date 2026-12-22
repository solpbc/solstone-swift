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
    }

    func testDayHomeJournalStateFromPairingAndSyncStatus() {
        XCTAssertEqual(dayHomeJournalState(isPaired: false, status: .connectedIdle), .noJournal)
        XCTAssertEqual(dayHomeJournalState(isPaired: false, status: .offline), .noJournal)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .connectedIdle), .linkedOnline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .connectedWaiting), .linkedOnline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .connectedTransferring), .linkedOnline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .offline), .linkedOffline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .connecting), .linkedOffline)
        XCTAssertEqual(dayHomeJournalState(isPaired: true, status: .waitingForHome), .linkedOffline)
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
