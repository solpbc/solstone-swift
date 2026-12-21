// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

private let watchRelaySenderLog = Logger(subsystem: "app.solstone.swift", category: "watch-relay")

nonisolated enum WatchRelayACK {
    static let typeKey = "type"
    static let idKey = "id"
    static let type = "watch_segment_ack"

    static func userInfo(id: UUID) -> [String: Any] {
        [
            Self.typeKey: Self.type,
            Self.idKey: id.uuidString,
        ]
    }
}

/// The phone explicitly classifies every requested ID. An absent reply is never a negative.
nonisolated struct WatchRelayReceipts: Codable, Sendable {
    static let query = "watch_receipts_query_v1"
    static let reply = "watch_receipts_reply_v1"
    static let limit = 64

    let token: UUID
    let ids: [UUID]
    let unknown: [UUID]?
    let deliveries: [UUID: Date]

    func userInfo() -> [String: Any]? {
        guard let data = try? PropertyListEncoder().encode(self) else { return nil }
        return [WatchRelayACK.typeKey: self.unknown == nil ? Self.query : Self.reply, "receipts": data]
    }

    static func decode(_ info: [String: Any], type: String) -> Self? {
        guard info[WatchRelayACK.typeKey] as? String == type,
              let data = info["receipts"] as? Data, data.count <= 8192,
              let packet = try? PropertyListDecoder().decode(Self.self, from: data),
              (packet.unknown == nil) == (type == Self.query) else { return nil }
        let all = packet.ids + (packet.unknown ?? [])
        guard (1...Self.limit).contains(all.count), Set(all).count == all.count,
              Set(packet.deliveries.keys) == Set(all) else { return nil }
        return packet
    }
}

/// A retry cursor, never evidence for deletion. Delivery identity travels with the reply
/// so a late answer still works after rotation or a relaunch.
private nonisolated struct PendingWatchReceipts: Codable {
    let token: UUID
    let sentAt: Date
    let lastID: UUID
    var answered = false
}

nonisolated struct WatchRelayWindowState: Codable, Equatable, Sendable {
    var hearBackWindowStart: Date?
    var lastHearBackSampleAt: Date?
}

@MainActor
final class WatchRelaySender {
    // 15 min — 900s of accumulated hear-back time (sticky window, sparse passes count)
    // sits between relayStuckThreshold/handoffStuckThreshold 600s and orphanStuckThreshold 1800s
    // so a stranded .delivered self-heals before the orphan alarm without fighting a merely-slow ACK.
    // One constant, no config.
    private static let deliveredDeadline: TimeInterval = 900
    private static let livenessStallThreshold: TimeInterval = 1800
    /// Delivery attempts after which a recording stops holding newer ones back.
    static let orderedAttemptLimit = 3
    private static let abandonedRetention: TimeInterval = 7 * 24 * 60 * 60 // 7 days

    var onStateChanged: (@MainActor () -> Void)?

    private let paths: WatchCaptureStoragePaths
    private let storageActor: WatchCaptureStorageActor
    private let session: any WatchConnectivitySession
    private let clock: @MainActor @Sendable () -> Date
    private let signposter: any WatchSignposting
    private var relayCallbackTail: Task<Void, Never> = Task {}
    private var drainOwnerTask: Task<Void, Never>?
    private var queuedDrainTask: Task<Void, Never>?
    private var queuedDrainTrigger: RelayTrigger?

    private(set) var hearBackWindowStart: Date?
    private var lastHearBackSampleAt: Date?
    private var sampledThisProcess = false
    private var persistedWindowState: WatchRelayWindowState?
    private var activeLivenessCancels: Set<UUID> = []
    private var activeMissingMetadataCancels: Set<UUID> = []
    private var pendingReceipts: PendingWatchReceipts?
    private var recentlyAcknowledgedIDs: [UUID] = []

    init(
        paths: WatchCaptureStoragePaths,
        storageActor: WatchCaptureStorageActor,
        session: any WatchConnectivitySession,
        clock: @escaping @MainActor @Sendable () -> Date = Date.init,
        signposter: any WatchSignposting = WatchSignpost.live
    ) {
        self.paths = paths
        self.storageActor = storageActor
        self.session = session
        self.clock = clock
        self.signposter = signposter
        if let data = try? Data(contentsOf: self.receiptsURL) {
            self.pendingReceipts = try? JSONDecoder().decode(PendingWatchReceipts.self, from: data)
        }
        self.session.onReceiveUserInfo = { [weak self] userInfo in
            self?.enqueueRelayCallback { [weak self] in
                await self?.handleUserInfo(userInfo)
            }
        }
        self.session.onFileTransferFinished = { [weak self] completion in
            self?.enqueueRelayCallback { [weak self] in
                await self?.handleFileTransferFinished(completion)
            }
        }
    }

    private var windowSidecarURL: URL {
        self.paths.rootURL.appendingPathComponent(".relay-window.json", isDirectory: false)
    }

    private func readWindowSidecar() -> WatchRelayWindowState? {
        guard let data = try? Data(contentsOf: self.windowSidecarURL),
              let state = try? JSONDecoder().decode(WatchRelayWindowState.self, from: data)
        else {
            return nil
        }
        return state
    }

    private func persistWindowSidecarIfNeeded() {
        let current = WatchRelayWindowState(
            hearBackWindowStart: self.hearBackWindowStart,
            lastHearBackSampleAt: self.lastHearBackSampleAt
        )
        if current.hearBackWindowStart == nil, current.lastHearBackSampleAt == nil, self.persistedWindowState == nil {
            return
        }
        guard current != self.persistedWindowState else { return }
        if current.hearBackWindowStart == nil, current.lastHearBackSampleAt == nil {
            try? FileManager.default.removeItem(at: self.windowSidecarURL)
            self.persistedWindowState = nil
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(current) {
            try? FileManager.default.createDirectory(at: self.paths.rootURL, withIntermediateDirectories: true)
            try? data.write(to: self.windowSidecarURL, options: .atomic)
            self.persistedWindowState = current
        }
    }

    private func updateHearBackWindow(now: Date) {
        let isReachable = self.session.isReachable
        if !self.sampledThisProcess {
            self.sampledThisProcess = true
            let sidecar = self.readWindowSidecar()
            self.persistedWindowState = sidecar
            if isReachable {
                if let sidecar,
                   let sidecarStart = sidecar.hearBackWindowStart,
                   let sidecarSample = sidecar.lastHearBackSampleAt,
                   now.timeIntervalSince(sidecarSample) < Self.deliveredDeadline {
                    self.hearBackWindowStart = sidecarStart
                } else {
                    self.hearBackWindowStart = now
                }
                self.lastHearBackSampleAt = now
            } else {
                self.hearBackWindowStart = nil
                self.lastHearBackSampleAt = nil
            }
        } else {
            if !isReachable {
                self.hearBackWindowStart = nil
            } else {
                if self.hearBackWindowStart == nil {
                    self.hearBackWindowStart = now
                }
                self.lastHearBackSampleAt = now
            }
        }
        self.persistWindowSidecarIfNeeded()
    }

    func waitForRelayCallbacks() async {
        await self.relayCallbackTail.value
    }

    func requestDrain(trigger: RelayTrigger) async {
        let request = self.signposter.begin(
            .relayDrainRequest,
            fields: WatchSignpostFields(trigger: trigger)
        )
        if let queuedDrainTask = self.queuedDrainTask {
            self.queuedDrainTrigger = trigger
            self.signposter.end(
                request,
                fields: WatchSignpostFields(trigger: trigger, result: .mergedFollowUp)
            )
            await queuedDrainTask.value
            return
        }
        if let drainOwnerTask = self.drainOwnerTask {
            self.queuedDrainTrigger = trigger
            let followUp = Task { @MainActor [weak self] in
                await drainOwnerTask.value
                guard let self else { return }
                let resolvedTrigger = self.queuedDrainTrigger ?? trigger
                // Clear the queued state before B begins. A request arriving
                // while B is running must therefore schedule C, not merge into B.
                self.queuedDrainTrigger = nil
                self.queuedDrainTask = nil
                await self.startOwnedDrainPass(trigger: resolvedTrigger)
            }
            self.queuedDrainTask = followUp
            self.signposter.end(
                request,
                fields: WatchSignpostFields(trigger: trigger, result: .scheduledFollowUp)
            )
            await followUp.value
            return
        }

        self.signposter.end(
            request,
            fields: WatchSignpostFields(trigger: trigger, result: .becameOwner)
        )
        await self.startOwnedDrainPass(trigger: trigger)
    }

    private func startOwnedDrainPass(trigger: RelayTrigger) async {
        let owner = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runOwnedDrainPass(trigger: trigger)
        }
        self.drainOwnerTask = owner
        await owner.value
    }

    private func runOwnedDrainPass(trigger: RelayTrigger) async {
        defer { self.drainOwnerTask = nil }
        await self.drainPass(trigger: trigger)
    }

    private func drainPass(trigger: RelayTrigger) async {
        self.updateHearBackWindow(now: self.clock())

        var accounting = WatchRelayDrainAccounting(
            trigger: trigger,
            activation: self.relayActivation
        )
        let interval = self.signposter.begin(
            .relayDrain,
            fields: WatchSignpostFields(trigger: trigger, activation: accounting.activation)
        )
        defer {
            self.signposter.end(interval, fields: accounting.fields)
        }

        var activeScan: WatchSignpostInvocation?
        do {
            activeScan = self.signposter.begin(.relayCleanupScan)
            var catalog = await self.storageActor.scanCatalog(transactionClass: .maintenance)
            accounting.recordCatalog(rootState: catalog.rootState)
            let entries = catalog.entries
            let catalogResult = self.catalogResult(catalog.rootState)
            accounting.entryWorkload = self.workloadBand(for: catalog)
            var cleanupFailed = false
            var successfulBumps: UInt64 = 0
            for entry in entries {
                do {
                    switch entry.manifest.state {
                    case .acked, .safeToDelete:
                        let originalState = entry.manifest.state
                        try await self.deleteIfSafe(entry)
                        catalog = catalog.removingEntry(manifestID: entry.manifest.id)
                        successfulBumps += originalState == .acked ? 2 : 1
                    case .abandoned:
                        let abandonedAt = entry.manifest.abandonedAt ?? entry.manifest.startedAt
                        if self.clock().timeIntervalSince(abandonedAt) >= Self.abandonedRetention {
                            try await self.storageActor.removeItem(at: entry.directoryURL, transactionClass: .maintenance)
                            try? await self.storageActor.removeItem(at: self.bundleURL(for: entry.manifest.id), transactionClass: .maintenance)
                            catalog = catalog.removingEntry(manifestID: entry.manifest.id)
                            successfulBumps += 1
                        }
                    case .delivered:
                        let transition = try await self.refreshDeliveredDeadline(entry)
                        if transition.didChange {
                            catalog = catalog.replacingEntry(transition.entry)
                            successfulBumps += 1
                        }
                    case .captured, .persisted, .finalized, .queued, .transferring:
                        break
                    }
                } catch {
                    cleanupFailed = true
                    accounting.failureCount += 1
                    watchRelaySenderLog.error(
                        "watch relay segment cleanup failed id=\(entry.manifest.id.uuidString, privacy: .public): \(String(describing: error), privacy: .private)"
                    )
                }
            }
            self.signposter.end(
                activeScan,
                fields: WatchSignpostFields(
                    result: catalogResult == .failed ? .failed : (cleanupFailed ? .partial : catalogResult)
                )
            )
            activeScan = nil

            guard self.session.activationState == .activated else { return }

            activeScan = self.signposter.begin(.relayQueueReconciliation)
            let reusedCatalog = catalog
            let fallbackNeeded = await self.storageActor.needsCatalogFallbackRescan(
                snapshot: reusedCatalog,
                successfulBumps: successfulBumps
            )
            let refreshedCatalog: WatchCaptureCatalog
            if fallbackNeeded {
                refreshedCatalog = await self.storageActor.scanCatalog(transactionClass: .maintenance)
            } else {
                refreshedCatalog = reusedCatalog
            }
            accounting.recordCatalog(rootState: refreshedCatalog.rootState)
            let refreshedEntries = refreshedCatalog.entries
            self.queryOverdueReceipts(in: refreshedEntries)
            let refreshedCatalogResult = self.catalogResult(refreshedCatalog.rootState)
            accounting.refreshedWorkload = self.workloadBand(for: refreshedCatalog)
            accounting.transferCandidateCount = refreshedCatalog.canInferUUIDAbsence
                ? refreshedEntries.reduce(into: 0) { count, entry in
                    if entry.manifest.state == .queued || entry.manifest.state == .transferring {
                        count += 1
                    }
                }
                : nil
            let observations = self.session.outstandingFileTransfers.filter { $0.snapshot.kind == nil }
            let outstanding = self.groupedOutstandingFileTransfers(observations)
            if !(await self.recordQueueReconciliation(entries: refreshedEntries, observations: observations)) {
                accounting.failureCount += 1
            }
            self.signposter.end(
                activeScan,
                fields: WatchSignpostFields(
                    result: fallbackNeeded
                        ? (refreshedCatalogResult == .failed
                            ? .failed
                            : (accounting.failureCount > 0 ? .partial : refreshedCatalogResult))
                        : .cached
                )
            )
            activeScan = nil
            var manifestStatesByID: [UUID: WatchSegmentState] = [:]
            for entry in refreshedEntries {
                manifestStatesByID[entry.manifest.id] = entry.manifest.state
            }

            // Recordings go to the phone one at a time, oldest first, so the
            // phone receives them in the order they were captured. A recording
            // that keeps failing stops holding the rest back.
            var holdsLine = false
            for entry in refreshedEntries {
                let group = outstanding.grouped[entry.manifest.id] ?? []
                let transition = self.signposter.begin(.relaySegmentTransition)
                do {
                    switch entry.manifest.state {
                    case .abandoned:
                        self.cancelAll(group)
                    case .queued, .transferring:
                        var currentEntry = entry
                        let now = self.clock()
                        // A segment is offered to the phone until the phone confirms it has it:
                        // no attempt count or elapsed effort ends delivery or deletes its audio.
                        let uncancelledGroup = group.filter { !$0.snapshot.progress.isCancelled }

                        if currentEntry.manifest.state == .transferring,
                           let windowStart = self.hearBackWindowStart,
                           let primaryObs = uncancelledGroup.first {
                            if primaryObs.attemptIDState == .missing || primaryObs.attemptIDState == .unparseable {
                                if let attemptID = primaryObs.attemptID {
                                    self.activeLivenessCancels.insert(attemptID)
                                } else {
                                    self.activeMissingMetadataCancels.insert(entry.manifest.id)
                                }
                                primaryObs.cancel()
                            } else {
                                let currentProgress = primaryObs.snapshot.progress.fractionCompleted ?? (primaryObs.snapshot.progress.totalUnitCount > 0 ? Double(primaryObs.snapshot.progress.completedUnitCount) / Double(primaryObs.snapshot.progress.totalUnitCount) : 0.0)
                                let lastProgress = currentEntry.manifest.relayLastProgress ?? 0.0
                                if currentProgress > lastProgress {
                                    let progressTransition = try await self.storageActor.updateRelayProgress(
                                        currentEntry,
                                        progress: currentProgress,
                                        progressAt: now
                                    )
                                    if progressTransition.didChange {
                                        currentEntry = progressTransition.entry
                                    }
                                } else {
                                    let progressBaseline = currentEntry.manifest.relayLastProgressAt ?? primaryObs.attemptStartedAt ?? windowStart
                                    if now.timeIntervalSince(progressBaseline) >= Self.livenessStallThreshold {
                                        if let attemptID = primaryObs.attemptID {
                                            self.activeLivenessCancels.insert(attemptID)
                                        }
                                        primaryObs.cancel()
                                    }
                                }
                            }
                        }

                        let activeGroup = group.filter { !$0.snapshot.progress.isCancelled }
                        let keepsFailing = (currentEntry.manifest.relayDeliveryAttemptCount ?? 0) >= Self.orderedAttemptLimit
                        if currentEntry.manifest.state == .queued {
                            if activeGroup.isEmpty {
                                if !holdsLine {
                                    try await self.promoteAndTransfer(entry: currentEntry, accounting: &accounting)
                                    holdsLine = !keepsFailing
                                }
                            } else {
                                try await self.adoptAsTransferring(currentEntry)
                                self.cancelRedundant(group)
                                holdsLine = holdsLine || !keepsFailing
                            }
                        } else if currentEntry.manifest.state == .transferring {
                            if activeGroup.isEmpty {
                                if !holdsLine {
                                    try await self.transfer(entry: currentEntry, accounting: &accounting)
                                    holdsLine = !keepsFailing
                                }
                            } else {
                                self.cancelRedundant(group)
                                holdsLine = holdsLine || !keepsFailing
                            }
                        }
                    case .delivered, .captured, .persisted, .finalized, .acked, .safeToDelete:
                        break
                    }
                    self.signposter.end(transition, fields: WatchSignpostFields(result: .completed))
                } catch {
                    accounting.failureCount += 1
                    self.signposter.end(transition, fields: WatchSignpostFields(result: .failed))
                    watchRelaySenderLog.error(
                        "watch relay segment drain failed id=\(entry.manifest.id.uuidString, privacy: .public): \(String(describing: error), privacy: .private)"
                    )
                }
            }

            for id in outstanding.orderedIDs {
                guard let group = outstanding.grouped[id] else { continue }
                guard let id else {
                    self.cancelAll(group)
                    continue
                }
                guard let state = manifestStatesByID[id] else {
                    if refreshedCatalog.canInferUUIDAbsence {
                        self.cancelAll(group)
                    }
                    continue
                }
                if state != .queued && state != .transferring {
                    self.cancelAll(group)
                }
            }
        } catch {
            accounting.fatalFailure = true
            accounting.failureCount += 1
            if accounting.entryWorkload == .notSampled {
                accounting.entryWorkload = .unknown
            } else {
                accounting.refreshedWorkload = .unknown
            }
            self.signposter.end(activeScan, fields: WatchSignpostFields(result: .failed))
            watchRelaySenderLog.error("watch relay drain failed: \(String(describing: error), privacy: .public)")
        }
    }

    func bundleURL(for id: UUID) -> URL {
        self.bundleDirectoryURL()
            .appendingPathComponent("\(id.uuidString).watchrelay", isDirectory: false)
    }
}

private extension WatchRelaySender {
    func enqueueRelayCallback(_ operation: @escaping @MainActor () async -> Void) {
        let previous = self.relayCallbackTail
        self.relayCallbackTail = Task { @MainActor in
            await previous.value
            await operation()
        }
    }

    var receiptsURL: URL { self.paths.rootURL.appendingPathComponent(".relay-receipts.json") }

    func queryOverdueReceipts(in entries: [WatchCaptureCatalogEntry]) {
        let now = self.clock()
        let throttled = self.pendingReceipts.map {
            now >= $0.sentAt && now.timeIntervalSince($0.sentAt) < Self.deliveredDeadline
        } ?? false
        if throttled && self.pendingReceipts?.answered != true { return }
        let eligible = entries.filter {
            guard $0.manifest.state == .delivered, let delivered = $0.manifest.deliveredAt else { return false }
            return now.timeIntervalSince(delivered) >= Self.deliveredDeadline
        }.sorted { $0.manifest.id.uuidString < $1.manifest.id.uuidString }
        guard !eligible.isEmpty,
              !self.session.outstandingUserInfoTransferSnapshots.contains(where: { $0.recognizedType == .receiptQuery })
        else { return }

        let cursor = self.pendingReceipts?.lastID.uuidString ?? ""
        let next = eligible.firstIndex { $0.manifest.id.uuidString > cursor }
        // Advance past a damaged sibling, but never wrap and ask again inside the retry interval.
        if next == nil && throttled { return }
        let start = next ?? 0
        let batch = eligible[start...].prefix(WatchRelayReceipts.limit)
        let ids = batch.map { $0.manifest.id }
        let token = UUID()
        var deliveries: [UUID: Date] = [:]
        for entry in batch { deliveries[entry.manifest.id] = entry.manifest.deliveredAt }
        let query = WatchRelayReceipts(token: token, ids: ids, unknown: nil, deliveries: deliveries)
        guard let lastID = ids.last, let info = query.userInfo() else { return }
        let pending = PendingWatchReceipts(token: token, sentAt: now, lastID: lastID)
        do {
            try JSONEncoder().encode(pending).write(to: self.receiptsURL, options: .atomic)
            self.pendingReceipts = pending
            self.session.transferUserInfo(info)
        } catch {
            watchRelaySenderLog.error("watch receipt request persistence failed")
        }
    }

    func handleReceipts(_ reply: WatchRelayReceipts) async {
        let confirmed = Set(reply.ids)
        let catalog = await self.storageActor.scanCatalog(transactionClass: .maintenance)
        var changed = false
        for entry in catalog.entries {
            let id = entry.manifest.id
            guard !Task.isCancelled, entry.manifest.state == .delivered,
                  let delivered = reply.deliveries[id], entry.manifest.deliveredAt == delivered,
                  self.clock().timeIntervalSince(delivered) >= Self.deliveredDeadline else { continue }
            do {
                if confirmed.contains(id) {
                    try await self.commitAcknowledgement(entry)
                    changed = true
                } else {
                    // Explicit phone miss. The original delivery, independent of reachability,
                    // must still be overdue when the verified transaction runs.
                    let transition = try await self.storageActor.refreshRelayDeliveredDeadline(
                        entry, at: self.clock(), deadline: Self.deliveredDeadline, windowStart: delivered
                    )
                    if transition.didChange { changed = true }
                }
            } catch {
                watchRelaySenderLog.error("watch receipt transition failed id=\(id.uuidString, privacy: .public)")
            }
        }
        let answeredCurrent = self.pendingReceipts?.token == reply.token && self.pendingReceipts?.answered == false
        if answeredCurrent, var pending = self.pendingReceipts {
            pending.answered = true
            self.pendingReceipts = pending
            try? JSONEncoder().encode(pending).write(to: self.receiptsURL, options: .atomic)
        }
        guard changed || answeredCurrent else { return }
        if changed { self.notifyStateChanged() }
        await self.requestDrain(trigger: .durableACK)
    }

    func handleUserInfo(_ userInfo: [String: Any]) async {
        if let reply = WatchRelayReceipts.decode(userInfo, type: WatchRelayReceipts.reply) {
            await self.handleReceipts(reply)
            return
        }
        guard userInfo[WatchRelayACK.typeKey] as? String == WatchRelayACK.type,
              let idString = userInfo[WatchRelayACK.idKey] as? String,
              let id = UUID(uuidString: idString)
        else {
            return
        }

        // The phone sends each acknowledgement twice, and replays recent ones at launch. Only
        // one that acknowledges a recording held here has anything to drain after.
        guard !self.recentlyAcknowledgedIDs.contains(id) else { return }
        do {
            guard try await self.acknowledge(id: id) else { return }
            self.recentlyAcknowledgedIDs.append(id)
            if self.recentlyAcknowledgedIDs.count > 32 { self.recentlyAcknowledgedIDs.removeFirst() }
            await self.requestDrain(trigger: .durableACK)
        } catch {
            watchRelaySenderLog.error("watch relay ack failed: \(String(describing: error), privacy: .public)")
        }
    }

    func handleFileTransferFinished(_ completion: WatchConnectivityFileTransferCompletion) async {
        guard completion.kind == nil else { return }
        do {
            guard let id = completion.segmentID else { return }
            if let attemptID = completion.attemptID {
                if self.activeLivenessCancels.contains(attemptID) {
                    self.activeLivenessCancels.remove(attemptID)
                    await self.requestDrain(trigger: .connectivityActivation)
                    return
                }
            }
            if self.activeMissingMetadataCancels.contains(id) {
                self.activeMissingMetadataCancels.remove(id)
                await self.requestDrain(trigger: .connectivityActivation)
                return
            }
            let catalog = await self.storageActor.scanCatalog(transactionClass: .maintenance)
            guard let entry = catalog.entries.first(where: { $0.manifest.id == id }) else { return }
            if let attemptID = completion.attemptID {
                let currentAttempt = try? await self.storageActor.readRelayAttempt(directoryURL: entry.directoryURL, transactionClass: .maintenance)
                if let currentAttempt, currentAttempt.attemptID != attemptID {
                    return
                }
            }
            if let failure = completion.failure {
                guard entry.manifest.state == .transferring else { return }
                let transition = try await self.storageActor.requeueFailedRelayTransfer(entry)
                guard transition.didChange else { return }
                await self.storageActor.recordRelayTransferCompletion(
                    manifest: transition.entry.manifest,
                    directoryURL: transition.entry.directoryURL,
                    succeeded: false,
                    failure: failure,
                    at: self.clock()
                )
                self.notifyStateChanged()
                watchRelaySenderLog.notice(
                    "watch relay transfer failed id=\(id.uuidString, privacy: .public): \(failure.boundedRedactedDescription, privacy: .public)"
                )
                return
            }

            guard entry.manifest.state == .transferring || entry.manifest.state == .queued else { return }
            let transition = try await self.storageActor.markRelayTransferDelivered(entry, at: self.clock())
            guard transition.didChange else { return }
            await self.storageActor.recordRelayTransferCompletion(
                manifest: transition.entry.manifest,
                directoryURL: transition.entry.directoryURL,
                succeeded: true,
                failure: nil,
                at: self.clock()
            )
            self.notifyStateChanged()
            // The next recording goes once this one has reached the phone.
            await self.requestDrain(trigger: .transferFinished)
        } catch {
            watchRelaySenderLog.error("watch relay finish handling failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// False when no recording with this id is held here.
    @discardableResult
    func acknowledge(id: UUID) async throws -> Bool {
        let catalog = await self.storageActor.scanCatalog(transactionClass: .maintenance)
        guard let entry = catalog.entries.first(where: { $0.manifest.id == id }) else {
            if catalog.canInferUUIDAbsence {
                try? await self.storageActor.removeItem(
                    at: self.bundleURL(for: id),
                    transactionClass: .maintenance
                )
            }
            return false
        }

        try await self.commitAcknowledgement(entry)
        self.notifyStateChanged()
        return true
    }

    func commitAcknowledgement(_ entry: WatchCaptureCatalogEntry) async throws {
        let id = entry.manifest.id
        let acknowledged = try await self.storageActor.acknowledgeRelaySegment(entry)
        await self.storageActor.recordRelayDurableACK(
            manifest: acknowledged.entry.manifest,
            directoryURL: acknowledged.entry.directoryURL,
            at: self.clock()
        )

        do {
            let safe = try await self.storageActor.markRelaySegmentSafeToDelete(acknowledged.entry)
            try await self.storageActor.deleteAcknowledgedRelaySegment(safe.entry, bundleURL: self.bundleURL(for: id))
        } catch {
            self.notifyStateChanged()
            throw error
        }
    }

    func deleteIfSafe(_ entry: WatchCaptureCatalogEntry) async throws {
        let safe = try await self.storageActor.markRelaySegmentSafeToDelete(entry)
        do {
            try await self.storageActor.deleteAcknowledgedRelaySegment(
                safe.entry,
                bundleURL: self.bundleURL(for: safe.entry.manifest.id)
            )
        } catch {
            if safe.didChange {
                self.notifyStateChanged()
            }
            throw error
        }
        self.notifyStateChanged()
    }

    func refreshDeliveredDeadline(_ entry: WatchCaptureCatalogEntry) async throws -> WatchRelayStorageTransition {
        guard entry.manifest.state == .delivered else {
            return WatchRelayStorageTransition(entry: entry, didChange: false)
        }
        let now = self.clock()
        if let delivered = entry.manifest.deliveredAt {
            guard let window = self.hearBackWindowStart,
                  now.timeIntervalSince(max(delivered, window)) >= Self.deliveredDeadline else {
                return WatchRelayStorageTransition(entry: entry, didChange: false)
            }
        }
        let transition = try await self.storageActor.refreshRelayDeliveredDeadline(
            entry,
            at: now,
            deadline: Self.deliveredDeadline,
            windowStart: self.hearBackWindowStart
        )
        if transition.didChange {
            self.notifyStateChanged()
        }
        return transition
    }

    func promoteAndTransfer(
        entry: WatchCaptureCatalogEntry,
        accounting: inout WatchRelayDrainAccounting
    ) async throws {
        let transition = try await self.storageActor.promoteQueuedForRelay(entry)
        do {
            try await self.transfer(entry: transition.entry, accounting: &accounting)
        } catch {
            self.notifyStateChanged()
            throw error
        }
        self.notifyStateChanged()
    }

    func adoptAsTransferring(_ entry: WatchCaptureCatalogEntry) async throws {
        let transition = try await self.storageActor.adoptQueuedForRelay(entry)
        if transition.didChange {
            self.notifyStateChanged()
        }
    }

    func transfer(
        entry: WatchCaptureCatalogEntry,
        accounting: inout WatchRelayDrainAccounting
    ) async throws {
        let manifest = entry.manifest
        let bundleURL = self.bundleURL(for: manifest.id)
        let bundleInterval = self.signposter.begin(.relayBundleWrite)
        let attemptRecord = WatchRelayAttemptRecord(
            segmentID: manifest.id,
            generation: 0,
            attemptID: UUID(),
            attemptStartedAt: self.clock()
        )
        let preparation: WatchRelayTransferPreparation
        do {
            preparation = try await self.storageActor.prepareRelayTransfer(
                entry,
                bundleURL: bundleURL,
                attempt: attemptRecord,
                incrementAttemptCount: self.hearBackWindowStart != nil
            )
            if preparation.bundleCleanupFailed {
                accounting.failureCount += 1
            }
            if preparation.receiptPersistenceFailed {
                accounting.failureCount += 1
            }
            let result: RelayResult
            if preparation.disposition == .reused {
                result = .cached
            } else if preparation.bundleCleanupFailed || preparation.receiptPersistenceFailed {
                result = .partial
            } else {
                result = .completed
            }
            self.signposter.end(
                bundleInterval,
                fields: WatchSignpostFields(
                    result: result,
                    wholeFileReadCount: preparation.wholeFileReads.count,
                    wholeFileReadByteCount: preparation.wholeFileReads.byteCount
                )
            )
        } catch {
            self.signposter.end(bundleInterval, fields: WatchSignpostFields(result: .failed))
            throw error
        }
        let attemptInterval = self.signposter.begin(.relayAttemptPersistence)
        if let attempt = preparation.attempt {
            self.signposter.end(attemptInterval, fields: WatchSignpostFields(result: .completed))
            let enqueueInterval = self.signposter.begin(.relayTransferEnqueue)
            self.session.transferFile(
                preparation.bundleURL,
                metadata: WatchSegmentBundleCodec.metadata(for: preparation.manifest, attempt: attempt.tag)
            )
            self.signposter.end(enqueueInterval, fields: WatchSignpostFields(result: .completed))
        } else {
            accounting.failureCount += 1
            self.signposter.end(
                attemptInterval,
                fields: WatchSignpostFields(result: .failed, usedFallback: true)
            )
            if preparation.attemptCleanupFailed {
                accounting.failureCount += 1
            }
            let failure = preparation.attemptFailure ?? WatchConnectivityTransferFailureSnapshot(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteUnknownError,
                boundedRedactedDescription: AppStrings.ios_watch_transfer()
            )
            watchRelaySenderLog.error(
                "watch relay attempt record write failed id=\(manifest.id.uuidString, privacy: .public): \(failure.boundedRedactedDescription, privacy: .public)"
            )
            let enqueueInterval = self.signposter.begin(.relayTransferEnqueue)
            self.session.transferFile(preparation.bundleURL, metadata: WatchSegmentBundleCodec.metadata(for: preparation.manifest))
            self.signposter.end(
                enqueueInterval,
                fields: WatchSignpostFields(result: .completed, usedFallback: true)
            )
        }
        let diagnosticsInterval = self.signposter.begin(.relayDiagnosticsPersistence)
        let diagnosticsSucceeded = await self.storageActor.recordRelayEnqueue(
            manifest: preparation.manifest,
            directoryURL: entry.directoryURL,
            bundleURL: preparation.bundleURL,
            at: self.clock()
        )
        if diagnosticsSucceeded == false {
            accounting.failureCount += 1
        }
        self.signposter.end(
            diagnosticsInterval,
            fields: WatchSignpostFields(result: diagnosticsSucceeded == false ? .failed : .completed)
        )
        watchRelaySenderLog.info("watch relay transfer enqueued id=\(preparation.manifest.id.uuidString, privacy: .public)")
    }

    func bundleDirectoryURL() -> URL {
        self.paths.rootURL.appendingPathComponent(".relay-bundles", isDirectory: true)
    }

    func groupedOutstandingFileTransfers(_ observations: [WatchConnectivityFileTransferObservation]) -> (
        grouped: Dictionary<UUID?, [WatchConnectivityFileTransferObservation]>,
        orderedIDs: [UUID?]
    ) {
        var grouped: Dictionary<UUID?, [WatchConnectivityFileTransferObservation]> = [:]
        var orderedIDs: [UUID?] = []
        for observation in observations {
            let id = observation.snapshot.segmentID
            if grouped[id] == nil {
                orderedIDs.append(id)
            }
            grouped[id, default: []].append(observation)
        }
        return (grouped, orderedIDs)
    }

    func cancelRedundant(_ group: [WatchConnectivityFileTransferObservation]) {
        let uncancelled = group.filter { !$0.snapshot.progress.isCancelled }
        guard uncancelled.count > 1 else { return }
        self.cancelAll(Array(uncancelled.dropFirst()))
    }

    func cancelAll(_ transfers: [WatchConnectivityFileTransferObservation]) {
        for transfer in transfers {
            if let attemptID = transfer.attemptID {
                self.activeLivenessCancels.insert(attemptID)
            }
            transfer.cancel()
        }
    }

    func recordQueueReconciliation(
        entries: [WatchCaptureCatalogEntry],
        observations: [WatchConnectivityFileTransferObservation]
    ) async -> Bool {
        let activeEntries = entries.filter { entry in
            entry.manifest.state == .queued || entry.manifest.state == .transferring
        }
        let snapshots = observations.map(\.snapshot)
        let counts = WatchRelayDiagnosticsCollector.reconciliationCounts(
            activeManifestIDs: Set(activeEntries.map(\.manifest.id)),
            fileTransfers: snapshots
        )
        return await self.storageActor.recordRelayQueueReconciliation(
            counts: counts,
            observedFileTransferCount: snapshots.count,
            activeManifestCount: activeEntries.count,
            at: self.clock()
        )
    }

    func workloadBand(for catalog: WatchCaptureCatalog) -> WorkloadBand {
        guard catalog.canInferUUIDAbsence else { return .unknown }
        return WorkloadBand.band(for: catalog.entries.count)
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

    func notifyStateChanged() {
        self.onStateChanged?()
    }
}

private extension WatchRelaySender {
    var relayActivation: RelayActivation {
        self.session.activationState == .activated ? .activated : .notActivated
    }
}

private struct WatchRelayDrainAccounting {
    let trigger: RelayTrigger
    let activation: RelayActivation
    var entryWorkload: WorkloadBand = .notSampled
    var refreshedWorkload: WorkloadBand = .notSampled
    var transferCandidateCount: Int?
    var failureCount = 0
    var fatalFailure = false
    private var catalogResult: RelayResult = .completed

    init(trigger: RelayTrigger, activation: RelayActivation) {
        self.trigger = trigger
        self.activation = activation
    }

    var result: RelayResult {
        if self.fatalFailure || self.catalogResult == .failed { return .failed }
        if self.failureCount > 0 || self.catalogResult == .partial { return .partial }
        return .completed
    }

    mutating func recordCatalog(rootState: WatchCaptureCatalogRootState) {
        switch rootState {
        case .unavailable:
            self.catalogResult = .failed
        case .partial where self.catalogResult == .completed:
            self.catalogResult = .partial
        case .complete, .emptyComplete, .partial:
            break
        }
    }

    var fields: WatchSignpostFields {
        WatchSignpostFields(
            trigger: self.trigger,
            result: self.result,
            activation: self.activation,
            entryWorkload: self.entryWorkload,
            refreshedWorkload: self.refreshedWorkload,
            transferCandidateCount: self.transferCandidateCount,
            failureCount: self.failureCount
        )
    }
}
