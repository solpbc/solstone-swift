// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import SwiftUI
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

    /// Beside the journal, a 320-point Home leaves the pill 142 points of its bar, and 86 in a small
    /// window whose own buttons are in the bar. What doesn't fit goes under the greeting.
    func testTheBarHoldsAStatusOnlyWhenItCanShowAllOfIt() {
        func fits(_ words: String, _ language: String, count: String? = nil, in room: CGFloat, size: DynamicTypeSize = .large) -> Bool {
            HomeStatusPillLabel.fits(words, count: count, in: room, dynamicTypeSize: size, locale: Locale(identifier: language))
        }
        XCTAssertTrue(fits("connected", "en", in: 142))
        XCTAssertTrue(fits("there's a gap in your journal", "en", in: 142))
        XCTAssertFalse(fits("there's a gap in your journal", "en", in: 86))
        XCTAssertFalse(fits("il y a un intervalle manquant dans ton journal", "fr", in: 142))
        // One word too wide for a line would be cut, not wrapped.
        XCTAssertFalse(fits("sincronizzazione in corso", "it", count: "128", in: 142))
        // Without spaces a line still ends between words.
        XCTAssertTrue(fits("你的 journal 有一段内容缺失", "zh-Hans", in: 142))
        XCTAssertTrue(fits("waiting", "en", count: "128", in: 142))
        XCTAssertFalse(fits("waiting", "en", count: "128", in: 86))
        XCTAssertFalse(fits("there's a gap in your journal", "en", in: 142, size: .xxxLarge))
        // A bar cuts off two lines of larger text, and two lines of a tall script at any size.
        XCTAssertFalse(fits("there's a gap in your journal", "en", in: 170, size: .xLarge))
        XCTAssertTrue(fits("there's a gap in your journal", "en", in: 400, size: .xxxLarge))
        XCTAssertFalse(fits("आपके जर्नल में कुछ डेटा नहीं पहुँचा", "hi", in: 142))
        XCTAssertFalse(fits("ဂျာနယ်တွင် လစ်နေသည့် အချိန်ပိုင်း ရှိသည်", "my", in: 142))
        XCTAssertTrue(fits("ဂျာနယ်တွင် လစ်နေသည့် အချိန်ပိုင်း ရှိသည်", "my", in: 312))
        // A line ends after the dot, never inside either part.
        XCTAssertTrue(fits("pair again · 128 waiting", "en", in: 142))
        XCTAssertFalse(fits("associer de nouveau · 128 en attente", "fr", in: 142))
        XCTAssertEqual(HomeStatusPillLabel.parts(of: "pair again · 3 waiting"), ["pair again ·", "3 waiting"])
        XCTAssertEqual(HomeStatusPillLabel.parts(of: "pair again"), ["pair again"])
    }

    /// Its place holds from one everyday status to the next.
    func testTheEverydayStatusesShareOnePlace() {
        func fitting(_ room: CGFloat) -> Int {
            HomeStatusPillLabel.everyday.filter {
                $0.fits(in: room, dynamicTypeSize: .large, bold: false, locale: Locale(identifier: "en"))
            }.count
        }
        XCTAssertEqual(fitting(142), HomeStatusPillLabel.everyday.count)
        XCTAssertLessThan(fitting(86), HomeStatusPillLabel.everyday.count)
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
