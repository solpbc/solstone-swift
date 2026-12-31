// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import BackgroundTasks
import XCTest

nonisolated final class FinishSyncingCoordinatorTests: XCTestCase {
    @MainActor
    func testCardStateTruthTableAndThresholds() async {
        // Unpaired / disconnected / stalled / sustaining / incapable / BAR off / awaiting mark -> hidden
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: false, isConnected: true, isSustaining: false, isCapable: true,
                backlog: FinishSyncingCoordinator.backlogThreshold, isFinishing: false,
                lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .hidden
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: false, isSustaining: false, isCapable: true,
                backlog: FinishSyncingCoordinator.backlogThreshold, isFinishing: false,
                lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .hidden
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isStalled: true, isSustaining: false, isCapable: true,
                backlog: FinishSyncingCoordinator.backlogThreshold, isFinishing: false,
                lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .hidden
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: true, isCapable: true,
                backlog: FinishSyncingCoordinator.backlogThreshold, isFinishing: false,
                lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .hidden
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: false,
                backlog: FinishSyncingCoordinator.backlogThreshold, isFinishing: false,
                lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .hidden
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                isBackgroundRefreshAvailable: false,
                backlog: FinishSyncingCoordinator.backlogThreshold,
                sendableBytes: FinishSyncingCoordinator.byteThreshold * 2,
                hasLargeImport: true,
                isFinishing: false, lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .hidden
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: FinishSyncingCoordinator.backlogThreshold, isFinishing: false,
                lastOutcome: nil, awaitingMarkConfirmation: true
            ),
            .hidden
        )

        // Below both thresholds -> hidden
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: FinishSyncingCoordinator.backlogThreshold - 1,
                sendableBytes: FinishSyncingCoordinator.byteThreshold - 1,
                hasLargeImport: false,
                isFinishing: false, lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .hidden
        )

        // Byte threshold (16 MiB) with 1 item -> idle
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: 1,
                sendableBytes: FinishSyncingCoordinator.byteThreshold,
                hasLargeImport: false,
                isFinishing: false, lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .idle
        )

        // Item threshold (25 items) with small bytes -> idle
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: FinishSyncingCoordinator.backlogThreshold,
                sendableBytes: 100 * 1024,
                hasLargeImport: false,
                isFinishing: false, lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .idle
        )

        // Large import candidate -> idle
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: 1, sendableBytes: 0, hasLargeImport: true,
                isFinishing: false, lastOutcome: nil, awaitingMarkConfirmation: false
            ),
            .idle
        )

        // Active / outcome states surface regardless of threshold
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: false, isConnected: false, isSustaining: false, isCapable: true,
                backlog: 0, isFinishing: true, lastOutcome: nil, awaitingMarkConfirmation: true
            ),
            .inProgress
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: 0, isFinishing: false, lastOutcome: .completed, awaitingMarkConfirmation: true
            ),
            .completed
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: 0, isFinishing: false, lastOutcome: .paused, awaitingMarkConfirmation: true
            ),
            .paused
        )

        // Post-tap `.unavailable` replaces `.idle` only while above threshold & paired/connected;
        // once backlog drains below threshold or device unpairs, it hides cleanly.
        let reason = SourceVocabulary.finishSyncingUnavailableNotPermitted
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: 1, sendableBytes: FinishSyncingCoordinator.byteThreshold,
                isFinishing: false, lastOutcome: nil,
                availability: .unavailable(reason: reason),
                awaitingMarkConfirmation: false
            ),
            .unavailable(reason: reason)
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: 0, sendableBytes: 0,
                isFinishing: false, lastOutcome: nil,
                availability: .unavailable(reason: reason),
                awaitingMarkConfirmation: false
            ),
            .hidden
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: false, isConnected: true, isSustaining: false, isCapable: true,
                backlog: 30, sendableBytes: FinishSyncingCoordinator.byteThreshold,
                isFinishing: false, lastOutcome: nil,
                availability: .unavailable(reason: reason),
                awaitingMarkConfirmation: false
            ),
            .hidden
        )
    }

    @MainActor
    func testThresholdAndProgressDenominatorUseProvidedTotals() async {
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: 5, isFinishing: false, lastOutcome: nil, itemThreshold: 5,
                awaitingMarkConfirmation: false
            ),
            .idle
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.cardState(
                isPaired: true, isConnected: true, isSustaining: false, isCapable: true,
                backlog: 4, isFinishing: false, lastOutcome: nil, itemThreshold: 5,
                awaitingMarkConfirmation: false
            ),
            .hidden
        )

        let totals = FinishSyncingTotalsBox(failed: 3, pending: 4)
        let handle = SpyFinishSyncingTaskHandle()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                totals.failed = 0
                totals.pending = 0
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            scheduling: SpyFinishSyncingScheduling(),
            clock: MockObserverClock()
        )

        await coordinator.runTask(handle)

        XCTAssertEqual(handle.progressTotal, 7)
        XCTAssertEqual(handle.completedSuccess, true)
    }

    @MainActor
    func testProgressMappingUsesRealTotalsDeltas() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 10)
        let counters = FinishSyncingCountersBox()
        let handle = SpyFinishSyncingTaskHandle()
        let clock = MockObserverClock()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                counters.driveCount += 1
                if counters.driveCount == 1 {
                    totals.pending = 6
                } else {
                    totals.pending = 0
                }
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {
                counters.disconnectCount += 1
            },
            scheduling: SpyFinishSyncingScheduling(),
            clock: clock,
            settleInterval: .milliseconds(1)
        )

        let runTask = Task {
            await coordinator.runTask(handle)
        }
        await self.drain(until: {
            counters.driveCount == 1 && self.pendingSleeperCount(in: clock) == 1
        })
        XCTAssertEqual(handle.completedHistory, [0, 4])

        clock.advance(by: 1)
        await runTask.value

        XCTAssertEqual(counters.driveCount, 2)
        XCTAssertEqual(counters.disconnectCount, 1)
        XCTAssertEqual(handle.completedHistory, [0, 4, 10])
        XCTAssertEqual(handle.completedSuccess, true)
    }

    @MainActor
    func testByteProgressIsMonotonicNeverClaims100WhileItemsRemainAndResetsStallWithZeroInFlight() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 2)
        let bytes = FinishSyncingByteBox(totalBytes: 20_000_000, remainingBytes: 20_000_000, isChecking: false)
        let counters = FinishSyncingCountersBox()
        let handle = SpyFinishSyncingTaskHandle()
        let clock = MockObserverClock()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            byteProgress: { bytes.snapshot },
            inFlight: { 0 }, // Explicitly 0 to prove byte progress resets stalledRounds without inFlight vacuity!
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                counters.driveCount += 1
                switch counters.driveCount {
                case 1:
                    // Item count still 2, bytes advance by 5 MB
                    bytes.remainingBytes = 15_000_000
                case 2:
                    // Simulate a transient retry where remainingBytes temporarily jumps back to 17 MB -> progress must NOT regress!
                    bytes.remainingBytes = 17_000_000
                case 3:
                    // Near-complete bytes while 1 item still unconfirmed -> must clamp strictly < total!
                    totals.pending = 1
                    bytes.remainingBytes = 0
                    bytes.isChecking = true
                default:
                    totals.pending = 0
                    bytes.remainingBytes = 0
                    bytes.isChecking = false
                }
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: { counters.disconnectCount += 1 },
            scheduling: SpyFinishSyncingScheduling(),
            clock: clock,
            settleInterval: .milliseconds(1)
        )

        let runTask = Task {
            await coordinator.runTask(handle)
        }
        for round in 1...3 {
            await self.drain(until: {
                counters.driveCount == round && self.pendingSleeperCount(in: clock) == 1
            })
            if round == 3 {
                // While item is unconfirmed, completed must be strictly less than total
                let total = try? XCTUnwrap(handle.progressTotal)
                let lastCompleted = try? XCTUnwrap(handle.completedHistory.last)
                XCTAssertNotNil(total)
                XCTAssertNotNil(lastCompleted)
                if let total, let lastCompleted {
                    XCTAssertLessThan(lastCompleted, total, "must never claim 100% while items remain")
                }
                XCTAssertEqual(handle.titleUpdates.last?.subtitle, SourceVocabulary.finishSyncingSystemChecking)
            }
            clock.advance(by: 1)
        }
        await runTask.value

        XCTAssertEqual(counters.driveCount, 4)
        XCTAssertEqual(handle.completedSuccess, true)
        XCTAssertEqual(coordinator.lastOutcome, .completed)
        XCTAssertEqual(handle.completedHistory.last, handle.progressTotal)
        // Strict monotonicity across every progress callback (including the retry jump-back on round 2)
        for pair in zip(handle.completedHistory, handle.completedHistory.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.1, pair.0, "NSProgress must be monotonic")
        }
    }

    /// All that can be sent was. It doesn't say so while this device keeps something else, and says it after that.
    @MainActor
    func testARunIsNotCalledFinishedWhileSomethingIsKept() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 1)
        let handle = SpyFinishSyncingTaskHandle()
        var keepsMore = true
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { totals.pending = 0 },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            keepsMore: { keepsMore },
            scheduling: SpyFinishSyncingScheduling(),
            clock: MockObserverClock()
        )

        await coordinator.runTask(handle)

        XCTAssertEqual(handle.completedSuccess, true)
        XCTAssertNil(coordinator.lastOutcome)
        XCTAssertFalse(handle.titleUpdates.contains {
            $0.title == SourceVocabulary.finishSyncingSystemDoneTitle || $0.subtitle == SourceVocabulary.finishSyncingSystemDoneSubtitle
        })
        totals.pending = 1
        keepsMore = false
        XCTAssertNil(coordinator.lastOutcome)
        totals.pending = 0
        totals.failed = 1
        XCTAssertNil(coordinator.lastOutcome)
        totals.failed = 0
        XCTAssertEqual(coordinator.lastOutcome, .completed)
    }

    @MainActor
    func testCompletionSetsSuccessOutcomeAndDoneTitle() async {
        let totals = FinishSyncingTotalsBox(failed: 1, pending: 1)
        let handle = SpyFinishSyncingTaskHandle()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                totals.failed = 0
                totals.pending = 0
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            scheduling: SpyFinishSyncingScheduling(),
            clock: MockObserverClock()
        )

        await coordinator.runTask(handle)

        XCTAssertEqual(handle.completedSuccess, true)
        XCTAssertEqual(coordinator.lastOutcome, .completed)
        XCTAssertEqual(handle.titleUpdates.last?.title, SourceVocabulary.finishSyncingSystemDoneTitle)
        XCTAssertEqual(handle.titleUpdates.last?.subtitle, SourceVocabulary.finishSyncingSystemDoneSubtitle)
    }

    @MainActor
    func testBlockedFolderDoesNotHideAnotherUploadFromFinishSyncing() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let h = self.makeTransferCutoverHarness(rootURL: root.appendingPathComponent("transfer"))
        let uploader = MobileSegmentUploader(
            transferEngine: h.engine,
            store: MobileSegmentStore(rootURL: root.appendingPathComponent("mobile")),
            clock: MockObserverClock()
        )
        let mobile = MobileSegmentTransferHolder(transferEngine: h.engine, mirror: h.mirror, uploader: uploader)
        let share = ShareTransferHolder(
            transferEngine: h.engine, mirror: h.mirror,
            store: ShareImportStore(cacheRootURL: root.appendingPathComponent("share"))
        )
        for blocked in [1, 0] {
            let glow = FinishSyncingTotalsBox(failed: 0, pending: 1)
            let handle = SpyFinishSyncingTaskHandle()
            let coordinator = FinishSyncingCoordinator(
                totals: {
                    sendableUploadTotals(
                        mobileSegment: mobile, watch: h.watch, share: share,
                        foldersPending: blocked, foldersUnsendable: blocked, glowPending: glow.pending
                    )
                },
                heldTotals: {
                    uploadTotals(
                        mobileSegment: mobile, watch: h.watch, share: share,
                        foldersPending: blocked, glowPending: glow.pending
                    )
                },
                inFlight: { 0 },
                backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
                drive: { glow.pending = 0 },
                setPacingMode: { _ in },
                isConnected: { true },
                disconnect: {},
                scheduling: SpyFinishSyncingScheduling(),
                clock: MockObserverClock()
            )
            XCTAssertEqual(coordinator.liveSendableTotals().pending, 1)
            await coordinator.runTask(handle)
            XCTAssertEqual(glow.pending, 0)
            XCTAssertEqual(coordinator.lastOutcome, blocked == 1 ? .paused : .completed)
        }
    }

    /// A run whose items the journal turns away has nothing left to send, but they are still on
    /// this device: it stops as `.paused` and never reads as finished.
    @MainActor
    func testARunWhoseItemsAreTurnedAwayIsNotDone() async {
        let sendable = FinishSyncingTotalsBox(failed: 0, pending: 40)
        let held = FinishSyncingTotalsBox(failed: 0, pending: 40)
        let handle = SpyFinishSyncingTaskHandle()
        var pausedHookCount = 0
        let coordinator = FinishSyncingCoordinator(
            totals: { sendable.snapshot },
            heldTotals: { held.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                sendable.pending = 0
                held.pending = 0
                held.failed = 40
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            onPausedWithBacklog: { pausedHookCount += 1 },
            scheduling: SpyFinishSyncingScheduling(),
            clock: MockObserverClock()
        )

        await coordinator.runTask(handle)

        XCTAssertEqual(handle.completedSuccess, false)
        XCTAssertEqual(coordinator.lastOutcome, .paused)
        XCTAssertEqual(pausedHookCount, 1)
        XCTAssertEqual(handle.titleUpdates.last?.title, SourceVocabulary.finishSyncingSystemPausedTitle)
        XCTAssertNotEqual(handle.titleUpdates.last?.title, SourceVocabulary.finishSyncingSystemDoneTitle)
    }

    @MainActor
    func testNoForwardProgressGivesOneSettleGraceThenPauses() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 3)
        let counters = FinishSyncingCountersBox()
        let handle = SpyFinishSyncingTaskHandle()
        let clock = MockObserverClock()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                counters.driveCount += 1
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {
                counters.disconnectCount += 1
            },
            scheduling: SpyFinishSyncingScheduling(),
            clock: clock,
            settleInterval: .milliseconds(1)
        )

        let runTask = Task {
            await coordinator.runTask(handle)
        }
        await self.drain(until: {
            counters.driveCount == 1 && self.pendingSleeperCount(in: clock) == 1
        })
        XCTAssertEqual(counters.disconnectCount, 0)
        XCTAssertNil(handle.completedSuccess)
        XCTAssertNil(coordinator.lastOutcome)

        clock.advance(by: 1)
        await runTask.value

        XCTAssertEqual(counters.driveCount, 2)
        XCTAssertEqual(counters.disconnectCount, 1)
        XCTAssertEqual(handle.completedSuccess, false)
        XCTAssertEqual(coordinator.lastOutcome, .paused)
        XCTAssertEqual(totals.snapshot.failed, 0)
        XCTAssertEqual(totals.snapshot.pending, 3)
        XCTAssertEqual(handle.titleUpdates.last?.title, SourceVocabulary.finishSyncingSystemPausedTitle)
    }

    @MainActor
    func testBackoffOnLiveEndpointKeepsTaskRunningInsteadOfInterrupting() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 3)
        let backoff = FinishSyncingBackoffBox(backoffPendingCount: 1, endpointHeld: false)
        let counters = FinishSyncingCountersBox()
        let handle = SpyFinishSyncingTaskHandle()
        let clock = MockObserverClock()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { backoff.snapshot },
            drive: {
                counters.driveCount += 1
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {
                counters.disconnectCount += 1
            },
            scheduling: SpyFinishSyncingScheduling(),
            clock: clock,
            settleInterval: .milliseconds(1)
        )

        let runTask = Task {
            await coordinator.runTask(handle)
        }
        await self.drain(until: {
            counters.driveCount == 1 && clock.pendingSleeperCount == 1
        })
        XCTAssertNil(handle.completedSuccess)
        XCTAssertNil(coordinator.lastOutcome)

        clock.advance(by: 1)
        await self.drain(until: {
            counters.driveCount == 2 && clock.pendingSleeperCount == 1
        })
        XCTAssertNil(handle.completedSuccess)
        XCTAssertNil(coordinator.lastOutcome)

        totals.pending = 0
        clock.advance(by: 1)
        await runTask.value

        XCTAssertEqual(counters.driveCount, 3)
        XCTAssertEqual(counters.disconnectCount, 1)
        XCTAssertEqual(handle.completedSuccess, true)
        XCTAssertEqual(coordinator.lastOutcome, .completed)
    }

    @MainActor
    func testInFlightNoProgressKeepsTaskRunningUntilTotalsDrain() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 3)
        let inFlight = FinishSyncingInFlightBox(1)
        let counters = FinishSyncingCountersBox()
        let handle = SpyFinishSyncingTaskHandle()
        let clock = MockObserverClock()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { inFlight.value },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                counters.driveCount += 1
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {
                counters.disconnectCount += 1
            },
            scheduling: SpyFinishSyncingScheduling(),
            clock: clock,
            settleInterval: .milliseconds(1)
        )

        let runTask = Task {
            await coordinator.runTask(handle)
        }
        await self.drain(until: {
            counters.driveCount == 1 && self.pendingSleeperCount(in: clock) == 1
        })
        XCTAssertEqual(counters.disconnectCount, 0)
        XCTAssertNil(handle.completedSuccess)
        XCTAssertNil(coordinator.lastOutcome)

        clock.advance(by: 1)
        await self.drain(until: {
            counters.driveCount == 2 && self.pendingSleeperCount(in: clock) == 1
        })
        XCTAssertEqual(counters.disconnectCount, 0)
        XCTAssertNil(handle.completedSuccess)
        XCTAssertNil(coordinator.lastOutcome)

        inFlight.value = 0
        totals.pending = 0
        clock.advance(by: 1)
        await runTask.value

        XCTAssertEqual(counters.driveCount, 3)
        XCTAssertEqual(counters.disconnectCount, 1)
        XCTAssertEqual(handle.completedSuccess, true)
        XCTAssertEqual(coordinator.lastOutcome, .completed)
    }

    @MainActor
    func testForegroundCompletionAndExpirationNeverDisconnect() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 1)
        var disconnects = 0
        let foregroundCoordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { totals.pending = 0 },
            setPacingMode: { _ in },
            isConnected: { true },
            shouldDisconnectOnExit: { false },
            disconnect: { disconnects += 1 },
            scheduling: SpyFinishSyncingScheduling(),
            clock: MockObserverClock()
        )

        let doneHandle = SpyFinishSyncingTaskHandle()
        await foregroundCoordinator.runTask(doneHandle)
        XCTAssertEqual(doneHandle.completedSuccess, true)
        XCTAssertEqual(disconnects, 0, "completing while foregrounded must not disconnect the tunnel")

        totals.pending = 2
        let expireHandle = SpyFinishSyncingTaskHandle()
        let expiringCoordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { expireHandle.fireExpiration() },
            setPacingMode: { _ in },
            isConnected: { true },
            shouldDisconnectOnExit: { false },
            disconnect: { disconnects += 1 },
            scheduling: SpyFinishSyncingScheduling(),
            clock: MockObserverClock()
        )
        await expiringCoordinator.runTask(expireHandle)
        XCTAssertEqual(expireHandle.completedSuccess, false)
        XCTAssertEqual(disconnects, 0, "expiring while foregrounded must not disconnect the tunnel")

        // Control: backgrounded unsustained exit disconnects once.
        totals.pending = 1
        let bgCoordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { totals.pending = 0 },
            setPacingMode: { _ in },
            isConnected: { true },
            shouldDisconnectOnExit: { true },
            disconnect: { disconnects += 1 },
            scheduling: SpyFinishSyncingScheduling(),
            clock: MockObserverClock()
        )
        await bgCoordinator.runTask(SpyFinishSyncingTaskHandle())
        XCTAssertEqual(disconnects, 1)
    }

    @MainActor
    func testReconnectGraceRecoversWithinWindowAndRestoresActiveTitleImmediately() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 2)
        let bytes = FinishSyncingByteBox(totalBytes: 20_000_000, remainingBytes: 12_000_000, isChecking: false)
        var connected = true
        var driveCalls = 0
        let clock = MockObserverClock()
        let handle = SpyFinishSyncingTaskHandle()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            byteProgress: { bytes.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                driveCalls += 1
                if driveCalls == 1 {
                    // Drop connection right after round 1
                    connected = false
                } else {
                    // On recovery round 2, verify active title was ALREADY restored before drive completes
                    XCTAssertEqual(
                        handle.titleUpdates.last?.title,
                        SourceVocabulary.finishSyncingSystemTitle,
                        "reconnecting must flip title back to active before next byte chunk arrives"
                    )
                    totals.pending = 0
                    bytes.remainingBytes = 0
                }
            },
            setPacingMode: { _ in },
            isConnected: { connected },
            disconnect: {},
            scheduling: SpyFinishSyncingScheduling(),
            clock: clock,
            settleInterval: .seconds(2),
            reconnectGraceTimeout: 30
        )

        let runTask = Task {
            await coordinator.runTask(handle)
        }
        // Round 1 completes -> sleeps 2s -> sees disconnected -> sets paused title -> sleeps 2s
        await self.drain(until: { driveCalls == 1 && clock.pendingSleeperCount == 1 })
        clock.advance(by: 2)
        await self.drain(until: {
            handle.titleUpdates.last?.title == SourceVocabulary.finishSyncingSystemPausedTitle
                && clock.pendingSleeperCount == 1
        })
        XCTAssertNil(handle.completedSuccess)

        // Advance 10s (still well inside 30s grace), reconnect!
        connected = true
        clock.advance(by: 10)
        await runTask.value

        XCTAssertEqual(driveCalls, 2)
        XCTAssertEqual(handle.completedSuccess, true)
        XCTAssertEqual(coordinator.lastOutcome, .completed)
    }

    @MainActor
    func testProlongedDisconnectPastGraceAwaitsOnPausedWithBacklogBeforeCompletingTask() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 3)
        let clock = MockObserverClock()
        let handle = SpyFinishSyncingTaskHandle()
        var order: [String] = []
        handle.onComplete = { _ in order.append("complete") }
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { false },
            disconnect: {},
            onPausedWithBacklog: {
                await Task.yield()
                order.append("reschedule")
            },
            scheduling: SpyFinishSyncingScheduling(),
            clock: clock,
            settleInterval: .seconds(2),
            reconnectGraceTimeout: 30
        )

        let runTask = Task {
            await coordinator.runTask(handle)
        }
        await self.drain(until: { clock.pendingSleeperCount == 1 })
        clock.advance(by: 15)
        await self.drain(until: { clock.pendingSleeperCount == 1 })
        XCTAssertNil(handle.completedSuccess, "must stay inside reconnect grace at 15s")

        clock.advance(by: 16)
        await runTask.value

        XCTAssertEqual(handle.completedSuccess, false)
        XCTAssertEqual(coordinator.lastOutcome, .paused)
        XCTAssertEqual(order, ["reschedule", "complete"], "BGProcessing reschedule must finish before task completion")
    }

    @MainActor
    func testExpirationCancelsBlockingDriveAndSettleSleepPromptly() async {
        // 1. Expiration cancels a blocking drive() task
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 2)
        let driveHandle = SpyFinishSyncingTaskHandle()
        var driveStarted = false
        var driveSawCancellation = false
        let driveCoordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                driveStarted = true
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    driveSawCancellation = Task.isCancelled
                }
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            scheduling: SpyFinishSyncingScheduling(),
            clock: SystemObserverClock(),
            settleInterval: .seconds(2)
        )

        let driveStart = ContinuousClock.now
        let driveRun = Task { await driveCoordinator.runTask(driveHandle) }
        await self.drain(until: { driveStarted })
        driveHandle.fireExpiration()
        await driveRun.value
        XCTAssertTrue(driveSawCancellation, "expirationHandler must cancel activeDriveTask")
        XCTAssertLessThan(ContinuousClock.now - driveStart, .milliseconds(500))
        XCTAssertEqual(driveHandle.completedSuccess, false)

        // 2. Expiration cancels a real 2s settle sleep promptly (< 200ms)
        let sleepHandle = SpyFinishSyncingTaskHandle()
        var sleepDriveCount = 0
        let sleepCoordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 1 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { sleepDriveCount += 1 },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            scheduling: SpyFinishSyncingScheduling(),
            clock: SystemObserverClock(),
            settleInterval: .seconds(2)
        )

        let sleepRun = Task { await sleepCoordinator.runTask(sleepHandle) }
        await self.drain(until: { sleepDriveCount == 1 })
        try? await Task.sleep(for: .milliseconds(20))
        let expireAt = ContinuousClock.now
        sleepHandle.fireExpiration()
        await sleepRun.value
        XCTAssertLessThan(ContinuousClock.now - expireAt, .milliseconds(200), "expirationHandler must cancel settle sleep immediately")
        XCTAssertEqual(sleepHandle.completedSuccess, false)
    }

    @MainActor
    func testPacingModeRestoresOnCompletionAndExpirationPaths() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 1)
        let modes = FinishSyncingPacingModeBox()
        let handle = SpyFinishSyncingTaskHandle()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { totals.pending = 0 },
            setPacingMode: { modes.append($0) },
            isConnected: { true },
            disconnect: {},
            scheduling: SpyFinishSyncingScheduling(),
            clock: MockObserverClock()
        )
        await coordinator.runTask(handle)
        XCTAssertEqual(modes.values, [.finishSyncing, .normal])
        XCTAssertEqual(handle.completedSuccess, true)

        let expTotals = FinishSyncingTotalsBox(failed: 1, pending: 2)
        let expModes = FinishSyncingPacingModeBox()
        let expHandle = SpyFinishSyncingTaskHandle()
        let expCoordinator = FinishSyncingCoordinator(
            totals: { expTotals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { expHandle.fireExpiration() },
            setPacingMode: { expModes.append($0) },
            isConnected: { true },
            disconnect: {},
            scheduling: SpyFinishSyncingScheduling(),
            clock: MockObserverClock()
        )
        await expCoordinator.runTask(expHandle)
        XCTAssertEqual(expModes.values, [.finishSyncing, .normal])
        XCTAssertEqual(expHandle.completedSuccess, false)
        XCTAssertEqual(expCoordinator.lastOutcome, .paused)
        XCTAssertEqual(expTotals.snapshot.failed, 1)
        XCTAssertEqual(expTotals.snapshot.pending, 2)
    }

    @MainActor
    func testAvailabilityHonestyBarPrecheckAndRecovery() async {
        // BAR disabled prevents BGTaskScheduler submission completely
        let barOffScheduling = SpyFinishSyncingScheduling()
        let barOffCoordinator = FinishSyncingCoordinator(
            totals: { (0, 30) },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { false },
            scheduling: barOffScheduling,
            clock: MockObserverClock()
        )
        XCTAssertNil(barOffCoordinator.submit())
        XCTAssertNil(barOffScheduling.registerIdentifier)
        XCTAssertNil(barOffScheduling.submitIdentifier)

        // Registration failure surfaces .unavailable(notPermitted)
        let failedScheduling = SpyFinishSyncingScheduling()
        failedScheduling.registerReturn = false
        let registrationCoordinator = FinishSyncingCoordinator(
            totals: { (0, 0) },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: failedScheduling,
            clock: MockObserverClock()
        )
        await registrationCoordinator.submit()?.value
        XCTAssertFalse(registrationCoordinator.isFinishing)
        XCTAssertEqual(
            registrationCoordinator.availability,
            .unavailable(reason: SourceVocabulary.finishSyncingUnavailableNotPermitted)
        )
        XCTAssertNil(failedScheduling.submitIdentifier)

        // Submit failure surfaces .unavailable(fallback), and recovers via refreshAvailability() or dismissOutcome()
        let submitScheduling = SpyFinishSyncingScheduling()
        submitScheduling.submitError = GenericFinishSyncingSubmitError()
        let submitCoordinator = FinishSyncingCoordinator(
            totals: { (0, 1) },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: submitScheduling,
            clock: MockObserverClock()
        )
        await submitCoordinator.submit()?.value
        XCTAssertEqual(
            submitCoordinator.availability,
            .unavailable(reason: SourceVocabulary.finishSyncingUnavailableFallback)
        )
        submitCoordinator.dismissOutcome()
        XCTAssertEqual(submitCoordinator.availability, .ready)

        await submitCoordinator.submit()?.value
        XCTAssertNotEqual(submitCoordinator.availability, .ready)
        submitCoordinator.refreshAvailability()
        XCTAssertEqual(submitCoordinator.availability, .ready)

        XCTAssertEqual(
            FinishSyncingCoordinator.unavailableReason(for: .unavailable),
            SourceVocabulary.finishSyncingUnavailableUnavailable
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.unavailableReason(for: .notPermitted),
            SourceVocabulary.finishSyncingUnavailableNotPermitted
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.unavailableReason(for: .tooManyPendingTaskRequests),
            SourceVocabulary.finishSyncingUnavailableTooManyPending
        )
        XCTAssertEqual(
            FinishSyncingCoordinator.unavailableReason(for: .immediateRunIneligible),
            SourceVocabulary.finishSyncingUnavailableImmediateIneligible
        )
    }

    @MainActor
    func testAutoStartForUserActionDegradesSilentlyAndPromotesActiveRunAndImportPolicyScoping() async {
        // 1. Auto-start degrades silently on scheduler rejection (stays .ready, clears activeRunIncludesImport)
        let failingScheduling = SpyFinishSyncingScheduling()
        failingScheduling.submitError = GenericFinishSyncingSubmitError()
        let coordinator = FinishSyncingCoordinator(
            totals: { (0, 1) },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: failingScheduling,
            clock: MockObserverClock()
        )
        await coordinator.submitAutoForUserAction(includesImport: true)?.value
        XCTAssertEqual(coordinator.availability, .ready)
        XCTAssertFalse(coordinator.isFinishing)
        XCTAssertFalse(coordinator.activeRunIncludesImport)

        // 2. When a non-import run is already finishing, submitAutoForUserAction promotes activeRunIncludesImport
        let activeScheduling = SpyFinishSyncingScheduling()
        let activeCoordinator = FinishSyncingCoordinator(
            totals: { (0, 30) },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: activeScheduling,
            clock: MockObserverClock()
        )
        await activeCoordinator.submit(includesImport: false)?.value
        XCTAssertTrue(activeCoordinator.isFinishing)
        XCTAssertFalse(activeCoordinator.activeRunIncludesImport)
        XCTAssertNil(activeCoordinator.submitAutoForUserAction(includesImport: true))
        XCTAssertTrue(activeCoordinator.activeRunIncludesImport)

        // 3. Import-scoped policy: 1 KB import next to 20 MiB passive audio neither shows .idle nor auto-submits
        XCTAssertEqual(
            ImportBackgroundSyncPolicy.cardState(
                isPaired: true, isConnected: true, isStalled: false, isSustaining: false,
                isCapable: true, isBackgroundRefreshAvailable: true,
                importSendableBacklog: 1, importSendableBytes: 1024, hasLargeImport: false,
                isFinishing: false, lastOutcome: nil, availability: .ready,
                activeRunIncludesImport: false, awaitingMarkConfirmation: false
            ),
            .hidden
        )
        XCTAssertFalse(
            ImportBackgroundSyncPolicy.shouldAutoSubmitOnImport(
                didSaveAtLeastOne: true, hasLargeImport: false, importSendableBytes: 1024,
                isPaired: true, isConnected: true, isStalled: false, isSustaining: false,
                awaitingMarkConfirmation: false
            )
        )
        // Passive non-import inProgress stays hidden on ImportView
        XCTAssertEqual(
            ImportBackgroundSyncPolicy.cardState(
                isPaired: true, isConnected: true, isStalled: false, isSustaining: false,
                isCapable: true, isBackgroundRefreshAvailable: true,
                importSendableBacklog: 0, importSendableBytes: 0, hasLargeImport: false,
                isFinishing: true, lastOutcome: nil, availability: .ready,
                activeRunIncludesImport: false, awaitingMarkConfirmation: false
            ),
            .hidden
        )
        // Large import shows .idle and auto-submits
        XCTAssertEqual(
            ImportBackgroundSyncPolicy.cardState(
                isPaired: true, isConnected: true, isStalled: false, isSustaining: false,
                isCapable: true, isBackgroundRefreshAvailable: true,
                importSendableBacklog: 1, importSendableBytes: FinishSyncingCoordinator.byteThreshold,
                hasLargeImport: true, isFinishing: false, lastOutcome: nil, availability: .ready,
                activeRunIncludesImport: false, awaitingMarkConfirmation: false
            ),
            .idle
        )
        XCTAssertTrue(
            ImportBackgroundSyncPolicy.shouldAutoSubmitOnImport(
                didSaveAtLeastOne: true, hasLargeImport: true,
                importSendableBytes: FinishSyncingCoordinator.byteThreshold,
                isPaired: true, isConnected: true, isStalled: false, isSustaining: false,
                awaitingMarkConfirmation: false
            )
        )
        // Non-import completed/paused outcome must NOT mask a subsequent large sendable import as .hidden,
        // while still staying .hidden when no large import meets threshold.
        for nonImportOutcome in [FinishSyncingCoordinator.Outcome.completed, .paused] {
            XCTAssertEqual(
                ImportBackgroundSyncPolicy.cardState(
                    isPaired: true, isConnected: true, isStalled: false, isSustaining: false,
                    isCapable: true, isBackgroundRefreshAvailable: true,
                    importSendableBacklog: 1, importSendableBytes: FinishSyncingCoordinator.byteThreshold,
                    hasLargeImport: true, isFinishing: false, lastOutcome: nonImportOutcome, availability: .ready,
                    activeRunIncludesImport: false, awaitingMarkConfirmation: false
                ),
                .idle
            )
            XCTAssertEqual(
                ImportBackgroundSyncPolicy.cardState(
                    isPaired: true, isConnected: true, isStalled: false, isSustaining: false,
                    isCapable: true, isBackgroundRefreshAvailable: true,
                    importSendableBacklog: 1, importSendableBytes: 1024,
                    hasLargeImport: false, isFinishing: false, lastOutcome: nonImportOutcome, availability: .ready,
                    activeRunIncludesImport: false, awaitingMarkConfirmation: false
                ),
                .hidden
            )
        }
    }

    @MainActor
    func testUnlaunchedQueueCancelLateSubmitRaceAndEagerLaunchNoCancel() async throws {
        // Case A: Unlaunched `.queue` request cancels cleanly once foreground sync empties the queue,
        // and any stale launchHandler call completes(false) without running drive().
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 2)
        var driveCalls = 0
        let scheduling = SpyFinishSyncingScheduling()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { driveCalls += 1 },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: scheduling,
            clock: MockObserverClock()
        )
        await coordinator.submit()?.value
        let submittedID = try XCTUnwrap(scheduling.submitIdentifier)
        XCTAssertTrue(coordinator.isFinishing)
        XCTAssertFalse(coordinator.isSustainingBackground)

        totals.pending = 0
        coordinator.refreshAvailability()
        XCTAssertFalse(coordinator.isFinishing)
        XCTAssertEqual(scheduling.cancelledIdentifiers, [submittedID])

        let staleHandle = SpyFinishSyncingTaskHandle()
        scheduling.launchHandler?(staleHandle)
        XCTAssertEqual(staleHandle.completedSuccess, false)
        XCTAssertEqual(driveCalls, 0)

        // Case A2: Unlaunched `.queue` request cancels and clears `isFinishing` immediately during
        // foreground `handleProgressUpdate()` once foreground sync empties the queue (no `.active` bounce required).
        let fgTotals = FinishSyncingTotalsBox(failed: 0, pending: 2)
        let fgScheduling = SpyFinishSyncingScheduling()
        let fgCoordinator = FinishSyncingCoordinator(
            totals: { fgTotals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: fgScheduling,
            clock: MockObserverClock()
        )
        await fgCoordinator.submit()?.value
        let fgSubmittedID = try XCTUnwrap(fgScheduling.submitIdentifier)
        XCTAssertTrue(fgCoordinator.isFinishing)
        XCTAssertFalse(fgCoordinator.isSustainingBackground)
        fgTotals.pending = 0
        fgCoordinator.handleProgressUpdate()
        XCTAssertFalse(fgCoordinator.isFinishing, "foreground completion must clear unlaunched .queue card immediately")
        XCTAssertEqual(fgScheduling.cancelledIdentifiers, [fgSubmittedID])

        // Case B: Late-completing `scheduling.submit` suspended while refreshAvailability() clears backlog
        // cancels the identifier right after submit returns.
        let lateTotals = FinishSyncingTotalsBox(failed: 0, pending: 2)
        let lateScheduling = SpyFinishSyncingScheduling()
        var resumeSubmit: CheckedContinuation<Void, Never>?
        lateScheduling.onSubmit = {
            await withCheckedContinuation { continuation in
                resumeSubmit = continuation
            }
        }
        let lateCoordinator = FinishSyncingCoordinator(
            totals: { lateTotals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: lateScheduling,
            clock: MockObserverClock()
        )
        let submitTask = lateCoordinator.submit()
        await self.drain(until: { resumeSubmit != nil })
        lateTotals.pending = 0
        lateCoordinator.refreshAvailability()
        XCTAssertFalse(lateCoordinator.isFinishing)
        resumeSubmit?.resume()
        await submitTask?.value
        let lateID = try XCTUnwrap(lateScheduling.submitIdentifier)
        XCTAssertTrue(lateScheduling.cancelledIdentifiers.contains(lateID))

        // Case C: When scheduling.submit launches runTask synchronously before returning on @MainActor,
        // scheduling.cancel must NEVER be called.
        let eagerTotals = FinishSyncingTotalsBox(failed: 0, pending: 1)
        let eagerScheduling = SpyFinishSyncingScheduling()
        let eagerHandle = SpyFinishSyncingTaskHandle()
        let eagerCoordinator = FinishSyncingCoordinator(
            totals: { eagerTotals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { eagerTotals.pending = 0 },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: eagerScheduling,
            clock: MockObserverClock()
        )
        eagerScheduling.onSubmit = { [weak eagerScheduling] in
            eagerScheduling?.launchHandler?(eagerHandle)
        }
        await eagerCoordinator.submit()?.value
        await self.drain(until: { !eagerCoordinator.isFinishing })
        XCTAssertEqual(eagerScheduling.cancelledIdentifiers, [])
        XCTAssertEqual(eagerHandle.completedSuccess, true)
    }

    @MainActor
    func testZeroFilenamePrivacyInvariantAcrossAllPhases() async {
        let secretFilename = "private-tax-return-2026.pdf"
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 2)
        let bytes = FinishSyncingByteBox(totalBytes: 30_000_000, remainingBytes: 30_000_000, isChecking: false)
        let scheduling = SpyFinishSyncingScheduling()
        let handle = SpyFinishSyncingTaskHandle()
        let clock = MockObserverClock()
        var step = 0
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            byteProgress: { bytes.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                step += 1
                if step == 1 {
                    bytes.remainingBytes = 10_000_000
                } else if step == 2 {
                    bytes.remainingBytes = 0
                    bytes.isChecking = true
                    totals.pending = 1
                } else {
                    bytes.isChecking = false
                    totals.pending = 0
                }
            },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: scheduling,
            clock: clock,
            settleInterval: .milliseconds(1)
        )

        await coordinator.submit(includesImport: true)?.value
        XCTAssertFalse(scheduling.submitTitle?.contains(secretFilename) == true)
        XCTAssertFalse(scheduling.submitSubtitle?.contains(secretFilename) == true)

        scheduling.launchHandler?(handle)
        await self.drain(until: { step == 1 && clock.pendingSleeperCount == 1 })
        clock.advance(by: 1)
        await self.drain(until: { step == 2 && clock.pendingSleeperCount == 1 })
        clock.advance(by: 1)
        await self.drain(until: { !coordinator.isFinishing })

        XCTAssertGreaterThanOrEqual(handle.titleUpdates.count, 3)
        for update in handle.titleUpdates {
            XCTAssertFalse(update.title.contains(secretFilename))
            XCTAssertFalse(update.subtitle.contains(secretFilename))
            XCTAssertFalse(update.title.localizedCaseInsensitiveContains(".pdf"))
            XCTAssertFalse(update.subtitle.localizedCaseInsensitiveContains(".pdf"))
        }
    }

    @MainActor
    func testSystemSubtitleSingularAndPlural() async {
        XCTAssertTrue(SourceVocabulary.finishSyncingSystemSubtitle(remaining: 1).contains("1"))
        XCTAssertTrue(SourceVocabulary.finishSyncingSystemSubtitle(remaining: 2).contains("2"))
        XCTAssertNotEqual(
            SourceVocabulary.finishSyncingSystemSubtitle(remaining: 1),
            SourceVocabulary.finishSyncingSystemSubtitle(remaining: 2)
        )
    }

    @MainActor
    func testSubmitSetsFinishingAndLaunchHandlerRunClearsIt() async {
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 1)
        let scheduling = SpyFinishSyncingScheduling()
        let handle = SpyFinishSyncingTaskHandle()
        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { totals.pending = 0 },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            isBackgroundRefreshAvailable: { true },
            scheduling: scheduling,
            clock: MockObserverClock()
        )

        coordinator.registerLaunchHandler()
        await coordinator.submit()?.value

        XCTAssertEqual(coordinator.isFinishing, true)
        XCTAssertEqual(coordinator.isSustainingBackground, false)
        XCTAssertEqual(scheduling.submitTitle, SourceVocabulary.finishSyncingSystemTitle)
        XCTAssertEqual(scheduling.submitSubtitle, SourceVocabulary.finishSyncingSystemSubtitle(remaining: 1))
        XCTAssertTrue(scheduling.submitIdentifier?.hasPrefix(FinishSyncingCoordinator.taskIdentifierPrefix + ".") == true)
        XCTAssertEqual(scheduling.registerIdentifier, scheduling.submitIdentifier)
        XCTAssertFalse(scheduling.registerIdentifier?.hasSuffix(".*") == true)

        scheduling.launchHandler?(handle)
        XCTAssertTrue(coordinator.isSustainingBackground, "launchHandler must mark sustaining synchronously")
        await self.drain(until: { coordinator.isFinishing == false })

        XCTAssertEqual(handle.completedSuccess, true)
        XCTAssertEqual(coordinator.lastOutcome, .completed)
        XCTAssertEqual(coordinator.isFinishing, false)
        XCTAssertEqual(coordinator.isSustainingBackground, false)
    }

    @MainActor
    func testAppInfoPlistDeclaresProcessingModeFinishSyncingAndSyncProcessingIdentifiers() throws {
        let info = Bundle(for: FinishSyncingCoordinator.self)
        let modes = info.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        XCTAssertTrue(
            modes?.contains("processing") == true,
            "BGContinuedProcessingTask requires `processing` in UIBackgroundModes"
        )
        let permitted = info.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        XCTAssertTrue(
            permitted?.contains(FinishSyncingCoordinator.taskIdentifierPrefix + ".*") == true,
            "FinishSyncingCoordinator wildcard identifier must be in BGTaskSchedulerPermittedIdentifiers"
        )
        XCTAssertTrue(
            permitted?.contains(CalendarBackgroundRefresh.syncProcessingIdentifier) == true,
            "sync-processing identifier must be in BGTaskSchedulerPermittedIdentifiers"
        )
        XCTAssertFalse(
            permitted?.contains("app.solstone.swift.import-upload.*") == true,
            "retired import-upload wildcard identifier must be removed"
        )
    }

    @MainActor
    private func drain(until condition: () -> Bool, maxYields: Int = 10_000) async {
        var yields = 0
        while !condition() && yields < maxYields {
            await Task.yield()
            yields += 1
        }
    }

    @MainActor
    func testHandleProgressUpdatePushesLiveByteProgressMidDriveAndPreservesPausedTitleWhileDisconnected() async throws {
        let totalBytes: Int64 = 20 * 1024 * 1024
        let totals = FinishSyncingTotalsBox(failed: 0, pending: 2)
        let bytes = FinishSyncingByteBox(totalBytes: totalBytes, remainingBytes: totalBytes, isChecking: false)
        var connected = true
        let clock = MockObserverClock()
        let scheduling = SpyFinishSyncingScheduling()

        var driveEnteredContinuation: CheckedContinuation<Void, Never>?
        var releaseFirstDrive: CheckedContinuation<Void, Never>?
        var driveCalls = 0
        var disconnectCalls = 0

        let coordinator = FinishSyncingCoordinator(
            totals: { totals.snapshot },
            heldTotals: { totals.snapshot },
            byteProgress: { bytes.snapshot },
            inFlight: { totals.pending > 0 ? 1 : 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {
                driveCalls += 1
                if driveCalls == 1 {
                    driveEnteredContinuation?.resume()
                    driveEnteredContinuation = nil
                    await withCheckedContinuation { continuation in
                        releaseFirstDrive = continuation
                    }
                } else if connected {
                    bytes.remainingBytes = 0
                    totals.pending = 0
                }
            },
            setPacingMode: { _ in },
            isConnected: { connected },
            shouldDisconnectOnExit: { true },
            disconnect: { disconnectCalls += 1 },
            isBackgroundRefreshAvailable: { true },
            scheduling: scheduling,
            clock: clock,
            settleInterval: .seconds(1),
            reconnectGraceTimeout: 30
        )

        await coordinator.submit()?.value
        let handle = SpyFinishSyncingTaskHandle()
        var completedContinuation: CheckedContinuation<Bool, Never>?
        handle.onComplete = { success in
            completedContinuation?.resume(returning: success)
            completedContinuation = nil
        }

        // Start the continued-processing task and pause right inside the first drive() call.
        await withCheckedContinuation { continuation in
            driveEnteredContinuation = continuation
            scheduling.launchHandler?(handle)
        }
        XCTAssertEqual(driveCalls, 1)
        let initialCompletedCount = handle.completedHistory.count
        let initialCompletedUnits = try XCTUnwrap(handle.completedHistory.last)
        XCTAssertEqual(handle.titleUpdates.last?.title, SourceVocabulary.finishSyncingSystemTitle)

        // Live intra-round byte progress pushes must immediately advance activeTaskHandle without
        // waiting for drive() to finish or the next round to start.
        bytes.remainingBytes = 14 * 1024 * 1024
        coordinator.handleProgressUpdate()
        XCTAssertGreaterThan(handle.completedHistory.count, initialCompletedCount)
        let afterFirstPush = try XCTUnwrap(handle.completedHistory.last)
        XCTAssertGreaterThan(afterFirstPush, initialCompletedUnits)
        XCTAssertEqual(handle.titleUpdates.last?.title, SourceVocabulary.finishSyncingSystemTitle)

        bytes.remainingBytes = 8 * 1024 * 1024
        coordinator.handleProgressUpdate()
        let afterSecondPush = try XCTUnwrap(handle.completedHistory.last)
        XCTAssertGreaterThan(afterSecondPush, afterFirstPush)
        XCTAssertLessThan(afterSecondPush, handle.progressTotal ?? 0)
        XCTAssertEqual(handle.titleUpdates.last?.title, SourceVocabulary.finishSyncingSystemTitle)

        // Transient byte regression (e.g. single-POST retry reset) keeps completedUnits monotonic.
        bytes.remainingBytes = 12 * 1024 * 1024
        coordinator.handleProgressUpdate()
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(handle.completedHistory.last), afterSecondPush)

        // Drop connection right as drive() returns so the coordinator enters reconnect grace
        // (isDisconnectedInRun == true) and sleeps inside cancellableSleep().
        connected = false
        releaseFirstDrive?.resume()
        releaseFirstDrive = nil
        for _ in 0..<40 where self.pendingSleeperCount(in: clock) == 0 {
            await Task.yield()
        }
        XCTAssertEqual(self.pendingSleeperCount(in: clock), 1)
        // Advance past the first post-drive settle sleep so the loop sees !connected and enters grace.
        clock.advance(by: 1)
        for _ in 0..<40 where handle.titleUpdates.last?.title != SourceVocabulary.finishSyncingSystemPausedTitle || self.pendingSleeperCount(in: clock) == 0 {
            await Task.yield()
        }
        XCTAssertEqual(handle.titleUpdates.last?.title, SourceVocabulary.finishSyncingSystemPausedTitle)
        XCTAssertEqual(self.pendingSleeperCount(in: clock), 1)

        // A live handleProgressUpdate() while disconnected must preserve the paused title while
        // still advancing monotonic progress if a late byte tick lands.
        bytes.remainingBytes = 6 * 1024 * 1024
        coordinator.handleProgressUpdate()
        let afterDisconnectedPush = try XCTUnwrap(handle.completedHistory.last)
        XCTAssertGreaterThan(afterDisconnectedPush, afterSecondPush)
        XCTAssertEqual(
            handle.titleUpdates.last?.title,
            SourceVocabulary.finishSyncingSystemPausedTitle,
            "live progress tick during reconnect grace must not clobber paused title"
        )

        // Reconnect before grace expires and let the second drive() round finish cleanly.
        connected = true
        let completedSuccess = await withCheckedContinuation { continuation in
            completedContinuation = continuation
            clock.advance(by: 1)
        }
        for _ in 0..<40 where coordinator.isFinishing {
            await Task.yield()
        }
        XCTAssertTrue(completedSuccess)
        XCTAssertFalse(coordinator.isFinishing)
        XCTAssertEqual(handle.titleUpdates.last?.title, SourceVocabulary.finishSyncingSystemDoneTitle)
        XCTAssertEqual(coordinator.lastOutcome, .completed)
        XCTAssertEqual(disconnectCalls, 1)
    }

    @MainActor
    private func pendingSleeperCount(in clock: MockObserverClock) -> Int {
        guard let sleepers = Mirror(reflecting: clock).children.first(where: { $0.label == "sleepers" }) else {
            return 0
        }
        return Mirror(reflecting: sleepers.value).children.count
    }
}

@MainActor
private final class FinishSyncingTotalsBox {
    var failed: Int
    var pending: Int

    init(failed: Int, pending: Int) {
        self.failed = failed
        self.pending = pending
    }

    var snapshot: (failed: Int, pending: Int) {
        (failed: self.failed, pending: self.pending)
    }
}

@MainActor
private final class FinishSyncingByteBox {
    var totalBytes: Int64
    var remainingBytes: Int64
    var isChecking: Bool

    init(totalBytes: Int64, remainingBytes: Int64, isChecking: Bool) {
        self.totalBytes = totalBytes
        self.remainingBytes = remainingBytes
        self.isChecking = isChecking
    }

    var snapshot: FinishSyncingByteSnapshot {
        FinishSyncingByteSnapshot(
            totalBytes: self.totalBytes,
            remainingBytes: self.remainingBytes,
            isChecking: self.isChecking
        )
    }
}

@MainActor
private final class FinishSyncingCountersBox {
    var driveCount = 0
    var disconnectCount = 0
}

@MainActor
private final class FinishSyncingInFlightBox {
    var value: Int

    init(_ value: Int) {
        self.value = value
    }
}

@MainActor
private final class FinishSyncingBackoffBox {
    var backoffPendingCount: Int
    var endpointHeld: Bool

    init(backoffPendingCount: Int, endpointHeld: Bool) {
        self.backoffPendingCount = backoffPendingCount
        self.endpointHeld = endpointHeld
    }

    var snapshot: TransferBackoffStatus {
        TransferBackoffStatus(
            backoffPendingCount: self.backoffPendingCount,
            endpointHeld: self.endpointHeld
        )
    }
}

@MainActor
private final class FinishSyncingPacingModeBox {
    private(set) var values: [TransferPacingMode] = []

    func append(_ mode: TransferPacingMode) {
        self.values.append(mode)
    }
}

@MainActor
private final class SpyFinishSyncingTaskHandle: FinishSyncingTaskHandle {
    var isCancelled = false
    private(set) var progressTotal: Int?
    private(set) var completedHistory: [Int] = []
    private(set) var titleUpdates: [(title: String, subtitle: String)] = []
    private(set) var completedSuccess: Bool?
    private var expirationHandler: (@Sendable () -> Void)?
    var onComplete: (@MainActor (Bool) -> Void)?

    func setProgressTotal(_ total: Int) {
        self.progressTotal = total
    }

    func setProgressCompleted(_ completed: Int) {
        self.completedHistory.append(completed)
    }

    func updateTitle(_ title: String, subtitle: String) {
        self.titleUpdates.append((title: title, subtitle: subtitle))
    }

    func setExpirationHandler(_ handler: @escaping @Sendable () -> Void) {
        self.expirationHandler = handler
    }

    func complete(success: Bool) {
        self.completedSuccess = success
        self.onComplete?(success)
    }

    func fireExpiration() {
        self.expirationHandler?()
    }
}

@MainActor
private final class SpyFinishSyncingScheduling: FinishSyncingScheduling {
    var registerReturn = true
    var submitError: Error?
    var onSubmit: (@MainActor () async -> Void)?
    private(set) var registerIdentifier: String?
    private(set) var launchHandler: (@MainActor (any FinishSyncingTaskHandle) -> Void)?
    private(set) var submitIdentifier: String?
    private(set) var submitTitle: String?
    private(set) var submitSubtitle: String?
    private(set) var cancelledIdentifiers: [String] = []

    func register(
        identifier: String,
        launchHandler: @escaping @MainActor (any FinishSyncingTaskHandle) -> Void
    ) -> Bool {
        self.registerIdentifier = identifier
        self.launchHandler = launchHandler
        return self.registerReturn
    }

    func submit(identifier: String, title: String, subtitle: String) async throws {
        self.submitIdentifier = identifier
        self.submitTitle = title
        self.submitSubtitle = subtitle
        if let onSubmit = self.onSubmit {
            await onSubmit()
        }
        if let submitError {
            throw submitError
        }
    }

    func cancel(identifier: String) {
        self.cancelledIdentifiers.append(identifier)
    }
}

private struct GenericFinishSyncingSubmitError: Error {}
