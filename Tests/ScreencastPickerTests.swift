// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import ReplayKit
import UIKit
import XCTest

nonisolated final class ScreencastPickerTests: XCTestCase {
    func testPreferredExtensionTargetsBroadcastUploadExtension() {
        XCTAssertEqual(ScreencastPickerView.preferredExtension, "app.solstone.swift.broadcast")
    }

    @MainActor
    func testShortcutsConfigureAndTapSeparatePickersOnce() {
        var pickers: [RPSystemBroadcastPickerView] = []
        var calls: [String] = []
        for _ in 0..<2 {
            let sent = ScreencastPickerView.open(makePicker: {
                let picker = RPSystemBroadcastPickerView(frame: .zero)
                pickers.append(picker)
                picker.subviews.forEach { $0.removeFromSuperview() }
                let button = UIButton()
                button.addAction(UIAction { [weak picker] _ in
                    XCTAssertEqual(picker?.preferredExtension, ScreencastPickerView.preferredExtension)
                    calls.append("tap")
                }, for: .touchUpInside)
                picker.addSubview(button)
                return picker
            }, onWillOpen: { calls.append("opening") })
            XCTAssertTrue(sent)
        }
        XCTAssertEqual(calls, ["opening", "tap", "opening", "tap"])
        XCTAssertEqual(pickers.count, 2)
        XCTAssertFalse(pickers.first === pickers.last)
    }

    @MainActor
    func testMissingButtonDoesNotBeginAnAttempt() {
        let sent = ScreencastPickerView.open(makePicker: {
            let picker = RPSystemBroadcastPickerView(frame: .zero)
            picker.subviews.forEach { $0.removeFromSuperview() }
            return picker
        }, onWillOpen: { XCTFail("no button to send the tap to") })
        XCTAssertFalse(sent)
    }
}
