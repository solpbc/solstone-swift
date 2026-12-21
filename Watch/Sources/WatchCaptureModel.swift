// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os
import WatchKit
import WidgetKit

private let watchCaptureModelLog = Logger(subsystem: "app.solstone.swift", category: "watch-capture")

struct WatchDiagnosticsPublicationCache {
    var envelopeData: Data?
    private(set) var generation: UInt64 = 0
    private(set) var acceptedGeneration: UInt64?

    init(envelopeData: Data?) {
        self.envelopeData = envelopeData
    }

    var owedUntilAccepted: Bool {
        self.acceptedGeneration != self.generation
    }

    var publication: (envelopeData: Data?, generation: UInt64) {
        (self.envelopeData, self.generation)
    }

    mutating func replaceEnvelope(_ envelopeData: Data?) {
        self.generation &+= 1
        self.envelopeData = envelopeData
    }

    mutating func markAccepted(envelopeData: Data?, generation: UInt64) {
        guard envelopeData != nil,
              generation == self.generation,
              envelopeData == self.envelopeData
        else { return }
        self.acceptedGeneration = generation
    }
}

@MainActor
@Observable
final class WatchCaptureModel {
    var presentation = WatchCaptureOwnerPresentation(status: .off, queuedCount: 0) {
        didSet {
            guard oldValue != self.presentation else { return }
            self.enqueueComplicationSnapshotPublication()
        }
    }
    private(set) var sunArcPresentationCoordinate: SunArcCoordinate? = nil
    private(set) var glowHolding = false

    @ObservationIgnored private var glowHoldGeneration: UInt64 = 0
    @ObservationIgnored private var heldCaptureWasActive = false
    @ObservationIgnored private var pendingResumeAfterGlow = false
    @ObservationIgnored private var resumeWithoutStartHaptic = false
    @ObservationIgnored private let playMicrophoneLiveHaptic: @MainActor () -> Void
    @ObservationIgnored private var engine: WatchCaptureEngine?
    @ObservationIgnored private var storageActor: WatchCaptureStorageActor?
    @ObservationIgnored private let diagnosticsCollector: WatchRelayDiagnosticsCollector?
    @ObservationIgnored private let signposter: any WatchSignposting
    @ObservationIgnored private let complicationRootURL: @MainActor () throws -> URL
    @ObservationIgnored private let reloadComplicationTimelines: @MainActor () -> Void
    @ObservationIgnored private let reloadCaptureControls: @MainActor () -> Void
    @ObservationIgnored private var captureControlReloadCount: UInt64 = 0
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private var complicationPublishTail: Task<Void, Never> = Task {}
    @ObservationIgnored private var diagnosticsPublicationCache = WatchDiagnosticsPublicationCache(envelopeData: nil)
    @ObservationIgnored private var diagnosticsPublicationGeneration: UInt64?
    @ObservationIgnored private var refreshCoordinatorTask: Task<Void, Never>?
    @ObservationIgnored private var relayStateRefreshRequested = false
    @ObservationIgnored private var relayStateRefreshPassActive = false
    @ObservationIgnored private var relayStateRefreshFollowUpRequested = false
    @ObservationIgnored private var diagnosticsRefreshRequested = false
    @ObservationIgnored private var diagnosticsRefreshPassActive = false
    @ObservationIgnored private var diagnosticsRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var completedDiagnosticsRefreshGeneration: UInt64 = 0
    /// An owner action, an activation or an explicit request collects at once; the refreshes
    /// that follow relay and capture changes collect at most once a minute.
    @ObservationIgnored private var diagnosticsRefreshForced = false
    @ObservationIgnored private var lastDiagnosticsCollectionAt: Date?
    @ObservationIgnored private var deferredDiagnosticsRefreshTask: Task<Void, Never>?
    private static let diagnosticsCollectionInterval: TimeInterval = 60
    @ObservationIgnored private var recoveryReloadOwed = true
    @ObservationIgnored private var complicationRewriteOwed = false
    @ObservationIgnored private var lastPublishedComplicationSnapshot: WatchComplicationSnapshot?

    var diagnosticsEnvelopeOwedUntilAccepted: Bool {
        self.diagnosticsPublicationCache.owedUntilAccepted
    }

    init(
        paths: WatchCaptureStoragePaths,
        storageActor: WatchCaptureStorageActor,
        relaySender: WatchRelaySender,
        session: any WatchConnectivitySession,
        diagnosticsCollector: WatchRelayDiagnosticsCollector,
        environmentProvider: any WatchRelayDiagnosticsEnvironmentProviding,
        audioRecorder: any WatchAudioRecording = LiveWatchAudioRecorder(),
        audioSession: any WatchAudioSessionControlling = LiveWatchAudioSessionController(),
        locationProvider: any WatchLocationProviding = LiveWatchLocationProvider(),
        notificationCenter: NotificationCenter = .default,
        clock: any ObserverClock = SystemObserverClock(),
        signposter: any WatchSignposting = WatchSignpost.live,
        complicationRootURL: @escaping @MainActor () throws -> URL = { try AppGroupContainer.rootURL() },
        reloadComplicationTimelines: @escaping @MainActor () -> Void = {
            WidgetCenter.shared.reloadTimelines(ofKind: WatchComplicationSnapshot.widgetKind)
            // Republish the Smart Stack relevance window alongside the reload. The card's
            // relevance is a rolling date range derived from live state, so a reload that did
            // not invalidate relevance would leave the system ranking us on a window that has
            // already moved. Both call sites must do both; a grep test holds that.
            WidgetCenter.shared.invalidateRelevance(ofKind: WatchComplicationSnapshot.widgetKind)
        },
        reloadCaptureControls: @escaping @MainActor () -> Void = {
            ControlCenter.shared.reloadControls(ofKind: watchCaptureControlKind)
        },
        playMicrophoneLiveHaptic: @escaping @MainActor () -> Void = {
            WKInterfaceDevice.current().play(.start)
        }
    ) {
        self.storageActor = storageActor
        self.diagnosticsCollector = diagnosticsCollector
        self.clock = clock
        self.diagnosticsPublicationCache = WatchDiagnosticsPublicationCache(envelopeData: nil)
        self.signposter = signposter
        self.complicationRootURL = complicationRootURL
        self.reloadComplicationTimelines = reloadComplicationTimelines
        self.reloadCaptureControls = reloadCaptureControls
        self.playMicrophoneLiveHaptic = playMicrophoneLiveHaptic
        let engine = WatchCaptureEngine(
            audioRecorder: audioRecorder,
            audioSession: audioSession,
            locationProvider: locationProvider,
            paths: paths,
            storageActor: storageActor,
            clock: clock,
            environmentProvider: environmentProvider,
            notificationCenter: notificationCenter,
            signposter: signposter
        )
        engine.onPresentationChanged = { [weak self, weak engine] presentation in
            guard let self else { return }
            self.updateSunArcPresentationCoordinate(engine?.sunArcPresentationCoordinate)
            if self.resumeWithoutStartHaptic,
               presentation.status != .enrolling,
               presentation.status != .active {
                self.resumeWithoutStartHaptic = false
            }
            guard self.presentation != presentation else { return }
            self.presentation = presentation
        }
        engine.onRelayDrainRequested = { [weak relaySender] trigger in
            Task { @MainActor in
                await relaySender?.requestDrain(trigger: trigger)
            }
        }
        engine.onHearBackWindowStartRequested = { [weak relaySender] in
            relaySender?.hearBackWindowStart
        }
        engine.onPublishStatus = { [weak self, session, signposter] context in
            let diagnosticsGeneration = self?.diagnosticsPublicationGeneration
            self?.diagnosticsPublicationGeneration = nil
            let publication = signposter.begin(.statusPublication)
            var result: RelayResult = .completed
            defer {
                signposter.end(publication, fields: WatchSignpostFields(result: result))
            }
            let primary = signposter.begin(.applicationContextPrimary)
            do {
                try session.updateApplicationContext(context.applicationContext())
                signposter.end(primary, fields: WatchSignpostFields(result: .completed))
                if let diagnosticsGeneration {
                    self?.diagnosticsPublicationCache.markAccepted(
                        envelopeData: context.diagnosticsEnvelope,
                        generation: diagnosticsGeneration
                    )
                }
            } catch {
                signposter.end(primary, fields: WatchSignpostFields(result: .failed))
                result = .failed
                watchCaptureModelLog.error("watch status publish failed: \(String(describing: error), privacy: .public)")
            }
        }
        engine.onDiagnosticsEnvelopeRequested = { [weak self] _ in
            guard let self else { return nil }
            let publication = self.diagnosticsPublicationCache.publication
            self.diagnosticsPublicationGeneration = publication.generation
            return publication.envelopeData
        }
        engine.onDiagnosticsRefreshRequested = { [weak self] in
            self?.enqueueDiagnosticsRefresh()
        }
        // One tap on the wrist when the microphone is on, so the owner knows it is safe to leave.
        engine.onOwnerStartBecameLive = { [weak self] in
            guard let self else { return }
            if self.resumeWithoutStartHaptic {
                self.resumeWithoutStartHaptic = false
                return
            }
            self.playMicrophoneLiveHaptic()
        }
        relaySender.onStateChanged = { [weak self] in
            self?.enqueueRelayStateRefresh()
        }
        self.engine = engine
        engine.reconcileOnLaunch()
        self.presentation = engine.ownerPresentation
        self.updateSunArcPresentationCoordinate(engine.sunArcPresentationCoordinate)
        self.enqueueComplicationSnapshotPublication()
    }

#if DEBUG && targetEnvironment(simulator)
    /// Supplies synthetic state to the real view without opening a microphone or a transport.
    init(screenshotPresentation: WatchCaptureOwnerPresentation) {
        self.diagnosticsCollector = nil
        self.clock = SystemObserverClock()
        self.signposter = WatchSignpost.live
        self.complicationRootURL = { try AppGroupContainer.rootURL() }
        self.reloadComplicationTimelines = {}
        self.reloadCaptureControls = {}
        self.playMicrophoneLiveHaptic = {}
        self.presentation = screenshotPresentation
    }
#endif

    init(initializationError error: any Error) {
        let clock = SystemObserverClock()
        self.storageActor = nil
        self.diagnosticsCollector = nil
        self.clock = clock
        self.diagnosticsPublicationCache = WatchDiagnosticsPublicationCache(envelopeData: nil)
        self.signposter = WatchSignpost.live
        self.complicationRootURL = { try AppGroupContainer.rootURL() }
        self.reloadComplicationTimelines = {
            WidgetCenter.shared.reloadTimelines(ofKind: WatchComplicationSnapshot.widgetKind)
            // Republish the Smart Stack relevance window alongside the reload. The card's
            // relevance is a rolling date range derived from live state, so a reload that did
            // not invalidate relevance would leave the system ranking us on a window that has
            // already moved. Both call sites must do both; a grep test holds that.
            WidgetCenter.shared.invalidateRelevance(ofKind: WatchComplicationSnapshot.widgetKind)
        }
        self.reloadCaptureControls = {
            ControlCenter.shared.reloadControls(ofKind: watchCaptureControlKind)
        }
        self.playMicrophoneLiveHaptic = {}
        self.presentation = WatchCaptureOwnerPresentation(
            status: .needsAttention(WatchCaptureFailureMapper.observerError(for: error)),
            queuedCount: 0
        )
        self.enqueueComplicationSnapshotPublication()
    }

    var isRunning: Bool {
        switch self.presentation.status {
        case .enrolling, .active:
            true
        case .needsAttention:
            self.presentation.isSessionRunning
        case .off:
            false
        }
    }

    /// What the one control offers. A start that has not reached the microphone says so, and a
    /// tap on it cancels the start, the same as stop.
    var controlState: WatchHomeControlState {
        watchHomeControlState(
            status: self.presentation.status,
            isSessionRunning: self.presentation.isSessionRunning
        )
    }

    func start() {
        guard !self.glowHolding else {
            self.resumeWithoutStartHaptic = false
            return
        }
        self.engine?.start()
        if let engine = self.engine {
            self.presentation = engine.ownerPresentation
            self.updateSunArcPresentationCoordinate(engine.sunArcPresentationCoordinate)
        } else {
            self.resumeWithoutStartHaptic = false
        }
    }

    func stop() {
        self.engine?.stop()
        if let engine = self.engine {
            self.presentation = engine.ownerPresentation
            self.updateSunArcPresentationCoordinate(engine.sunArcPresentationCoordinate)
        }
    }

    /// Exclusively holds the Watch microphone for Watch Glow, cleanly settling any active,
    /// enrolling, reconciling, or interrupted ordinary watch capture session before returning.
    func holdForGlow() async -> Bool {
        self.glowHoldGeneration &+= 1
        self.glowHolding = true
        self.pendingResumeAfterGlow = false
        self.resumeWithoutStartHaptic = false
        self.engine?.setGlowHolding(true)
        let wasActive = self.isRunning
            || (self.engine?.isOwnerStartPending ?? false)
            || (self.engine?.isInterruptedSessionHeld ?? false)
        self.heldCaptureWasActive = self.heldCaptureWasActive || wasActive
        if wasActive {
            self.engine?.stop()
        }
        await self.engine?.awaitLifecycleSettled()
        if let engine = self.engine {
            self.presentation = engine.ownerPresentation
            self.updateSunArcPresentationCoordinate(engine.sunArcPresentationCoordinate)
        }
        guard self.glowHolding else {
            return false
        }
        return self.heldCaptureWasActive
    }

    /// Releases Watch Glow's microphone hold, resuming ordinary capture immediately when in the
    /// foreground or deferring resumption until the next visible wrist raise if closed in background.
    func releaseGlow(shouldResume: Bool, isForeground: Bool) {
        self.glowHoldGeneration &+= 1
        let effectiveResume = shouldResume || self.heldCaptureWasActive
        self.heldCaptureWasActive = false
        self.glowHolding = false
        self.engine?.setGlowHolding(false)
        guard effectiveResume else {
            self.pendingResumeAfterGlow = false
            self.resumeWithoutStartHaptic = false
            return
        }
        if isForeground {
            self.pendingResumeAfterGlow = false
            self.resumeWithoutStartHaptic = true
            self.start()
        } else {
            self.pendingResumeAfterGlow = true
            self.resumeWithoutStartHaptic = false
        }
    }

    /// Publishes a new sun-arc presentation coordinate only when it crosses the coarse threshold,
    /// avoiding `@Observable` view invalidations on nil-to-nil writes and small GPS updates.
    func updateSunArcPresentationCoordinate(_ next: SunArcCoordinate?) {
        guard SunArcCoordinate.shouldUpdatePresentation(
            from: self.sunArcPresentationCoordinate,
            to: next
        ) else { return }
        self.sunArcPresentationCoordinate = next
    }

    func republishStatusOnActivation() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.glowHolding {
                self.engine?.resumeInterruptedAudioIfNeeded()
            }
            self.enqueueDiagnosticsRefresh(force: true)
            await self.engine?.republishCurrentStatus(envelopeAttachment: .attach)
        }
    }

    func handleOwnerVisibleRaise() {
        if self.pendingResumeAfterGlow, !self.glowHolding {
            self.pendingResumeAfterGlow = false
            self.resumeWithoutStartHaptic = true
            self.start()
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.enqueueDiagnosticsRefresh(force: true)
            await self.engine?.republishCurrentStatus(envelopeAttachment: .attach)
        }
    }

    /// The watch app left the foreground. A start that has not reached the microphone is
    /// cancelled and says why; the app gets a moment to record that before it is suspended.
    func handleOwnerLeft() {
        guard let engine = self.engine, engine.cancelOwnerStartBecauseOwnerLeft() else { return }
        let finished = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "finish cancelling a start") { expired in
            if expired {
                finished.signal()
            } else {
                _ = finished.wait(timeout: .now() + 5)
            }
        }
        Task { @MainActor in
            await engine.settled()
            finished.signal()
        }
    }

    func requestDiagnosticsRefresh() async {
        let generation = self.admitDiagnosticsRefresh(force: true)
        while self.completedDiagnosticsRefreshGeneration < generation {
            guard let refreshCoordinatorTask = self.refreshCoordinatorTask else {
                self.ensureRefreshCoordinatorRunning()
                continue
            }
            await refreshCoordinatorTask.value
        }
    }

    func settled() async {
        while true {
            await self.engine?.settled()
            if let refreshCoordinatorTask = self.refreshCoordinatorTask {
                await refreshCoordinatorTask.value
                continue
            }
            await self.complicationPublishTail.value
            guard self.refreshCoordinatorTask == nil else { continue }
            return
        }
    }

    private func admitDiagnosticsRefresh(force: Bool = false) -> UInt64 {
        if force { self.diagnosticsRefreshForced = true }
        let request = self.signposter.begin(.diagnosticsRefreshRequest)
        let result: RelayResult
        if self.diagnosticsRefreshRequested {
            result = .mergedFollowUp
        } else if self.diagnosticsRefreshPassActive {
            result = .scheduledFollowUp
        } else {
            result = .becameOwner
        }
        self.diagnosticsRefreshGeneration &+= 1
        self.diagnosticsRefreshRequested = true
        self.signposter.end(
            request,
            fields: WatchSignpostFields(result: result)
        )
        self.ensureRefreshCoordinatorRunning()
        return self.diagnosticsRefreshGeneration
    }

    private func enqueueComplicationSnapshotPublication() {
        let presentation = self.presentation
        let previous = self.complicationPublishTail
        self.complicationPublishTail = Task { @MainActor [weak self] in
            await previous.value
            guard let self else { return }
            await self.publishComplicationSnapshot(presentation)
        }
    }

    private func enqueueRelayStateRefresh() {
        let request = self.signposter.begin(.relayStateRefreshRequest)
        let result: RelayResult
        if self.relayStateRefreshPassActive {
            if self.relayStateRefreshFollowUpRequested {
                result = .mergedFollowUp
            } else {
                self.relayStateRefreshFollowUpRequested = true
                result = .scheduledFollowUp
            }
        } else if self.relayStateRefreshRequested {
            result = .mergedFollowUp
        } else {
            self.relayStateRefreshRequested = true
            result = .becameOwner
        }
        self.signposter.end(request, fields: WatchSignpostFields(result: result))
        self.ensureRefreshCoordinatorRunning()
    }

    private func enqueueDiagnosticsRefresh(force: Bool = false) {
        _ = self.admitDiagnosticsRefresh(force: force)
    }

    /// How long until an unforced refresh may collect again; nil when it may now.
    private func diagnosticsCollectionWait(now: Date) -> TimeInterval? {
        guard let last = self.lastDiagnosticsCollectionAt else { return nil }
        let wait = Self.diagnosticsCollectionInterval - now.timeIntervalSince(last)
        return wait > 0 ? wait : nil
    }

    private func deferDiagnosticsRefresh(after wait: TimeInterval) {
        guard self.deferredDiagnosticsRefreshTask == nil else { return }
        let clock = self.clock
        self.deferredDiagnosticsRefreshTask = Task { @MainActor [weak self] in
            try? await clock.sleep(for: .milliseconds(Int64((wait * 1_000).rounded(.up))))
            guard !Task.isCancelled, let self else { return }
            self.deferredDiagnosticsRefreshTask = nil
            self.enqueueDiagnosticsRefresh()
        }
    }

    private func ensureRefreshCoordinatorRunning() {
        guard self.refreshCoordinatorTask == nil else { return }
        self.refreshCoordinatorTask = Task { @MainActor [weak self] in
            await self?.runRefreshCoordinator()
        }
    }

    private func runRefreshCoordinator() async {
        while true {
            if self.relayStateRefreshRequested {
                self.relayStateRefreshRequested = false
                self.relayStateRefreshPassActive = true
                await self.runRelayStateRefreshPass()
                self.relayStateRefreshPassActive = false
                _ = self.admitDiagnosticsRefresh()
                if self.relayStateRefreshFollowUpRequested {
                    self.relayStateRefreshFollowUpRequested = false
                    self.relayStateRefreshRequested = true
                }
                continue
            }

            if self.diagnosticsRefreshRequested {
                let generation = self.diagnosticsRefreshGeneration
                self.diagnosticsRefreshRequested = false
                let forced = self.diagnosticsRefreshForced
                self.diagnosticsRefreshForced = false
                if !forced, let wait = self.diagnosticsCollectionWait(now: self.clock.now()) {
                    // The status still goes now, with the newest counts; the phone keeps the
                    // envelope it has until the deferred collection replaces it.
                    await self.engine?.republishCurrentStatus(envelopeAttachment: .omit)
                    self.deferDiagnosticsRefresh(after: wait)
                    self.completedDiagnosticsRefreshGeneration = generation
                    continue
                }
                self.deferredDiagnosticsRefreshTask?.cancel()
                self.deferredDiagnosticsRefreshTask = nil
                self.lastDiagnosticsCollectionAt = self.clock.now()
                self.diagnosticsRefreshPassActive = true
                await self.runDiagnosticsRefreshPass()
                self.diagnosticsRefreshPassActive = false
                self.completedDiagnosticsRefreshGeneration = generation
                continue
            }

            self.refreshCoordinatorTask = nil
            return
        }
    }

    private func runRelayStateRefreshPass() async {
        guard let engine = self.engine else { return }
        await engine.refreshRelayCountsFromDisk()
        self.presentation = engine.ownerPresentation
    }

    private func runDiagnosticsRefreshPass() async {
        guard let diagnosticsCollector else { return }
        let collection = self.signposter.begin(.diagnosticsCollection)
        let asOf = self.clock.now()
        let envelope = await diagnosticsCollector.makeEnvelopeData(asOf: asOf)
            ?? WatchRelayDiagnosticsEnvelope.unavailableData(
                generatedAt: asOf,
                reason: WatchRelayDiagnosticsEnvelopeReason.encodeFailed
            )
        self.signposter.end(
            collection,
            fields: WatchSignpostFields(result: envelope == nil ? .failed : .completed)
        )
        self.diagnosticsPublicationCache.replaceEnvelope(envelope)
        await self.engine?.republishCurrentStatus(envelopeAttachment: .attach)
    }

    private func publishComplicationSnapshot(_ presentation: WatchCaptureOwnerPresentation) async {
        let snapshotInterval = self.signposter.begin(.complicationSnapshot)
        var result: RelayResult = .failed
        defer {
            self.signposter.end(snapshotInterval, fields: WatchSignpostFields(result: result))
        }
        do {
            // Reachability only changes link fields, which the complication snapshot does not persist.
            let snapshot = WatchComplicationSnapshot(presentation: presentation, isReachable: true)
            let encoder = JSONEncoder()
            // JSONEncoder does not guarantee object-key order; match sibling Watch encoders.
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            let url = try self.complicationRootURL()
                .appendingPathComponent(WatchComplicationSnapshot.fileName, isDirectory: false)
            let storageActor = self.storageActor ?? WatchCaptureStorageActor(
                paths: WatchCaptureStoragePaths(rootURL: url.deletingLastPathComponent()),
                fileWriter: FoundationWatchFileWriter()
            )
            self.storageActor = storageActor
            let outcome = try await storageActor.writeComplicationSnapshot(
                data,
                to: url,
                forceWrite: self.complicationRewriteOwed
            )
            let shouldReloadTimelines = self.recoveryReloadOwed
                || self.complicationRewriteOwed
                || snapshot.requiresTimelineReload(comparedTo: self.lastPublishedComplicationSnapshot)
            self.lastPublishedComplicationSnapshot = snapshot
            switch outcome {
            case .written:
                if shouldReloadTimelines {
                    self.reloadComplicationTimelines()
                    self.reloadCaptureControlsNow()
                    self.recoveryReloadOwed = false
                    result = .completed
                } else {
                    result = .cached
                }
                self.complicationRewriteOwed = false
            case .unchanged where self.recoveryReloadOwed || self.complicationRewriteOwed:
                self.reloadComplicationTimelines()
                self.reloadCaptureControlsNow()
                self.recoveryReloadOwed = false
                self.complicationRewriteOwed = false
                result = .recoveryReloaded
            case .unchanged:
                result = .cached
            }
        } catch {
            self.complicationRewriteOwed = true
            watchCaptureModelLog.error("watch complication snapshot publish failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func reloadCaptureControlsNow() {
        self.captureControlReloadCount &+= 1
        self.reloadCaptureControls()
    }

    private func flushControlStateForControlIntent() async {
        let reloadsBefore = self.captureControlReloadCount
        await self.complicationPublishTail.value
        if self.complicationRewriteOwed {
            self.enqueueComplicationSnapshotPublication()
            await self.complicationPublishTail.value
        }
        if self.captureControlReloadCount == reloadsBefore {
            self.reloadCaptureControlsNow()
        }
    }
}

extension WatchCaptureModel: WatchCaptureControlling {
    var isCaptureActiveForControl: Bool {
        self.controlState.tapStops
    }

    func startCaptureForControl() async -> Bool {
        guard !self.glowHolding else { return false }
        guard let engine = self.engine else {
            await self.flushControlStateForControlIntent()
            return false
        }
        if engine.isInterruptedSessionHeld {
            engine.resumeInterruptedAudioIfNeeded()
            await engine.awaitLifecycleSettled()
            self.presentation = engine.ownerPresentation
            self.updateSunArcPresentationCoordinate(engine.sunArcPresentationCoordinate)
            if self.presentation.status == .off {
                self.start()
                await engine.awaitLifecycleSettled()
            }
        } else {
            self.start()
            await engine.awaitLifecycleSettled()
        }
        self.presentation = engine.ownerPresentation
        self.updateSunArcPresentationCoordinate(engine.sunArcPresentationCoordinate)
        await self.flushControlStateForControlIntent()
        return self.presentation.status == .active
    }

    func stopCaptureForControl() async -> Bool {
        guard !self.glowHolding else { return false }
        guard let engine = self.engine else {
            await self.flushControlStateForControlIntent()
            return !self.isRunning
        }
        self.stop()
        await engine.awaitLifecycleSettled()
        self.presentation = engine.ownerPresentation
        self.updateSunArcPresentationCoordinate(engine.sunArcPresentationCoordinate)
        await self.flushControlStateForControlIntent()
        return !self.isRunning
    }

    func toggleCaptureForControl() async -> Bool {
        guard !self.glowHolding else { return false }
        if self.controlState.tapStops {
            return await self.stopCaptureForControl()
        }
        return await self.startCaptureForControl()
    }
}
