// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import UIKit
import XCTest

/// True when the test runner itself is executing on an iPad device/simulator.
///
/// Check this before `XCUIApplication().launch()` in iPad-only tests so the
/// iPhone lane skips without spending several seconds booting the app first.
/// Keep `UITestsIsPadShapedWindow(_:)` after launch so split-width iPad windows
/// remain guarded accurately.
@MainActor
func UITestsIsPadDevice() -> Bool {
    UIDevice.current.userInterfaceIdiom == .pad
}

/// True when the app is running in an iPad-shaped window.
///
/// `make ci` and `make ci-ipad` run the identical test set -- there is no test plan and no
/// `-only-testing` -- so every test written against the phone shell also runs on an iPad
/// simulator. Several of them assert behaviour that is correctly different there, and this is
/// how they are scoped rather than deleted. They stay live on the iPhone lane, which is the lane
/// whose behaviour they describe.
///
/// Measured on the window rather than on `UIDevice.current.userInterfaceIdiom` so it is usable
/// from a nonisolated context. Matches `DeckMetrics.columnIdeal + DeckMetrics.splitDetailMinimum`
/// (800 pt) so narrow portrait tablets like iPad mini (744–756 pt) evaluate as the collapsed phone
/// stack while iPad A16 portrait (820 pt), iPad Pro (1032 pt), and landscape tablets keep split.
///
/// One definition, one threshold. A second copy would drift.
func UITestsIsPadShapedWindow(_ app: XCUIApplication) -> Bool {
    let frame = app.windows.firstMatch.frame
    return frame.width >= 800 && min(frame.width, frame.height) >= 600
}
