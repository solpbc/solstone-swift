// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class OnThisPhoneItemDetailPresentationTests: XCTestCase {
    func testNavigationTitleUsesSourceAndOptionalShortTime() {
        let itemTime = Self.date(year: 2026, month: 6, day: 14, hour: 9, minute: 30)
        let audio = Self.item(sourceKind: .audio, itemTime: itemTime)
        let share = Self.item(sourceKind: .share, itemTime: nil)

        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.navigationTitle(
                for: audio,
                locale: Self.locale,
                timeZone: Self.timeZone
            ),
            SourceVocabulary.onThisPhoneNavigationTitle(
                source: "audio",
                shortTime: OnThisPhoneItemDetailPresentation.shortTimeLabel(
                    for: itemTime,
                    locale: Self.locale,
                    timeZone: Self.timeZone
                )
            )
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.navigationTitle(
                for: share,
                locale: Self.locale,
                timeZone: Self.timeZone
            ),
            SourceVocabulary.importTitle
        )
    }

    func testPreviewModeBranches() {
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.previewMode(
                sourceKind: .audio,
                contentType: "audio/mp4",
                hasLocalRaw: true
            ),
            .audioPlayer
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.previewMode(
                sourceKind: .audio,
                contentType: "audio/mp4",
                hasLocalRaw: false
            ),
            .none
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.previewMode(
                sourceKind: .share,
                contentType: "image/jpeg",
                hasLocalRaw: true
            ),
            .thumbnail
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.previewMode(
                sourceKind: .share,
                contentType: "application/pdf",
                hasLocalRaw: true
            ),
            .thumbnail
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.previewMode(
                sourceKind: .share,
                contentType: "text/plain",
                hasLocalRaw: true
            ),
            .none
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.previewMode(
                sourceKind: .location,
                contentType: "application/jsonl",
                hasLocalRaw: true
            ),
            .none
        )
    }

    func testSummaryBigBranches() {
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summaryBig(
                for: Self.item(sourceKind: .audio, audioDurationS: 75)
            ),
            "1m 15s of audio"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summaryBig(
                for: Self.item(sourceKind: .audio, audioDurationS: nil)
            ),
            "not provided of audio"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summaryBig(
                for: Self.item(sourceKind: .location, locationFixCount: nil)
            ),
            SourceVocabulary.notProvided
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summaryBig(
                for: Self.item(sourceKind: .location, locationFixCount: 1)
            ),
            "1 memory"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summaryBig(
                for: Self.item(sourceKind: .location, locationFixCount: 3)
            ),
            "3 memories"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summaryBig(
                for: Self.item(sourceKind: .share, filename: "receipt.pdf")
            ),
            "receipt.pdf"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summaryBig(
                for: Self.item(sourceKind: .share, filename: nil)
            ),
            SourceVocabulary.onThisPhone
        )
    }

    func testSummarySmallBranches() {
        let now = Self.date(year: 2026, month: 6, day: 14, hour: 12, minute: 0)
        let today = Self.date(year: 2026, month: 6, day: 14, hour: 9, minute: 30)
        let yesterday = Self.date(year: 2026, month: 6, day: 13, hour: 8, minute: 15)
        let older = Self.date(year: 2026, month: 6, day: 10, hour: 7, minute: 45)

        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summarySmall(
                for: Self.item(sourceKind: .audio, itemTime: today),
                now: now,
                calendar: Self.calendar,
                locale: Self.locale,
                timeZone: Self.timeZone
            ),
            "on this device · today at \(Self.shortTime(today))"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summarySmall(
                for: Self.item(sourceKind: .location, itemTime: yesterday),
                now: now,
                calendar: Self.calendar,
                locale: Self.locale,
                timeZone: Self.timeZone
            ),
            "on this device · yesterday at \(Self.shortTime(yesterday))"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summarySmall(
                for: Self.item(sourceKind: .audio, itemTime: nil),
                now: now,
                calendar: Self.calendar,
                locale: Self.locale,
                timeZone: Self.timeZone
            ),
            "on this device"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summarySmall(
                for: Self.item(sourceKind: .share, originApp: "Files", itemTime: today),
                now: now,
                calendar: Self.calendar,
                locale: Self.locale,
                timeZone: Self.timeZone
            ),
            "from Files · today at \(Self.shortTime(today))"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summarySmall(
                for: Self.item(sourceKind: .share, originApp: nil, itemTime: older),
                now: now,
                calendar: Self.calendar,
                locale: Self.locale,
                timeZone: Self.timeZone
            ),
            "\(Self.relativeDay(older, now: now)) at \(Self.shortTime(older))"
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summarySmall(
                for: Self.item(sourceKind: .share, originApp: nil, itemTime: nil),
                now: now,
                calendar: Self.calendar,
                locale: Self.locale,
                timeZone: Self.timeZone
            ),
            SourceVocabulary.notProvided
        )

        let summary = OnThisPhoneItemDetailPresentation.summary(
            for: Self.item(sourceKind: .share, filename: "receipt.pdf", originApp: "Files", itemTime: today),
            now: now,
            calendar: Self.calendar,
            locale: Self.locale,
            timeZone: Self.timeZone
        )
        XCTAssertEqual(summary.big, "receipt.pdf")
        XCTAssertEqual(summary.small, "from Files · today at \(Self.shortTime(today))")
    }

    func testRelativeDayThresholds() {
        let now = Self.date(year: 2026, month: 6, day: 14, hour: 12, minute: 0)
        let today = Self.date(year: 2026, month: 6, day: 14, hour: 0, minute: 5)
        let yesterday = Self.date(year: 2026, month: 6, day: 13, hour: 23, minute: 55)
        let older = Self.date(year: 2026, month: 6, day: 12, hour: 23, minute: 55)

        XCTAssertEqual(Self.relativeDay(today, now: now), "today")
        XCTAssertEqual(Self.relativeDay(yesterday, now: now), "yesterday")
        XCTAssertEqual(Self.relativeDay(older, now: now), Self.formattedDate(older))
    }

    func testFailureLegibilityShowsMessageForWaitingAndPermafailed() throws {
        let now = Self.date(year: 2026, month: 6, day: 14, hour: 12, minute: 0)

        let retryableLocation = try XCTUnwrap(OnThisPhoneItemDetailPresentation.failureLegibility(
            for: Self.item(
                sourceKind: .location,
                sendState: .savedOnThisPhone,
                failureAttemptCount: 2,
                retryAvailable: true
            ),
            now: now
        ))
        XCTAssertEqual(
            retryableLocation.message,
            SourceVocabulary.onThisPhoneFailureRetryableMessage(count: 2)
        )

        let permafailed = try XCTUnwrap(OnThisPhoneItemDetailPresentation.failureLegibility(
            for: Self.item(sourceKind: .audio, sendState: .needsAttention),
            now: now
        ))
        XCTAssertEqual(
            permafailed.message,
            SourceVocabulary.onThisPhoneFailurePermanentMessage(reason: "something got in the way")
        )

        XCTAssertNil(OnThisPhoneItemDetailPresentation.failureLegibility(
            for: Self.item(sourceKind: .location, sendState: .savedOnThisPhone),
            now: now
        ))

        let waiting = try XCTUnwrap(OnThisPhoneItemDetailPresentation.failureLegibility(
            for: Self.item(sourceKind: .location, sendState: .savedOnThisPhone, retryAvailable: true),
            now: now
        ))
        XCTAssertEqual(waiting.message, SourceVocabulary.onThisPhoneWaitingExplain)
    }

    /// It still says when it was last tried, and nothing about trying again.
    func testAnItemOnlyTheOwnerCanRestartPromisesNoRetry() throws {
        let now = Self.date(year: 2026, month: 6, day: 14, hour: 12, minute: 0)
        for attempts in [nil, 2] as [Int?] {
            let page = try XCTUnwrap(OnThisPhoneItemDetailPresentation.failureLegibility(
                for: Self.item(
                    sourceKind: .share,
                    sendState: .needsAttention,
                    failureAttemptCount: attempts,
                    retryAvailable: true,
                    lastAttemptAt: now,
                    refusalPaced: true,
                    startsOnlyWithOwner: true
                ),
                now: now
            ))
            XCTAssertNil(page.message)
            XCTAssertNotNil(page.lastTried)
        }
    }

    func testAnItemStillOnItsWayNeverSaysItCannotGo() throws {
        for sendState in [OnThisPhoneSendState.savedOnThisPhone, .sending] {
            let item = Self.item(sourceKind: .audio, sendState: sendState, failureAttemptCount: 1)
            let legibility = try XCTUnwrap(OnThisPhoneItemDetailPresentation.failureLegibility(for: item, now: Date()))
            XCTAssertEqual(legibility.message, SourceVocabulary.onThisPhoneWaitingExplain)
            XCTAssertFalse(OnThisPhoneItemDetailPresentation.detailRows(for: item).contains {
                $0.label == SourceVocabulary.onThisPhoneFailureStatusLabel
            })
        }
        XCTAssertNil(OnThisPhoneItemDetailPresentation.failureLegibility(
            for: Self.item(sourceKind: .audio, sendState: .inYourJournal, failureAttemptCount: 1),
            now: Date()
        ))
    }

    func testAReviewIsNeverExplainedAsAFailure() {
        for sendState in [OnThisPhoneSendState.readyToReview, .reviewExpired] {
            XCTAssertNil(OnThisPhoneItemDetailPresentation.failureLegibility(
                for: Self.item(
                    sourceKind: .share,
                    sendState: sendState,
                    failureReason: "saved",
                    failureAttemptCount: 2,
                    retryAvailable: sendState == .reviewExpired,
                    lastAttemptAt: Date()
                ),
                now: Date()
            ))
        }
    }

    func testAReadyReviewOpensInTheJournalOncePairedAndConfirmed() {
        let item = Self.item(sourceKind: .share, sendState: .readyToReview, importID: "20261122_140500")
        for (isPaired, isConfirmed) in [(true, true), (true, false), (false, false)] {
            // Reachable or not makes no difference: opening the journal reconnects it.
            for hasConveyURL in [true, false] {
                let availability = OnThisPhoneItemDetailPresentation.journalAvailability(
                    for: item,
                    hasConveyURL: hasConveyURL,
                    isJournalPaired: isPaired,
                    journalSendConfirmed: isConfirmed
                )
                XCTAssertEqual(availability.action, .review(path: "/app/import/20261122_140500"))
                XCTAssertEqual(availability.enabled, isPaired && isConfirmed)
                XCTAssertNotEqual(availability.hint, SourceVocabulary.onThisPhoneJournalHintPending)
            }
        }
    }

    /// Apple Health exports wait only an hour in the journal, so their page has to say so.
    func testOnlyAnAppleHealthReviewCarriesTheHourLimit() {
        for (kind, expected) in [
            ("body_confirmation_required", AppStrings.ios_app_importreviewdetailexpiry()),
            ("confirmation_required", AppStrings.ios_app_importreviewdetail()),
        ] {
            let availability = OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .share, sendState: .readyToReview, importPreviewKind: kind),
                hasConveyURL: true,
                isJournalPaired: true,
                journalSendConfirmed: true
            )
            XCTAssertEqual(availability.hint, expected, kind)
        }
    }

    func testAnExpiredReviewHasNothingToOpen() {
        let availability = OnThisPhoneItemDetailPresentation.journalAvailability(
            for: Self.item(sourceKind: .share, sendState: .reviewExpired, importID: "20261122_140500"),
            hasConveyURL: true,
            isJournalPaired: true,
            journalSendConfirmed: true
        )
        XCTAssertEqual(availability.action, .none)
        XCTAssertNotEqual(availability.hint, SourceVocabulary.onThisPhoneJournalHintPending)
    }

    func testFailureLegibilityRetryableMessageUsesSingularAndPluralAttempts() throws {
        let now = Self.date(year: 2026, month: 6, day: 14, hour: 12, minute: 0)

        let singular = try XCTUnwrap(OnThisPhoneItemDetailPresentation.failureLegibility(
            for: Self.item(
                sourceKind: .audio,
                sendState: .needsAttention,
                failureAttemptCount: 1,
                retryAvailable: true
            ),
            now: now
        ))
        XCTAssertEqual(
            singular.message,
            "hasn't reached your journal yet — tried 1 time. it'll try again automatically when you reconnect."
        )
        XCTAssertNil(singular.lastTried)

        let plural = try XCTUnwrap(OnThisPhoneItemDetailPresentation.failureLegibility(
            for: Self.item(
                sourceKind: .audio,
                sendState: .needsAttention,
                failureAttemptCount: 3,
                retryAvailable: true
            ),
            now: now
        ))
        XCTAssertEqual(
            plural.message,
            "hasn't reached your journal yet — tried 3 times. it'll try again automatically when you reconnect."
        )
    }

    func testFailureLegibilityPermanentMessageUsesPlainReasonBuckets() throws {
        let now = Self.date(year: 2026, month: 6, day: 14, hour: 12, minute: 0)
        let cases: [(String?, String)] = [
            ("network connection lost", "this can't go to your journal. the connection wasn't available. you can remove it from this device."),
            ("request timed out -1001", "this can't go to your journal. the connection took too long. you can remove it from this device."),
            ("HTTP 503: service unavailable", "this can't go to your journal. your journal couldn't accept it. you can remove it from this device."),
            ("upload failed after 3 attempts", "this can't go to your journal. something got in the way. you can remove it from this device."),
        ]

        for (rawReason, expectedMessage) in cases {
            let legibility = try XCTUnwrap(OnThisPhoneItemDetailPresentation.failureLegibility(
                for: Self.item(
                    sourceKind: .audio,
                    sendState: .needsAttention,
                    failureReason: rawReason,
                    failureAttemptCount: 3,
                    retryAvailable: false
                ),
                now: now
            ))
            XCTAssertEqual(legibility.message, expectedMessage)
        }
    }

    func testFailureBucketClassifiesPersistedFailureReasonShapes() {
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.failureBucket(for: "HTTP 503: service unavailable"), .server)
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.failureBucket(for: "request timed out -1001"), .timeout)
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.failureBucket(for: "network-lost"), .network)
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.failureBucket(for: "cannot-find-host"), .network)
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.failureBucket(for: "offline -1009"), .network)
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.failureBucket(for: "upload failed after 3 attempts"), .unknown)
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.failureBucket(for: "missing source details"), .unknown)
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.failureBucket(for: "source file"), .unknown)
    }

    func testFailureLegibilityFormatsLastTriedWithInjectedDateContext() throws {
        let now = Self.date(year: 2026, month: 6, day: 14, hour: 16, minute: 0)
        let lastAttemptAt = Self.date(year: 2026, month: 6, day: 14, hour: 15, minute: 0)

        let legibility = try XCTUnwrap(OnThisPhoneItemDetailPresentation.failureLegibility(
            for: Self.item(
                sourceKind: .audio,
                sendState: .needsAttention,
                failureAttemptCount: 1,
                retryAvailable: true,
                lastAttemptAt: lastAttemptAt
            ),
            now: now,
            locale: Self.locale,
            timeZone: Self.timeZone
        ))

        XCTAssertEqual(legibility.lastTried, "last tried today at 3:00\u{202F}PM")
    }

    func testJournalAvailabilityMatrix() {
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .audio, sendState: .savedOnThisPhone),
                hasConveyURL: true,
                isJournalPaired: true,
                journalSendConfirmed: true
            ),
            OnThisPhoneJournalAvailability(
                enabled: false,
                hint: SourceVocabulary.onThisPhoneJournalHintPending
            )
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .share, sendState: .sending),
                hasConveyURL: true,
                isJournalPaired: true,
                journalSendConfirmed: true
            ),
            OnThisPhoneJournalAvailability(
                enabled: false,
                hint: SourceVocabulary.onThisPhoneJournalHintPending
            )
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .location, sendState: .needsAttention),
                hasConveyURL: true,
                isJournalPaired: true,
                journalSendConfirmed: true
            ),
            OnThisPhoneJournalAvailability(
                enabled: false,
                hint: SourceVocabulary.onThisPhoneJournalHintPending
            )
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .share, sendState: .inYourJournal),
                hasConveyURL: true,
                isJournalPaired: true,
                journalSendConfirmed: true
            ),
            OnThisPhoneJournalAvailability(
                enabled: true,
                hint: SourceVocabulary.onThisPhoneJournalHintSaved
            )
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .location, sendState: .inYourJournal),
                hasConveyURL: true,
                isJournalPaired: true,
                journalSendConfirmed: true
            ),
            OnThisPhoneJournalAvailability(
                enabled: true,
                hint: SourceVocabulary.onThisPhoneJournalHintLocationSaved
            )
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .audio, sendState: .inYourJournal),
                hasConveyURL: false,
                isJournalPaired: true,
                journalSendConfirmed: true
            ),
            OnThisPhoneJournalAvailability(
                enabled: false,
                hint: SourceVocabulary.onThisPhoneJournalHintUnreachable
            )
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .location, sendState: .inYourJournal),
                hasConveyURL: false,
                isJournalPaired: true,
                journalSendConfirmed: true
            ),
            OnThisPhoneJournalAvailability(
                enabled: false,
                hint: SourceVocabulary.onThisPhoneJournalHintLocationUnreachable
            )
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .audio, sendState: .inYourJournal),
                hasConveyURL: false,
                isJournalPaired: false,
                journalSendConfirmed: false
            ),
            OnThisPhoneJournalAvailability(
                enabled: false,
                hint: SourceVocabulary.onThisPhoneJournalHintSaved
            )
        )
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.journalAvailability(
                for: Self.item(sourceKind: .location, sendState: .inYourJournal),
                hasConveyURL: false,
                isJournalPaired: false,
                journalSendConfirmed: false
            ),
            OnThisPhoneJournalAvailability(
                enabled: false,
                hint: SourceVocabulary.onThisPhoneJournalHintLocationSaved
            )
        )
    }

    func testDetailRowsUseExpectedOrderAndFallbacks() {
        let itemTime = Self.date(year: 2026, month: 6, day: 14, hour: 9, minute: 30)
        let audioRows = OnThisPhoneItemDetailPresentation.detailRows(
            for: Self.item(sourceKind: .audio, filename: "chunk.m4a", bytes: 2048, itemTime: itemTime),
            locale: Self.locale,
            timeZone: Self.timeZone
        )
        XCTAssertEqual(audioRows, [
            OnThisPhoneDetailRow(
                label: SourceVocabulary.onThisPhoneFileLabel,
                value: SourceVocabulary.onThisPhoneFileDetail(
                    filename: "chunk.m4a",
                    size: ByteCountFormatter.string(fromByteCount: 2048, countStyle: .file)
                )
            ),
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneWhenLabel, value: Self.fullDateTime(itemTime)),
        ])

        let fallbackRows = OnThisPhoneItemDetailPresentation.detailRows(
            for: Self.item(sourceKind: .share, filename: nil, bytes: nil, itemTime: nil),
            locale: Self.locale,
            timeZone: Self.timeZone
        )
        XCTAssertEqual(fallbackRows, [
            OnThisPhoneDetailRow(
                label: SourceVocabulary.onThisPhoneFileLabel,
                value: SourceVocabulary.onThisPhoneFileDetail(
                    filename: SourceVocabulary.notProvided,
                    size: nil
                )
            ),
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneWhenLabel, value: SourceVocabulary.notProvided),
        ])

        let locationRows = OnThisPhoneItemDetailPresentation.detailRows(
            for: Self.item(sourceKind: .location, itemTime: itemTime, locationFixCount: 1),
            locale: Self.locale,
            timeZone: Self.timeZone
        )
        XCTAssertEqual(locationRows, [
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneObservationsLabel, value: "1 fix"),
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneWhenLabel, value: Self.fullDateTime(itemTime)),
        ])

        let missingLocationRows = OnThisPhoneItemDetailPresentation.detailRows(
            for: Self.item(sourceKind: .location, itemTime: nil, locationFixCount: nil),
            locale: Self.locale,
            timeZone: Self.timeZone
        )
        XCTAssertEqual(missingLocationRows, [
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneObservationsLabel, value: SourceVocabulary.notProvided),
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneWhenLabel, value: SourceVocabulary.notProvided),
        ])
    }

    func testDetailRowsIncludeFailureDetailWhenAvailable() {
        let itemTime = Self.date(year: 2026, month: 6, day: 14, hour: 9, minute: 30)
        let rows = OnThisPhoneItemDetailPresentation.detailRows(
            for: Self.item(
                sourceKind: .audio,
                sendState: .needsAttention,
                filename: "chunk.m4a",
                bytes: 2048,
                itemTime: itemTime,
                failureReason: "journal rejected the upload (HTTP 503)",
                failureAttemptCount: 5,
                sourceLabel: SourceVocabulary.onThisPhoneWatchAudioSourceLabel,
                retryAvailable: true
            ),
            locale: Self.locale,
            timeZone: Self.timeZone
        )

        XCTAssertEqual(rows, [
            OnThisPhoneDetailRow(
                label: SourceVocabulary.onThisPhoneFileLabel,
                value: SourceVocabulary.onThisPhoneFileDetail(
                    filename: "chunk.m4a",
                    size: ByteCountFormatter.string(fromByteCount: 2048, countStyle: .file)
                )
            ),
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneWhenLabel, value: Self.fullDateTime(itemTime)),
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneSourceLabel, value: SourceVocabulary.onThisPhoneWatchAudioSourceLabel),
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneFailureReasonLabel, value: "journal rejected the upload (HTTP 503)"),
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneFailureStatusLabel, value: "upload failed after 5 attempts"),
        ])
        XCTAssertFalse(rows.contains { $0.label == "next" || $0.value.contains("tap retry") })
    }

    func testCalendarAndObsidianNeverShowRawTransferFilename() throws {
        let itemTime = Self.date(year: 2026, month: 6, day: 14, hour: 9, minute: 30)
        let rawCalendar = "calendar_dcfd2b98a82e0939f41234567890abcdef1234567890abcdef12345678a059f.jsonl"
        let rawObsidian = "obsidian_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.jsonl"

        let calendarWithCount = Self.item(
            sourceKind: .calendar,
            sendState: .needsAttention,
            filename: rawCalendar,
            bytes: 111,
            itemTime: itemTime,
            itemCount: 3,
            failureReason: "HTTP 503",
            failureAttemptCount: 2,
            retryAvailable: true
        )
        let expectedEvents = try XCTUnwrap(calendarWithCount.countLabel())
        XCTAssertEqual(calendarWithCount.rowDescriptorText, expectedEvents)
        XCTAssertEqual(calendarWithCount.rowPayloadText, expectedEvents)
        XCTAssertEqual(calendarWithCount.dropDescriptor(kinds: [.calendar]), expectedEvents)
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.summaryBig(for: calendarWithCount), expectedEvents)
        XCTAssertTrue(calendarWithCount.voiceOverText.contains(expectedEvents))
        XCTAssertFalse(calendarWithCount.voiceOverText.contains(".jsonl"))
        let calendarRows = OnThisPhoneItemDetailPresentation.detailRows(
            for: calendarWithCount,
            locale: Self.locale,
            timeZone: Self.timeZone
        )
        XCTAssertFalse(calendarRows.contains { $0.label == SourceVocabulary.onThisPhoneFileLabel })
        XCTAssertFalse(calendarRows.contains { $0.value.contains(".jsonl") })
        XCTAssertEqual(calendarRows.map(\.label), [
            SourceVocabulary.onThisPhoneWhenLabel,
            SourceVocabulary.onThisPhoneFailureReasonLabel,
            SourceVocabulary.onThisPhoneFailureStatusLabel,
        ])

        let calendarWithoutCount = Self.item(
            sourceKind: .calendar,
            filename: rawCalendar,
            bytes: 111,
            itemTime: itemTime,
            itemCount: nil
        )
        XCTAssertTrue(calendarWithoutCount.rowDescriptorText.isEmpty)
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summaryBig(for: calendarWithoutCount),
            SourceVocabulary.onThisPhoneSourceName(for: .calendar)
        )
        for text in [
            calendarWithoutCount.rowDescriptorText,
            calendarWithoutCount.rowPayloadText,
            calendarWithoutCount.voiceOverText,
            calendarWithoutCount.dropDescriptor(kinds: [.calendar]),
            OnThisPhoneItemDetailPresentation.summaryBig(for: calendarWithoutCount),
        ] {
            XCTAssertFalse(text.contains("calendar_"))
            XCTAssertFalse(text.contains(".jsonl"))
        }

        let obsidianWithCount = Self.item(
            sourceKind: .obsidian,
            filename: rawObsidian,
            bytes: 2048,
            itemTime: itemTime,
            itemCount: 4,
            vaultName: "Personal"
        )
        let expectedNotes = try XCTUnwrap(obsidianWithCount.countLabel())
        XCTAssertEqual(obsidianWithCount.rowDescriptorText, expectedNotes)
        XCTAssertEqual(obsidianWithCount.rowPayloadText, expectedNotes)
        XCTAssertEqual(obsidianWithCount.dropDescriptor(kinds: [.obsidian]), expectedNotes)
        XCTAssertEqual(OnThisPhoneItemDetailPresentation.summaryBig(for: obsidianWithCount), expectedNotes)
        XCTAssertFalse(obsidianWithCount.voiceOverText.contains(".jsonl"))
        let obsidianRows = OnThisPhoneItemDetailPresentation.detailRows(
            for: obsidianWithCount,
            locale: Self.locale,
            timeZone: Self.timeZone
        )
        XCTAssertEqual(obsidianRows, [
            OnThisPhoneDetailRow(label: AppStrings.ios_obsidian_vault(), value: "Personal"),
            OnThisPhoneDetailRow(label: SourceVocabulary.onThisPhoneWhenLabel, value: Self.fullDateTime(itemTime)),
        ])

        let obsidianWithoutCount = Self.item(
            sourceKind: .obsidian,
            filename: rawObsidian,
            bytes: 2048,
            itemTime: itemTime,
            itemCount: nil,
            vaultName: "Personal"
        )
        XCTAssertEqual(obsidianWithoutCount.rowDescriptorText, "Personal")
        XCTAssertEqual(obsidianWithoutCount.rowPayloadText, "Personal")
        XCTAssertEqual(
            OnThisPhoneItemDetailPresentation.summaryBig(for: obsidianWithoutCount),
            SourceVocabulary.onThisPhoneSourceName(for: .obsidian)
        )
        XCTAssertFalse(obsidianWithoutCount.voiceOverText.contains(".jsonl"))

        let obsidianBlankVault = Self.item(
            sourceKind: .obsidian,
            filename: rawObsidian,
            bytes: 2048,
            itemTime: itemTime,
            itemCount: 1,
            vaultName: "   \n "
        )
        XCTAssertFalse(
            OnThisPhoneItemDetailPresentation.detailRows(
                for: obsidianBlankVault,
                locale: Self.locale,
                timeZone: Self.timeZone
            ).contains { $0.label == AppStrings.ios_obsidian_vault() }
        )
    }

    func testCalendarAndObsidianTransferHoldersPopulateCountsAndVaultName() throws {
        let now = Self.date(year: 2026, month: 6, day: 14, hour: 9, minute: 30)
        let calendarManifest = TransferManifest(
            itemID: UUID(),
            source: CalendarTransfer.sourceKey,
            createdAt: now,
            priority: TransferPriorityInputs(basePriority: .low, sourceKey: CalendarTransfer.sourceKey),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: CalendarTransfer.partID,
                    kind: .file,
                    relativePath: "calendar_0123456789abcdef.jsonl",
                    filename: "calendar_0123456789abcdef.jsonl",
                    contentType: CalendarTransfer.contentType,
                    byteCount: 111,
                    contentHash: "0123456789abcdef"
                ),
            ],
            endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest"),
            meta: .object(["source": .string(CalendarTransfer.sourceKey), "notes": .int(2)]),
            appVersion: "1.0"
        )
        let calendarItem = try XCTUnwrap(CalendarTransferHolder.items(snapshots: [
            TransferItemSnapshot(
                manifest: calendarManifest,
                state: .queued,
                attempts: 0,
                refusalPaced: false
            ),
        ]).first)
        XCTAssertEqual(calendarItem.itemCount, 2)
        XCTAssertFalse(calendarItem.rowDescriptorText.contains(".jsonl"))

        let obsidianManifest = TransferManifest(
            itemID: UUID(),
            source: ObsidianTransfer.sourceKey,
            createdAt: now,
            priority: TransferPriorityInputs(basePriority: .low, sourceKey: ObsidianTransfer.sourceKey),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: ObsidianTransfer.partID,
                    kind: .file,
                    relativePath: "obsidian_fedcba9876543210.jsonl",
                    filename: "obsidian_fedcba9876543210.jsonl",
                    contentType: ObsidianTransfer.contentType,
                    byteCount: 256,
                    contentHash: "fedcba9876543210"
                ),
            ],
            endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest"),
            meta: .object([
                "vaultID": .string("vault-1"),
                "folderName": .string("JournalVault"),
                "notes": .int(5),
            ]),
            appVersion: "1.0"
        )
        let obsidianItem = try XCTUnwrap(ObsidianTransferHolder.items(snapshots: [
            TransferItemSnapshot(
                manifest: obsidianManifest,
                state: .queued,
                attempts: 0,
                refusalPaced: false
            ),
        ]).first)
        XCTAssertEqual(obsidianItem.itemCount, 5)
        XCTAssertEqual(obsidianItem.vaultName, "JournalVault")
        XCTAssertFalse(obsidianItem.rowDescriptorText.contains(".jsonl"))
    }
}

private extension OnThisPhoneItemDetailPresentationTests {
    static let locale = Locale(identifier: "en_US_POSIX")
    static let timeZone = TimeZone(secondsFromGMT: 0)!

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = self.timeZone
        return calendar
    }

    static func item(
        sourceKind: OnThisPhoneSourceKind,
        sendState: OnThisPhoneSendState = .savedOnThisPhone,
        contentType: String? = nil,
        filename: String? = "item.dat",
        bytes: Int64? = nil,
        originApp: String? = nil,
        itemTime: Date? = nil,
        rawFileURL: URL? = nil,
        audioDurationS: Double? = nil,
        locationFixCount: Int? = nil,
        itemCount: Int? = nil,
        vaultName: String? = nil,
        failureReason: String? = nil,
        failureAttemptCount: Int? = nil,
        sourceLabel: String? = nil,
        retryAvailable: Bool = false,
        lastAttemptAt: Date? = nil,
        refusalPaced: Bool = false,
        startsOnlyWithOwner: Bool = false,
        importID: String? = nil,
        importPreviewKind: String? = nil
    ) -> OnThisPhoneItem {
        OnThisPhoneItem(
            id: UUID().uuidString,
            sourceKind: sourceKind,
            sendState: sendState,
            contentType: contentType,
            filename: filename,
            bytes: bytes,
            originApp: originApp,
            basis: nil,
            itemTime: itemTime,
            targetJournal: nil,
            stream: nil,
            day: nil,
            segment: nil,
            deliveredAt: nil,
            rawFileURL: rawFileURL,
            audioDurationS: audioDurationS,
            locationFixCount: locationFixCount,
            itemCount: itemCount,
            vaultName: vaultName,
            failureReason: failureReason,
            failureAttemptCount: failureAttemptCount,
            sourceLabel: sourceLabel,
            retryAvailable: retryAvailable,
            lastAttemptAt: lastAttemptAt,
            refusalPaced: refusalPaced,
            startsOnlyWithOwner: startsOnlyWithOwner,
            importID: importID,
            importPreviewKind: importPreviewKind
        )
    }

    static func date(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        DateComponents(
            calendar: self.calendar,
            timeZone: self.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        ).date!
    }

    static func shortTime(_ date: Date) -> String {
        OnThisPhoneItemDetailPresentation.shortTimeLabel(
            for: date,
            locale: self.locale,
            timeZone: self.timeZone
        )
    }

    static func fullDateTime(_ date: Date) -> String {
        OnThisPhoneItemDetailPresentation.fullDateTimeLabel(
            for: date,
            locale: self.locale,
            timeZone: self.timeZone
        )
    }

    static func relativeDay(_ date: Date, now: Date) -> String {
        OnThisPhoneItemDetailPresentation.relativeDayLabel(
            for: date,
            now: now,
            calendar: self.calendar,
            locale: self.locale,
            timeZone: self.timeZone
        )
    }

    static func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = self.calendar
        formatter.locale = self.locale
        formatter.timeZone = self.timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
}
