// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import XCTest

nonisolated final class ObserverWidgetConfigurationIntentTests: XCTestCase {
    @MainActor
    func testSourceAdapterCoversTheRealSourceVocabulary() {
        let sourceKinds = Set(ObserverWidgetSource.allCases.map(\.sourceKind))

        XCTAssertEqual(
            sourceKinds,
            [.observer, .location, .screencast]
        )
        XCTAssertEqual(sourceKinds.count, 3)

        for sourceKind in sourceKinds {
            XCTAssertEqual(ObserverWidgetSource(sourceKind: sourceKind)?.sourceKind, sourceKind)
        }
        // Watch, calendar, and Safari have no small widget presentation.
        XCTAssertNil(ObserverWidgetSource(sourceKind: .watch))
        XCTAssertNil(ObserverWidgetSource(sourceKind: .calendar))
    }

    @MainActor
    func testConfigurationIntentRetainsTheSelectedSource() {
        let intent = ObserverWidgetConfigurationIntent(source: .location)

        XCTAssertEqual(intent.source.sourceKind, .location)
    }
}
