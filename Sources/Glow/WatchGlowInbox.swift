// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

private let watchGlowInboxLog = Logger(subsystem: "app.solstone.swift", category: "watch-glow-inbox")

/// Phone-side pre-activation receiver for Watch Glow items (`watch_glow_note`, `watch_glow_voice`,
/// `watch_glow_seal`). Persists validated items atomically under `AppGroup/WatchGlowRelay/pending/`
/// before sending `watch_glow_ack`, honors `AgeSignalGate`, and keeps a bounded 7-day/2,048-entry
/// ACK ledger for idempotent duplicate replays.
@MainActor
final class WatchGlowInbox {
    nonisolated static let rootDirectoryName = "WatchGlowRelay"
    nonisolated static let pendingDirectoryName = "pending"
    nonisolated static let incomingDirectoryName = ".incoming"
    nonisolated static let ackLedgerFileName = "ack-ledger.json"
    nonisolated static let ackLedgerRetentionSeconds: TimeInterval = 7 * 24 * 60 * 60
    nonisolated static let ackLedgerMaxEntries = 2_048

    private nonisolated struct ACKLedgerEntry: Codable, Equatable, Sendable {
        let id: String
        let ackedAt: Date
    }

    let rootURL: URL
    var onItemReceived: (@MainActor (_ sessionID: String) -> Void)?

    private let session: any WatchConnectivitySession
    private let ageGate: AgeSignalGate
    private let clock: @Sendable () -> Date
    private let flush: @Sendable (URL) throws -> Void
    private var ackedByID: [String: Date] = [:]

    init(
        session: any WatchConnectivitySession,
        rootURL: URL? = nil,
        fileManager: FileManager = .default,
        ageGate: AgeSignalGate = .live,
        clock: @escaping @Sendable () -> Date = Date.init,
        flush: @escaping @Sendable (URL) throws -> Void = { try FileFlush.flush($0) }
    ) throws {
        self.session = session
        self.ageGate = ageGate
        self.clock = clock
        self.flush = flush
        self.rootURL = try rootURL
            ?? AppGroupContainer.rootURL(fileManager: fileManager)
                .appendingPathComponent(Self.rootDirectoryName, isDirectory: true)
        self.loadACKLedger()
    }

    var pendingRootURL: URL {
        self.rootURL.appendingPathComponent(Self.pendingDirectoryName, isDirectory: true)
    }

    func pendingDirectory(forSessionID sessionID: String) -> URL {
        self.pendingRootURL.appendingPathComponent(sessionID.lowercased(), isDirectory: true)
    }

    func pendingSessionIDs() -> [String] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: self.pendingRootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.map(\.lastPathComponent)
            .filter(WatchGlowRelayValidator.isValidLowercaseUUIDv4)
            .sorted()
    }

    func receiveFile(_ scratchURL: URL, metadata: [String: Any]) async {
        defer { try? FileManager.default.removeItem(at: scratchURL) }
        guard self.ageGate.allowsActivity() else {
            return
        }
        guard let kind = metadata[WatchGlowRelayKind.metadataKey] as? String,
              WatchGlowRelayKind.isWatchToPhoneGlowKind(kind),
              let rawID = metadata["id"] as? String
        else {
            watchGlowInboxLog.warning("watch glow inbox rejected missing kind or id")
            return
        }
        let id = rawID.lowercased()
        guard WatchGlowRelayValidator.isValidLowercaseUUIDv4(id) else {
            watchGlowInboxLog.warning("watch glow inbox rejected invalid id")
            return
        }

        if self.ackedByID[id] != nil {
            self.sendACK(id: id)
            return
        }

        guard let data = try? Data(contentsOf: scratchURL), !data.isEmpty else {
            watchGlowInboxLog.warning("watch glow inbox rejected unreadable scratch file")
            return
        }

        let sessionID: String
        let fileExtension: String
        do {
            switch kind {
            case WatchGlowRelayKind.note:
                let note = try WatchGlowRelayValidator.validateNoteData(data)
                guard note.id == id else { return }
                sessionID = note.sessionID
                fileExtension = "note"
            case WatchGlowRelayKind.voice:
                let clip = try WatchGlowVoiceClipCodec.decode(data)
                guard clip.meta.id == id else { return }
                sessionID = clip.meta.sessionID
                fileExtension = "voice"
            case WatchGlowRelayKind.seal:
                let seal = try WatchGlowRelayValidator.validateSealData(data)
                guard seal.id == id else { return }
                sessionID = seal.sessionID
                fileExtension = "seal"
            default:
                return
            }
        } catch {
            watchGlowInboxLog.warning("watch glow inbox validation failed: \(String(describing: error), privacy: .public)")
            return
        }

        do {
            let file = try self.persistAtomically(data: data, sessionID: sessionID, id: id, fileExtension: fileExtension)
            // The watch deletes its only copy on the ACK, so this one has to outlast a power cut first.
            // Without the ACK the watch sends it again.
            for url in [file, file.deletingLastPathComponent(), self.pendingRootURL] {
                try self.flush(url)
            }
            self.recordACKed(id: id)
            self.sendACK(id: id)
            self.onItemReceived?(sessionID)
        } catch {
            watchGlowInboxLog.error("watch glow inbox persist failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func persistAtomically(
        data: Data,
        sessionID: String,
        id: String,
        fileExtension: String
    ) throws -> URL {
        let manager = FileManager.default
        var root = self.rootURL
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)

        let incomingDir = self.rootURL.appendingPathComponent(Self.incomingDirectoryName, isDirectory: true)
        let sessionDir = self.pendingDirectory(forSessionID: sessionID)
        try manager.createDirectory(at: incomingDir, withIntermediateDirectories: true)
        try manager.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        let destination = sessionDir.appendingPathComponent("\(id).\(fileExtension)", isDirectory: false)
        if manager.fileExists(atPath: destination.path) {
            return destination
        }
        let tempURL = incomingDir.appendingPathComponent("\(id).\(UUID().uuidString).tmp", isDirectory: false)
        try data.write(
            to: tempURL,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        do {
            try manager.moveItem(at: tempURL, to: destination)
        } catch {
            try? manager.removeItem(at: tempURL)
            if manager.fileExists(atPath: destination.path) {
                return destination
            }
            throw error
        }
        return destination
    }

    private var ackLedgerURL: URL {
        self.rootURL.appendingPathComponent(Self.ackLedgerFileName, isDirectory: false)
    }

    private func loadACKLedger() {
        guard let data = try? Data(contentsOf: self.ackLedgerURL),
              let entries = try? JSONDecoder().decode([ACKLedgerEntry].self, from: data)
        else { return }
        let cutoff = self.clock().addingTimeInterval(-Self.ackLedgerRetentionSeconds)
        var loaded: [String: Date] = [:]
        for entry in entries where entry.ackedAt >= cutoff && WatchGlowRelayValidator.isValidLowercaseUUIDv4(entry.id) {
            loaded[entry.id] = entry.ackedAt
        }
        self.ackedByID = loaded
    }

    private func recordACKed(id: String) {
        let now = self.clock()
        self.ackedByID[id] = now
        let cutoff = now.addingTimeInterval(-Self.ackLedgerRetentionSeconds)
        var entries = self.ackedByID
            .filter { $0.value >= cutoff }
            .map { ACKLedgerEntry(id: $0.key, ackedAt: $0.value) }
        entries.sort {
            if $0.ackedAt != $1.ackedAt { return $0.ackedAt > $1.ackedAt }
            return $0.id < $1.id
        }
        if entries.count > Self.ackLedgerMaxEntries {
            entries = Array(entries.prefix(Self.ackLedgerMaxEntries))
        }
        self.ackedByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.ackedAt) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let encoded = try? encoder.encode(entries) {
            try? FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
            try? encoded.write(
                to: self.ackLedgerURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        }
    }

    private func sendACK(id: String) {
        let ack = WatchGlowACK.userInfo(id: id)
        self.session.transferUserInfo(ack)
        if self.session.isReachable {
            self.session.sendMessage(ack)
        }
    }
}
