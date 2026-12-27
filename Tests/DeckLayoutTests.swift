// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SwiftUI
import XCTest

/// The deck's width to layout decision, exercised at synthetic widths.
///
/// There is no programmatic iPad window resizing and XCUITest cannot drag window
/// chrome, so the half, third and quadrant widths are reachable only here. The
/// band values are referenced symbolically on purpose: they are a styling choice,
/// and a correct retune must not turn these red.
nonisolated final class DeckLayoutTests: XCTestCase {
    /// Non-accessibility sizes, smallest first.
    private static let standardSizes: [DynamicTypeSize] = [
        .xSmall, .small, .medium, .large, .xLarge, .xxLarge, .xxxLarge,
    ]

    private static let accessibilitySizes: [DynamicTypeSize] = [
        .accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5,
    ]

    /// Two columns, once achieved, are never lost by widening the column.
    func testTwoColumnsAreMonotonicInWidth() {
        for size in Self.standardSizes {
            var seenTwo = false
            var width: CGFloat = 0
            while width <= 1400 {
                let count = deckLayout(columnWidth: width, dynamicTypeSize: size).columnCount
                if count >= 2 {
                    seenTwo = true
                } else {
                    XCTAssertFalse(seenTwo, "two columns lost by widening to \(width) at \(size)")
                }
                width += 1
            }
        }
    }

    // MARK: - accessibility sizes

    /// AC11. One column, and the shell behaves as compact.
    func testAccessibilitySizesCollapseToOneColumnAndReadAsCompact() {
        for size in Self.accessibilitySizes {
            for width in [404, 412, 420, 1032, 1376] as [CGFloat] {
                XCTAssertEqual(
                    deckLayout(columnWidth: width, dynamicTypeSize: size).columnCount,
                    1,
                    "width \(width) at \(size)"
                )
            }
        }
    }

    // MARK: - the phone deck

    /// Constraint: the full-width phone deck keeps its tile minimum and its two
    /// columns. There is only one tile minimum, so nothing can lower it.
    func testPhoneWidthsKeepTheTileMinimumAndTwoColumns() {
        for width in [375, 390, 402, 414, 440] as [CGFloat] {
            let layout = deckLayout(columnWidth: width, dynamicTypeSize: .large)
            XCTAssertEqual(layout.tileMinimum, DeckMetrics.tileMinimum, "width \(width)")
            XCTAssertEqual(layout.columnCount, 2, "width \(width)")
        }
    }

    /// The derived threshold is exactly where two tiles first fit at the default
    /// size, padding included.
    func testTwoColumnThresholdIsWhereTwoTilesFirstFit() {
        XCTAssertEqual(
            deckLayout(columnWidth: DeckMetrics.twoColumnThreshold, dynamicTypeSize: .large).columnCount,
            2
        )
        XCTAssertEqual(
            deckLayout(columnWidth: DeckMetrics.twoColumnThreshold - 1, dynamicTypeSize: .large).columnCount,
            1
        )
    }

    /// A narrow deck reports one column rather than two overlapping ones.
    func testVeryNarrowWidthsReportOneColumn() {
        for width in [0, 100, 200, 320] as [CGFloat] {
            XCTAssertEqual(
                deckLayout(columnWidth: width, dynamicTypeSize: .large).columnCount,
                1,
                "width \(width)"
            )
        }
    }

    // MARK: - the scale table

    func testBodyTextScaleIsOneAtTheDefaultAndRisesMonotonically() {
        XCTAssertEqual(bodyTextScale(for: .large), 1)
        let all = Self.standardSizes + Self.accessibilitySizes
        for (smaller, larger) in zip(all, all.dropFirst()) {
            XCTAssertLessThan(
                bodyTextScale(for: smaller),
                bodyTextScale(for: larger),
                "\(smaller) vs \(larger)"
            )
        }
    }

    /// The tile minimum scales with the text size, which is what keeps a label
    /// from being squeezed as type grows.
    func testTileMinimumScalesWithTextSize() {
        let base = deckLayout(columnWidth: DeckMetrics.columnIdeal, dynamicTypeSize: .large).tileMinimum
        let stepped = deckLayout(columnWidth: DeckMetrics.columnIdeal, dynamicTypeSize: .xLarge).tileMinimum
        XCTAssertGreaterThan(stepped, base)
    }
}

/// Moving between one side and two carries what is open along.
@MainActor
final class ShellShapeTests: XCTestCase {
    func testPhonePresentationsHandOffToTheMatchingSplitRoot() {
        XCTAssertEqual(
            RootShellView.phonePresentationToSplitRoot(
                presentedPane: .journal,
                showingSources: false,
                showingJournalLives: false
            ),
            .journal
        )
        XCTAssertEqual(
            RootShellView.phonePresentationToSplitRoot(
                presentedPane: nil,
                showingSources: false,
                showingJournalLives: false,
                isPhoneJournalOpen: true
            ),
            .journal
        )
        // When the full-screen phone journal is open over the shelf drawer, unfolding hands
        // the live journal (not the shelf) to the right side.
        XCTAssertEqual(
            RootShellView.phonePresentationToSplitRoot(
                presentedPane: .shelf,
                showingSources: false,
                showingJournalLives: false,
                isPhoneJournalOpen: true
            ),
            .journal
        )
        XCTAssertEqual(
            RootShellView.phonePresentationToSplitRoot(
                presentedPane: .status,
                showingSources: false,
                showingJournalLives: false
            ),
            .status
        )
        XCTAssertEqual(
            RootShellView.phonePresentationToSplitRoot(
                presentedPane: .shelf,
                showingSources: false,
                showingJournalLives: false
            ),
            .shelf
        )
        XCTAssertEqual(
            RootShellView.phonePresentationToSplitRoot(
                presentedPane: nil,
                showingSources: true,
                showingJournalLives: false
            ),
            .addMore
        )
        XCTAssertEqual(
            RootShellView.phonePresentationToSplitRoot(
                presentedPane: nil,
                showingSources: false,
                showingJournalLives: true
            ),
            .journalSetup
        )
        XCTAssertNil(
            RootShellView.phonePresentationToSplitRoot(
                presentedPane: nil,
                showingSources: false,
                showingJournalLives: false
            )
        )
    }
}

nonisolated final class DeckFoldTests: XCTestCase {
    /// The foldable's inner display in portrait holds three tiles across; with the
    /// fold through the deck it holds two, so the fold lands in the gutter.
    func testAFoldThroughTheDeckHoldsTheColumnCountEven() {
        XCTAssertEqual(deckLayout(columnWidth: 669, dynamicTypeSize: .large).columnCount, 3)
        XCTAssertEqual(deckLayout(columnWidth: 669, dynamicTypeSize: .large, spansFold: true).columnCount, 2)
    }

    func testEvenAndSingleCountsAreUntouchedByAFold() {
        for width: CGFloat in [DeckMetrics.twoColumnThreshold, 382, 412, 1032] {
            let plain = deckLayout(columnWidth: width, dynamicTypeSize: .large).columnCount
            guard plain % 2 == 0 else { continue }
            XCTAssertEqual(deckLayout(columnWidth: width, dynamicTypeSize: .large, spansFold: true).columnCount, plain, "\(width)")
        }
        XCTAssertEqual(deckLayout(columnWidth: 669, dynamicTypeSize: .accessibility2, spansFold: true).columnCount, 1)
    }
}
