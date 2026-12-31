// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Crypto
import Darwin
import Foundation
import SolstonePhotosCore
import os

nonisolated private let transferSpoolLog = Logger(subsystem: "app.solstone.swift", category: "transfer-spool")

nonisolated protocol TransferFileSystem: Sendable {
    func fileExists(atPath path: String) -> Bool
    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws
    func contentsOfDirectory(at url: URL) throws -> [URL]
    func removeItem(at url: URL) throws
    func moveItem(at sourceURL: URL, to destinationURL: URL) throws
    func replaceItem(at originalURL: URL, withItemAt newURL: URL) throws
    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws
    func data(contentsOf url: URL) throws -> Data
    func byteCount(at url: URL) throws -> Int
    func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws
    func readForHash(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) async throws
    func copyItem(at sourceURL: URL, to destinationURL: URL) throws
    /// Takes the place of what is there in one step.
    func rename(at sourceURL: URL, to destinationURL: URL) throws
    /// Returns once what a file or folder holds would outlast a power cut. It has no default here, so
    /// that nothing that stands in for the disk can leave it out unnoticed.
    func flush(_ url: URL) throws
}

nonisolated extension TransferFileSystem {
    func copyItem(at sourceURL: URL, to destinationURL: URL) throws {
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
    }

    func rename(at sourceURL: URL, to destinationURL: URL) throws {
        guard Darwin.rename(sourceURL.path, destinationURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func readForHash(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) async throws {
        try self.readChunks(at: url, chunkSize: chunkSize, consume)
    }
}

nonisolated final class FoundationTransferFileSystem: TransferFileSystem, @unchecked Sendable {
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func fileExists(atPath path: String) -> Bool {
        self.fileManager.fileExists(atPath: path)
    }

    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try self.fileManager.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }

    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try self.fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
    }

    func removeItem(at url: URL) throws {
        try self.fileManager.removeItem(at: url)
    }

    func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        try self.fileManager.moveItem(at: sourceURL, to: destinationURL)
    }

    func replaceItem(at originalURL: URL, withItemAt newURL: URL) throws {
        _ = try self.fileManager.replaceItemAt(originalURL, withItemAt: newURL)
    }

    func flush(_ url: URL) throws {
        try FileFlush.flush(url)
    }

    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
        try autoreleasepool {
            try data.write(to: url, options: options)
        }
    }

    func data(contentsOf url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func byteCount(at url: URL) throws -> Int {
        let attributes = try self.fileManager.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else {
            throw CocoaError(.fileReadUnknown)
        }
        return size.intValue
    }

    func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            let finished: Bool = try autoreleasepool {
                guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { return true }
                try consume(data)
                return false
            }
            if finished { return }
        }
    }
}

nonisolated struct TransferSpoolSnapshot: Equatable, Sendable {
    var queued: [TransferStoredItem]
    var attention: [TransferStoredItem]
    var recoveryMoves: [TransferRecoveryMove]
    var recoveryDiagnostics: [TransferRecoveryDiagnostic]
    var conflictedItemIDs: Set<UUID>
}

nonisolated struct TransferRecoveryMove: Equatable, Sendable {
    var item: TransferStoredItem
    var previousState: TransferDiskState
    var reason: String
    var detail: String
}

nonisolated enum TransferSpoolError: Error, Equatable, Sendable {
    case destinationAlreadyExists(String)
    case removedByOwner(UUID)
    case partialFileMove(itemID: UUID, consumedPartIDs: [String], failedPartID: String, detail: String)
}

nonisolated struct TransferStoredItem: Equatable, Sendable {
    var manifest: TransferManifest
    var directoryURL: URL
}

nonisolated struct TransferSpoolStageResult: Equatable, Sendable {
    var item: TransferStoredItem
    var recoveryDiagnostics: [TransferRecoveryDiagnostic]
}

nonisolated struct TransferRecoveryDiagnostic: Equatable, Sendable {
    var source: String
    var itemID: UUID
    var previousState: TransferRuntimeState
    var nextState: TransferRuntimeState
    var outcome: TransferDiagnosticOutcomeSummary
    var detail: String
}

nonisolated enum TransferOwnershipConflictReason: Equatable, Sendable {
    case ownerConflict
    case manifestMismatch
    case manifestUndecodable
    case payloadMismatch
    case payloadUnreadable
}

nonisolated enum TransferOwnershipVerdict: Equatable, Sendable {
    case ownedInQueued
    case ownedInAttention
    case conflict(TransferOwnershipConflictReason)
    case stagingOnly
    case salvageOnly
    case notFound
}

nonisolated enum TransferOwnerRemoval: Equatable, Sendable {
    case notRemoved
    case removed
    /// The owner removed an item with this id, and what is offered now isn't what they removed.
    case otherContentRemoved
    /// The owner removed an item with this id, and whether this is the same can't be read now.
    case unreadable
}

nonisolated struct TransferSpool: Sendable {
    static let rootDirectoryName = "Transfers"
    static let stagingDirectoryName = "staging"
    static let queuedDirectoryName = "queued"
    static let attentionDirectoryName = "attention"
    static let deleteSinkDirectoryName = "delete-sink"
    static let salvageDirectoryName = "salvage"
    static let removedDirectoryName = "removed"
    static let askedDirectoryName = "asked"
    static let manifestFilename = "manifest.json"
    static let bodyUploadFilename = "body.upload"
    static let followedPairingFilename = "followed-pairing"
    static let segmentRepairTallyFilename = "segment-repair-tally.json"

    let rootURL: URL
    private let fileSystem: any TransferFileSystem

    init(
        rootURL: URL,
        fileSystem: any TransferFileSystem = FoundationTransferFileSystem()
    ) {
        self.rootURL = rootURL
        self.fileSystem = fileSystem
    }

    init(
        fileManager: FileManager = .default,
        fileSystem: (any TransferFileSystem)? = nil
    ) throws {
        let root = try AppGroupContainer.rootURL(fileManager: fileManager)
            .appendingPathComponent(Self.rootDirectoryName, isDirectory: true)
        self.init(rootURL: root, fileSystem: fileSystem ?? FoundationTransferFileSystem(fileManager: fileManager))
    }

    var stagingDirectoryURL: URL {
        self.rootURL.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
    }

    var queuedDirectoryURL: URL {
        self.rootURL.appendingPathComponent(Self.queuedDirectoryName, isDirectory: true)
    }

    var attentionDirectoryURL: URL {
        self.rootURL.appendingPathComponent(Self.attentionDirectoryName, isDirectory: true)
    }

    var deleteSinkDirectoryURL: URL {
        self.rootURL.appendingPathComponent(Self.deleteSinkDirectoryName, isDirectory: true)
    }

    var salvageDirectoryURL: URL {
        self.rootURL.appendingPathComponent(Self.salvageDirectoryName, isDirectory: true)
    }

    func initialize(now: Date = Date()) throws -> TransferSpoolSnapshot {
        try self.ensureRootDirectories()
        try? self.fileSystem.removeItem(at: self.deleteSinkDirectoryURL)
        try self.fileSystem.createDirectory(at: self.deleteSinkDirectoryURL, withIntermediateDirectories: true)
        let removedItemIDs = try self.finishRemovals()
        let conflictedItemIDs = self.conflictedItemIDs().subtracting(removedItemIDs)
        let excludedItemIDs = conflictedItemIDs.union(removedItemIDs)

        var recoveryDiagnostics = try self.normalizePersistedObserverIngestItems(
            state: .attention,
            excluding: excludedItemIDs,
            now: now
        )
        recoveryDiagnostics.append(contentsOf: try self.normalizePersistedObserverIngestItems(
            state: .queued,
            excluding: excludedItemIDs,
            now: now
        ))

        var attention = try self.scan(state: .attention, excluding: excludedItemIDs)
        var queued: [TransferStoredItem] = []
        var recoveryMoves: [TransferRecoveryMove] = []
        for item in try self.scan(state: .queued, excluding: excludedItemIDs) {
            if let missing = self.firstMissingRequiredPayload(in: item) {
                let moved = try self.moveQueuedItemToAttention(
                    item,
                    reason: "missing_payload",
                    detail: missing,
                    now: now
                )
                attention.append(moved)
                recoveryMoves.append(TransferRecoveryMove(
                    item: moved,
                    previousState: .queued,
                    reason: "missing_payload",
                    detail: missing
                ))
            } else {
                queued.append(item)
            }
        }
        let committedItemIDs = Set((queued + attention).map(\.manifest.itemID))
        let stagedRecovery = try self.recoverStagedItems(
            knownCommittedItemIDs: committedItemIDs,
            excluding: excludedItemIDs,
            now: now
        )
        queued.append(contentsOf: stagedRecovery.promoted)
        attention.append(contentsOf: stagedRecovery.attention)
        self.repairTwelveHourSegmentNames(queued: &queued, attention: &attention, now: now)
        recoveryDiagnostics.append(contentsOf: conflictedItemIDs.sorted { $0.uuidString < $1.uuidString }.map {
            TransferRecoveryDiagnostic(
                source: self.rootURL.path,
                itemID: $0,
                previousState: .held,
                nextState: .held,
                outcome: .needsAttention,
                detail: AppStrings.ios_transfer_initialize()
            )
        })
        recoveryDiagnostics.append(contentsOf: stagedRecovery.diagnostics)
        queued.sort(by: self.itemSort)
        attention.sort(by: self.itemSort)
        return TransferSpoolSnapshot(
            queued: queued,
            attention: attention,
            recoveryMoves: recoveryMoves,
            recoveryDiagnostics: recoveryDiagnostics,
            conflictedItemIDs: conflictedItemIDs
        )
    }

    /// Writes in-memory payload data before its manifest. Unlike file-URL
    /// staging, these bytes have no producer-owned durable source after a crash,
    /// so this deliberate asymmetry retains them in salvage for inspection.
    ///
    /// Declare only parts that physically exist at enqueue time. A part that is
    /// optional by nature, such as a location file that may not exist for a
    /// given segment, is omitted from `payloadParts` for that item; it is never
    /// declared-and-missing. `requiredForDispatch` governs only what happens if
    /// a declared part's file disappears after commit: `true` blocks dispatch
    /// and moves the item to attention, `false` lets delivery proceed with that
    /// part omitted.
    func stage(manifest: TransferManifest, payloads: [String: Data]) throws -> TransferSpoolStageResult {
        try self.ensureRootDirectories()
        var resolvedPayloads: [(part: TransferPayloadPartDescriptor, data: Data)] = []
        for part in manifest.payloadParts {
            guard let data = payloads[part.partID] else {
                throw TransferManifestError.missingPayload(part.partID)
            }
            try self.validateRelativePath(part.relativePath)
            resolvedPayloads.append((part: part, data: data))
        }
        let prepared = try self.prepareStagingDirectory(for: manifest)
        let itemDirectory = prepared.directoryURL
        try self.fileSystem.createDirectory(at: itemDirectory, withIntermediateDirectories: true)
        var byteCounts: [String: Int] = [:]
        for (part, data) in resolvedPayloads {
            let url = try self.payloadURL(for: part, in: itemDirectory)
            try self.fileSystem.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try self.fileSystem.write(data, to: url, options: .atomic)
            byteCounts[part.partID] = data.count
        }
        let stagedManifest = self.manifestByApplyingByteCounts(manifest, byteCountsByPartID: byteCounts)
            .replacingDiskState(.queued)
        try self.writeManifestAtomically(stagedManifest, in: itemDirectory)
        return TransferSpoolStageResult(
            item: TransferStoredItem(manifest: stagedManifest, directoryURL: itemDirectory),
            recoveryDiagnostics: prepared.diagnostics
        )
    }

    /// Moves producer-owned payload files into staging without a full-file
    /// `Data` read. It measures all source files before creating
    /// `staging/<itemID>/` and writes a complete manifest before moving any
    /// payload, so staging never contains payload bytes without their manifest.
    /// On success the producer's files are gone from their original URLs. If
    /// staging fails before any producer file has been moved
    /// (`consumedPartIDs.isEmpty`), the unpopulated staging directory is
    /// removed immediately so retries are not blocked by `.stagingOnly`. If
    /// failure occurs after one or more producer files have already been moved
    /// (`!consumedPartIDs.isEmpty`), `TransferSpoolError.partialFileMove` names
    /// the parts already consumed; those producer files are gone, remaining
    /// producer files are untouched, and the partial staging directory is kept
    /// for salvage on the next `initialize()`.
    ///
    /// Declare only parts that physically exist at enqueue time. A part that is
    /// optional by nature, such as a location file that may not exist for a
    /// given segment, is omitted from `payloadParts` for that item; it is never
    /// declared-and-missing. `requiredForDispatch` governs only what happens if
    /// a declared part's file disappears after commit: `true` blocks dispatch
    /// and moves the item to attention, `false` lets delivery proceed with that
    /// part omitted.
    func stage(manifest: TransferManifest, payloadFileURLs: [String: URL]) throws -> TransferSpoolStageResult {
        try self.ensureRootDirectories()
        var resolvedPayloads: [(part: TransferPayloadPartDescriptor, sourceURL: URL)] = []
        for part in manifest.payloadParts {
            guard let sourceURL = payloadFileURLs[part.partID] else {
                throw TransferManifestError.missingPayload(part.partID)
            }
            try self.validateRelativePath(part.relativePath)
            resolvedPayloads.append((part: part, sourceURL: sourceURL))
        }
        var byteCounts: [String: Int] = [:]
        for (part, sourceURL) in resolvedPayloads {
            byteCounts[part.partID] = try self.fileSystem.byteCount(at: sourceURL)
        }
        let prepared = try self.prepareStagingDirectory(for: manifest)
        let itemDirectory = prepared.directoryURL
        try self.fileSystem.createDirectory(at: itemDirectory, withIntermediateDirectories: true)
        let stagedManifest = self.manifestByApplyingByteCounts(manifest, byteCountsByPartID: byteCounts)
            .replacingDiskState(.queued)
        do {
            try self.writeManifestAtomically(stagedManifest, in: itemDirectory)
        } catch {
            self.cleanupUnconsumedStagingDirectory(itemDirectory, itemID: manifest.itemID)
            throw error
        }
        var consumedPartIDs: [String] = []
        for (part, sourceURL) in resolvedPayloads {
            let destinationURL: URL
            do {
                destinationURL = try self.payloadURL(for: part, in: itemDirectory)
            } catch {
                if consumedPartIDs.isEmpty {
                    self.cleanupUnconsumedStagingDirectory(itemDirectory, itemID: manifest.itemID)
                }
                throw error
            }
            do {
                try self.fileSystem.createDirectory(
                    at: destinationURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if manifest.endpoint.destinationKind == .glow {
                    var protected = itemDirectory
                    var flags = URLResourceValues()
                    flags.isExcludedFromBackup = true
                    try protected.setResourceValues(flags)
                    // Keep the frozen producer intact until the entire send is adopted.
                    // Recovery promotes only complete filenames. A partial copy must stay invisible.
                    let temporary = destinationURL.appendingPathExtension("partial")
                    try self.fileSystem.copyItem(at: sourceURL, to: temporary)
                    // What a launch finds under a file's own name is whole, also after a power cut.
                    try self.fileSystem.flush(temporary)
                    try self.fileSystem.moveItem(at: temporary, to: destinationURL)
                } else {
                    try self.fileSystem.moveItem(at: sourceURL, to: destinationURL)
                }
                consumedPartIDs.append(part.partID)
            } catch {
                // A glow's files are copies, so nothing is lost with them, and the next try starts clean.
                if consumedPartIDs.isEmpty || manifest.endpoint.destinationKind == .glow {
                    self.cleanupUnconsumedStagingDirectory(itemDirectory, itemID: manifest.itemID)
                }
                throw TransferSpoolError.partialFileMove(
                    itemID: manifest.itemID,
                    consumedPartIDs: consumedPartIDs,
                    failedPartID: part.partID,
                    detail: String(describing: error)
                )
            }
        }
        if manifest.endpoint.destinationKind == .glow {
            do {
                try self.fileSystem.flush(itemDirectory)
            } catch {
                self.cleanupUnconsumedStagingDirectory(itemDirectory, itemID: manifest.itemID)
                throw error
            }
        }
        return TransferSpoolStageResult(
            item: TransferStoredItem(manifest: stagedManifest, directoryURL: itemDirectory),
            recoveryDiagnostics: prepared.diagnostics
        )
    }

    /// A glow that couldn't be committed is staged again from its source.
    func discardStagedGlow(_ item: TransferStoredItem) {
        guard item.manifest.endpoint.destinationKind == .glow else { return }
        self.cleanupUnconsumedStagingDirectory(item.directoryURL, itemID: item.manifest.itemID)
    }

    /// Returns once a committed item would outlast a power cut: its files, its folder, and those above it.
    func flush(_ item: TransferStoredItem) throws {
        for part in item.manifest.payloadParts {
            try self.fileSystem.flush(self.payloadURL(for: part, in: item.directoryURL))
        }
        try self.fileSystem.flush(self.manifestURL(in: item.directoryURL))
        let state = item.directoryURL.deletingLastPathComponent()
        for folder in [item.directoryURL, state, state.deletingLastPathComponent()] {
            try self.fileSystem.flush(folder)
        }
    }

    private func cleanupUnconsumedStagingDirectory(_ itemDirectory: URL, itemID: UUID) {
        do {
            try self.fileSystem.removeItem(at: itemDirectory)
        } catch {
            if !Self.isFileNotFoundError(error) {
                transferSpoolLog.error(
                    "transfer pre-consumption staging cleanup failed item=\(itemID.uuidString, privacy: .public) path=\(itemDirectory.path, privacy: .public) error=\(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    private static func isFileNotFoundError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError)
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT))
        {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return Self.isFileNotFoundError(underlying)
        }
        return false
    }

    func commitStagedItem(itemID: UUID, now: Date = Date()) throws -> TransferStoredItem {
        try self.ensureRootDirectories()
        let sourceURL = self.stagingDirectoryURL.appendingPathComponent(itemID.uuidString, isDirectory: true)
        let destinationURL = self.queuedDirectoryURL.appendingPathComponent(itemID.uuidString, isDirectory: true)
        if self.fileSystem.fileExists(atPath: destinationURL.path) {
            throw TransferSpoolError.destinationAlreadyExists(destinationURL.path)
        }
        let manifest = try self.normalizeObserverIngestManifest(
            self.readManifest(in: sourceURL),
            in: sourceURL
        )
        // A segment name in the 12-hour form is committed as the 24-hour name. The manifest is
        // written once, by the move, so there is nothing to undo if the repair cannot be made: the
        // item is committed as it is and the next launch repairs it.
        let repair = self.repairedStagedManifest(manifest, in: sourceURL)
        let committed = try self.moveStagedItemToQueued(
            sourceURL: sourceURL,
            destinationURL: destinationURL,
            manifest: repair?.manifest ?? manifest
        )
        if let repair {
            self.recordSegmentRepair(dayPeriod: repair.dayPeriod, at: now)
        }
        return committed
    }

    /// Ownership comparison round-trips both manifests through the spool codec,
    /// then ignores fields rewritten by spool/engine state transitions: disk state,
    /// retry deadline, attention, save/start state, app version, and staged byte counts.
    /// A segment name the spool rewrote is compared by the name the item was stored under.
    func verifyOwnership(
        expectedManifest: TransferManifest,
        expectedPayloadSourceURLs: [String: URL]
    ) throws -> TransferOwnershipVerdict {
        try self.clearLeftover(expectedManifest.itemID)
        let name = expectedManifest.itemID.uuidString
        let queued = self.queuedDirectoryURL.appendingPathComponent(name, isDirectory: true)
        let attention = self.attentionDirectoryURL.appendingPathComponent(name, isDirectory: true)
        let staging = self.stagingDirectoryURL.appendingPathComponent(name, isDirectory: true)
        let hasQueued = self.fileSystem.fileExists(atPath: queued.path)
        let hasAttention = self.fileSystem.fileExists(atPath: attention.path)
        let hasStaging = self.fileSystem.fileExists(atPath: staging.path)
        let hasSalvage = try self.hasSalvageItem(named: name)

        if hasQueued && hasAttention {
            return .conflict(.ownerConflict)
        }
        if hasQueued {
            return self.verifyCommittedCandidate(
                at: queued,
                ownedVerdict: .ownedInQueued,
                expectedManifest: expectedManifest,
                expectedPayloadSourceURLs: expectedPayloadSourceURLs
            )
        }
        if hasAttention {
            return self.verifyCommittedCandidate(
                at: attention,
                ownedVerdict: .ownedInAttention,
                expectedManifest: expectedManifest,
                expectedPayloadSourceURLs: expectedPayloadSourceURLs
            )
        }
        if hasStaging { return .stagingOnly }
        if hasSalvage { return .salvageOnly }
        return .notFound
    }

    func writeManifestAtomically(_ manifest: TransferManifest, in directoryURL: URL) throws {
        try self.fileSystem.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let data = try Self.encoder().encode(manifest)
        let manifestURL = self.manifestURL(in: directoryURL)
        let tempURL = directoryURL.appendingPathComponent(".manifest-\(UUID().uuidString).tmp", isDirectory: false)
        try self.fileSystem.write(data, to: tempURL, options: .atomic)
        do {
            if manifest.endpoint.destinationKind == .glow {
                // After a power cut there is the old manifest or this one, and never an empty one.
                try self.fileSystem.flush(tempURL)
                try self.fileSystem.rename(at: tempURL, to: manifestURL)
            } else if self.fileSystem.fileExists(atPath: manifestURL.path) {
                try self.fileSystem.replaceItem(at: manifestURL, withItemAt: tempURL)
            } else {
                try self.fileSystem.moveItem(at: tempURL, to: manifestURL)
            }
        } catch {
            try? self.fileSystem.removeItem(at: tempURL)
            throw error
        }
    }

    func moveQueuedItemToAttention(
        _ item: TransferStoredItem,
        reason: String,
        detail: String,
        journalReasonCode: String? = nil,
        refusedUnder: TransferRefusalConditions? = nil,
        importReviewState: TransferImportReviewState? = nil,
        importPreviewKind: String? = nil,
        importID: String? = nil,
        savedInstanceID: String? = nil,
        retryable: Bool? = nil,
        now: Date
    ) throws -> TransferStoredItem {
        try self.ensureRootDirectories()
        var manifest = item.manifest.replacingDiskState(.attention)
        manifest.nextAttemptAt = nil
        manifest.attention = TransferAttentionInfo(
            reason: reason,
            shortDetail: detail,
            movedAt: now,
            journalReasonCode: journalReasonCode,
            refusedUnder: refusedUnder,
            importReviewState: importReviewState,
            importPreviewKind: importPreviewKind,
            importID: importID,
            savedInstanceID: savedInstanceID,
            retryable: retryable
        )
        try self.writeManifestAtomically(manifest, in: item.directoryURL)
        let destinationURL = self.attentionDirectoryURL.appendingPathComponent(manifest.itemID.uuidString, isDirectory: true)
        if self.fileSystem.fileExists(atPath: destinationURL.path) {
            try self.fileSystem.removeItem(at: destinationURL)
        }
        try self.fileSystem.moveItem(at: item.directoryURL, to: destinationURL)
        return TransferStoredItem(manifest: manifest, directoryURL: destinationURL)
    }

    /// Every move back to queued drops the item's cached request body first, so what is sent
    /// next is rebuilt from the manifest and payloads as they are now, never from the body an
    /// earlier attempt sent. If the cache cannot be deleted this throws and the item stays in
    /// attention, untouched.
    func moveAttentionItemToQueued(
        _ item: TransferStoredItem,
        resetSaveThenStart: Bool = false,
        now: Date
    ) throws -> TransferStoredItem {
        try self.ensureRootDirectories()
        let normalized: TransferManifest
        do {
            normalized = try self.normalizeObserverIngestManifest(item.manifest, in: item.directoryURL)
        } catch {
            transferSpoolLog.error(
                "transfer attention requeue normalization failed \(item.manifest.itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
            )
            throw error
        }
        do {
            try self.removeBodyCacheForNormalization(for: item)
        } catch {
            transferSpoolLog.error(
                "transfer attention requeue cache drop failed \(item.manifest.itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
            )
            throw error
        }
        var manifest = normalized.replacingDiskState(.queued)
        manifest.attention = nil
        manifest.nextAttemptAt = nil
        if resetSaveThenStart && manifest.endpoint.destinationKind == .saveThenStart {
            manifest.saveThenStart = TransferSaveThenStartState(phase: .savePending)
        }
        manifest.retryCount += 1
        manifest.lastRetriedAt = now
        try self.writeManifestAtomically(manifest, in: item.directoryURL)
        let destinationURL = self.queuedDirectoryURL.appendingPathComponent(manifest.itemID.uuidString, isDirectory: true)
        if self.fileSystem.fileExists(atPath: destinationURL.path) {
            try self.fileSystem.removeItem(at: destinationURL)
        }
        try self.fileSystem.moveItem(at: item.directoryURL, to: destinationURL)
        return TransferStoredItem(manifest: manifest, directoryURL: destinationURL)
    }

    func updateQueuedManifest(_ manifest: TransferManifest, directoryURL: URL) throws -> TransferStoredItem {
        let updated = manifest.replacingDiskState(.queued)
        try self.writeManifestAtomically(updated, in: directoryURL)
        return TransferStoredItem(manifest: updated, directoryURL: directoryURL)
    }

    func updateAttentionManifest(_ manifest: TransferManifest, directoryURL: URL) throws -> TransferStoredItem {
        let updated = manifest.replacingDiskState(.attention)
        try self.writeManifestAtomically(updated, in: directoryURL)
        return TransferStoredItem(manifest: updated, directoryURL: directoryURL)
    }

    /// The pairing the engine last followed. It only tells the engine that the
    /// pairing changed; no item records a pairing, and this never decides
    /// whether an item is sent. Unreadable reads as unknown, which the engine
    /// treats as a change.
    func followedPairing() -> String? {
        guard let data = try? self.fileSystem.data(contentsOf: self.followedPairingURL) else { return nil }
        let value = String(decoding: data, as: UTF8.self)
        return value.isEmpty ? nil : value
    }

    func recordFollowedPairing(_ identity: String) throws {
        try self.fileSystem.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
        try self.fileSystem.write(Data(identity.utf8), to: self.followedPairingURL, options: .atomic)
    }

    private var followedPairingURL: URL {
        self.rootURL.appendingPathComponent(Self.followedPairingFilename, isDirectory: false)
    }

    func bodyCacheURL(for item: TransferStoredItem) -> URL {
        item.directoryURL.appendingPathComponent(Self.bodyUploadFilename, isDirectory: false)
    }

    func bodyCacheExists(for item: TransferStoredItem) -> Bool {
        self.fileSystem.fileExists(atPath: self.bodyCacheURL(for: item).path)
    }

    func writeBodyCache(_ data: Data, for item: TransferStoredItem) throws -> URL {
        let url = self.bodyCacheURL(for: item)
        try self.fileSystem.write(data, to: url, options: .atomic)
        return url
    }

    func byteCount(at url: URL) throws -> Int {
        try self.fileSystem.byteCount(at: url)
    }

    func removeBodyCache(for item: TransferStoredItem) {
        try? self.fileSystem.removeItem(at: self.bodyCacheURL(for: item))
    }

    /// The throwing delete of an item's cached request body: absent is fine, a failed delete
    /// throws. Used wherever a stale body must never be sent.
    private func removeBodyCacheForNormalization(for item: TransferStoredItem) throws {
        let url = self.bodyCacheURL(for: item)
        guard self.fileSystem.fileExists(atPath: url.path) else { return }
        try self.fileSystem.removeItem(at: url)
    }

    // MARK: - segment name repair

    /// Rewrites every queued and attention item whose segment name is in the 12-hour form (see
    /// `TransferSegmentRepair`). Runs once per launch over the items the scans returned, after
    /// staged items have been recovered; an item in both `queued/` and `attention/` was never
    /// returned and is not touched.
    ///
    /// Each item is its own unit: whatever goes wrong with one is caught, counted, logged and left
    /// for the next launch, and the rest are still repaired. Nothing here can make `initialize`
    /// throw.
    private func repairTwelveHourSegmentNames(
        queued: inout [TransferStoredItem],
        attention: inout [TransferStoredItem],
        now: Date
    ) {
        for index in queued.indices {
            if let repaired = self.repairSegmentName(of: queued[index], now: now) {
                queued[index] = repaired
            }
        }
        for index in attention.indices {
            if let repaired = self.repairSegmentName(of: attention[index], now: now) {
                attention[index] = repaired
            }
        }
    }

    /// The item with its segment name rewritten in place, or `nil` when it is left as it was
    /// (nothing to repair, or the repair failed).
    ///
    /// The cached request body is deleted first, with the throwing delete: a body built under the
    /// old name must never be sent after the manifest names the new one. If that delete fails the
    /// manifest is not touched. Then the manifest is replaced atomically, so a failed write leaves
    /// the old manifest as it was, and the item stays where it is: nothing here goes through a
    /// call that changes the disk state, the attention record or the directory.
    private func repairSegmentName(of item: TransferStoredItem, now: Date) -> TransferStoredItem? {
        guard let ingest = item.manifest.observerIngest,
              case .repairable(let repair) = TransferSegmentRepair.verdict(for: ingest),
              self.fileSystem.fileExists(atPath: item.directoryURL.path)
        else {
            return nil
        }
        return self.rewriteSegmentName(of: item, to: repair.segment, form: repair.dayPeriod.rawValue, now: now)
    }

    /// The caller supplies an inspected legacy key or the pure 12-hour repair. No suspension
    /// occurs between invalidating the old request body and replacing the manifest.
    func rewriteSegmentName(of item: TransferStoredItem, to segment: String, form: String, now: Date) -> TransferStoredItem? {
        let itemID = item.manifest.itemID.uuidString
        do {
            try self.removeBodyCacheForNormalization(for: item)
        } catch {
            transferSpoolLog.error(
                "transfer segment repair cache drop failed \(itemID, privacy: .public) \(String(describing: error), privacy: .public)"
            )
            self.recordSegmentRepairFailure()
            return nil
        }
        let manifest = Self.manifest(item.manifest, rewrittenSegment: segment)
        do {
            try self.writeManifestAtomically(manifest, in: item.directoryURL)
        } catch {
            transferSpoolLog.error(
                "transfer segment repair write failed \(itemID, privacy: .public) \(String(describing: error), privacy: .public)"
            )
            self.recordSegmentRepairFailure()
            return nil
        }
        self.updateSegmentRepairTally { $0.noteRepair(form: form, at: now) }
        transferSpoolLog.notice("transfer segment name repaired \(itemID, privacy: .public)")
        return TransferStoredItem(manifest: manifest, directoryURL: item.directoryURL)
    }

    /// A staged manifest with its segment name rewritten, or `nil` when it is committed as it is.
    /// The staged directory is not written to: the manifest goes out with the commit's own move.
    private func repairedStagedManifest(
        _ manifest: TransferManifest,
        in directoryURL: URL
    ) -> (manifest: TransferManifest, dayPeriod: TransferSegmentRepair.DayPeriod)? {
        guard let ingest = manifest.observerIngest,
              case .repairable(let repair) = TransferSegmentRepair.verdict(for: ingest)
        else {
            return nil
        }
        do {
            try self.removeBodyCacheForNormalization(for: TransferStoredItem(manifest: manifest, directoryURL: directoryURL))
        } catch {
            transferSpoolLog.error(
                "transfer segment repair cache drop failed \(manifest.itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
            )
            self.recordSegmentRepairFailure()
            return nil
        }
        return (Self.manifest(manifest, rewritten: repair), repair.dayPeriod)
    }

    /// The manifest with the segment name rewritten and the name it was stored under kept. Nothing
    /// else in the manifest changes.
    private static func manifest(_ manifest: TransferManifest, rewritten repair: TransferSegmentRepair.Repair) -> TransferManifest {
        Self.manifest(manifest, rewrittenSegment: repair.segment)
    }

    private static func manifest(_ manifest: TransferManifest, rewrittenSegment segment: String) -> TransferManifest {
        var rewritten = manifest
        guard var ingest = rewritten.observerIngest else { return manifest }
        ingest.segmentRepairedFrom = ingest.segmentRepairedFrom ?? ingest.segment
        ingest.segment = segment
        rewritten.observerIngest = ingest
        return rewritten
    }

    /// The persistent tally of repairs. A missing or unreadable file reads as nothing counted.
    func segmentRepairTally() -> SegmentRepairTally {
        guard let data = try? self.fileSystem.data(contentsOf: self.segmentRepairTallyURL),
              let tally = try? Self.decoder().decode(SegmentRepairTally.self, from: data)
        else {
            return .empty
        }
        return tally
    }

    private func recordSegmentRepair(dayPeriod: TransferSegmentRepair.DayPeriod, at date: Date) {
        self.updateSegmentRepairTally { $0.noteRepair(dayPeriod: dayPeriod, at: date) }
    }

    private func recordSegmentRepairFailure() {
        self.updateSegmentRepairTally { $0.noteFailure() }
    }

    /// Read, change, write, for each event, so a count is on disk as soon as the repair or the
    /// failure it counts. A tally that cannot be written is logged and never fails the repair.
    private func updateSegmentRepairTally(_ change: (inout SegmentRepairTally) -> Void) {
        // A file that exists but cannot be read now is left alone: writing over it would replace
        // every earlier count with this one event. A file that reads but does not decode starts over.
        var tally = SegmentRepairTally.empty
        if self.fileSystem.fileExists(atPath: self.segmentRepairTallyURL.path) {
            guard let data = try? self.fileSystem.data(contentsOf: self.segmentRepairTallyURL) else {
                transferSpoolLog.error("transfer segment repair tally not read; this event is not counted")
                return
            }
            tally = (try? Self.decoder().decode(SegmentRepairTally.self, from: data)) ?? .empty
        }
        change(&tally)
        do {
            try self.fileSystem.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
            try self.fileSystem.write(try Self.encoder().encode(tally), to: self.segmentRepairTallyURL, options: .atomic)
        } catch {
            transferSpoolLog.error("transfer segment repair tally not written \(String(describing: error), privacy: .public)")
        }
    }

    private var segmentRepairTallyURL: URL {
        self.rootURL.appendingPathComponent(Self.segmentRepairTallyFilename, isDirectory: false)
    }

    /// Takes an item out of the queue for good. If its directory can't be moved now, a mark makes the next launch
    /// finish the removal instead of loading the item again. Throws, with the item untouched, only if neither works.
    func removeCommittedItem(_ item: TransferStoredItem) throws {
        do {
            try self.moveToDeleteSink(item.directoryURL)
        } catch {
            transferSpoolLog.error(
                "transfer item not moved out \(item.manifest.itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
            )
            try self.mark(item.manifest.itemID, .leftover)
        }
    }

    /// Takes out an item the owner removed. Most sources keep their own copy until the hand-over is finished, so the
    /// removal is recorded first and `isRemovedByOwner` keeps that copy from being handed over again.
    func removeForOwner(_ item: TransferStoredItem) throws {
        guard !Self.sourcesTheOwnerMayAddAgain.contains(item.manifest.sourceKey) else {
            try self.removeCommittedItem(item)
            return
        }
        let itemID = item.manifest.itemID
        let producerID = item.manifest.producerID.flatMap { $0 == itemID || self.isRemovedByOwner($0) ? nil : $0 }
        let content = item.manifest.idNamesItsContent ? Data() : try self.contentDigest(of: item.manifest) { part in
            try self.payloadURL(for: part, in: item.directoryURL)
        }
        do {
            if let producerID {
                try self.mark(producerID, .owner)
            }
            try self.mark(itemID, .owner, content: content)
        } catch {
            // The item stays, so what its source holds of it does too.
            if let producerID {
                try? self.fileSystem.removeItem(at: self.markURL(producerID, .owner))
            }
            throw error
        }
        self.moveCopiesOutNowOrAtNextLaunch(itemID)
    }

    /// Records that the owner removed an item only its source still shows, and takes out any copy of it here that
    /// never became a row: a hand-over cut short, or a queue not loaded yet.
    func removeForOwner(itemID: UUID) throws {
        try self.mark(itemID, .owner)
        self.moveCopiesOutNowOrAtNextLaunch(itemID)
    }

    private func moveCopiesOutNowOrAtNextLaunch(_ itemID: UUID) {
        do {
            try self.moveCopiesToDeleteSink(itemID)
        } catch {
            transferSpoolLog.error(
                "transfer removed item waits for the next launch \(itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
            )
        }
    }

    /// Whether the owner removed this item, by its own id or by the id its source knows it by.
    func isRemovedByOwner(_ id: UUID) -> Bool {
        self.fileSystem.fileExists(atPath: self.markURL(id, .owner).path)
    }

    /// What the owner's removal says about an item its source is handing over.
    func ownerRemoval(of manifest: TransferManifest, payloadFileURLs: [String: URL]) -> TransferOwnerRemoval {
        guard self.isRemovedByOwner(manifest.itemID) else { return .notRemoved }
        guard !manifest.idNamesItsContent else { return .removed }
        do {
            let removed = try self.fileSystem.data(contentsOf: self.markURL(manifest.itemID, .owner))
            let offered = try self.contentDigest(of: manifest) { payloadFileURLs[$0.partID] }
            return removed == offered ? .removed : .otherContentRemoved
        } catch {
            transferSpoolLog.error(
                "transfer item can't be compared with the one removed \(manifest.itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
            )
            return .unreadable
        }
    }

    /// Refuses an item the owner removed or one already here, loaded or not, before anything of it is staged.
    func requireNew(_ itemID: UUID) throws {
        guard !self.isRemovedByOwner(itemID) else { throw TransferSpoolError.removedByOwner(itemID) }
        try self.clearLeftover(itemID)
        for root in [self.queuedDirectoryURL, self.attentionDirectoryURL] {
            let url = root.appendingPathComponent(itemID.uuidString, isDirectory: true)
            guard !self.fileSystem.fileExists(atPath: url.path) else { throw TransferSpoolError.destinationAlreadyExists(url.path) }
        }
    }

    func holds(_ sourceURL: URL, asTheOnlyPartOf item: TransferStoredItem) -> Bool {
        guard item.manifest.payloadParts.count == 1,
              let held = try? self.payloadURL(for: item.manifest.payloadParts[0], in: item.directoryURL),
              let heldDigest = try? self.digest(at: held),
              let sourceDigest = try? self.digest(at: sourceURL)
        else { return false }
        return heldDigest == sourceDigest
    }

    func committedItemIDs() throws -> [UUID] {
        try [self.queuedDirectoryURL, self.attentionDirectoryURL].flatMap { directory -> [UUID] in
            guard self.fileSystem.fileExists(atPath: directory.path) else { return [] }
            return try self.fileSystem.contentsOfDirectory(at: directory).compactMap { UUID(uuidString: $0.lastPathComponent) }
        }
    }

    /// Empty when a part is gone, so an item can still be removed. A source offers only what it has just written, so an
    /// offer is never empty. Throws when a part is there and can't be read.
    private func contentDigest(
        of manifest: TransferManifest,
        url: (TransferPayloadPartDescriptor) throws -> URL?
    ) throws -> Data {
        var lines: [String] = []
        for part in manifest.payloadParts.sorted(by: { $0.partID < $1.partID }) {
            guard let url = try url(part), self.fileSystem.fileExists(atPath: url.path) else { return Data() }
            let digest = try self.digest(at: url)
            lines.append("\(part.partID) \(digest.map { String(format: "%02x", $0) }.joined())")
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    /// The originals are in the photo library or the calendar, and choosing one again makes the same id.
    private static let sourcesTheOwnerMayAddAgain: Set<String> = [
        PhotosLibraryWire.sourceKey, ScreenshotsWire.sourceKey, CalendarTransfer.sourceKey,
    ]

    private enum RemovalMark: String {
        /// The owner removed it. Kept, because a source may still hold its own copy.
        case owner
        /// The queue is done with it and its directory is still here. Gone once the directory is.
        case leftover
    }

    private var removedDirectoryURL: URL {
        self.rootURL.appendingPathComponent(Self.removedDirectoryName, isDirectory: true)
    }

    private func markURL(_ id: UUID, _ mark: RemovalMark) -> URL {
        self.removedDirectoryURL.appendingPathComponent("\(id.uuidString).\(mark.rawValue)", isDirectory: false)
    }

    private func mark(_ id: UUID, _ mark: RemovalMark, content: Data = Data()) throws {
        try self.fileSystem.createDirectory(at: self.removedDirectoryURL, withIntermediateDirectories: true)
        try self.fileSystem.write(content, to: self.markURL(id, mark), options: .atomic)
    }

    private func askedURL(_ id: UUID) -> URL {
        self.rootURL.appendingPathComponent(Self.askedDirectoryName, isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: false)
    }

    /// The owner asked to drop this and can still undo it. Not a removal: nothing is taken out, and only the
    /// next launch reads it, to finish a drop the app ended in the middle of.
    func recordAskedDrop(_ id: UUID) throws {
        let url = self.askedURL(id)
        try self.fileSystem.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try self.fileSystem.write(Data("asked".utf8), to: url, options: .atomic)
    }

    /// One that can't be deleted is emptied instead, which counts as not asked.
    func clearAskedDrop(_ id: UUID) {
        let url = self.askedURL(id)
        guard self.fileSystem.fileExists(atPath: url.path) else { return }
        do {
            try self.fileSystem.removeItem(at: url)
        } catch {
            try? self.fileSystem.write(Data(), to: url, options: [])
        }
    }

    func askedDrops() throws -> Set<UUID> {
        let directory = self.askedURL(UUID()).deletingLastPathComponent()
        guard self.fileSystem.fileExists(atPath: directory.path) else { return [] }
        return Set(try self.fileSystem.contentsOfDirectory(at: directory).compactMap { url in
            guard let size = try? self.fileSystem.byteCount(at: url), size > 0 else { return nil }
            return UUID(uuidString: url.lastPathComponent)
        })
    }

    private func moveToDeleteSink(_ directoryURL: URL) throws {
        guard self.fileSystem.fileExists(atPath: directoryURL.path) else { return }
        try self.fileSystem.createDirectory(at: self.deleteSinkDirectoryURL, withIntermediateDirectories: true)
        let sink = self.deleteSinkDirectoryURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try self.fileSystem.moveItem(at: directoryURL, to: sink)
        try? self.fileSystem.removeItem(at: sink)
    }

    private func moveCopiesToDeleteSink(_ itemID: UUID) throws {
        for directory in [self.queuedDirectoryURL, self.attentionDirectoryURL, self.stagingDirectoryURL] {
            try self.moveToDeleteSink(directory.appendingPathComponent(itemID.uuidString, isDirectory: true))
        }
    }

    /// Finishes the removals an earlier launch could not. Returns the ones whose directory still can't be moved.
    /// Throws when the marks can't be listed: loading the queue then would bring removed items back.
    private func finishRemovals() throws -> Set<UUID> {
        var waiting: Set<UUID> = []
        for url in try self.fileSystem.contentsOfDirectory(at: self.removedDirectoryURL) {
            guard let itemID = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let mark = RemovalMark(rawValue: url.pathExtension)
            else { continue }
            do {
                try self.moveCopiesToDeleteSink(itemID)
                if mark == .leftover {
                    try self.fileSystem.removeItem(at: url)
                }
            } catch {
                waiting.insert(itemID)
                transferSpoolLog.error(
                    "transfer removal still waiting \(itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
                )
            }
        }
        return waiting
    }

    /// Makes room for an item handed over again under the id of one the queue is done with.
    private func clearLeftover(_ itemID: UUID) throws {
        let url = self.markURL(itemID, .leftover)
        guard self.fileSystem.fileExists(atPath: url.path) else { return }
        try self.moveCopiesToDeleteSink(itemID)
        try self.fileSystem.removeItem(at: url)
    }

    func validatePayloads(for item: TransferStoredItem) -> String? {
        self.firstMissingRequiredPayload(in: item)
    }

    func payloadURL(for part: TransferPayloadPartDescriptor, in directoryURL: URL) throws -> URL {
        try self.validateRelativePath(part.relativePath)
        return directoryURL.appendingPathComponent(part.relativePath, isDirectory: false)
    }

    func payloadData(for part: TransferPayloadPartDescriptor, in item: TransferStoredItem) throws -> Data {
        try self.fileSystem.data(contentsOf: self.payloadURL(for: part, in: item.directoryURL))
    }

    func existingPayloadURL(for part: TransferPayloadPartDescriptor, in item: TransferStoredItem) throws -> URL? {
        let url = try self.payloadURL(for: part, in: item.directoryURL)
        guard self.fileSystem.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func payloadByteCount(for part: TransferPayloadPartDescriptor, in item: TransferStoredItem) throws -> Int {
        try self.fileSystem.byteCount(at: self.payloadURL(for: part, in: item.directoryURL))
    }

    private func ensureRootDirectories() throws {
        for url in [
            self.rootURL,
            self.stagingDirectoryURL,
            self.queuedDirectoryURL,
            self.attentionDirectoryURL,
            self.deleteSinkDirectoryURL,
            self.salvageDirectoryURL,
            self.removedDirectoryURL,
        ] {
            try self.fileSystem.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    private struct PreparedStagingDirectory {
        var directoryURL: URL
        var diagnostics: [TransferRecoveryDiagnostic]
    }

    private struct StagedRecoveryResult {
        var promoted: [TransferStoredItem]
        var attention: [TransferStoredItem]
        var diagnostics: [TransferRecoveryDiagnostic]
    }

    private func prepareStagingDirectory(for manifest: TransferManifest) throws -> PreparedStagingDirectory {
        let itemDirectory = self.stagingDirectoryURL.appendingPathComponent(manifest.itemID.uuidString, isDirectory: true)
        guard self.fileSystem.fileExists(atPath: itemDirectory.path) else {
            return PreparedStagingDirectory(directoryURL: itemDirectory, diagnostics: [])
        }
        let diagnostic = try self.salvageDirectory(
            itemDirectory,
            reason: "staging_collision",
            manifest: try? self.readManifest(in: itemDirectory)
        )
        return PreparedStagingDirectory(directoryURL: itemDirectory, diagnostics: [diagnostic])
    }

    private func recoverStagedItems(
        knownCommittedItemIDs: Set<UUID>,
        excluding conflictedItemIDs: Set<UUID>,
        now: Date
    ) throws -> StagedRecoveryResult {
        guard self.fileSystem.fileExists(atPath: self.stagingDirectoryURL.path) else {
            return StagedRecoveryResult(promoted: [], attention: [], diagnostics: [])
        }
        var promoted: [TransferStoredItem] = []
        var attention: [TransferStoredItem] = []
        var diagnostics: [TransferRecoveryDiagnostic] = []
        var committedItemIDs = knownCommittedItemIDs
        for url in try self.fileSystem.contentsOfDirectory(at: self.stagingDirectoryURL) {
            if let itemID = UUID(uuidString: url.lastPathComponent), conflictedItemIDs.contains(itemID) {
                continue
            }
            let manifest: TransferManifest
            do {
                manifest = try self.readManifest(in: url).validatedForScan(expectedDiskState: .queued)
                let item = TransferStoredItem(manifest: manifest, directoryURL: url)
                if self.firstMissingDeclaredPayload(in: item) != nil {
                    if manifest.endpoint.destinationKind == .glow {
                        // Its source still has the whole glow, and hands it over again.
                        self.discardStagedGlow(item)
                        continue
                    }
                    diagnostics.append(try self.salvageDirectory(url, reason: "incomplete_staging", manifest: manifest))
                    continue
                }
            } catch {
                diagnostics.append(try self.salvageDirectory(url, reason: "incomplete_staging", manifest: nil))
                continue
            }
            let destinationURL = self.queuedDirectoryURL.appendingPathComponent(manifest.itemID.uuidString, isDirectory: true)
            let attentionURL = self.attentionDirectoryURL.appendingPathComponent(manifest.itemID.uuidString, isDirectory: true)
            if committedItemIDs.contains(manifest.itemID)
                || self.fileSystem.fileExists(atPath: destinationURL.path)
                || self.fileSystem.fileExists(atPath: attentionURL.path) {
                diagnostics.append(try self.salvageDirectory(url, reason: "committed_twin_exists", manifest: manifest))
                continue
            }
            let stagedItem = TransferStoredItem(manifest: manifest, directoryURL: url)
            let normalized: TransferManifest
            do {
                normalized = try self.normalizeObserverIngestManifest(manifest, in: url)
            } catch {
                let detail = AppStrings.ios_transfer_detail3("\(String(describing: error))")
                transferSpoolLog.error(
                    "transfer staged normalization failed \(manifest.itemID.uuidString, privacy: .public) \(String(describing: error), privacy: .public)"
                )
                let moved = try self.moveQueuedItemToAttention(
                    stagedItem,
                    reason: "v3_normalization_failed",
                    detail: detail,
                    now: now
                )
                attention.append(moved)
                committedItemIDs.insert(moved.manifest.itemID)
                diagnostics.append(TransferRecoveryDiagnostic(
                    source: manifest.sourceKey,
                    itemID: manifest.itemID,
                    previousState: .staged,
                    nextState: .attention,
                    outcome: .needsAttention,
                    detail: detail
                ))
                continue
            }
            let item = try self.moveStagedItemToQueued(
                sourceURL: url,
                destinationURL: destinationURL,
                manifest: normalized
            )
            committedItemIDs.insert(item.manifest.itemID)
            promoted.append(item)
        }
        return StagedRecoveryResult(promoted: promoted, attention: attention, diagnostics: diagnostics)
    }

    private func moveStagedItemToQueued(
        sourceURL: URL,
        destinationURL: URL,
        manifest: TransferManifest
    ) throws -> TransferStoredItem {
        var manifest = manifest.replacingDiskState(.queued)
        manifest.attention = nil
        try self.fileSystem.moveItem(at: sourceURL, to: destinationURL)
        try self.writeManifestAtomically(manifest, in: destinationURL)
        return TransferStoredItem(manifest: manifest, directoryURL: destinationURL)
    }

    private func salvageDirectory(
        _ sourceURL: URL,
        reason: String,
        manifest: TransferManifest?
    ) throws -> TransferRecoveryDiagnostic {
        let destinationURL = self.salvageDirectoryURL
            .appendingPathComponent(reason, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(sourceURL.lastPathComponent, isDirectory: true)
        try self.fileSystem.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try self.fileSystem.moveItem(at: sourceURL, to: destinationURL)
        return TransferRecoveryDiagnostic(
            source: manifest?.sourceKey ?? "spool",
            itemID: manifest?.itemID ?? UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
            previousState: .staged,
            nextState: .salvaged,
            outcome: .salvaged,
            detail: reason
        )
    }

    private func manifestByApplyingByteCounts(
        _ manifest: TransferManifest,
        byteCountsByPartID: [String: Int]
    ) -> TransferManifest {
        var updated = manifest
        updated.payloadParts = manifest.payloadParts.map { part in
            var updatedPart = part
            updatedPart.byteCount = byteCountsByPartID[part.partID]
            return updatedPart
        }
        return updated
    }

    private func scan(state: TransferDiskState, excluding conflictedItemIDs: Set<UUID>) throws -> [TransferStoredItem] {
        let directory = state == .queued ? self.queuedDirectoryURL : self.attentionDirectoryURL
        guard self.fileSystem.fileExists(atPath: directory.path) else { return [] }
        var items: [TransferStoredItem] = []
        for url in try self.fileSystem.contentsOfDirectory(at: directory) {
            if let itemID = UUID(uuidString: url.lastPathComponent), conflictedItemIDs.contains(itemID) {
                continue
            }
            guard var manifest = try? self.readManifest(in: url).validatedForScan(expectedDiskState: state) else { continue }
            if manifest.diskState != state {
                manifest = manifest.replacingDiskState(state)
                if state == .queued {
                    manifest.attention = nil
                }
                try self.writeManifestAtomically(manifest, in: url)
            }
            items.append(TransferStoredItem(manifest: manifest, directoryURL: url))
        }
        return items.sorted {
            if $0.manifest.createdAt == $1.manifest.createdAt {
                return $0.manifest.itemID.uuidString < $1.manifest.itemID.uuidString
            }
            return $0.manifest.createdAt < $1.manifest.createdAt
        }
    }

    private func normalizePersistedObserverIngestItems(
        state: TransferDiskState,
        excluding conflictedItemIDs: Set<UUID>,
        now: Date
    ) throws -> [TransferRecoveryDiagnostic] {
        let directory = state == .queued ? self.queuedDirectoryURL : self.attentionDirectoryURL
        guard self.fileSystem.fileExists(atPath: directory.path) else { return [] }

        var diagnostics: [TransferRecoveryDiagnostic] = []
        for url in try self.fileSystem.contentsOfDirectory(at: directory) {
            guard let itemID = UUID(uuidString: url.lastPathComponent), !conflictedItemIDs.contains(itemID),
                  let manifest = try? self.readManifest(in: url).validatedForScan(expectedDiskState: state),
                  self.isPredecessorObserverIngestManifest(manifest)
            else {
                continue
            }

            let item = TransferStoredItem(manifest: manifest, directoryURL: url)
            do {
                _ = try self.normalizeObserverIngestManifest(manifest, in: url)
            } catch {
                let detail = AppStrings.ios_transfer_detail3("\(String(describing: error))")
                if state == .queued {
                    _ = try self.moveQueuedItemToAttention(
                        item,
                        reason: "v3_normalization_failed",
                        detail: detail,
                        now: now
                    )
                }
                diagnostics.append(TransferRecoveryDiagnostic(
                    source: manifest.sourceKey,
                    itemID: manifest.itemID,
                    previousState: state == .queued ? .queued : .attention,
                    nextState: .attention,
                    outcome: .needsAttention,
                    detail: detail
                ))
            }
        }
        return diagnostics
    }

    private func conflictedItemIDs() -> Set<UUID> {
        let queued = self.itemIDs(in: self.queuedDirectoryURL)
        let attention = self.itemIDs(in: self.attentionDirectoryURL)
        return queued.intersection(attention)
    }

    private func itemIDs(in directoryURL: URL) -> Set<UUID> {
        guard let children = try? self.fileSystem.contentsOfDirectory(at: directoryURL) else {
            return []
        }
        return Set(children.compactMap { UUID(uuidString: $0.lastPathComponent) })
    }

    private func firstMissingDeclaredPayload(in item: TransferStoredItem) -> String? {
        for part in item.manifest.payloadParts {
            guard let url = try? self.payloadURL(for: part, in: item.directoryURL),
                  self.fileSystem.fileExists(atPath: url.path)
            else {
                return part.filename
            }
        }
        return nil
    }

    private func firstMissingRequiredPayload(in item: TransferStoredItem) -> String? {
        for part in item.manifest.payloadParts where part.requiredForDispatch {
            guard let url = try? self.payloadURL(for: part, in: item.directoryURL),
                  self.fileSystem.fileExists(atPath: url.path)
            else {
                return part.filename
            }
        }
        return nil
    }

    private func itemSort(_ lhs: TransferStoredItem, _ rhs: TransferStoredItem) -> Bool {
        if lhs.manifest.createdAt == rhs.manifest.createdAt {
            return lhs.manifest.itemID.uuidString < rhs.manifest.itemID.uuidString
        }
        return lhs.manifest.createdAt < rhs.manifest.createdAt
    }

    private func hasSalvageItem(named name: String) throws -> Bool {
        guard self.fileSystem.fileExists(atPath: self.salvageDirectoryURL.path) else { return false }
        for reason in try self.fileSystem.contentsOfDirectory(at: self.salvageDirectoryURL) {
            for recovery in try self.fileSystem.contentsOfDirectory(at: reason) {
                let candidate = recovery.appendingPathComponent(name, isDirectory: true)
                if self.fileSystem.fileExists(atPath: candidate.path) {
                    return true
                }
            }
        }
        return false
    }

    private func verifyCommittedCandidate(
        at directoryURL: URL,
        ownedVerdict: TransferOwnershipVerdict,
        expectedManifest: TransferManifest,
        expectedPayloadSourceURLs: [String: URL]
    ) -> TransferOwnershipVerdict {
        let candidate: TransferManifest
        do {
            candidate = try self.readManifest(in: directoryURL).validatedForScan()
        } catch {
            return .conflict(.manifestUndecodable)
        }
        guard candidate.itemID == expectedManifest.itemID,
              candidate.source == expectedManifest.source,
              self.manifestsMatchForOwnership(candidate, expectedManifest)
        else {
            return .conflict(.manifestMismatch)
        }
        for part in candidate.payloadParts {
            let payloadURL: URL
            do {
                payloadURL = try self.payloadURL(for: part, in: directoryURL)
                guard self.fileSystem.fileExists(atPath: payloadURL.path),
                      let expectedByteCount = part.byteCount,
                      try self.fileSystem.byteCount(at: payloadURL) == expectedByteCount
                else {
                    return .conflict(.payloadMismatch)
                }
            } catch {
                return .conflict(.payloadUnreadable)
            }
            if let sourceURL = expectedPayloadSourceURLs[part.partID] {
                do {
                    guard try self.digest(at: sourceURL) == self.digest(at: payloadURL) else {
                        return .conflict(.payloadMismatch)
                    }
                } catch {
                    return .conflict(.payloadUnreadable)
                }
            }
        }
        return ownedVerdict
    }

    private func manifestsMatchForOwnership(_ candidate: TransferManifest, _ expected: TransferManifest) -> Bool {
        do {
            let normalizedCandidate = self.normalizedForOwnershipComparison(
                try Self.decoder().decode(TransferManifest.self, from: Self.encoder().encode(candidate))
            )
            let normalizedExpected = self.normalizedForOwnershipComparison(
                try Self.decoder().decode(TransferManifest.self, from: Self.encoder().encode(expected))
            )
            return try Self.encoder().encode(normalizedCandidate) == Self.encoder().encode(normalizedExpected)
        } catch {
            return false
        }
    }

    func normalizedForOwnershipComparison(_ manifest: TransferManifest) -> TransferManifest {
        var normalized = manifest
        normalized.diskState = .queued
        normalized.nextAttemptAt = nil
        normalized.attention = nil
        normalized.saveThenStart = nil
        normalized.appVersion = nil
        normalized.retryCount = 0
        normalized.lastRetriedAt = nil
        normalized.payloadParts = normalized.payloadParts.map { part in
            var part = part
            part.byteCount = nil
            return part
        }
        // A rewritten segment name is compared by the name it was stored under, so a producer's
        // copy that still carries the old name is still the same item. Applied to both sides.
        if var ingest = normalized.observerIngest {
            if let original = ingest.segmentRepairedFrom {
                ingest.segment = original
                ingest.segmentRepairedFrom = nil
            }
            // Optional unmodified original digest added post-upgrade must not conflict with a
            // pre-upgrade spooled manifest for the same asset.
            if var photo = ingest.photo {
                photo.senderOriginalSHA256 = nil
                ingest.photo = photo
            }
            normalized.observerIngest = ingest
        }
        return normalized
    }

    func sha256Hex(at url: URL) async throws -> String {
        var hasher = SHA256()
        try await self.fileSystem.readForHash(at: url, chunkSize: 64 * 1024) { data in
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func digest(at url: URL) throws -> SHA256.Digest {
        var hasher = SHA256()
        try self.fileSystem.readChunks(at: url, chunkSize: 64 * 1024) { data in
            hasher.update(data: data)
        }
        return hasher.finalize()
    }

    private nonisolated static let devicesIngestPath = "/app/devices/ingest"

    private func isPredecessorObserverIngestManifest(_ manifest: TransferManifest) -> Bool {
        guard let ingest = manifest.observerIngest else { return false }
        return manifest.endpoint.destinationKind == .observerIngest
            && ingest.ingestProtocolVersion != 3
    }

    private func normalizeObserverIngestManifest(
        _ manifest: TransferManifest,
        in directoryURL: URL
    ) throws -> TransferManifest {
        guard self.isPredecessorObserverIngestManifest(manifest) else { return manifest }
        guard var ingest = manifest.observerIngest else { return manifest }

        let item = TransferStoredItem(manifest: manifest, directoryURL: directoryURL)
        try self.removeBodyCacheForNormalization(for: item)

        ingest.ingestProtocolVersion = 3
        var normalized = manifest
        normalized.endpoint.path = Self.devicesIngestPath
        normalized.observerIngest = ingest
        try self.writeManifestAtomically(normalized, in: directoryURL)
        return normalized
    }

    func readManifest(in directoryURL: URL) throws -> TransferManifest {
        try Self.decoder().decode(
            TransferManifest.self,
            from: self.fileSystem.data(contentsOf: self.manifestURL(in: directoryURL))
        )
    }

    private func manifestURL(in directoryURL: URL) -> URL {
        directoryURL.appendingPathComponent(Self.manifestFilename, isDirectory: false)
    }

    private func validateRelativePath(_ relativePath: String) throws {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else {
            throw TransferManifestError.invalidRelativePath(relativePath)
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw TransferManifestError.invalidRelativePath(relativePath)
        }
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
