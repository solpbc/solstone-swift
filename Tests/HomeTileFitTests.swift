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
            for text in ["तुम्हाला तुमच्या जर्नलमध्ये कोणत्या साइट हव्या आहेत?", "support@solstone.app पर ईमेल करें"] {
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
}
