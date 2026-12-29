// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// Pure planning. The caller commits this value before replaying any external
/// intake operation. Disk aliases and represented paths deliberately differ
/// while a moved note is unavailable or too large to keep.
nonisolated enum ObsidianComparison {
    static func reduce(_ original: ObsidianVaultState, snapshot: ObsidianWalkSnapshot,
                       observed: ObsidianStamp) throws -> ObsidianVaultState {
        var vault = original
        let baseline = !vault.baselineCompleted
        var current: [String: ObsidianWalkedNote] = [:]
        for note in snapshot.notes {
            guard current.updateValue(note, forKey: note.relativePath) == nil else { throw ObsidianWalkError.enumerationFailed }
        }
        var missing = Set(vault.table.keys.filter { current[$0] == nil })
        var appeared = Set(current.keys.filter {
            vault.table[$0] == nil || (vault.table[$0]?.representedPath == nil && vault.table[$0]?.contentIsCurrent == false)
        })
        var pairs: [String: String] = [:]
        // Stable identity first, then equal normalized content, in byte order.
        let appearedSorted = appeared.sorted(by: byteOrder)
        var appearedByID: [Int: [String]] = [:]
        var appearedByHash: [String: [String]] = [:]
        for path in appearedSorted {
            guard let note = current[path] else { continue }
            if let id = note.documentIdentifier {
                appearedByID[id, default: []].append(path)
            }
            if case .sendable(_, let candidateHash) = note.content, !candidateHash.isEmpty {
                appearedByHash[candidateHash, default: []].append(path)
            }
        }
        var idCursor: [Int: Int] = [:]
        for old in missing.sorted(by: byteOrder) {
            try Task.checkCancellation()
            guard let id = vault.table[old]?.documentIdentifier,
                  let candidates = appearedByID[id] else { continue }
            var idx = idCursor[id, default: 0]
            while idx < candidates.count, !appeared.contains(candidates[idx]) { idx += 1 }
            guard idx < candidates.count else {
                idCursor[id] = idx
                continue
            }
            let new = candidates[idx]
            idCursor[id] = idx + 1
            pairs[new] = old; missing.remove(old); appeared.remove(new)
        }
        var hashCursor: [String: Int] = [:]
        for old in missing.sorted(by: byteOrder) {
            try Task.checkCancellation()
            guard let hash = vault.table[old]?.contentHash, !hash.isEmpty,
                  let candidates = appearedByHash[hash] else { continue }
            var idx = hashCursor[hash, default: 0]
            while idx < candidates.count, !appeared.contains(candidates[idx]) { idx += 1 }
            guard idx < candidates.count else {
                hashCursor[hash] = idx
                continue
            }
            let new = candidates[idx]
            hashCursor[hash] = idx + 1
            pairs[new] = old; missing.remove(old); appeared.remove(new)
        }
        var pending = PendingTable(vault.pendingChanges)
        var anchor: Int64?
        for note in snapshot.notes {
            guard let old = original.table[note.relativePath],
                  case .sendable(_, let hash) = note.content, hash != old.contentHash else { continue }
            let sec = seconds(note.mtimeMs)
            if sec > (original.lastChecked.map { Int64($0.timeIntervalSince1970) } ?? Int64.min), sec <= observed.epochSeconds {
                anchor = min(anchor ?? sec, sec)
            }
        }
        vault.unavailableCount = snapshot.unavailableCount
        vault.tooLargeCount = snapshot.tooLargeCount
        if baseline {
            let hashes = current.keys.sorted(by: byteOrder).map { ObsidianWire.noteIdentity(vaultID: vault.id, path: $0) }
            vault.frozenBaselineHashes = hashes
            appendOp(&vault, kind: .seed, hash: "", time: observed.date, baseline: hashes)
            vault.baselineCompleted = true // includes an empty first listing
        }

        for path in current.keys.sorted(by: byteOrder) {
            try Task.checkCancellation()
            guard let note = current[path] else { continue }
            let oldPath = pairs[path] ?? path
            let old = vault.table[oldPath]
            var record = old ?? ObsidianNoteRecord(path: path, documentIdentifier: note.documentIdentifier,
                mtimeMs: note.mtimeMs, sizeBytes: note.size, contentHash: "", text: "",
                lastReportedTime: nil, lastReportedWindowKey: nil, firstObservedMissingAt: nil,
                intakeKept: baseline, contentIsCurrent: false)
            record.path = path
            record.documentIdentifier = note.documentIdentifier ?? record.documentIdentifier
            record.firstMissingStamp = nil
            record.firstObservedMissingAt = nil
            guard case .sendable(let text, let hash) = note.content else {
                if oldPath != path {
                    vault.table.removeValue(forKey: oldPath)
                    if record.intakeKept {
                        appendOp(&vault, kind: .move, hash: identity(vault, path), time: observed.date,
                                 previous: identity(vault, oldPath))
                    }
                }
                record.contentIsCurrent = false
                vault.table[path] = record
                continue
            }
            let moved = record.representedPath != nil && record.representedPath != path
            let changed = record.representedPath == nil || hash != record.contentHash
            if changed || moved {
                let candidate: ObsidianStamp
                if moved && !changed {
                    candidate = anchor.map { ObsidianStamp(epochSeconds: $0, timeZone: zone(observed)) } ?? observed
                } else {
                    let sec = seconds(note.mtimeMs)
                    candidate = sec > observed.epochSeconds || sec <= (record.lastReportedTime ?? Int64.min)
                        ? observed : ObsidianStamp(epochSeconds: sec, timeZone: zone(observed))
                }
                let initialStamp = mutableStamp(candidate, immutableWindowStart: record.lastImmutableWindowStart, observed: observed)
                guard let plan = self.resolveChange(
                    initialStamp: initialStamp,
                    oldPath: oldPath,
                    path: path,
                    note: note,
                    text: text,
                    hash: hash,
                    moved: moved,
                    record: record,
                    observed: observed,
                    vault: &vault,
                    pending: pending
                ) else {
                    continue
                }
                record = plan.record
                if oldPath != path {
                    vault.table.removeValue(forKey: oldPath)
                    if record.intakeKept {
                        appendOp(&vault, kind: .move, hash: identity(vault, path), time: observed.date,
                                 previous: identity(vault, oldPath))
                    }
                }
                self.applyTargetPlan(
                    plan.targetPlan,
                    droppedIndices: [],
                    replaceIndex: plan.replaceIndex,
                    primaryChange: plan.primaryChange,
                    to: &vault,
                    pending: &pending
                )
                record.representedPath = path
                record.lastReportedTime = plan.stamp.epochSeconds
                record.lastReportedWindowKey = plan.stamp.window.key
                if !record.intakeKept {
                    appendOp(&vault, kind: .keep, hash: identity(vault, path), time: observed.date)
                    record.intakeKept = true
                }
            } else if oldPath != path {
                vault.table.removeValue(forKey: oldPath)
                if record.intakeKept {
                    appendOp(&vault, kind: .move, hash: identity(vault, path), time: observed.date,
                             previous: identity(vault, oldPath))
                }
            }
            record.contentHash = hash; record.text = text
            record.mtimeMs = note.mtimeMs; record.sizeBytes = note.size
            record.contentIsCurrent = true
            vault.table[path] = record
        }
        // An unidentified unreadable candidate may be a moved missing note.
        // Hold disappearance confirmation until a complete interpretable listing.
        let missingWithoutIdentity = missing.contains { vault.table[$0]?.documentIdentifier == nil }
        let unknownCandidate = current.keys.contains { path in
            guard let note = current[path], note.documentIdentifier == nil || missingWithoutIdentity else { return false }
            switch note.content { case .unavailable, .readFailed, .tooLarge: return true; default: return false }
        }
        if !unknownCandidate {
            for path in missing.sorted(by: byteOrder) {
                try Task.checkCancellation()
                guard var record = vault.table[path] else { continue }
                guard let first = record.firstMissingStamp else {
                    record.firstMissingStamp = observed
                    record.firstObservedMissingAt = observed.epochSeconds
                    vault.table[path] = record
                    continue
                }
                let wasSealed = self.isSealed(record)
                let hasDisplaced = !(record.displacedImmutablePaths ?? []).isEmpty
                if record.representedPath != nil || wasSealed || hasDisplaced {
                    let droppedIndices = Set(pending.indices(forLogicalKey: record.logicalID))
                    let earliestPrevious = self.earliestPreviousPath(for: record.logicalID, in: pending)
                    var targets: [(origin: String, immutableWindowStart: Int64?)] = []
                    if wasSealed {
                        let origin = record.lastImmutablePath ?? earliestPrevious ?? record.representedPath ?? path
                        targets.append((origin, record.lastImmutableWindowStart))
                    }
                    let displacedImmutable = self.maxOptional(
                        record.lastImmutableWindowStart,
                        record.displacedImmutableWindowStart
                    )
                    for displaced in record.displacedImmutablePaths ?? []
                    where !targets.contains(where: { $0.origin == displaced }) {
                        targets.append((displaced, displacedImmutable))
                    }
                    var targetPlan = TargetPlan()
                    var deferred = false
                    for target in targets {
                        if !self.planTarget(
                            origin: target.origin,
                            sourcePath: path,
                            sourceLogicalID: record.logicalID,
                            sourceDocumentIdentifier: record.documentIdentifier,
                            sourceImmutableWindowStart: target.immutableWindowStart,
                            candidateStamp: first,
                            observedAt: first,
                            observed: observed,
                            vault: vault,
                            pending: pending,
                            droppedIndices: droppedIndices,
                            into: &targetPlan
                        ) {
                            deferred = true
                            break
                        }
                    }
                    if deferred { continue }
                    self.applyTargetPlan(
                        targetPlan,
                        droppedIndices: droppedIndices,
                        replaceIndex: nil,
                        primaryChange: nil,
                        to: &vault,
                        pending: &pending
                    )
                }
                if record.intakeKept { appendOp(&vault, kind: .remove, hash: identity(vault, path), time: observed.date) }
                vault.table.removeValue(forKey: path)
            }
        }
        vault.pendingChanges = pending.compactValues()
        vault.foundNoteIdentities = Set(vault.table.values.filter { $0.representedPath != nil }.map(\.logicalID))
        vault.foundNotesCount = vault.foundNoteIdentities.count
        vault.lastChecked = observed.date
        return vault
    }

    static func wireLine(_ c: ObsidianPendingChange) -> ObsidianNoteLine {
        ObsidianNoteLine(change: c.change, vault: c.vault, path: c.path, previousPath: c.previousPath,
            changedAt: c.changedAt, observedAt: c.observedAt, text: c.text, contentHash: c.contentHash)
    }
    private static func identity(_ v: ObsidianVaultState, _ path: String) -> String { ObsidianWire.noteIdentity(vaultID: v.id, path: path) }
    private static func byteOrder(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }
    private static func seconds(_ ms: Int64) -> Int64 { ms >= 0 ? ms / 1000 : (ms - 999) / 1000 }
    private static func zone(_ stamp: ObsidianStamp) -> TimeZone { TimeZone(identifier: stamp.timeZoneIdentifier) ?? TimeZone(secondsFromGMT: Int(stamp.offsetSeconds))! }
    private struct CollisionSlot: Hashable, Sendable {
        let windowStart: Int64
        let timeZoneIdentifier: String
        let vault: String
        let path: String
    }

    private struct LogicalWindow: Hashable, Sendable {
        let logicalKey: String
        let windowStart: Int64
    }

    /// Indexed in-scan view of `vault.pendingChanges` backed by tombstones so indices stay stable
    /// across replacements and deletions and lookups run in O(1) amortized time.
    private struct PendingTable: Sendable {
        private(set) var entries: [ObsidianPendingChange?]
        private var bySlot: [CollisionSlot: [Int]] = [:]
        private var byLogicalWindow: [LogicalWindow: [Int]] = [:]
        private var byLogicalKey: [String: [Int]] = [:]

        init(_ initial: [ObsidianPendingChange]) {
            self.entries = initial.map(Optional.some)
            self.bySlot.reserveCapacity(initial.count)
            self.byLogicalWindow.reserveCapacity(initial.count)
            self.byLogicalKey.reserveCapacity(initial.count)
            for (idx, entry) in initial.enumerated() {
                self.insertIndices(idx, entry)
            }
        }

        subscript(idx: Int) -> ObsidianPendingChange? { self.entries[idx] }

        func indices(forSlot slot: CollisionSlot) -> [Int] { self.bySlot[slot] ?? [] }
        func indices(forLogicalWindow lw: LogicalWindow) -> [Int] { self.byLogicalWindow[lw] ?? [] }
        func indices(forLogicalKey key: String) -> [Int] { self.byLogicalKey[key] ?? [] }
        func firstIndex(forLogicalWindow lw: LogicalWindow) -> Int? { self.byLogicalWindow[lw]?.first }

        mutating func replace(_ idx: Int, with newEntry: ObsidianPendingChange) {
            guard let oldEntry = self.entries[idx] else {
                preconditionFailure("PendingTable.replace called on tombstoned index \(idx)")
            }
            let oldSlot = ObsidianComparison.slot(of: oldEntry)
            let newSlot = ObsidianComparison.slot(of: newEntry)
            let oldLW = LogicalWindow(logicalKey: oldEntry.logicalKey, windowStart: oldEntry.changedAt.window.startEpochSeconds)
            let newLW = LogicalWindow(logicalKey: newEntry.logicalKey, windowStart: newEntry.changedAt.window.startEpochSeconds)
            let oldKey = oldEntry.logicalKey
            let newKey = newEntry.logicalKey
            self.entries[idx] = newEntry
            if oldSlot != newSlot {
                Self.remove(idx, from: &self.bySlot, key: oldSlot)
                Self.insertSorted(idx, into: &self.bySlot, key: newSlot)
            }
            if oldLW != newLW {
                Self.remove(idx, from: &self.byLogicalWindow, key: oldLW)
                Self.insertSorted(idx, into: &self.byLogicalWindow, key: newLW)
            }
            if oldKey != newKey {
                Self.remove(idx, from: &self.byLogicalKey, key: oldKey)
                Self.insertSorted(idx, into: &self.byLogicalKey, key: newKey)
            }
        }

        mutating func remove(_ idx: Int) {
            guard let oldEntry = self.entries[idx] else { return }
            self.entries[idx] = nil
            Self.remove(idx, from: &self.bySlot, key: ObsidianComparison.slot(of: oldEntry))
            Self.remove(
                idx,
                from: &self.byLogicalWindow,
                key: LogicalWindow(logicalKey: oldEntry.logicalKey, windowStart: oldEntry.changedAt.window.startEpochSeconds)
            )
            Self.remove(idx, from: &self.byLogicalKey, key: oldEntry.logicalKey)
        }

        mutating func append(_ entry: ObsidianPendingChange) {
            let idx = self.entries.count
            self.entries.append(entry)
            self.insertIndices(idx, entry)
        }

        func compactValues() -> [ObsidianPendingChange] {
            self.entries.compactMap { $0 }
        }

        private mutating func insertIndices(_ idx: Int, _ entry: ObsidianPendingChange) {
            self.bySlot[ObsidianComparison.slot(of: entry), default: []].append(idx)
            self.byLogicalWindow[
                LogicalWindow(logicalKey: entry.logicalKey, windowStart: entry.changedAt.window.startEpochSeconds),
                default: []
            ].append(idx)
            self.byLogicalKey[entry.logicalKey, default: []].append(idx)
        }

        private static func remove<K: Hashable>(_ idx: Int, from map: inout [K: [Int]], key: K) {
            guard var bucket = map[key] else { return }
            bucket.removeAll { $0 == idx }
            if bucket.isEmpty { map.removeValue(forKey: key) } else { map[key] = bucket }
        }

        private static func insertSorted<K: Hashable>(_ idx: Int, into map: inout [K: [Int]], key: K) {
            var bucket = map[key] ?? []
            if let pos = bucket.firstIndex(where: { $0 > idx }) {
                bucket.insert(idx, at: pos)
            } else {
                bucket.append(idx)
            }
            map[key] = bucket
        }
    }

    private struct TargetPlan: Sendable {
        var coalescedRemovedIndices: Set<Int> = []
        var removals: [ObsidianPendingChange] = []
        var occupantUpdates: [String: ObsidianNoteRecord] = [:]
        var occupantRestamps: [Int: ObsidianPendingChange] = [:]
        var occupantExtraChanges: [ObsidianPendingChange] = []
        var reservedNonRemovedSlots: Set<CollisionSlot> = []
        var reservedRemovalSlots: Set<CollisionSlot> = []
        var reservedLogicalWindows: Set<LogicalWindow> = []
    }

    private struct ChangePlan: Sendable {
        var stamp: ObsidianStamp
        var replaceIndex: Int?
        var primaryChange: ObsidianPendingChange
        var record: ObsidianNoteRecord
        var targetPlan: TargetPlan
    }

    private enum AttemptOutcome: Sendable {
        case ready(ChangePlan)
        case tooLarge
        case retryAtObserved(requireDifferentWindow: Bool)
        case deferChange
    }

    private static func slot(stamp: ObsidianStamp, vault: String, path: String) -> CollisionSlot {
        CollisionSlot(
            windowStart: stamp.window.startEpochSeconds,
            timeZoneIdentifier: stamp.timeZoneIdentifier,
            vault: vault,
            path: path
        )
    }

    private static func slot(of change: ObsidianPendingChange) -> CollisionSlot {
        slot(stamp: change.changedAt, vault: change.vault, path: change.path)
    }

    private static func isSealed(_ record: ObsidianNoteRecord) -> Bool {
        record.lastImmutableWindowStart != nil || record.lastImmutablePath != nil
    }

    private static func maxOptional(_ a: Int64?, _ b: Int64?) -> Int64? {
        switch (a, b) {
        case let (x?, y?): return max(x, y)
        case let (x?, nil): return x
        case let (nil, y?): return y
        case (nil, nil): return nil
        }
    }

    private static func earliestPreviousPath(
        for logicalID: String,
        in pending: PendingTable,
        excluding excludedIndices: Set<Int> = [],
        restamps: [Int: ObsidianPendingChange] = [:]
    ) -> String? {
        pending.indices(forLogicalKey: logicalID)
            .compactMap { idx -> ObsidianPendingChange? in
                guard !excludedIndices.contains(idx), let base = pending[idx] else { return nil }
                let entry = restamps[idx] ?? base
                return entry.logicalKey == logicalID ? entry : nil
            }
            .sorted { $0.changedAt.epochSeconds < $1.changedAt.epochSeconds }
            .compactMap(\.previousPath)
            .first
    }

    private static func seedLegacyImmutablePath(
        for record: inout ObsidianNoteRecord,
        origin: String,
        in pending: PendingTable,
        excluding: Set<Int>,
        restamps: [Int: ObsidianPendingChange]
    ) {
        guard isSealed(record), record.lastImmutablePath == nil else { return }
        let legacyPath = earliestPreviousPath(
            for: record.logicalID,
            in: pending,
            excluding: excluding,
            restamps: restamps
        ) ?? record.representedPath
        if let legacyPath, legacyPath != origin {
            record.lastImmutablePath = legacyPath
        }
    }

    private static func applySlotTransfer(
        to record: inout ObsidianNoteRecord,
        origin: String,
        immutableWindowStart: Int64?,
        asDisplaced: Bool = false
    ) {
        if asDisplaced {
            if record.lastImmutablePath != origin {
                var displaced = record.displacedImmutablePaths ?? []
                if !displaced.contains(origin) {
                    displaced.append(origin)
                }
                record.displacedImmutablePaths = displaced.isEmpty ? nil : displaced
                record.displacedImmutableWindowStart = maxOptional(
                    record.displacedImmutableWindowStart,
                    immutableWindowStart
                )
            }
            return
        }
        record.lastImmutableWindowStart = maxOptional(record.lastImmutableWindowStart, immutableWindowStart)
        if record.lastImmutablePath == nil || record.lastImmutablePath == origin {
            record.lastImmutablePath = origin
            if var displaced = record.displacedImmutablePaths {
                let removedOrigin = displaced.contains(origin)
                displaced.removeAll { $0 == origin }
                if removedOrigin {
                    record.lastImmutableWindowStart = maxOptional(
                        record.lastImmutableWindowStart,
                        record.displacedImmutableWindowStart
                    )
                }
                if displaced.isEmpty {
                    record.displacedImmutablePaths = nil
                    record.displacedImmutableWindowStart = nil
                } else {
                    record.displacedImmutablePaths = displaced
                }
            }
        } else {
            var displaced = record.displacedImmutablePaths ?? []
            if !displaced.contains(origin) {
                displaced.append(origin)
            }
            record.displacedImmutablePaths = displaced.isEmpty ? nil : displaced
        }
    }

    private static func recordTooLarge(
        in vault: inout ObsidianVaultState,
        oldPath: String,
        path: String,
        record: ObsidianNoteRecord
    ) {
        vault.tooLargeCount += 1
        if oldPath == path {
            var updated = record
            updated.contentIsCurrent = false
            vault.table[path] = updated
        }
    }

    private static func resolveChange(
        initialStamp: ObsidianStamp,
        oldPath: String,
        path: String,
        note: ObsidianWalkedNote,
        text: String,
        hash: String,
        moved: Bool,
        record: ObsidianNoteRecord,
        observed: ObsidianStamp,
        vault: inout ObsidianVaultState,
        pending: PendingTable
    ) -> ChangePlan? {
        switch attemptChange(
            stamp: initialStamp,
            path: path,
            note: note,
            text: text,
            hash: hash,
            moved: moved,
            record: record,
            observed: observed,
            vault: vault,
            pending: pending
        ) {
        case .ready(let plan):
            return plan
        case .tooLarge:
            recordTooLarge(in: &vault, oldPath: oldPath, path: path, record: record)
            return nil
        case .deferChange:
            return nil
        case .retryAtObserved(let requireDifferentWindow):
            let canRetry = requireDifferentWindow
                ? observed.window.startEpochSeconds != initialStamp.window.startEpochSeconds
                : slot(stamp: observed, vault: vault.folderName, path: path)
                    != slot(stamp: initialStamp, vault: vault.folderName, path: path)
            guard canRetry else { return nil }
            switch attemptChange(
                stamp: observed,
                path: path,
                note: note,
                text: text,
                hash: hash,
                moved: moved,
                record: record,
                observed: observed,
                vault: vault,
                pending: pending
            ) {
            case .ready(let plan):
                return plan
            case .tooLarge:
                recordTooLarge(in: &vault, oldPath: oldPath, path: path, record: record)
                return nil
            case .retryAtObserved, .deferChange:
                return nil
            }
        }
    }

    private static func attemptChange(
        stamp: ObsidianStamp,
        path: String,
        note: ObsidianWalkedNote,
        text: String,
        hash: String,
        moved: Bool,
        record: ObsidianNoteRecord,
        observed: ObsidianStamp,
        vault: ObsidianVaultState,
        pending: PendingTable
    ) -> AttemptOutcome {
        var plannedRecord = record
        let recordWasSealed = isSealed(record)
        let hasDisplaced = !(record.displacedImmutablePaths ?? []).isEmpty
        let sameWindowIndex = pending.firstIndex(forLogicalWindow: LogicalWindow(
            logicalKey: record.logicalID,
            windowStart: stamp.window.startEpochSeconds
        ))
        let existingSameWindow = sameWindowIndex.flatMap { pending[$0] }
        let newChange = ObsidianPendingChange(
            change: moved ? .renamed : .changed,
            vault: vault.folderName,
            path: path,
            previousPath: moved ? record.representedPath : nil,
            changedAt: stamp,
            observedAt: observed,
            text: text,
            contentHash: hash,
            logicalKey: record.logicalID,
            windowKey: stamp.window.key,
            documentIdentifier: note.documentIdentifier,
            firstSight: record.representedPath == nil
        )
        var primaryChange = existingSameWindow.map {
            merged($0, newChange, recordWasSealed: recordWasSealed, hasDisplaced: hasDisplaced)
        } ?? newChange
        var targetPlan = TargetPlan()
        let targetSlot = slot(of: primaryChange)
        let collidingIndices = pending.indices(forSlot: targetSlot).filter { idx in
            guard let entry = pending[idx] else { return false }
            return entry.logicalKey != record.logicalID
        }
        if !collidingIndices.isEmpty {
            if collidingIndices.contains(where: { pending[$0]?.change != .removed }) {
                return .retryAtObserved(requireDifferentWindow: false)
            }
            var maxReplaces: Int64? = nil
            for idx in collidingIndices {
                maxReplaces = maxOptional(maxReplaces, pending[idx]?.replacesImmutableWindowStart)
            }
            if moved || primaryChange.change == .renamed {
                let hasOtherWindowEntry = pending.indices(forLogicalKey: record.logicalID).contains { idx in
                    guard let entry = pending[idx] else { return false }
                    return entry.changedAt.window.startEpochSeconds != stamp.window.startEpochSeconds
                }
                let isSameWindowUnsealed: Bool
                if !recordWasSealed,
                   !hasDisplaced,
                   let sourcePath = record.representedPath,
                   let existing = existingSameWindow,
                   existing.change != .removed,
                   slot(of: existing) == slot(stamp: stamp, vault: vault.folderName, path: sourcePath),
                   !hasOtherWindowEntry
                {
                    isSameWindowUnsealed = true
                } else {
                    isSameWindowUnsealed = false
                }
                guard isSameWindowUnsealed else {
                    return .retryAtObserved(requireDifferentWindow: true)
                }
                primaryChange.change = .changed
                primaryChange.previousPath = nil
                primaryChange.firstSight = false
            } else {
                primaryChange.firstSight = false
            }
            targetPlan.coalescedRemovedIndices.formUnion(collidingIndices)
            seedLegacyImmutablePath(
                for: &plannedRecord,
                origin: path,
                in: pending,
                excluding: targetPlan.coalescedRemovedIndices,
                restamps: targetPlan.occupantRestamps
            )
            applySlotTransfer(to: &plannedRecord, origin: path, immutableWindowStart: maxReplaces)
        }
        if let sameWindowIndex,
           let existing = existingSameWindow,
           existing.change == .renamed,
           newChange.change == .renamed,
           existing.path != path,
           var displaced = plannedRecord.displacedImmutablePaths,
           displaced.contains(existing.path)
        {
            displaced.removeAll { $0 == existing.path }
            if displaced.isEmpty {
                plannedRecord.displacedImmutablePaths = nil
                plannedRecord.displacedImmutableWindowStart = nil
            } else {
                plannedRecord.displacedImmutablePaths = displaced
            }
            var dropped = targetPlan.coalescedRemovedIndices
            dropped.insert(sameWindowIndex)
            targetPlan.reservedNonRemovedSlots.insert(targetSlot)
            targetPlan.reservedLogicalWindows.insert(
                LogicalWindow(logicalKey: record.logicalID, windowStart: stamp.window.startEpochSeconds)
            )
            guard planTarget(
                origin: existing.path,
                sourcePath: nil,
                sourceLogicalID: record.logicalID,
                sourceDocumentIdentifier: plannedRecord.documentIdentifier,
                sourceImmutableWindowStart: maxOptional(
                    record.lastImmutableWindowStart,
                    record.displacedImmutableWindowStart
                ),
                candidateStamp: stamp,
                observedAt: observed,
                observed: observed,
                vault: vault,
                pending: pending,
                droppedIndices: dropped,
                into: &targetPlan
            ) else {
                return .deferChange
            }
        }
        guard wireLine(primaryChange).serialized().utf8.count <= ObsidianWire.maxLineBytes else {
            return .tooLarge
        }
        for removal in targetPlan.removals {
            guard wireLine(removal).serialized().utf8.count <= ObsidianWire.maxLineBytes else {
                return .tooLarge
            }
        }
        return .ready(ChangePlan(
            stamp: stamp,
            replaceIndex: sameWindowIndex,
            primaryChange: primaryChange,
            record: plannedRecord,
            targetPlan: targetPlan
        ))
    }

    private static func hasBlockingNonRemoved(
        at stamp: ObsidianStamp,
        vault: ObsidianVaultState,
        pending: PendingTable,
        path: String,
        droppedIndices: Set<Int>,
        plan: TargetPlan
    ) -> Bool {
        let targetSlot = slot(stamp: stamp, vault: vault.folderName, path: path)
        if plan.reservedNonRemovedSlots.contains(targetSlot) { return true }
        for idx in pending.indices(forSlot: targetSlot) {
            guard !droppedIndices.contains(idx), !plan.coalescedRemovedIndices.contains(idx),
                  let base = pending[idx] else { continue }
            let entry = plan.occupantRestamps[idx] ?? base
            if entry.change != .removed && slot(of: entry) == targetSlot { return true }
        }
        if !plan.occupantRestamps.isEmpty {
            for (idx, entry) in plan.occupantRestamps {
                guard !droppedIndices.contains(idx), !plan.coalescedRemovedIndices.contains(idx),
                      pending[idx] != nil else { continue }
                if entry.change != .removed && slot(of: entry) == targetSlot { return true }
            }
        }
        return false
    }

    private static func occupantSlotCollides(
        at stamp: ObsidianStamp,
        vault: ObsidianVaultState,
        pending: PendingTable,
        path: String,
        logicalID: String,
        excludingIndex: Int?,
        droppedIndices: Set<Int>,
        plan: TargetPlan
    ) -> Bool {
        let targetSlot = slot(stamp: stamp, vault: vault.folderName, path: path)
        let logicalWindow = LogicalWindow(logicalKey: logicalID, windowStart: stamp.window.startEpochSeconds)
        if plan.reservedNonRemovedSlots.contains(targetSlot)
            || plan.reservedRemovalSlots.contains(targetSlot)
            || plan.reservedLogicalWindows.contains(logicalWindow)
        {
            return true
        }
        func entryCollides(_ idx: Int) -> Bool {
            guard idx != excludingIndex,
                  !droppedIndices.contains(idx),
                  !plan.coalescedRemovedIndices.contains(idx),
                  let base = pending[idx]
            else { return false }
            let entry = plan.occupantRestamps[idx] ?? base
            if slot(of: entry) == targetSlot { return true }
            return entry.logicalKey == logicalID
                && entry.changedAt.window.startEpochSeconds == stamp.window.startEpochSeconds
        }
        if pending.indices(forSlot: targetSlot).contains(where: entryCollides) { return true }
        if pending.indices(forLogicalWindow: logicalWindow).contains(where: entryCollides) { return true }
        if !plan.occupantRestamps.isEmpty, plan.occupantRestamps.keys.contains(where: entryCollides) { return true }
        return false
    }

    private static func planTarget(
        origin: String,
        sourcePath: String?,
        sourceLogicalID: String,
        sourceDocumentIdentifier: Int?,
        sourceImmutableWindowStart: Int64?,
        candidateStamp: ObsidianStamp,
        observedAt: ObsidianStamp,
        observed: ObsidianStamp,
        vault: ObsidianVaultState,
        pending: PendingTable,
        droppedIndices: Set<Int>,
        into plan: inout TargetPlan
    ) -> Bool {
        if origin != sourcePath,
           let existingOccupant = plan.occupantUpdates[origin] ?? vault.table[origin],
           existingOccupant.logicalID != sourceLogicalID,
           existingOccupant.representedPath == origin
        {
            let occupantOriginalImmutable = existingOccupant.lastImmutableWindowStart
            let currentPlan = plan
            let hasCrossPathOrRenamePending = pending.indices(forLogicalKey: existingOccupant.logicalID).contains { idx in
                guard !droppedIndices.contains(idx), !currentPlan.coalescedRemovedIndices.contains(idx),
                      let base = pending[idx] else { return false }
                let entry = currentPlan.occupantRestamps[idx] ?? base
                return entry.logicalKey == existingOccupant.logicalID
                    && entry.change != .removed
                    && (entry.path != origin || entry.change == .renamed)
            }
            let asDisplaced = !isSealed(existingOccupant) && hasCrossPathOrRenamePending
            var occupant = existingOccupant
            seedLegacyImmutablePath(
                for: &occupant,
                origin: origin,
                in: pending,
                excluding: droppedIndices.union(currentPlan.coalescedRemovedIndices),
                restamps: currentPlan.occupantRestamps
            )
            applySlotTransfer(
                to: &occupant,
                origin: origin,
                immutableWindowStart: sourceImmutableWindowStart,
                asDisplaced: asDisplaced
            )
            if let imm = sourceImmutableWindowStart {
                let occupantPendingAtOrigin = pending.indices(forLogicalKey: occupant.logicalID).filter { idx in
                    guard !droppedIndices.contains(idx), !currentPlan.coalescedRemovedIndices.contains(idx),
                          let base = pending[idx] else { return false }
                    let entry = currentPlan.occupantRestamps[idx] ?? base
                    return entry.logicalKey == occupant.logicalID
                        && entry.change != .removed
                        && entry.path == origin
                }
                let hasNewer = occupantPendingAtOrigin.contains {
                    (currentPlan.occupantRestamps[$0] ?? pending[$0]!).changedAt.window.startEpochSeconds > imm
                } || currentPlan.occupantExtraChanges.contains {
                    $0.logicalKey == occupant.logicalID
                        && $0.change != .removed
                        && $0.path == origin
                        && $0.changedAt.window.startEpochSeconds > imm
                }
                if !hasNewer {
                    let highestIdx = occupantPendingAtOrigin
                        .filter {
                            (currentPlan.occupantRestamps[$0] ?? pending[$0]!).changedAt.window.startEpochSeconds <= imm
                        }
                        .max { a, b in
                            let ca = (currentPlan.occupantRestamps[a] ?? pending[a]!).changedAt
                            let cb = (currentPlan.occupantRestamps[b] ?? pending[b]!).changedAt
                            if ca.window.startEpochSeconds != cb.window.startEpochSeconds {
                                return ca.window.startEpochSeconds < cb.window.startEpochSeconds
                            }
                            return ca.epochSeconds < cb.epochSeconds
                        }
                    if let highestIdx {
                        if observed.window.startEpochSeconds <= imm
                            || occupantSlotCollides(
                                at: observed,
                                vault: vault,
                                pending: pending,
                                path: origin,
                                logicalID: occupant.logicalID,
                                excludingIndex: highestIdx,
                                droppedIndices: droppedIndices,
                                plan: currentPlan
                            )
                        {
                            return false
                        }
                        var restamped = currentPlan.occupantRestamps[highestIdx] ?? pending[highestIdx]!
                        restamped.changedAt = observed
                        restamped.windowKey = observed.window.key
                        plan.occupantRestamps[highestIdx] = restamped
                        plan.reservedNonRemovedSlots.insert(slot(stamp: observed, vault: vault.folderName, path: origin))
                        plan.reservedLogicalWindows.insert(
                            LogicalWindow(logicalKey: occupant.logicalID, windowStart: observed.window.startEpochSeconds)
                        )
                        occupant.lastReportedTime = observed.epochSeconds
                        occupant.lastReportedWindowKey = observed.window.key
                    } else if occupantOriginalImmutable.map({ $0 <= imm }) == true {
                        let fresh = ObsidianPendingChange(
                            change: .changed,
                            vault: vault.folderName,
                            path: origin,
                            previousPath: nil,
                            changedAt: observed,
                            observedAt: observed,
                            text: occupant.text,
                            contentHash: occupant.contentHash,
                            logicalKey: occupant.logicalID,
                            windowKey: observed.window.key,
                            documentIdentifier: occupant.documentIdentifier,
                            firstSight: false
                        )
                        if occupant.contentIsCurrent
                            && wireLine(fresh).serialized().utf8.count <= ObsidianWire.maxLineBytes
                            && observed.window.startEpochSeconds >= imm
                        {
                            if observed.window.startEpochSeconds == imm
                                || occupantSlotCollides(
                                    at: observed,
                                    vault: vault,
                                    pending: pending,
                                    path: origin,
                                    logicalID: occupant.logicalID,
                                    excludingIndex: nil,
                                    droppedIndices: droppedIndices,
                                    plan: currentPlan
                                )
                            {
                                return false
                            }
                            plan.occupantExtraChanges.append(fresh)
                            plan.reservedNonRemovedSlots.insert(
                                slot(stamp: observed, vault: vault.folderName, path: origin)
                            )
                            plan.reservedLogicalWindows.insert(
                                LogicalWindow(
                                    logicalKey: occupant.logicalID,
                                    windowStart: observed.window.startEpochSeconds
                                )
                            )
                            occupant.lastReportedTime = observed.epochSeconds
                            occupant.lastReportedWindowKey = observed.window.key
                        } else {
                            occupant.contentIsCurrent = false
                            occupant.mtimeMs = Int64.min
                            occupant.contentHash = ""
                        }
                    }
                }
            }
            plan.occupantUpdates[origin] = occupant
            return true
        }

        var remStamp = mutableStamp(candidateStamp, immutableWindowStart: sourceImmutableWindowStart, observed: observed)
        if hasBlockingNonRemoved(at: remStamp, vault: vault, pending: pending, path: origin, droppedIndices: droppedIndices, plan: plan) {
            remStamp = observed
        }
        if sourceImmutableWindowStart == remStamp.window.startEpochSeconds
            || hasBlockingNonRemoved(at: remStamp, vault: vault, pending: pending, path: origin, droppedIndices: droppedIndices, plan: plan)
        {
            return false
        }
        let targetSlot = slot(stamp: remStamp, vault: vault.folderName, path: origin)
        var replaces = sourceImmutableWindowStart
        for idx in pending.indices(forSlot: targetSlot) {
            guard !droppedIndices.contains(idx), !plan.coalescedRemovedIndices.contains(idx),
                  plan.occupantRestamps[idx] == nil,
                  let entry = pending[idx] else { continue }
            if entry.change == .removed && slot(of: entry) == targetSlot {
                replaces = maxOptional(replaces, entry.replacesImmutableWindowStart)
                plan.coalescedRemovedIndices.insert(idx)
            }
        }
        plan.removals.append(ObsidianPendingChange(
            change: .removed,
            vault: vault.folderName,
            path: origin,
            previousPath: nil,
            changedAt: remStamp,
            observedAt: observedAt,
            text: nil,
            contentHash: nil,
            logicalKey: UUID().uuidString,
            windowKey: remStamp.window.key,
            documentIdentifier: sourceDocumentIdentifier,
            replacesImmutableWindowStart: replaces
        ))
        plan.reservedRemovalSlots.insert(targetSlot)
        return true
    }

    private static func applyTargetPlan(
        _ plan: TargetPlan,
        droppedIndices: Set<Int>,
        replaceIndex: Int?,
        primaryChange: ObsidianPendingChange?,
        to vault: inout ObsidianVaultState,
        pending: inout PendingTable
    ) {
        for (occPath, occRecord) in plan.occupantUpdates {
            vault.table[occPath] = occRecord
        }
        for (idx, restamped) in plan.occupantRestamps {
            pending.replace(idx, with: restamped)
        }
        if let replaceIndex, let primaryChange {
            pending.replace(replaceIndex, with: primaryChange)
        }
        let toRemove = droppedIndices.union(plan.coalescedRemovedIndices)
        for idx in toRemove {
            pending.remove(idx)
        }
        if replaceIndex == nil, let primaryChange {
            pending.append(primaryChange)
        }
        for removal in plan.removals {
            pending.append(removal)
        }
        for extra in plan.occupantExtraChanges {
            pending.append(extra)
        }
    }

    private static func mutableStamp(_ candidate: ObsidianStamp, immutableWindowStart: Int64?, observed: ObsidianStamp) -> ObsidianStamp {
        if let immutable = immutableWindowStart, candidate.window.startEpochSeconds <= immutable { return observed }
        return candidate
    }
    private static func merged(
        _ old: ObsidianPendingChange,
        _ new: ObsidianPendingChange,
        recordWasSealed: Bool,
        hasDisplaced: Bool
    ) -> ObsidianPendingChange {
        var value = new
        let keepFirstSight = old.firstSight && !recordWasSealed && !hasDisplaced
        value.firstSight = keepFirstSight
        if keepFirstSight {
            value.change = .changed; value.previousPath = nil
        } else if old.change == .renamed {
            if old.previousPath == new.path {
                value.change = .changed; value.previousPath = nil
            } else {
                value.change = .renamed; value.previousPath = old.previousPath
            }
        } else if new.change == .renamed {
            value.change = .renamed
            value.previousPath = old.previousPath ?? new.previousPath ?? old.path
            value.firstSight = false
        }
        return value
    }
    private static func appendOp(_ vault: inout ObsidianVaultState, kind: ObsidianUnappliedIntakeOp.Kind,
                                 hash: String, time: Date, previous: String? = nil, baseline: [String] = []) {
        vault.intakeSequence += 1
        vault.unappliedIntakeOps.append(ObsidianUnappliedIntakeOp(hash: hash, intakeTime: time,
            sequence: vault.intakeSequence, kind: kind, previousHash: previous, baselineHashes: baseline))
    }
}
