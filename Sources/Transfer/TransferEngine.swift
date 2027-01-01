// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import SolstonePhotosCore

nonisolated private let transferLog = Logger(subsystem: "app.solstone.swift", category: "transfer")

nonisolated enum TransferBodyPayload: Sendable {
    case inMemory(Data)
    case streamed(TransferStreamedBody)
}

typealias TransferBodyBuilder = @Sendable (TransferStoredItem, TransferSpool) async throws -> TransferBodyPayload
typealias TransferDeliveredHook = @Sendable (TransferManifest, TransferSuccessKind) async throws -> Void
typealias ObsidianAcknowledgementCommit = @Sendable (TransferManifest, TransferSuccessKind, TransferResolvedEndpoint) async throws -> Void
typealias TransferAttentionHook = @Sendable (TransferManifest) async -> Void

nonisolated private struct TransferDispatchLogState: Equatable, Sendable {
    var decision: TransferDispatchDecision
    var conditions: TransferDispatchConditions
    var mode: TransferPacingMode
}

nonisolated private struct TransferDispatchAssessment: Sendable {
    var decision: TransferDispatchDecision
    var logState: TransferDispatchLogState?
}

nonisolated private func transferPacingModeString(_ mode: TransferPacingMode) -> String {
    switch mode {
    case .normal:
        "normal"
    case .finishSyncing:
        "finishSyncing"
    }
}

nonisolated private func transferDispatchDelayString(_ duration: Duration) -> String {
    let components = duration.components
    let seconds = Double(components.seconds) + (Double(components.attoseconds) / 1_000_000_000_000_000_000)
    return String(format: "%.3fs", seconds)
}

nonisolated enum TransferBodyBuildError: Error, Equatable, Sendable {
    case missingObserverMetadata
    case missingPayload(String)
    case malformedManifest(String)
    case saveRequestUnsupported
}

nonisolated enum TransferPriorityBand: Int, CaseIterable, Sendable {
    case fresh = 0
    case high = 1
    case normal = 2
    case low = 3
}

/// Decides, item by item, whether an item may go to an endpoint now. An item it turns away
/// just waits: the engine is not held, so every other source's items keep moving. The gate is
/// asked when an item is chosen and again just before it is sent.
nonisolated protocol TransferSourceGate: Sendable {
    func admits(manifest: TransferManifest, endpoint: TransferResolvedEndpoint) async -> Bool
}

nonisolated enum TransferEnqueueIfAbsentOutcome: Equatable, Sendable {
    case enqueued
    case alreadyPresent
}

nonisolated enum TransferEnqueueIfAbsentError: Error, Equatable, Sendable {
    case unverifiedOwnership(TransferOwnershipVerdict)
}

nonisolated struct TransferImportReviewCandidate: Equatable, Sendable {
    let itemID: UUID
    let importID: String
    let savedInstanceID: String
    let filename: String
}

nonisolated enum DefaultTransferBodyBuilder {
    static func build(item: TransferStoredItem, spool: TransferSpool) throws -> TransferBodyPayload {
        switch item.manifest.endpoint.destinationKind {
        case .glow: throw TransferBodyBuildError.saveRequestUnsupported
        case .observerIngest:
            guard let ingest = item.manifest.observerIngest else {
                throw TransferBodyBuildError.missingObserverMetadata
            }
            var parts: [ObserverIngestMultipartPart] = []
            for part in item.manifest.payloadParts {
                do {
                    guard try spool.existingPayloadURL(for: part, in: item) != nil else {
                        if part.requiredForDispatch {
                            throw TransferBodyBuildError.missingPayload(part.filename)
                        }
                        continue
                    }
                    let data = try spool.payloadData(for: part, in: item)
                    parts.append(ObserverIngestMultipartPart(
                        filename: part.filename,
                        contentType: part.contentType,
                        data: data
                    ))
                } catch {
                    if part.requiredForDispatch {
                        throw TransferBodyBuildError.missingPayload(part.filename)
                    }
                    throw error
                }
            }
            return .inMemory(try ObserverIngestMultipartBody.build(payload: ObserverIngestMultipartPayload(
                boundary: TransferTransport.boundary(for: item.manifest.itemID),
                day: ingest.day,
                segment: ingest.segment,
                source: item.manifest.source,
                platform: ingest.platform,
                startedAt: ingest.startedAt,
                durationS: ingest.durationS,
                sources: ingest.sources,
                chunkIndex: ingest.chunkIndex,
                sessionID: ingest.sessionID,
                modeRawValue: ingest.modeRawValue,
                segmentID: ingest.segmentID,
                batteryLevel: ingest.batteryLevel,
                batteryState: ingest.batteryState,
                lowPowerMode: ingest.lowPowerMode,
                powerSampledAt: ingest.powerSampledAt,
                parts: parts,
                tz: ingest.tz,
                utcOffsetSeconds: ingest.utcOffsetSeconds,
                screenshot: ingest.screenshot,
                photo: ingest.photo
            )))
        case .saveThenStart:
            if item.manifest.saveThenStart?.phase == .startPending {
                guard let savedPath = item.manifest.saveThenStart?.savedPath, !savedPath.isEmpty,
                      let savedTimestamp = item.manifest.saveThenStart?.savedTimestamp, !savedTimestamp.isEmpty
                else {
                    throw TransferBodyBuildError.malformedManifest(AppStrings.ios_transfer_missingsaveresult())
                }
                let body = TransferStartRequestBody(
                    path: savedPath,
                    timestamp: savedTimestamp
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                return .inMemory(try encoder.encode(body))
            }
            throw TransferBodyBuildError.saveRequestUnsupported
        }
    }
}

nonisolated private struct TransferStartRequestBody: Encodable {
    let path: String
    let timestamp: String
}

nonisolated struct TransferByteSample: Codable, Equatable, Sendable {
    var bytes: Int
    var at: Date
}

nonisolated struct TransferByteWindow: Codable, Equatable, Sendable {
    static let windowSeconds: TimeInterval = 15
    static let maxEntries = 256

    private var samples: [TransferByteSample] = []

    var isEmpty: Bool {
        self.samples.isEmpty
    }

    mutating func noteDelivered(bytes: Int, at: Date) {
        guard bytes > 0 else { return }
        self.samples.append(TransferByteSample(bytes: bytes, at: at))
        self.prune(now: at)
    }

    func bytesPerSecond(now: Date) -> Double {
        let threshold = now.addingTimeInterval(-Self.windowSeconds)
        let total = self.samples.reduce(0) { total, sample in
            sample.at > threshold ? total + sample.bytes : total
        }
        return Double(total) / Self.windowSeconds
    }

    func pruned(now: Date) -> TransferByteWindow {
        var copy = self
        copy.prune(now: now)
        return copy
    }

    private mutating func prune(now: Date) {
        let threshold = now.addingTimeInterval(-Self.windowSeconds)
        self.samples.removeAll { $0.at <= threshold }
        if self.samples.count > Self.maxEntries {
            self.samples.removeFirst(self.samples.count - Self.maxEntries)
        }
    }
}

nonisolated struct TransferSourceRuntimeState: Equatable, Sendable {
    static let maxEntries = 256

    var counters = TransferCounters.empty
    var lastDeliveredAt: Date?
    var lastErrorDetail: String?
    var lastErrorAt: Date?
    var recentErrorTimes: [Date] = []
    var byteWindow = TransferByteWindow()

    mutating func noteError(detail: String, at: Date) {
        self.lastErrorDetail = detail
        self.lastErrorAt = at
        self.recentErrorTimes.append(at)
        if self.recentErrorTimes.count > Self.maxEntries {
            self.recentErrorTimes.removeFirst(self.recentErrorTimes.count - Self.maxEntries)
        }
    }

    mutating func noteDelivered(bytes: Int, at: Date) {
        self.lastDeliveredAt = at
        // An error at or before a delivery is never recent again.
        self.recentErrorTimes.removeAll { $0 <= at }
        self.byteWindow.noteDelivered(bytes: bytes, at: at)
    }

    func snapshot(now: Date) -> TransferSourceStatusSnapshot {
        TransferSourceStatusSnapshot(
            queuedCount: self.counters.queuedCount,
            attentionCount: self.counters.attentionCount,
            inFlightCount: self.counters.inFlightCount,
            deliveredCount: self.counters.deliveredCount,
            droppedCount: self.counters.droppedCount,
            lastDeliveredAt: self.lastDeliveredAt,
            lastErrorDetail: self.lastErrorDetail,
            recentErrorCount: self.recentErrorTimes.count,
            bytesPerSecond: self.byteWindow.bytesPerSecond(now: now),
            lastErrorAt: self.lastErrorAt,
            errorTimesSinceDelivery: self.recentErrorTimes
        )
    }
}

actor TransferEngine {
    let spool: TransferSpool
    let transport: TransferTransport
    let endpointResolver: any TransferEndpointResolver
    let pacer: TransferPacer
    let clock: any TransferClock
    private let diagnosticsSink: TransferDiagnosticSink
    private let statusMirror: TransferStatusMirror?
    private let conditions: (any TransferConditionsProviding)?
    private let dispatchPolicy: TransferDispatchPolicy
    /// Global dispatch cap across all sources. Share, mobile-segment, and
    /// watch items draw from the same in-flight budget; this is not a
    /// per-source concurrency limit. When live dispatch conditions are present,
    /// the dispatch policy owns the effective cap and this value is ignored.
    private let maxConcurrent: Int
    private let bodyBuilder: TransferBodyBuilder
    private let heardReporter: ConnectionHeardReporter
    let sourceGate: (any TransferSourceGate)?
    let resumableImportProbe: (any ResumableImportCapabilityProbing)?
    let resumableRetryLadder: ResumableRetryLadder
    let deviceNoun: String
    /// This app's build, recorded with a settled refusal. `nil` when not known.
    private let appBuild: String?
    /// The journal's last known version, recorded with a settled refusal. An unknown value
    /// never replaces a known one.
    var journalVersion: String?
    /// The pairing the spool last followed, read at launch and kept current, so the pairing a
    /// refusal was made under is known even before a connection names its own.
    private var followedPairingIdentity: String?

    private(set) var queuedItems: [UUID: TransferStoredItem] = [:]
    private var queuedByteCountByItemID: [UUID: Int64] = [:]
    private var attentionItems: [UUID: TransferStoredItem] = [:]
    var inFlight: Set<UUID> = []
    private var inFlightSourceKeys: [UUID: String] = [:]
    private var inFlightAttemptTokenByItemID: [UUID: UUID] = [:]
    private var inFlightBytesSentByItemID: [UUID: Int64] = [:]
    var droppedItemIDs: Set<UUID> = []
    /// Items the owner has asked to drop and can still take back. None of them is sent.
    private(set) var heldForDropIDs: Set<UUID> = []
    /// What the journal has taken since this launch.
    private var deliveredItemIDs: Set<UUID> = []
    /// Watch glows the journal has just taken. Their manifests stop naming the watch then.
    private var receivedWatchGlowIDs: Set<UUID> = []
    private var attemptWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var conflictedItemIDs: Set<UUID> = []
    var attemptCountByItemID: [UUID: Int] = [:]
    var firstAttemptAtByItemID: [UUID: Date] = [:]
    var resumableUploadTasks: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    var resumableTaskEndpointByItemID: [UUID: TransferResolvedEndpoint] = [:]
    var resumableRetryAttemptByItemID: [UUID: Int] = [:]
    var resumableResumingItemIDs: Set<UUID> = []
    var advertisedResumableThresholdBytes: Int64 = ResumableImportDefaults.thresholdBytes
    var uploadProgressObserver: (@Sendable () async -> Void)?
    private var statusSnapshotSequence: UInt64 = 0
    private var attentionRetryArmed = false
    private var connectedPairingIdentity: String?
    private var sourceCursorByBand: [TransferPriorityBand: Int] = [:]
    private var retrySleepTask: Task<Void, Never>?
    /// Set while the port was looked at and isn't the app's.
    private var portHoldTask: Task<Void, Never>?
    private var portRefusals = 0
    var paused = false
    private var pacingMode: TransferPacingMode = .normal
    var policyPaused = false
    private var endpointHeld = false
    var authHeldSources: Set<String> = []
    var counters = TransferCounters.empty
    var sourceStates: [String: TransferSourceRuntimeState] = [:]
    var aggregateByteWindow = TransferByteWindow()
    typealias GlowCapability = @Sendable (Int) async -> Bool?
    private nonisolated static func liveGlowProbe() -> GlowCapability? {
        guard GlowFeature.enabled else { return nil }
        return { port in
            let report = await AuthenticatedHomeClient().fetchStatusReport(localPort: port, strictGlow: true)
            guard case .read = report else { return nil }
            return report.lists("glow")
        }
    }
    private nonisolated static func liveWatchGlowProbe() -> GlowCapability? {
        guard GlowFeature.enabled else { return nil }
        return { port in
            let report = await AuthenticatedHomeClient().fetchStatusReport(localPort: port, strictGlow: true)
            guard case .read = report else { return nil }
            return report.lists("glow") && report.lists("glow_watch")
        }
    }
    private nonisolated static func liveOpusGlowProbe() -> GlowCapability? {
        guard GlowFeature.enabled else { return nil }
        return { port in
            let report = await AuthenticatedHomeClient().fetchStatusReport(localPort: port, strictGlow: true)
            guard case .read = report else { return nil }
            return report.lists("glow") && report.lists("glow_watch") && report.lists("glow_opus")
        }
    }
    private let glowCapability: GlowCapability?
    private let watchGlowCapability: GlowCapability?
    private let opusGlowCapability: GlowCapability?
    private let glowWithdrawn: @MainActor @Sendable (TransferDispatchOwner) async -> Void
    private let journalDeliveries: JournalDeliveryRecord?
    private var deliveredHooks: [String: TransferDeliveredHook] = [:]
    private var obsidianAcknowledgementCommit: ObsidianAcknowledgementCommit?
    private var screenshotCheck: (@Sendable (TransferManifest) async -> ScreenshotsAdmission?)?

    func registerScreenshotCheck(_ check: @escaping @Sendable (TransferManifest) async -> ScreenshotsAdmission?) {
        self.screenshotCheck = check
    }

    private var attentionHooks: [String: TransferAttentionHook] = [:]
    private var requeuedHooks: [String: TransferAttentionHook] = [:]
    private var workPassScheduled = false
    private var workPassRunning = false
    /// When the last look at the queue began. What came due since then hasn't been looked at.
    private var workPassStartedAt = Date.distantFuture
    private var dispatchSuspendedForLaunch = true
    private var initializedForLaunch = false
    private var legacyRepairTask: Task<Void, Never>?
    private let audioInspector: PhoneAudioInspector
    private let statusCoalescingDelay: Duration
    private var legacyAudioIssues: [UUID: (item: TransferStoredItem, issue: TransferSegmentRepair.AudioIssue)] = [:]
    var lastEventSummary: String?
    private var lastLoggedDispatchDecision: TransferDispatchLogState?
    var hasPendingStatusUpdate = false
    private var statusUpdateTask: Task<Void, Never>?
    private var statusUpdateApplying = false

    init(
        spool: TransferSpool,
        transport: TransferTransport,
        endpointResolver: any TransferEndpointResolver,
        pacer: TransferPacer = TransferPacer(),
        clock: any TransferClock = LiveTransferClock(),
        diagnosticsSink: @escaping TransferDiagnosticSink = { _ in },
        statusMirror: TransferStatusMirror? = nil,
        conditions: (any TransferConditionsProviding)? = nil,
        dispatchPolicy: TransferDispatchPolicy = TransferDispatchPolicy(),
        maxConcurrent: Int = 3,
        bodyBuilder: @escaping TransferBodyBuilder = DefaultTransferBodyBuilder.build,
        heardReporter: ConnectionHeardReporter = ConnectionHeardReporter(),
        sourceGate: (any TransferSourceGate)? = nil,
        resumableImportProbe: (any ResumableImportCapabilityProbing)? = nil,
        resumableRetryLadder: ResumableRetryLadder = ResumableRetryLadder(),
        deviceNoun: String = "iphone",
        appBuild: String? = nil,
        journalVersion: String? = nil,
        glowCapability: GlowCapability? = TransferEngine.liveGlowProbe(),
        watchGlowCapability: GlowCapability? = TransferEngine.liveWatchGlowProbe(),
        opusGlowCapability: GlowCapability? = TransferEngine.liveOpusGlowProbe(),
        glowWithdrawn: @escaping @MainActor @Sendable (TransferDispatchOwner) async -> Void = { _ in },
        journalDeliveries: JournalDeliveryRecord? = nil,
        audioInspector: PhoneAudioInspector = .live,
        statusCoalescingDelay: Duration = .milliseconds(250)
    ) {
        self.spool = spool
        self.transport = transport
        self.endpointResolver = endpointResolver
        self.pacer = pacer
        self.clock = clock
        self.diagnosticsSink = diagnosticsSink
        self.statusMirror = statusMirror
        self.conditions = conditions
        self.dispatchPolicy = dispatchPolicy
        self.maxConcurrent = max(1, maxConcurrent)
        self.bodyBuilder = bodyBuilder
        self.heardReporter = heardReporter
        self.sourceGate = sourceGate
        self.resumableImportProbe = resumableImportProbe
        self.resumableRetryLadder = resumableRetryLadder
        self.deviceNoun = deviceNoun
        self.appBuild = appBuild.flatMap { $0.isEmpty ? nil : $0 }
        self.journalVersion = TransferRefusalConditions.normalizedJournalVersion(journalVersion)
        self.glowCapability = glowCapability
        self.watchGlowCapability = watchGlowCapability
        self.opusGlowCapability = opusGlowCapability
        self.glowWithdrawn = glowWithdrawn
        self.journalDeliveries = journalDeliveries
        self.audioInspector = audioInspector
        self.statusCoalescingDelay = statusCoalescingDelay
    }

    func setUploadProgressObserver(_ observer: (@Sendable () async -> Void)?) {
        self.uploadProgressObserver = observer
    }

    func notifyUploadProgressObserver() async {
        guard let observer = self.uploadProgressObserver else { return }
        await observer()
    }

    func setQueuedItem(_ item: TransferStoredItem) {
        let itemID = item.manifest.itemID
        let previousParts = self.queuedItems[itemID]?.manifest.payloadParts
        self.queuedItems[itemID] = item
        if previousParts != item.manifest.payloadParts || self.queuedByteCountByItemID[itemID] == nil {
            self.queuedByteCountByItemID[itemID] = Int64(max(0, self.deliveredByteCount(for: item)))
        }
    }

    @discardableResult
    func removeQueuedItem(id itemID: UUID) -> TransferStoredItem? {
        self.queuedByteCountByItemID.removeValue(forKey: itemID)
        return self.queuedItems.removeValue(forKey: itemID)
    }

    private func replaceAllQueuedItems(_ items: [TransferStoredItem]) {
        self.queuedItems.removeAll(keepingCapacity: true)
        self.queuedByteCountByItemID.removeAll(keepingCapacity: true)
        for item in items {
            self.setQueuedItem(item)
        }
    }

    func activeAttemptToken(for itemID: UUID) -> UUID? {
        self.inFlightAttemptTokenByItemID[itemID]
    }

    func noteInFlightBytesSent(itemID: UUID, attemptToken: UUID, bytesSent: Int64) async {
        guard self.inFlight.contains(itemID),
              self.inFlightAttemptTokenByItemID[itemID] == attemptToken,
              let total = self.queuedByteCountByItemID[itemID],
              total > 0
        else {
            return
        }
        let clamped = min(max(Int64(0), bytesSent), total)
        let existing = self.inFlightBytesSentByItemID[itemID] ?? 0
        guard clamped > existing else { return }
        self.inFlightBytesSentByItemID[itemID] = clamped
        self.scheduleStatusUpdate(summary: nil)
    }

    func initialize() throws {
        guard !self.initializedForLaunch else { return }
        let snapshot = try self.spool.initialize(now: self.clock.wallNow())
        self.replaceAllQueuedItems(snapshot.queued)
        self.attentionItems = Dictionary(uniqueKeysWithValues: snapshot.attention.map { ($0.manifest.itemID, $0) })
        self.inFlight = []
        self.inFlightSourceKeys = [:]
        self.inFlightAttemptTokenByItemID = [:]
        self.inFlightBytesSentByItemID = [:]
        self.droppedItemIDs = []
        self.conflictedItemIDs = snapshot.conflictedItemIDs
        self.attemptCountByItemID = [:]
        self.firstAttemptAtByItemID = [:]
        self.aggregateByteWindow = TransferByteWindow()
        self.counters = TransferCounters(
            queuedCount: snapshot.queued.count,
            attentionCount: snapshot.attention.count,
            inFlightCount: 0,
            deliveredCount: 0,
            droppedCount: 0
        )
        self.sourceStates = [:]
        for item in snapshot.queued {
            self.updateSourceState(item.manifest.sourceKey) { state in
                state.counters.queuedCount += 1
            }
        }
        for item in snapshot.attention {
            self.updateSourceState(item.manifest.sourceKey) { state in
                state.counters.attentionCount += 1
            }
        }
        for move in snapshot.recoveryMoves {
            self.emit(
                item: move.item,
                previousState: .queued,
                nextState: .attention,
                outcome: .needsAttention,
                attempt: 0,
                detail: TransferAttentionReason.exportedDetail(move.detail, reason: move.reason, journalReasonCode: nil)
            )
            transferLog.notice("transfer recovery needs attention \(move.item.manifest.itemID.uuidString, privacy: .public)")
        }
        for diagnostic in snapshot.recoveryDiagnostics {
            self.emitRecoveryDiagnostic(diagnostic)
        }
        self.scheduleStatusUpdate(summary: "queued")
        self.followedPairingIdentity = self.spool.followedPairing()
        self.initializedForLaunch = true
        self.finishDropsAskedBefore()
        self.followPairingIfChanged()
    }

    /// Whether this launch has read the spool, so what it holds is known.
    var isInitializedForLaunch: Bool {
        self.initializedForLaunch
    }

    /// Whether this launch lets the queue send: false until `enableDispatch()` has finished.
    var isDispatchEnabled: Bool {
        !self.dispatchSuspendedForLaunch
    }

    func enableDispatch() async {
        guard self.initializedForLaunch, self.dispatchSuspendedForLaunch else { return }
        await self.retireRemovedInJournalItems()
        if self.legacyRepairTask == nil {
            self.legacyRepairTask = Task { await self.repairDatePrefixedAudioNames() }
        }
        await self.legacyRepairTask?.value
        self.legacyRepairTask = nil
        guard self.dispatchSuspendedForLaunch else { return }
        self.dispatchSuspendedForLaunch = false
        // The coalesced update can still be asleep. Publish the actual queue before claiming a known count.
        await self.statusMirror?.didStartQueue(self.snapshot())
        self.scheduleWork()
    }

    func start() async throws {
        try self.initialize()
        await self.enableDispatch()
    }

    /// Attention reason earlier builds stored when the journal answered `segment_removed`.
    static let removedInJournalReason = "removed_in_journal"
    static let removedInJournalDetail = AppStrings.ios_transfer_removedinjournaldetail()

    /// Earlier builds kept a segment the journal answered `segment_removed` in attention, with
    /// its payload. That answer is confirmation, so on launch each such item goes the way a
    /// delivered one does: its spool copy is removed and its source's delivered hook runs, which
    /// clears the producer's own copy. Runs after producer recovery, so every hook is registered,
    /// and before dispatch. Only that exact reason is touched; every other attention item stays.
    /// An item whose removal fails stays in attention and is retried on the next launch.
    private func retireRemovedInJournalItems() async {
        let items = self.attentionItems.values
            .filter { $0.manifest.attention?.reason == Self.removedInJournalReason }
            .sorted(by: self.itemSort)
        for item in items {
            let itemID = item.manifest.itemID
            do {
                try self.spool.removeCommittedItem(item)
            } catch {
                transferLog.error(
                    "transfer removed-in-journal item stays held \(itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
                )
                continue
            }
            self.attentionItems.removeValue(forKey: itemID)
            self.counters.attentionCount -= 1
            self.updateSourceState(item.manifest.sourceKey) { state in
                state.counters.attentionCount -= 1
            }
            self.emit(
                item: item,
                previousState: .attention,
                nextState: .delivered,
                outcome: .delivered,
                attempt: 0,
                detail: Self.removedInJournalDetail
            )
            transferLog.notice("transfer removed-in-journal item retired \(itemID.uuidString, privacy: .public)")
            if let hook = self.deliveredHooks[item.manifest.sourceKey] {
                do {
                    try await hook(item.manifest, .removedInJournal)
                } catch {
                    self.diagnosticsSink(TransferDiagnosticEvent(
                        source: item.manifest.sourceKey,
                        itemID: itemID,
                        previousState: .delivered,
                        nextState: .delivered,
                        outcome: .hookFailed,
                        attempt: 0,
                        shortDetail: AppStrings.ios_transfer_hookfailed(),
                        at: self.clock.wallNow()
                    ))
                }
            }
        }
        if !items.isEmpty {
            self.scheduleStatusUpdate(summary: self.lastEventSummary)
        }
    }

    /// Producer recovery finishes before dispatch enablement. Inspect only exact legacy
    /// candidates, including ones admitted while another candidate's inspection suspended us.
    private func repairDatePrefixedAudioNames() async {
        var inspected: Set<UUID> = []
        while let candidate = (Array(self.queuedItems.values) + Array(self.attentionItems.values))
            .first(where: { item in
                guard !inspected.contains(item.manifest.itemID),
                      !self.conflictedItemIDs.contains(item.manifest.itemID),
                      let ingest = item.manifest.observerIngest,
                      case .needsAudioInspection = TransferSegmentRepair.verdict(for: ingest)
                else { return false }
                return true
            }) {
            let itemID = candidate.manifest.itemID
            inspected.insert(itemID)
            let issue = await self.inspectAndRepairDatePrefixedItem(candidate)
            // A drop or re-admission during inspection must not leave a stale diagnostic.
            if let issue, self.currentLegacyItem(itemID) == candidate {
                self.legacyAudioIssues[itemID] = (candidate, issue)
            } else {
                self.legacyAudioIssues.removeValue(forKey: itemID)
            }
        }
    }

    private func currentLegacyItem(_ itemID: UUID) -> TransferStoredItem? {
        guard !self.droppedItemIDs.contains(itemID), !self.conflictedItemIDs.contains(itemID),
              !self.inFlight.contains(itemID) else { return nil }
        return self.queuedItems[itemID] ?? self.attentionItems[itemID]
    }

    /// Keep destinations independent of payload names. The verdict checks the day and clock.
    private func heldAudioName(_ manifest: TransferManifest) -> String? {
        guard manifest.sourceKey == ObserverAudioTransferSource.mobileSegment,
              !conflictedItemIDs.contains(manifest.itemID), !droppedItemIDs.contains(manifest.itemID),
              let ingest = manifest.observerIngest,
              case .needsAudioInspection(let clock) = TransferSegmentRepair.verdict(for: ingest),
              manifest.payloadParts.contains(where: { $0.kind == .audio })
        else { return nil }
        return "\(ingest.day)-\(clock)"
    }

    func hasHeldPhoneAudio() -> Bool {
        queuedItems.values.contains { heldAudioName($0.manifest) != nil }
            || attentionItems.values.contains { heldAudioName($0.manifest) != nil }
    }

    func heldPhoneAudio() -> [TransferStoredItem] {
        (Array(queuedItems.values) + Array(attentionItems.values))
            .filter { heldAudioName($0.manifest) != nil }
            .sorted { $0.manifest.itemID.uuidString < $1.manifest.itemID.uuidString }
    }

    /// One clone per actor turn. Delivery can proceed while the ZIP writer reads the clone.
    func stageHeldAudio(_ snapshot: TransferStoredItem, order: Int, in directory: URL) throws -> URL {
        // A retry can move the same recording between directories. Disk also
        // rounds retry timestamps to seconds. Fence on the recording's identity.
        let manifest = snapshot.manifest
        let identity = Self.legacyInspectionIdentity(manifest)
        let audio = manifest.payloadParts.filter { $0.kind == .audio }
        guard let name = heldAudioName(manifest),
              let item = queuedItems[manifest.itemID] ?? attentionItems[manifest.itemID],
              Self.legacyInspectionIdentity(item.manifest) == identity,
              try Self.legacyInspectionIdentity(spool.readManifest(in: item.directoryURL)) == identity,
              audio.count == 1,
              let source = try spool.existingPayloadURL(for: audio[0], in: item),
              source.resolvingSymlinksInPath() == item.directoryURL.resolvingSymlinksInPath()
                  .appendingPathComponent(audio[0].relativePath, isDirectory: false),
              try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw CocoaError(.fileReadNoSuchFile) }
        let clone = directory.appendingPathComponent("\(name)-\(order).m4a")
        try FileManager.default.copyItem(at: source, to: clone)
        return clone
    }

    private func inspectAndRepairDatePrefixedItem(_ item: TransferStoredItem) async -> TransferSegmentRepair.AudioIssue? {
        guard let ingest = item.manifest.observerIngest,
              case .needsAudioInspection(let clock) = TransferSegmentRepair.verdict(for: ingest)
        else { return nil }
        guard let storedLength = TransferSegmentRepair.verifiedDurationSuffix(ingest.durationS) else { return .stored }
        let audio = item.manifest.payloadParts.filter { $0.kind == .audio }
        guard audio.count == 1,
              let url = try? self.spool.existingPayloadURL(for: audio[0], in: item)
        else { return .missingAudio }
        let result = await self.audioInspector.inspect(url)
        guard self.currentLegacyItem(item.manifest.itemID) == item,
              (try? self.spool.readManifest(in: item.directoryURL)) == item.manifest
        else { return nil }
        if case .missingDuration(let frames) = result {
            guard let frames, frames >= 0 else { return .invalidDuration }
            return frames == 0 ? .empty : .frames
        }
        guard case .duration(let seconds, let format) = result else { return .unreadableAudio }
        guard let measuredLength = TransferSegmentRepair.verifiedDurationSuffix(seconds) else { return .invalidDuration }
        guard measuredLength == storedLength else {
            return format?.mismatch(stored: ingest.durationS) ?? .durationMismatch
        }
        guard let repaired = self.spool.rewriteSegmentName(
            of: item, to: "\(clock)_\(measuredLength)", form: "date-prefixed", now: self.clock.wallNow()
        ) else { return .writeFailure }
        if self.queuedItems[item.manifest.itemID] == item {
            self.setQueuedItem(repaired)
        } else if self.attentionItems[item.manifest.itemID] == item {
            self.attentionItems[item.manifest.itemID] = repaired
        }
        return nil
    }

    /// Declare only parts that physically exist at enqueue time. A part that is
    /// optional by nature, such as a location file that may not exist for a
    /// given segment, is omitted from `payloadParts` for that item; it is never
    /// declared-and-missing. `requiredForDispatch` governs only what happens if
    /// a declared part's file disappears after commit: `true` blocks dispatch
    /// and moves the item to attention, `false` lets delivery proceed with that
    /// part omitted.
    @discardableResult
    func enqueue(manifest: TransferManifest, payloads: [String: Data]) throws -> UUID {
        try self.commitStagedResult(self.spool.stage(manifest: manifest, payloads: payloads))
            .manifest.itemID
    }

    /// Stages a complete manifest before moving file-owned payloads, then commits
    /// the item. In-memory payload staging intentionally retains its older order.
    ///
    /// Moves producer-owned payload files into staging without a full-file
    /// `Data` read, then commits the staged item. On success the producer's
    /// files are gone from their original URLs. If staging fails before any
    /// producer file is consumed (`consumedPartIDs.isEmpty`), the unpopulated
    /// staging directory is removed immediately so a retry is not blocked by
    /// `.stagingOnly`. On partial failure after at least one producer file has
    /// been moved (`!consumedPartIDs.isEmpty`),
    /// `TransferSpoolError.partialFileMove` names the parts already consumed;
    /// those producer files are gone, remaining producer files are untouched,
    /// and the partial staging directory is kept for salvage on the next
    /// `TransferSpool.initialize()`.
    ///
    /// Declare only parts that physically exist at enqueue time. A part that is
    /// optional by nature, such as a location file that may not exist for a
    /// given segment, is omitted from `payloadParts` for that item; it is never
    /// declared-and-missing. `requiredForDispatch` governs only what happens if
    /// a declared part's file disappears after commit: `true` blocks dispatch
    /// and moves the item to attention, `false` lets delivery proceed with that
    /// part omitted.
    @discardableResult
    func enqueue(manifest: TransferManifest, payloadFileURLs: [String: URL]) throws -> UUID {
        try self.spool.requireNew(manifest.itemID)
        return try self.commitStagedResult(self.spool.stage(manifest: manifest, payloadFileURLs: payloadFileURLs))
            .manifest.itemID
    }

    /// Atomically adopts a producer item unless this engine already owns the
    /// manifest's durable item ID. The actor boundary keeps simultaneous
    /// producer recovery paths from staging twins for one logical item.
    func enqueueIfAbsent(
        manifest: TransferManifest,
        equivalentObserverSegmentID: UUID? = nil,
        payloadFileURLs: [String: URL]
    ) async throws -> TransferEnqueueIfAbsentOutcome {
        switch self.spool.ownerRemoval(of: manifest, payloadFileURLs: payloadFileURLs) {
        case .notRemoved:
            break
        case .removed:
            // The source is handing over its own copy of something the owner removed. It may let go of that copy.
            await self.flushStatusUpdate()
            return .alreadyPresent
        case .otherContentRemoved:
            throw TransferEnqueueIfAbsentError.unverifiedOwnership(.conflict(.payloadMismatch))
        case .unreadable:
            throw TransferEnqueueIfAbsentError.unverifiedOwnership(.conflict(.payloadUnreadable))
        }
        let ownership = try self.verifyEquivalentOwnership(
            expectedManifest: manifest,
            equivalentObserverSegmentID: equivalentObserverSegmentID,
            expectedPayloadSourceURLs: payloadFileURLs
        )
        switch ownership {
        case .ownedInQueued, .ownedInAttention:
            await self.flushStatusUpdate()
            return .alreadyPresent
        case .notFound, .salvageOnly:
            break
        case .conflict, .stagingOnly:
            throw TransferEnqueueIfAbsentError.unverifiedOwnership(ownership)
        }
        _ = try self.commitStagedResult(
            self.spool.stage(
                manifest: manifest,
                payloadFileURLs: payloadFileURLs
            ),
            scheduleWorkImmediately: false
        )
        await self.flushStatusUpdate()
        self.scheduleWork()
        return .enqueued
    }

    func verifyEquivalentOwnership(
        expectedManifest: TransferManifest,
        equivalentObserverSegmentID: UUID?,
        expectedPayloadSourceURLs: [String: URL]
    ) throws -> TransferOwnershipVerdict {
        var candidateIDs = [expectedManifest.itemID]
        if let equivalentObserverSegmentID {
            let alternatives = self.queuedItems.values
                .map(\.manifest)
                + self.attentionItems.values.map(\.manifest)
            candidateIDs.append(contentsOf: alternatives
                .filter { candidate in
                    candidate.itemID != expectedManifest.itemID
                        && candidate.sourceKey == expectedManifest.sourceKey
                        && candidate.observerIngest?.segmentID == equivalentObserverSegmentID
                }
                .map(\.itemID)
                .sorted { $0.uuidString < $1.uuidString })
        }

        for candidateID in candidateIDs {
            var candidateExpectation = expectedManifest
            candidateExpectation.itemID = candidateID
            let verdict = try self.spool.verifyOwnership(
                expectedManifest: candidateExpectation,
                expectedPayloadSourceURLs: expectedPayloadSourceURLs
            )
            switch verdict {
            case .notFound:
                continue
            case .conflict(.ownerConflict):
                self.conflictedItemIDs.insert(candidateID)
                return verdict
            case .conflict:
                return verdict
            case .ownedInQueued, .ownedInAttention, .stagingOnly, .salvageOnly:
                return verdict
            }
        }
        return .notFound
    }

    @discardableResult
    func enqueueAttention(
        manifest: TransferManifest,
        payloadFileURLs: [String: URL],
        reason: String,
        detail: String
    ) throws -> UUID {
        try self.spool.requireNew(manifest.itemID)
        let committed = try self.commitStagedResult(self.spool.stage(manifest: manifest, payloadFileURLs: payloadFileURLs))
        do {
            let moved = try self.spool.moveQueuedItemToAttention(
                committed,
                reason: reason,
                detail: detail,
                now: self.clock.wallNow()
            )
            _ = self.removeQueuedItem(id: committed.manifest.itemID)
            self.attentionItems[moved.manifest.itemID] = moved
            self.counters.queuedCount -= 1
            self.counters.attentionCount += 1
            self.updateSourceState(moved.manifest.sourceKey) { state in
                state.counters.queuedCount -= 1
                state.counters.attentionCount += 1
            }
            self.emit(
                item: moved,
                previousState: .queued,
                nextState: .attention,
                outcome: .needsAttention,
                attempt: 0,
                detail: detail
            )
            self.scheduleStatusUpdate(summary: AppStrings.ios_transfer_needsattention())
            return moved.manifest.itemID
        } catch {
            _ = self.removeQueuedItem(id: committed.manifest.itemID)
            self.counters.queuedCount -= 1
            self.updateSourceState(committed.manifest.sourceKey) { state in
                state.counters.queuedCount -= 1
            }
            try? self.spool.removeCommittedItem(committed)
            self.scheduleStatusUpdate(summary: self.lastEventSummary)
            throw error
        }
    }

    private func commitStagedResult(
        _ staged: TransferSpoolStageResult,
        scheduleWorkImmediately: Bool = true
    ) throws -> TransferStoredItem {
        for diagnostic in staged.recoveryDiagnostics {
            self.emitRecoveryDiagnostic(diagnostic)
        }
        let committed: TransferStoredItem
        do {
            committed = try self.spool.commitStagedItem(
                itemID: staged.item.manifest.itemID,
                now: self.clock.wallNow()
            )
        } catch {
            self.spool.discardStagedGlow(staged.item)
            throw error
        }
        self.legacyAudioIssues.removeValue(forKey: committed.manifest.itemID)
        self.droppedItemIDs.remove(committed.manifest.itemID)
        self.setQueuedItem(committed)
        self.counters.queuedCount += 1
        self.updateSourceState(committed.manifest.sourceKey) { state in
            state.counters.queuedCount += 1
        }
        self.emit(
            item: committed,
            previousState: .staged,
            nextState: .queued,
            outcome: .queued,
            attempt: 0,
            detail: "queued"
        )
        transferLog.notice("transfer item queued \(committed.manifest.itemID.uuidString, privacy: .public)")
        self.scheduleStatusUpdate(summary: "queued")
        if scheduleWorkImmediately {
            self.scheduleWork()
        }
        return committed
    }

    func pause() {
        guard !self.paused else { return }
        self.paused = true
        self.retrySleepTask?.cancel()
        self.retrySleepTask = nil
        for (_, entry) in self.resumableUploadTasks {
            entry.task.cancel()
        }
        self.emitEngineEvent(outcome: .paused, detail: "paused")
        transferLog.notice("transfer engine paused")
        self.scheduleStatusUpdate(summary: "paused")
    }

    func resume() {
        guard self.paused else { return }
        self.paused = false
        self.emitEngineEvent(outcome: .resumed, detail: "resumed")
        transferLog.notice("transfer engine resumed")
        self.scheduleStatusUpdate(summary: "resumed")
        self.scheduleWork()
    }

    func endpointAvailabilityChanged() {
        self.portHoldTask?.cancel()
        self.portHoldTask = nil
        self.portRefusals = 0
        self.scheduleWork()
    }

    /// Nothing more is offered until the port has been looked at again. Nothing else would ask for
    /// that: the connection hasn't changed. After iOS has called time there is nothing to look at
    /// before the app is in front or something else keeps it running, so no timer runs until then.
    func holdForPort(untilAllowedAgain waits: Bool) {
        self.markEndpointHeld(detail: waits ? "time-called" : "port-not-held")
        guard self.portHoldTask == nil else { return }
        guard !waits else {
            self.portHoldTask = Task { [transport] in
                await transport.untilAllowedAgain()
                guard !Task.isCancelled else { return }
                self.portHoldTask = nil
                self.scheduleWork()
            }
            return
        }
        let delay: Duration = self.portRefusals == 0 ? .seconds(2) : .seconds(15)
        self.portRefusals += 1
        self.portHoldTask = Task { [clock] in
            await clock.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self.portHoldTask = nil
            self.scheduleWork()
        }
    }

    /// The item was never offered to the journal, so it wasn't an attempt.
    func takeBackAttempt(_ itemID: UUID) {
        let attempts = self.attemptCountByItemID[itemID, default: 0] - 1
        if attempts > 0 {
            self.attemptCountByItemID[itemID] = attempts
        } else {
            self.attemptCountByItemID.removeValue(forKey: itemID)
            self.firstAttemptAtByItemID.removeValue(forKey: itemID)
        }
    }

    /// `pairingIdentity` names the pairing this connection was dialed for; nil
    /// when it is not known, which leaves held items as they are.
    func noteNewConnectionEstablished(pairingIdentity: String? = nil) async {
        let clearedAuthHold = !self.authHeldSources.isEmpty
        if clearedAuthHold {
            self.authHeldSources.removeAll()
        }
        await self.resumableImportProbe?.invalidate()
        self.resumableRetryAttemptByItemID.removeAll()
        await self.wakeResumableItemsForNewConnection()
        if let pairingIdentity {
            self.connectedPairingIdentity = pairingIdentity
            self.followPairingIfChanged()
        }
        self.attentionRetryArmed = true
        transferLog.notice("transfer attention retry armed")
        if clearedAuthHold {
            self.lastEventSummary = "resumed"
            self.hasPendingStatusUpdate = true
            await self.flushStatusUpdate()
            self.scheduleWork()
        }
    }

    func markAuthHeld(sourceKey: String) async {
        let inserted = self.authHeldSources.insert(sourceKey).inserted
        if self.sourceStates[sourceKey] == nil {
            self.sourceStates[sourceKey] = TransferSourceRuntimeState()
        }
        guard inserted else { return }
        transferLog.notice("transfer source held for auth \(sourceKey, privacy: .public)")
        self.lastEventSummary = "held"
        self.hasPendingStatusUpdate = true
        await self.flushStatusUpdate()
    }

    func clearAuthHold(sourceKey: String? = nil) async {
        let changed: Bool
        if let sourceKey {
            changed = self.authHeldSources.remove(sourceKey) != nil
        } else {
            changed = !self.authHeldSources.isEmpty
            self.authHeldSources.removeAll()
        }
        guard changed else { return }
        transferLog.notice("transfer auth hold cleared")
        self.lastEventSummary = "resumed"
        self.hasPendingStatusUpdate = true
        await self.flushStatusUpdate()
        self.scheduleWork()
    }

    /// The journal's version, forwarded whenever the app's record of it changes. `nil` (not
    /// known now) keeps the last known version. A different version arms another round, so a
    /// refusal made under the earlier version is offered again on the connection that learned
    /// of the change rather than the next one.
    func noteJournalVersion(_ version: String?) {
        guard let version = TransferRefusalConditions.normalizedJournalVersion(version),
              version != self.journalVersion
        else {
            return
        }
        self.journalVersion = version
        if let probe = self.resumableImportProbe {
            Task { await probe.invalidate() }
        }
        self.attentionRetryArmed = true
        transferLog.notice("transfer journal version changed; attention retry armed")
        self.scheduleWork()
    }

    /// The journal version a refusal made now is recorded under.
    var knownJournalVersion: String? {
        self.journalVersion
    }

    /// Everything held goes to the journal the device is paired with now, so
    /// after a pairing change nothing an earlier journal said decides what is
    /// sent. Every item waiting in attention is queued again, whatever that
    /// journal's verdict was, except a segment a journal answered was removed:
    /// that answer confirmed it, so it is never sent to any journal again. An import that journal saved but did not
    /// start is saved again, because the saved path it returned means nothing
    /// to another journal. `client_item_id` keeps a re-save to the same journal
    /// idempotent. A SAVE never reads the body cache, and the START that
    /// follows it replaces the cache, so a stale START body is never sent. The endpoint resolver still holds every send until the owner
    /// confirms the new journal's mark.
    ///
    /// The new pairing is recorded only after the items are reset, so a failure
    /// part way through is finished on the next connection. An item that cannot
    /// be moved does not stop the rest: the others still move, and the imports
    /// among them are still saved again, before that failure is carried on and
    /// the pairing is left unrecorded.
    private func followPairingIfChanged() {
        guard self.initializedForLaunch,
              let identity = self.connectedPairingIdentity,
              self.spool.followedPairing() != identity
        else {
            return
        }
        var moveError: (any Error)?
        do {
            try self.moveAttentionItemsToQueued(
                self.attentionItems.values
                    .filter { !self.conflictedItemIDs.contains($0.manifest.itemID) }
                    .filter { $0.manifest.attention?.reason != Self.removedInJournalReason }
                    .sorted(by: self.itemSort),
                resetSaveThenStart: true
            )
        } catch {
            moveError = error
        }
        do {
            for (_, entry) in self.resumableUploadTasks {
                entry.task.cancel()
            }
            self.resumableRetryAttemptByItemID.removeAll()
            for item in self.queuedItems.values where item.manifest.saveThenStart?.phase == .startPending || item.manifest.saveThenStart?.resumable != nil {
                var manifest = item.manifest.replacingNextAttemptAt(nil)
                manifest.saveThenStart = TransferSaveThenStartState(phase: .savePending)
                self.setQueuedItem(try self.spool.updateQueuedManifest(
                    manifest,
                    directoryURL: item.directoryURL
                ))
            }
            if let moveError {
                throw moveError
            }
            try self.spool.recordFollowedPairing(identity)
            self.followedPairingIdentity = identity
            transferLog.notice("transfer pairing changed; held items follow it")
        } catch {
            transferLog.error("transfer pairing change incomplete \(String(describing: error), privacy: .public)")
        }
        self.scheduleStatusUpdate(summary: self.lastEventSummary)
        self.scheduleWork()
    }

    private func consumeAttentionRetryArm() -> Bool {
        defer { self.attentionRetryArmed = false }
        return self.attentionRetryArmed
    }

    /// Requests a coalesced drain pass. Repeated calls while a pass is already
    /// scheduled or running collapse into the current pass plus at most one
    /// trailing pass.
    func kick() {
        self.scheduleWork()
    }

    func setPacingMode(_ mode: TransferPacingMode) {
        self.pacingMode = mode
        self.scheduleWork()
    }

    /// Registers a best-effort hook for one source key that runs each time one of its items
    /// moves to needs attention, for a producer that paces itself on what is still queued.
    func registerAttentionHook(sourceKey: String, hook: @escaping TransferAttentionHook) {
        self.attentionHooks[sourceKey] = hook
    }

    /// Registers a best-effort hook for one source key that runs when a held attention item
    /// moves back to queued for retry.
    func registerRequeuedHook(sourceKey: String, hook: @escaping TransferAttentionHook) {
        self.requeuedHooks[sourceKey] = hook
    }

    /// Registers a best-effort delivered hook for one source key. Hooks fire at
    /// most once after the delivery commit; a crash between commit and hook
    /// execution skips the hook permanently. Hooks must be idempotent and must
    /// not be a producer's only durable delivery signal. A throwing or
    /// cancelled hook is swallowed, emits a `.hookFailed` diagnostic, and never
    /// mutates engine state.
    func registerObsidianAcknowledgementCommit(_ hook: @escaping ObsidianAcknowledgementCommit) {
        self.obsidianAcknowledgementCommit = hook
    }

    func registerDeliveredHook(sourceKey: String, hook: @escaping TransferDeliveredHook) {
        self.deliveredHooks[sourceKey] = hook
    }

    /// The round a new connection runs: every attention item is evaluated, and each eligible
    /// one goes back to the queue. A settled refusal whose conditions all still hold is skipped
    /// for this round only; it stays in attention for the next.
    func retryAttention(source: String? = nil) throws {
        let now = self.clock.wallNow()
        var paced = 0
        var reofferCounts: [TransferRefusalReoffer: Int] = [:]
        let items = self.attentionItems.values
            .filter { !self.conflictedItemIDs.contains($0.manifest.itemID) }
            .filter { source == nil || $0.manifest.sourceKey == source }
            .filter { item in
                switch self.refusalVerdict(for: item, now: now) {
                case .paced:
                    paced += 1
                    return false
                case .reoffered(let reasons):
                    for reason in reasons {
                        reofferCounts[reason, default: 0] += 1
                    }
                    return true
                case .unsettled:
                    return self.isAttentionItemEligibleForBulkRetry(item, now: now)
                }
            }
            .sorted(by: self.itemSort)
        let reoffers = TransferRefusalReoffer.logOrder
            .compactMap { reason in reofferCounts[reason].map { "\(reason.logName)=\($0)" } }
            .joined(separator: " ")
        transferLog.notice(
            "transfer attention round offered=\(items.count, privacy: .public) paced=\(paced, privacy: .public) reoffered \(reoffers.isEmpty ? "none" : reoffers, privacy: .public)"
        )
        try self.moveAttentionItemsToQueued(items)
    }

    private func isAttentionItemEligibleForBulkRetry(_ item: TransferStoredItem, now: Date) -> Bool {
        guard let attention = item.manifest.attention else { return true }
        if attention.suppressesAutoRetry {
            return false
        }
        let reason = attention.reason
        if reason == Self.removedInJournalReason {
            return false
        }
        let receiptTokens: Set<String> = [
            "receipt_sha256",
            "receipt_size",
            "receipt_disposition",
            "receipt_missing_part",
            "receipt_extra_part",
            "receipt_duplicate_part",
            "receipt_absent",
            "payload_unreadable",
        ]
        if receiptTokens.contains(reason) {
            guard let lastRetriedAt = item.manifest.lastRetriedAt else { return true }
            if lastRetriedAt <= now.addingTimeInterval(-86400) || lastRetriedAt > now.addingTimeInterval(86400) {
                return true
            }
            return false
        }
        return true
    }

    /// Moves one attention item back to queued, resets its in-memory attempts,
    /// and clears its persisted retry deadline. Missing item IDs are treated as
    /// a no-op that still kicks the engine and answers `true`: the item is no longer held.
    /// A conflicted item stays held and answers `false`; a move that fails (its cached body
    /// cannot be dropped, say) throws and leaves the item held too.
    @discardableResult
    func retryAttention(itemID: UUID) throws -> Bool {
        guard !self.conflictedItemIDs.contains(itemID) else { return false }
        guard let item = self.attentionItems[itemID] else {
            self.scheduleStatusUpdate(summary: self.lastEventSummary)
            self.scheduleWork()
            return true
        }
        let resetSaveThenStart = item.manifest.attention?.isReviewExpired == true
            || item.manifest.attention?.importPreviewKind == "source_changed"
        try self.moveAttentionItemsToQueued([item], resetSaveThenStart: resetSaveThenStart)
        return true
    }

    /// Resets a held save-then-start import (such as `.reviewExpired`) back to `.savePending`,
    /// drops any cached upload body, and queues it for a clean `/save` + `/start`.
    @discardableResult
    func sendAgain(itemID: UUID) throws -> Bool {
        guard !self.conflictedItemIDs.contains(itemID) else { return false }
        guard let item = self.attentionItems[itemID] else {
            return false
        }
        try self.moveAttentionItemsToQueued([item], resetSaveThenStart: true)
        return true
    }

    /// Lists `.readyToReview` items for `sourceKey` whose saved copy belongs to `instanceID`.
    /// Items saved to another journal instance (or lacking a validated ASCII `import_id`) are skipped.
    func readyToReviewCandidates(sourceKey: String, instanceID: String) -> [TransferImportReviewCandidate] {
        guard !instanceID.isEmpty else { return [] }
        return self.attentionItems.values
            .filter { $0.manifest.sourceKey == sourceKey }
            .sorted(by: self.itemSort)
            .compactMap { item in
                guard let importID = self.readyImportID(for: item.manifest, instanceID: instanceID) else {
                    return nil
                }
                let filename = item.manifest.payloadParts.first?.filename ?? AppStrings.ios_app_onthisphonefilelabel()
                return TransferImportReviewCandidate(
                    itemID: item.manifest.itemID,
                    importID: importID,
                    savedInstanceID: instanceID,
                    filename: filename
                )
            }
    }

    /// Confirms that a `.readyToReview` item has been accepted or retired in the journal.
    /// Persists the 24-hour receipt durably via `persistReceipt` BEFORE deleting local payload bytes,
    /// re-verifying `(itemID, expectedImportID, expectedInstanceID)` under actor isolation both before
    /// and after the async receipt write so a concurrent `sendAgain` or `drop` never loses local data.
    @discardableResult
    func confirmReadyToReviewItem(
        itemID: UUID,
        expectedImportID: String,
        expectedInstanceID: String,
        persistReceipt: @Sendable (TransferManifest, String) async throws -> Void
    ) async throws -> Bool {
        guard let initial = self.matchingReadyToReviewItem(
            itemID: itemID,
            expectedImportID: expectedImportID,
            expectedInstanceID: expectedInstanceID
        ) else {
            return false
        }
        try await persistReceipt(initial.manifest, expectedImportID)
        guard let current = self.matchingReadyToReviewItem(
            itemID: itemID,
            expectedImportID: expectedImportID,
            expectedInstanceID: expectedInstanceID
        ) else {
            return false
        }
        try self.spool.removeCommittedItem(current)
        self.attentionItems.removeValue(forKey: itemID)
        self.counters.attentionCount -= 1
        self.counters.deliveredCount += 1
        self.noteInJournal(itemID)
        self.noteTakenIn(current.manifest, by: expectedInstanceID)
        let deliveredAt = self.clock.wallNow()
        self.updateSourceState(current.manifest.sourceKey) { state in
            state.counters.attentionCount -= 1
            state.counters.deliveredCount += 1
            state.noteDelivered(bytes: 0, at: deliveredAt)
        }
        self.emit(
            item: current,
            previousState: .attention,
            nextState: .delivered,
            outcome: .delivered,
            attempt: self.attemptCountByItemID[itemID, default: 0],
            detail: "delivered"
        )
        self.firstAttemptAtByItemID.removeValue(forKey: itemID)
        self.scheduleStatusUpdate(summary: "delivered")
        return true
    }

    /// Marks a `.readyToReview` item as `.reviewExpired` (keeping all local payload bytes intact)
    /// when `GET /app/import/api/<id>` returns `404`. Discards stale responses if the item changed.
    @discardableResult
    func markReviewExpired(
        itemID: UUID,
        expectedImportID: String,
        expectedInstanceID: String
    ) throws -> Bool {
        guard let current = self.matchingReadyToReviewItem(
            itemID: itemID,
            expectedImportID: expectedImportID,
            expectedInstanceID: expectedInstanceID
        ) else {
            return false
        }
        var manifest = current.manifest
        manifest.attention?.importReviewState = .reviewExpired
        manifest.attention?.shortDetail = AppStrings.ios_app_importreviewexpired()
        manifest.attention?.retryable = true
        let updated = try self.spool.updateAttentionManifest(manifest, directoryURL: current.directoryURL)
        self.attentionItems[itemID] = updated
        self.scheduleStatusUpdate(summary: AppStrings.ios_app_importexpired())
        return true
    }

    /// When paired to a different journal instance, resets any `.readyToReview` or `.reviewExpired`
    /// items saved on an earlier journal back to queued with `.savePending` (clearing saved fields
    /// and cached upload body) so they deliver cleanly to the new journal.
    @discardableResult
    func resetImportReviewItemsForPairingChange(currentInstanceID: String) throws -> Int {
        guard !currentInstanceID.isEmpty else { return 0 }
        let items = self.attentionItems.values
            .filter { item in
                guard !self.conflictedItemIDs.contains(item.manifest.itemID),
                      let attention = item.manifest.attention,
                      attention.isImportReview
                else {
                    return false
                }
                let savedInstanceID = attention.savedInstanceID ?? item.manifest.saveThenStart?.savedInstanceID
                return savedInstanceID != currentInstanceID
            }
            .sorted(by: self.itemSort)
        guard !items.isEmpty else { return 0 }
        try self.moveAttentionItemsToQueued(items, resetSaveThenStart: true)
        return items.count
    }

    private func readyImportID(for manifest: TransferManifest, instanceID: String) -> String? {
        let saved = manifest.saveThenStart
        guard !self.conflictedItemIDs.contains(manifest.itemID),
              !self.droppedItemIDs.contains(manifest.itemID),
              let attention = manifest.attention,
              attention.isReadyToReview,
              attention.savedInstanceID == instanceID,
              let importID = ShareImportID.validated(attention.importID ?? saved?.savedTimestamp),
              saved?.savedTimestamp.map({ $0 == importID }) ?? true,
              saved?.savedInstanceID.map({ $0 == instanceID }) ?? true,
              saved?.savedPath.map({ ImportReply.matchesStagedPath($0, timestamp: importID) }) ?? true
        else {
            return nil
        }
        return importID
    }

    private func matchingReadyToReviewItem(
        itemID: UUID,
        expectedImportID: String,
        expectedInstanceID: String
    ) -> TransferStoredItem? {
        guard let item = self.attentionItems[itemID],
              self.readyImportID(for: item.manifest, instanceID: expectedInstanceID) == expectedImportID
        else {
            return nil
        }
        return item
    }

    /// An item that cannot be moved (its cached body cannot be dropped, say) stays in attention
    /// and the rest still move. The first failure is thrown once all are tried, so a caller that
    /// must finish everything (a pairing change) tries again later.
    private func moveAttentionItemsToQueued(
        _ items: [TransferStoredItem],
        resetSaveThenStart: Bool = false
    ) throws {
        let now = self.clock.wallNow()
        var firstError: (any Error)?
        for item in items {
            guard !self.conflictedItemIDs.contains(item.manifest.itemID) else { continue }
            let moved: TransferStoredItem
            do {
                moved = try self.spool.moveAttentionItemToQueued(
                    item,
                    resetSaveThenStart: resetSaveThenStart,
                    now: now
                )
            } catch {
                transferLog.error(
                    "transfer attention item stays held \(item.manifest.itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
                )
                firstError = firstError ?? error
                continue
            }
            self.attentionItems.removeValue(forKey: item.manifest.itemID)
            self.setQueuedItem(moved)
            self.counters.attentionCount -= 1
            self.counters.queuedCount += 1
            self.updateSourceState(moved.manifest.sourceKey) { state in
                state.counters.attentionCount -= 1
                state.counters.queuedCount += 1
            }
            self.attemptCountByItemID.removeValue(forKey: moved.manifest.itemID)
            self.firstAttemptAtByItemID.removeValue(forKey: moved.manifest.itemID)
            self.emit(
                item: moved,
                previousState: .attention,
                nextState: .queued,
                outcome: .queued,
                attempt: 0,
                detail: "queued"
            )
        }
        if !items.isEmpty {
            transferLog.notice("transfer attention retrying \(items.count, privacy: .public)")
        }
        self.scheduleStatusUpdate(summary: "queued")
        self.scheduleWork()
        if let firstError {
            throw firstError
        }
    }

    /// Removes an item the owner asked to remove. `false` means it could not be, and it is still here as it was.
    @discardableResult
    func drop(itemID: UUID) -> Bool {
        guard self.dropSingle(itemID: itemID) else { return false }
        self.scheduleStatusUpdate(summary: "dropped")
        self.scheduleWork()
        return true
    }

    /// The owner removed an item its source also holds. Covers copies here that have no row: a hand-over cut short, a
    /// queue not loaded yet, or two under one id, which are never sent. `false`, with everything as it was, when the
    /// removal could not be recorded.
    func removeForOwner(itemID: UUID) -> Bool {
        if self.queuedItems[itemID] != nil || self.attentionItems[itemID] != nil {
            return self.drop(itemID: itemID)
        }
        do {
            try self.spool.removeForOwner(itemID: itemID)
            return true
        } catch {
            transferLog.error(
                "transfer removal not recorded \(itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
            )
            return false
        }
    }

    /// The owner asked to drop an item and can still undo it. Nothing of it is sent from here on, except an
    /// upload already under way. The next launch finishes the drop if the app ends first.
    func holdForDrop(itemID: UUID) {
        self.heldForDropIDs.insert(itemID)
        do {
            try self.spool.recordAskedDrop(itemID)
        } catch {
            transferLog.error(
                "transfer drop not kept for the next launch \(itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
            )
        }
    }

    /// The owner took the drop back.
    func releaseDrop(itemID: UUID) {
        self.endDrop(itemID)
        self.scheduleWork()
    }

    /// Drops an item for good. An upload under way can still put it in the journal, so its answer comes first.
    func commitDrop(itemID: UUID) async -> OwnerDropOutcome {
        while self.inFlight.contains(itemID), self.resumableUploadTasks[itemID] == nil {
            await withCheckedContinuation { self.attemptWaiters[itemID, default: []].append($0) }
        }
        defer {
            self.endDrop(itemID)
            self.scheduleWork()
        }
        if self.isInJournal(itemID: itemID) { return .alreadyInJournal }
        return self.removeForOwner(itemID: itemID) ? .removed : .failed
    }

    /// The journal took it in this run, and nothing of it is left here to send.
    func isInJournal(itemID: UUID) -> Bool {
        self.deliveredItemIDs.contains(itemID) && self.queuedItems[itemID] == nil && self.attentionItems[itemID] == nil
    }

    /// Finishes the drops an earlier launch ended in the middle of, before anything is sent. One that can't be
    /// recorded now doesn't hold its item, and the next launch tries it again.
    private func finishDropsAskedBefore() {
        do {
            for itemID in try self.spool.askedDrops().subtracting(self.heldForDropIDs) {
                if self.removeForOwner(itemID: itemID) { self.spool.clearAskedDrop(itemID) }
            }
        } catch {
            transferLog.error("transfer drops asked before not read \(String(describing: error), privacy: .public)")
        }
    }

    /// A drop asked for it has nothing left to finish, so the next launch doesn't record a removal for it.
    func noteInJournal(_ itemID: UUID) {
        self.deliveredItemIDs.insert(itemID)
        self.spool.clearAskedDrop(itemID)
    }

    /// Call it once the item's own bytes are let go.
    func noteTakenIn(_ manifest: TransferManifest, by journal: String?) {
        let isWatchGlow = self.receivedWatchGlowIDs.remove(manifest.itemID) != nil
        guard let journal, let journalDeliveries else { return }
        let fromWatch = isWatchGlow || manifest.sourceKey == ObserverAudioTransferSource.watch
        Task { @MainActor in journalDeliveries.note(journal, fromWatch: fromWatch) }
    }

    private func endDrop(_ itemID: UUID) {
        self.heldForDropIDs.remove(itemID)
        self.spool.clearAskedDrop(itemID)
    }

    /// `true`, with the attempt taken back, when the owner has asked to drop this item since it was chosen.
    func isRefusedForDrop(itemID: UUID, sourceKey: String) -> Bool {
        guard self.heldForDropIDs.contains(itemID) else { return false }
        self.takeBackAttempt(itemID)
        self.clearInFlight(itemID: itemID, sourceKey: sourceKey)
        self.scheduleStatusUpdate(summary: "held")
        self.scheduleWork()
        return true
    }

    func attemptEnded(itemID: UUID) {
        for waiter in self.attemptWaiters.removeValue(forKey: itemID) ?? [] { waiter.resume() }
    }

    /// Whether the queue on disk holds something this launch did not load, or can't be listed. A launch before the
    /// device was first unlocked can read none of it.
    func hasItemsNotLoaded() -> Bool {
        guard let itemIDs = try? self.spool.committedItemIDs() else { return true }
        return itemIDs.contains { self.queuedItems[$0] == nil && self.attentionItems[$0] == nil }
    }

    /// A waiting item's file, for a source that has to look into what it queued. `nil` once either is gone.
    func waitingPayload(itemID: UUID, partID: String) throws -> Data? {
        guard let item = self.queuedItems[itemID] ?? self.attentionItems[itemID],
              let part = item.manifest.payloadParts.first(where: { $0.partID == partID }),
              try self.spool.existingPayloadURL(for: part, in: item) != nil
        else { return nil }
        return try self.spool.payloadData(for: part, in: item)
    }

    /// Whether the queue has loaded just what a source holds under this id. Only then can the source's own copy go.
    func isHandedOver(itemID: UUID, offering sourceURL: URL) -> Bool {
        guard let item = self.queuedItems[itemID] ?? self.attentionItems[itemID] else { return false }
        return self.spool.holds(sourceURL, asTheOnlyPartOf: item)
    }

    /// Whether the owner removed this item, by its own id or by the id its source knows it by.
    func isRemovedByOwner(_ id: UUID) -> Bool {
        self.spool.isRemovedByOwner(id)
    }

    func dropAll(sourceKey: String) {
        let queuedIDs = self.queuedItems.values
            .filter { $0.manifest.sourceKey == sourceKey }
            .map(\.manifest.itemID)
        let attentionIDs = self.attentionItems.values
            .filter { $0.manifest.sourceKey == sourceKey }
            .map(\.manifest.itemID)
        let ids = queuedIDs + attentionIDs
        guard !ids.isEmpty else { return }
        for itemID in ids {
            self.dropSingle(itemID: itemID)
        }
        self.scheduleStatusUpdate(summary: "dropped")
        self.scheduleWork()
    }

    @discardableResult
    private func dropSingle(itemID: UUID) -> Bool {
        guard !self.conflictedItemIDs.contains(itemID) else { return false }
        let existingItem = self.queuedItems[itemID] ?? self.attentionItems[itemID]
        if let existingItem {
            do {
                try self.spool.removeForOwner(existingItem)
            } catch {
                transferLog.error(
                    "transfer item not removed \(itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
                )
                return false
            }
        }
        let resumableToAbort = existingItem?.manifest.saveThenStart?.resumable
        let endpointToAbort = existingItem?.manifest.endpoint
        self.resumableUploadTasks.removeValue(forKey: itemID)?.task.cancel()
        self.resumableTaskEndpointByItemID.removeValue(forKey: itemID)
        self.resumableRetryAttemptByItemID.removeValue(forKey: itemID)
        self.resumableResumingItemIDs.remove(itemID)
        self.legacyAudioIssues.removeValue(forKey: itemID)
        self.droppedItemIDs.insert(itemID)
        if let item = self.removeQueuedItem(id: itemID) {
            self.counters.queuedCount -= 1
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            self.counters.droppedCount += 1
            self.updateSourceState(item.manifest.sourceKey) { state in
                state.counters.queuedCount -= 1
                state.counters.droppedCount += 1
            }
            self.emit(
                item: item,
                previousState: .queued,
                nextState: .dropped,
                outcome: .dropped,
                attempt: self.attemptCountByItemID[itemID, default: 0],
                detail: "dropped"
            )
            self.firstAttemptAtByItemID.removeValue(forKey: itemID)
            transferLog.notice("transfer item dropped \(itemID.uuidString, privacy: .public)")
        } else if let item = self.attentionItems.removeValue(forKey: itemID) {
            self.counters.attentionCount -= 1
            self.counters.droppedCount += 1
            self.updateSourceState(item.manifest.sourceKey) { state in
                state.counters.attentionCount -= 1
                state.counters.droppedCount += 1
            }
            self.emit(
                item: item,
                previousState: .attention,
                nextState: .dropped,
                outcome: .dropped,
                attempt: self.attemptCountByItemID[itemID, default: 0],
                detail: "dropped"
            )
            self.firstAttemptAtByItemID.removeValue(forKey: itemID)
            transferLog.notice("transfer item dropped \(itemID.uuidString, privacy: .public)")
        }
        if let resumableToAbort, let uploadID = resumableToAbort.uploadID,
           ResumableUploadIDValidator.isValid(uploadID),
           let endpointToAbort
        {
            self.launchBestEffortResumableDelete(
                itemID: itemID, total: resumableToAbort.totalBytes,
                uploadID: uploadID,
                expectedInstanceID: resumableToAbort.uploadInstanceID,
                endpointDescriptor: endpointToAbort
            )
        }
        return true
    }

    func snapshot() -> TransferStatusSnapshot {
        let now = self.clock.wallNow()
        let latestAttemptAt = now.addingTimeInterval(self.pacer.defaults.maxDelay)
        var backoffPendingCount = 0
        var soonestNextAttemptAt: Date?
        var resumableProgressByItemID: [UUID: TransferResumableProgress] = [:]
        var heldItemIDs = Set<UUID>(minimumCapacity: self.queuedItems.count + self.attentionItems.count)
        var queuedBytesBySource: [String: Int64] = [:]
        var inFlightBytesBySource: [String: Int64] = [:]
        var watchGlowQueuedCount = 0
        var opusGlowQueuedCount = 0

        for (itemID, item) in self.queuedItems {
            let sourceKey = item.manifest.sourceKey
            heldItemIDs.insert(itemID)

            if !self.inFlight.contains(itemID),
               let next = item.manifest.nextAttemptAt,
               next > now,
               next <= latestAttemptAt
            {
                backoffPendingCount += 1
                if let soonest = soonestNextAttemptAt {
                    if next < soonest {
                        soonestNextAttemptAt = next
                    }
                } else {
                    soonestNextAttemptAt = next
                }
            }

            let resumable = self.resumableProgress(for: item)
            if let resumable {
                resumableProgressByItemID[itemID] = resumable
            }

            let isConflicted = self.conflictedItemIDs.contains(itemID)
            if sourceKey == "glow" && item.manifest.isWatchGlow
                && !self.droppedItemIDs.contains(itemID)
                && !isConflicted
            {
                watchGlowQueuedCount += 1
                if item.manifest.isOpusGlow { opusGlowQueuedCount += 1 }
            }

            guard !isConflicted, !self.authHeldSources.contains(sourceKey) else {
                continue
            }
            let cachedBytes = self.queuedByteCountByItemID[itemID] ?? 0
            let itemTotal: Int64
            let itemSent: Int64
            if item.manifest.saveThenStart?.phase == .startPending {
                // Payload bytes are already stored on the journal; only the tiny `/start`
                // confirmation remains, so remaining upload bytes stay at 0 without regression.
                itemTotal = cachedBytes
                itemSent = cachedBytes
            } else if let resumable {
                itemTotal = max(resumable.bytesTotal, cachedBytes)
                itemSent = min(max(Int64(0), resumable.bytesSent), itemTotal)
            } else {
                itemTotal = cachedBytes
                itemSent = min(max(Int64(0), self.inFlightBytesSentByItemID[itemID] ?? 0), itemTotal)
            }
            queuedBytesBySource[sourceKey, default: 0] &+= itemTotal
            inFlightBytesBySource[sourceKey, default: 0] &+= itemSent
        }

        var pacedBySource: [String: Int] = [:]
        var readyToReviewBySource: [String: Int] = [:]
        var reviewExpiredBySource: [String: Int] = [:]
        var retryableGlowCount = 0
        for (itemID, item) in self.attentionItems {
            heldItemIDs.insert(itemID)
            let sourceKey = item.manifest.sourceKey
            if sourceKey == "glow", item.manifest.attention?.isRetryableAttention ?? true {
                retryableGlowCount += 1
            }
            if let reviewState = item.manifest.attention?.importReviewState {
                switch reviewState {
                case .readyToReview:
                    readyToReviewBySource[sourceKey, default: 0] += 1
                case .reviewExpired:
                    reviewExpiredBySource[sourceKey, default: 0] += 1
                }
                continue
            }
            if self.refusalVerdict(for: item, now: now) == .paced {
                pacedBySource[sourceKey, default: 0] += 1
            }
        }

        let allSourceKeys = Set(self.sourceStates.keys).union(self.authHeldSources)
        let sources = Dictionary(uniqueKeysWithValues: allSourceKeys.map { sourceKey in
            let state = self.sourceStates[sourceKey] ?? TransferSourceRuntimeState()
            var sourceSnapshot = state.snapshot(now: now)
            sourceSnapshot.refusalPacedCount = pacedBySource[sourceKey, default: 0]
            sourceSnapshot.readyToReviewCount = readyToReviewBySource[sourceKey, default: 0]
            sourceSnapshot.reviewExpiredCount = reviewExpiredBySource[sourceKey, default: 0]
            sourceSnapshot.authHeld = self.authHeldSources.contains(sourceKey)
            sourceSnapshot.queuedBytes = queuedBytesBySource[sourceKey, default: 0]
            sourceSnapshot.inFlightBytesSent = inFlightBytesBySource[sourceKey, default: 0]
            if sourceKey == "glow" {
                sourceSnapshot.watchGlowQueuedCount = watchGlowQueuedCount
                sourceSnapshot.opusGlowQueuedCount = opusGlowQueuedCount
                sourceSnapshot.retryableGlowCount = retryableGlowCount
            }
            return (sourceKey, sourceSnapshot)
        })

        self.statusSnapshotSequence &+= 1
        return TransferStatusSnapshot(
            counters: self.counters,
            paused: self.paused,
            policyPaused: self.policyPaused,
            backoffPendingCount: backoffPendingCount,
            soonestNextAttemptAt: soonestNextAttemptAt,
            endpointHeld: self.endpointHeld,
            lastEventSummary: self.lastEventSummary,
            lastUpdatedAt: now,
            sources: sources,
            aggregateBytesPerSecond: self.aggregateByteWindow.bytesPerSecond(now: now),
            heldItemIDs: heldItemIDs,
            resumableProgressByItemID: resumableProgressByItemID,
            advertisedResumableThresholdBytes: self.advertisedResumableThresholdBytes,
            aggregateByteWindow: self.aggregateByteWindow.pruned(now: now),
            sequence: self.statusSnapshotSequence
        )
    }

    /// What the spool has done about segment names written in the 12-hour form: counts and two
    /// times, read from the one small file that outlives the items. Reads that file, so it is for
    /// the diagnostics export, not for a UI refresh.
    func segmentRepairTally() -> SegmentRepairTally {
        self.spool.segmentRepairTally()
    }

    /// Ordinary retry bookkeeping does not change inspected material. Every other manifest
    /// field must agree; a new admission clears the old issue before entering the queue.
    func unrepairedSegmentNameCounts(sourceKey: String) -> UnrepairedSegmentNameCounts {
        let items = (Array(self.queuedItems.values) + Array(self.attentionItems.values))
            .filter { $0.manifest.sourceKey == sourceKey && !self.conflictedItemIDs.contains($0.manifest.itemID) }
        var issues: [UUID: TransferSegmentRepair.AudioIssue] = [:]
        for item in items {
            if let record = self.legacyAudioIssues[item.manifest.itemID],
               Self.legacyInspectionIdentity(record.item.manifest) == Self.legacyInspectionIdentity(item.manifest) {
                issues[item.manifest.itemID] = record.issue
            }
        }
        return UnrepairedSegmentNameCounts(manifests: items.map(\.manifest), audioIssues: issues)
    }

    private static func legacyInspectionIdentity(_ manifest: TransferManifest) -> TransferManifest {
        var identity = manifest
        identity.diskState = .queued
        identity.nextAttemptAt = nil
        identity.attention = nil
        identity.retryCount = 0
        identity.lastRetriedAt = nil
        return identity
    }

    /// Returns the in-memory snapshot for one queued, attention, or in-flight
    /// item. This read does not touch disk.
    func itemSnapshot(itemID: UUID) -> TransferItemSnapshot? {
        if let item = self.queuedItems[itemID] {
            return self.snapshot(for: item)
        }
        if let item = self.attentionItems[itemID] {
            return self.snapshot(for: item)
        }
        return nil
    }

    /// Returns in-memory item snapshots, optionally filtered by source key.
    /// This read does not touch disk.
    func itemSnapshots(sourceKey: String? = nil) -> [TransferItemSnapshot] {
        var matched: [TransferStoredItem] = []
        if let sourceKey {
            for item in self.queuedItems.values where item.manifest.sourceKey == sourceKey {
                matched.append(item)
            }
            for item in self.attentionItems.values where item.manifest.sourceKey == sourceKey {
                matched.append(item)
            }
        } else {
            matched.reserveCapacity(self.queuedItems.count + self.attentionItems.count)
            matched.append(contentsOf: self.queuedItems.values)
            matched.append(contentsOf: self.attentionItems.values)
        }
        matched.sort(by: self.itemSort)
        return matched.map { self.snapshot(for: $0) }
    }

    /// Returns a currently committed payload file URL for UI-only reads.
    ///
    /// This method does not retain, pin, copy, or delay deletion of the file.
    /// The returned file may vanish at any moment because delivery deletes the
    /// committed item; consumers must tolerate a URL that stops resolving
    /// between this lookup and the read.
    func payloadFileURL(itemID: UUID, partID: String) -> URL? {
        guard let item = self.queuedItems[itemID] ?? self.attentionItems[itemID],
              let part = item.manifest.payloadParts.first(where: { $0.partID == partID })
        else {
            return nil
        }
        return try? self.spool.existingPayloadURL(for: part, in: item)
    }

    var isSchedulingTransfers: Bool { self.workPassScheduled || self.workPassRunning }

    func scheduleWork() {
        guard !self.paused else { return }
        guard !self.dispatchSuspendedForLaunch else { return }
        guard !self.workPassScheduled else { return }
        self.workPassScheduled = true
        self.retrySleepTask?.cancel()
        self.retrySleepTask = nil
        guard !self.workPassRunning else { return }
        Task { await self.drainEligibleWork() }
    }

    private func drainEligibleWork() async {
        guard !self.workPassRunning else { return }
        self.workPassRunning = true
        defer { self.workPassRunning = false }
        while true {
            self.workPassScheduled = false
            guard !self.paused else { return }
            self.workPassStartedAt = self.clock.wallNow()
            var dispatchedThisPass = false
            var stoppedForNoEligibleItem = false
            while true {
                var assessment = self.currentDispatchAssessment()
                self.logDispatchDecisionIfChanged(assessment.logState)
                var decision = assessment.decision
                self.applyPolicyPause(decision.paused)
                if decision.paused { break }
                guard self.inFlight.count < decision.maxConcurrent else { break }
                guard let item = await self.nextEligibleItem() else {
                    stoppedForNoEligibleItem = true
                    break
                }
                guard !self.paused else { break }
                if dispatchedThisPass, decision.interItemDelay > .zero {
                    await self.clock.sleep(for: decision.interItemDelay)
                    guard !self.paused else { break }
                    assessment = self.currentDispatchAssessment()
                    self.logDispatchDecisionIfChanged(assessment.logState)
                    decision = assessment.decision
                    self.applyPolicyPause(decision.paused)
                    if decision.paused { break }
                    guard self.inFlight.count < decision.maxConcurrent else { break }
                }
                await self.dispatch(item)
                dispatchedThisPass = true
            }
            if stoppedForNoEligibleItem, self.inFlight.isEmpty {
                if self.consumeAttentionRetryArm() {
                    do {
                        try self.retryAttention(source: nil)
                    } catch {
                        transferLog.error("attention auto-retry failed \(String(describing: error), privacy: .public)")
                    }
                }
                await self.refreshEndpointHoldForBackoff(now: self.clock.wallNow())
            }
            self.scheduleRetryTimer()
            guard self.workPassScheduled else { return }
        }
    }

    /// How many failed attempts an item makes before newer items of its source
    /// may go ahead of it while it waits to retry.
    static let orderedRetryLimit = 3

    /// Each source's next item: its oldest waiting one, so the journal receives
    /// a source in the order it was captured and something just captured never
    /// goes ahead of older items of its source. An item still retrying holds
    /// newer ones back until it has failed `orderedRetryLimit` times.
    ///
    /// Failures count both ways an item can fail: attempts made since launch
    /// (a timeout, a server error or a lost connection backs it off without
    /// leaving the queue) and earlier returns from attention. Counting only the
    /// second would let one item that keeps failing in place hold its source
    /// indefinitely.
    private func laneKey(for manifest: TransferManifest) -> String {
        if manifest.sourceKey == "glow" && manifest.isWatchGlow {
            // A journal can take one and not yet the other.
            return manifest.isOpusGlow ? "glow:opus" : "glow:watch"
        }
        if manifest.sourceKey == "obsidian" {
            if case .object(let fields) = manifest.meta {
                if case .string(let id) = fields["vaultID"] { return "obsidian:\(id)" }
                if case .string(let id) = fields["vault_id"] { return "obsidian:\(id)" }
                if case .string(let id) = fields["vaultId"] { return "obsidian:\(id)" }
            }
            return "obsidian:"
        }
        return manifest.sourceKey
    }

    private func isLaneHeld(_ item: TransferStoredItem) -> Bool {
        if case .object(let fields) = item.manifest.meta,
           case .bool(let held) = fields["laneHold"] {
            return held
        }
        return false
    }

    func orderedCandidates(wallNow: Date) -> [TransferStoredItem] {
        var lanes: [String: [TransferStoredItem]] = [:]
        for item in self.queuedItems.values {
            let itemID = item.manifest.itemID
            guard !self.droppedItemIDs.contains(itemID),
                  !self.heldForDropIDs.contains(itemID),
                  !self.conflictedItemIDs.contains(itemID),
                  !self.authHeldSources.contains(item.manifest.sourceKey)
            else {
                continue
            }
            lanes[self.laneKey(for: item.manifest), default: []].append(item)
        }
        let maxDelay = self.pacer.defaults.maxDelay
        var candidates: [TransferStoredItem] = []
        candidates.reserveCapacity(lanes.count)
        for lane in lanes.values {
            guard let firstItem = lane.min(by: self.itemSort) else { continue }
            if firstItem.manifest.sourceKey == "obsidian" {
                // A vault is one serial lane, including in-flight and backed-off
                // windows. Attention has already been set aside from this queue.
                if !self.inFlight.contains(firstItem.manifest.itemID),
                   TransferClockMath.retryEligible(
                    nextAttemptAt: firstItem.manifest.nextAttemptAt,
                    wallNow: wallNow,
                    maxDelay: maxDelay
                   )
                {
                    candidates.append(firstItem)
                }
                continue
            }
            if !self.inFlight.contains(firstItem.manifest.itemID) {
                if TransferClockMath.retryEligible(
                    nextAttemptAt: firstItem.manifest.nextAttemptAt,
                    wallNow: wallNow,
                    maxDelay: maxDelay
                ) {
                    candidates.append(firstItem)
                    continue
                }
                if self.isLaneHeld(firstItem) || self.orderedFailureCount(for: firstItem) < Self.orderedRetryLimit {
                    continue
                }
            }
            guard lane.count > 1 else { continue }
            for item in lane.sorted(by: self.itemSort).dropFirst() where !self.inFlight.contains(item.manifest.itemID) {
                if TransferClockMath.retryEligible(
                    nextAttemptAt: item.manifest.nextAttemptAt,
                    wallNow: wallNow,
                    maxDelay: maxDelay
                ) {
                    candidates.append(item)
                    break
                }
                if self.isLaneHeld(item) || self.orderedFailureCount(for: item) < Self.orderedRetryLimit {
                    break
                }
            }
        }
        return candidates
    }

    private func orderedFailureCount(for item: TransferStoredItem) -> Int {
        item.manifest.retryCount + self.attemptCountByItemID[item.manifest.itemID, default: 0]
    }

    private func nextEligibleItem() async -> TransferStoredItem? {
        guard self.portHoldTask == nil else { return nil }
        let wallNow = self.clock.wallNow()
        let candidates = self.orderedCandidates(wallNow: wallNow)
        for band in TransferPriorityBand.allCases {
            let bandItems = candidates
                .filter { self.band(for: $0.manifest, wallNow: wallNow) == band }
            guard !bandItems.isEmpty else { continue }
            let grouped = Dictionary(grouping: bandItems, by: { self.laneKey(for: $0.manifest) })
            let sources = grouped.keys.sorted()
            let start = self.sourceCursorByBand[band, default: 0] % max(sources.count, 1)
            for offset in 0..<sources.count {
                let sourceIndex = (start + offset) % sources.count
                let source = sources[sourceIndex]
                guard let item = grouped[source]?.sorted(by: self.itemSort).first else { continue }
                if item.manifest.sourceKey == "glow" || item.manifest.endpoint.destinationKind == .glow {
                    guard self.glowCapability != nil, item.manifest.sourceKey == "glow",
                          item.manifest.endpoint.destinationKind == .glow else { continue }
                }
                if let missing = self.spool.validatePayloads(for: item) {
                    self.moveToAttention(
                        item: item,
                        reason: .missingPayload(missing),
                        detail: missing,
                        wasDispatched: false
                    )
                    // This look took only the oldest item of its source. The next one may go now.
                    self.scheduleWork()
                    continue
                }
                let resolution = await self.endpointResolver.resolve(item.manifest.endpoint)
                switch resolution {
                case .available(let endpoint):
                    self.markEndpointAvailable()
                    if let sourceGate = self.sourceGate,
                       !(await sourceGate.admits(manifest: item.manifest, endpoint: endpoint))
                    {
                        continue
                    }
                    self.sourceCursorByBand[band] = sourceIndex + 1
                    return item
                case .unavailable(let detail):
                    self.markEndpointHeld(detail: detail)
                    continue
                }
            }
        }
        return nil
    }

    private func dispatch(_ item: TransferStoredItem) async {
        let itemID = item.manifest.itemID
        guard !self.inFlight.contains(itemID), let item = self.queuedItems[itemID] else { return }
        let pairing = self.connectedPairingIdentity ?? self.followedPairingIdentity
        self.inFlight.insert(itemID)
        self.inFlightSourceKeys[itemID] = item.manifest.sourceKey
        self.counters.inFlightCount = self.inFlight.count
        self.updateSourceState(item.manifest.sourceKey) { state in
            state.counters.inFlightCount += 1
        }
        let attempt = self.attemptCountByItemID[itemID, default: 0] + 1
        self.attemptCountByItemID[itemID] = attempt
        // A glow goes one part per dispatch, and each part the journal takes starts the attempt
        // count again. Only the first part is the start of the upload; logging every one pushes
        // the rest of the event log out.
        let continuesGlow = attempt == 1 && item.manifest.endpoint.destinationKind == .glow
            && self.firstAttemptAtByItemID[itemID] != nil
        if !continuesGlow {
            if attempt == 1 {
                self.firstAttemptAtByItemID[itemID] = self.clock.wallNow()
            }
            self.emit(
                item: item,
                previousState: .queued,
                nextState: .dispatching,
                outcome: .queued,
                attempt: attempt,
                detail: "dispatching"
            )
        }
        self.scheduleStatusUpdate(summary: "dispatching")

        if item.manifest.endpoint.destinationKind == .glow {
            Task { await self.dispatchGlow(item, pairing: pairing) }
            return
        }
        let phase = self.phase(for: item.manifest)
        do {
            try self.preflightBody(item: item, phase: phase)
        } catch {
            self.handleBodyBuildFailure(error, item: item)
            return
        }

        if phase == .save,
           self.resumableImportProbe != nil,
           item.manifest.payloadParts.first?.kind == .file
        {
            let handledResumable = await self.tryDispatchResumableSave(item: item, attempt: attempt)
            if handledResumable {
                return
            }
            // Item fell back to single-POST `/save`; verify it is still queued & in-flight.
            guard self.queuedItems[itemID] != nil,
                  self.inFlight.contains(itemID),
                  !self.droppedItemIDs.contains(itemID),
                  !self.paused
            else {
                self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                self.scheduleWork()
                return
            }
        }
        let bodyItem = self.queuedItems[itemID] ?? item

        let uploadBody: TransferUploadBody
        do {
            let canUseBodyCache: Bool
            switch phase {
            case .save, .start:
                // A crash after persisting a new receipt can leave the previous journal's START body.
                canUseBodyCache = false
            case .observerIngest:
                canUseBodyCache = true
            }
            if canUseBodyCache && self.spool.bodyCacheExists(for: bodyItem) {
                uploadBody = .file(self.spool.bodyCacheURL(for: bodyItem))
            } else {
                let payload = try await self.bodyBuilder(bodyItem, self.spool)
                switch payload {
                case .inMemory(let body):
                    uploadBody = .file(try self.spool.writeBodyCache(body, for: bodyItem))
                case .streamed(let streamed):
                    uploadBody = .streamed(streamed)
                }
            }
        } catch {
            if phase != .observerIngest && !self.importStillCurrent(itemID, phase: phase, pairing: pairing) {
                self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                self.scheduleWork()
                return
            }
            self.handleBodyBuildFailure(error, item: bodyItem)
            return
        }

        // Check once, after preparing even a cached body and before the final endpoint checks.
        // A copy we cannot verify waits in attention so later screenshots can still go.
        let screenshotAdmission: ScreenshotsAdmission?
        if item.manifest.sourceKey == ScreenshotsWire.sourceKey {
            screenshotAdmission = await self.screenshotCheck?(item.manifest)
            guard self.inFlight.contains(itemID), self.queuedItems[itemID] != nil else { return }
            guard screenshotAdmission != nil else {
                self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                self.moveToAttention(item: item, reason: .missingPayload("payload_unreadable"), detail: "payload_unreadable")
                self.scheduleWork()
                return
            }
        } else {
            screenshotAdmission = nil
        }

        let resolution = await self.endpointResolver.resolve(item.manifest.endpoint)
        guard case .available(let endpoint) = resolution else {
            if case .unavailable(let detail) = resolution {
                self.markEndpointHeld(detail: detail)
            }
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            self.scheduleStatusUpdate(summary: "held")
            self.scheduleRetryTimer()
            return
        }

        let heardIdentity = phase == .observerIngest ? await self.heardReporter.currentIdentity() : nil
        guard await self.endpointResolver.isCurrent(endpoint) else {
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            self.scheduleStatusUpdate(summary: "held")
            self.scheduleWork()
            return
        }
        // Asked again at the last moment: an item chosen for one journal never goes to another
        // that the gate has not admitted it for. It waits, and the engine is not held.
        if let sourceGate = self.sourceGate,
           !(await sourceGate.admits(manifest: item.manifest, endpoint: endpoint))
        {
            self.takeBackAttempt(itemID)
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            self.scheduleStatusUpdate(summary: "held")
            return
        }
        guard self.queuedItems[itemID] != nil, !self.droppedItemIDs.contains(itemID) else {
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            return
        }
        if case .start = phase, let connected = self.connectedPairingIdentity, connected != self.followedPairingIdentity {
            self.pauseUnstartedItemForTransientRetry(itemID: itemID, reason: .transport("pairing change pending"))
            return
        }
        if await self.holdAttachedNoteIfNeeded(item: bodyItem, phase: phase, endpoint: endpoint) { return }
        if self.isRefusedForDrop(itemID: itemID, sourceKey: item.manifest.sourceKey) { return }
        let attemptToken = UUID()
        self.inFlightAttemptTokenByItemID[itemID] = attemptToken
        self.inFlightBytesSentByItemID.removeValue(forKey: itemID)
        let progressHandler = self.makeInFlightProgressHandler(
            itemID: itemID,
            attemptToken: attemptToken,
            phase: phase
        )
        Task<Void, Never> {
            if phase != .observerIngest {
                let current = await self.endpointResolver.isCurrent(endpoint)
                if self.isRefusedForDrop(itemID: itemID, sourceKey: item.manifest.sourceKey) { return }
                guard current, !self.paused, self.inFlight.contains(itemID), self.importStillCurrent(itemID, phase: phase, pairing: pairing, endpoint: endpoint) else {
                    self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                    self.scheduleWork()
                    return
                }
            }
            let result = await self.transport.send(
                item: bodyItem,
                body: uploadBody,
                endpoint: endpoint,
                phase: phase,
                screenshotAdmission: screenshotAdmission,
                onBytesSent: progressHandler
            )
            await self.handleCompletion(
                itemID: itemID,
                result: result,
                phase: phase,
                endpoint: endpoint,
                heardIdentity: heardIdentity,
                pairing: pairing
            )
        }
    }

    private func makeInFlightProgressHandler(
        itemID: UUID,
        attemptToken: UUID,
        phase: TransferEndpointPhase
    ) -> (@Sendable (Int64, Int64) -> Void)? {
        if case .start = phase {
            return nil
        }
        return { [weak self] totalBytesSent, _ in
            guard let engine = self else { return }
            Task<Void, Never> {
                await engine.noteInFlightBytesSent(
                    itemID: itemID,
                    attemptToken: attemptToken,
                    bytesSent: totalBytesSent
                )
            }
        }
    }

    // The queue can follow another pairing during body construction, admission or the request.
    private func importStillCurrent(
        _ itemID: UUID, phase: TransferEndpointPhase, pairing: String?, endpoint: TransferResolvedEndpoint? = nil
    ) -> Bool {
        guard let item = self.queuedItems[itemID], !self.droppedItemIDs.contains(itemID),
              phase == self.phase(for: item.manifest),
              pairing == (self.connectedPairingIdentity ?? self.followedPairingIdentity)
        else { return false }
        if case .start(let saved) = phase, let endpoint {
            return !Self.instanceIDChanged(persisted: saved?.savedInstanceID, current: endpoint.dispatchOwner?.journalInstanceID)
        }
        return true
    }

    private func handleCompletion(
        itemID: UUID,
        result: TransferHTTPResult,
        phase: TransferEndpointPhase,
        endpoint: TransferResolvedEndpoint,
        heardIdentity: String? = nil,
        pairing: String?
    ) async {
        guard await self.endpointResolver.isCurrent(endpoint),
              phase == .observerIngest || self.importStillCurrent(itemID, phase: phase, pairing: pairing, endpoint: endpoint)
        else {
            if let sourceKey = self.inFlightSourceKeys[itemID] {
                self.clearInFlight(itemID: itemID, sourceKey: sourceKey)
            }
            self.scheduleStatusUpdate(summary: "held")
            self.scheduleWork()
            return
        }
        guard let item = self.queuedItems[itemID] else {
            if let sourceKey = self.inFlightSourceKeys[itemID] {
                self.clearInFlight(itemID: itemID, sourceKey: sourceKey)
            } else {
                self.counters.inFlightCount = self.inFlight.count
            }
            return
        }
        if self.droppedItemIDs.remove(itemID) != nil {
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            self.scheduleStatusUpdate(summary: "dropped")
            self.scheduleWork()
            return
        }

        if result.issue == .notSent || result.issue == .timeCalled {
            self.takeBackAttempt(itemID)
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            self.holdForPort(untilAllowedAgain: result.issue == .timeCalled)
            return
        }
        self.portRefusals = 0

        var outcome = TransferHTTPClassifier.classify(result: result, endpointPhase: phase, itemID: itemID)
        if item.manifest.endpoint.destinationKind == .glow {
            if item.manifest.meta == .string("received") {
                outcome = .terminalSuccess(.delivered(serverPath: nil, serverTimestamp: nil))
            } else if let code = result.statusCode, [400, 409, 413, 422].contains(code) {
                let refusal = try? JSONDecoder().decode([String: JSONValue].self, from: result.data)
                let conflict = refusal?["reason_code"] == .string(TransferReasonCodes.glowConflict)
                outcome = .terminalAttention(.httpClientError(
                    statusCode: code,
                    detail: nil,
                    journalReasonCode: conflict ? TransferReasonCodes.glowConflict : nil
                ))
            } else {
                outcome = .transientRetry(.httpServerError(statusCode: result.statusCode ?? 503))
            }
        }
        if item.manifest.sourceKey == "obsidian" || item.manifest.sourceKey == ScreenshotsWire.sourceKey
            || item.manifest.sourceKey == PhotosLibraryWire.sourceKey
        {
            let refusal = 400..<500 ~= (result.statusCode ?? 0) ? (try? JSONSerialization.jsonObject(with: result.data) as? [String: Any]) : nil
            let reasonCode = refusal?["reason_code"] as? String

            if item.manifest.sourceKey == "obsidian" {
                if result.statusCode == 409 || reasonCode == "obsidian_note_ahead" {
                    outcome = .transientRetry(.httpServerError(statusCode: 409))
                } else if reasonCode == "obsidian_note_invalid" {
                    // Stays attention
                }
            } else if item.manifest.sourceKey == PhotosLibraryWire.sourceKey {
                // Only these two 409 answers are the photo's own. Any other answer, an unknown
                // 409 included, is classified as for every source.
                if result.statusCode == 409, reasonCode == "photo_not_wanted" {
                    // The journal no longer wants this photo, so the copy here has nothing left to do.
                    outcome = .terminalSuccess(.removedInJournal)
                } else if result.statusCode == 409, reasonCode == "journal_write_failed" {
                    // The journal is restoring. Hold the photo and send it again.
                    outcome = .transientRetry(.httpServerError(statusCode: 409))
                }
            } else if result.statusCode == 409 || reasonCode == "screenshot_ahead" {
                // The journal's day has not reached the screenshot yet. Hold it and send again.
                outcome = .transientRetry(.httpServerError(statusCode: 409))
            }
        }
        switch outcome {
        case .terminalSuccess(let successKind):
            // `segment_removed` carries no receipt; the answer itself confirms the segment.
            if phase == .observerIngest, item.manifest.endpoint.destinationKind != .glow, successKind != .removedInJournal {
                let receiptOutcome = await self.verifyObserverIngestReceipt(item: item, data: result.data)
                guard await self.endpointResolver.isCurrent(endpoint) else {
                    self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                    self.scheduleStatusUpdate(summary: "held")
                    self.scheduleWork()
                    return
                }
                // The item stays in flight so a drop or a new connection can run during the hash.
                guard let currentItem = self.queuedItems[itemID] else {
                    self.droppedItemIDs.remove(itemID)
                    if let sourceKey = self.inFlightSourceKeys[itemID] {
                        self.clearInFlight(itemID: itemID, sourceKey: sourceKey)
                    } else {
                        self.counters.inFlightCount = self.inFlight.count
                    }
                    return
                }
                if self.droppedItemIDs.remove(itemID) != nil {
                    self.clearInFlight(itemID: itemID, sourceKey: currentItem.manifest.sourceKey)
                    self.scheduleStatusUpdate(summary: "dropped")
                    self.scheduleWork()
                    return
                }
                if let mismatchToken = receiptOutcome {
                    self.spool.removeBodyCache(for: currentItem)
                    let detail = self.receiptShortDetail(for: mismatchToken)
                    self.transitionQueuedToAttentionThrowing(
                        item: currentItem,
                        reason: mismatchToken,
                        detail: detail,
                        transientOutcome: .httpServerError(statusCode: result.statusCode ?? 200)
                    )
                    self.scheduleStatusUpdate(summary: self.lastEventSummary)
                    self.scheduleWork()
                    return
                }
            }

            if phase == .observerIngest {
                guard await self.endpointResolver.isCurrent(endpoint) else {
                    self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                    self.scheduleStatusUpdate(summary: "held")
                    self.scheduleWork()
                    return
                }
                await self.heardReporter.report(ConnectionHeardEvent(pairingIdentity: heardIdentity))
                guard await self.endpointResolver.isCurrent(endpoint) else {
                    self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                    self.scheduleStatusUpdate(summary: "held")
                    self.scheduleWork()
                    return
                }
            }

            if item.manifest.sourceKey == ObsidianTransfer.sourceKey {
                do {
                    guard let commit = self.obsidianAcknowledgementCommit else { throw CocoaError(.fileWriteUnknown) }
                    try await commit(item.manifest, successKind, endpoint)
                } catch {
                    // The HTTP acknowledgement is real, but the producer must
                    // durably keep its progress before we retire these bytes.
                    self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                    let held = item.manifest.replacingNextAttemptAt(self.clock.wallNow().addingTimeInterval(60))
                    self.setQueuedItem((try? self.spool.updateQueuedManifest(held, directoryURL: item.directoryURL))
                        ?? TransferStoredItem(manifest: held, directoryURL: item.directoryURL))
                    self.scheduleStatusUpdate(summary: "retrying")
                    self.scheduleWork()
                    return
                }
                guard await self.endpointResolver.isCurrent(endpoint), self.queuedItems[itemID] != nil else {
                    self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                    self.scheduleWork()
                    return
                }
            }

            guard self.queuedItems[itemID] != nil else {
                self.droppedItemIDs.remove(itemID)
                if let sourceKey = self.inFlightSourceKeys[itemID] {
                    self.clearInFlight(itemID: itemID, sourceKey: sourceKey)
                } else {
                    self.counters.inFlightCount = self.inFlight.count
                }
                self.scheduleWork()
                return
            }
            if self.droppedItemIDs.remove(itemID) != nil {
                self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
                self.scheduleStatusUpdate(summary: "dropped")
                self.scheduleWork()
                return
            }

            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            _ = self.removeQueuedItem(id: itemID)
            self.counters.queuedCount -= 1
            self.counters.deliveredCount += 1
            if successKind != .removedInJournal { self.noteInJournal(itemID) }
            let deliveredBytes = self.deliveredByteCount(for: item)
            let deliveredAt = self.clock.wallNow()
            self.noteDelivered(bytes: deliveredBytes, sourceKey: item.manifest.sourceKey, at: deliveredAt)
            self.updateSourceState(item.manifest.sourceKey) { state in
                state.counters.queuedCount -= 1
                state.counters.deliveredCount += 1
            }
            try? self.spool.removeCommittedItem(item)
            if successKind != .removedInJournal { self.noteTakenIn(item.manifest, by: endpoint.dispatchOwner?.journalInstanceID) }
            self.emit(
                item: item,
                previousState: .dispatching,
                nextState: .delivered,
                outcome: .delivered,
                attempt: self.attemptCountByItemID[itemID, default: 0],
                detail: successKind == .removedInJournal ? Self.removedInJournalDetail : "delivered"
            )
            self.firstAttemptAtByItemID.removeValue(forKey: itemID)
            transferLog.notice("transfer item delivered \(itemID.uuidString, privacy: .public)")
            var deliveredManifest = item.manifest
            if deliveredManifest.endpoint.destinationKind == .saveThenStart,
               let instanceID = endpoint.dispatchOwner?.journalInstanceID,
               !instanceID.isEmpty
            {
                var saveState = deliveredManifest.saveThenStart ?? TransferSaveThenStartState(phase: .savePending)
                if saveState.savedInstanceID == nil {
                    saveState.savedInstanceID = instanceID
                    deliveredManifest.saveThenStart = saveState
                }
            }
            self.launchDeliveredHook(
                for: deliveredManifest,
                successKind: successKind,
                attempt: self.attemptCountByItemID[itemID, default: 0]
            )
        case .terminalAttention(let reason):
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            let detail = self.shortDetail(for: reason)
            if case .importReviewRequired = reason {
                // Waiting for owner confirmation is a normal hold, not an error.
            } else {
                self.noteError(sourceKey: item.manifest.sourceKey, detail: detail)
            }
            let refusedUnder = TransferRefusalPacing.isSettled(reason, phase: phase) && item.manifest.observerIngest != nil
                ? self.currentRefusalConditions(for: item.manifest)
                : nil
            let savedInstanceID = endpoint.dispatchOwner?.journalInstanceID
                ?? item.manifest.saveThenStart?.savedInstanceID
            self.moveToAttention(
                item: item,
                reason: reason,
                detail: detail,
                refusedUnder: refusedUnder,
                savedInstanceID: savedInstanceID
            )
            transferLog.notice("transfer item needs attention \(itemID.uuidString, privacy: .public)")
        case .transientRetry(let reason):
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            let attempt = self.attemptCountByItemID[itemID, default: 1]
            let decision = self.pacer.delay(for: TransferPacerInput(
                itemID: itemID,
                source: item.manifest.sourceKey,
                attemptCount: attempt,
                lastOutcome: reason
            ))
            let nextAttemptAt = self.clock.wallNow().addingTimeInterval(decision.delay)
            let currentManifest = self.queuedItems[itemID]?.manifest ?? item.manifest
            let updatedManifest = currentManifest.replacingNextAttemptAt(nextAttemptAt)
            var retryItem = self.queuedItems[itemID] ?? item
            var retryDetail = reason.retryDetail
            do {
                let updated = try self.spool.updateQueuedManifest(updatedManifest, directoryURL: item.directoryURL)
                self.setQueuedItem(updated)
                retryItem = updated
            } catch {
                retryItem = TransferStoredItem(manifest: updatedManifest, directoryURL: item.directoryURL)
                self.setQueuedItem(retryItem)
                retryDetail = AppStrings.ios_transfer_retrydetail()
                transferLog.notice("transfer retry persistence failed \(itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)")
            }
            self.noteError(sourceKey: item.manifest.sourceKey, detail: retryDetail)
            self.emit(
                item: retryItem,
                previousState: .dispatching,
                nextState: .queued,
                outcome: .retrying,
                attempt: attempt,
                detail: retryDetail
            )
            transferLog.notice("transfer item retrying \(itemID.uuidString, privacy: .public)")
        case .authHold(let statusCode):
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            let currentAttempts = self.attemptCountByItemID[itemID, default: 0]
            if currentAttempts > 1 {
                self.attemptCountByItemID[itemID] = currentAttempts - 1
            } else {
                self.attemptCountByItemID.removeValue(forKey: itemID)
                self.firstAttemptAtByItemID.removeValue(forKey: itemID)
            }
            self.authHeldSources.insert(item.manifest.sourceKey)
            if self.sourceStates[item.manifest.sourceKey] == nil {
                self.sourceStates[item.manifest.sourceKey] = TransferSourceRuntimeState()
            }
            self.emit(
                item: item,
                previousState: .dispatching,
                nextState: .held,
                outcome: .held,
                attempt: self.attemptCountByItemID[itemID, default: 0],
                detail: "http \(statusCode)"
            )
            transferLog.notice(
                "transfer source held for auth \(item.manifest.sourceKey, privacy: .public) status=\(statusCode, privacy: .public)"
            )
            self.lastEventSummary = "held"
            self.hasPendingStatusUpdate = true
            await self.flushStatusUpdate()
            self.scheduleWork()
            return
        case .continueWithStart(let state):
            self.clearInFlight(itemID: itemID, sourceKey: item.manifest.sourceKey)
            var manifest = item.manifest.replacingNextAttemptAt(nil)
            var saveState = state
            saveState.savedInstanceID = endpoint.dispatchOwner?.journalInstanceID ?? state.savedInstanceID
            manifest.saveThenStart = saveState
            guard let updated = try? self.spool.updateQueuedManifest(manifest, directoryURL: item.directoryURL) else {
                self.pauseUnstartedItemForTransientRetry(itemID: itemID, reason: .transport("save receipt write failed"))
                return
            }
            self.setQueuedItem(updated)
            self.spool.removeBodyCache(for: item)
            self.emit(
                item: item,
                previousState: .dispatching,
                nextState: .queued,
                outcome: .queued,
                attempt: self.attemptCountByItemID[itemID, default: 0],
                detail: "queued"
            )
        }
        self.scheduleStatusUpdate(summary: self.lastEventSummary)
        self.scheduleWork()
    }

    private struct ExpectedPayloadIdentity {
        var filename: String
        var size: Int
        var sha256Hex: String
    }

    private func verifyObserverIngestReceipt(item: TransferStoredItem, data: Data) async -> String? {
        var expectedParts: [ExpectedPayloadIdentity] = []
        var unreadable = false

        for part in item.manifest.payloadParts {
            let payloadURL: URL
            do {
                guard let existingURL = try self.spool.existingPayloadURL(for: part, in: item) else {
                    if part.requiredForDispatch {
                        unreadable = true
                    }
                    continue
                }
                payloadURL = existingURL
            } catch {
                unreadable = true
                continue
            }

            do {
                let sha256Hex = try await self.spool.sha256Hex(at: payloadURL)
                let byteCount = try self.spool.byteCount(at: payloadURL)
                expectedParts.append(ExpectedPayloadIdentity(
                    filename: part.filename,
                    size: byteCount,
                    sha256Hex: sha256Hex
                ))
            } catch {
                unreadable = true
            }
        }

        if self.queuedItems[item.manifest.itemID] == nil || self.droppedItemIDs.contains(item.manifest.itemID) {
            return nil
        }

        if unreadable {
            return "payload_unreadable"
        }

        guard !data.isEmpty,
              let response = try? JSONDecoder().decode(ObserverIngestReceiptResponse.self, from: data)
        else {
            return "receipt_absent"
        }

        if item.manifest.sourceKey == "obsidian" {
            if response.status == "ok" || response.status == "duplicate" || response.status == "collision" {
                return nil
            }
            return "receipt_status_\(response.status)"
        }

        // A screenshot the journal already kept answers with an empty descriptor list.
        // A first write still carries descriptors, and those are checked below.
        if item.manifest.sourceKey == ScreenshotsWire.sourceKey {
            let accepted = response.status == "ok" || response.status == "duplicate" || response.status == "collision"
            if !accepted {
                return "receipt_status_\(response.status)"
            }
            if response.fileDescriptors?.isEmpty != false {
                return nil
            }
        }

        // A photo the journal already holds answers `duplicate` with an empty descriptor list.
        // An `ok` is checked below like any other source's.
        if item.manifest.sourceKey == PhotosLibraryWire.sourceKey,
           response.status == "duplicate",
           response.fileDescriptors?.isEmpty != false
        {
            return nil
        }

        guard let descriptors = response.fileDescriptors else {
            return "receipt_absent"
        }

        var submittedCounts: [String: Int] = [:]
        for descriptor in descriptors {
            submittedCounts[descriptor.submitted, default: 0] += 1
        }
        var expectedCounts: [String: Int] = [:]
        for part in expectedParts {
            expectedCounts[part.filename, default: 0] += 1
        }

        if submittedCounts.values.contains(where: { $0 > 1 }) || expectedCounts.values.contains(where: { $0 > 1 }) {
            return "receipt_duplicate_part"
        }

        for descriptor in descriptors {
            if expectedCounts[descriptor.submitted] == nil {
                return "receipt_extra_part"
            }
        }

        for part in expectedParts {
            if submittedCounts[part.filename] == nil {
                return "receipt_missing_part"
            }
        }

        for part in expectedParts {
            guard let descriptor = descriptors.first(where: { $0.submitted == part.filename }) else {
                return "receipt_missing_part"
            }
            if descriptor.size != part.size {
                return "receipt_size"
            }
            if descriptor.sha256 != part.sha256Hex {
                return "receipt_sha256"
            }
            if descriptor.disposition != "written" && descriptor.disposition != "already_held" {
                return "receipt_disposition"
            }
        }

        return nil
    }

    private func transitionQueuedToAttentionThrowing(
        item: TransferStoredItem,
        reason: String,
        detail: String,
        transientOutcome: TransferTransientReason
    ) {
        self.clearInFlight(itemID: item.manifest.itemID, sourceKey: item.manifest.sourceKey)
        self.noteError(sourceKey: item.manifest.sourceKey, detail: detail)
        let itemID = item.manifest.itemID
        guard self.queuedItems[itemID] != nil else { return }
        do {
            let moved = try self.spool.moveQueuedItemToAttention(
                item,
                reason: reason,
                detail: detail,
                now: self.clock.wallNow()
            )
            _ = self.removeQueuedItem(id: itemID)
            self.attentionItems[moved.manifest.itemID] = moved
            self.counters.queuedCount -= 1
            self.counters.attentionCount += 1
            self.updateSourceState(moved.manifest.sourceKey) { state in
                state.counters.queuedCount -= 1
                state.counters.attentionCount += 1
            }
            self.emit(
                item: moved,
                previousState: .queued,
                nextState: .attention,
                outcome: .needsAttention,
                attempt: self.attemptCountByItemID[moved.manifest.itemID, default: 0],
                detail: detail
            )
            self.firstAttemptAtByItemID.removeValue(forKey: moved.manifest.itemID)
            transferLog.notice("transfer item needs attention \(itemID.uuidString, privacy: .public)")
        } catch {
            self.retryAfterFailedAttentionMove(
                item: item,
                error: error,
                previousState: .dispatching,
                lastOutcome: transientOutcome,
                savedDetail: transientOutcome.retryDetail
            )
        }
    }

    /// An item that couldn't be set aside stays queued and waits like any other retry, so it is
    /// never taken up again at once. The wait holds in memory when it can't be saved either, as
    /// when storage is full.
    private func retryAfterFailedAttentionMove(
        item: TransferStoredItem,
        error: Error,
        previousState: TransferRuntimeState,
        lastOutcome: TransferTransientReason,
        savedDetail: String
    ) {
        let itemID = item.manifest.itemID
        let attempt = self.attemptCountByItemID[itemID, default: 1]
        let decision = self.pacer.delay(for: TransferPacerInput(
            itemID: itemID,
            source: item.manifest.sourceKey,
            attemptCount: attempt,
            lastOutcome: lastOutcome
        ))
        let nextAttemptAt = self.clock.wallNow().addingTimeInterval(decision.delay)
        let currentManifest = self.queuedItems[itemID]?.manifest ?? item.manifest
        let updatedManifest = currentManifest.replacingNextAttemptAt(nextAttemptAt)
        var retryItem = self.queuedItems[itemID] ?? item
        var retryDetail = AppStrings.ios_transfer_retrydetail()
        do {
            let updated = try self.spool.updateQueuedManifest(updatedManifest, directoryURL: item.directoryURL)
            self.setQueuedItem(updated)
            retryItem = updated
            retryDetail = savedDetail
        } catch {
            retryItem = TransferStoredItem(manifest: updatedManifest, directoryURL: item.directoryURL)
            self.setQueuedItem(retryItem)
            transferLog.notice("transfer retry persistence failed \(itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)")
        }
        self.emit(
            item: retryItem,
            previousState: previousState,
            nextState: .queued,
            outcome: .retrying,
            attempt: attempt,
            detail: retryDetail
        )
        transferLog.notice("transfer item retrying after attention write failure \(itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)")
    }

    private func receiptShortDetail(for token: String) -> String {
        switch token {
        case "receipt_sha256":
            AppStrings.ios_transfer_receiptshortdetail2()
        case "receipt_size":
            AppStrings.ios_transfer_receiptshortdetail3()
        case "receipt_disposition":
            AppStrings.ios_transfer_receiptshortdetail6()
        case "receipt_missing_part":
            AppStrings.ios_transfer_receiptshortdetail7()
        case "receipt_extra_part":
            AppStrings.ios_transfer_receiptshortdetail8()
        case "receipt_duplicate_part":
            AppStrings.ios_transfer_receiptshortdetail9()
        case "receipt_absent":
            AppStrings.ios_transfer_receiptshortdetail5()
        case "payload_unreadable":
            AppStrings.ios_transfer_receiptshortdetail()
        default:
            AppStrings.ios_transfer_receiptshortdetail4()
        }
    }

    /// An item that can't be set aside stays queued and waits to retry. One that was never
    /// dispatched has had no attempt counted and no error noted, so both happen here.
    func moveToAttention(
        item: TransferStoredItem,
        reason: TransferAttentionReason,
        detail: String,
        refusedUnder: TransferRefusalConditions? = nil,
        savedInstanceID: String? = nil,
        wasDispatched: Bool = true
    ) {
        let itemID = item.manifest.itemID
        guard self.queuedItems[itemID] != nil else { return }
        let exportedDetail = self.exportedDetail(detail, for: reason)
        do {
            let moved = try self.spool.moveQueuedItemToAttention(
                item,
                reason: self.reasonCode(for: reason),
                detail: detail,
                journalReasonCode: reason.journalReasonCode,
                refusedUnder: refusedUnder,
                importReviewState: reason.importReviewState,
                importPreviewKind: reason.importPreviewKind,
                importID: reason.importID,
                savedInstanceID: savedInstanceID,
                retryable: reason.retryable,
                now: self.clock.wallNow()
            )
            _ = self.removeQueuedItem(id: item.manifest.itemID)
            self.attentionItems[moved.manifest.itemID] = moved
            self.counters.queuedCount -= 1
            self.counters.attentionCount += 1
            self.updateSourceState(moved.manifest.sourceKey) { state in
                state.counters.queuedCount -= 1
                state.counters.attentionCount += 1
            }
            self.emit(
                item: moved,
                previousState: .queued,
                nextState: .attention,
                outcome: .needsAttention,
                attempt: self.attemptCountByItemID[moved.manifest.itemID, default: 0],
                detail: exportedDetail
            )
            self.firstAttemptAtByItemID.removeValue(forKey: moved.manifest.itemID)
            self.scheduleStatusUpdate(summary: AppStrings.ios_transfer_needsattention())
        } catch {
            if !wasDispatched {
                self.attemptCountByItemID[itemID, default: 0] += 1
                self.noteError(sourceKey: item.manifest.sourceKey, detail: exportedDetail)
            }
            self.retryAfterFailedAttentionMove(
                item: item,
                error: error,
                previousState: wasDispatched ? .dispatching : .queued,
                lastOutcome: .transport(exportedDetail),
                savedDetail: exportedDetail
            )
            self.scheduleStatusUpdate(summary: self.lastEventSummary)
        }
    }

    func scheduleRetryTimer() {
        self.retrySleepTask?.cancel()
        self.retrySleepTask = nil
        guard !self.paused else { return }
        let wallNow = self.clock.wallNow()
        // What was due when the last look began waits for something else, and looking again wouldn't
        // help it. What came due since goes at once.
        let backoff = self.backoffPending(now: wallNow, after: min(self.workPassStartedAt, wallNow))
        guard let soonest = backoff.soonest else { return }
        if soonest <= wallNow { return self.scheduleWork() }
        let delay = TransferClockMath.sleepDurationUntil(
            nextAttemptAt: soonest,
            wallNow: wallNow,
            maxDelay: self.pacer.defaults.maxDelay
        )
        self.retrySleepTask = Task { [clock] in
            await clock.sleep(for: .nanoseconds(Int64(delay * 1_000_000_000)))
            self.retryTimerFired()
        }
    }

    private func retryTimerFired() {
        self.retrySleepTask = nil
        self.scheduleWork()
    }

    private func phase(for manifest: TransferManifest) -> TransferEndpointPhase {
        switch manifest.endpoint.destinationKind {
        case .glow, .observerIngest:
            return .observerIngest
        case .saveThenStart:
            if manifest.saveThenStart?.phase == .startPending {
                return .start(saveResult: manifest.saveThenStart)
            }
            return .save
        }
    }
}

extension TransferEngine {
    func updateSourceState(_ sourceKey: String, _ update: (inout TransferSourceRuntimeState) -> Void) {
        var state = self.sourceStates[sourceKey, default: TransferSourceRuntimeState()]
        update(&state)
        self.sourceStates[sourceKey] = state
    }

    /// Clears in-flight state for `itemID`. The per-source counter is
    /// decremented only if this call is the one that actually removed the item
    /// from `inFlight`, so a drop during a `dispatch()` suspension cannot
    /// double-decrement.
    func clearInFlight(itemID: UUID, sourceKey: String) {
        self.inFlightSourceKeys.removeValue(forKey: itemID)
        self.inFlightAttemptTokenByItemID.removeValue(forKey: itemID)
        self.inFlightBytesSentByItemID.removeValue(forKey: itemID)
        defer { self.attemptEnded(itemID: itemID) }
        guard self.inFlight.remove(itemID) != nil else {
            self.counters.inFlightCount = self.inFlight.count
            return
        }
        self.counters.inFlightCount = self.inFlight.count
        self.updateSourceState(sourceKey) { state in
            state.counters.inFlightCount -= 1
        }
    }

    func currentDispatchDecision() -> TransferDispatchDecision {
        self.currentDispatchAssessment().decision
    }

    private func currentDispatchAssessment() -> TransferDispatchAssessment {
        guard let conditions else {
            return TransferDispatchAssessment(decision: TransferDispatchDecision(
                maxConcurrent: self.maxConcurrent,
                interItemDelay: .zero,
                paused: false
            ), logState: nil)
        }
        let currentConditions = conditions.current()
        let decision = self.dispatchPolicy.decide(
            conditions: currentConditions,
            mode: self.pacingMode
        )
        return TransferDispatchAssessment(
            decision: decision,
            logState: TransferDispatchLogState(
                decision: decision,
                conditions: currentConditions,
                mode: self.pacingMode
            )
        )
    }

    private func logDispatchDecisionIfChanged(_ logState: TransferDispatchLogState?) {
        guard let logState else { return }
        if self.lastLoggedDispatchDecision?.decision == logState.decision {
            self.lastLoggedDispatchDecision = logState
            return
        }
        self.lastLoggedDispatchDecision = logState
        transferLog.notice(
            """
            transfer dispatch policy thermal=\(thermalStateString(logState.conditions.thermalState), privacy: .public) \
            low-power=\(String(logState.conditions.lowPowerModeEnabled), privacy: .public) \
            expensive=\(String(logState.conditions.isExpensive), privacy: .public) \
            constrained=\(String(logState.conditions.isConstrained), privacy: .public) \
            mode=\(transferPacingModeString(logState.mode), privacy: .public) \
            max-concurrent=\(logState.decision.maxConcurrent, privacy: .public) \
            delay=\(transferDispatchDelayString(logState.decision.interItemDelay), privacy: .public) \
            paused=\(String(logState.decision.paused), privacy: .public)
            """
        )
    }

    func applyPolicyPause(_ paused: Bool) {
        guard self.policyPaused != paused else { return }
        self.policyPaused = paused
        if paused {
            let thermal = self.conditions?.current().thermalState ?? .nominal
            let detail = AppStrings.ios_transfer_detail2("\(thermalStateString(thermal))")
            self.emitEngineEvent(outcome: .paused, detail: detail)
            transferLog.notice("transfer policy paused \(detail, privacy: .public)")
            self.scheduleStatusUpdate(summary: detail)
        } else {
            self.emitEngineEvent(outcome: .resumed, detail: AppStrings.ios_transfer_applypolicypause())
            transferLog.notice("transfer policy resumed")
            self.scheduleStatusUpdate(summary: AppStrings.ios_transfer_applypolicypause())
        }
    }

    func backoffPending(now: Date, after: Date? = nil) -> (count: Int, soonest: Date?) {
        let dates = self.backoffPendingItems(now: now, after: after).compactMap { $0.manifest.nextAttemptAt }
        return (dates.count, dates.min())
    }

    func backoffPendingItems(now: Date, after: Date? = nil) -> [TransferStoredItem] {
        let latestAttemptAt = now.addingTimeInterval(self.pacer.defaults.maxDelay)
        return self.queuedItems.values.compactMap { item in
            guard !self.inFlight.contains(item.manifest.itemID),
                  let next = item.manifest.nextAttemptAt,
                  next > after ?? now,
                  next <= latestAttemptAt
            else {
                return nil
            }
            return item
        }
    }

    func refreshEndpointHoldForBackoff(now: Date) async {
        guard self.inFlight.isEmpty,
              let item = self.backoffPendingItems(now: now).sorted(by: self.itemSort).first
        else {
            return
        }
        let resolution = await self.endpointResolver.resolve(item.manifest.endpoint)
        switch resolution {
        case .available:
            self.markEndpointAvailable()
        case .unavailable(let detail):
            self.markEndpointHeld(detail: detail)
        }
    }

    func snapshot(for item: TransferStoredItem) -> TransferItemSnapshot {
        let state: TransferRuntimeState
        if self.attentionItems[item.manifest.itemID] != nil {
            state = .attention
        } else if self.inFlight.contains(item.manifest.itemID) {
            state = .dispatching
        } else if self.authHeldSources.contains(item.manifest.sourceKey) {
            state = .held
        } else {
            state = .queued
        }
        let refusalPaced = state == .attention
            && self.refusalVerdict(for: item, now: self.clock.wallNow()) == .paced
        return TransferItemSnapshot(
            manifest: item.manifest,
            state: state,
            attempts: self.attemptCountByItemID[item.manifest.itemID, default: 0],
            refusalPaced: refusalPaced,
            resumableProgress: state == .attention ? nil : self.resumableProgress(for: item)
        )
    }

    /// What a refusal of this item received now would be recorded under. A shared file has no day
    /// or segment of its own, so those stay empty.
    func currentRefusalConditions(for manifest: TransferManifest) -> TransferRefusalConditions {
        let ingest = manifest.observerIngest
        return TransferRefusalConditions(
            appBuild: self.appBuild,
            pairingIdentity: self.connectedPairingIdentity ?? self.followedPairingIdentity,
            journalVersion: self.journalVersion,
            endpointPath: manifest.endpoint.path,
            source: manifest.source,
            day: ingest?.day ?? "",
            segment: ingest?.segment ?? "",
            ingestProtocolVersion: ingest?.ingestProtocolVersion
        )
    }

    func refusalVerdict(for item: TransferStoredItem, now: Date) -> TransferRefusalPacing.Verdict {
        guard let attention = item.manifest.attention else { return .unsettled }
        return TransferRefusalPacing.verdict(
            for: attention,
            current: self.currentRefusalConditions(for: item.manifest),
            now: now
        )
    }

    func noteDelivered(bytes: Int, sourceKey: String, at: Date) {
        self.aggregateByteWindow.noteDelivered(bytes: bytes, at: at)
        self.updateSourceState(sourceKey) { state in
            state.noteDelivered(bytes: bytes, at: at)
        }
    }

    func noteError(sourceKey: String, detail: String) {
        self.updateSourceState(sourceKey) { state in
            state.noteError(detail: detail, at: self.clock.wallNow())
        }
    }

    func deliveredByteCount(for item: TransferStoredItem) -> Int {
        item.manifest.payloadParts.reduce(0) { total, part in
            if let byteCount = part.byteCount {
                return total + byteCount
            }
            guard let byteCount = try? self.spool.payloadByteCount(for: part, in: item) else {
                return total
            }
            return total + byteCount
        }
    }

    func emitRecoveryDiagnostic(_ diagnostic: TransferRecoveryDiagnostic) {
        self.lastEventSummary = diagnostic.detail
        self.diagnosticsSink(TransferDiagnosticEvent(
            source: diagnostic.source,
            itemID: diagnostic.itemID,
            previousState: diagnostic.previousState,
            nextState: diagnostic.nextState,
            outcome: diagnostic.outcome,
            attempt: 0,
            shortDetail: diagnostic.detail,
            at: self.clock.wallNow()
        ))
    }

    func launchDeliveredHook(for manifest: TransferManifest, successKind: TransferSuccessKind, attempt: Int) {
        guard let hook = self.deliveredHooks[manifest.sourceKey] else { return }
        let diagnosticsSink = self.diagnosticsSink
        let at = self.clock.wallNow()
        Task.detached {
            do {
                try await hook(manifest, successKind)
            } catch {
                diagnosticsSink(TransferDiagnosticEvent(
                    source: manifest.sourceKey,
                    itemID: manifest.itemID,
                    previousState: .delivered,
                    nextState: .delivered,
                    outcome: .hookFailed,
                    attempt: attempt,
                    shortDetail: AppStrings.ios_transfer_hookfailed(),
                    at: at
                ))
            }
        }
    }

    func band(for manifest: TransferManifest, wallNow: Date) -> TransferPriorityBand {
        if manifest.createdAt >= wallNow.addingTimeInterval(-(15 * 60)) {
            return .fresh
        }
        switch manifest.priority.basePriority {
        case .high:
            return .high
        case .normal:
            return .normal
        case .low:
            return .low
        }
    }

    func itemSort(_ lhs: TransferStoredItem, _ rhs: TransferStoredItem) -> Bool {
        if lhs.manifest.createdAt == rhs.manifest.createdAt {
            return lhs.manifest.itemID.uuidString < rhs.manifest.itemID.uuidString
        }
        return lhs.manifest.createdAt < rhs.manifest.createdAt
    }

    func preflightBody(item: TransferStoredItem, phase: TransferEndpointPhase) throws {
        switch phase {
        case .observerIngest:
            return
        case .save:
            guard item.manifest.payloadParts.count == 1,
                  let part = item.manifest.payloadParts.first
            else {
                throw TransferBodyBuildError.malformedManifest(AppStrings.ios_transfer_saverequiresonepayload())
            }
            switch part.kind {
            case .text, .file:
                return
            case .audio, .location, .screen:
                throw TransferBodyBuildError.malformedManifest(AppStrings.ios_transfer_unsupportedsavepayload())
            }
        case .start(let state):
            guard let savedPath = state?.savedPath, !savedPath.isEmpty,
                  let savedTimestamp = state?.savedTimestamp,
                  ImportReply.matchesStagedPath(savedPath, timestamp: savedTimestamp)
            else {
                throw TransferBodyBuildError.malformedManifest(AppStrings.ios_transfer_missingsaveresult())
            }
        }
    }

    func handleBodyBuildFailure(_ error: Error, item: TransferStoredItem) {
        let reason = self.attentionReason(for: error)
        let detail = self.shortDetail(for: reason)
        self.moveToAttention(item: item, reason: reason, detail: detail)
        self.clearInFlight(itemID: item.manifest.itemID, sourceKey: item.manifest.sourceKey)
        let exportedDetail = self.exportedDetail(detail, for: reason)
        self.noteError(sourceKey: item.manifest.sourceKey, detail: exportedDetail)
        transferLog.notice("transfer body unavailable \(item.manifest.itemID.uuidString, privacy: .public) \(exportedDetail, privacy: .public)")
        self.scheduleStatusUpdate(summary: AppStrings.ios_transfer_needsattention())
    }

    func markEndpointHeld(detail: String) {
        guard !self.endpointHeld else { return }
        self.endpointHeld = true
        self.emitEngineEvent(outcome: .held, detail: AppStrings.ios_transfer_markendpointheld())
        transferLog.notice("transfer endpoint unavailable \(detail, privacy: .public)")
        self.scheduleStatusUpdate(summary: "held")
    }

    func markEndpointAvailable() {
        guard self.endpointHeld else { return }
        self.endpointHeld = false
        self.emitEngineEvent(outcome: .resumed, detail: AppStrings.ios_transfer_markendpointavailable())
        transferLog.notice("transfer endpoint available")
        self.scheduleStatusUpdate(summary: "resumed")
    }

    func emit(
        item: TransferStoredItem,
        previousState: TransferRuntimeState,
        nextState: TransferRuntimeState,
        outcome: TransferDiagnosticOutcomeSummary,
        attempt: Int,
        detail: String
    ) {
        self.lastEventSummary = detail
        if nextState == .attention, previousState != .attention, let hook = self.attentionHooks[item.manifest.sourceKey] {
            let manifest = item.manifest
            Task.detached {
                await hook(manifest)
            }
        } else if previousState == .attention, nextState == .queued, let hook = self.requeuedHooks[item.manifest.sourceKey] {
            let manifest = item.manifest
            Task.detached {
                await hook(manifest)
            }
        }
        let now = self.clock.wallNow()
        let elapsed: TimeInterval?
        if let startedAt = self.firstAttemptAtByItemID[item.manifest.itemID] {
            elapsed = now.timeIntervalSince(startedAt)
        } else {
            elapsed = nil
        }
        self.diagnosticsSink(TransferDiagnosticEvent(
            source: item.manifest.sourceKey,
            itemID: item.manifest.itemID,
            previousState: previousState,
            nextState: nextState,
            outcome: outcome,
            attempt: attempt,
            shortDetail: detail,
            at: now,
            elapsedSinceFirstAttempt: elapsed
        ))
    }

    func emitEngineEvent(outcome: TransferDiagnosticOutcomeSummary, detail: String) {
        self.lastEventSummary = detail
        self.diagnosticsSink(TransferDiagnosticEvent(
            source: "engine",
            itemID: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
            previousState: .held,
            nextState: self.nextState(forEngineOutcome: outcome),
            outcome: outcome,
            attempt: 0,
            shortDetail: detail,
            at: self.clock.wallNow()
        ))
    }

    func scheduleStatusUpdate(summary: String?) {
        self.lastEventSummary = summary ?? self.lastEventSummary
        guard self.statusMirror != nil else { return }
        self.hasPendingStatusUpdate = true
        self.armScheduledStatusUpdate()
    }

    private func armScheduledStatusUpdate() {
        guard self.statusMirror != nil, self.statusUpdateTask == nil, !self.statusUpdateApplying else { return }
        let delay = self.statusCoalescingDelay
        self.statusUpdateTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self else { return }
            await self.applyScheduledStatusUpdate()
        }
    }

    private func applyStatusSnapshot(_ snapshot: TransferStatusSnapshot) async {
        guard let statusMirror = self.statusMirror else { return }
        await statusMirror.apply(snapshot: snapshot)
        await self.notifyUploadProgressObserver()
    }

    /// Applies one snapshot per coalescing window. Changes that arrive while it
    /// applies wait for the next window, so a burst costs the main actor one
    /// update per window rather than one per item.
    private func applyScheduledStatusUpdate() async {
        guard !Task.isCancelled else { return }
        self.statusUpdateTask = nil
        guard self.hasPendingStatusUpdate, self.statusMirror != nil else { return }
        self.hasPendingStatusUpdate = false
        self.statusUpdateApplying = true
        let snapshot = self.snapshot()
        await self.applyStatusSnapshot(snapshot)
        self.statusUpdateApplying = false
        if self.hasPendingStatusUpdate {
            self.armScheduledStatusUpdate()
        }
    }

    /// Applies every pending status update before returning, for callers whose
    /// next step reads the mirror. Any armed coalescing timer is cancelled so
    /// it does not fire redundantly after the flush.
    func flushStatusUpdate() async {
        self.statusUpdateTask?.cancel()
        self.statusUpdateTask = nil
        guard self.statusMirror != nil else {
            self.hasPendingStatusUpdate = false
            return
        }
        while self.hasPendingStatusUpdate {
            self.statusUpdateTask?.cancel()
            self.statusUpdateTask = nil
            self.hasPendingStatusUpdate = false
            let snapshot = self.snapshot()
            await self.applyStatusSnapshot(snapshot)
        }
    }

    func nextState(forEngineOutcome outcome: TransferDiagnosticOutcomeSummary) -> TransferRuntimeState {
        switch outcome {
        case .paused:
            return .paused
        case .held:
            return .held
        default:
            return .queued
        }
    }

    func attentionReason(for error: Error) -> TransferAttentionReason {
        if let bodyError = error as? TransferBodyBuildError {
            switch bodyError {
            case .missingObserverMetadata:
                return .malformedManifest(AppStrings.ios_transfer_missingsourcedetails())
            case .missingPayload(let detail):
                return .missingPayload(detail)
            case .malformedManifest(let detail):
                return .malformedManifest(detail)
            case .saveRequestUnsupported:
                return .malformedManifest(AppStrings.ios_transfer_attentionreason())
            }
        }
        if error is ObserverIngestMultipartBodyError {
            return .missingPayload(AppStrings.ios_transfer_attentionreason2())
        }
        return .missingPayload(String(describing: error))
    }

    func reasonCode(for reason: TransferAttentionReason) -> String {
        switch reason {
        case .httpClientError, .importPreviewRefused:
            return TransferAttentionReason.httpClientErrorCode
        case .importReviewRequired:
            return TransferAttentionReason.importReviewRequiredCode
        case .resumableFault:
            return TransferAttentionReason.resumableFaultCode
        case .decodeFailed:
            return "decode_failed"
        case .missingPayload:
            return TransferAttentionReason.missingPayloadCode
        case .malformedManifest:
            return "malformed_manifest"
        }
    }

    func shortDetail(for reason: TransferAttentionReason) -> String {
        reason.ownerSafeDetail
    }

    /// What the event log and the last error may say about an item moved to attention.
    func exportedDetail(_ detail: String, for reason: TransferAttentionReason) -> String {
        TransferAttentionReason.exportedDetail(
            detail, reason: self.reasonCode(for: reason), journalReasonCode: reason.journalReasonCode
        )
    }
}

extension TransferEngine {
    /// For a source that keeps its own copy of a glow until this queue has the same one, on disk.
    /// A glow that is handed over twice is sent twice at worst, and the journal then answers with its receipt.
    func takeGlow(_ manifest: TransferManifest, files: [String: URL]) async -> GlowHandOver {
        if let answer = self.answerIfHeld(manifest) { return answer }
        do {
            guard try await self.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files) == .enqueued else {
                return self.isRemovedByOwner(manifest.itemID) ? .letGo : .wait("it is on disk and not loaded")
            }
        } catch {
            return .wait(String(describing: error))
        }
        // That took a moment. A glow that is no longer here has been delivered.
        return self.answerIfHeld(manifest) ?? .letGo
    }

    private func answerIfHeld(_ manifest: TransferManifest) -> GlowHandOver? {
        if self.isRemovedByOwner(manifest.itemID) { return .letGo }
        guard let item = self.queuedItems[manifest.itemID] ?? self.attentionItems[manifest.itemID] else { return nil }
        guard item.manifest.payloadParts.map(\.contentHash) == manifest.payloadParts.map(\.contentHash) else {
            return .another
        }
        do {
            try self.spool.flush(item)
            return .letGo
        } catch {
            return .wait("not flushed: \(error)")
        }
    }

    // One bounded request per dispatch. Progress belongs to this particular pairing.
    private func dispatchGlow(_ item: TransferStoredItem, pairing: String?) async {
        let id = item.manifest.itemID
        let parts = item.manifest.payloadParts
        guard let glowCapability, item.manifest.sourceKey == "glow",
              case .available(let endpoint) = await self.endpointResolver.resolve(item.manifest.endpoint),
              let owner = endpoint.dispatchOwner, let port = endpoint.port else {
            self.clearInFlight(itemID: id, sourceKey: item.manifest.sourceKey)
            self.scheduleWork()
            return
        }
        var result = TransferHTTPResult(statusCode: nil, issue: .cancelled)
        do {
            if item.manifest.meta != .string("received") {
                let session = item.manifest.glowSession
                let isWatchGlow = item.manifest.isWatchGlow
                let isOpusGlow = item.manifest.isOpusGlow
                if !isWatchGlow {
                    try GlowDraft.retire(id, session: session)
                }
                let answer = await glowCapability(port)
                if answer == nil { try self.transport.checkTimeCalled() }
                guard let listed = answer, !self.paused, self.inFlight.contains(id),
                      await self.endpointResolver.isCurrent(endpoint) else { throw CancellationError() }
                guard listed else {
                    await self.glowWithdrawn(owner)
                    throw CancellationError()
                }
                if isWatchGlow, let capability = isOpusGlow ? self.opusGlowCapability : self.watchGlowCapability {
                    let watchAnswer = await capability(port)
                    if watchAnswer == nil { try self.transport.checkTimeCalled() }
                    guard let watchListed = watchAnswer, !self.paused, self.inFlight.contains(id),
                          await self.endpointResolver.isCurrent(endpoint) else { throw CancellationError() }
                    if !watchListed {
                        // A pre-upgrade journal without `"glow_watch"` or `"glow_opus"` backs off cleanly
                        // without withdrawing phone Glow or tight-spinning on cancellation.
                        result = TransferHTTPResult(statusCode: 503, issue: nil)
                        await self.handleCompletion(itemID: id, result: result, phase: .observerIngest, endpoint: endpoint, pairing: pairing)
                        return
                    }
                }
                let key = try owner.ownerID.uuidString + "/" + (owner.journalInstanceID ?? owner.credentialCID) + "/" + GlowOwner.stamp()
                var index = 0
                if case .object(let progress) = item.manifest.meta,
                   progress["pairing"] == .string(key), case .int(let next) = progress["next"] {
                    index = next
                }
                guard parts.count >= 2, parts.indices.contains(index) else { throw URLError(.cannotDecodeRawData) }
                let finish = index == parts.count - 1
                let part = parts[index]
                let body = try self.spool.payloadData(for: part, in: item)
                let digest = GlowWire.digest(body)
                guard body.count <= GlowWire.maxBody, digest == part.contentHash,
                      part.filename == (finish ? "finish.json" : "part-\(index).json") else {
                    throw URLError(.cannotDecodeRawData)
                }
                var headers = ["X-Solstone-Protocol-Version": "3", "Content-Type": "application/json"]
                if finish { headers["X-Solstone-Glow-Session"] = session?.uuidString.lowercased() }
                result = await self.transport.sendRawRequest(
                    method: "POST", path: GlowWire.root + (finish ? "/finish" : "/part"),
                    headers: headers, body: body, endpoint: endpoint
                )
                guard await self.endpointResolver.isCurrent(endpoint), self.inFlight.contains(id),
                      var manifest = self.queuedItems[id]?.manifest else { throw CancellationError() }
                let receipt = GlowWire.received(result, id: id, index: finish ? nil : index, digest: digest)
                let refusal = try? JSONDecoder().decode([String: JSONValue].self, from: result.data)
                let reason = refusal?["reason_code"] ?? refusal?["error"]
                let reset = result.statusCode == 409 && reason == .string("glow_incomplete")
                if receipt || reset {
                    var progress: [String: JSONValue] = ["pairing": .string(key), "next": .int(reset ? 0 : index + 1)]
                    if let session { progress["session"] = .string(session.uuidString.lowercased()) }
                    if isWatchGlow { progress["device"] = .string(GlowWire.Device.watch.rawValue) }
                    if isOpusGlow { progress["codec"] = .string(GlowWire.opus) }
                    if finish && receipt && isWatchGlow { self.receivedWatchGlowIDs.insert(id) }
                    manifest.meta = finish && receipt ? .string("received") : .object(progress)
                    self.setQueuedItem(try self.spool.updateQueuedManifest(manifest, directoryURL: item.directoryURL))
                    if !finish && receipt {
                        self.attemptCountByItemID[id] = 0
                        self.clearInFlight(itemID: id, sourceKey: manifest.sourceKey)
                        self.scheduleWork()
                        return
                    }
                }
                if reset || reason == .string("glow_ahead") { result.statusCode = 503 }
            }
        } catch {
            result = TransferHTTPResult(statusCode: nil, issue: LoopbackGuard.isBecauseTimeWasCalled(error) ? .timeCalled : .cancelled)
        }
        await self.handleCompletion(itemID: id, result: result, phase: .observerIngest, endpoint: endpoint, pairing: pairing)
    }
}
