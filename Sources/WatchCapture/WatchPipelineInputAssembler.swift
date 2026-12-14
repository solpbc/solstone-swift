#if os(iOS)
// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SwiftUI
import UIKit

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

    func assembly(now: Date) -> WatchPipelineAssembly {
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
            calendar: .current
        )

        return WatchPipelineAssembly(
            input: input,
            session: sessionReadiness,
            recordingStatus: recordingStatus,
            waiting: waiting,
            steadyVerdict: steadyVerdict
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
            appMarketingVersion: Self.bundleString("CFBundleShortVersionString"),
            appBuild: Self.bundleString("CFBundleVersion"),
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
