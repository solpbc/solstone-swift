// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// The timestamp for connection history and log events in the diagnostics report: milliseconds and a
/// numeric offset, so a line can be matched against another machine's log without guessing what a
/// zone abbreviation meant. Journal event rows keep whole seconds, which is all their store saves.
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
