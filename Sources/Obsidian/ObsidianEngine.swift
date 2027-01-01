// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import CryptoKit
import Observation
import os

nonisolated private let obsidianEngineLog = Logger(subsystem: "app.solstone.swift", category: "obsidian")

@MainActor
protocol ObsidianEngineControlling: AnyObject {
    var status: ObsidianSourceStatus { get }
    var wantsBackgroundRefresh: Bool { get }
    func turnOn() async
    func turnOff()
    func pause()
    func resume()
    func checkNow() async
    func retryStoreLoad() async
    func retrySave() async
    func chooseVault(url: URL) async -> Result<Void, ObsidianLocationRefusal>
    func backgroundRefresh() async -> Bool
    func launch() async
    func isAcceptedForSameName(vaultID: String) -> Bool
    func markSameNameAccepted(vaultID: String) -> Bool
}

nonisolated struct ObsidianSourceStatus: Equatable, Sendable {
    enum AttentionReason: Equatable, Sendable {
        case accessLost
        case privateStoreFault
        case privateSaveFault
        case incompleteScan
        case custom(String)

        var sentence: String {
            switch self {
            case .accessLost: ObsidianVocabulary.ACCESS_LOST
            case .privateStoreFault: ObsidianVocabulary.PRIVATE_STORE_FAULT
            case .privateSaveFault: ObsidianVocabulary.PRIVATE_SAVE_FAULT
            case .incompleteScan: ObsidianVocabulary.INCOMPLETE_SCAN
            case .custom(let s): s
            }
        }
    }

    var selectedVaultID: String?
    var vaultName: String?
    var isEnabled: Bool = false
    var isPaused: Bool = false
    var isScanning: Bool = false
    var isEnrolling: Bool = false
    var attention: AttentionReason?
    var lastChecked: Date?
    var unavailableCount: Int = 0
    var tooLargeCount: Int = 0
    var hasHeldEarlierVault: Bool = false
    var totalFoundNotes: Int = 0
    var deliveredNotesCount: Int = 0
    var pendingAndQueuedNotes: Int = 0
    /// Notes the send queue doesn't have yet, which go by themselves or once the owner resumes. What's left
    /// after turning off, or in an earlier vault, goes only if the owner chooses it again.
    var keepsUnqueuedNotes: Bool = false

    /// Whether the active vault skipped oversized notes that cannot go into the journal.
    var hasRefused: Bool {
        self.isEnabled && self.tooLargeCount > 0
    }

    var tileState: SourceState {
        if self.attention != nil { return .needsAttention }
        if self.selectedVaultID == nil { return .readyToSetUp }
        if self.isEnrolling { return .enrolling }
        if !self.isEnabled { return .off }
        if self.isScanning && self.lastChecked == nil { return .checking }
        if self.isPaused { return .paused }
        return .active
    }

    var showsRetryStoreLoad: Bool {
        self.attention == .privateStoreFault
    }

    var showsRetrySave: Bool {
        self.attention == .privateSaveFault
    }

    var allowsChooseVaultInSetup: Bool {
        self.attention != .privateStoreFault
    }
}

@MainActor
extension ObsidianEngineControlling {
    func retryStoreLoad() async {}
    func retrySave() async {}
}

@MainActor
@Observable
final class ObsidianSourceEngine: ObsidianEngineControlling {
    let store: ObsidianStore
    let intakeStore: SourceIntakeStore?
    var delivery: (any ObsidianNoteDelivering)?

    private var statusValue = ObsidianSourceStatus()
    private var deliveredCount = 0
    /// Progress is the journal paired now's. With none paired there is nothing to count.
    var isPairedProvider: (@MainActor () -> Bool)?
    var status: ObsidianSourceStatus {
        var presentation = self.statusValue
        presentation.deliveredNotesCount = self.isPairedProvider?() == true ? self.deliveredCount : 0
        return presentation
    }
    private var isScanning = false
    private var isClosingWindows = false
    private var currentPacking: Task<ObsidianPackedWindows, Error>?
    private var currentWalk: Task<ObsidianScopedWalk, Error>?
    private var activeLoop: Task<Void, Never>?
    private var appIsActive = false
    private var isResolvingBookmark = false
    private(set) var lastScanEndedAt: Date?
    private(set) var lastScanDuration: TimeInterval = 0
    var incompleteScanOccurred = false {
        didSet { if !self.incompleteScanOccurred { self.incompleteScanError = nil } }
    }
    private var accessLostOccurred = false
    /// Something here isn't saved. Nothing is looked for or sent until it is.
    private var persistenceFailed = false {
        didSet { if !self.persistenceFailed { self.persistenceError = nil } }
    }
    /// What isn't saved is the owner's own choice, which the page says. The rest is saved quietly.
    private var isChoiceUnsaved = false
    /// Whether a new pairing's return to first setup isn't all saved.
    private var isSetupOwed = false
    /// Tries again while something isn't saved or the store can't be read, even while off.
    private var retryTask: Task<Void, Never>?
    var retryIntervalSeconds: TimeInterval = 60
    /// The system's error code behind `incompleteScan` and `privateSaveFault`, for the diagnostics
    /// export. Cleared with the flag it explains.
    private(set) var incompleteScanError: String?
    private(set) var persistenceError: String?

    /// TimeZone and clock provider
    var timeZone: TimeZone = .autoupdatingCurrent
    var clock: @Sendable () -> Date = Date.init
    var documentIdentifierProvider: (@Sendable (URL) -> Int?)? = nil
    var transferSnapshots: [TransferItemSnapshot] = []
    var testAfterWalkBeforeGenerationCheck: (@MainActor () -> Void)? = nil
    var testAfterPreparingCheckpoint: (@MainActor () -> Void)? = nil
    var testAfterResumeTask: (@MainActor () -> Void)? = nil

    init(
        store: ObsidianStore,
        intakeStore: SourceIntakeStore? = nil,
        delivery: (any ObsidianNoteDelivering)? = nil
    ) {
        self.store = store
        self.intakeStore = intakeStore
        self.delivery = delivery
        self.isSetupOwed = store.isSetupOwed
        self.startOwedSetup()
        self.replayOnLaunch()
        self.refreshStatus()
    }

    var wantsBackgroundRefresh: Bool {
        self.isCatchUpOwed
            || (self.store.isLoaded && self.store.document.enabled && self.store.document.selectedVaultID != nil)
    }

    private var isCatchUpOwed: Bool { self.store.isUnreadable || self.persistenceFailed }

    /// Read or save what couldn't be until now.
    private func catchUp() {
        guard self.isCatchUpOwed else { return }
        if self.store.isUnreadable {
            self.store.load()
            self.startOwedSetup()
            self.replayOnLaunch()
            self.pruneOrphanOutboxFiles()
        }
        if self.persistenceFailed { self.saveControlState() }
        self.refreshStatus()
        if !self.isCatchUpOwed { self.ensureActiveLoop() }
    }

    private func ensureRetryLoop() {
        guard self.appIsActive, self.isCatchUpOwed, self.retryTask == nil else { return }
        self.retryTask = Task { [weak self] in
            defer { self?.retryTask = nil }
            while !Task.isCancelled {
                guard let interval = self?.retryIntervalSeconds else { return }
                do { try await Task.sleep(for: .seconds(interval)) }
                catch { return }
                guard let self, self.isCatchUpOwed else { return }
                self.catchUp()
            }
        }
    }

    var canDeliver: Bool { self.store.isLoaded && !self.persistenceFailed && self.store.document.enabled }

    func chooseVault(url: URL) async -> Result<Void, ObsidianLocationRefusal> {
        await self.chooseVault(url: url, resources: nil)
    }

    func chooseVault(url: URL, resources: ObsidianLocationResources? = nil) async -> Result<Void, ObsidianLocationRefusal> {
        guard self.store.isLoaded, !self.store.hasFault else {
            return .failure(.invalidFolder(sentence: ObsidianVocabulary.PRIVATE_STORE_FAULT))
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let validation = ObsidianLocationValidator.validate(url: url, resources: resources)
        switch validation {
        case .failure(let refusal):
            return .failure(refusal)
        case .success:
            break
        }

        self.isResolvingBookmark = true
        defer { self.isResolvingBookmark = false; self.refreshStatus() }
        self.refreshStatus()

        // Create security-scoped bookmark
        let bookmarkData: Data?
        do {
            bookmarkData = try url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            return .failure(.invalidFolder(sentence: ObsidianVocabulary.ACCESS_LOST))
        }

        let folderName = url.lastPathComponent
        let rootDocID = ObsidianVaultWalker.readDocumentIdentifier(url: url, provider: self.documentIdentifierProvider)

        // Find existing vault by root documentIdentifier ONLY. Never restore by folder name.
        var chosenVaultID: String?
        if let rootDocID {
            for (vid, vault) in self.store.document.vaults {
                if vault.rootDocumentIdentifier == rootDocID {
                    chosenVaultID = vid
                    break
                }
            }
        }
        let finalVaultID = chosenVaultID ?? UUID().uuidString

        var vaultState = self.store.document.vaults[finalVaultID] ?? ObsidianVaultState(
            id: finalVaultID,
            folderName: folderName,
            bookmarkData: bookmarkData,
            rootDocumentIdentifier: rootDocID
        )
        vaultState.folderName = folderName
        vaultState.bookmarkData = bookmarkData
        vaultState.rootDocumentIdentifier = rootDocID

        let prevDoc = self.store.document

        self.store.document.vaults[finalVaultID] = vaultState
        self.store.document.selectedVaultID = finalVaultID
        self.store.document.generation &+= 1
        let chosenGeneration = self.store.document.generation
        self.isResolvingBookmark = false

        do {
            try self.save()
        } catch {
            self.store.document = prevDoc
            obsidianEngineLog.error("failed saving chosen vault: \(String(describing: error), privacy: .public)")
            self.refreshStatus()
            return .failure(.invalidFolder(sentence: ObsidianVocabulary.PRIVATE_SAVE_FAULT))
        }

        self.accessLostOccurred = false
        self.incompleteScanOccurred = false
        self.refreshStatus()

        if self.store.document.enabled {
            let previousWalk = self.currentWalk
            let previousPacking = self.currentPacking
            previousWalk?.cancel()
            previousPacking?.cancel()
            _ = try? await previousWalk?.value
            _ = try? await previousPacking?.value
            var waitAttempts = 0
            while (self.isScanning || self.isClosingWindows),
                  self.store.document.generation == chosenGeneration,
                  waitAttempts < 200
            {
                if waitAttempts == 0 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                waitAttempts += 1
            }
            if self.store.document.generation == chosenGeneration, self.store.document.enabled {
                await self.scanIfPossible()
                self.ensureActiveLoop()
            }
        }
        return .success(())
    }

    func turnOn() async {
        guard self.store.isLoaded, self.store.document.selectedVaultID != nil else { return }
        self.store.document.enabled = true
        self.store.document.paused = false
        self.store.document.generation &+= 1
        self.saveControlState(ownerChose: true)
        self.refreshStatus()
        await self.scanIfPossible()
        self.ensureActiveLoop()
    }

    func turnOff() {
        self.currentWalk?.cancel()
        self.currentPacking?.cancel()
        self.activeLoop?.cancel()
        self.activeLoop = nil
        guard self.store.isLoaded else { return }
        self.store.document.enabled = false
        self.store.document.generation &+= 1
        self.saveControlState(ownerChose: true)
        self.refreshStatus()
    }

    func pause() {
        guard self.store.isLoaded, self.store.document.enabled else { return }
        self.store.document.paused = true
        self.saveControlState(ownerChose: true)
        self.refreshStatus()
    }

    func resume() {
        guard self.store.isLoaded, self.store.document.enabled else { return }
        self.store.document.paused = false
        self.lastScanEndedAt = nil
        self.saveControlState(ownerChose: true)
        self.refreshStatus()
        Task {
            defer { self.testAfterResumeTask?() }
            let scanned = await self.scanIfPossible()
            if !self.store.document.paused && !scanned && !self.isScanning {
                await self.closeDueWindowsAndDeliver(packDue: false)
            }
        }
    }

    func checkNow() async {
        self.catchUp()
        guard self.store.isLoaded, self.store.document.enabled, !self.persistenceFailed else { return }
        self.replayOnLaunch()
        await self.scanIfPossible()
    }

    func retryStoreLoad() async {
        if !self.store.isLoaded {
            self.store.load()
            self.startOwedSetup()
        }
        guard self.store.isLoaded, !self.store.hasFault else {
            self.refreshStatus()
            self.ensureRetryLoop()
            return
        }
        if self.persistenceFailed { self.saveControlState() }
        self.replayOnLaunch()
        self.pruneOrphanOutboxFiles()
        self.refreshStatus()
        if self.store.document.enabled {
            let scanned = await self.scanIfPossible()
            if !self.store.document.paused && !scanned && !self.isScanning {
                await self.closeDueWindowsAndDeliver(packDue: false)
            }
            self.ensureActiveLoop()
        }
    }

    func retrySave() async {
        guard self.store.isLoaded, !self.store.hasFault else {
            await self.retryStoreLoad()
            return
        }
        self.saveControlState()
        self.refreshStatus()
        if !self.persistenceFailed, self.store.document.enabled {
            self.ensureActiveLoop()
            if !self.store.document.paused {
                await self.scanIfPossible()
            }
        }
    }

    func backgroundRefresh() async -> Bool {
        self.catchUp()
        guard self.wantsBackgroundRefresh else { return true }
        await self.scanIfPossible()
        return !self.incompleteScanOccurred && !Task.isCancelled
    }

    func launch() async {
        self.catchUp()
        self.replayOnLaunch()
        self.pruneOrphanOutboxFiles()
        if self.store.document.enabled {
            let scanned = await self.scanIfPossible()
            if !self.store.document.paused && !scanned && !self.isScanning {
                await self.closeDueWindowsAndDeliver(packDue: false)
            }
        }
    }

    /// A new pairing: the next scan sends every vault's current notes once, after the same-name
    /// check, with nothing chosen again. On, off and paused stay as the owner left them, and the
    /// outbox and open windows still go, to the journal paired now. Saved before it returns.
    func restartFirstSetup() {
        self.isSetupOwed = true
        self.store.isSetupOwed = true
        self.startOwedSetup()
        self.refreshStatus()
        guard self.store.isLoaded, self.store.document.enabled else { return }
        Task { await self.scanIfPossible() }
    }

    /// A store that can't be read has to wait for this until it is.
    private func startOwedSetup() {
        guard self.isSetupOwed, self.store.isLoaded else { return }
        // Saved ahead of store.json: after a crash between the two, progress reads low.
        self.store.clearDelivered()
        for vaultID in self.store.document.vaults.keys {
            self.store.document.vaults[vaultID]?.restartFirstSetup()
        }
        // Fences any walk, packing or checkpoint that started against the earlier record.
        self.store.document.generation &+= 1
        self.saveControlState()
    }

    private func notePersistenceFailure(_ error: any Error) {
        self.persistenceFailed = true
        self.persistenceError = DiagnosticErrorCode.describe(error)
        self.ensureRetryLoop()
        obsidianEngineLog.error("obsidian private save failed: \(DiagnosticErrorCode.describe(error), privacy: .public)")
    }

    /// What the export says about the vault when it needs attention or hit a scan failure.
    var diagnosticLines: [String] {
        SourceDiagnosticLines.obsidian(
            attention: self.status.attention
                ?? (self.persistenceFailed ? .privateSaveFault : self.incompleteScanOccurred ? .incompleteScan : nil),
            incompleteScanError: self.incompleteScanError,
            persistenceError: self.persistenceError
        )
    }

    nonisolated static func isVaultAccessLoss(_ error: any Error) -> Bool {
        var current: (any Error)? = error
        var depth = 0
        while let err = current, depth < 8 {
            if let walkError = err as? ObsidianWalkError {
                return walkError == .unreadableRootOrConfig
            }
            let nsError = err as NSError
            if nsError.domain == NSCocoaErrorDomain {
                let code = CocoaError.Code(rawValue: nsError.code)
                if code == .fileReadNoPermission || code == .fileReadNoSuchFile || code == .fileNoSuchFile {
                    return true
                }
            } else if nsError.domain == NSPOSIXErrorDomain {
                if nsError.code == Int(ENOENT) || nsError.code == Int(EACCES) || nsError.code == Int(EPERM) {
                    return true
                }
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? (any Error)
            depth += 1
        }
        return false
    }

    private func save() throws {
        try self.store.save(evenWithoutDelivered: self.isChoiceUnsaved)
        self.isChoiceUnsaved = false
        self.persistenceFailed = self.store.deliveredUnsaved
        self.ensureRetryLoop()
        if self.isSetupOwed, !self.persistenceFailed {
            self.isSetupOwed = false
            self.store.isSetupOwed = false
        }
    }

    private func saveControlState(ownerChose: Bool = false) {
        if ownerChose { self.isChoiceUnsaved = true }
        do { try self.save() }
        catch {
            self.notePersistenceFailure(error)
            self.currentWalk?.cancel()
            self.currentPacking?.cancel()
            self.activeLoop?.cancel(); self.activeLoop = nil
        }
    }

    func setAppActive(_ active: Bool) {
        let wasActive = self.appIsActive
        self.appIsActive = active
        // Once put away, the app may not run again.
        self.catchUp()
        if !active {
            self.retryTask?.cancel()
            self.retryTask = nil
            // Also fences a manual check whose worker completed just before
            // cancellation, while allowing a later system background scan.
            self.store.document.generation &+= 1
            self.currentWalk?.cancel()
            self.currentPacking?.cancel()
            self.activeLoop?.cancel()
            self.activeLoop = nil
            return
        }
        if !wasActive {
            self.lastScanEndedAt = nil
        }
        self.ensureActiveLoop()
        self.ensureRetryLoop()
    }

    var shouldPackDueInActiveLoop: Bool {
        !self.accessLostOccurred && !self.incompleteScanOccurred
    }

    @discardableResult
    func runActiveLoopIteration() async -> Bool {
        let interval = ObsidianWire.scanInterval(afterScanTaking: self.lastScanDuration)
        let now = self.clock()
        let nextScan = self.lastScanEndedAt?.addingTimeInterval(interval) ?? now
        if now >= nextScan {
            await self.scanIfPossible()
            return true
        } else {
            await self.closeDueWindowsAndDeliver(packDue: self.shouldPackDueInActiveLoop)
            return false
        }
    }

    nonisolated static func nextActiveLoopWake(
        now: Date,
        lastScanEndedAt: Date?,
        lastScanDuration: TimeInterval,
        didAttemptScan: Bool,
        paused: Bool,
        earliestPendingDue: Date?
    ) -> Date {
        let interval = ObsidianWire.scanInterval(afterScanTaking: lastScanDuration)
        let followingScan = lastScanEndedAt?.addingTimeInterval(interval) ?? now.addingTimeInterval(60)
        var nextWake: Date
        if didAttemptScan && followingScan <= now {
            // A failed or skipped due scan does not advance lastScanEndedAt; pace the retry instead of spinning.
            nextWake = now.addingTimeInterval(interval)
        } else {
            nextWake = max(followingScan, now.addingTimeInterval(1))
        }
        if !paused, let due = earliestPendingDue {
            // A failed close gets a paced retry, never a tight loop.
            nextWake = min(nextWake, due > now ? due : now.addingTimeInterval(60))
        }
        return nextWake
    }

    private func ensureActiveLoop() {
        guard self.appIsActive, self.store.document.enabled, self.activeLoop == nil else { return }
        self.activeLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.appIsActive, self.store.document.enabled else { return }
                let didAttemptScan = await self.runActiveLoopIteration()
                let now = self.clock()
                let earliestPendingDue: Date? = self.store.document.paused
                    ? nil
                    : self.store.selectedVault?.pendingChanges.compactMap { change in
                        ObsidianWindow(key: change.windowKey)?.closeDate(offsetSeconds: change.changedAt.offsetSeconds)
                    }.min()
                let nextWake = Self.nextActiveLoopWake(
                    now: now,
                    lastScanEndedAt: self.lastScanEndedAt,
                    lastScanDuration: self.lastScanDuration,
                    didAttemptScan: didAttemptScan,
                    paused: self.store.document.paused,
                    earliestPendingDue: earliestPendingDue
                )
                do { try await Task.sleep(for: .seconds(max(1, nextWake.timeIntervalSince(now)))) }
                catch { return }
            }
        }
    }

    func isAcceptedForSameName(vaultID: String) -> Bool {
        self.store.document.vaults[vaultID]?.sameNameChecked == true
    }

    func markSameNameAccepted(vaultID: String) -> Bool {
        guard self.store.isLoaded, var vault = self.store.document.vaults[vaultID] else { return false }
        if vault.sameNameChecked { return true }
        let previous = vault
        vault.sameNameChecked = true
        self.store.document.vaults[vaultID] = vault
        do {
            try self.save()
            self.refreshStatus()
            return true
        }
        catch {
            self.store.document.vaults[vaultID] = previous
            self.isChoiceUnsaved = true
            self.notePersistenceFailure(error); self.refreshStatus()
            return false
        }
    }

    // MARK: - Scan Orchestration

    @discardableResult
    func scanIfPossible() async -> Bool {
        guard !self.isScanning, !self.isClosingWindows, !self.persistenceFailed,
              self.store.isLoaded, self.store.document.enabled,
              let vaultID = self.store.document.selectedVaultID,
              let vault = self.store.document.vaults[vaultID],
              let bookmarkData = vault.bookmarkData
        else {
            return false
        }

        self.isScanning = true
        self.refreshStatus()
        defer {
            self.isScanning = false
            self.refreshStatus()
        }

        let generation = self.store.document.generation
        var previous: [String: (mtimeMs: Int64, size: Int64, contentHash: String, text: String)] = [:]
        for (path, record) in vault.table where record.contentIsCurrent {
            previous[path] = (record.mtimeMs, record.sizeBytes, record.contentHash, record.text)
        }
        let documentIdentifierProvider = self.documentIdentifierProvider
        let clock = self.clock
        let zone = self.timeZone
        let worker = Task.detached(priority: .utility) {
            var walked = try ObsidianVaultWalker.scopedWalk(bookmarkData: bookmarkData,
                previousTable: previous, documentIdentifierProvider: documentIdentifierProvider)
            walked.plannedVault = try ObsidianComparison.reduce(vault, snapshot: walked.snapshot,
                observed: ObsidianStamp(date: clock(), timeZone: zone))
            return walked
        }
        self.currentWalk = worker
        defer { self.currentWalk = nil }
        let scopedWalk: ObsidianScopedWalk
        do {
            scopedWalk = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
        } catch is CancellationError {
            return false
        } catch ObsidianWalkError.cancelled {
            return false
        } catch {
            guard self.store.document.generation == generation else { return false }
            if Self.isVaultAccessLoss(error) {
                self.accessLostOccurred = true
            } else {
                self.incompleteScanOccurred = true
                self.incompleteScanError = DiagnosticErrorCode.describe(error)
                obsidianEngineLog.error("obsidian walk incomplete: \(DiagnosticErrorCode.describe(error), privacy: .public)")
            }
            return false
        }
        let walkSnapshot = scopedWalk.snapshot

        // Test hook: invoked after the walk returns and before the generation check
        self.testAfterWalkBeforeGenerationCheck?()

        // Generation and vault check: Off, reselection, and replacement drop late results.
        // A cancelled scan leaves the last committed state and does not publish.
        guard self.store.document.generation == generation,
              self.store.document.selectedVaultID == vaultID,
              !Task.isCancelled
        else {
            return false
        }

        guard var planned = scopedWalk.plannedVault else { return false }
        if let bookmark = scopedWalk.refreshedBookmark { planned.bookmarkData = bookmark }
        guard await self.commitPlannedVault(planned, vaultID: vaultID, generation: generation) else { return false }
        self.accessLostOccurred = false
        self.incompleteScanOccurred = false
        self.lastScanDuration = walkSnapshot.duration
        self.lastScanEndedAt = self.clock()
        self.replayOnLaunch()
        self.isScanning = false
        if !self.store.document.paused { await self.closeDueWindowsAndDeliver() }
        return true
    }

    private func commitPlannedVault(_ plan: ObsidianVaultState, vaultID: String, generation: UInt64, requiresUnpaused: Bool = false) async -> Bool {
        while !Task.isCancelled {
            guard self.store.isLoaded, !self.persistenceFailed, self.store.document.enabled,
                  !requiresUnpaused || !self.store.document.paused,
                  self.store.document.generation == generation,
                  self.store.document.selectedVaultID == vaultID,
                  let current = self.store.document.vaults[vaultID] else { return false }
            let revision = self.store.revision
            var candidate = self.store.document
            var merged = plan
            merged.sameNameChecked = current.sameNameChecked
            // A check that found nothing new differs only in its check time. The store holds
            // every note's text, so keep that time in memory rather than rewriting the file.
            var unchanged = merged
            unchanged.lastChecked = current.lastChecked
            if unchanged == current {
                self.store.document.vaults[vaultID]?.lastChecked = merged.lastChecked
                return true
            }
            candidate.vaults[vaultID] = merged
            let prepared: ObsidianPreparedCheckpoint
            do {
                try self.store.ensureDirectories()
                let root = self.store.rootURL
                let writer = Task.detached(priority: .utility) { try ObsidianStore.prepare(candidate, rootURL: root) }
                prepared = try await withTaskCancellationHandler { try await writer.value } onCancel: { writer.cancel() }
            } catch is CancellationError { return false }
            catch { self.notePersistenceFailure(error); self.refreshStatus(); return false }
            defer { try? FileManager.default.removeItem(at: prepared.temporaryURL) }
            self.testAfterPreparingCheckpoint?()
            guard !Task.isCancelled, !self.persistenceFailed,
                  !requiresUnpaused || !self.store.document.paused,
                  self.store.document.generation == generation,
                  self.store.document.selectedVaultID == vaultID,
                  self.store.document.enabled else { return false }
            // An admission or control change committed while encoding. Merge
            // its fresh fields and prepare again rather than overwriting it.
            guard self.store.revision == revision else { continue }
            do { try self.store.commitPrepared(prepared); return true }
            catch { self.notePersistenceFailure(error); self.refreshStatus(); return false }
        }
        return false
    }

    // Counter effects are replayed only from a committed source checkpoint.
    private func replayOnLaunch() {
        guard self.store.isLoaded, let intakeStore = self.intakeStore else { return }
        for vaultID in self.store.document.vaults.keys.sorted() {
            guard var vault = self.store.document.vaults[vaultID] else { continue }
            let previous = vault
            let applied = intakeStore.applyObsidianOperations(vaultID: vaultID, operations: vault.unappliedIntakeOps)
            guard applied > 0 else { continue }
            vault.unappliedIntakeOps.removeFirst(applied)
            self.store.document.vaults[vaultID] = vault
            do { try self.save() }
            catch { self.store.document.vaults[vaultID] = previous; self.notePersistenceFailure(error) }
        }
    }

    func recordDelivered(manifest: TransferManifest, successKind: TransferSuccessKind) async {
        do { try await self.commitDelivered(manifest: manifest, successKind: successKind) }
        catch { self.notePersistenceFailure(error); self.refreshStatus() }
    }

    func commitDelivered(manifest: TransferManifest, successKind: TransferSuccessKind) async throws {
        if successKind == .removedInJournal { return }
        guard manifest.sourceKey == ObsidianTransfer.sourceKey,
              let vaultID = ObsidianTransfer.vaultID(from: manifest) else { throw CocoaError(.fileWriteUnknown) }
        let identities = ObsidianTransfer.noteIdentities(from: manifest)
        guard !identities.isEmpty else { return }
        try Task.checkCancellation()
        guard self.store.isLoaded, self.store.document.vaults[vaultID] != nil else { throw CocoaError(.fileWriteUnknown) }
        // The delivered file only: an acknowledgement does not rewrite every note's text.
        guard try self.store.recordDelivered(Set(identities), vaultID: vaultID) else { return }
        self.refreshStatus()
    }

    /// Removes unreferenced `<UUID>.jsonl` files left behind in the outbox by a crash between
    /// writing a packed batch and committing `store.json` (or between committing adoption and
    /// removing the payload). Runs synchronously on the main actor with no suspension between
    /// collecting referenced IDs across all vaults and unlinking.
    private func pruneOrphanOutboxFiles() {
        guard self.store.isLoaded, !self.store.hasFault, !self.isClosingWindows else { return }
        let outboxURL = self.store.outboxDirectoryURL
        let fileManager = self.store.fileManager
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: outboxURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return
        }
        guard let entries = try? fileManager.contentsOfDirectory(
            at: outboxURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return
        }
        var referenced = Set<UUID>()
        for vault in self.store.document.vaults.values {
            for item in vault.outboxItems {
                referenced.insert(item.itemID)
            }
        }
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true
            else {
                continue
            }
            let name = entry.lastPathComponent
            guard name.hasSuffix(".jsonl") else { continue }
            let stem = String(name.dropLast(".jsonl".count))
            guard let itemID = UUID(uuidString: stem), !referenced.contains(itemID) else { continue }
            try? fileManager.removeItem(at: entry)
        }
    }

    // MARK: - Window Closing & Outbox Delivery

    func closeDueWindowsAndDeliver(packDue: Bool = true) async {
        guard self.store.isLoaded, !self.persistenceFailed,
              self.store.document.enabled,
              !self.store.document.paused,
              !self.isClosingWindows, !self.isScanning,
              let vaultID = self.store.document.selectedVaultID,
              var vault = self.store.document.vaults[vaultID]
        else {
            return
        }
        self.isClosingWindows = true
        defer { self.isClosingWindows = false }
        let generation = self.store.document.generation

        if packDue {
            let now = self.clock()
            do {
                try self.store.ensureDirectories()
                let directory = self.store.outboxDirectoryURL
                let input = vault
                let packer = Task.detached(priority: .utility) { try ObsidianWindowPacker.pack(input, now: now, directory: directory) }
                self.currentPacking = packer
                defer { self.currentPacking = nil }
                let packed = try await withTaskCancellationHandler { try await packer.value } onCancel: { packer.cancel() }
                if packed.changed {
                    guard await self.commitPlannedVault(packed.vault, vaultID: vaultID, generation: generation, requiresUnpaused: true) else { return }
                }
                guard self.store.document.generation == generation,
                      let fresh = self.store.document.vaults[vaultID] else { return }
                vault = fresh
            } catch is CancellationError { return }
            catch {
                self.notePersistenceFailure(error); self.refreshStatus()
                return
            }
        }

        // Adoption can suspend while scans, controls and acknowledgements commit.
        // Remove only the adopted record from a fresh vault value, after verifying
        // this is still the selected enabled generation. Producer bytes go last.
        if let delivery = self.delivery {
            let items = vault.outboxItems.sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.filename < $1.filename
            }
            for item in items {
                guard self.store.document.generation == generation,
                      self.store.document.selectedVaultID == vaultID,
                      self.store.document.enabled, !self.store.document.paused
                else { break }
                do {
                    let fileURL = self.store.outboxDirectoryURL.appendingPathComponent("\(item.itemID.uuidString).jsonl")
                    let outcome = try await delivery.deliver(item: item, fileURL: fileURL)
                    guard outcome == .enqueued || outcome == .alreadyPresent else { continue }
                    self.transferSnapshots = await delivery.itemSnapshots()
                    guard self.store.document.generation == generation,
                          self.store.document.selectedVaultID == vaultID,
                          self.store.document.enabled, !self.store.document.paused,
                          var current = self.store.document.vaults[vaultID]
                    else { break }
                    current.outboxItems.removeAll { $0.itemID == item.itemID }
                    guard await self.commitPlannedVault(current, vaultID: vaultID, generation: generation, requiresUnpaused: true) else { break }
                    self.store.removeOutboxPayload(itemID: item.itemID)
                } catch {
                    // An earlier window remains in the outbox; do not adopt a
                    // later window ahead of it on this pass.
                    break
                }
            }
        }

        self.refreshStatus()
    }

    func refreshStatus() {
        var status = ObsidianSourceStatus()
        self.deliveredCount = 0
        status.selectedVaultID = self.store.document.selectedVaultID
        status.isEnabled = self.store.document.enabled
        status.isPaused = self.store.document.paused
        status.isScanning = self.isScanning
        status.isEnrolling = self.isResolvingBookmark

        if self.store.hasFault {
            status.attention = .privateStoreFault
        } else if self.isChoiceUnsaved {
            status.attention = .privateSaveFault
        } else if self.accessLostOccurred {
            status.attention = .accessLost
        }

        // Whether it's on is in the store too, so one that can't be read right now counts until it is.
        status.keepsUnqueuedNotes = self.store.isUnreadable

        if let vaultID = self.store.document.selectedVaultID,
           let vault = self.store.document.vaults[vaultID]
        {
            status.vaultName = vault.folderName
            status.lastChecked = vault.lastChecked
            status.unavailableCount = vault.unavailableCount
            status.tooLargeCount = vault.tooLargeCount
            status.totalFoundNotes = vault.foundNotesCount
            self.deliveredCount = (self.store.deliveredNotes[vaultID] ?? []).intersection(vault.foundNoteIdentities).count
            let activeTransfers = self.transferSnapshots.filter { ObsidianTransfer.vaultID(from: $0.manifest) == vaultID }
            let adoptedIDs = Set(activeTransfers.map(\.itemID))
            status.pendingAndQueuedNotes = vault.pendingChanges.count
                + vault.outboxItems.filter { !adoptedIDs.contains($0.itemID) }.reduce(0) { $0 + $1.lineCount }
                + activeTransfers.reduce(0) { $0 + ObsidianTransfer.noteCount($1.manifest) }
            if self.store.document.enabled {
                let awaitingSameName = vault.lastChecked != nil
                    && !vault.sameNameChecked
                    && (vault.table.values.contains(where: \.contentIsCurrent) || vault.foundNotesCount > 0 || self.isScanning)
                let hasUnrepresentedNotes = vault.table.values.contains { $0.contentIsCurrent && $0.representedPath == nil }
                status.keepsUnqueuedNotes = self.store.isUnreadable
                    || self.isSetupOwed
                    || awaitingSameName
                    || hasUnrepresentedNotes
                    || !vault.pendingChanges.isEmpty
                    || vault.outboxItems.contains { !adoptedIDs.contains($0.itemID) }
            }
        }

        // Check if any earlier vault has held data
        var heldEarlier = false
        for (vid, vault) in self.store.document.vaults {
            if vid != self.store.document.selectedVaultID {
                if !vault.outboxItems.isEmpty || !vault.pendingChanges.isEmpty {
                    heldEarlier = true
                    break
                }
            }
        }
        status.hasHeldEarlierVault = heldEarlier || self.transferSnapshots.contains {
            ObsidianTransfer.vaultID(from: $0.manifest) != self.store.document.selectedVaultID
        }

        self.statusValue = status
    }
}
