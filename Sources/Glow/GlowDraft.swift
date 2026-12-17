// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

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

    init(id: UUID, opened: Date, root: URL = Self.root, zone: TimeZone = .current) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSxxx"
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

    func freeze() throws -> (TransferManifest, [String: URL])? {
        let manager = FileManager.default
        let finalText = try self.isCurrent() ? self.editor.text : ""
        let files = try manager.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil)
        var builder = GlowWire.Builder(id: self.header.id, directory: self.directory)
        var duration = self.editor.through
        var media = false
        let entries: [(Int, GlowWire.Kind, URL)] = files.compactMap { url in
            let fields = url.lastPathComponent.split(separator: "-")
            guard fields.count == 2, let ms = Int(fields[0]), let kind = GlowWire.Kind(rawValue: String(fields[1])),
                  kind != .writing else { return nil }
            return (ms, kind, url)
        }
        for (index, clip) in self.clips.enumerated() {
            let url = self.directory.appendingPathComponent("mic-\(index)")
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard clip.start >= 0, clip.samples > 0, clip.samples <= (Int.max - clip.start) / 2 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for offset in stride(from: 0, to: clip.samples, by: 960_000) {
                let size = min(clip.samples - offset, 960_000) * 2
                guard let data = try file.read(upToCount: size), data.count == size else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try builder.append(GlowWire.Item(kind: .voice, at_ms: (clip.start + offset) / 16,
                                                 data: GlowWire.wav(pcm: data, offset: offset)))
            }
            duration = max(duration, (clip.start + clip.samples) / 16)
            media = true
        }
        for (ms, kind, url) in entries.sorted(by: {
            ($0.0, $0.1.rawValue) < ($1.0, $1.1.rawValue)
        }) {
            let data = try Data(contentsOf: url)
            try builder.append(GlowWire.Item(kind: kind, at_ms: ms, data: data))
            media = true
            duration = max(duration, ms + (kind == .voice ? (data.count - 44) / 32 : 0))
        }
        guard GlowWire.allows(duration: duration, media: media, text: finalText) else { return nil }
        var intervals = self.editor.intervals
        if let start = self.editor.started { intervals.append([start, max(start, duration)]) }
        if !intervals.isEmpty {
            try builder.append(GlowWire.Writing(typing_ms: intervals, text: finalText))
        }
        let manifest = try builder.finish(opened: self.header.opened, timestamp: self.header.timestamp, duration: duration)
        return (manifest, builder.files)
    }

    func enqueue(on engine: TransferEngine) async throws {
        if let (manifest, files) = try self.freeze() {
            let root = try AppGroupContainer.rootURL().appendingPathComponent(TransferSpool.rootDirectoryName, isDirectory: true)
            guard engine.spool.rootURL.standardizedFileURL == root.standardizedFileURL else {
                throw CocoaError(.fileWriteNoPermission)
            }
            _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
        }
        try Self.retire(self.header.id)
    }

    // Dispatch and producer recovery meet here. No POST may start while an
    // independently recoverable producer exists, including after a crash.
    static func retire(_ id: UUID, root: URL = Self.root) throws {
        do {
            try FileManager.default.removeItem(at: root.appendingPathComponent(id.uuidString))
        } catch CocoaError.fileNoSuchFile { return }
    }
}
