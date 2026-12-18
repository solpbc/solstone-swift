// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated struct ObsidianPackedWindows: Sendable {
    var vault: ObsidianVaultState
    var changed: Bool
}

nonisolated enum ObsidianWindowPacker {
    private struct GroupKey: Hashable, Comparable, Sendable {
        let startEpochSeconds: Int64
        let timeZoneIdentifier: String

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.startEpochSeconds != rhs.startEpochSeconds {
                return lhs.startEpochSeconds < rhs.startEpochSeconds
            }
            return lhs.timeZoneIdentifier < rhs.timeZoneIdentifier
        }
    }

    static func pack(_ original: ObsidianVaultState, now: Date, directory: URL) throws -> ObsidianPackedWindows {
        var vault = original
        let grouped = Dictionary(grouping: vault.pendingChanges, by: groupKey)
        let pathsByID = Dictionary(uniqueKeysWithValues: vault.table.map { ($0.value.logicalID, $0.key) })
        var closed = Set<GroupKey>()
        for key in grouped.keys.sorted() {
            try Task.checkCancellation()
            guard let changes = grouped[key], let first = changes.first,
                  now >= first.changedAt.date.addingTimeInterval(TimeInterval(first.changedAt.closeEpochSeconds - first.changedAt.epochSeconds)) else { continue }
            let sorted = changes.sorted { ObsidianComparison.wireLine($0).sortKey < ObsidianComparison.wireLine($1).sortKey }
            var chunks: [[ObsidianPendingChange]] = []
            var chunk: [ObsidianPendingChange] = []
            var size = 0
            for change in sorted {
                try Task.checkCancellation()
                let bytes = ObsidianComparison.wireLine(change).serialized().utf8.count
                guard bytes <= ObsidianWire.maxLineBytes else { throw CocoaError(.fileWriteOutOfSpace) }
                if !chunk.isEmpty && (chunk.count >= ObsidianWire.maxFileLines || size + bytes > ObsidianWire.maxFileBytes) {
                    chunks.append(chunk); chunk = []; size = 0
                }
                chunk.append(change); size += bytes
            }
            if !chunk.isEmpty { chunks.append(chunk) }
            for chunk in chunks {
                try Task.checkCancellation()
                let data = ObsidianWire.buildJSONL(lines: chunk.map(ObsidianComparison.wireLine))
                let itemID = ObsidianWire.itemID(vaultID: vault.id, jsonlBytes: data)
                let sha = ObsidianWire.sha256Hex(data)
                let url = directory.appendingPathComponent("\(itemID.uuidString).jsonl")
                if FileManager.default.fileExists(atPath: url.path) {
                    guard ObsidianWire.sha256Hex(try Data(contentsOf: url)) == sha else { throw CocoaError(.fileReadCorruptFile) }
                } else {
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }
                vault.outboxItems.append(ObsidianOutboxItem(itemID: itemID,
                    filename: ObsidianWire.fileName(for: data), window: first.changedAt.window,
                    createdAt: Date(timeIntervalSince1970: TimeInterval(first.changedAt.window.startEpochSeconds)),
                    lineCount: chunk.count, byteCount: data.count, sha256Hex: sha,
                    timeZoneIdentifier: first.changedAt.timeZoneIdentifier, offsetSeconds: first.changedAt.offsetSeconds,
                    vaultID: vault.id, folderName: vault.folderName,
                    noteIdentityHashes: Array(Set(chunk.filter { $0.change != .removed }.map(\.logicalKey))).sorted()))
            }
            for change in changes {
                guard change.change != .removed,
                      let path = pathsByID[change.logicalKey],
                      var record = vault.table[path]
                else { continue }
                self.recordPackedNonRemoved(change: change, onto: &record)
                vault.table[path] = record
            }
            closed.insert(key)
        }
        vault.pendingChanges.removeAll { closed.contains(groupKey($0)) }
        return ObsidianPackedWindows(vault: vault, changed: !closed.isEmpty)
    }

    private static func recordPackedNonRemoved(change: ObsidianPendingChange, onto record: inout ObsidianNoteRecord) {
        var displaced = record.displacedImmutablePaths ?? []
        let consumedDisplaced = displaced.contains { $0 == change.path || $0 == change.previousPath }
        let previousDisplacedStart = record.displacedImmutableWindowStart
        displaced.removeAll { $0 == change.path || $0 == change.previousPath }
        let start = change.changedAt.window.startEpochSeconds
        if let previousStart = record.lastImmutableWindowStart, start < previousStart {
            if record.lastImmutablePath == nil || record.lastImmutablePath == change.previousPath {
                record.lastImmutablePath = change.path
            } else if record.lastImmutablePath != change.path, !displaced.contains(change.path) {
                displaced.append(change.path)
                record.displacedImmutableWindowStart = max(record.displacedImmutableWindowStart ?? start, start)
            }
        } else {
            let previousStart = record.lastImmutableWindowStart
            record.lastImmutableWindowStart = start
            if let oldPath = record.lastImmutablePath,
               oldPath != change.path,
               oldPath != change.previousPath,
               !displaced.contains(oldPath)
            {
                displaced.append(oldPath)
                if let previousStart {
                    record.displacedImmutableWindowStart = max(
                        record.displacedImmutableWindowStart ?? previousStart,
                        previousStart
                    )
                }
            }
            record.lastImmutablePath = change.path
        }
        if consumedDisplaced, let previousDisplacedStart {
            record.lastImmutableWindowStart = max(
                record.lastImmutableWindowStart ?? previousDisplacedStart,
                previousDisplacedStart
            )
        }
        if displaced.isEmpty {
            record.displacedImmutablePaths = nil
            record.displacedImmutableWindowStart = nil
        } else {
            record.displacedImmutablePaths = displaced
        }
    }

    private static func groupKey(_ change: ObsidianPendingChange) -> GroupKey {
        GroupKey(
            startEpochSeconds: change.changedAt.window.startEpochSeconds,
            timeZoneIdentifier: change.changedAt.timeZoneIdentifier
        )
    }
}
