// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import BackgroundTasks
import Foundation
import Observation
import UIKit
import os

private let exportBgLog = Logger(subsystem: "app.solstone.swift", category: "export-background")

/// Snapshot of an active journal export download tracked by `BGContinuedProcessingTask`.
nonisolated struct ExportBackgroundDownloadTarget: Equatable, Sendable {
    let exportID: String
    let filename: String
    let bytesWritten: Int64
    let bytesTotal: Int64
    let phase: String
}

/// Manages a dedicated `BGContinuedProcessingTask` for native journal export downloads on
/// iPhone and iPad. Keeps the SPL tunnel alive across brief background transitions, updates
/// `task.progress` on confirmed written bytes with privacy-safe Lock Screen copy (never showing
/// file names), and pauses cleanly on OS expiration without removing the resumable `.part` file
/// in the owner's chosen folder.
@MainActor
@Observable
final class ExportBackgroundDownloadCoordinator {
    static let taskIdentifierPrefix = "app.solstone.swift.export-download"
    static let defaultReconnectGraceTimeout: TimeInterval = 30

    enum Outcome: Equatable {
        case completed
        case paused
        case stopped
    }

    private struct AppliedSystemState: Equatable {
        let completedUnits: Int
        let totalUnits: Int
        let title: String
        let subtitle: String
    }

    private(set) var isRunning = false
    /// `true` strictly while iOS is executing `runTask` so `BackgroundDrainCoordinator`
    /// preserves the live tunnel only when the OS actually grants continued processing.
    private(set) var isSustainingBackground = false
    private(set) var lastOutcome: Outcome?

    @ObservationIgnored private let activeTarget: () -> ExportBackgroundDownloadTarget?
    @ObservationIgnored private let isConnected: () -> Bool
    @ObservationIgnored private let onExpirePause: () -> Void
    @ObservationIgnored private let shouldDisconnectOnExit: () -> Bool
    @ObservationIgnored private let disconnect: () async -> Void
    @ObservationIgnored private let isBackgroundRefreshAvailable: () -> Bool
    @ObservationIgnored private let scheduling: any FinishSyncingScheduling
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private let settleInterval: Duration
    @ObservationIgnored private let reconnectGraceTimeout: TimeInterval
    @ObservationIgnored private let loopback: LoopbackGuard

    @ObservationIgnored private var expired = false
    @ObservationIgnored private var submitGeneration: UInt64 = 0
    @ObservationIgnored private var pendingTaskIdentifier: String?
    @ObservationIgnored private var launchedTaskIdentifier: String?
    @ObservationIgnored private var activeTaskHandle: (any FinishSyncingTaskHandle)?
    @ObservationIgnored private var lastObservedTarget: ExportBackgroundDownloadTarget?
    @ObservationIgnored private var lastAppliedSystemState: AppliedSystemState?
    @ObservationIgnored private var lastProgressTotalUnits = 1

    init(
        activeTarget: @escaping () -> ExportBackgroundDownloadTarget?,
        isConnected: @escaping () -> Bool,
        onExpirePause: @escaping () -> Void,
        shouldDisconnectOnExit: @escaping () -> Bool = { false },
        disconnect: @escaping () async -> Void = {},
        isBackgroundRefreshAvailable: @escaping () -> Bool = {
            UIApplication.shared.backgroundRefreshStatus == .available
        },
        scheduling: any FinishSyncingScheduling = BGTaskSchedulerAdapter(),
        clock: any ObserverClock = SystemObserverClock(),
        settleInterval: Duration = .seconds(1),
        reconnectGraceTimeout: TimeInterval = ExportBackgroundDownloadCoordinator.defaultReconnectGraceTimeout,
        loopback: LoopbackGuard = .shared
    ) {
        self.activeTarget = activeTarget
        self.isConnected = isConnected
        self.onExpirePause = onExpirePause
        self.shouldDisconnectOnExit = shouldDisconnectOnExit
        self.disconnect = disconnect
        self.isBackgroundRefreshAvailable = isBackgroundRefreshAvailable
        self.scheduling = scheduling
        self.clock = clock
        self.settleInterval = settleInterval
        self.reconnectGraceTimeout = max(0, reconnectGraceTimeout)
        self.loopback = loopback
    }

    nonisolated static func progressUnits(bytesWritten: Int64, bytesTotal: Int64) -> (completed: Int, total: Int) {
        let safeTotal = max(Int64(1), bytesTotal)
        let safeWritten = min(max(Int64(0), bytesWritten), safeTotal)
        if safeTotal <= 1024 {
            return (Int(safeWritten), Int(safeTotal))
        }
        let totalKiB = max(1, Int((safeTotal + 1023) / 1024))
        let writtenKiB = min(totalKiB, Int(safeWritten / 1024))
        let clamped = (safeWritten < safeTotal && writtenKiB >= totalKiB) ? max(0, totalKiB - 1) : writtenKiB
        return (clamped, totalKiB)
    }

    @discardableResult
    func submitIfNeeded(target: ExportBackgroundDownloadTarget) -> Task<Void, Never>? {
        self.lastObservedTarget = target
        guard !self.isRunning else {
            if let handle = self.activeTaskHandle {
                self.applyProgress(to: handle, target: target)
            }
            return nil
        }
        guard self.isBackgroundRefreshAvailable() else {
            exportBgLog.info("export-background: skipping submit; background refresh unavailable")
            return nil
        }
        self.lastOutcome = nil
        let identifier = Self.taskIdentifierPrefix + "." + UUID().uuidString
        self.submitGeneration &+= 1
        let generation = self.submitGeneration
        self.isRunning = true
        self.pendingTaskIdentifier = identifier
        self.launchedTaskIdentifier = nil

        let didRegister = self.scheduling.register(identifier: identifier) { [weak self] handle in
            guard let self else {
                handle.complete(success: false)
                return
            }
            guard self.submitGeneration == generation else {
                handle.complete(success: false)
                return
            }
            self.launchedTaskIdentifier = identifier
            self.pendingTaskIdentifier = nil
            self.isSustainingBackground = true
            Task { @MainActor in
                await self.runTask(handle)
            }
        }
        guard didRegister else {
            self.isRunning = false
            self.pendingTaskIdentifier = nil
            exportBgLog.notice("export-background: dynamic registration unavailable for \(identifier, privacy: .public)")
            return nil
        }

        let title = AppStrings.ios_app_exportbgsystemtitle()
        let subtitle = Self.activeSubtitle(for: target)
        return Task { @MainActor [weak self] in
            guard let self, self.submitGeneration == generation else { return }
            do {
                try await self.scheduling.submit(
                    identifier: identifier,
                    title: title,
                    subtitle: subtitle
                )
                if self.submitGeneration != generation && self.launchedTaskIdentifier != identifier {
                    self.scheduling.cancel(identifier: identifier)
                } else {
                    exportBgLog.info("export-background: submitted id=\(identifier, privacy: .public)")
                }
            } catch {
                guard self.submitGeneration == generation,
                      self.launchedTaskIdentifier != identifier,
                      !self.isSustainingBackground
                else {
                    return
                }
                self.isRunning = false
                self.pendingTaskIdentifier = nil
                exportBgLog.notice("export-background: submit declined: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func handleProgress(_ target: ExportBackgroundDownloadTarget) {
        self.lastObservedTarget = target
        if let handle = self.activeTaskHandle {
            self.applyProgress(to: handle, target: target)
            return
        }
        // Clean up an unlaunched `.queue` request if the download reached a terminal phase
        // in the foreground before iOS ever launched `runTask`.
        let isTerminalPhase = target.phase != "transferring" && target.phase != "verifying"
        if isTerminalPhase && self.isRunning && !self.isSustainingBackground && self.launchedTaskIdentifier == nil {
            if let pendingID = self.pendingTaskIdentifier {
                self.scheduling.cancel(identifier: pendingID)
            }
            self.submitGeneration &+= 1
            self.pendingTaskIdentifier = nil
            self.isRunning = false
        }
    }

    func runTask(_ handle: any FinishSyncingTaskHandle) async {
        exportBgLog.info("export-background: runTask started")
        self.expired = false
        self.pendingTaskIdentifier = nil
        let reason = self.loopback.reason(.export)
        handle.setExpirationHandler { [weak self] in
            // On this thread, before iOS gets it back. The rest may wait for the main actor.
            reason.end()
            onMainActor { [weak self] in
                self?.expired = true
                self?.onExpirePause()
            }
        }
        reason.begin()
        self.isRunning = true
        self.isSustainingBackground = true
        self.activeTaskHandle = handle
        self.lastAppliedSystemState = nil
        defer {
            self.activeTaskHandle = nil
            self.lastAppliedSystemState = nil
            self.launchedTaskIdentifier = nil
            self.isSustainingBackground = false
            self.isRunning = false
        }

        if let target = self.activeTarget() ?? self.lastObservedTarget {
            self.lastObservedTarget = target
            self.applyProgress(to: handle, target: target)
        } else {
            self.lastProgressTotalUnits = 1
            handle.setProgressTotal(1)
            handle.setProgressCompleted(0)
            handle.updateTitle(
                AppStrings.ios_app_exportbgsystemtitle(),
                subtitle: AppStrings.ios_app_exportbgsystempreparing()
            )
        }

        var disconnectedSince: Date?
        while !self.expired && !handle.isCancelled {
            guard let current = self.activeTarget() else { break }
            self.lastObservedTarget = current
            self.applyProgress(to: handle, target: current)
            if current.phase != "transferring" && current.phase != "verifying" {
                break
            }
            if !self.isConnected() {
                let now = self.clock.now()
                if disconnectedSince == nil { disconnectedSince = now }
                if let since = disconnectedSince, now.timeIntervalSince(since) >= self.reconnectGraceTimeout {
                    break
                }
            } else {
                disconnectedSince = nil
            }
            do {
                try await self.clock.sleep(for: self.settleInterval)
            } catch {
                break
            }
        }

        let finalTarget = self.activeTarget() ?? self.lastObservedTarget
        let completedCleanly = !self.expired && !handle.isCancelled && finalTarget?.phase == "saved"
        let resumablePause = !completedCleanly && (self.expired || finalTarget?.phase == "paused" || finalTarget?.phase == "transferring" || finalTarget?.phase == "verifying")
        if completedCleanly {
            handle.setProgressTotal(self.lastProgressTotalUnits)
            handle.setProgressCompleted(self.lastProgressTotalUnits)
            handle.updateTitle(
                AppStrings.ios_app_exportbgsystemdonetitle(),
                subtitle: AppStrings.ios_app_exportbgsystemdonesubtitle()
            )
            self.lastOutcome = .completed
        } else if resumablePause {
            if self.expired || handle.isCancelled {
                self.onExpirePause()
            }
            handle.updateTitle(
                AppStrings.ios_app_exportbgsystempausedtitle(),
                subtitle: Self.pausedSubtitle(for: finalTarget)
            )
            self.lastOutcome = .paused
        } else {
            handle.updateTitle(
                AppStrings.ios_app_exportbgsystemstoppedtitle(),
                subtitle: AppStrings.ios_app_exportbgsystemstoppedsubtitle()
            )
            self.lastOutcome = .stopped
        }

        // iOS can suspend the app once it is told, so nothing may be sending by then.
        self.isSustainingBackground = false
        reason.end()
        handle.complete(success: completedCleanly)
        self.activeTaskHandle = nil
        self.lastAppliedSystemState = nil
        self.launchedTaskIdentifier = nil
        if self.shouldDisconnectOnExit() {
            await self.disconnect()
        }
        self.isRunning = false
    }

    private func applyProgress(to handle: any FinishSyncingTaskHandle, target: ExportBackgroundDownloadTarget) {
        guard target.phase == "transferring" || target.phase == "verifying" else { return }
        let units = Self.progressUnits(bytesWritten: target.bytesWritten, bytesTotal: target.bytesTotal)
        let title = AppStrings.ios_app_exportbgsystemtitle()
        let subtitle = Self.activeSubtitle(for: target)
        let nextState = AppliedSystemState(
            completedUnits: units.completed,
            totalUnits: units.total,
            title: title,
            subtitle: subtitle
        )
        guard nextState != self.lastAppliedSystemState else { return }
        self.lastAppliedSystemState = nextState
        self.lastProgressTotalUnits = units.total
        handle.setProgressTotal(units.total)
        handle.setProgressCompleted(units.completed)
        handle.updateTitle(title, subtitle: subtitle)
    }

    private nonisolated static func activeSubtitle(for target: ExportBackgroundDownloadTarget) -> String {
        if target.phase == "verifying" {
            return AppStrings.ios_app_exportbgsystemchecking()
        }
        if target.bytesTotal > 0 {
            let written = min(max(Int64(0), target.bytesWritten), target.bytesTotal)
            return AppStrings.ios_app_exportbgsystembytesubtitle(
                ImportByteFormat.bytes(written),
                ImportByteFormat.bytes(target.bytesTotal)
            )
        }
        return AppStrings.ios_app_exportbgsystempreparing()
    }

    private nonisolated static func pausedSubtitle(for target: ExportBackgroundDownloadTarget?) -> String {
        if let target, target.bytesTotal > 0 {
            let written = min(max(Int64(0), target.bytesWritten), target.bytesTotal)
            return AppStrings.ios_app_exportbgsystembytesubtitle(
                ImportByteFormat.bytes(written),
                ImportByteFormat.bytes(target.bytesTotal)
            )
        }
        return AppStrings.ios_app_exportbgsystempausedfallback()
    }
}
