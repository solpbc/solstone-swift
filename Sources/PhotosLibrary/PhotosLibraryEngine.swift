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

/// Backoff, cooldown, and clock settings for Photos metadata discovery recovery.
/// Short values and custom clocks are for tests.
nonisolated struct PhotosDiscoveryTiming: Sendable {
    /// Exponential cooldown ladder (seconds) between failed automatic recovery full scans.
    var rescanBackoffSeconds: [TimeInterval] = [300, 900, 1_800, 3_600, 14_400]
    /// Minimum interval between *successful* automatic recovery full scans.
    var rescanSuccessCooldownSeconds: TimeInterval = 1_800
    /// Deferral window when another paired device owns photo selection with richer smart-album metadata.
    var peerDeferralCooldownSeconds: TimeInterval = 6 * 60 * 60
    /// Consecutive PhotoKit `.failed` reads before escalating once to a recovery full scan.
    var readFailuresBeforeRescan = 3
    /// Consecutive failed checks before escalating owner UI from `.active` to `.needsAttention`.
    var persistentErrorThreshold = 3
    /// Unresolved failure duration (seconds) that also escalates owner UI to `.needsAttention`.
    var persistentErrorAgeSeconds: TimeInterval = 24 * 60 * 60
    /// Delays between retries of a single idempotent `scan/start` or `scan/batch` POST on
    /// transient transport disconnects (bridges brief relay reconnect + warm-up windows).
    var batchRetryDelays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(12)]
    /// Initial / maximum foreground retry backoff in seconds.
    var initialRetrySeconds = 5
    var maxRetrySeconds = 120
    var now: @Sendable () -> Date = { Date() }
}

private nonisolated enum DiscoveryScheduleHint: Equatable, Sendable {
    case healthy
    case retry
    case cooldown(Date?)
    case deferredToPeer(Date)
    case stopForAlbumCheck
    case alreadyRunning

    var isDeferredToPeer: Bool {
        if case .deferredToPeer = self { return true }
        return false
    }
}

private nonisolated enum PollSchedule: Equatable, Sendable {
    case immediateCopiesRefill
    case retry
    case idle60s
    case skipped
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
    @ObservationIgnored private let discoveryTiming: PhotosDiscoveryTiming
    @ObservationIgnored private let diagnosticLog: (@MainActor (DiagnosticSeverity, String, String?) -> Void)?

    private(set) var document: PhotosLibraryDocument
    private(set) var access: ScreenshotsAccess
    private(set) var capability: CapabilityState = .unknown
    private(set) var isScanning = false
    private(set) var isSyncingCopies = false
    private(set) var isManualCheckRunning = false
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
    @ObservationIgnored private var foregroundLoopTask: Task<Void, Never>?
    @ObservationIgnored private var changeLoopTask: Task<Void, Never>?
    @ObservationIgnored private var activeRetrySleep: Task<Void, Never>?
    @ObservationIgnored private var pairingEpoch: UInt64 = 0

    // Only one wake-up is queued. The journal remains the durable queue across launches.
    @ObservationIgnored private var nextCheck: Task<Void, Never>?
    @ObservationIgnored private var foregroundActive = true
    @ObservationIgnored private var workGeneration = 0
    @ObservationIgnored private var sendingPauseChoice = false
    @ObservationIgnored private var moreCopiesReady = false
    @ObservationIgnored private var unavailableInPass: Set<String> = []
    @ObservationIgnored private(set) var retrySeconds = 5
    @ObservationIgnored private(set) var lastScheduledDelay: Duration?
    @ObservationIgnored private var lastDeliveryStep = "idle"
    @ObservationIgnored private var lastPoll: Date?
    @ObservationIgnored private var loggedFirstEmptyDelta = false
    @ObservationIgnored private var lastLoggedCooldownAt: Date?
    /// What the paired journal said about `photos_library_ingest`, as the send queue's gate last published.
    private(set) var ingestCapability: SourceCapabilityGate.Capability = .unknown
    @ObservationIgnored private var attentionStreak = 0
    @ObservationIgnored private var breakerTripped = false
    @ObservationIgnored private var breakerLogged = false
    // A background grant's own state. Passes whose generation is `grantGeneration` are the grant's.
    @ObservationIgnored private var grantRunning = false
    @ObservationIgnored private var grantGeneration: Int?
    @ObservationIgnored private var grantAllowLargeRescan = true
    @ObservationIgnored private var grantSawOutbox = false
    /// Set only by a grant pass that left the journal with more to lease.
    @ObservationIgnored private var leaseMore = false
    /// Grant passes this launch has started. Read by tests.
    @ObservationIgnored private(set) var grantPasses = 0
    /// Photos items the send queue holds that are queued or in flight.
    @ObservationIgnored var outboxQueuedCount: () -> Int = { 0 }

    /// Whether Photos needs a recovery or incomplete initial metadata scan.
    var needsRecoveryScan: Bool {
        self.store.document.enabled
            && !self.store.document.paused
            && !self.isPeerDeferred(now: self.discoveryTiming.now())
            && (self.store.document.pendingRecoveryScan || !self.store.document.scanComplete)
    }

    private func isPeerDeferred(now: Date) -> Bool {
        self.store.document.peerDeferralUntil.map { now < $0 } == true
    }

    private func currentClientOSMajor() -> Int? {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return major > 0 ? major : nil
    }

    private func currentClientPlatform() -> String {
        self.deviceKind == "ipad" ? "ipados" : "ios"
    }

    private func recordPeerDeferral(stage: String) -> Date {
        let until = self.discoveryTiming.now().addingTimeInterval(self.discoveryTiming.peerDeferralCooldownSeconds)
        self.lastError = nil
        self.clearDiscoveryErrors(clearCooldown: true)
        self.store.document.peerDeferralUntil = until
        self.syncStore()
        self.emitDiagnostic(
            severity: .info,
            message: "photos metadata scan deferred to another paired device",
            detail: "stage=\(stage) nextAllowed=\(until.ISO8601Format())"
        )
        return until
    }

    /// Earliest date iOS should wake `BGProcessingTask` when only a cooled-down recovery scan is waiting.
    var nextProcessingEarliestDate: Date? {
        guard self.waitingCount == 0, self.needsRecoveryScan,
              let next = self.store.document.nextFullRescanAllowedAt,
              next > self.discoveryTiming.now()
        else { return nil }
        return next
    }

    var syncDiagnostics: String? {
        guard self.document.enabled else { return nil }
        let checked = self.journalSummary?.progress.arrived.formatted(.number.grouping(.never)) ?? "unknown"
        let lastUpload = self.store.document.lastUploadAt?.ISO8601Format() ?? "none"
        let poll = self.lastPoll?.ISO8601Format() ?? "none"
        let cursor = self.store.document.changeToken != nil ? "present" : "absent"
        let lastChangeCheck = self.store.document.lastChangeCheckAt?.ISO8601Format() ?? "none"
        let lastChangeSent = self.store.document.lastChangeSentAt?.ISO8601Format() ?? "none"
        let lastFullScan = self.store.document.lastFullScanAt?.ISO8601Format() ?? "none"
        let rescanAfter = self.store.document.nextFullRescanAllowedAt?.ISO8601Format() ?? "none"
        let rawError = self.store.document.discoveryError ?? "none"
        let sanitizedError = rawError.replacingOccurrences(of: " ", with: "_")
        return "photos: paused=\(self.document.paused) active=\(self.isSyncingCopies) step=\(self.lastDeliveryStep) checked=\(checked) lastPoll=\(poll) lastUpload=\(lastUpload) checking=\(self.isHandlingLibraryChange) cursor=\(cursor) pendingRescan=\(self.document.pendingRecoveryScan) failures=\(self.document.discoveryFailureCount) lastChangeCheck=\(lastChangeCheck) lastChangeSent=\(lastChangeSent) lastFullScan=\(lastFullScan) rescanAfter=\(rescanAfter) error=\(sanitizedError)"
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
        grantTiming: PhotosGrantTiming = PhotosGrantTiming(),
        discoveryTiming: PhotosDiscoveryTiming = PhotosDiscoveryTiming(),
        diagnosticLog: (@MainActor (DiagnosticSeverity, String, String?) -> Void)? = nil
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
        self.discoveryTiming = discoveryTiming
        self.diagnosticLog = diagnosticLog
        self.retrySeconds = discoveryTiming.initialRetrySeconds
        self.document = store.document
        self.journalSummary = store.document.lastDashboard
        self.access = media.photosAccess()
        self.scanChecked = store.document.itemsChecked
        self.scanTotal = store.document.itemsTotal
    }

    private func emitDiagnostic(severity: DiagnosticSeverity = .info, message: String, detail: String? = nil) {
        self.diagnosticLog?(severity, message, detail)
        let suffix = detail.map { " (\($0))" } ?? ""
        switch severity {
        case .error:
            photosEngineLog.error("\(message, privacy: .public)\(suffix, privacy: .public)")
        case .info, .warning:
            photosEngineLog.notice("\(message, privacy: .public)\(suffix, privacy: .public)")
        }
    }

    private func compactErrorCode(_ error: any Error) -> String {
        if let transportError = error as? PhotosLibraryTransportError {
            switch transportError {
            case .unpaired:
                return self.isPaired() ? "disconnected" : "unpaired"
            case .sendNotAdmitted:
                return "not_admitted"
            case .invalidURL:
                return "invalid_url"
            case .payloadTooLarge(let bytes, _):
                return "payload_too_large_\(bytes)"
            case .httpStatus(let code):
                return "http_\(code)"
            case .higherFidelityPeerActive:
                return "higher_fidelity_peer_active"
            case .decodeFailed:
                return "decode_failed"
            }
        }
        if let urlError = error as? URLError {
            return "url_\(urlError.errorCode)"
        }
        if error is CancellationError {
            return "interrupted"
        }
        let nsError = error as NSError
        return "\(nsError.domain)_\(nsError.code)".replacingOccurrences(of: " ", with: "_")
    }

    private func isTransientScanTransportError(_ error: any Error) -> Bool {
        if error is CancellationError { return false }
        if error is URLError { return true }
        if let transportError = error as? PhotosLibraryTransportError {
            switch transportError {
            case .unpaired:
                return self.isPaired()
            case .httpStatus(let code):
                return (500...599).contains(code) || code == 429 || code == 408
            case .sendNotAdmitted, .invalidURL, .payloadTooLarge, .higherFidelityPeerActive, .decodeFailed:
                return false
            }
        }
        return false
    }

    private func recordDiscoveryError(_ code: String, preserveFullScanOrigin: Bool = false, countFailure: Bool = true) {
        let now = self.discoveryTiming.now()
        if !(preserveFullScanOrigin && self.store.document.discoveryError?.hasPrefix("full_scan:") == true) {
            self.store.document.discoveryError = code
        }
        if self.store.document.discoveryErrorSince == nil {
            self.store.document.discoveryErrorSince = now
        }
        if countFailure && self.isPaired() {
            self.store.document.discoveryFailureCount += 1
        }
        self.syncStore()
    }

    private func clearDiscoveryErrors(clearCooldown: Bool) {
        self.store.document.discoveryError = nil
        self.store.document.discoveryErrorSince = nil
        self.store.document.discoveryFailureCount = 0
        self.store.document.consecutiveChangeReadFailures = 0
        self.store.document.fullRescanFailureCount = 0
        self.store.document.pendingRecoveryScan = false
        if clearCooldown {
            self.store.document.nextFullRescanAllowedAt = nil
            self.store.document.peerDeferralUntil = nil
            self.lastLoggedCooldownAt = nil
        }
        self.syncStore()
    }

    private func applyRescanFailureCooldown(now: Date) -> Date {
        self.store.document.fullRescanFailureCount += 1
        let ladder = self.discoveryTiming.rescanBackoffSeconds
        let delay: TimeInterval
        if ladder.isEmpty {
            delay = 300
        } else {
            let index = min(max(0, self.store.document.fullRescanFailureCount - 1), ladder.count - 1)
            delay = ladder[index]
        }
        let next = now.addingTimeInterval(delay)
        self.store.document.nextFullRescanAllowedAt = next
        return next
    }

    private func isDocumentOwned(epoch: UInt64) -> Bool {
        epoch == self.pairingEpoch && self.isPaired() && self.store.document.enabled && self.capability != .notListed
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
            locale: locale,
            now: self.discoveryTiming.now(),
            persistentErrorThreshold: self.discoveryTiming.persistentErrorThreshold,
            persistentErrorAgeSeconds: self.discoveryTiming.persistentErrorAgeSeconds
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
        if !listed {
            self.clearDiscoveryErrors(clearCooldown: true)
        }
        return self.capability
    }

    private func handleTransportError(_ error: any Error, logMessage: String) {
        if let transportError = error as? PhotosLibraryTransportError,
           transportError == .httpStatus(404)
        {
            self.capability = .notListed
            self.journalSummary = nil
            self.lastError = nil
            self.clearDiscoveryErrors(clearCooldown: true)
            return
        }
        self.lastError = self.compactErrorCode(error)
        photosEngineLog.error("\(logMessage, privacy: .public): \(self.lastError ?? "", privacy: .public)")
    }

    private func isPayloadTooLargeError(_ error: any Error) -> Bool {
        guard let transportError = error as? PhotosLibraryTransportError else { return false }
        if case .payloadTooLarge = transportError { return true }
        return transportError == .httpStatus(413)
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
                self.clearDiscoveryErrors(clearCooldown: true)
            }
            return false
        case .ok(let summary):
            self.journalSummary = summary
            if summary.state == "off" && self.store.document.enabled {
                self.pairingEpoch &+= 1
                self.media.setPhotosLibraryObserving(false)
                self.store.document.enabled = false
                self.store.document.pendingJournalPause = nil
                self.store.document.paused = false
                self.store.document.scanComplete = false
                self.store.document.changeToken = nil
                self.clearDiscoveryErrors(clearCooldown: true)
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
        self.activeRetrySleep?.cancel()
        self.activeRetrySleep = nil
        self.nextCheck?.cancel()
        self.nextCheck = nil
        self.lastScheduledDelay = nil
        self.retrySeconds = self.discoveryTiming.initialRetrySeconds
    }

    private func canDeliver(_ generation: Int) -> Bool {
        !Task.isCancelled && generation == self.workGeneration && self.isPaired()
            && self.store.document.enabled && !self.store.document.paused
            && self.store.document.pendingJournalPause == nil && self.media.photosAccess() == .full
    }

    private func canStartDiscoveryPass() -> Bool {
        !Task.isCancelled
            && (self.foregroundActive || self.grantGeneration == self.workGeneration)
            && self.canDeliver(self.workGeneration)
    }

    private func awaitUntilFinishedOrCancelled(_ task: Task<Void, Never>?) async {
        guard let task else { return }
        if Task.isCancelled { return }
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let waiter = Task { @MainActor in
            await task.value
            continuation.finish()
        }
        await withTaskCancellationHandler {
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
        } onCancel: {
            continuation.finish()
        }
        waiter.cancel()
    }

    private func sleepForRetry(_ delay: Duration, generation: Int) async -> Bool {
        guard self.canDeliver(generation) else { return false }
        self.activeRetrySleep?.cancel()
        let sleepTask = Task<Void, Never> {
            _ = try? await Task.sleep(for: delay)
        }
        self.activeRetrySleep = sleepTask
        await self.awaitUntilFinishedOrCancelled(sleepTask)
        if self.activeRetrySleep == sleepTask {
            self.activeRetrySleep = nil
        }
        return self.canDeliver(generation)
    }

    private func scheduleCheck(after delay: Duration, copiesOnly: Bool = false) {
        guard self.foregroundActive, !self.isUITestFixture, self.isPaired(), self.document.enabled else { return }
        self.nextCheck?.cancel()
        self.lastScheduledDelay = delay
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
        let delay = self.retrySeconds
        self.scheduleCheck(after: .seconds(delay))
        self.retrySeconds = min(max(1, delay) * 2, self.discoveryTiming.maxRetrySeconds)
    }

    private func applyForegroundSchedule(discovery: DiscoveryScheduleHint, poll: PollSchedule) {
        guard self.foregroundActive, !self.isUITestFixture, self.isPaired(), self.document.enabled else { return }
        switch poll {
        case .immediateCopiesRefill:
            self.scheduleCheck(after: .zero, copiesOnly: true)
            return
        case .retry:
            self.scheduleRetry()
            return
        case .idle60s, .skipped:
            break
        }
        switch discovery {
        case .retry:
            self.scheduleRetry()
        case .stopForAlbumCheck, .cooldown, .deferredToPeer, .alreadyRunning:
            self.scheduleCheck(after: .seconds(60))
        case .healthy:
            if self.store.document.discoveryError == nil && !self.store.document.pendingRecoveryScan {
                self.retrySeconds = self.discoveryTiming.initialRetrySeconds
            }
            self.scheduleCheck(after: .seconds(60))
        }
    }

    /// Owner-initiated immediate check ("check now"). Waits out any unwinding loop before
    /// clearing rescan cooldown so a failing in-flight scan cannot immediately re-impose it.
    func checkNow() async {
        guard !self.isManualCheckRunning, self.foregroundActive, !self.isUITestFixture,
              self.isPaired(), self.store.document.enabled
        else { return }
        self.isManualCheckRunning = true
        defer { self.isManualCheckRunning = false }
        while !Task.isCancelled, self.foregroundActive, let task = self.foregroundLoopTask ?? self.changeLoopTask {
            await self.awaitUntilFinishedOrCancelled(task)
        }
        guard !Task.isCancelled, self.foregroundActive, self.isPaired(), self.store.document.enabled else { return }
        self.store.document.nextFullRescanAllowedAt = nil
        self.store.document.peerDeferralUntil = nil
        self.lastLoggedCooldownAt = nil
        self.syncStore()
        self.nextCheck?.cancel()
        self.nextCheck = nil
        self.retrySeconds = self.discoveryTiming.initialRetrySeconds
        self.emitDiagnostic(severity: .info, message: "photos manual check started")
        if let existing = self.foregroundLoopTask {
            self.hasPendingForeground = true
            await self.awaitUntilFinishedOrCancelled(existing)
        } else {
            await self.foreground()
        }
        while !Task.isCancelled, self.foregroundActive, let task = self.changeLoopTask {
            await self.awaitUntilFinishedOrCancelled(task)
        }
    }

    /// iOS owns the background time budget. Expiration cancels the caller's task.
    ///
    /// When the journal takes photos on its ordinary ingest route, a grant stages copies in the
    /// send queue as the foreground does, then holds the grant while the queue sends them,
    /// refilling the window while the journal has more. Otherwise it uses the copy route.
    func backgroundRefresh(allowLargeRescan: Bool = true) async -> Bool {
        guard self.wantsBackgroundRefresh else { return true }
        guard !self.foregroundActive else { return true }
        // Hold `grantRunning` across the unwind wait so two concurrent grants cannot overlap.
        guard !self.grantRunning else { return true }
        self.grantRunning = true
        self.grantSawOutbox = false
        self.leaseMore = false
        defer {
            self.grantRunning = false
            self.grantGeneration = nil
            self.grantAllowLargeRescan = true
            self.grantSawOutbox = false
            self.leaseMore = false
        }
        while !Task.isCancelled, !self.foregroundActive,
              let active = self.foregroundLoopTask ?? self.changeLoopTask
        {
            await self.awaitUntilFinishedOrCancelled(active)
        }
        guard !Task.isCancelled else { return false }
        guard !self.foregroundActive, self.wantsBackgroundRefresh else { return true }
        // Set `grantGeneration` only after unwinding foreground loops finish so an old
        // unstructured loop cannot claim the grant's pass.
        let generation = self.workGeneration
        self.grantGeneration = generation
        self.grantAllowLargeRescan = allowLargeRescan
        self.lastError = nil
        self.moreCopiesReady = false
        self.unavailableInPass.removeAll()
        await self.runForegroundOnce(inlineChanges: true)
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
        if self.isForegroundRunning || self.foregroundLoopTask != nil {
            self.hasPendingForeground = true
            return
        }
        let loopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isForegroundRunning = true
            defer {
                self.isForegroundRunning = false
                self.foregroundLoopTask = nil
            }
            while true {
                self.hasPendingForeground = false
                await self.runForegroundOnce(inlineChanges: false)
                if !self.hasPendingForeground || !self.foregroundActive || self.isUITestFixture || Task.isCancelled {
                    break
                }
            }
            if self.nextCheck == nil {
                self.scheduleCheck(after: .seconds(60))
            }
        }
        self.foregroundLoopTask = loopTask
        await self.awaitUntilFinishedOrCancelled(loopTask)
    }

    private func noteGenerationBumpIfForeground(_ generation: Int) -> Bool {
        guard !Task.isCancelled else { return false }
        if generation != self.workGeneration {
            if self.foregroundActive {
                self.hasPendingForeground = true
            }
            return false
        }
        return true
    }

    private func runForegroundOnce(inlineChanges: Bool = false) async {
        let generation = self.workGeneration
        self.access = self.media.photosAccess()
        guard self.isPaired() else {
            self.capability = .unknown
            self.journalSummary = nil
            return
        }
        let cap = await self.refreshCapability()
        guard self.noteGenerationBumpIfForeground(generation) else { return }
        guard cap == .listed else {
            if cap == .notListed {
                self.journalSummary = nil
            }
            return
        }
        guard await self.sendPendingPauseChoice() else {
            // A turn-off on another device supersedes an outstanding pause/resume.
            if self.noteGenerationBumpIfForeground(generation), self.store.document.pendingJournalPause != nil {
                await self.refreshJournalState()
            }
            return
        }
        guard self.noteGenerationBumpIfForeground(generation) else { return }
        // Announce this photos-capable iPhone/iPad before reading dashboard state so the
        // journal makes the Photos row visible without enabling the source or creating a
        // holding area before the owner turns Photos on.
        await self.reportDeviceStatus(access: self.access, scanPaused: false)
        guard self.capability == .listed else { return }
        await self.refreshJournalState()
        guard self.capability == .listed else { return }
        guard self.noteGenerationBumpIfForeground(generation) else { return }
        self.media.setPhotosLibraryObserving(self.store.document.enabled && self.access == .full)
        await self.syncOnce(inlineChanges: inlineChanges)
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
        self.clearDiscoveryErrors(clearCooldown: true)
        self.media.setPhotosLibraryObserving(true)
        let hint = await self.runFullMetadataScan(activate: true, reason: "initial_enable")
        let ok = hint == .healthy
        if ok {
            await self.refreshJournalState()
            self.scheduleCheck(after: .seconds(5))
        } else if hint.isDeferredToPeer, self.journalSummary?.state == "on" {
            self.scheduleCheck(after: .seconds(5))
        } else {
            self.applyForegroundSchedule(discovery: hint, poll: .skipped)
        }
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
        self.pairingEpoch &+= 1
        self.media.setPhotosLibraryObserving(false)
        self.invalidateWork()
        self.resetBreaker(reason: "new pairing")
        self.lastDeliveryStep = "idle"
        self.lastPoll = nil
        self.loggedFirstEmptyDelta = false
        self.lastLoggedCooldownAt = nil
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

    private func withTransientScanRetry(
        generation: Int,
        epoch: UInt64,
        label: String,
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        let delays = self.discoveryTiming.batchRetryDelays
        var attempt = 0
        while true {
            guard self.canDeliver(generation), self.isDocumentOwned(epoch: epoch) else {
                throw CancellationError()
            }
            do {
                try await operation()
                return
            } catch {
                guard attempt < delays.count,
                      self.isTransientScanTransportError(error),
                      self.canDeliver(generation),
                      self.isDocumentOwned(epoch: epoch)
                else {
                    throw error
                }
                let delay = delays[attempt]
                attempt += 1
                self.emitDiagnostic(
                    severity: .warning,
                    message: "photos scan request retry",
                    detail: "op=\(label) attempt=\(attempt) error=\(self.compactErrorCode(error))"
                )
                guard await self.sleepForRetry(delay, generation: generation),
                      self.isDocumentOwned(epoch: epoch)
                else {
                    throw CancellationError()
                }
            }
        }
    }

    /// Bounded entry point for every automatic full metadata scan (`!activate`).
    private func attemptRecoveryFullScan(reason: String, generation: Int) async -> DiscoveryScheduleHint {
        guard !self.isScanning else { return .alreadyRunning }
        let now = self.discoveryTiming.now()
        if let until = self.store.document.peerDeferralUntil, now < until {
            return .deferredToPeer(until)
        }
        let isGrant = self.grantGeneration == generation && !self.foregroundActive
        let librarySize = max(self.store.document.itemsTotal, self.journalSummary?.scan.itemsTotal ?? 0)
        if isGrant && !self.grantAllowLargeRescan && librarySize > PhotosLibraryWire.maxDeltaRowsForChanges {
            self.store.document.pendingRecoveryScan = true
            self.recordDiscoveryError("deferred:\(reason)", preserveFullScanOrigin: true, countFailure: false)
            self.emitDiagnostic(
                severity: .info,
                message: "photos full scan deferred in background refresh",
                detail: "reason=\(reason) items=\(librarySize)"
            )
            return .cooldown(nil)
        }
        if let next = self.store.document.nextFullRescanAllowedAt, now < next {
            self.store.document.pendingRecoveryScan = true
            if self.store.document.discoveryError == nil {
                self.store.document.discoveryError = reason
                self.store.document.discoveryErrorSince = self.store.document.discoveryErrorSince ?? now
            }
            self.syncStore()
            if self.lastLoggedCooldownAt != next {
                self.lastLoggedCooldownAt = next
                self.emitDiagnostic(
                    severity: .warning,
                    message: "photos full scan waiting on cooldown",
                    detail: "reason=\(reason) nextAllowed=\(next.ISO8601Format())"
                )
            }
            return .cooldown(next)
        }
        return await self.runFullMetadataScan(activate: false, reason: reason)
    }

    /// Run a complete metadata-only scan of all visible library assets (zero pixels).
    private func runFullMetadataScan(activate: Bool = false, reason: String = "manual") async -> DiscoveryScheduleHint {
        guard !self.isScanning else { return .alreadyRunning }
        self.isScanning = true
        defer { self.isScanning = false }
        let generation = self.workGeneration
        let epoch = self.pairingEpoch
        guard self.isPaired() else { return .retry }
        let cap = await self.refreshCapability()
        guard cap == .listed else { return .healthy }

        let access = self.media.photosAccess()
        guard access == .full else {
            await self.reportDeviceStatus(access: access, scanPaused: false)
            return .healthy
        }

        // An older journal treats scan/start as an explicit activation. Never restart
        // a partial scan or an expired change cursor from a cached enabled flag alone.
        if !activate {
            guard await self.refreshJournalState() else {
                if self.canDeliver(generation), self.isDocumentOwned(epoch: epoch) {
                    self.lastError = "dashboard_unavailable"
                    self.recordDiscoveryError("full_scan:dashboard_unavailable", preserveFullScanOrigin: true)
                    self.emitDiagnostic(
                        severity: .error,
                        message: "photos full scan failed",
                        detail: "reason=\(reason) stage=prepare error=dashboard_unavailable"
                    )
                }
                return .retry
            }
        }
        guard self.canDeliver(generation), self.isDocumentOwned(epoch: epoch) else { return .retry }
        self.lastError = nil

        let attempt = ScanAttemptState()
        do {
            let smartAlbums = try await self.media.fetchSmartAlbumCatalog()
            let estimatedTotal = smartAlbums.first(where: { $0.subtype == 209 })?.count ?? 0
            self.scanChecked = 0
            self.scanTotal = estimatedTotal
            let deviceName = self.deviceNameProvider()
            guard self.canDeliver(generation), self.isDocumentOwned(epoch: epoch) else {
                throw CancellationError()
            }
            let scanID = UUID()
            let transport = self.transport
            let deviceKind = self.deviceKind
            let accessWire = PhotosLibraryWire.accessString(access)
            let clientOSMajor = self.currentClientOSMajor()
            let clientPlatform = self.currentClientPlatform()

            let startScanOnJournalIfNeeded: @MainActor @Sendable (Int) async throws -> Void = { [weak self] totalHint in
                guard let self else { throw CancellationError() }
                attempt.enumeratedLocally = true
                guard !attempt.scanStartedOnJournal else { return }
                let payload = PhotosScanStartPayload(
                    scanID: scanID,
                    activate: activate,
                    deviceName: deviceName,
                    deviceKind: deviceKind,
                    accessState: accessWire,
                    totalItems: totalHint,
                    smartAlbums: smartAlbums,
                    clientOSMajor: clientOSMajor,
                    clientPlatform: clientPlatform
                )
                try await self.withTransientScanRetry(generation: generation, epoch: epoch, label: "scan_start") {
                    try await transport.postScanStart(payload)
                }
                guard self.isDocumentOwned(epoch: epoch) else { throw CancellationError() }
                attempt.scanStartedOnJournal = true
                self.store.document.pendingRecoveryScan = true
                self.syncStore()
                self.emitDiagnostic(
                    severity: .info,
                    message: "photos full scan started",
                    detail: "reason=\(reason) items=\(totalHint)"
                )
            }

            let summary = try await self.media.scanAllVisibleMetadata(
                batchSize: PhotosLibraryWire.scanBatchSize
            ) { [weak self] batchIndex, rows, itemsChecked in
                guard let self else { throw CancellationError() }
                let canContinue = await MainActor.run {
                    self.canDeliver(generation) && self.isDocumentOwned(epoch: epoch)
                }
                guard canContinue else { throw CancellationError() }
                await MainActor.run {
                    self.scanTotal = max(self.scanTotal, itemsChecked)
                }
                try await startScanOnJournalIfNeeded(max(estimatedTotal, itemsChecked))
                let batchPayload = PhotosScanBatchPayload(
                    scanID: scanID,
                    batchIndex: batchIndex,
                    rows: rows,
                    itemsChecked: itemsChecked
                )
                try await self.withTransientScanRetry(
                    generation: generation,
                    epoch: epoch,
                    label: "scan_batch_\(batchIndex)"
                ) {
                    try await transport.postScanBatch(batchPayload)
                }
                await MainActor.run {
                    attempt.batchesUploaded += 1
                    self.scanChecked = itemsChecked
                    if itemsChecked > self.scanTotal {
                        self.scanTotal = itemsChecked
                    }
                }
            }
            if !attempt.scanStartedOnJournal {
                guard self.canDeliver(generation), self.isDocumentOwned(epoch: epoch) else {
                    throw CancellationError()
                }
                try await startScanOnJournalIfNeeded(summary.totalItems)
            }
            guard self.canDeliver(generation), self.isDocumentOwned(epoch: epoch) else {
                throw CancellationError()
            }
            try await self.transport.postScanFinish(
                PhotosScanFinishPayload(
                    scanID: scanID,
                    itemsChecked: summary.totalItems,
                    earliestItemAt: summary.earliestItemAt,
                    accessState: accessWire,
                    icloudWaitingCount: self.store.document.icloudWaitingCount
                )
            )
            // Once the journal returned HTTP 200 for scan/finish, commit as long as the
            // same pairing and enabled source still own this document (even if scene phase shifted).
            guard self.isDocumentOwned(epoch: epoch) else { return .healthy }
            let completedAt = self.discoveryTiming.now()
            self.store.document.scanComplete = true
            self.store.document.itemsChecked = summary.totalItems
            self.store.document.itemsTotal = summary.totalItems
            self.store.document.changeToken = summary.changeToken
            self.store.document.lastScanAt = completedAt
            self.store.document.lastFullScanAt = completedAt
            self.store.document.lastChangeCheckAt = completedAt
            self.scanChecked = summary.totalItems
            self.scanTotal = summary.totalItems
            self.store.document.peerDeferralUntil = nil
            self.clearDiscoveryErrors(clearCooldown: activate)
            if !activate {
                self.store.document.nextFullRescanAllowedAt = completedAt.addingTimeInterval(
                    self.discoveryTiming.rescanSuccessCooldownSeconds
                )
                self.lastLoggedCooldownAt = nil
                self.syncStore()
            }
            self.emitDiagnostic(
                severity: .info,
                message: "photos full scan finished",
                detail: "reason=\(reason) items=\(summary.totalItems) batches=\(attempt.batchesUploaded)"
            )
            return .healthy
        } catch {
            if let transportError = error as? PhotosLibraryTransportError, transportError == .httpStatus(404) {
                self.handleTransportError(error, logMessage: "photos library full metadata scan failed")
                return .healthy
            }
            if let transportError = error as? PhotosLibraryTransportError, transportError == .higherFidelityPeerActive {
                await self.refreshJournalState()
                guard self.isDocumentOwned(epoch: epoch) else { return .healthy }
                let until = self.recordPeerDeferral(stage: "full_scan")
                return .deferredToPeer(until)
            }
            if let transportError = error as? PhotosLibraryTransportError, transportError == .httpStatus(422) {
                await self.refreshJournalState()
                guard self.isDocumentOwned(epoch: epoch) else { return .healthy }
                if self.journalSummary?.isAlbumCheckHold == true {
                    self.lastError = "album_check"
                    if attempt.scanStartedOnJournal {
                        self.store.document.pendingRecoveryScan = true
                    }
                    self.recordDiscoveryError("full_scan:album_check")
                    self.emitDiagnostic(
                        severity: .error,
                        message: "photos full scan stopped by album check",
                        detail: "reason=\(reason) error=album_check"
                    )
                    return .stopForAlbumCheck
                }
            } else if !(error is CancellationError) {
                self.handleTransportError(error, logMessage: "photos library full metadata scan failed")
            }
            guard self.isDocumentOwned(epoch: epoch) else { return .healthy }
            if error is CancellationError && !attempt.scanStartedOnJournal {
                return .retry
            }
            let code = (error is CancellationError) ? "full_scan:interrupted" : "full_scan:\(self.compactErrorCode(error))"
            if attempt.scanStartedOnJournal || attempt.enumeratedLocally {
                if attempt.scanStartedOnJournal {
                    self.store.document.pendingRecoveryScan = true
                }
                let next = self.applyRescanFailureCooldown(now: self.discoveryTiming.now())
                self.recordDiscoveryError(code)
                self.emitDiagnostic(
                    severity: .error,
                    message: "photos full scan failed",
                    detail: "reason=\(reason) error=\(code) batches=\(attempt.batchesUploaded) nextAllowed=\(next.ISO8601Format())"
                )
                return .cooldown(next)
            }
            self.recordDiscoveryError(code)
            self.emitDiagnostic(
                severity: .error,
                message: "photos full scan failed",
                detail: "reason=\(reason) stage=prepare error=\(code)"
            )
            return .retry
        }
    }

    /// Handle an incremental PhotoKit change notification. Falls back cleanly to a
    /// bounded full metadata rescan if the persistent change history expired or overflowed.
    ///
    /// Re-entrant PhotoKit notifications (such as iCloud downloads triggered while
    /// exporting copies) coalesce onto a single follow-up pass rather than firing
    /// concurrent delta uploads against the same change cursor.
    func libraryChanged() async {
        guard self.foregroundActive else { return }
        await self.syncLibraryChanges(inline: false)
    }

    private func syncLibraryChanges(inline: Bool) async {
        if inline {
            if self.isHandlingLibraryChange || self.changeLoopTask != nil {
                self.hasPendingLibraryChange = true
                return
            }
            await self.runLibraryChangeLoop()
            return
        }
        if self.isHandlingLibraryChange || self.changeLoopTask != nil {
            self.hasPendingLibraryChange = true
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.changeLoopTask = nil }
            await self.runLibraryChangeLoop()
        }
        self.changeLoopTask = task
        await self.awaitUntilFinishedOrCancelled(task)
    }

    private func runLibraryChangeLoop() async {
        self.isHandlingLibraryChange = true
        defer { self.isHandlingLibraryChange = false }
        repeat {
            self.hasPendingLibraryChange = false
            await self.runLibraryChangedOnce()
        } while self.hasPendingLibraryChange && self.canStartDiscoveryPass()
    }

    private func rearmLibraryChangeIfBumped(_ generation: Int) -> Bool {
        guard !Task.isCancelled else { return false }
        if generation != self.workGeneration {
            if self.foregroundActive || self.grantGeneration == self.workGeneration {
                self.hasPendingLibraryChange = true
            }
            return false
        }
        return self.canDeliver(generation)
    }

    private func runLibraryChangedOnce() async {
        guard self.store.document.enabled, !self.store.document.paused, self.isPaired() else { return }
        let access = self.media.photosAccess()
        guard access == .full else {
            await self.reportDeviceStatus(access: access, scanPaused: false)
            return
        }
        let generation = self.workGeneration
        let epoch = self.pairingEpoch

        let discoveryHint: DiscoveryScheduleHint
        if !self.store.document.scanComplete {
            discoveryHint = await self.attemptRecoveryFullScan(reason: "initial_scan", generation: generation)
            guard self.rearmLibraryChangeIfBumped(generation) else { return }
            if discoveryHint == .healthy || (discoveryHint.isDeferredToPeer && self.journalSummary?.state == "on") {
                let poll = await self.pollAndDeliverWantedCopiesWithSchedule(applySchedule: false)
                guard self.rearmLibraryChangeIfBumped(generation) else { return }
                self.applyForegroundSchedule(discovery: discoveryHint, poll: poll)
            } else {
                self.applyForegroundSchedule(discovery: discoveryHint, poll: .skipped)
            }
            return
        }

        if let until = self.store.document.peerDeferralUntil, self.discoveryTiming.now() < until {
            discoveryHint = .deferredToPeer(until)
        } else if self.store.document.pendingRecoveryScan {
            // Short-circuit before reading PhotoKit when a recovery scan is already pending
            // or waiting out cooldown, preventing periodic PhotoKit churn at large library sizes.
            discoveryHint = await self.attemptRecoveryFullScan(reason: "incomplete_scan", generation: generation)
        } else {
            let changes = await self.media.fetchMetadataChanges(since: self.store.document.changeToken)
            guard self.rearmLibraryChangeIfBumped(generation), self.isDocumentOwned(epoch: epoch) else { return }
            switch changes {
            case .cancelled:
                return
            case .expired(let reason):
                self.store.document.consecutiveChangeReadFailures = 0
                self.syncStore()
                self.emitDiagnostic(
                    severity: .warning,
                    message: "photos change history reset",
                    detail: "reason=\(reason)"
                )
                discoveryHint = await self.attemptRecoveryFullScan(reason: reason, generation: generation)
            case .tooLarge(let changedCount):
                self.store.document.consecutiveChangeReadFailures = 0
                self.syncStore()
                self.emitDiagnostic(
                    severity: .warning,
                    message: "photos delta exceeds change limit",
                    detail: "changed=\(changedCount) action=full_scan"
                )
                discoveryHint = await self.attemptRecoveryFullScan(reason: "delta_too_large", generation: generation)
            case .failed(let domain, let code, _):
                self.store.document.consecutiveChangeReadFailures += 1
                let streak = self.store.document.consecutiveChangeReadFailures
                let errCode = "photokit:\(domain):\(code)"
                self.lastError = errCode
                self.recordDiscoveryError(errCode)
                self.emitDiagnostic(
                    severity: .error,
                    message: "photos change check failed",
                    detail: "domain=\(domain) code=\(code) streak=\(streak)"
                )
                if streak >= self.discoveryTiming.readFailuresBeforeRescan {
                    discoveryHint = await self.attemptRecoveryFullScan(reason: "repeated_read_failure", generation: generation)
                } else {
                    discoveryHint = .retry
                }
            case .delta(let addedOrUpdated, let removedIDs, let nextToken):
                if !addedOrUpdated.isEmpty || !removedIDs.isEmpty {
                    self.emitDiagnostic(
                        severity: .info,
                        message: "photos change check",
                        detail: "added=\(addedOrUpdated.count) removed=\(removedIDs.count)"
                    )
                    do {
                        let smartAlbums = try? await self.media.fetchSmartAlbumCatalog()
                        guard self.rearmLibraryChangeIfBumped(generation), self.isDocumentOwned(epoch: epoch) else { return }
                        try await self.transport.postScanChanges(
                            PhotosScanChangesPayload(
                                addedOrUpdated: addedOrUpdated,
                                removedIDs: removedIDs,
                                smartAlbums: smartAlbums,
                                accessState: PhotosLibraryWire.accessString(access),
                                icloudWaitingCount: self.store.document.icloudWaitingCount,
                                clientOSMajor: self.currentClientOSMajor(),
                                clientPlatform: self.currentClientPlatform()
                            )
                        )
                        guard self.isDocumentOwned(epoch: epoch) else { return }
                        let sentAt = self.discoveryTiming.now()
                        self.store.document.changeToken = nextToken
                        self.store.document.lastScanAt = sentAt
                        self.store.document.lastChangeCheckAt = sentAt
                        self.store.document.lastChangeSentAt = sentAt
                        self.store.document.peerDeferralUntil = nil
                        self.clearDiscoveryErrors(clearCooldown: false)
                        self.emitDiagnostic(
                            severity: .info,
                            message: "photos changes sent",
                            detail: "added=\(addedOrUpdated.count) removed=\(removedIDs.count)"
                        )
                        discoveryHint = .healthy
                    } catch let transportError as PhotosLibraryTransportError where transportError == .httpStatus(404) {
                        self.handleTransportError(transportError, logMessage: "photos library delta sync failed")
                        return
                    } catch let transportError where self.isPayloadTooLargeError(transportError) {
                        let code = self.compactErrorCode(transportError)
                        self.emitDiagnostic(
                            severity: .warning,
                            message: "photos changes payload too large",
                            detail: "error=\(code) action=full_scan"
                        )
                        discoveryHint = await self.attemptRecoveryFullScan(reason: "http_413", generation: generation)
                    } catch let transportError as PhotosLibraryTransportError where transportError == .httpStatus(409) {
                        self.emitDiagnostic(
                            severity: .warning,
                            message: "photos journal requested full scan",
                            detail: "error=scan_restart_409 action=full_scan"
                        )
                        discoveryHint = await self.attemptRecoveryFullScan(reason: "scan_restart_409", generation: generation)
                    } catch let transportError as PhotosLibraryTransportError where transportError == .higherFidelityPeerActive {
                        await self.refreshJournalState()
                        guard self.isDocumentOwned(epoch: epoch) else { return }
                        let until = self.recordPeerDeferral(stage: "scan_changes")
                        discoveryHint = .deferredToPeer(until)
                    } catch let transportError as PhotosLibraryTransportError where transportError == .httpStatus(422) {
                        self.handleTransportError(transportError, logMessage: "photos library delta sync failed")
                        await self.refreshJournalState()
                        guard self.isDocumentOwned(epoch: epoch) else { return }
                        if self.journalSummary?.isAlbumCheckHold == true {
                            self.recordDiscoveryError("scan_changes:album_check")
                            self.emitDiagnostic(
                                severity: .error,
                                message: "photos changes stopped by album check",
                                detail: "error=album_check"
                            )
                            discoveryHint = .stopForAlbumCheck
                        } else {
                            self.recordDiscoveryError("scan_changes:http_422")
                            self.emitDiagnostic(
                                severity: .error,
                                message: "photos changes send failed",
                                detail: "error=http_422"
                            )
                            discoveryHint = .retry
                        }
                    } catch let transportError as PhotosLibraryTransportError where transportError == .httpStatus(423) {
                        self.handleTransportError(transportError, logMessage: "photos library delta sync failed")
                        guard self.isDocumentOwned(epoch: epoch) else { return }
                        self.recordDiscoveryError("scan_changes:http_423", preserveFullScanOrigin: true)
                        self.emitDiagnostic(
                            severity: .warning,
                            message: "photos changes send deferred: scan busy",
                            detail: "error=http_423"
                        )
                        discoveryHint = .retry
                    } catch {
                        self.handleTransportError(error, logMessage: "photos library delta sync failed")
                        guard self.isDocumentOwned(epoch: epoch) else { return }
                        let code = "scan_changes:\(self.compactErrorCode(error))"
                        self.recordDiscoveryError(code)
                        self.emitDiagnostic(
                            severity: .error,
                            message: "photos changes send failed",
                            detail: "error=\(code)"
                        )
                        discoveryHint = .retry
                    }
                } else {
                    let hadError = self.store.document.discoveryError != nil
                    let checkedAt = self.discoveryTiming.now()
                    if let nextToken {
                        self.store.document.changeToken = nextToken
                    }
                    self.store.document.lastChangeCheckAt = checkedAt
                    self.store.document.consecutiveChangeReadFailures = 0
                    if self.journalSummary?.substate == "scanning" && hadError {
                        // Another device's scan or an unrecorded partial scan is still active on the journal;
                        // preserve the existing error state rather than falsely claiming "up to date".
                        self.syncStore()
                        discoveryHint = .healthy
                    } else {
                        self.clearDiscoveryErrors(clearCooldown: false)
                        if hadError || !self.loggedFirstEmptyDelta {
                            self.loggedFirstEmptyDelta = true
                            photosEngineLog.notice("photos change check: no new changes (recovered=\(hadError, privacy: .public))")
                        }
                        discoveryHint = .healthy
                    }
                }
            }
        }
        guard self.rearmLibraryChangeIfBumped(generation) else { return }
        let pollSchedule = await self.pollAndDeliverWantedCopiesWithSchedule(applySchedule: false)
        guard self.rearmLibraryChangeIfBumped(generation) else { return }
        self.applyForegroundSchedule(discovery: discoveryHint, poll: pollSchedule)
    }

    /// Poll the journal's wanted list and deliver 512 px JPEGs (or `"gone"` / `"icloud_waiting"`).
    /// Returns the number of items handled (delivered, gone, or marked waiting).
    @discardableResult
    func pollAndDeliverWantedCopies() async -> Int {
        await self.pollAndDeliverWantedCopiesCore(applySchedule: true).handled
    }

    private func pollAndDeliverWantedCopiesWithSchedule(applySchedule: Bool) async -> PollSchedule {
        await self.pollAndDeliverWantedCopiesCore(applySchedule: applySchedule).schedule
    }

    private func pollAndDeliverWantedCopiesCore(applySchedule: Bool) async -> (handled: Int, schedule: PollSchedule) {
        let generation = self.workGeneration
        // A grant's pass starts with nothing more to lease. Every exit leaves it so, except the
        // two marked `leaseMore: true` below.
        let grantPass = self.grantGeneration == generation
        if grantPass {
            self.leaseMore = false
            self.grantPasses += 1
        }
        guard self.store.document.enabled, !self.store.document.paused, !self.isSyncingCopies else {
            return (0, .skipped) // leaseMore: false
        }
        guard self.canDeliver(generation) else { return (0, .skipped) } // leaseMore: false
        self.isSyncingCopies = true
        self.moreCopiesReady = false
        defer { self.isSyncingCopies = false }
        let cap = await self.refreshCapability()
        guard self.canDeliver(generation), cap == .listed else {
            if self.canDeliver(generation) && cap != .notListed {
                if applySchedule { self.scheduleRetry() }
                return (0, .retry)
            }
            return (0, .skipped)
        }
        let access = self.media.photosAccess()

        // In the foreground and in a background grant, once the journal takes photos on its
        // ordinary ingest route, copies go through the send queue like any other source.
        // Otherwise they take the copy route.
        var outboxMode: (any PhotosOutbox)?
        var leaseLimit = PhotosLibraryWire.wantedBatchLimit
        if self.foregroundActive || grantPass, let outbox = self.outbox {
            var capability = await outbox.ingestCapability()
            guard self.canDeliver(generation) else { return (0, .skipped) } // leaseMore: false
            if capability == .unknown && grantPass {
                capability = await self.awaitGrantCapability(outbox, generation: generation)
                guard self.canDeliver(generation) else { return (0, .skipped) } // leaseMore: false
            }
            switch capability {
            case .unknown:
                if grantPass {
                    // The copy route is no fallback: the journal's route is not known.
                    photosEngineLog.notice("photos grant: no answer about the ingest route; no photos asked for")
                    return (0, .skipped) // leaseMore: false
                }
                // The journal is being asked. Use short retry backoff so a transient status read
                // failure does not strand polling for a full 60 s across short relay epochs.
                if applySchedule { self.scheduleRetry() }
                return (0, .retry)
            case .notListed:
                break
            case .listed:
                guard await outbox.awaitSpoolLoaded() else {
                    photosEngineLog.notice("photos send queue not loaded in time; no photos asked for")
                    if self.canDeliver(generation), applySchedule { self.scheduleCheck(after: .seconds(60)) }
                    return (0, .idle60s) // leaseMore: false
                }
                guard self.canDeliver(generation) else { return (0, .skipped) } // leaseMore: false
                if grantPass { self.grantSawOutbox = true }
                if self.breakerTripped {
                    if !self.breakerLogged {
                        self.breakerLogged = true
                        photosEngineLog.notice("photos copies stopped; no photos asked for until the next foreground or a journal change")
                    }
                    if applySchedule { self.scheduleCheck(after: .seconds(60)) }
                    return (0, .idle60s) // leaseMore: false
                }
                let depth = await outbox.depth()
                guard self.canDeliver(generation) else { return (0, .skipped) } // leaseMore: false
                guard depth < PhotosOutboxWire.depthLimit else {
                    // The window is full: a grant asks again once it frees.
                    if grantPass { self.leaseMore = true } // leaseMore: true
                    if applySchedule { self.scheduleCheck(after: .seconds(60)) }
                    return (0, .idle60s)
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
                if self.canDeliver(generation), applySchedule { self.scheduleCheck(after: .seconds(60)) }
                return (0, .idle60s)
            }
            guard self.canDeliver(generation) else { return (0, .skipped) }
        }

        let previousICloudWaiting = self.store.document.icloudWaitingCount
        var handled = 0
        var icloudWaiting = 0
        var deferred = 0
        let response: PhotosWantedResponse
        self.lastDeliveryStep = "wanted"
        self.lastPoll = self.discoveryTiming.now()
        do {
            response = try await self.transport.fetchWanted(limit: leaseLimit)
        } catch {
            self.lastDeliveryStep = "wanted_retry"
            self.handleTransportError(error, logMessage: "photos library wanted poll failed")
            if applySchedule { self.scheduleRetry() }
            return (0, .retry)
        }
        guard self.canDeliver(generation) else { return (0, .skipped) }
        if response.paused || response.wanted.isEmpty {
            self.unavailableInPass.removeAll()
            self.lastDeliveryStep = response.paused ? "paused" : "no_available_copies"
            await self.refreshJournalState()
            if outboxMode == nil && !response.paused && (response.remaining > 0 || response.backpressured == true) {
                if applySchedule { self.scheduleRetry() }
                return (0, .retry)
            }
            if applySchedule {
                if self.store.document.discoveryError == nil && !self.store.document.pendingRecoveryScan {
                    self.retrySeconds = self.discoveryTiming.initialRetrySeconds
                }
                self.scheduleCheck(after: .seconds(60))
            }
            return (0, .idle60s)
        }
        var newUnavailable: Set<String> = []
        var interrupted = false
        var reconciledReceipt = false
        var staged = 0
        for item in response.wanted {
            guard self.canDeliver(generation) else { return (handled, .skipped) }
            if self.unavailableInPass.contains(item.assetID) { continue }
            // A copy already in the send queue is on its way; it is never exported again.
            if let outbox = self.outbox, await outbox.holds(assetID: item.assetID) {
                if outboxMode == nil { newUnavailable.insert(item.assetID) }
                continue
            }
            guard self.canDeliver(generation) else { return (handled, .skipped) }
            let edge = item.maxEdge > 0 ? item.maxEdge : PhotosLibraryWire.copyMaxEdge
            self.lastDeliveryStep = "export"
            var exportResult = await self.media.exportPhotoCopy(
                localIdentifier: item.assetID,
                cloudID: item.cloudID,
                maxEdge: edge,
                allowNetwork: false
            )
            guard self.canDeliver(generation) else { return (handled, .skipped) }
            if exportResult == .icloudWaiting && self.allowICloudDownload {
                self.lastDeliveryStep = "icloud_export"
                exportResult = await self.media.exportPhotoCopy(
                    localIdentifier: item.assetID,
                    cloudID: item.cloudID,
                    maxEdge: edge,
                    allowNetwork: true
                )
            }
            guard self.canDeliver(generation) else { return (handled, .skipped) }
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
                guard self.canDeliver(generation) else { return (handled, .skipped) }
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
                guard self.canDeliver(generation) else { return (handled, .skipped) }
                switch receipt {
                case .received, .landed:
                    let deliveredAt = self.discoveryTiming.now()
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
                guard self.canDeliver(generation) else { return (handled, .skipped) }
                self.syncStore()
            } catch {
                self.lastDeliveryStep = "upload_retry"
                interrupted = true
                self.handleTransportError(error, logMessage: "photos library copy upload failed")
                break
            }
        }
        guard self.canDeliver(generation) else { return (handled, .skipped) }
        if !interrupted { self.lastDeliveryStep = handled == 0 ? "export_retry" : "batch_complete" }
        self.store.document.icloudWaitingCount = icloudWaiting
        self.syncStore()
        if icloudWaiting != previousICloudWaiting {
            await self.reportDeviceStatus(access: access, scanPaused: false)
        }
        await self.refreshJournalState()
        guard self.canDeliver(generation) else { return (handled, .skipped) }
        if let outbox = outboxMode {
            guard !interrupted else {
                if applySchedule { self.scheduleRetry() }
                return (handled, .retry)
            }
            let depth = await outbox.depth()
            guard self.canDeliver(generation) else { return (handled, .skipped) }
            if self.store.document.discoveryError == nil && !self.store.document.pendingRecoveryScan {
                self.retrySeconds = self.discoveryTiming.initialRetrySeconds
            }
            if grantPass {
                // leaseMore: true only when this pass staged and the journal has more.
                self.leaseMore = staged > 0 && response.remaining > 0 && !self.breakerTripped
            }
            if staged > 0, response.remaining > 0, depth < PhotosOutboxWire.depthLimit, !self.breakerTripped {
                self.unavailableInPass.formUnion(newUnavailable)
                if applySchedule { self.scheduleCheck(after: .zero, copiesOnly: true) }
                return (handled, .immediateCopiesRefill)
            } else {
                self.unavailableInPass.removeAll()
                if applySchedule { self.scheduleCheck(after: .seconds(60)) }
                return (handled, .idle60s)
            }
        }
        let resolved = handled - icloudWaiting - deferred
        // A newer journal rotates unavailable photos behind untried ones. Keep
        // using this grant while the pages change. An older journal can return
        // the same unavailable items immediately, so wait before exporting those again.
        self.unavailableInPass.formUnion(newUnavailable)
        let canAdvance = response.remaining > 0 && (resolved > 0 || !newUnavailable.isEmpty)
        if interrupted || (!canAdvance && (resolved == 0 || resolved < response.wanted.count)) {
            if applySchedule { self.scheduleRetry() }
            return (handled, .retry)
        } else {
            if self.store.document.discoveryError == nil && !self.store.document.pendingRecoveryScan {
                self.retrySeconds = self.discoveryTiming.initialRetrySeconds
            }
            self.moreCopiesReady = canAdvance
            if !canAdvance { self.unavailableInPass.removeAll() }
            if canAdvance {
                if applySchedule { self.scheduleCheck(after: .zero, copiesOnly: true) }
                return (handled, .immediateCopiesRefill)
            }
            if applySchedule { self.scheduleCheck(after: .seconds(60)) }
            return (handled, .idle60s)
        }
    }

    /// Run one foreground/background sync pass: incremental scan (or bounded full scan if
    /// needed) followed by wanted-list polling.
    func syncOnce(inlineChanges: Bool = false) async {
        guard self.store.document.enabled, !self.store.document.paused, self.isPaired() else { return }
        await self.syncLibraryChanges(inline: inlineChanges)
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
            self.clearDiscoveryErrors(clearCooldown: true)
        } catch {}
    }
}

@MainActor
private final class ScanAttemptState {
    var enumeratedLocally = false
    var scanStartedOnJournal = false
    var batchesUploaded = 0
}
