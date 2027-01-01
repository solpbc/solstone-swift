// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated private let glowDraftLog = Logger(subsystem: "app.solstone.swift", category: "glow")

/// One session, serialized on the capture queue. Only the current writing is recoverable.
nonisolated struct GlowDraft {
    private nonisolated struct Header: Codable {
        let id: UUID
        let opened: Date
        let timestamp: String
    }

    private nonisolated struct Editor: Codable {
        var version = UUID()
        var text = ""
        var intervals: [[Int]] = []
        var started: Int?
        var through = 0
    }

    private let header: Header
    private let directory: URL
    private var editor = Editor()
    private var lastBin: [GlowWire.Kind: Int] = [:]
    private var voiceEndFrame = 0
    private nonisolated struct Clip: Codable {
        let start: Int
        var samples: Int
    }
    private var clips: [Clip] = []
    private var generation: Double?
    private var nextSourceFrame: Int64?
    private var clipsURL: URL { self.directory.appendingPathComponent("clips") }
    private var editorURL: URL { self.directory.appendingPathComponent("writing") }
    private var dirtyURL: URL { self.directory.appendingPathComponent("editing") }
    private static let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    static var root: URL { URL.applicationSupportDirectory.appendingPathComponent("GlowDrafts", isDirectory: true) }

    private static func zone(of stamp: String) throws -> TimeZone {
        guard let zone = TimeZone(identifier: "GMT" + stamp.suffix(6)) else { throw CocoaError(.fileReadCorruptFile) }
        return zone
    }

    private static func timestampFormatter(zone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSxxx"
        return formatter
    }

    init(id: UUID, opened: Date, root: URL = Self.root, zone: TimeZone = .current) throws {
        let formatter = Self.timestampFormatter(zone: zone)
        self.header = Header(id: id, opened: opened, timestamp: formatter.string(from: opened))
        self.directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        var parent = root
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try parent.setResourceValues(flags)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: false)
        try self.invalidate(self.editor.version)
        try self.saveEditor()
        try GlowWire.encode(self.header).write(to: self.directory.appendingPathComponent("header"), options: Self.options)
    }

    init(recovering directory: URL) throws {
        self.directory = directory
        self.header = try JSONDecoder().decode(Header.self, from: Data(contentsOf: directory.appendingPathComponent("header")))
        guard directory.lastPathComponent == self.header.id.uuidString else { throw CocoaError(.fileReadCorruptFile) }
        self.editor = try JSONDecoder().decode(Editor.self, from: Data(contentsOf: self.editorURL))
        do {
            self.clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: self.clipsURL))
        } catch CocoaError.fileReadNoSuchFile {
            // Earlier drafts have only individually timestamped WAVs.
        }
        if try !self.isCurrent() {
            // Interrupted between a deletion and the new snapshot. Keep the media
            // and interval boundaries without reviving superseded writing.
            self.editor.text = ""
        }
    }

    private func isCurrent() throws -> Bool {
        try Data(contentsOf: self.dirtyURL) == Data(self.editor.version.uuidString.utf8)
    }

    // A fixed-size fence before UIKit accepts an edit. An older queued write
    // cannot remove a newer fence or make its own text recoverable again.
    func invalidate(_ version: UUID) throws {
        // Invalidate in place before allocating the replacement. Even a full
        // volume can truncate, so ENOSPC cannot revive the previous writing.
        if FileManager.default.fileExists(atPath: self.dirtyURL.path) {
            let file = try FileHandle(forWritingTo: self.dirtyURL)
            defer { try? file.close() }
            try file.truncate(atOffset: 0)
            try file.write(contentsOf: Data(version.uuidString.utf8))
        } else {
            try Data(version.uuidString.utf8).write(to: self.dirtyURL, options: Self.options)
        }
    }

    private func saveEditor() throws {
        try GlowWire.encode(self.editor).write(to: self.editorURL, options: Self.options)
    }

    mutating func edit(text: String, typing: Bool, at ms: Int, version: UUID? = nil) throws {
        if let version {
            self.editor.version = version
        } else if text != self.editor.text {
            self.editor.version = UUID()
            try self.invalidate(self.editor.version)
        }
        if typing && self.editor.started == nil {
            try self.trimVoice(at: ms)
            self.generation = nil
            self.editor.started = ms
        }
        if !typing, let start = self.editor.started {
            self.editor.intervals.append([start, max(start, ms)])
            self.editor.started = nil
        }
        self.editor.text = text
        self.editor.through = ms
        try self.saveEditor()
    }

    mutating func frame(_ jpeg: Data, lens: GlowWire.Kind, at ms: Int) throws {
        guard lens == .front || lens == .rear, ms >= 0, self.lastBin[lens] != ms / 1000 else { return }
        guard !jpeg.isEmpty, jpeg.count <= GlowWire.maxItem else { throw URLError(.dataLengthExceedsMaximum) }
        try jpeg.write(to: self.directory.appendingPathComponent("\(ms)-\(lens.rawValue)"), options: Self.options)
        self.lastBin[lens] = ms / 1000
    }

    // The tap's sample position identifies successive buffers. Its host
    // timestamp anchors a new stream but can jitter by several samples.
    mutating func voice(_ pcm: Data, atFrame timestamp: Int, generation: Double = 0,
                        source: Range<Int64>? = nil, sampleRate: Double = 16_000) throws {
        let same = self.generation == generation
        var frame = timestamp
        var append = same && source == nil
        if same, let source, let next = self.nextSourceFrame, source.lowerBound <= next {
            guard source.upperBound > next else { return }
            // Map duplicated source frames to the converted PCM clock. A
            // delayed or early host timestamp must never change this count.
            let overlap = Int((Double(next - source.lowerBound) * 16_000 / sampleRate).rounded())
            frame = self.voiceEndFrame - overlap
            append = true
        }
        guard self.editor.started == nil, frame >= 0, !pcm.isEmpty else { return }
        let first = max(frame, self.voiceEndFrame, (self.editor.intervals.last?.last ?? 0) * 16)
        let skipped = first - frame
        guard skipped < pcm.count / 2 else { return }
        var clips = self.clips
        append = append && !clips.isEmpty && first == self.voiceEndFrame
        if !append { clips.append(Clip(start: first, samples: 0)) }
        let index = clips.count - 1
        let url = self.directory.appendingPathComponent("mic-\(index)")
        if !append { try Data().write(to: url, options: Self.options) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        guard try handle.seekToEnd() == UInt64(clips[index].samples * 2) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try handle.write(contentsOf: pcm.dropFirst(skipped * 2))
        try handle.synchronize()
        let end = frame + pcm.count / 2
        clips[index].samples = end - clips[index].start
        try GlowWire.encode(clips).write(to: self.clipsURL, options: Self.options)
        self.clips = clips
        self.generation = generation
        self.nextSourceFrame = source?.upperBound
        self.voiceEndFrame = end
    }

    private mutating func trimVoice(at ms: Int) throws {
        guard self.voiceEndFrame / 16 > ms else { return }
        let end = ms * 16
        while let last = self.clips.last, last.start >= end { self.clips.removeLast() }
        if let last = self.clips.last {
            self.voiceEndFrame = min(end, last.start + last.samples)
            self.clips[self.clips.count - 1].samples = self.voiceEndFrame - last.start
        } else {
            self.voiceEndFrame = 0
        }
        try GlowWire.encode(self.clips).write(to: self.clipsURL, options: Self.options)
    }

    mutating func close(at ms: Int) throws {
        try self.trimVoice(at: ms)
        try self.edit(text: self.editor.text, typing: false, at: ms)
    }

    typealias Send = (TransferManifest, [String: URL])

    // Finish writing first. A cut never publishes a draft of the owner's text.
    func freeze(spool: TransferSpool? = nil) throws -> [Send] {
        let manager = FileManager.default
        let packed = self.directory.appendingPathComponent("packed")
        if manager.fileExists(atPath: packed.path) { return try Self.sends(in: packed) }
        let finalText = try self.isCurrent() ? self.editor.text : ""
        let files = try manager.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil)
        var duration = self.editor.through
        var images: [(Int, GlowWire.Kind, URL)] = []
        var audio: [(Clip, URL, Int)] = []
        for (index, clip) in self.clips.enumerated() {
            guard clip.start >= 0, clip.samples > 0, clip.samples <= (Int.max - clip.start) / 2 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            audio.append((clip, self.directory.appendingPathComponent("mic-\(index)"), 0))
            duration = max(duration, (clip.start + clip.samples) / 16)
        }
        for url in files {
            let fields = url.lastPathComponent.split(separator: "-")
            guard fields.count == 2, let ms = Int(fields[0]), ms >= 0,
                  let kind = GlowWire.Kind(rawValue: String(fields[1])),
                  kind != .writing, kind != .notes else { continue }
            if kind == .voice {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size > 44, size.isMultiple(of: 2) else { throw CocoaError(.fileReadCorruptFile) }
                audio.append((Clip(start: ms * 16, samples: (size - 44) / 2), url, 44))
                duration = max(duration, ms + (size - 44) / 32)
            } else {
                images.append((ms, kind, url))
                duration = max(duration, ms)
            }
        }
        audio.sort { $0.0.start < $1.0.start }
        images.sort { ($0.0, $0.1.rawValue) < ($1.0, $1.1.rawValue) }
        guard GlowWire.allows(duration: duration, media: !audio.isEmpty || !images.isEmpty, text: finalText) else { return [] }
        var intervals = self.editor.intervals
        if let start = self.editor.started { intervals.append([start, max(start, duration)]) }
        // Earlier versions moved finish.json out of the draft. Check disk even
        // before the transfer engine has loaded its queued and attention items.
        let adopted = spool.map { spool in
            [spool.stagingDirectoryURL, spool.queuedDirectoryURL, spool.attentionDirectoryURL].contains {
                manager.fileExists(atPath: $0.appendingPathComponent(self.header.id.uuidString).path)
            } || spool.isRemovedByOwner(self.header.id)
        } ?? false
        let window = Int(MobileSegmentDuration.rotationCeiling * 1000)
        let rotate = duration > window && !adopted
        var ranges: [(Int, Int)] = []
        var start = 0
        repeat {
            // All cuts are on whole seconds so camera bins remain aligned.
            var end = rotate ? min(start + window, duration) : duration
            if end < duration && duration - end < 3000 { end -= 3000 }
            let last = end == duration
            let hasAudio = audio.contains { clip, _, _ in
                clip.start < end * 16 + (last ? 15 : 0) && clip.start + clip.samples > start * 16
            }
            let hasImage = images.contains { $0.0 >= start && ($0.0 < end || last) }
            if hasAudio || hasImage || (!finalText.isEmpty && intervals.last.map {
                $0[1] <= end && ($0[1] > start || $0[0] == start) && ($0[0] < end || last)
            } == true) { ranges.append((start, end)) }
            start = end
        } while start < duration
        let split = ranges.count > 1
        let staging = self.directory.appendingPathComponent("packing")
        if manager.fileExists(atPath: staging.path) { try manager.removeItem(at: staging) }
        for (start, end) in ranges {
            let last = end == duration
            let id = split ? UUID() : self.header.id
            let folder = rotate ? staging.appendingPathComponent(id.uuidString) : self.directory
            if rotate { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
            var builder = GlowWire.Builder(id: id, directory: folder)
            for (clip, url, header) in audio {
                let lo = max(clip.start, start * 16)
                let hi = min(clip.start + clip.samples, end * 16 + (last ? 15 : 0))
                guard hi > lo else { continue }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                try file.seek(toOffset: UInt64(header + (lo - clip.start) * 2))
                for offset in stride(from: 0, to: hi - lo, by: 960_000) {
                    let size = min(hi - lo - offset, 960_000) * 2
                    guard let bytes = try file.read(upToCount: size), bytes.count == size else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let wav = try GlowWire.wav(pcm: bytes, offset: header == 0 ? offset : nil)
                    try builder.append(GlowWire.Item(kind: .voice, at_ms: (lo + offset) / 16 - start, data: wav))
                }
            }
            for (ms, kind, url) in images where ms >= start && (ms < end || last) {
                try builder.append(GlowWire.Item(kind: kind, at_ms: ms - start, data: Data(contentsOf: url)))
            }
            var typing: [[Int]] = []
            var text = ""
            for (i, span) in intervals.enumerated() {
                let a = max(span[0], start), b = min(span[1], end)
                guard a < b || (span[0] == span[1] && a == b && (a < end || last)) else { continue }
                typing.append([a - start, b - start])
                if i == intervals.count - 1 && b == span[1] { text = finalText }
            }
            if !typing.isEmpty { try builder.append(GlowWire.Writing(typing_ms: typing, text: text)) }
            let opened = self.header.opened.addingTimeInterval(TimeInterval(start) / 1000)
            let zone = try Self.zone(of: self.header.timestamp)
            let formatter = Self.timestampFormatter(zone: zone)
            let timestamp = start == 0 ? self.header.timestamp : formatter.string(from: opened)
            var manifest = try builder.finish(opened: opened, timestamp: timestamp, duration: end - start)
            if !rotate { return [(manifest, builder.files)] }
            if split { manifest.meta = .object(["session": .string(self.header.id.uuidString.lowercased())]) }
            try GlowWire.encode(manifest).write(to: folder.appendingPathComponent("manifest"), options: Self.options)
        }
        guard rotate, !ranges.isEmpty else { return [] }
        try manager.moveItem(at: staging, to: packed)
        return try Self.sends(in: packed)
    }

    private static func sends(in packed: URL) throws -> [Send] {
        try FileManager.default.contentsOfDirectory(at: packed, includingPropertiesForKeys: nil).compactMap { folder -> Send? in
            let data: Data
            do { data = try Data(contentsOf: folder.appendingPathComponent("manifest")) }
            catch where !FileManager.default.fileExists(atPath: folder.path) { return nil }
            let manifest = try JSONDecoder().decode(TransferManifest.self, from: data)
            guard manifest.itemID.uuidString == folder.lastPathComponent else { throw CocoaError(.fileReadCorruptFile) }
            var files: [String: URL] = [:]
            for part in manifest.payloadParts { files[part.partID] = folder.appendingPathComponent(part.relativePath) }
            return (manifest, files)
        }.sorted { $0.0.createdAt < $1.0.createdAt }
    }

    func enqueue(on engine: TransferEngine) async throws {
        for (manifest, files) in try self.freeze(spool: engine.spool) {
            let root = try AppGroupContainer.rootURL().appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true)
            guard engine.spool.rootURL.standardizedFileURL == root.standardizedFileURL else {
                throw CocoaError(.fileWriteNoPermission)
            }
            do {
                _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
            } catch {
                // Dispatch can retire a previously adopted child during the disk scan.
                let child = self.directory.appendingPathComponent("packed").appendingPathComponent(manifest.itemID.uuidString)
                if manifest.glowSession != nil && !FileManager.default.fileExists(atPath: child.path) { continue }
                throw error
            }
            try Self.retire(manifest.itemID, session: manifest.glowSession)
        }
        try Self.retire(self.header.id)
    }

    // Dispatch and producer recovery meet here. No POST may start while an
    // independently recoverable producer exists, including after a crash.
    // They often meet at the same moment. Each moves to a name of its own, so
    // the later one finds only that the draft has gone, which is what it wanted.
    static func retire(_ id: UUID, session: UUID? = nil, root: URL = Self.root) throws {
        let parent = session.map { root.appendingPathComponent($0.uuidString).appendingPathComponent("packed") } ?? root
        let retired = root.appendingPathComponent("retired-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: parent.appendingPathComponent(id.uuidString), to: retired)
        } catch CocoaError.fileNoSuchFile { return }
        // Out of recovery's reach now. Recovery sweeps whatever this leaves.
        do { try FileManager.default.removeItem(at: retired) }
        catch { glowDraftLog.error("retired glow draft not deleted error=\(DiagnosticErrorCode.describe(error), privacy: .public)") }
    }
}

extension TransferManifest {
    nonisolated var glowSession: UUID? {
        guard case .object(let fields) = self.meta, case .string(let value) = fields["session"] else { return nil }
        return UUID(uuidString: value)
    }

    nonisolated var isWatchGlow: Bool {
        guard case .object(let fields) = self.meta,
              case .string(let value) = fields["device"]
        else { return false }
        return value == GlowWire.Device.watch.rawValue
    }

    /// Whether this glow has sound as a Garmin watch makes it, which not every journal takes.
    nonisolated var isOpusGlow: Bool {
        guard case .object(let fields) = self.meta else { return false }
        return fields["codec"] == .string(GlowWire.opus)
    }
}
