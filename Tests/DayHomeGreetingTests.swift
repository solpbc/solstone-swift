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
        for loc in ["vi", "vi-VN", "vi_VN"] {
            XCTAssertEqual(greetingBand(forHour: 4, language: loc), .evening)
            XCTAssertEqual(greetingBand(forHour: 5, language: loc), .morning)
            XCTAssertEqual(greetingBand(forHour: 12, language: loc), .afternoon)
            XCTAssertEqual(greetingBand(forHour: 16, language: loc), .afternoon)
            XCTAssertEqual(greetingBand(forHour: 17, language: loc), .afternoon)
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

    func testActivePeriodicRefreshGatePausesWhenHiddenAndRefreshesOnReturnToVisible() {
        var gate = ActivePeriodicRefreshGate()
        // Active and visible on cold mount skips redundant refresh.
        XCTAssertFalse(gate.handleScenePhase(.active, isVisible: true))
        XCTAssertFalse(gate.hasLeftActive)

        // Hiding Home (tucked away or covered by full-screen journal) pauses ticks without refreshing.
        XCTAssertFalse(gate.handleScenePhase(.active, isVisible: false))
        XCTAssertTrue(gate.hasLeftActive)
        XCTAssertFalse(gate.handleScenePhase(.active, isVisible: false))

        // Returning to visible triggers one immediate refresh and clears the pending latch.
        XCTAssertTrue(gate.handleScenePhase(.active, isVisible: true))
        XCTAssertFalse(gate.hasLeftActive)
        XCTAssertFalse(gate.handleScenePhase(.active, isVisible: true))

        // Backgrounding while hidden and returning to active while still hidden must NOT refresh.
        XCTAssertFalse(gate.handleScenePhase(.active, isVisible: false))
        XCTAssertFalse(gate.handleScenePhase(.background, isVisible: false))
        XCTAssertFalse(gate.handleScenePhase(.active, isVisible: false))
        XCTAssertTrue(gate.hasLeftActive)
        // Becoming visible afterward triggers one immediate refresh.
        XCTAssertTrue(gate.handleScenePhase(.active, isVisible: true))

        // Mounting initially hidden also refreshes once when first shown.
        var hiddenMount = ActivePeriodicRefreshGate()
        XCTAssertFalse(hiddenMount.handleScenePhase(.active, isVisible: false))
        XCTAssertTrue(hiddenMount.handleScenePhase(.active, isVisible: true))
    }

    func testDayHomeTickSignatureSuppressesIdleTicksAndDetectsBoundaries() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let base = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 10, minute: 0, second: 0)))

        // Same greeting band, same idle watch state, no relative timestamps: 30 s tick is suppressed.
        let idleWatch = watchSourceModel(from: .installedActive(.idle(.unknown)), isJournalPaired: true)
        let morningA = DayHomeTickSignature.make(now: base, effectiveWatch: idleWatch, calendar: utc, language: "en-US")
        let morningB = DayHomeTickSignature.make(
            now: base.addingTimeInterval(30), effectiveWatch: idleWatch, calendar: utc, language: "en-US"
        )
        XCTAssertEqual(morningA, morningB)

        // Crossing a greeting band boundary invalidates the signature.
        let beforeNoon = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 11, minute: 59, second: 30)))
        let atNoon = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12, minute: 0, second: 0)))
        XCTAssertNotEqual(
            DayHomeTickSignature.make(now: beforeNoon, effectiveWatch: idleWatch, calendar: utc, language: "en-US"),
            DayHomeTickSignature.make(now: atNoon, effectiveWatch: idleWatch, calendar: utc, language: "en-US")
        )

        // Indonesian afternoon -> late afternoon boundary at 15:00 also invalidates.
        let beforeLateAfternoon = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 14, minute: 59, second: 30)))
        let atLateAfternoon = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 15, minute: 0, second: 0)))
        XCTAssertNotEqual(
            DayHomeTickSignature.make(now: beforeLateAfternoon, effectiveWatch: idleWatch, calendar: utc, language: "id"),
            DayHomeTickSignature.make(now: atLateAfternoon, effectiveWatch: idleWatch, calendar: utc, language: "id")
        )

        // Watch recording staleness: same observing state suppresses ticks; TTL crossing triggers update.
        let watchContext = WatchStatusContext(
            phase: .observing,
            sessionID: "session-1",
            startedAt: base,
            asOf: base,
            seq: 1,
            queuedCount: 0,
            transferringCount: 0
        )
        func watchAt(_ date: Date) -> Source? {
            let status = watchRecordingStatus(context: watchContext, now: date, lastReceivedAt: nil)
            let waiting = WatchWaitingBreakdown(
                watch: .reported(count: 0, freshness: .fresh(asOf: base)),
                phone: PhoneSideWaiting(count: 0),
                leading: nil
            )
            let lane = phoneWatchSourceLane(
                session: .activated(.installedActive),
                flow: WatchInstalledFlowInput(stuck: .none, recordingStatus: status, waiting: waiting)
            )
            return watchSourceModel(from: lane, isJournalPaired: true)
        }
        let watchFreshA = DayHomeTickSignature.make(
            now: base.addingTimeInterval(10), effectiveWatch: watchAt(base.addingTimeInterval(10)), calendar: utc, language: "en-US"
        )
        let watchFreshB = DayHomeTickSignature.make(
            now: base.addingTimeInterval(40), effectiveWatch: watchAt(base.addingTimeInterval(40)), calendar: utc, language: "en-US"
        )
        let watchStale = DayHomeTickSignature.make(
            now: base.addingTimeInterval(WatchRecordingStatus.defaultTTL + 1),
            effectiveWatch: watchAt(base.addingTimeInterval(WatchRecordingStatus.defaultTTL + 1)),
            calendar: utc,
            language: "en-US"
        )
        XCTAssertEqual(watchFreshA, watchFreshB)
        XCTAssertNotEqual(watchFreshB, watchStale)

        // Stale watch claim inside the same relative-time bucket suppresses ticks, while bucket crossing triggers update.
        func staleWatch(age: TimeInterval) -> Source? {
            let lane = PhoneWatchSourceLane.installedActive(.idle(.reported(count: 0, freshness: .stale(asOf: base, age: age))))
            return watchSourceModel(from: lane, isJournalPaired: true)
        }
        let staleHourA = DayHomeTickSignature.make(
            now: base.addingTimeInterval(3_600), effectiveWatch: staleWatch(age: 3_600), calendar: utc, language: "en-US"
        )
        let staleHourB = DayHomeTickSignature.make(
            now: base.addingTimeInterval(3_630), effectiveWatch: staleWatch(age: 3_630), calendar: utc, language: "en-US"
        )
        let stalePrevMinute = DayHomeTickSignature.make(
            now: base.addingTimeInterval(3_590), effectiveWatch: staleWatch(age: 3_590), calendar: utc, language: "en-US"
        )
        XCTAssertEqual(staleHourA, staleHourB)
        XCTAssertNotEqual(stalePrevMinute, staleHourA)

        // Shared-source (.calendar and .obsidian) relative strings suppress intra-bucket ticks and catch minute crossings.
        let calJustNowA = DayHomeTickSignature.make(
            now: base.addingTimeInterval(10), effectiveWatch: idleWatch, calendarSharedTime: base, calendar: utc, language: "en-US"
        )
        let calJustNowB = DayHomeTickSignature.make(
            now: base.addingTimeInterval(40), effectiveWatch: idleWatch, calendarSharedTime: base, calendar: utc, language: "en-US"
        )
        let calOneMinute = DayHomeTickSignature.make(
            now: base.addingTimeInterval(65), effectiveWatch: idleWatch, calendarSharedTime: base, calendar: utc, language: "en-US"
        )
        XCTAssertEqual(calJustNowA, calJustNowB)
        XCTAssertNotEqual(calJustNowB, calOneMinute)

        let obsJustNowA = DayHomeTickSignature.make(
            now: base.addingTimeInterval(10), effectiveWatch: idleWatch, obsidianSharedTime: base, calendar: utc, language: "en-US"
        )
        let obsJustNowB = DayHomeTickSignature.make(
            now: base.addingTimeInterval(40), effectiveWatch: idleWatch, obsidianSharedTime: base, calendar: utc, language: "en-US"
        )
        let obsOneMinute = DayHomeTickSignature.make(
            now: base.addingTimeInterval(65), effectiveWatch: idleWatch, obsidianSharedTime: base, calendar: utc, language: "en-US"
        )
        XCTAssertEqual(obsJustNowA, obsJustNowB)
        XCTAssertNotEqual(obsJustNowB, obsOneMinute)

        // `.partiallyUnknown` status-pill accessibility timestamp suppresses intra-bucket ticks and catches crossings.
        let unknownA = DayHomeTickSignature.make(
            now: base.addingTimeInterval(10), effectiveWatch: idleWatch, partiallyUnknownAsOf: base, calendar: utc, language: "en-US"
        )
        let unknownB = DayHomeTickSignature.make(
            now: base.addingTimeInterval(40), effectiveWatch: idleWatch, partiallyUnknownAsOf: base, calendar: utc, language: "en-US"
        )
        let unknownOneMinute = DayHomeTickSignature.make(
            now: base.addingTimeInterval(65), effectiveWatch: idleWatch, partiallyUnknownAsOf: base, calendar: utc, language: "en-US"
        )
        XCTAssertEqual(unknownA, unknownB)
        XCTAssertNotEqual(unknownB, unknownOneMinute)

        // Screencast system-ended subtext expiry crosses out of its visibility window.
        let screenVisible = DayHomeTickSignature.make(
            now: base.addingTimeInterval(60),
            effectiveWatch: idleWatch,
            screencastSystemEndedAt: base,
            calendar: utc,
            language: "en-US"
        )
        let screenExpired = DayHomeTickSignature.make(
            now: base.addingTimeInterval(ScreencastManager.systemEndedVisibleWindowSeconds + 1),
            effectiveWatch: idleWatch,
            screencastSystemEndedAt: base,
            calendar: utc,
            language: "en-US"
        )
        XCTAssertNotEqual(screenVisible, screenExpired)
    }

    @MainActor
    func testPeriodicTickTrackerSuppressesIdleAndCatchesTimezoneShift() throws {
        var denver = Calendar(identifier: .gregorian)
        denver.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Denver"))
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))

        let mondayMorning = try XCTUnwrap(denver.date(from: DateComponents(
            year: 2026, month: 6, day: 15, hour: 10, minute: 30, second: 0
        )))
        let tuesdayMorning = try XCTUnwrap(denver.date(from: DateComponents(
            year: 2026, month: 6, day: 16, hour: 10, minute: 45, second: 0
        )))
        let idleWatch = watchSourceModel(from: .installedActive(.idle(.unknown)), isJournalPaired: true)

        let tracker = DayHomePeriodicTickTracker()
        let renderedMonday = DayHomeTickSignature.make(
            now: mondayMorning, effectiveWatch: idleWatch, calendar: denver, language: "en-US"
        )
        // Before any render is recorded, a tick must request a redraw rather than silently suppressing.
        XCTAssertTrue(tracker.shouldRedraw(for: renderedMonday))
        tracker.recordRendered(renderedMonday)

        // Same greeting band 30 s later and next day at 10:45 suppress idle ticks.
        let tickLaterSameDay = DayHomeTickSignature.make(
            now: mondayMorning.addingTimeInterval(30), effectiveWatch: idleWatch, calendar: denver, language: "en-US"
        )
        XCTAssertFalse(tracker.shouldRedraw(for: tickLaterSameDay))
        let tickTuesdayMorning = DayHomeTickSignature.make(
            now: tuesdayMorning, effectiveWatch: idleWatch, calendar: denver, language: "en-US"
        )
        XCTAssertFalse(tracker.shouldRedraw(for: tickTuesdayMorning))

        // Timezone shift (10:45 Denver -> 12:45 New York, crossing morning -> afternoon) invalidates
        // against the recorded rendered signature instead of re-evaluating a frozen timestamp under
        // the new timezone.
        let tickAfterZoneShift = DayHomeTickSignature.make(
            now: tuesdayMorning, effectiveWatch: idleWatch, calendar: newYork, language: "en-US"
        )
        XCTAssertTrue(tracker.shouldRedraw(for: tickAfterZoneShift))

        // Off-screen remote-source tiles (.calendar / .obsidian when .off) are excluded from
        // HomeDeckPartition.primaryTiles, so passing nil shared times keeps minute ticks quiet.
        let offCalendar = Source(
            id: "calendar",
            displayName: "calendar",
            kind: .calendar,
            state: .off,
            isJournalPaired: true,
            activeSubtext: "",
            attention: nil,
            pendingStatus: .nonePending
        )
        let offObsidian = Source(
            id: "obsidian",
            displayName: "obsidian",
            kind: .obsidian,
            state: .off,
            isJournalPaired: true,
            activeSubtext: "",
            attention: nil,
            pendingStatus: .nonePending
        )
        XCTAssertTrue(offCalendar.offersRemoteSourceCard)
        XCTAssertTrue(offObsidian.offersRemoteSourceCard)
        let partition = HomeDeckPartition.partition([
            HomeDeckItem(route: .calendar, source: offCalendar),
            HomeDeckItem(route: .obsidian, source: offObsidian),
        ], localStart: false)
        let showsCalendarRemote = partition.primaryTiles.contains { $0.route == .calendar && $0.source.offersRemoteSourceCard }
        let showsObsidianRemote = partition.primaryTiles.contains { $0.route == .obsidian && $0.source.offersRemoteSourceCard }
        XCTAssertFalse(showsCalendarRemote)
        XCTAssertFalse(showsObsidianRemote)
        let minute0 = DayHomeTickSignature.make(
            now: mondayMorning,
            effectiveWatch: idleWatch,
            calendarSharedTime: showsCalendarRemote ? mondayMorning : nil,
            obsidianSharedTime: showsObsidianRemote ? mondayMorning : nil,
            calendar: denver,
            language: "en-US"
        )
        let minute2 = DayHomeTickSignature.make(
            now: mondayMorning.addingTimeInterval(120),
            effectiveWatch: idleWatch,
            calendarSharedTime: showsCalendarRemote ? mondayMorning : nil,
            obsidianSharedTime: showsObsidianRemote ? mondayMorning : nil,
            calendar: denver,
            language: "en-US"
        )
        XCTAssertEqual(minute0, minute2)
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
