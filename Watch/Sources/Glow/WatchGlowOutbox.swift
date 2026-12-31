// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

private let watchGlowOutboxLog = Logger(subsystem: "app.solstone.swift", category: "watch-glow-outbox")

/// Durable Watch-to-Phone outbox for Watch Glow items (`watch_glow_note`, `watch_glow_voice`,
/// `watch_glow_seal`). Disk directory contents are the single source of truth — no separate JSON
/// index file can drift on crash.
@MainActor
@Observable
final class WatchGlowOutbox {
    private static let backoffScheduleSeconds: [TimeInterval] = [60, 120, 300, 900, 3_600]

    private struct RetryState {
        var retryCount: Int
        var lastDeliveredAt: Date
        var nextRetryAt: Date
    }

    private struct QueuedEntry {
        let timestampMs: Int64
        let kind: String
        let id: String
        let url: URL
    }

    private(set) var pendingCount = 0

    @ObservationIgnored private let directoryURL: URL
    @ObservationIgnored private let session: any WatchConnectivitySession
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private var retryStates: [String: RetryState] = [:]
    @ObservationIgnored private var retryTimerTask: Task<Void, Never>?

    init(
        directoryURL: URL = URL.applicationSupportDirectory.appendingPathComponent("WatchGlowOutbox", isDirectory: true),
        session: any WatchConnectivitySession,
        clock: any ObserverClock = SystemObserverClock()
    ) {
        self.directoryURL = directoryURL
        self.session = session
        self.clock = clock
        self.refreshPendingCount()
    }

    deinit {
        self.retryTimerTask?.cancel()
    }

    static func backoffSeconds(forRetryCount retryCount: Int) -> TimeInterval {
        let index = min(max(retryCount - 1, 0), Self.backoffScheduleSeconds.count - 1)
        return Self.backoffScheduleSeconds[index]
    }

    func enqueueNote(_ note: WatchGlowTappedNoteEnvelope) throws {
        try WatchGlowRelayValidator.validateNote(note)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(note)
        guard data.count <= WatchGlowRelayValidator.maxNoteEnvelopeBytes else {
            throw WatchGlowRelayValidationError.oversizedPayload
        }
        try self.writeQueuedItem(kind: WatchGlowRelayKind.note, id: note.id, data: data)
        self.drain()
    }

    /// A clip already queued under this id is left as it is: the recorder tries a piece again when it
    /// couldn't tell whether the last try got through.
    func enqueueVoice(meta: WatchGlowVoiceClipMeta, wavData: Data) throws {
        guard !self.scanEntries().contains(where: { $0.id == meta.id }) else { return }
        let encoded = try WatchGlowVoiceClipCodec.encode(meta: meta, wavData: wavData)
        try self.writeQueuedItem(kind: WatchGlowRelayKind.voice, id: meta.id, data: encoded)
        self.drain()
    }

    func enqueueSeal(_ seal: WatchGlowSessionSeal) throws {
        try WatchGlowRelayValidator.validateSeal(seal)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(seal)
        guard data.count <= WatchGlowRelayValidator.maxSealEnvelopeBytes else {
            throw WatchGlowRelayValidationError.oversizedPayload
        }
        try self.writeQueuedItem(kind: WatchGlowRelayKind.seal, id: seal.id, data: data)
        self.drain()
    }

    /// Removes a queued item before ACK (used only when an accidental < 3 s no-tap glow is dropped).
    func removeUnackedItem(id: String) {
        let lowered = id.lowercased()
        for entry in self.scanEntries() where entry.id == lowered {
            try? FileManager.default.removeItem(at: entry.url)
        }
        self.retryStates.removeValue(forKey: lowered)
        self.refreshPendingCount()
        self.scheduleRetryTimerIfNeeded()
    }

    /// Returns true if any queued tapped note belongs to `sessionID`.
    func hasQueuedNote(forSessionID sessionID: String) -> Bool {
        let lowered = sessionID.lowercased()
        for entry in self.scanEntries() where entry.kind == WatchGlowRelayKind.note {
            guard let data = try? Data(contentsOf: entry.url),
                  let note = try? WatchGlowRelayValidator.validateNoteData(data)
            else { continue }
            if note.sessionID == lowered {
                return true
            }
        }
        return false
    }

    func queuedItemIDs() -> [String] {
        self.scanEntries().map(\.id)
    }

    func drain() {
        let entries = self.scanEntries()
        self.pendingCount = entries.count
        let liveIDs = Set(entries.map(\.id))
        self.retryStates = self.retryStates.filter { liveIDs.contains($0.key) }

        guard self.session.activationState == .activated else {
            self.scheduleRetryTimerIfNeeded()
            return
        }

        // Reconcile against in-flight WatchConnectivity transfers so relaunch or repeated drains
        // never duplicate an already-in-flight Watch Glow file transfer.
        var inFlightIDs: Set<String> = []
        for observation in self.session.outstandingFileTransfers {
            guard WatchGlowRelayKind.isWatchToPhoneGlowKind(observation.snapshot.kind),
                  !observation.snapshot.progress.isCancelled,
                  let uuid = observation.snapshot.segmentID
            else { continue }
            inFlightIDs.insert(uuid.uuidString.lowercased())
        }

        let now = self.clock.now()
        for entry in entries {
            guard !inFlightIDs.contains(entry.id) else { continue }
            if let retry = self.retryStates[entry.id], now < retry.nextRetryAt {
                continue
            }
            self.session.transferFile(
                entry.url,
                metadata: [
                    WatchGlowRelayKind.metadataKey: entry.kind,
                    "id": entry.id,
                ]
            )
            inFlightIDs.insert(entry.id)
        }
        self.scheduleRetryTimerIfNeeded()
    }

    func handleFileTransferFinished(_ completion: WatchConnectivityFileTransferCompletion) {
        guard WatchGlowRelayKind.isWatchToPhoneGlowKind(completion.kind) else { return }
        guard let id = completion.segmentID?.uuidString.lowercased()
            ?? Self.parseFilename(completion.fileURL.lastPathComponent)?.id
        else { return }
        // Only apply backoff if the item is still queued (unacked on disk).
        let entries = self.scanEntries()
        guard entries.contains(where: { $0.id == id }) else {
            self.retryStates.removeValue(forKey: id)
            self.pendingCount = entries.count
            self.scheduleRetryTimerIfNeeded()
            return
        }
        let now = self.clock.now()
        let nextRetryCount = (self.retryStates[id]?.retryCount ?? 0) + 1
        let delay = Self.backoffSeconds(forRetryCount: nextRetryCount)
        self.retryStates[id] = RetryState(
            retryCount: nextRetryCount,
            lastDeliveredAt: now,
            nextRetryAt: now.addingTimeInterval(delay)
        )
        self.pendingCount = entries.count
        self.scheduleRetryTimerIfNeeded()
    }

    /// Deletes a queued Watch Glow file ONLY when the Phone delivers a matching `watch_glow_ack`.
    @discardableResult
    func handleUserInfo(_ userInfo: [String: Any]) -> Bool {
        guard let ackID = WatchGlowACK.decodeID(from: userInfo) else { return false }
        var removed = false
        for entry in self.scanEntries() where entry.id == ackID {
            do {
                try FileManager.default.removeItem(at: entry.url)
                removed = true
            } catch {
                watchGlowOutboxLog.error("watch glow outbox ack delete failed: \(String(describing: error), privacy: .public)")
            }
        }
        self.retryStates.removeValue(forKey: ackID)
        self.refreshPendingCount()
        self.scheduleRetryTimerIfNeeded()
        if removed {
            self.drain()
        }
        return true
    }

    func nextScheduledRetryDate(forID id: String) -> Date? {
        self.retryStates[id.lowercased()]?.nextRetryAt
    }

    func retryCount(forID id: String) -> Int {
        self.retryStates[id.lowercased()]?.retryCount ?? 0
    }

    private func writeQueuedItem(kind: String, id: String, data: Data) throws {
        var dir = self.directoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        let stampMs = Int64(max(0, self.clock.now().timeIntervalSince1970 * 1000))
        let filename = "\(stampMs)-\(kind)-\(id).bin"
        let destination = dir.appendingPathComponent(filename, isDirectory: false)
        try data.write(
            to: destination,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        self.refreshPendingCount()
    }

    private func refreshPendingCount() {
        self.pendingCount = self.scanEntries().count
    }

    private func scanEntries() -> [QueuedEntry] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: self.directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var entries: [QueuedEntry] = []
        for url in urls {
            guard let parsed = Self.parseFilename(url.lastPathComponent) else { continue }
            entries.append(QueuedEntry(
                timestampMs: parsed.timestampMs,
                kind: parsed.kind,
                id: parsed.id,
                url: url
            ))
        }
        entries.sort {
            if $0.timestampMs != $1.timestampMs { return $0.timestampMs < $1.timestampMs }
            return $0.id < $1.id
        }
        return entries
    }

    private static func parseFilename(_ name: String) -> (timestampMs: Int64, kind: String, id: String)? {
        guard name.hasSuffix(".bin") else { return nil }
        let stem = String(name.dropLast(4))
        guard let firstDash = stem.firstIndex(of: "-"),
              let timestampMs = Int64(stem[..<firstDash])
        else { return nil }
        let rest = stem[stem.index(after: firstDash)...]
        guard let secondDash = rest.firstIndex(of: "-") else { return nil }
        let kind = String(rest[..<secondDash])
        let id = String(rest[rest.index(after: secondDash)...])
        guard WatchGlowRelayKind.isWatchToPhoneGlowKind(kind),
              WatchGlowRelayValidator.isValidLowercaseUUIDv4(id)
        else { return nil }
        return (timestampMs, kind, id)
    }

    private func scheduleRetryTimerIfNeeded() {
        self.retryTimerTask?.cancel()
        self.retryTimerTask = nil
        guard let earliest = self.retryStates.values.map(\.nextRetryAt).min() else { return }
        let waitSeconds = max(0.05, earliest.timeIntervalSince(self.clock.now()))
        let clock = self.clock
        self.retryTimerTask = Task { @MainActor [weak self] in
            do {
                try await clock.sleep(for: .milliseconds(Int64((waitSeconds * 1_000).rounded(.up))))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.retryTimerTask = nil
            self.drain()
        }
    }
}
