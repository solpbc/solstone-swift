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
        var text = ""
        var intervals: [[Int]] = []
        var started: Int?
        var through = 0
    }

    private let header: Header
    private let directory: URL
    private var editor = Editor()
    private var lastBin: [GlowWire.Kind: Int] = [:]
    private var voiceEnd = 0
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
        try self.saveEditor()
        try GlowWire.encode(self.header).write(to: self.directory.appendingPathComponent("header"), options: Self.options)
    }

    init(recovering directory: URL) throws {
        self.directory = directory
        self.header = try JSONDecoder().decode(Header.self, from: Data(contentsOf: directory.appendingPathComponent("header")))
        guard directory.lastPathComponent == self.header.id.uuidString,
              !FileManager.default.fileExists(atPath: self.dirtyURL.path) else { throw CocoaError(.fileReadCorruptFile) }
        self.editor = try JSONDecoder().decode(Editor.self, from: Data(contentsOf: self.editorURL))
    }

    private func saveEditor() throws {
        try Data().write(to: self.dirtyURL, options: Self.options)
        try GlowWire.encode(self.editor).write(to: self.editorURL, options: Self.options)
        try FileManager.default.removeItem(at: self.dirtyURL)
    }

    mutating func edit(text: String, typing: Bool, at ms: Int) throws {
        if typing && self.editor.started == nil { self.editor.started = ms }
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

    mutating func voice(_ pcm: Data, at ms: Int) throws {
        guard self.editor.started == nil, ms >= self.voiceEnd, !pcm.isEmpty else { return }
        let wave = try GlowWire.wav(pcm: pcm)
        try wave.write(to: self.directory.appendingPathComponent("\(ms)-voice"), options: Self.options)
        self.voiceEnd = ms + pcm.count / 32
    }

    mutating func close(at ms: Int) throws {
        try self.edit(text: self.editor.text, typing: false, at: ms)
    }

    func freeze() throws -> (TransferManifest, [String: URL])? {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: self.dirtyURL.path) else { throw CocoaError(.fileReadCorruptFile) }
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
        for (ms, kind, url) in entries.sorted(by: {
            ($0.0, $0.1.rawValue) < ($1.0, $1.1.rawValue)
        }) {
            let data = try Data(contentsOf: url)
            try builder.append(GlowWire.Item(kind: kind, at_ms: ms, data: data))
            media = true
            duration = max(duration, ms + (kind == .voice ? (data.count - 44) / 32 : 0))
        }
        guard GlowWire.allows(duration: duration, media: media, text: self.editor.text) else { return nil }
        var intervals = self.editor.intervals
        if let start = self.editor.started { intervals.append([start, max(start, duration)]) }
        if !intervals.isEmpty {
            try builder.append(GlowWire.Writing(typing_ms: intervals, text: self.editor.text))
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
        try FileManager.default.removeItem(at: self.directory)
    }
}
