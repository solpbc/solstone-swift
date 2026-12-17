// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// The one timestamp the diagnostics report writes: milliseconds and a numeric offset, so a line
/// can be matched against another machine's log without guessing what a zone abbreviation meant.
nonisolated enum DiagnosticTimestamp {
    static func makeFormatter() -> DateFormatter {
        // Pinned like the segment writers: the phone's own clock preferences (a forced 12-hour
        // clock, a non-Gregorian calendar) otherwise rewrite this fixed format.
        let formatter = DateFormatter()
        SegmentWireTimeFormatter.configure(formatter)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS xxx"
        return formatter
    }
}
