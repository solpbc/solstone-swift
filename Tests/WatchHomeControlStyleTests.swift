// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#if canImport(solstone_swift)
@testable import solstone_swift
#endif
import XCTest

nonisolated final class WatchHomeControlStyleTests: XCTestCase {
    func testTheControlSaysWhatItWillDo() {
        XCTAssertEqual(watchHomeControlStyle(.stop).label, "stop")
        XCTAssertEqual(watchHomeControlStyle(.start).label, "start")
        XCTAssertNotEqual(watchHomeControlStyle(.starting).label, watchHomeControlStyle(.stop).label)
        XCTAssertNotEqual(watchHomeControlStyle(.starting).label, watchHomeControlStyle(.start).label)
    }

    func testOnlyStartIsTheProminentControl() {
        XCTAssertNotNil(watchHomeControlStyle(.start).tintHex)
        XCTAssertNil(watchHomeControlStyle(.starting).tintHex)
        XCTAssertNil(watchHomeControlStyle(.stop).tintHex)
    }

    func testAStartThatHasNotReachedTheMicrophoneSaysStartingAndATapCancelsIt() {
        XCTAssertEqual(watchHomeControlState(status: .enrolling, isSessionRunning: false), .starting)
        XCTAssertEqual(watchHomeControlState(status: .active, isSessionRunning: true), .stop)
        XCTAssertEqual(watchHomeControlState(status: .off, isSessionRunning: false), .start)
        let attention = WatchCaptureRuntimeStatus.needsAttention(.unavailable(reason: "x"))
        XCTAssertEqual(watchHomeControlState(status: attention, isSessionRunning: true), .stop)
        XCTAssertEqual(watchHomeControlState(status: attention, isSessionRunning: false), .start)
        XCTAssertTrue(WatchHomeControlState.starting.tapStops)
        XCTAssertTrue(WatchHomeControlState.stop.tapStops)
        XCTAssertFalse(WatchHomeControlState.start.tapStops)
    }
}
