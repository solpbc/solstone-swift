// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import Foundation
import os

private let watchCaptureLog = Logger(subsystem: "app.solstone.swift", category: "watch-capture")

typealias WatchAudioSessionNotificationHandoff =
    @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void

@MainActor
final class WatchCaptureEngine {
    private enum LifecycleState: Equatable, Sendable {
        case idle
        case reconciling
        case starting
        case running(sessionID: String)
        case stopping(sessionID: String)
    }

    private struct ReconcileReadinessSeed: Sendable {
        let reconciledSessionID: String?
    }

    private struct RelayCounts: Equatable, Sendable {
        let queued: Int
        let transferring: Int
        let confirming: Int
        let handedOff: Int
        let abandoned: Int

        var total: Int {
            self.queued + self.transferring + self.confirming + self.handedOff + self.abandoned
        }
    }

    private enum RelayCountSnapshotAuthority: Equatable, Sendable {
        case none
        case partial
        case complete
    }

    var onPresentationChanged: (@Sendable @MainActor (WatchCaptureOwnerPresentation) -> Void)?
    var onRelayDrainRequested: (@MainActor (RelayTrigger) -> Void)?
    var onPublishStatus: (@MainActor (WatchStatusContext) -> Void)?
    var onDiagnosticsEnvelopeRequested: (@MainActor (Date) -> Data?)?
    var onDiagnosticsRefreshRequested: (@MainActor () -> Void)?
    /// Fires once when an owner start commits a running session: the microphone is live.
    var onOwnerStartBecameLive: (@MainActor () -> Void)?

    private let audioRecorder: any WatchAudioRecording
    private let audioSession: any WatchAudioSessionControlling
    private let locationProvider: any WatchLocationProviding
    private let paths: WatchCaptureStoragePaths
    private let storageActor: WatchCaptureStorageActor
    private let clock: any ObserverClock
    private let zoneSource: any WatchCaptureZoneSource
    private let notificationCenter: NotificationCenter
    private let audioSessionNotificationHandoff: WatchAudioSessionNotificationHandoff
    private let environmentProvider: any WatchRelayDiagnosticsEnvironmentProviding
    private let signposter: any WatchSignposting
    private let monotonicSeconds: @Sendable () -> Double
    let lifecycleSerializer: WatchCaptureLifecycleSerializer

    private var activeSegment: ActiveSegment?
    private var openingSegment: ActiveSegment?
    /// The first manifest made it to disk. Its media must remain recoverable if
    /// opening the fully-persisted successor later fails.
    private var openingSegmentHasPersistedManifest = false
    private var rolloverPriorSegment: ActiveSegment?
    private var rolloverPriorAudioDuration: TimeInterval?
    private var segmentationTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var audioResumeRetryTask: Task<Void, Never>?
    private var interruptedAudioSource: WatchCaptureSourceToken?
    private var audioResumeAttempt = 0
    private var locationFixTail: Task<Void, Never> = Task { @MainActor in }
    /// Closed before a segment leaves `activeSegment`, so callbacks admitted
    /// while finalization waits for the existing tail cannot target that segment.
    private var locationFixDeliveryClosed = false
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var audioSessionIsActive = false
    private var audioArmed = false
    private var locationArmed = false
    private var lastKnownFix: WatchLocationFix?
    private(set) var sunArcPresentationCoordinate: SunArcCoordinate?
    private var lastAudioCurrentTime: TimeInterval?
    private var status: WatchCaptureRuntimeStatus = .off
    private var statusSeq = 0
    private var currentSessionID: String?
    private var currentAudioEnrollment: UUID?
    private var sessionStartedAt: Date?
    private var startRefusalReason: WatchCaptureStartRefusalReason?
    private var settingsRoute: WatchCaptureSettingsRoute?
    private var terminalReason: WatchCaptureTerminalReason?
    private var terminalDisposition: WatchCaptureTerminalDisposition?
    private var lastVerifiedAudioAt: Date?
    private var locationAdvisory: WatchCaptureLocationAdvisory?
    private var persistenceAdvisory: WatchCapturePersistenceAdvisory?
    private var queuedCount = 0
    private var transferringCount = 0
    private var confirmingCount = 0
    private var handedOffCount = 0
    private var abandonedCount = 0
    private(set) var oldestDeliveredAt: Date?
    var onHearBackWindowStartRequested: (@MainActor () -> Date?)?
    private var relayCountSnapshotAuthority = RelayCountSnapshotAuthority.none
    private var zeroAudioCurrentTimeObservationCount = 0
    private var terminalEnvironmentSnapshot: WatchRelayDiagnosticsEnvironmentSnapshot?
    private var lifecycleState: LifecycleState = .idle
    private var lifecycleGeneration = 0
    private var presentationAdmissionGeneration = 0
    private var admittedStartPending = false
    private var captureSafetyReadinessFailed = false
    private var maintenanceGeneration = 0
    private var maintenanceTask: Task<Void, Never>?
    private var executingLifecycleIntent: WatchCaptureLifecycleSerializer.Intent?
    var ownerSourceToken: WatchCaptureSourceToken?
    private var terminalClaimedSessionIDs: Set<String> = []
    /// Monotonic instant the pending owner start was admitted; start timing counts from it.
    private var startTimingOrigin: Double?
    private var startTiming: WatchCaptureStartTiming?
    /// The session the start timing belongs to, so no other session's row ever carries it.
    private var startTimingSessionID: String?
    /// The owner left before the microphone started and the start was cancelled. Every status
    /// write on the way down honours it; the next accepted start clears it.
    private var ownerLeftBeforeMicrophone = false
    /// The cancelled start was the one executing, so its own session's row says why.
    private var ownerLeftEndsExecutingSession = false
    /// The pending owner start has opened the microphone; leaving no longer cancels it.
    private var ownerStartReachedMicrophone = false
    /// This start asked for a system permission prompt, which can take the app out of the
    /// foreground; leaving then is not the owner leaving.
    private var ownerStartPresentedSystemPrompt = false

    init(
        audioRecorder: any WatchAudioRecording,
        audioSession: any WatchAudioSessionControlling,
        locationProvider: any WatchLocationProviding,
        paths: WatchCaptureStoragePaths,
        storageActor: WatchCaptureStorageActor,
        clock: any ObserverClock = SystemObserverClock(),
        zoneSource: any WatchCaptureZoneSource = DeviceWatchCaptureZoneSource(),
        environmentProvider: any WatchRelayDiagnosticsEnvironmentProviding = LiveWatchRelayDiagnosticsEnvironmentProvider(),
        notificationCenter: NotificationCenter = .default,
        signposter: any WatchSignposting = WatchSignpost.live,
        audioSessionNotificationHandoff: @escaping WatchAudioSessionNotificationHandoff = { operation in
            Task { @MainActor in operation() }
        },
        monotonicSeconds: @escaping @Sendable () -> Double = WatchCaptureMonotonicClock.seconds
    ) {
        self.audioRecorder = audioRecorder
        self.monotonicSeconds = monotonicSeconds
        self.audioSession = audioSession
        self.locationProvider = locationProvider
        self.paths = paths
        self.storageActor = storageActor
        self.clock = clock
        self.zoneSource = zoneSource
        self.environmentProvider = environmentProvider
        self.signposter = signposter
        self.notificationCenter = notificationCenter
        self.audioSessionNotificationHandoff = audioSessionNotificationHandoff
        self.lifecycleSerializer = WatchCaptureLifecycleSerializer()

        self.audioRecorder.eventSink = self
        self.locationProvider.onFix = { [weak self] fix in
            guard let self else { return }
            let segmentID = self.locationFixDeliveryClosed ? nil : self.activeSegment?.manifest.id
            let previous = self.locationFixTail
            self.locationFixTail = Task { @MainActor [weak self] in
                await previous.value
                guard let self else { return }
                await self.handleFix(fix, for: segmentID)
            }
        }
        self.locationProvider.onAuthorizationChanged = { [weak self] authorization in
            self?.handleAuthorizationChanged(authorization)
        }
        self.locationProvider.onFailure = { [weak self] error in
            self?.handleLocationFailure(error)
        }
        self.lifecycleSerializer.configure(
            owner: self,
            admission: { engine, intent in engine.admitLifecycleIntent(intent) },
            executor: { engine, intent in await engine.executeLifecycleIntent(intent) }
        )
    }

    var ownerPresentation: WatchCaptureOwnerPresentation {
        WatchCaptureOwnerPresentation(
            status: self.status,
            queuedCount: self.queuedCount,
            transferringCount: self.transferringCount,
            confirmingCount: self.confirmingCount,
            handedOffCount: self.handedOffCount,
            abandonedCount: self.abandonedCount,
            isSessionRunning: self.activeSegment != nil || self.interruptedAudioSource != nil,
            sessionStartedAt: self.sessionStartedAt,
            settingsRoute: self.settingsRoute,
            startRefusalReason: self.startRefusalReason,
            terminalReason: self.terminalReason,
            terminalDisposition: self.terminalDisposition,
            locationAdvisory: self.locationAdvisory,
            persistenceAdvisory: self.persistenceAdvisory,
            lastVerifiedAudioAt: self.lastVerifiedAudioAt
        )
    }

    func refreshRelayCountsFromDisk() async {
        let prior = RelayCounts(
            queued: self.queuedCount,
            transferring: self.transferringCount,
            confirming: self.confirmingCount,
            handedOff: self.handedOffCount,
            abandoned: self.abandonedCount
        )
        let catalog = await self.refreshRelayCountsFromDiskCatalog()
        if !Task.isCancelled,
           await self.storageActor.needsCatalogFallbackRescan(snapshot: catalog, successfulBumps: 0) {
            _ = await self.refreshRelayCountsFromDiskCatalog()
        }
        let refreshed = RelayCounts(
            queued: self.queuedCount,
            transferring: self.transferringCount,
            confirming: self.confirmingCount,
            handedOff: self.handedOffCount,
            abandoned: self.abandonedCount
        )
        if refreshed != prior {
            await self.republishCurrentStatus(envelopeAttachment: .omit)
        }
        self.notifyPresentationChanged()
    }

    func reconcileOnLaunch() {
        self.lifecycleSerializer.submit(.reconcile)
    }

    func start() {
        self.lifecycleSerializer.submit(.start)
    }

    func stop() {
        self.submitStop()
    }

    /// A stop removes any start queued behind it. When it coalesces with a stop already
    /// queued, admission does not run, so the start it removed is resolved here.
    private func submitStop() {
        self.lifecycleSerializer.submit(.stop)
        guard self.admittedStartPending, !self.lifecycleSerializer.hasPendingStart else { return }
        self.resolveRemovedQueuedStart()
    }

    private func resolveRemovedQueuedStart() {
        self.presentationAdmissionGeneration &+= 1
        self.admittedStartPending = false
        self.status = self.ownerLeftBeforeMicrophone ? Self.ownerLeftBeforeMicrophoneStatus : .off
        self.notifyPresentationChanged()
    }

    /// An owner start is accepted and has not yet resolved to running or ended. An executing
    /// start with a stop queued behind it is already cancelled, so it no longer counts.
    var isOwnerStartPending: Bool {
        self.admittedStartPending || self.isExecutingStartCurrent
    }

    private var isExecutingStartCurrent: Bool {
        self.executingLifecycleIntent == .start && !self.lifecycleSerializer.hasPendingStop
    }

    /// The watch app left the foreground. A start that has not reached the microphone cannot
    /// begin recording from the background, so it is cancelled and says why, rather than
    /// surfacing later as a microphone failure. Returns whether a start was cancelled.
    @discardableResult
    func cancelOwnerStartBecauseOwnerLeft() -> Bool {
        let cancelsQueuedStart = self.admittedStartPending
        let cancelsExecutingStart = !cancelsQueuedStart
            && self.isExecutingStartCurrent
            && !self.ownerStartPresentedSystemPrompt
            && !self.ownerStartReachedMicrophone
        guard cancelsQueuedStart || cancelsExecutingStart else { return false }
        self.ownerLeftBeforeMicrophone = true
        if cancelsExecutingStart {
            self.ownerLeftEndsExecutingSession = true
            if self.currentSessionID != nil {
                // Minted: the superseded start ends this session; its row says why.
                self.startRefusalReason = .ownerLeftBeforeMicrophone
            }
        }
        self.submitStop()
        return true
    }

    func resumeInterruptedAudioIfNeeded() {
        guard let interruptedAudioSource else { return }
        self.lifecycleSerializer.submit(.resumeInterruptedAudio(interruptedAudioSource))
    }

    func settled() async {
        while true {
            await self.lifecycleSerializer.settled()
            await self.waitForAdmittedLocationFixes()
            if let maintenanceTask = self.maintenanceTask {
                await maintenanceTask.value
                continue
            }
            return
        }
    }

    private func reconcileCaptureSafetyReadiness(generation: Int) async -> ReconcileReadinessSeed? {
        let reconciliation = self.signposter.begin(.reconciliationReadiness)
        var result: RelayResult = .failed
        defer {
            self.signposter.end(reconciliation, fields: WatchSignpostFields(result: result))
        }
        self.terminalReason = nil
        self.terminalDisposition = nil
        guard let sessionReadiness = await self.reconcileSessionRecord(generation: generation) else {
            result = .partial
            return nil
        }
        guard await self.continueLifecycleOperation(generation) else {
            result = .partial
            return nil
        }
        let manifestScan = self.signposter.begin(.manifestScan)
        let catalog = await self.storageActor.scanCatalog(transactionClass: .captureSafety)
        var recoveryFailed = false
        for entry in catalog.entries {
            do {
                switch entry.manifest.state {
                case .captured, .persisted:
                    try await self.recoverUnclean(entry, sessionID: sessionReadiness.reconciledSessionID)
                case .finalized, .queued, .transferring, .delivered, .acked, .safeToDelete, .abandoned:
                    break
                }
            } catch {
                recoveryFailed = true
                watchCaptureLog.error(
                    "watch reconcile recovery failed id=\(entry.manifest.id.uuidString, privacy: .public): \(String(describing: error), privacy: .private)"
                )
            }
        }
        self.applyCatalogAdvisory(catalog.rootState)
        self.signposter.end(
            manifestScan,
            fields: WatchSignpostFields(result: recoveryFailed ? .partial : self.catalogResult(catalog.rootState))
        )
        result = recoveryFailed ? .partial : self.catalogResult(catalog.rootState)
        return sessionReadiness
    }

    private func startReconcileMaintenance(
        seed: ReconcileReadinessSeed,
        presentationAdmissionGeneration: Int
    ) {
        self.maintenanceGeneration &+= 1
        self.maintenanceTask?.cancel()
        let maintenanceGeneration = self.maintenanceGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runReconcileMaintenance(
                seed: seed,
                maintenanceGeneration: maintenanceGeneration,
                presentationAdmissionGeneration: presentationAdmissionGeneration
            )
        }
        self.maintenanceTask = task
    }

    private func runReconcileMaintenance(
        seed: ReconcileReadinessSeed,
        maintenanceGeneration: Int,
        presentationAdmissionGeneration: Int
    ) async {
        let maintenance = self.signposter.begin(.reconciliationMaintenance)
        var result: RelayResult = .completed
        defer {
            self.signposter.end(maintenance, fields: WatchSignpostFields(result: result))
            if maintenanceGeneration == self.maintenanceGeneration {
                self.maintenanceTask = nil
            }
        }

        guard !Task.isCancelled else {
            result = .partial
            return
        }

        var maintenanceFailed = false
        var catalog = await self.storageActor.scanCatalog(transactionClass: .maintenance)
        var successfulBumps: UInt64 = 0
        for entry in catalog.entries where entry.manifest.state == .finalized {
            guard !Task.isCancelled else {
                result = .partial
                return
            }
            do {
                var manifest = entry.manifest
                manifest.state = .queued
                let written = try await self.storageActor.writeManifest(
                    manifest,
                    entry: entry,
                    ensuringDirectory: false,
                    transactionClass: .maintenance
                )
                catalog = catalog.replacingEntry(written)
                successfulBumps += 1
            } catch {
                maintenanceFailed = true
                watchCaptureLog.error(
                    "watch reconcile queue rewrite failed id=\(entry.manifest.id.uuidString, privacy: .public): \(String(describing: error), privacy: .private)"
                )
            }
        }

        let relayCountRefresh = self.signposter.begin(.relayCountRefresh)
        let fallbackNeeded = await self.storageActor.needsCatalogFallbackRescan(
            snapshot: catalog,
            successfulBumps: successfulBumps
        )
        let refreshedCatalog: WatchCaptureCatalog
        if fallbackNeeded {
            refreshedCatalog = await self.storageActor.scanCatalog(transactionClass: .maintenance)
            self.signposter.end(
                relayCountRefresh,
                fields: WatchSignpostFields(result: self.catalogResult(refreshedCatalog.rootState))
            )
        } else {
            refreshedCatalog = catalog
            self.signposter.end(
                relayCountRefresh,
                fields: WatchSignpostFields(result: .cached)
            )
        }
        guard !Task.isCancelled else {
            result = .partial
            return
        }

        guard self.isMaintenanceCurrent(
            maintenanceGeneration,
            presentationAdmissionGeneration: presentationAdmissionGeneration
        ) else {
            result = .partial
            self.requestRelayDrain(trigger: .launchReconciliation)
            return
        }
        self.applyRelayCounts(from: refreshedCatalog)
        self.applyCatalogAdvisory(refreshedCatalog.rootState)
        self.onDiagnosticsRefreshRequested?()
        await self.republishCurrentStatus(envelopeAttachment: .attach)
        self.notifyPresentationChanged()
        self.requestRelayDrain(trigger: .launchReconciliation)
        if maintenanceFailed || Task.isCancelled {
            result = .partial
        }
    }

    private func startInner(generation: Int) async {
        self.clearTransientStateForStart()
        guard await self.mintSessionIdentity(startedAt: self.clock.now(), attributeStartTiming: true) else {
            self.status = .needsAttention(.unavailable(reason: SourceVocabulary.watchStatusSaveFailed))
            self.notifyPresentationChanged()
            return
        }
        guard await self.continueLifecycleOperation(generation) else { return }
        guard let currentSessionID else { return }
        let ownerSource = WatchCaptureSourceToken(sessionID: currentSessionID)
        self.ownerSourceToken = ownerSource

        self.markStartStep(\.sessionMintedMs)
        guard await self.prepareAudioForOwnerStart(generation: generation) else {
            if self.isLifecycleGenerationCurrent(generation) {
                await self.publishStatus(.idle, envelopeAttachment: .attach)
                self.notifyPresentationChanged()
            }
            return
        }
        guard await self.continueLifecycleOperation(generation) else {
            return
        }

        self.markStartStep(\.audioSessionActiveMs)
        if self.locationProvider.authorizationStatus == .notDetermined {
            self.ownerStartPresentedSystemPrompt = true
        }
        self.locationArmed = self.armLocation()
        if self.locationArmed {
            do {
                try self.locationProvider.start()
            } catch {
                self.clearSunArcPresentationCoordinate()
                self.locationArmed = false
                self.locationAdvisory = .providerFailed
                watchCaptureLog.error("watch location start failed: \(String(describing: error), privacy: .public)")
            }
        }

        do {
            let startedAt = self.sessionStartedAt ?? self.clock.now()
            guard await self.beginStatusSession(startedAt: startedAt) else {
                self.status = .needsAttention(.unavailable(reason: SourceVocabulary.watchStatusSaveFailed))
                self.notifyPresentationChanged()
                return
            }
            guard await self.continueLifecycleOperation(generation) else {
                return
            }
            guard try await self.openSegment(
                startedAt: startedAt,
                ownerSessionID: currentSessionID,
                generation: generation
            ) else {
                return
            }
            guard await self.continueLifecycleOperation(generation) else {
                return
            }
            guard let segment = self.activeSegment else {
                return
            }
            if !segment.hasLiveSensor {
                await self.refuseInitialStartAfterSegmentOpen(
                    error: .unavailable(reason: SourceVocabulary.watchMicrophoneUnavailable)
                )
                return
            }
            await self.writeActiveSessionRecord(startedAt: startedAt)
            guard await self.continueLifecycleOperation(generation) else {
                return
            }
            self.lastVerifiedAudioAt = startedAt
            self.installAudioSessionObservers(source: ownerSource)
            self.status = self.statusForRunningSegment(segment)
            self.startSegmentationTask()
        } catch WatchCaptureEngineError.audioStartFailed {
            guard await self.continueLifecycleOperation(generation) else {
                return
            }
            await self.refuseInitialStartAfterSegmentOpen(
                error: WatchCaptureTerminalReason.audioStartFailed.observerError
            )
            return
        } catch {
            guard await self.continueLifecycleOperation(generation) else {
                return
            }
            await self.refuseInitialStartAfterSegmentOpen(
                error: WatchCaptureFailureMapper.observerError(for: error),
                persistenceFailed: self.openingSegmentHasPersistedManifest
            )
            return
        }
        if self.activeSegment != nil {
            self.onDiagnosticsRefreshRequested?()
            await self.publishStatus(.observing, envelopeAttachment: .attach)
            self.startHeartbeatTask(source: ownerSource)
        } else {
            await self.publishStatus(.idle, envelopeAttachment: .attach)
        }
        self.notifyPresentationChanged()
    }

    private func stopInner() async {
        await self.publishStatus(.stopping, envelopeAttachment: .omit)
        await self.terminalize(
            reason: .ownerStopped,
            disposition: .ownerStopped,
            at: self.clock.now()
        )
    }

    func republishCurrentStatus(
        envelopeAttachment: WatchStatusEnvelopeAttachment = .omit
    ) async {
        let phase: WatchStatusContext.Phase = self.activeSegment == nil ? .idle : .observing
        await self.publishStatus(phase, envelopeAttachment: envelopeAttachment)
    }

    private func admitLifecycleIntent(
        _ intent: WatchCaptureLifecycleSerializer.Intent
    ) -> WatchCaptureLifecycleSerializer.AdmissionDecision {
        switch intent {
        case .start:
            // A start reaches admission while starting or running only when a stop is queued
            // ahead of it, so it will run once that stop and the stop's teardown finish.
            let runsAfterQueuedStop: Bool
            switch self.lifecycleState {
            case .idle, .reconciling, .stopping:
                runsAfterQueuedStop = true
            case .starting, .running:
                runsAfterQueuedStop = self.lifecycleSerializer.hasPendingStop
            }
            if runsAfterQueuedStop {
                self.presentationAdmissionGeneration &+= 1
                self.admittedStartPending = true
                self.startTimingOrigin = self.monotonicSeconds()
                self.startTiming = WatchCaptureStartTiming()
                self.startTimingSessionID = nil
                self.ownerLeftBeforeMicrophone = false
                self.ownerLeftEndsExecutingSession = false
                self.ownerStartReachedMicrophone = false
                self.ownerStartPresentedSystemPrompt = false
                self.status = .enrolling
                self.notifyPresentationChanged()
            }
        case .stop:
            if self.executingIntentCanBeSupersededByStop {
                self.lifecycleGeneration &+= 1
            }
            if self.admittedStartPending {
                // Still queued: the start never ran, so there is no session to end.
                self.resolveRemovedQueuedStart()
            }
        case .reconcile, .rollover, .audioInterruptionBegan, .resumeInterruptedAudio, .terminal:
            break
        }
        return .enqueue
    }

    private func executeLifecycleIntent(_ intent: WatchCaptureLifecycleSerializer.Intent) async {
        self.lifecycleGeneration &+= 1
        let generation = self.lifecycleGeneration
        self.executingLifecycleIntent = intent
        defer { self.executingLifecycleIntent = nil }

        switch intent {
        case .reconcile:
            guard case .idle = self.lifecycleState else { return }
            self.lifecycleState = .reconciling
            let presentationAdmissionGeneration = self.presentationAdmissionGeneration
            let readiness = await self.reconcileCaptureSafetyReadiness(generation: generation)
            guard self.isLifecycleGenerationCurrent(generation) else { return }
            if case .reconciling = self.lifecycleState {
                self.lifecycleState = .idle
            }
            if let readiness {
                self.startReconcileMaintenance(
                    seed: readiness,
                    presentationAdmissionGeneration: presentationAdmissionGeneration
                )
            }

        case .start:
            self.admittedStartPending = false
            guard case .idle = self.lifecycleState else { return }
            self.lifecycleState = .starting
            self.markStartStep(\.executorBeganMs)
            guard !self.captureSafetyReadinessFailed else {
                self.status = .needsAttention(.unavailable(reason: SourceVocabulary.watchStatusSaveFailed))
                self.notifyPresentationChanged()
                self.lifecycleState = .idle
                return
            }
            await self.startInner(generation: generation)
            // A stale start may have completed its synchronous live-resource tail.
            // Converge through terminalization before returning to idle.
            guard self.isLifecycleGenerationCurrent(generation) else {
                _ = await self.continueLifecycleOperation(generation)
                self.lifecycleState = .idle
                return
            }
            if let sessionID = self.currentSessionID, self.activeSegment != nil {
                self.lifecycleState = .running(sessionID: sessionID)
                self.markStartStep(\.runningMs)
                self.onOwnerStartBecameLive?()
                // After the microphone, so recording the timing costs the start nothing.
                _ = await self.upsertSessionHistory(
                    liveness: nil,
                    environment: nil,
                    transactionClass: .captureSafety
                )
            } else {
                self.lifecycleState = .idle
            }

        case .stop:
            guard case let .running(sessionID) = self.lifecycleState else { return }
            self.lifecycleState = .stopping(sessionID: sessionID)
            await self.stopInner()
            self.lifecycleState = .idle

        case .rollover:
            guard case let .running(sessionID) = self.lifecycleState else { return }
            await self.rolloverInner(generation: generation, ownerSessionID: sessionID)
            // A stale rollover may have opened a successor before its final callback.
            // Converge through terminalization before returning to idle.
            guard self.isLifecycleGenerationCurrent(generation) else {
                _ = await self.continueLifecycleOperation(generation)
                self.lifecycleState = .idle
                return
            }
            if self.activeSegment == nil {
                self.lifecycleState = .idle
            } else {
                self.lifecycleState = .running(sessionID: sessionID)
            }

        case let .audioInterruptionBegan(source):
            guard case let .running(sessionID) = self.lifecycleState,
                  source.sessionID == sessionID,
                  self.interruptedAudioSource == nil
            else { return }
            await self.beginAudioInterruption(source: source)

        case let .resumeInterruptedAudio(source):
            guard case let .running(sessionID) = self.lifecycleState,
                  source.sessionID == sessionID,
                  self.interruptedAudioSource?.sessionID == sessionID
            else { return }
            await self.attemptInterruptedAudioResume(source: source)

        case let .terminal(terminal):
            guard case let .running(sessionID) = self.lifecycleState,
                  terminal.source.sessionID == sessionID
            else { return }
            if let enrollment = terminal.source.enrollment,
               enrollment != self.currentAudioEnrollment {
                return
            }
            self.lifecycleState = .stopping(sessionID: sessionID)
            await self.terminalize(
                reason: terminal.reason,
                disposition: terminal.disposition,
                at: self.clock.now(),
                liveness: terminal.livenessEvidence
            )
            self.lifecycleState = .idle
        }

    }

    private var executingIntentCanBeSupersededByStop: Bool {
        guard let executingLifecycleIntent else { return false }
        switch executingLifecycleIntent {
        case .start, .rollover:
            return true
        case .reconcile, .stop, .audioInterruptionBegan, .resumeInterruptedAudio, .terminal:
            return false
        }
    }

    private func isLifecycleGenerationCurrent(_ generation: Int) -> Bool {
        self.lifecycleGeneration == generation
    }

    private func isMaintenanceCurrent(
        _ maintenanceGeneration: Int,
        presentationAdmissionGeneration: Int
    ) -> Bool {
        maintenanceGeneration == self.maintenanceGeneration
            && presentationAdmissionGeneration == self.presentationAdmissionGeneration
    }

    /// Once it has a session identity, a stale lifecycle continuation may only
    /// leave through terminalization. This keeps a superseded start from writing
    /// a refusal-shaped history row.
    private func continueLifecycleOperation(_ generation: Int) async -> Bool {
        guard !self.isLifecycleGenerationCurrent(generation) else { return true }
        guard self.currentSessionID != nil else {
            if !self.admittedStartPending {
                self.status = self.ownerLeftBeforeMicrophone ? Self.ownerLeftBeforeMicrophoneStatus : .off
            }
            await self.publishStatus(.idle, envelopeAttachment: .attach)
            self.notifyPresentationChanged()
            return false
        }
        if self.ownerLeftEndsExecutingSession, self.executingLifecycleIntent == .start {
            // The terminal row also says why: the owner left before the microphone.
            self.startRefusalReason = .ownerLeftBeforeMicrophone
        }
        await self.terminalize(
            reason: .ownerStopped,
            disposition: .ownerStopped,
            at: self.clock.now()
        )
        return false
    }
}

private enum WatchCaptureEngineError: Error {
    case audioStartFailed
}

extension WatchCaptureEngine: WatchAudioRecorderEventSink {
    func audioRecorderDidFinish(successfully: Bool, source: WatchCaptureSourceToken) {
        guard !successfully else { return }
        self.submitTerminalIntent(
            reason: .audioFinishUnsuccessful,
            disposition: .detectedStoppedItself,
            source: source
        )
    }

    func audioRecorderEncodeError(_ error: (any Error)?, source: WatchCaptureSourceToken) {
        if let error {
            watchCaptureLog.error("watch audio encode failed: \(String(describing: error), privacy: .public)")
        }
        self.submitTerminalIntent(
            reason: .audioEncodeError,
            disposition: .detectedStoppedItself,
            source: source
        )
    }
}

extension WatchCaptureEngine {
    func waitForAdmittedLocationFixes() async {
        let tail = self.locationFixTail
        await tail.value
    }

    func performSignposted<Value>(
        _ boundary: WatchSignpostBoundary,
        operation: () throws -> Value
    ) rethrows -> Value {
        let interval = self.signposter.begin(boundary)
        do {
            let value = try operation()
            self.signposter.end(interval, fields: WatchSignpostFields(result: .completed))
            return value
        } catch {
            self.signposter.end(interval, fields: WatchSignpostFields(result: .failed))
            throw error
        }
    }

    func performSignposted<Value>(
        _ boundary: WatchSignpostBoundary,
        operation: () async throws -> Value
    ) async rethrows -> Value {
        let interval = self.signposter.begin(boundary)
        do {
            let value = try await operation()
            self.signposter.end(interval, fields: WatchSignpostFields(result: .completed))
            return value
        } catch {
            self.signposter.end(interval, fields: WatchSignpostFields(result: .failed))
            throw error
        }
    }

    static let heartbeatIntervalSeconds = 15
    static let zeroAudioCurrentTimeObservationLimit = 3

    struct ActiveSegment {
        var directoryURL: URL
        var manifest: WatchSegmentManifest
        var audioURL: URL?
        var locationURL: URL?
        var partialError: ObserverError?
        var hasElapsedLocationCoverage: Bool

        var hasLiveSensor: Bool {
            self.audioURL != nil || self.locationURL != nil
        }
    }

    enum FinalizationDisposition {
        case discard
        case retain
        case queue
    }

    struct PreparedFinalization {
        let segment: ActiveSegment
        let manifest: WatchSegmentManifest
        let verifiedAudioAt: Date?
        let disposition: FinalizationDisposition
    }

    struct DeclaredSensorEvidence {
        let sensors: [WatchSensor]
        let unknownPresence: [WatchSensor]
    }

    func clearTransientStateForStart() {
        self.clearSunArcPresentationCoordinate()
        self.cancelAudioResumeRetry()
        self.interruptedAudioSource = nil
        self.audioResumeAttempt = 0
        self.locationFixDeliveryClosed = false
        self.currentSessionID = nil
        self.currentAudioEnrollment = nil
        self.sessionStartedAt = nil
        self.startRefusalReason = nil
        self.settingsRoute = nil
        self.terminalReason = nil
        self.terminalDisposition = nil
        self.persistenceAdvisory = nil
        self.terminalEnvironmentSnapshot = nil
        self.lastAudioCurrentTime = nil
        self.zeroAudioCurrentTimeObservationCount = 0
    }

    func prepareAudioForOwnerStart(generation: Int) async -> Bool {
        switch self.audioRecorder.microphonePermission {
        case .granted:
            break
        case .denied:
            await self.refuseStart(.microphonePermissionDenied, error: .permissionDenied, settingsRoute: .microphone)
            return false
        case .notDetermined:
            self.ownerStartPresentedSystemPrompt = true
            let requested = await self.audioRecorder.requestPermission()
            guard await self.continueLifecycleOperation(generation) else { return false }
            guard requested == .granted else {
                await self.refuseStart(.microphonePermissionNotDetermined, error: .permissionDenied, settingsRoute: .microphone)
                return false
            }
        }
        do {
            try self.audioSession.setCategory(.record, mode: .measurement, options: [])
            try self.audioSession.setActive(true, options: [])
            self.audioSessionIsActive = true
            self.audioArmed = true
            return true
        } catch {
            await self.refuseStart(.audioArmFailed, error: WatchCaptureFailureMapper.observerError(for: error))
            return false
        }
    }

    func refuseStart(
        _ reason: WatchCaptureStartRefusalReason,
        error: ObserverError,
        settingsRoute: WatchCaptureSettingsRoute? = nil
    ) async {
        self.clearSunArcPresentationCoordinate()
        let sessionID = self.currentSessionID
        let startedAt = self.sessionStartedAt
        self.startRefusalReason = reason
        self.settingsRoute = settingsRoute
        self.ownerSourceToken = nil
        self.status = .needsAttention(error)
        self.currentSessionID = nil
        self.currentAudioEnrollment = nil
        self.sessionStartedAt = nil
        self.audioArmed = false
        if self.locationArmed {
            self.locationProvider.stop()
        }
        self.locationArmed = false
        if self.audioSessionIsActive {
            try? self.audioSession.setActive(false, options: [])
            self.audioSessionIsActive = false
        }
        if let sessionID, let startedAt {
            _ = await self.upsertSessionHistory(
                sessionID: sessionID,
                startedAt: startedAt,
                terminalAt: nil,
                liveness: nil,
                environment: nil,
                transactionClass: .captureSafety
            )
        }
    }

    /// Start-time setup never became a live session. Shut down any recorder the
    /// failed open may have touched, retain non-empty owner media, then preserve
    /// the established refusal-shaped lifecycle fact.
    func refuseInitialStartAfterSegmentOpen(
        error: ObserverError,
        persistenceFailed: Bool = false
    ) async {
        let segment = self.activeSegment ?? self.openingSegment
        self.activeSegment = nil
        self.openingSegment = nil
        self.openingSegmentHasPersistedManifest = false
        self.currentAudioEnrollment = nil
        if self.audioArmed, segment?.audioURL != nil {
            _ = try? self.audioRecorder.stop()
        }
        if let segment {
            if let audioURL = segment.audioURL,
               await self.audioProbeResult(at: audioURL) == .confirmedUndecodable {
                try? await self.storageActor.removeItem(at: audioURL, transactionClass: .captureSafety)
            }
            _ = await self.removeSegmentDirectoryIfMediaIsProvablyEmpty(segment.directoryURL)
        }
        if persistenceFailed {
            self.persistenceAdvisory = .sessionRecordWriteFailed
        }
        await self.refuseStart(.audioArmFailed, error: error)
        await self.publishStatus(.idle, envelopeAttachment: .attach)
        self.notifyPresentationChanged()
    }

    func armLocation() -> Bool {
        switch self.locationProvider.authorizationStatus {
        case .authorized:
            return true
        case .notDetermined:
            self.locationProvider.requestWhenInUseAuthorization()
            return false
        case .denied:
            return false
        }
    }

    func openSegment(
        startedAt: Date,
        ownerSessionID: String,
        generation: Int?
    ) async throws -> Bool {
        self.openingSegment = nil
        self.openingSegmentHasPersistedManifest = false
        let zone: TimeZone
        var stamp: SegmentTimeZoneStamp?
        var zoneSnapshotRecorded = true
        do {
            let sampledZone = try self.zoneSource.currentTimeZone()
            zone = sampledZone
            stamp = SegmentTimeZoneStamp(timeZone: sampledZone, startedAt: startedAt)
        } catch {
            watchCaptureLog.error(
                "watch open segment time zone read failed: \(String(describing: error), privacy: .public)"
            )
            zone = TimeZone(secondsFromGMT: 0)!
            stamp = nil
            zoneSnapshotRecorded = true
        }
        let day = self.paths.dayString(for: startedAt, timeZone: zone)
        let provisional = self.paths.provisionalSegmentString(for: startedAt, timeZone: zone)
        let stem = provisional.components(separatedBy: "_").first ?? provisional
        let (resolvedDay, segmentKey) = await self.bumpSegment(
            day: day,
            stem: stem,
            durationSuffix: "1",
            excludingDirectoryName: nil
        )
        let directory: URL
        do {
            directory = try await self.storageActor.prepareSegmentDirectory(day: resolvedDay, segment: segmentKey)
        } catch {
            guard await self.continueOpeningLifecycleOperation(generation) else { return false }
            throw error
        }
        guard await self.continueOpeningLifecycleOperation(
            generation,
            emptyDirectory: directory
        ) else { return false }
        var sensors: [WatchSensor] = []
        if self.audioArmed {
            sensors.append(.audio)
        }
        if self.locationArmed {
            sensors.append(.location)
        }
        var manifest = WatchSegmentManifest(
            id: UUID(),
            day: resolvedDay,
            segment: segmentKey,
            startedAt: startedAt,
            duration: 0,
            sensors: sensors,
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: .captured,
            failureReason: nil,
            tz: stamp?.tz,
            utcOffsetSeconds: stamp?.utcOffsetSeconds,
            zoneSnapshotRecorded: zoneSnapshotRecorded
        )
        do {
            let sample = try self.environmentProvider.sampleSegmentPower()
            manifest.powerSampledAt = self.clock.now()
            if case .available(let level) = sample.level {
                manifest.batteryLevel = level
            }
            if case .available(let state) = sample.state {
                manifest.batteryState = state
            }
            manifest.lowPowerMode = sample.lowPowerModeEnabled
        } catch {
            manifest.powerSampledAt = self.clock.now()
        }
        var active = ActiveSegment(
            directoryURL: directory,
            manifest: manifest,
            audioURL: nil,
            locationURL: nil,
            partialError: nil,
            hasElapsedLocationCoverage: false
        )
        self.openingSegment = active
        do {
            try await self.storageActor.writeManifest(
                manifest,
                ensuringDirectory: false,
                transactionClass: .captureSafety
            )
        } catch {
            guard await self.continueOpeningLifecycleOperation(generation) else { return false }
            throw error
        }
        guard await self.continueOpeningLifecycleOperation(generation) else { return false }
        self.openingSegmentHasPersistedManifest = true
        self.markStartStep(\.manifestWrittenMs)

        if self.audioArmed {
            let audioURL = self.paths.audioURL(directory: directory)
            active.audioURL = audioURL
            active.manifest = manifest
            self.openingSegment = active
            do {
                let enrollment = UUID()
                self.currentAudioEnrollment = enrollment
                try self.audioRecorder.start(
                    url: audioURL,
                    source: WatchCaptureSourceToken(sessionID: ownerSessionID, enrollment: enrollment)
                )
                self.lastAudioCurrentTime = self.audioRecorder.currentTime
                self.zeroAudioCurrentTimeObservationCount = 0
                self.markStartStep(\.recordingMs)
                if self.lifecycleState == .starting {
                    self.ownerStartReachedMicrophone = true
                }
            } catch {
                self.currentAudioEnrollment = nil
                watchCaptureLog.error("watch audio start failed: \(String(describing: error), privacy: .public)")
                throw WatchCaptureEngineError.audioStartFailed
            }
        }

        if self.locationArmed {
            let locationURL = self.paths.locationURL(directory: directory)
            do {
                try await self.storageActor.openLocationLogHeader(at: locationURL)
                guard await self.continueOpeningLifecycleOperation(generation) else { return false }
                if let lastKnownFix {
                    try await self.storageActor.appendLocationFix(lastKnownFix.carryForward(at: startedAt), at: locationURL)
                    guard await self.continueOpeningLifecycleOperation(generation) else { return false }
                }
                active.locationURL = locationURL
                self.openingSegment = active
            } catch {
                guard await self.continueOpeningLifecycleOperation(generation) else { return false }
                self.clearSunArcPresentationCoordinate()
                self.locationArmed = false
                self.locationProvider.stop()
                self.markPartial(&active, error: WatchCaptureFailureMapper.observerError(for: error))
                self.openingSegment = active
            }
        }

        manifest.partial = active.partialError != nil
        manifest.failureReason = active.partialError?.message
        manifest.state = .persisted
        active.manifest = manifest
        self.openingSegment = active
        do {
            try await self.storageActor.writeManifest(
                manifest,
                ensuringDirectory: false,
                transactionClass: .captureSafety
            )
        } catch {
            guard await self.continueOpeningLifecycleOperation(generation) else { return false }
            var failedActive = active
            self.markPartial(&failedActive, error: WatchCaptureFailureMapper.observerError(for: error))
            self.openingSegment = failedActive
            throw error
        }
        guard await self.continueOpeningLifecycleOperation(generation) else { return false }
        self.activeSegment = active
        self.locationFixDeliveryClosed = false
        self.openingSegment = nil
        self.openingSegmentHasPersistedManifest = false
        return true
    }

    /// An opening segment is intentionally kept out of `activeSegment` until
    /// its persisted manifest exists. If a Stop supersedes that opening while
    /// actor I/O is suspended, promote it only long enough for the established
    /// terminalization path to stop resources and retain durable media.
    func continueOpeningLifecycleOperation(
        _ generation: Int?,
        emptyDirectory: URL? = nil
    ) async -> Bool {
        guard let generation, !self.isLifecycleGenerationCurrent(generation) else { return true }
        if self.openingSegment != nil {
            await self.adoptOpeningFailureSegment()
        } else if let emptyDirectory {
            try? await self.storageActor.removeItem(at: emptyDirectory, transactionClass: .captureSafety)
        }
        _ = await self.continueLifecycleOperation(generation)
        return false
    }

    func adoptOpeningFailureSegment(
        _ explicitSegment: ActiveSegment? = nil,
        removeIfEmpty: Bool = true
    ) async {
        let segment = explicitSegment ?? self.openingSegment
        self.openingSegment = nil
        self.openingSegmentHasPersistedManifest = false
        self.activeSegment = nil
        guard let segment else { return }
        if removeIfEmpty, await self.removeSegmentDirectoryIfMediaIsProvablyEmpty(segment.directoryURL) {
            return
        }
        self.activeSegment = segment
    }

    /// A directory is disposable only when every owner-media path is known empty.
    /// A size-query failure deliberately retains the directory for reconciliation.
    func removeSegmentDirectoryIfMediaIsProvablyEmpty(_ directory: URL) async -> Bool {
        await self.storageActor.removeSegmentDirectoryIfMediaIsProvablyEmpty(at: directory)
    }

    func startSegmentationTask() {
        self.segmentationTask?.cancel()
        self.segmentationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    try await self.clock.sleep(for: .seconds(WatchCaptureTiming.segmentDurationSeconds))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self.lifecycleSerializer.submit(.rollover)
                await self.settled()
            }
        }
    }

    func rolloverInner(generation: Int, ownerSessionID: String) async {
        self.locationFixDeliveryClosed = true
        await self.waitForAdmittedLocationFixes()
        guard await self.continueLifecycleOperation(generation) else { return }
        guard var segment = self.activeSegment else { return }
        let end = self.clock.now()
        self.activeSegment = nil
        self.currentAudioEnrollment = nil
        let audioDuration: TimeInterval?
        if self.audioArmed, segment.audioURL != nil {
            do {
                audioDuration = try self.audioRecorder.stop()
            } catch {
                audioDuration = nil
                self.markPartial(&segment, error: WatchCaptureFailureMapper.observerError(for: error))
            }
        } else {
            audioDuration = nil
        }
        self.rolloverPriorSegment = segment
        self.rolloverPriorAudioDuration = audioDuration

        var rolloverTerminalReason: WatchCaptureTerminalReason?
        var discardEmptySuccessorAfterStop = false
        do {
            guard try await self.openSegment(
                startedAt: end,
                ownerSessionID: ownerSessionID,
                generation: generation
            ) else { return }
            guard await self.continueLifecycleOperation(generation) else { return }
            guard let newSegment = self.activeSegment, newSegment.hasLiveSensor else {
                await self.adoptOpeningFailureSegment(self.activeSegment)
                rolloverTerminalReason = self.reopenFailureTerminalReason()
                throw WatchCaptureEngineError.audioStartFailed
            }
            self.status = self.statusForRunningSegment(newSegment)
        } catch WatchCaptureEngineError.audioStartFailed {
            await self.adoptOpeningFailureSegment(removeIfEmpty: false)
            rolloverTerminalReason = self.reopenFailureTerminalReason()
            discardEmptySuccessorAfterStop = true
        } catch {
            await self.adoptOpeningFailureSegment(
                removeIfEmpty: !self.openingSegmentHasPersistedManifest
            )
            rolloverTerminalReason = self.reopenFailureTerminalReason()
        }

        if let rolloverTerminalReason {
            await self.terminalize(
                reason: rolloverTerminalReason,
                disposition: .detectedStoppedItself,
                at: end,
                discardEmptyActiveSegment: discardEmptySuccessorAfterStop
            )
            return
        }
        guard await self.finalize(
            segment: segment,
            audioDuration: audioDuration,
            end: end,
            generation: generation
        ) else { return }
        self.rolloverPriorSegment = nil
        self.rolloverPriorAudioDuration = nil
        guard await self.continueLifecycleOperation(generation) else { return }
        await self.publishStatus(.observing, envelopeAttachment: .omit)
        self.notifyPresentationChanged()
    }

    @discardableResult
    func finalize(
        segment: ActiveSegment,
        audioDuration: TimeInterval?,
        end: Date,
        generation: Int? = nil
    ) async -> Bool {
        await self.waitForAdmittedLocationFixes()
        if let generation, !self.isLifecycleGenerationCurrent(generation) {
            return false
        }
        let prepared = await self.prepareFinalization(
            segment: segment,
            audioDuration: audioDuration,
            end: end
        )
        if let generation, !self.isLifecycleGenerationCurrent(generation) {
            return false
        }
        if let verifiedAt = prepared.verifiedAudioAt {
            self.lastVerifiedAudioAt = verifiedAt
        }
        await self.persistFinalization(
            prepared,
            sessionID: self.currentSessionID,
            source: self.ownerSourceToken,
            relayTrigger: .segmentFinalization
        )
        return true
    }

    func finalizeTerminalSegment(
        _ segment: ActiveSegment,
        audioDuration: TimeInterval?,
        end: Date
    ) async {
        let prepared = await self.prepareFinalization(
            segment: segment,
            audioDuration: audioDuration,
            end: end
        )
        await self.persistFinalization(
            prepared,
            sessionID: self.currentSessionID,
            source: self.ownerSourceToken,
            relayTrigger: .segmentFinalization
        )
    }

    func prepareFinalization(
        segment: ActiveSegment,
        audioDuration: TimeInterval?,
        end: Date
    ) async -> PreparedFinalization {
        await self.waitForAdmittedLocationFixes()
        var segment = segment
        var manifest = segment.manifest
        // `.captured` is the durable intent record written before either media
        // side effect; `.persisted` proves the segment finished opening.
        let openingFailure = manifest.state == .captured
        let declaredSensorEvidence = await self.retainDeclaredSensors(
            &manifest,
            directory: segment.directoryURL,
            requirePositiveSize: openingFailure
        )
        var declaredSensors = declaredSensorEvidence.sensors
        var hasUncertainMedia = !declaredSensorEvidence.unknownPresence.isEmpty
        var duration = openingFailure
            ? max(manifest.duration, 0)
            : max(audioDuration ?? end.timeIntervalSince(manifest.startedAt), 0)
        manifest.duration = duration
        var verifiedAudioAt: Date?

        if declaredSensors.contains(.audio) {
            let audioURL = self.paths.audioURL(directory: segment.directoryURL)
            if declaredSensorEvidence.unknownPresence.contains(.audio) {
                manifest.partial = true
            } else {
                switch await self.audioProbeResult(at: audioURL) {
                case let .decodable(probedDuration):
                    duration = probedDuration
                    manifest.duration = probedDuration
                    verifiedAudioAt = manifest.startedAt.addingTimeInterval(probedDuration)
                case .confirmedUndecodable:
                    manifest.partial = true
                    if openingFailure {
                        manifest.lost = false
                        do {
                            try await self.storageActor.removeItem(at: audioURL, transactionClass: .captureSafety)
                            declaredSensors.removeAll { $0 == .audio }
                            manifest.sensors = declaredSensors
                        } catch {
                            hasUncertainMedia = true
                        }
                    } else {
                        manifest.lost = true
                        manifest.failureReason = WatchCaptureTerminalReason.audioUndecodable.observerError.message
                        try? await self.storageActor.removeItem(at: audioURL, transactionClass: .captureSafety)
                    }
                case .ioUnknown:
                    manifest.partial = true
                    hasUncertainMedia = true
                }
            }
        }

        if declaredSensors.contains(.location) {
            let locationURL = self.paths.locationURL(directory: segment.directoryURL)
            if declaredSensorEvidence.unknownPresence.contains(.location) {
                manifest.partial = true
            } else {
                do {
                    let stats = try await self.storageActor.finalizeLocationLog(at: locationURL, armed: true)
                    manifest.fixCount = stats.fixCount
                    manifest.gap = stats.gap
                } catch {
                    self.markPartial(&segment, error: WatchCaptureFailureMapper.observerError(for: error))
                    manifest.partial = true
                    manifest.failureReason = segment.partialError?.message
                    hasUncertainMedia = true
                }
            }
        } else {
            manifest.fixCount = 0
            manifest.gap = false
        }

        if let partialError = segment.partialError {
            manifest.partial = true
            manifest.failureReason = partialError.message
        }

        let disposition: FinalizationDisposition
        if openingFailure, declaredSensors.isEmpty, !hasUncertainMedia {
            disposition = .discard
        } else if hasUncertainMedia {
            disposition = .retain
        } else {
            disposition = .queue
        }
        return PreparedFinalization(
            segment: segment,
            manifest: manifest,
            verifiedAudioAt: verifiedAudioAt,
            disposition: disposition
        )
    }

    func persistFinalization(
        _ prepared: PreparedFinalization,
        sessionID: String?,
        source: WatchCaptureSourceToken?,
        relayTrigger: RelayTrigger
    ) async {
        let segment = prepared.segment
        var manifest = prepared.manifest
        switch prepared.disposition {
        case .discard:
            guard await self.removeSegmentDirectoryIfMediaIsProvablyEmpty(segment.directoryURL) else {
                self.status = .needsAttention(.unavailable(reason: SourceVocabulary.watchStatusSaveFailed))
                return
            }
            return
        case .retain:
            do {
                try await self.storageActor.writeManifest(
                    manifest,
                    ensuringDirectory: false,
                    transactionClass: .captureSafety
                )
            } catch {
                self.status = .needsAttention(WatchCaptureFailureMapper.observerError(for: error))
            }
            return
        case .queue:
            break
        }
        if !manifest.zoneSnapshotRecorded {
            let zone: TimeZone
            do {
                zone = try self.zoneSource.currentTimeZone()
            } catch {
                watchCaptureLog.error(
                    "watch legacy finalize time zone read failed: \(String(describing: error), privacy: .public)"
                )
                self.status = .needsAttention(WatchCaptureFailureMapper.observerError(for: error))
                return
            }
            let finalSegment = self.paths.segmentString(
                for: manifest.startedAt,
                durationSeconds: max(manifest.duration, 1),
                timeZone: zone
            )
            let stamp = SegmentTimeZoneStamp(timeZone: zone, startedAt: manifest.startedAt)
            do {
                _ = try await self.storageActor.moveSegmentDirectoryIfNeeded(
                    currentURL: segment.directoryURL,
                    day: manifest.day,
                    currentSegment: manifest.segment,
                    finalSegment: finalSegment
                )
                manifest.segment = finalSegment
                manifest.tz = stamp.tz
                manifest.utcOffsetSeconds = stamp.utcOffsetSeconds
                manifest.state = .finalized
                try await self.storageActor.writeManifest(
                    manifest,
                    ensuringDirectory: false,
                    transactionClass: .captureSafety
                )
                manifest.state = .queued
                try await self.storageActor.writeManifest(
                    manifest,
                    ensuringDirectory: false,
                    transactionClass: .captureSafety
                )
                if manifest.partial {
                    watchCaptureLog.error(
                        "watch segment partial id=\(manifest.id.uuidString, privacy: .public) state=queued"
                    )
                }
                self.queuedCount += 1
                await self.incrementSegmentsProduced(sessionID: sessionID, source: source)
                self.requestRelayDrain(trigger: relayTrigger)
            } catch {
                self.status = .needsAttention(WatchCaptureFailureMapper.observerError(for: error))
            }
        } else {
            let stem = manifest.segment.components(separatedBy: "_").first ?? manifest.segment
            let durationSuffix = "\(SegmentWireTimeFormatter.durationSuffix(seconds: manifest.duration))"
            let (finalDay, finalSegment) = await self.bumpSegment(
                day: manifest.day,
                stem: stem,
                durationSuffix: durationSuffix,
                excludingDirectoryName: manifest.segment
            )
            do {
                _ = try await self.storageActor.moveSegmentDirectoryIfNeeded(
                    currentURL: segment.directoryURL,
                    day: finalDay,
                    currentSegment: manifest.segment,
                    finalSegment: finalSegment
                )
                manifest.day = finalDay
                manifest.segment = finalSegment
                manifest.state = .finalized
                try await self.storageActor.writeManifest(
                    manifest,
                    ensuringDirectory: false,
                    transactionClass: .captureSafety
                )
                manifest.state = .queued
                try await self.storageActor.writeManifest(
                    manifest,
                    ensuringDirectory: false,
                    transactionClass: .captureSafety
                )
                if manifest.partial {
                    watchCaptureLog.error(
                        "watch segment partial id=\(manifest.id.uuidString, privacy: .public) state=queued"
                    )
                }
                self.queuedCount += 1
                await self.incrementSegmentsProduced(sessionID: sessionID, source: source)
                self.requestRelayDrain(trigger: relayTrigger)
            } catch {
                self.status = .needsAttention(WatchCaptureFailureMapper.observerError(for: error))
            }
        }
    }

    private func bumpSegment(
        day: String,
        stem: String,
        durationSuffix: String,
        excludingDirectoryName: String?
    ) async -> (day: String, segment: String) {
        guard stem.count == 6, Int(stem) != nil else {
            return (day, "\(stem)_\(durationSuffix)")
        }
        var currentDay = day
        var currentStem = stem
        while true {
            let entries: [String]
            do {
                entries = try await self.storageActor.listDayDirectorySegmentNames(day: currentDay)
            } catch {
                watchCaptureLog.error(
                    "watch listing day directory failed: \(String(describing: error), privacy: .public)"
                )
                return (currentDay, "\(currentStem)_\(durationSuffix)")
            }
            let isTaken = entries.contains { entry in
                guard entry != excludingDirectoryName else { return false }
                return entry.hasPrefix("\(currentStem)_")
            }
            if !isTaken {
                return (currentDay, "\(currentStem)_\(durationSuffix)")
            }
            let startIndex = currentStem.startIndex
            let hStr = String(currentStem[startIndex..<currentStem.index(startIndex, offsetBy: 2)])
            let mStr = String(currentStem[currentStem.index(startIndex, offsetBy: 2)..<currentStem.index(startIndex, offsetBy: 4)])
            let sStr = String(currentStem[currentStem.index(startIndex, offsetBy: 4)..<currentStem.endIndex])
            guard var h = Int(hStr), var m = Int(mStr), var s = Int(sStr) else {
                return (currentDay, "\(currentStem)_\(durationSuffix)")
            }
            s += 1
            if s >= 60 {
                s = 0
                m += 1
            }
            if m >= 60 {
                m = 0
                h += 1
            }
            if h >= 24 {
                h = 0
                m = 0
                s = 0
                // Converting the stem through the segment zone repeats or skips the Berlin fold.
                var gmtCalendar = Calendar(identifier: .gregorian)
                gmtCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
                gmtCalendar.locale = Locale(identifier: "en_US_POSIX")
                let gmtFormatter = DateFormatter()
                gmtFormatter.locale = Locale(identifier: "en_US_POSIX")
                gmtFormatter.timeZone = TimeZone(secondsFromGMT: 0)!
                gmtFormatter.calendar = gmtCalendar
                gmtFormatter.dateFormat = "yyyyMMdd"
                guard let parsedDay = gmtFormatter.date(from: currentDay),
                      let nextDay = gmtCalendar.date(byAdding: .day, value: 1, to: parsedDay) else {
                    return (currentDay, "\(currentStem)_\(durationSuffix)")
                }
                currentDay = gmtFormatter.string(from: nextDay)
                currentStem = "000000"
            } else {
                currentStem = String(format: "%02d%02d%02d", h, m, s)
            }
        }
    }

    func recoverUnclean(_ entry: WatchCaptureCatalogEntry, sessionID: String?) async throws {
        var manifest = entry.manifest
        manifest.partial = true
        let segment = ActiveSegment(
            directoryURL: entry.directoryURL,
            manifest: manifest,
            audioURL: manifest.sensors.contains(.audio)
                ? self.paths.audioURL(directory: entry.directoryURL) : nil,
            locationURL: manifest.sensors.contains(.location)
                ? self.paths.locationURL(directory: entry.directoryURL) : nil,
            partialError: nil,
            hasElapsedLocationCoverage: false
        )
        var prepared = await self.prepareFinalization(
            segment: segment,
            audioDuration: nil,
            end: manifest.startedAt.addingTimeInterval(manifest.duration)
        )
        if prepared.manifest.lost {
            var lostManifest = prepared.manifest
            lostManifest.failureReason = AppStrings.ios_watch_failurereason()
            prepared = PreparedFinalization(
                segment: prepared.segment,
                manifest: lostManifest,
                verifiedAudioAt: prepared.verifiedAudioAt,
                disposition: prepared.disposition
            )
            self.status = .needsAttention(.unavailable(reason: AppStrings.ios_watch_failurereason()))
        }
        await self.persistFinalization(
            prepared,
            sessionID: sessionID,
            source: nil,
            relayTrigger: .launchReconciliation
        )
    }

    func retainDeclaredSensors(
        _ manifest: inout WatchSegmentManifest,
        directory: URL,
        requirePositiveSize: Bool
    ) async -> DeclaredSensorEvidence {
        var unknownPresence: [WatchSensor] = []
        var retainedSensors: [WatchSensor] = []
        for sensor in manifest.sensors {
            let url: URL
            switch sensor {
            case .audio:
                url = self.paths.audioURL(directory: directory)
            case .location:
                url = self.paths.locationURL(directory: directory)
            }
            guard requirePositiveSize else {
                if await self.storageActor.fileExists(at: url, transactionClass: .captureSafety) {
                    retainedSensors.append(sensor)
                }
                continue
            }
            do {
                if try await self.storageActor.fileSize(at: url, transactionClass: .captureSafety) > 0 {
                    retainedSensors.append(sensor)
                }
            } catch {
                unknownPresence.append(sensor)
                retainedSensors.append(sensor)
            }
        }
        manifest.sensors = retainedSensors
        return DeclaredSensorEvidence(
            sensors: manifest.sensors,
            unknownPresence: unknownPresence
        )
    }

    func audioProbeResult(at url: URL) async -> WatchAudioProbeResult {
        await self.storageActor.probeAudio(at: url)
    }

    func incrementSegmentsProduced(
        sessionID: String?,
        source: WatchCaptureSourceToken?
    ) async {
        guard let sessionID else { return }
        if var record = try? await self.storageActor.readSessionRecord(transactionClass: .maintenance), record.sessionID == sessionID {
            record.segmentsProduced += 1
            do {
                try await self.storageActor.writeSessionRecord(record, transactionClass: .maintenance)
            } catch {
                watchCaptureLog.error("watch segment count write failed: \(String(describing: error), privacy: .public)")
                self.persistenceAdvisory = .sessionRecordWriteFailed
                return
            }
        }
        guard var entry = await self.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: self.clock.now(),
            transactionClass: .maintenance
        ) else { return }

        if source != nil,
           self.executingLifecycleIntent != .reconcile,
           entry.terminalAt == nil,
           source?.sessionID == entry.sessionID {
            entry.lastObservedAt = self.clock.now()
            entry.lastVerifiedAudioAt = self.lastVerifiedAudioAt
            entry.lastAudioCurrentTime = self.lastAudioCurrentTime
            entry.zeroAudioCurrentTimeObservationCount = self.zeroAudioCurrentTimeObservationCount
            entry.audioArmed = self.audioArmed
            entry.audioSessionIsActive = self.audioSessionIsActive
            entry.locationArmed = self.locationArmed
            let snap = self.environmentProvider.snapshot()
            entry.batteryLevelAtEnd = snap.watchBatteryLevel.value
            entry.batteryStateAtEnd = snap.watchBatteryState.value
            entry.lowPowerModeEnabledAtEnd = snap.watchLowPowerModeEnabled.value
            entry.thermalStateAtEnd = snap.watchThermalState.value
        }

        if let record = try? await self.storageActor.readSessionRecord(transactionClass: .maintenance),
           record.sessionID == sessionID,
           record.state == .terminal,
           let terminalReason = record.terminalReason,
           let terminalDisposition = record.terminalDisposition,
           let terminalAt = record.terminalAt {
            entry.terminalReason = terminalReason
            entry.terminalDisposition = terminalDisposition
            entry.terminalAt = terminalAt
        }
        entry.segmentsProduced += 1
        do {
            try await self.storageActor.upsertSessionHistory(
                entry,
                asOf: self.clock.now(),
                transactionClass: .maintenance
            )
        } catch {
            watchCaptureLog.error("watch segment history write failed: \(String(describing: error), privacy: .public)")
            self.persistenceAdvisory = .sessionRecordWriteFailed
        }
    }

    func handleFix(_ fix: WatchLocationFix, for expectedSegmentID: UUID?) async {
        self.lastKnownFix = fix
        guard self.locationArmed else { return }
        guard let expectedSegmentID,
              var segment = self.activeSegment,
              segment.manifest.id == expectedSegmentID,
              let locationURL = segment.locationURL
        else { return }
        do {
            try await self.storageActor.appendLocationFix(fix, at: locationURL)
            guard var currentSegment = self.activeSegment,
                  currentSegment.manifest.id == expectedSegmentID
            else { return }
            currentSegment.hasElapsedLocationCoverage = true
            self.activeSegment = currentSegment
            self.locationAdvisory = nil
            self.sunArcPresentationCoordinate = SunArcCoordinate(latitude: fix.lat, longitude: fix.lon)
            self.notifyPresentationChanged()
        } catch {
            self.markPartial(&segment, error: WatchCaptureFailureMapper.observerError(for: error))
            self.activeSegment = segment
            self.locationAdvisory = .writeFailed
            self.clearSunArcPresentationCoordinate()
            self.locationArmed = false
            self.locationProvider.stop()
            if self.audioArmed, segment.audioURL != nil {
                watchCaptureLog.info(
                    "watch sensor lost id=\(segment.manifest.id.uuidString, privacy: .public) sensor=location survivor=audio"
                )
            }
            self.notifyPresentationChanged()
        }
    }

    func handleAuthorizationChanged(_ authorization: WatchLocationAuthorization) {
        guard self.locationArmed, authorization != .authorized else { return }
        self.clearSunArcPresentationCoordinate()
        self.locationArmed = false
        self.locationProvider.stop()
        self.locationAdvisory = .authorizationLost
        if var segment = self.activeSegment {
            self.markPartial(&segment, error: .unavailable(reason: SourceVocabulary.watchLocationUnavailable))
            self.activeSegment = segment
        }
        if self.audioArmed, let segment = self.activeSegment, segment.audioURL != nil {
            watchCaptureLog.info(
                "watch sensor lost id=\(segment.manifest.id.uuidString, privacy: .public) sensor=location survivor=audio"
            )
        }
        self.notifyPresentationChanged()
    }

    func handleLocationFailure(_ error: any Error) {
        guard self.locationArmed else { return }
        self.clearSunArcPresentationCoordinate()
        self.locationAdvisory = .providerFailed
        if var segment = self.activeSegment {
            self.markPartial(&segment, error: WatchCaptureFailureMapper.observerError(for: error))
            self.activeSegment = segment
        }
        self.notifyPresentationChanged()
    }

    func markPartial(_ segment: inout ActiveSegment, error: ObserverError) {
        segment.partialError = error
        segment.manifest.partial = true
        segment.manifest.failureReason = error.message
    }

    func clearSunArcPresentationCoordinate() {
        self.sunArcPresentationCoordinate = nil
    }

    func statusForRunningSegment(_ segment: ActiveSegment) -> WatchCaptureRuntimeStatus {
        _ = segment
        return .active
    }

    func installAudioSessionObservers(source: WatchCaptureSourceToken) {
        self.removeAudioSessionObservers()
        let notificationHandoff = self.audioSessionNotificationHandoff
        self.audioSessionObservers.append(self.notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self, source] notification in
            guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue)
            else { return }
            notificationHandoff { [weak self, source] in
                self?.handleInterruption(type, source: source)
            }
        })
        self.audioSessionObservers.append(self.notificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self, source] _ in
            notificationHandoff { [weak self, source] in
                self?.handleRouteChange(source: source)
            }
        })
        self.audioSessionObservers.append(self.notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereLostNotification,
            object: nil,
            queue: nil
        ) { [weak self, source] _ in
            notificationHandoff { [weak self, source] in
                self?.submitTerminalIntent(
                    reason: .audioMediaServicesLost,
                    disposition: .detectedStoppedItself,
                    source: source
                )
            }
        })
        self.audioSessionObservers.append(self.notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { [weak self, source] _ in
            notificationHandoff { [weak self, source] in
                self?.submitTerminalIntent(
                    reason: .audioMediaServicesReset,
                    disposition: .detectedStoppedItself,
                    source: source
                )
            }
        })
    }

    func removeAudioSessionObservers() {
        for observer in self.audioSessionObservers {
            self.notificationCenter.removeObserver(observer)
        }
        self.audioSessionObservers = []
    }

    func handleInterruption(_ type: AVAudioSession.InterruptionType, source: WatchCaptureSourceToken) {
        switch type {
        case .began:
            self.lifecycleSerializer.submit(.audioInterruptionBegan(source))
        case .ended:
            self.lifecycleSerializer.submit(.resumeInterruptedAudio(source))
        @unknown default:
            break
        }
    }

    func handleRouteChange(source: WatchCaptureSourceToken) {
        if self.interruptedAudioSource != nil, self.audioSession.hasSuitableInput {
            self.lifecycleSerializer.submit(.resumeInterruptedAudio(source))
            return
        }
        guard self.activeSegment != nil, !self.audioSession.hasSuitableInput else { return }
        self.submitTerminalIntent(
            reason: .audioRouteUnavailable,
            disposition: .detectedStoppedItself,
            source: source
        )
    }

    func submitTerminalIntent(
        reason: WatchCaptureTerminalReason,
        disposition: WatchCaptureTerminalDisposition,
        livenessEvidence: WatchCaptureLivenessEvidence? = nil,
        source: WatchCaptureSourceToken
    ) {
        self.lifecycleSerializer.submit(.terminal(.init(
            reason: reason,
            disposition: disposition,
            livenessEvidence: livenessEvidence,
            source: source
        )))
    }

    func notifyPresentationChanged() {
        self.onPresentationChanged?(self.ownerPresentation)
    }

    func beginAudioInterruption(source: WatchCaptureSourceToken) async {
        guard var segment = self.activeSegment else { return }
        self.interruptedAudioSource = source
        self.audioResumeAttempt = 0
        self.cancelAudioResumeRetry()
        self.cancelHeartbeatTask()
        self.segmentationTask?.cancel()
        self.segmentationTask = nil
        self.locationFixDeliveryClosed = true
        await self.waitForAdmittedLocationFixes()
        self.activeSegment = nil
        self.currentAudioEnrollment = nil
        let audioDuration: TimeInterval?
        do {
            audioDuration = try self.audioRecorder.stop()
        } catch {
            audioDuration = nil
            self.markPartial(&segment, error: WatchCaptureFailureMapper.observerError(for: error))
        }
        // The system has already deactivated the session. Keep our flag honest so
        // resumption always performs an explicit activation.
        self.audioSessionIsActive = false
        _ = await self.finalize(
            segment: segment,
            audioDuration: audioDuration,
            end: self.clock.now()
        )
        self.status = .needsAttention(WatchCaptureTerminalReason.audioInterrupted.observerError)
        await self.publishStatus(.idle, envelopeAttachment: .omit)
        self.notifyPresentationChanged()
        self.scheduleAudioResumeRetry(source: source)
    }

    func attemptInterruptedAudioResume(source: WatchCaptureSourceToken) async {
        guard self.interruptedAudioSource?.sessionID == source.sessionID,
              let currentSessionID,
              currentSessionID == source.sessionID
        else { return }
        self.cancelAudioResumeRetry()
        do {
            try self.audioSession.setCategory(.record, mode: .measurement, options: [])
            try self.audioSession.setActive(true, options: [])
            self.audioSessionIsActive = true
            guard try await self.openSegment(
                startedAt: self.clock.now(),
                ownerSessionID: currentSessionID,
                generation: nil
            ), let segment = self.activeSegment, segment.hasLiveSensor else {
                throw WatchCaptureEngineError.audioStartFailed
            }
            self.interruptedAudioSource = nil
            self.audioResumeAttempt = 0
            self.locationFixDeliveryClosed = false
            self.status = self.statusForRunningSegment(segment)
            self.startSegmentationTask()
            self.startHeartbeatTask(source: source)
            self.onDiagnosticsRefreshRequested?()
            await self.publishStatus(.observing, envelopeAttachment: .attach)
            self.notifyPresentationChanged()
        } catch {
            await self.retainFailedAudioResumeAttempt(error: error)
            self.status = .needsAttention(WatchCaptureTerminalReason.audioInterrupted.observerError)
            await self.publishStatus(.idle, envelopeAttachment: .omit)
            self.notifyPresentationChanged()
            self.scheduleAudioResumeRetry(source: source)
        }
    }

    func retainFailedAudioResumeAttempt(error: any Error) async {
        var segment = self.activeSegment ?? self.openingSegment
        self.activeSegment = nil
        self.openingSegment = nil
        self.openingSegmentHasPersistedManifest = false
        self.currentAudioEnrollment = nil
        if segment?.audioURL != nil {
            do {
                let duration = try self.audioRecorder.stop()
                if let segment {
                    await self.finalizeTerminalSegment(segment, audioDuration: duration, end: self.clock.now())
                }
            } catch {
                if var retained = segment {
                    self.markPartial(&retained, error: WatchCaptureFailureMapper.observerError(for: error))
                    segment = retained
                    await self.finalizeTerminalSegment(retained, audioDuration: nil, end: self.clock.now())
                }
            }
        } else if let segment {
            _ = await self.removeSegmentDirectoryIfMediaIsProvablyEmpty(segment.directoryURL)
        }
        if self.audioSessionIsActive {
            try? self.audioSession.setActive(false, options: [])
            self.audioSessionIsActive = false
        }
        watchCaptureLog.error(
            "watch audio interruption resume failed: \(String(describing: error), privacy: .public)"
        )
    }

    func scheduleAudioResumeRetry(source: WatchCaptureSourceToken) {
        guard self.interruptedAudioSource?.sessionID == source.sessionID else { return }
        let attempt = self.audioResumeAttempt
        self.audioResumeAttempt += 1
        let delay = Self.audioResumeRetryDelay(attempt: attempt)
        self.cancelAudioResumeRetry()
        self.audioResumeRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  self.interruptedAudioSource?.sessionID == source.sessionID
            else { return }
            self.lifecycleSerializer.submit(.resumeInterruptedAudio(source))
        }
    }

    func cancelAudioResumeRetry() {
        self.audioResumeRetryTask?.cancel()
        self.audioResumeRetryTask = nil
    }

    nonisolated static func audioResumeRetryDelay(attempt: Int) -> TimeInterval {
        let delays: [TimeInterval] = [1, 2, 5, 15, 30, 60]
        return delays[min(max(attempt, 0), delays.count - 1)]
    }

    func requestRelayDrain(trigger: RelayTrigger) {
        let handoff = self.signposter.begin(
            .relayHandoff,
            fields: WatchSignpostFields(trigger: trigger)
        )
        self.onRelayDrainRequested?(trigger)
        self.signposter.end(handoff, fields: WatchSignpostFields(trigger: trigger, result: .completed))
    }

    /// A session is live only when its lifetime count and first history row both persist;
    /// the storage actor writes them together in one transaction, before the microphone.
    @discardableResult
    func mintSessionIdentity(startedAt: Date, attributeStartTiming: Bool = false) async -> Bool {
        guard self.currentSessionID == nil, self.sessionStartedAt == nil else {
            return self.currentSessionID != nil && self.sessionStartedAt != nil
        }
        let sessionID = UUID().uuidString
        if attributeStartTiming {
            self.startTimingSessionID = sessionID
        }
        // The id is new, so there is no prior row to read and merge.
        let entry = self.sessionHistoryEntry(
            id: sessionID,
            start: startedAt,
            prior: nil,
            record: nil,
            terminalAt: nil,
            liveness: nil,
            environment: nil
        )
        switch await self.storageActor.mintSession(entry, asOf: self.clock.now()) {
        case .minted:
            self.currentSessionID = sessionID
            self.sessionStartedAt = startedAt
            return true
        case .counterUnreadable:
            watchCaptureLog.error("watch session counter unreadable")
        case let .counterWriteFailed(error):
            watchCaptureLog.error("watch session counter write failed: \(error, privacy: .public)")
        case let .historyWriteFailed(error, counterRevertFailure):
            watchCaptureLog.error("watch session history write failed: \(error, privacy: .public)")
            if let counterRevertFailure {
                watchCaptureLog.error("watch session counter rollback failed: \(counterRevertFailure, privacy: .public)")
            }
        }
        if self.startTimingSessionID == sessionID {
            self.startTimingSessionID = nil
        }
        self.persistenceAdvisory = .sessionRecordWriteFailed
        return false
    }

    /// Records how far into the pending owner start a step was reached, once per step.
    func markStartStep(_ step: WritableKeyPath<WatchCaptureStartTiming, Int?>) {
        guard let origin = self.startTimingOrigin,
              self.startTiming != nil,
              self.startTiming?[keyPath: step] == nil,
              self.lifecycleState == .starting || step == \.runningMs
        else { return }
        let elapsed = max(0, self.monotonicSeconds() - origin)
        self.startTiming?[keyPath: step] = Int((elapsed * 1000).rounded())
    }

    static let ownerLeftBeforeMicrophoneStatus = WatchCaptureRuntimeStatus.needsAttention(
        .unavailable(reason: SourceVocabulary.watchStartOwnerLeftBeforeMicrophone)
    )

    @discardableResult
    func beginStatusSession(startedAt: Date) async -> Bool {
        await self.mintSessionIdentity(startedAt: startedAt)
    }

    func publishStatus(
        _ phase: WatchStatusContext.Phase,
        envelopeAttachment: WatchStatusEnvelopeAttachment = .omit
    ) async {
        self.statusSeq += 1
        let asOf = self.clock.now()
        if phase != .idle, self.currentSessionID == nil || self.sessionStartedAt == nil {
            _ = await self.beginStatusSession(startedAt: asOf)
        }
        let diagnosticsEnvelope: Data?
        switch envelopeAttachment {
        case .attach:
            diagnosticsEnvelope = self.onDiagnosticsEnvelopeRequested?(asOf)
        case .omit:
            diagnosticsEnvelope = nil
        }
        let hearBackWindowStart = self.onHearBackWindowStartRequested?()
        let confirmingHearBackSeconds: Double
        if self.confirmingCount > 0, let hearBackWindowStart {
            let baseline = max(self.oldestDeliveredAt ?? asOf, hearBackWindowStart)
            confirmingHearBackSeconds = max(0, asOf.timeIntervalSince(baseline))
        } else {
            confirmingHearBackSeconds = 0
        }
        let context = WatchStatusContext(
            phase: phase,
            sessionID: self.currentSessionID,
            startedAt: self.sessionStartedAt,
            asOf: asOf,
            seq: self.statusSeq,
            queuedCount: max(0, self.queuedCount),
            transferringCount: max(0, self.transferringCount),
            confirmingCount: max(0, self.confirmingCount),
            confirmingHearBackSeconds: confirmingHearBackSeconds,
            audioTerminalReason: self.terminalReason,
            audioTerminalDisposition: self.terminalDisposition,
            diagnosticsEnvelope: diagnosticsEnvelope
        )
        self.onPublishStatus?(context)
    }

    func setSettingsRouteIfVacant(_ route: WatchCaptureSettingsRoute) {
        if self.settingsRoute == nil {
            self.settingsRoute = route
        }
    }

    func upsertSessionHistory(
        record: WatchCaptureSessionRecord? = nil,
        sessionID: String? = nil,
        startedAt: Date? = nil,
        terminalAt: Date? = nil,
        liveness: WatchCaptureLivenessEvidence?,
        environment: WatchRelayDiagnosticsEnvironmentSnapshot?,
        transactionClass: WatchCaptureStorageTransactionClass
    ) async -> Bool {
        let id = record?.sessionID ?? sessionID ?? self.currentSessionID
        let start = record?.startedAt ?? startedAt ?? self.sessionStartedAt
        guard let id, let start else { return false }
        let prior = await self.storageActor.sessionHistoryEntry(
            sessionID: id,
            asOf: self.clock.now(),
            transactionClass: transactionClass
        )
        let entry = self.sessionHistoryEntry(
            id: id,
            start: start,
            prior: prior,
            record: record,
            terminalAt: terminalAt,
            liveness: liveness,
            environment: environment
        )
        do {
            try await self.storageActor.upsertSessionHistory(
                entry,
                asOf: self.clock.now(),
                transactionClass: transactionClass
            )
            return true
        } catch {
            watchCaptureLog.error("watch session history write failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// The history row for `id` from the engine's current state over its prior row.
    func sessionHistoryEntry(
        id: String,
        start: Date,
        prior: WatchCaptureSessionHistoryEntry?,
        record: WatchCaptureSessionRecord?,
        terminalAt: Date?,
        liveness: WatchCaptureLivenessEvidence?,
        environment: WatchRelayDiagnosticsEnvironmentSnapshot?
    ) -> WatchCaptureSessionHistoryEntry {
        let terminalSnapshotExists = prior?.terminalAt != nil
        let batteryLevelAtEnd: Double?
        let batteryStateAtEnd: String?
        let lowPowerModeEnabledAtEnd: Bool?
        let thermalStateAtEnd: String?
        let lastObservedAt: Date?
        if let environment {
            batteryLevelAtEnd = environment.watchBatteryLevel.value
            batteryStateAtEnd = environment.watchBatteryState.value
            lowPowerModeEnabledAtEnd = environment.watchLowPowerModeEnabled.value
            thermalStateAtEnd = environment.watchThermalState.value
            lastObservedAt = self.clock.now()
        } else {
            batteryLevelAtEnd = prior?.batteryLevelAtEnd
            batteryStateAtEnd = prior?.batteryStateAtEnd
            lowPowerModeEnabledAtEnd = prior?.lowPowerModeEnabledAtEnd
            thermalStateAtEnd = prior?.thermalStateAtEnd
            lastObservedAt = prior?.lastObservedAt
        }
        return WatchCaptureSessionHistoryEntry(
            sessionID: id,
            startedAt: start,
            terminalAt: record?.terminalAt ?? terminalAt ?? prior?.terminalAt,
            terminalReason: record?.terminalReason ?? self.terminalReason ?? prior?.terminalReason,
            terminalDisposition: record?.terminalDisposition ?? self.terminalDisposition ?? prior?.terminalDisposition,
            startRefusalReason: self.startRefusalReason ?? prior?.startRefusalReason,
            settingsRoute: self.settingsRoute ?? prior?.settingsRoute,
            audioArmed: terminalSnapshotExists ? prior?.audioArmed ?? false : self.audioArmed,
            audioSessionIsActive: terminalSnapshotExists ? prior?.audioSessionIsActive ?? false : self.audioSessionIsActive,
            locationArmed: terminalSnapshotExists ? prior?.locationArmed ?? false : self.locationArmed,
            segmentsProduced: record?.segmentsProduced ?? prior?.segmentsProduced ?? 0,
            batteryLevelAtEnd: batteryLevelAtEnd,
            batteryStateAtEnd: batteryStateAtEnd,
            lowPowerModeEnabledAtEnd: lowPowerModeEnabledAtEnd,
            thermalStateAtEnd: thermalStateAtEnd,
            lastVerifiedAudioAt: terminalSnapshotExists ? prior?.lastVerifiedAudioAt : self.lastVerifiedAudioAt,
            lastAudioCurrentTime: liveness?.audioCurrentTime ?? (terminalSnapshotExists ? prior?.lastAudioCurrentTime : self.lastAudioCurrentTime),
            zeroAudioCurrentTimeObservationCount: liveness?.zeroAudioCurrentTimeObservationCount ?? (terminalSnapshotExists ? prior?.zeroAudioCurrentTimeObservationCount : self.zeroAudioCurrentTimeObservationCount),
            lastObservedAt: lastObservedAt,
            locationAdvisory: self.locationAdvisory ?? prior?.locationAdvisory,
            persistenceAdvisory: self.persistenceAdvisory ?? prior?.persistenceAdvisory,
            startTiming: WatchCaptureStartTiming.fuller(
                self.startTimingSessionID == id ? self.startTiming : nil,
                prior?.startTiming
            )
        )
    }

    func reopenFailureTerminalReason() -> WatchCaptureTerminalReason {
        self.audioRecorder.microphonePermission == .denied ? .microphonePermissionRevoked : .audioStartFailed
    }

    func startHeartbeatTask(source: WatchCaptureSourceToken) {
        self.cancelHeartbeatTask()
        self.cancelAudioResumeRetry()
        self.interruptedAudioSource = nil
        self.audioResumeAttempt = 0
        self.heartbeatTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    try await self.clock.sleep(for: .seconds(Self.heartbeatIntervalSeconds))
                } catch {
                    return
                }
                guard !Task.isCancelled, self.activeSegment != nil else { return }
                guard self.evaluateAudioLiveness(source: source) else { return }
                await self.publishStatus(.observing, envelopeAttachment: .omit)
            }
        }
    }

    func cancelHeartbeatTask() {
        self.heartbeatTask?.cancel()
        self.heartbeatTask = nil
    }

    func writeActiveSessionRecord(startedAt: Date) async {
        guard let currentSessionID else { return }
        let record = WatchCaptureSessionRecord(
            sessionID: currentSessionID,
            startedAt: startedAt,
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil,
            segmentsProduced: 0
        )
        do {
            try await self.storageActor.writeSessionRecord(record, transactionClass: .captureSafety)
            _ = await self.upsertSessionHistory(
                record: record,
                liveness: nil,
                environment: self.environmentProvider.snapshot(),
                transactionClass: .captureSafety
            )
        } catch {
            watchCaptureLog.error("watch active session record write failed: \(String(describing: error), privacy: .public)")
            self.persistenceAdvisory = .sessionRecordWriteFailed
        }
    }

    @discardableResult
    func persistTerminalFact(
        reason: WatchCaptureTerminalReason,
        disposition: WatchCaptureTerminalDisposition,
        at date: Date,
        liveness: WatchCaptureLivenessEvidence? = nil,
        sessionID: String? = nil,
        startedAt: Date? = nil
    ) async -> WatchCaptureSessionRecord? {
        self.terminalReason = reason
        self.terminalDisposition = disposition
        if reason == .microphonePermissionRevoked {
            self.setSettingsRouteIfVacant(.microphone)
        }
        guard let currentSessionID = sessionID ?? self.currentSessionID,
              let sessionStartedAt = startedAt ?? self.sessionStartedAt
        else { return nil }
        let priorRecord = try? await self.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = WatchCaptureSessionRecord(
            sessionID: currentSessionID,
            startedAt: sessionStartedAt,
            state: .terminal,
            terminalReason: reason,
            terminalDisposition: disposition,
            terminalAt: date,
            segmentsProduced: priorRecord?.segmentsProduced ?? 0
        )
        let environment = self.environmentProvider.snapshot()
        self.terminalEnvironmentSnapshot = environment
        do {
            try await self.storageActor.writeSessionRecord(record, transactionClass: .captureSafety)
        } catch {
            watchCaptureLog.error("watch terminal session record write failed: \(String(describing: error), privacy: .public)")
            self.persistenceAdvisory = .sessionRecordWriteFailed
        }
        if !(await self.upsertSessionHistory(
            record: record,
            liveness: liveness,
            environment: environment,
            transactionClass: .captureSafety
        )) {
            self.persistenceAdvisory = .sessionRecordWriteFailed
        }
        return record
    }

    private func reconcileSessionRecord(generation: Int) async -> ReconcileReadinessSeed? {
        self.captureSafetyReadinessFailed = false
        let record: WatchCaptureSessionRecord?
        do {
            record = try await self.performSignposted(.sessionRecord) {
                try await self.storageActor.readSessionRecord(transactionClass: .captureSafety)
            }
        } catch {
            watchCaptureLog.error("watch session record unreadable: \(String(describing: error), privacy: .public)")
            self.captureSafetyReadinessFailed = true
            self.persistenceAdvisory = .sessionRecordUnreadable
            self.terminalReason = .processExitedWhileActive
            self.terminalDisposition = .inferredStoppedItself
            if !self.admittedStartPending, !self.ownerLeftBeforeMicrophone {
                self.status = .needsAttention(
                    WatchCaptureTerminalReason.processExitedWhileActive.observerError(disposition: .inferredStoppedItself)
                )
            }
            return ReconcileReadinessSeed(reconciledSessionID: nil)
        }
        guard let record else {
            return ReconcileReadinessSeed(reconciledSessionID: nil)
        }

        self.currentSessionID = record.sessionID
        self.sessionStartedAt = record.startedAt
        let emptyTerminal = WatchCaptureTerminalTuple(
            sessionID: record.sessionID,
            startedAt: record.startedAt,
            reason: nil,
            disposition: nil,
            terminalAt: nil
        )
        let resolution: WatchCaptureTerminalTupleResolution
        switch record.state {
        case .active:
            let repair = await self.storageActor.resolveAndPersistTerminalTuple(
                recordProposal: record,
                proposedTerminal: emptyTerminal,
                asOf: self.clock.now()
            )
            if case .resolvedAndPersisted = repair {
                resolution = repair
            } else {
                let inferred = WatchCaptureTerminalTuple(
                    sessionID: record.sessionID,
                    startedAt: record.startedAt,
                    reason: .processExitedWhileActive,
                    disposition: .inferredStoppedItself,
                    terminalAt: self.clock.now()
                )
                self.terminalClaimedSessionIDs.insert(record.sessionID)
                resolution = await self.storageActor.resolveAndPersistTerminalTuple(
                    recordProposal: record,
                    proposedTerminal: inferred,
                    asOf: self.clock.now()
                )
            }
        case .terminal:
            let proposed = WatchCaptureTerminalTuple(
                sessionID: record.sessionID,
                startedAt: record.startedAt,
                reason: record.terminalReason,
                disposition: record.terminalDisposition,
                terminalAt: record.terminalAt
            )
            resolution = await self.storageActor.resolveAndPersistTerminalTuple(
                recordProposal: record,
                proposedTerminal: proposed,
                asOf: self.clock.now()
            )
        }

        guard case let .resolvedAndPersisted(tuple) = resolution,
              let reason = tuple.reason,
              let disposition = tuple.disposition,
              self.isLifecycleGenerationCurrent(generation)
        else {
            self.captureSafetyReadinessFailed = true
            self.persistenceAdvisory = .sessionRecordWriteFailed
            self.terminalReason = .processExitedWhileActive
            self.terminalDisposition = .inferredStoppedItself
            if !self.admittedStartPending, !self.ownerLeftBeforeMicrophone {
                self.status = .needsAttention(
                    WatchCaptureTerminalReason.processExitedWhileActive.observerError(disposition: .inferredStoppedItself)
                )
            }
            return ReconcileReadinessSeed(reconciledSessionID: record.sessionID)
        }

        // Always surface the reconciled terminal fact: the owner sees the normal
        // start affordance plus why the last session ended, every time they open
        // the app, until they start a new session. No "already told them once" gate.
        self.terminalReason = reason
        self.terminalDisposition = disposition
        // An owner who just left before the microphone sees why, not the older session's end.
        if !self.admittedStartPending, !self.ownerLeftBeforeMicrophone {
            if disposition == .ownerStopped {
                self.status = .off
            } else {
                self.status = .needsAttention(reason.observerError(disposition: disposition))
            }
        }
        return ReconcileReadinessSeed(reconciledSessionID: record.sessionID)
    }

    func evaluateAudioLiveness(source: WatchCaptureSourceToken) -> Bool {
        guard self.activeSegment != nil, self.audioArmed else {
            self.zeroAudioCurrentTimeObservationCount = 0
            self.lastAudioCurrentTime = nil
            return true
        }
        guard self.audioRecorder.isRecording else {
            let liveness = WatchCaptureLivenessEvidence(
                audioCurrentTime: nil,
                zeroAudioCurrentTimeObservationCount: self.zeroAudioCurrentTimeObservationCount
            )
            self.zeroAudioCurrentTimeObservationCount = 0
            self.submitTerminalIntent(
                reason: .audioRecorderStopped,
                disposition: .detectedStoppedItself,
                livenessEvidence: liveness,
                source: source
            )
            return false
        }
        let currentTime = self.audioRecorder.currentTime
        defer { self.lastAudioCurrentTime = currentTime }
        guard let lastAudioCurrentTime else {
            if currentTime == 0 {
                self.zeroAudioCurrentTimeObservationCount += 1
            }
            return true
        }
        if currentTime > lastAudioCurrentTime {
            self.zeroAudioCurrentTimeObservationCount = 0
            return true
        }
        if currentTime == 0 {
            if lastAudioCurrentTime == 0 {
                self.zeroAudioCurrentTimeObservationCount += 1
            }
            guard self.zeroAudioCurrentTimeObservationCount >= Self.zeroAudioCurrentTimeObservationLimit else {
                return true
            }
        }
        let liveness = WatchCaptureLivenessEvidence(
            audioCurrentTime: currentTime,
            zeroAudioCurrentTimeObservationCount: self.zeroAudioCurrentTimeObservationCount
        )
        self.zeroAudioCurrentTimeObservationCount = 0
        self.submitTerminalIntent(
            reason: .audioClockStalled,
            disposition: .detectedStoppedItself,
            livenessEvidence: liveness,
            source: source
        )
        return false
    }

    func terminalize(
        reason: WatchCaptureTerminalReason,
        disposition: WatchCaptureTerminalDisposition,
        at date: Date,
        liveness: WatchCaptureLivenessEvidence? = nil,
        discardEmptyActiveSegment: Bool = false
    ) async {
        let sessionID = self.currentSessionID
        if let sessionID {
            guard !self.terminalClaimedSessionIDs.contains(sessionID) else { return }
            self.terminalClaimedSessionIDs.insert(sessionID)
            self.lifecycleState = .stopping(sessionID: sessionID)
        }

        self.locationFixDeliveryClosed = true
        self.ownerSourceToken = nil
        await self.waitForAdmittedLocationFixes()
        var segment = self.activeSegment
        self.activeSegment = nil
        let rolloverSegment = self.rolloverPriorSegment
        let rolloverAudioDuration = self.rolloverPriorAudioDuration
        self.rolloverPriorSegment = nil
        self.rolloverPriorAudioDuration = nil
        self.cancelHeartbeatTask()
        self.cancelAudioResumeRetry()
        self.interruptedAudioSource = nil
        self.audioResumeAttempt = 0
        self.segmentationTask?.cancel()
        self.segmentationTask = nil
        self.removeAudioSessionObservers()
        self.locationProvider.stop()
        self.currentAudioEnrollment = nil

        let audioDuration: TimeInterval?
        if self.audioArmed, segment?.audioURL != nil {
            do {
                audioDuration = try self.audioRecorder.stop()
            } catch {
                audioDuration = nil
                if var active = segment {
                    self.markPartial(&active, error: WatchCaptureFailureMapper.observerError(for: error))
                    segment = active
                }
            }
        } else {
            audioDuration = nil
        }

        if discardEmptyActiveSegment,
           let activeSegment = segment,
           await self.removeSegmentDirectoryIfMediaIsProvablyEmpty(activeSegment.directoryURL) {
            segment = nil
        }

        self.audioArmed = false
        self.locationArmed = false
        self.clearSunArcPresentationCoordinate()
        self.lastAudioCurrentTime = nil
        self.zeroAudioCurrentTimeObservationCount = 0
        if self.audioSessionIsActive {
            try? self.audioSession.setActive(false, options: [])
            self.audioSessionIsActive = false
        }
        self.terminalReason = reason
        self.terminalDisposition = disposition
        if reason == .microphonePermissionRevoked {
            self.setSettingsRouteIfVacant(.microphone)
        }

        // A start accepted behind this stop keeps saying starting.
        if !self.admittedStartPending {
            switch disposition {
            case .ownerStopped:
                self.status = self.ownerLeftBeforeMicrophone ? Self.ownerLeftBeforeMicrophoneStatus : .off
            case .detectedStoppedItself, .inferredStoppedItself:
                self.status = .needsAttention(reason.observerError(disposition: disposition))
            }
        }
        await self.publishStatus(.idle, envelopeAttachment: .attach)
        self.notifyPresentationChanged()

        await self.persistTerminalFact(
            reason: reason,
            disposition: disposition,
            at: date,
            liveness: liveness,
            sessionID: sessionID,
            startedAt: self.sessionStartedAt
        )
        self.notifyPresentationChanged()

        if let segment {
            await self.finalizeTerminalSegment(segment, audioDuration: audioDuration, end: date)
        }
        if let rolloverSegment {
            await self.finalizeTerminalSegment(
                rolloverSegment,
                audioDuration: rolloverAudioDuration,
                end: date
            )
        }
        self.notifyPresentationChanged()
        self.onDiagnosticsRefreshRequested?()
    }

    @discardableResult
    func refreshRelayCountsFromDiskCatalog() async -> WatchCaptureCatalog {
        let catalog = await self.storageActor.scanCatalog(transactionClass: .maintenance)
        self.applyRelayCounts(from: catalog)
        self.applyCatalogAdvisory(catalog.rootState)
        return catalog
    }

    private func applyRelayCounts(from catalog: WatchCaptureCatalog) {
        let sampled = self.relayCounts(from: catalog)
        switch catalog.rootState {
        case .complete, .emptyComplete:
            self.applyRelayCounts(sampled)
            self.relayCountSnapshotAuthority = .complete
        case .partial:
            self.applyRelayCountLowerBound(sampled)
        case .unavailable:
            break
        }
    }

    private func relayCounts(from catalog: WatchCaptureCatalog) -> RelayCounts {
        let entries = catalog.entries
        let deliveredEntries = entries.filter { $0.manifest.state == .delivered }
        self.oldestDeliveredAt = deliveredEntries.compactMap(\.manifest.deliveredAt).min()
        return RelayCounts(
            queued: entries.filter { $0.manifest.state == .queued }.count,
            transferring: entries.filter { $0.manifest.state == .transferring }.count,
            confirming: deliveredEntries.count,
            handedOff: entries.filter {
                $0.manifest.state == .acked || $0.manifest.state == .safeToDelete
            }.count,
            abandoned: entries.filter { $0.manifest.state == .abandoned }.count
        )
    }

    private func applyRelayCounts(_ counts: RelayCounts) {
        self.queuedCount = counts.queued
        self.transferringCount = counts.transferring
        self.confirmingCount = counts.confirming
        self.handedOffCount = counts.handedOff
        self.abandonedCount = counts.abandoned
    }

    private func applyRelayCountLowerBound(_ counts: RelayCounts) {
        guard self.relayCountSnapshotAuthority != .complete else { return }
        let current = RelayCounts(
            queued: self.queuedCount,
            transferring: self.transferringCount,
            confirming: self.confirmingCount,
            handedOff: self.handedOffCount,
            abandoned: self.abandonedCount
        )
        guard self.relayCountSnapshotAuthority == .none || counts.total > current.total else { return }
        self.applyRelayCounts(counts)
        self.relayCountSnapshotAuthority = .partial
    }

    func applyCatalogAdvisory(_ rootState: WatchCaptureCatalogRootState) {
        switch rootState {
        case .complete, .emptyComplete:
            if self.persistenceAdvisory == .manifestCatalogPartial
                || self.persistenceAdvisory == .manifestCatalogUnavailable {
                self.persistenceAdvisory = nil
            }
        case .partial:
            self.persistenceAdvisory = .manifestCatalogPartial
        case .unavailable:
            self.persistenceAdvisory = .manifestCatalogUnavailable
        }
    }

    func catalogResult(_ rootState: WatchCaptureCatalogRootState) -> RelayResult {
        switch rootState {
        case .complete, .emptyComplete:
            .completed
        case .partial:
            .partial
        case .unavailable:
            .failed
        }
    }
}
