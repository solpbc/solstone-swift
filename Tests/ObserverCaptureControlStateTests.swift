// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

@MainActor
final class ObserverCaptureControlStateTests: XCTestCase {
    func testIdleUnpairedGrantedPermissionIsEnabled() {
        let value = ObserverCaptureControlState.value(
            storedSnapshot: self.snapshot(pairing: self.unpairedPairing, session: .notLive, permission: .granted),
            isFresh: true
        )

        XCTAssertEqual(value, ObserverCaptureControlValue(isOn: false, status: nil))
    }

    func testLivePairedAndUnpairedAreOnRegardlessOfPermissionField() {
        let paired = ObserverCaptureControlState.value(
            storedSnapshot: self.snapshot(
                pairing: self.pairedPairing,
                session: .live(mode: .meeting, startedAt: self.now),
                permission: .denied
            ),
            isFresh: true
        )
        let unpaired = ObserverCaptureControlState.value(
            storedSnapshot: self.snapshot(
                pairing: self.unpairedPairing,
                session: .live(mode: .meeting, startedAt: self.now),
                permission: .granted
            ),
            isFresh: true
        )

        XCTAssertEqual(paired, ObserverCaptureControlValue(isOn: true, status: nil))
        XCTAssertEqual(unpaired, ObserverCaptureControlValue(isOn: true, status: nil))
    }

    func testFreshIdleDistinguishesUndeterminedAndDeniedPermission() {
        let undetermined = self.snapshot(pairing: self.pairedPairing, session: .notLive, permission: .undetermined)
        let denied = self.snapshot(pairing: self.unpairedPairing, session: .notLive, permission: .denied)
        let unknownPermission = self.snapshot(pairing: self.pairedPairing, session: .notLive, permission: nil)

        XCTAssertEqual(
            ObserverCaptureControlState.value(storedSnapshot: undetermined, isFresh: true),
            ObserverCaptureControlValue(isOn: false, status: .permissionUndetermined)
        )
        XCTAssertEqual(
            ObserverCaptureControlState.value(storedSnapshot: denied, isFresh: true),
            ObserverCaptureControlValue(isOn: false, status: .permissionDenied)
        )
        XCTAssertEqual(
            ObserverCaptureControlState.value(storedSnapshot: unknownPermission, isFresh: true),
            ObserverCaptureControlValue(isOn: false, status: nil)
        )
    }

    func testFreshIdlePairedGrantedPermissionIsOffWithoutStatus() {
        let value = ObserverCaptureControlState.value(
            storedSnapshot: self.snapshot(pairing: self.pairedPairing, session: .notLive, permission: .granted),
            isFresh: true
        )

        XCTAssertEqual(value, ObserverCaptureControlValue(isOn: false, status: nil))
    }

    func testMissingOrStaleSnapshotIsOffAndEnabled() {
        XCTAssertEqual(
            ObserverCaptureControlState.value(storedSnapshot: nil, isFresh: false),
            ObserverCaptureControlValue(isOn: false, status: nil)
        )

        let staleLive = self.snapshot(
            pairing: self.pairedPairing,
            session: .live(mode: .meeting, startedAt: self.now),
            permission: .granted
        )
        XCTAssertEqual(
            ObserverCaptureControlState.value(storedSnapshot: staleLive, isFresh: false),
            ObserverCaptureControlValue(isOn: false, status: nil)
        )

        let staleDenied = self.snapshot(
            pairing: self.pairedPairing,
            session: .notLive,
            permission: .denied
        )
        XCTAssertEqual(
            ObserverCaptureControlState.value(storedSnapshot: staleDenied, isFresh: false),
            ObserverCaptureControlValue(isOn: false, status: nil)
        )
    }

    func testControlWidgetNeverAppliesDisabledModifier() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let widgetURL = root.appendingPathComponent("SolstoneLiveActivityWidget/ObserverCaptureControlWidget.swift")
        let source = try String(contentsOf: widgetURL, encoding: .utf8)

        XCTAssertFalse(
            source.contains(".disabled("),
            "ObserverCaptureControlWidget must stay activatable when idle, unpaired, or stale"
        )
    }
}

private extension ObserverCaptureControlStateTests {
    var now: Date {
        Date(timeIntervalSince1970: 1_776_144_000)
    }

    var pairedPairing: AppGroupMirror.PairingSnapshot {
        AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true)
    }

    var unpairedPairing: AppGroupMirror.PairingSnapshot {
        AppGroupMirror.PairingSnapshot(journalName: nil, isPaired: false)
    }

    func snapshot(
        pairing: AppGroupMirror.PairingSnapshot,
        session: AppGroupMirror.SessionState,
        permission: AppGroupMirror.MicrophonePermissionSnapshot?
    ) -> AppGroupMirror.Snapshot {
        AppGroupMirror.Snapshot(
            schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion,
            writtenAt: self.now,
            pairing: pairing,
            microphonePermission: permission,
            session: session,
            sourceStates: [:],
            backlogCount: 0
        )
    }
}
