// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

nonisolated private let calendarDeliveryLog = Logger(subsystem: "app.solstone.swift", category: "calendar")

nonisolated enum CalendarTransfer {
    /// The bound source a journal recognises a calendar stream by.
    static let sourceKey = ObserverAudioTransferSource.calendar
    static let partID = "calendar"
    static let contentType = "application/x-ndjson"
    /// What a journal lists in its status response when it takes calendar notes.
    static let capability = "calendar_notes"

    static func makeGate(
        read: @escaping @Sendable (TransferResolvedEndpoint) async -> JournalStatusReport,
        isCurrent: @escaping @Sendable (TransferResolvedEndpoint) async -> Bool = { _ in true },
        retryDelay: Duration = .seconds(30)
    ) -> SourceCapabilityGate {
        SourceCapabilityGate(
            sourceKey: Self.sourceKey,
            capability: Self.capability,
            read: read,
            isCurrent: isCurrent,
            retryDelay: retryDelay,
            logRead: { result in
                if result == .unknown {
                    calendarDeliveryLog.notice("calendar capability read failed; notes wait")
                } else {
                    calendarDeliveryLog.notice("calendar capability read listed=\(result == .listed, privacy: .public)")
                }
            }
        )
    }

    /// The transfer item for one calendar note file. Everything in it comes from the file, so
    /// queuing the same file again finds the item already there.
    static func manifest(for pending: CalendarPendingFile) -> TransferManifest {
        let file = pending.file
        return TransferManifest(
            itemID: file.itemID,
            source: Self.sourceKey,
            createdAt: file.window.start,
            priority: TransferPriorityInputs(basePriority: .low, sourceKey: Self.sourceKey),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: Self.partID,
                    kind: .file,
                    relativePath: file.name,
                    filename: file.name,
                    contentType: Self.contentType,
                    byteCount: file.bytes.count,
                    contentHash: file.sha256
                ),
            ],
            endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest"),
            observerIngest: TransferObserverIngestMetadata(
                platform: "ios",
                segment: file.window.segment,
                day: file.window.day,
                startedAt: file.window.start,
                durationS: TimeInterval(CalendarWindow.length),
                sources: [Self.sourceKey],
                ingestProtocolVersion: 3,
                tz: pending.timeZoneIdentifier,
                utcOffsetSeconds: file.window.offsetSeconds
            ),
            meta: .object([
                "source": .string(Self.sourceKey),
                "notes": .int(file.lineCount),
            ]),
            appVersion: AppVersion.shortVersion
        )
    }

    static func noteCount(_ manifest: TransferManifest) -> Int {
        if case .object(let fields) = manifest.meta, case .int(let count) = fields["notes"] {
            return count
        }
        return 0
    }
}

/// A file in the transfer queue, as the source reads it back.
nonisolated struct CalendarWaitingFile: Sendable {
    let itemID: UUID
    let window: CalendarWindow
    let timeZoneIdentifier: String
    let bytes: Data
}

/// Whether the calendar's files in the transfer queue may go, for a calendar switched off.
nonisolated enum CalendarSendingHold: Sendable {
    case off
    /// Not while the source looks into them. It takes a moment, so what a sync counts stays as the last look left it.
    case whileLooking
    /// Not before a later look.
    case on
}

nonisolated enum CalendarDeliveryError: Error {
    case notCancelled
}

/// Where the source's files go once a step is written.
@MainActor
protocol CalendarNoteDelivering: AnyObject {
    /// Queues one file. Queuing a file that is already queued does nothing.
    func deliver(_ file: CalendarPendingFile) async throws
    /// Calendar files queued and not yet in the journal.
    func queuedFileCount() async -> Int
    /// Those files themselves, and the ones the journal turned away. Not `complete` while one is `unread`, or while
    /// the queue holds something this launch could not load. That can't go before the next launch. An `unread` one
    /// still can.
    func waitingFiles() async -> (files: [CalendarWaitingFile], complete: Bool, unread: Bool)
    /// Takes a waiting file back. An upload already under way may still arrive.
    func cancel(_ itemID: UUID) async throws
    /// Removes what a kill left half-staged. Called at launch, before a step is replayed.
    func clearStaging()
}

/// Calendar files go through the transfer engine, as the watch's audio does.
@MainActor
final class CalendarTransferDelivery: CalendarNoteDelivering {
    private let engine: TransferEngine
    private let stagingURL: URL
    private let fileManager: FileManager

    init(engine: TransferEngine, stagingURL: URL, fileManager: FileManager = .default) {
        self.engine = engine
        self.stagingURL = stagingURL
        self.fileManager = fileManager
    }

    func deliver(_ pending: CalendarPendingFile) async throws {
        // The id is made from the bytes, so a file waiting under it is this one. The queue would refuse it when the
        // phone's time zone goes by another name than it did then.
        guard await self.engine.itemSnapshot(itemID: pending.file.itemID) == nil else { return }
        try self.fileManager.createDirectory(at: self.stagingURL, withIntermediateDirectories: true)
        let url = self.stagingURL.appendingPathComponent("\(UUID().uuidString)-\(pending.file.name)")
        try pending.file.bytes.write(to: url, options: .atomic)
        defer { try? self.fileManager.removeItem(at: url) }
        _ = try await self.engine.enqueueIfAbsent(
            manifest: CalendarTransfer.manifest(for: pending),
            payloadFileURLs: [CalendarTransfer.partID: url]
        )
    }

    func clearStaging() {
        guard let names = try? self.fileManager.contentsOfDirectory(atPath: self.stagingURL.path) else { return }
        for name in names {
            try? self.fileManager.removeItem(at: self.stagingURL.appendingPathComponent(name))
        }
    }

    func queuedFileCount() async -> Int {
        await self.engine.itemSnapshots(sourceKey: CalendarTransfer.sourceKey)
            .filter { $0.state != .attention }
            .count
    }

    func waitingFiles() async -> (files: [CalendarWaitingFile], complete: Bool, unread: Bool) {
        var files: [CalendarWaitingFile] = []
        let loaded = await !self.engine.hasItemsNotLoaded()
        var unread = false
        for snapshot in await self.engine.itemSnapshots(sourceKey: CalendarTransfer.sourceKey) {
            let payload: Data?
            do {
                payload = try await self.engine.waitingPayload(itemID: snapshot.itemID, partID: CalendarTransfer.partID)
            } catch {
                unread = true
                continue
            }
            guard let ingest = snapshot.manifest.observerIngest, let bytes = payload else { continue }
            files.append(CalendarWaitingFile(
                itemID: snapshot.itemID,
                window: CalendarWindow(
                    day: ingest.day,
                    segment: ingest.segment,
                    start: ingest.startedAt,
                    offsetSeconds: ingest.utcOffsetSeconds ?? 0
                ),
                timeZoneIdentifier: ingest.tz ?? TimeZone.current.identifier,
                bytes: bytes
            ))
        }
        return (files, loaded && !unread, unread)
    }

    func cancel(_ itemID: UUID) async throws {
        guard await self.engine.drop(itemID: itemID) else { throw CalendarDeliveryError.notCancelled }
    }
}

/// The calendar source's place in the phone's counts of what is waiting.
@MainActor
@Observable
final class CalendarTransferHolder {
    let transferEngine: TransferEngine
    private let mirror: TransferStatusMirror
    /// What the paired journal said about calendar notes, as last published by the gate.
    var capability: SourceCapabilityGate.Capability = .unknown
    /// Calendar notes in files not yet in the journal, and in files the journal turned away.
    private(set) var notesWaiting = 0
    private(set) var notesNeedingAttention = 0

    init(transferEngine: TransferEngine, mirror: TransferStatusMirror) {
        self.transferEngine = transferEngine
        self.mirror = mirror
    }

    /// Confirmed calendar files still in the source's own store, not yet in the transfer queue.
    /// They wait on the device like queued files, so they count with them.
    var importFilesNotYetQueued: @MainActor () -> Int = { 0 }
    /// Of those, the files nothing queues while the source is paused or the calendar cannot be
    /// read.
    var importFilesHeld: @MainActor () -> Int = { 0 }

    var pendingCount: Int { self.status.queuedCount + self.importFilesNotYetQueued() }
    var failedCount: Int { self.status.attentionCount }
    var refusalPacedCount: Int { self.status.refusalPacedCount }
    var inFlightCount: Int { self.status.inFlightCount }
    var confirmedActiveTransferCount: Int { self.status.inFlightCount }
    var recentBytesPerSecond: Double { self.status.bytesPerSecond }
    var lastUploadAt: Date? { self.status.lastDeliveredAt }

    /// The source's transfer error, only while it is still recent at `now`.
    func recentError(now: Date) -> TransferRecentError? {
        TransferRecentError.evaluate(self.status, now: now)
    }
    var deliveredCount: Int { self.status.deliveredCount }

    /// Waiting files held only because the journal said it does not take calendar notes. A
    /// drain does not wait for these: nothing it does can send them. Before the journal has been
    /// read, or when a read failed, they are ordinary waiting files.
    var heldForJournalCount: Int {
        self.capability == .notListed ? max(0, self.pendingCount - self.inFlightCount) : 0
    }

    /// The last look ended with the gate holding the queue, for a switch-off that is not finished.
    private(set) var heldForSwitchOff = false

    func sendingHeld(_ hold: CalendarSendingHold) {
        guard hold != .whileLooking else { return }
        self.heldForSwitchOff = hold == .on
    }

    /// Waiting files no drain can send: those held for the journal or a switch-off, or, otherwise, import files
    /// held in the source's own store while it is paused or cannot read the calendar. They stay
    /// in the owner's count.
    var unsendableCount: Int {
        if self.capability == .notListed || self.heldForSwitchOff { return max(0, self.pendingCount - self.inFlightCount) }
        return min(self.pendingCount, self.importFilesHeld())
    }

    /// The journal was read and does not take calendar notes yet.
    var waitingForJournalUpdate: Bool {
        self.capability == .notListed && self.pendingCount > 0
    }

    func refreshNoteCounts() async {
        let snapshots = await self.transferEngine.itemSnapshots(sourceKey: CalendarTransfer.sourceKey)
        self.notesWaiting = snapshots.filter { $0.state != .attention }.reduce(0) { $0 + CalendarTransfer.noteCount($1.manifest) }
        self.notesNeedingAttention = snapshots.filter { $0.state == .attention }.reduce(0) { $0 + CalendarTransfer.noteCount($1.manifest) }
    }

    func syncStateDetail() async -> SourceSyncStateDetail {
        await SourceSyncStateDetail.build(from: self.transferEngine, sourceKey: CalendarTransfer.sourceKey)
    }

    func onThisPhoneSourceSnapshot() async -> OnThisPhoneSourceResult {
        let snapshots = await self.transferEngine.itemSnapshots(sourceKey: CalendarTransfer.sourceKey)
        return .loaded(items: OnThisPhoneItemSort.newestFirst(CalendarTransferHolder.items(snapshots: snapshots)))
    }

    nonisolated static func items(snapshots: [TransferItemSnapshot]) -> [OnThisPhoneItem] {
        snapshots.map { snapshot in
            let manifest = snapshot.manifest
            let part = manifest.payloadParts.first
            let attention = manifest.attention
            return OnThisPhoneItem(
                id: OnThisPhoneItemID.calendarTransferIDString(itemID: snapshot.itemID),
                sourceKind: .calendar,
                sendState: OnThisPhoneSendState(transferState: snapshot.state),
                contentType: part?.contentType,
                filename: part?.filename,
                bytes: part?.byteCount.map(Int64.init),
                originApp: nil,
                basis: nil,
                itemTime: manifest.observerIngest?.startedAt ?? manifest.createdAt,
                targetJournal: nil,
                stream: nil,
                day: manifest.observerIngest?.day,
                segment: manifest.observerIngest?.segment,
                deliveredAt: nil,
                rawFileURL: nil,
                failureReason: attention.map(\.ownerFailureReason),
                failureAttemptCount: snapshot.attempts > 0 ? snapshot.attempts : nil,
                retryAvailable: snapshot.state == .attention,
                lastAttemptAt: attention?.movedAt,
                refusalPaced: snapshot.refusalPaced
            )
        }
    }

    private var status: TransferSourceStatusSnapshot {
        self.mirror.sources[CalendarTransfer.sourceKey] ?? TransferSourceStatusSnapshot(
            queuedCount: 0,
            attentionCount: 0,
            inFlightCount: 0,
            deliveredCount: 0,
            droppedCount: 0,
            lastDeliveredAt: nil,
            lastErrorDetail: nil,
            recentErrorCount: 0,
            bytesPerSecond: 0
        )
    }
}

extension OnThisPhoneSendState {
    nonisolated init(transferState state: TransferRuntimeState) {
        switch state {
        case .queued, .held, .paused, .salvaged, .dropped, .staged:
            self = .savedOnThisPhone
        case .dispatching:
            self = .sending
        case .attention:
            self = .needsAttention
        case .delivered:
            self = .inYourJournal
        }
    }
}
