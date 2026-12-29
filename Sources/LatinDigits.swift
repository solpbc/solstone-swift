// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

// Our Burmese is written with 0-9, but the system writes Myanmar digits for it.
// Everything here leaves every other language unchanged.

nonisolated extension String {
    /// Apply this to what a system formatter returns, never to text the owner wrote.
    var latinDigits: String {
        String(String.UnicodeScalarView(unicodeScalars.map { scalar in
            guard (0x1040...0x1049).contains(scalar.value) else { return scalar }
            return Unicode.Scalar(UInt8(scalar.value - 0x1040) + 0x30)
        }))
    }
}

nonisolated extension Locale {
    /// The same locale writing 0-9. Built from components, so the owner's own clock, unit and
    /// first-weekday settings come along; the identifier alone doesn't carry them.
    var latinDigits: Locale {
        guard self.language.languageCode == .burmese else { return self }
        var components = Locale.Components(locale: self)
        components.numberingSystem = Locale.NumberingSystem("latn")
        return Locale(components: components)
    }
}

extension View {
    /// For text SwiftUI formats itself: running timers, relative dates and bare numbers.
    func latinDigits() -> some View {
        // SwiftUI can run this off the main thread, where main-actor code traps.
        self.transformEnvironment(\.locale) { @Sendable (locale: inout Locale) in
            locale = locale.latinDigits
        }
    }
}
