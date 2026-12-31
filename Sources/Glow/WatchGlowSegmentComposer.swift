// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated private let watchGlowComposerLog = Logger(subsystem: "app.solstone.swift", category: "watch-glow-composer")

/// Composes persisted Watch Glow relay items under `AppGroup/WatchGlowRelay/pending/<session_id>/`
/// into per-window journal glow segments (`GlowWire.Builder` + `device: "watch"`) and enqueues them
/// idempotently on `TransferEngine`.
actor WatchGlowSegmentComposer {
    static let stagingDirectoryName = ".staging"
    static let composedLedgerFileName = "composed-items.json"
    static let defaultUnsealedTimeoutSeconds: TimeInterval = 300
    static let composedLedgerRetentionSeconds: TimeInterval = 7 * 24 * 60 * 60
    static let composedLedgerMaxEntries = 2_048

    private nonisolated struct WindowKey: Hashable, Sendable {
        let sessionID: String
        let windowIndex: Int
    }

    private nonisolated struct ComposedLedgerEntry: Codable, Equatable, Sendable {
        let id: String
        let composedAt: Date
    }

    private nonisolated struct WireNoteLine: Encodable, Sendable {
        let id: String
        let at_ms: Int
        let text: String
        let category: WatchGlowTappedCategory
        let parts: [String]
        let word: WatchGlowTappedWord?
        let via_recent: Bool
    }

    private nonisolated struct PendingNoteFile: Sendable {
        let url: URL
        let modifiedAt: Date
        let envelope: WatchGlowTappedNoteEnvelope
    }

    private nonisolated struct PendingVoiceFile: Sendable {
        let url: URL
        let modifiedAt: Date
        let envelope: WatchGlowVoiceClipEnvelope
    }

    private nonisolated struct PendingSealFile: Sendable {
        let url: URL
        let modifiedAt: Date
        let seal: WatchGlowSessionSeal
    }

    private let rootURL: URL
    private let transferEngine: TransferEngine
    private let reportPending: @MainActor @Sendable (Bool?) -> Void
    private let unsealedTimeoutSeconds: TimeInterval
    private let clock: @Sendable () -> Date

    private var inFlightWindows: Set<WindowKey> = []
    private var pendingRescanWindows: Set<WindowKey> = []
    private var composedLedgerLoaded = false
    private var composedByItemID: [String: Date] = [:]

    init(
        rootURL: URL,
        transferEngine: TransferEngine,
        reportPending: @escaping @MainActor @Sendable (Bool?) -> Void = { _ in },
        unsealedTimeoutSeconds: TimeInterval = WatchGlowSegmentComposer.defaultUnsealedTimeoutSeconds,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.rootURL = rootURL
        self.reportPending = reportPending
        self.transferEngine = transferEngine
        self.unsealedTimeoutSeconds = unsealedTimeoutSeconds
        self.clock = clock
    }

    /// Deterministic lowercase RFC 4122 UUIDv4 for a complete sealed watch window.
    nonisolated static func sealedWindowUUID(sessionID: String, windowIndex: Int) -> UUID {
        WatchGlowRelayID.uuidv4(seed: "watch-glow-window:\(sessionID.lowercased()):\(windowIndex)")
    }

    /// Distinct deterministic lowercase RFC 4122 UUIDv4 for an unsealed / partial timeout fallback,
    /// ensuring late-arriving items never collide with an earlier fallback upload.
    nonisolated static func fallbackWindowUUID(sessionID: String, windowIndex: Int, itemIDs: [String]) -> UUID {
        let sorted = itemIDs.map { $0.lowercased() }.sorted().joined(separator: ",")
        return WatchGlowRelayID.uuidv4(seed: "watch-glow-fallback:\(sessionID.lowercased()):\(windowIndex):\(sorted)")
    }

    /// Normalizes a 24-byte `...Z` timestamp to the exact 29-byte `...+00:00` offset format required
    /// by the journal glow finish contract.
    nonisolated static func normalizeOpenedAt(_ value: String) -> String {
        if value.utf8.count == 24 && value.hasSuffix("Z") {
            return String(value.dropLast()) + "+00:00"
        }
        return value
    }

    /// Removes abandoned per-attempt staging directories on launch before composing pending sessions.
    func sweepAbandonedStaging() {
        let stagingRoot = self.rootURL.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: stagingRoot,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        for entry in entries {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    /// Composes all ready windows across every pending watch session directory.
    func composeAllPending() async {
        self.ensureLedgerLoaded()
        let pendingRoot = self.rootURL.appendingPathComponent(WatchGlowInbox.pendingDirectoryName, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: pendingRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            await self.publishPending()
            return
        }
        let sessionIDs = urls.map(\.lastPathComponent)
            .filter(WatchGlowRelayValidator.isValidLowercaseUUIDv4)
            .sorted()
        for sessionID in sessionIDs {
            await self.composeSession(sessionID)
        }
        await self.publishPending()
    }

    // Read names only. A seal may arrive after all its pieces have gone.
    private func pendingPieces() -> Bool? {
        let root = self.rootURL.appendingPathComponent(WatchGlowInbox.pendingDirectoryName)
        do {
            let sessions = try FileManager.default.contentsOfDirectory(atPath: root.path)
            for id in sessions where WatchGlowRelayValidator.isValidLowercaseUUIDv4(id) {
                let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(id).path)
                if files.contains(where: { $0.hasSuffix(".note") || $0.hasSuffix(".voice") }) { return true }
            }
            return false
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch {
            return nil
        }
    }

    private func publishPending() async {
        await self.reportPending(self.pendingPieces())
    }

    /// Composes all ready windows belonging to `sessionID`.
    func compose(sessionID rawSessionID: String) async {
        let sessionID = rawSessionID.lowercased()
        guard WatchGlowRelayValidator.isValidLowercaseUUIDv4(sessionID) else { return }
        await self.composeSession(sessionID)
        await self.publishPending()
    }

    private func composeSession(_ sessionID: String) async {
        self.ensureLedgerLoaded()

        let scanned = self.scanSessionDirectory(sessionID: sessionID)
        let windowIndices = scanned.allWindowIndices.sorted()
        for windowIndex in windowIndices {
            await self.composeWindowSerialized(WindowKey(sessionID: sessionID, windowIndex: windowIndex))
        }
        self.removeSessionDirectoryIfEmpty(sessionID: sessionID)
    }

    private func composeWindowSerialized(_ key: WindowKey) async {
        if self.inFlightWindows.contains(key) {
            self.pendingRescanWindows.insert(key)
            return
        }
        self.inFlightWindows.insert(key)
        defer { self.inFlightWindows.remove(key) }

        repeat {
            self.pendingRescanWindows.remove(key)
            await self.composeSingleWindow(key)
        } while self.pendingRescanWindows.contains(key)
    }

    private func composeSingleWindow(_ key: WindowKey) async {
        let scanned = self.scanSessionDirectory(sessionID: key.sessionID)
        let allNotes = scanned.notesByWindow[key.windowIndex] ?? []
        let allClips = scanned.clipsByWindow[key.windowIndex] ?? []
        let sealFile = scanned.sealsByWindow[key.windowIndex]

        if allNotes.isEmpty && allClips.isEmpty && sealFile == nil {
            return
        }

        // A seal or a later window may leave the inbox before the first clip
        // arrives. Save the split before removing even a duplicate or a lone seal.
        let splitID = WatchGlowRelayID.uuidv4(seed: "watch-glow-split:\(key.sessionID)").uuidString.lowercased()
        let knownSplit = self.composedByItemID[splitID] != nil
        let hasMultipleWindows = knownSplit || scanned.allWindowIndices.count > 1
            || key.windowIndex > 0 || sealFile?.seal.isFinal == false
        if hasMultipleWindows && !knownSplit {
            guard self.recordComposed(itemIDs: [splitID], requiresPersistence: true) else { return }
        }

        // Remove any lingering duplicate pending files whose item IDs were already committed in an
        // earlier fallback or prior attempt.
        var uncomposedNotes: [PendingNoteFile] = []
        var alreadyComposedURLs: [URL] = []
        for note in allNotes {
            if self.composedByItemID[note.envelope.id] != nil {
                alreadyComposedURLs.append(note.url)
            } else {
                uncomposedNotes.append(note)
            }
        }
        var uncomposedClips: [PendingVoiceFile] = []
        for clip in allClips {
            if self.composedByItemID[clip.envelope.meta.id] != nil {
                alreadyComposedURLs.append(clip.url)
            } else {
                uncomposedClips.append(clip)
            }
        }
        for url in alreadyComposedURLs {
            try? FileManager.default.removeItem(at: url)
        }

        let latestModified = (uncomposedNotes.map(\.modifiedAt) + uncomposedClips.map(\.modifiedAt) + (sealFile.map { [$0.modifiedAt] } ?? []))
            .max() ?? self.clock()
        let now = self.clock()
        let timedOut = now.timeIntervalSince(latestModified) >= self.unsealedTimeoutSeconds

        let onDiskNoteIDs = Set(uncomposedNotes.map(\.envelope.id))
        let onDiskClipIDs = Set(uncomposedClips.map(\.envelope.meta.id))

        let readyBySeal: Bool
        var anyExpectedPreviouslyComposed = false
        if let seal = sealFile?.seal {
            let missingNotes = seal.expectedNoteIDs.filter {
                !onDiskNoteIDs.contains($0) && self.composedByItemID[$0] == nil
            }
            let missingClips = seal.expectedClipIDs.filter {
                !onDiskClipIDs.contains($0) && self.composedByItemID[$0] == nil
            }
            anyExpectedPreviouslyComposed = seal.expectedNoteIDs.contains { self.composedByItemID[$0] != nil }
                || seal.expectedClipIDs.contains { self.composedByItemID[$0] != nil }
            readyBySeal = missingNotes.isEmpty && missingClips.isEmpty
        } else {
            readyBySeal = false
        }

        guard readyBySeal || timedOut else { return }

        // If every expected item was already composed by an earlier fallback and only the late seal
        // remains, retire the seal cleanly without re-sending anything.
        if uncomposedNotes.isEmpty && uncomposedClips.isEmpty {
            if let sealFile {
                try? FileManager.default.removeItem(at: sealFile.url)
            }
            return
        }

        let isFallback = (sealFile == nil) || !readyBySeal || anyExpectedPreviouslyComposed

        // 1. Sort and prepare voice clips with exact `glw1samp` continuation pinning and orphaned
        //    continuation recovery (`sampleOffset = 0`).
        let sortedClips = uncomposedClips.sorted { a, b in
            if a.envelope.meta.atMs != b.envelope.meta.atMs { return a.envelope.meta.atMs < b.envelope.meta.atMs }
            if a.envelope.meta.sampleOffset != b.envelope.meta.sampleOffset {
                return a.envelope.meta.sampleOffset < b.envelope.meta.sampleOffset
            }
            return a.envelope.meta.id < b.envelope.meta.id
        }

        var acceptedVoiceItems: [(id: String, atMs: Int, wavData: Data, endMs: Int)] = []
        var prevOffset: Int?
        var prevSamples = 0
        var prevAtMs = 0
        var prevEndMs = 0

        for clipFile in sortedClips {
            let meta = clipFile.envelope.meta
            guard let inspected = try? GlowWAVCodec.inspect(clipFile.envelope.wavData) else { continue }
            let clipDurationMs = max(1, (inspected.sampleCount + 15) / 16)
            let sampleOffset = inspected.sampleOffset ?? 0
            let atMs: Int
            let wavBytes: Data
            if sampleOffset > 0 {
                if let prevOffset,
                   prevSamples == GlowWAVCodec.maxSamplesPerClip,
                   prevOffset + prevSamples == sampleOffset
                {
                    // Pin continuation clip `at_ms` strictly to `prev.at_ms + prev.samples / 16`.
                    atMs = prevAtMs + prevSamples / 16
                    wavBytes = clipFile.envelope.wavData
                } else {
                    // Orphaned continuation (crash / partial fallback): re-encode at sampleOffset 0.
                    let pcmStart = 44
                    let pcmEnd = pcmStart + inspected.sampleCount * GlowWAVCodec.bytesPerSample
                    guard pcmEnd <= clipFile.envelope.wavData.count else { continue }
                    let rawPCM = clipFile.envelope.wavData.subdata(in: pcmStart..<pcmEnd)
                    guard let reencoded = try? GlowWAVCodec.encode(pcm: rawPCM, sampleOffset: 0) else { continue }
                    atMs = max(meta.atMs, prevEndMs)
                    wavBytes = reencoded
                }
            } else {
                atMs = max(meta.atMs, prevEndMs)
                wavBytes = clipFile.envelope.wavData
            }
            guard atMs + clipDurationMs <= WatchGlowRelayValidator.maxWindowDurationMs else { continue }
            let endMs = atMs + clipDurationMs
            acceptedVoiceItems.append((id: meta.id, atMs: atMs, wavData: wavBytes, endMs: endMs))
            prevOffset = (sampleOffset > 0 && wavBytes == clipFile.envelope.wavData) ? sampleOffset : 0
            prevSamples = inspected.sampleCount
            prevAtMs = atMs
            prevEndMs = endMs
        }

        // 2. Deduplicate and sort tapped notes.
        var seenNoteIDs: Set<String> = []
        let deduplicatedNotes = uncomposedNotes
            .sorted { a, b in
                if a.envelope.atMs != b.envelope.atMs { return a.envelope.atMs < b.envelope.atMs }
                if a.envelope.tappedAt != b.envelope.tappedAt { return a.envelope.tappedAt < b.envelope.tappedAt }
                return a.envelope.id < b.envelope.id
            }
            .filter { seenNoteIDs.insert($0.envelope.id).inserted }
            .prefix(WatchGlowRelayValidator.maxNotesPerWindow)

        let maxClipEndMs = acceptedVoiceItems.map(\.endMs).max() ?? 0
        let maxNoteAtMs = deduplicatedNotes.map(\.envelope.atMs).max() ?? 0
        let minimum = hasMultipleWindows && deduplicatedNotes.isEmpty ? 3_000 : 0
        let durationMs = min(
            WatchGlowRelayValidator.maxWindowDurationMs,
            max(minimum, sealFile?.seal.durationMs ?? 0, maxClipEndMs, maxNoteAtMs)
        )

        // 3. Drop empty windows and accidental standalone voice glows.
        guard GlowWire.allows(
            duration: durationMs,
            media: !acceptedVoiceItems.isEmpty,
            text: "",
            hasNotes: !deduplicatedNotes.isEmpty
        ) else {
            let retiredIDs = uncomposedNotes.map(\.envelope.id) + uncomposedClips.map(\.envelope.meta.id)
            self.recordComposed(itemIDs: retiredIDs)
            self.removeFiles(
                notes: uncomposedNotes,
                clips: uncomposedClips,
                seal: readyBySeal ? sealFile : nil
            )
            return
        }

        // 4. Encode canonical UTF-8 JSONL for tapped notes.
        var notesJSONL = Data()
        if !deduplicatedNotes.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var prevAtMs = 0
            var encodedLines: [Data] = []
            for noteFile in deduplicatedNotes {
                let n = noteFile.envelope
                let clampedAtMs = max(prevAtMs, min(n.atMs, durationMs))
                prevAtMs = clampedAtMs
                let line = WireNoteLine(
                    id: n.id,
                    at_ms: clampedAtMs,
                    text: n.text,
                    category: n.category,
                    parts: n.parts,
                    word: n.word,
                    via_recent: n.viaRecent
                )
                guard let lineBytes = try? encoder.encode(line),
                      !lineBytes.contains(0x0D),
                      !lineBytes.contains(0x0A)
                else { continue }
                let projectedSize = notesJSONL.count + (encodedLines.isEmpty ? 0 : 1) + lineBytes.count
                guard projectedSize <= GlowWire.maxNotesBytes else { break }
                if !encodedLines.isEmpty {
                    notesJSONL.append(0x0A)
                }
                notesJSONL.append(lineBytes)
                encodedLines.append(lineBytes)
            }
        }

        guard !acceptedVoiceItems.isEmpty || !notesJSONL.isEmpty else { return }

        // 5. Resolve opened_at timestamp (normalized to 29 bytes) and deterministic segment UUID.
        let rawOpenedAt = sealFile?.seal.openedAt
            ?? sortedClips.first?.envelope.meta.openedAt
            ?? deduplicatedNotes.first?.envelope.openedAt
            ?? WatchGlowRelayValidator.timestampString(from: now)
        let openedAtString = Self.normalizeOpenedAt(rawOpenedAt)
        let openedDate = WatchGlowRelayValidator.parseTimestamp(openedAtString) ?? now

        let composedItemIDs = acceptedVoiceItems.map(\.id) + deduplicatedNotes.map(\.envelope.id)
        let windowUUID = isFallback
            ? Self.fallbackWindowUUID(sessionID: key.sessionID, windowIndex: key.windowIndex, itemIDs: composedItemIDs)
            : Self.sealedWindowUUID(sessionID: key.sessionID, windowIndex: key.windowIndex)

        // 6. Stage into a unique per-attempt directory and build GlowWire payload.
        let stagingDir = self.rootURL
            .appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
            .appendingPathComponent("\(windowUUID.uuidString.lowercased())-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            var builder = GlowWire.Builder(id: windowUUID, directory: stagingDir)
            for voice in acceptedVoiceItems {
                try builder.append(GlowWire.Item(kind: .voice, at_ms: voice.atMs, data: voice.wavData))
            }
            if !notesJSONL.isEmpty {
                try builder.appendNotes(notesJSONL)
            }
            var manifest = try builder.finish(
                opened: openedDate,
                timestamp: openedAtString,
                duration: durationMs,
                device: .watch
            )
            var metaFields: [String: JSONValue] = ["device": .string(GlowWire.Device.watch.rawValue)]
            if isFallback || hasMultipleWindows {
                metaFields["session"] = .string(key.sessionID)
            }
            manifest.meta = .object(metaFields)

            _ = try await self.transferEngine.enqueueIfAbsent(
                manifest: manifest,
                payloadFileURLs: builder.files
            )
            // The transfer count takes over before the last local piece disappears.
            await self.transferEngine.flushStatusUpdate()
            self.recordComposed(itemIDs: composedItemIDs)
            self.removeFiles(
                notes: Array(deduplicatedNotes),
                clips: uncomposedClips,
                seal: readyBySeal ? sealFile : nil
            )
            await self.transferEngine.kick()
        } catch {
            watchGlowComposerLog.error("watch glow compose failed: \(String(describing: error), privacy: .public)")
        }
    }

    private struct ScannedSession {
        var notesByWindow: [Int: [PendingNoteFile]] = [:]
        var clipsByWindow: [Int: [PendingVoiceFile]] = [:]
        var sealsByWindow: [Int: PendingSealFile] = [:]
        var allWindowIndices: Set<Int> = []
    }

    private func scanSessionDirectory(sessionID: String) -> ScannedSession {
        var result = ScannedSession()
        let sessionDir = self.rootURL
            .appendingPathComponent(WatchGlowInbox.pendingDirectoryName, isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: sessionDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return result }

        for url in urls {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? self.clock()
            guard let data = try? Data(contentsOf: url) else { continue }
            switch url.pathExtension {
            case "note":
                guard let note = try? WatchGlowRelayValidator.validateNoteData(data) else { continue }
                result.notesByWindow[note.windowIndex, default: []].append(
                    PendingNoteFile(url: url, modifiedAt: modified, envelope: note)
                )
                result.allWindowIndices.insert(note.windowIndex)
            case "voice":
                guard let clip = try? WatchGlowVoiceClipCodec.decode(data) else { continue }
                result.clipsByWindow[clip.meta.windowIndex, default: []].append(
                    PendingVoiceFile(url: url, modifiedAt: modified, envelope: clip)
                )
                result.allWindowIndices.insert(clip.meta.windowIndex)
            case "seal":
                guard let seal = try? WatchGlowRelayValidator.validateSealData(data) else { continue }
                result.sealsByWindow[seal.windowIndex] = PendingSealFile(url: url, modifiedAt: modified, seal: seal)
                result.allWindowIndices.insert(seal.windowIndex)
            default:
                continue
            }
        }
        return result
    }

    private func removeFiles(notes: [PendingNoteFile], clips: [PendingVoiceFile], seal: PendingSealFile?) {
        for note in notes {
            try? FileManager.default.removeItem(at: note.url)
        }
        for clip in clips {
            try? FileManager.default.removeItem(at: clip.url)
        }
        if let seal {
            try? FileManager.default.removeItem(at: seal.url)
        }
    }

    private func removeSessionDirectoryIfEmpty(sessionID: String) {
        let sessionDir = self.rootURL
            .appendingPathComponent(WatchGlowInbox.pendingDirectoryName, isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
        guard let remaining = try? FileManager.default.contentsOfDirectory(
            at: sessionDir,
            includingPropertiesForKeys: nil,
            options: []
        ), remaining.isEmpty else { return }
        try? FileManager.default.removeItem(at: sessionDir)
    }

    private var ledgerURL: URL {
        self.rootURL.appendingPathComponent(Self.composedLedgerFileName, isDirectory: false)
    }

    private func ensureLedgerLoaded() {
        guard !self.composedLedgerLoaded else { return }
        self.composedLedgerLoaded = true
        guard let data = try? Data(contentsOf: self.ledgerURL),
              let entries = try? JSONDecoder().decode([ComposedLedgerEntry].self, from: data)
        else { return }
        let cutoff = self.clock().addingTimeInterval(-Self.composedLedgerRetentionSeconds)
        var loaded: [String: Date] = [:]
        for entry in entries where entry.composedAt >= cutoff && WatchGlowRelayValidator.isValidLowercaseUUIDv4(entry.id) {
            loaded[entry.id] = entry.composedAt
        }
        self.composedByItemID = loaded
    }

    @discardableResult
    private func recordComposed(itemIDs: [String], requiresPersistence: Bool = false) -> Bool {
        guard !itemIDs.isEmpty else { return true }
        let now = self.clock()
        var updated = self.composedByItemID
        for id in itemIDs {
            updated[id.lowercased()] = now
        }
        let cutoff = now.addingTimeInterval(-Self.composedLedgerRetentionSeconds)
        var entries = updated
            .filter { $0.value >= cutoff }
            .map { ComposedLedgerEntry(id: $0.key, composedAt: $0.value) }
        entries.sort {
            if $0.composedAt != $1.composedAt { return $0.composedAt > $1.composedAt }
            return $0.id < $1.id
        }
        if entries.count > Self.composedLedgerMaxEntries {
            entries = Array(entries.prefix(Self.composedLedgerMaxEntries))
        }
        let indexed = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.composedAt) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let encoded = try encoder.encode(entries)
            try FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
            try encoded.write(
                to: self.ledgerURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        } catch {
            // Already queued items still need replay protection in this process.
            // A split alone must survive a relaunch before we can rely on it.
            if !requiresPersistence { self.composedByItemID = indexed }
            watchGlowComposerLog.error("could not save watch glow composition ledger")
            return false
        }
        self.composedByItemID = indexed
        return true
    }
}
