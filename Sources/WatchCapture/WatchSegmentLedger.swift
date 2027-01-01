// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

private let watchSegmentLedgerLog = Logger(subsystem: "app.solstone.swift", category: "watch-ledger")

nonisolated struct WatchSegmentLedgerStore: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var receivedAt: Date?
        var handedAt: Date?
        var droppedAt: Date?
        var refusedAt: Date?

        init(receivedAt: Date? = nil, handedAt: Date? = nil, droppedAt: Date? = nil, refusedAt: Date? = nil) {
            self.receivedAt = receivedAt
            self.handedAt = handedAt
            self.droppedAt = droppedAt
            self.refusedAt = refusedAt
        }

        var isTerminal: Bool {
            self.handedAt != nil || self.droppedAt != nil
        }

        var terminalAt: Date? {
            switch (self.handedAt, self.droppedAt) {
            case (.some(let handedAt), .some(let droppedAt)):
                max(handedAt, droppedAt)
            case (.some(let handedAt), .none):
                handedAt
            case (.none, .some(let droppedAt)):
                droppedAt
            case (.none, .none):
                nil
            }
        }
    }

    var entries: [String: Entry]
    var lifetimeReceived: Int
    var lifetimeHanded: Int

    static var empty: Self {
        Self(entries: [:], lifetimeReceived: 0, lifetimeHanded: 0)
    }
}

nonisolated enum WatchSegmentLedgerEntryState: String, Codable, Equatable, Sendable {
    case received
    case handed
    case dropped
    case handedAndDropped
}

nonisolated struct WatchSegmentLedgerEntrySnapshot: Codable, Equatable, Sendable {
    let segmentID: UUID
    let state: WatchSegmentLedgerEntryState
    let receivedAt: Date?
    let handedAt: Date?
    let droppedAt: Date?
    let receivedAgeSeconds: TimeInterval?
    let handedAgeSeconds: TimeInterval?
    let droppedAgeSeconds: TimeInterval?
}

nonisolated struct WatchSegmentLedgerSnapshotCounts: Codable, Equatable, Sendable {
    let retainedEntryCount: Int
    let receivedOnlyCount: Int
    let handedCount: Int
    let droppedCount: Int
    let handedAndDroppedCount: Int
}

nonisolated struct WatchSegmentLedgerReadSnapshot: Codable, Equatable, Sendable {
    let asOf: Date
    let entriesByID: [UUID: WatchSegmentLedgerEntrySnapshot]
    let counts: WatchSegmentLedgerSnapshotCounts
}

nonisolated private enum WatchSegmentLedgerError: Error, Sendable {
    case fileURLUnavailable
}

@MainActor
@Observable
final class WatchSegmentLedger {
    private static let ledgerFilename = "ledger.json"
    private static let pruneInterval: TimeInterval = 7 * 24 * 60 * 60

    private let fileURL: URL?
    private let clock: @MainActor @Sendable () -> Date
    private var store: WatchSegmentLedgerStore
    private(set) var lastLedgerError: String?

    init(
        fileURL: URL? = nil,
        clock: @escaping @MainActor @Sendable () -> Date = Date.init
    ) {
        let resolvedFileURL: URL?
        let initialError: String?
        if let fileURL {
            resolvedFileURL = fileURL
            initialError = nil
        } else {
            do {
                resolvedFileURL = try AppGroupContainer.rootURL()
                    .appendingPathComponent(WatchRelayReceiver.rootDirectoryName, isDirectory: true)
                    .appendingPathComponent(Self.ledgerFilename, isDirectory: false)
                initialError = nil
            } catch {
                resolvedFileURL = nil
                initialError = AppStrings.ios_watch_initialerror("\(String(describing: error))")
            }
        }

        self.fileURL = resolvedFileURL
        self.clock = clock
        self.store = .empty
        self.lastLedgerError = nil

        if let initialError {
            self.setLedgerError(initialError)
        } else {
            self.load()
        }
    }

    var lifetimeReceived: Int {
        self.store.lifetimeReceived
    }

    var lifetimeHanded: Int {
        self.store.lifetimeHanded
    }

    var nonTerminalCount: Int {
        self.store.entries.values.filter { entry in
            entry.receivedAt != nil && !entry.isTerminal && entry.refusedAt == nil
        }.count
    }

    var oldestNonTerminalReceivedAt: Date? {
        var oldest: Date?
        for entry in self.store.entries.values where entry.receivedAt != nil && !entry.isTerminal && entry.refusedAt == nil {
            guard let receivedAt = entry.receivedAt else {
                continue
            }
            if let current = oldest {
                if receivedAt < current {
                    oldest = receivedAt
                }
            } else {
                oldest = receivedAt
            }
        }
        return oldest
    }

    var lastHandedAt: Date? {
        var latest: Date?
        for entry in self.store.entries.values {
            guard let handedAt = entry.handedAt else { continue }
            if latest.map({ handedAt > $0 }) ?? true {
                latest = handedAt
            }
        }
        return latest
    }

    var committedOrTerminalSegmentIDs: [UUID] {
        // load() does not prune, so launch sweep size is bounded in practice by
        // persisted mutations and the 7-day terminal prune interval, not by a read-only load.
        self.store.entries.compactMap { key, entry in
            guard entry.isTerminal || entry.receivedAt != nil else { return nil }
            return UUID(uuidString: key)
        }
        .sorted { $0.uuidString < $1.uuidString }
    }

    /// The committed or terminal segments whose latest event falls within `interval` of now.
    func committedOrTerminalSegmentIDs(within interval: TimeInterval) -> [UUID] {
        let cutoff = self.clock().addingTimeInterval(-interval)
        return self.store.entries.compactMap { key, entry in
            guard entry.isTerminal || entry.receivedAt != nil else { return nil }
            let latest = [entry.receivedAt, entry.terminalAt].compactMap { $0 }.max()
            guard let latest, latest >= cutoff else { return nil }
            return UUID(uuidString: key)
        }
        .sorted { $0.uuidString < $1.uuidString }
    }

    func recordReceived(id: UUID) {
        let before = self.store
        let key = id.uuidString
        var entry = self.store.entries[key] ?? WatchSegmentLedgerStore.Entry()
        if self.store.entries[key] == nil || (entry.receivedAt == nil && !entry.isTerminal) {
            entry.receivedAt = self.clock()
            self.store.lifetimeReceived += 1
        }
        self.store.entries[key] = entry
        self.pruneAndPersist(from: before)
    }

    func recordHanded(id: UUID) {
        let before = self.store
        let key = id.uuidString
        let now = self.clock()
        var entry = self.store.entries[key] ?? WatchSegmentLedgerStore.Entry()

        if entry.droppedAt != nil && entry.handedAt == nil {
            self.logConflict("watch ledger hand-after-drop id=\(id.uuidString)")
            self.store.entries[key] = entry
            self.pruneAndPersist(from: before)
            return
        }

        if entry.handedAt == nil {
            if entry.receivedAt == nil {
                entry.receivedAt = now
                self.store.lifetimeReceived += 1
            }
            entry.handedAt = now
            entry.refusedAt = nil
            self.store.lifetimeHanded += 1
        }

        self.store.entries[key] = entry
        self.pruneAndPersist(from: before)
    }

    func recordDropped(id: UUID) {
        let before = self.store
        let key = id.uuidString
        let now = self.clock()
        var entry = self.store.entries[key] ?? WatchSegmentLedgerStore.Entry()
        let wasUnknown = self.store.entries[key] == nil

        if entry.handedAt != nil {
            self.logConflict("watch ledger drop-after-hand id=\(id.uuidString)")
            self.store.entries[key] = entry
            self.pruneAndPersist(from: before)
            return
        }

        if entry.droppedAt == nil {
            entry.droppedAt = now
            entry.refusedAt = nil
            if wasUnknown {
                self.store.lifetimeReceived += 1
            }
        }

        self.store.entries[key] = entry
        self.pruneAndPersist(from: before)
    }

    /// Records that the transfer engine set this segment aside in needs attention.
    /// The entry stays non-terminal so a later retry delivery or owner drop settles cleanly,
    /// while no longer counting as an actively-syncing handoff.
    func recordRefused(id: UUID) {
        let before = self.store
        let key = id.uuidString
        let now = self.clock()
        var entry = self.store.entries[key] ?? WatchSegmentLedgerStore.Entry()
        let wasUnknown = self.store.entries[key] == nil
        guard !entry.isTerminal else { return }
        if entry.receivedAt == nil {
            entry.receivedAt = now
            if wasUnknown {
                self.store.lifetimeReceived += 1
            }
        }
        if entry.refusedAt == nil {
            entry.refusedAt = now
        }
        self.store.entries[key] = entry
        self.pruneAndPersist(from: before)
    }

    /// Clears a prior refusal marker when a segment returns to the active send queue.
    func clearRefused(id: UUID) {
        let before = self.store
        let key = id.uuidString
        guard var entry = self.store.entries[key], !entry.isTerminal, entry.refusedAt != nil else { return }
        entry.refusedAt = nil
        self.store.entries[key] = entry
        self.pruneAndPersist(from: before)
    }

    /// Synchronizes ledger refusal markers with the transfer engine's current watch items.
    func reconcileRefused(attentionIDs: Set<UUID>, queuedIDs: Set<UUID>) {
        let before = self.store
        let now = self.clock()
        for (key, var entry) in self.store.entries {
            guard !entry.isTerminal, let id = UUID(uuidString: key) else { continue }
            if attentionIDs.contains(id), entry.refusedAt == nil {
                entry.refusedAt = now
                self.store.entries[key] = entry
            } else if queuedIDs.contains(id), entry.refusedAt != nil {
                entry.refusedAt = nil
                self.store.entries[key] = entry
            }
        }
        self.pruneAndPersist(from: before)
    }

    /// A failed write can leave the in-memory ledger ahead of durable receipts.
    func confirmedIDs(in ids: [UUID]) -> Set<UUID>? {
        guard self.lastLedgerError == nil else { return nil }
        return Set(ids.filter { id in
            guard let entry = self.store.entries[id.uuidString] else { return false }
            return entry.isTerminal || entry.receivedAt != nil
        })
    }

    func isTerminal(id: UUID) -> Bool {
        self.store.entries[id.uuidString]?.isTerminal == true
    }

    func readSnapshot(asOf: Date) -> DiagnosticAvailability<WatchSegmentLedgerReadSnapshot> {
        if let lastLedgerError, !lastLedgerError.isEmpty {
            let redactedReason = WatchTransferFailureFormatter.redactedDescription(lastLedgerError)
            return .unavailable(reason: WatchRelayDiagnosticsEnvelopeReason.bounded(redactedReason))
        }

        var entriesByID: [UUID: WatchSegmentLedgerEntrySnapshot] = [:]
        var receivedOnlyCount = 0
        var handedCount = 0
        var droppedCount = 0
        var handedAndDroppedCount = 0

        for (key, entry) in self.store.entries {
            guard let segmentID = UUID(uuidString: key),
                  let state = Self.snapshotState(for: entry)
            else {
                continue
            }

            switch state {
            case .received:
                receivedOnlyCount += 1
            case .handed:
                handedCount += 1
            case .dropped:
                droppedCount += 1
            case .handedAndDropped:
                handedAndDroppedCount += 1
            }

            entriesByID[segmentID] = WatchSegmentLedgerEntrySnapshot(
                segmentID: segmentID,
                state: state,
                receivedAt: entry.receivedAt,
                handedAt: entry.handedAt,
                droppedAt: entry.droppedAt,
                receivedAgeSeconds: entry.receivedAt.map { asOf.timeIntervalSince($0) },
                handedAgeSeconds: entry.handedAt.map { asOf.timeIntervalSince($0) },
                droppedAgeSeconds: entry.droppedAt.map { asOf.timeIntervalSince($0) }
            )
        }

        return .available(WatchSegmentLedgerReadSnapshot(
            asOf: asOf,
            entriesByID: entriesByID,
            counts: WatchSegmentLedgerSnapshotCounts(
                retainedEntryCount: entriesByID.count,
                receivedOnlyCount: receivedOnlyCount,
                handedCount: handedCount,
                droppedCount: droppedCount,
                handedAndDroppedCount: handedAndDroppedCount
            )
        ))
    }
}

private extension WatchSegmentLedger {
    static func snapshotState(for entry: WatchSegmentLedgerStore.Entry) -> WatchSegmentLedgerEntryState? {
        switch (entry.receivedAt, entry.handedAt, entry.droppedAt) {
        case (_, .some, .some):
            .handedAndDropped
        case (_, .some, .none):
            .handed
        case (_, .none, .some):
            .dropped
        case (.some, .none, .none):
            .received
        case (.none, .none, .none):
            nil
        }
    }

    func load() {
        guard let fileURL else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            self.store = try decoder.decode(WatchSegmentLedgerStore.self, from: data)
        } catch {
            self.store = .empty
            self.setLedgerError(AppStrings.ios_watch_store("\(String(describing: error))"))
        }
    }

    /// Writes only when the event or the prune changed the ledger, or an earlier write failed.
    /// The relay reports the same segment many times, and most reports change nothing.
    func pruneAndPersist(from before: WatchSegmentLedgerStore) {
        self.pruneTerminalEntries()
        guard self.store != before || self.lastLedgerError != nil else { return }
        do {
            try self.persist()
            self.lastLedgerError = nil
        } catch {
            self.setLedgerError(AppStrings.ios_watch_pruneandpersist("\(String(describing: error))"))
        }
    }

    func pruneTerminalEntries() {
        let cutoff = self.clock().addingTimeInterval(-Self.pruneInterval)
        self.store.entries = self.store.entries.filter { _, entry in
            guard let terminalAt = entry.terminalAt else { return true }
            return terminalAt >= cutoff
        }
    }

    func persist() throws {
        guard let fileURL else {
            throw WatchSegmentLedgerError.fileURLUnavailable
        }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self.store)
        try data.write(to: fileURL, options: [.atomic])
    }

    func setLedgerError(_ message: String) {
        self.lastLedgerError = message
        watchSegmentLedgerLog.error("\(message, privacy: .public)")
    }

    func logConflict(_ message: String) {
        watchSegmentLedgerLog.error("\(message, privacy: .public)")
    }
}
