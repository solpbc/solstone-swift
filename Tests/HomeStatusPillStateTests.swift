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
        func fits(_ words: String, count: String? = nil, in room: CGFloat, size: DynamicTypeSize = .large) -> Bool {
            HomeStatusPillLabel.fits(words, count: count, in: room, dynamicTypeSize: size)
        }
        XCTAssertTrue(fits("connected", in: 142))
        XCTAssertTrue(fits("waiting", count: "128", in: 142))
        XCTAssertFalse(fits("waiting", count: "128", in: 86))
        XCTAssertFalse(fits("sincronizzazione in corso", count: "128", in: 142))
        // A second line would be cut, so what needs one doesn't stay, on a phone either.
        XCTAssertFalse(fits("there's a gap in your journal", in: 142))
        XCTAssertFalse(fits("pair again · 128 waiting", in: 142))
        XCTAssertTrue(fits("there's a gap in your journal", in: 274))
        XCTAssertFalse(fits("there's a gap in your journal", in: 274, size: .xxxLarge))
        XCTAssertFalse(fits("il y a un intervalle manquant dans ton journal", in: 274))
        XCTAssertEqual(HomeStatusPillLabel.parts(of: "pair again · 3 waiting"), ["pair again ·", "3 waiting"])
        XCTAssertEqual(HomeStatusPillLabel.parts(of: "pair again"), ["pair again"])
    }

    /// On the shut iPhone Duo the greeting shares a row of 378 points with the status, and the system cuts
    /// the greeting when the status takes too much. Measured there: 121 points are too few for
    /// "good evening", 173 are enough.
    @MainActor
    func testAStatusBesideTheGreetingLeavesItWhole() {
        let room = HomeStatusPillLabel.room(besideGreetingIn: 378, dynamicTypeSize: .large)
        func fits(_ words: String, count: String? = nil) -> Bool {
            HomeStatusPillLabel.fits(words, count: count, in: room, dynamicTypeSize: .large)
        }
        XCTAssertTrue(fits("connected"))
        XCTAssertTrue(fits("syncing", count: "888"))
        XCTAssertTrue(fits("pair again · 1 waiting"))
        XCTAssertFalse(fits("confirm the mark · 1 waiting"))
        XCTAssertFalse(fits("there's a gap in your journal"))
        // Larger text needs more for both.
        XCTAssertLessThan(HomeStatusPillLabel.room(besideGreetingIn: 378, dynamicTypeSize: .xxLarge), room)
        // Non-Indonesian locales measure only the three standard greetings; Indonesian adds sore.
        XCTAssertEqual(
            HomeStatusPillLabel.greetingBandsForLayout(language: "en-US"),
            [.morning, .afternoon, .evening]
        )
        XCTAssertEqual(
            HomeStatusPillLabel.greetingBandsForLayout(language: "de"),
            [.morning, .afternoon, .evening]
        )
        XCTAssertEqual(
            HomeStatusPillLabel.greetingBandsForLayout(language: "id"),
            [.morning, .afternoon, .evening, .lateAfternoon]
        )
        XCTAssertEqual(HomeStatusPillLabel.greetingsForLayout(language: "en-US").count, 3)
        XCTAssertEqual(HomeStatusPillLabel.greetingsForLayout(language: "id").count, 4)
    }

    /// Its place holds from one everyday status to the next.
    func testTheEverydayStatusesShareOnePlace() {
        let all = HomeStatusPillLabel.everyday().count
        func fitting(_ room: CGFloat, count: Int = 0) -> Int {
            HomeStatusPillLabel.everyday(count: count).filter {
                $0.fits(in: room, dynamicTypeSize: .large, bold: false)
            }.count
        }
        XCTAssertEqual(fitting(142), all)
        XCTAssertEqual(fitting(142, count: 3), all)
        XCTAssertLessThan(fitting(86), all)
        // More digits count for all of them, not only for the one that shows.
        XCTAssertLessThan(fitting(142, count: 12_345), all)
    }

    /// Under the greeting a status stands straight on the sky. Each part is drawn and measured there by
    /// itself: the dot against 3:1, the count and every word against 4.5:1.
    @MainActor
    func testUnderTheGreetingEveryPartOfAStatusStandsOutFromTheSky() throws {
        let light = SunArcGrounds.light, dark = SunArcGrounds.dark
        // The last of each is the strongest glow of a sun just under the horizon.
        let skies: [(ColorScheme, [String])] = [
            (.light, [light.day, light.night, light.deep, "#FFCC33"]),
            (.dark, [dark.day, dark.night, dark.deep, "#A1682F"])
        ]
        let states: [HomeStatusPillState] = [
            .caughtUp, .importsReadyToReview(2), .importsNeedAttention, .syncing, .waiting,
            .connecting, .offline, .notPaired, .stalled, .refused, .awaitingMarkConfirmation
        ]
        for (scheme, grounds) in skies {
            for ground in grounds {
                for state in states {
                    for count in [0, 37] {
                        let label = HomeStatusPillLabel(state: state, backlog: .known(count), isOnSky: true)
                        let parts = try Self.contrastOfParts(label, on: ground, scheme)
                        XCTAssertGreaterThan(parts.count, 1, "\(state)")
                        XCTAssertGreaterThanOrEqual(try XCTUnwrap(parts.first), 3, "dot, \(state) on \(ground)")
                        for part in parts.dropFirst() {
                            XCTAssertGreaterThanOrEqual(part, 4.5, "words, \(state), \(count) on \(ground)")
                        }
                    }
                }
                let held = HomeStatusPillLabel(state: .caughtUp, backlog: .known(0), isHeld: true, isOnSky: true)
                let dot = try XCTUnwrap(Self.contrastOfParts(held, on: ground, scheme).first)
                XCTAssertGreaterThanOrEqual(dot, 3, "hollow dot on \(ground)")
                XCTAssertTrue(try Self.showsGroundInsideDot(held, on: ground, scheme), "hollow dot on \(ground)")
                let green = HomeStatusPillLabel(state: .caughtUp, backlog: .known(0), isOnSky: true)
                XCTAssertFalse(try Self.showsGroundInsideDot(green, on: ground, scheme), "green dot on \(ground)")
            }
        }
        // As the pill in the bar draws it, the same measurement finds the gray word and the orange dot.
        let inTheBar = try Self.contrastOfParts(
            HomeStatusPillLabel(state: .syncing, backlog: .known(37)), on: light.night, .light
        )
        XCTAssertLessThan(try XCTUnwrap(inTheBar.first), 1.5)
        XCTAssertLessThan(try XCTUnwrap(inTheBar.last), 3)
    }

    private static let scale: CGFloat = 3
    private static let padding: CGFloat = 4

    /// A status drawn on a ground, with the color at each place in it.
    @MainActor
    private static func draw(
        _ label: HomeStatusPillLabel, on hex: String, _ scheme: ColorScheme
    ) throws -> (ground: [Double], width: Int, height: Int, color: (Int, Int) -> [Double]) {
        let value = try XCTUnwrap(Int(hex.dropFirst(), radix: 16))
        let ground = [value >> 16 & 255, value >> 8 & 255, value & 255].map { Double($0) / 255 }
        let renderer = ImageRenderer(
            content: label.fixedSize().padding(Self.padding)
                .background(Color(.sRGB, red: ground[0], green: ground[1], blue: ground[2]))
                .environment(\.colorScheme, scheme)
        )
        renderer.scale = Self.scale
        let image = try XCTUnwrap(renderer.cgImage)
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let drawn = bytes
        return (ground, width, height, { x, y in
            let i = (y * width + x) * 4
            return drawn[i..<(i + 3)].map { Double($0) / 255 }
        })
    }

    /// Whether the middle of the dot is the ground itself, give or take a rounding.
    @MainActor
    private static func showsGroundInsideDot(_ label: HomeStatusPillLabel, on hex: String, _ scheme: ColorScheme) throws -> Bool {
        let drawn = try Self.draw(label, on: hex, scheme)
        let middle = drawn.color(Int((Self.padding + HomeStatusDot.baseSize / 2) * Self.scale), drawn.height / 2)
        return zip(middle, drawn.ground).allSatisfy { abs($0 - $1) < 0.02 }
    }

    /// The strongest contrast with the ground in each part, from the left. A gap of 2.5 points ends a part.
    @MainActor
    private static func contrastOfParts(_ label: HomeStatusPillLabel, on hex: String, _ scheme: ColorScheme) throws -> [Double] {
        func luminance(_ color: [Double]) -> Double {
            let linear = color.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let drawn = try Self.draw(label, on: hex, scheme)
        let behind = luminance(drawn.ground)
        var parts: [Double] = [], current = 1.0, blank = 0
        for x in 0..<drawn.width {
            var strongest = 1.0
            for y in 0..<drawn.height {
                let here = luminance(drawn.color(x, y))
                strongest = max(strongest, (max(here, behind) + 0.05) / (min(here, behind) + 0.05))
            }
            // Below this it is the ground itself, give or take a rounding.
            if strongest > 1.005 { current = max(current, strongest); blank = 0 } else { blank += 1 }
            if current > 1, Double(blank) > 2.5 * Self.scale { parts.append(current); current = 1 }
        }
        if current > 1 { parts.append(current) }
        return parts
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
        for status in [ConnectionSyncStatus.reconnecting, .unreachable] {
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

        XCTAssertEqual(HomeStatusPillLabel.notPairedText(backlog: .known(0)), "on this device")
        XCTAssertEqual(HomeStatusPillLabel.notPairedText(backlog: .known(1)), "1 memory waiting")
        XCTAssertEqual(HomeStatusPillLabel.notPairedText(backlog: .known(3)), "3 memories waiting")
        XCTAssertFalse(HomeStatusPillLabel.notPairedText(backlog: .known(3)).hasPrefix("3 3"))
        XCTAssertNil(WatchAwareBacklog.partiallyUnknown(known: 0).countText)
        XCTAssertEqual(WatchAwareBacklog.partiallyUnknown(known: 3).countText, "3+")
        let one = WatchAwareBacklog.partiallyUnknown(known: 1)
        XCTAssertEqual(HomeStatusPillLabel.notPairedText(backlog: one), "1+ memories waiting")
        XCTAssertEqual(HomeStatusPillState.refused.composedText(backlog: one), "pair again · 1+ waiting")
        XCTAssertEqual(HomeStatusPillState.refused.accessibilityLabel(backlog: one), "pair again, at least 1 waiting to sync")
        XCTAssertEqual(HomeStatusPillState.awaitingMarkConfirmation.composedText(backlog: one), "confirm the mark · 1+ waiting")
        let label = HomeStatusPillLabel(state: .waiting, backlog: one)
        XCTAssertEqual(label.fits(in: 110, dynamicTypeSize: .large, bold: false),
                       HomeStatusPillLabel.fits("waiting", count: "1+", in: 110, dynamicTypeSize: .large))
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
        case .connecting, .reconnecting, .unreachable:
            return .connecting
        case .offline:
            return .offline
        }
    }
}
