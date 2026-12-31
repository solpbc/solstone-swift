// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import BackgroundTasks
import Foundation
import Observation
import UIKit
import os

private let finishSyncingLog = Logger(subsystem: "app.solstone.swift", category: "finish-syncing")

/// Submits a `BGContinuedProcessingTaskRequest` off the main actor using iOS 27's async
/// `submitTaskRequest(_:)` API (capturing all error conditions) with iOS 26 fallback.
nonisolated func submitContinuedProcessingRequest(
    identifier: String,
    title: String,
    subtitle: String
) async throws {
    let request = BGContinuedProcessingTaskRequest(
        identifier: identifier,
        title: title,
        subtitle: subtitle
    )
    request.strategy = .queue
    request.requiredResources = []
    if #available(iOS 27.0, *) {
        try await BGTaskScheduler.shared.submitTaskRequest(request)
    } else {
        try BGTaskScheduler.shared.submit(request)
    }
}

/// Submits a `BGAppRefreshTaskRequest` off the main actor using iOS 27's async API with iOS 26 fallback.
nonisolated func submitAppRefreshTaskRequest(
    identifier: String,
    earliestBeginDate: Date?
) async throws {
    let request = BGAppRefreshTaskRequest(identifier: identifier)
    request.earliestBeginDate = earliestBeginDate
    if #available(iOS 27.0, *) {
        try await BGTaskScheduler.shared.submitTaskRequest(request)
    } else {
        try BGTaskScheduler.shared.submit(request)
    }
}

/// Submits a `BGProcessingTaskRequest` off the main actor using iOS 27's async API with iOS 26 fallback.
nonisolated func submitProcessingTaskRequest(
    identifier: String,
    requiresNetworkConnectivity: Bool,
    requiresExternalPower: Bool,
    earliestBeginDate: Date?
) async throws {
    let request = BGProcessingTaskRequest(identifier: identifier)
    request.requiresNetworkConnectivity = requiresNetworkConnectivity
    request.requiresExternalPower = requiresExternalPower
    request.earliestBeginDate = earliestBeginDate
    if #available(iOS 27.0, *) {
        try await BGTaskScheduler.shared.submitTaskRequest(request)
    } else {
        try BGTaskScheduler.shared.submit(request)
    }
}

/// At once if this is the main thread already.
nonisolated func onMainActor(_ run: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated { run() }
    } else {
        Task { @MainActor in run() }
    }
}

@MainActor
protocol FinishSyncingTaskHandle: AnyObject {
    var isCancelled: Bool { get }
    func setProgressTotal(_ total: Int)
    func setProgressCompleted(_ completed: Int)
    func updateTitle(_ title: String, subtitle: String)
    /// iOS may call it on any thread, and can suspend the app once it returns.
    func setExpirationHandler(_ handler: @escaping @Sendable () -> Void)
    func complete(success: Bool)
}

@MainActor
protocol FinishSyncingScheduling {
    func register(identifier: String, launchHandler: @escaping @MainActor (any FinishSyncingTaskHandle) -> Void) -> Bool
    func submit(identifier: String, title: String, subtitle: String) async throws
    func cancel(identifier: String)
}

extension FinishSyncingScheduling {
    func cancel(identifier: String) {}
}

@MainActor
final class BGTaskSchedulerAdapter: FinishSyncingScheduling {
    func register(identifier: String, launchHandler: @escaping @MainActor (any FinishSyncingTaskHandle) -> Void) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                guard let continuedTask = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                launchHandler(BGContinuedProcessingTaskHandle(continuedTask))
            }
        }
    }

    func submit(identifier: String, title: String, subtitle: String) async throws {
        try await submitContinuedProcessingRequest(
            identifier: identifier,
            title: title,
            subtitle: subtitle
        )
    }

    func cancel(identifier: String) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }
}

@MainActor
final class BGContinuedProcessingTaskHandle: FinishSyncingTaskHandle {
    private let task: BGContinuedProcessingTask

    init(_ task: BGContinuedProcessingTask) {
        self.task = task
    }

    var isCancelled: Bool {
        self.task.progress.isCancelled
    }

    func setProgressTotal(_ total: Int) {
        self.task.progress.totalUnitCount = Int64(total)
    }

    func setProgressCompleted(_ completed: Int) {
        self.task.progress.completedUnitCount = Int64(completed)
    }

    func updateTitle(_ title: String, subtitle: String) {
        self.task.updateTitle(title, subtitle: subtitle)
    }

    func setExpirationHandler(_ handler: @escaping @Sendable () -> Void) {
        self.task.expirationHandler = handler
    }

    func complete(success: Bool) {
        self.task.setTaskCompleted(success: success)
    }
}

/// Snapshot of live sendable upload bytes tracked by the unified background-sync coordinator.
nonisolated struct FinishSyncingByteSnapshot: Equatable, Sendable {
    var totalBytes: Int64
    var remainingBytes: Int64
    var isChecking: Bool

    static let empty = FinishSyncingByteSnapshot(totalBytes: 0, remainingBytes: 0, isChecking: false)
}

@MainActor
@Observable
final class FinishSyncingCoordinator {
    nonisolated static let backlogThreshold = 25
    nonisolated static let byteThreshold: Int64 = ResumableImportDefaults.thresholdBytes
    nonisolated static let defaultReconnectGraceTimeout: TimeInterval = 30
    nonisolated static let taskIdentifierPrefix = "app.solstone.swift.finish-syncing"

    enum Availability: Equatable {
        case ready
        case unavailable(reason: String)
    }

    enum Outcome: Equatable {
        case completed
        case paused
    }

    enum CardState: Equatable {
        case hidden
        case idle
        case inProgress
        case completed
        case paused
        case unavailable(reason: String)
    }

    private struct AppliedSystemState: Equatable {
        let completedUnits: Int
        let totalUnits: Int
        let title: String
        let subtitle: String
    }

    private(set) var availability: Availability = .ready
    private(set) var isCapable: Bool = true
    private(set) var isBackgroundRefreshAvailable: Bool
    private(set) var isFinishing = false
    /// `true` strictly while iOS has launched `runTask` for a continued-processing request.
    /// A `.queue` submission that has not launched (or was abandoned before launch) never sets this,
    /// so `BackgroundDrainCoordinator` still drains and disconnects if the task never starts.
    private(set) var isSustainingBackground = false
    private var outcome: Outcome?
    /// Nothing says it finished while this device keeps something a run can't send.
    var lastOutcome: Outcome? {
        guard self.outcome == .completed else { return self.outcome }
        let held = self.heldTotals()
        return self.keepsMore() || held.pending > 0 || held.failed > 0 ? nil : .completed
    }
    /// Tracks whether the active or most recent run included an import so `ImportView` remains
    /// domain-scoped without showing passive non-import runs.
    private(set) var activeRunIncludesImport = false

    @ObservationIgnored private let totals: () -> (failed: Int, pending: Int)
    @ObservationIgnored private let heldTotals: () -> (failed: Int, pending: Int)
    @ObservationIgnored private let byteProgress: () -> FinishSyncingByteSnapshot
    @ObservationIgnored private let hasSendableImport: () -> Bool
    @ObservationIgnored private let inFlight: () -> Int
    @ObservationIgnored private let backoff: () -> TransferBackoffStatus
    @ObservationIgnored private let drive: () async -> Void
    @ObservationIgnored private let setPacingMode: (TransferPacingMode) async -> Void
    @ObservationIgnored private let isConnected: () -> Bool
    @ObservationIgnored private let shouldDisconnectOnExit: () -> Bool
    @ObservationIgnored private let disconnect: () async -> Void
    @ObservationIgnored private let onPausedWithBacklog: () async -> Void
    @ObservationIgnored private let keepsMore: () -> Bool
    @ObservationIgnored private let backgroundRefreshAvailableProvider: () -> Bool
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
    @ObservationIgnored private var activeDriveTask: Task<Void, Never>?
    @ObservationIgnored private var activeSleepTask: Task<Void, any Error>?
    @ObservationIgnored private var lastAppliedSystemState: AppliedSystemState?
    @ObservationIgnored private var highWaterTotalBytes: Int64 = 0
    @ObservationIgnored private var highWaterCompletedUnits = 0
    @ObservationIgnored private var initialItemBacklog = 0
    @ObservationIgnored private var lastProgressTotalUnits = 1
    @ObservationIgnored private var isDisconnectedInRun = false

    /// `totals` is what a run can send, and drives progress and the stop condition. `heldTotals`
    /// is everything still on this device and decides the outcome, so a run whose items the
    /// journal turned away never reads as done. It defaults to `totals`.
    init(
        totals: @escaping () -> (failed: Int, pending: Int),
        heldTotals: (() -> (failed: Int, pending: Int))? = nil,
        byteProgress: @escaping () -> FinishSyncingByteSnapshot = { .empty },
        hasSendableImport: @escaping () -> Bool = { false },
        inFlight: @escaping () -> Int,
        backoff: @escaping () -> TransferBackoffStatus,
        drive: @escaping () async -> Void,
        setPacingMode: @escaping (TransferPacingMode) async -> Void,
        isConnected: @escaping () -> Bool,
        shouldDisconnectOnExit: @escaping () -> Bool = { true },
        disconnect: @escaping () async -> Void,
        onPausedWithBacklog: @escaping () async -> Void = {},
        keepsMore: @escaping () -> Bool = { false },
        isBackgroundRefreshAvailable: @escaping () -> Bool = {
            UIApplication.shared.backgroundRefreshStatus == .available
        },
        scheduling: any FinishSyncingScheduling = BGTaskSchedulerAdapter(),
        clock: any ObserverClock = SystemObserverClock(),
        settleInterval: Duration = .seconds(2),
        reconnectGraceTimeout: TimeInterval = FinishSyncingCoordinator.defaultReconnectGraceTimeout,
        loopback: LoopbackGuard = .shared
    ) {
        self.totals = totals
        self.heldTotals = heldTotals ?? totals
        self.byteProgress = byteProgress
        self.hasSendableImport = hasSendableImport
        self.inFlight = inFlight
        self.backoff = backoff
        self.drive = drive
        self.setPacingMode = setPacingMode
        self.isConnected = isConnected
        self.shouldDisconnectOnExit = shouldDisconnectOnExit
        self.disconnect = disconnect
        self.onPausedWithBacklog = onPausedWithBacklog
        self.keepsMore = keepsMore
        self.backgroundRefreshAvailableProvider = isBackgroundRefreshAvailable
        self.isBackgroundRefreshAvailable = isBackgroundRefreshAvailable()
        self.scheduling = scheduling
        self.clock = clock
        self.settleInterval = settleInterval
        self.reconnectGraceTimeout = max(0, reconnectGraceTimeout)
        self.loopback = loopback
    }

    /// Single source of truth for sendable backlog counts across all sources, tracked by SwiftUI
    /// `@Observable` when evaluated inside view `body`.
    var hasHeldItems: Bool { self.heldTotals().pending != self.totals().pending }

    func liveSendableTotals() -> (failed: Int, pending: Int) {
        self.totals()
    }

    /// Single source of truth for remaining sendable payload bytes across all sources.
    func liveSendableBytes() -> Int64 {
        self.byteProgress().remainingBytes
    }

    nonisolated static func cardState(
        isPaired: Bool,
        isConnected: Bool,
        isStalled: Bool = false,
        isSustaining: Bool,
        isCapable: Bool,
        isBackgroundRefreshAvailable: Bool = true,
        backlog: Int,
        sendableBytes: Int64 = 0,
        hasLargeImport: Bool = false,
        isFinishing: Bool,
        lastOutcome: Outcome?,
        availability: Availability = .ready,
        itemThreshold: Int = FinishSyncingCoordinator.backlogThreshold,
        byteThreshold: Int64 = FinishSyncingCoordinator.byteThreshold,
        awaitingMarkConfirmation: Bool
    ) -> CardState {
        if isFinishing { return .inProgress }
        if let lastOutcome {
            switch lastOutcome {
            case .completed: return .completed
            case .paused: return .paused
            }
        }
        if !isPaired || !isConnected || isStalled || isSustaining || !isCapable || !isBackgroundRefreshAvailable || awaitingMarkConfirmation {
            return .hidden
        }
        let meetsThreshold = backlog >= itemThreshold || sendableBytes >= byteThreshold || hasLargeImport
        guard meetsThreshold else { return .hidden }
        if case .unavailable(let reason) = availability {
            return .unavailable(reason: reason)
        }
        return .idle
    }

    /// Converts byte progress into bounded progress units (KiB for totals > 1 KiB) that advance
    /// monotonically without claiming 100% while sendable items remain unconfirmed.
    nonisolated static func progressUnits(
        completedBytes: Int64,
        totalBytes: Int64,
        hasRemainingItems: Bool
    ) -> (completed: Int, total: Int) {
        let safeTotal = max(Int64(1), totalBytes)
        let safeCompleted = min(max(Int64(0), completedBytes), safeTotal)
        if safeTotal <= 1024 {
            let total = Int(safeTotal)
            var completed = Int(safeCompleted)
            if hasRemainingItems && completed >= total {
                completed = max(0, total - 1)
            }
            return (completed, total)
        }
        let totalKiB = max(1, Int((safeTotal + 1023) / 1024))
        var completedKiB = min(totalKiB, Int(safeCompleted / 1024))
        if (hasRemainingItems || safeCompleted < safeTotal) && completedKiB >= totalKiB {
            completedKiB = max(0, totalKiB - 1)
        }
        return (completedKiB, totalKiB)
    }

    nonisolated static func unavailableReason(for code: BGTaskScheduler.Error.Code) -> String {
        switch code {
        case .unavailable: return SourceVocabulary.finishSyncingUnavailableUnavailable
        case .notPermitted: return SourceVocabulary.finishSyncingUnavailableNotPermitted
        case .tooManyPendingTaskRequests: return SourceVocabulary.finishSyncingUnavailableTooManyPending
        case .immediateRunIneligible: return SourceVocabulary.finishSyncingUnavailableImmediateIneligible
        @unknown default: return SourceVocabulary.finishSyncingUnavailableFallback
        }
    }

    /// Per iOS 26/27 `BGContinuedProcessingTask` semantics, `Info.plist` declares the wildcard
    /// pattern (`app.solstone.swift.finish-syncing.*`), while each concrete dynamic identifier
    /// (`app.solstone.swift.finish-syncing.<UUID>`) is registered dynamically in `submit()`.
    func registerLaunchHandler() {
        // Concrete per-run identifiers are registered dynamically before each submission.
    }

    /// Refreshes Background App Refresh availability on foreground entry, clears transient
    /// `.unavailable` errors, and cancels unlaunched `.queue` requests if foreground sync
    /// already emptied the queue.
    func refreshAvailability() {
        self.isBackgroundRefreshAvailable = self.backgroundRefreshAvailableProvider()
        self.cancelUnlaunchedIfQueueEmpty()
        if !self.isFinishing {
            self.availability = .ready
        }
    }

    private func cancelUnlaunchedIfQueueEmpty() {
        guard self.isFinishing, !self.isSustainingBackground, self.launchedTaskIdentifier == nil else {
            return
        }
        let current = self.totals()
        guard (current.failed + current.pending) == 0 && self.inFlight() == 0 else {
            return
        }
        if let pendingID = self.pendingTaskIdentifier {
            self.scheduling.cancel(identifier: pendingID)
        }
        self.submitGeneration &+= 1
        self.pendingTaskIdentifier = nil
        self.isFinishing = false
    }

    /// Explicit owner tap on the background-sync card.
    @discardableResult
    func submit(includesImport: Bool = false) -> Task<Void, Never>? {
        self.submitInternal(includesImport: includesImport, surfaceFailureToUser: true)
    }

    /// Automatic submission strictly for explicit owner-initiated transfer actions (e.g. picking
    /// or dropping a `>= 16 MiB` file in `ImportView`). Degrades silently if iOS declines.
    @discardableResult
    func submitAutoForUserAction(includesImport: Bool = true) -> Task<Void, Never>? {
        if self.isFinishing {
            if includesImport {
                self.activeRunIncludesImport = true
            }
            return nil
        }
        return self.submitInternal(includesImport: includesImport, surfaceFailureToUser: false)
    }

    /// Invoked whenever `TransferEngine` or `FoldersEngine` pushes fresh byte/segment progress
    /// or completes a foreground delivery: cancels an unlaunched `.queue` request if the queue
    /// already emptied in foreground, and advances `BGContinuedProcessingTask.progress` live.
    func handleProgressUpdate() {
        self.cancelUnlaunchedIfQueueEmpty()
        guard let handle = self.activeTaskHandle, !self.expired, !handle.isCancelled else { return }
        self.applySystemProgress(to: handle, paused: self.isDisconnectedInRun)
    }

    private func submitInternal(
        includesImport: Bool,
        surfaceFailureToUser: Bool
    ) -> Task<Void, Never>? {
        self.isBackgroundRefreshAvailable = self.backgroundRefreshAvailableProvider()
        guard self.isBackgroundRefreshAvailable,
              !self.isFinishing,
              case .ready = self.availability
        else {
            return nil
        }
        self.outcome = nil
        let remaining = self.totals()
        let backlog = remaining.failed + remaining.pending
        let bytes = self.byteProgress()
        let initialSubtitle = Self.initialSubtitle(
            bytes: bytes,
            remainingItems: backlog,
            nothingLeft: self.nothingLeftSubtitle
        )
        let identifier = Self.taskIdentifierPrefix + "." + UUID().uuidString
        self.submitGeneration &+= 1
        let generation = self.submitGeneration
        self.isFinishing = true
        self.activeRunIncludesImport = includesImport || self.hasSendableImport()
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
            // Synchronously mark launched & sustaining inside launchHandler to close the
            // 1-tick gap before the async Task enters `runTask`.
            self.launchedTaskIdentifier = identifier
            self.pendingTaskIdentifier = nil
            self.isSustainingBackground = true
            Task { @MainActor in
                await self.runTask(handle)
            }
        }
        guard didRegister else {
            self.isFinishing = false
            self.pendingTaskIdentifier = nil
            if surfaceFailureToUser {
                self.availability = .unavailable(reason: SourceVocabulary.finishSyncingUnavailableNotPermitted)
            } else {
                self.activeRunIncludesImport = false
            }
            finishSyncingLog.error("finish-syncing: dynamic registration failed for \(identifier, privacy: .public)")
            return nil
        }

        let title = SourceVocabulary.finishSyncingSystemTitle
        return Task { @MainActor [weak self] in
            guard let self, self.submitGeneration == generation else { return }
            do {
                try await self.scheduling.submit(
                    identifier: identifier,
                    title: title,
                    subtitle: initialSubtitle
                )
                if self.submitGeneration != generation && self.launchedTaskIdentifier != identifier {
                    self.scheduling.cancel(identifier: identifier)
                }
            } catch let error as BGTaskScheduler.Error {
                guard self.submitGeneration == generation,
                      self.launchedTaskIdentifier != identifier,
                      !self.isSustainingBackground
                else {
                    return
                }
                self.isFinishing = false
                self.pendingTaskIdentifier = nil
                if surfaceFailureToUser {
                    self.availability = .unavailable(reason: Self.unavailableReason(for: error.code))
                } else {
                    self.activeRunIncludesImport = false
                }
                finishSyncingLog.error("finish-syncing: submit failed: \(String(describing: error), privacy: .public)")
            } catch {
                guard self.submitGeneration == generation,
                      self.launchedTaskIdentifier != identifier,
                      !self.isSustainingBackground
                else {
                    return
                }
                self.isFinishing = false
                self.pendingTaskIdentifier = nil
                if surfaceFailureToUser {
                    self.availability = .unavailable(reason: SourceVocabulary.finishSyncingUnavailableFallback)
                } else {
                    self.activeRunIncludesImport = false
                }
                finishSyncingLog.error("finish-syncing: submit failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func runTask(_ handle: any FinishSyncingTaskHandle) async {
        self.expired = false
        self.isDisconnectedInRun = false
        self.pendingTaskIdentifier = nil
        self.isFinishing = true
        self.isSustainingBackground = true
        self.activeTaskHandle = handle
        self.lastAppliedSystemState = nil
        self.highWaterTotalBytes = 0
        self.highWaterCompletedUnits = 0
        self.lastProgressTotalUnits = 1

        let reason = self.loopback.reason(.finishSyncing)
        handle.setExpirationHandler { [weak self] in
            // On this thread, before iOS gets it back. The rest may wait for the main actor.
            reason.end()
            onMainActor { [weak self] in
                guard let self else { return }
                self.expired = true
                self.activeDriveTask?.cancel()
                self.activeSleepTask?.cancel()
            }
        }
        reason.begin()
        defer {
            self.activeDriveTask?.cancel()
            self.activeDriveTask = nil
            self.activeSleepTask?.cancel()
            self.activeSleepTask = nil
            self.activeTaskHandle = nil
            self.lastAppliedSystemState = nil
            self.launchedTaskIdentifier = nil
            self.isDisconnectedInRun = false
            self.isSustainingBackground = false
            self.isFinishing = false
        }

        await self.setPacingMode(.finishSyncing)

        let initial = self.totals()
        let backlog = initial.failed + initial.pending
        self.initialItemBacklog = backlog
        let initialBytes = self.byteProgress()
        self.highWaterTotalBytes = max(initialBytes.totalBytes, initialBytes.remainingBytes)
        self.applySystemProgress(to: handle, paused: !self.isConnected())

        var previousItems = backlog
        var previousRemainingBytes = initialBytes.remainingBytes
        var stalledRounds = 0
        var disconnectedSince: Date?

        drainLoop: while !self.expired && !handle.isCancelled {
            if !self.isConnected() {
                let now = self.clock.now()
                if disconnectedSince == nil {
                    disconnectedSince = now
                    self.isDisconnectedInRun = true
                    self.applySystemProgress(to: handle, paused: true)
                }
                if let since = disconnectedSince, now.timeIntervalSince(since) >= self.reconnectGraceTimeout {
                    break drainLoop
                }
                guard await self.cancellableSleep() else { break drainLoop }
                continue drainLoop
            }

            if disconnectedSince != nil {
                disconnectedSince = nil
                self.isDisconnectedInRun = false
                self.applySystemProgress(to: handle, paused: false)
            }

            guard !self.expired && !handle.isCancelled && !Task.isCancelled else { break drainLoop }
            let driveTask = Task { @MainActor in
                await self.drive()
            }
            self.activeDriveTask = driveTask
            await driveTask.value
            self.activeDriveTask = nil

            if self.expired || handle.isCancelled { break drainLoop }

            let current = self.totals()
            let total = current.failed + current.pending
            if total > 0 {
                self.applySystemProgress(to: handle, paused: false)
            }
            let currentBytes = self.byteProgress()
            let bytesAdvanced = currentBytes.remainingBytes < previousRemainingBytes
            if bytesAdvanced {
                previousRemainingBytes = currentBytes.remainingBytes
                stalledRounds = 0
            } else if currentBytes.remainingBytes > previousRemainingBytes {
                previousRemainingBytes = currentBytes.remainingBytes
            }

            let backoff = self.backoff()
            let decision = evaluateDrainRound(DrainRoundInput(
                previousTotal: previousItems,
                currentTotal: total,
                inFlight: self.inFlight(),
                stalledRounds: stalledRounds,
                backoffPendingCount: backoff.backoffPendingCount,
                endpointHeld: backoff.endpointHeld
            ))
            switch decision {
            case .finished:
                break drainLoop
            case .stalled:
                if bytesAdvanced {
                    previousItems = total
                    stalledRounds = 0
                    guard await self.cancellableSleep() else { break drainLoop }
                } else {
                    break drainLoop
                }
            case .keepGoing(let nextPrevious, let nextStalledRounds):
                previousItems = nextPrevious
                stalledRounds = bytesAdvanced ? 0 : nextStalledRounds
                guard await self.cancellableSleep() else { break drainLoop }
            }
        }

        let exitInFlight = self.inFlight()
        if self.expired {
            finishSyncingLog.info("finish-syncing: stopped at expiration with \(exitInFlight, privacy: .public) in-flight")
        } else {
            finishSyncingLog.info("finish-syncing: clean quiesce (in-flight \(exitInFlight, privacy: .public))")
        }

        let finalHeld = self.heldTotals()
        let remainingHeld = finalHeld.failed + finalHeld.pending
        let completedCleanly = !self.expired && !handle.isCancelled && remainingHeld == 0

        if completedCleanly {
            let finalTotalUnits = max(1, self.lastProgressTotalUnits)
            if self.lastAppliedSystemState?.totalUnits != finalTotalUnits {
                handle.setProgressTotal(finalTotalUnits)
            }
            if self.lastAppliedSystemState?.completedUnits != finalTotalUnits {
                handle.setProgressCompleted(finalTotalUnits)
            }
            if !self.keepsMore() {
                handle.updateTitle(
                    SourceVocabulary.finishSyncingSystemDoneTitle,
                    subtitle: SourceVocabulary.finishSyncingSystemDoneSubtitle
                )
            }
            self.outcome = .completed
        } else {
            let pausedSubtitle = self.pausedSystemSubtitle(remainingHeld: remainingHeld)
            handle.updateTitle(
                SourceVocabulary.finishSyncingSystemPausedTitle,
                subtitle: pausedSubtitle
            )
            self.outcome = .paused
            // Await unattended BGProcessingTask scheduling strictly before completing the
            // continued-processing task so iOS does not suspend mid-XPC.
            await self.onPausedWithBacklog()
        }

        // iOS can suspend the app once it is told, so nothing may be sending by then.
        self.isSustainingBackground = false
        reason.end()
        handle.complete(success: completedCleanly)
        await self.setPacingMode(.normal)
        self.activeTaskHandle = nil
        self.lastAppliedSystemState = nil
        self.launchedTaskIdentifier = nil
        self.isDisconnectedInRun = false
        if self.shouldDisconnectOnExit() {
            await self.disconnect()
        } else {
            finishSyncingLog.info("finish-syncing: foreground or sibling sustain active; keeping tunnel connected")
        }
        self.isFinishing = false
    }

    func dismissOutcome() {
        self.outcome = nil
        if !self.isFinishing {
            self.availability = .ready
        }
    }

    // MARK: - Helpers

    private func cancellableSleep() async -> Bool {
        guard !self.expired, !Task.isCancelled, self.activeTaskHandle?.isCancelled != true else {
            return false
        }
        let clock = self.clock
        let interval = self.settleInterval
        let sleepTask = Task {
            try await clock.sleep(for: interval)
        }
        self.activeSleepTask = sleepTask
        defer {
            if self.activeSleepTask == sleepTask {
                self.activeSleepTask = nil
            }
        }
        do {
            try await sleepTask.value
            return !self.expired && !Task.isCancelled && self.activeTaskHandle?.isCancelled != true
        } catch {
            return false
        }
    }

    private nonisolated static func initialSubtitle(
        bytes: FinishSyncingByteSnapshot,
        remainingItems: Int,
        nothingLeft: String
    ) -> String {
        let totalBytes = max(bytes.totalBytes, bytes.remainingBytes)
        if totalBytes > 0 {
            if bytes.isChecking {
                return SourceVocabulary.finishSyncingSystemChecking
            }
            let sent = max(Int64(0), totalBytes - bytes.remainingBytes)
            return SourceVocabulary.finishSyncingSystemByteSubtitle(
                sent: ImportByteFormat.bytes(sent),
                total: ImportByteFormat.bytes(totalBytes)
            )
        }
        if remainingItems > 0 {
            return SourceVocabulary.finishSyncingSystemSubtitle(remaining: remainingItems)
        }
        return nothingLeft
    }

    /// Nothing is left to send, which isn't everything while this device keeps something else.
    private var nothingLeftSubtitle: String {
        self.keepsMore() ? SourceVocabulary.finishSyncingSystemChecking : SourceVocabulary.finishSyncingSystemDoneSubtitle
    }

    private func applySystemProgress(to handle: any FinishSyncingTaskHandle, paused: Bool) {
        let current = self.totals()
        let remainingItems = current.failed + current.pending
        let held = self.heldTotals()
        let remainingHeld = held.failed + held.pending
        let hasAnyRemaining = remainingItems > 0 || remainingHeld > 0
        let bytes = self.byteProgress()
        self.highWaterTotalBytes = max(self.highWaterTotalBytes, bytes.totalBytes, bytes.remainingBytes)

        let units: (completed: Int, total: Int)
        let subtitle: String
        if self.highWaterTotalBytes > 0 {
            let sentBytes = max(Int64(0), self.highWaterTotalBytes - bytes.remainingBytes)
            let rawUnits = Self.progressUnits(
                completedBytes: sentBytes,
                totalBytes: self.highWaterTotalBytes,
                hasRemainingItems: hasAnyRemaining
            )
            // Keep NSProgress monotonic across transient single-POST retries without claiming 100%
            // before items actually confirm.
            let clampedHighWater = hasAnyRemaining
                ? min(self.highWaterCompletedUnits, max(0, rawUnits.total - 1))
                : min(self.highWaterCompletedUnits, rawUnits.total)
            let monotonicCompleted = max(clampedHighWater, rawUnits.completed)
            self.highWaterCompletedUnits = monotonicCompleted
            units = (completed: monotonicCompleted, total: rawUnits.total)
            if bytes.isChecking && !paused {
                subtitle = SourceVocabulary.finishSyncingSystemChecking
            } else if remainingItems == 0 && remainingHeld > 0 {
                subtitle = SourceVocabulary.finishSyncingSystemSubtitle(remaining: remainingHeld)
            } else {
                subtitle = SourceVocabulary.finishSyncingSystemByteSubtitle(
                    sent: ImportByteFormat.bytes(sentBytes),
                    total: ImportByteFormat.bytes(self.highWaterTotalBytes)
                )
            }
        } else {
            let totalItems = max(1, max(self.initialItemBacklog, max(remainingItems, remainingHeld)))
            let effectiveRemaining = remainingItems > 0 ? remainingItems : remainingHeld
            let completedItems = max(0, totalItems - effectiveRemaining)
            units = (completed: completedItems, total: totalItems)
            subtitle = effectiveRemaining > 0
                ? SourceVocabulary.finishSyncingSystemSubtitle(remaining: effectiveRemaining)
                : self.nothingLeftSubtitle
        }

        let title = paused
            ? SourceVocabulary.finishSyncingSystemPausedTitle
            : SourceVocabulary.finishSyncingSystemTitle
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

    private func pausedSystemSubtitle(remainingHeld: Int) -> String {
        let bytes = self.byteProgress()
        let totalBytes = max(self.highWaterTotalBytes, bytes.totalBytes, bytes.remainingBytes)
        if totalBytes > 0 && bytes.remainingBytes > 0 {
            let sentBytes = max(Int64(0), totalBytes - bytes.remainingBytes)
            return SourceVocabulary.finishSyncingSystemByteSubtitle(
                sent: ImportByteFormat.bytes(sentBytes),
                total: ImportByteFormat.bytes(totalBytes)
            )
        }
        if remainingHeld > 0 {
            return SourceVocabulary.finishSyncingSystemSubtitle(remaining: remainingHeld)
        }
        return SourceVocabulary.finishSyncingSystemPausedFallback
    }
}
