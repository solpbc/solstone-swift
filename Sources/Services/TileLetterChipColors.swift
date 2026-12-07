// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit

/// The letter chip's colors: the package's own when they reach 4.5:1, else neutral.
///
/// These come from the tile's manifest. They are the tile's data, not this app's
/// palette, so they live with the pin model rather than in the views.
nonisolated enum TileLetterChipColors: Equatable {
    case package(ground: UIColor, ink: UIColor)
    case neutral

    static let minimumContrast = 4.5

    static func resolve(background: String?, ink: String?) -> TileLetterChipColors {
        guard let ground = background.flatMap(Self.rgb), let text = ink.flatMap(Self.rgb),
              Self.contrast(ground, text) >= Self.minimumContrast
        else { return .neutral }
        return .package(
            ground: UIColor(red: ground.0, green: ground.1, blue: ground.2, alpha: 1),
            ink: UIColor(red: text.0, green: text.1, blue: text.2, alpha: 1)
        )
    }

    /// `#RGB` or `#RRGGBB`, nothing else.
    static func rgb(_ hex: String) -> (Double, Double, Double)? {
        guard hex.hasPrefix("#") else { return nil }
        var digits = String(hex.dropFirst())
        guard digits.count == 3 || digits.count == 6, digits.allSatisfy(\.isHexDigit) else { return nil }
        if digits.count == 3 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard let value = UInt32(digits, radix: 16) else { return nil }
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    /// WCAG 2 contrast ratio.
    static func contrast(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
        func channel(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func luminance(_ c: (Double, Double, Double)) -> Double {
            0.2126 * channel(c.0) + 0.7152 * channel(c.1) + 0.0722 * channel(c.2)
        }
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    static func == (lhs: TileLetterChipColors, rhs: TileLetterChipColors) -> Bool {
        switch (lhs, rhs) {
        case (.neutral, .neutral): true
        case (.package(let a, let b), .package(let c, let d)): a == c && b == d
        default: false
        }
    }
}
