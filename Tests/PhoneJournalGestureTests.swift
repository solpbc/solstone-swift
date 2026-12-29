// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Observation
import SwiftUI
import UIKit
import WebKit
import XCTest
import os

// MARK: - Pure math and touch-state tests

nonisolated final class PhoneJournalGestureMathTests: XCTestCase {
    func testSwipeUpHitRectExpandsBy14AndClampsAboveSystemEdge() {
        let windowBounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let pill = CGRect(x: 16, y: 760, width: 358, height: 48)

        let faceID = PhoneJournalGestureMath.swipeUpHitRect(
            pillFrame: pill,
            windowBounds: windowBounds,
            bottomSafeAreaInset: 34
        )
        XCTAssertEqual(faceID.minX, 2, accuracy: 0.01)
        XCTAssertEqual(faceID.maxX, 388, accuracy: 0.01)
        XCTAssertEqual(faceID.minY, 746, accuracy: 0.01)
        XCTAssertEqual(faceID.maxY, 810, accuracy: 0.01, "must stay above the 34 pt Home indicator")

        let homeButton = PhoneJournalGestureMath.swipeUpHitRect(
            pillFrame: CGRect(x: 16, y: 610, width: 343, height: 48),
            windowBounds: CGRect(x: 0, y: 0, width: 375, height: 667),
            bottomSafeAreaInset: 0
        )
        XCTAssertEqual(homeButton.maxY, 647, accuracy: 0.01, "must keep at least 20 pt above the bottom system edge")

        let edgePill = CGRect(x: 4, y: 760, width: 382, height: 48)
        let clamped = PhoneJournalGestureMath.swipeUpHitRect(
            pillFrame: edgePill,
            windowBounds: windowBounds,
            bottomSafeAreaInset: 34
        )
        XCTAssertEqual(clamped.minX, 0, accuracy: 0.01)
        XCTAssertEqual(clamped.maxX, 390, accuracy: 0.01)

        XCTAssertEqual(
            PhoneJournalGestureMath.swipeUpHitRect(pillFrame: .zero, windowBounds: windowBounds, bottomSafeAreaInset: 34),
            .zero
        )
    }

    func testOpenCommitDistanceFlickAndPauseVelocityReset() {
        let h: CGFloat = 800
        // Distance threshold: > 18% of height (144 pt).
        XCTAssertFalse(PhoneJournalGestureMath.shouldCommitOpen(translationY: -144, velocityY: 0, containerHeight: h))
        XCTAssertTrue(PhoneJournalGestureMath.shouldCommitOpen(translationY: -145, velocityY: 0, containerHeight: h))

        // Flick threshold: <= -450 pt/s and > 20 pt.
        XCTAssertFalse(PhoneJournalGestureMath.shouldCommitOpen(translationY: -20, velocityY: -600, containerHeight: h))
        XCTAssertTrue(PhoneJournalGestureMath.shouldCommitOpen(translationY: -21, velocityY: -450, containerHeight: h))
        XCTAssertFalse(PhoneJournalGestureMath.shouldCommitOpen(translationY: -40, velocityY: -449, containerHeight: h))

        // Pausing longer than 90 ms zeroes flick velocity so a pause-and-release drops back.
        XCTAssertFalse(
            PhoneJournalGestureMath.shouldCommitOpen(
                translationY: -60,
                velocityY: -900,
                containerHeight: h,
                sinceLastMovement: .milliseconds(91)
            )
        )
        // Past distance threshold still commits even after pausing.
        XCTAssertTrue(
            PhoneJournalGestureMath.shouldCommitOpen(
                translationY: -160,
                velocityY: -900,
                containerHeight: h,
                sinceLastMovement: .milliseconds(250)
            )
        )
    }

    func testCloseCommitDistanceFlickAndPauseVelocityReset() {
        let h: CGFloat = 800
        // Distance threshold: > 22% of height (176 pt).
        XCTAssertFalse(PhoneJournalGestureMath.shouldCommitClose(translationY: 176, velocityY: 0, containerHeight: h))
        XCTAssertTrue(PhoneJournalGestureMath.shouldCommitClose(translationY: 177, velocityY: 0, containerHeight: h))

        // Flick threshold: >= 550 pt/s and > 24 pt.
        XCTAssertFalse(PhoneJournalGestureMath.shouldCommitClose(translationY: 24, velocityY: 800, containerHeight: h))
        XCTAssertTrue(PhoneJournalGestureMath.shouldCommitClose(translationY: 25, velocityY: 550, containerHeight: h))
        XCTAssertFalse(PhoneJournalGestureMath.shouldCommitClose(translationY: 50, velocityY: 549, containerHeight: h))

        // Pausing longer than 90 ms zeroes flick velocity.
        XCTAssertFalse(
            PhoneJournalGestureMath.shouldCommitClose(
                translationY: 80,
                velocityY: 950,
                containerHeight: h,
                sinceLastMovement: .milliseconds(95)
            )
        )
        // Past distance threshold still commits after pausing.
        XCTAssertTrue(
            PhoneJournalGestureMath.shouldCommitClose(
                translationY: 185,
                velocityY: 0,
                containerHeight: h,
                sinceLastMovement: .milliseconds(300)
            )
        )
    }

    func testVerticalConeRatioRejectsDiagonalAndSidewaysDrags() {
        XCTAssertTrue(PhoneJournalGestureMath.isVerticalUpward(translation: CGPoint(x: 10, y: -20)))
        XCTAssertFalse(PhoneJournalGestureMath.isVerticalUpward(translation: CGPoint(x: 16, y: -20)))
        XCTAssertFalse(PhoneJournalGestureMath.isVerticalUpward(translation: CGPoint(x: 0, y: 20)))

        XCTAssertTrue(PhoneJournalGestureMath.isVerticalDownward(translation: CGPoint(x: 10, y: 20)))
        XCTAssertFalse(PhoneJournalGestureMath.isVerticalDownward(translation: CGPoint(x: 16, y: 20)))
        XCTAssertFalse(PhoneJournalGestureMath.isVerticalDownward(translation: CGPoint(x: 0, y: -20)))
    }

    func testRaiseOffsetLowerOffsetCornersAndScrim() {
        let h: CGFloat = 844
        XCTAssertEqual(PhoneJournalGestureMath.raiseOffsetY(startY: 780, translationY: 0, containerHeight: h), h, accuracy: 0.01)
        // Once dragged 50 pt up, top catches up to finger (780 - 50 = 730).
        XCTAssertEqual(PhoneJournalGestureMath.raiseOffsetY(startY: 780, translationY: -50, containerHeight: h), 730, accuracy: 0.01)
        XCTAssertEqual(PhoneJournalGestureMath.raiseOffsetY(startY: 780, translationY: -900, containerHeight: h), 0, accuracy: 0.01)

        XCTAssertEqual(PhoneJournalGestureMath.lowerOffsetY(translationY: -10, containerHeight: h), 0, accuracy: 0.01)
        XCTAssertEqual(PhoneJournalGestureMath.lowerOffsetY(translationY: 120, containerHeight: h), 120, accuracy: 0.01)
        XCTAssertEqual(PhoneJournalGestureMath.lowerOffsetY(translationY: 1000, containerHeight: h), h, accuracy: 0.01)

        XCTAssertEqual(PhoneJournalGestureMath.lowerCornerRadius(offsetY: 0), 0, accuracy: 0.01)
        XCTAssertEqual(PhoneJournalGestureMath.lowerCornerRadius(offsetY: 20), 10, accuracy: 0.01)
        XCTAssertEqual(PhoneJournalGestureMath.lowerCornerRadius(offsetY: 200), 34, accuracy: 0.01)

        XCTAssertEqual(PhoneJournalGestureMath.scrimOpacity(offsetY: 0, containerHeight: h), 0.2, accuracy: 0.001)
        XCTAssertEqual(PhoneJournalGestureMath.scrimOpacity(offsetY: h / 2, containerHeight: h), 0.1, accuracy: 0.001)
        XCTAssertEqual(PhoneJournalGestureMath.scrimOpacity(offsetY: h, containerHeight: h), 0, accuracy: 0.001)

        // Ease-out crossing delay returns zero once already past the pill bottom, and returns strictly
        // earlier than full animation duration on a drop-back or close.
        XCTAssertEqual(
            PhoneJournalGestureMath.easeOutCrossingDelay(from: 810, to: 844, thresholdY: 804, duration: 0.22),
            .zero
        )
        let dropBackDelay = PhoneJournalGestureMath.easeOutCrossingDelay(from: 720, to: 844, thresholdY: 804, duration: 0.22)
        XCTAssertGreaterThan(dropBackDelay, .zero)
        XCTAssertLessThan(dropBackDelay, .milliseconds(150))
    }

    func testReturnTargetIdentifiersAndLabels() {
        XCTAssertEqual(PhoneJournalReturnTarget.home.closeAccessibilityIdentifier, "shell.showHome")
        XCTAssertEqual(PhoneJournalReturnTarget.home.closeSpokenLabel(), AppStrings.ios_shell_showhome())
        XCTAssertEqual(PhoneJournalReturnTarget.underlay.closeAccessibilityIdentifier, "shell.journal.close")
        XCTAssertEqual(PhoneJournalReturnTarget.underlay.closeSpokenLabel(), AppStrings.ios_contentview_close())
    }

    func testLongPressInsideTouchSlopIsNeverAPull() {
        let t0 = ContinuousClock.now
        var state = PhoneJournalPullTouchState(token: 1, startTime: t0, initialVerdict: .pending)

        // Probe allows right away, then user holds finger inside < 8 pt slop for 350 ms (text selection).
        state.applyProbeResult(token: 1, allowed: true, now: t0.advanced(by: .milliseconds(10)))
        XCTAssertEqual(state.verdict, .allowed)

        state.noteMovement(distanceFromStart: 3, now: t0.advanced(by: .milliseconds(350)))
        XCTAssertEqual(state.verdict, .denied)

        // Subsequent downward drag after the hold must stay denied.
        let decision = state.evaluateClaim(
            translation: CGPoint(x: 0, y: 60),
            now: t0.advanced(by: .milliseconds(420)),
            keyboardVisible: false,
            nativeStillAtTop: true
        )
        XCTAssertEqual(decision, .deny)
    }

    func testPassingTouchSlopBefore350msStopsLongPressClockEvenWhileProbeIsPending() {
        let t0 = ContinuousClock.now
        var state = PhoneJournalPullTouchState(token: 2, startTime: t0, initialVerdict: .pending)

        // Finger moves >= 8 pt downward at 90 ms while async probe is still pending.
        state.noteMovement(distanceFromStart: 10, now: t0.advanced(by: .milliseconds(90)))
        XCTAssertTrue(state.passedSlopBeforeLongPress)
        XCTAssertEqual(state.verdict, .pending)

        // Probe answers slowly at 380 ms (past 350 ms), but the clock already stopped at slop.
        state.applyProbeResult(token: 2, allowed: true, now: t0.advanced(by: .milliseconds(380)))
        XCTAssertEqual(state.verdict, .allowed)

        let decision = state.evaluateClaim(
            translation: CGPoint(x: 0, y: 20),
            now: t0.advanced(by: .milliseconds(390)),
            keyboardVisible: false,
            nativeStillAtTop: true
        )
        XCTAssertEqual(decision, .startPull)
    }

    func testPendingProbePastGraceFailsClosedAndKeyboardConsumesFirstPull() {
        let t0 = ContinuousClock.now
        var slowProbe = PhoneJournalPullTouchState(token: 3, startTime: t0, initialVerdict: .pending)
        slowProbe.noteMovement(distanceFromStart: 25, now: t0.advanced(by: .milliseconds(60)))
        XCTAssertEqual(slowProbe.verdict, .denied)

        var keyboardTouch = PhoneJournalPullTouchState(token: 4, startTime: t0, initialVerdict: .allowed)
        let first = keyboardTouch.evaluateClaim(
            translation: CGPoint(x: 0, y: 18),
            now: t0.advanced(by: .milliseconds(50)),
            keyboardVisible: true,
            nativeStillAtTop: true
        )
        XCTAssertEqual(first, .dismissKeyboard)
        XCTAssertEqual(keyboardTouch.verdict, .consumedKeyboard)

        // Same touch must not begin closing even if keyboard hides mid-touch.
        let second = keyboardTouch.evaluateClaim(
            translation: CGPoint(x: 0, y: 90),
            now: t0.advanced(by: .milliseconds(120)),
            keyboardVisible: false,
            nativeStillAtTop: true
        )
        XCTAssertEqual(second, .deny)

        // Sideways movement past touch slop denies the touch permanently.
        var sideways = PhoneJournalPullTouchState(token: 5, startTime: t0, initialVerdict: .allowed)
        XCTAssertEqual(
            sideways.evaluateClaim(
                translation: CGPoint(x: 14, y: 2),
                now: t0.advanced(by: .milliseconds(30)),
                keyboardVisible: false,
                nativeStillAtTop: true
            ),
            .deny
        )
        XCTAssertEqual(sideways.verdict, .denied)
    }
}

// MARK: - Controller, cooldown, and shortcut hook tests

@MainActor
final class PhoneJournalControllerAndCooldownTests: XCTestCase {
    func testPeekUpHidesHomePillFromFirstFrameAndNeverMountsJournalUntilCommit() {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(844)

        XCTAssertFalse(controller.showsJournalBar)
        XCTAssertFalse(controller.isJournalMounted)

        controller.beginPeekUp(startY: 780, prefersCrossFade: false)
        XCTAssertEqual(controller.phase, .peekingUp)
        XCTAssertTrue(controller.showsJournalBar, "Home pill must hide from frame 1 so the mark never doubles")
        XCTAssertFalse(controller.isJournalMounted, "locked/real journal must not mount during drag peek")
        XCTAssertFalse(controller.isOpen)

        controller.updatePeekUp(translationY: -60)
        XCTAssertLessThan(controller.offsetY, 844)
        XCTAssertFalse(controller.isJournalMounted)

        var committed = false
        controller.endPeekUp(translationY: -60, velocityY: -100, cancelled: false) {
            committed = true
        }
        XCTAssertFalse(committed, "below open threshold must drop back without committing")
        XCTAssertFalse(controller.isJournalMounted)

        // Settle interruption returns cleanly to closed and re-shows Home pill.
        controller.settleForInterruption()
        XCTAssertEqual(controller.phase, .closed)
        XCTAssertFalse(controller.showsJournalBar)

        // Now drag past threshold and verify commit opens and mounts.
        controller.beginPeekUp(startY: 780, prefersCrossFade: false)
        controller.updatePeekUp(translationY: -220)
        controller.endPeekUp(translationY: -220, velocityY: -200, cancelled: false) {
            committed = true
            controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        }
        XCTAssertTrue(committed)
        XCTAssertEqual(controller.phase, .open)
        XCTAssertTrue(controller.isJournalMounted)
        XCTAssertTrue(controller.isOpen)
        XCTAssertTrue(controller.isSettledOpen)
    }

    func testAnimatedCloseDefersUnmountUntilCompleteAndReentryIncrementsOpenEpoch() {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(844)

        var willBeginCalls: [(PhoneJournalReturnTarget, Bool)] = []
        var completedCloses: [(PhoneJournalReturnTarget, Bool)] = []
        controller.onWillBeginAnimatedClose = { target, fromUser in
            willBeginCalls.append((target, fromUser))
        }
        controller.onDidCompleteClose = { target, fromUser in
            completedCloses.append((target, fromUser))
        }

        controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        let epochBefore = controller.openEpoch
        XCTAssertTrue(controller.isJournalMounted)

        controller.commitClose(fromUserAction: true, prefersCrossFade: false, animated: true)
        XCTAssertEqual(controller.phase, .closing)
        XCTAssertEqual(willBeginCalls.count, 1, "keeper.journalClosed() and Glow quiet hook fire at animated-close start")
        XCTAssertEqual(willBeginCalls.first?.0, .home)
        XCTAssertEqual(willBeginCalls.first?.1, true)
        XCTAssertTrue(controller.isJournalMounted, "journal stays mounted while sliding away to avoid mid-slide lock flash")
        XCTAssertTrue(completedCloses.isEmpty)

        // Re-opening while still in `.closing` synchronously finalizes the close and increments `openEpoch`.
        controller.open(returnTarget: .underlay, prefersCrossFade: false, animated: false)
        XCTAssertEqual(completedCloses.count, 1)
        XCTAssertEqual(completedCloses.first?.0, .home)
        XCTAssertEqual(completedCloses.first?.1, true)
        XCTAssertEqual(controller.openEpoch, epochBefore + 1, "openEpoch must increment so SwiftUI cannot coalesce dismantleUIView")
        XCTAssertEqual(controller.phase, .open)
        XCTAssertEqual(controller.returnTarget, .underlay)
    }

    func testReshapeInterruptionAndResetForTwoSides() {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(844)
        var closeCount = 0
        controller.onDidCompleteClose = { _, _ in closeCount += 1 }

        controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 90)
        XCTAssertEqual(controller.phase, .draggingDown)

        controller.settleForReshape()
        XCTAssertEqual(controller.phase, .open)
        XCTAssertEqual(controller.offsetY, 0)
        XCTAssertEqual(closeCount, 0)

        controller.resetForTwoSides()
        XCTAssertEqual(controller.phase, .closed)
        XCTAssertEqual(closeCount, 0, "moving to two sides must not run phone close cleanup")
    }

    func testSwipeUpWhoseCommitDoesNothingFallsBackToClosed() {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(844)
        controller.updateHomePillBottomY(804)

        var commitCalled = false
        controller.beginPeekUp(startY: 780, prefersCrossFade: false)
        controller.updatePeekUp(translationY: -260)
        // Simulate a deferred/blocked openJournal that returns without calling controller.open(...).
        controller.endPeekUp(translationY: -260, velocityY: -600, cancelled: false) {
            commitCalled = true
        }
        XCTAssertTrue(commitCalled)
        XCTAssertFalse(controller.isJournalMounted)
        // Because cancelPeekUp ran, offsetY was driven back to containerHeight (not left hanging at the top).
        XCTAssertEqual(controller.offsetY, 844, accuracy: 0.5)
        controller.settleForInterruption()
        XCTAssertEqual(controller.phase, .closed)
        XCTAssertFalse(controller.showsJournalBar)
    }

    func testCancelledGestureAlwaysSettlesBackEvenPastThreshold() {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(844)
        controller.updateHomePillBottomY(804)

        // Canceled upward peek past 18% threshold must still drop back closed without committing.
        var committed = false
        controller.beginPeekUp(startY: 780, prefersCrossFade: false)
        controller.updatePeekUp(translationY: -360)
        controller.endPeekUp(translationY: -360, velocityY: -1200, cancelled: true) {
            committed = true
        }
        XCTAssertFalse(committed, "a system-canceled swipe up must never open even past threshold")
        XCTAssertFalse(controller.isJournalMounted)
        controller.settleForInterruption()
        XCTAssertEqual(controller.phase, .closed)

        // Canceled downward pull past 22% threshold must snap back open without closing.
        var closed = false
        controller.onDidCompleteClose = { _, _ in closed = true }
        controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 420)
        controller.endDragDown(translationY: 420, velocityY: 1400, cancelled: true)
        XCTAssertFalse(closed, "a system-canceled pull down must never close even past threshold")
        XCTAssertTrue(controller.isOpen)
        controller.settleForInterruption()
        XCTAssertEqual(controller.phase, .open)
    }

    func testHomePillReturnsAsSoonAsFallingTopEdgeClearsIt() {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(844)
        controller.updateHomePillBottomY(804)

        controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        XCTAssertTrue(controller.hidesHomePill)

        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 790)
        XCTAssertTrue(controller.hidesHomePill, "pill stays hidden while sheet top edge is still above it")

        controller.updateDragDown(translationY: 804)
        XCTAssertFalse(controller.hidesHomePill, "pill returns as soon as falling top edge passes below it")

        // Dragging back up above the pill hides it again immediately so the mark never doubles.
        controller.updateDragDown(translationY: 760)
        XCTAssertTrue(controller.hidesHomePill)

        // Releasing past pill bottom into animated close keeps pill visible immediately at t=0.
        controller.updateDragDown(translationY: 810)
        XCTAssertFalse(controller.hidesHomePill)
        controller.endDragDown(translationY: 810, velocityY: 200, cancelled: false)
        XCTAssertEqual(controller.phase, .closing)
        XCTAssertFalse(controller.hidesHomePill, "pill stays visible through the final off-screen tail")
    }

    func testHidesHomePillObservationTrackingSuppressesSameSideDragAndFiresOnTransitions() {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(844)
        controller.updateHomePillBottomY(804)

        func trackHidesHomePillInvalidations(during action: () -> Void) -> Int {
            let invalidations = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                _ = controller.hidesHomePill
            } onChange: {
                invalidations.withLock { $0 += 1 }
            }
            action()
            XCTAssertEqual(controller.hidesHomePill, controller.computedHidesHomePill)
            return invalidations.withLock { $0 }
        }

        XCTAssertFalse(controller.hidesHomePill)

        // Opening flips hidesHomePill false -> true once.
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
            },
            1
        )
        XCTAssertTrue(controller.hidesHomePill)

        // Entering drag-down at offset 0 stays hidden with 0 invalidations.
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.beginDragDown(prefersCrossFade: false)
            },
            0
        )

        // Dragging on the same side above homePillBottomY emits 0 hidesHomePill invalidations.
        for y: CGFloat in [40, 180, 420, 650, 790, 803] {
            XCTAssertEqual(
                trackHidesHomePillInvalidations {
                    controller.updateDragDown(translationY: y)
                },
                0,
                "same-side drag at y=\(y) must not invalidate hidesHomePill"
            )
            XCTAssertTrue(controller.hidesHomePill)
        }

        // Crossing homePillBottomY fires exactly 1 invalidation.
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.updateDragDown(translationY: 804)
            },
            1
        )
        XCTAssertFalse(controller.hidesHomePill)

        // Dragging further below homePillBottomY stays visible with 0 invalidations.
        for y: CGFloat in [810, 825, 840] {
            XCTAssertEqual(
                trackHidesHomePillInvalidations {
                    controller.updateDragDown(translationY: y)
                },
                0,
                "same-side drag below pill at y=\(y) must not invalidate hidesHomePill"
            )
            XCTAssertFalse(controller.hidesHomePill)
        }

        // Updating homePillBottomY across the current offsetY fires once; same-side update fires 0.
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.updateHomePillBottomY(850)
            },
            1
        )
        XCTAssertTrue(controller.hidesHomePill)
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.updateHomePillBottomY(860)
            },
            0
        )
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.updateHomePillBottomY(804)
            },
            1
        )
        XCTAssertFalse(controller.hidesHomePill)

        // Committing animated close while already below the pill keeps hidesHomePill == false with 0 flips.
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.endDragDown(translationY: 840, velocityY: 200, cancelled: false)
            },
            0
        )
        XCTAssertEqual(controller.phase, .closing)
        XCTAssertFalse(controller.hidesHomePill)

        // Settling .closing -> .closed keeps hidesHomePill == false with 0 invalidations.
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.settleForInterruption()
            },
            0
        )
        XCTAssertEqual(controller.phase, .closed)
        XCTAssertFalse(controller.hidesHomePill)

        // Cross-fade peek-up keeps hidesHomePill == false; opening flips true once; cross-fade drag stays true.
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.beginPeekUp(startY: 780, prefersCrossFade: true)
            },
            0
        )
        XCTAssertFalse(controller.hidesHomePill)
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.open(returnTarget: .home, prefersCrossFade: true, animated: false)
            },
            1
        )
        XCTAssertTrue(controller.hidesHomePill)
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.beginDragDown(prefersCrossFade: true)
                controller.updateDragDown(translationY: 840)
            },
            0
        )
        XCTAssertTrue(controller.hidesHomePill)
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.commitClose(fromUserAction: true, prefersCrossFade: true, animated: false)
            },
            1
        )
        XCTAssertFalse(controller.hidesHomePill)

        // Slide peek-up hides pill immediately; updating peek-up emits 0; closing from peek flips false once.
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.beginPeekUp(startY: 780, prefersCrossFade: false)
            },
            1
        )
        XCTAssertTrue(controller.hidesHomePill)
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.updatePeekUp(translationY: -120)
            },
            0
        )
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.commitClose(fromUserAction: false, prefersCrossFade: false, animated: false)
            },
            1
        )
        XCTAssertFalse(controller.hidesHomePill)

        // Canceling a drag below the pill snaps back to .opening and flips hidesHomePill false -> true once.
        controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        controller.beginDragDown(prefersCrossFade: false)
        controller.updateDragDown(translationY: 820)
        XCTAssertFalse(controller.hidesHomePill)
        XCTAssertEqual(
            trackHidesHomePillInvalidations {
                controller.endDragDown(translationY: 820, velocityY: 0, cancelled: true)
            },
            1
        )
        XCTAssertTrue(controller.hidesHomePill)
        controller.settleForInterruption()
    }

    func testPrefersCrossFadeUsesFadeWithZeroOffsetAndZeroCorners() {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(844)

        controller.beginPeekUp(startY: 780, prefersCrossFade: true)
        XCTAssertFalse(controller.showsJournalBar)
        XCTAssertEqual(controller.offsetY, 0)
        XCTAssertEqual(controller.cornerRadius, 0)

        // Opening with cross-fade from unmounted starts at opacity 0 on frame 1 before animating to 1.
        controller.open(returnTarget: .home, prefersCrossFade: true, animated: true)
        XCTAssertEqual(controller.phase, .opening)
        XCTAssertEqual(controller.offsetY, 0)
        XCTAssertEqual(controller.fadeOpacity, 0, accuracy: 0.001, "cross-fade must mount at opacity 0 before fading in")
        XCTAssertEqual(controller.cornerRadius, 0)

        // Tap-to-open slide from closed starts at containerHeight on frame 1 before sliding up.
        let slideController = PhoneJournalController()
        slideController.updateContainerHeight(844)
        slideController.open(returnTarget: .home, prefersCrossFade: false, animated: true)
        XCTAssertEqual(slideController.phase, .opening)
        XCTAssertEqual(slideController.offsetY, 844, accuracy: 0.01, "tap-to-open slide must mount offscreen before animating up")
    }

    func testMidClosingReentryPreservesNewPathAndClearsKeeperClosingState() {
        let controller = PhoneJournalController()
        controller.updateContainerHeight(844)
        let keeper = JournalPageKeeper(keepsPages: true)
        var initialPath = "/"
        var dismissCount = 0

        controller.onWillBeginAnimatedClose = { _, _ in
            keeper.journalClosed()
        }
        controller.onDidCompleteClose = { _, _ in
            keeper.journalClosed()
            initialPath = "/"
            dismissCount += 1
        }

        // Open, then begin an animated close.
        keeper.journalOpened()
        controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        controller.commitClose(fromUserAction: true, prefersCrossFade: false, animated: true)
        XCTAssertEqual(controller.phase, .closing)

        // Re-enter via a deep link while `.closing`, mirroring RootShellView.openJournal(path:).
        controller.finalizeClosingIfNeeded()
        keeper.journalOpened()
        initialPath = "/app/import/20261122_140500"
        controller.open(returnTarget: .underlay, prefersCrossFade: false, animated: true)

        XCTAssertEqual(dismissCount, 1, "previous close finalized once before the new open")
        XCTAssertEqual(initialPath, "/app/import/20261122_140500", "late close callback must not overwrite the new open path")
        XCTAssertFalse(keeper.isClosing, "keeper must not be left closing after re-entry")
        XCTAssertEqual(controller.phase, .opening)
        XCTAssertEqual(controller.returnTarget, .underlay)
    }

    func testGlowCooldownSuppressesPullFor700Milliseconds() {
        var clock = ContinuousClock.now
        let coordinator = GlowCurtainCoordinator(now: { clock })

        XCTAssertFalse(coordinator.isPullSuppressed)
        coordinator.suppressPull(for: PhoneJournalGestureMath.glowCooldownDuration)
        XCTAssertTrue(coordinator.isPullSuppressed)

        clock = clock.advanced(by: .milliseconds(699))
        XCTAssertTrue(coordinator.isPullSuppressed)

        clock = clock.advanced(by: .milliseconds(1))
        XCTAssertFalse(coordinator.isPullSuppressed)
    }

    func testOneSideShortcutHookIsScopedToOneSide() {
        let nav = ShellNavModel()
        nav.arrange(twoSides: false, isPaired: true)
        var shortcutOpens = 0
        nav.openPhoneJournalFromShortcut = { shortcutOpens += 1 }

        // Paired one-side window routes Cmd+2 through the full-screen phone journal hook.
        XCTAssertTrue(
            ShellMenuCommands.performOneSideJournalShortcutIfApplicable(
                target: .journal,
                journalState: .linkedOnline,
                nav: nav
            )
        )
        XCTAssertEqual(shortcutOpens, 1)

        // Unpaired or non-journal targets do not invoke the hook.
        XCTAssertFalse(
            ShellMenuCommands.performOneSideJournalShortcutIfApplicable(
                target: .journal,
                journalState: .noJournal,
                nav: nav
            )
        )
        XCTAssertFalse(
            ShellMenuCommands.performOneSideJournalShortcutIfApplicable(
                target: .status,
                journalState: .linkedOnline,
                nav: nav
            )
        )
        XCTAssertEqual(shortcutOpens, 1)

        // Two-sides window keeps the resting journal path and never triggers the phone shortcut hook.
        nav.arrange(twoSides: true, isPaired: true)
        XCTAssertFalse(
            ShellMenuCommands.performOneSideJournalShortcutIfApplicable(
                target: .journal,
                journalState: .linkedOnline,
                nav: nav
            )
        )
        XCTAssertEqual(shortcutOpens, 1)
    }
}

// MARK: - Real WKWebView DOM probe, container re-attachment, and two-sides resting journal runtime tests

@MainActor
final class JournalPagePullBridgeRuntimeTests: XCTestCase {
    private static let probeHTML = """
        <!doctype html>
        <html>
        <head>
          <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
          <style>
            html, body { margin: 0; padding: 0; height: 2400px; }
            #plain { position: absolute; left: 10px; top: 10px; width: 120px; height: 40px; }
            #input-field { position: absolute; left: 150px; top: 10px; width: 120px; height: 40px; }
            #editable { position: absolute; left: 10px; top: 60px; width: 120px; height: 40px; }
            #slider { position: absolute; left: 150px; top: 60px; width: 120px; height: 40px; }
            #map { position: absolute; left: 10px; top: 110px; width: 120px; height: 40px; }
            #chart { position: absolute; left: 150px; top: 110px; width: 120px; height: 40px; }
            #draggable { position: absolute; left: 10px; top: 160px; width: 120px; height: 40px; }
            #app-dock { position: absolute; left: 150px; top: 160px; width: 120px; height: 40px; }
            #panel { position: absolute; left: 10px; top: 210px; width: 120px; height: 40px; }
            #nested-scroll { position: absolute; left: 150px; top: 210px; width: 120px; height: 40px; overflow-y: auto; }
            #nested-inner { height: 200px; }
            #h-strip { position: absolute; left: 10px; top: 260px; width: 120px; height: 40px; overflow-x: auto; overflow-y: hidden; }
            #h-inner { width: 500px; height: 30px; }
            #touch-none { position: absolute; left: 150px; top: 260px; width: 120px; height: 40px; touch-action: none; }
            #touch-pan-x { position: absolute; left: 10px; top: 310px; width: 120px; height: 40px; touch-action: pan-x; }
            #touch-pan-y { position: absolute; left: 150px; top: 310px; width: 120px; height: 40px; touch-action: pan-y; }
            .entities-container { position: absolute; left: 10px; top: 360px; width: 120px; height: 40px; overflow-x: auto; overflow-y: hidden; }
            #thinkingRunsContent > section { position: absolute; left: 150px; top: 360px; width: 120px; height: 40px; overflow-x: auto; overflow-y: hidden; }
            .wide-inner { width: 500px; height: 30px; }
            #dialog-box { width: 200px; height: 100px; }
            #dashboard-lock-screen { display: none; position: fixed; inset: 0; }
          </style>
        </head>
        <body>
          <div id="plain">plain text</div>
          <input id="input-field" type="text" value="hello">
          <div id="editable" contenteditable="true">edit</div>
          <div id="slider" role="slider">slide</div>
          <div id="map" class="leaflet-container">map</div>
          <canvas id="chart" width="120" height="40"></canvas>
          <div id="draggable" draggable="true">drag</div>
          <div id="app-dock">dock</div>
          <div id="panel" data-panel-area="1">panel</div>
          <div id="nested-scroll"><div id="nested-inner">scroll</div></div>
          <div id="h-strip"><div id="h-inner">entities strip</div></div>
          <div id="touch-none">none</div>
          <div id="touch-pan-x">pan-x</div>
          <div id="touch-pan-y">pan-y</div>
          <div class="entities-container"><div class="wide-inner">entities wrapper</div></div>
          <div id="thinkingRunsContent"><section><div class="wide-inner">thinking runs wrapper</div></section></div>
          <dialog id="dialog-box">modal</dialog>
          <div id="dashboard-lock-screen" role="dialog" aria-modal="true">pin</div>
        </body>
        </html>
        """

    private func makeHostedWebView(html: String) async throws -> (UIWindow, WKWebView) {
        let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: frame)
        }
        window.frame = frame
        let controller = UIViewController()
        controller.view.frame = frame
        let config = WKWebViewConfiguration()
        let webView = WKWebView(frame: frame, configuration: config)
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        controller.view.addSubview(webView)
        window.rootViewController = controller
        window.makeKeyAndVisible()

        let delegate = LoadFinishDelegate()
        webView.navigationDelegate = delegate
        webView.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1/"))
        try await delegate.waitForFinish()
        return (window, webView)
    }

    func testBridgeCancelsTouchesIsFalseAndInstallsNoScriptMessageHandlers() async throws {
        let (window, webView) = try await self.makeHostedWebView(html: Self.probeHTML)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let bridge = JournalPagePullBridge()
        bridge.attach(to: webView)
        XCTAssertTrue(bridge.attachedWebView === webView)
        XCTAssertEqual(bridge.panCancelsTouchesInView, false, "must stay false so WebKit keeps receiving touches while DOM probe runs")

        bridge.detach()
        XCTAssertNil(bridge.attachedWebView)
    }

    func testDOMProbeHonorsInteractiveControlsStripsOverlaysSelectionAndLockCover() async throws {
        let (window, webView) = try await self.makeHostedWebView(html: Self.probeHTML)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let bridge = JournalPagePullBridge()
        bridge.attach(to: webView)

        // Plain body at top allows pull.
        let plainAllowed = await bridge.evaluateDOMProbe(at: CGPoint(x: 40, y: 25), in: webView)
        XCTAssertTrue(plainAllowed, "plain top-of-page body must allow pull")

        // Interactive / forbidden elements reject pull.
        for (name, pt) in [
            ("input", CGPoint(x: 180, y: 25)),
            ("contenteditable", CGPoint(x: 40, y: 75)),
            ("slider", CGPoint(x: 180, y: 75)),
            ("leaflet map", CGPoint(x: 40, y: 125)),
            ("canvas", CGPoint(x: 180, y: 125)),
            ("draggable", CGPoint(x: 40, y: 175)),
            ("app-dock", CGPoint(x: 180, y: 175)),
            ("data-panel-area", CGPoint(x: 40, y: 225)),
            ("horizontal-only strip", CGPoint(x: 40, y: 275)),
            ("touch-action none", CGPoint(x: 180, y: 275)),
            ("touch-action pan-x", CGPoint(x: 40, y: 325)),
        ] {
            let allowed = await bridge.evaluateDOMProbe(at: pt, in: webView)
            XCTAssertFalse(allowed, "\(name) must reject pull")
        }

        // touch-action: pan-y and named full-page horizontal wrappers allow vertical pull.
        let panYAllowed = await bridge.evaluateDOMProbe(at: CGPoint(x: 180, y: 325), in: webView)
        XCTAssertTrue(panYAllowed, "touch-action: pan-y must allow pull")
        let entitiesAllowed = await bridge.evaluateDOMProbe(at: CGPoint(x: 40, y: 375), in: webView)
        XCTAssertTrue(entitiesAllowed, ".entities-container page wrapper must allow vertical pull")
        let thinkingRunsAllowed = await bridge.evaluateDOMProbe(at: CGPoint(x: 180, y: 375), in: webView)
        XCTAssertTrue(thinkingRunsAllowed, "#thinkingRunsContent > section page wrapper must allow vertical pull")

        // Nested vertical scroller: allowed at scrollTop == 0, rejected when scrolled.
        let nestedAtTop = await bridge.evaluateDOMProbe(at: CGPoint(x: 180, y: 225), in: webView)
        XCTAssertTrue(nestedAtTop)
        _ = try await webView.evaluateJavaScript("document.getElementById('nested-scroll').scrollTop = 40; 0")
        let nestedScrolled = await bridge.evaluateDOMProbe(at: CGPoint(x: 180, y: 225), in: webView)
        XCTAssertFalse(nestedScrolled, "scrolled nested container must reject pull")
        _ = try await webView.evaluateJavaScript("document.getElementById('nested-scroll').scrollTop = 0; 0")

        // Open dialog rejects pull even on plain body coordinates.
        _ = try await webView.evaluateJavaScript("document.getElementById('dialog-box').showModal(); 0")
        let withDialog = await bridge.evaluateDOMProbe(at: CGPoint(x: 40, y: 25), in: webView)
        XCTAssertFalse(withDialog, "open modal dialog must reject pull")
        _ = try await webView.evaluateJavaScript("document.getElementById('dialog-box').close(); 0")

        // PIN lock screen marked with data-dashboard-covered still allows pull-to-close.
        _ = try await webView.evaluateJavaScript("""
            document.documentElement.setAttribute('data-dashboard-covered', '');
            document.getElementById('dashboard-lock-screen').style.display = 'block';
            0
            """)
        let withPinCover = await bridge.evaluateDOMProbe(at: CGPoint(x: 40, y: 25), in: webView)
        XCTAssertTrue(withPinCover, "PIN cover with data-dashboard-covered must still allow pull-to-close")
        _ = try await webView.evaluateJavaScript("""
            document.documentElement.removeAttribute('data-dashboard-covered');
            document.getElementById('dashboard-lock-screen').style.display = 'none';
            0
            """)

        // Active text selection rejects pull.
        _ = try await webView.evaluateJavaScript("""
            const range = document.createRange();
            range.selectNodeContents(document.getElementById('plain'));
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            0
            """)
        let withSelection = await bridge.evaluateDOMProbe(at: CGPoint(x: 40, y: 25), in: webView)
        XCTAssertFalse(withSelection, "non-collapsed text selection must reject pull")
        _ = try await webView.evaluateJavaScript("window.getSelection().removeAllRanges(); 0")

        // Root scroll > 1 rejects pull.
        _ = try await webView.evaluateJavaScript("window.scrollTo(0, 120); 0")
        let scrolledRoot = await bridge.evaluateDOMProbe(at: CGPoint(x: 40, y: 25), in: webView)
        XCTAssertFalse(scrolledRoot, "scrolled document root must reject pull")
    }

    func testDOMProbeCoordinateMappingWithAdjustedContentInset() async throws {
        let (window, webView) = try await self.makeHostedWebView(html: Self.probeHTML)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let bridge = JournalPagePullBridge()
        bridge.attach(to: webView)

        // Simulate a non-viewport-fit=cover top content inset of 59 pt.
        webView.scrollView.contentInset = UIEdgeInsets(top: 59, left: 0, bottom: 0, right: 0)
        webView.scrollView.contentOffset = CGPoint(x: 0, y: -59)

        let mapped = JournalPagePullBridge.cssViewportPoint(for: CGPoint(x: 180, y: 84), in: webView)
        XCTAssertEqual(mapped.x, 180, accuracy: 0.5)
        XCTAssertEqual(mapped.y, 25, accuracy: 0.5)

        // Input sits at CSS (150..270, 10..50); with top inset 59, webView y=84 maps to CSS y=25.
        let hitInput = await bridge.evaluateDOMProbe(at: CGPoint(x: 180, y: 84), in: webView)
        XCTAssertFalse(hitInput, "adjustedContentInset mapping must hit the <input> at CSS y=25")

        // Plain body sits at CSS (10..130, 10..50); webView (40, 84) maps to CSS (40, 25).
        let hitPlain = await bridge.evaluateDOMProbe(at: CGPoint(x: 40, y: 84), in: webView)
        XCTAssertTrue(hitPlain, "adjustedContentInset mapping must hit plain body at CSS (40, 25)")

        // Reset inset and exercise real `UIScrollView` pinch/input zoom (`setZoomScale`) + pan offset.
        webView.scrollView.contentInset = .zero
        webView.scrollView.contentOffset = .zero
        webView.scrollView.maximumZoomScale = 3.0
        webView.scrollView.setZoomScale(1.5, animated: false)
        // Pan visual viewport horizontally so CSS x=160 (<input> at 150..270, 10..50) sits near webView x=60.
        webView.scrollView.contentOffset = CGPoint(x: 180, y: 0)
        // Wait for WebKit to reflect programmatic zoom in `window.visualViewport`; if headless
        // simulator WebKit does not commit programmatic `setZoomScale` into `visualViewport`,
        // install matching `visualViewport` geometry in the bridge's isolated content world so
        // the probe's scale and offset math is still verified end to end.
        if let delegate = webView.scrollView.delegate,
           let zoomView = delegate.viewForZooming?(in: webView.scrollView) {
            delegate.scrollViewDidEndZooming?(webView.scrollView, with: zoomView, atScale: 1.5)
            delegate.scrollViewDidScroll?(webView.scrollView)
        }
        var visualViewportSynced = false
        let zoomDeadline = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < zoomDeadline {
            let scale = (try? await webView.callAsyncJavaScript(
                "return window.visualViewport ? window.visualViewport.scale : 1;",
                arguments: [:],
                in: nil,
                contentWorld: JournalPagePullBridge.contentWorld
            ) as? Double) ?? 1
            let offsetLeft = (try? await webView.callAsyncJavaScript(
                "return window.visualViewport ? window.visualViewport.offsetLeft : 0;",
                arguments: [:],
                in: nil,
                contentWorld: JournalPagePullBridge.contentWorld
            ) as? Double) ?? 0
            if scale > 1.4 && offsetLeft > 100 {
                visualViewportSynced = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        if !visualViewportSynced {
            _ = try await webView.callAsyncJavaScript(
                """
                window.__origVisualViewport = Object.getOwnPropertyDescriptor(window, 'visualViewport');
                Object.defineProperty(window, 'visualViewport', {
                  configurable: true,
                  value: { scale: 1.5, offsetLeft: 120, offsetTop: 0 }
                });
                return true;
                """,
                arguments: [:],
                in: nil,
                contentWorld: JournalPagePullBridge.contentWorld
            )
        }

        // Verify pure `cssViewportPoint` divides by zoomScale and subtracts adjustedContentInset.
        let zoomedPoint = JournalPagePullBridge.cssViewportPoint(
            for: CGPoint(x: 60, y: 30),
            adjustedContentInset: .zero,
            zoomScale: 1.5
        )
        XCTAssertEqual(zoomedPoint.x, 40, accuracy: 0.5)
        XCTAssertEqual(zoomedPoint.y, 20, accuracy: 0.5)
        let zoomedInsetPoint = JournalPagePullBridge.cssViewportPoint(
            for: CGPoint(x: 180, y: 89),
            adjustedContentInset: UIEdgeInsets(top: 59, left: 0, bottom: 0, right: 0),
            zoomScale: 1.5
        )
        XCTAssertEqual(zoomedInsetPoint.x, 120, accuracy: 0.5)
        XCTAssertEqual(zoomedInsetPoint.y, 20, accuracy: 0.5)

        // Compute probe points from CSS coordinates using whichever native zoomScale WebKit holds
        // (`40, 20` + offsetLeft `120` -> CSS `160, 20` inside `<input>` at 150..270; `40, 433` on plain body).
        let liveScale = max(1, webView.scrollView.zoomScale)

        // While keyboard is down, zoomed page must refuse page pull-to-close.
        let zoomedCloseAllowed = await bridge.evaluateDOMProbe(
            at: CGPoint(x: 20 * liveScale, y: 20 * liveScale),
            in: webView,
            allowZoomedKeyboard: false
        )
        XCTAssertFalse(zoomedCloseAllowed, "zoomed page must refuse page pull-to-close when keyboard is down")

        // While keyboard is up, visualViewport.offsetLeft must still hit-test the zoomed <input> accurately.
        let hitZoomedInput = await bridge.evaluateDOMProbe(
            at: CGPoint(x: 40 * liveScale, y: 20 * liveScale),
            in: webView,
            allowZoomedKeyboard: true
        )
        XCTAssertFalse(hitZoomedInput, "zoomed + panned probe must hit <input> using visualViewport offset")

        // Hitting plain body well below all positioned fixtures (CSS y=433, all fixtures <= 400)
        // while keyboard is up is allowed to dismiss keyboard.
        let hitZoomedPlain = await bridge.evaluateDOMProbe(
            at: CGPoint(x: 40 * liveScale, y: 433 * liveScale),
            in: webView,
            allowZoomedKeyboard: true
        )
        XCTAssertTrue(hitZoomedPlain, "zoomed plain body must allow keyboard-dismiss pull when keyboard is up")

        if !visualViewportSynced {
            _ = try? await webView.callAsyncJavaScript(
                """
                if (window.__origVisualViewport) {
                  Object.defineProperty(window, 'visualViewport', window.__origVisualViewport);
                } else {
                  delete window.visualViewport;
                }
                delete window.__origVisualViewport;
                return true;
                """,
                arguments: [:],
                in: nil,
                contentWorld: JournalPagePullBridge.contentWorld
            )
        }

        // Bar-pull or page-pull keyboard dismiss must restore WebKit auto-zoom back to minimumZoomScale.
        bridge.isKeyboardVisible = { false }
        bridge.noteKeyboardDismissedByPull()
        try await self.waitUntil(timeout: .seconds(2)) {
            webView.scrollView.zoomScale <= webView.scrollView.minimumZoomScale + 0.02
        }
        XCTAssertEqual(webView.scrollView.zoomScale, webView.scrollView.minimumZoomScale, accuracy: 0.02)
    }

    func testPassiveMultiTouchObserverStaysPossibleOnSingleFingerAndCancelsOnSecondFinger() {
        var multiTouchCount = 0
        let observer = PassiveMultiTouchObserver {
            multiTouchCount += 1
        }
        let sibling = UIPanGestureRecognizer()
        XCTAssertFalse(observer.canPrevent(sibling))
        XCTAssertFalse(observer.canBePrevented(by: sibling))

        // First finger down keeps the observer alive (`.possible`) so a second finger can be caught.
        XCTAssertFalse(observer.noteTouchesBegan(activeCount: 1))
        XCTAssertEqual(observer.state, .possible)
        XCTAssertEqual(multiTouchCount, 0)

        // Second finger down fires `onMultiTouch` and ends that touch sequence.
        XCTAssertTrue(observer.noteTouchesBegan(activeCount: 2))
        XCTAssertEqual(multiTouchCount, 1)

        // Single-finger release ends the sequence only when no active touches remain.
        let observer2 = PassiveMultiTouchObserver {
            multiTouchCount += 1
        }
        XCTAssertFalse(observer2.noteTouchesBegan(activeCount: 1))
        XCTAssertFalse(observer2.noteTouchesFinished(remainingActiveCount: 1))
        XCTAssertEqual(observer2.state, .possible)
        XCTAssertTrue(observer2.noteTouchesFinished(remainingActiveCount: 0))
    }

    func testPullBridgeOwnerScopedDetachPreventsStaleContainerFromDetachingNewContainer() async throws {
        let (window, webView) = try await self.makeHostedWebView(html: Self.probeHTML)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let oldContainer = JournalWebContainer(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let newContainer = JournalWebContainer(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController?.view.addSubview(oldContainer)
        window.rootViewController?.view.addSubview(newContainer)

        let bridge = JournalPagePullBridge()
        oldContainer.pullBridge = bridge
        newContainer.pullBridge = bridge

        oldContainer.show(webView)
        XCTAssertTrue(bridge.attachedWebView === webView)

        // New container claims the kept webView before oldContainer.letGoOfPage() fires.
        newContainer.show(webView)
        XCTAssertTrue(bridge.attachedWebView === webView)

        oldContainer.letGoOfPage()
        XCTAssertTrue(
            bridge.attachedWebView === webView,
            "outgoing container's letGoOfPage() must not detach pullBridge after a newer container claimed it"
        )

        newContainer.letGoOfPage()
        XCTAssertNil(bridge.attachedWebView)
    }

    func testPhoneJournalOverlayLockLifecyclePeekingCloseAndMidClosingReentry() async throws {
        let page = """
            <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head>
            <body><p>locked journal</p><script>
            const host = window.solstoneJournalHost;
            let count = 0;
            const say = (type, more) => host.send({ type, id: type + count, version: 1, session: host.continuity.session, sequence: ++count, ...more });
            const settle = (sequence) => say('continuity.settled', { answers: sequence, state: 'content' });
            addEventListener('solstone-journal-continuity', ({ detail }) => {
                if (detail.visibility === 'visible') settle(detail.sequence);
            });
            say('continuity.ready').then((state) => settle(state.sequence));
            </script></body></html>
            """

        let server = try FenceServer(page: page)
        server.saysItWaits = true
        let port = try await server.start()
        defer {
            JournalPageFence.shared.retireAll()
            server.stop()
        }

        let lockDir = FileManager.default.temporaryDirectory.appending(path: "phone-journal-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: lockDir) }
        var verifyCount = 0
        let pref = DashboardLockPreference(directory: lockDir, capability: { (true, "Face ID") }) { _ in
            verifyCount += 1
            return true
        }
        await pref.setEnabled(true)
        XCTAssertTrue(pref.enabled)
        verifyCount = 0

        let confirmation = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmation, store: credentials)
        appConfig.seedUITestPairing(deviceID: "phone-journal-lock-lifecycle-test")
        let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        tunnel.forceConnected(port: Int(port), via: .lan)
        tunnel.forceNetworkStatus(isSatisfied: true, isWiFi: true)

        let nav = ShellNavModel()
        nav.arrange(twoSides: false, isPaired: true)
        let keeper = JournalPageKeeper(keepsPages: true, makeAdmission: { DashboardAdmission(preference: pref) })
        let reconnect = JournalWebReconnectLocation()
        let controller = PhoneJournalController()
        let keyboard = WindowKeyboardObserver()
        let pullBridge = JournalPagePullBridge()

        controller.onWillBeginAnimatedClose = { _, _ in
            keeper.journalClosed()
        }
        controller.onDidCompleteClose = { _, _ in
            keeper.finishVisiblePhoneClose()
            keeper.journalClosed()
        }

        let rootView = PhoneJournalOverlay(
            controller: controller,
            journalIdentity: JournalIdentity.select(isPaired: true, sendConfirmed: true, mark: nil),
            usesSunArcHeaderGround: false,
            isDeviceLockEnabled: keeper.admission.enabled,
            prefersCrossFade: false,
            isExternallyBlocked: false,
            keyboard: keyboard,
            pullBridge: pullBridge,
            onRequestClose: {
                controller.commitClose(fromUserAction: true, prefersCrossFade: false, animated: true)
            }
        ) {
            InAppJournalView(
                presentation: .detail,
                path: "/",
                openID: UUID(),
                sharedReconnectLocation: reconnect,
                sharedPageKeeper: keeper
            )
        }
        .environment(\.scenePhase, .active)
        .environment(appConfig)
        .environment(tunnel)
        .environment(PairFlowRouter())
        .environment(DiagnosticLog())
        .environment(PendingJournalOpenState())
        .environment(PendingSocialJoinState(store: MemoryHeldSocialJoinStore(), probeStatus: { _ in .supported }))
        .environment(nav)
        .environment(ConnectionSyncModel(clock: SystemObserverClock()) {
            ConnectionSyncInputs(
                tunnelState: tunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
            )
        })
        .environment(ConnectionStallMonitor(
            store: InMemoryConnectionStallStore(), clock: SystemConnectionStallClock(), credentials: credentials
        ))

        let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: frame)
        }
        window.frame = frame
        window.rootViewController = UIHostingController(rootView: rootView)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        // 1. Drag up and abandon while locked: zero mounted web views and zero unlock prompts.
        controller.updateContainerHeight(844)
        controller.beginPeekUp(startY: 780, prefersCrossFade: false)
        controller.updatePeekUp(translationY: -110)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(controller.phase, .peekingUp)
        XCTAssertFalse(controller.isJournalMounted)
        XCTAssertTrue(Self.webViews(in: window).isEmpty, "peekingUp must never mount the journal webView")
        XCTAssertEqual(verifyCount, 0, "peekingUp must not prompt unlock")
        controller.endPeekUp(translationY: -110, velocityY: 0, cancelled: false, onCommit: {})
        try await self.waitUntil(timeout: .seconds(2)) { controller.phase == .closed }
        XCTAssertEqual(verifyCount, 0, "abandoned drag-up must never ask to unlock")

        // 2. Open locked journal -> stays covered until explicit unlock(), then unlocks and attaches pullBridge.
        keeper.journalOpened()
        controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        try await self.waitUntil(timeout: .seconds(8)) {
            keeper.admission.covered && !Self.webViews(in: window).isEmpty
        }
        XCTAssertEqual(verifyCount, 0, "opening must wait for owner unlock without bypassing lock")
        await keeper.admission.unlock()
        try await self.waitUntil(timeout: .seconds(8)) {
            keeper.loadState == .loaded
                && !keeper.isCovered
                && !keeper.admission.covered
                && verifyCount == 1
                && keeper.page?.coordinator.importHost?.continuity?.isTakingPart == true
        }
        let keptWebView = try XCTUnwrap(Self.webViews(in: window).first)
        XCTAssertTrue(pullBridge.attachedWebView === keptWebView)

        // 3. Begin animated close -> stays unlocked during slide (no mid-slide unlock flash),
        // then finalizes synchronously on mid-.closing re-entry.
        controller.commitClose(fromUserAction: true, prefersCrossFade: false, animated: true)
        XCTAssertEqual(controller.phase, .closing)
        XCTAssertFalse(keeper.admission.covered, "animated close must not flash unlock panel mid-slide")

        // Mid-.closing synchronous re-entry (as RootShellView.openJournal does):
        controller.finalizeClosingIfNeeded()
        XCTAssertTrue(keeper.admission.covered, "finalizing close before re-open must revoke device lock")
        XCTAssertTrue(keeper.hasHiddenPage, "finalizing close must put the kept page away in the fence")

        keeper.journalOpened()
        controller.open(returnTarget: .home, prefersCrossFade: false, animated: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(keeper.admission.covered, "mid-.closing re-entry must remain locked until explicit unlock()")
        await keeper.admission.unlock()
        try await self.waitUntil(timeout: .seconds(8)) {
            verifyCount == 2
                && !keeper.admission.covered
                && !keeper.isCovered
                && keeper.loadState == .loaded
                && keeper.page?.coordinator.importHost?.continuity?.isTakingPart == true
                && pullBridge.attachedWebView === keptWebView
        }
        XCTAssertEqual(verifyCount, 2, "mid-.closing re-entry must re-verify device lock rather than bypassing it")
        XCTAssertTrue(
            pullBridge.attachedWebView === keptWebView,
            "shared pullBridge must stay attached to the kept webView after mid-.closing re-entry"
        )

        // 4. Full animated close completes cleanly and revokes unlock.
        controller.commitClose(fromUserAction: true, prefersCrossFade: false, animated: true)
        try await self.waitUntil(timeout: .seconds(3)) {
            controller.phase == .closed && keeper.admission.covered && keeper.hasHiddenPage
        }
        XCTAssertNil(pullBridge.attachedWebView)
    }

    func testJournalWebContainerReattachesPullBridgeAcrossLockCycle() async throws {
        let (window, webView) = try await self.makeHostedWebView(html: Self.probeHTML)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let container = JournalWebContainer(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController?.view.addSubview(container)
        let bridge = JournalPagePullBridge()
        container.pullBridge = bridge

        container.show(webView)
        XCTAssertTrue(bridge.attachedWebView === webView)

        // Lock moves webView out of superview, unlock calls show(_:) again.
        container.isBehindLock = true
        XCTAssertNil(webView.superview)
        container.isBehindLock = false
        XCTAssertTrue(webView.superview === container)
        XCTAssertTrue(bridge.attachedWebView === webView, "pullBridge must stay attached after lock/unlock placePage()")

        container.letGoOfPage()
        XCTAssertNil(bridge.attachedWebView)
    }

    /// Two-sides checks:
    /// 1. Opening the journal from Location (`path == "/"`) only closes what is on top; the resting
    ///    journal stays on its page with half-typed words intact.
    /// 2. Opening the journal from a delivered item (`path == "/app/import/..."`) closes what is on
    ///    top and navigates the resting journal to the item's path in place.
    func testTwoSidesLocationPreservesDraftAndItemNavigatesRestingJournalInPlace() async throws {
        let page = """
            <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head>
            <body><textarea id="draft"></textarea><script>
            window.marker = Math.random();
            const host = window.solstoneJournalHost;
            let count = 0;
            const say = (type, more) => host.send({ type, id: type + count, version: 1, session: host.continuity.session, sequence: ++count, ...more });
            const settle = (sequence) => say('continuity.settled', { answers: sequence, state: 'content' });
            addEventListener('solstone-journal-continuity', ({ detail }) => {
                if (detail.visibility === 'visible') settle(detail.sequence);
            });
            say('continuity.ready').then((state) => settle(state.sequence));
            </script></body></html>
            """

        let server = try FenceServer(page: page)
        server.saysItWaits = true
        let port = try await server.start()
        defer {
            JournalPageFence.shared.retireAll()
            server.stop()
        }

        let confirmation = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmation, store: credentials)
        appConfig.seedUITestPairing(deviceID: "two-sides-resting-journal-test")
        let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        tunnel.forceConnected(port: Int(port), via: .lan)
        tunnel.forceNetworkStatus(isSatisfied: true, isWiFi: true)

        let keeper = JournalPageKeeper(keepsPages: true)
        let nav = ShellNavModel()
        nav.arrange(twoSides: true, isPaired: true)
        let pending = PendingJournalOpenState()
        let reconnect = JournalWebReconnectLocation()
        let shell = TwoSidesTestShell(nav: nav, keeper: keeper, reconnect: reconnect)

        let root = TwoSidesTestShellView(shell: shell)
            .environment(\.scenePhase, .active)
            .environment(appConfig)
            .environment(tunnel)
            .environment(PairFlowRouter())
            .environment(DiagnosticLog())
            .environment(pending)
            .environment(PendingSocialJoinState(store: MemoryHeldSocialJoinStore(), probeStatus: { _ in .supported }))
            .environment(nav)
            .environment(ConnectionSyncModel(clock: SystemObserverClock()) {
                ConnectionSyncInputs(
                    tunnelState: tunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                    confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
                )
            })
            .environment(ConnectionStallMonitor(
                store: InMemoryConnectionStallStore(), clock: SystemConnectionStallClock(), credentials: credentials
            ))

        let frame = CGRect(x: 0, y: 0, width: 768, height: 1024)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: frame)
        }
        window.frame = frame
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await self.waitUntil {
            Self.webViews(in: window).count == 1 && keeper.loadState == .loaded && !keeper.isCovered
        }
        let restingWebView = try XCTUnwrap(Self.webViews(in: window).first)
        try await self.waitUntil {
            let ready = try? await restingWebView.evaluateJavaScript("typeof window.marker === 'number'") as? Bool
            return ready == true
        }
        let rawMarker = try await restingWebView.evaluateJavaScript("window.marker") as? Double
        let marker = try XCTUnwrap(rawMarker)
        _ = try await restingWebView.evaluateJavaScript("document.getElementById('draft').value = 'half typed words'; 0")
        let initialLoads = server.loads(of: "/")

        // 1. Location sits on top of the resting journal and taps `open journal`.
        nav.selectFromDeck(.source(.location))
        XCTAssertEqual(nav.topRoot(isPaired: true), .source(.location))

        pending.open(path: "/")
        let locationReq = try XCTUnwrap(pending.consume(pairingPresented: false))
        XCTAssertEqual(locationReq.path, "/")
        shell.openJournalOnTwoSides(path: locationReq.path)

        XCTAssertFalse(nav.hasTop, "Location must close off the top of the resting journal")
        XCTAssertEqual(Self.webViews(in: window).count, 1)
        XCTAssertTrue(Self.webViews(in: window).first === restingWebView)
        let keptDraft = try await restingWebView.evaluateJavaScript("document.getElementById('draft').value") as? String
        let keptMarker = try await restingWebView.evaluateJavaScript("window.marker") as? Double
        XCTAssertEqual(keptDraft, "half typed words", "half-typed words must survive Location's open journal on two sides")
        XCTAssertEqual(keptMarker, marker, "resting journal document must not reload")
        XCTAssertEqual(server.loads(of: "/"), initialLoads)

        // 2. Delivered item sits on top of the resting journal and taps `open journal`.
        let deliveredItem = OnThisPhoneItem(
            id: UUID().uuidString.lowercased(),
            sourceKind: .share,
            sendState: .inYourJournal,
            contentType: "application/zip",
            filename: "export.zip",
            bytes: 120,
            originApp: nil,
            basis: "file",
            itemTime: Date(),
            targetJournal: "",
            stream: nil,
            day: "20261122",
            segment: nil,
            deliveredAt: Date(),
            rawFileURL: nil,
            importID: "20261122_140500"
        )
        let deliveredAvailability = OnThisPhoneItemDetailPresentation.journalAvailability(
            for: deliveredItem,
            hasConveyURL: true,
            isJournalPaired: true,
            journalSendConfirmed: true
        )
        XCTAssertEqual(deliveredAvailability.action, .openJournal)
        XCTAssertTrue(deliveredAvailability.enabled)
        let itemPath = OnThisPhoneItemDetailPresentation.journalPath(for: deliveredItem)
        XCTAssertEqual(itemPath, "/app/import/20261122_140500")

        nav.selectFromDeck(.shelf)
        nav.paneStack = [.shelfThisDevice]
        pending.open(path: itemPath)
        let itemReq = try XCTUnwrap(pending.consume(pairingPresented: false))
        shell.openJournalOnTwoSides(path: itemReq.path)

        XCTAssertFalse(nav.hasTop, "what was on top must close when item opens journal on two sides")
        try await self.waitUntil {
            restingWebView.url?.path == "/app/import/20261122_140500"
                && keeper.loadState == .loaded
                && !keeper.isCovered
        }
        XCTAssertEqual(Self.webViews(in: window).count, 1)
        XCTAssertTrue(Self.webViews(in: window).first === restingWebView, "resting journal must navigate in place")
        XCTAssertEqual(restingWebView.url?.path, "/app/import/20261122_140500")
    }

    /// Home stays mounted under the open journal. What keeps VoiceOver out is that its whole navigation is
    /// hidden from assistive tech, and a UI test can't show that: its tree lists hidden elements too.
    func testHomeNavigationIsHiddenFromAssistiveTechOnlyWhileTheJournalCoversIt() async throws {
        let cover = HomeCoverState()
        let frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: frame)
        }
        window.frame = frame
        window.rootViewController = UIHostingController(rootView: HomeCoverView(cover: cover))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await self.waitUntil { Self.navigationController(in: window.rootViewController) != nil }
        let navigation = try XCTUnwrap(Self.navigationController(in: window.rootViewController))
        XCTAssertFalse(navigation.view.accessibilityElementsHidden)
        XCTAssertFalse(navigation.navigationBar.accessibilityElementsHidden)

        cover.isCovered = true
        try await self.waitUntil {
            navigation.view.accessibilityElementsHidden && navigation.navigationBar.accessibilityElementsHidden
        }

        cover.isCovered = false
        try await self.waitUntil {
            !navigation.view.accessibilityElementsHidden && !navigation.navigationBar.accessibilityElementsHidden
        }
    }

    func testLocationAndItemDetailViewsDoNotOwnPrivateJournalSheets() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for rel in [
            "Sources/Location/LocationSourceDetailView.swift",
            "Sources/OnThisPhoneItemDetailView.swift",
        ] {
            let source = try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
            XCTAssertFalse(source.contains("InAppJournalView("), "\(rel) must route via PendingJournalOpenState, not mount a private InAppJournalView sheet")
            XCTAssertTrue(source.contains("pendingJournalOpen?.open("), "\(rel) must call pendingJournalOpen?.open(...)")
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(8),
        condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTFail("condition did not hold within \(timeout)")
    }

    private static func webViews(in view: UIView) -> [WKWebView] {
        ((view as? WKWebView).map { [$0] } ?? []) + view.subviews.flatMap(self.webViews(in:))
    }

    private static func navigationController(in controller: UIViewController?) -> UINavigationController? {
        guard let controller else { return nil }
        if let navigation = controller as? UINavigationController { return navigation }
        for child in controller.children {
            if let navigation = self.navigationController(in: child) { return navigation }
        }
        return nil
    }
}

@MainActor
@Observable
private final class HomeCoverState {
    var isCovered = false
}

private struct HomeCoverView: View {
    let cover: HomeCoverState

    var body: some View {
        NavigationStack {
            Text("home")
                .navigationTitle("home")
                .background { NavigationBarAccessibilityHider(hidden: self.cover.isCovered) }
        }
    }
}

@MainActor
@Observable
private final class TwoSidesTestShell {
    var path = "/"
    var openID = UUID()
    let nav: ShellNavModel
    let keeper: JournalPageKeeper
    let reconnect: JournalWebReconnectLocation

    init(nav: ShellNavModel, keeper: JournalPageKeeper, reconnect: JournalWebReconnectLocation) {
        self.nav = nav
        self.keeper = keeper
        self.reconnect = reconnect
    }

    /// Mirrors `RootShellView.openJournal(path:)` on two sides when `nav.journalRests` is true.
    func openJournalOnTwoSides(path: String) {
        if self.nav.journalRests, path == "/" {
            self.nav.goToJournal()
            return
        }
        self.keeper.journalOpened()
        self.path = path
        self.openID = UUID()
        self.nav.noteJournalNavigation()
        self.nav.selectFromDeck(.journal)
    }
}

private struct TwoSidesTestShellView: View {
    let shell: TwoSidesTestShell

    var body: some View {
        InAppJournalView(
            presentation: .detail,
            path: self.shell.path,
            openID: self.shell.openID,
            sharedReconnectLocation: self.shell.reconnect,
            sharedPageKeeper: self.shell.keeper
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
private final class LoadFinishDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false

    func waitForFinish() async throws {
        if self.finished { return }
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        self.finished = true
        self.continuation?.resume()
        self.continuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.finished = true
        self.continuation?.resume(throwing: error)
        self.continuation = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.finished = true
        self.continuation?.resume(throwing: error)
        self.continuation = nil
    }
}
