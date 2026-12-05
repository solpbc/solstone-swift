// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

nonisolated private let photosEngineLog = Logger(subsystem: "app.solstone.swift", category: "photos-library")

/// How a background grant waits on the send queue. Short values are for tests.
nonisolated struct PhotosGrantTiming: Sendable {
    /// Between rounds of the wait.
    var settle: Duration = .seconds(2)
    /// A retry due within this keeps the grant waiting.
    var retryHorizon: TimeInterval = 30
    /// How long a transfer may run, with nothing settling, and still count as progress.
    var inFlightGrace: TimeInterval = 90
    /// Between asks while the journal's answer about the ingest route is not in yet.
    var capabilityPoll: Duration = .milliseconds(250)
    var capabilityWait: Duration = .seconds(10)
}

/// Client-side coordinator for the Photos Library source (phase 1, iPhone).
///
/// Responsibilities:
/// 1. Metadata-only full & incremental PhotoKit scan into the journal's holding area.
/// 2. Client-initiated polling of the journal's wanted list (`/app/devices/photos-library/wanted`).
/// 3. On-demand 512 px JPEG export and delivery (`/app/devices/photos-library/copy`), reporting
///    `"gone"` for removed assets and `"icloud_waiting"` when iCloud download is pending.
/// 4. Strict adherence to full-access requirement, capability gate (`photos_library`),
///    Privacy Principle 8 (never send before journal confirmation), and Privacy Principle 9
///    (`restartFirstSetup()` on new pairing).
@MainActor
@Observable
final class PhotosLibraryEngine {
    nonisolated enum CapabilityState: Equatable, Sendable {
        case unknown
        case listed
        case notListed
    }

    @ObservationIgnored private let media: any PhotosLibraryMediaAccess
    @ObservationIgnored private let store: PhotosLibraryStore
    @ObservationIgnored private let transport: any PhotosLibraryTransport
    @ObservationIgnored private let intake: SourceIntakeStore?
    @ObservationIgnored private let deviceNameProvider: @MainActor () -> String
    @ObservationIgnored private let deviceKind: String
    @ObservationIgnored private let allowICloudDownload: Bool
    @ObservationIgnored private let outbox: (any PhotosOutbox)?
    @ObservationIgnored private let grantTiming: PhotosGrantTiming

    private(set) var document: PhotosLibraryDocument
    private(set) var access: ScreenshotsAccess
    private(set) var capability: CapabilityState = .unknown
    private(set) var isScanning = false
    private(set) var isSyncingCopies = false
    private(set) var scanChecked = 0
    private(set) var scanTotal = 0
    private(set) var journalSummary: PhotosJournalDashboardSummary?
    // A state GET and a copy POST may overlap across actor suspension points.
    @ObservationIgnored private var journalStateRevision = 0
    private(set) var lastPromptResult: ScreenshotsAccess?
    private(set) var lastError: String?
    @ObservationIgnored private var isUITestFixture = false
    @ObservationIgnored private var isForegroundRunning = false
    @ObservationIgnored private var hasPendingForeground = false
    @ObservationIgnored private var isHandlingLibraryChange = false
    @ObservationIgnored private var hasPendingLibraryChange = false

    // Only one wake-up is queued. The journal remains the durable queue across launches.
    @ObservationIgnored private var nextCheck: Task<Void, Never>?
    @ObservationIgnored private var foregroundActive = true
    @ObservationIgnored private var workGeneration = 0
    @ObservationIgnored private var sendingPauseChoice = false
    @ObservationIgnored private var moreCopiesReady = false
    @ObservationIgnored private var unavailableInPass: Set<String> = []
    @ObservationIgnored private var retrySeconds = 5
    @ObservationIgnored private var lastDeliveryStep = "idle"
    @ObservationIgnored private var lastPoll: Date?
    /// What the paired journal said about `photos_library_ingest`, as the send queue's gate last published.
    private(set) var ingestCapability: SourceCapabilityGate.Capability = .unknown
    @ObservationIgnored private var attentionStreak = 0
    @ObservationIgnored private var breakerTripped = false
    @ObservationIgnored private var breakerLogged = false
    // A background grant's own state. Passes whose generation is `grantGeneration` are the grant's.
    @ObservationIgnored private var grantRunning = false
    @ObservationIgnored private var grantGeneration: Int?
    @ObservationIgnored private var grantSawOutbox = false
    /// Set only by a grant pass that left the journal with more to lease.
    @ObservationIgnored private var leaseMore = false
    /// Grant passes this launch has started. Read by tests.
    @ObservationIgnored private(set) var grantPasses = 0
    /// Photos items the send queue holds that are queued or in flight.
    @ObservationIgnored var outboxQueuedCount: () -> Int = { 0 }

    var syncDiagnostics: String? {
        guard self.document.enabled else { return nil }
        let checked = self.journalSummary?.progress.arrived.formatted(.number.grouping(.never)) ?? "unknown"
        let lastUpload = self.store.document.lastUploadAt?.ISO8601Format() ?? "none"
        let poll = self.lastPoll?.ISO8601Format() ?? "none"
        return "photos: paused=\(self.document.paused) active=\(self.isSyncingCopies) step=\(self.lastDeliveryStep) checked=\(checked) lastPoll=\(poll) lastUpload=\(lastUpload)"
    }

    @ObservationIgnored var isPaired: () -> Bool = { false }

    init(
        media: any PhotosLibraryMediaAccess,
        store: PhotosLibraryStore,
        transport: any PhotosLibraryTransport,
        intake: SourceIntakeStore? = nil,
        deviceNameProvider: @escaping @MainActor () -> String = { "iPhone" },
        deviceKind: String = "iphone",
        allowICloudDownload: Bool = true,
        outbox: (any PhotosOutbox)? = nil,
        grantTiming: PhotosGrantTiming = PhotosGrantTiming()
    ) {
        self.media = media
        self.store = store
        self.transport = transport
        self.intake = intake
        self.deviceNameProvider = deviceNameProvider
        self.deviceKind = deviceKind
        self.allowICloudDownload = allowICloudDownload
        self.outbox = outbox
        self.grantTiming = grantTiming
        self.document = store.document
        self.journalSummary = store.document.lastDashboard
        self.access = media.photosAccess()
        self.scanChecked = store.document.itemsChecked
        self.scanTotal = store.document.itemsTotal
    }

    private func syncStore() {
        self.store.document.lastDashboard = self.journalSummary
        self.store.save()
        self.document = self.store.document
    }

    func viewState(locale: Locale = .current) -> PhotosLibraryViewState {
        PhotosLibraryViewState.resolve(
            paired: self.isPaired(),
            access: self.access,
            capability: self.capability,
            document: self.document,
            isScanning: self.isScanning,
            scanChecked: self.scanChecked,
            scanTotal: self.scanTotal,
            journal: self.journalSummary,
            lastPromptResult: self.lastPromptResult,
            locale: locale
        )
    }

    var waitingCount: Int {
        guard self.document.enabled, !self.document.paused else { return 0 }
        return self.journalSummary?.progress.waitingOnPhone ?? 0
    }

    /// Photo copies in the send queue that are queued or in flight.
    var outboxWaitingCount: Int { self.outboxQueuedCount() }

    /// Queued photo copies that cannot leave yet, so finish-syncing does not wait on them.
    var outboxUnsendableCount: Int {
        self.ingestCapability == .notListed ? self.outboxWaitingCount : 0
    }

    func refreshCapability() async -> CapabilityState {
        guard self.isPaired() else {
            self.capability = .unknown
            return .unknown
        }
        guard let listed = await self.transport.checkCapability() else {
            return self.capability
        }
        self.capability = listed ? .listed : .notListed
        return self.capability
    }

    private func handleTransportError(_ error: any Error, logMessage: String) {
        if let transportError = error as? PhotosLibraryTransportError,
           transportError == .httpStatus(404)
        {
            self.capability = .notListed
            self.journalSummary = nil
            self.lastError = nil
            return
        }
        self.lastError = String(describing: error)
        photosEngineLog.error("\(logMessage, privacy: .public)")
    }

    /// A scan the journal answered and refused (422) carries a reason the page must show,
    /// so read the journal's state back instead of keeping the last one.
    private func handleScanError(_ error: any Error, logMessage: String) async {
        self.handleTransportError(error, logMessage: logMessage)
        if let transportError = error as? PhotosLibraryTransportError,
           transportError == .httpStatus(422)
        {
            await self.refreshJournalState()
        }
    }

    @discardableResult
    func refreshJournalState() async -> Bool {
        guard self.isPaired() else {
            self.journalSummary = nil
            return false
        }
        self.journalStateRevision += 1
        let revision = self.journalStateRevision
        let generation = self.workGeneration
        let result = await self.transport.fetchDashboardStateResult()
        guard self.workGeneration == generation, self.isPaired(), self.journalStateRevision == revision else { return false }
        self.journalStateRevision += 1
        switch result {
        case .failed:
            return false
        case .notFound:
            self.journalSummary = nil
            let cap = await self.refreshCapability()
            if cap != .listed {
                self.capability = .notListed
            }
            return false
        case .ok(let summary):
            self.journalSummary = summary
            if summary.state == "off" && self.store.document.enabled {
                self.media.setPhotosLibraryObserving(false)
                self.store.document.enabled = false
                self.store.document.pendingJournalPause = nil
                self.store.document.paused = false
                self.store.document.scanComplete = false
                self.store.document.changeToken = nil
            } else if self.store.document.enabled && self.store.document.pendingJournalPause == nil {
                let journalPaused = (summary.state == "paused")
                if self.store.document.paused != journalPaused {
                    self.store.document.paused = journalPaused
                }
            }
            self.syncStore()
            return true
        }
    }

    var wantsBackgroundRefresh: Bool {
        self.document.enabled && self.isPaired() && self.media.photosAccess() == .full
    }

    func setForegroundActive(_ active: Bool) {
        guard self.foregroundActive != active else { return }
        self.foregroundActive = active
        if active {
            self.resetBreaker(reason: "foreground")
        }
        self.invalidateWork()
    }

    /// What the send queue's gate published for `photos_library_ingest`. A reconnect publishes
    /// `unknown` and then the answer again; that alone leaves the breaker as it is.
    func noteIngestCapability(_ capability: SourceCapabilityGate.Capability) {
        self.ingestCapability = capability
        guard capability != .unknown else { return }
        self.startForegroundPass(when: { true })
    }

    /// The paired journal's identity or version changed: a stop may no longer hold.
    func noteJournalChanged() {
        self.resetBreaker(reason: "journal changed")
    }

    /// A photo copy reached the journal through the send queue, or the journal no longer wants it.
    func noteOutboxDelivered(assetID: String?, successKind: TransferSuccessKind) {
        if case .removedInJournal = successKind {
            photosEngineLog.notice("photos copy not wanted by the journal; removed from the send queue")
            return
        }
        let deliveredAt = Date()
        self.store.document.sentCount += 1
        self.store.document.lastUploadAt = deliveredAt
        if let assetID {
            self.intake?.recordPhoto(assetID: assetID, now: deliveredAt)
        }
        self.syncStore()
        self.attentionStreak = 0
        guard let outbox = self.outbox else { return }
        self.startForegroundPass(when: { await outbox.depth() <= PhotosOutboxWire.refillDepth })
    }

    /// Starts a pass only if the app is still in the foreground, in the same stretch of work,
    /// once `condition` has been checked. A pass started here never runs in the background.
    private func startForegroundPass(when condition: @escaping @MainActor () async -> Bool) {
        guard self.foregroundActive, !self.isUITestFixture, self.isPaired(), self.store.document.enabled else { return }
        let generation = self.workGeneration
        Task {
            guard await condition() else { return }
            guard self.foregroundActive, generation == self.workGeneration else { return }
            await self.pollAndDeliverWantedCopies()
        }
    }

    /// A photo copy in the send queue needs attention. Enough of them in a row, with no photos
    /// delivery between them, stop leasing until the next foreground or a journal change.
    func noteOutboxAttention() {
        self.attentionStreak += 1
        guard self.attentionStreak >= PhotosOutboxWire.breakerThreshold, !self.breakerTripped else { return }
        self.breakerTripped = true
        self.breakerLogged = false
        photosEngineLog.notice("photos copies stopped: \(self.attentionStreak, privacy: .public) needed attention in a row")
    }

    private func resetBreaker(reason: String) {
        let wasTripped = self.breakerTripped
        self.attentionStreak = 0
        self.breakerTripped = false
        self.breakerLogged = false
        if wasTripped {
            photosEngineLog.notice("photos copies resumed: \(reason, privacy: .public)")
        }
    }

    private func invalidateWork() {
        self.workGeneration += 1
        self.moreCopiesReady = false
        self.unavailableInPass.removeAll()
        self.nextCheck?.cancel()
        self.nextCheck = nil
        self.retrySeconds = 5
    }

    private func canDeliver(_ generation: Int) -> Bool {
        !Task.isCancelled && generation == self.workGeneration && self.isPaired()
            && self.store.document.enabled && !self.store.document.paused
            && self.store.document.pendingJournalPause == nil && self.media.photosAccess() == .full
    }

    private func scheduleCheck(after delay: Duration, copiesOnly: Bool = false) {
        guard self.foregroundActive, !self.isUITestFixture, self.isPaired(), self.document.enabled else { return }
        self.nextCheck?.cancel()
        self.nextCheck = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.nextCheck = nil
            if copiesOnly {
                await self.pollAndDeliverWantedCopies()
            } else {
                await self.foreground()
            }
        }
    }

    private func scheduleRetry() {
        self.unavailableInPass.removeAll()
        self.scheduleCheck(after: .seconds(self.retrySeconds))
        self.retrySeconds = min(self.retrySeconds * 2, 120)
    }

    /// iOS owns the background time budget. Expiration cancels the caller's task.
    ///
    /// When the journal takes photos on its ordinary ingest route, a grant stages copies in the
    /// send queue as the foreground does, then holds the grant while the queue sends them,
    /// refilling the window while the journal has more. Otherwise it uses the copy route.
    func backgroundRefresh() async -> Bool {
        guard self.wantsBackgroundRefresh else { return true }
        guard !self.foregroundActive, !self.isForegroundRunning else { return true }
        // A cancelled grant can still be unwinding when iOS starts the next one.
        guard !self.grantRunning else { return true }
        self.grantRunning = true
        let generation = self.workGeneration
        self.grantGeneration = generation
        self.grantSawOutbox = false
        self.leaseMore = false
        defer {
            self.grantRunning = false
            if self.grantGeneration == generation { self.grantGeneration = nil }
            self.grantSawOutbox = false
            self.leaseMore = false
        }
        self.lastError = nil
        self.moreCopiesReady = false
        self.unavailableInPass.removeAll()
        await self.runForegroundOnce()
        while self.moreCopiesReady && !self.foregroundActive && self.canDeliver(generation) {
            self.moreCopiesReady = false
            await self.pollAndDeliverWantedCopies()
        }
        if self.grantSawOutbox, let outbox = self.outbox {
            await self.waitForSendQueue(outbox: outbox, generation: generation)
        }
        return !Task.isCancelled && self.lastError == nil && self.capability == .listed
    }

    private func grantCanContinue(_ generation: Int) -> Bool {
        !Task.isCancelled && !self.foregroundActive && self.workGeneration == generation
            && self.grantGeneration == generation
    }

    /// Holds a grant while the send queue works, running at most one pass per round. It ends when
    /// photos are sent and nothing is in flight, or two rounds in a row move nothing.
    private func waitForSendQueue(outbox: any PhotosOutbox, generation: Int) async {
        let timing = self.grantTiming
        let clock = ContinuousClock()
        var progress = await outbox.sendProgress()
        var previousSettled = progress.settled
        var lastSettle = clock.now
        var stalls = 0
        var rounds = 0
        while self.grantCanContinue(generation) {
            if self.leaseMore && progress.photosWaiting <= PhotosOutboxWire.refillDepth {
                // No suspension between this check and the pass, so the pass is the grant's.
                guard self.grantCanContinue(generation) else { break }
                await self.pollAndDeliverWantedCopies()
            }
            guard self.grantCanContinue(generation) else { break }
            await outbox.kick()
            do { try await Task.sleep(for: timing.settle) } catch { break }
            guard self.grantCanContinue(generation) else { break }
            progress = await outbox.sendProgress()
            rounds += 1
            let since = clock.now - lastSettle
            let round = evaluateGrantRound(
                previousSettled: previousSettled,
                progress: progress,
                secondsSinceSettle: since / .seconds(1),
                retryHorizon: timing.retryHorizon,
                inFlightGrace: timing.inFlightGrace
            )
            switch round {
            case .photosSent:
                guard self.leaseMore else {
                    photosEngineLog.notice("photos grant: send queue clear after \(rounds, privacy: .public) rounds")
                    return
                }
                stalls = 0
            case .progress:
                if progress.settled > previousSettled {
                    previousSettled = progress.settled
                    lastSettle = clock.now
                }
                stalls = 0
            case .waitingOnRetry, .queueStarting:
                stalls = 0
            case .stall:
                stalls += 1
                if stalls >= 2 {
                    photosEngineLog.notice("photos grant: send queue not moving; \(progress.photosWaiting, privacy: .public) photos left for later")
                    return
                }
            }
        }
    }

    /// In a grant, the gate's one read is usually still out: a grant starts on a fresh connection.
    private func awaitGrantCapability(_ outbox: any PhotosOutbox, generation: Int) async -> SourceCapabilityGate.Capability {
        let clock = ContinuousClock()
        let deadline = clock.now + self.grantTiming.capabilityWait
        while clock.now < deadline {
            guard !Task.isCancelled, self.canDeliver(generation) else { return .unknown }
            do { try await Task.sleep(for: self.grantTiming.capabilityPoll) } catch { return .unknown }
            guard !Task.isCancelled, self.canDeliver(generation) else { return .unknown }
            let capability = await outbox.ingestCapability()
            if capability != .unknown { return capability }
        }
        return .unknown
    }

    func foreground() async {
        guard self.foregroundActive, !self.isUITestFixture else { return }
        if self.isForegroundRunning {
            self.hasPendingForeground = true
            return
        }
        self.isForegroundRunning = true
        defer { self.isForegroundRunning = false }
        while true {
            self.hasPendingForeground = false
            await self.runForegroundOnce()
            if !self.hasPendingForeground || !self.foregroundActive || self.isUITestFixture || Task.isCancelled {
                break
            }
        }
        if self.nextCheck == nil {
            self.scheduleCheck(after: .seconds(60))
        }
    }

    private func runForegroundOnce() async {
        let generation = self.workGeneration
        self.access = self.media.photosAccess()
        guard self.isPaired() else {
            self.capability = .unknown
            self.journalSummary = nil
            return
        }
        let cap = await self.refreshCapability()
        guard !Task.isCancelled, generation == self.workGeneration else { return }
        guard cap == .listed else {
            if cap == .notListed {
                self.journalSummary = nil
            }
            return
        }
        guard await self.sendPendingPauseChoice() else {
            // A turn-off on another device supersedes an outstanding pause/resume.
            if !Task.isCancelled, generation == self.workGeneration, self.store.document.pendingJournalPause != nil {
                await self.refreshJournalState()
            }
            return
        }
        guard !Task.isCancelled, generation == self.workGeneration else { return }
        // Announce this photos-capable iPhone/iPad before reading dashboard state so the
        // journal makes the Photos row visible without enabling the source or creating a
        // holding area before the owner turns Photos on.
        await self.reportDeviceStatus(access: self.access, scanPaused: false)
        guard self.capability == .listed else { return }
        await self.refreshJournalState()
        guard self.capability == .listed else { return }
        guard !Task.isCancelled, generation == self.workGeneration else { return }
        self.media.setPhotosLibraryObserving(self.store.document.enabled && self.access == .full)
        await self.syncOnce()
    }

    /// Enable the Photos Library source after confirming the paired journal supports it
    /// and full PhotoKit access is granted, start observing changes, and run the initial
    /// metadata-only scan.
    func enableAndScan() async -> Bool {
        guard self.isPaired() else { return false }
        let cap = await self.refreshCapability()
        guard cap == .listed else {
            if cap == .notListed {
                self.journalSummary = nil
            }
            return false
        }
        var access = self.media.photosAccess()
        if access == .notDetermined {
            access = await self.media.requestPhotosAccess()
            self.lastPromptResult = access
        }
        self.access = access
        guard access == .full else {
            await self.reportDeviceStatus(access: access, scanPaused: false)
            return false
        }
        self.store.document.everEnabled = true
        self.store.document.enabled = true
        self.store.document.paused = false
        self.store.document.scanComplete = false
        self.syncStore()
        self.media.setPhotosLibraryObserving(true)
        let ok = await self.runFullMetadataScan(activate: true)
        if ok {
            await self.refreshJournalState()
        }
        self.scheduleCheck(after: .seconds(5))
        return ok
    }

    func pause() {
        self.invalidateWork()
        self.store.document.paused = true
        self.syncStore()
    }

    // A disconnected pause/resume is still the owner's choice. Persist and replay it
    // before accepting an older dashboard snapshot or requesting more copies.
    private func sendPendingPauseChoice() async -> Bool {
        guard self.store.document.pendingJournalPause != nil else { return true }
        guard !self.sendingPauseChoice, self.isPaired() else { return false }
        self.sendingPauseChoice = true
        defer { self.sendingPauseChoice = false }
        while let paused = self.store.document.pendingJournalPause {
            let generation = self.workGeneration
            do {
                if paused { try await self.transport.postPause() }
                else { try await self.transport.postResume() }
            } catch {
                self.handleTransportError(error, logMessage: "photos library pause choice sync failed")
                self.scheduleRetry()
                return false
            }
            if generation == self.workGeneration && self.store.document.pendingJournalPause == paused {
                self.store.document.pendingJournalPause = nil
                self.syncStore()
            }
            guard !Task.isCancelled, self.isPaired() else { return false }
        }
        return true
    }

    func pauseWithJournalSync() async {
        self.pause()
        self.store.document.pendingJournalPause = true
        self.syncStore()
        await self.foreground()
    }

    func resume() async {
        self.invalidateWork()
        self.store.document.pendingJournalPause = false
        self.store.document.paused = false
        self.syncStore()
        await self.foreground()
    }

    /// Privacy Principle 9: wipe per-journal token & counters on re-pairing while
    /// keeping the OS PhotoKit permission untouched.
    func restartFirstSetup() {
        self.media.setPhotosLibraryObserving(false)
        self.invalidateWork()
        self.resetBreaker(reason: "new pairing")
        self.lastDeliveryStep = "idle"
        self.lastPoll = nil
        self.store.resetForNewPairing()
        self.document = self.store.document
        self.capability = .unknown
        self.hasPendingForeground = false
        self.hasPendingLibraryChange = false
        self.scanChecked = 0
        self.scanTotal = 0
        self.journalSummary = nil
        self.lastPromptResult = nil
        self.lastError = nil
    }

    /// Run a complete metadata-only scan of all visible library assets (zero pixels).
    private func runFullMetadataScan(activate: Bool = false) async -> Bool {
        guard !self.isScanning else { return false }
        self.isScanning = true
        defer { self.isScanning = false }
        let generation = self.workGeneration
        guard self.isPaired() else { return false }
        let cap = await self.refreshCapability()
        guard cap == .listed else { return false }

        let access = self.media.photosAccess()
        guard access == .full else {
            await self.reportDeviceStatus(access: access, scanPaused: false)
            return false
        }

        // An older journal treats scan/start as an explicit activation. Never restart
        // a partial scan or an expired change token from a cached enabled flag alone.
        if !activate {
            guard await self.refreshJournalState() else {
                if self.canDeliver(generation) { self.lastError = "photos dashboard unavailable" }
                return false
            }
        }
        guard self.canDeliver(generation) else { return false }
        self.lastError = nil

        do {
            let smartAlbums = try await self.media.fetchSmartAlbumCatalog()
            let estimatedTotal = smartAlbums.first(where: { $0.subtype == 209 })?.count ?? 0
            self.scanChecked = 0
            self.scanTotal = estimatedTotal
            let deviceName = self.deviceNameProvider()
            guard self.canDeliver(generation) else { return false }
            let scanID = UUID()
            try await self.transport.postScanStart(
                PhotosScanStartPayload(
                    scanID: scanID,
                    activate: activate,
                    deviceName: deviceName,
                    deviceKind: self.deviceKind,
                    accessState: PhotosLibraryWire.accessString(access),
                    totalItems: estimatedTotal,
                    smartAlbums: smartAlbums
                )
            )
            let transport = self.transport
            let summary = try await self.media.scanAllVisibleMetadata(
                batchSize: PhotosLibraryWire.scanBatchSize
            ) { [weak self] batchIndex, rows, itemsChecked in
                guard await self?.canDeliver(generation) == true else { throw CancellationError() }
                try await transport.postScanBatch(
                    PhotosScanBatchPayload(
                        scanID: scanID,
                        batchIndex: batchIndex,
                        rows: rows,
                        itemsChecked: itemsChecked
                    )
                )
                await MainActor.run {
                    self?.scanChecked = itemsChecked
                    if let currentTotal = self?.scanTotal, itemsChecked > currentTotal {
                        self?.scanTotal = itemsChecked
                    }
                }
            }
            guard self.canDeliver(generation) else { return false }
            try await self.transport.postScanFinish(
                PhotosScanFinishPayload(
                    scanID: scanID,
                    itemsChecked: summary.totalItems,
                    earliestItemAt: summary.earliestItemAt,
                    accessState: PhotosLibraryWire.accessString(access),
                    icloudWaitingCount: self.store.document.icloudWaitingCount
                )
            )
            guard self.canDeliver(generation) else { return false }
            self.store.document.scanComplete = true
            self.store.document.itemsChecked = summary.totalItems
            self.store.document.itemsTotal = summary.totalItems
            self.store.document.changeToken = summary.changeToken
            self.store.document.lastScanAt = Date()
            self.scanChecked = summary.totalItems
            self.scanTotal = summary.totalItems
            self.syncStore()
            return true
        } catch {
            await self.handleScanError(error, logMessage: "photos library full metadata scan failed")
            return false
        }
    }

    /// Handle an incremental PhotoKit change notification. Falls back cleanly to a
    /// full metadata rescan if the persistent change token expired.
    ///
    /// Re-entrant PhotoKit notifications (such as iCloud downloads triggered while
    /// exporting copies) coalesce onto a single follow-up pass rather than firing
    /// concurrent delta uploads against the same change token.
    func libraryChanged() async {
        guard self.foregroundActive else { return }
        await self.syncLibraryChanges()
    }

    private func syncLibraryChanges() async {
        if self.isHandlingLibraryChange {
            self.hasPendingLibraryChange = true
            return
        }
        self.isHandlingLibraryChange = true
        defer { self.isHandlingLibraryChange = false }
        let generation = self.workGeneration
        repeat {
            self.hasPendingLibraryChange = false
            await self.runLibraryChangedOnce()
        } while self.hasPendingLibraryChange && self.canDeliver(generation)
    }

    private func runLibraryChangedOnce() async {
        guard self.store.document.enabled, !self.store.document.paused, self.isPaired() else { return }
        let access = self.media.photosAccess()
        guard access == .full else {
            await self.reportDeviceStatus(access: access, scanPaused: false)
            return
        }
        guard self.store.document.scanComplete else {
            _ = await self.runFullMetadataScan()
            return
        }

        let generation = self.workGeneration
        let changes = await self.media.fetchMetadataChanges(since: self.store.document.changeToken)
        guard self.canDeliver(generation) else { return }
        switch changes {
        case .expired:
            _ = await self.runFullMetadataScan()
        case .delta(let addedOrUpdated, let removedIDs, let nextToken):
            if !addedOrUpdated.isEmpty || !removedIDs.isEmpty {
                do {
                    let smartAlbums = try? await self.media.fetchSmartAlbumCatalog()
                    guard self.canDeliver(generation) else { return }
                    try await self.transport.postScanChanges(
                        PhotosScanChangesPayload(
                            addedOrUpdated: addedOrUpdated,
                            removedIDs: removedIDs,
                            smartAlbums: smartAlbums,
                            accessState: PhotosLibraryWire.accessString(access),
                            icloudWaitingCount: self.store.document.icloudWaitingCount
                        )
                    )
                    guard self.canDeliver(generation) else { return }
                    self.store.document.changeToken = nextToken
                    self.store.document.lastScanAt = Date()
                    self.syncStore()
                } catch {
                    await self.handleScanError(error, logMessage: "photos library delta sync failed")
                }
            } else if let nextToken {
                self.store.document.changeToken = nextToken
                self.syncStore()
            }
        }
        guard self.canDeliver(generation) else { return }
        await self.pollAndDeliverWantedCopies()
    }

    /// Poll the journal's wanted list and deliver 512 px JPEGs (or `"gone"` / `"icloud_waiting"`).
    /// Returns the number of items handled (delivered, gone, or marked waiting).
    @discardableResult
    func pollAndDeliverWantedCopies() async -> Int {
        let generation = self.workGeneration
        // A grant's pass starts with nothing more to lease. Every exit leaves it so, except the
        // two marked `leaseMore: true` below.
        let grantPass = self.grantGeneration == generation
        if grantPass {
            self.leaseMore = false
            self.grantPasses += 1
        }
        guard self.store.document.enabled, !self.store.document.paused, !self.isSyncingCopies else {
            return 0 // leaseMore: false
        }
        guard self.canDeliver(generation) else { return 0 } // leaseMore: false
        self.isSyncingCopies = true
        self.moreCopiesReady = false
        defer { self.isSyncingCopies = false }
        let cap = await self.refreshCapability()
        guard self.canDeliver(generation), cap == .listed else {
            if self.canDeliver(generation) { self.scheduleRetry() }
            return 0
        }
        let access = self.media.photosAccess()

        // In the foreground and in a background grant, once the journal takes photos on its
        // ordinary ingest route, copies go through the send queue like any other source.
        // Otherwise they take the copy route.
        var outboxMode: (any PhotosOutbox)?
        var leaseLimit = PhotosLibraryWire.wantedBatchLimit
        if self.foregroundActive || grantPass, let outbox = self.outbox {
            var capability = await outbox.ingestCapability()
            guard self.canDeliver(generation) else { return 0 } // leaseMore: false
            if capability == .unknown && grantPass {
                capability = await self.awaitGrantCapability(outbox, generation: generation)
                guard self.canDeliver(generation) else { return 0 } // leaseMore: false
            }
            switch capability {
            case .unknown:
                if grantPass {
                    // The copy route is no fallback: the journal's route is not known.
                    photosEngineLog.notice("photos grant: no answer about the ingest route; no photos asked for")
                    return 0 // leaseMore: false
                }
                // The journal is being asked. Its answer starts the next pass.
                self.scheduleCheck(after: .seconds(60))
                return 0
            case .notListed:
                break
            case .listed:
                guard await outbox.awaitSpoolLoaded() else {
                    photosEngineLog.notice("photos send queue not loaded in time; no photos asked for")
                    if self.canDeliver(generation) { self.scheduleCheck(after: .seconds(60)) }
                    return 0 // leaseMore: false
                }
                guard self.canDeliver(generation) else { return 0 } // leaseMore: false
                if grantPass { self.grantSawOutbox = true }
                if self.breakerTripped {
                    if !self.breakerLogged {
                        self.breakerLogged = true
                        photosEngineLog.notice("photos copies stopped; no photos asked for until the next foreground or a journal change")
                    }
                    self.scheduleCheck(after: .seconds(60))
                    return 0 // leaseMore: false
                }
                let depth = await outbox.depth()
                guard self.canDeliver(generation) else { return 0 } // leaseMore: false
                guard depth < PhotosOutboxWire.depthLimit else {
                    // The window is full: a grant asks again once it frees.
                    if grantPass { self.leaseMore = true } // leaseMore: true
                    self.scheduleCheck(after: .seconds(60))
                    return 0
                }
                leaseLimit = min(PhotosLibraryWire.wantedBatchLimit, PhotosOutboxWire.depthLimit - depth)
                outboxMode = outbox
            }
        }

        // On the copy route, what the send queue holds is known only once its spool has loaded,
        // which a cold background launch may still be doing. Copying blind could send a photo
        // that is also queued, so this pass waits, and gives up for now if it does not load.
        if outboxMode == nil, let outbox = self.outbox {
            guard await outbox.awaitSpoolLoaded() else {
                photosEngineLog.notice("photos send queue not loaded in time; no photos copied this time")
                if self.canDeliver(generation) { self.scheduleCheck(after: .seconds(60)) }
                return 0
            }
            guard self.canDeliver(generation) else { return 0 }
        }

        let previousICloudWaiting = self.store.document.icloudWaitingCount
        var handled = 0
        var icloudWaiting = 0
        var deferred = 0
        let response: PhotosWantedResponse
        self.lastDeliveryStep = "wanted"
        self.lastPoll = Date()
        do {
            response = try await self.transport.fetchWanted(limit: leaseLimit)
        } catch {
            self.lastDeliveryStep = "wanted_retry"
            self.handleTransportError(error, logMessage: "photos library wanted poll failed")
            self.scheduleRetry()
            return 0
        }
        guard self.canDeliver(generation) else { return 0 }
        if response.paused || response.wanted.isEmpty {
            self.unavailableInPass.removeAll()
            self.lastDeliveryStep = response.paused ? "paused" : "no_available_copies"
            await self.refreshJournalState()
            if outboxMode == nil && !response.paused && (response.remaining > 0 || response.backpressured == true) { self.scheduleRetry() }
            else { self.scheduleCheck(after: .seconds(60)) }
            return 0
        }
        var newUnavailable: Set<String> = []
        var interrupted = false
        var reconciledReceipt = false
        var staged = 0
        for item in response.wanted {
            guard self.canDeliver(generation) else { return handled }
            if self.unavailableInPass.contains(item.assetID) { continue }
            // A copy already in the send queue is on its way; it is never exported again.
            if let outbox = self.outbox, await outbox.holds(assetID: item.assetID) {
                if outboxMode == nil { newUnavailable.insert(item.assetID) }
                continue
            }
            guard self.canDeliver(generation) else { return handled }
            let edge = item.maxEdge > 0 ? item.maxEdge : PhotosLibraryWire.copyMaxEdge
            self.lastDeliveryStep = "export"
            var exportResult = await self.media.exportPhotoCopy(
                localIdentifier: item.assetID,
                cloudID: item.cloudID,
                maxEdge: edge,
                allowNetwork: false
            )
            guard self.canDeliver(generation) else { return handled }
            if exportResult == .icloudWaiting && self.allowICloudDownload {
                self.lastDeliveryStep = "icloud_export"
                exportResult = await self.media.exportPhotoCopy(
                    localIdentifier: item.assetID,
                    cloudID: item.cloudID,
                    maxEdge: edge,
                    allowNetwork: true
                )
            }
            guard self.canDeliver(generation) else { return handled }
            if let outbox = outboxMode, case .jpeg(let data) = exportResult {
                self.lastDeliveryStep = "stage"
                do {
                    try await outbox.stage(PhotosOutboxCopy(
                        assetID: item.assetID, cloudID: item.cloudID, jpeg: data, capturedAt: item.capturedAt
                    ))
                    staged += 1
                    handled += 1
                } catch {
                    newUnavailable.insert(item.assetID)
                    photosEngineLog.error("photos copy could not be staged in the send queue")
                    // Counted like an answer that needs attention, so a queue that keeps failing
                    // stops leasing rather than exporting copies it cannot keep.
                    self.noteOutboxAttention()
                }
                guard self.canDeliver(generation) else { return handled }
                continue
            }
            do {
                let status: String
                let jpeg: String?
                switch exportResult {
                case .jpeg(let data):
                    status = "ok"
                    jpeg = data.base64EncodedString()
                case .missingOnDevice where item.canReportGone != true:
                    // Another device can still have it. The journal rotates the unfulfilled lease.
                    newUnavailable.insert(item.assetID)
                    continue
                case .missingOnDevice:
                    status = "gone"
                    jpeg = nil
                case .icloudWaiting:
                    status = "icloud_waiting"
                    jpeg = nil
                case .failed:
                    newUnavailable.insert(item.assetID)
                    continue
                }

                let revision = self.journalStateRevision
                self.lastDeliveryStep = "upload"
                let receipt = try await self.transport.postCopy(
                    PhotosCopyUploadPayload(
                        assetID: item.assetID, cloudID: item.cloudID, status: status, jpegBase64: jpeg,
                        receiptMode: jpeg == nil ? nil : "raw_segment"
                    )
                )
                guard self.canDeliver(generation) else { return handled }
                switch receipt {
                case .received, .landed:
                    let deliveredAt = Date()
                    self.store.document.sentCount += 1
                    self.store.document.lastUploadAt = deliveredAt
                    self.intake?.recordPhoto(assetID: item.assetID, now: deliveredAt)
                case .icloudWaiting:
                    icloudWaiting += 1
                    newUnavailable.insert(item.assetID)
                case .deferred:
                    deferred += 1
                    newUnavailable.insert(item.assetID)
                default:
                    break
                }
                handled += 1

                // If a concurrent snapshot could already include this copy, or
                // another device delivered it, read back rather than count twice.
                let overlapsRead = self.journalStateRevision != revision
                self.journalStateRevision += 1
                let projected = !overlapsRead && self.journalSummary?.applyReceipt(
                    receipt, reasonKind: item.reasonKind, range: response.range
                ) == true
                if !projected && !reconciledReceipt {
                    reconciledReceipt = true
                    await self.refreshJournalState()
                }
                guard self.canDeliver(generation) else { return handled }
                self.syncStore()
            } catch {
                self.lastDeliveryStep = "upload_retry"
                interrupted = true
                self.handleTransportError(error, logMessage: "photos library copy upload failed")
                break
            }
        }
        guard self.canDeliver(generation) else { return handled }
        if !interrupted { self.lastDeliveryStep = handled == 0 ? "export_retry" : "batch_complete" }
        self.store.document.icloudWaitingCount = icloudWaiting
        self.syncStore()
        if icloudWaiting != previousICloudWaiting {
            await self.reportDeviceStatus(access: access, scanPaused: false)
        }
        await self.refreshJournalState()
        guard self.canDeliver(generation) else { return handled }
        if let outbox = outboxMode {
            guard !interrupted else {
                self.scheduleRetry()
                return handled
            }
            let depth = await outbox.depth()
            guard self.canDeliver(generation) else { return handled }
            self.retrySeconds = 5
            if grantPass {
                // leaseMore: true only when this pass staged and the journal has more.
                self.leaseMore = staged > 0 && response.remaining > 0 && !self.breakerTripped
            }
            if staged > 0, response.remaining > 0, depth < PhotosOutboxWire.depthLimit, !self.breakerTripped {
                self.unavailableInPass.formUnion(newUnavailable)
                self.scheduleCheck(after: .zero, copiesOnly: true)
            } else {
                self.unavailableInPass.removeAll()
                self.scheduleCheck(after: .seconds(60))
            }
            return handled
        }
        let resolved = handled - icloudWaiting - deferred
        // A newer journal rotates unavailable photos behind untried ones. Keep
        // using this grant while the pages change. An older journal can return
        // the same unavailable items immediately, so wait before exporting those again.
        self.unavailableInPass.formUnion(newUnavailable)
        let canAdvance = response.remaining > 0 && (resolved > 0 || !newUnavailable.isEmpty)
        if interrupted || (!canAdvance && (resolved == 0 || resolved < response.wanted.count)) {
            self.scheduleRetry()
        } else {
            self.retrySeconds = 5
            self.moreCopiesReady = canAdvance
            if !canAdvance { self.unavailableInPass.removeAll() }
            self.scheduleCheck(after: self.moreCopiesReady ? .zero : .seconds(60), copiesOnly: self.moreCopiesReady)
        }
        return handled
    }

    /// Run one foreground/background sync pass: incremental scan (or full scan if
    /// needed) followed by wanted-list polling.
    func syncOnce() async {
        guard self.store.document.enabled, !self.store.document.paused, self.isPaired() else { return }
        if !self.store.document.scanComplete {
            guard await self.runFullMetadataScan() else { return }
        } else {
            await self.syncLibraryChanges()
            return
        }
        await self.pollAndDeliverWantedCopies()
    }

    /// Deterministic UI-test fixture hook (used only when `--ui-test` is active).
    func applyUITestState(_ mode: String) {
        self.isUITestFixture = true
        self.capability = .listed
        switch mode {
        case "fresh":
            self.access = .notDetermined
            self.store.document = PhotosLibraryDocument()
            self.journalSummary = nil
        case "already-granted":
            self.access = .full
            self.store.document = PhotosLibraryDocument()
            self.journalSummary = nil
        case "scanning":
            self.access = .full
            self.store.document = PhotosLibraryDocument(everEnabled: true, enabled: true, paused: false, scanComplete: false, itemsChecked: 1_200, itemsTotal: 4_500)
            self.isScanning = true
            self.scanChecked = 1_200
            self.scanTotal = 4_500
            self.journalSummary = PhotosJournalDashboardSummary(
                state: "setting_up",
                substate: "scanning",
                attentionReason: nil,
                choice: .init(range: nil, canWiden: true),
                progress: .init(chosenTotal: 0, arrived: 0, inJournal: 0, waitingOnPhone: 0),
                scan: .init(itemsChecked: 1_200, itemsTotal: 4_500, paused: false)
            )
        case "choose":
            self.access = .full
            self.store.document = PhotosLibraryDocument(everEnabled: true, enabled: true, paused: false, scanComplete: true, itemsChecked: 4_500, itemsTotal: 4_500)
            self.isScanning = false
            self.journalSummary = PhotosJournalDashboardSummary(
                state: "setting_up",
                substate: "choose",
                attentionReason: nil,
                choice: .init(range: nil, canWiden: true),
                progress: .init(chosenTotal: 0, arrived: 0, inJournal: 0, waitingOnPhone: 0),
                scan: .init(itemsChecked: 4_500, itemsTotal: 4_500, paused: false)
            )
        case "bringing-in":
            self.access = .full
            self.store.document = PhotosLibraryDocument(everEnabled: true, enabled: true, paused: false, scanComplete: true, itemsChecked: 4_500, itemsTotal: 4_500, sentCount: 80)
            self.isScanning = false
            self.journalSummary = PhotosJournalDashboardSummary(
                state: "on",
                substate: "bringing_in",
                attentionReason: nil,
                choice: .init(range: "1y", canWiden: true),
                progress: .init(chosenTotal: 240, arrived: 80, inJournal: 80, waitingOnPhone: 160),
                scan: .init(itemsChecked: 4_500, itemsTotal: 4_500, paused: false)
            )
        case "steady":
            self.access = .full
            self.store.document = PhotosLibraryDocument(everEnabled: true, enabled: true, paused: false, scanComplete: true, itemsChecked: 4_500, itemsTotal: 4_500, sentCount: 240)
            self.isScanning = false
            self.journalSummary = PhotosJournalDashboardSummary(
                state: "on",
                substate: "steady",
                attentionReason: nil,
                choice: .init(range: "1y", canWiden: true),
                progress: .init(chosenTotal: 240, arrived: 240, inJournal: 235, waitingOnPhone: 0),
                scan: .init(itemsChecked: 4_500, itemsTotal: 4_500, paused: false)
            )
        case "paused":
            self.access = .full
            self.store.document = PhotosLibraryDocument(everEnabled: true, enabled: true, paused: true, scanComplete: true, itemsChecked: 4_500, itemsTotal: 4_500, sentCount: 80)
            self.isScanning = false
            self.journalSummary = PhotosJournalDashboardSummary(
                state: "paused",
                substate: "paused",
                attentionReason: nil,
                choice: .init(range: "1y", canWiden: true),
                progress: .init(chosenTotal: 240, arrived: 80, inJournal: 80, waitingOnPhone: 160),
                scan: .init(itemsChecked: 4_500, itemsTotal: 4_500, paused: false)
            )
        case "limited-later":
            self.access = .limited
            self.store.document = PhotosLibraryDocument(everEnabled: true, enabled: true, paused: false, scanComplete: true, itemsChecked: 4_500, itemsTotal: 4_500, sentCount: 240)
            self.isScanning = false
            self.journalSummary = PhotosJournalDashboardSummary(
                state: "needs_attention",
                substate: "access_limited",
                attentionReason: "access_limited",
                choice: .init(range: "1y", canWiden: true),
                progress: .init(chosenTotal: 240, arrived: 240, inJournal: 235, waitingOnPhone: 0),
                scan: .init(itemsChecked: 4_500, itemsTotal: 4_500, paused: false)
            )
        default:
            break
        }
        self.document = self.store.document
    }

    private func reportDeviceStatus(access: ScreenshotsAccess, scanPaused: Bool) async {
        guard self.isPaired() else { return }
        do {
            try await self.transport.postStatus(
                PhotosDeviceStatusPayload(
                    deviceName: self.deviceNameProvider(),
                    deviceKind: self.deviceKind,
                    accessState: PhotosLibraryWire.accessString(access),
                    icloudWaitingCount: self.store.document.icloudWaitingCount,
                    scanPaused: scanPaused,
                    sourceEnabled: self.store.document.enabled
                )
            )
        } catch let error as PhotosLibraryTransportError where error == .httpStatus(404) {
            self.capability = .notListed
            self.journalSummary = nil
        } catch {}
    }
}
