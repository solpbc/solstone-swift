// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import os

nonisolated private let journalEventLog = Logger(subsystem: "app.solstone.swift", category: "journal-events")

nonisolated fileprivate struct DirStat: Equatable, Sendable {
    let exists: Bool
    let dev: dev_t
    let ino: ino_t
    let size: off_t
    let mtimeSec: Int
    let mtimeNsec: Int
    let ctimeSec: Int
    let ctimeNsec: Int

    static let missing = DirStat(
        exists: false,
        dev: 0,
        ino: 0,
        size: 0,
        mtimeSec: 0,
        mtimeNsec: 0,
        ctimeSec: 0,
        ctimeNsec: 0
    )
}

nonisolated fileprivate struct PruneState: Sendable {
    var lossesStat: DirStat
    var diagnosticsStat: DirStat
    var lossCount: Int
    var diagnosticCount: Int
    var minAgedAt: Date?
}

/// One serial queue per journal-event directory. A write that prunes re-enters the same queue.
nonisolated fileprivate final class JournalEventWriteGate: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.solstone.swift.journal-events")
    private let key = DispatchSpecificKey<UInt8>()
    private let readCount = OSAllocatedUnfairLock(initialState: 0)
    /// Accessed only while serialized on `self.queue`.
    var pruneState: PruneState?

    init() {
        self.queue.setSpecific(key: self.key, value: 1)
    }

    var directoryReadCount: Int {
        self.readCount.withLock { $0 }
    }

    func incrementDirectoryReadCount() {
        self.readCount.withLock { $0 += 1 }
    }

    func sync<T>(_ body: (JournalEventWriteGate) throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: self.key) != nil {
            return try body(self)
        }
        return try self.queue.sync {
            try body(self)
        }
    }
}

nonisolated fileprivate final class JournalEventWriteRegistry: @unchecked Sendable {
    static let shared = JournalEventWriteRegistry()
    private let registry = DispatchQueue(label: "app.solstone.swift.journal-events.registry")
    private var gates: [String: JournalEventWriteGate] = [:]

    func sync<T>(root: URL, _ body: (JournalEventWriteGate) throws -> T) rethrows -> T {
        try self.gate(for: root).sync(body)
    }

    func incrementDirectoryReadCount(for root: URL) {
        self.gate(for: root).incrementDirectoryReadCount()
    }

    func directoryReadCount(for root: URL) -> Int {
        let path = root.standardizedFileURL.path
        let gate = self.registry.sync { self.gates[path] }
        return gate?.directoryReadCount ?? 0
    }

    func hasCachedPruneState(for root: URL) -> Bool {
        let path = root.standardizedFileURL.path
        guard let gate = self.registry.sync(execute: { self.gates[path] }) else {
            return false
        }
        return gate.sync { $0.pruneState != nil }
    }

    private func gate(for root: URL) -> JournalEventWriteGate {
        let path = root.standardizedFileURL.path
        return self.registry.sync {
            if let existing = self.gates[path] {
                return existing
            }
            let created = JournalEventWriteGate()
            self.gates[path] = created
            return created
        }
    }
}

nonisolated enum JournalEventKind: String, Codable, Sendable, Equatable {
    case loss
    case diagnostic
    case legacy
}

nonisolated enum JournalEventSource: String, Codable, Sendable, Equatable {
    case audio
    case screencast
    case screenAudio = "screen-audio"
}

nonisolated struct JournalEventDetail: Codable, Sendable, Equatable {
    var interruptionDuration: TimeInterval?
    var configurationRestartSuccesses: Int?
    var configurationRestartFailures: Int?
    /// What the failing call itself said (an error's description, a writer status). The latest wins.
    var message: String?
    var acceptedFrames: Int?
    var droppedFrames: Int?

    enum CodingKeys: String, CodingKey {
        case interruptionDuration = "interruption_duration"
        case configurationRestartSuccesses = "configuration_restart_successes"
        case configurationRestartFailures = "configuration_restart_failures"
        case message
        case acceptedFrames = "accepted_frames"
        case droppedFrames = "dropped_frames"
    }

    func merging(_ incoming: JournalEventDetail?) -> JournalEventDetail {
        guard let incoming else { return self }
        var detail = self
        if let seconds = incoming.interruptionDuration {
            detail.interruptionDuration = (detail.interruptionDuration ?? 0) + seconds
        }
        if let count = incoming.configurationRestartSuccesses {
            detail.configurationRestartSuccesses = (detail.configurationRestartSuccesses ?? 0) + count
        }
        if let count = incoming.configurationRestartFailures {
            detail.configurationRestartFailures = (detail.configurationRestartFailures ?? 0) + count
        }
        if let message = incoming.message {
            detail.message = message
        }
        if let frames = incoming.acceptedFrames {
            detail.acceptedFrames = frames
        }
        if let frames = incoming.droppedFrames {
            detail.droppedFrames = frames
        }
        return detail
    }
}

nonisolated struct JournalEventRecord: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var kind: JournalEventKind
    var source: JournalEventSource
    var reason: String
    var segmentID: String?
    var foundAt: Date
    var lastAt: Date
    var captureAt: Date?
    /// The source record's own time. Import dates `foundAt` for retention and keeps this for the export.
    var recordedAt: Date? = nil
    var count: Int
    var detail: JournalEventDetail?

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case source
        case reason
        case segmentID = "segment_id"
        case foundAt = "found_at"
        case lastAt = "last_at"
        case captureAt = "capture_at"
        case recordedAt = "recorded_at"
        case count
        case detail
    }
}

nonisolated enum JournalEventsRead: Sendable, Equatable {
    case events([JournalEventRecord])
    case unreadable
}

nonisolated enum JournalImportMarker: Sendable, Equatable {
    case notRun
    case complete(imported: Int, skipped: Int)
    case failed(reason: String)
}

nonisolated struct JournalImportRun: Sendable, Equatable {
    var imported: Int
    var skipped: Int
}

/// Synchronous journal-event directory. Darwin, Foundation, and os only. Callers on the main actor
/// and the broadcast extension's queue both use it. Writes for one directory run one at a time,
/// including a write that prunes before it returns.
nonisolated struct JournalEventStore: Sendable {
    static let directoryName = "JournalEvents"
    static let lossCap = 500
    static let diagnosticCap = 1000
    static let retentionDays = 30
    static let unreadableLine = AppStrings.ios_journalevents_unreadableline()

    let rootURL: URL
    let lossCap: Int
    let diagnosticCap: Int

    init(rootURL: URL, lossCap: Int = Self.lossCap, diagnosticCap: Int = Self.diagnosticCap) {
        self.rootURL = rootURL
        self.lossCap = lossCap
        self.diagnosticCap = diagnosticCap
    }

    /// The process file manager. Not stored: `FileManager` is not `Sendable`.
    private var fileManager: FileManager { .default }

    private func withWrite<T>(_ body: () throws -> T) rethrows -> T {
        try JournalEventWriteRegistry.shared.sync(root: self.rootURL) { _ in
            try body()
        }
    }

    private func withWriteGate<T>(_ body: (JournalEventWriteGate) throws -> T) rethrows -> T {
        try JournalEventWriteRegistry.shared.sync(root: self.rootURL, body)
    }

    /// Number of full `losses/` + `diagnostics/` directory scans performed for `root` in this process.
    static func directoryReadCount(for root: URL) -> Int {
        JournalEventWriteRegistry.shared.directoryReadCount(for: root)
    }

    /// Whether the serialized gate for `root` currently holds a cached prune summary.
    static func hasCachedPruneState(for root: URL) -> Bool {
        JournalEventWriteRegistry.shared.hasCachedPruneState(for: root)
    }

    static func directory(inAppGroupRoot root: URL) -> URL {
        root.appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    static func directory(besideMobileSegmentRoot mobileSegmentRoot: URL) -> URL {
        mobileSegmentRoot
            .deletingLastPathComponent()
            .appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    static func lossID(segmentID: UUID, source: JournalEventSource) -> String {
        "\(segmentID.uuidString)-\(source.rawValue)"
    }

    static func diagnosticID(segmentID: UUID?, source: JournalEventSource, reason: String, writerFault: Bool) -> String {
        let segment = segmentID?.uuidString ?? "none"
        var id = "\(segment)-\(source.rawValue)-\(reason)"
        if writerFault { id += "-fault" }
        return id
    }

    static func legacyID(segmentID: UUID, reason: String, recordedAt: Date) -> String {
        "legacy|\(segmentID.uuidString)|\(reason)|\(Self.makeInternetDate().string(from: recordedAt))"
    }

    // MARK: - Writes

    func recordLoss(
        segmentID: UUID,
        source: JournalEventSource,
        reason: String,
        captureAt: Date?,
        now: Date,
        calendar: Calendar = .current
    ) throws {
        try self.withWriteGate { gate in
            try self.recordLossWhileLocked(
                gate: gate,
                segmentID: segmentID,
                source: source,
                reason: reason,
                captureAt: captureAt,
                now: now,
                calendar: calendar
            )
        }
    }

    private func recordLossWhileLocked(
        gate: JournalEventWriteGate,
        segmentID: UUID,
        source: JournalEventSource,
        reason: String,
        captureAt: Date?,
        now: Date,
        calendar: Calendar
    ) throws {
        let id = Self.lossID(segmentID: segmentID, source: source)
        let url = self.eventURL(kind: .loss, id: id)
        if self.fileManager.fileExists(atPath: url.path) {
            self.pruneWhileLocked(gate: gate, now: now, calendar: calendar)
            return
        }
        let record = JournalEventRecord(
            id: id,
            kind: .loss,
            source: source,
            reason: reason,
            segmentID: segmentID.uuidString,
            foundAt: now,
            lastAt: now,
            captureAt: captureAt,
            count: 1,
            detail: nil
        )
        gate.pruneState = nil
        try self.writeRecord(record, to: url)
        self.pruneWhileLocked(gate: gate, now: now, calendar: calendar)
    }

    func recordDiagnostic(
        segmentID: UUID?,
        source: JournalEventSource,
        reason: String,
        captureAt: Date?,
        now: Date,
        writerFault: Bool = false,
        detail: JournalEventDetail? = nil,
        calendar: Calendar = .current
    ) throws {
        try self.withWriteGate { gate in
            try self.recordDiagnosticWhileLocked(
                gate: gate,
                segmentID: segmentID,
                source: source,
                reason: reason,
                captureAt: captureAt,
                now: now,
                writerFault: writerFault,
                detail: detail,
                calendar: calendar
            )
        }
    }

    private func recordDiagnosticWhileLocked(
        gate: JournalEventWriteGate,
        segmentID: UUID?,
        source: JournalEventSource,
        reason: String,
        captureAt: Date?,
        now: Date,
        writerFault: Bool,
        detail: JournalEventDetail?,
        calendar: Calendar
    ) throws {
        let id = Self.diagnosticID(segmentID: segmentID, source: source, reason: reason, writerFault: writerFault)
        let url = self.eventURL(kind: .diagnostic, id: id)
        if self.fileManager.fileExists(atPath: url.path) {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                journalEventLog.error("journal event unreadable name=\(url.lastPathComponent, privacy: .public)")
                return
            }
            if let existing = try? Self.makeDecoder().decode(JournalEventRecord.self, from: data),
               existing.id == id {
                var updated = existing
                updated.lastAt = now
                updated.count += 1
                updated.detail = (existing.detail ?? JournalEventDetail()).merging(detail)

                let preLossesStat = Self.statDirectory(self.directoryURL("losses"))
                let preDiagStat = Self.statDirectory(self.directoryURL("diagnostics"))
                let ageCutoff = calendar.date(byAdding: .day, value: -Self.retentionDays, to: now) ?? now
                let cachedBeforeWrite: PruneState?
                if let state = gate.pruneState,
                   let preLossesStat,
                   let preDiagStat,
                   preLossesStat == state.lossesStat,
                   preDiagStat == state.diagnosticsStat,
                   state.lossCount <= self.lossCap,
                   state.diagnosticCount <= self.diagnosticCap,
                   (state.minAgedAt.map { $0 >= ageCutoff } ?? true),
                   now >= ageCutoff {
                    cachedBeforeWrite = state
                } else {
                    cachedBeforeWrite = nil
                }
                gate.pruneState = nil

                try self.writeRecord(updated, to: url)

                if var state = cachedBeforeWrite,
                   let preLossesStat,
                   let preDiagStat,
                   let afterLossesStat = Self.statDirectory(self.directoryURL("losses")),
                   let afterDiagStat = Self.statDirectory(self.directoryURL("diagnostics")),
                   afterLossesStat == preLossesStat,
                   afterDiagStat.exists,
                   afterDiagStat.dev == preDiagStat.dev,
                   afterDiagStat.ino == preDiagStat.ino,
                   afterDiagStat.size == preDiagStat.size {
                    let writtenLastAt = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970))
                    state.diagnosticsStat = afterDiagStat
                    state.minAgedAt = state.minAgedAt.map { min($0, writtenLastAt) } ?? writtenLastAt
                    gate.pruneState = state
                    return
                }
                self.pruneWhileLocked(gate: gate, now: now, calendar: calendar)
                return
            }
            gate.pruneState = nil
            self.moveAside(url)
            guard !self.fileManager.fileExists(atPath: url.path) else { return }
        }
        let record = JournalEventRecord(
            id: id,
            kind: .diagnostic,
            source: source,
            reason: reason,
            segmentID: segmentID?.uuidString,
            foundAt: now,
            lastAt: now,
            captureAt: captureAt,
            count: 1,
            detail: detail
        )
        gate.pruneState = nil
        try self.writeRecord(record, to: url)
        self.pruneWhileLocked(gate: gate, now: now, calendar: calendar)
    }

    /// Writes a new legacy row dated at `now` for retention. The record's own time is `recordedAt`.
    /// Returns false when that identity is already stored and does not count it again.
    @discardableResult
    func recordLegacy(
        segmentID: UUID,
        reason: String,
        recordedAt: Date,
        now: Date
    ) throws -> Bool {
        try self.withWriteGate { gate in
            try self.recordLegacyWhileLocked(
                gate: gate,
                segmentID: segmentID,
                reason: reason,
                recordedAt: recordedAt,
                now: now
            )
        }
    }

    private func recordLegacyWhileLocked(
        gate: JournalEventWriteGate,
        segmentID: UUID,
        reason: String,
        recordedAt: Date,
        now: Date
    ) throws -> Bool {
        let id = Self.legacyID(segmentID: segmentID, reason: reason, recordedAt: recordedAt)
        let url = self.eventURL(kind: .diagnostic, id: id)
        if self.fileManager.fileExists(atPath: url.path) {
            return false
        }
        let record = JournalEventRecord(
            id: id,
            kind: .legacy,
            source: .audio,
            reason: reason,
            segmentID: segmentID.uuidString,
            foundAt: now,
            lastAt: now,
            captureAt: nil,
            recordedAt: recordedAt,
            count: 1,
            detail: nil
        )
        gate.pruneState = nil
        try self.writeRecord(record, to: url)
        return true
    }

    func seedIdentityIfAbsent(_ identity: String) throws {
        try self.withWrite {
            try self.seedIdentityIfAbsentWhileLocked(identity)
        }
    }

    private func seedIdentityIfAbsentWhileLocked(_ identity: String) throws {
        let url = self.identityURL
        if self.fileManager.fileExists(atPath: url.path) { return }
        try self.writeIdentity(identity)
    }

    func readIdentity() -> String? {
        let url = self.identityURL
        guard self.fileManager.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let mark = try? Self.makeDecoder().decode(IdentityMark.self, from: data) else {
            journalEventLog.error("journal identity unreadable")
            return nil
        }
        return mark.identity
    }

    func writeIdentity(_ identity: String) throws {
        try self.withWrite {
            try self.writeIdentityWhileLocked(identity)
        }
    }

    private func writeIdentityWhileLocked(_ identity: String) throws {
        let body = try Self.makeEncoder().encode(IdentityMark(identity: identity))
        try self.atomicWrite(body, to: self.identityURL)
    }

    func readImportMarker() -> JournalImportMarker {
        let url = self.importURL
        guard self.fileManager.fileExists(atPath: url.path) else { return .notRun }
        guard let data = try? Data(contentsOf: url),
              let mark = try? Self.makeDecoder().decode(ImportMark.self, from: data) else {
            return .failed(reason: "unreadable")
        }
        switch mark.status {
        case "complete":
            return .complete(imported: mark.imported ?? 0, skipped: mark.skipped ?? 0)
        case "failed":
            return .failed(reason: mark.reason ?? "")
        default:
            return .failed(reason: mark.reason ?? mark.status)
        }
    }

    func writeImportComplete(imported: Int, skipped: Int) throws {
        try self.withWrite {
            try self.writeImportCompleteWhileLocked(imported: imported, skipped: skipped)
        }
    }

    private func writeImportCompleteWhileLocked(imported: Int, skipped: Int) throws {
        let body = try Self.makeEncoder().encode(ImportMark(status: "complete", imported: imported, skipped: skipped, reason: nil))
        try self.atomicWrite(body, to: self.importURL)
    }

    func writeImportFailed(reason: String) throws {
        try self.withWrite {
            try self.writeImportFailedWhileLocked(reason: reason)
        }
    }

    private func writeImportFailedWhileLocked(reason: String) throws {
        let body = try Self.makeEncoder().encode(ImportMark(status: "failed", imported: nil, skipped: nil, reason: reason))
        try self.atomicWrite(body, to: self.importURL)
    }

    /// Reads legacy interruption evidence. Does not delete source files. Returns nil when cancelled
    /// before the marker should be written. A file that does not decode increments `skipped` and stays.
    /// Rows are dated at `now`. Prune runs once, after a pass that was not cancelled.
    func importLegacy(
        from mobileSegmentRoots: [URL],
        now: Date = Date(),
        calendar: Calendar = .current,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> JournalImportRun? {
        // Each record takes the write lock on its own, so other writes are not held up by the walk.
        try self.importLegacyRecordByRecord(
            from: mobileSegmentRoots,
            now: now,
            calendar: calendar,
            isCancelled: isCancelled
        )
    }

    private func importLegacyRecordByRecord(
        from mobileSegmentRoots: [URL],
        now: Date,
        calendar: Calendar,
        isCancelled: @Sendable () -> Bool
    ) throws -> JournalImportRun? {
        if isCancelled() { return nil }
        var imported = 0
        var skipped = 0
        for root in mobileSegmentRoots {
            if isCancelled() { return nil }
            try self.importInterruptions(
                in: root, now: now, imported: &imported, skipped: &skipped, isCancelled: isCancelled
            )
            if isCancelled() { return nil }
            try self.importEmptyTombstones(
                in: root, now: now, imported: &imported, skipped: &skipped, isCancelled: isCancelled
            )
            if isCancelled() { return nil }
            try self.importManifests(
                in: root, now: now, imported: &imported, skipped: &skipped, isCancelled: isCancelled
            )
        }
        if isCancelled() { return nil }
        self.withWriteGate { gate in
            self.pruneWhileLocked(gate: gate, now: now, calendar: calendar)
        }
        return JournalImportRun(imported: imported, skipped: skipped)
    }

    // MARK: - Reads

    private enum DetailedEventsRead {
        case events([JournalEventRecord], skippedFile: Bool)
        case unreadable
    }

    func readEvents() -> JournalEventsRead {
        switch self.readEventsDetailed() {
        case .unreadable:
            return .unreadable
        case .events(let records, _):
            return .events(records)
        }
    }

    private func readEventsDetailed() -> DetailedEventsRead {
        JournalEventWriteRegistry.shared.incrementDirectoryReadCount(for: self.rootURL)
        var records: [JournalEventRecord] = []
        var skippedFile = false
        for kind in [JournalEventKind.loss, JournalEventKind.diagnostic] {
            switch self.readDirectory(self.directoryURL(kind == .loss ? "losses" : "diagnostics"), into: &records) {
            case .unreadable:
                return .unreadable
            case .ok(let skipped):
                if skipped {
                    skippedFile = true
                }
            }
        }
        return .events(records, skippedFile: skippedFile)
    }

    func diagnosticSection(now: Date, calendar: Calendar = .current) -> String {
        let result = self.withWriteGate { gate in
            self.pruneWhileLockedReturningEvents(gate: gate, now: now, calendar: calendar)
        }
        switch result {
        case .unreadable:
            return Self.unreadableLine
        case .events(let events):
            let cutoff = calendar.date(byAdding: .day, value: -Self.retentionDays, to: now) ?? now
            let recent = events
                .filter { $0.lastAt >= cutoff }
                .sorted { $0.lastAt == $1.lastAt ? $0.id > $1.id : $0.lastAt > $1.lastAt }
            let formatter = Self.localTimestamp(calendar: calendar)
            var lines = recent.map { record in
                self.diagnosticLine(record, formatter: formatter)
            }
            lines.append(self.importLine())
            return lines.joined(separator: "\n")
        }
    }

    func prune(now: Date, calendar: Calendar = .current) {
        self.withWriteGate { gate in
            self.pruneWhileLocked(gate: gate, now: now, calendar: calendar)
        }
    }

    private func pruneWhileLocked(gate: JournalEventWriteGate, now: Date, calendar: Calendar) {
        _ = self.pruneWhileLockedReturningEvents(gate: gate, now: now, calendar: calendar)
    }

    private func pruneWhileLockedReturningEvents(
        gate: JournalEventWriteGate,
        now: Date,
        calendar: Calendar
    ) -> JournalEventsRead {
        let preLossesStat = Self.statDirectory(self.directoryURL("losses"))
        let preDiagnosticsStat = Self.statDirectory(self.directoryURL("diagnostics"))
        let scan = self.readEventsDetailed()
        guard case .events(let events, let skippedFile) = scan else {
            gate.pruneState = nil
            return .unreadable
        }
        let ageCutoff = calendar.date(byAdding: .day, value: -Self.retentionDays, to: now) ?? now
        var losses = events.filter { $0.kind == .loss }
        var diagnostics = events.filter { $0.kind == .diagnostic || $0.kind == .legacy }
        let initialLossCount = losses.count
        let initialDiagnosticCount = diagnostics.count
        var deleteFailed = false
        losses.removeAll { event in
            self.removeIfExpired(event, ageCutoff: ageCutoff, deleteFailed: &deleteFailed)
        }
        diagnostics.removeAll { event in
            self.removeIfExpired(event, ageCutoff: ageCutoff, deleteFailed: &deleteFailed)
        }
        let survivingLosses = self.removeOverflow(losses, cap: self.lossCap, deleteFailed: &deleteFailed)
        let survivingDiagnostics = self.removeOverflow(diagnostics, cap: self.diagnosticCap, deleteFailed: &deleteFailed)
        let mutatedLosses = survivingLosses.count != initialLossCount
        let mutatedDiagnostics = survivingDiagnostics.count != initialDiagnosticCount

        if !skippedFile,
           !deleteFailed,
           !mutatedLosses,
           !mutatedDiagnostics,
           let preLossesStat,
           let preDiagnosticsStat,
           let lossesStat = Self.statDirectory(self.directoryURL("losses")),
           let diagnosticsStat = Self.statDirectory(self.directoryURL("diagnostics")),
           lossesStat == preLossesStat,
           diagnosticsStat == preDiagnosticsStat {
            var minAgedAt: Date?
            for loss in survivingLosses {
                minAgedAt = minAgedAt.map { min($0, loss.foundAt) } ?? loss.foundAt
            }
            for diagnostic in survivingDiagnostics {
                minAgedAt = minAgedAt.map { min($0, diagnostic.lastAt) } ?? diagnostic.lastAt
            }
            gate.pruneState = PruneState(
                lossesStat: lossesStat,
                diagnosticsStat: diagnosticsStat,
                lossCount: survivingLosses.count,
                diagnosticCount: survivingDiagnostics.count,
                minAgedAt: minAgedAt
            )
        } else {
            gate.pruneState = nil
        }

        return .events(survivingLosses + survivingDiagnostics)
    }

    // MARK: - Import walk

    private func importInterruptions(
        in root: URL,
        now: Date,
        imported: inout Int,
        skipped: inout Int,
        isCancelled: @Sendable () -> Bool
    ) throws {
        let directory = root
            .appendingPathComponent("interruptions", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
        let interruptionSkips = try self.importJSONFiles(in: directory, isCancelled: isCancelled) { data in
            try self.importTombstoneData(
                data, now: now, imported: &imported, skipped: &skipped, requireUndecodable: false
            )
        }
        skipped += interruptionSkips
    }

    private func importEmptyTombstones(
        in root: URL,
        now: Date,
        imported: inout Int,
        skipped: inout Int,
        isCancelled: @Sendable () -> Bool
    ) throws {
        let directory = root
            .appendingPathComponent("tombstones", isDirectory: true)
            .appendingPathComponent("empty", isDirectory: true)
        let tombstoneSkips = try self.importJSONFiles(in: directory, isCancelled: isCancelled) { data in
            try self.importTombstoneData(
                data, now: now, imported: &imported, skipped: &skipped, requireUndecodable: true
            )
        }
        skipped += tombstoneSkips
    }

    private func importManifests(
        in root: URL,
        now: Date,
        imported: inout Int,
        skipped: inout Int,
        isCancelled: @Sendable () -> Bool
    ) throws {
        for lifecycle in ["active", "pending", "failed"] {
            if isCancelled() { return }
            let directory = root.appendingPathComponent(lifecycle, isDirectory: true)
            let children = self.childURLs(directory)
            switch children {
            case .missing:
                continue
            case .unreadable:
                throw CocoaError(.fileReadUnknown)
            case .urls(let urls):
                for segment in urls {
                    if isCancelled() { return }
                    let manifest = segment.appendingPathComponent("manifest.json", isDirectory: false)
                    guard self.fileManager.fileExists(atPath: manifest.path) else { continue }
                    guard let data = try? Data(contentsOf: manifest) else {
                        self.noteSkipped(manifest.lastPathComponent)
                        skipped += 1
                        continue
                    }
                    do {
                        try self.withWrite {
                            try self.importManifestData(
                                data, name: manifest.lastPathComponent, now: now, imported: &imported, skipped: &skipped
                            )
                        }
                    } catch is JournalLegacyDecodeError {
                        self.noteSkipped(manifest.lastPathComponent)
                        skipped += 1
                    }
                }
            }
        }
    }

    /// Skips this walk counts itself. The consume closure owns the caller's counters, so this
    /// function does not take them: one call cannot both borrow them and close over them.
    private func importJSONFiles(
        in directory: URL,
        isCancelled: @Sendable () -> Bool,
        consume: (Data) throws -> Void
    ) throws -> Int {
        var skippedHere = 0
        switch self.childURLs(directory) {
        case .missing:
            return 0
        case .unreadable:
            throw CocoaError(.fileReadUnknown)
        case .urls(let urls):
            for url in urls where url.pathExtension == "json" {
                if isCancelled() { return skippedHere }
                guard let data = try? Data(contentsOf: url) else {
                    self.noteSkipped(url.lastPathComponent)
                    skippedHere += 1
                    continue
                }
                do {
                    try self.withWrite { try consume(data) }
                } catch is JournalLegacyDecodeError {
                    self.noteSkipped(url.lastPathComponent)
                    skippedHere += 1
                }
            }
        }
        return skippedHere
    }

    private func importTombstoneData(
        _ data: Data,
        now: Date,
        imported: inout Int,
        skipped: inout Int,
        requireUndecodable: Bool
    ) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let segmentString = object["segment_id"] as? String,
              let segmentID = UUID(uuidString: segmentString),
              let reason = object["reason"] as? String,
              let recordedString = object["recorded_at"] as? String,
              let recordedAt = Self.makeInternetDate().date(from: recordedString) else {
            throw JournalLegacyDecodeError.undecodable
        }
        if requireUndecodable && reason != "audio_undecodable_container" { return }
        if try self.recordLegacy(segmentID: segmentID, reason: reason, recordedAt: recordedAt, now: now) {
            imported += 1
        }
    }

    private func importManifestData(
        _ data: Data,
        name: String,
        now: Date,
        imported: inout Int,
        skipped: inout Int
    ) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let segmentString = object["segment_id"] as? String,
              let segmentID = UUID(uuidString: segmentString),
              let audio = object["audio"] as? [String: Any] else {
            throw JournalLegacyDecodeError.undecodable
        }
        guard let reason = audio["reason"] as? String, reason == "audio_undecodable_container" else { return }
        let recordedString = (audio["last_attempt_at"] as? String) ?? (object["updated_at"] as? String)
        guard let recordedString, let recordedAt = Self.makeInternetDate().date(from: recordedString) else {
            throw JournalLegacyDecodeError.undecodable
        }
        if try self.recordLegacy(segmentID: segmentID, reason: reason, recordedAt: recordedAt, now: now) {
            imported += 1
        }
    }

    private func noteSkipped(_ name: String) {
        journalEventLog.error("journal legacy import skipped name=\(name, privacy: .public)")
    }

    // MARK: - Retention

    private func removeIfExpired(
        _ event: JournalEventRecord,
        ageCutoff: Date,
        deleteFailed: inout Bool
    ) -> Bool {
        let agedAt = event.kind == .loss ? event.foundAt : event.lastAt
        guard agedAt < ageCutoff else { return false }
        if !self.deleteEvent(event) {
            deleteFailed = true
        }
        return true
    }

    private func removeOverflow(
        _ events: [JournalEventRecord],
        cap: Int,
        deleteFailed: inout Bool
    ) -> [JournalEventRecord] {
        guard events.count > cap else { return events }
        let oldest = events.sorted { lhs, rhs in
            let left = lhs.kind == .loss ? lhs.foundAt : lhs.lastAt
            let right = rhs.kind == .loss ? rhs.foundAt : rhs.lastAt
            return left == right ? lhs.id < rhs.id : left < right
        }
        let overflowCount = events.count - max(0, cap)
        for event in oldest.prefix(overflowCount) {
            if !self.deleteEvent(event) {
                deleteFailed = true
            }
        }
        return Array(oldest.dropFirst(overflowCount))
    }

    @discardableResult
    private func deleteEvent(_ event: JournalEventRecord) -> Bool {
        let url = self.eventURL(kind: event.kind == .loss ? .loss : .diagnostic, id: event.id)
        do {
            try self.fileManager.removeItem(at: url)
            return true
        } catch {
            return !self.fileManager.fileExists(atPath: url.path)
        }
    }

    // MARK: - Files

    private static func statDirectory(_ url: URL) -> DirStat? {
        var st = stat()
        let rc: Int32 = url.path.withCString { cPath in
            Darwin.lstat(cPath, &st) == 0 ? 0 : errno
        }
        if rc == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
            return DirStat(
                exists: true,
                dev: st.st_dev,
                ino: ino_t(st.st_ino),
                size: st.st_size,
                mtimeSec: Int(st.st_mtimespec.tv_sec),
                mtimeNsec: Int(st.st_mtimespec.tv_nsec),
                ctimeSec: Int(st.st_ctimespec.tv_sec),
                ctimeNsec: Int(st.st_ctimespec.tv_nsec)
            )
        }
        if rc == ENOENT {
            return .missing
        }
        return nil
    }

    private func writeRecord(_ record: JournalEventRecord, to url: URL) throws {
        try self.atomicWrite(try Self.makeEncoder().encode(record), to: url)
    }

    private func readRecord(at url: URL) throws -> JournalEventRecord {
        try Self.makeDecoder().decode(JournalEventRecord.self, from: Data(contentsOf: url))
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        try self.fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try data.write(to: temp, options: [])
            if self.fileManager.fileExists(atPath: url.path) {
                _ = try self.fileManager.replaceItemAt(url, withItemAt: temp)
            } else {
                try self.fileManager.moveItem(at: temp, to: url)
            }
        } catch {
            try? self.fileManager.removeItem(at: temp)
            throw error
        }
    }

    private enum DirectoryRead {
        case ok(skippedFile: Bool)
        case unreadable
    }

    private func readDirectory(_ url: URL, into records: inout [JournalEventRecord]) -> DirectoryRead {
        switch self.childURLs(url) {
        case .missing:
            return .ok(skippedFile: false)
        case .unreadable:
            journalEventLog.error("journal events directory unreadable")
            return .unreadable
        case .urls(let urls):
            let decoder = Self.makeDecoder()
            var skippedFile = false
            for file in urls where file.pathExtension == "json" {
                let data: Data
                do {
                    data = try Data(contentsOf: file)
                } catch {
                    journalEventLog.error("journal event unreadable name=\(file.lastPathComponent, privacy: .public)")
                    skippedFile = true
                    continue
                }
                do {
                    records.append(try decoder.decode(JournalEventRecord.self, from: data))
                } catch {
                    if !self.moveAside(file) {
                        skippedFile = true
                    }
                }
            }
            return .ok(skippedFile: skippedFile)
        }
    }

    private enum ChildList {
        case missing
        case unreadable
        case urls([URL])
    }

    private func childURLs(_ url: URL) -> ChildList {
        var isDirectory: ObjCBool = false
        guard self.fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return .missing }
        guard isDirectory.boolValue else { return .unreadable }
        do {
            return .urls(try self.fileManager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ))
        } catch {
            return .unreadable
        }
    }

    @discardableResult
    private func moveAside(_ url: URL) -> Bool {
        let aside = self.rootURL.appendingPathComponent("aside", isDirectory: true)
        do {
            try self.fileManager.createDirectory(at: aside, withIntermediateDirectories: true)
            let destination = aside.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)", isDirectory: false)
            try self.fileManager.moveItem(at: url, to: destination)
            journalEventLog.error("journal event undecodable moved aside name=\(url.lastPathComponent, privacy: .public)")
            return true
        } catch {
            journalEventLog.error("journal event aside failed name=\(url.lastPathComponent, privacy: .public)")
            return !self.fileManager.fileExists(atPath: url.path)
        }
    }

    private func eventURL(kind: JournalEventKind, id: String) -> URL {
        let folder = kind == .loss ? "losses" : "diagnostics"
        return self.directoryURL(folder).appendingPathComponent("\(Self.fileName(for: id)).json", isDirectory: false)
    }

    private func directoryURL(_ name: String) -> URL {
        self.rootURL.appendingPathComponent(name, isDirectory: true)
    }

    private var importURL: URL { self.rootURL.appendingPathComponent("import.json", isDirectory: false) }
    private var identityURL: URL { self.rootURL.appendingPathComponent("journal-identity.json", isDirectory: false) }

    static func fileName(for id: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-_")
        if id.unicodeScalars.allSatisfy({ allowed.contains($0) }) { return id }
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }

    private func diagnosticLine(_ record: JournalEventRecord, formatter: DateFormatter) -> String {
        var parts = [
            formatter.string(from: record.lastAt),
            record.kind.rawValue,
            record.source.rawValue,
            record.reason,
        ]
        if let segmentID = record.segmentID, !segmentID.isEmpty {
            parts.append(String(segmentID.prefix(8)))
        }
        if let captureAt = record.captureAt {
            parts.append(formatter.string(from: captureAt))
        }
        if let recordedAt = record.recordedAt {
            parts.append("recorded=\(formatter.string(from: recordedAt))")
        }
        if record.count > 1 {
            parts.append("count=\(record.count)")
            parts.append("first=\(formatter.string(from: record.foundAt))")
            parts.append("last=\(formatter.string(from: record.lastAt))")
        }
        if let duration = record.detail?.interruptionDuration {
            parts.append("interruption_duration=\(duration)")
        }
        if let successes = record.detail?.configurationRestartSuccesses {
            parts.append("configuration_restart_successes=\(successes)")
        }
        if let failures = record.detail?.configurationRestartFailures {
            parts.append("configuration_restart_failures=\(failures)")
        }
        if let frames = record.detail?.acceptedFrames {
            parts.append("accepted_frames=\(frames)")
        }
        if let frames = record.detail?.droppedFrames {
            parts.append("dropped_frames=\(frames)")
        }
        if let message = record.detail?.message, !message.isEmpty {
            parts.append("message=\"\(Self.exportMessage(message))\"")
        }
        return parts.joined(separator: " ")
    }

    static let exportMessageLimit = 200

    /// One line, no quotes of its own, bounded.
    static func exportMessage(_ message: String) -> String {
        let flat = message
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
        guard flat.count > Self.exportMessageLimit else { return flat }
        return String(flat.prefix(Self.exportMessageLimit)) + "…"
    }

    private func importLine() -> String {
        switch self.readImportMarker() {
        case .notRun:
            return AppStrings.ios_journalevents_importline3()
        case .complete(let imported, let skipped):
            return AppStrings.ios_journalevents_importline("\(imported)", "\(skipped)")
        case .failed(let reason):
            return AppStrings.ios_journalevents_importline2("\(reason)")
        }
    }

    private static func localTimestamp(calendar: Calendar) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func makeInternetDate() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }
}

private nonisolated enum JournalLegacyDecodeError: Error {
    case undecodable
}

private nonisolated struct IdentityMark: Codable {
    var identity: String
}

private nonisolated struct ImportMark: Codable {
    var status: String
    var imported: Int?
    var skipped: Int?
    var reason: String?
}

/// Deletes one existing part after recording the loss or diagnostic. A loss throw leaves the file.
nonisolated enum JournalPartRemoval {
    static func removeExisting(
        at url: URL,
        source: JournalEventSource,
        reason: String,
        segmentID: UUID,
        captureAt: Date?,
        now: Date,
        eventsRoot: URL,
        fileManager: FileManager = .default
    ) throws {
        switch JournalBoxedFile.existence(at: url, rule: .screen, acceptedFrames: 0, fileManager: fileManager) {
        case .absent, .unreadableSize:
            return
        case .present(let existed):
            let store = JournalEventStore(rootURL: eventsRoot)
            if existed {
                try store.recordLoss(
                    segmentID: segmentID,
                    source: source,
                    reason: reason,
                    captureAt: captureAt,
                    now: now
                )
            } else {
                do {
                    try store.recordDiagnostic(
                        segmentID: segmentID,
                        source: source,
                        reason: reason,
                        captureAt: captureAt,
                        now: now
                    )
                } catch {
                    journalEventLog.error("journal diagnostic record failed reason=\(reason, privacy: .public)")
                }
            }
            try fileManager.removeItem(at: url)
        }
    }
}

/// A capture part the uploader must not throw away. The canonical names and every numbered
/// sibling (`screen.mp4.part.1`, `screen-audio.m4a.part.<id>`) match. A later pass records
/// each one, then deletes it. Until that record is written, the file stays.
nonisolated enum JournalKeptPart {
    static let reason = "screencast_part_kept"

    static func isKeptPartFileName(_ name: String) -> Bool {
        let screen = MobileSegmentScreencastPaths.screenPartFilename
        let audio = MobileSegmentScreencastPaths.screenAudioPartFilename
        return name == screen || name.hasPrefix(screen + ".")
            || name == audio || name.hasPrefix(audio + ".")
    }

    static func source(forFileName name: String) -> JournalEventSource {
        let audio = MobileSegmentScreencastPaths.screenAudioPartFilename
        if name == audio || name.hasPrefix(audio + ".") {
            return .screenAudio
        }
        return .screencast
    }

    /// Files in `directory` the uploader has to classify. Nil when the directory cannot be listed,
    /// which is not a signal that it is safe to delete.
    static func urls(in directory: URL, fileManager: FileManager = .default) -> [URL]? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
            return []
        }
        guard isDirectory.boolValue else { return nil }
        let names: [String]
        do {
            names = try fileManager.contentsOfDirectory(atPath: directory.path)
        } catch {
            return nil
        }
        return names.compactMap { name in
            guard self.isKeptPartFileName(name) else { return nil }
            let url = directory.appendingPathComponent(name, isDirectory: false)
            var childIsDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &childIsDirectory),
                  !childIsDirectory.boolValue else {
                return nil
            }
            return url
        }
    }

    static func holdsUnrecordedPart(in directory: URL, fileManager: FileManager = .default) -> Bool {
        guard let urls = self.urls(in: directory, fileManager: fileManager) else { return true }
        return !urls.isEmpty
    }

    /// Records each kept part under the usual rule, then deletes it. A part whose size cannot be
    /// read, or whose loss cannot be written, stays. Returns false while any such part remains.
    @discardableResult
    static func classify(
        in directory: URL,
        segmentID: UUID,
        captureAt: Date?,
        now: Date,
        eventsRoot: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let urls = self.urls(in: directory, fileManager: fileManager) else { return false }
        for url in urls {
            do {
                try JournalPartRemoval.removeExisting(
                    at: url,
                    source: self.source(forFileName: url.lastPathComponent),
                    reason: Self.reason,
                    segmentID: segmentID,
                    captureAt: captureAt,
                    now: now,
                    eventsRoot: eventsRoot,
                    fileManager: fileManager
                )
            } catch {
                journalEventLog.error("journal kept part stayed name=\(url.lastPathComponent, privacy: .public)")
            }
        }
        return !self.holdsUnrecordedPart(in: directory, fileManager: fileManager)
    }
}

/// Picks a URL a capture writer can create. A loss that cannot be recorded, or a part whose
/// size cannot be read, leaves the old part in place and returns a fresh sibling name.
nonisolated enum JournalPartClaim {
    static func urlForNewCapture(
        canonical url: URL,
        source: JournalEventSource,
        reason: String,
        segmentID: UUID,
        captureAt: Date?,
        now: Date,
        eventsRoot: URL,
        fileManager: FileManager = .default
    ) -> URL {
        guard fileManager.fileExists(atPath: url.path) else { return url }
        do {
            try JournalPartRemoval.removeExisting(
                at: url,
                source: source,
                reason: reason,
                segmentID: segmentID,
                captureAt: captureAt,
                now: now,
                eventsRoot: eventsRoot,
                fileManager: fileManager
            )
        } catch {
            journalEventLog.error("journal part claim kept the previous file reason=\(reason, privacy: .public)")
        }
        guard fileManager.fileExists(atPath: url.path) else { return url }
        return self.freshURL(beside: url, fileManager: fileManager)
    }

    private static func freshURL(beside url: URL, fileManager: FileManager) -> URL {
        let directory = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        for index in 1...64 {
            let candidate = directory.appendingPathComponent("\(name).\(index)", isDirectory: false)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return directory.appendingPathComponent("\(name).\(UUID().uuidString)", isDirectory: false)
    }
}

/// What to do with an existing final when a finished part replaces it.
nonisolated struct JournalFinalReplacement: Sendable {
    var segmentID: UUID
    var source: JournalEventSource
    var captureAt: Date?
    var now: Date
    var eventsRoot: URL

    static let reason = "screencast_final_replaced"
    static let keepBothReason = "screencast_keep_both"

    /// Best effort: a failed write never changes the outcome.
    func recordKeepBoth() {
        do {
            try JournalEventStore(rootURL: self.eventsRoot).recordDiagnostic(
                segmentID: self.segmentID,
                source: self.source,
                reason: Self.keepBothReason,
                captureAt: self.captureAt,
                now: self.now
            )
        } catch {
            journalEventLog.error("journal diagnostic record failed reason=\(Self.keepBothReason, privacy: .public)")
        }
    }

    enum Decision: Sendable {
        case replace
        case keepBoth
    }

    func decision(partURL: URL, finalURL: URL, fileManager: FileManager) -> Decision {
        switch JournalBoxedFile.existence(at: finalURL, rule: .screen, acceptedFrames: 0, fileManager: fileManager) {
        case .absent:
            return .replace
        case .unreadableSize:
            return .keepBoth
        case .present(let existed):
            if existed, !Self.sameBytes(partURL, finalURL, fileManager: fileManager) {
                let store = JournalEventStore(rootURL: self.eventsRoot)
                do {
                    try store.recordLoss(
                        segmentID: self.segmentID,
                        source: self.source,
                        reason: Self.reason,
                        captureAt: self.captureAt,
                        now: self.now
                    )
                } catch {
                    journalEventLog.error("journal loss record failed reason=\(Self.reason, privacy: .public)")
                    return .keepBoth
                }
            } else if !existed {
                do {
                    try JournalEventStore(rootURL: self.eventsRoot).recordDiagnostic(
                        segmentID: self.segmentID,
                        source: self.source,
                        reason: Self.reason,
                        captureAt: self.captureAt,
                        now: self.now
                    )
                } catch {
                    journalEventLog.error("journal diagnostic record failed reason=\(Self.reason, privacy: .public)")
                }
            }
            return .replace
        }
    }

    private static func sameBytes(_ partURL: URL, _ finalURL: URL, fileManager: FileManager) -> Bool {
        guard let leftSize = (try? fileManager.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value,
              let rightSize = (try? fileManager.attributesOfItem(atPath: finalURL.path)[.size] as? NSNumber)?.int64Value,
              leftSize == rightSize,
              let left = try? Data(contentsOf: partURL),
              let right = try? Data(contentsOf: finalURL) else {
            return false
        }
        return left == right
    }
}
