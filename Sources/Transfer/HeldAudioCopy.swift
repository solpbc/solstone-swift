// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

/// Only this session directory crosses the lifetime of the share sheet.
nonisolated final class HeldAudioCopy: Sendable {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("HeldAudioCopies", isDirectory: true)

    let directory: URL
    var archive: URL { directory.appendingPathComponent("audio.zip") }
    let total: Int
    let ready: Int

    static func sweep(root: URL = root) {
        removeTemporaryItem(root)
    }

    private static func removeTemporaryItem(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            Logger(subsystem: "app.solstone.swift", category: "transfer")
                .error("temporary audio copy cleanup failed, code \((error as NSError).code, privacy: .public)")
        }
    }

    private init(directory: URL, total: Int, ready: Int) {
        self.directory = directory
        self.total = total
        self.ready = ready
    }

    func remove() { Self.removeTemporaryItem(directory) }
    deinit { remove() }

    static func outOfSpace(_ error: any Error) -> Bool {
        let ns = error as NSError
        return (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError)
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC))
    }

    /// Bound memory to a writer chunk. A failed ZIP write invalidates the entire
    /// output, so never present a file whose central directory wasn't synced.
    @concurrent
    static func prepare(
        engine: TransferEngine, items: [TransferStoredItem], root: URL = root,
        availableBytes: @Sendable (URL) throws -> Int? = {
            try $0.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        }
    ) async throws -> HeldAudioCopy {
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let writer = try AppleJournalZipWriter(url: directory.appendingPathComponent("audio.zip"))
            var ready = 0
            for (index, item) in items.enumerated() {
                try Task.checkCancellation()
                let clone: URL
                do {
                    clone = try await engine.stageHeldAudio(item, order: index + 1, in: directory)
                } catch {
                    if outOfSpace(error) && ready == 0 { throw error }
                    continue
                }
                defer { removeTemporaryItem(clone) }
                // Leave space for ZIP headers and the central directory. If an item
                // won't fit, offer the complete members already written, with a count.
                let bytes = try clone.resourceValues(forKeys: [.fileSizeKey]).fileSize
                if let bytes, let free = try? availableBytes(directory), free - (ready + 1) * 256 < bytes {
                    if ready == 0 { throw CocoaError(.fileWriteOutOfSpace) }
                    break
                }
                _ = try writer.addFile(path: clone.lastPathComponent, from: clone, maxBytes: Int.max)
                ready += 1
            }
            guard ready > 0 else { throw CocoaError(.fileReadNoSuchFile) }
            try writer.finish()
            return HeldAudioCopy(directory: directory, total: items.count, ready: ready)
        } catch {
            removeTemporaryItem(directory)
            throw error
        }
    }
}
