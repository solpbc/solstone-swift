// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class ConnectionSyncStatusTests: XCTestCase {
    func testStatusLinesAreFunctionalDefaults() {
        XCTAssertEqual(ConnectionSyncStatus.offline.statusLine, "offline")
        XCTAssertEqual(ConnectionSyncStatus.connecting.statusLine, "connecting…")
        XCTAssertEqual(ConnectionSyncStatus.waitingForHome.statusLine, "waiting for your journal…")
        XCTAssertEqual(ConnectionSyncStatus.reconnecting.statusLine, "reconnecting…")
        XCTAssertEqual(ConnectionSyncStatus.unreachable.statusLine, "can't reach your journal")
        XCTAssertEqual(ConnectionSyncStatus.connectedIdle.statusLine, "connected")
        XCTAssertEqual(ConnectionSyncStatus.connectedWaiting.statusLine, "connected · waiting to sync")
        XCTAssertEqual(ConnectionSyncStatus.connectedTransferring.statusLine, "connected · syncing")
    }

    func testOfflineDerivesFromDisconnectedOrUnsatisfiedNetworkWithoutATunnel() {
        XCTAssertEqual(Self.derive(tunnelState: .disconnected), .offline)
        XCTAssertEqual(Self.derive(tunnelState: .connecting, isNetworkSatisfied: false), .offline)
        XCTAssertEqual(Self.derive(tunnelState: .error(.muxTeardown), isNetworkSatisfied: false), .offline)
    }

    func testAPathReadingAloneDoesNotWithdrawAConnectedTunnel() {
        XCTAssertEqual(
            Self.derive(tunnelState: .connected(localPort: 42, via: .lan), isNetworkSatisfied: false),
            .connectedIdle
        )
    }

    func testNilNetworkDoesNotForceOffline() {
        XCTAssertEqual(
            Self.derive(tunnelState: .connected(localPort: 42, via: .lan), isNetworkSatisfied: nil),
            .connectedIdle
        )
    }

    func testConnectingAndWaitingForHomeDeriveDirectly() {
        XCTAssertEqual(Self.derive(tunnelState: .connecting), .connecting)
        XCTAssertEqual(Self.derive(tunnelState: .waitingForHome), .waitingForHome)
    }

    func testRetryableErrorWithCountdownIsReconnecting() {
        XCTAssertEqual(
            Self.derive(tunnelState: .error(.muxTeardown), reconnectCountdown: 3),
            .reconnecting
        )
    }

    func testErrorsWithoutActiveCountdownAreUnreachable() {
        XCTAssertEqual(Self.derive(tunnelState: .error(.muxTeardown)), .unreachable)
        XCTAssertEqual(Self.derive(tunnelState: .error(.revoked)), .unreachable)
    }

    func testConnectedIdleWinsWhenBacklogIsZeroEvenWithWarmBytes() {
        XCTAssertEqual(
            Self.derive(
                tunnelState: .connected(localPort: 42, via: .lan),
                confirmedTransferCount: 2,
                recentBytesPerSecond: 128,
                backlogPending: 0,
                backlogFailed: 0
            ),
            .connectedIdle
        )
    }

    func testConnectedTransferringDerivesFromRecentBytesWithBacklog() {
        XCTAssertEqual(
            Self.derive(
                tunnelState: .connected(localPort: 42, via: .lan),
                recentBytesPerSecond: 128,
                backlogPending: 1
            ),
            .connectedTransferring
        )
    }

    func testConnectedTransferringDerivesFromConfirmedTaskWithZeroBytes() {
        XCTAssertEqual(
            Self.derive(
                tunnelState: .connected(localPort: 42, via: .lan),
                confirmedTransferCount: 1,
                recentBytesPerSecond: 0,
                backlogPending: 1
            ),
            .connectedTransferring
        )
    }

    func testConnectedWaitingWhenBacklogExistsWithoutConfirmedTransferOrBytes() {
        XCTAssertEqual(
            Self.derive(
                tunnelState: .connected(localPort: 42, via: .lan),
                confirmedTransferCount: 0,
                recentBytesPerSecond: 0,
                backlogPending: 1
            ),
            .connectedWaiting
        )
    }

    @MainActor
    func testMirrorAndFoldersAggregationCanDriveTransferring() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let mirror = TransferStatusMirror()
        var window = TransferByteWindow()
        window.noteDelivered(bytes: 5_760, at: now)
        mirror.apply(snapshot: TransferStatusSnapshot(
            counters: TransferCounters(queuedCount: 2, attentionCount: 0, inFlightCount: 2, deliveredCount: 1, droppedCount: 0),
            paused: false,
            policyPaused: false,
            backoffPendingCount: 0,
            soonestNextAttemptAt: nil,
            endpointHeld: false,
            lastEventSummary: "uploading",
            lastUpdatedAt: now,
            sources: [:],
            aggregateBytesPerSecond: window.bytesPerSecond(now: now),
            aggregateByteWindow: window
        ))

        let activeCount = activeTransferCount(mirror: mirror, foldersInFlight: 3)
        XCTAssertEqual(activeCount, 5)
        XCTAssertEqual(
            Self.derive(
                tunnelState: .connected(localPort: 42, via: .lan),
                confirmedTransferCount: activeCount,
                recentBytesPerSecond: 0,
                backlogPending: 1
            ),
            .connectedTransferring
        )

        let recentBytes = aggregateTransferBytesPerSecond(mirror: mirror, now: now)
        XCTAssertEqual(recentBytes, 384, accuracy: 0.001)
        XCTAssertEqual(
            Self.derive(
                tunnelState: .connected(localPort: 42, via: .lan),
                confirmedTransferCount: 0,
                recentBytesPerSecond: recentBytes,
                backlogPending: 1
            ),
            .connectedTransferring
        )
        XCTAssertEqual(
            aggregateTransferBytesPerSecond(mirror: mirror, now: now.addingTimeInterval(TransferByteWindow.windowSeconds)),
            0
        )
    }

    func testBacklogFailedDoesNotCountAsWaitingOrSyncingWork() {
        XCTAssertEqual(
            Self.derive(
                tunnelState: .connected(localPort: 42, via: .lan),
                confirmedTransferCount: 0,
                recentBytesPerSecond: 0,
                backlogPending: 0,
                backlogFailed: 1
            ),
            .connectedIdle
        )
    }

    private static func derive(
        tunnelState: TunnelState,
        reconnectCountdown: Int? = nil,
        isNetworkSatisfied: Bool? = true,
        confirmedTransferCount: Int = 0,
        recentBytesPerSecond: Double = 0,
        backlogPending: Int = 0,
        backlogFailed: Int = 0
    ) -> ConnectionSyncStatus {
        ConnectionSyncStatus.derive(
            ConnectionSyncInputs(
                tunnelState: tunnelState,
                reconnectCountdown: reconnectCountdown,
                isNetworkSatisfied: isNetworkSatisfied,
                confirmedTransferCount: confirmedTransferCount,
                recentBytesPerSecond: recentBytesPerSecond,
                backlogPending: backlogPending,
                backlogFailed: backlogFailed
            )
        )
    }
}
