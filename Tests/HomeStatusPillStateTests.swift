// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class HomeStatusPillStateTests: XCTestCase {
    func testResolveCoversEveryConnectionStatusAndInputCombination() {
        let statuses: [ConnectionSyncStatus] = [
            .offline,
            .connecting,
            .waitingForHome,
            .reconnecting,
            .unreachable,
            .connectedIdle,
            .connectedWaiting,
            .connectedTransferring,
        ]

        for isPaired in [false, true] {
            for hasBacklog in [false, true] {
                for status in statuses {
                    XCTAssertEqual(
                        HomeStatusPillState.resolve(
                            isPaired: isPaired,
                            status: status,
                            hasBacklog: hasBacklog,
                            isStalled: false,
                            awaitingMarkConfirmation: false
                        ),
                        Self.expectedState(
                            isPaired: isPaired,
                            status: status,
                            hasBacklog: hasBacklog
                        ),
                        "isPaired=\(isPaired) hasBacklog=\(hasBacklog) status=\(status)"
                    )
                }
            }
        }
    }

    func testResolveWhenStalled() {
        let statuses: [ConnectionSyncStatus] = [
            .offline,
            .connecting,
            .waitingForHome,
            .reconnecting,
            .unreachable,
            .connectedIdle,
            .connectedWaiting,
            .connectedTransferring,
        ]

        for hasBacklog in [false, true] {
            for status in statuses {
                let state = HomeStatusPillState.resolve(
                    isPaired: true,
                    status: status,
                    hasBacklog: hasBacklog,
                    isStalled: true,
                    awaitingMarkConfirmation: false
                )
                XCTAssertEqual(state, .stalled)
                XCTAssertEqual(
                    state.label(hasBacklog: hasBacklog),
                    hasBacklog ? SourceVocabulary.stallWaitingLabel : SourceVocabulary.stallNotConnectedLabel
                )

                let unpairedState = HomeStatusPillState.resolve(
                    isPaired: false,
                    status: status,
                    hasBacklog: hasBacklog,
                    isStalled: true,
                    awaitingMarkConfirmation: false
                )
                XCTAssertEqual(unpairedState, .notPaired)
                XCTAssertEqual(unpairedState.label(hasBacklog: hasBacklog), SourceVocabulary.dayLocalityNoJournal)
            }
        }
    }

    func testConnectedAwaitingResolvesToAwaitingMarkConfirmation() {
        let connectedStatuses: [ConnectionSyncStatus] = [
            .connectedIdle,
            .connectedWaiting,
            .connectedTransferring,
        ]

        for hasBacklog in [false, true] {
            for status in connectedStatuses {
                let state = HomeStatusPillState.resolve(
                    isPaired: true,
                    status: status,
                    hasBacklog: hasBacklog,
                    isStalled: false,
                    awaitingMarkConfirmation: true
                )
                XCTAssertEqual(state, .awaitingMarkConfirmation)
                XCTAssertEqual(state.label, SourceVocabulary.confirmTheMarkAction)
            }
        }

        // Stalled has higher precedence than awaitingMarkConfirmation
        let stalledState = HomeStatusPillState.resolve(
            isPaired: true,
            status: .connectedIdle,
            hasBacklog: false,
            isStalled: true,
            awaitingMarkConfirmation: true
        )
        XCTAssertEqual(stalledState, .stalled)

        // Unpaired returns notPaired
        let unpairedState = HomeStatusPillState.resolve(
            isPaired: false,
            status: .connectedIdle,
            hasBacklog: false,
            isStalled: false,
            awaitingMarkConfirmation: true
        )
        XCTAssertEqual(unpairedState, .notPaired)
    }

    func testARefusedPairingWinsOverEveryConnectionStateWhilePaired() {
        let statuses: [ConnectionSyncStatus] = [
            .offline,
            .connecting,
            .waitingForHome,
            .reconnecting,
            .unreachable,
            .connectedIdle,
            .connectedWaiting,
            .connectedTransferring,
        ]
        for status in statuses {
            for isStalled in [false, true] {
                for isPaired in [false, true] {
                    XCTAssertEqual(
                        HomeStatusPillState.resolve(
                            isPaired: isPaired,
                            status: status,
                            hasBacklog: true,
                            isStalled: isStalled,
                            asksToPairAgain: true,
                            awaitingMarkConfirmation: true
                        ),
                        isPaired ? .refused : .notPaired,
                        "isPaired=\(isPaired) isStalled=\(isStalled) status=\(status)"
                    )
                }
            }
        }
    }

    func testRefusedPillNamesTheActionThenTheCount() {
        let state = HomeStatusPillState.refused
        XCTAssertEqual(state.composedText(backlog: .known(0)), SourceVocabulary.stallPairAgainLabel)
        XCTAssertEqual(state.accessibilityLabel(backlog: .known(3)), "\(SourceVocabulary.stallPairAgainLabel) · 3 waiting")
        XCTAssertEqual(state.accessibilityValue, SourceVocabulary.rePairLine)
    }

    func testAwaitingMarkConfirmationAccessibilityAndComposedText() {
        let state = HomeStatusPillState.awaitingMarkConfirmation

        XCTAssertEqual(state.accessibilityLabel(backlog: .known(0)), SourceVocabulary.confirmTheMarkAction)
        XCTAssertEqual(state.accessibilityLabel(backlog: .known(3)), "\(SourceVocabulary.confirmTheMarkAction) · 3 waiting")
        XCTAssertEqual(state.accessibilityValue, SourceVocabulary.awaitingMarkConfirmationLine)

        XCTAssertEqual(state.composedText(backlog: .known(0)), SourceVocabulary.confirmTheMarkAction)
        XCTAssertEqual(state.composedText(backlog: .known(3)), "\(SourceVocabulary.confirmTheMarkAction) · 3 waiting")
    }

    func testCollapsedLabelsDoNotLeakRawConnectingOrUnreachableStatusLines() {
        for status in [ConnectionSyncStatus.waitingForHome, .reconnecting, .unreachable] {
            let state = HomeStatusPillState.resolve(
                isPaired: true,
                status: status,
                hasBacklog: false,
                isStalled: false,
                awaitingMarkConfirmation: false
            )
            XCTAssertEqual(state.label, SourceVocabulary.statusConnectingLabel)
            XCTAssertNotEqual(state.label, status.statusLine)
        }
    }

    func testShouldPulseBehavior() {
        let allStates: [HomeStatusPillState] = [
            .caughtUp,
            .syncing,
            .waiting,
            .connecting,
            .offline,
            .notPaired,
            .stalled,
            .refused,
            .awaitingMarkConfirmation,
        ]

        for state in allStates {
            XCTAssertFalse(state.shouldPulse(reduceMotion: true), "state=\(state) must not pulse when reduceMotion is true")
            if case .syncing = state {
                XCTAssertTrue(state.shouldPulse(reduceMotion: false), "syncing state must pulse when reduceMotion is false")
            } else {
                XCTAssertFalse(state.shouldPulse(reduceMotion: false), "state=\(state) must not pulse when reduceMotion is false")
            }
        }
    }

    func testConnectedWaitingResolvesToWaitingAndNeverPulses() {
        let waiting = HomeStatusPillState.resolve(
            isPaired: true,
            status: .connectedWaiting,
            hasBacklog: true,
            isStalled: false,
            awaitingMarkConfirmation: false
        )
        XCTAssertEqual(waiting, .waiting)
        XCTAssertEqual(waiting.label(hasBacklog: true), SourceVocabulary.waitingLabel)
        XCTAssertFalse(waiting.shouldPulse(reduceMotion: false))

        let transferring = HomeStatusPillState.resolve(
            isPaired: true,
            status: .connectedTransferring,
            hasBacklog: true,
            isStalled: false,
            awaitingMarkConfirmation: false
        )
        XCTAssertEqual(transferring, .syncing)
        XCTAssertEqual(transferring.label(hasBacklog: true), SourceVocabulary.syncingLabel)
        XCTAssertTrue(transferring.shouldPulse(reduceMotion: false))
    }

    func testSyncingLingersKeepsSyncingStateBrieflyWhenQueueDrained() {
        let lingering = HomeStatusPillState.resolve(
            isPaired: true,
            status: .connectedIdle,
            hasBacklog: false,
            syncingLingers: true,
            isStalled: false,
            awaitingMarkConfirmation: false
        )
        XCTAssertEqual(lingering, .syncing)
    }

    @MainActor
    func testNotPairedPillUsesOnThisDeviceAndNeverDuplicatesWaitingDigit() {
        XCTAssertEqual(HomeStatusPillState.notPaired.label(hasBacklog: false), "on this device")
        XCTAssertEqual(HomeStatusPillState.notPaired.label(hasBacklog: true), "on this device")
        XCTAssertEqual(SourceVocabulary.journalMarkMismatchTitle, "not paired")

        XCTAssertEqual(HomeStatusPillLabel.notPairedText(backlog: .known(0), countIsKnown: true), "on this device")
        XCTAssertEqual(HomeStatusPillLabel.notPairedText(backlog: .known(1), countIsKnown: true), "1 memory waiting")
        XCTAssertEqual(HomeStatusPillLabel.notPairedText(backlog: .known(3), countIsKnown: true), "3 memories waiting")
        XCTAssertFalse(HomeStatusPillLabel.notPairedText(backlog: .known(3), countIsKnown: true).hasPrefix("3 3"))
        XCTAssertEqual(HomeStatusPillLabel.notPairedText(backlog: .known(3), countIsKnown: false), "on this device")
    }

    func testHomeAndStatusPaneResolvePillStateFromSharedConnectionInputs() throws {
        let root = StringLiteralGrepSupport.worktreeRoot()
        let dayHome = try String(
            contentsOf: root.appendingPathComponent("Sources/Home/DayHomeView.swift"),
            encoding: .utf8
        )
        let statusPane = try String(
            contentsOf: root.appendingPathComponent("Sources/Home/StatusPane.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(dayHome.contains("HomeStatusPillState.resolve("))
        XCTAssertTrue(statusPane.contains("HomeStatusPillState.resolve("))
        for input in ["isPaired: self.appConfig.isPaired", "status: self.connectionSyncModel.status"] {
            XCTAssertTrue(dayHome.contains(input), input)
            XCTAssertTrue(statusPane.contains(input), input)
        }
    }

    private static func expectedState(
        isPaired: Bool,
        status: ConnectionSyncStatus,
        hasBacklog: Bool
    ) -> HomeStatusPillState {
        guard isPaired else { return .notPaired }
        switch status {
        case .connectedTransferring:
            return hasBacklog ? .syncing : .caughtUp
        case .connectedIdle, .connectedWaiting:
            return hasBacklog ? .waiting : .caughtUp
        case .connecting, .waitingForHome, .reconnecting, .unreachable:
            return .connecting
        case .offline:
            return .offline
        }
    }
}
