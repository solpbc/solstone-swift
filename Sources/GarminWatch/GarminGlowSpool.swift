// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import os
import SolstoneMobile

nonisolated private let garminGlowLog = Logger(subsystem: "app.solstone.swift", category: "garmin")

/// What the send queue says of a glow that is ready.
nonisolated enum GlowHandOver: Equatable, Sendable {
    /// The queue has the same glow loaded and on disk, or the owner removed it. The source's copy can go.
    case letGo
    /// The queue holds another glow under this id.
    case another
    /// Not yet, and why, for the log. The source keeps its copy and asks again.
    case wait(String)
}

/// Keeps a Garmin watch's glow messages until a glow is whole, and hands each glow on to the send queue.
///
/// The watch deletes its only copy once an item is called done, and this folder is then the only place that
/// has it. So a glow stays in `sealed` until the queue says it has it. Everything that touches the folder
/// runs in this actor, which keeps the app's own moves apart from the shared inbox's.
actor GarminGlowSpool {
    /// Something that is kept here and isn't on its way, for technical details.
    nonisolated struct Piece: Identifiable, Equatable, Sendable {
        let id: String
        let date: Date
        let bytes: Int
        /// False for a whole glow that the queue couldn't take yet. It isn't the owner's to delete here.
        let isDamaged: Bool
    }

    nonisolated struct Kept: Equatable, Sendable {
        var pieces: [Piece] = []
        /// The watch was told that something is safe here, and the rest of its glow hasn't come yet.
        var isUnfinished = false
        /// There is a folder, and nobody has looked into it since the app started.
        var isUnread = false
        var isEmpty: Bool { self.pieces.isEmpty && !self.isUnfinished && !self.isUnread }
    }

    private enum ReadError: Error { case damaged(finish: Data) }

    private struct Finish: Decodable {
        let id: String
        let opened_at: String
        let parts: Int
        let parts_sha256: String
    }

    private let root: URL
    private let inbox: GarminGlowInbox
    private let now: @Sendable () -> Date
    private let handOver: @Sendable (TransferManifest, [String: URL]) async -> GlowHandOver
    private var isPrepared = false
    private var isHandingOn = false
    private var askedAgain = false
    private var lastLeave: Date?

    init(
        root: URL,
        now: @escaping @Sendable () -> Date = Date.init,
        handOver: @escaping @Sendable (TransferManifest, [String: URL]) async -> GlowHandOver
    ) {
        self.root = root
        self.inbox = GarminGlowInbox(root: root)
        self.now = now
        self.handOver = handOver
    }

    nonisolated static func defaultRootURL() -> URL {
        GarminSlabSpool.defaultRootURL().deletingLastPathComponent()
            .appendingPathComponent("garmin_glow", isDirectory: true)
    }

    nonisolated var mayKeepSomething: Bool { FileManager.default.fileExists(atPath: self.root.path) }

    /// Nil when the message isn't one to answer, or the phone can't keep it now. The watch still has it.
    func receive(_ message: Data) -> GarminGlowInbox.Heard? {
        guard self.prepare() else { return nil }
        let heard = self.inbox.receive(message, now: self.now())
        self.report(heard?.problems ?? [])
        return heard
    }

    func standings(of messages: [Data]) -> [GarminGlowInbox.Standing] {
        messages.compactMap { self.inbox.standing($0) }
    }

    /// With the first message of a launch, and then once an hour. A glow whose end never came is ready a day
    /// later, also on a phone nobody opens.
    var isLeaveDue: Bool {
        self.lastLeave.map { abs(self.now().timeIntervalSince($0)) >= 3600 } ?? true
    }

    /// Makes a glow of everything that is ready, and hands on all there is.
    func leave() async {
        guard FileManager.default.fileExists(atPath: self.root.path), self.prepare() else { return }
        self.lastLeave = self.now()
        self.remove(self.folder("gone"))
        if let problems = self.inbox.leave(now: self.now()) {
            self.report(problems)
        } else {
            garminGlowLog.error("garmin glow inbox gave up")
        }
        await self.handOn()
    }

    func handOn() async {
        guard !self.isHandingOn else {
            self.askedAgain = true
            return
        }
        self.isHandingOn = true
        defer { self.isHandingOn = false }
        repeat {
            self.askedAgain = false
            for folder in Self.contents(of: self.folder("sealed")) {
                await self.handOn(folder)
            }
        } while self.askedAgain
    }

    func kept() -> Kept {
        let pieces = { (name: String, isDamaged: Bool) in
            Self.contents(of: self.folder(name)).map { folder in
                let files = Self.files(in: folder)
                return Piece(
                    id: name + "/" + folder.lastPathComponent,
                    date: files.compactMap(\.contentModificationDate).max() ?? .distantPast,
                    bytes: files.reduce(0) { $0 + ($1.fileSize ?? 0) },
                    isDamaged: isDamaged
                )
            }
        }
        let windows = Self.contents(of: self.folder("garmin/windows"))
        return Kept(
            pieces: (pieces("aside", true) + pieces("sealed", false)).sorted { ($0.date, $0.id) > ($1.date, $1.id) },
            isUnfinished: windows.contains { Self.contents(of: $0).contains { $0.pathExtension == "item" } }
        )
    }

    /// The owner removed a damaged piece.
    func delete(_ piece: Piece) {
        guard piece.isDamaged,
              let folder = Self.contents(of: self.folder("aside")).first(where: { "aside/" + $0.lastPathComponent == piece.id })
        else { return }
        self.remove(folder)
    }

    // MARK: - One glow

    private func handOn(_ folder: URL) async {
        let glow: (manifest: TransferManifest, files: [String: URL])
        do {
            glow = try Self.read(folder)
        } catch let ReadError.damaged(finish) {
            garminGlowLog.error("garmin glow set aside: its files aren't the ones it names")
            self.setAside(folder, finish: finish)
            return
        } catch {
            garminGlowLog.error("garmin glow waits: \(String(describing: error), privacy: .public)")
            return
        }
        switch await self.handOver(glow.manifest, glow.files) {
        case .letGo:
            self.letGo(folder)
        case .another:
            garminGlowLog.error("garmin glow set aside: another one with its id still waits")
            self.setAside(folder, finish: (try? Data(contentsOf: folder.appendingPathComponent("parts/finish"))) ?? Data())
        case .wait(let why):
            garminGlowLog.error("garmin glow waits: \(why, privacy: .public)")
        }
    }

    /// What the queue takes for a sealed folder. A file that can't be read says nothing about the glow. One
    /// that was read and differs, or that isn't there, makes it a damaged piece.
    private static func read(_ folder: URL) throws -> (manifest: TransferManifest, files: [String: URL]) {
        let parts = folder.appendingPathComponent("parts", isDirectory: true)
        func bytes(_ name: String, finish: Data) throws -> Data {
            do {
                return try Data(contentsOf: parts.appendingPathComponent(name))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                throw ReadError.damaged(finish: finish)
            }
        }
        let finishBytes = try bytes("finish", finish: Data())
        guard let finish = try? JSONDecoder().decode(Finish.self, from: finishBytes),
              finish.id == folder.lastPathComponent, let id = UUID(uuidString: finish.id), finish.parts > 0
        else { throw ReadError.damaged(finish: finishBytes) }

        var descriptors: [TransferPayloadPartDescriptor] = []
        var files: [String: URL] = [:]
        func add(_ name: String, from source: String, _ bytes: Data) {
            files[name] = parts.appendingPathComponent(source)
            descriptors.append(TransferPayloadPartDescriptor(
                partID: name, kind: .file, relativePath: name, filename: name, contentType: "application/json",
                byteCount: bytes.count, contentHash: GlowWire.digest(bytes)
            ))
        }
        var hash = SHA256()
        for index in 0..<finish.parts {
            try autoreleasepool {
                let part = try bytes(String(index), finish: finishBytes)
                hash.update(data: Data(SHA256.hash(data: part)))
                add("part-\(index).json", from: String(index), part)
            }
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == finish.parts_sha256 else {
            throw ReadError.damaged(finish: finishBytes)
        }
        add("finish.json", from: "finish", finishBytes)

        var meta: [String: JSONValue] = ["device": .string(GlowWire.Device.watch.rawValue)]
        if FileManager.default.fileExists(atPath: parts.appendingPathComponent("opus").path) {
            meta["codec"] = .string(GlowWire.opus)
        }
        let session = try bytes("session", finish: finishBytes)
        meta["session"] = .string(String(decoding: session, as: UTF8.self))
        let opened = try? Date(finish.opened_at, strategy: .iso8601.year().month().day()
            .timeZone(separator: .colon).time(includingFractionalSeconds: true).timeSeparator(.colon))
        return (
            TransferManifest(
                itemID: id,
                source: "glow",
                createdAt: opened ?? Date(),
                priority: TransferPriorityInputs(sourceKey: "glow"),
                payloadParts: descriptors,
                endpoint: TransferEndpointDescriptor(destinationKind: .glow, path: GlowWire.root),
                meta: .object(meta)
            ),
            files
        )
    }

    // MARK: - The app's own moves

    private func letGo(_ folder: URL) {
        let gone = self.folder("gone").appendingPathComponent(folder.lastPathComponent, isDirectory: true)
        self.remove(gone)
        self.move(folder, to: gone)
        self.remove(gone)
    }

    /// Where the shared inbox puts such a glow too. What is there already is the same one.
    private func setAside(_ folder: URL, finish: Data) {
        let aside = self.folder("aside").appendingPathComponent(folder.lastPathComponent, isDirectory: true)
        let place = aside.appendingPathComponent(String(GlowWire.digest(finish).prefix(8)), isDirectory: true)
        guard !FileManager.default.fileExists(atPath: place.path) else {
            self.letGo(folder)
            return
        }
        self.move(folder, to: place)
        // The inbox may soon make it final that the glow is gone from where it was.
        for folder in [aside, self.folder("aside"), self.root] {
            try? FileFlush.flush(folder)
        }
    }

    private func move(_ folder: URL, to place: URL) {
        do {
            try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: folder, to: place)
        } catch {
            garminGlowLog.error("garmin glow not moved: \(String(describing: error), privacy: .public)")
        }
    }

    private func remove(_ folder: URL) {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            garminGlowLog.error("garmin glow not removed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - The folder

    /// Out of backups, and readable from the first unlock after a restart on. What is made in it takes that over.
    private func prepare() -> Bool {
        guard !self.isPrepared else { return true }
        do {
            var root = self.root
            let protection = [FileAttributeKey.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: protection)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
            self.isPrepared = true
        } catch {
            garminGlowLog.error("garmin glow folder not ready: \(String(describing: error), privacy: .public)")
        }
        return self.isPrepared
    }

    private func report(_ problems: [GarminGlowInbox.Problem]) {
        for problem in problems {
            garminGlowLog.error("garmin glow \(problem.at, privacy: .public): \(problem.error, privacy: .public)")
        }
    }

    private func folder(_ name: String) -> URL {
        self.root.appendingPathComponent(name, isDirectory: true)
    }

    private static func contents(of folder: URL) -> [URL] {
        let found = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return (found ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func files(in folder: URL) -> [URLResourceValues] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let found = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys))
        return (found?.allObjects ?? []).compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: keys) } }
            .filter { $0.isRegularFile == true }
    }
}
