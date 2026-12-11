// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreGraphics
import Foundation

nonisolated struct WatchHomeControlStyle: Equatable, Sendable {
    static let minHeight: CGFloat = 44
    var label: String
    var labelHex: String
    /// Set for the prominent glass control (start, tinted orange); nil for plain glass (stop).
    var tintHex: String?
}

nonisolated enum WatchHomeControlState: Equatable, Sendable {
    case start
    /// A start is accepted and the microphone is not on yet; a tap cancels it.
    case starting
    case stop

    /// A tap on starting cancels the start the same way stop does.
    var tapStops: Bool { self != .start }
}

/// What the one control offers for the current status. `enrolling` lasts from the accepted tap
/// until the session is running or the start has ended.
nonisolated func watchHomeControlState(
    status: WatchCaptureRuntimeStatus,
    isSessionRunning: Bool
) -> WatchHomeControlState {
    switch status {
    case .enrolling:
        .starting
    case .active:
        .stop
    case .needsAttention:
        isSessionRunning ? .stop : .start
    case .off:
        .start
    }
}

/// The single pinned control, drawn by the system's glass button styles. It only shows on the
/// active face; the wrist-down face shows the sun arc alone.
nonisolated func watchHomeControlStyle(_ state: WatchHomeControlState) -> WatchHomeControlStyle {
    switch state {
    case .start:
        WatchHomeControlStyle(label: AppStrings.ios_app_start(), labelHex: SunArc.inkHex, tintHex: SunArc.orangeHex)
    case .starting:
        WatchHomeControlStyle(label: AppStrings.ios_app_watchcontrolstarting(), labelHex: WatchHomePalette.calm, tintHex: nil)
    case .stop:
        WatchHomeControlStyle(label: AppStrings.ios_app_stop(), labelHex: WatchHomePalette.cream, tintHex: nil)
    }
}
