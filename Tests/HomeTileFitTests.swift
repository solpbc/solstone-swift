// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SwiftUI
import XCTest

/// How a tile's words fit when Home has the journal beside it. Two tiles across a 320-point Home
/// are 138 points wide each.
@MainActor
final class HomeTileFitTests: XCTestCase {
    private func fit(
        _ text: String, _ language: String, role: HomeTileText.Role = .name, tile: CGFloat = 138,
        size: DynamicTypeSize = .large
    ) -> HomeTileFit.Fit {
        HomeTileText.fit(
            text, role: role, tileWidth: tile, dynamicTypeSize: size, bold: false, locale: Locale(identifier: language)
        )
    }

    func testANameThatWrapsBetweenItsWordsKeepsItsSize() {
        for (name, language) in [("screenshots", "en"), ("capturas de pantalla", "es"), ("captures d’écran", "fr")] {
            XCTAssertEqual(self.fit(name, language), .init(text: name, size: 17), name)
            XCTAssertEqual(self.fit(name, language).leading, 0, name)
        }
    }

    func testAWordALittleTooWideIsDrawnSmallerAndStaysWhole() {
        let name = self.fit("importazione", "it")
        XCTAssertEqual(name.text, "importazione")
        XCTAssertTrue((15 ..< 17).contains(name.size), "\(name.size)")

        for (state, language) in [("braucht Aufmerksamkeit", "de"), ("configurazione in corso", "it")] {
            let fit = self.fit(state, language, role: .state)
            XCTAssertEqual(fit.text, state)
            XCTAssertTrue((12.75 ..< 15).contains(fit.size), "\(state) \(fit.size)")
        }
    }

    func testAWordTooWideAtTheSmallestSizeBreaksAtItsSeam() {
        let fit = self.fit("Bildschirmfotos", "de")
        XCTAssertEqual(fit.text, "Bildschirm-\nfotos")
        XCTAssertEqual(fit.size, 15, accuracy: 0.26)
        XCTAssertEqual(self.fit("alle Bildschirmfotos hier", "de").text, "alle\nBildschirm-\nfotos hier")
    }

    func testAWordWithNowhereToBreakGetsSmallerInstead() {
        let fit = self.fit("Bildschirmfotos", "zxx")
        XCTAssertEqual(fit.text, "Bildschirmfotos")
        XCTAssertLessThan(fit.size, 15)
    }

    /// The tile and its words grow together, so what fits at one text size fits at the next.
    func testALargerTextSizeOnALargerTileKeepsTheSameWords() {
        let larger = self.fit("Bildschirmfotos", "de", tile: 138 * bodyTextScale(for: .xLarge), size: .xLarge)
        XCTAssertEqual(larger.text, "Bildschirm-\nfotos")
        XCTAssertGreaterThan(larger.size, 15)
    }

    /// Each of these is wider than the tile, and has no space where the line ends.
    func testLanguagesWithoutSpacesBreakBetweenTheirWords() {
        XCTAssertEqual(self.fit("မျက်နှာပြင်ပုံများ", "my").text, "မျက်နှာပြင်\nပုံများ")
        XCTAssertGreaterThanOrEqual(self.fit("မျက်နှာပြင်ပုံများ", "my").leading, 5, "its letters stack taller")
        XCTAssertEqual(self.fit("သင့်မျက်နှာပြင်ပေါ်ရှိ အရာ", "my", role: .line).text, "သင့်မျက်နှာပြင်\nပေါ်ရှိ အရာ")
        XCTAssertEqual(self.fit("สิ่งที่อยู่บนหน้าจอของคุณ", "th", role: .line).text, "สิ่งที่อยู่บน\nหน้าจอของคุณ")
        XCTAssertEqual(self.fit("屏幕上的内容", "zh-Hans", role: .line).text, "屏幕上的内容")
    }

    /// Another font draws the letters Comfortaa doesn't have, and some are taller than its lines.
    func testATitleGivesTallerLettersRoomBetweenItsLines() {
        for size in [DynamicTypeSize.large, .accessibility5] {
            func leading(_ text: String) -> CGFloat {
                ShellFont.leading(of: text, size: 18, relativeTo: .headline, dynamicTypeSize: size)
            }
            for text in ["which sites do you want in your journal?", "Überprüfung nicht möglich"] {
                XCTAssertEqual(leading(text), 0, text)
            }
            for text in [
                "तुम्हाला तुमच्या जर्नलमध्ये कोणत्या साइट हव्या आहेत?", "support@solstone.app पर ईमेल करें",
                "Bạn muốn những trang nào có trong nhật ký?",
            ] {
                XCTAssertGreaterThan(leading(text), 0, text)
            }
        }
        func height(_ view: some View) -> CGFloat {
            UIHostingController(rootView: view.frame(width: 200)).sizeThatFits(in: CGSize(width: 200, height: 10_000)).height
        }
        let text = "तुम्हाला तुमच्या जर्नलमध्ये कोणत्या साइट हव्या आहेत?"
        XCTAssertGreaterThan(height(ShellTitle(text, size: 18)), height(Text(verbatim: text).font(ShellFont.sectionTitle)))
    }

    /// The same tile at the same width: held to a few lines where Home has the window, whole beside the journal.
    func testNoLineOfATileIsCutBesideTheJournal() {
        func height(_ tile: some View, narrow: Bool) -> CGFloat {
            let view = tile.environment(\.narrowTileWidth, narrow ? 138 : nil).frame(width: 138).fixedSize(horizontal: false, vertical: true)
            return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 138, height: 10_000)).height
        }
        let long = "everything that was said about the garden and what is left to plant this week"
        let pin = TilePin(tileID: "tl_000000000000000000000001", manifestCID: "bafyreib", name: long, origin: .agent(label: long), pinnedAtMs: 1)
        for offline in [false, true] {
            let card = HomePinnedTileCard(pin: pin, iconData: nil, offline: offline)
            XCTAssertGreaterThan(height(card, narrow: true), height(card, narrow: false) + 40, "offline: \(offline)")
        }
        let entry = KnownSources.Entry(source: "calendar", origin: "declared", detail: nil, state: "paused", declared_at: nil, last_synced_at: nil)
        let device = KnownSources.Device(cid: "other", display_label: long, device_type: "laptop", device_last_seen_at: nil, sources: [entry])
        let line = SharedSourceTileLine(device: device, entry: entry, now: Date())
        XCTAssertGreaterThan(height(line, narrow: true), height(line, narrow: false) + 20)
        XCTAssertGreaterThan(height(Text(verbatim: long).tileLineLimit(2), narrow: true), height(Text(verbatim: long).tileLineLimit(2), narrow: false))
    }

    func testNothingToFitLeavesTheWordsAlone() {
        XCTAssertEqual(self.fit("", "en").text, "")
        XCTAssertEqual(self.fit("Bildschirmfotos", "de", tile: 0), .init(text: "Bildschirmfotos", size: 17))
    }

    func testHomeTileTextFitCacheMatchesUncachedTracksHitsAndBoundsCapacity() {
        HomeTileText.resetFitCacheForTesting()
        defer { HomeTileText.resetFitCacheForTesting() }

        let samples: [(text: String, locale: String)] = [
            ("screenshots", "en"),
            ("तुम्हाला तुमच्या जर्नलमध्ये कोणत्या साइट हव्या आहेत?", "mr"),
            ("မျက်နှာပြင်ပုံများ", "my"),
            ("స్క్రీన్‌షాట్‌లు", "te"),
            ("మీ స్క్రీన్‌పై ఉన్నది", "te"),
        ]
        let roles: [HomeTileText.Role] = [.name, .state, .line]
        let sizes: [DynamicTypeSize] = [.large, .xLarge, .accessibility3]
        let widths: [CGFloat] = [138.25, 138.5, 151.33333333333334]

        var expectedComputes = 0
        for sample in samples {
            let locale = Locale(identifier: sample.locale)
            for role in roles {
                for size in sizes {
                    for bold in [false, true] {
                        let width = widths[(expectedComputes) % widths.count]
                        let expected = HomeTileText.computeFitUncached(
                            sample.text,
                            role: role,
                            tileWidth: width,
                            dynamicTypeSize: size,
                            bold: bold,
                            locale: locale
                        )
                        let first = HomeTileText.fit(
                            sample.text,
                            role: role,
                            tileWidth: width,
                            dynamicTypeSize: size,
                            bold: bold,
                            locale: locale
                        )
                        expectedComputes += 1
                        XCTAssertEqual(first, expected, "\(sample.locale) \(role) \(size) bold=\(bold)")
                        XCTAssertEqual(HomeTileText.fitComputeCountForTesting, expectedComputes)

                        // Exact repeat hits cache without recomputing.
                        let second = HomeTileText.fit(
                            sample.text,
                            role: role,
                            tileWidth: width,
                            dynamicTypeSize: size,
                            bold: bold,
                            locale: locale
                        )
                        XCTAssertEqual(second, expected)
                        XCTAssertEqual(HomeTileText.fitComputeCountForTesting, expectedComputes)
                    }
                }
            }
        }

        // Distinct fractional widths keep distinct cache slots with exact parity.
        let computesBeforeFractional = HomeTileText.fitComputeCountForTesting
        let cacheBeforeFractional = HomeTileText.fitCacheCountForTesting
        let narrowA = HomeTileText.fit(
            "importazione", role: .name, tileWidth: 138.25, dynamicTypeSize: .large, bold: false, locale: Locale(identifier: "it")
        )
        XCTAssertEqual(HomeTileText.fitComputeCountForTesting, computesBeforeFractional + 1)
        XCTAssertEqual(HomeTileText.fitCacheCountForTesting, cacheBeforeFractional + 1)

        let narrowB = HomeTileText.fit(
            "importazione", role: .name, tileWidth: 138.75, dynamicTypeSize: .large, bold: false, locale: Locale(identifier: "it")
        )
        XCTAssertEqual(HomeTileText.fitComputeCountForTesting, computesBeforeFractional + 2)
        XCTAssertEqual(HomeTileText.fitCacheCountForTesting, cacheBeforeFractional + 2)

        // Repeating each fractional width hits its own distinct slot without recomputing.
        XCTAssertEqual(
            HomeTileText.fit(
                "importazione", role: .name, tileWidth: 138.25, dynamicTypeSize: .large, bold: false, locale: Locale(identifier: "it")
            ),
            narrowA
        )
        XCTAssertEqual(
            HomeTileText.fit(
                "importazione", role: .name, tileWidth: 138.75, dynamicTypeSize: .large, bold: false, locale: Locale(identifier: "it")
            ),
            narrowB
        )
        XCTAssertEqual(HomeTileText.fitComputeCountForTesting, computesBeforeFractional + 2)
        XCTAssertEqual(HomeTileText.fitCacheCountForTesting, cacheBeforeFractional + 2)

        XCTAssertEqual(
            narrowA,
            HomeTileText.computeFitUncached(
                "importazione", role: .name, tileWidth: 138.25, dynamicTypeSize: .large, bold: false, locale: Locale(identifier: "it")
            )
        )
        XCTAssertEqual(
            narrowB,
            HomeTileText.computeFitUncached(
                "importazione", role: .name, tileWidth: 138.75, dynamicTypeSize: .large, bold: false, locale: Locale(identifier: "it")
            )
        )

        // Non-finite widths bypass the cache safely and match uncached computation.
        let countBeforeNonFinite = HomeTileText.fitCacheCountForTesting
        for width in [CGFloat.nan, .infinity, -.infinity] {
            let result = HomeTileText.fit(
                "screenshots", role: .name, tileWidth: width, dynamicTypeSize: .large, bold: false, locale: Locale(identifier: "en")
            )
            let expected = HomeTileText.computeFitUncached(
                "screenshots", role: .name, tileWidth: width, dynamicTypeSize: .large, bold: false, locale: Locale(identifier: "en")
            )
            XCTAssertEqual(result, expected)
        }
        XCTAssertEqual(HomeTileText.fitCacheCountForTesting, countBeforeNonFinite)

        // Capacity stays <= 256 and LRU preserves hot entries over untouched older ones.
        HomeTileText.resetFitCacheForTesting()
        let en = Locale(identifier: "en")
        _ = HomeTileText.fit("hot-home-tile", role: .name, tileWidth: 138.25, dynamicTypeSize: .large, bold: false, locale: en)
        for index in 0..<(HomeTileText.fitCacheCapacity - 1) {
            _ = HomeTileText.fit("tile-\(index)", role: .line, tileWidth: 138.5, dynamicTypeSize: .large, bold: false, locale: en)
        }
        XCTAssertEqual(HomeTileText.fitCacheCountForTesting, HomeTileText.fitCacheCapacity)

        // Touch the hot entry so it moves to most-recently-used before exceeding capacity.
        let computesBeforeHotTouch = HomeTileText.fitComputeCountForTesting
        _ = HomeTileText.fit("hot-home-tile", role: .name, tileWidth: 138.25, dynamicTypeSize: .large, bold: false, locale: en)
        XCTAssertEqual(HomeTileText.fitComputeCountForTesting, computesBeforeHotTouch)

        for index in HomeTileText.fitCacheCapacity..<(HomeTileText.fitCacheCapacity + 16) {
            _ = HomeTileText.fit("tile-\(index)", role: .line, tileWidth: 138.5, dynamicTypeSize: .large, bold: false, locale: en)
        }
        XCTAssertLessThanOrEqual(HomeTileText.fitCacheCountForTesting, 256)
        XCTAssertEqual(HomeTileText.fitCacheCountForTesting, HomeTileText.fitCacheCapacity)

        // Hot entry must still be cached; oldest untouched entry must have been evicted.
        let computesAfterOverflow = HomeTileText.fitComputeCountForTesting
        _ = HomeTileText.fit("hot-home-tile", role: .name, tileWidth: 138.25, dynamicTypeSize: .large, bold: false, locale: en)
        XCTAssertEqual(HomeTileText.fitComputeCountForTesting, computesAfterOverflow)
        _ = HomeTileText.fit("tile-0", role: .line, tileWidth: 138.5, dynamicTypeSize: .large, bold: false, locale: en)
        XCTAssertEqual(HomeTileText.fitComputeCountForTesting, computesAfterOverflow + 1)
    }

    func testShellFontLeadingCacheMatchesUncachedUsesFastPathAndBoundsCapacity() {
        ShellFont.resetLeadingCacheForTesting()
        defer { ShellFont.resetLeadingCacheForTesting() }

        // Scripts covered by Comfortaa return 0 immediately without populating the cache.
        for text in ["screenshots", "which sites do you want in your journal?", "Überprüfung nicht möglich"] {
            for size in [DynamicTypeSize.large, .accessibility5] {
                let actual = ShellFont.leading(of: text, size: 18, relativeTo: .headline, dynamicTypeSize: size)
                let expected = ShellFont.computeLeadingUncached(of: text, size: 18, relativeTo: .headline, dynamicTypeSize: size)
                XCTAssertEqual(actual, 0, text)
                XCTAssertEqual(actual, expected, text)
            }
        }
        XCTAssertEqual(ShellFont.leadingComputeCountForTesting, 0)
        XCTAssertEqual(ShellFont.leadingCacheCountForTesting, 0)

        // Non-Comfortaa scripts compute once, match uncached output, and hit the cache on repeats.
        let scripts: [(String, String)] = [
            ("mr", "तुम्हाला तुमच्या जर्नलमध्ये कोणत्या साइट हव्या आहेत?"),
            ("my", "မျက်နှာပြင်ပုံများ"),
            ("te", "మీ జర్నల్‌లో ఏ సైట్లు కావాలి?"),
        ]
        var expectedComputes = 0
        for (lang, text) in scripts {
            for (pointSize, style) in [(CGFloat(17), Font.TextStyle.headline), (CGFloat(32), Font.TextStyle.largeTitle)] {
                for size in [DynamicTypeSize.large, .xLarge, .accessibility5] {
                    let expected = ShellFont.computeLeadingUncached(
                        of: text, size: pointSize, relativeTo: style, dynamicTypeSize: size
                    )
                    let first = ShellFont.leading(
                        of: text, size: pointSize, relativeTo: style, dynamicTypeSize: size
                    )
                    expectedComputes += 1
                    XCTAssertEqual(first, expected, "\(lang) \(pointSize) \(size)")
                    XCTAssertEqual(ShellFont.leadingComputeCountForTesting, expectedComputes)

                    let second = ShellFont.leading(
                        of: text, size: pointSize, relativeTo: style, dynamicTypeSize: size
                    )
                    XCTAssertEqual(second, expected)
                    XCTAssertEqual(ShellFont.leadingComputeCountForTesting, expectedComputes)
                }
            }
        }

        // Non-finite point sizes bypass the cache cleanly.
        let countBeforeNonFinite = ShellFont.leadingCacheCountForTesting
        for badSize in [CGFloat.nan, .infinity] {
            let actual = ShellFont.leading(
                of: "မျက်နှာပြင်ပုံများ", size: badSize, relativeTo: .headline, dynamicTypeSize: .large
            )
            let expected = ShellFont.computeLeadingUncached(
                of: "မျက်နှာပြင်ပုံများ", size: badSize, relativeTo: .headline, dynamicTypeSize: .large
            )
            XCTAssertEqual(actual, expected)
        }
        XCTAssertEqual(ShellFont.leadingCacheCountForTesting, countBeforeNonFinite)

        // Capacity stays <= 256 and LRU keeps hot non-Comfortaa headings cached.
        ShellFont.resetLeadingCacheForTesting()
        let hotHeading = "मराठी मुख्य शीर्षक"
        _ = ShellFont.leading(of: hotHeading, size: 18, relativeTo: .headline, dynamicTypeSize: .large)
        for index in 0..<(ShellFont.leadingCacheCapacity - 1) {
            _ = ShellFont.leading(of: "मराठी शीर्षक \(index)", size: 18, relativeTo: .headline, dynamicTypeSize: .large)
        }
        XCTAssertEqual(ShellFont.leadingCacheCountForTesting, ShellFont.leadingCacheCapacity)

        let computesBeforeHotTouch = ShellFont.leadingComputeCountForTesting
        _ = ShellFont.leading(of: hotHeading, size: 18, relativeTo: .headline, dynamicTypeSize: .large)
        XCTAssertEqual(ShellFont.leadingComputeCountForTesting, computesBeforeHotTouch)

        for index in ShellFont.leadingCacheCapacity..<(ShellFont.leadingCacheCapacity + 16) {
            _ = ShellFont.leading(of: "मराठी शीर्षक \(index)", size: 18, relativeTo: .headline, dynamicTypeSize: .large)
        }
        XCTAssertLessThanOrEqual(ShellFont.leadingCacheCountForTesting, 256)
        XCTAssertEqual(ShellFont.leadingCacheCountForTesting, ShellFont.leadingCacheCapacity)

        let computesAfterOverflow = ShellFont.leadingComputeCountForTesting
        _ = ShellFont.leading(of: hotHeading, size: 18, relativeTo: .headline, dynamicTypeSize: .large)
        XCTAssertEqual(ShellFont.leadingComputeCountForTesting, computesAfterOverflow)
        _ = ShellFont.leading(of: "मराठी शीर्षक 0", size: 18, relativeTo: .headline, dynamicTypeSize: .large)
        XCTAssertEqual(ShellFont.leadingComputeCountForTesting, computesAfterOverflow + 1)
    }
}
