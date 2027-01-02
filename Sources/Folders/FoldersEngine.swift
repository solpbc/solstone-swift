// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import Observation
import SolstoneMobile
import SolstonePhotosCore

nonisolated private let foldersEngineLog = Logger(subsystem: "app.solstone.swift", category: "folders")

/// Pending inline prompt shown on the folders list when picking a folder triggers
/// an overlap warning, already-added notice, or OS/provider refusal.
nonisolated enum FoldersPickerNotice: Equatable, Sendable {
    case alreadyAdded(folderID: String, name: String)
    case overlap(probe: FolderProbeResult, target: FolderOverlapTarget)
    case refusedLocal
    case refusedProvider
    /// The list can't be read or replaced right now, so nothing can be added to it.
    case notSaved
}

/// Home tile summary derived from all configured folders using worst-signal-wins rollup.
nonisolated struct FoldersTileRollup: Equatable, Sendable {
    var state: SourceState
    var subtext: String?
    var showsSubtext: Bool
}

/// Which of a folder's waiting changes can go now. The journal ignores a change older than the
/// one it holds for a note, so one note's changes go oldest first. Other files don't wait.
nonisolated struct FolderSendOrder: Sendable {
    /// Changes that can go now, oldest first.
    private(set) var ready: [FolderPendingEvent] = []
    /// Oldest changes that a newer change to the same note is waiting for.
    private(set) var inTheWay: [FolderPendingEvent] = []
    /// When the next change with nothing ahead of it is due.
    private(set) var nextDueMs: Int64? = nil
    /// Changes to send alone, by window. One bad file holds its whole window, so a note that has
    /// used up its retry steps there goes on its own once another window is waiting for it.
    private var alone: [FolderWindow: FolderPendingEvent] = [:]

    init(_ pending: [FolderPendingEvent], nowMs: Int64) {
        struct Ahead {
            var window: FolderWindow
            var isReady: Bool
            /// The oldest change waiting to that note.
            var first: Int
        }
        var ahead: [String: Ahead] = [:]
        var followed = Set<Int>()
        var followedLater = Set<Int>()
        let oldestFirst = pending.indices.sorted { (pending[$0].eventMs, $0) < (pending[$1].eventMs, $1) }
        var ready = Set<Int>()
        /// When the newest text waiting at each name was written.
        var newestText: [String: Int64] = [:]
        for index in oldestFirst where pending[index].notePayload != nil {
            newestText[pending[index].relPath] = pending[index].eventMs
        }
        for index in oldestFirst {
            let event = pending[index]
            if event.replacesNote, newestText[event.relPath] != nil { continue }
            let dueMs = max(event.windowEndMs, event.retryAtMs ?? 0)
            let older = event.isOrdered ? event.paths.compactMap { ahead[$0] } : []
            let isReady = dueMs <= nowMs && older.allSatisfy { $0.isReady && $0.window == event.window }
            if isReady { ready.insert(index) }
            if older.isEmpty { self.nextDueMs = min(self.nextDueMs ?? dueMs, dueMs) }
            guard event.isOrdered else { continue }
            for held in older {
                followed.insert(held.first)
                if pending[held.first].window != event.window { followedLater.insert(held.first) }
            }
            let first = older.map(\.first).min { pending[$0].eventMs < pending[$1].eventMs } ?? index
            for path in event.paths {
                ahead[path] = Ahead(window: event.window, isReady: isReady, first: first)
            }
        }
        // A document goes with the note text at its name only when it is the newer of the two. It has
        // no other place in the order, because its time is when it was saved, not when it was seen.
        for (index, event) in pending.enumerated() where event.replacesNote {
            guard let textMs = newestText[event.relPath], let last = ahead[event.relPath] else { continue }
            if max(event.windowEndMs, event.retryAtMs ?? 0) <= nowMs, textMs < event.eventMs,
               last.isReady, last.window == event.window
            {
                ready.insert(index)
            }
            followed.insert(last.first)
            if pending[last.first].window != event.window { followedLater.insert(last.first) }
        }
        self.ready = oldestFirst.filter(ready.contains).map { pending[$0] }
        self.inTheWay = followed.map { pending[$0] }
        for index in oldestFirst where followedLater.contains(index) {
            let event = pending[index]
            guard event.tries >= FolderConstants.retryMs.count, self.alone[event.window] == nil,
                  max(event.windowEndMs, event.retryAtMs ?? 0) <= nowMs
            else { continue }
            self.alone[event.window] = event
        }
    }

    /// What to try sending for one window, in turn.
    func batches(in window: FolderWindow) -> [[FolderPendingEvent]] {
        let together = self.ready.filter { $0.window == window }
        return (self.alone[window].map { [[$0]] } ?? []) + [together]
    }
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
    @ObservationIgnored var journalDeliveries: JournalDeliveryRecord?
    /// Notified on the main actor after each uploaded folder segment settles so background
    /// progress observers advance monotonically during multi-segment folder drains.
    @ObservationIgnored var onProgressChanged: (@MainActor () -> Void)? = nil

    /// Monotonic counter incremented on every state mutation so SwiftUI views observe all changes.
    private(set) var revision: UInt64 = 0
    private(set) var supported: FolderSupportedList = .default
    /// Whether the paired journal has said which kinds it takes. Until then a chat can look like a
    /// note, so nothing in a folder is sent.
    private var hasJournalList = false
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

    /// What a failed save held. Only the owner's own choice is shown to them.
    nonisolated private enum Unsaved { case choice, record }
    /// Set while the list on disk is behind, and by what.
    @ObservationIgnored private var unsavedList: Unsaved?
    /// Folders whose photo state on disk is behind, and by what.
    @ObservationIgnored private var unsavedPhotoStates: [String: Unsaved] = [:]
    /// Photo state to delete once the list that no longer needs it is saved.
    @ObservationIgnored private var photoStatesToDelete = Set<String>()
    /// iCloud downloads to remove once the list that says the journal has them is saved.
    @ObservationIgnored private var cloudReleasesOwed: [@Sendable () -> Void] = []
    /// Whether the list with a new pairing's return to first setup isn't saved.
    @ObservationIgnored private var isSetupOwed = false
    /// Tries again while something isn't saved or the list can't be read, even with every folder off.
    @ObservationIgnored private var retryTask: Task<Void, Never>?

    private var photoStates: [String: FolderPhotoSyncState] = [:]
    private var photoSyncTasks: [String: Task<Void, Never>] = [:]
    private var activePhotoSyncTokens: [String: UUID] = [:]
    private var photoSyncRequestedAgain: [String: Bool] = [:]
    private var pendingPhotoTurnOffTask: Task<Void, Never>? = nil
    private var photoStateEpoch: [String: UInt64] = [:]
    private var photoConfigGen: [String: UInt64] = [:]
    private var softwareChoiceEpoch: [String: UInt64] = [:]
    private(set) var softwarePackagesRechecking: Set<String> = []

    func isRecheckingSoftwarePackages(for folderID: String) -> Bool {
        _ = self.revision
        return self.softwarePackagesRechecking.contains(folderID)
    }

    private func bumpPhotoStateEpoch(for folderID: String) {
        self.photoStateEpoch[folderID, default: 0] &+= 1
    }

    private func bumpSoftwareChoiceEpoch(for folderID: String) {
        self.softwareChoiceEpoch[folderID, default: 0] &+= 1
    }

    private func bumpPhotoConfigGen(for folderID: String) {
        self.photoConfigGen[folderID, default: 0] &+= 1
    }

    /// Photos each folder's last look left unread until the journal says how they may go.
    private var photosWaitingForAnswer: [String: Int] = [:]

    private var isScanning = false
    private var scanRequestedAgain = false
    private var isDraining = false
    private var drainRequestedAgain = false
    /// A drain is choosing what to send, sending it or recording the reply.
    private var isSending = false
    /// Whether the last check of an upload, the final one being just before it leaves, stopped it.
    @ObservationIgnored private var isUploadStopped = false
    /// Folders to look through between two sends, asked for while one was out.
    private var foldersToScan = Set<String>()
    /// Folders whose last look couldn't list everything.
    @ObservationIgnored private var partlyListed = Set<String>()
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
        case detectorFailed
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
        self.isSetupOwed = store.isSetupOwed
        if store.isLoaded { self.takeInList() }
    }

    /// Right after the list is read: puts right what an earlier version left in it, lets go of photo
    /// state no folder needs, and asks again for the setup a new pairing owes.
    private func takeInList() {
        for index in self.store.ledger.folders.indices {
            self.store.ledger.folders[index].dropStaleChanges()
            self.store.ledger.folders[index].dateAfterRemovals(clock: self.clock)
            self.store.ledger.folders[index].applyKindChoices()
        }
        self.store.deleteStrayPhotoStates()
        if self.isSetupOwed { self.restartFirstSetup() }
    }

    /// Take in whether the journal has folder photos. Once it does, only the details of an opted-in
    /// folder's waiting photos go.
    private func recordFolderPhotosAnswer(_ isListed: Bool) {
        self.folderPhotosCapabilityListed = isListed
        guard isListed else { return }
        var changed = false
        for idx in self.store.ledger.folders.indices where self.store.ledger.folders[idx].sharedPhotoPathActive {
            if self.store.ledger.folders[idx].downgradePendingPhotoContentToMetadataOnly() { changed = true }
        }
        if changed { self.saveList() }
    }

    /// An opted-in folder's photos go whole only to a journal that said it can't take folder photos.
    private func sendsPhotoBytes(_ folder: FolderRecord) -> Bool {
        !folder.sharedPhotoPathActive || self.folderPhotosCapabilityListed == false
    }

    /// Until the journal says whether it takes folder photos, an opted-in folder's photos wait unread.
    private func holdsPhotos(_ folder: FolderRecord) -> Bool {
        folder.sharedPhotoPathActive && self.folderPhotosCapabilityListed == nil
    }

    private func sendable(_ folder: FolderRecord) -> [FolderPendingEvent] {
        self.sendsPhotoBytes(folder) ? folder.pending : folder.pending.filter { !$0.isPhotoContent }
    }

    // MARK: - Saving

    /// Whether a choice of the owner's still isn't saved. It already counts either way.
    var isChoiceUnsaved: Bool {
        _ = self.revision
        return self.unsavedList == .choice || self.unsavedPhotoStates.values.contains(.choice)
    }

    /// Whether something still has to be saved, or the list read.
    private var isCatchUpOwed: Bool {
        self.store.fault == .unreadable || self.unsavedList != nil || !self.unsavedPhotoStates.isEmpty
    }

    /// Save the list. One that can't be saved is tried again until it is.
    @discardableResult
    private func saveList(_ what: Unsaved = .record) -> Bool {
        guard self.store.isLoaded else { return false }
        guard self.store.save() else {
            if self.unsavedList != .choice { self.unsavedList = what }
            self.ensureRetryLoop()
            return false
        }
        self.unsavedList = nil
        for id in self.photoStatesToDelete { self.store.deletePhotoSyncState(folderID: id) }
        self.photoStatesToDelete.removeAll()
        if !self.cloudReleasesOwed.isEmpty {
            let owed = self.cloudReleasesOwed
            self.cloudReleasesOwed.removeAll()
            self.cloudReleaseTask = Task.detached(priority: .utility) { for release in owed { release() } }
        }
        // Photo state is tried again on its own. Waiting for it here would ask for the setup again
        // after the owner had finished it.
        if self.isSetupOwed {
            self.isSetupOwed = false
            self.store.isSetupOwed = false
        }
        return true
    }

    /// Save a folder's photo state, already in place here. One that can't be saved is tried again too.
    @discardableResult
    private func savePhotoState(_ state: FolderPhotoSyncState, folderID: String, _ what: Unsaved = .record) -> Bool {
        guard self.store.savePhotoSyncState(state, folderID: folderID) else {
            if self.unsavedPhotoStates[folderID] != .choice { self.unsavedPhotoStates[folderID] = what }
            self.ensureRetryLoop()
            return false
        }
        self.unsavedPhotoStates[folderID] = nil
        return true
    }

    /// Read or save what couldn't be until now. Says whether the list is back.
    @discardableResult
    private func catchUp() -> Bool {
        guard self.isCatchUpOwed else { return false }
        var isListBack = false
        if self.store.fault == .unreadable {
            self.store.load()
            if self.store.isLoaded {
                isListBack = true
                // As when the app starts: the journal hasn't been asked about what this list holds.
                self.supported = .default
                self.hasJournalList = false
                self.capabilityListed = nil
                self.folderPhotosCapabilityListed = nil
                if self.pickerNotice == .notSaved { self.pickerNotice = nil }
                self.takeInList()
                self.ensureActiveLoop()
            }
        }
        for id in self.unsavedPhotoStates.keys.sorted() {
            if let state = self.photoStates[id] { self.savePhotoState(state, folderID: id) }
        }
        if self.unsavedList != nil { self.saveList() }
        self.bump()
        return isListBack
    }

    private func ensureRetryLoop() {
        guard self.appIsActive, self.isCatchUpOwed, self.retryTask == nil else { return }
        self.retryTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.retryTask = nil } }
            while !Task.isCancelled {
                guard let interval = self?.activePollIntervalSeconds else { return }
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
                guard let self, self.isCatchUpOwed else { return }
                if self.catchUp() { await self.foreground() }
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
        return self.savedPhotoState(folderID: id)?.hasHeldOutPhotoHistory == true
            || self.folder(id: id)?.photoInventoryOwed == true
    }

    func olderPhotoHistoryScanned(for id: String) -> Bool {
        _ = self.revision
        return self.savedPhotoState(folderID: id)?.olderPhotoHistoryScanned ?? false
    }

    func recognizedExport(for id: String) -> RecognizedExportHint? {
        _ = self.revision
        return self.photoStates[id]?.lastStatus?.recognizedExport
            ?? self.savedPhotoState(folderID: id)?.recognizedExport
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
    /// (for future arrivals only). Photos already queued go as details once the journal takes folder photos.
    /// Returns false when the choice couldn't be saved.
    @discardableResult
    func setPhotoPath(id: String, enabled: Bool, includeHistory: Bool = false) -> Bool {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == id }) else { return false }
        let wasOn = self.store.ledger.folders[idx].photoPathOptedIn
        // While its state can't be read, nothing takes the place of what it keeps out.
        if enabled, wasOn, self.ensurePhotoStateLoaded(folderID: id) == nil { return false }
        self.bumpPhotoStateEpoch(for: id)
        if enabled {
            self.store.ledger.folders[idx].photoPathOptedIn = true
            if self.folderPhotosCapabilityListed == true {
                self.store.ledger.folders[idx].downgradePendingPhotoContentToMetadataOnly()
            }
            self.store.ledger.pendingPhotoTurnOffs.remove(id)
            var state = (wasOn ? self.photoStates[id] : nil) ?? self.newPhotoState()
            let isConfigured = self.store.ledger.folders[idx].mode == .on || self.store.ledger.folders[idx].mode == .paused
            if isConfigured && !includeHistory {
                state.optInExistingFolder(existing: self.store.ledger.folders[idx].knownPhotoFiles)
                state.markExplicitActivation()
                // The saved list misses files that are only in iCloud, unread or just written.
                self.store.ledger.folders[idx].photoInventoryOwed = true
            } else {
                state.prepareNewFolderSetup()
                if isConfigured {
                    state.markExplicitActivation()
                }
                self.store.ledger.folders[idx].photoInventoryOwed = nil
            }
            self.store.ledger.folders[idx].photoHistoryOptedIn = false
            self.store.ledger.folders[idx].photoAwaitingInitialRange = nil
            self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = nil
            self.photoStates[id] = state
            self.photoStatesToDelete.remove(id)
            let isStateSaved = self.savePhotoState(state, folderID: id, .choice)
            self.previewsByFolderID.removeValue(forKey: id)
            let isSaved = self.saveList(.choice) && isStateSaved
            self.bump()
            if isConfigured, isSaved {
                self.scheduleFolderPhotoSync(folderID: id)
            }
            return isSaved
        } else {
            self.store.ledger.folders[idx].photoPathOptedIn = false
            self.store.ledger.folders[idx].photoHistoryOptedIn = false
            self.store.ledger.folders[idx].photoAwaitingInitialRange = nil
            self.store.ledger.folders[idx].photoInventoryOwed = nil
            self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = nil
            self.store.ledger.pendingPhotoTurnOffs.insert(id)
            self.letGoOfPhotoState(folderID: id)
            self.previewsByFolderID.removeValue(forKey: id)
            let isSaved = self.saveList(.choice)
            self.bump()
            self.schedulePendingPhotoTurnOffFlush()
            return isSaved
        }
    }

    /// The saved list still goes with the saved state, so that is deleted once a list without it is saved.
    private func letGoOfPhotoState(folderID: String) {
        self.photoStates.removeValue(forKey: folderID)
        self.unsavedPhotoStates.removeValue(forKey: folderID)
        self.photoStatesToDelete.insert(folderID)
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
            self.savePhotoState(state, folderID: id, .choice)
        }
        self.saveList(.choice)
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
            self.savePhotoState(state, folderID: id, .choice)
        }
        self.saveList(.choice)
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
        self.letOlderPhotosIn(idx: idx, state)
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
        self.letOlderPhotosIn(idx: idx, state)
        self.bump()
        let mode = self.store.ledger.folders[idx].mode
        if self.store.ledger.folders[idx].sharedPhotoPathActive && (mode == .on || mode == .paused) {
            self.scheduleFolderPhotoSync(folderID: id)
        }
    }

    /// The owner asked for older photos, so which ones were there first no longer matters.
    private func letOlderPhotosIn(idx: Int, _ state: FolderPhotoSyncState) {
        let id = self.store.ledger.folders[idx].id
        self.photoStates[id] = state
        self.savePhotoState(state, folderID: id, .choice)
        guard self.store.ledger.folders[idx].photoInventoryOwed != nil
            || self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes != nil
            || self.store.ledger.folders[idx].photoAwaitingInitialRange != nil
        else { return }
        // A look or a photo pass that is running still holds everything out.
        self.bumpPhotoStateEpoch(for: id)
        self.store.ledger.folders[idx].photoInventoryOwed = nil
        self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = nil
        self.store.ledger.folders[idx].photoAwaitingInitialRange = nil
        self.saveList(.choice)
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

    var wantsBackgroundRefresh: Bool { self.hasFolderToWatch || self.isCatchUpOwed }

    private var hasFolderToWatch: Bool {
        self.store.ledger.folders.contains { $0.mode == .on || $0.mode == .paused || ($0.canDeliver && !$0.pending.isEmpty) }
    }

    /// The full inventory for transfers, including open windows and blocked work.
    var waitingCount: Int {
        _ = self.revision
        return self.store.ledger.folders
            .filter(\.canDeliver)
            .reduce(0) { $0 + self.waiting(in: $1) }
    }

    private func waiting(in folder: FolderRecord) -> Int {
        folder.pending.count + (self.holdsPhotos(folder) ? self.photosWaitingForAnswer[folder.id] ?? 0 : 0)
    }

    private func hasRefusedPhoto(in folder: FolderRecord) -> Bool {
        guard folder.mode != .off, folder.sharedPhotoPathActive,
              let photos = self.savedPhotoState(folderID: folder.id), photos.lastStatus?.state != "off"
        else { return false }
        return photos.eligibleWantedCount < photos.pendingWanted.count
    }

    var hasRefusedPhoto: Bool {
        _ = self.revision
        guard self.store.isLoaded else { return false }
        return self.store.ledger.folders.contains { self.hasRefusedPhoto(in: $0) }
    }

    var hasRefusedItem: Bool {
        _ = self.revision
        guard self.store.isLoaded else { return false }
        return self.store.ledger.folders.contains { folder in
            guard folder.mode != .off else { return false }
            return self.hasRefusedPhoto(in: folder)
                || folder.cantRead > 0
                || !(folder.refusedFiles ?? []).isEmpty
        }
    }

    /// Whether a folder keeps something `waitingCount` leaves out: returning setup awaiting confirmation,
    /// opted-in iCloud files still waiting to download, what a paused folder found, or photos the
    /// journal asked for, or chose for a stopped folder, that haven't gone. Those count until the journal says it doesn't take folder photos,
    /// and so does a list that can't be read or used. Without any list there is nothing to keep.
    var holdsUncounted: Bool {
        _ = self.revision
        if !self.store.isLoaded { return true }
        return self.store.ledger.folders.contains { folder in
            guard folder.mode != .off else { return false }
            if folder.mode == .settingUp && folder.returning { return true }
            if folder.mode != .settingUp && folder.downloadsFromCloudOn
                && ((folder.cloudWaiting ?? 0) > 0 || !(folder.cloudRequested ?? []).isEmpty)
            {
                return true
            }
            if !folder.canDeliver, self.waiting(in: folder) > 0 { return true }
            guard self.folderPhotosCapabilityListed != false, folder.sharedPhotoPathActive else { return false }
            let photos = self.savedPhotoState(folderID: folder.id)
            return (photos?.eligibleWantedCount ?? 0) > 0 || self.keepsChosenPhotos(stopped: folder, photos?.statusSummary?.rawStatus)
        }
    }

    /// The journal can have chosen photos it hasn't asked for yet, and it doesn't ask while a folder is stopped.
    /// Its own number also has photos this device said it can't copy, so it isn't used while the folder is on.
    /// A paused folder's status is still fetched, so it counts until the first answer after a launch. That of a
    /// folder that needs attention isn't.
    private func keepsChosenPhotos(stopped folder: FolderRecord, _ status: PhotoCollectionStatus?) -> Bool {
        guard let status else { return folder.mode == .paused && folder.attention == nil && self.isPaired }
        let isStopped = folder.mode == .paused || folder.attention != nil || status.state == "paused"
        return isStopped && status.state != "off" && status.counts.waitingOnDevice > 0
    }

    /// Before pairing the count opens the local inventory. After pairing show only closed
    /// windows. A retry changes the next attempt, never the number waiting.
    var displayWaitingCount: Int {
        _ = self.revision
        guard self.isPaired else { return self.waitingCount }
        let nowMs = self.clock.nowMs()
        return self.store.ledger.folders.reduce(0) { $0 + self.sealedWaiting(in: $1, nowMs: nowMs) }
    }

    func displayWaitingCount(for folder: FolderRecord) -> Int {
        guard self.isPaired else { return folder.pending.count }
        return self.sealedWaiting(in: folder, nowMs: self.clock.nowMs())
    }

    private func sealedWaiting(in folder: FolderRecord, nowMs: Int64) -> Int {
        guard folder.canDeliver, folder.attention == nil, self.capabilityListed != false else { return 0 }
        let sendsPhotoBytes = self.sendsPhotoBytes(folder)
        return folder.pending.count { $0.windowEndMs <= nowMs && (sendsPhotoBytes || !$0.isPhotoContent) }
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
            capabilityListed: self.capabilityListed,
            waitingCount: self.displayWaitingCount
        )
    }

    nonisolated static func computeTileRollup(
        folders: [FolderRecord],
        isPaired: Bool,
        capabilityListed: Bool?,
        waitingCount: @autoclosure () -> Int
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
            let totalWaiting = waitingCount()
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
        self.catchUp()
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
    func confirmOverlappingFolder(probe: FolderProbeResult, target: FolderOverlapTarget) -> String? {
        self.pickerNotice = nil
        return self.insertFolder(from: probe, overlap: target)
    }

    private func insertFolder(from probe: FolderProbeResult, overlap: FolderOverlapTarget?) -> String? {
        guard self.store.isLoaded || self.store.startNewList() else {
            self.pickerNotice = .notSaved
            self.bump()
            return nil
        }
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
            var state = self.newPhotoState()
            state.prepareNewFolderSetup()
            self.photoStates[id] = state
            self.photoStatesToDelete.remove(id)
            self.savePhotoState(state, folderID: id, .choice)
        }
        self.saveList(.choice)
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
        if self.store.ledger.folders[idx].canonicalPath != probe.canonicalPath { self.store.ledger.folders[idx].inventory = nil }
        self.store.ledger.folders[idx].canonicalPath = probe.canonicalPath
        self.store.ledger.folders[idx].isCloudProvider = probe.isCloudProvider
        self.store.ledger.folders[idx].attention = nil
        if previousCanonical != newCanonical {
            if self.store.ledger.folders[idx].photoPathOptedIn {
                self.bumpPhotoStateEpoch(for: folderID)
                // The same folder at a new place: it is scanned again, and what was held out still is.
                if var state = self.ensurePhotoStateLoaded(folderID: folderID) {
                    state.handleScanRestart()
                    state.needsWalkBeforeFullScan = true
                    self.photoStates[folderID] = state
                    self.savePhotoState(state, folderID: folderID, .choice)
                }
                self.store.ledger.folders[idx].photoHistoryOptedIn = false
                self.store.ledger.folders[idx].photoAwaitingInitialRange = nil
            }
            self.store.ledger.folders[idx].excludedPackages = nil
            self.store.ledger.folders[idx].silentExcludedPackages = nil
            self.store.ledger.folders[idx].softwareSpanPrefixes = nil
            self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = nil
            self.softwarePackagesRechecking.remove(folderID)
            self.bumpSoftwareChoiceEpoch(for: folderID)
        }
        self.previewsByFolderID.removeValue(forKey: folderID)
        self.transientWalkFailureCount[folderID] = 0
        self.saveList(.choice)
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
        if nowSharedActive, self.folderPhotosCapabilityListed == true {
            self.store.ledger.folders[idx].downgradePendingPhotoContentToMetadataOnly()
        }
        if wasSharedActive && !nowSharedActive {
            self.bumpPhotoStateEpoch(for: folderID)
            self.store.ledger.pendingPhotoTurnOffs.insert(folderID)
            self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = nil
            self.store.ledger.folders[idx].photoAwaitingInitialRange = nil
            self.photoStates[folderID]?.lastStatus = nil
            self.schedulePendingPhotoTurnOffFlush()
        } else if !wasSharedActive && nowSharedActive {
            self.bumpPhotoStateEpoch(for: folderID)
            self.store.ledger.pendingPhotoTurnOffs.remove(folderID)
            self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = nil
            self.store.ledger.folders[idx].photoAwaitingInitialRange = nil
            if var state = self.ensurePhotoStateLoaded(folderID: folderID) {
                state.requestExplicitReenable()
                self.photoStates[folderID] = state
                self.savePhotoState(state, folderID: folderID, .choice)
            }
            let mode = self.store.ledger.folders[idx].mode
            if mode == .on || mode == .paused {
                self.scheduleFolderPhotoSync(folderID: folderID)
            }
        }
        self.previewsByFolderID.removeValue(forKey: folderID)
        self.transientWalkFailureCount[folderID] = 0
        self.saveList(.choice)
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
                self.savePhotoState(state, folderID: folderID, .choice)
            }
            let mode = self.store.ledger.folders[idx].mode
            if mode == .on || mode == .paused {
                self.scheduleFolderPhotoSync(folderID: folderID)
            }
        }
        self.saveList(.choice)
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
                self.savePhotoState(state, folderID: folderID, .choice)
            }
            self.scheduleFolderPhotoSync(folderID: folderID)
        }
        self.saveList(.choice)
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
                self.savePhotoState(state, folderID: folderID, .choice)
            }
        }
        self.saveList(.choice)
        self.bump()
        await self.scanAll()
        await self.drainPending()
    }

    func turnOff(folderID: String) {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else { return }
        let hadPhotoPath = self.store.ledger.folders[idx].photoPathOptedIn
        self.store.ledger.folders[idx].mode = .off
        self.store.ledger.folders[idx].inventory = nil
        self.store.ledger.folders[idx].pausedBeforeSetup = nil
        self.store.ledger.folders[idx].pending.removeAll()
        // A document edit kept from an earlier pairing was waiting too.
        for (path, file) in self.store.ledger.folders[idx].files
            where !file.deliveredToJournal && file.pendingRevisionSaveMs != nil
        {
            self.store.ledger.folders[idx].files[path]?.pendingRevisionSaveMs = nil
            self.store.ledger.folders[idx].files[path]?.pendingRevisionHash = nil
        }
        self.store.ledger.folders[idx].backfillTotal = 0
        self.store.ledger.folders[idx].backfillDone = 0
        self.store.ledger.folders[idx].cantRead = 0
        self.store.ledger.folders[idx].refusedFiles = nil
        self.store.ledger.folders[idx].attention = nil
        self.store.ledger.folders[idx].softwareSpanPrefixes = nil
        self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = nil
        self.softwarePackagesRechecking.remove(folderID)
        self.bumpSoftwareChoiceEpoch(for: folderID)
        self.transientWalkFailureCount[folderID] = 0
        if hadPhotoPath {
            self.bumpPhotoStateEpoch(for: folderID)
            self.store.ledger.pendingPhotoTurnOffs.insert(folderID)
            self.photoStates[folderID]?.lastStatus = nil
            self.schedulePendingPhotoTurnOffFlush()
        }
        self.saveList(.choice)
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
                self.savePhotoState(state, folderID: folderID, .choice)
            }
        }
        self.previewsByFolderID.removeValue(forKey: folderID)
        self.transientWalkFailureCount[folderID] = 0
        self.saveList(.choice)
        self.bump()
    }

    func removeFolder(folderID: String) {
        let hadPhotoPath = self.store.ledger.folders.first(where: { $0.id == folderID })?.photoPathOptedIn == true
        self.bumpPhotoStateEpoch(for: folderID)
        self.store.ledger.folders.removeAll { $0.id == folderID }
        self.previewsByFolderID.removeValue(forKey: folderID)
        self.softwarePackagesRechecking.remove(folderID)
        self.softwareChoiceEpoch.removeValue(forKey: folderID)
        self.transientWalkFailureCount.removeValue(forKey: folderID)
        self.letGoOfPhotoState(folderID: folderID)
        if hadPhotoPath {
            self.store.ledger.pendingPhotoTurnOffs.insert(folderID)
            self.schedulePendingPhotoTurnOffFlush()
        }
        self.saveList(.choice)
        self.bump()
    }

    /// Pairing principle 9: a new journal pairing returns active/paused folders to first setup
    /// while preserving the owner's folder bookmarks, kind switches, and facet choices.
    /// The confirmed outbox follows the new pairing once its mark is confirmed, and so does a
    /// document edit still in its one-hour wait, unless the folder was off.
    func restartFirstSetup() {
        self.pairingGeneration &+= 1
        // Only the save at the end finishes this.
        self.isSetupOwed = false
        self.store.isSetupOwed = true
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
            self.store.ledger.folders[idx].backfillDone = 0
            self.store.ledger.folders[idx].refreshBackfillProgress()
            self.store.ledger.folders[idx].cantRead = 0
            self.store.ledger.folders[idx].refusedFiles = nil
            // The folder page's "only its details came in" count is the earlier journal's answer.
            self.store.ledger.folders[idx].fallbackToDetails = 0
            self.store.ledger.folders[idx].spanFromMs = nil
            self.store.ledger.folders[idx].inventory = nil
            self.store.ledger.folders[idx].photoHistoryOptedIn = false
            self.store.ledger.folders[idx].photoAwaitingInitialRange = nil
            self.store.ledger.folders[idx].softwareSpanPrefixes = nil
            self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = nil
            for key in self.store.ledger.folders[idx].files.keys {
                self.store.ledger.folders[idx].files[key]?.deliveredToJournal = false
                self.store.ledger.folders[idx].files[key]?.lastSentHash = nil
                self.store.ledger.folders[idx].files[key]?.lastNoteText = nil
                self.store.ledger.folders[idx].files[key]?.lastNoteMs = nil
                self.store.ledger.folders[idx].files[key]?.excludedSoftwarePackage = nil
                if self.store.ledger.folders[idx].pausedBeforeSetup == nil {
                    self.store.ledger.folders[idx].files[key]?.pendingRevisionSaveMs = nil
                    self.store.ledger.folders[idx].files[key]?.pendingRevisionHash = nil
                }
            }
            self.store.ledger.folders[idx].leftNames = nil
            let fid = self.store.ledger.folders[idx].id
            self.bumpPhotoStateEpoch(for: fid)
            if var state = self.ensurePhotoStateLoaded(folderID: fid) {
                state.restartSetup()
                self.photoStates[fid] = state
                self.savePhotoState(state, folderID: fid)
            }
        }
        self.store.ledger.pendingPhotoTurnOffs.removeAll()
        self.activePhotoSyncTokens.removeAll()
        self.photoSyncRequestedAgain.removeAll()
        self.previewsByFolderID.removeAll()
        self.softwarePackagesRechecking.removeAll()
        self.capabilityListed = nil
        self.folderPhotosCapabilityListed = nil
        self.hasJournalList = false
        self.facets = []
        self.facetsAvailability = self.isPaired ? .offline : .unpaired
        self.isSetupOwed = true
        self.saveList()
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
        let generation = self.pairingGeneration
        let caps = await self.transport.checkCapabilities()
        // What the journal before this pairing takes says nothing about the new one.
        guard self.pairingGeneration == generation else { return }
        if let cap = caps.folder {
            self.capabilityListed = cap
        }
        if let photoCap = caps.folderPhotos {
            self.recordFolderPhotosAnswer(photoCap)
        }
        if self.capabilityListed == true {
            await self.loadSupportedList()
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

    /// Ask the paired journal which kinds it takes, and go by that from here on. Without an answer, the
    /// last one still holds. A note found under another list can be a transcript or a document by this
    /// one, so waiting text is sorted in the same step and never goes as what it was.
    private func loadSupportedList() async {
        let generation = self.pairingGeneration
        guard let list = await self.transport.fetchSupported(), generation == self.pairingGeneration else { return }
        guard list != self.supported else {
            self.hasJournalList = true
            return
        }
        let waiting = Set(self.store.ledger.folders.flatMap(\.pending).compactMap { FolderWaitingText($0) })
        let kinds = await Self.runFolderWork(priority: .userInitiated) {
            var found: [FolderWaitingText: FolderFileKind] = [:]
            for text in waiting { found[text] = text.kind(by: list) }
            return found
        }
        guard generation == self.pairingGeneration else { return }
        self.supported = list
        self.hasJournalList = true
        var didChange = false
        for idx in self.store.ledger.folders.indices {
            // Text that began waiting meanwhile is read here.
            if self.store.ledger.folders[idx].sortWaitingText(by: { kinds[$0] ?? $0.kind(by: list) }) { didChange = true }
            if self.store.ledger.folders[idx].readUnknownKindsAgain(by: list) {
                self.foldersToScan.insert(self.store.ledger.folders[idx].id)
                didChange = true
            }
        }
        if didChange { self.saveList() }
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
        let choiceEpochAtStart = self.softwareChoiceEpoch[folderID] ?? 0
        let needsMetadata = self.previewsByFolderID[folderID] == nil || self.capabilityListed == nil
        self.previewsByFolderID[folderID] = nil
        self.bump()
        defer {
            if self.previewRequests[folderID] == request {
                if (self.softwareChoiceEpoch[folderID] ?? 0) == choiceEpochAtStart,
                   self.folder(id: folderID)?.mode == .settingUp
                {
                    self.softwarePackagesRechecking.remove(folderID)
                }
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
        let includeSoftware = folder.includesSoftwarePackages
        let choiceEpoch = self.softwareChoiceEpoch[folderID] ?? 0
        let sharedPhotoPath = folder.sharedPhotoPathActive && self.folderPhotosCapabilityListed == true
        let downloadsFromCloud = folder.downloadsFromCloudOn
        let alreadyDelivered = Set(folder.files.values.filter(\.deliveredToJournal).map(\.relPath))
        let supported = self.supported
        let clock = self.clock
        let fs = self.fileSystem

        struct PreviewPrepared: Sendable {
            var summary: FolderPreviewSummary
            var estimateItems: [FolderEstimateItem]
            var refreshedBookmark: Data?
            var excludedPackages: [String]
            var silentExcludedPackages: [String]
        }

        let computed: PreviewPrepared = await Self.runFolderWork(priority: .userInitiated) {
            let stamp = clock.now()
            let fromMs = range.startMs(nowMs: stamp.ms, timeZone: clock.timeZone)
            var walk: FolderWalkOutcome
            do {
                walk = try fs.walk(
                    bookmarkData: bookmark,
                    fallbackPath: fallbackPath,
                    isCloudProvider: isCloud,
                    includeSoftwarePackages: includeSoftware
                )
            } catch {
                var failed = FolderPreviewSummary(range: range)
                failed.failed = true
                return PreviewPrepared(
                    summary: failed,
                    estimateItems: [],
                    refreshedBookmark: nil,
                    excludedPackages: [],
                    silentExcludedPackages: []
                )
            }

            let previewExcluded: [String]
            let previewSilent: [String]
            if !includeSoftware {
                let (mergedExcluded, mergedSilent, effectiveRetire) = Self.reconcileExcludedPackages(
                    folder: folder,
                    walk: walk
                )
                if !effectiveRetire.isEmpty {
                    walk.files.removeAll { FolderSoftwarePackages.pathUnderPrefixesCI($0.relPath, prefixes: effectiveRetire) }
                }
                previewExcluded = mergedExcluded
                previewSilent = mergedSilent
            } else {
                previewExcluded = []
                previewSilent = []
            }

            var summary = FolderPreviewSummary(
                range: range,
                oldestMs: range == .everything ? nil : fromMs,
                newestMs: range == .everything ? nil : stamp.ms,
                unreadable: walk.unreadable,
                placeholdersSkipped: walk.placeholdersSkipped,
                excludedPackages: previewExcluded
            )
            var windows = Set<FolderWindow>()
            var days = Set<String>()
            var contentThoughts = 0
            var estimateItems: [FolderEstimateItem] = []

            for file in walk.files {
                if Task.isCancelled {
                    return PreviewPrepared(
                        summary: summary,
                        estimateItems: [],
                        refreshedBookmark: nil,
                        excludedPackages: previewExcluded,
                        silentExcludedPackages: previewSilent
                    )
                }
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
            return PreviewPrepared(
                summary: summary,
                estimateItems: estimateItems,
                refreshedBookmark: walk.refreshedBookmark,
                excludedPackages: previewExcluded,
                silentExcludedPackages: previewSilent
            )
        }

        guard !Task.isCancelled, self.previewRequests[folderID] == request, self.pairingGeneration == generation,
              (self.softwareChoiceEpoch[folderID] ?? 0) == choiceEpoch,
              self.folder(id: folderID)?.kinds == kinds else { return nil }
        if self.supported != supported {
            guard retryMetadata else { return nil }
            return await self.computePreview(folderID: folderID, range: range, retryMetadata: false)
        }
        var summary = computed.summary
        let estimateItems = computed.estimateItems
        if let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) {
            var ledgerDirty = false
            if let refreshed = computed.refreshedBookmark {
                self.store.ledger.folders[idx].bookmarkData = refreshed
                ledgerDirty = true
            }
            if self.store.ledger.folders[idx].mode == .settingUp {
                self.softwarePackagesRechecking.remove(folderID)
                if !summary.failed {
                    if !includeSoftware {
                        let nextExcluded: [String]? = computed.excludedPackages.isEmpty ? nil : computed.excludedPackages
                        let nextSilent: [String]? = computed.silentExcludedPackages.isEmpty ? nil : computed.silentExcludedPackages
                        if self.store.ledger.folders[idx].excludedPackages != nextExcluded
                            || self.store.ledger.folders[idx].silentExcludedPackages != nextSilent
                        {
                            self.store.ledger.folders[idx].excludedPackages = nextExcluded
                            self.store.ledger.folders[idx].silentExcludedPackages = nextSilent
                            ledgerDirty = true
                        }
                    } else if self.store.ledger.folders[idx].excludedPackages != nil
                        || self.store.ledger.folders[idx].silentExcludedPackages != nil
                    {
                        self.store.ledger.folders[idx].excludedPackages = nil
                        self.store.ledger.folders[idx].silentExcludedPackages = nil
                        ledgerDirty = true
                    }
                }
            }
            if ledgerDirty {
                self.saveList()
            }
        }

        if !summary.failed && self.isPaired {
            if self.capabilityListed == true,
               let remoteEstimate = await self.transport.fetchEstimate(folderID: folderID, items: estimateItems)
            {
                summary.estimate = remoteEstimate
            }
        }

        guard !Task.isCancelled, self.previewRequests[folderID] == request, self.pairingGeneration == generation,
              (self.softwareChoiceEpoch[folderID] ?? 0) == choiceEpoch,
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

    /// Confirm setup or `bring in older files` for one folder. Transitions folder to `.on`, unless it
    /// is paused, enqueues eligible existing files within `range` without duplicating already-delivered items,
    /// and starts delivery.
    @discardableResult
    func confirmFolder(folderID: String, range: FolderBackfillRange) async -> Bool {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }),
              self.store.ledger.folders[idx].mode != .off
        else {
            return false
        }
        guard self.store.ledger.folders[idx].kinds.anySelected else {
            return false
        }

        let initial = self.store.ledger.folders[idx]
        let generation = self.pairingGeneration
        let includeSoftware = initial.includesSoftwarePackages
        let choiceEpoch = self.softwareChoiceEpoch[folderID] ?? 0
        let bookmark = self.store.ledger.folders[idx].bookmarkData
        let fallbackPath = self.store.ledger.folders[idx].canonicalPath
        let isCloud = self.store.ledger.folders[idx].isCloudProvider
        let kinds = self.store.ledger.folders[idx].kinds
        let sharedPhotoPath = self.store.ledger.folders[idx].sharedPhotoPathActive
            && self.folderPhotosCapabilityListed == true
        let holdsPhotos = self.holdsPhotos(self.store.ledger.folders[idx])
        let existingFiles = self.store.ledger.folders[idx].files
        // A removal, or a rename with no content, doesn't bring the journal the file at that path.
        let waitingPaths = Set(self.store.ledger.folders[idx].pending.filter {
            $0.verb != .removed && ($0.verb != .renamed || $0.delivery == .content)
        }.map(\.relPath))
        let leftMs = self.store.ledger.folders[idx].timesLeft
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
            var inventory: FolderInventory
            var cloud: FolderCloudOutcome
            var excludedPackages: [String]?
            var silentExcludedPackages: [String]?
            var effectiveRetire: [String]
            var softwareSpanPrefixes: [String]?
            var retiredCloudCopies: [(path: String, size: UInt64, mtimeMs: Int64)]
        }

        let prepared: ConfirmPrepared? = await Self.runFolderWork(priority: .userInitiated) {
            let stamp = clock.now()
            let fromMs = range.startMs(nowMs: stamp.ms, timeZone: clock.timeZone)
            guard var walk = try? fs.walk(
                bookmarkData: bookmark,
                fallbackPath: fallbackPath,
                isCloudProvider: isCloud,
                includeSoftwarePackages: includeSoftware
            ) else {
                return nil
            }
            var workingRecord = initial
            workingRecord.files = existingFiles
            let nextExcluded: [String]?
            let nextSilent: [String]?
            let effectiveRetire: [String]
            let retiredCloudCopies: [(path: String, size: UInt64, mtimeMs: Int64)]
            if !includeSoftware {
                let (mergedExcluded, mergedSilent, retire) = Self.reconcileExcludedPackages(
                    folder: initial,
                    walk: walk
                )
                if !retire.isEmpty {
                    walk.files.removeAll { FolderSoftwarePackages.pathUnderPrefixesCI($0.relPath, prefixes: retire) }
                }
                nextExcluded = mergedExcluded.isEmpty ? nil : mergedExcluded
                nextSilent = mergedSilent.isEmpty ? nil : mergedSilent
                effectiveRetire = retire
                retiredCloudCopies = Self.retireSoftwarePackages(in: &workingRecord, retirePrefixes: retire).cloudReleases
            } else {
                nextExcluded = nil
                nextSilent = nil
                effectiveRetire = []
                retiredCloudCopies = []
            }
            var updatedFiles = workingRecord.files
            var cantRead = walk.unreadable
            var newEvents: [FolderPendingEvent] = []
            var cloudCandidates: [FolderWalkedFile] = []

            for file in walk.files {
                if Task.isCancelled { return nil }
                if waitingPaths.contains(file.relPath) { continue }
                // An edit in its one-hour wait was already confirmed. The next look carries on from it.
                if let existing = updatedFiles[file.relPath],
                   existing.deliveredToJournal || existing.pendingRevisionSaveMs != nil
                {
                    if includeSoftware && existing.isExcludedSoftwarePackage {
                        updatedFiles[file.relPath]?.excludedSoftwarePackage = nil
                    }
                    continue
                }
                let sight = (initial.inventory ?? FolderInventory()).sight(
                    file.relPath, modified: file.metadata.modifiedMs, now: stamp.ms,
                    known: initial.mode == .settingUp || initial.files[file.relPath] != nil
                )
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
                if holdsPhotos, Self.mayBePhoto(file, supported: supported) {
                    // Left unread and out of the list, so the look after the journal's answer finds it new.
                    updatedFiles[file.relPath] = nil
                    continue
                }
                if file.isPlaceholder && FoldersClassifier.couldBeContent(
                    extensionLower: file.metadata.extensionLower,
                    sizeBytes: file.sizeBytes,
                    kinds: kinds,
                    supported: supported,
                    sharedPhotoPath: sharedPhotoPath
                ) {
                    // Comes in once its download finishes, on a later check. An earlier choice may have
                    // left it out as too old, which would keep it from being downloaded.
                    updatedFiles[file.relPath] = nil
                    cloudCandidates.append(file)
                    continue
                }

                let noteBytes: Data?
                do {
                    noteBytes = try Self.bytesToClassify(
                        file, bookmarkData: bookmark, fallbackPath: fallbackPath, supported: supported, fileSystem: fs
                    )
                } catch {
                    // The next look finds it new.
                    updatedFiles[file.relPath] = nil
                    cantRead += 1
                    continue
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
                        updatedFiles[file.relPath] = nil
                        cantRead += 1
                        continue
                    }
                } else {
                    contentHash = nil
                }

                let noteText: String? = (kind == .note && delivery == .content)
                    ? noteBytes.flatMap(FoldersClassifier.decodeText)
                    : nil

                let evMs = Self.changeMs(
                    fileMs: sight.atMs,
                    last: kind == .note ? leftMs[file.relPath] : nil,
                    nowMs: stamp.ms
                )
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
                    alreadyThere: sight.alreadyThere,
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

            var planned = workingRecord
            planned.files = updatedFiles
            let cloud = Self.planCloudDownloads(
                candidates: cloudCandidates,
                folder: planned,
                fromMs: fromMs,
                fileSystem: fs
            )

            let walkedPaths = Set(walk.files.map(\.relPath))
            var confirmDeferred = walk.deferredPaths
                .union(walk.skippedPaths)
                .union(walk.unreachablePrefixes)
            var confirmClearableSpan: [String] = []
            if !includeSoftware {
                confirmDeferred.formUnion(effectiveRetire)
            } else {
                let spanPrefixes = initial.softwareSpanPrefixSet
                var keptSpan: Set<String> = []
                for prefix in spanPrefixes {
                    let blocked = walk.unreachablePrefixes.contains { FolderSoftwarePackages.prefixesOverlapCI(prefix, $0) }
                    if blocked {
                        keptSpan.insert(prefix)
                    } else {
                        confirmClearableSpan.append(prefix)
                    }
                }
                confirmDeferred.formUnion(keptSpan)
            }
            var nextInventory = (initial.inventory ?? FolderInventory()).recording(
                walkedPaths,
                deferred: confirmDeferred,
                files: updatedFiles,
                now: stamp.ms,
                complete: walk.complete
            )
            var nextSpanPrefixes = initial.softwareSpanPrefixes
            if includeSoftware && !confirmClearableSpan.isEmpty {
                let dropKeys = updatedFiles.compactMap { key, tracked -> String? in
                    guard tracked.isExcludedSoftwarePackage,
                          !walkedPaths.contains(key),
                          !walk.deferredPaths.contains(key),
                          !walk.skippedPaths.contains(where: { FolderSoftwarePackages.pathInPrefixCI(key, prefix: $0) }),
                          FolderSoftwarePackages.pathUnderPrefixesCI(key, prefixes: confirmClearableSpan)
                    else { return nil }
                    return key
                }
                for key in dropKeys {
                    updatedFiles.removeValue(forKey: key)
                }
                for key in Array(updatedFiles.keys)
                where updatedFiles[key]?.isExcludedSoftwarePackage == true
                    && walk.deferredPaths.contains(key)
                    && FolderSoftwarePackages.pathUnderPrefixesCI(key, prefixes: confirmClearableSpan)
                {
                    updatedFiles[key]?.excludedSoftwarePackage = nil
                }
                var remainingSpan = initial.softwareSpanPrefixSet
                for prefix in confirmClearableSpan {
                    remainingSpan.remove(prefix)
                    nextInventory.coverPrefix(prefix)
                }
                nextSpanPrefixes = remainingSpan.isEmpty ? nil : remainingSpan.sorted()
            }
            if includeSoftware && walk.complete {
                let remainingSpanList = nextSpanPrefixes ?? []
                let staleRetired = updatedFiles.compactMap { key, tracked -> String? in
                    guard tracked.isExcludedSoftwarePackage,
                          !walkedPaths.contains(key),
                          !walk.deferredPaths.contains(key),
                          !walk.skippedPaths.contains(where: { FolderSoftwarePackages.pathInPrefixCI(key, prefix: $0) }),
                          !walk.unreachablePrefixes.contains(where: { FolderSoftwarePackages.pathInPrefixCI(key, prefix: $0) }),
                          !FolderSoftwarePackages.pathUnderPrefixesCI(key, prefixes: remainingSpanList)
                    else { return nil }
                    return key
                }
                for key in staleRetired {
                    updatedFiles.removeValue(forKey: key)
                }
            }

            return ConfirmPrepared(
                nowMs: stamp.ms,
                fromMs: fromMs,
                unreadable: cantRead,
                placeholdersSkipped: walk.placeholdersSkipped,
                refreshedBookmark: walk.refreshedBookmark,
                newEvents: newEvents,
                updatedFiles: updatedFiles,
                inventory: nextInventory,
                cloud: cloud,
                excludedPackages: nextExcluded,
                silentExcludedPackages: nextSilent,
                effectiveRetire: effectiveRetire,
                softwareSpanPrefixes: nextSpanPrefixes,
                retiredCloudCopies: retiredCloudCopies
            )
        }

        guard !Task.isCancelled, let prepared, generation == self.pairingGeneration,
              (self.softwareChoiceEpoch[folderID] ?? 0) == choiceEpoch,
              self.supported == supported,
              let freshIdx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID })
        else { return false }
        // A look that finished meanwhile and found nothing new changes no more than these.
        let live = self.store.ledger.folders[freshIdx]
        var expected = initial
        expected.bookmarkData = live.bookmarkData
        expected.lastCheckedMs = live.lastCheckedMs
        expected.cantRead = live.cantRead
        // A newer scan time alone is harmless. New skipped or settling paths still invalidate the walk.
        if let through = live.inventory?.through {
            if expected.inventory == nil { expected.inventory = FolderInventory() }
            expected.inventory?.through = through
        }
        guard live == expected else { return false }

        if let refreshed = prepared.refreshedBookmark {
            self.store.ledger.folders[freshIdx].bookmarkData = refreshed
        }
        let isPaused = initial.mode == .paused || initial.pausedBeforeSetup == true
        self.store.ledger.folders[freshIdx].mode = isPaused ? .paused : .on
        self.store.ledger.folders[freshIdx].pausedBeforeSetup = nil
        self.store.ledger.folders[freshIdx].returning = true
        self.store.ledger.folders[freshIdx].attention = nil
        self.softwarePackagesRechecking.remove(folderID)
        self.transientWalkFailureCount[folderID] = 0
        self.store.ledger.folders[freshIdx].lastCheckedMs = prepared.nowMs
        self.store.ledger.folders[freshIdx].cantRead = prepared.unreadable
        self.store.ledger.folders[freshIdx].excludedPackages = prepared.excludedPackages
        self.store.ledger.folders[freshIdx].silentExcludedPackages = prepared.silentExcludedPackages
        self.store.ledger.folders[freshIdx].softwareSpanPrefixes = prepared.softwareSpanPrefixes
        if !prepared.effectiveRetire.isEmpty {
            _ = Self.retireSoftwarePackages(in: &self.store.ledger.folders[freshIdx], retirePrefixes: prepared.effectiveRetire)
        }
        if !prepared.retiredCloudCopies.isEmpty {
            self.enqueueCloudReleases(folder: self.store.ledger.folders[freshIdx], copies: prepared.retiredCloudCopies)
        }
        self.lastPlaceholdersSkipped = prepared.placeholdersSkipped
        if let prev = self.store.ledger.folders[freshIdx].spanFromMs {
            self.store.ledger.folders[freshIdx].spanFromMs = min(prev, prepared.fromMs)
        } else {
            self.store.ledger.folders[freshIdx].spanFromMs = prepared.fromMs
        }
        self.store.ledger.folders[freshIdx].files = prepared.updatedFiles
        var inventory = prepared.inventory
        if let through = live.inventory?.through, through > (inventory.through ?? .min) {
            inventory.through = through
        }
        self.store.ledger.folders[freshIdx].inventory = inventory
        self.store.ledger.folders[freshIdx].cloudRequested = prepared.cloud.requested.isEmpty ? nil : prepared.cloud.requested
        self.store.ledger.folders[freshIdx].cloudWaiting = prepared.cloud.waiting

        let newPaths = Set(prepared.newEvents.map(\.relPath))
        // A removal still goes ahead of a new note, which is stamped after it. Other files have no
        // such order.
        let newNotes = Set(prepared.newEvents.filter { $0.kind == .note }.map(\.relPath))
        self.store.ledger.folders[freshIdx].pending.removeAll {
            newPaths.contains($0.relPath) && !($0.verb == .removed && newNotes.contains($0.relPath))
        }
        self.store.ledger.folders[freshIdx].pending.append(contentsOf: prepared.newEvents)
        if self.store.ledger.folders[freshIdx].sharedPhotoPathActive, self.folderPhotosCapabilityListed == true {
            self.store.ledger.folders[freshIdx].downgradePendingPhotoContentToMetadataOnly()
        }
        self.store.ledger.folders[freshIdx].refreshBackfillProgress()

        if !self.store.ledger.folders[freshIdx].includesSoftwarePackages,
           self.store.ledger.folders[freshIdx].sharedPhotoPathActive,
           !prepared.effectiveRetire.isEmpty,
           var pState = self.ensurePhotoStateLoaded(folderID: folderID),
           Self.retireSoftwarePhotos(in: &pState, prefixes: prepared.effectiveRetire)
        {
            self.photoStates[folderID] = pState
            self.bumpPhotoStateEpoch(for: folderID)
            self.savePhotoState(pState, folderID: folderID)
        }

        self.saveList(.choice)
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
        // Once put away, the app may not run again.
        self.catchUp()
        if !active {
            self.activeLoopTask?.cancel()
            self.activeLoopTask = nil
            self.retryTask?.cancel()
            self.retryTask = nil
            return
        }
        self.ensureActiveLoop()
        self.ensureRetryLoop()
    }

    private func ensureActiveLoop() {
        guard self.appIsActive, self.hasFolderToWatch, self.activeLoopTask == nil else { return }
        self.activeLoopTask = Task { [weak self] in
            defer { self?.activeLoopTask = nil }
            while !Task.isCancelled {
                guard let self, self.appIsActive, self.hasFolderToWatch else { return }
                let adaptiveFloor = self.lastScanDuration > 0.6
                    ? min(900.0, self.lastScanDuration * 100.0)
                    : self.activePollIntervalSeconds
                let nextWake = self.nextForegroundWakeDelay(defaultInterval: adaptiveFloor)
                do {
                    try await Task.sleep(for: .seconds(nextWake))
                } catch {
                    return
                }
                guard !Task.isCancelled, self.appIsActive, self.hasFolderToWatch else { return }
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
        // Until the journal's list is here nothing can go, however long it has been due.
        for folder in self.store.ledger.folders where self.hasJournalList && folder.canDeliver && folder.attention == nil {
            let waiting = self.sendable(folder).filter { !folder.waitsForItsKind($0) }
            guard let dueMs = FolderSendOrder(waiting, nowMs: nowMs).nextDueMs else { continue }
            let deltaSec = Double(max(1_000, dueMs - nowMs)) / 1_000.0
            if deltaSec < delay {
                delay = max(0.05, deltaSec)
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
        self.catchUp()
        guard self.hasFolderToWatch else { return true }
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
        self.catchUp()
        repeat {
            self.scanRequestedAgain = false
            let ids = self.store.ledger.folders
                .filter { $0.mode == .on || $0.mode == .paused }
                .map(\.id)
            // A returning folder has no scan to publish the close of a pending window.
            if ids.isEmpty && self.hasFolderToWatch { self.bump() }
            for id in ids {
                if Task.isCancelled { break }
                await self.lookThrough(folderID: id, allowCloudFetch: allowCloudFetch)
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
            self.saveList()
            self.bump()
        }
    }

    /// Look through one folder now, or between two sends when one is out. A look during a send
    /// could replace the very change the journal is taking, and its reply would no longer fit.
    func scanFolder(folderID: String, allowCloudFetch: Bool = true) async {
        if self.isScanning || self.isSending {
            self.foldersToScan.insert(folderID)
            self.scanRequestedAgain = true
            return
        }
        self.isScanning = true
        await self.lookThrough(folderID: folderID, allowCloudFetch: allowCloudFetch)
        self.isScanning = false
        guard !Task.isCancelled else { return }
        if self.scanRequestedAgain {
            await self.scanAll(allowCloudFetch: allowCloudFetch)
        } else if self.drainRequestedAgain {
            self.drainRequestedAgain = false
            await self.drainPending()
        }
    }

    private func lookThrough(folderID: String, allowCloudFetch: Bool) async {
        self.foldersToScan.remove(folderID)
        // First, as finding photo state lost changes the folder.
        let photoState = self.folder(id: folderID)?.sharedPhotoPathActive == true
            ? self.ensurePhotoStateLoaded(folderID: folderID) : nil
        let photoEpoch = self.photoStateEpoch[folderID]
        let choiceEpoch = self.softwareChoiceEpoch[folderID] ?? 0
        let generation = self.pairingGeneration
        guard let snapshot = self.store.ledger.folders.first(where: { $0.id == folderID }),
              snapshot.mode == .on || snapshot.mode == .paused
        else { return }

        let supported = self.supported
        let sharedPhotoPath = snapshot.sharedPhotoPathActive && self.folderPhotosCapabilityListed == true
        let holdsPhotos = self.holdsPhotos(snapshot)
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
                holdsPhotos: holdsPhotos,
                photoState: photoState,
                clock: clock,
                fileSystem: fs,
                cloudFetchBudget: fetchBudget,
                cloudSkipPaths: skip
            )
        }
        if Task.isCancelled {
            if (self.softwareChoiceEpoch[folderID] ?? 0) == choiceEpoch && !self.scanRequestedAgain {
                if self.softwarePackagesRechecking.remove(folderID) != nil {
                    self.bump()
                }
            }
            return
        }
        if self.supported != supported {
            self.scanRequestedAgain = true
            return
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

        // A confirm can finish during a look, which then knows nothing of the files it brought in or how
        // far back it went. The folder can be chosen again too, and the look has only the earlier access.
        guard live.canonicalPath == snapshot.canonicalPath, live.kinds == snapshot.kinds,
              live.files == snapshot.files, live.inventory == snapshot.inventory, live.pending == snapshot.pending,
              live.refusedFiles == snapshot.refusedFiles,
              live.bookmarkData == snapshot.bookmarkData, live.spanFromMs == snapshot.spanFromMs,
              (self.softwareChoiceEpoch[folderID] ?? 0) == choiceEpoch,
              self.pairingGeneration == generation
        else {
            if live.canonicalPath == snapshot.canonicalPath {
                // What it downloaded still has to be let go once the journal has it.
                let fetched = Set(result.record.cloudRequested ?? []).subtracting(snapshot.cloudRequested ?? [])
                let requested = fetched.union(live.cloudRequested ?? []).sorted()
                if !fetched.isEmpty {
                    self.store.ledger.folders[freshIdx].cloudRequested = requested
                    self.saveList()
                }
            }
            self.scanRequestedAgain = true
            return
        }
        self.photosWaitingForAnswer[folderID] = result.photosWaiting
        self.walkErrors[folderID] = result.walkError
        if result.listedAll {
            self.partlyListed.remove(folderID)
        } else {
            self.partlyListed.insert(folderID)
        }
        if let walkError = result.walkError {
            foldersEngineLog.error("folder walk failed: \(walkError, privacy: .public)")
        }
        var merged = result.record
        merged.mode = live.mode
        merged.kinds = live.kinds
        merged.facet = live.facet
        merged.downloadsFromCloud = live.downloadsFromCloud
        merged.photoPathOptedIn = live.photoPathOptedIn
        merged.photoHistoryOptedIn = live.photoHistoryOptedIn
        merged.photoAwaitingInitialRange = live.photoAwaitingInitialRange
        merged.keepOriginals = live.keepOriginals
        merged.photoInterpretation = live.photoInterpretation
        merged.photoInventoryOwed = live.photoInventoryOwed
        merged.photoUncoveredSoftwarePrefixes = live.photoUncoveredSoftwarePrefixes
        merged.itemsTakenIn = max(merged.itemsTakenIn, live.itemsTakenIn)
        merged.lastTakenInMs = [merged.lastTakenInMs, live.lastTakenInMs].compactMap { $0 }.max()
        merged.fallbackToDetails = max(merged.fallbackToDetails, live.fallbackToDetails)
        var shouldSave = result.changed
        switch result.walkOutcome {
        case .succeeded:
            self.transientWalkFailureCount[folderID] = 0
            self.softwarePackagesRechecking.remove(folderID)
        case .cancelled:
            if !self.scanRequestedAgain {
                self.softwarePackagesRechecking.remove(folderID)
            }
            merged.attention = live.attention
        case .failed(.bookmarkInvalid):
            self.transientWalkFailureCount[folderID] = 0
            self.softwarePackagesRechecking.remove(folderID)
            merged.attention = .bookmarkInvalid
            shouldSave = true
        case .failed(.detectorFailed):
            self.transientWalkFailureCount[folderID] = 0
            self.softwarePackagesRechecking.remove(folderID)
            merged.attention = .unreadable
            shouldSave = true
        case .failed(.providerRefused):
            self.softwarePackagesRechecking.remove(folderID)
            let streak = (self.transientWalkFailureCount[folderID] ?? 0) + 1
            self.transientWalkFailureCount[folderID] = streak
            if streak >= 2 {
                merged.attention = .providerRefused
                shouldSave = true
            } else {
                merged.attention = live.attention
            }
        case .failed(.unreadable):
            self.softwarePackagesRechecking.remove(folderID)
            let streak = (self.transientWalkFailureCount[folderID] ?? 0) + 1
            self.transientWalkFailureCount[folderID] = streak
            if streak >= 2 {
                merged.attention = .unreadable
                shouldSave = true
            } else {
                merged.attention = live.attention
            }
        }
        if merged.sharedPhotoPathActive, let takesPhotos = self.folderPhotosCapabilityListed {
            // A photo this look found goes as details whatever the answer. One that was already waiting
            // still goes whole to a journal that can't take folder photos.
            merged.downgradePendingPhotoContentToMetadataOnly(
                except: takesPhotos ? [] : Set(snapshot.pending.map(\.id))
            )
        }
        merged.refreshBackfillProgress()
        self.store.ledger.folders[freshIdx] = merged
        self.lastPlaceholdersSkipped = result.placeholdersSkipped
        // What a look says about older photos counts only for the choice it began with.
        if let heldOut = result.heldOut, self.photoStateEpoch[folderID] == photoEpoch,
           self.photoStates[folderID]?.preOptInExcluded == photoState?.preOptInExcluded,
           self.keepOlderPhotosOut(idx: freshIdx, heldOut, isSettled: result.isInventorySettled)
        {
            shouldSave = true
        }
        if !merged.includesSoftwarePackages,
           merged.sharedPhotoPathActive,
           !result.effectiveRetirePackages.isEmpty,
           var pState = self.ensurePhotoStateLoaded(folderID: folderID),
           Self.retireSoftwarePhotos(in: &pState, prefixes: result.effectiveRetirePackages)
        {
            self.photoStates[folderID] = pState
            self.bumpPhotoStateEpoch(for: folderID)
            self.savePhotoState(pState, folderID: folderID)
        }
        if !result.retiredCloudCopies.isEmpty {
            self.enqueueCloudReleases(folder: merged, copies: result.retiredCloudCopies)
            shouldSave = true
        }
        if shouldSave || self.unsavedList != nil {
            self.saveList()
        } else if result.throughOnlyChanged {
            if !self.store.saveInventoryThrough() {
                self.saveList(.record)
            }
        }
        self.bump()
    }

    /// What one look through a folder came to.
    nonisolated private struct FolderLook: Sendable {
        var record: FolderRecord
        var walkOutcome: OffMainWalkOutcome
        var changed = false
        var throughOnlyChanged = false
        var walkError: String? = nil
        var placeholdersSkipped = 0
        var cloudFailed = false
        var cloudFailedPath: String? = nil
        var listedAll = false
        var photosWaiting = 0
        /// The files this look keeps out of the folder's photo choices, and whether it saw them all.
        var heldOut: [FolderPhotoPreOptInEntry]? = nil
        var isInventorySettled = false
        /// App-downloaded iCloud copies retired under excluded software packages to evict after save.
        var retiredCloudCopies: [(path: String, size: UInt64, mtimeMs: Int64)] = []
        /// Package prefixes retired during this OFF scan so shared-photo state retires them immediately.
        var effectiveRetirePackages: [String] = []
    }

    /// Saves which files stay out of a folder's photo choices. Returns whether the folder itself changed.
    private func keepOlderPhotosOut(idx: Int, _ heldOut: [FolderPhotoPreOptInEntry], isSettled: Bool) -> Bool {
        let folderID = self.store.ledger.folders[idx].id
        guard var state = self.photoStates[folderID] else { return false }
        if state.preOptInExcluded != heldOut {
            state.preOptInExcluded = heldOut
            guard self.store.savePhotoSyncState(state, folderID: folderID) else { return false }
            self.unsavedPhotoStates[folderID] = nil
            self.photoStates[folderID] = state
        } else if !isSettled {
            return false
        }
        // A photo pass that is running has the list from before.
        self.bumpPhotoStateEpoch(for: folderID)
        if isSettled { self.store.ledger.folders[idx].photoInventoryOwed = nil }
        return isSettled
    }

    nonisolated private static func reconcileExcludedPackages(
        folder: FolderRecord,
        walk: FolderWalkOutcome
    ) -> (excluded: [String], silent: [String], retire: [String]) {
        let blocked = walk.unreachablePrefixes
        let keptExcluded = folder.excludedPackagesList.filter { prefix in
            blocked.contains { FolderSoftwarePackages.prefixesOverlapCI(prefix, $0) }
        }
        let keptSilent = folder.silentExcludedPackagesList.filter { prefix in
            blocked.contains { FolderSoftwarePackages.prefixesOverlapCI(prefix, $0) }
        }
        let mergedExcluded = FolderSoftwarePackages.mergePackagePrefixesCI(walk.excludedPackages + keptExcluded)
        let mergedSilent = FolderSoftwarePackages.mergePackagePrefixesCI(walk.silentExcludedPackages + keptSilent)
            .filter { !FolderSoftwarePackages.pathUnderPrefixesCI($0, prefixes: mergedExcluded) }
        let retire = FolderSoftwarePackages.mergePackagePrefixesCI(mergedExcluded + mergedSilent)
        return (mergedExcluded, mergedSilent, retire)
    }

    @discardableResult
    nonisolated private static func retireSoftwarePackages(
        in folder: inout FolderRecord,
        retirePrefixes: [String]
    ) -> (changed: Bool, cloudReleases: [(path: String, size: UInt64, mtimeMs: Int64)]) {
        guard !retirePrefixes.isEmpty else { return (false, []) }
        let matches: (String) -> Bool = { rel in
            FolderSoftwarePackages.pathUnderPrefixesCI(rel, prefixes: retirePrefixes)
        }
        var changed = false
        var cloudReleases: [(path: String, size: UInt64, mtimeMs: Int64)] = []

        let beforePending = folder.pending.count
        folder.pending.removeAll { matches($0.relPath) }
        if folder.pending.count != beforePending {
            changed = true
        }

        for key in Array(folder.files.keys) where matches(key) {
            guard var tracked = folder.files[key] else { continue }
            if tracked.fetchedFromCloud == true {
                cloudReleases.append((path: key, size: tracked.sizeBytes, mtimeMs: tracked.mtimeMs))
            }
            if !tracked.deliveredToJournal {
                folder.files.removeValue(forKey: key)
                changed = true
            } else {
                let wasMarked = tracked.isExcludedSoftwarePackage
                    && tracked.pendingRevisionSaveMs == nil
                    && tracked.pendingRevisionHash == nil
                    && tracked.fetchedFromCloud == nil
                if !wasMarked {
                    tracked.excludedSoftwarePackage = true
                    tracked.pendingRevisionSaveMs = nil
                    tracked.pendingRevisionHash = nil
                    tracked.fetchedFromCloud = nil
                    folder.files[key] = tracked
                    changed = true
                }
            }
        }

        if var requested = folder.cloudRequested {
            let beforeReq = requested.count
            requested.removeAll(where: matches)
            if requested.count != beforeReq {
                folder.cloudRequested = requested.isEmpty ? nil : requested
                changed = true
            }
        }
        if var refused = folder.refusedFiles {
            let beforeRefused = refused.count
            refused = refused.filter { !matches($0) }
            if refused.count != beforeRefused {
                folder.refusedFiles = refused.isEmpty ? nil : refused
                changed = true
            }
        }
        return (changed, cloudReleases)
    }

    nonisolated private static func performScanOffMain(
        folder input: FolderRecord,
        supported: FolderSupportedList,
        sharedPhotoPath: Bool,
        holdsPhotos: Bool,
        photoState: FolderPhotoSyncState?,
        clock: any FolderClock,
        fileSystem: any FolderFileSystem,
        cloudFetchBudget: TimeInterval,
        cloudSkipPaths: Set<String> = []
    ) -> FolderLook {
        var folder = input
        let nowStamp = clock.now()
        let nowMs = nowStamp.ms
        let includeSoftware = folder.includesSoftwarePackages

        var walk: FolderWalkOutcome
        do {
            walk = try fileSystem.walk(
                bookmarkData: folder.bookmarkData,
                fallbackPath: folder.canonicalPath,
                isCloudProvider: folder.isCloudProvider,
                includeSoftwarePackages: includeSoftware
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
                return FolderLook(record: folder, walkOutcome: .failed(.bookmarkInvalid), changed: true, walkError: "\(error)")
            case .detectorFailed:
                folder.attention = .unreadable
                return FolderLook(record: folder, walkOutcome: .failed(.detectorFailed), changed: true, walkError: "\(error)")
            case .refusedProvider:
                return FolderLook(record: folder, walkOutcome: .failed(.providerRefused), walkError: "\(error)")
            case .refusedLocal:
                return FolderLook(record: folder, walkOutcome: .failed(.unreadable), walkError: "\(error)")
            case .cancelled:
                return FolderLook(record: folder, walkOutcome: .cancelled)
            }
        } catch {
            folder.lastCheckedMs = nowMs
            return FolderLook(record: folder, walkOutcome: .failed(.unreadable), walkError: DiagnosticErrorCode.describe(error))
        }

        var changed = walk.refreshedBookmark != nil || input.attention != folder.attention
        let effectiveRetirePackages: [String]
        let retiredCloudCopies: [(path: String, size: UInt64, mtimeMs: Int64)]
        if !includeSoftware {
            let (mergedExcluded, mergedSilent, retire) = Self.reconcileExcludedPackages(
                folder: folder,
                walk: walk
            )
            if !retire.isEmpty {
                walk.files.removeAll { FolderSoftwarePackages.pathUnderPrefixesCI($0.relPath, prefixes: retire) }
            }
            let nextExcluded: [String]? = mergedExcluded.isEmpty ? nil : mergedExcluded
            let nextSilent: [String]? = mergedSilent.isEmpty ? nil : mergedSilent
            if folder.excludedPackages != nextExcluded || folder.silentExcludedPackages != nextSilent {
                folder.excludedPackages = nextExcluded
                folder.silentExcludedPackages = nextSilent
                changed = true
            }
            let retired = Self.retireSoftwarePackages(in: &folder, retirePrefixes: retire)
            if retired.changed {
                changed = true
            }
            retiredCloudCopies = retired.cloudReleases
            effectiveRetirePackages = retire
        } else {
            if folder.excludedPackages != nil || folder.silentExcludedPackages != nil {
                folder.excludedPackages = nil
                folder.silentExcludedPackages = nil
                changed = true
            }
            retiredCloudCopies = []
            effectiveRetirePackages = []
        }
        let spanPrefixes = includeSoftware ? folder.softwareSpanPrefixSet : []
        let inventory = folder.inventory ?? FolderInventory()
        var settling: [String: FolderInventory.Sight] = [:]
        var seenPaths = Set<String>()
        var newCandidates: [FolderWalkedFile] = []
        var modifiedCandidates: [FolderWalkedFile] = []
        var cloudCandidates: [FolderWalkedFile] = []
        let previouslyRequested = Set(folder.cloudRequested ?? [])
        var arrivedFromCloud: [String] = []
        var unsettledNew = Array(walk.deferredIdentities.values)
        var unsettledPaths = Set<String>()
        var heldRequested: [String] = []
        var photosWaiting = 0
        var isInventorySettled = false
        let isEmptyListing = walk.files.isEmpty && walk.deferredPaths.isEmpty
        let heldOut = photoState.map { state in
            var state = state
            if folder.photoInventoryOwed == true {
                // A place that isn't really there can list as empty, without an error.
                let hadFiles = !state.preOptInExcluded.isEmpty || (folder.cloudWaiting ?? 0) > 0
                isInventorySettled = walk.complete && (!isEmptyListing || !hadFiles)
            }
            state.reconcileHeldOut(walk, inventory: folder.photoInventoryOwed == true)
            return state.preOptInExcluded
        }

        for file in walk.files {
            seenPaths.insert(file.relPath)
            if holdsPhotos, Self.mayBePhoto(file, supported: supported) {
                // A new or changed photo waits unread until the journal says how it may go.
                let known = folder.files[file.relPath]
                if known?.sizeBytes != file.sizeBytes || known?.mtimeMs != file.mtimeMs {
                    if known == nil {
                        unsettledPaths.insert(file.relPath)
                        if let identity = file.identity { unsettledNew.append(identity) }
                    }
                    if previouslyRequested.contains(file.relPath) { heldRequested.append(file.relPath) }
                    photosWaiting += 1
                    continue
                }
            }
            if file.isPlaceholder {
                if includeSoftware, folder.files[file.relPath]?.isExcludedSoftwarePackage == true {
                    folder.files[file.relPath]?.excludedSoftwarePackage = nil
                    changed = true
                }
                // Pre-span cloud placeholders newly uncovered under `softwareSpanPrefixes` must be
                // recorded as `excludedBeforeSpan` without opening them, matching `confirmFolder`,
                // so later hydration never bypasses `spanFromMs` once the prefix clears.
                if folder.files[file.relPath] == nil,
                   !spanPrefixes.isEmpty,
                   FolderSoftwarePackages.pathUnderPrefixesCI(file.relPath, prefixes: spanPrefixes),
                   let spanFrom = folder.spanFromMs,
                   file.metadata.modifiedMs < spanFrom
                {
                    folder.files[file.relPath] = FolderTrackedFile(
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
                    changed = true
                    continue
                }
                if FoldersClassifier.couldBeContent(
                    extensionLower: file.metadata.extensionLower,
                    sizeBytes: file.sizeBytes,
                    kinds: folder.kinds,
                    supported: supported,
                    sharedPhotoPath: sharedPhotoPath || holdsPhotos
                ) {
                    // Its bytes are only in iCloud: never read here; downloaded below when the owner chose that.
                    cloudCandidates.append(file)
                    continue
                }
            } else if previouslyRequested.contains(file.relPath) {
                arrivedFromCloud.append(file.relPath)
            }
            // Let freshly written files settle before hashing/reading. One dated later than now never
            // would, and what waits for its kind can't go until it is read.
            let isHeldByItsDate = file.metadata.modifiedMs > nowMs && folder.files[file.relPath]?.needsKindCheck == true
            if nowMs - file.metadata.modifiedMs < FolderConstants.settleMs, !isHeldByItsDate {
                unsettledPaths.insert(file.relPath)
                if folder.files[file.relPath] == nil && !file.isPlaceholder {
                    settling[file.relPath] = inventory.sight(file.relPath, modified: file.metadata.modifiedMs, now: nowMs)
                }
                if folder.files[file.relPath] == nil, let identity = file.identity { unsettledNew.append(identity) }
                continue
            }
            if let tracked = folder.files[file.relPath] {
                if includeSoftware && tracked.isExcludedSoftwarePackage {
                    folder.files[file.relPath]?.excludedSoftwarePackage = nil
                    changed = true
                }
                if tracked.sizeBytes != file.sizeBytes || tracked.mtimeMs != file.mtimeMs {
                    modifiedCandidates.append(file)
                }
            } else {
                newCandidates.append(file)
            }
        }

        // Only a complete listing may treat disappeared paths as renames or deletions. A file now at
        // a path that hasn't settled, a photo that is held, or a retired software package waits.
        if walk.complete && !includeSoftware {
            let reclaimable = folder.files.compactMap { rel, tracked -> String? in
                guard tracked.isExcludedSoftwarePackage else { return nil }
                if seenPaths.contains(rel) { return nil }
                if FolderSoftwarePackages.pathUnderPrefixesCI(rel, prefixes: effectiveRetirePackages) { return nil }
                if walk.deferredPaths.contains(where: { FolderSoftwarePackages.pathInPrefixCI(rel, prefix: $0) }) { return nil }
                if walk.unreachablePrefixes.contains(where: { FolderSoftwarePackages.pathInPrefixCI(rel, prefix: $0) }) { return nil }
                return rel
            }
            for rel in reclaimable {
                folder.files.removeValue(forKey: rel)
                changed = true
            }
        }
        let disappearedPaths: [String] = walk.complete
            ? folder.files.filter { path, tracked in
                !seenPaths.contains(path)
                    && !tracked.isExcludedSoftwarePackage
                    && !FolderSoftwarePackages.pathUnderPrefixesCI(path, prefixes: effectiveRetirePackages)
                    && !walk.deferredPaths.contains(where: { FolderSoftwarePackages.pathInPrefixCI(path, prefix: $0) })
                    && !walk.unreachablePrefixes.contains(where: { FolderSoftwarePackages.pathInPrefixCI(path, prefix: $0) })
                    && !unsettledNew.contains(where: { tracked.identity?.matches($0) == true })
            }.keys.sorted()
            : []

        // An earlier version left waiting changes at a name their file had moved on from. They can
        // never go, and would hold later changes at that name.
        if walk.complete {
            let left = folder.pending.filter { $0.verb != .removed && folder.files[$0.relPath] == nil }
            if !left.isEmpty {
                let leftIDs = Set(left.map(\.id))
                folder.pending.removeAll { leftIDs.contains($0.id) }
                changed = true
            }
            // What they carried belongs to the file that has those bytes now.
            for event in left where event.isRevision && event.contentHash != nil {
                guard let path = folder.files.values.filter({
                    $0.kind != .note && $0.deliveredToJournal && $0.contentHash == event.contentHash
                        && $0.pendingRevisionSaveMs == nil
                }).map(\.relPath).min() else { continue }
                folder.files[path]?.pendingRevisionSaveMs = event.eventMs
                folder.files[path]?.pendingRevisionHash = event.contentHash
            }
            for event in left where event.delivery == .content && event.notePayload != nil && event.contentHash != nil {
                guard let path = folder.files.values.filter({
                    $0.kind == .note && $0.deliveredToJournal && $0.contentHash == event.contentHash
                        && $0.lastNoteText != event.notePayload
                }).map(\.relPath).min() else { continue }
                folder.files[path]?.fillLastNoteMs()
                // The journal's list may have said since that this text is a chat.
                folder.files[path]?.kind = event.kind
                var metadata = event.metadata
                metadata.modifiedMs = folder.files[path]?.mtimeMs ?? metadata.modifiedMs
                Self.queueNoteChange(
                    NoteChange(
                        relPath: path,
                        kind: event.kind,
                        text: event.notePayload,
                        contentHash: event.contentHash,
                        metadata: metadata,
                        backfill: event.backfill,
                        mayHaveGone: event.tries > 0
                    ),
                    in: &folder, clock: clock, nowMs: nowMs
                )
            }
        }

        var matchedDisappeared = Set<String>()
        var remainingNew: [FolderWalkedFile] = []
        let disappearedSizes = Set(disappearedPaths.compactMap { folder.files[$0]?.sizeBytes })

        // 1. Match renames first: same documentIdentifier / (dev, ino) OR same (size, sha256).
        // A file whose bytes are only in iCloud can still be known by its identity, unread.
        let cloudOnlyNew = cloudCandidates.filter { folder.files[$0.relPath] == nil }
        let cloudOnlyPaths = Set(cloudOnlyNew.map(\.relPath))
        for cand in newCandidates + cloudOnlyNew {
            var matchedOld: String? = nil
            var sameFile = false
            if let candIdentity = cand.identity {
                for oldRel in disappearedPaths where !matchedDisappeared.contains(oldRel) {
                    if let oldIdentity = folder.files[oldRel]?.identity,
                       oldIdentity.matches(candIdentity)
                    {
                        matchedOld = oldRel
                        sameFile = true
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
                // The same file with other bytes is an edit under its new name. Until those are read,
                // the list keeps the size and time it knows.
                let edited = oldTracked.needsKindCheck
                    || (sameFile && (oldTracked.sizeBytes != cand.sizeBytes || oldTracked.mtimeMs != cand.mtimeMs))
                oldTracked.fillLastNoteMs()
                oldTracked.relPath = cand.relPath
                oldTracked.identity = cand.identity
                if !edited {
                    oldTracked.sizeBytes = cand.sizeBytes
                    oldTracked.mtimeMs = cand.mtimeMs
                }
                folder.files[cand.relPath] = oldTracked
                if folder.moveRefusedFile(from: oldRel, to: cand.relPath) { changed = true }
                Self.moveWaitingChanges(from: oldRel, to: cand, tracked: oldTracked, in: &folder, clock: clock, nowMs: nowMs)
                if edited && !cloudOnlyPaths.contains(cand.relPath) { modifiedCandidates.append(cand) }
                changed = true
            } else if !cloudOnlyPaths.contains(cand.relPath) {
                remainingNew.append(cand)
            }
        }

        // 2. Delete-before-send & `removed` events (ONLY when walk.complete == true).
        var removalIDs = Set<String>()
        for oldRel in disappearedPaths where !matchedDisappeared.contains(oldRel) {
            guard let old = folder.files.removeValue(forKey: oldRel) else { continue }
            _ = folder.clearRefusedFile(oldRel)
            changed = true
            // The journal has a note until the document it became has gone.
            let isNote = old.kind == .note || old.lastNoteText != nil
            // Until a waiting rename has gone, the journal knows the file by its old name.
            var knownAs = oldRel
            var leftAtMs = nowMs
            folder.pending.removeAll {
                guard $0.relPath == oldRel, $0.verb != .removed else { return false }
                if let from = $0.previousPath {
                    knownAs = from
                    // A note's removal goes before anything new at the name it left.
                    if isNote { leftAtMs = $0.eventMs }
                }
                return true
            }
            // Delete before send: nothing leaves the device.
            guard old.deliveredToJournal, !old.excludedBeforeSpan else { continue }
            // Another file may have the name now. A note's removal still goes, ahead of the new one,
            // unless an earlier version sent that first. Other kinds have no such order.
            let isTaken = isNote
                ? folder.files[knownAs]?.deliveredToJournal == true
                    && !folder.pending.contains { $0.relPath == knownAs && $0.verb != .removed }
                : seenPaths.contains(knownAs)
            if isTaken { continue }
            let evStamp = clock.stamp(at: leftAtMs)
            let evID = folderEventID(folderID: folder.id, relPath: knownAs, verb: .removed, eventMs: leftAtMs)
            guard removalIDs.insert(evID).inserted else { continue }
            folder.pending.append(FolderPendingEvent(
                id: evID,
                relPath: knownAs,
                previousPath: nil,
                verb: .removed,
                kind: old.kind,
                delivery: .metadataOnly,
                eventMs: leftAtMs,
                observedMs: nowMs,
                offsetSeconds: evStamp.offsetSeconds,
                window: evStamp.window(),
                windowEndMs: evStamp.windowEndMs(),
                metadata: FolderPlatformMetadata(
                    sizeBytes: old.sizeBytes,
                    modifiedMs: nowMs,
                    createdMs: nil,
                    extensionLower: FoldersClassifier.extensionLower(for: (knownAs as NSString).lastPathComponent)
                )
            ))
        }

        if walk.complete, let refused = folder.refusedFiles {
            for rel in refused where folder.files[rel] == nil && !seenPaths.contains(rel)
                && !walk.deferredPaths.contains(where: { FolderSoftwarePackages.pathInPrefixCI(rel, prefix: $0) })
                && !walk.unreachablePrefixes.contains(where: { FolderSoftwarePackages.pathInPrefixCI(rel, prefix: $0) })
            {
                if folder.clearRefusedFile(rel) { changed = true }
            }
        }

        // 3. Newly appeared files.
        let leftMs = folder.timesLeft
        for file in remainingNew {
            if Task.isCancelled { return FolderLook(record: input, walkOutcome: .cancelled) }
            let inSpanPrefix = !spanPrefixes.isEmpty
                && FolderSoftwarePackages.pathUnderPrefixesCI(file.relPath, prefixes: spanPrefixes)
            if inSpanPrefix, let spanFrom = folder.spanFromMs, file.metadata.modifiedMs < spanFrom {
                folder.files[file.relPath] = FolderTrackedFile(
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
                changed = true
                continue
            }
            let noteBytes: Data?
            do {
                noteBytes = try Self.bytesToClassify(
                    file, bookmarkData: folder.bookmarkData, fallbackPath: folder.canonicalPath,
                    supported: supported, fileSystem: fileSystem
                )
            } catch {
                // Nothing is noted down, so the next look tries again.
                folder.cantRead += 1
                unsettledPaths.insert(file.relPath)
                continue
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
                unsettledPaths.insert(file.relPath)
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
                    folder.cantRead += 1
                    unsettledPaths.insert(file.relPath)
                    continue
                }
            } else {
                contentHash = nil
            }

            let noteText: String? = (kind == .note && delivery == .content)
                ? noteBytes.flatMap(FoldersClassifier.decodeText)
                : nil
            let sight = inventory.sight(file.relPath, modified: file.metadata.modifiedMs, now: nowMs)
            let evMs = Self.changeMs(
                fileMs: sight.atMs,
                last: kind == .note ? leftMs[file.relPath] : nil,
                nowMs: nowMs
            )
            let evStamp = clock.stamp(at: evMs)
            let evID = folderEventID(folderID: folder.id, relPath: file.relPath, verb: .added, eventMs: evMs)

            folder.pending.append(FolderPendingEvent(
                id: evID,
                relPath: file.relPath,
                previousPath: nil,
                verb: .added,
                alreadyThere: sight.alreadyThere,
                kind: kind,
                delivery: delivery,
                eventMs: evMs,
                observedMs: nowMs,
                offsetSeconds: evStamp.offsetSeconds,
                window: evStamp.window(),
                windowEndMs: evStamp.windowEndMs(),
                metadata: file.metadata,
                contentHash: contentHash,
                notePayload: noteText,
                backfill: inSpanPrefix && evStamp.windowEndMs() <= nowMs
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
            _ = folder.clearRefusedFile(file.relPath)
            changed = true
        }

        // 4. Modified files: note edits coalesce within 5-minute window; already-delivered docs/transcripts cool down 1 hour.
        for file in modifiedCandidates {
            if Task.isCancelled { return FolderLook(record: input, walkOutcome: .cancelled) }
            let noteBytes: Data?
            do {
                noteBytes = try Self.bytesToClassify(
                    file, bookmarkData: folder.bookmarkData, fallbackPath: folder.canonicalPath,
                    supported: supported, fileSystem: fileSystem
                )
            } catch {
                // Nothing is noted down, so the next look tries again.
                folder.cantRead += 1
                continue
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
            if delivery == .ignore {
                if folder.stopTakingIn(file.relPath) { changed = true }
                if folder.clearRefusedFile(file.relPath) { changed = true }
                continue
            }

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
                    folder.cantRead += 1
                    continue
                }
            } else {
                newHash = nil
            }

            guard var tracked = folder.files[file.relPath] else { continue }
            let isKindCheck = tracked.needsKindCheck
            tracked.fillLastNoteMs()
            tracked.identity = file.identity
            tracked.sizeBytes = file.sizeBytes
            tracked.mtimeMs = file.mtimeMs
            tracked.kind = kind
            tracked.delivery = delivery
            tracked.excludedBeforeSpan = false

            // One queued without being read gives way to what its file is.
            let hasUnreadNote = folder.pending.contains { $0.relPath == file.relPath && $0.isUnreadNote }
            if let newHash, newHash == tracked.contentHash, !hasUnreadNote, !(isKindCheck && kind == .note) {
                if isKindCheck {
                    // What waits for these bytes goes as what they are, when it would have gone.
                    for i in folder.pending.indices
                        where kind == .transcript && folder.pending[i].relPath == file.relPath && folder.pending[i].needsItsFile
                    {
                        folder.pending[i].kind = kind
                    }
                    changed = true
                }
                folder.files[file.relPath] = tracked
                changed = true
                continue
            }
            tracked.contentHash = newHash
            _ = folder.clearRefusedFile(file.relPath)
            /// Whether a change was queued before the file's kind was known. The journal may have a note
            /// that was tried, so what takes its place is dated after it.
            func isOfAnotherKind(_ event: FolderPendingEvent) -> Bool {
                event.isOfUnknownKind
                    || (event.isUnreadNote && (kind != .note || event.tries == 0))
                    || (isKindCheck && event.kind == .document && (event.verb == .added || event.verb == .edited))
            }
            // Any revision waiting is of bytes the file no longer has. Details that waited because its
            // kind wasn't known give way to its content.
            let revisions = folder.pending.filter { $0.relPath == file.relPath && $0.isRevision }
            let wasWaiting = tracked.pendingRevisionSaveMs != nil || !revisions.isEmpty
            let mayHaveGone = folder.pending.contains {
                $0.relPath == file.relPath && $0.tries > 0 && ($0.isRevision || $0.isUnreadNote)
            }
            let isWaiting = folder.pending.contains {
                $0.relPath == file.relPath && ($0.delivery == .content || (delivery == .content && isOfAnotherKind($0)))
            }
            tracked.pendingRevisionSaveMs = nil
            tracked.pendingRevisionHash = nil
            let original = folder.pending.last { $0.relPath == file.relPath && $0.verb == .added }
            var backfill = folder.dropChanges {
                $0.relPath == file.relPath && ($0.isRevision || (delivery == .content && isOfAnotherKind($0)))
            }

            let reclassified = original.map {
                isOfAnotherKind($0) && (isKindCheck || ($0.metadata.modifiedMs == file.metadata.modifiedMs && $0.metadata.sizeBytes == file.sizeBytes))
            } == true
            let replacesAddition = delivery == .content && kind != .note && !tracked.deliveredToJournal
            let evMs = reclassified || (replacesAddition && original?.alreadyThere == false)
                ? (original?.eventMs ?? nowMs) : min(file.metadata.modifiedMs, nowMs)
            let evStamp = clock.stamp(at: evMs)
            let evWindow = evStamp.window()
            let evWindowEnd = evStamp.windowEndMs()

            // An edit kept from an earlier pairing waits like one to a file the journal has.
            switch (kind, delivery, tracked.deliveredToJournal || wasWaiting) {
            case (.note, .content, _):
                folder.files[file.relPath] = tracked
                Self.queueNoteChange(
                    NoteChange(
                        relPath: file.relPath,
                        text: noteBytes.flatMap(FoldersClassifier.decodeText),
                        contentHash: newHash,
                        metadata: file.metadata,
                        backfill: backfill,
                        mayHaveGone: mayHaveGone,
                        carried: reclassified ? original : nil
                    ),
                    in: &folder, clock: clock, nowMs: nowMs
                )
                changed = true

            case (.document, .content, true), (.transcript, .content, true):
                if newHash != tracked.lastSentHash || mayHaveGone || folder.hasTriedText(at: file.relPath) {
                    tracked.pendingRevisionSaveMs = evMs
                    tracked.pendingRevisionHash = newHash
                } else {
                    _ = folder.dropUndoneText(at: file.relPath)
                }
                folder.files[file.relPath] = tracked
                changed = true

            // A picture goes once, as it is by then.
            case (.document, .content, false), (.transcript, .content, false),
                 (.photo, .content, false) where isWaiting, (.screenshot, .content, false) where isWaiting:
                if folder.dropChanges(where: { $0.relPath == file.relPath && $0.verb != .removed }) { backfill = true }
                folder.pending.append(FolderPendingEvent(
                    id: folderEventID(folderID: folder.id, relPath: file.relPath, verb: .added, eventMs: evMs),
                    relPath: file.relPath,
                    previousPath: nil,
                    verb: .added,
                    alreadyThere: original.map { $0.alreadyThere } ?? true,
                    kind: kind,
                    delivery: .content,
                    eventMs: evMs,
                    observedMs: nowMs,
                    offsetSeconds: evStamp.offsetSeconds,
                    window: evWindow,
                    windowEndMs: evWindowEnd,
                    metadata: file.metadata,
                    contentHash: newHash,
                    backfill: backfill
                ))
                folder.files[file.relPath] = tracked
                changed = true

            case (_, .metadataOnly, _):
                // Read again because the journal's list came, a new file is still a new one.
                let isNew = folder.pending.contains {
                    $0.relPath == file.relPath && $0.verb == .added && isOfAnotherKind($0)
                        && ($0.window == evWindow || $0.needsItsFile)
                }
                let verb: FolderActivityVerb = isNew ? .added : .edited
                // Content still waiting is of bytes the file no longer has, unless it carries its text.
                if folder.dropChanges(where: {
                    Self.isReplaced($0, relPath: file.relPath, window: evWindow)
                        || ($0.relPath == file.relPath && $0.needsItsFile)
                }) { backfill = true }
                folder.pending.append(FolderPendingEvent(
                    id: folderEventID(folderID: folder.id, relPath: file.relPath, verb: verb, eventMs: evMs),
                    relPath: file.relPath,
                    previousPath: nil,
                    verb: verb,
                    alreadyThere: isNew ? original?.alreadyThere : nil,
                    kind: kind,
                    delivery: .metadataOnly,
                    eventMs: evMs,
                    observedMs: nowMs,
                    offsetSeconds: evStamp.offsetSeconds,
                    window: evWindow,
                    windowEndMs: evWindowEnd,
                    metadata: file.metadata,
                    backfill: backfill
                ))
                folder.files[file.relPath] = tracked
                changed = true

            default:
                folder.files[file.relPath] = tracked
                changed = true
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
                if folder.stopTakingIn(relPath) { changed = true }
                continue
            }
            guard let meta = fileSystem.fileMetadata(
                bookmarkData: folder.bookmarkData,
                fallbackPath: folder.canonicalPath,
                relPath: relPath
            ), meta.sizeBytes == folder.files[relPath]?.sizeBytes, meta.modifiedMs == folder.files[relPath]?.mtimeMs
            else { continue }  // Saved again since: the next look starts the wait over.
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
                folder.pending[i].backfill = true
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
        let allRequested = (cloud.requested + heldRequested).sorted()
        let requested: [String]? = allRequested.isEmpty ? nil : allRequested
        // Until the inventory settles, an empty listing doesn't say that iCloud has no files.
        let keepsCloudCount = isEmptyListing && folder.photoInventoryOwed == true
        if !keepsCloudCount, folder.cloudRequested != requested || folder.cloudWaiting != cloud.waiting {
            folder.cloudRequested = requested
            folder.cloudWaiting = cloud.waiting
            changed = true
        }

        var scanDeferred = walk.deferredPaths
            .union(walk.skippedPaths)
            .union(walk.unreachablePrefixes)
        var clearableSpanPrefixes: [String] = []
        if !includeSoftware {
            scanDeferred.formUnion(effectiveRetirePackages)
        } else if !spanPrefixes.isEmpty {
            var keptSpan: Set<String> = []
            for prefix in spanPrefixes {
                let blocked = walk.unreachablePrefixes.contains { FolderSoftwarePackages.prefixesOverlapCI(prefix, $0) }
                    || unsettledPaths.contains { FolderSoftwarePackages.pathInPrefixCI($0, prefix: prefix) }
                if blocked {
                    keptSpan.insert(prefix)
                } else {
                    clearableSpanPrefixes.append(prefix)
                }
            }
            scanDeferred.formUnion(keptSpan)
        }

        var next = inventory.recording(
            seenPaths, deferred: scanDeferred,
            files: folder.files, now: nowMs, complete: walk.complete, waiting: settling
        )
        if includeSoftware && !clearableSpanPrefixes.isEmpty {
            let dropKeys = folder.files.compactMap { key, tracked -> String? in
                guard tracked.isExcludedSoftwarePackage,
                      !seenPaths.contains(key),
                      !walk.deferredPaths.contains(key),
                      !walk.skippedPaths.contains(where: { FolderSoftwarePackages.pathInPrefixCI(key, prefix: $0) }),
                      FolderSoftwarePackages.pathUnderPrefixesCI(key, prefixes: clearableSpanPrefixes)
                else { return nil }
                return key
            }
            for key in dropKeys {
                folder.files.removeValue(forKey: key)
                changed = true
            }
            for key in Array(folder.files.keys)
            where folder.files[key]?.isExcludedSoftwarePackage == true
                && walk.deferredPaths.contains(key)
                && FolderSoftwarePackages.pathUnderPrefixesCI(key, prefixes: clearableSpanPrefixes)
            {
                folder.files[key]?.excludedSoftwarePackage = nil
                changed = true
            }
            var remainingSpan = folder.softwareSpanPrefixSet
            for prefix in clearableSpanPrefixes {
                remainingSpan.remove(prefix)
                next.coverPrefix(prefix)
            }
            let encodedSpan: [String]? = remainingSpan.isEmpty ? nil : remainingSpan.sorted()
            if folder.softwareSpanPrefixes != encodedSpan {
                folder.softwareSpanPrefixes = encodedSpan
                changed = true
            }
        }
        if includeSoftware && walk.complete {
            let remainingSpanList = folder.softwareSpanPrefixes ?? []
            let staleRetired = folder.files.compactMap { key, tracked -> String? in
                guard tracked.isExcludedSoftwarePackage,
                      !seenPaths.contains(key),
                      !walk.deferredPaths.contains(key),
                      !walk.skippedPaths.contains(where: { FolderSoftwarePackages.pathInPrefixCI(key, prefix: $0) }),
                      !walk.unreachablePrefixes.contains(where: { FolderSoftwarePackages.pathInPrefixCI(key, prefix: $0) }),
                      !FolderSoftwarePackages.pathUnderPrefixesCI(key, prefixes: remainingSpanList)
                else { return nil }
                return key
            }
            for key in staleRetired {
                folder.files.removeValue(forKey: key)
                changed = true
            }
        }
        if folder.cantRead != input.cantRead {
            changed = true
        }
        var throughOnlyChanged = false
        if next != folder.inventory {
            let isThroughOnly: Bool
            if !changed,
               let previous = input.inventory,
               previous.through != nil,
               next.through != nil,
               next.through != previous.through,
               next.skipped == previous.skipped,
               next.settling == previous.settling
            {
                isThroughOnly = true
            } else {
                isThroughOnly = false
            }
            folder.inventory = next
            if isThroughOnly {
                throughOnlyChanged = true
            } else {
                changed = true
            }
        }
        return FolderLook(
            record: folder,
            walkOutcome: .succeeded,
            changed: changed,
            throughOnlyChanged: throughOnlyChanged,
            placeholdersSkipped: walk.placeholdersSkipped,
            cloudFailed: cloud.failed,
            cloudFailedPath: cloud.failedPath,
            listedAll: walk.complete,
            photosWaiting: photosWaiting,
            heldOut: heldOut,
            isInventorySettled: isInventorySettled,
            retiredCloudCopies: retiredCloudCopies,
            effectiveRetirePackages: effectiveRetirePackages
        )
    }

    /// The bytes that say what kind of file this is, or `nil` when its name and size are enough or only
    /// iCloud has them. Fails when they can't be read now: without them a chat would look like a note.
    nonisolated private static func bytesToClassify(
        _ file: FolderWalkedFile,
        bookmarkData: Data?,
        fallbackPath: String,
        supported: FolderSupportedList,
        fileSystem: any FolderFileSystem
    ) throws -> Data? {
        guard !file.isPlaceholder,
              let limit = FoldersClassifier.classificationLimit(extensionLower: file.metadata.extensionLower, supported: supported),
              file.sizeBytes <= limit
        else { return nil }
        guard let bytes = try fileSystem.readFile(
            bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: file.relPath, maxBytes: limit
        ) else { throw CocoaError(.fileReadUnknown) }
        return bytes
    }

    /// Whether a newer change to `relPath` in `window` takes this one's place. A rename and a
    /// removal say something else, so they stay.
    nonisolated private static func isReplaced(_ event: FolderPendingEvent, relPath: String, window: FolderWindow) -> Bool {
        event.relPath == relPath && event.window == window && event.verb != .renamed && event.verb != .removed
    }

    /// When a change happened: the file's own time, or now when that isn't later than the note's
    /// `last` change. The journal would otherwise ignore an older copy put back.
    nonisolated private static func changeMs(fileMs: Int64, last: Int64?, nowMs: Int64) -> Int64 {
        let ms = min(fileMs, nowMs)
        guard let last, ms <= last else { return ms }
        return nowMs
    }

    /// A note's text as it is on this device now.
    nonisolated private struct NoteChange {
        var relPath: String
        /// Text that is queued again keeps the kind it was given.
        var kind = FolderFileKind.note
        var text: String?
        var contentHash: String?
        var metadata: FolderPlatformMetadata
        var backfill = false
        /// Text the journal may have already taken without its reply getting here.
        var mayHaveGone = false
        var carried: FolderPendingEvent? = nil
    }

    /// Waiting changes follow a renamed file. The rename itself is queued plain, once: until it has
    /// gone, the journal knows the file by its first name. A note's newest waiting text then goes
    /// as any other edit does.
    nonisolated private static func moveWaitingChanges(
        from oldRel: String,
        to file: FolderWalkedFile,
        tracked: FolderTrackedFile,
        in folder: inout FolderRecord,
        clock: any FolderClock,
        nowMs: Int64
    ) {
        var rename: FolderPendingEvent?
        var texts: [FolderPendingEvent] = []
        folder.pending = folder.pending.compactMap { event in
            guard event.relPath == oldRel, event.verb != .removed else { return event }
            let hasText = event.kind == .note && event.delivery == .content
            if hasText { texts.append(event) }
            if event.verb == .renamed { rename = event }
            if hasText || event.verb == .renamed { return nil }
            var moved = event
            moved.relPath = file.relPath
            moved.id = folderEventID(folderID: folder.id, relPath: file.relPath, verb: event.verb, eventMs: event.eventMs)
            return moved
        }

        let knownAs = rename?.previousPath ?? (tracked.deliveredToJournal ? oldRel : nil)
        if let knownAs, knownAs != file.relPath {
            let stamp = clock.stamp(at: rename?.eventMs ?? nowMs)
            folder.pending.append(FolderPendingEvent(
                id: folderEventID(folderID: folder.id, relPath: file.relPath, verb: .renamed, eventMs: stamp.ms),
                relPath: file.relPath,
                previousPath: knownAs,
                verb: .renamed,
                kind: tracked.kind,
                delivery: .metadataOnly,
                eventMs: stamp.ms,
                observedMs: nowMs,
                offsetSeconds: stamp.offsetSeconds,
                window: stamp.window(),
                windowEndMs: stamp.windowEndMs(),
                metadata: file.metadata,
                contentHash: tracked.contentHash
            ))
        }
        if let newest = texts.max(by: { $0.eventMs < $1.eventMs }) {
            Self.queueNoteChange(
                NoteChange(
                    relPath: file.relPath,
                    text: newest.notePayload,
                    contentHash: newest.contentHash,
                    metadata: file.metadata,
                    backfill: texts.contains(where: \.backfill),
                    mayHaveGone: texts.contains { $0.tries > 0 },
                    carried: newest.verb == .added ? newest : nil
                ),
                in: &folder, clock: clock, nowMs: nowMs
            )
        }
    }

    /// Queue a note's current text, once per five-minute window. Text the journal already has goes
    /// again only when another change to the note is waiting or may have gone.
    nonisolated private static func queueNoteChange(
        _ change: NoteChange,
        in folder: inout FolderRecord,
        clock: any FolderClock,
        nowMs: Int64
    ) {
        let relPath = change.relPath
        let tracked = folder.files[relPath]
        let original = change.carried ?? folder.pending.last { $0.relPath == relPath && $0.verb == .added }
        let waitingMs = folder.pending.filter { $0.paths.contains(relPath) }.map(\.eventMs).max()
        let last = [waitingMs, tracked?.lastNoteMs, folder.leftNames?[relPath]].compactMap { $0 }.max()
        let stamp = clock.stamp(at: Self.changeMs(fileMs: change.carried?.eventMs ?? change.metadata.modifiedMs, last: last, nowMs: nowMs))
        let window = stamp.window()

        // Older text can still be waiting when the file is a document. Its own change is newer.
        let isDocument = tracked.map { $0.kind != .note } ?? false
        var goesAgain = false
        var mayHaveGone = change.mayHaveGone
        var backfill = change.backfill
        folder.pending = folder.pending.compactMap { event in
            guard event.relPath == relPath, !(isDocument && event.replacesNote) else { return event }
            let hasContent = event.delivery == .content
            // Without its text, a waiting change could only have sent bytes the file no longer has,
            // from a failed read or from when it was a document.
            guard event.window == window || (hasContent && event.notePayload == nil) else {
                if hasContent { goesAgain = true }
                return event
            }
            // The journal may have one that was tried, so that one isn't rewritten.
            if hasContent && event.tries > 0 { goesAgain = true }
            if event.verb == .renamed && hasContent && event.tries == 0 {
                var plain = event
                plain.delivery = .metadataOnly
                plain.notePayload = nil
                return plain
            }
            guard event.verb != .renamed, event.verb != .removed else { return event }
            backfill = backfill || event.backfill
            if hasContent && event.tries > 0 { mayHaveGone = true }
            return nil
        }
        if !goesAgain, !mayHaveGone, let before = tracked?.lastNoteText, let after = change.text,
           FoldersClassifier.sameNoteText(before, after)
        {
            return
        }
        // What takes the place of one that was tried counts as tried, so undoing it is sent too.
        let tries = mayHaveGone ? 1 : 0

        // A rename in the same window takes the text in its own line, unless it was tried already or
        // something else has happened at this name since.
        if change.kind == .note, change.text != nil,
           let at = folder.pending.firstIndex(where: {
               $0.relPath == relPath && $0.verb == .renamed && $0.window == window && $0.tries == 0
           }),
           !folder.pending.indices.contains(where: {
               $0 != at && folder.pending[$0].eventMs >= folder.pending[at].eventMs && folder.pending[$0].paths.contains(relPath)
           })
        {
            // The line is a note's now, even if the file has since become a document.
            folder.pending[at].kind = .note
            folder.pending[at].delivery = .content
            folder.pending[at].fallbackDetails = nil
            folder.pending[at].observedMs = nowMs
            folder.pending[at].metadata = change.metadata
            folder.pending[at].contentHash = change.contentHash
            folder.pending[at].notePayload = change.text
            folder.pending[at].backfill = folder.pending[at].backfill || backfill
            folder.pending[at].tries = tries
            return
        }
        let isNew = tracked?.lastNoteText == nil && (change.text != nil || tracked?.deliveredToJournal != true)
        let verb: FolderActivityVerb = isNew ? .added : .edited
        folder.pending.append(FolderPendingEvent(
            id: folderEventID(folderID: folder.id, relPath: relPath, verb: verb, eventMs: stamp.ms),
            relPath: relPath,
            previousPath: nil,
            verb: verb,
            alreadyThere: isNew ? (original.map { $0.alreadyThere } ?? true) : nil,
            kind: change.kind,
            delivery: .content,
            eventMs: stamp.ms,
            observedMs: nowMs,
            offsetSeconds: stamp.offsetSeconds,
            window: window,
            windowEndMs: stamp.windowEndMs(),
            metadata: change.metadata,
            contentHash: change.contentHash,
            notePayload: change.text,
            backfill: backfill,
            tries: tries
        ))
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
        var available: [(folder: FolderRecord, window: FolderWindow, order: FolderSendOrder)] = []

        for folder in self.store.ledger.folders {
            guard folder.canDeliver, folder.attention == nil, !self.softwarePackagesRechecking.contains(folder.id) else { continue }
            let order = await self.sendOrder(for: folder, nowMs: nowMs)
            for window in Set(order.ready.map(\.window)) { available.append((folder, window, order)) }
        }
        for (folder, window, order) in available.sorted(by: { $0.window > $1.window }) {
            for candidates in order.batches(in: window) {
                if let delivery = await self.prepareWindow(folder, window: window, candidates: candidates) {
                    return delivery
                }
            }
        }
        return nil
    }

    private func sendOrder(for folder: FolderRecord, nowMs: Int64) async -> FolderSendOrder {
        let fs = self.fileSystem
        let partlyListed = self.partlyListed.contains(folder.id)
        let sendable = self.sendable(folder)
        return await Task.detached(priority: .utility) {
            var pending = sendable
            var order = FolderSendOrder(pending, nowMs: nowMs)
            // Until the whole folder can be listed, nothing will say where a missing note went, so
            // newer changes don't wait for it.
            while partlyListed {
                let missing = Set(order.inTheWay.filter { !Self.isPresent($0, in: folder, fs) }.map(\.id))
                if missing.isEmpty { break }
                pending.removeAll { missing.contains($0.id) }
                order = FolderSendOrder(pending, nowMs: nowMs)
            }
            return order
        }.value
    }

    /// Whether the file a change needs is there, and known to be of its kind. A removal needs none, and
    /// text a change holds goes even when only iCloud has the file.
    nonisolated private static func isPresent(
        _ event: FolderPendingEvent, in folder: FolderRecord, _ fileSystem: any FolderFileSystem
    ) -> Bool {
        event.verb == .removed || (!folder.waitsForItsKind(event) && fileSystem.fileExists(
            bookmarkData: folder.bookmarkData,
            fallbackPath: folder.canonicalPath,
            relPath: event.relPath,
            requireLocal: event.needsItsFile
        ))
    }

    private func prepareWindow(
        _ folder: FolderRecord, window: FolderWindow, candidates: [FolderPendingEvent]
    ) async -> FolderSegmentDelivery? {
        let fs = self.fileSystem
        let supported = self.supported

        struct CheckedDelivery: Sendable {
            var selectedEvents: [FolderPendingEvent]
            var contentFiles: [FolderStagedContentFile]
            /// Files whose waiting change is of bytes they no longer have.
            var changedFiles: [String]
        }

        let checked: CheckedDelivery = await Task.detached(priority: .utility) {
            var payloadBytes: UInt64 = 0
            var selectedEvents: [FolderPendingEvent] = []
            var stagedFiles: [FolderStagedContentFile] = []
            var changedFiles: [String] = []
            // Names of notes with a change left out here. Their newer changes wait too.
            var waiting = Set<String>()
            func leaveOut(_ ev: FolderPendingEvent) {
                if ev.isOrdered { waiting.formUnion(ev.paths) }
            }

            for ev in candidates {
                if selectedEvents.count >= 5_000 { break }
                if ((ev.isOrdered || ev.replacesNote) && !waiting.isDisjoint(with: ev.paths))
                    || !Self.isPresent(ev, in: folder, fs)
                {
                    leaveOut(ev)
                    continue
                }
                if ev.delivery != .content {
                    selectedEvents.append(ev)
                    continue
                }
                let size = ev.metadata.sizeBytes
                if stagedFiles.count >= FolderConstants.maxUploadContentParts
                    || (!stagedFiles.isEmpty && size > (96 * 1024 * 1024) - payloadBytes)
                {
                    leaveOut(ev)
                    continue
                }
                // One that has failed may be of bytes its file no longer has. An earlier version kept
                // the first hash of a file renamed and edited at once, or of an edited picture.
                if ev.tries > 0, ev.needsItsFile, let hash = ev.contentHash,
                   let bytes = try? fs.readFile(
                        bookmarkData: folder.bookmarkData,
                        fallbackPath: folder.canonicalPath,
                        relPath: ev.relPath,
                        maxBytes: supported.maxContentBytes
                   ), folderSHA256Hex(bytes) != hash
                {
                    changedFiles.append(ev.relPath)
                    leaveOut(ev)
                    continue
                }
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
                contentFiles: stagedFiles,
                changedFiles: changedFiles
            )
        }.value

        if !checked.changedFiles.isEmpty,
           let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folder.id && $0.pending == folder.pending })
        {
            for path in checked.changedFiles { self.store.ledger.folders[idx].files[path]?.readAgain() }
            self.saveList()
        }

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

    /// Whether everything in an upload still waits as it did when the upload was prepared. The same
    /// change can since have become another kind or details only, or its folder's photo choices may no
    /// longer allow it.
    private func isCurrent(_ delivery: FolderSegmentDelivery, path: String) -> Bool {
        guard let live = self.folder(id: delivery.folderID), live.canDeliver, live.attention == nil,
              !self.softwarePackagesRechecking.contains(live.id),
              live.canonicalPath == path, live.kinds == delivery.kinds, live.facet?.name == delivery.facet
        else { return false }
        let waiting = Dictionary(live.pending.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sendsPhotoBytes = self.sendsPhotoBytes(live)
        return delivery.events.allSatisfy { event in
            guard let now = waiting[event.id] else { return false }
            return now.verb == event.verb && now.kind == event.kind && now.delivery == event.delivery
                && now.contentHash == event.contentHash && !live.waitsForItsKind(now)
                && (sendsPhotoBytes || !event.isPhotoContent)
        }
    }

    /// Record the journal's reply for a delivered five-minute segment.
    func recordOutcome(delivery: FolderSegmentDelivery, outcome: FolderDeliveryOutcome) {
        let nowMs = self.clock.nowMs()
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == delivery.folderID }) else { return }
        // A waiting addition can keep its time and ID when its bytes change.
        let pending = Dictionary(self.store.ledger.folders[idx].pending.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let matching = delivery.events.filter { event in
            guard let live = pending[event.id] else { return false }
            // A lost reply still costs a try if the same photo now goes as details only.
            if case .hold = outcome, event.isPhotoContent, live.kind == .photo,
               live.delivery == .metadataOnly, live.metadata == event.metadata { return true }
            return live.delivery == event.delivery && live.contentHash == event.contentHash
        }
        guard !matching.isEmpty else { return }
        let ids = Set(matching.map(\.id))

        switch outcome {
        case .delivered, .deliveredWithRefusedContent, .removedInJournal:
            let refusedPaths: Set<String>
            if case .deliveredWithRefusedContent(let paths) = outcome {
                refusedPaths = Set(paths)
            } else {
                refusedPaths = []
            }
            var completedBackfill = 0
            var fallbackEvents: [FolderPendingEvent] = []
            var cloudCopiesDone: [String] = []
            var deliveredIntakeIDs: [String] = []
            let intakeDate = Date(timeIntervalSince1970: Double(nowMs) / 1_000.0)

            for ev in matching {
                if refusedPaths.contains(ev.relPath) && ev.delivery == .content {
                    if ev.verb != .removed {
                        self.store.ledger.folders[idx].addRefusedFiles([ev.relPath])
                    }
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
                if outcome.tookSomethingIn, ev.delivery == .content, !refusedPaths.contains(ev.relPath), ev.verb != .removed {
                    self.store.ledger.folders[idx].clearRefusedFile(ev.relPath)
                }
                if ev.fallbackDetails == true { self.store.ledger.folders[idx].fallbackToDetails += 1 }
                if ev.backfill {
                    completedBackfill += 1
                }
                self.store.ledger.folders[idx].itemsTakenIn += 1
                self.store.ledger.folders[idx].lastTakenInMs = nowMs
                deliveredIntakeIDs.append(ev.id)

                // A removal's reply says nothing about a new file at that name.
                if ev.verb != .removed, var tracked = self.store.ledger.folders[idx].files[ev.relPath] {
                    // Nor does a rename alone give the journal the file.
                    if ev.delivery == .content || ev.verb != .renamed { tracked.deliveredToJournal = true }
                    if ev.delivery == .content, let hash = ev.contentHash {
                        tracked.lastSentHash = hash
                    }
                    if ev.kind == .note { tracked.lastNoteMs = ev.eventMs }
                    if ev.delivery == .content {
                        // Undoing is news once the journal keeps it as something else.
                        tracked.lastNoteText = ev.kind == .note ? ev.notePayload : nil
                    }
                    if tracked.fetchedFromCloud == true {
                        cloudCopiesDone.append(ev.relPath)
                    }
                    self.store.ledger.folders[idx].files[ev.relPath] = tracked
                }
            }

            self.intake?.recordFolderItems(eventIDs: deliveredIntakeIDs, now: intakeDate)

            let refusedIDs = Set(fallbackEvents.map(\.id))
            self.store.ledger.folders[idx].rememberLeftNames(
                matching.filter { !refusedIDs.contains($0.id) }, noteExtensions: self.supported.noteExtensions
            )
            self.store.ledger.folders[idx].pending.removeAll { ids.contains($0.id) }
            self.store.ledger.folders[idx].pending.append(contentsOf: fallbackEvents)
            self.releaseCloudCopies(folderIndex: idx, relPaths: cloudCopiesDone)
            self.store.ledger.folders[idx].backfillDone += completedBackfill

        case .allFilesRefused(let paths):
            let refusedSet = Set(paths)
            var converted = 0
            var refusedToRecord: [String] = []
            for i in self.store.ledger.folders[idx].pending.indices {
                let ev = self.store.ledger.folders[idx].pending[i]
                guard ids.contains(ev.id) else { continue }
                if ev.delivery == .content && (refusedSet.isEmpty || refusedSet.contains(ev.relPath)) {
                    if ev.verb != .removed {
                        refusedToRecord.append(ev.relPath)
                    }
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
                // A local refusal sent nothing. Keep siblings and any newer replacement.
                for ev in matching where ev.verb != .removed && (refusedSet.isEmpty || refusedSet.contains(ev.relPath)) {
                    refusedToRecord.append(ev.relPath)
                }
                self.store.ledger.folders[idx].pending.removeAll {
                    ids.contains($0.id) && (refusedSet.isEmpty || refusedSet.contains($0.relPath))
                }
            }
            self.store.ledger.folders[idx].addRefusedFiles(refusedToRecord)

        case .invalidPermanent:
            self.store.ledger.folders[idx].addRefusedFiles(
                matching.filter { $0.verb != .removed }.map(\.relPath)
            )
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

        self.store.ledger.folders[idx].refreshBackfillProgress()
        self.saveList()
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

    /// Remove the local copies this app downloaded from iCloud once the journal has them, nothing else
    /// waits on their bytes and that is saved, so bringing in a large iCloud folder doesn't fill the device.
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
        self.enqueueCloudReleases(folder: folder, copies: done)
    }

    private func enqueueCloudReleases(
        folder: FolderRecord,
        copies: [(path: String, size: UInt64, mtimeMs: Int64)]
    ) {
        guard !copies.isEmpty else { return }
        let fs = self.fileSystem
        let bookmark = folder.bookmarkData
        let fallbackPath = folder.canonicalPath
        self.cloudReleasesOwed.append {
            for item in copies {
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

    /// The owner's choice to include or leave out software packages for a folder.
    /// Turning it on for an active or paused folder immediately re-scans and syncs;
    /// turning it off keeps the section visible until the next walk finishes.
    func setIncludeSoftwarePackages(folderID: String, on: Bool) async {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else { return }
        guard self.store.ledger.folders[idx].includesSoftwarePackages != on else { return }

        self.bumpSoftwareChoiceEpoch(for: folderID)
        self.bumpPhotoStateEpoch(for: folderID)

        let mode = self.store.ledger.folders[idx].mode
        if on {
            self.store.ledger.folders[idx].includeSoftwarePackages = true
            self.softwarePackagesRechecking.remove(folderID)
            if mode == .on || mode == .paused {
                let uncovered = FolderSoftwarePackages.mergePackagePrefixesCI(
                    self.store.ledger.folders[idx].excludedPackagesList
                        + self.store.ledger.folders[idx].silentExcludedPackagesList
                )
                if !uncovered.isEmpty {
                    let mergedSpan = FolderSoftwarePackages.mergePackagePrefixesCI(
                        (self.store.ledger.folders[idx].softwareSpanPrefixes ?? []) + uncovered
                    )
                    self.store.ledger.folders[idx].softwareSpanPrefixes = mergedSpan.isEmpty ? nil : mergedSpan
                    var inv = self.store.ledger.folders[idx].inventory ?? FolderInventory()
                    inv.addSkipped(uncovered)
                    self.store.ledger.folders[idx].inventory = inv

                    if self.store.ledger.folders[idx].sharedPhotoPathActive {
                        let mergedPhoto = FolderSoftwarePackages.mergePackagePrefixesCI(
                            self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixList + uncovered
                        )
                        self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = mergedPhoto.isEmpty ? nil : mergedPhoto
                        if var pState = self.ensurePhotoStateLoaded(folderID: folderID) {
                            pState.needsWalkBeforeFullScan = true
                            self.photoStates[folderID] = pState
                            self.savePhotoState(pState, folderID: folderID, .choice)
                        }
                    }
                }
            }
            self.store.ledger.folders[idx].excludedPackages = nil
            self.store.ledger.folders[idx].silentExcludedPackages = nil
        } else {
            self.store.ledger.folders[idx].includeSoftwarePackages = nil
            let carriedPending = FolderSoftwarePackages.mergePackagePrefixesCI(
                self.store.ledger.folders[idx].silentExcludedPackagesList
                    + (self.store.ledger.folders[idx].softwareSpanPrefixes ?? [])
                    + self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixList
            )
            self.store.ledger.folders[idx].silentExcludedPackages = carriedPending.isEmpty ? nil : carriedPending
            self.store.ledger.folders[idx].softwareSpanPrefixes = nil
            let hadPhotoUncovered = !self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixList.isEmpty
            self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = nil
            self.softwarePackagesRechecking.insert(folderID)
            if self.store.ledger.folders[idx].sharedPhotoPathActive,
               var pState = self.ensurePhotoStateLoaded(folderID: folderID)
            {
                var photoChanged = Self.retireSoftwarePhotos(in: &pState, prefixes: carriedPending)
                if hadPhotoUncovered && (!pState.needsFullScan || pState.bootstrapZeroScanPending) && pState.needsWalkBeforeFullScan {
                    pState.needsWalkBeforeFullScan = false
                    photoChanged = true
                }
                if photoChanged {
                    self.photoStates[folderID] = pState
                    self.savePhotoState(pState, folderID: folderID, .choice)
                }
            }
        }
        self.previewsByFolderID.removeValue(forKey: folderID)
        self.saveList(.choice)
        self.bump()

        if mode == .on || mode == .paused {
            await self.scanFolder(folderID: folderID)
            await self.drainPending()
        }
    }

    nonisolated fileprivate static func retireSoftwarePhotos(
        in state: inout FolderPhotoSyncState,
        prefixes: [String]
    ) -> Bool {
        guard !prefixes.isEmpty else { return false }
        var changed = false
        for (cid, item) in state.items where FolderSoftwarePackages.pathUnderPrefixesCI(item.relPath, prefixes: prefixes) {
            state.items.removeValue(forKey: cid)
            state.pendingWanted.removeValue(forKey: cid)
            if item.syncedRevision != nil || item.syncedRelPath != nil {
                state.pendingRemovedIDs.insert(cid)
            }
            changed = true
        }
        return changed
    }

    /// The owner's choice to download a folder's iCloud-only files. Turning it on checks the folder now.
    func setDownloadsFromCloud(folderID: String, on: Bool) async {
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }) else { return }
        // Turning it off keeps the record of files already downloaded, so their downloads are still removed.
        self.store.ledger.folders[idx].downloadsFromCloud = on
        self.saveList(.choice)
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
            self.isSending = true
            guard self.isPaired else { break }
            if self.capabilityListed != true || self.folderPhotosCapabilityListed != true {
                let generation = self.pairingGeneration
                let caps = await self.transport.checkCapabilities()
                guard self.pairingGeneration == generation else { break }
                if let cap = caps.folder {
                    self.capabilityListed = cap
                    self.bump()
                }
                if let photoCap = caps.folderPhotos {
                    self.recordFolderPhotosAnswer(photoCap)
                    self.bump()
                }
            }
            guard self.capabilityListed == true else { break }
            if !self.hasJournalList { await self.loadSupportedList() }
            guard self.hasJournalList else { break }

            var deliveredAny = 0
            while !Task.isCancelled && deliveredAny < 200 {
                for id in self.foldersToScan.sorted() {
                    await self.lookThrough(folderID: id, allowCloudFetch: allowCloudFetch)
                }
                guard let delivery = await self.nextDelivery() else { break }
                guard self.isPaired, self.hasJournalList, let folder = self.folder(id: delivery.folderID), folder.canDeliver else { break }
                let bookmark = folder.bookmarkData
                let fallbackPath = folder.canonicalPath
                let fs = self.fileSystem
                let supported = self.supported

                self.inFlightCount = 1
                self.isUploadStopped = false
                self.bump()
                let generation = self.pairingGeneration
                let journal = self.journalDeliveries?.pairedJournal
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
                                    requireLocal: event.needsItsFile
                                )
                            }
                        }.value
                        guard let self else { return false }
                        let canSend = stillPresent && self.isPaired && self.pairingGeneration == generation
                            && self.isCurrent(delivery, path: fallbackPath)
                        self.isUploadStopped = !canSend
                        return canSend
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
                // Changed while it was prepared, so nothing went. That isn't a failed try: prepare it again.
                if outcome == .hold, self.isUploadStopped, !self.isCurrent(delivery, path: fallbackPath) { continue }
                self.recordOutcome(delivery: delivery, outcome: outcome)
                if outcome.tookSomethingIn { self.journalDeliveries?.note(sentTo: journal) }
                self.onProgressChanged?()
                if outcome == .hold || outcome == .timeCalled {
                    break
                }
                deliveredAny += 1
            }
            self.isSending = false

            if self.folderPhotosCapabilityListed == true && !Task.isCancelled {
                await self.syncAllFolderPhotos(allowRemote: allowCloudFetch)
            }
            // A look that started meanwhile drains again when it ends.
        } while self.drainRequestedAgain && !self.isScanning && !Task.isCancelled

        self.isSending = false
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

    /// Whether a file would come in as a photo. One that is only in iCloud may still turn out to be a
    /// screenshot.
    nonisolated private static func mayBePhoto(_ file: FolderWalkedFile, supported: FolderSupportedList) -> Bool {
        !file.isScreenshot && Self.isStillImageExtension(file.metadata.extensionLower, supported: supported)
    }

    private func savedPhotoState(folderID: String) -> FolderPhotoSyncState? {
        if let existing = self.photoStates[folderID] {
            return existing
        }
        guard !self.photoStatesToDelete.contains(folderID),
              case .state(let loaded) = self.store.loadPhotoSyncState(folderID: folderID)
        else {
            return nil
        }
        self.photoStates[folderID] = loaded
        return loaded
    }

    /// An opted-in folder's photo state. `nil` while it can't be read: then its photos wait, and the
    /// next look reads it again.
    private func ensurePhotoStateLoaded(folderID: String) -> FolderPhotoSyncState? {
        if let existing = self.photoStates[folderID] {
            return existing
        }
        guard let idx = self.store.ledger.folders.firstIndex(where: { $0.id == folderID }),
              self.store.ledger.folders[idx].photoPathOptedIn else { return nil }
        switch self.store.loadPhotoSyncState(folderID: folderID) {
        case .state(let loaded):
            self.photoStates[folderID] = loaded
            return loaded
        case .unavailable:
            return nil
        case .missing:
            break
        case .broken:
            guard self.store.setAsidePhotoSyncState(folderID: folderID) else { return nil }
        }
        return self.replaceLostPhotoState(idx: idx)
    }

    /// Which photos were held out isn't known any more, so everything there is until the owner asks
    /// for older photos. The journal keeps the choices it already has.
    private func replaceLostPhotoState(idx: Int) -> FolderPhotoSyncState {
        let folder = self.store.ledger.folders[idx]
        foldersEngineLog.error("folder photo state was lost")
        var state = self.newPhotoState()
        if folder.mode == .settingUp, !folder.returning {
            // Its first setup isn't done, so nothing was held out.
            state.prepareNewFolderSetup()
        } else {
            state.optInExistingFolder(existing: folder.knownPhotoFiles)
            state.initialSetupSent = true
            state.initialSeedUnconfirmed = true
            self.store.ledger.folders[idx].photoInventoryOwed = true
        }
        self.bumpPhotoStateEpoch(for: folder.id)
        self.photoStates[folder.id] = state
        self.saveList()
        self.savePhotoState(state, folderID: folder.id)
        return state
    }

    /// The journal can remember photo ids from an earlier state of the same folder, so new ones start
    /// past any it may know.
    private func newPhotoState() -> FolderPhotoSyncState {
        var state = FolderPhotoSyncState()
        state.nextSeq = UInt64(max(1, self.clock.nowMs()))
        return state
    }

    private func scheduleFolderPhotoSync(folderID: String) {
        let prev = self.photoSyncTasks[folderID]
        let task = Task { [weak self] in
            if let prev { await prev.value }
            guard let self else { return }
            // Look now, so that photos that arrive once the app has closed count as new.
            if self.folder(id: folderID)?.photoInventoryOwed == true {
                await self.scanFolder(folderID: folderID, allowCloudFetch: false)
            }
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
        let generation = self.pairingGeneration
        if self.folderPhotosCapabilityListed != true {
            let caps = await self.transport.checkCapabilities()
            guard self.pairingGeneration == generation else { return }
            if let photoCap = caps.folderPhotos {
                self.recordFolderPhotosAnswer(photoCap)
                self.bump()
            }
        }
        guard self.folderPhotosCapabilityListed == true else { return }

        let ids = self.store.ledger.pendingPhotoTurnOffs.sorted()
        let adapter = IOSFolderPhotoTransportAdapter(transport: self.transport, journalDeliveries: self.journalDeliveries)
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
                self.saveList()
                self.bump()
            },
            onDisabled: { @MainActor [weak self] in
                self?.markFolderPhotosDisabled(generation: generation)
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
            let generation = self.pairingGeneration
            let caps = await self.transport.checkCapabilities()
            guard self.pairingGeneration == generation else { return }
            if let cap = caps.folder { self.capabilityListed = cap }
            if let photoCap = caps.folderPhotos { self.recordFolderPhotosAnswer(photoCap) }
            self.bump()
        }
        guard self.folderPhotosCapabilityListed == true else { return }
        if !self.hasJournalList { await self.loadSupportedList() }
        guard self.hasJournalList else { return }
        if self.activePhotoSyncTokens[folderID] != nil {
            self.photoSyncRequestedAgain[folderID] = (self.photoSyncRequestedAgain[folderID] ?? false) || allowRemote
            return
        }
        guard !self.softwarePackagesRechecking.contains(folderID) else { return }

        let passToken = UUID()
        self.activePhotoSyncTokens[folderID] = passToken
        defer {
            if self.activePhotoSyncTokens[folderID] == passToken {
                self.activePhotoSyncTokens.removeValue(forKey: folderID)
            }
        }

        var nextAllowRemote: Bool? = allowRemote
        while let currentAllowRemote = nextAllowRemote, !Task.isCancelled {
            nextAllowRemote = nil
            guard self.isPaired,
                  self.folderPhotosCapabilityListed == true,
                  self.hasJournalList,
                  !self.softwarePackagesRechecking.contains(folderID),
                  let initialFolder = self.folder(id: folderID),
                  initialFolder.mode == .on || initialFolder.mode == .paused,
                  initialFolder.sharedPhotoPathActive,
                  initialFolder.attention == nil,
                  let initialState = self.ensurePhotoStateLoaded(folderID: folderID)
            else {
                self.photoSyncRequestedAgain.removeValue(forKey: folderID)
                return
            }
            let nowMs = self.clock.nowMs()
            if let retryAfter = initialState.retryAfterMs, nowMs < retryAfter {
                self.photoSyncRequestedAgain.removeValue(forKey: folderID)
                return
            }

            let expectedEpoch = self.photoStateEpoch[folderID] ?? 0
            let preservedExcluded = initialFolder.includesSoftwarePackages
                ? []
                : FolderSoftwarePackages.mergePackagePrefixesCI(
                    initialFolder.excludedPackagesList + initialFolder.silentExcludedPackagesList
                )
            let host = IOSFolderPhotoSyncHost(
                engine: self,
                folderID: folderID,
                expectedEpoch: expectedEpoch,
                generation: self.pairingGeneration,
                expectedCanonicalPath: initialFolder.canonicalPath,
                bookmarkData: initialFolder.bookmarkData,
                isCloudProvider: initialFolder.isCloudProvider,
                allowRemotePass: currentAllowRemote,
                includeSoftwarePackages: initialFolder.includesSoftwarePackages,
                photoHistoryOptedIn: initialFolder.photoHistoryOptedIn,
                photoAwaitingInitialRange: initialFolder.photoAwaitingInitialRange == true,
                photoUncoveredSoftwarePrefixes: initialFolder.photoUncoveredSoftwarePrefixList,
                preservedExcludedPackages: preservedExcluded,
                fileSystem: self.fileSystem,
                supported: self.supported,
                counters: self.photoIOCounters
            )
            let adapter = IOSFolderPhotoTransportAdapter(transport: self.transport, journalDeliveries: self.journalDeliveries)
            await FolderPhotoSyncRunner.runPass(
                deviceName: self.deviceNameProvider(),
                deviceKind: self.deviceKind,
                host: host,
                transport: adapter
            )
            guard self.activePhotoSyncTokens[folderID] == passToken else { return }
            nextAllowRemote = self.photoSyncRequestedAgain.removeValue(forKey: folderID)
        }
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
              !self.softwarePackagesRechecking.contains(folderID),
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
        status: PhotoCollectionStatus?,
        uncoveredSoftwarePrefixes: [String]? = nil
    ) -> Bool {
        guard self.pairingGeneration == generation,
              (self.photoStateEpoch[folderID] ?? 0) == expectedEpoch,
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
        self.unsavedPhotoStates[folderID] = nil
        self.photoStates[folderID] = next
        var ledgerDirty = false
        if let status {
            let opted = status.isPhotoHistoryOptedIn
            if self.store.ledger.folders[idx].photoHistoryOptedIn != opted {
                self.store.ledger.folders[idx].photoHistoryOptedIn = opted
                ledgerDirty = true
            }
            let awaiting: Bool? = (status.substate == "choose" || status.substate == "awaiting_range") ? true : nil
            if self.store.ledger.folders[idx].photoAwaitingInitialRange != awaiting {
                self.store.ledger.folders[idx].photoAwaitingInitialRange = awaiting
                ledgerDirty = true
            }
        }
        if let uncoveredSoftwarePrefixes {
            let normalized: [String]? = uncoveredSoftwarePrefixes.isEmpty
                ? nil
                : FolderSoftwarePackages.mergePackagePrefixesCI(uncoveredSoftwarePrefixes)
            if self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes != normalized {
                self.store.ledger.folders[idx].photoUncoveredSoftwarePrefixes = normalized
                ledgerDirty = true
            }
        }
        if ledgerDirty {
            self.saveList()
        }
        self.bump()
        return true
    }

    fileprivate func markFolderPhotosDisabled(generation: UInt64) {
        guard self.pairingGeneration == generation else { return }
        self.recordFolderPhotosAnswer(false)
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
    let journalDeliveries: JournalDeliveryRecord?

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
        let journal = await self.journalDeliveries?.pairedJournal
        switch await self.transport.uploadFolderPhotoPixels(
            filename: filename,
            bytes: bytes,
            metaPhoto: metaPhoto,
            capturedAt: capturedAt,
            canSend: { await isCurrent() }
        ) {
        case .ack(let ack):
            // The journal also answers this way to say it doesn't want the photo, or can't take it.
            if ack.clientClass == .delivered { await self.journalDeliveries?.note(sentTo: journal) }
            return .ack(ack)
        case .folderPhotosDisabled: return .disabled
        case .scanRestartRequired: return .scanRestart
        case .retryable(_, let ms):
            if let ms { return .busy(retryAfterSeconds: Double(ms) / 1000.0) }
            return .transient
        case .permanentFailure(let code, let reason): return .rejected(statusCode: code, reasonCode: reason)
        }
    }
}

private nonisolated final class PhotoUncoveredPrefixBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String]?

    func set(_ prefixes: [String]) {
        self.lock.withLock { self.value = prefixes }
    }

    func take() -> [String]? {
        self.lock.withLock {
            let out = self.value
            self.value = nil
            return out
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
    let includeSoftwarePackages: Bool
    let photoHistoryOptedIn: Bool
    let photoAwaitingInitialRange: Bool
    let photoUncoveredSoftwarePrefixes: [String]
    let preservedExcludedPackages: [String]
    let fileSystem: any FolderFileSystem
    let supported: FolderSupportedList
    let counters: FolderPhotoIOCounters
    let uncoveredBox = PhotoUncoveredPrefixBox()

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
        let updatedUncovered = self.uncoveredBox.take()
        return await MainActor.run {
            self.engine?.commitPhotoStateFromRunner(
                state,
                folderID: self.folderID,
                expectedEpoch: self.expectedEpoch,
                generation: self.generation,
                expectedCanonicalPath: self.expectedCanonicalPath,
                status: status,
                uncoveredSoftwarePrefixes: updatedUncovered
            ) ?? false
        }
    }

    func performWalkAndProbes(state: FolderPhotoSyncState) async -> FolderPhotoWalkProbeOutcome? {
        let fs = self.fileSystem
        let supported = self.supported
        let bookmark = self.bookmarkData
        let fallbackPath = self.expectedCanonicalPath
        let isCloud = self.isCloudProvider
        let includeSoftware = self.includeSoftwarePackages
        let photoHistoryOptedIn = self.photoHistoryOptedIn
        let photoAwaitingInitialRange = self.photoAwaitingInitialRange
        let uncovered = self.photoUncoveredSoftwarePrefixes
        let preservedExcluded = self.preservedExcludedPackages
        let uncoveredBox = self.uncoveredBox
        let edge = FolderPhotoEdgeIOS(
            fileSystem: fs,
            bookmarkData: bookmark,
            fallbackPath: fallbackPath,
            isCloudProvider: isCloud,
            counters: self.counters
        )
        let isInventoryOwed = await MainActor.run { self.engine?.folder(id: self.folderID)?.photoInventoryOwed == true }
        return await Task.detached(priority: .utility) { () -> FolderPhotoWalkProbeOutcome? in
            guard var walk = try? fs.walk(
                bookmarkData: bookmark,
                fallbackPath: fallbackPath,
                isCloudProvider: isCloud,
                includeSoftwarePackages: includeSoftware
            ) else {
                return nil
            }
            var keptPreserved: [String] = []
            if !includeSoftware && !preservedExcluded.isEmpty && !walk.unreachablePrefixes.isEmpty {
                keptPreserved = preservedExcluded.filter { prefix in
                    walk.unreachablePrefixes.contains { FolderSoftwarePackages.prefixesOverlapCI(prefix, $0) }
                }
                if !keptPreserved.isEmpty {
                    walk.files.removeAll { FolderSoftwarePackages.pathUnderPrefixesCI($0.relPath, prefixes: keptPreserved) }
                }
            }
            let allWalked = walk.files.map(\.photoListing)
            let photoFiles: [FolderPhotoWalkedFile] = walk.files.compactMap { file -> FolderPhotoWalkedFile? in
                guard !file.isScreenshot,
                      FoldersEngine.isStillImageExtension(file.metadata.extensionLower, supported: supported)
                else { return nil }
                return file.photoListing
            }
            var working = state
            var retiredPhotoStateChanged = false
            if !includeSoftware {
                let photoRetire = FolderSoftwarePackages.mergePackagePrefixesCI(walk.retirePackages + keptPreserved)
                if FoldersEngine.retireSoftwarePhotos(in: &working, prefixes: photoRetire) {
                    retiredPhotoStateChanged = true
                }
            }
            if isInventoryOwed { working.reconcileHeldOut(walk, inventory: true) }

            let pendingHistoricalRange =
                (working.pendingRange != nil && working.pendingRange != .newOnly)
                || (working.pendingWidenRange != nil && working.pendingWidenRange != .newOnly)
            let awaitingInitialSetupScan =
                !working.scanCompleted && !working.bootstrapZeroScanPending && working.pendingInitialRange == nil
            let awaitingJournalRangeChoice =
                photoAwaitingInitialRange
                || working.lastStatus?.substate == "choose"
                || working.lastStatus?.substate == "awaiting_range"
            let hasHistory = working.olderPhotoHistoryScanRequested
                || photoHistoryOptedIn
                || (working.lastStatus?.isPhotoHistoryOptedIn ?? false)
                || pendingHistoricalRange
                || awaitingInitialSetupScan
                || awaitingJournalRangeChoice
            let existingCandidateIDs = Set(working.items.keys)
            var uncoveredStateChanged = false

            if !uncovered.isEmpty && !hasHistory {
                let existingItemPaths = Set(working.items.values.map(\.relPath))
                var existingExcluded = Set(working.preOptInExcluded.map(\.relPath))
                for file in photoFiles where FolderSoftwarePackages.pathUnderPrefixesCI(file.relativePath, prefixes: uncovered) {
                    if !existingItemPaths.contains(file.relativePath) && existingExcluded.insert(file.relativePath).inserted {
                        working.preOptInExcluded.append(FolderPhotoPreOptInEntry(relPath: file.relativePath, inode: file.inode))
                        uncoveredStateChanged = true
                    }
                }
                for deferredPath in walk.deferredPaths.sorted()
                where FolderSoftwarePackages.pathUnderPrefixesCI(deferredPath, prefixes: uncovered) {
                    if !existingItemPaths.contains(deferredPath) && existingExcluded.insert(deferredPath).inserted {
                        working.preOptInExcluded.append(
                            FolderPhotoPreOptInEntry(
                                relPath: deferredPath,
                                inode: walk.deferredIdentities[deferredPath]?.photoInode
                            )
                        )
                        uncoveredStateChanged = true
                    }
                }
            }

            // A folder this app isn't allowed into can't hold up a scan of older photos the owner asked for.
            let isWhole = walk.complete || ((state.olderPhotoHistoryScanRequested || !state.scanCompleted) && walk.isWholeButForDeniedFolders)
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
            // A photo that waits for its download under a new name is still in the folder.
            let deferred = Set(walk.deferredIdentities.values.compactMap(\.photoInode))
            let waiting = working.items.values.filter { $0.inode.map(deferred.contains) ?? false }.map(\.relPath)
            let preExistingExcludedPaths = Set(working.preOptInExcluded.map(\.relPath))
            var changed = working.applyWalkAndProbes(
                allWalkedFiles: allWalked,
                photoFiles: photoFiles,
                probeResults: results,
                completeListing: isWhole,
                downedSubmounts: Array(walk.deferredPaths) + walk.unreachablePrefixes + waiting,
                mountedDirectories: walk.verifiedVolumes(inventory: isInventoryOwed)
            ) || working.preOptInExcluded != state.preOptInExcluded || uncoveredStateChanged || retiredPhotoStateChanged

            if !uncovered.isEmpty {
                let remaining: [String]
                if !hasHistory {
                    remaining = uncovered.filter { prefix in
                        walk.unreachablePrefixes.contains { FolderSoftwarePackages.prefixesOverlapCI(prefix, $0) }
                    }
                    if remaining.isEmpty
                        && (!working.needsFullScan || working.bootstrapZeroScanPending)
                        && working.needsWalkBeforeFullScan
                    {
                        working.needsWalkBeforeFullScan = false
                        changed = true
                    }
                } else {
                    // When history is opted in (including `olderPhotoHistoryScanRequested`), a transient
                    // `.unavailable` probe inside an uncovered package must stay retryable instead of being
                    // moved into `preOptInExcluded` by `applyWalkAndProbes`.
                    let beforeRestore = working.preOptInExcluded.count
                    working.preOptInExcluded.removeAll { entry in
                        !preExistingExcludedPaths.contains(entry.relPath)
                            && FolderSoftwarePackages.pathUnderPrefixesCI(entry.relPath, prefixes: uncovered)
                    }
                    if working.preOptInExcluded.count != beforeRestore {
                        changed = true
                    }
                    let completedProbePaths = Set(results.compactMap { res -> String? in
                        if case .unavailable = res.outcome { return nil }
                        return res.relativePath
                    })
                    let pendingProbePaths = Set(probes.map(\.relativePath)).subtracting(completedProbePaths)
                    let anyBlockedOrPending = uncovered.contains { prefix in
                        walk.unreachablePrefixes.contains { FolderSoftwarePackages.prefixesOverlapCI(prefix, $0) }
                            || pendingProbePaths.contains { FolderSoftwarePackages.pathInPrefixCI($0, prefix: prefix) }
                    }
                    if anyBlockedOrPending {
                        // Keep the entire uncovered set atomic and defer `needsFullScan = true` until
                        // every uncovered prefix finishes probing with zero blocked directories. That
                        // way flipping OFF between passes retires every already-probed prefix cleanly
                        // and never leaves `needsWalkBeforeFullScan` wedged by a partial `needsFullScan`.
                        remaining = uncovered
                        if !working.needsWalkBeforeFullScan {
                            working.needsWalkBeforeFullScan = true
                            changed = true
                        }
                    } else {
                        remaining = []
                        let uncoveredAnyPhoto = working.items.values.contains { item in
                            FolderSoftwarePackages.pathUnderPrefixesCI(item.relPath, prefixes: uncovered)
                                && (!existingCandidateIDs.contains(item.candidateID) || item.syncedRevision == nil)
                        }
                        if uncoveredAnyPhoto && !working.needsFullScan {
                            working.needsFullScan = true
                            changed = true
                        }
                        if working.needsWalkBeforeFullScan
                            && (isWhole
                                || !state.needsFullScan
                                || (working.scanCompleted
                                    && !working.olderPhotoHistoryScanRequested
                                    && working.pendingRange == nil
                                    && working.pendingWidenRange == nil
                                    && !working.pendingActivate))
                        {
                            working.needsWalkBeforeFullScan = false
                            changed = true
                        }
                    }
                }
                if remaining != uncovered {
                    uncoveredBox.set(remaining)
                    changed = true
                }
            }

            return FolderPhotoWalkProbeOutcome(state: working, completeListing: isWhole, changed: changed)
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
            self.engine?.markFolderPhotosDisabled(generation: self.generation)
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

private nonisolated extension FolderFileIdentity {
    var photoInode: FolderPhotoInode? {
        guard let device = self.device, let inode = self.inode else { return nil }
        return FolderPhotoInode(device: device, inode: inode)
    }
}

private nonisolated extension FolderWalkedFile {
    var photoListing: FolderPhotoWalkedFile {
        FolderPhotoWalkedFile(
            relativePath: self.relPath,
            inode: self.identity?.photoInode,
            sizeBytes: self.sizeBytes,
            mtimeMs: self.mtimeMs,
            isPlaceholder: self.isPlaceholder,
            birth: self.photoBirth,
            onMount: self.onMount
        )
    }
}

private nonisolated extension FolderRecord {
    var knownPhotoFiles: [(relPath: String, inode: FolderPhotoInode?)] {
        self.files.values.map { ($0.relPath, $0.identity?.photoInode) }
    }
}

private nonisolated extension FolderWalkOutcome {
    /// An empty inventory can be a provider that hasn't listed its contents yet.
    /// A temporary download name may also hide a file we already know.
    func verifiedVolumes(inventory: Bool) -> [String: UInt64]? {
        guard self.complete, self.deferredPaths.isEmpty, self.deferredPartials == 0,
              !inventory || !self.files.isEmpty else { return nil }
        return self.mountedDirectories
    }
}

private nonisolated extension FolderPhotoSyncState {
    mutating func reconcileHeldOut(_ walk: FolderWalkOutcome, inventory: Bool) {
        self.followHeldOut(walk.files.map(\.photoListing), whole: walk.verifiedVolumes(inventory: inventory), inventory: inventory)
        guard inventory else { return }
        let paths = Set(self.preOptInExcluded.map(\.relPath))
        let entries = Set(self.preOptInExcluded)
        for path in walk.deferredPaths.sorted() {
            let inode = walk.deferredIdentities[path]?.photoInode
            if inode == nil && paths.contains(path) { continue }
            let deferred = FolderPhotoPreOptInEntry(relPath: path, inode: inode)
            if !entries.contains(deferred) { self.preOptInExcluded.append(deferred) }
        }
    }
}
