// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import SwiftUI
import XCTest

nonisolated final class SourceDetailPresentationTests: XCTestCase {
    func testElapsedLineIsTheTimeAloneBecauseTheVerdictAlreadySaysOn() {
        let formatted = String(format: "%02d:%02d", 134 / 60, 134 % 60)

        XCTAssertEqual(SourceDetailPresentation.elapsedLine(formatted: formatted), "02:14")
        XCTAssertEqual(SourceDetailPresentation.elapsedAccessibilityLabel(formatted: formatted), "on for 02:14")
    }

    func testAudioDeliverySummaryNamesRecordingsNotLocationUpdates() {
        XCTAssertEqual(AudioDetailPresentation.deliverySummary(pending: 1).line, "1 recording on the way to your journal.")
        XCTAssertEqual(AudioDetailPresentation.deliverySummary(pending: 3).line, "3 recordings on the way to your journal.")
        XCTAssertEqual(AudioDetailPresentation.deliverySummary(pending: 0).line, "nothing waiting right now.")
    }

    func testActiveSourceStateLabelStaysOn() {
        XCTAssertEqual(SourceState.active.label, "on")
    }

    func testFormattedElapsedHandlesZeroSecondsMinutesHoursAndNegativeSkew() {
        let start = Date(timeIntervalSince1970: 1_776_144_000)

        XCTAssertEqual(ObserverElapsedSchedule.formattedElapsed(since: start, at: start), "00:00")
        XCTAssertEqual(ObserverElapsedSchedule.formattedElapsed(since: start, at: start.addingTimeInterval(7)), "00:07")
        XCTAssertEqual(ObserverElapsedSchedule.formattedElapsed(since: start, at: start.addingTimeInterval(65)), "01:05")
        XCTAssertEqual(ObserverElapsedSchedule.formattedElapsed(since: start, at: start.addingTimeInterval(3661)), "61:01")
        XCTAssertEqual(ObserverElapsedSchedule.formattedElapsed(since: start, at: start.addingTimeInterval(-5)), "00:00")
    }

    func testObserverElapsedScheduleTicksOnlyWhileSceneActive() {
        let start = Date(timeIntervalSince1970: 1_776_144_000)

        let activeEntries = Array(
            ObserverElapsedSchedule(sessionStart: start, sceneActive: true)
                .entries(from: start, mode: .normal)
                .prefix(3)
        )
        XCTAssertEqual(
            activeEntries,
            [start, start.addingTimeInterval(1), start.addingTimeInterval(2)]
        )

        let inactiveEntries = Array(
            ObserverElapsedSchedule(sessionStart: start, sceneActive: false)
                .entries(from: start, mode: .normal)
                .prefix(3)
        )
        XCTAssertEqual(inactiveEntries, [start])
    }
}
