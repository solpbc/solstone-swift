// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import WatchConnectivity
import XCTest

nonisolated final class WatchPipelineInputAssemblerTests: XCTestCase {
    func testPhoneSessionHistoryInputDistinguishesLostAndFullyReceivedSessions() throws {
        let entry = WatchCaptureSessionHistoryEntry(
            sessionID: "session",
            startedAt: Date(timeIntervalSince1970: 1),
            terminalAt: Date(timeIntervalSince1970: 2),
            terminalReason: .audioClockStalled,
            terminalDisposition: .detectedStoppedItself,
            startRefusalReason: nil,
            settingsRoute: nil,
            audioArmed: true,
            audioSessionIsActive: true,
            locationArmed: false,
            segmentsProduced: 1,
            batteryLevelAtEnd: nil,
            batteryStateAtEnd: nil,
            lowPowerModeEnabledAtEnd: nil,
            thermalStateAtEnd: nil,
            lastVerifiedAudioAt: nil,
            lastAudioCurrentTime: nil,
            zeroAudioCurrentTimeObservationCount: nil,
            locationAdvisory: nil,
            persistenceAdvisory: nil
        )
        let lost = WatchPhoneSessionHistorySnapshot(
            entries: [entry],
            retainedCount: 1,
            prunedForAgeTotal: 2,
            distinctMergedTotal: 12,
            retentionDays: 7,
            adjustedWatchStarted: .available(54),
            counterEpoch: .available("epoch"),
            baselineEpoch: "epoch",
            baselineAdjustedWatchStarted: 49,
            baselineDistinctMerged: 10
        )

        let lostInput = try XCTUnwrap(WatchPipelineInputReader.phoneSessionHistoryInput(from: .available(lost)).value)
        XCTAssertEqual(lostInput.entries, [entry])
        XCTAssertEqual(lostInput.retainedCount, 1)
        XCTAssertEqual(lostInput.retentionDays, 7)
        XCTAssertEqual(lostInput.droppedAsOlderThanRetentionWindow, 2)
        XCTAssertEqual(lostInput.sessionsNotReceived, .available(3))

        let fullyReceived = WatchPhoneSessionHistorySnapshot(
            entries: [entry],
            retainedCount: 1,
            prunedForAgeTotal: 2,
            distinctMergedTotal: 12,
            retentionDays: 7,
            adjustedWatchStarted: .available(51),
            counterEpoch: .available("epoch"),
            baselineEpoch: "epoch",
            baselineAdjustedWatchStarted: 49,
            baselineDistinctMerged: 10
        )
        XCTAssertEqual(
            WatchPipelineInputReader.phoneSessionHistoryInput(from: .available(fullyReceived)).value?.sessionsNotReceived,
            .available(0)
        )
    }

    func testPhoneSessionHistoryInputMarksUnavailableCountersAndNegativeDeltasUnavailable() throws {
        let unavailable = WatchPhoneSessionHistorySnapshot(
            entries: [], retainedCount: 0, prunedForAgeTotal: 0, distinctMergedTotal: 0, retentionDays: 7,
            adjustedWatchStarted: .unavailable(reason: "counter missing"), counterEpoch: .unavailable(reason: "counter missing"),
            baselineEpoch: nil, baselineAdjustedWatchStarted: nil, baselineDistinctMerged: nil
        )
        XCTAssertEqual(
            WatchPipelineInputReader.phoneSessionHistoryInput(from: .available(unavailable)).value?.sessionsNotReceived.unavailableReason,
            "counter missing"
        )

        let negative = WatchPhoneSessionHistorySnapshot(
            entries: [], retainedCount: 0, prunedForAgeTotal: 0, distinctMergedTotal: 12, retentionDays: 7,
            adjustedWatchStarted: .available(49), counterEpoch: .available("epoch"),
            baselineEpoch: "epoch", baselineAdjustedWatchStarted: 50, baselineDistinctMerged: 10
        )
        XCTAssertEqual(
            WatchPipelineInputReader.phoneSessionHistoryInput(from: .available(negative)).value?.sessionsNotReceived.unavailableReason,
            SourceVocabulary.watchDiagnosticsUnavailable
        )

        let epochMismatch = WatchPhoneSessionHistorySnapshot(
            entries: [], retainedCount: 0, prunedForAgeTotal: 0, distinctMergedTotal: 12, retentionDays: 7,
            adjustedWatchStarted: .available(52), counterEpoch: .available("new"),
            baselineEpoch: "old", baselineAdjustedWatchStarted: 50, baselineDistinctMerged: 10
        )
        XCTAssertEqual(
            WatchPipelineInputReader.phoneSessionHistoryInput(from: .available(epochMismatch)).value?.sessionsNotReceived.unavailableReason,
            SourceVocabulary.watchDiagnosticsUnavailable
        )
    }

    @MainActor
    func testResolveLaneMatchesFullPipelineAcrossStatesAndSkipsHistoryUnlessStoppedItself() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let checkedInFacts = WatchSourceFacts.Snapshot(
            watchAppCheckedIn: true,
            segmentFileReceived: true,
            installTapped: false,
            firstSegmentCelebrationShown: true
        )
        let uncheckedFacts = WatchSourceFacts.Snapshot(
            watchAppCheckedIn: false,
            segmentFileReceived: false,
            installTapped: false,
            firstSegmentCelebrationShown: false
        )

        func assertLaneMatches(
            watchStatus: WatchStatusContext? = nil,
            nonTerminalCount: Int = 0,
            oldestNonTerminalReceivedAt: Date? = nil,
            pendingCount: Int = 0,
            failedCount: Int = 0,
            inFlightCount: Int = 0,
            lastReceivedAt: Date? = nil,
            isSupported: Bool = true,
            isPaired: Bool = true,
            isWatchAppInstalled: Bool = true,
            activationState: WCSessionActivationState = .activated,
            activationFailed: Bool = false,
            isJournalReachable: Bool = true,
            watchDiagnostics: WatchRelayDiagnosticsEnvelopeResult = .absent,
            iphoneAppBuild: DiagnosticAvailability<String> = .available("200"),
            facts: WatchSourceFacts.Snapshot = checkedInFacts,
            stoppedItselfRecord: WatchStoppedItselfRecord? = nil,
            historyEntries: [WatchCaptureSessionHistoryEntry] = [],
            expectedHistoryReads: Int,
            expectedLane: PhoneWatchSourceLane,
            expectedStuck: (relay: Bool, handoff: Bool, orphan: Bool)? = nil,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            var historyReads = 0
            var notedInputs: [WatchPipelineInput] = []
            let lane = WatchPipelineInputReader.resolveLane(
                now: now,
                watchStatus: watchStatus,
                nonTerminalCount: nonTerminalCount,
                oldestNonTerminalReceivedAt: oldestNonTerminalReceivedAt,
                pendingCount: pendingCount,
                failedCount: failedCount,
                inFlightCount: inFlightCount,
                lastReceivedAt: lastReceivedAt,
                isSupported: isSupported,
                isPaired: isPaired,
                isWatchAppInstalled: isWatchAppInstalled,
                activationState: activationState,
                activationFailed: activationFailed,
                isJournalReachable: isJournalReachable,
                watchDiagnostics: watchDiagnostics,
                iphoneAppBuild: iphoneAppBuild,
                factsSnapshot: facts,
                stoppedItselfRecord: stoppedItselfRecord,
                readPhoneSessionHistory: {
                    historyReads += 1
                    return historyEntries
                },
                noteStuck: { notedInputs.append($0) }
            )

            // Reference full pipeline reduction from identical inputs.
            let fullHistory: DiagnosticAvailability<WatchPhoneSessionHistoryInput> = .available(
                WatchPhoneSessionHistoryInput(
                    entries: historyEntries,
                    retainedCount: historyEntries.count,
                    retentionDays: 7,
                    droppedAsOlderThanRetentionWindow: 0,
                    sessionsNotReceived: .available(0)
                )
            )
            let fullInput = WatchPipelineInput(
                now: now,
                watchStatus: watchStatus,
                lifetimeReceived: 0,
                lifetimeHanded: 0,
                nonTerminalCount: nonTerminalCount,
                lastHandedAt: nil,
                oldestNonTerminalReceivedAt: oldestNonTerminalReceivedAt,
                lastLedgerError: nil,
                pendingCount: pendingCount,
                failedCount: failedCount,
                inFlightCount: inFlightCount,
                lastUploadAt: nil,
                lastUploadError: nil,
                lastUploadErrorAt: nil,
                lastReceivedAt: lastReceivedAt,
                lastStagingError: nil,
                isPaired: isPaired,
                isWatchAppInstalled: isWatchAppInstalled,
                activationState: activationState,
                isReachable: false,
                isJournalReachable: isJournalReachable,
                watchDiagnostics: watchDiagnostics,
                iphoneAppBuild: iphoneAppBuild,
                phoneSessionHistory: fullHistory,
                watchStoppedItselfSince: WatchStoppedItselfClock.since(
                    context: watchStatus,
                    historyEntries: historyEntries,
                    record: stoppedItselfRecord
                )
            )
            let fullSession = watchSessionReadiness(
                isSupported: isSupported,
                activationState: activationState,
                activationFailed: activationFailed
            ) {
                watchActivatedReadiness(
                    isPaired: isPaired,
                    isWatchAppInstalled: isWatchAppInstalled,
                    isWatchAppUpdateWaiting: WatchPipelineReducer.isWatchAppUpdateWaiting(fullInput),
                    facts: facts
                )
            }
            let fullWaiting = WatchPipelineReducer.waitingBreakdown(fullInput)
            let fullAssembly = WatchPipelineAssembly(
                input: fullInput,
                session: fullSession,
                recordingStatus: watchRecordingStatus(
                    context: fullInput.watchStatus,
                    now: fullInput.now,
                    lastReceivedAt: fullInput.lastReceivedAt,
                    stoppedItselfSince: fullInput.watchStoppedItselfSince
                ),
                waiting: fullWaiting,
                steadyVerdict: WatchSteadyVerdictReducer.reduce(
                    fullInput,
                    waiting: fullWaiting,
                    facts: facts,
                    calendar: .current
                )
            )

            XCTAssertEqual(lane, expectedLane, file: file, line: line)
            XCTAssertEqual(lane, fullAssembly.lane, "fast lane must match full assembly lane", file: file, line: line)
            XCTAssertEqual(historyReads, expectedHistoryReads, file: file, line: line)
            XCTAssertEqual(notedInputs.count, 1, file: file, line: line)
            if let noted = notedInputs.first {
                let actualRelay = WatchPipelineReducer.isRelayStuck(noted)
                let actualHandoff = WatchPipelineReducer.isHandoffStuck(noted)
                let actualOrphan = WatchPipelineReducer.isOrphanStuck(noted)
                XCTAssertEqual(actualRelay, WatchPipelineReducer.isRelayStuck(fullInput), file: file, line: line)
                XCTAssertEqual(actualHandoff, WatchPipelineReducer.isHandoffStuck(fullInput), file: file, line: line)
                XCTAssertEqual(actualOrphan, WatchPipelineReducer.isOrphanStuck(fullInput), file: file, line: line)
                if let expectedStuck {
                    XCTAssertEqual(actualRelay, expectedStuck.relay, file: file, line: line)
                    XCTAssertEqual(actualHandoff, expectedStuck.handoff, file: file, line: line)
                    XCTAssertEqual(actualOrphan, expectedStuck.orphan, file: file, line: line)
                }
            }
        }

        // Core readiness branches
        assertLaneMatches(isSupported: false, expectedHistoryReads: 0, expectedLane: .unsupported)
        assertLaneMatches(activationState: .notActivated, expectedHistoryReads: 0, expectedLane: .checking)
        assertLaneMatches(activationState: .notActivated, activationFailed: true, expectedHistoryReads: 0, expectedLane: .activationFailed)
        assertLaneMatches(isPaired: false, isWatchAppInstalled: false, expectedHistoryReads: 0, expectedLane: .noWatchPaired)
        assertLaneMatches(isPaired: true, isWatchAppInstalled: false, expectedHistoryReads: 0, expectedLane: .readyToSetUp(.installApp))
        assertLaneMatches(isPaired: true, isWatchAppInstalled: true, facts: uncheckedFacts, expectedHistoryReads: 0, expectedLane: .installedNeverOpened)

        // Installed active: idle, observing, receiving, waiting — none should touch session history
        let idleStatus = WatchStatusContext(phase: .idle, sessionID: nil, startedAt: nil, asOf: now, seq: 1, queuedCount: 0, transferringCount: 0)
        assertLaneMatches(
            watchStatus: idleStatus,
            expectedHistoryReads: 0,
            expectedLane: .installedActive(.idle(.reported(count: 0, freshness: .fresh(asOf: now))))
        )
        let startedAt = now.addingTimeInterval(-120)
        assertLaneMatches(
            watchStatus: WatchStatusContext(phase: .observing, sessionID: "s1", startedAt: startedAt, asOf: now, seq: 2, queuedCount: 0, transferringCount: 0),
            expectedHistoryReads: 0,
            expectedLane: .installedActive(.observing)
        )
        // No watchStatus yet, but a fresh segment arrived from the watch -> .receiving
        assertLaneMatches(
            watchStatus: nil,
            lastReceivedAt: now.addingTimeInterval(-5),
            expectedHistoryReads: 0,
            expectedLane: .installedActive(.receiving)
        )
        assertLaneMatches(
            watchStatus: WatchStatusContext(phase: .idle, sessionID: nil, startedAt: nil, asOf: now, seq: 4, queuedCount: 0, transferringCount: 0),
            nonTerminalCount: 2,
            expectedHistoryReads: 0,
            expectedLane: .installedActive(.waiting(
                WatchWaitingBreakdown(
                    watch: .reported(count: 0, freshness: .fresh(asOf: now)),
                    phone: PhoneSideWaiting(count: 2),
                    leading: .phone(count: 2)
                )
            ))
        )

        // Installed active: recent stoppedItself reads history and stays .stoppedItself
        let recentStoppedEntry = WatchCaptureSessionHistoryEntry(
            sessionID: "stopped-recent",
            startedAt: now.addingTimeInterval(-300),
            terminalAt: now.addingTimeInterval(-60),
            terminalReason: .audioClockStalled,
            terminalDisposition: .detectedStoppedItself,
            startRefusalReason: nil, settingsRoute: nil,
            audioArmed: true, audioSessionIsActive: true, locationArmed: false,
            segmentsProduced: 1, batteryLevelAtEnd: nil, batteryStateAtEnd: nil,
            lowPowerModeEnabledAtEnd: nil, thermalStateAtEnd: nil,
            lastVerifiedAudioAt: nil, lastAudioCurrentTime: nil,
            zeroAudioCurrentTimeObservationCount: nil, locationAdvisory: nil, persistenceAdvisory: nil
        )
        let recentStoppedStatus = WatchStatusContext(
            phase: .idle,
            sessionID: "stopped-recent",
            startedAt: now.addingTimeInterval(-300),
            asOf: now,
            seq: 5,
            queuedCount: 0,
            transferringCount: 0,
            audioTerminalReason: .audioClockStalled,
            audioTerminalDisposition: .detectedStoppedItself
        )
        let expectedNotice = WatchNoticeCopy(
            terminalReason: .audioClockStalled,
            terminalDisposition: .detectedStoppedItself
        )!
        assertLaneMatches(
            watchStatus: recentStoppedStatus,
            historyEntries: [recentStoppedEntry],
            expectedHistoryReads: 1,
            expectedLane: .installedActive(.stoppedItself(expectedNotice))
        )

        // Falsification twin: aged-out stoppedItself (>24h ago in history) MUST age out to .idle
        // (would remain .stoppedItself if historyEntries were ignored).
        let agedOutEntry = WatchCaptureSessionHistoryEntry(
            sessionID: "stopped-aged",
            startedAt: now.addingTimeInterval(-(26 * 3600)),
            terminalAt: now.addingTimeInterval(-(25 * 3600)),
            terminalReason: .audioClockStalled,
            terminalDisposition: .detectedStoppedItself,
            startRefusalReason: nil, settingsRoute: nil,
            audioArmed: true, audioSessionIsActive: true, locationArmed: false,
            segmentsProduced: 1, batteryLevelAtEnd: nil, batteryStateAtEnd: nil,
            lowPowerModeEnabledAtEnd: nil, thermalStateAtEnd: nil,
            lastVerifiedAudioAt: nil, lastAudioCurrentTime: nil,
            zeroAudioCurrentTimeObservationCount: nil, locationAdvisory: nil, persistenceAdvisory: nil
        )
        let agedOutStatus = WatchStatusContext(
            phase: .idle,
            sessionID: "stopped-aged",
            startedAt: now.addingTimeInterval(-(26 * 3600)),
            asOf: now,
            seq: 6,
            queuedCount: 0,
            transferringCount: 0,
            audioTerminalReason: .audioClockStalled,
            audioTerminalDisposition: .detectedStoppedItself
        )
        assertLaneMatches(
            watchStatus: agedOutStatus,
            historyEntries: [agedOutEntry],
            expectedHistoryReads: 1,
            expectedLane: .installedActive(.idle(.reported(count: 0, freshness: .fresh(asOf: now))))
        )

        // Watch app update waiting (old watch build while watchOS hides installed flag)
        let oldWatchPayload = WatchRelayDiagnosticsPayload(
            watchAppMarketingVersion: .available("2.0.40"),
            watchAppBuild: .available("190"),
            watchOSVersion: .available("26.6.1"),
            activationState: "activated",
            isCompanionAppInstalled: .available(true),
            isReachable: true,
            iOSDeviceNeedsUnlockAfterRebootForReachability: .available(false),
            hasContentPending: false,
            watchBatteryLevel: .available(0.8),
            watchBatteryState: .available("unplugged"),
            watchLowPowerModeEnabled: .available(false),
            watchThermalState: .available("nominal"),
            manifestSummary: .unavailable(reason: "none"),
            appleQueue: .unavailable(reason: "none"),
            lastFacts: .unavailable(reason: "none"),
            observedFileTransfers: [],
            omittedObservationCount: 0,
            sessionHistoryWindow: .unavailable(reason: "none"),
            lifetimeSessionsStarted: .unavailable(reason: "none"),
            sessionHistoryCounterEpoch: .unavailable(reason: "none"),
            sessionHistoryDepth: 0
        )
        assertLaneMatches(
            isPaired: true,
            isWatchAppInstalled: false,
            watchDiagnostics: .available(oldWatchPayload, rawEnvelopeByteCount: nil),
            iphoneAppBuild: .available("200"),
            expectedHistoryReads: 0,
            expectedLane: .installedActive(.stuck(.watchAppUpdate))
        )

        // Unpaired with stale non-terminal phone segment and empty upload queue -> orphanStuck == true
        assertLaneMatches(
            nonTerminalCount: 1,
            oldestNonTerminalReceivedAt: now.addingTimeInterval(-3600),
            pendingCount: 0,
            isPaired: false,
            isWatchAppInstalled: false,
            facts: uncheckedFacts,
            expectedHistoryReads: 0,
            expectedLane: .noWatchPaired,
            expectedStuck: (relay: false, handoff: false, orphan: true)
        )

        // Paired with stale non-terminal phone segment, queued upload, and reachable journal -> handoffStuck == true
        assertLaneMatches(
            watchStatus: idleStatus,
            nonTerminalCount: 1,
            oldestNonTerminalReceivedAt: now.addingTimeInterval(-3600),
            pendingCount: 1,
            isJournalReachable: true,
            expectedHistoryReads: 0,
            expectedLane: .installedActive(.waiting(
                WatchWaitingBreakdown(
                    watch: .reported(count: 0, freshness: .fresh(asOf: now)),
                    phone: PhoneSideWaiting(count: 1),
                    leading: .phone(count: 1)
                )
            )),
            expectedStuck: (relay: false, handoff: true, orphan: false)
        )
    }
}
