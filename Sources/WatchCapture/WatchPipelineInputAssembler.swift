#if os(iOS)
// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SwiftUI
import UIKit
import WatchConnectivity

@MainActor
struct WatchPipelineAssembly {
    let input: WatchPipelineInput
    let session: WatchSessionReadiness
    let recordingStatus: WatchRecordingStatus
    let waiting: WatchWaitingBreakdown
    let steadyVerdict: WatchSteadyVerdict

    var installedFlowInput: WatchInstalledFlowInput {
        WatchInstalledFlowInput(
            stuck: WatchPipelineReducer.stuckState(self.input),
            recordingStatus: self.recordingStatus,
            waiting: self.waiting
        )
    }

    var lane: PhoneWatchSourceLane {
        phoneWatchSourceLane(session: self.session, flow: self.installedFlowInput)
    }
}

@propertyWrapper
@MainActor
struct WatchPipelineInputReader: DynamicProperty {
    // KILL-LIST-EXEMPT:BEGIN
    @Environment(WatchLink.self) private var watchLink
    @Environment(WatchRelayReceiver.self) private var receiver: WatchRelayReceiver?
    @Environment(WatchUploaderHolder.self) private var watchUploaderHolder
    @Environment(WatchSegmentLedger.self) private var watchSegmentLedger
    @Environment(WatchPhoneSessionHistoryStore.self) private var phoneSessionHistoryStore
    @Environment(ConnectionSyncModel.self) private var connectionSyncModel
    @Environment(WatchSourceFacts.self) private var watchSourceFacts

    var wrappedValue: WatchPipelineInputReader {
        self
    }

    func assembly(now: Date, keepsMore: Bool) -> WatchPipelineAssembly {
        let factsSnapshot = self.watchSourceFacts.snapshot
        let iphoneEnvironment = WatchDiagnosticsIPhoneEnvironment.current()
        let watchRecentUploadError = self.watchUploaderHolder.recentError(now: now)
        let phoneSessionHistory = Self.phoneSessionHistoryInput(from: self.phoneSessionHistoryStore.readSnapshot(asOf: now))
        let input = WatchPipelineInput(
            now: now,
            watchStatus: self.watchLink.watchStatus,
            lifetimeReceived: self.watchSegmentLedger.lifetimeReceived,
            lifetimeHanded: self.watchSegmentLedger.lifetimeHanded,
            nonTerminalCount: self.watchSegmentLedger.nonTerminalCount,
            lastHandedAt: self.watchSegmentLedger.lastHandedAt,
            oldestNonTerminalReceivedAt: self.watchSegmentLedger.oldestNonTerminalReceivedAt,
            lastLedgerError: self.watchSegmentLedger.lastLedgerError,
            pendingCount: self.watchUploaderHolder.pendingCount,
            failedCount: self.watchUploaderHolder.failedCount,
            inFlightCount: self.watchUploaderHolder.inFlightCount,
            lastUploadAt: self.watchUploaderHolder.lastUploadAt,
            lastUploadError: watchRecentUploadError?.detail,
            lastUploadErrorAt: watchRecentUploadError?.at,
            lastReceivedAt: self.receiver?.lastReceivedAt,
            lastStagingError: self.receiver?.lastStagingError,
            isPaired: self.watchLink.isPaired,
            isWatchAppInstalled: self.watchLink.isWatchAppInstalled,
            activationState: self.watchLink.activationState,
            isReachable: self.watchLink.isReachable,
            isJournalReachable: self.connectionSyncModel.isJournalReachableNow,
            watchDiagnostics: self.watchLink.watchDiagnosticsEnvelopeResult,
            iphoneAppMarketingVersion: iphoneEnvironment.appMarketingVersion,
            iphoneAppBuild: iphoneEnvironment.appBuild,
            iOSVersion: iphoneEnvironment.iOSVersion,
            iphoneBatteryLevel: iphoneEnvironment.batteryLevel,
            iphoneBatteryState: iphoneEnvironment.batteryState,
            iphoneLowPowerModeEnabled: iphoneEnvironment.lowPowerModeEnabled,
            iphoneThermalState: iphoneEnvironment.thermalState,
            phoneLedgerSnapshot: self.watchSegmentLedger.readSnapshot(asOf: now),
            iphoneACKQueueSnapshot: self.watchLink.iPhoneACKQueueSnapshot,
            phoneSessionHistory: phoneSessionHistory,
            watchStoppedItselfSince: WatchStoppedItselfClock.since(
                context: self.watchLink.watchStatus,
                historyEntries: phoneSessionHistory.value?.entries ?? [],
                record: self.watchLink.stoppedItselfRecord
            )
        )
        let isWatchAppUpdateWaiting = WatchPipelineReducer.isWatchAppUpdateWaiting(input)
        let sessionReadiness = watchSessionReadiness(
            isSupported: self.watchLink.isSupported,
            activationState: self.watchLink.activationState,
            activationFailed: self.watchLink.activationFailed
        ) {
            watchActivatedReadiness(
                isPaired: self.watchLink.isPaired,
                isWatchAppInstalled: self.watchLink.isWatchAppInstalled,
                isWatchAppUpdateWaiting: isWatchAppUpdateWaiting,
                facts: factsSnapshot
            )
        }
        self.watchLink.noteStuck(input)
        let recordingStatus = watchRecordingStatus(
            context: input.watchStatus,
            now: input.now,
            lastReceivedAt: input.lastReceivedAt,
            stoppedItselfSince: input.watchStoppedItselfSince
        )
        let waiting = WatchPipelineReducer.waitingBreakdown(input)
        let steadyVerdict = WatchSteadyVerdictReducer.reduce(
            input,
            waiting: waiting,
            facts: factsSnapshot,
            calendar: .current,
            keepsMore: keepsMore || self.watchUploaderHolder.keepsGlow,
            queueReady: self.watchUploaderHolder.queueReady,
            hasWatchGlow: self.watchUploaderHolder.hasWatchGlow
        )

        return WatchPipelineAssembly(
            input: input,
            session: sessionReadiness,
            recordingStatus: recordingStatus,
            waiting: waiting,
            steadyVerdict: steadyVerdict
        )
    }

    private static let unusedDiagnosticString: DiagnosticAvailability<String> = .unavailable(reason: "")
    private static let unusedDiagnosticDouble: DiagnosticAvailability<Double> = .unavailable(reason: "")
    private static let unusedDiagnosticBool: DiagnosticAvailability<Bool> = .unavailable(reason: "")
    private static let unusedLedgerSnapshot: DiagnosticAvailability<WatchSegmentLedgerReadSnapshot> = .unavailable(reason: "")
    private static let unusedPhoneHistory: DiagnosticAvailability<WatchPhoneSessionHistoryInput> = .unavailable(reason: "")
    private static let emptyACKQueueSnapshot = WatchRelayACKQueueSnapshot()

    func lane(now: Date) -> PhoneWatchSourceLane {
        Self.resolveLane(
            now: now,
            watchStatus: self.watchLink.watchStatus,
            nonTerminalCount: self.watchSegmentLedger.nonTerminalCount,
            oldestNonTerminalReceivedAt: self.watchSegmentLedger.oldestNonTerminalReceivedAt,
            pendingCount: self.watchUploaderHolder.pendingCount,
            failedCount: self.watchUploaderHolder.failedCount,
            inFlightCount: self.watchUploaderHolder.inFlightCount,
            lastReceivedAt: self.receiver?.lastReceivedAt,
            isSupported: self.watchLink.isSupported,
            isPaired: self.watchLink.isPaired,
            isWatchAppInstalled: self.watchLink.isWatchAppInstalled,
            activationState: self.watchLink.activationState,
            activationFailed: self.watchLink.activationFailed,
            isJournalReachable: self.connectionSyncModel.isJournalReachableNow,
            watchDiagnostics: self.watchLink.watchDiagnosticsEnvelopeResult,
            iphoneAppBuild: WatchDiagnosticsIPhoneEnvironment.cachedAppBuild,
            factsSnapshot: self.watchSourceFacts.snapshot,
            stoppedItselfRecord: self.watchLink.stoppedItselfRecord,
            readPhoneSessionHistory: {
                self.phoneSessionHistoryStore.readSnapshot(asOf: now).value?.entries ?? []
            },
            noteStuck: { self.watchLink.noteStuck($0) }
        )
    }

    static func resolveLane(
        now: Date,
        watchStatus: WatchStatusContext?,
        nonTerminalCount: Int,
        oldestNonTerminalReceivedAt: Date?,
        pendingCount: Int,
        failedCount: Int,
        inFlightCount: Int,
        lastReceivedAt: Date?,
        isSupported: Bool,
        isPaired: Bool,
        isWatchAppInstalled: Bool,
        activationState: WCSessionActivationState,
        activationFailed: Bool,
        isJournalReachable: Bool,
        watchDiagnostics: WatchRelayDiagnosticsEnvelopeResult,
        iphoneAppBuild: DiagnosticAvailability<String>,
        factsSnapshot: WatchSourceFacts.Snapshot,
        stoppedItselfRecord: WatchStoppedItselfRecord?,
        readPhoneSessionHistory: () -> [WatchCaptureSessionHistoryEntry],
        noteStuck: (WatchPipelineInput) -> Void
    ) -> PhoneWatchSourceLane {
        let needsHistoryEntries: Bool
        if let status = watchStatus,
           WatchStoppedItselfClock.isStoppedItself(status),
           status.sessionID != nil {
            needsHistoryEntries = true
        } else {
            needsHistoryEntries = false
        }
        let historyEntries = needsHistoryEntries ? readPhoneSessionHistory() : []
        let laneInput = WatchPipelineInput(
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
            iphoneAppMarketingVersion: Self.unusedDiagnosticString,
            iphoneAppBuild: iphoneAppBuild,
            iOSVersion: Self.unusedDiagnosticString,
            iphoneBatteryLevel: Self.unusedDiagnosticDouble,
            iphoneBatteryState: Self.unusedDiagnosticString,
            iphoneLowPowerModeEnabled: Self.unusedDiagnosticBool,
            iphoneThermalState: Self.unusedDiagnosticString,
            phoneLedgerSnapshot: Self.unusedLedgerSnapshot,
            iphoneACKQueueSnapshot: Self.emptyACKQueueSnapshot,
            phoneSessionHistory: Self.unusedPhoneHistory,
            watchStoppedItselfSince: WatchStoppedItselfClock.since(
                context: watchStatus,
                historyEntries: historyEntries,
                record: stoppedItselfRecord
            )
        )
        let isWatchAppUpdateWaiting = WatchPipelineReducer.isWatchAppUpdateWaiting(laneInput)
        let sessionReadiness = watchSessionReadiness(
            isSupported: isSupported,
            activationState: activationState,
            activationFailed: activationFailed
        ) {
            watchActivatedReadiness(
                isPaired: isPaired,
                isWatchAppInstalled: isWatchAppInstalled,
                isWatchAppUpdateWaiting: isWatchAppUpdateWaiting,
                facts: factsSnapshot
            )
        }
        noteStuck(laneInput)
        let recordingStatus = watchRecordingStatus(
            context: laneInput.watchStatus,
            now: laneInput.now,
            lastReceivedAt: laneInput.lastReceivedAt,
            stoppedItselfSince: laneInput.watchStoppedItselfSince
        )
        let waiting = WatchPipelineReducer.waitingBreakdown(laneInput)
        return phoneWatchSourceLane(
            session: sessionReadiness,
            flow: WatchInstalledFlowInput(
                stuck: WatchPipelineReducer.stuckState(laneInput),
                recordingStatus: recordingStatus,
                waiting: waiting
            )
        )
    }

    nonisolated static func phoneSessionHistoryInput(
        from snapshot: DiagnosticAvailability<WatchPhoneSessionHistorySnapshot>
    ) -> DiagnosticAvailability<WatchPhoneSessionHistoryInput> {
        guard case let .available(rawSnapshot) = snapshot else {
            return .unavailable(reason: snapshot.unavailableReason ?? SourceVocabulary.watchDiagnosticsUnavailable)
        }

        let sessionsNotReceived: DiagnosticAvailability<Int>
        switch (rawSnapshot.adjustedWatchStarted, rawSnapshot.counterEpoch) {
        case let (.available(adjustedWatchStarted), .available(counterEpoch)):
            guard rawSnapshot.baselineEpoch == counterEpoch,
                  let baselineAdjustedWatchStarted = rawSnapshot.baselineAdjustedWatchStarted,
                  let baselineDistinctMerged = rawSnapshot.baselineDistinctMerged
            else {
                sessionsNotReceived = .unavailable(reason: SourceVocabulary.watchDiagnosticsUnavailable)
                break
            }
            let watchDelta = adjustedWatchStarted - baselineAdjustedWatchStarted
            let mergedDelta = rawSnapshot.distinctMergedTotal - baselineDistinctMerged
            guard watchDelta >= 0, mergedDelta >= 0 else {
                sessionsNotReceived = .unavailable(reason: SourceVocabulary.watchDiagnosticsUnavailable)
                break
            }
            let value = watchDelta - mergedDelta
            sessionsNotReceived = value >= 0
                ? .available(value)
                : .unavailable(reason: SourceVocabulary.watchDiagnosticsUnavailable)
        case let (.unavailable(reason), _), let (_, .unavailable(reason)):
            sessionsNotReceived = .unavailable(reason: reason)
        }

        return .available(WatchPhoneSessionHistoryInput(
            entries: rawSnapshot.entries,
            retainedCount: rawSnapshot.retainedCount,
            retentionDays: rawSnapshot.retentionDays,
            droppedAsOlderThanRetentionWindow: rawSnapshot.prunedForAgeTotal,
            sessionsNotReceived: sessionsNotReceived
        ))
    }
    // KILL-LIST-EXEMPT:END
}

@MainActor
private struct WatchDiagnosticsIPhoneEnvironment {
    let appMarketingVersion: DiagnosticAvailability<String>
    let appBuild: DiagnosticAvailability<String>
    let iOSVersion: DiagnosticAvailability<String>
    let batteryLevel: DiagnosticAvailability<Double>
    let batteryState: DiagnosticAvailability<String>
    let lowPowerModeEnabled: DiagnosticAvailability<Bool>
    let thermalState: DiagnosticAvailability<String>

    static let cachedAppMarketingVersion: DiagnosticAvailability<String> = Self.bundleString("CFBundleShortVersionString")
    static let cachedAppBuild: DiagnosticAvailability<String> = Self.bundleString("CFBundleVersion")

    static func current() -> Self {
        let device = UIDevice.current
        let previousBatteryMonitoring = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        let batteryLevel = device.batteryLevel >= 0
            ? DiagnosticAvailability<Double>.available(Double(device.batteryLevel))
            : DiagnosticAvailability<Double>.unavailable(reason: AppStrings.ios_watch_notprovided())
        let batteryState = DiagnosticAvailability<String>.available(Self.batteryStateString(device.batteryState))
        device.isBatteryMonitoringEnabled = previousBatteryMonitoring

        return Self(
            appMarketingVersion: Self.cachedAppMarketingVersion,
            appBuild: Self.cachedAppBuild,
            iOSVersion: .available(device.systemVersion),
            batteryLevel: batteryLevel,
            batteryState: batteryState,
            lowPowerModeEnabled: .available(ProcessInfo.processInfo.isLowPowerModeEnabled),
            thermalState: .available(Self.thermalStateString(ProcessInfo.processInfo.thermalState))
        )
    }

    private static func bundleString(_ key: String) -> DiagnosticAvailability<String> {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty
        else {
            return .unavailable(reason: AppStrings.ios_watch_notprovided())
        }
        return .available(value)
    }

    private static func batteryStateString(_ state: UIDevice.BatteryState) -> String {
        switch state {
        case .unknown:
            "unknown"
        case .unplugged:
            "unplugged"
        case .charging:
            "charging"
        case .full:
            "full"
        @unknown default:
            "unknown"
        }
    }

    private static func thermalStateString(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal:
            "nominal"
        case .fair:
            "fair"
        case .serious:
            "serious"
        case .critical:
            "critical"
        @unknown default:
            "unknown"
        }
    }
}
#endif
