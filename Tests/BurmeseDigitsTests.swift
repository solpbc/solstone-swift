// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest
@testable import solstone_swift

/// Our Burmese text is written with 0-9, and the system formatters default to Myanmar digits.
final class BurmeseDigitsTests: XCTestCase {
    private let burmese = Locale(identifier: "my_MM")
    private let utc = TimeZone(identifier: "UTC")!

    func testCountsAndTimesUseTheDigitsOfTheTextAroundThem() {
        XCTAssertEqual(SourceIntakeFormat.grouped(1_234_567, locale: self.burmese), "1,234,567")

        let date = ISO8601DateFormatter().date(from: "2026-12-28T14:05:00Z")!
        let time = OnThisPhoneItemDetailPresentation.shortTimeLabel(for: date, locale: self.burmese, timeZone: self.utc)
        let full = OnThisPhoneItemDetailPresentation.fullDateTimeLabel(for: date, locale: self.burmese, timeZone: self.utc)
        XCTAssertTrue(time.contains("14:05"), time)
        XCTAssertTrue(full.contains("2026") && full.contains("28") && full.contains("14:05"), full)
        for text in [time, full] {
            XCTAssertFalse(text.unicodeScalars.contains { (0x1040...0x1049).contains($0.value) }, text)
        }
    }

    func testOnlyBurmeseChangesTheLocaleTextIsFormattedWith() {
        XCTAssertEqual(AppStrings.formatLocale(for: "my").numberingSystem.identifier, "latn")
        for language in Bundle.main.localizations where language != "my" {
            XCTAssertEqual(AppStrings.formatLocale(for: language), Locale(identifier: language))
        }
    }

    func testLatinDigitsKeepsTheOwnersOtherSettings() {
        let owner = Locale(identifier: "my_MM@hours=h12;measure=ussystem;fw=wed")
        let latin = owner.latinDigits
        XCTAssertEqual(latin.numberingSystem.identifier, "latn")
        XCTAssertEqual(latin.language.languageCode, .burmese)
        XCTAssertEqual(latin.region, owner.region)
        XCTAssertEqual(latin.hourCycle, owner.hourCycle)
        XCTAssertEqual(latin.measurementSystem, owner.measurementSystem)
        XCTAssertEqual(latin.firstDayOfWeek, owner.firstDayOfWeek)

        for identifier in ["en_US", "ar_EG", "hi_IN", "mr_IN@numbers=deva"] {
            let other = Locale(identifier: identifier)
            XCTAssertEqual(other.latinDigits, other)
        }
    }

    func testOnlyMyanmarDigitsChangeInText() {
        XCTAssertEqual("၀၁၂၃၄၅၆၇၈၉".latinDigits, "0123456789")
        XCTAssertEqual("လွန်ခဲ့သည့် ၅ မိနစ်".latinDigits, "လွန်ခဲ့သည့် 5 မိနစ်")
        for text in ["1.5 GB", "२८ दिसंबर", "๒๘ ธ.ค.", "12月28日", ""] {
            XCTAssertEqual(text.latinDigits, text)
        }
    }
}
