// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import XCTest
@testable import solstone_swift

/// A new pairing's first setup runs once, also when the app ended after the owner's approval.
@MainActor
final class OwedNewPairingTests: XCTestCase {
    /// One launch of the app on `slot`. `ran` counts the times a source was told of a new pairing.
    @MainActor
    private final class Launch {
        let store: PairingCredentialStore
        let config: AppConfig
        private(set) var ran = 0

        init(_ slot: KeyedPairingSlot, dropPushKey: @escaping @Sendable () throws -> Void = {}) {
            let confirmation = JournalSendConfirmationStore.memory()
            self.store = PairingCredentialStore(
                confirmationStore: confirmation, migrationStore: .memory(),
                loadPairing: { nil }, savePairing: { _ in }, deletePairing: {},
                deletePushKey: dropPushKey, keyedSlot: slot
            )
            self.config = AppConfig(confirmationStore: confirmation, store: self.store)
            self.store.registerOnNewPairing { [weak self] in self?.ran += 1 }
        }

        /// What the app does once its sources have registered.
        func start() { self.config.finishOwedNewPairing() }
    }

    func testAnApprovalTheAppEndedAfterIsTakenUpOnceByTheNextLaunch() throws {
        for confirm in [false, true] {
            let (_, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot(confirm: confirm)
            let first = Launch(slot)
            XCTAssertTrue(first.config.isPaired)
            XCTAssertEqual(first.ran, 0, "not before the sources have registered")
            first.start()
            XCTAssertEqual(first.ran, 1)
            first.start()
            first.config.retrySettleIfNeeded()
            XCTAssertEqual(first.ran, 1)

            let second = Launch(slot)
            second.start()
            second.config.retrySettleIfNeeded()
            XCTAssertEqual(second.ran, 0)
        }
    }

    /// The glow library starts listening at its first use, which can come after the launch took the pairing up.
    func testTheGlowLibraryIsToldOfAPairingTakenUpBeforeItsFirstUse() throws {
        let (_, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot(confirm: true)
        let launch = Launch(slot)
        launch.config.glow = GlowLibrary(clearCached: {})
        var cleared = 0
        launch.config.glow.onTypedWordsCleared = { cleared += 1 }
        launch.start()
        XCTAssertGreaterThan(cleared, 0)
        let clearedOnce = cleared
        launch.start()
        XCTAssertEqual(cleared, clearedOnce, "only for a pairing it hasn't heard of")
    }

    func testAPairingAdoptedOnThePairingScreenRunsThemOnce() throws {
        for takenUpFirst in [false, true] {
            let (_, slot, approved, _) = try KeyedPhase2Tests.makeConfirmedSlot(confirm: false)
            let launch = Launch(slot)
            if takenUpFirst { launch.start() }
            launch.config.beginKeyedPairingWork()
            launch.start()
            launch.config.retrySettleIfNeeded()
            XCTAssertEqual(launch.ran, takenUpFirst ? 1 : 0, "the pairing screen adopts it itself")
            let confirmed = try slot.change(approved, .trafficOK)
            _ = try launch.config.adoptKeyedPairing(confirmed, isNewPairing: true)
            launch.config.endKeyedPairingWork()
            XCTAssertEqual(launch.ran, 1)
            launch.config.retrySettleIfNeeded()
            _ = try launch.config.adoptKeyedPairing(confirmed, isNewPairing: true)
            XCTAssertEqual(launch.ran, 1)
            let next = Launch(slot)
            next.start()
            XCTAssertEqual(next.ran, 0)
        }
    }

    /// Every pairing made before the slot kept this. Nothing is done to those on a launch.
    func testAPairingFromAnEarlierVersionIsLeftAlone() throws {
        for confirm in [false, true] {
            let (items, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot(confirm: confirm)
            try Self.forgetOwed(items)
            let launch = Launch(slot)
            XCTAssertTrue(launch.config.isPaired)
            launch.start()
            launch.config.retrySettleIfNeeded()
            XCTAssertEqual(launch.ran, 0)
            // On the pairing screen it is still a new pairing.
            _ = try launch.config.adoptKeyedPairing(slot.current(), isNewPairing: true)
            XCTAssertEqual(launch.ran, 1)
        }
    }

    func testAPairingThatCannotBeReadAtLaunchIsTakenUpLater() throws {
        for confirm in [false, true] {
            // Not at all, and only once its steps are looked up.
            for pairingWasRead in [false, true] {
                let (items, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot(confirm: confirm)
                items.state.withLock { $0.failsReads = !pairingWasRead }
                let launch = Launch(slot)
                XCTAssertEqual(launch.config.isPaired, pairingWasRead)
                items.state.withLock { $0.failsReads = true }
                launch.start()
                XCTAssertEqual(launch.ran, 0)
                items.state.withLock { $0.failsReads = false }
                launch.config.retrySettleIfNeeded()
                XCTAssertTrue(launch.config.isPaired)
                XCTAssertEqual(launch.ran, 1, "confirmed \(confirm), read \(pairingWasRead)")
                launch.config.retrySettleIfNeeded()
                XCTAssertEqual(launch.ran, 1)
            }
        }
    }

    /// One journal is forgotten and the next is approved, its first check fails, and the owner goes back. When the app
    /// comes back to the front, it has the new journal, and doesn't say that there is none.
    func testAJournalApprovedAfterForgettingAnotherIsTakenUpWhenTheAppComesBack() throws {
        let (_, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot()
        let launch = Launch(slot)
        launch.start()
        XCTAssertEqual(launch.ran, 1)
        XCTAssertTrue(launch.config.clearPairing())
        XCTAssertFalse(launch.config.isPaired)

        launch.config.beginKeyedPairingWork()
        try KeyedPhase2Tests.approveNext(on: slot)
        launch.config.retrySettleIfNeeded()
        XCTAssertFalse(launch.config.isPaired, "the pairing screen is still at it")
        launch.config.endKeyedPairingWork()
        launch.config.retrySettleIfNeeded()

        XCTAssertNotNil(launch.store.snapshot().pairing)
        XCTAssertTrue(launch.config.isPaired, "the store and the app agree")
        XCTAssertEqual(launch.ran, 2)
        launch.config.retrySettleIfNeeded()
        XCTAssertEqual(launch.ran, 2)
        let next = Launch(slot)
        next.start()
        XCTAssertEqual(next.ran, 0)
    }

    /// The store and the app each keep what is paired. A pairing the store finds later reaches the app too.
    func testAPairingFoundAfterLaunchIsTakenUp() throws {
        let (items, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot(confirm: false)
        let rows = items.state.withLock { state in
            defer { state.rows = [:] }
            return state.rows
        }
        let launch = Launch(slot)
        launch.start()
        XCTAssertFalse(launch.config.isPaired)
        items.state.withLock { $0.rows = rows }
        launch.config.retrySettleIfNeeded()
        XCTAssertNotNil(launch.store.snapshot().pairing)
        XCTAssertTrue(launch.config.isPaired, "the store and the app agree")
        XCTAssertEqual(launch.ran, 1)
        launch.config.retrySettleIfNeeded()
        XCTAssertEqual(launch.ran, 1)
    }

    func testAStepThatFailsIsTriedAgain() throws {
        for confirm in [false, true] {
            let (_, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot(confirm: confirm)
            let fails = OSAllocatedUnfairLock(initialState: true)
            let launch = Launch(slot, dropPushKey: { if fails.withLock({ $0 }) { throw KeyedStorageError.unavailable } })
            launch.start()
            XCTAssertEqual(launch.ran, 0)
            fails.withLock { $0 = false }
            launch.config.retrySettleIfNeeded()
            XCTAssertEqual(launch.ran, 1)
        }
    }

    func testStepsThatRanAreNotRunAgainWhenTheSlotCouldNotBeTold() throws {
        let (items, slot, _, _) = try KeyedPhase2Tests.makeConfirmedSlot()
        let pairing = try slot.current()
        let launch = Launch(slot)
        items.fail(after: 0)
        launch.start()
        XCTAssertEqual(launch.ran, 1)
        XCTAssertTrue(slot.isRevisionActive(pairing), "a note that couldn't be saved doesn't stop the sending")
        launch.config.retrySettleIfNeeded()
        XCTAssertEqual(launch.ran, 1)
        items.fail(after: nil)
        launch.config.retrySettleIfNeeded()
        XCTAssertEqual(launch.ran, 1)
        let next = Launch(slot)
        next.start()
        XCTAssertEqual(next.ran, 0, "the slot was told once it could be")
    }

    /// The slot as an earlier version wrote it.
    private static func forgetOwed(_ items: Phase2SlotItems) throws {
        try items.state.withLock { state in
            let row = try XCTUnwrap(state.rows[.device])
            var stored = try XCTUnwrap(PropertyListSerialization.propertyList(from: row, format: nil) as? [String: Any])
            XCTAssertNotNil(stored.removeValue(forKey: "newPairingOwed"))
            state.rows[.device] = try PropertyListSerialization.data(fromPropertyList: stored, format: .binary, options: 0)
        }
    }
}
