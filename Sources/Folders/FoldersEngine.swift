// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import Observation
import SolstonePhotosCore

nonisolated private let foldersEngineLog = Logger(subsystem: "app.solstone.swift", category: "folders")

/// Pending inline prompt shown on the folders list when picking a folder triggers
/// an overlap warning, already-added notice, or OS/provider refusal.
nonisolated enum FoldersPickerNotice: Equatable, Sendable {
    case alreadyAdded(folderID: String, name: String)
    case overlap(probe: FolderProbeResult, target: FolderOverlapTarget)
    case refusedLocal
    case refusedProvider
}

/// Home tile summary derived from all configured folders using worst-signal-wins rollup.
nonisolated struct FoldersTileRollup: Equatable, Sendable {
    var state: SourceState
    var subtext: String?
    var showsSubtext: Bool
}

/// Multi-folder source engine for iPhone and iPad.
/// All filesystem walks, file hashing, and reads execute off `@MainActor`.
@MainActor
@Observable
final class FoldersEngine {
    let store: FoldersStore
    private let fileSystem: any FolderFileSystem
    private let transport: any FoldersTransport
    private let clock: any FolderClock
    private let intake: SourceIntakeStore?
    private let obsidianVaultProvider: @MainActor () -> (canonicalPath: String, name: String)?
    private let deviceNameProvider: @MainActor () -> String
    private let deviceKind: String

    private var pairingGeneration: UInt64 = 0
    var isPairedProvider: @MainActor () -> Bool = { false }
    var isConnectedProvider: @MainActor () -> Bool = { true }
    /// Notified on the main actor after each uploaded folder segment settles so background
    /// progress observers advance monotonically during multi-segment folder drains.
    @ObservationIgnored var onProgressChanged: (@MainActor () -> Void)? = nil

    /// Monotonic counter incremented on every state mutation so SwiftUI views observe all changes.
    private(set) var revision: UInt64 = 0
    private(set) var supported: FolderSupportedList = .default
    private(set) var facets: [FolderFacet] = []
    private(set) var facetsAvailability: FolderFacetsAvailability = .unpaired
    /// `nil` = unknown (not yet fetched / offline), `true` = listed, `false` = journal lacks `"folder"` capability.
    private(set) var capabilityListed: Bool? = nil
    /// `nil` = unknown (not yet fetched / offline), `true` = listed, `false` = journal lacks `"folder_photos"` capability.
    private(set) var folderPhotosCapabilityListed: Bool? = nil
    private(set) var isChecking: Bool = false
    private var previewRequests: [String: UUID] = [:]

    func isLoadingPreview(for folderID: String) -> Bool {
        self.previewRequests[folderID] != nil
    }

    private(set) var previewsByFolderID: [String: FolderPreviewSummary] = [:]
    private(set) var pickerNotice: FoldersPickerNotice? = nil
    private(set) var inFlightCount: Int = 0
    /// Diagnostic count of evicted iCloud placeholders skipped on the most recent walk.
    private(set) var lastPlaceholdersSkipped: Int = 0
    /// Shared I/O counters for bounded header reads vs post-selection full reads.
    let photoIOCounters = FolderPhotoIOCounters()

    private var photoStates: [String: FolderPhotoSyncState] = [:]
    private var photoSyncTasks: [String: Task<Void, Never>] = [:]
    private var activePhotoSyncTokens: [String: UUID] = [:]
    private var pendingPhotoTurnOffTask: Task<Void, Never>? = nil
    private var photoStateEpoch: [String: UInt64] = [:]
    private var photoConfigGen: [String: UInt64] = [:]

    private func bumpPhotoStateEpoch(for folderID: String) {
        self.photoStateEpoch[folderID, default: 0] &+= 1
    }

    private func bumpPhotoConfigGen(for folderID: String) {
        self.photoConfigGen[folderID, default: 0] &+= 1
    }

    private var isScanning = false
    private var scanRequestedAgain = false
    private var isDraining = false
    private var drainRequestedAgain = false
    /// Waits, without a timer, for what an upload refused after iOS had called time needs.
    private var allowedAgainTask: Task<Void, Never>?
    private var appIsActive = false
    private var activeLoopTask: Task<Void, Never>? = nil
    private var lastScanDuration: TimeInterval = 0
    /// No iCloud downloads before this time, after one failed.
    private var cloudFetchPausedUntil = Date.distantPast
    /// Files whose download failed, keyed `<folder id>/<relative path>`, set aside until the date.
    private var cloudFileSetAside: [String: Date] = [:]
    /// The last walk's error code per folder id, nil once a walk succeeds. For the diagnostics export.
    @ObservationIgnored private var walkErrors: [String: String] = [:]
    /// Consecutive transient root-walk failures per folder id; escalates on strike 2.
    @ObservationIgnored private var transientWalkFailureCount: [String: Int] = [:]

    nonisolated private enum OffMainWalkFailure: Sendable {
        case bookmarkInvalid
        case providerRefused
        case unreadable
    }

    nonisolated private enum OffMainWalkOutcome: Sendable {
        case succeeded
        case cancelled
        case failed(OffMainWalkFailure)
    }

    /// What the export says about each folder that needs attention. Folder ids, never names.
    var diagnosticLines: [String] {
        SourceDiagnosticLines.folders(
            self.store.ledger.folders.compactMap { folder in
                folder.attention.map { (id: folder.id, attention: $0, lastCheckedMs: folder.lastCheckedMs, walkError: self.walkErrors[folder.id]) }
            }
        )
    }
    /// Pause after a failed iCloud download; overridable in tests.
    var cloudFetchBackoffSeconds: TimeInterval = FolderConstants.cloudDownloadBackoffSeconds
    /// The check started right after confirming a folder with iCloud files to download (awaitable in tests).
    private(set) var cloudKickTask: Task<Void, Never>? = nil
    /// Most recent removal of local iCloud copies the journal already has (awaitable in tests).
    private(set) var cloudReleaseTask: Task<Void, Never>? = nil
    /// Foreground poll cadence (seconds); overridable in tests.
    var activePollIntervalSeconds: TimeInterval = 60

    init(
        store: FoldersStore,
        fileSystem: any FolderFileSystem = LiveFolderFileSystem(),
        transport: any FoldersTransport,
        clock: any FolderClock = SystemFolderClock(),
        intake: SourceIntakeStore? = nil,
        obsidianVaultProvider: @escaping @MainActor () -> (canonicalPath: String, name: String)? = { nil },
        deviceNameProvider: @escaping @MainActor () -> String = { "iPhone" },
        deviceKind: String = "iphone"
    ) {
        self.store = store
        self.fileSystem = fileSystem
        self.transport = transport
        self.clock = clock
        self.intake = intake
        self.obsidianVaultProvider = obsidianVaultProvider
        self.deviceNameProvider = deviceNameProvider
        self.deviceKind = deviceKind
        for index in store.ledger.folders.indices {
            store.ledger.folders[index].applyKindChoices()
            if store.ledger.folders[index].sharedPhotoPathActive {
                store.ledger.folders[index].downgradePendingPhotoContentToMetadataOnly()
            }
        }
    }

    var folders: [FolderRecord] {
        _ = self.revision
        return self.store.ledger.folders
    }

    func folder(id: String) -> FolderRecord? {
        _ = self.revision
        return self.store.ledger.folders.first { $0.id == id }
    }

    // MARK: - View-Facing Folder-Photo Accessors & Sync Actions

    func photoStatus(for id: String) -> FolderPhotoStatusSummary? {
        _ = self.revision
        return self.photoStates[id]?.statusSummary
    }

    func hasHeldOutPhotoHistory(for id: String) -> Bool {
        _ = self.revision
        return self.ensurePhotoStateLoaded(folderID: id)?.hasHeldOutPhotoHistory ?? false
    }

    func olderPhotoHistoryScanned(for id: String) -> Bool {
        _ = self.revision
        return self.ensurePhotoStateLoaded(folderID: id)?.olderPhotoHistoryScanned ?? false
    }

    func recognizedExport(for id: String) -> RecognizedExportHint? {
        _ = self.revision
        return self.photoStates[id]?.lastStatus?.recognizedExport
            ?? self.ensurePhotoStateLoaded(folderID: id)?.recognizedExport
    }

    func suggestedPhotoInterpretation(name: String) -> FolderPhotoInterpretation {
        FolderPhotoWire.suggestedInterpretation(forFolderName: name)
    }

    func controlsPolicy(for folder: FolderRecord, isSetup: Bool) -> FolderPhotoControlsPolicy {
        _ = self.revision
        return FolderPhotoControlsPolicy(
            folderID: folder.id,
            folderPhotosCapabilityListed: self.folderPhotosCapabilityListed,
            isSetup: isSetup,
            kindsPhotosEnabled: folder.kinds.photos,
            photoPathOptedIn: folder.photoPathOptedIn,
            photoHistoryOptedIn: folder.photoHistoryOptedIn,
            hasHeldOutPhotoHistory: self.hasHeldOutPhotoHistory(for: folder.id),
            olderPhotoHistoryScanned: self.olderPhotoHistoryScanned(for: folder.id),
            photoStatus: self.photoStatus(for: folder.id)
        )
    }

    /// Opt an existing or setting-up folder into or out of the shared journal-guided photo path.
    /// Existing folders opting in with `includeHistory == false` hold out all pre-existing files
    /// (for future arrivals only) and downgrade any unsent queued photo content events to metadata-only.
    func setPhotoPath(id: String, enabled: Bool, includeHistory: Bool = false) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == id }) else { return }
        self.bumpPhotoStateEpoch(for: id)
        if enabled {
            self.store.ledger.folders[idx].photoPathOptedIn = true
            self.store.ledger.folders[idx].downgradePendingPhotoContentToMetadataOnly()
            self.store.ledger.pendingPhotoTurnOffs.remove(id)
            var state = self.ensurePhotoStateLoaded(folderID: id) ?? FolderPhotoSyncState()
            let isConfigured = self.store.ledger.folders[idx].mode == .on || self.store.ledger.folders[idx].mode == .paused
            if isConfigured && !includeHistory {
                let existing: [(relPath: String, inode: FolderPhotoInode?)] = self.store.ledger.folders[idx].files.values.map { tracked in
                    let ino = tracked.identity.flatMap { ident -> FolderPhotoInode? in
                        guard let dev = ident.device, let inode = ident.inode else { return nil }
                        return FolderPhotoInode(device: dev, inode: inode)
                    }
                    return (tracked.relPath, ino)
                }
                state.optInExistingFolder(existing: existing)
                state.markExplicitActivation()
                self.store.ledger.folders[idx].photoHistoryOptedIn = false
            } else {
                state.prepareNewFolderSetup()
                if isConfigured {
                    state.markExplicitActivation()
                }
                self.store.ledger.folders[idx].photoHistoryOptedIn = false
            }
            self.photoStates[id] = state
            self.store.savePhotoSyncState(state, folderID: id)
            self.previewsByFolderID.removeValue(forKey: id)
            self.store.save()
            self.bump()
            if isConfigured {
                self.scheduleFolderPhotoSync(folderID: id)
            }
        } else {
            self.store.ledger.folders[idx].photoPathOptedIn = false
            self.store.ledger.folders[idx].photoHistoryOptedIn = false
            self.store.ledger.pendingPhotoTurnOffs.insert(id)
            self.photoStates.removeValue(forKey: id)
            self.store.deletePhotoSyncState(folderID: id)
            self.previewsByFolderID.removeValue(forKey: id)
            self.store.save()
            self.bump()
            self.schedulePendingPhotoTurnOffFlush()
        }
    }

    func setPhotoInterpretation(id: String, interpretation: FolderPhotoInterpretation) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == id }) else { return }
        guard self.store.ledger.folders[idx].photoInterpretation != interpretation else { return }
        self.store.ledger.folders[idx].photoInterpretation = interpretation
        self.bumpPhotoConfigGen(for: id)
        if self.store.ledger.folders[idx].photoPathOptedIn,
           var state = self.ensurePhotoStateLoaded(folderID: id)
        {
            state.markPostSetupInterpretationDirty()
            self.photoStates[id] = state
            self.store.savePhotoSyncState(state, folderID: id)
        }
        self.store.save()
        self.bump()
        let mode = self.store.ledger.folders[idx].mode
        if self.store.ledger.folders[idx].sharedPhotoPathActive && (mode == .on || mode == .paused) {
            self.scheduleFolderPhotoSync(folderID: id)
        }
    }

    func setKeepOriginals(id: String, enabled: Bool) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == id }) else { return }
        guard self.store.ledger.folders[idx].keepOriginals != enabled else { return }
        self.store.ledger.folders[idx].keepOriginals = enabled
        self.bumpPhotoConfigGen(for: id)
        if self.store.ledger.folders[idx].photoPathOptedIn,
           var state = self.ensurePhotoStateLoaded(folderID: id)
        {
            state.markPostSetupKeepOriginalsDirty()
            self.photoStates[id] = state
            self.store.savePhotoSyncState(state, folderID: id)
        }
        self.store.save()
        self.bump()
        let mode = self.store.ledger.folders[idx].mode
        if self.store.ledger.folders[idx].sharedPhotoPathActive && (mode == .on || mode == .paused) {
            self.scheduleFolderPhotoSync(folderID: id)
        }
    }

    /// Clears held-out pre-opt-in exclusions on an existing opted-in folder and triggers a
    /// metadata-only full scan while keeping `chosen_range = "none"` so the journal computes
    /// history estimates for the owner's explicit review without sending older photo pixels.
    func scanOlderPhotoHistory(id: String) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == id }),
              self.store.ledger.folders[idx].photoPathOptedIn,
              var state = self.ensurePhotoStateLoaded(folderID: id)
        else { return }
        self.bumpPhotoConfigGen(for: id)
        state.scanOlderPhotoHistory()
        self.photoStates[id] = state
        self.store.savePhotoSyncState(state, folderID: id)
        self.bump()
        let mode = self.store.ledger.folders[idx].mode
        if self.store.ledger.folders[idx].sharedPhotoPathActive && (mode == .on || mode == .paused) {
            self.scheduleFolderPhotoSync(folderID: id)
        }
    }

    /// Programmatic range unlock retained for integration tests; native views use
    /// `scanOlderPhotoHistory(id:)` + the journal's estimate review.
    func includePhotoHistory(id: String, range: PhotoRangeSpec) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == id }),
              self.store.ledger.folders[idx].photoPathOptedIn,
              var state = self.ensurePhotoStateLoaded(folderID: id)
        else { return }
        self.bumpPhotoConfigGen(for: id)
        state.unlockHistory(range: range)
        self.photoStates[id] = state
        self.store.savePhotoSyncState(state, folderID: id)
        self.bump()
        let mode = self.store.ledger.folders[idx].mode
        if self.store.ledger.folders[idx].sharedPhotoPathActive && (mode == .on || mode == .paused) {
            self.scheduleFolderPhotoSync(folderID: id)
        }
    }

    /// Awaits any background tasks spawned by sync folder-photo actions (for deterministic tests).
    func awaitPhotoSyncTasks() async {
        if let turnOffTask = self.pendingPhotoTurnOffTask {
            await turnOffTask.value
        }
        let tasks = Array(self.photoSyncTasks.values)
        for task in tasks {
            await task.value
        }
    }

    var isPaired: Bool { self.isPairedProvider() }
    var isConnected: Bool { self.isConnectedProvider() }

    var wantsBackgroundRefresh: Bool {
        self.store.ledger.folders.contains { $0.mode == .on || $0.mode == .paused || ($0.canDeliver && !$0.pending.isEmpty) }
    }

    /// Pending events waiting to reach the journal across active (`on`) folders.
    var waitingCount: Int {
        _ = self.revision
        return self.store.ledger.folders
            .filter(\.canDeliver)
            .reduce(0) { $0 + $1.pending.count }
    }

    /// Pending events currently blocked by missing journal capability or folder attention faults.
    var unsendableCount: Int {
        _ = self.revision
        let capabilityBlocked = self.capabilityListed == false
        return self.store.ledger.folders
            .filter(\.canDeliver)
            .reduce(0) { acc, folder in
                if capabilityBlocked || folder.attention != nil {
                    return acc + folder.pending.count
                }
                return acc
            }
    }

    /// Pending content bytes waiting to upload across deliverable folders that are not blocked by
    /// capability or attention faults. Excludes `.metadata`-only and `.removed` events whose file
    /// bytes are not uploaded.
    var sendableWaitingBytes: Int64 {
        _ = self.revision
        guard self.capabilityListed != false else { return 0 }
        return self.store.ledger.folders
            .filter { $0.canDeliver && $0.attention == nil }
            .reduce(Int64(0)) { total, folder in
                let folderBytes = folder.pending.reduce(Int64(0)) { acc, event in
                    guard event.verb != .removed, event.delivery == .content else { return acc }
                    return acc &+ Int64(clamping: event.metadata.sizeBytes)
                }
                return total &+ folderBytes
            }
    }

    /// Worst-signal-wins rollup for the single `folders` Home tile.
    func tileRollup() -> FoldersTileRollup {
        _ = self.revision
        return Self.computeTileRollup(
            folders: self.store.ledger.folders,
            isPaired: self.isPaired,
            capabilityListed: self.capabilityListed
        )
    }

    nonisolated static func computeTileRollup(
        folders: [FolderRecord],
        isPaired: Bool,
        capabilityListed: Bool?
    ) -> FoldersTileRollup {
        guard !folders.isEmpty else {
            return FoldersTileRollup(state: .readyToSetUp, subtext: nil, showsSubtext: false)
        }

        // 1. needs attention (only for non-off folders)
        let attentionFolders = folders.filter { $0.mode != .off && $0.attention != nil }
        if !attentionFolders.isEmpty {
            let sub = attentionFolders.count == 1
                ? FoldersVocabulary.attentionTile(folder: attentionFolders[0].name)
                : FoldersVocabulary.needAttentionMany(attentionFolders.count)
            return FoldersTileRollup(state: .needsAttention, subtext: sub, showsSubtext: true)
        }

        // 2. setting up
        if let setupFolder = folders.first(where: { $0.mode == .settingUp }) {
            return FoldersTileRollup(
                state: .enrolling,
                subtext: FoldersVocabulary.finishSetup(folder: setupFolder.name),
                showsSubtext: true
            )
        }

        // 3. on
        let onFolders = folders.filter { $0.mode == .on }
        let pausedFolders = folders.filter { $0.mode == .paused }
        if !onFolders.isEmpty {
            if !isPaired {
                return FoldersTileRollup(state: .active, subtext: FoldersVocabulary.unpaired, showsSubtext: true)
            }
            if capabilityListed == false {
                return FoldersTileRollup(state: .active, subtext: FoldersVocabulary.journalUpdate, showsSubtext: true)
            }
            if let backfilling = onFolders.first(where: { $0.backfillTotal > 0 && $0.backfillDone < $0.backfillTotal }) {
                return FoldersTileRollup(
                    state: .active,
                    subtext: FoldersVocabulary.tileProgress(
                        folder: backfilling.name,
                        done: backfilling.backfillDone,
                        total: backfilling.backfillTotal
                    ),
                    showsSubtext: true
                )
            }
            let totalWaiting = onFolders.reduce(0) { $0 + $1.pending.count }
            if totalWaiting > 0 {
                let sub = onFolders.count == 1
                    ? FoldersVocabulary.waitingFolder(onFolders[0].name, count: totalWaiting)
                    : FoldersVocabulary.waiting(totalWaiting)
                return FoldersTileRollup(state: .active, subtext: sub, showsSubtext: true)
            }
            if !pausedFolders.isEmpty {
                return FoldersTileRollup(
                    state: .active,
                    subtext: FoldersVocabulary.splitCounts(on: onFolders.count, paused: pausedFolders.count),
                    showsSubtext: true
                )
            }
            let steadySub: String
            switch onFolders.count {
            case 1:
                steadySub = onFolders[0].name
            case 2:
                steadySub = FoldersVocabulary.twoFolders(onFolders[0].name, onFolders[1].name)
            default:
                steadySub = FoldersVocabulary.manyFolders(onFolders.count)
            }
            return FoldersTileRollup(state: .active, subtext: steadySub, showsSubtext: true)
        }

        // 4. paused
        if !pausedFolders.isEmpty {
            return FoldersTileRollup(state: .paused, subtext: FoldersVocabulary.pausedFolder, showsSubtext: true)
        }

        // 5. all off
        return FoldersTileRollup(state: .off, subtext: FoldersVocabulary.offReason, showsSubtext: true)
    }

    /// Build per-folder source declarations for `PUT /app/network/api/clients/self/sources`
    /// respecting the 64-entry wire limit and severity-first ordering.
    func sourceDeclarations(nonFolderCount: Int) -> [SourceDeclaration] {
        _ = self.revision
        return Self.buildSourceDeclarations(
            folders: self.store.ledger.folders,
            capabilityListed: self.capabilityListed,
            nonFolderCount: nonFolderCount
        )
    }

    nonisolated static func buildSourceDeclarations(
        folders: [FolderRecord],
        capabilityListed: Bool?,
        nonFolderCount: Int
    ) -> [SourceDeclaration] {
        guard capabilityListed != false else { return [] }
        let slots = max(0, 64 - nonFolderCount)
        guard slots > 0 else { return [] }

        struct Ranked {
            var priority: Int
            var id: String
            var state: String
        }

        var seen = Set<String>()
        var candidates: [Ranked] = []
        for folder in folders {
            guard folder.mode == .on || folder.mode == .paused else { continue }
            guard !folder.id.isEmpty, seen.insert(folder.id).inserted else { continue }
            if folder.attention != nil {
                candidates.append(Ranked(priority: 1, id: folder.id, state: "needs_attention"))
            } else if folder.mode == .paused {
                candidates.append(Ranked(priority: 2, id: folder.id, state: "paused"))
            } else {
                candidates.append(Ranked(priority: 3, id: folder.id, state: "on"))
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
        }
        return candidates.prefix(slots).map {
            SourceDeclaration(source: FolderConstants.wireSource, state: $0.state, detail: $0.id)
        }
    }

    /// Canonical state word for a single folder row/detail view.
    nonisolated static func stateForFolder(_ folder: FolderRecord) -> SourceState {
        if folder.mode != .off && folder.attention != nil {
            return .needsAttention
        }
        switch folder.mode {
        case .settingUp: return .enrolling
        case .on: return .active
        case .paused: return .paused
        case .off: return .off
        }
    }

    // MARK: - Picking & Lifecycle

    func clearPickerNotice() {
        self.pickerNotice = nil
        self.bump()
    }

    /// Validate a picked folder URL off-main-actor; returns the new folder ID if immediately ready,
    /// or populates `pickerNotice` on already-added, overlap, or refusal.
    func handlePickedFolder(url: URL) async -> String? {
        self.pickerNotice = nil
        let fs = self.fileSystem
        let probeResult: Result<FolderProbeResult, Error> = await Task.detached(priority: .userInitiated) {
            Result { try fs.probePickedFolder(url: url) }
        }.value

        switch probeResult {
        case .failure(let error):
            if let walkErr = error as? FolderWalkError, walkErr == .refusedProvider {
                self.pickerNotice = .refusedProvider
            } else {
                self.pickerNotice = .refusedLocal
            }
            self.bump()
            return nil
        case .success(let probe):
            let existing = self.store.ledger.folders.map { ($0.id, $0.canonicalPath, $0.name) }
            let obsidian = self.obsidianVaultProvider()
            switch FoldersClassifier.detectOverlap(
                candidateCanonicalPath: probe.canonicalPath,
                obsidianVault: obsidian,
                existingFolders: existing
            ) {
            case .alreadyAdded(let id, let name):
                self.pickerNotice = .alreadyAdded(folderID: id, name: name)
                self.bump()
                return nil
            case .overlap(let target):
                self.pickerNotice = .overlap(probe: probe, target: target)
                self.bump()
                return nil
            case .none:
                return self.insertFolder(from: probe, overlap: nil)
            }
        }
    }

    /// Explicit override when the owner clicks `use this folder anyway` on an overlap notice.
    func confirmOverlappingFolder(probe: FolderProbeResult, target: FolderOverlapTarget) -> String {
        self.pickerNotice = nil
        return self.insertFolder(from: probe, overlap: target)
    }

    private func insertFolder(from probe: FolderProbeResult, overlap: FolderOverlapTarget?) -> String {
        let existingNorm = FoldersClassifier.normalizedComparablePath(probe.canonicalPath)
        if let existing = self.store.ledger.folders.first(where: {
            FoldersClassifier.normalizedComparablePath($0.canonicalPath) == existingNorm
        }) {
            return existing.id
        }
        let id = FoldersClassifier.makeFolderID(name: probe.name, canonicalPath: probe.canonicalPath)
        let enableSharedPhotos = self.folderPhotosCapabilityListed == true
        let suggestedInterp = self.suggestedPhotoInterpretation(name: probe.name)
        let record = FolderRecord(
            id: id,
            name: probe.name,
            displayLabel: probe.displayLabel,
            bookmarkData: probe.bookmarkData,
            canonicalPath: probe.canonicalPath,
            isCloudProvider: probe.isCloudProvider,
            mode: .settingUp,
            returning: false,
            kinds: .allOn,
            facet: nil,
            overlap: overlap,
            photoPathOptedIn: enableSharedPhotos,
            photoHistoryOptedIn: false,
            keepOriginals: false,
            photoInterpretation: suggestedInterp
        )
        self.store.ledger.folders.append(record)
        if enableSharedPhotos {
            var state = FolderPhotoSyncState()
            state.prepareNewFolderSetup()
            self.photoStates[id] = state
            self.store.savePhotoSyncState(state, folderID: id)
        }
        self.store.save()
        self.bump()
        return id
    }

    nonisolated enum RechooseOutcome: Equatable, Sendable {
        case succeeded
        case refused(FoldersPickerNotice)
    }

    /// Re-bind a folder's security-scoped bookmark (e.g., from `needs attention` -> `choose the folder`).
    /// Returns a typed outcome for detail-scoped presentation without leaking list-level notices.
    func rechooseFolderResult(folderID: String, url: URL) async -> RechooseOutcome {
        self.pickerNotice = nil
        let fs = self.fileSystem
        let probeResult: Result<FolderProbeResult, Error> = await Task.detached(priority: .userInitiated) {
            Result { try fs.probePickedFolder(url: url) }
        }.value

        guard case .success(let probe) = probeResult,
              let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID })
        else {
            let notice: FoldersPickerNotice
            if case .failure(let error) = probeResult,
               let walkErr = error as? FolderWalkError, walkErr == .refusedProvider
            {
                notice = .refusedProvider
            } else {
                notice = .refusedLocal
            }
            self.bump()
            return .refused(notice)
        }

        let previousCanonical = FoldersClassifier.normalizedComparablePath(self.store.ledger.folders[idx].canonicalPath)
        let newCanonical = FoldersClassifier.normalizedComparablePath(probe.canonicalPath)
        self.store.ledger.folders[idx].name = probe.name
        self.store.ledger.folders[idx].displayLabel = probe.displayLabel
        self.store.ledger.folders[idx].bookmarkData = probe.bookmarkData
        self.store.ledger.folders[idx].canonicalPath = probe.canonicalPath
        self.store.ledger.folders[idx].isCloudProvider = probe.isCloudProvider
        self.store.ledger.folders[idx].attention = nil
        if previousCanonical != newCanonical, self.store.ledger.folders[idx].photoPathOptedIn {
            self.bumpPhotoStateEpoch(for: folderID)
            var fresh = FolderPhotoSyncState()
            fresh.prepareNewFolderSetup()
            fresh.needsWalkBeforeFullScan = true
            self.photoStates[folderID] = fresh
            self.store.savePhotoSyncState(fresh, folderID: folderID)
            self.store.ledger.folders[idx].photoHistoryOptedIn = false
        }
        self.previewsByFolderID.removeValue(forKey: folderID)
        self.transientWalkFailureCount[folderID] = 0
        self.store.save()
        self.bump()

        if self.store.ledger.folders[idx].mode == .on || self.store.ledger.folders[idx].mode == .paused {
            await self.scanAll()
            await self.drainPending()
        }
        return .succeeded
    }

    @discardableResult
    func rechooseFolder(folderID: String, url: URL) async -> Bool {
        switch await self.rechooseFolderResult(folderID: folderID, url: url) {
        case .succeeded:
            return true
        case .refused(let notice):
            self.pickerNotice = notice
            self.bump()
            return false
        }
    }

    func setKinds(folderID: String, kinds: FolderKinds) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else { return }
        let wasSharedActive = self.store.ledger.folders[idx].sharedPhotoPathActive
        self.store.ledger.folders[idx].kinds = kinds
        self.store.ledger.folders[idx].applyKindChoices()
        let nowSharedActive = self.store.ledger.folders[idx].sharedPhotoPathActive
        if nowSharedActive {
            self.store.ledger.folders[idx].downgradePendingPhotoContentToMetadataOnly()
        }
        if wasSharedActive && !nowSharedActive {
            self.bumpPhotoStateEpoch(for: folderID)
            self.store.ledger.pendingPhotoTurnOffs.insert(folderID)
            self.photoStates[folderID]?.lastStatus = nil
            self.schedulePendingPhotoTurnOffFlush()
        } else if !wasSharedActive && nowSharedActive {
            self.bumpPhotoStateEpoch(for: folderID)
            self.store.ledger.pendingPhotoTurnOffs.remove(folderID)
            if var state = self.ensurePhotoStateLoaded(folderID: folderID) {
                state.requestExplicitReenable()
                self.photoStates[folderID] = state
                self.store.savePhotoSyncState(state, folderID: folderID)
            }
            let mode = self.store.ledger.folders[idx].mode
            if mode == .on || mode == .paused {
                self.scheduleFolderPhotoSync(folderID: folderID)
            }
        }
        self.previewsByFolderID.removeValue(forKey: folderID)
        self.transientWalkFailureCount[folderID] = 0
        self.store.save()
        self.bump()
    }

    func setFacet(folderID: String, facet: FolderFacet?) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else { return }
        guard self.store.ledger.folders[idx].facet != facet else { return }
        self.store.ledger.folders[idx].facet = facet
        if self.store.ledger.folders[idx].sharedPhotoPathActive {
            self.bumpPhotoConfigGen(for: folderID)
            if var state = self.ensurePhotoStateLoaded(folderID: folderID) {
                state.markPostSetupFacetDirty()
                self.photoStates[folderID] = state
                self.store.savePhotoSyncState(state, folderID: folderID)
            }
            let mode = self.store.ledger.folders[idx].mode
            if mode == .on || mode == .paused {
                self.scheduleFolderPhotoSync(folderID: folderID)
            }
        }
        self.store.save()
        self.bump()
    }

    func pause(folderID: String) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }),
              self.store.ledger.folders[idx].mode == .on
        else { return }
        self.store.ledger.folders[idx].mode = .paused
        if self.store.ledger.folders[idx].sharedPhotoPathActive {
            self.bumpPhotoConfigGen(for: folderID)
            if var state = self.ensurePhotoStateLoaded(folderID: folderID) {
                state.markPausedDirty()
                self.photoStates[folderID] = state
                self.store.savePhotoSyncState(state, folderID: folderID)
            }
            self.scheduleFolderPhotoSync(folderID: folderID)
        }
        self.store.save()
        self.bump()
    }

    func resume(folderID: String) async {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }),
              self.store.ledger.folders[idx].mode == .paused
        else { return }
        self.store.ledger.folders[idx].mode = .on
        if self.store.ledger.folders[idx].sharedPhotoPathActive {
            self.bumpPhotoConfigGen(for: folderID)
            if var state = self.ensurePhotoStateLoaded(folderID: folderID) {
                state.markPausedDirty()
                self.photoStates[folderID] = state
                self.store.savePhotoSyncState(state, folderID: folderID)
            }
        }
        self.store.save()
        self.bump()
        await self.scanAll()
        await self.drainPending()
    }

    func turnOff(folderID: String) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else { return }
        let hadPhotoPath = self.store.ledger.folders[idx].photoPathOptedIn
        self.store.ledger.folders[idx].mode = .off
        self.store.ledger.folders[idx].pausedBeforeSetup = nil
        self.store.ledger.folders[idx].pending.removeAll()
        self.store.ledger.folders[idx].backfillTotal = 0
        self.store.ledger.folders[idx].backfillDone = 0
        self.store.ledger.folders[idx].attention = nil
        self.transientWalkFailureCount[folderID] = 0
        if hadPhotoPath {
            self.bumpPhotoStateEpoch(for: folderID)
            self.store.ledger.pendingPhotoTurnOffs.insert(folderID)
            self.photoStates[folderID]?.lastStatus = nil
            self.schedulePendingPhotoTurnOffFlush()
        }
        self.store.save()
        self.bump()
    }

    func turnOn(folderID: String) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else { return }
        self.store.ledger.folders[idx].mode = .settingUp
        self.store.ledger.folders[idx].returning = true
        if self.store.ledger.folders[idx].photoPathOptedIn {
            self.bumpPhotoStateEpoch(for: folderID)
            self.store.ledger.pendingPhotoTurnOffs.remove(folderID)
            if var state = self.ensurePhotoStateLoaded(folderID: folderID) {
                state.requestExplicitReenable()
                self.photoStates[folderID] = state
                self.store.savePhotoSyncState(state, folderID: folderID)
            }
        }
        self.previewsByFolderID.removeValue(forKey: folderID)
        self.transientWalkFailureCount[folderID] = 0
        self.store.save()
        self.bump()
    }

    func removeFolder(folderID: String) {
        let hadPhotoPath = self.store.ledger.folders.first(where: { $0.id == folderID })?.photoPathOptedIn == true
        self.bumpPhotoStateEpoch(for: folderID)
        self.store.ledger.folders.removeAll { $0.id == folderID }
        self.previewsByFolderID.removeValue(forKey: folderID)
        self.transientWalkFailureCount.removeValue(forKey: folderID)
        self.photoStates.removeValue(forKey: folderID)
        self.store.deletePhotoSyncState(folderID: folderID)
        if hadPhotoPath {
            self.store.ledger.pendingPhotoTurnOffs.insert(folderID)
            self.schedulePendingPhotoTurnOffFlush()
        }
        self.store.save()
        self.bump()
    }

    /// Pairing principle 9: a new journal pairing returns active/paused folders to first setup
    /// while preserving the owner's folder bookmarks, kind switches, and facet choices.
    /// The confirmed outbox follows the new pairing once its mark is confirmed.
    func restartFirstSetup() {
        self.pairingGeneration &+= 1
        self.transientWalkFailureCount.removeAll()
        for idx in self.store.ledger.folders.indices {
            if self.store.ledger.folders[idx].mode == .on || self.store.ledger.folders[idx].mode == .paused {
                self.store.ledger.folders[idx].pausedBeforeSetup = self.store.ledger.folders[idx].mode == .paused
                self.store.ledger.folders[idx].mode = .settingUp
                self.store.ledger.folders[idx].returning = true
            }
            for event in self.store.ledger.folders[idx].pending.indices {
                self.store.ledger.folders[idx].pending[event].retryAtMs = nil
                self.store.ledger.folders[idx].pending[event].tries = 0
            }
            self.store.ledger.folders[idx].backfillTotal = 0
            self.store.ledger.folders[idx].backfillDone = 0
            self.store.ledger.folders[idx].spanFromMs = nil
            self.store.ledger.folders[idx].photoHistoryOptedIn = false
            for key in self.store.ledger.folders[idx].files.keys {
                self.store.ledger.folders[idx].files[key]?.deliveredToJournal = false
                self.store.ledger.folders[idx].files[key]?.lastSentHash = nil
                self.store.ledger.folders[idx].files[key]?.lastNoteText = nil
                self.store.ledger.folders[idx].files[key]?.pendingRevisionSaveMs = nil
                self.store.ledger.folders[idx].files[key]?.pendingRevisionHash = nil
            }
            let fid = self.store.ledger.folders[idx].id
            self.bumpPhotoStateEpoch(for: fid)
            if var state = self.ensurePhotoStateLoaded(folderID: fid) {
                state.restartSetup()
                self.photoStates[fid] = state
                self.store.savePhotoSyncState(state, folderID: fid)
            }
        }
        self.store.ledger.pendingPhotoTurnOffs.removeAll()
        self.activePhotoSyncTokens.removeAll()
        self.previewsByFolderID.removeAll()
        self.capabilityListed = nil
        self.folderPhotosCapabilityListed = nil
        self.facets = []
        self.facetsAvailability = self.isPaired ? .offline : .unpaired
        self.store.save()
        self.bump()
    }

    // MARK: - Journal Metadata (Capability, Supported, Facets)

    func refreshJournalMetadata() async {
        guard self.isPaired else {
            self.capabilityListed = nil
            self.folderPhotosCapabilityListed = nil
            self.facets = []
            self.facetsAvailability = .unpaired
            self.bump()
            return
        }
        let caps = await self.transport.checkCapabilities()
        if let cap = caps.folder {
            self.capabilityListed = cap
        }
        if let photoCap = caps.folderPhotos {
            self.folderPhotosCapabilityListed = photoCap
        }
        if self.capabilityListed == true {
            if let remoteSupported = await self.transport.fetchSupported() {
                self.supported = remoteSupported
            }
            let (availability, list) = await self.transport.fetchFacets()
            self.facetsAvailability = availability
            if availability == .ready {
                self.facets = list
            }
        } else if self.capabilityListed == false {
            self.facetsAvailability = .needsJournalUpdate
        } else {
            self.facetsAvailability = .offline
        }
        self.bump()
    }

    // MARK: - Preview & Confirm

    // Keep the blocking file work off the main actor. A synchronous parse finishes
    // with its borrowed bytes intact, then the walk can stop before the next file.
    nonisolated private static func runFolderWork<T: Sendable>(
        priority: TaskPriority, _ work: @escaping @Sendable () -> T
    ) async -> T {
        let task = Task.detached(priority: priority) { work() }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Only the most recent range or source change can publish a preview or finish loading.
    @discardableResult
    func computePreview(folderID: String, range: FolderBackfillRange, retryMetadata: Bool = true) async -> FolderPreviewSummary? {
        guard !Task.isCancelled, self.folder(id: folderID) != nil else { return nil }
        let request = UUID()
        self.previewRequests[folderID] = request
        let generation = self.pairingGeneration
        let needsMetadata = self.previewsByFolderID[folderID] == nil || self.capabilityListed == nil
        self.previewsByFolderID[folderID] = nil
        self.bump()
        defer {
            if self.previewRequests[folderID] == request {
                self.previewRequests[folderID] = nil
                self.bump()
            }
        }

        if retryMetadata && needsMetadata && self.isPaired { await self.refreshJournalMetadata() }
        guard !Task.isCancelled, self.previewRequests[folderID] == request, self.pairingGeneration == generation,
              let folder = self.folder(id: folderID) else { return nil }
        let bookmark = folder.bookmarkData
        let fallbackPath = folder.canonicalPath
        let isCloud = folder.isCloudProvider
        let kinds = folder.kinds
        let sharedPhotoPath = folder.sharedPhotoPathActive && self.folderPhotosCapabilityListed == true
        let downloadsFromCloud = folder.downloadsFromCloudOn
        let alreadyDelivered = Set(folder.files.values.filter(\.deliveredToJournal).map(\.relPath))
        let supported = self.supported
        let clock = self.clock
        let fs = self.fileSystem

        let computed: (FolderPreviewSummary, [FolderEstimateItem], Data?) = await Self.runFolderWork(priority: .userInitiated) {
            let stamp = clock.now()
            let fromMs = range.startMs(nowMs: stamp.ms, timeZone: clock.timeZone)
            let walk: FolderWalkOutcome
            do {
                walk = try fs.walk(bookmarkData: bookmark, fallbackPath: fallbackPath, isCloudProvider: isCloud)
            } catch {
                var failed = FolderPreviewSummary(range: range)
                failed.failed = true
                return (failed, [], nil)
            }

            var summary = FolderPreviewSummary(
                range: range,
                oldestMs: range == .everything ? nil : fromMs,
                newestMs: range == .everything ? nil : stamp.ms,
                unreadable: walk.unreadable,
                placeholdersSkipped: walk.placeholdersSkipped
            )
            var windows = Set<FolderWindow>()
            var days = Set<String>()
            var contentThoughts = 0
            var estimateItems: [FolderEstimateItem] = []

            for file in walk.files {
                if Task.isCancelled { return (summary, [], nil) }
                if file.metadata.modifiedMs < fromMs { continue }
                if alreadyDelivered.contains(file.relPath) { continue }
                if file.isPlaceholder && FoldersClassifier.couldBeContent(
                    extensionLower: file.metadata.extensionLower,
                    sizeBytes: file.sizeBytes,
                    kinds: kinds,
                    supported: supported,
                    sharedPhotoPath: sharedPhotoPath
                ) {
                    summary.cloudItems += 1
                    summary.cloudBytes = summary.cloudBytes &+ file.sizeBytes
                    guard downloadsFromCloud else { continue }
                    let kind = FoldersClassifier.expectedCloudKind(
                        extensionLower: file.metadata.extensionLower,
                        sizeBytes: file.sizeBytes,
                        kinds: kinds,
                        supported: supported,
                        sharedPhotoPath: sharedPhotoPath
                    )
                    summary.totalItems += 1
                    summary.contentItems += 1
                    summary.contentBytes = summary.contentBytes &+ file.sizeBytes
                    contentThoughts += 1
                    switch kind {
                    case .note: summary.notes += 1
                    case .document: summary.documents += 1
                    case .transcript: summary.transcripts += 1
                    case .screenshot: summary.screenshots += 1
                    case .photo: summary.photos += 1
                    case .other: summary.other += 1
                    }
                    let clampedMs = min(file.metadata.modifiedMs, stamp.ms)
                    summary.oldestMs = summary.oldestMs.map { min($0, clampedMs) } ?? clampedMs
                    summary.newestMs = summary.newestMs.map { max($0, clampedMs) } ?? clampedMs
                    let evStamp = clock.stamp(at: clampedMs)
                    let win = evStamp.window()
                    windows.insert(win)
                    days.insert(win.day)
                    if estimateItems.count < FolderConstants.maxEstimateItems {
                        estimateItems.append(FolderEstimateItem(
                            path: file.relPath,
                            at: evStamp.rfc3339(),
                            fileType: file.metadata.extensionLower,
                            kindHint: kind.kindHint,
                            contentHash: nil,
                            hasContent: true
                        ))
                    }
                    continue
                }
                let noteBytes: Data?
                if let limit = FoldersClassifier.classificationLimit(extensionLower: file.metadata.extensionLower, supported: supported),
                   file.sizeBytes <= limit
                {
                    noteBytes = try? fs.readFile(
                        bookmarkData: bookmark,
                        fallbackPath: fallbackPath,
                        relPath: file.relPath,
                        maxBytes: limit
                    )
                } else {
                    noteBytes = nil
                }
                guard let (kind, delivery) = FoldersClassifier.classifyFile(
                    extensionLower: file.metadata.extensionLower,
                    sizeBytes: file.sizeBytes,
                    isScreenshot: file.isScreenshot,
                    noteBytes: noteBytes,
                    kinds: kinds,
                    supported: supported,
                    sharedPhotoPath: sharedPhotoPath
                ) else {
                    summary.unreadable += 1
                    continue
                }
                if delivery == .ignore { continue }

                summary.totalItems += 1
                switch delivery {
                case .content:
                    summary.contentItems += 1
                    summary.contentBytes = summary.contentBytes &+ file.sizeBytes
                    contentThoughts += 1
                    switch kind {
                    case .note: summary.notes += 1
                    case .document: summary.documents += 1
                    case .transcript: summary.transcripts += 1
                    case .screenshot: summary.screenshots += 1
                    case .photo: summary.photos += 1
                    case .other: summary.other += 1
                    }
                case .metadataOnly:
                    summary.metadataOnlyItems += 1
                    summary.other += 1
                case .ignore:
                    break
                }

                let clampedMs = min(file.metadata.modifiedMs, stamp.ms)
                summary.oldestMs = summary.oldestMs.map { min($0, clampedMs) } ?? clampedMs
                summary.newestMs = summary.newestMs.map { max($0, clampedMs) } ?? clampedMs
                let evStamp = clock.stamp(at: clampedMs)
                let win = evStamp.window()
                windows.insert(win)
                days.insert(win.day)

                if estimateItems.count < FolderConstants.maxEstimateItems {
                    let hasContent = delivery == .content
                    let contentHash = hasContent ? noteBytes.map(folderSHA256Hex) : nil
                    estimateItems.append(FolderEstimateItem(
                        path: file.relPath,
                        at: evStamp.rfc3339(),
                        fileType: file.metadata.extensionLower,
                        kindHint: hasContent ? kind.kindHint : nil,
                        contentHash: contentHash,
                        hasContent: hasContent
                    ))
                }
            }

            summary.estimate = FolderBackfillEstimate(
                segments: windows.count,
                days: days.count,
                thoughts: contentThoughts,
                alreadyInJournal: 0,
                fromJournal: false
            )
            return (summary, estimateItems, walk.refreshedBookmark)
        }

        guard !Task.isCancelled, self.previewRequests[folderID] == request, self.pairingGeneration == generation,
              self.folder(id: folderID)?.kinds == kinds else { return nil }
        if self.supported != supported {
            guard retryMetadata else { return nil }
            return await self.computePreview(folderID: folderID, range: range, retryMetadata: false)
        }
        var summary = computed.0
        let estimateItems = computed.1
        if let refreshed = computed.2,
           let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID })
        {
            self.store.ledger.folders[idx].bookmarkData = refreshed
            self.store.save()
        }

        if !summary.failed && self.isPaired {
            if self.capabilityListed == true,
               let remoteEstimate = await self.transport.fetchEstimate(folderID: folderID, items: estimateItems)
            {
                summary.estimate = remoteEstimate
            }
        }

        guard !Task.isCancelled, self.previewRequests[folderID] == request, self.pairingGeneration == generation,
              self.folder(id: folderID)?.kinds == kinds,
              self.folder(id: folderID)?.downloadsFromCloudOn == downloadsFromCloud else { return nil }
        if self.supported != supported {
            guard retryMetadata else { return nil }
            return await self.computePreview(folderID: folderID, range: range, retryMetadata: false)
        }
        self.previewsByFolderID[folderID] = summary
        self.bump()
        return summary
    }

    /// Confirm setup or `bring in older files` for one folder. Transitions folder to `.on`,
    /// enqueues eligible existing files within `range` without duplicating already-delivered items,
    /// and starts delivery.
    @discardableResult
    func confirmFolder(folderID: String, range: FolderBackfillRange) async -> Bool {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else {
            return false
        }
        guard self.store.ledger.folders[idx].kinds.anySelected else {
            return false
        }

        let initial = self.store.ledger.folders[idx]
        let generation = self.pairingGeneration
        let bookmark = self.store.ledger.folders[idx].bookmarkData
        let fallbackPath = self.store.ledger.folders[idx].canonicalPath
        let isCloud = self.store.ledger.folders[idx].isCloudProvider
        let kinds = self.store.ledger.folders[idx].kinds
        let sharedPhotoPath = self.store.ledger.folders[idx].sharedPhotoPathActive
            && self.folderPhotosCapabilityListed == true
        let existingFiles = self.store.ledger.folders[idx].files
        let waitingPaths = Set(self.store.ledger.folders[idx].pending.filter { $0.verb != .removed }.map(\.relPath))
        let supported = self.supported
        let clock = self.clock
        let fs = self.fileSystem

        struct ConfirmPrepared: Sendable {
            var nowMs: Int64
            var fromMs: Int64
            var unreadable: Int
            var placeholdersSkipped: Int
            var refreshedBookmark: Data?
            var newEvents: [FolderPendingEvent]
            var updatedFiles: [String: FolderTrackedFile]
            var cloud: FolderCloudOutcome
        }

        let prepared: ConfirmPrepared? = await Self.runFolderWork(priority: .userInitiated) {
            let stamp = clock.now()
            let fromMs = range.startMs(nowMs: stamp.ms, timeZone: clock.timeZone)
            guard let walk = try? fs.walk(bookmarkData: bookmark, fallbackPath: fallbackPath, isCloudProvider: isCloud) else {
                return nil
            }
            var updatedFiles = existingFiles
            var newEvents: [FolderPendingEvent] = []
            var cloudCandidates: [FolderWalkedFile] = []

            for file in walk.files {
                if Task.isCancelled { return nil }
                if waitingPaths.contains(file.relPath) { continue }
                if let existing = updatedFiles[file.relPath], existing.deliveredToJournal {
                    continue
                }
                if file.metadata.modifiedMs < fromMs {
                    updatedFiles[file.relPath] = FolderTrackedFile(
                        relPath: file.relPath,
                        identity: file.identity,
                        sizeBytes: file.sizeBytes,
                        mtimeMs: file.mtimeMs,
                        contentHash: nil,
                        kind: .other,
                        delivery: .ignore,
                        deliveredToJournal: false,
                        excludedBeforeSpan: true
                    )
                    continue
                }
                if file.isPlaceholder && FoldersClassifier.couldBeContent(
                    extensionLower: file.metadata.extensionLower,
                    sizeBytes: file.sizeBytes,
                    kinds: kinds,
                    supported: supported,
                    sharedPhotoPath: sharedPhotoPath
                ) {
                    // Comes in once its download finishes, on a later check.
                    cloudCandidates.append(file)
                    continue
                }

                let noteBytes: Data?
                if let limit = FoldersClassifier.classificationLimit(extensionLower: file.metadata.extensionLower, supported: supported),
                   file.sizeBytes <= limit
                {
                    noteBytes = try? fs.readFile(
                        bookmarkData: bookmark,
                        fallbackPath: fallbackPath,
                        relPath: file.relPath,
                        maxBytes: limit
                    )
                } else {
                    noteBytes = nil
                }

                guard let (kind, delivery) = FoldersClassifier.classifyFile(
                    extensionLower: file.metadata.extensionLower,
                    sizeBytes: file.sizeBytes,
                    isScreenshot: file.isScreenshot,
                    noteBytes: noteBytes,
                    kinds: kinds,
                    supported: supported,
                    sharedPhotoPath: sharedPhotoPath
                ) else {
                    return nil
                }
                if delivery == .ignore { continue }

                let contentHash: String?
                if delivery == .content {
                    if let nb = noteBytes {
                        contentHash = folderSHA256Hex(nb)
                    } else if let raw = try? fs.readFile(
                        bookmarkData: bookmark,
                        fallbackPath: fallbackPath,
                        relPath: file.relPath,
                        maxBytes: supported.maxContentBytes
                    ) {
                        contentHash = folderSHA256Hex(raw)
                    } else {
                        contentHash = nil
                    }
                } else {
                    contentHash = nil
                }

                let noteText: String? = (kind == .note && delivery == .content)
                    ? noteBytes.flatMap(FoldersClassifier.decodeText)
                    : nil

                let evMs = min(file.metadata.modifiedMs, stamp.ms)
                let evStamp = clock.stamp(at: evMs)
                let win = evStamp.window()
                let winEnd = evStamp.windowEndMs()
                let isBackfill = winEnd <= stamp.ms
                let evID = folderEventID(folderID: folderID, relPath: file.relPath, verb: .added, eventMs: evMs)

                newEvents.append(FolderPendingEvent(
                    id: evID,
                    relPath: file.relPath,
                    previousPath: nil,
                    verb: .added,
                    kind: kind,
                    delivery: delivery,
                    eventMs: evMs,
                    observedMs: stamp.ms,
                    offsetSeconds: evStamp.offsetSeconds,
                    window: win,
                    windowEndMs: winEnd,
                    metadata: file.metadata,
                    contentHash: contentHash,
                    notePayload: noteText,
                    isRevision: false,
                    backfill: isBackfill
                ))
                updatedFiles[file.relPath] = FolderTrackedFile(
                    relPath: file.relPath,
                    identity: file.identity,
                    sizeBytes: file.sizeBytes,
                    mtimeMs: file.mtimeMs,
                    contentHash: contentHash,
                    kind: kind,
                    delivery: delivery,
                    deliveredToJournal: false,
                    excludedBeforeSpan: false
                )
            }

            var planned = initial
            planned.files = updatedFiles
            let cloud = Self.planCloudDownloads(
                candidates: cloudCandidates,
                folder: planned,
                fromMs: fromMs,
                fileSystem: fs
            )

            return ConfirmPrepared(
                nowMs: stamp.ms,
                fromMs: fromMs,
                unreadable: walk.unreadable,
                placeholdersSkipped: walk.placeholdersSkipped,
                refreshedBookmark: walk.refreshedBookmark,
                newEvents: newEvents,
                updatedFiles: updatedFiles,
                cloud: cloud
            )
        }

        guard !Task.isCancelled, let prepared, generation == self.pairingGeneration, self.supported == supported,
              let freshIdx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }),
              self.store.ledger.folders[freshIdx] == initial
        else { return false }

        if let refreshed = prepared.refreshedBookmark {
            self.store.ledger.folders[freshIdx].bookmarkData = refreshed
        }
        self.store.ledger.folders[freshIdx].mode = self.store.ledger.folders[freshIdx].pausedBeforeSetup == true ? .paused : .on
        self.store.ledger.folders[freshIdx].pausedBeforeSetup = nil
        self.store.ledger.folders[freshIdx].returning = true
        self.store.ledger.folders[freshIdx].attention = nil
        self.transientWalkFailureCount[folderID] = 0
        self.store.ledger.folders[freshIdx].lastCheckedMs = prepared.nowMs
        self.store.ledger.folders[freshIdx].cantRead = prepared.unreadable
        self.lastPlaceholdersSkipped = prepared.placeholdersSkipped
        if let prev = self.store.ledger.folders[freshIdx].spanFromMs {
            self.store.ledger.folders[freshIdx].spanFromMs = min(prev, prepared.fromMs)
        } else {
            self.store.ledger.folders[freshIdx].spanFromMs = prepared.fromMs
        }
        self.store.ledger.folders[freshIdx].files = prepared.updatedFiles
        self.store.ledger.folders[freshIdx].cloudRequested = prepared.cloud.requested.isEmpty ? nil : prepared.cloud.requested
        self.store.ledger.folders[freshIdx].cloudWaiting = prepared.cloud.waiting

        let newPaths = Set(prepared.newEvents.map(\.relPath))
        self.store.ledger.folders[freshIdx].pending.removeAll { newPaths.contains($0.relPath) }
        self.store.ledger.folders[freshIdx].pending.append(contentsOf: prepared.newEvents)
        if !prepared.newEvents.isEmpty {
            let prevDone = self.store.ledger.folders[freshIdx].backfillDone
            self.store.ledger.folders[freshIdx].backfillTotal = prevDone + prepared.newEvents.count
        }

        self.store.save()
        self.bump()
        self.ensureActiveLoop()
        await self.drainPending()
        if prepared.cloud.waiting > 0,
           self.store.ledger.folders.first(where: { $0.id == folderID })?.downloadsFromCloudOn == true
        {
            // Start the first iCloud downloads now rather than at the next timed check.
            self.cloudKickTask = Task { await self.scanAll() }
        }
        // Ordinary folder activity backfill range (`range`) NEVER authorizes photo history:
        // on a shared-photo folder, only metadata-only photo discovery runs until the owner
        // reviews journal estimates and confirms a range in the journal.
        if let live = self.folder(id: folderID),
           live.sharedPhotoPathActive,
           self.folderPhotosCapabilityListed == true
        {
            await self.syncFolderPhotos(folderID: folderID, allowRemote: live.downloadsFromCloudOn)
        }
        return true
    }

    // MARK: - Foreground, Active Poll Loop, Manual Check & Background Refresh

    /// Keep checking configured folders and closing five-minute windows while the app is open
    /// (for example, in iPad Split View beside Files). Stops cleanly when backgrounded.
    func setAppActive(_ active: Bool) {
        self.appIsActive = active
        if !active {
            self.activeLoopTask?.cancel()
            self.activeLoopTask = nil
            return
        }
        self.ensureActiveLoop()
    }

    private func ensureActiveLoop() {
        guard self.appIsActive, self.wantsBackgroundRefresh, self.activeLoopTask == nil else { return }
        self.activeLoopTask = Task { [weak self] in
            defer { self?.activeLoopTask = nil }
            while !Task.isCancelled {
                guard let self, self.appIsActive, self.wantsBackgroundRefresh else { return }
                let adaptiveFloor = self.lastScanDuration > 0.6
                    ? min(900.0, self.lastScanDuration * 100.0)
                    : self.activePollIntervalSeconds
                let nextWake = self.nextForegroundWakeDelay(defaultInterval: adaptiveFloor)
                do {
                    try await Task.sleep(for: .seconds(nextWake))
                } catch {
                    return
                }
                guard !Task.isCancelled, self.appIsActive, self.wantsBackgroundRefresh else { return }
                let started = Date()
                await self.scanAll()
                self.lastScanDuration = Date().timeIntervalSince(started)
                await self.drainPending()
            }
        }
    }

    private func nextForegroundWakeDelay(defaultInterval: TimeInterval) -> TimeInterval {
        let nowMs = self.clock.nowMs()
        var delay = max(0.05, defaultInterval)
        if Date() >= self.cloudFetchPausedUntil, self.store.ledger.folders.contains(where: {
            $0.attention == nil && $0.downloadsFromCloudOn
                && (!($0.cloudRequested ?? []).isEmpty || ($0.cloudWaiting ?? 0) > 0)
        }) {
            // Downloads finish on iCloud's schedule; look again soon so each one comes in promptly.
            delay = min(delay, FolderConstants.cloudDownloadPollSeconds)
        }
        for folder in self.store.ledger.folders where folder.canDeliver && folder.attention == nil {
            for ev in folder.pending {
                let dueMs = max(ev.windowEndMs, ev.retryAtMs ?? 0)
                let deltaSec = Double(max(1_000, dueMs - nowMs)) / 1_000.0
                if deltaSec < delay {
                    delay = max(0.05, deltaSec)
                }
            }
        }
        return delay
    }

    func foreground() async {
        await self.refreshJournalMetadata()
        await self.scanAll()
        await self.drainPending()
        self.ensureActiveLoop()
    }

    func checkNow(folderID: String? = nil) async {
        self.isChecking = true
        self.bump()
        defer {
            self.isChecking = false
            self.bump()
        }
        await self.refreshJournalMetadata()
        if let folderID {
            await self.scanFolder(folderID: folderID)
        } else {
            await self.scanAll()
        }
        await self.drainPending()
    }

    func backgroundRefresh() async -> Bool {
        guard self.wantsBackgroundRefresh else { return true }
        await self.refreshJournalMetadata()
        // A background refresh is a few seconds long: notice changes, but leave iCloud downloads for the app.
        await self.scanAll(allowCloudFetch: false)
        await self.drainPending(allowCloudFetch: false)
        return !Task.isCancelled
    }

    // MARK: - Scanning & Reconciliation (Off Main Actor)

    func scanAll(allowCloudFetch: Bool = true) async {
        if self.isScanning || self.isDraining {
            self.scanRequestedAgain = true
            return
        }
        self.isScanning = true
        defer {
            self.isScanning = false
        }
        repeat {
            self.scanRequestedAgain = false
            let ids = self.store.ledger.folders
                .filter { $0.mode == .on || $0.mode == .paused }
                .map(\.id)
            for id in ids {
                if Task.isCancelled { break }
                await self.scanFolder(folderID: id, allowCloudFetch: allowCloudFetch)
            }
        } while self.scanRequestedAgain && !Task.isCancelled
        self.isScanning = false
        if self.drainRequestedAgain && !Task.isCancelled {
            self.drainRequestedAgain = false
            await self.drainPending()
        }
    }

    func clearRetryBackoff() {
        var touched = false
        for idx in self.store.ledger.folders.indices {
            for evIdx in self.store.ledger.folders[idx].pending.indices {
                if self.store.ledger.folders[idx].pending[evIdx].retryAtMs != nil {
                    self.store.ledger.folders[idx].pending[evIdx].retryAtMs = nil
                    touched = true
                }
            }
        }
        if touched {
            self.store.save()
            self.bump()
        }
    }

    func scanFolder(folderID: String, allowCloudFetch: Bool = true) async {
        guard let snapshot = self.store.ledger.folders.first(where: { $0.id == folderID }),
              snapshot.mode == .on || snapshot.mode == .paused
        else { return }

        let supported = self.supported
        let sharedPhotoPath = snapshot.sharedPhotoPathActive && self.folderPhotosCapabilityListed == true
        let clock = self.clock
        let fs = self.fileSystem
        let fetchBudget: TimeInterval = allowCloudFetch && Date() >= self.cloudFetchPausedUntil
            ? FolderConstants.cloudDownloadBudgetSeconds
            : 0
        let now = Date()
        self.cloudFileSetAside = self.cloudFileSetAside.filter { $0.value > now }
        let skip = Set(self.cloudFileSetAside.keys.compactMap { key -> String? in
            key.hasPrefix(folderID + "/") ? String(key.dropFirst(folderID.count + 1)) : nil
        })

        let result = await Self.runFolderWork(priority: .utility) {
            Self.performScanOffMain(
                folder: snapshot,
                supported: supported,
                sharedPhotoPath: sharedPhotoPath,
                clock: clock,
                fileSystem: fs,
                cloudFetchBudget: fetchBudget,
                cloudSkipPaths: skip
            )
        }
        guard !Task.isCancelled, self.supported == supported else { return }
        self.walkErrors[folderID] = result.walkError
        if let walkError = result.walkError {
            foldersEngineLog.error("folder walk failed: \(walkError, privacy: .public)")
        }
        if result.cloudFailed {
            self.cloudFetchPausedUntil = Date().addingTimeInterval(self.cloudFetchBackoffSeconds)
        }
        if let failedPath = result.cloudFailedPath {
            self.cloudFileSetAside[folderID + "/" + failedPath] = Date().addingTimeInterval(FolderConstants.cloudFileRetrySeconds)
        }

        guard let freshIdx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else { return }
        // Preserve any concurrent user edits or live delivery counters while adopting scan updates.
        let live = self.store.ledger.folders[freshIdx]
        guard live.mode == .on || live.mode == .paused else { return }

        guard live.canonicalPath == snapshot.canonicalPath, live.kinds == snapshot.kinds else {
            self.scanRequestedAgain = true
            return
        }
        var merged = result.record
        merged.mode = live.mode
        merged.kinds = live.kinds
        merged.facet = live.facet
        merged.downloadsFromCloud = live.downloadsFromCloud
        merged.photoPathOptedIn = live.photoPathOptedIn
        merged.photoHistoryOptedIn = live.photoHistoryOptedIn
        merged.keepOriginals = live.keepOriginals
        merged.photoInterpretation = live.photoInterpretation
        merged.itemsTakenIn = max(merged.itemsTakenIn, live.itemsTakenIn)
        merged.lastTakenInMs = [merged.lastTakenInMs, live.lastTakenInMs].compactMap { $0 }.max()
        merged.fallbackToDetails = max(merged.fallbackToDetails, live.fallbackToDetails)
        var shouldSave = result.changed
        switch result.walkOutcome {
        case .succeeded:
            self.transientWalkFailureCount[folderID] = 0
        case .cancelled:
            merged.attention = live.attention
        case .failed(.bookmarkInvalid):
            self.transientWalkFailureCount[folderID] = 0
            merged.attention = .bookmarkInvalid
            shouldSave = true
        case .failed(.providerRefused):
            let streak = (self.transientWalkFailureCount[folderID] ?? 0) + 1
            self.transientWalkFailureCount[folderID] = streak
            if streak >= 2 {
                merged.attention = .providerRefused
                shouldSave = true
            } else {
                merged.attention = live.attention
            }
        case .failed(.unreadable):
            let streak = (self.transientWalkFailureCount[folderID] ?? 0) + 1
            self.transientWalkFailureCount[folderID] = streak
            if streak >= 2 {
                merged.attention = .unreadable
                shouldSave = true
            } else {
                merged.attention = live.attention
            }
        }
        if merged.sharedPhotoPathActive {
            merged.downgradePendingPhotoContentToMetadataOnly()
        }
        self.store.ledger.folders[freshIdx] = merged
        self.lastPlaceholdersSkipped = result.placeholdersSkipped
        if shouldSave {
            self.store.save()
        }
        self.bump()
    }

    nonisolated private static func performScanOffMain(
        folder input: FolderRecord,
        supported: FolderSupportedList,
        sharedPhotoPath: Bool,
        clock: any FolderClock,
        fileSystem: any FolderFileSystem,
        cloudFetchBudget: TimeInterval,
        cloudSkipPaths: Set<String> = []
    ) -> (nowMs: Int64, record: FolderRecord, placeholdersSkipped: Int, changed: Bool, cloudFailed: Bool, cloudFailedPath: String?, walkError: String?, walkOutcome: OffMainWalkOutcome) {
        var folder = input
        let nowStamp = clock.now()
        let nowMs = nowStamp.ms

        let walk: FolderWalkOutcome
        do {
            walk = try fileSystem.walk(
                bookmarkData: folder.bookmarkData,
                fallbackPath: folder.canonicalPath,
                isCloudProvider: folder.isCloudProvider
            )
            folder.attention = nil
            folder.lastCheckedMs = nowMs
            folder.cantRead = walk.unreadable
            if let refreshed = walk.refreshedBookmark {
                folder.bookmarkData = refreshed
            }
        } catch let error as FolderWalkError {
            folder.lastCheckedMs = nowMs
            switch error {
            case .bookmarkInvalid, .missing:
                folder.attention = .bookmarkInvalid
                return (nowMs, folder, 0, true, false, nil, "\(error)", .failed(.bookmarkInvalid))
            case .refusedProvider:
                return (nowMs, folder, 0, false, false, nil, "\(error)", .failed(.providerRefused))
            case .refusedLocal:
                return (nowMs, folder, 0, false, false, nil, "\(error)", .failed(.unreadable))
            case .cancelled:
                return (nowMs, folder, 0, false, false, nil, nil, .cancelled)
            }
        } catch {
            folder.lastCheckedMs = nowMs
            return (nowMs, folder, 0, false, false, nil, DiagnosticErrorCode.describe(error), .failed(.unreadable))
        }

        var changed = walk.refreshedBookmark != nil || input.attention != folder.attention
        var seenPaths = Set<String>()
        var newCandidates: [FolderWalkedFile] = []
        var modifiedCandidates: [FolderWalkedFile] = []
        var cloudCandidates: [FolderWalkedFile] = []
        let previouslyRequested = Set(folder.cloudRequested ?? [])
        var arrivedFromCloud: [String] = []

        for file in walk.files {
            seenPaths.insert(file.relPath)
            if file.isPlaceholder {
                if FoldersClassifier.couldBeContent(
                    extensionLower: file.metadata.extensionLower,
                    sizeBytes: file.sizeBytes,
                    kinds: folder.kinds,
                    supported: supported,
                    sharedPhotoPath: sharedPhotoPath
                ) {
                    // Its bytes are only in iCloud: never read here; downloaded below when the owner chose that.
                    cloudCandidates.append(file)
                    continue
                }
            } else if previouslyRequested.contains(file.relPath) {
                arrivedFromCloud.append(file.relPath)
            }
            // Let freshly written files settle before hashing/reading.
            if nowMs - file.metadata.modifiedMs < FolderConstants.settleMs {
                continue
            }
            if let tracked = folder.files[file.relPath] {
                if tracked.sizeBytes != file.sizeBytes || tracked.mtimeMs != file.mtimeMs {
                    modifiedCandidates.append(file)
                }
            } else {
                newCandidates.append(file)
            }
        }

        // Only a complete listing may treat disappeared paths as renames or deletions.
        let disappearedPaths: [String] = walk.complete
            ? folder.files.keys.filter { path in
                !seenPaths.contains(path) && !walk.deferredPaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") })
            }.sorted()
            : []

        var matchedDisappeared = Set<String>()
        var remainingNew: [FolderWalkedFile] = []
        let disappearedSizes = Set(disappearedPaths.compactMap { folder.files[$0]?.sizeBytes })

        // 1. Match renames first: same documentIdentifier / (dev, ino) OR same (size, sha256).
        for cand in newCandidates {
            var matchedOld: String? = nil
            if let candIdentity = cand.identity {
                for oldRel in disappearedPaths where !matchedDisappeared.contains(oldRel) {
                    if let oldIdentity = folder.files[oldRel]?.identity,
                       oldIdentity.matches(candIdentity)
                    {
                        matchedOld = oldRel
                        break
                    }
                }
            }
            let skipRenameFullRead = cand.isPlaceholder
                || (sharedPhotoPath && Self.isStillImageExtension(cand.metadata.extensionLower, supported: supported))
            if matchedOld == nil,
               !skipRenameFullRead,
               disappearedSizes.contains(cand.sizeBytes),
               let raw = try? fileSystem.readFile(
                    bookmarkData: folder.bookmarkData,
                    fallbackPath: folder.canonicalPath,
                    relPath: cand.relPath,
                    maxBytes: supported.maxContentBytes
               )
            {
                let candHash = folderSHA256Hex(raw)
                for oldRel in disappearedPaths where !matchedDisappeared.contains(oldRel) {
                    if let old = folder.files[oldRel],
                       old.sizeBytes == cand.sizeBytes,
                       old.contentHash == candHash
                    {
                        matchedOld = oldRel
                        break
                    }
                }
            }

            if let oldRel = matchedOld, var oldTracked = folder.files.removeValue(forKey: oldRel) {
                matchedDisappeared.insert(oldRel)
                let wasDelivered = oldTracked.deliveredToJournal
                oldTracked.relPath = cand.relPath
                oldTracked.identity = cand.identity
                oldTracked.sizeBytes = cand.sizeBytes
                oldTracked.mtimeMs = cand.mtimeMs

                if !wasDelivered {
                    for i in folder.pending.indices where folder.pending[i].relPath == oldRel {
                        folder.pending[i].relPath = cand.relPath
                    }
                } else {
                    let evStamp = clock.stamp(at: nowMs)
                    let evID = folderEventID(folderID: folder.id, relPath: cand.relPath, verb: .renamed, eventMs: nowMs)
                    folder.pending.append(FolderPendingEvent(
                        id: evID,
                        relPath: cand.relPath,
                        previousPath: oldRel,
                        verb: .renamed,
                        kind: oldTracked.kind,
                        delivery: .metadataOnly,
                        eventMs: nowMs,
                        observedMs: nowMs,
                        offsetSeconds: evStamp.offsetSeconds,
                        window: evStamp.window(),
                        windowEndMs: evStamp.windowEndMs(),
                        metadata: cand.metadata,
                        contentHash: oldTracked.contentHash
                    ))
                }
                folder.files[cand.relPath] = oldTracked
                changed = true
            } else {
                remainingNew.append(cand)
            }
        }

        // 2. Delete-before-send & `removed` events (ONLY when walk.complete == true).
        if walk.complete {
            for oldRel in disappearedPaths where !matchedDisappeared.contains(oldRel) {
                guard let old = folder.files.removeValue(forKey: oldRel) else { continue }
                if !old.deliveredToJournal {
                    // Delete before send: drop waiting events silently; nothing leaves the device.
                    folder.pending.removeAll { $0.relPath == oldRel }
                    changed = true
                } else if !old.excludedBeforeSpan {
                    folder.pending.removeAll { $0.relPath == oldRel && $0.verb != .removed }
                    let evStamp = clock.stamp(at: nowMs)
                    let evID = folderEventID(folderID: folder.id, relPath: oldRel, verb: .removed, eventMs: nowMs)
                    folder.pending.append(FolderPendingEvent(
                        id: evID,
                        relPath: oldRel,
                        previousPath: nil,
                        verb: .removed,
                        kind: old.kind,
                        delivery: .metadataOnly,
                        eventMs: nowMs,
                        observedMs: nowMs,
                        offsetSeconds: evStamp.offsetSeconds,
                        window: evStamp.window(),
                        windowEndMs: evStamp.windowEndMs(),
                        metadata: FolderPlatformMetadata(
                            sizeBytes: old.sizeBytes,
                            modifiedMs: nowMs,
                            createdMs: nil,
                            extensionLower: FoldersClassifier.extensionLower(for: (oldRel as NSString).lastPathComponent)
                        )
                    ))
                    changed = true
                }
            }
        }

        // 3. Newly appeared files.
        for file in remainingNew {
            if Task.isCancelled { return (nowMs, input, 0, false, false, nil, nil, .cancelled) }
            let noteBytes: Data?
            if let limit = FoldersClassifier.classificationLimit(extensionLower: file.metadata.extensionLower, supported: supported),
               file.sizeBytes <= limit
            {
                noteBytes = try? fileSystem.readFile(
                    bookmarkData: folder.bookmarkData,
                    fallbackPath: folder.canonicalPath,
                    relPath: file.relPath,
                    maxBytes: limit
                )
            } else {
                noteBytes = nil
            }
            guard let (kind, delivery) = FoldersClassifier.classifyFile(
                extensionLower: file.metadata.extensionLower,
                sizeBytes: file.sizeBytes,
                isScreenshot: file.isScreenshot,
                noteBytes: noteBytes,
                kinds: folder.kinds,
                supported: supported,
                sharedPhotoPath: sharedPhotoPath
            ) else {
                folder.cantRead += 1
                continue
            }
            if delivery == .ignore { continue }

            let contentHash: String?
            if delivery == .content {
                if let nb = noteBytes {
                    contentHash = folderSHA256Hex(nb)
                } else if let raw = try? fileSystem.readFile(
                    bookmarkData: folder.bookmarkData,
                    fallbackPath: folder.canonicalPath,
                    relPath: file.relPath,
                    maxBytes: supported.maxContentBytes
                ) {
                    contentHash = folderSHA256Hex(raw)
                } else {
                    contentHash = nil
                }
            } else {
                contentHash = nil
            }

            let noteText: String? = (kind == .note && delivery == .content)
                ? noteBytes.flatMap(FoldersClassifier.decodeText)
                : nil
            let evMs = min(file.metadata.modifiedMs, nowMs)
            let evStamp = clock.stamp(at: evMs)
            let evID = folderEventID(folderID: folder.id, relPath: file.relPath, verb: .added, eventMs: evMs)

            folder.pending.append(FolderPendingEvent(
                id: evID,
                relPath: file.relPath,
                previousPath: nil,
                verb: .added,
                kind: kind,
                delivery: delivery,
                eventMs: evMs,
                observedMs: nowMs,
                offsetSeconds: evStamp.offsetSeconds,
                window: evStamp.window(),
                windowEndMs: evStamp.windowEndMs(),
                metadata: file.metadata,
                contentHash: contentHash,
                notePayload: noteText
            ))
            folder.files[file.relPath] = FolderTrackedFile(
                relPath: file.relPath,
                identity: file.identity,
                sizeBytes: file.sizeBytes,
                mtimeMs: file.mtimeMs,
                contentHash: contentHash,
                kind: kind,
                delivery: delivery,
                deliveredToJournal: false,
                excludedBeforeSpan: false
            )
            changed = true
        }

        // 4. Modified files: note edits coalesce within 5-minute window; already-delivered docs/transcripts cool down 1 hour.
        for file in modifiedCandidates {
            if Task.isCancelled { return (nowMs, input, 0, false, false, nil, nil, .cancelled) }
            let noteBytes: Data?
            if let limit = FoldersClassifier.classificationLimit(extensionLower: file.metadata.extensionLower, supported: supported),
               file.sizeBytes <= limit
            {
                noteBytes = try? fileSystem.readFile(
                    bookmarkData: folder.bookmarkData,
                    fallbackPath: folder.canonicalPath,
                    relPath: file.relPath,
                    maxBytes: limit
                )
            } else {
                noteBytes = nil
            }
            guard let (kind, delivery) = FoldersClassifier.classifyFile(
                extensionLower: file.metadata.extensionLower,
                sizeBytes: file.sizeBytes,
                isScreenshot: file.isScreenshot,
                noteBytes: noteBytes,
                kinds: folder.kinds,
                supported: supported,
                sharedPhotoPath: sharedPhotoPath
            ) else {
                folder.cantRead += 1
                continue
            }
            if delivery == .ignore { continue }

            let newHash: String?
            if delivery == .content {
                if let nb = noteBytes {
                    newHash = folderSHA256Hex(nb)
                } else if let raw = try? fileSystem.readFile(
                    bookmarkData: folder.bookmarkData,
                    fallbackPath: folder.canonicalPath,
                    relPath: file.relPath,
                    maxBytes: supported.maxContentBytes
                ) {
                    newHash = folderSHA256Hex(raw)
                } else {
                    newHash = nil
                }
            } else {
                newHash = nil
            }

            guard var tracked = folder.files[file.relPath] else { continue }
            tracked.identity = file.identity
            tracked.sizeBytes = file.sizeBytes
            tracked.mtimeMs = file.mtimeMs
            tracked.kind = kind
            tracked.delivery = delivery
            tracked.excludedBeforeSpan = false

            if let newHash, newHash == tracked.contentHash {
                folder.files[file.relPath] = tracked
                continue
            }
            tracked.contentHash = newHash

            let evMs = min(file.metadata.modifiedMs, nowMs)
            let evStamp = clock.stamp(at: evMs)
            let evWindow = evStamp.window()
            let evWindowEnd = evStamp.windowEndMs()

            switch (kind, delivery, tracked.deliveredToJournal) {
            case (.note, .content, _):
                let currentText = noteBytes.flatMap(FoldersClassifier.decodeText)
                let verb: FolderActivityVerb
                let payload: String?
                if let baseline = tracked.lastNoteText, let after = currentText {
                    if FoldersClassifier.netLineDiff(before: baseline, after: after) == nil {
                        // Reverted to baseline before window closed -> drop pending edit.
                        folder.pending.removeAll { $0.relPath == file.relPath && $0.window == evWindow }
                        folder.files[file.relPath] = tracked
                        changed = true
                        continue
                    }
                    verb = .edited
                    payload = after
                } else if let whole = currentText {
                    verb = .added
                    payload = whole
                } else {
                    verb = .edited
                    payload = nil
                }
                folder.pending.removeAll { $0.relPath == file.relPath && $0.window == evWindow }
                folder.pending.append(FolderPendingEvent(
                    id: folderEventID(folderID: folder.id, relPath: file.relPath, verb: verb, eventMs: evMs),
                    relPath: file.relPath,
                    previousPath: nil,
                    verb: verb,
                    kind: .note,
                    delivery: .content,
                    eventMs: evMs,
                    observedMs: nowMs,
                    offsetSeconds: evStamp.offsetSeconds,
                    window: evWindow,
                    windowEndMs: evWindowEnd,
                    metadata: file.metadata,
                    contentHash: newHash,
                    notePayload: payload
                ))
                folder.files[file.relPath] = tracked
                changed = true

            case (.document, .content, true), (.transcript, .content, true):
                if newHash != tracked.lastSentHash {
                    tracked.pendingRevisionSaveMs = evMs
                    tracked.pendingRevisionHash = newHash
                    changed = true
                } else if tracked.pendingRevisionSaveMs != nil || tracked.pendingRevisionHash != nil {
                    // Reverted back to the last delivered bytes during cool-down -> cancel pending revision.
                    tracked.pendingRevisionSaveMs = nil
                    tracked.pendingRevisionHash = nil
                    changed = true
                }
                folder.files[file.relPath] = tracked

            case (.document, .content, false), (.transcript, .content, false):
                folder.pending.removeAll { $0.relPath == file.relPath }
                folder.pending.append(FolderPendingEvent(
                    id: folderEventID(folderID: folder.id, relPath: file.relPath, verb: .added, eventMs: evMs),
                    relPath: file.relPath,
                    previousPath: nil,
                    verb: .added,
                    kind: kind,
                    delivery: .content,
                    eventMs: evMs,
                    observedMs: nowMs,
                    offsetSeconds: evStamp.offsetSeconds,
                    window: evWindow,
                    windowEndMs: evWindowEnd,
                    metadata: file.metadata,
                    contentHash: newHash
                ))
                folder.files[file.relPath] = tracked
                changed = true

            case (_, .metadataOnly, _):
                folder.pending.removeAll { $0.relPath == file.relPath && $0.window == evWindow }
                folder.pending.append(FolderPendingEvent(
                    id: folderEventID(folderID: folder.id, relPath: file.relPath, verb: .edited, eventMs: evMs),
                    relPath: file.relPath,
                    previousPath: nil,
                    verb: .edited,
                    kind: kind,
                    delivery: .metadataOnly,
                    eventMs: evMs,
                    observedMs: nowMs,
                    offsetSeconds: evStamp.offsetSeconds,
                    window: evWindow,
                    windowEndMs: evWindowEnd,
                    metadata: file.metadata
                ))
                folder.files[file.relPath] = tracked
                changed = true

            default:
                folder.files[file.relPath] = tracked
            }
        }

        // 5. Check one-hour revision cool-downs across tracked documents & transcripts.
        let cooldownMs = supported.documentRevisionCooldownMs
        let dueRevisions: [(String, Int64, FolderFileKind, String?)] = folder.files.values.compactMap { tracked in
            guard let saveMs = tracked.pendingRevisionSaveMs,
                  nowMs - saveMs >= cooldownMs
            else { return nil }
            return (tracked.relPath, saveMs, tracked.kind, tracked.pendingRevisionHash)
        }
        for (relPath, saveMs, kind, revHash) in dueRevisions {
            if !folder.kinds.isEnabled(for: kind) && !folder.kinds.other {
                folder.files[relPath]?.pendingRevisionSaveMs = nil
                folder.files[relPath]?.pendingRevisionHash = nil
                changed = true
                continue
            }
            guard let meta = fileSystem.fileMetadata(
                bookmarkData: folder.bookmarkData,
                fallbackPath: folder.canonicalPath,
                relPath: relPath
            ) else { continue }
            let evStamp = clock.stamp(at: saveMs)
            let evID = folderEventID(folderID: folder.id, relPath: relPath, verb: .revised, eventMs: saveMs)
            folder.pending.append(FolderPendingEvent(
                id: evID,
                relPath: relPath,
                previousPath: nil,
                verb: .revised,
                kind: kind,
                delivery: folder.kinds.isEnabled(for: kind) ? .content : .metadataOnly,
                eventMs: saveMs,
                observedMs: nowMs,
                offsetSeconds: evStamp.offsetSeconds,
                window: evStamp.window(),
                windowEndMs: evStamp.windowEndMs(),
                metadata: meta,
                contentHash: revHash,
                isRevision: true
            ))
            folder.files[relPath]?.pendingRevisionSaveMs = nil
            folder.files[relPath]?.pendingRevisionHash = nil
            changed = true
        }

        // 6. Files this app downloaded from iCloud are read now; their downloads go once the journal has them.
        for relPath in arrivedFromCloud where folder.files[relPath] != nil && folder.files[relPath]?.fetchedFromCloud != true {
            folder.files[relPath]?.fetchedFromCloud = true
            // It was waiting on its download, so it counts toward bringing in older files.
            for i in folder.pending.indices where folder.pending[i].relPath == relPath && !folder.pending[i].backfill {
                if folder.backfillTotal == 0 { folder.backfillDone = 0 }
                folder.pending[i].backfill = true
                folder.backfillTotal += 1
            }
            changed = true
        }

        // 7. Keep iCloud downloads going for files that could come in.
        let cloud = Self.planCloudDownloads(
            candidates: cloudCandidates,
            folder: folder,
            fromMs: nil,
            fileSystem: fileSystem,
            fetchBudget: cloudFetchBudget,
            skipPaths: cloudSkipPaths
        )
        let requested: [String]? = cloud.requested.isEmpty ? nil : cloud.requested
        if folder.cloudRequested != requested || folder.cloudWaiting != cloud.waiting {
            folder.cloudRequested = requested
            folder.cloudWaiting = cloud.waiting
            changed = true
        }

        return (nowMs, folder, walk.placeholdersSkipped, changed, cloud.failed, cloud.failedPath, nil, .succeeded)
    }

    /// Decide which iCloud-only files the folder still needs and, when the owner chose to download
    /// from iCloud and `fetchBudget` allows, download them one at a time, newest first (the order
    /// delivery runs in), stopping at the first failure. A file the folder would only describe is
    /// never a candidate here, so it is never downloaded.
    nonisolated static func planCloudDownloads(
        candidates: [FolderWalkedFile],
        folder: FolderRecord,
        fromMs: Int64?,
        fileSystem: any FolderFileSystem,
        fetchBudget: TimeInterval = 0,
        skipPaths: Set<String> = []
    ) -> FolderCloudOutcome {
        let floorMs = fromMs ?? folder.spanFromMs ?? Int64.min
        let previouslyRequested = Set(folder.cloudRequested ?? [])
        var needed: [FolderWalkedFile] = []
        for file in candidates {
            let wanted: Bool
            if let tracked = folder.files[file.relPath] {
                if tracked.deliveredToJournal || tracked.excludedBeforeSpan {
                    // Already handled: only a change made on another device needs the new bytes.
                    wanted = tracked.sizeBytes != file.sizeBytes || tracked.mtimeMs != file.mtimeMs
                } else {
                    // Waiting to go to the journal, but iCloud took the local copy back.
                    wanted = true
                }
            } else {
                wanted = file.metadata.modifiedMs >= floorMs
            }
            if wanted { needed.append(file) }
        }

        var outcome = FolderCloudOutcome(
            requested: needed.map(\.relPath).filter { previouslyRequested.contains($0) }.sorted(),
            waiting: needed.count
        )
        // A paused folder keeps noticing changes but spends nothing on downloads until resumed.
        guard folder.downloadsFromCloudOn, folder.mode != .paused, fetchBudget > 0, !needed.isEmpty else { return outcome }

        let deadline = Date().addingTimeInterval(fetchBudget)
        var fetched: [String] = []
        for file in needed
            .filter({ !skipPaths.contains($0.relPath) })
            .sorted(by: { $0.metadata.modifiedMs > $1.metadata.modifiedMs })
            .prefix(FolderConstants.maxCloudDownloadsPerCheck)
        {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 || Task.isCancelled { break }
            let ok = fileSystem.fetchFromCloud(
                bookmarkData: folder.bookmarkData,
                fallbackPath: folder.canonicalPath,
                relPath: file.relPath,
                timeout: min(FolderConstants.cloudDownloadTimeoutSeconds, max(1, remaining))
            )
            guard ok else {
                outcome.failed = true
                outcome.failedPath = file.relPath
                break
            }
            fetched.append(file.relPath)
        }
        outcome.fetched = fetched.count
        outcome.waiting = max(0, needed.count - fetched.count)
        outcome.requested = Array(Set(outcome.requested).union(fetched)).sorted()
        return outcome
    }

    // MARK: - Delivery

    /// Select the next ready closed five-minute segment across `on` folders (newest window first),
    /// applying delete-before-send check and 63-part chunking.
    func nextDelivery() async -> FolderSegmentDelivery? {
        let nowMs = self.clock.nowMs()
        var available: [(folder: FolderRecord, window: FolderWindow)] = []

        for folder in self.store.ledger.folders {
            guard folder.canDeliver, folder.attention == nil else { continue }
            var windows = Set<FolderWindow>()
            for ev in folder.pending {
                if ev.windowEndMs > nowMs { continue }
                if let retryAt = ev.retryAtMs, retryAt > nowMs { continue }
                if windows.insert(ev.window).inserted { available.append((folder, ev.window)) }
            }
        }
        for (folder, window) in available.sorted(by: { $0.window > $1.window }) {
            if let delivery = await prepareWindow(folder, window: window, nowMs: nowMs) {
                return delivery
            }
        }
        return nil
    }

    private func prepareWindow(_ folder: FolderRecord, window: FolderWindow, nowMs: Int64) async -> FolderSegmentDelivery? {
        let candidates = folder.pending
            .filter { $0.window == window && $0.windowEndMs <= nowMs && ($0.retryAtMs == nil || $0.retryAtMs! <= nowMs) }
            .sorted {
                if $0.eventMs != $1.eventMs { return $0.eventMs < $1.eventMs }
                return $0.relPath < $1.relPath
            }

        let bookmark = folder.bookmarkData
        let fallbackPath = folder.canonicalPath
        let fs = self.fileSystem
        let supported = self.supported

        struct CheckedDelivery: Sendable {
            var selectedEvents: [FolderPendingEvent]
            var contentFiles: [FolderStagedContentFile]
        }

        let checked: CheckedDelivery = await Task.detached(priority: .utility) {
            var payloadBytes: UInt64 = 0
            var selectedEvents: [FolderPendingEvent] = []
            var stagedFiles: [FolderStagedContentFile] = []

            for ev in candidates {
                if selectedEvents.count >= 5_000 { break }
                if ev.verb != .removed && !fs.fileExists(
                    bookmarkData: bookmark,
                    fallbackPath: fallbackPath,
                    relPath: ev.relPath,
                    requireLocal: ev.delivery == .content
                ) {
                    continue
                }
                if ev.delivery != .content {
                    selectedEvents.append(ev)
                    continue
                }
                if stagedFiles.count >= FolderConstants.maxUploadContentParts {
                    continue
                }
                let size = ev.metadata.sizeBytes
                if !stagedFiles.isEmpty && size > (96 * 1024 * 1024) - payloadBytes { continue }
                payloadBytes += min(size, 96 * 1024 * 1024)
                let ext = ev.metadata.extensionLower ?? ""
                let needsConvert = (ev.kind == .screenshot || ev.kind == .photo)
                    && supported.convertibleImageExtensions.contains(ext)
                stagedFiles.append(FolderStagedContentFile(
                    eventID: ev.id,
                    relPath: ev.relPath,
                    kind: ev.kind,
                    extensionLower: ev.metadata.extensionLower,
                    contentHash: ev.contentHash,
                    notePayload: ev.notePayload,
                    isRevision: ev.isRevision,
                    needsImageConvert: needsConvert
                ))
                selectedEvents.append(ev)
            }
            return CheckedDelivery(
                selectedEvents: selectedEvents,
                contentFiles: stagedFiles
            )
        }.value

        guard !checked.selectedEvents.isEmpty,
              let current = self.folder(id: folder.id), current.canDeliver, current.attention == nil,
              current.pending == folder.pending else { return nil }

        return FolderSegmentDelivery(
            folderID: folder.id,
            folderName: folder.name,
            facet: folder.facet?.name,
            kinds: folder.kinds,
            window: window,
            events: checked.selectedEvents,
            contentFiles: checked.contentFiles
        )
    }

    /// Record the journal's reply for a delivered five-minute segment.
    func recordOutcome(delivery: FolderSegmentDelivery, outcome: FolderDeliveryOutcome) {
        let nowMs = self.clock.nowMs()
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == delivery.folderID }) else { return }
        let pendingIDs = Set(self.store.ledger.folders[idx].pending.map(\.id))
        guard delivery.events.allSatisfy({ pendingIDs.contains($0.id) }) else { return }
        let ids = Set(delivery.events.map(\.id))

        switch outcome {
        case .delivered, .deliveredWithRefusedContent:
            let refusedPaths: Set<String>
            if case .deliveredWithRefusedContent(let paths) = outcome {
                refusedPaths = Set(paths)
            } else {
                refusedPaths = []
            }
            var completedBackfill = 0
            var fallbackEvents: [FolderPendingEvent] = []
            var cloudCopiesDone: [String] = []
            let intakeDate = Date(timeIntervalSince1970: Double(nowMs) / 1_000.0)

            for ev in delivery.events {
                if refusedPaths.contains(ev.relPath) && ev.delivery == .content {
                    var metaOnly = ev
                    self.store.ledger.folders[idx].files[ev.relPath]?.lastSentHash = ev.contentHash
                    metaOnly.delivery = .metadataOnly
                    metaOnly.fallbackDetails = true
                    metaOnly.contentHash = nil
                    metaOnly.notePayload = nil
                    metaOnly.retryAtMs = nil
                    fallbackEvents.append(metaOnly)
                    continue
                }
                if ev.fallbackDetails == true { self.store.ledger.folders[idx].fallbackToDetails += 1 }
                if ev.backfill {
                    completedBackfill += 1
                }
                self.store.ledger.folders[idx].itemsTakenIn += 1
                self.store.ledger.folders[idx].lastTakenInMs = nowMs
                self.intake?.recordFolderItem(eventID: ev.id, now: intakeDate)

                if var tracked = self.store.ledger.folders[idx].files[ev.relPath] {
                    tracked.deliveredToJournal = true
                    if let hash = ev.contentHash {
                        tracked.lastSentHash = hash
                    }
                    if ev.kind == .note && ev.delivery == .content, let noteText = ev.notePayload {
                        tracked.lastNoteText = noteText
                    }
                    if tracked.fetchedFromCloud == true {
                        cloudCopiesDone.append(ev.relPath)
                    }
                    self.store.ledger.folders[idx].files[ev.relPath] = tracked
                }
            }

            self.store.ledger.folders[idx].pending.removeAll { ids.contains($0.id) }
            self.store.ledger.folders[idx].pending.append(contentsOf: fallbackEvents)
            self.releaseCloudCopies(folderIndex: idx, relPaths: cloudCopiesDone)
            if completedBackfill > 0 {
                self.store.ledger.folders[idx].backfillDone += completedBackfill
                let remainingBackfill = self.store.ledger.folders[idx].pending.contains { $0.backfill }
                if !remainingBackfill {
                    self.store.ledger.folders[idx].backfillTotal = 0
                    self.store.ledger.folders[idx].backfillDone = 0
                }
            }

        case .allFilesRefused(let paths):
            let refusedSet = Set(paths)
            var converted = 0
            for i in self.store.ledger.folders[idx].pending.indices {
                let ev = self.store.ledger.folders[idx].pending[i]
                guard ids.contains(ev.id) else { continue }
                if ev.delivery == .content && (refusedSet.isEmpty || refusedSet.contains(ev.relPath)) {
                    self.store.ledger.folders[idx].files[ev.relPath]?.lastSentHash = ev.contentHash
                    self.store.ledger.folders[idx].pending[i].delivery = .metadataOnly
                    self.store.ledger.folders[idx].pending[i].fallbackDetails = true
                    self.store.ledger.folders[idx].pending[i].contentHash = nil
                    self.store.ledger.folders[idx].pending[i].notePayload = nil
                    self.store.ledger.folders[idx].pending[i].retryAtMs = nil
                    converted += 1
                }
            }
            if converted == 0 {
                // Already metadata-only and still refused: drop to avoid looping.
                self.store.ledger.folders[idx].pending.removeAll { ids.contains($0.id) }
            }

        case .invalidPermanent:
            self.store.ledger.folders[idx].pending.removeAll { ids.contains($0.id) }

        case .timeCalled:
            // Nothing was offered to the journal. It stays as it is.
            return self.drainOnceAllowedAgain()

        case .hold:
            for i in self.store.ledger.folders[idx].pending.indices {
                if ids.contains(self.store.ledger.folders[idx].pending[i].id) {
                    let step = min(self.store.ledger.folders[idx].pending[i].tries, FolderConstants.retryMs.count - 1)
                    self.store.ledger.folders[idx].pending[i].tries += 1
                    self.store.ledger.folders[idx].pending[i].retryAtMs = nowMs + FolderConstants.retryMs[step]
                }
            }
        }

        self.store.save()
        self.bump()
    }

    private func drainOnceAllowedAgain() {
        guard self.allowedAgainTask == nil else { return }
        self.allowedAgainTask = Task { [weak self, transport] in
            await transport.untilAllowedAgain()
            self?.allowedAgainTask = nil
            await self?.drainPending(allowCloudFetch: false)
        }
    }

    /// Remove the local copies this app downloaded from iCloud once the journal has them and nothing
    /// else waits on their bytes, so bringing in a large iCloud folder doesn't fill the device.
    private func releaseCloudCopies(folderIndex idx: Int, relPaths: [String]) {
        let folder = self.store.ledger.folders[idx]
        let waitingPaths = Set(folder.pending.map(\.relPath))
        let done: [(path: String, size: UInt64, mtimeMs: Int64)] = relPaths.compactMap { path in
            guard !waitingPaths.contains(path),
                  let tracked = folder.files[path],
                  tracked.pendingRevisionSaveMs == nil
            else { return nil }
            return (path, tracked.sizeBytes, tracked.mtimeMs)
        }
        guard !done.isEmpty else { return }
        for item in done {
            self.store.ledger.folders[idx].files[item.path]?.fetchedFromCloud = nil
        }
        let fs = self.fileSystem
        let bookmark = folder.bookmarkData
        let fallbackPath = folder.canonicalPath
        self.cloudReleaseTask = Task.detached(priority: .utility) {
            for item in done {
                fs.releaseCloudDownload(
                    bookmarkData: bookmark,
                    fallbackPath: fallbackPath,
                    relPath: item.path,
                    sizeBytes: item.size,
                    mtimeMs: item.mtimeMs
                )
            }
        }
    }

    /// The owner's choice to download a folder's iCloud-only files. Turning it on checks the folder now.
    func setDownloadsFromCloud(folderID: String, on: Bool) async {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else { return }
        // Turning it off keeps the record of files already downloaded, so their downloads are still removed.
        self.store.ledger.folders[idx].downloadsFromCloud = on
        self.store.save()
        self.bump()
        let mode = self.store.ledger.folders[idx].mode
        if mode == .on || mode == .paused {
            if on {
                await self.scanFolder(folderID: folderID)
                self.ensureActiveLoop()
            }
        }
    }

    /// Drain all ready closed five-minute segments when paired and journal advertises `"folder"`,
    /// then run shared folder-photo sync for opted-in folders when `"folder_photos"` is listed.
    func drainPending(allowCloudFetch: Bool = true) async {
        if self.isDraining || self.isScanning {
            self.drainRequestedAgain = true
            return
        }
        self.isDraining = true
        defer {
            self.isDraining = false
        }

        repeat {
            self.drainRequestedAgain = false
            guard self.isPaired else { break }
            if self.capabilityListed != true || self.folderPhotosCapabilityListed != true {
                let caps = await self.transport.checkCapabilities()
                if let cap = caps.folder {
                    let becameListed = self.capabilityListed != true && cap
                    self.capabilityListed = cap
                    self.bump()
                    if becameListed, let remoteSupported = await self.transport.fetchSupported() {
                        self.supported = remoteSupported
                    }
                }
                if let photoCap = caps.folderPhotos {
                    self.folderPhotosCapabilityListed = photoCap
                    self.bump()
                }
            }
            guard self.capabilityListed == true else { break }

            var deliveredAny = 0
            while !Task.isCancelled && deliveredAny < 200 {
                guard let delivery = await self.nextDelivery() else { break }
                guard self.isPaired, let folder = self.folder(id: delivery.folderID), folder.canDeliver else { break }
                let bookmark = folder.bookmarkData
                let fallbackPath = folder.canonicalPath
                let fs = self.fileSystem
                let supported = self.supported

                self.inFlightCount = 1
                self.bump()
                let generation = self.pairingGeneration
                let outcome = await self.transport.uploadSegment(
                    delivery,
                    supported: supported,
                    canSend: { @MainActor [weak self] in
                        let stillPresent = await Task.detached(priority: .utility) {
                            delivery.events.allSatisfy { event in
                                event.verb == .removed || fs.fileExists(
                                    bookmarkData: bookmark,
                                    fallbackPath: fallbackPath,
                                    relPath: event.relPath,
                                    requireLocal: event.delivery == .content
                                )
                            }
                        }.value
                        guard stillPresent, let self, self.isPaired, self.pairingGeneration == generation,
                              let live = self.folder(id: delivery.folderID), live.canDeliver,
                              live.attention == nil, live.canonicalPath == fallbackPath,
                              live.kinds == delivery.kinds, live.facet?.name == delivery.facet else { return false }
                        let ids = Set(live.pending.map(\.id))
                        return delivery.events.allSatisfy { ids.contains($0.id) }
                    },
                    readContent: { staged in
                        try? fs.readFile(
                            bookmarkData: bookmark,
                            fallbackPath: fallbackPath,
                            relPath: staged.relPath,
                            maxBytes: supported.maxContentBytes
                        )
                    }
                )
                self.inFlightCount = 0
                guard self.pairingGeneration == generation else { break }
                self.recordOutcome(delivery: delivery, outcome: outcome)
                self.onProgressChanged?()
                if outcome == .hold || outcome == .timeCalled {
                    break
                }
                deliveredAny += 1
            }

            if self.folderPhotosCapabilityListed == true && !Task.isCancelled {
                await self.syncAllFolderPhotos(allowRemote: allowCloudFetch)
            }
        } while self.drainRequestedAgain && !Task.isCancelled

        self.isDraining = false
        if self.scanRequestedAgain && !Task.isCancelled {
            self.scanRequestedAgain = false
            await self.scanAll(allowCloudFetch: allowCloudFetch)
        }
    }

    // MARK: - Shared Folder-Photo Sync Engine

    fileprivate nonisolated static func isStillImageExtension(_ ext: String?, supported: FolderSupportedList) -> Bool {
        guard let lower = ext?.lowercased() else { return false }
        return supported.acceptedImageExtensions.contains(lower)
            || supported.convertibleImageExtensions.contains(lower)
    }

    private func ensurePhotoStateLoaded(folderID: String) -> FolderPhotoSyncState? {
        if let existing = self.photoStates[folderID] {
            return existing
        }
        guard let loaded = self.store.loadPhotoSyncState(folderID: folderID) else {
            return nil
        }
        self.photoStates[folderID] = loaded
        return loaded
    }

    private func scheduleFolderPhotoSync(folderID: String) {
        let prev = self.photoSyncTasks[folderID]
        let task = Task { [weak self] in
            if let prev { await prev.value }
            guard let self else { return }
            let allowRemote = self.folder(id: folderID)?.downloadsFromCloudOn ?? false
            await self.syncFolderPhotos(folderID: folderID, allowRemote: allowRemote)
        }
        self.photoSyncTasks[folderID] = task
    }

    private func schedulePendingPhotoTurnOffFlush() {
        let prev = self.pendingPhotoTurnOffTask
        let task = Task { [weak self] in
            if let prev { await prev.value }
            guard let self else { return }
            await self.flushPendingPhotoTurnOffs()
        }
        self.pendingPhotoTurnOffTask = task
    }

    func flushPendingPhotoTurnOffs() async {
        guard self.isPaired, !self.store.ledger.pendingPhotoTurnOffs.isEmpty else { return }
        if self.folderPhotosCapabilityListed != true {
            let caps = await self.transport.checkCapabilities()
            if let photoCap = caps.folderPhotos {
                self.folderPhotosCapabilityListed = photoCap
                self.bump()
            }
        }
        guard self.folderPhotosCapabilityListed == true else { return }

        let ids = self.store.ledger.pendingPhotoTurnOffs.sorted()
        let generation = self.pairingGeneration
        let adapter = IOSFolderPhotoTransportAdapter(transport: self.transport)
        await FolderPhotoSyncRunner.flushPendingTurnOffs(
            folderIDs: ids,
            transport: adapter,
            isCurrent: { @MainActor [weak self] in
                guard let self else { return false }
                return self.isPaired && self.pairingGeneration == generation
            },
            onCleared: { @MainActor [weak self] fid in
                guard let self else { return }
                self.store.ledger.pendingPhotoTurnOffs.remove(fid)
                self.store.save()
                self.bump()
            },
            onDisabled: { @MainActor [weak self] in
                guard let self else { return }
                self.folderPhotosCapabilityListed = false
                self.bump()
            }
        )
    }

    func syncAllFolderPhotos(allowRemote: Bool = true) async {
        await self.flushPendingPhotoTurnOffs()
        guard self.isPaired, self.folderPhotosCapabilityListed == true else { return }
        let targets = self.store.ledger.folders.filter {
            ($0.mode == .on || $0.mode == .paused) && $0.sharedPhotoPathActive && $0.attention == nil
        }
        for folder in targets {
            if Task.isCancelled { break }
            await self.syncFolderPhotos(folderID: folder.id, allowRemote: allowRemote && folder.downloadsFromCloudOn)
        }
    }

    func syncFolderPhotos(folderID: String, allowRemote: Bool) async {
        await self.flushPendingPhotoTurnOffs()
        guard self.isPaired else { return }
        if self.folderPhotosCapabilityListed != true {
            let caps = await self.transport.checkCapabilities()
            if let cap = caps.folder { self.capabilityListed = cap }
            if let photoCap = caps.folderPhotos { self.folderPhotosCapabilityListed = photoCap }
            self.bump()
        }
        guard self.folderPhotosCapabilityListed == true else { return }
        guard self.activePhotoSyncTokens[folderID] == nil else { return }
        guard let initialFolder = self.folder(id: folderID),
              initialFolder.mode == .on || initialFolder.mode == .paused,
              initialFolder.sharedPhotoPathActive,
              initialFolder.attention == nil
        else { return }
        guard let initialState = self.ensurePhotoStateLoaded(folderID: folderID) else {
            return // Fail closed on corrupt per-folder photo state file.
        }
        let nowMs = self.clock.nowMs()
        if let retryAfter = initialState.retryAfterMs, nowMs < retryAfter {
            return
        }

        let passToken = UUID()
        self.activePhotoSyncTokens[folderID] = passToken
        defer {
            if self.activePhotoSyncTokens[folderID] == passToken {
                self.activePhotoSyncTokens.removeValue(forKey: folderID)
            }
        }

        let expectedEpoch = self.photoStateEpoch[folderID] ?? 0
        let host = IOSFolderPhotoSyncHost(
            engine: self,
            folderID: folderID,
            expectedEpoch: expectedEpoch,
            generation: self.pairingGeneration,
            expectedCanonicalPath: initialFolder.canonicalPath,
            bookmarkData: initialFolder.bookmarkData,
            isCloudProvider: initialFolder.isCloudProvider,
            allowRemotePass: allowRemote,
            fileSystem: self.fileSystem,
            supported: self.supported,
            counters: self.photoIOCounters
        )
        let adapter = IOSFolderPhotoTransportAdapter(transport: self.transport)
        await FolderPhotoSyncRunner.runPass(
            deviceName: self.deviceNameProvider(),
            deviceKind: self.deviceKind,
            host: host,
            transport: adapter
        )
    }

    fileprivate func livePhotoPolicy(
        folderID: String,
        expectedEpoch: UInt64,
        generation: UInt64,
        expectedCanonicalPath: String,
        allowRemotePass: Bool
    ) -> FolderPhotoLivePolicy? {
        guard self.isPaired,
              self.folderPhotosCapabilityListed == true,
              self.pairingGeneration == generation,
              (self.photoStateEpoch[folderID] ?? 0) == expectedEpoch,
              !self.store.corruptPhotoStateFolderIDs.contains(folderID),
              let live = self.folder(id: folderID),
              live.canonicalPath == expectedCanonicalPath,
              live.mode == .on || live.mode == .paused,
              live.sharedPhotoPathActive,
              live.attention == nil
        else { return nil }

        let canTransfer = live.mode == .on
        return FolderPhotoLivePolicy(
            folderID: live.id,
            displayName: live.name,
            interpretation: live.photoInterpretation,
            keepOriginals: live.keepOriginals,
            facet: live.facet?.name,
            isPaused: live.mode == .paused,
            canSyncMetadata: true,
            canTransferPixels: canTransfer,
            allowRemoteCloudFetch: canTransfer && allowRemotePass && live.downloadsFromCloudOn,
            configGeneration: self.photoConfigGen[folderID] ?? 0
        )
    }

    fileprivate func loadPhotoStateForRunner(
        folderID: String,
        expectedEpoch: UInt64,
        generation: UInt64,
        expectedCanonicalPath: String
    ) -> FolderPhotoSyncState? {
        guard self.pairingGeneration == generation,
              (self.photoStateEpoch[folderID] ?? 0) == expectedEpoch,
              let live = self.folder(id: folderID),
              live.canonicalPath == expectedCanonicalPath,
              live.mode == .on || live.mode == .paused,
              live.sharedPhotoPathActive,
              live.attention == nil
        else { return nil }
        return self.ensurePhotoStateLoaded(folderID: folderID)
    }

    fileprivate func commitPhotoStateFromRunner(
        _ state: FolderPhotoSyncState,
        folderID: String,
        expectedEpoch: UInt64,
        generation: UInt64,
        expectedCanonicalPath: String,
        status: PhotoCollectionStatus?
    ) -> Bool {
        guard self.pairingGeneration == generation,
              (self.photoStateEpoch[folderID] ?? 0) == expectedEpoch,
              !self.store.corruptPhotoStateFolderIDs.contains(folderID),
              let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }),
              self.store.ledger.folders[idx].canonicalPath == expectedCanonicalPath,
              self.store.ledger.folders[idx].mode == .on || self.store.ledger.folders[idx].mode == .paused,
              self.store.ledger.folders[idx].sharedPhotoPathActive,
              self.store.ledger.folders[idx].attention == nil
        else { return false }

        var next = state
        if let status {
            next.hydrateStatus(status)
        }
        guard self.store.savePhotoSyncState(next, folderID: folderID) else {
            return false
        }
        self.photoStates[folderID] = next
        if let status {
            let opted = status.isPhotoHistoryOptedIn
            if self.store.ledger.folders[idx].photoHistoryOptedIn != opted {
                self.store.ledger.folders[idx].photoHistoryOptedIn = opted
                self.store.save()
            }
        }
        self.bump()
        return true
    }

    fileprivate func markFolderPhotosDisabledFromRunner(generation: UInt64) {
        guard self.pairingGeneration == generation else { return }
        self.folderPhotosCapabilityListed = false
        self.bump()
    }

    fileprivate func schedulePhotoRetryFromRunner(folderID: String, expectedEpoch: UInt64, milliseconds: Int64) {
        guard (self.photoStateEpoch[folderID] ?? 0) == expectedEpoch,
              var state = self.photoStates[folderID]
        else { return }
        state.retryAfterMs = self.clock.nowMs() + milliseconds
        self.photoStates[folderID] = state
    }

    private func bump() {
        self.revision &+= 1
    }

#if DEBUG
    /// Optional UI-test hook (Option A) so view/UI test fixtures can seed synthetic folder-photo
    /// states cleanly without modifying `FoldersEngine.swift`.
    static var uiTestPhotoStateHandler: (@MainActor (FoldersEngine, String) -> Bool)? = nil

    /// Deterministic debug seeder for synthetic folder-photo UI/view test fixtures.
    func seedUITestFolderPhotoState(
        folders: [FolderRecord],
        capabilityListed: Bool? = true,
        folderPhotosCapabilityListed: Bool?,
        photoStates: [String: FolderPhotoSyncState] = [:],
        facets: [FolderFacet] = []
    ) {
        self.store.ledger.folders = folders
        self.capabilityListed = capabilityListed
        self.folderPhotosCapabilityListed = folderPhotosCapabilityListed
        self.photoStates = photoStates
        self.facets = facets
        self.facetsAvailability = .ready
        self.bump()
    }

    /// Deterministic UI test state seeding (uses temporary directories so live scans succeed).
    func applyUITestState(_ mode: String) {
        if let handler = Self.uiTestPhotoStateHandler, handler(self, mode) {
            return
        }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstone-ui-test-folders", isDirectory: true)
        switch mode {
        case "populated":
            let dir1 = base.appendingPathComponent("reading-pdfs", isDirectory: true)
            let dir2 = base.appendingPathComponent("meeting-notes", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir1, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
            self.store.ledger.folders = [
                FolderRecord(
                    id: "reading-pdfs-11111111",
                    name: "reading-pdfs",
                    displayLabel: "reading-pdfs",
                    bookmarkData: nil,
                    canonicalPath: dir1.path,
                    mode: .on,
                    returning: true,
                    kinds: .allOn,
                    facet: FolderFacet(name: "side-projects", title: "side projects", color: "#9A5B25"),
                    itemsTakenIn: 34,
                    lastTakenInMs: self.clock.nowMs() - 12 * 60 * 1_000,
                    lastCheckedMs: self.clock.nowMs() - 60 * 1_000
                ),
                FolderRecord(
                    id: "meeting-notes-22222222",
                    name: "meeting-notes",
                    displayLabel: "meeting-notes",
                    bookmarkData: nil,
                    canonicalPath: dir2.path,
                    mode: .paused,
                    returning: true,
                    kinds: .allOn,
                    facet: FolderFacet(name: "work", title: "work", color: "#2E6F9E"),
                    itemsTakenIn: 19,
                    lastTakenInMs: self.clock.nowMs() - 24 * 60 * 60 * 1_000,
                    lastCheckedMs: self.clock.nowMs() - 2 * 60 * 1_000
                ),
            ]
            self.capabilityListed = true
            self.facets = [
                FolderFacet(name: "side-projects", title: "side projects", color: "#9A5B25"),
                FolderFacet(name: "work", title: "work", color: "#2E6F9E"),
            ]
            self.facetsAvailability = .ready
            self.bump()
        case "attention":
            self.store.ledger.folders = [
                FolderRecord(
                    id: "field-docs-33333333",
                    name: "field-docs",
                    displayLabel: "field-docs",
                    bookmarkData: nil,
                    canonicalPath: base.appendingPathComponent("missing-field-docs", isDirectory: true).path,
                    mode: .on,
                    returning: true,
                    kinds: .allOn,
                    attention: .bookmarkInvalid
                ),
            ]
            self.capabilityListed = true
            self.bump()
        default:
            break
        }
    }
#endif
}

/// Thin iOS transport binding bridging `FoldersTransport` to `FolderPhotoSyncTransport`.
private nonisolated struct IOSFolderPhotoTransportAdapter: FolderPhotoSyncTransport {
    let transport: any FoldersTransport

    private static func mapResult<T>(_ result: FolderPhotoHTTPResult<T>) -> FolderPhotoRouteOutcome<T> {
        switch result {
        case .ok(let value): return .ok(value)
        case .folderPhotosDisabled: return .disabled
        case .scanRestartRequired: return .scanRestart
        case .scanBusy(let ms): return .busy(retryAfterSeconds: Double(ms) / 1000.0)
        case .retryable(_, let ms):
            if let ms { return .busy(retryAfterSeconds: Double(ms) / 1000.0) }
            return .transient
        case .permanentFailure(let code, let reason): return .rejected(statusCode: code, reasonCode: reason)
        }
    }

    func postScanStart(_ request: FolderPhotoScanStartRequest) async -> FolderPhotoRouteOutcome<FolderPhotoScanStartResponse> {
        Self.mapResult(await self.transport.postFolderPhotoScanStart(request))
    }

    func postScanBatch(_ request: FolderPhotoScanBatchRequest) async -> FolderPhotoRouteOutcome<FolderPhotoScanBatchResponse> {
        Self.mapResult(await self.transport.postFolderPhotoScanBatch(request))
    }

    func postScanFinish(_ request: FolderPhotoScanFinishRequest) async -> FolderPhotoRouteOutcome<FolderPhotoScanFinishResponse> {
        Self.mapResult(await self.transport.postFolderPhotoScanFinish(request))
    }

    func postScanChanges(_ request: FolderPhotoScanChangesRequest) async -> FolderPhotoRouteOutcome<FolderPhotoScanChangesResponse> {
        Self.mapResult(await self.transport.postFolderPhotoScanChanges(request))
    }

    func postConfigure(_ request: FolderPhotoConfigureRequest) async -> FolderPhotoRouteOutcome<PhotoCollectionStatus> {
        Self.mapResult(await self.transport.postFolderPhotoConfigure(request))
    }

    func fetchStatus(folderID: String) async -> FolderPhotoRouteOutcome<FolderPhotoStatusResponse> {
        Self.mapResult(await self.transport.fetchFolderPhotoStatus(folderID: folderID))
    }

    func fetchWanted(folderID: String, limit: Int) async -> FolderPhotoRouteOutcome<FolderPhotoWantedResponse> {
        Self.mapResult(await self.transport.fetchFolderPhotoWanted(folderID: folderID, limit: limit))
    }

    func postNonCopy(_ request: PhotoNonCopyReport) async -> FolderPhotoRouteOutcome<FolderPhotoNonCopyResponse> {
        Self.mapResult(await self.transport.postFolderPhotoNonCopy(request))
    }

    func uploadPixels(
        filename: String,
        bytes: Data,
        metaPhoto: MetaPhotoUpload,
        capturedAt: String?,
        isCurrent: @escaping @concurrent @Sendable () async -> Bool
    ) async -> FolderPhotoPixelUploadOutcome {
        switch await self.transport.uploadFolderPhotoPixels(
            filename: filename,
            bytes: bytes,
            metaPhoto: metaPhoto,
            capturedAt: capturedAt,
            canSend: { await isCurrent() }
        ) {
        case .ack(let ack): return .ack(ack)
        case .folderPhotosDisabled: return .disabled
        case .scanRestartRequired: return .scanRestart
        case .retryable(_, let ms):
            if let ms { return .busy(retryAfterSeconds: Double(ms) / 1000.0) }
            return .transient
        case .permanentFailure(let code, let reason): return .rejected(statusCode: code, reasonCode: reason)
        }
    }
}

/// Thin iOS host binding bridging `FoldersEngine` + `FolderFileSystem` to `FolderPhotoSyncHost`
/// with live epoch/folder checks at every effect and commit.
private nonisolated struct IOSFolderPhotoSyncHost: FolderPhotoSyncHost, @unchecked Sendable {
    weak var engine: FoldersEngine?
    let folderID: String
    let expectedEpoch: UInt64
    let generation: UInt64
    let expectedCanonicalPath: String
    let bookmarkData: Data?
    let isCloudProvider: Bool
    let allowRemotePass: Bool
    let fileSystem: any FolderFileSystem
    let supported: FolderSupportedList
    let counters: FolderPhotoIOCounters

    func livePolicy() async -> FolderPhotoLivePolicy? {
        await MainActor.run {
            self.engine?.livePhotoPolicy(
                folderID: self.folderID,
                expectedEpoch: self.expectedEpoch,
                generation: self.generation,
                expectedCanonicalPath: self.expectedCanonicalPath,
                allowRemotePass: self.allowRemotePass
            )
        }
    }

    func loadState() async -> FolderPhotoSyncState? {
        await MainActor.run {
            self.engine?.loadPhotoStateForRunner(
                folderID: self.folderID,
                expectedEpoch: self.expectedEpoch,
                generation: self.generation,
                expectedCanonicalPath: self.expectedCanonicalPath
            )
        }
    }

    func latestStateForMerge() async -> FolderPhotoSyncState? {
        await self.loadState()
    }

    func commitState(_ state: FolderPhotoSyncState, status: PhotoCollectionStatus?) async -> Bool {
        await MainActor.run {
            self.engine?.commitPhotoStateFromRunner(
                state,
                folderID: self.folderID,
                expectedEpoch: self.expectedEpoch,
                generation: self.generation,
                expectedCanonicalPath: self.expectedCanonicalPath,
                status: status
            ) ?? false
        }
    }

    func performWalkAndProbes(state: FolderPhotoSyncState) async -> FolderPhotoWalkProbeOutcome? {
        let fs = self.fileSystem
        let supported = self.supported
        let bookmark = self.bookmarkData
        let fallbackPath = self.expectedCanonicalPath
        let isCloud = self.isCloudProvider
        let edge = FolderPhotoEdgeIOS(
            fileSystem: fs,
            bookmarkData: bookmark,
            fallbackPath: fallbackPath,
            isCloudProvider: isCloud,
            counters: self.counters
        )
        return await Task.detached(priority: .utility) { () -> FolderPhotoWalkProbeOutcome? in
            guard let walk = try? fs.walk(
                bookmarkData: bookmark,
                fallbackPath: fallbackPath,
                isCloudProvider: isCloud
            ) else {
                return nil
            }
            let allWalked: [FolderPhotoWalkedFile] = walk.files.map { file in
                let ino = file.identity.flatMap { ident -> FolderPhotoInode? in
                    guard let dev = ident.device, let inode = ident.inode else { return nil }
                    return FolderPhotoInode(device: dev, inode: inode)
                }
                return FolderPhotoWalkedFile(
                    relativePath: file.relPath,
                    inode: ino,
                    sizeBytes: file.sizeBytes,
                    mtimeMs: file.mtimeMs,
                    isPlaceholder: file.isPlaceholder
                )
            }
            let photoFiles: [FolderPhotoWalkedFile] = walk.files.compactMap { file -> FolderPhotoWalkedFile? in
                guard !file.isScreenshot,
                      FoldersEngine.isStillImageExtension(file.metadata.extensionLower, supported: supported)
                else { return nil }
                let ino = file.identity.flatMap { ident -> FolderPhotoInode? in
                    guard let dev = ident.device, let inode = ident.inode else { return nil }
                    return FolderPhotoInode(device: dev, inode: inode)
                }
                return FolderPhotoWalkedFile(
                    relativePath: file.relPath,
                    inode: ino,
                    sizeBytes: file.sizeBytes,
                    mtimeMs: file.mtimeMs,
                    isPlaceholder: file.isPlaceholder
                )
            }
            var working = state
            let probes = working.planMetadataProbes(
                allWalkedFiles: allWalked,
                photoFiles: photoFiles,
                allowRemote: false
            )
            var results: [FolderPhotoMetadataProbeResult] = []
            results.reserveCapacity(probes.count)
            for probe in probes {
                if Task.isCancelled { break }
                let outcome = edge.inspectMetadata(
                    relativePath: probe.relativePath,
                    sidecarPath: probe.sidecarPath,
                    sidecarState: probe.sidecarState,
                    allowRemote: false
                )
                results.append(FolderPhotoMetadataProbeResult(relativePath: probe.relativePath, outcome: outcome))
            }
            let changed = working.applyWalkAndProbes(
                allWalkedFiles: allWalked,
                photoFiles: photoFiles,
                probeResults: results,
                completeListing: walk.complete,
                downedSubmounts: Array(walk.deferredPaths)
            )
            return FolderPhotoWalkProbeOutcome(state: working, completeListing: walk.complete, changed: changed)
        }.value
    }

    func prepareWanted(
        candidateID: String,
        state: FolderPhotoSyncState,
        allowRemote: Bool
    ) async -> (state: FolderPhotoSyncState, outcome: FolderPhotoWantedPreparationOutcome) {
        let edge = FolderPhotoEdgeIOS(
            fileSystem: self.fileSystem,
            bookmarkData: self.bookmarkData,
            fallbackPath: self.expectedCanonicalPath,
            isCloudProvider: self.isCloudProvider,
            counters: self.counters
        )
        return await Task.detached(priority: .utility) {
            var mutable = state
            let res = mutable.prepareWantedUpload(candidateID: candidateID, edge: edge, allowRemote: allowRemote)
            return (mutable, res)
        }.value
    }

    func releaseCloudDownload(relativePath: String, sizeBytes: UInt64, mtimeMs: Int64) async {
        let fs = self.fileSystem
        let bookmark = self.bookmarkData
        let fallbackPath = self.expectedCanonicalPath
        Task.detached(priority: .utility) {
            fs.releaseCloudDownload(
                bookmarkData: bookmark,
                fallbackPath: fallbackPath,
                relPath: relativePath,
                sizeBytes: sizeBytes,
                mtimeMs: mtimeMs
            )
        }
    }

    func markFolderPhotosDisabled() async {
        await MainActor.run {
            self.engine?.markFolderPhotosDisabledFromRunner(generation: self.generation)
        }
    }

    func scheduleRetryAfter(milliseconds: Int64) async {
        await MainActor.run {
            self.engine?.schedulePhotoRetryFromRunner(
                folderID: self.folderID,
                expectedEpoch: self.expectedEpoch,
                milliseconds: milliseconds
            )
        }
    }
}
