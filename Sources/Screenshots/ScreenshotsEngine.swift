// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

nonisolated private let screenshotsEngineLog = Logger(subsystem: "app.solstone.swift", category: "screenshots")

/// An export stays current only until the next Photos change. Serialize that
/// change with starting the request, including any wait for credentials.
nonisolated struct ScreenshotsAdmission: Sendable {
    let revision: OSAllocatedUnfairLock<UInt64>
    let verified: UInt64

    func startIfCurrent(_ start: @Sendable () -> Void) -> Bool {
        self.revision.withLock { current in
            guard current == self.verified else { return false }
            start()
            return true
        }
    }
}

/// What the screens say. Replaced as a whole so a change is visible.
struct ScreenshotsSnapshot: Equatable {
    var everOn = false
    var enabled = false
    var paused = false
    var needsSpan = false
    var access: ScreenshotsAccess = .notDetermined
    var fullAccessWasHeld = false
    var capabilityNotListed = false
    var paired = false
    var selectedSpan: ScreenshotsSpan = .last30Days
    var confirm: ScreenshotsConfirm = .checking
    var progressDone = 0
    var progressTotal = 0
    var backfillOpen = false
    var lastChecked: Date?
    var waiting = 0
    var finals: [ScreenshotsFinal] = []
    /// A choice the owner made here isn't saved yet. It counts all the same.
    var choiceUnsaved = false
    /// Whether this source holds work outside `waiting` (returning setup confirmation or unreadable list).
    var holdsUncounted = false
    var view: ScreenshotsViewState = ScreenshotsPresentation.viewState(ScreenshotsViewInput(
        everOn: false, enabled: false, paused: false, needsSpan: false, access: .notDetermined,
        fullAccessWasHeld: false, paired: false, capabilityNotListed: false, backfillOpen: false,
        progressDone: 0, progressTotal: 0
    ))

    var hasRefused: Bool {
        self.enabled && !self.needsSpan && !self.finals.isEmpty
    }
}

enum ScreenshotsConfirm: Equatable {
    case checking
    case failed
    case ready(ScreenshotsSpan, Int)
}

struct ScreenshotsFinal: Equatable, Identifiable {
    var localIdentifier: String
    var phase: ScreenshotsPhase
    var id: String { self.localIdentifier }
}

@MainActor
@Observable
final class ScreenshotsSourceEngine {
    private let library: any ScreenshotsLibrary
    private let store: ScreenshotsStore
    private let sender: any ScreenshotsSending
    private let intake: SourceIntakeStore?
    private let timeZone: TimeZone
    var isPaired: () -> Bool = { false }
    private(set) var snapshot = ScreenshotsSnapshot()
    @ObservationIgnored private var pumping = false
    @ObservationIgnored private var needsFollowUpPump = false
    @ObservationIgnored private var isConfirming = false
    @ObservationIgnored private var catchUpEpoch: UInt64 = 0
    nonisolated private let photosRevision = OSAllocatedUnfairLock(initialState: UInt64(0))
    @ObservationIgnored private var catchUpTask: Task<Void, Never>?
    @ObservationIgnored private var needsFollowUpCatchUp = false
    @ObservationIgnored private var pairedWhileUnread = false
    @ObservationIgnored private var appIsActive = false
    @ObservationIgnored private var saveRetryTask: Task<Void, Never>?

    private static let tokenPersistDeltaThreshold = 50
    private let saveRetryInterval: TimeInterval

    init(
        library: any ScreenshotsLibrary,
        store: ScreenshotsStore,
        sender: any ScreenshotsSending,
        intake: SourceIntakeStore? = nil,
        timeZone: TimeZone = .current,
        saveRetryInterval: TimeInterval = 60
    ) {
        self.library = library
        self.store = store
        self.sender = sender
        self.intake = intake
        self.timeZone = timeZone
        self.saveRetryInterval = saveRetryInterval
        self.library.setObserving(false)
        self.publish()
    }

    private var shouldCatchUpInBackground: Bool {
        let document = self.store.document
        return document.everOn && document.enabled && !document.needsSpan && self.library.access() == .full
    }

    var wantsBackgroundRefresh: Bool {
        // What the owner chose can't be read or saved yet, so it is worth another look.
        guard self.store.opened != .notNow else { return true }
        return self.store.saveFailed || self.shouldCatchUpInBackground
    }

    var waitingCount: Int { self.snapshot.waiting }

    /// Waiting screenshots that cannot leave yet, so finish-syncing does not wait on them.
    var unsendableCount: Int {
        self.snapshot.capabilityNotListed || self.library.access() != .full ? self.snapshot.waiting : 0
    }

    /// Saves what changed. When the owner's own choice can't be saved, the page says so until it is.
    private func save(ownersChoice: Bool = false, persistingToken: Bool = false) {
        self.store.save(persistingToken: persistingToken)
        let unsaved = self.store.saveFailed && (ownersChoice || self.snapshot.choiceUnsaved)
        if self.snapshot.choiceUnsaved != unsaved { self.snapshot.choiceUnsaved = unsaved }
        if self.store.saveFailed {
            self.ensureSaveRetryLoop()
        } else if let task = self.saveRetryTask {
            task.cancel()
            self.saveRetryTask = nil
        }
    }

    private func ensureSaveRetryLoop() {
        guard self.appIsActive, self.store.saveFailed, self.saveRetryTask == nil else { return }
        let interval = self.saveRetryInterval
        self.saveRetryTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.saveRetryTask = nil } }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
                guard let self, self.appIsActive, self.store.saveFailed else { return }
                self.saveWhatIsOwed()
            }
        }
    }

    /// For the looks that save nothing of their own while the source is off.
    private func saveWhatIsOwed() {
        if self.store.saveFailed { self.save(persistingToken: true) }
    }

    /// False while what the owner chose can't be read. Until it can, nothing comes in, goes or is
    /// removed, and every look tries to read it again.
    private func openList() -> Bool {
        guard self.store.opened == .notNow else { return true }
        self.store.load()
        guard self.store.opened != .notNow else { return false }
        if self.pairedWhileUnread {
            self.pairedWhileUnread = false
            self.restartFirstSetup()
        }
        return true
    }

    func launch(deferCatchUp: Bool = false) async {
        self.appIsActive = true
        guard self.openList() else { return }
        self.refreshAccess()
        await self.dropOrphanCopiesIfOwed()
        await self.dropCopiesLeftOut()
        await self.noteLostAnswers()
        // Remove deletions before enabling dispatch. The admission check covers edits
        // even when an iCloud read for catch-up is still outstanding.
        await self.reconcileWaitingCopies(checkEdits: false)
        if deferCatchUp {
            Task { await self.finishLaunch() }
        } else {
            await self.finishLaunch()
        }
    }

    private func finishLaunch() async {
        await self.catchUp(forceFollowUp: false)
        if self.snapshot.view.showChooser { await self.count() }
        await self.pump()
        self.ensureSaveRetryLoop()
    }

    func foreground() async {
        self.appIsActive = true
        guard self.store.opened != .notNow else { return await self.launch() }
        self.refreshAccess()
        await self.dropOrphanCopiesIfOwed()
        await self.countAgainOnANewDay()
        await self.catchUp(forceFollowUp: false)
        await self.checkCopiesOutsideCatchUp()
        await self.pump()
        self.ensureSaveRetryLoop()
    }

    func background() {
        self.appIsActive = false
        self.saveRetryTask?.cancel()
        self.saveRetryTask = nil
        guard self.store.document.everOn else { return }
        self.save(persistingToken: true)
    }

    func backgroundRefresh() async -> Bool {
        guard self.store.opened != .notNow else {
            await self.launch()
            return true
        }
        self.saveWhatIsOwed()
        guard self.shouldCatchUpInBackground else { return true }
        await self.catchUp(forceFollowUp: true)
        await self.pump()
        return true
    }

    func refreshAccess() {
        let access = self.library.access()
        if access == .full {
            self.store.document.fullAccessWasHeld = true
            self.library.setObserving(true)
        } else {
            self.library.setObserving(false)
        }
        self.save()
        self.publish()
    }

    func requestFullAccess() async {
        let access = await self.library.requestAccess()
        if access == .full { self.store.document.fullAccessWasHeld = true }
        self.library.setObserving(access == .full)
        self.save()
        self.publish()
        if access == .full { await self.count() }
    }

    func chooseSpan(_ span: ScreenshotsSpan) async {
        self.catchUpEpoch &+= 1
        self.store.document.selectedSpan = span
        self.save()
        await self.count()
    }

    func confirm() async {
        guard !self.isConfirming else { return }
        let document = self.store.document
        guard case .ready(let span, _) = self.snapshot.confirm, span == document.selectedSpan else { return }
        // Midnight can pass between the count and the tap. A count older than that isn't what the
        // owner is choosing now, so it is made again for them to see first.
        let yesterday = CalendarWire.adding(days: -1, to: Date(), in: self.timeZone)
        guard let countedStart = document.countedStart,
              countedStart >= span.start(now: yesterday, timeZone: self.timeZone)
        else {
            await self.count()
            return
        }
        self.isConfirming = true
        self.catchUpEpoch &+= 1
        let epoch = self.catchUpEpoch
        let ids = document.countedIDs
        let delivered = document.deliveredLocalIDs
        let existingIDs = Set(document.items.map(\.localIdentifier))
        let missingIDs = ids.filter { !delivered.contains($0) && !existingIDs.contains($0) }

        let fetchedAssets = missingIDs.isEmpty ? [] : await self.library.assets(localIdentifiers: missingIDs)
        self.isConfirming = false

        guard self.catchUpEpoch == epoch, self.store.document.selectedSpan == span else { return }
        let fetchedByID = Dictionary(fetchedAssets.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        let currentDelivered = self.store.document.deliveredLocalIDs
        self.store.document.everOn = true
        self.store.document.enabled = true
        self.store.document.needsSpan = false
        self.store.document.liveFloor = countedStart
        self.store.document.countedStart = nil
        self.store.document.progressDone = 0
        self.store.document.progressTotal = ids.count
        for id in ids where !currentDelivered.contains(id) {
            if let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == id }) {
                self.store.document.items[index].inFrozen = true
                // Photos has it again, as after the owner recovers it there.
                if self.store.document.items[index].phase == .deleted {
                    self.store.document.items[index].phase = .pending
                    self.store.document.items[index].countedInProgress = false
                    self.store.document.items[index].exportAttempts = 0
                } else {
                    // One that already ended, as refused or unreadable, has nothing left to bring in.
                    self.markProgress(at: index)
                }
            } else if let asset = fetchedByID[id] {
                self.store.document.items.append(self.item(asset, frozen: true))
            } else {
                self.store.document.items.append(ScreenshotsItem(
                    localIdentifier: id, created: Date(), phase: .deleted, hash: nil,
                    inFrozen: true, countedInProgress: true, exportAttempts: 0
                ))
                self.store.document.progressDone += 1
            }
        }
        let idSet = Set(ids)
        // Off the list and not marked deleted, so a wider choice later finds them again.
        if self.store.document.turnedOnAgain == true, let floor = self.store.document.liveFloor {
            self.store.document.items.removeAll {
                Self.phasesWithACopy.contains($0.phase) && !idSet.contains($0.localIdentifier) && $0.created < floor
            }
        }
        for index in self.store.document.items.indices where !idSet.contains(self.store.document.items[index].localIdentifier) {
            self.store.document.items[index].inFrozen = false
        }
        self.recountFrozen()
        // The count's token, so a screenshot taken since the count is found at the next look.
        // With none, that look lists everything the owner chose again.
        if self.store.document.changeToken == nil {
            self.store.document.changeToken = document.countedToken
        }
        self.store.document.lastChecked = Date()
        self.store.startOver()
        self.save(ownersChoice: true)
        self.publish()
        await self.dropCopiesLeftOut()
        await self.pump()
    }

    /// The copies of screenshots the owner's new choice leaves out go too, or the queue would still
    /// send them. One being sent at that moment may still arrive. It isn't tried again. This doesn't
    /// wait for the choice to be saved: Photos has the originals, and the saved list still has the
    /// rows, so nothing is lost if it never is.
    private func dropCopiesLeftOut() async {
        guard self.store.document.turnedOnAgain == true, !self.store.document.needsSpan else { return }
        let epoch = self.catchUpEpoch
        for copy in await self.sender.copies() {
            // A copy is filed under the time of the screenshot it was made for, so it stays only
            // for that one. Another with the same bytes goes again, under its own time.
            let stays = self.store.document.items.contains {
                Self.phasesWithACopy.contains($0.phase) && $0.localIdentifier == copy.localIdentifier
                    && ($0.hash == nil || $0.hash == copy.hash)
            }
            guard !stays else { continue }
            await self.sender.drop(itemID: ScreenshotsWire.itemID(forHash: copy.hash))
            for index in self.store.document.items.indices where self.store.document.items[index].phase == .queued
                && self.store.document.items[index].hash == copy.hash
            {
                self.store.document.items[index].phase = .pending
                self.store.document.items[index].exportAttempts = 0
            }
        }
        // Turned off and on meanwhile, it is for the next choice.
        if self.catchUpEpoch == epoch { self.store.document.turnedOnAgain = nil }
        self.save()
    }

    func turnOn() async {
        if self.store.document.everOn {
            self.closePause(at: Date())
            self.store.document.enabled = true
            self.store.document.needsSpan = true
            self.store.document.turnedOnAgain = true
            self.store.document.paused = false
            self.save(ownersChoice: true)
            self.publish()
            await self.count()
            await self.reconcileWaitingCopies()
            return
        }
        await self.requestFullAccess()
    }

    func turnOff() {
        self.catchUpEpoch &+= 1
        self.closePause(at: Date())
        self.store.document.enabled = false
        self.store.document.paused = false
        self.store.document.needsSpan = false
        self.save(ownersChoice: true)
        self.publish()
        Task { await self.putBackHeldRetries() }
    }

    func pause() {
        guard self.store.document.enabled, !self.store.document.paused, !self.store.document.needsSpan else { return }
        self.store.document.paused = true
        self.store.document.pauseWindows.append(ScreenshotsPauseWindow(start: Date(), end: nil))
        self.save(ownersChoice: true)
        self.publish()
        Task { await self.putBackHeldRetries() }
        Task { await self.catchUp(forceFollowUp: false) }
    }

    func resume() async {
        guard self.store.document.paused else { return }
        self.closePause(at: Date())
        self.store.document.paused = false
        self.save(ownersChoice: true)
        self.publish()
        await self.catchUp(forceFollowUp: true)
        await self.pump()
    }

    func retry(_ localIdentifier: String) async {
        guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == localIdentifier }) else { return }
        let phase = self.store.document.items[index].phase
        guard ScreenshotsVocabulary.finalCanRetry(phase) else { return }
        // It stays as it is while it couldn't go: it isn't waiting, and can be tried again later.
        guard self.canHandOver(self.store.document.items[index]) else { return }
        self.store.document.items[index].phase = .pending
        self.store.document.items[index].exportAttempts = 0
        self.save()
        self.publish()
        await self.pump()
    }

    /// A new pairing: an on source asks how far back again, with a fresh count, and sends
    /// nothing new until the owner confirms. An off source stays off and asks when turned on.
    /// Photos access and a pause stay. A screenshot already waiting still goes, to the journal
    /// paired now. Saved before it returns.
    func restartFirstSetup() {
        guard self.store.opened != .notNow else {
            self.pairedWhileUnread = true
            return
        }
        self.catchUpEpoch &+= 1
        // What the earlier journal had or refused is no record of what this one takes.
        self.store.document.items.removeAll { Self.phasesClearedOnNewPairing.contains($0.phase) }
        self.store.document.progressDone = 0
        self.store.document.progressTotal = 0
        // The last count was the earlier journal's: it is not this one's consent.
        self.store.document.countedSpan = nil
        self.store.document.countedIDs = []
        self.store.document.countedStart = nil
        self.store.document.countedToken = nil
        if self.store.document.everOn && self.store.document.enabled {
            self.store.document.needsSpan = true
        }
        self.store.document.dropHeldCopiesOwed = true
        self.save()
        self.publish()
        Task { await self.dropOrphanCopiesIfOwed() }
        guard self.snapshot.view.showChooser else { return }
        Task { await self.count() }
    }

    /// Drops transfer-queue copies left without any active owner after a pairing switch
    /// (whether still in attention or requeued by a pairing change), keeping cleanup owed
    /// until the transfer engine initializes cleanly.
    private func dropOrphanCopiesIfOwed() async {
        guard self.store.document.dropHeldCopiesOwed == true,
              self.store.opened != .notNow, self.store.opened != .damaged
        else { return }
        let epoch = self.catchUpEpoch
        let copies: [ScreenshotsCopy]
        do {
            copies = try await self.sender.initializedCopies()
        } catch {
            screenshotsEngineLog.error("screenshots orphan copy cleanup deferred: \(String(describing: type(of: error)), privacy: .public)")
            return
        }
        for copy in copies {
            await self.dropQueuedItemIfUnused(hash: copy.hash)
        }
        if self.catchUpEpoch == epoch {
            self.store.document.dropHeldCopiesOwed = nil
            self.save()
        }
    }

    func noteCapability(_ capability: SourceCapabilityGate.Capability) {
        self.snapshot.capabilityNotListed = capability == .notListed
        self.publish()
        if capability == .listed {
            Task { await self.pump() }
        }
    }

    func noteDelivered(localIdentifier: String, hash: String) {
        // Screenshots with the same bytes share one copy, and what the journal said about it.
        let answered = self.store.document.items.indices.filter { index in
            let item = self.store.document.items[index]
            // Edited since, a screenshot has other bytes to go, and this isn't the answer to them.
            return item.hash == hash && item.phase != .deleted
        }
        guard !answered.isEmpty else { return }
        for index in answered {
            self.store.document.items[index].phase = .delivered
            self.store.document.items[index].hash = hash
            self.markProgress(at: index)
        }
        self.intake?.recordScreenshot(hash: hash, now: Date())
        self.save()
        self.publish()
        Task { await self.pump() }
    }

    func noteRefused(hash: String) {
        let answered = self.store.document.items.indices.filter { index in
            let item = self.store.document.items[index]
            return item.hash == hash && !item.phase.isTerminal
        }
        guard !answered.isEmpty else { return }
        for index in answered {
            self.finish(index, .journalRefused)
        }
        Task { await self.pump() }
    }

    /// The app can stop after the journal answered for a screenshot and before that was saved
    /// here. Its row would wait for good, and keep one of the few places.
    private func noteLostAnswers() async {
        let copies = await self.sender.copies()
        let held = Set(copies.filter(\.held).map(\.hash))
        let queued = self.store.document.items.filter { $0.phase == .queued }.compactMap(\.hash)
        for hash in Set(queued).intersection(held) {
            self.noteRefused(hash: hash)
        }
        if self.store.opened != .notNow, self.store.opened != .damaged {
            for copy in copies where copy.held {
                await self.dropQueuedItemIfUnused(hash: copy.hash)
            }
        }
        // With no copy left, the journal most likely has it. It goes again, and the journal knows
        // a screenshot it already has by its bytes and keeps no second one.
        let here = Set(copies.map(\.hash))
        var changed = false
        for index in self.store.document.items.indices where self.store.document.items[index].phase == .queued
            && !here.contains(self.store.document.items[index].hash ?? "")
        {
            self.store.document.items[index].phase = .pending
            self.store.document.items[index].exportAttempts = 0
            changed = true
        }
        if changed {
            self.save()
            self.publish()
        }
    }

    /// The queue sends what it has whether this source is on or off, and offers what was refused
    /// again after an update. So a copy whose screenshot Photos no longer has goes from there first.
    private func reconcileWaitingCopies(checkEdits: Bool = true) async {
        // With the list damaged, nothing here says which copies are whose.
        guard self.store.opened != .damaged else { return }
        let copies = await self.sender.copies()
        guard !copies.isEmpty, self.library.canBeRead else { return }
        let hashes = Set(copies.map(\.hash))
        let rows = self.store.document.items.filter { item in
            Self.phasesWithACopy.contains(item.phase) && hashes.contains(item.hash ?? "")
        }
        let asked = Set(copies.map(\.localIdentifier) + rows.map(\.localIdentifier))
        let existing = await self.library.existing(among: Array(asked))
        guard self.library.canBeRead else { return }
        let gone = asked.subtracting(existing)
        await self.apply(deleted: Array(gone))
        if checkEdits { await self.refreshEdits(in: existing) }
        // A copy can be there with no row that needs it.
        for copy in copies where gone.contains(copy.localIdentifier) {
            await self.dropQueuedItemIfUnused(hash: copy.hash)
        }
    }

    /// Called directly on the Photos callback queue before scheduling any UI work.
    nonisolated func invalidateScreenshotChecks() {
        self.photosRevision.withLock { $0 &+= 1 }
    }

    func libraryChanged() async {
        guard self.store.opened != .notNow else { return await self.launch() }
        self.saveWhatIsOwed()
        await self.catchUp(forceFollowUp: true)
        await self.checkCopiesOutsideCatchUp()
        await self.pump()
    }

    /// Off, or still asking how far back, this source doesn't look for changes. The queue can
    /// send the copies it has all the same, so a deletion of one of those is still noticed.
    private func checkCopiesOutsideCatchUp() async {
        guard !self.store.document.enabled || self.store.document.needsSpan else { return }
        await self.reconcileWaitingCopies()
    }

    /// The choice can stay on the page for days, and what it counts starts from today.
    private func countAgainOnANewDay() async {
        guard self.snapshot.view.showChooser, !self.isConfirming else { return }
        let start = self.store.document.selectedSpan.start(now: Date(), timeZone: self.timeZone)
        guard self.store.document.countedStart != start else { return }
        await self.count()
    }

    private func count() async {
        guard self.library.access() == .full, self.store.opened != .notNow else { return }
        let span = self.store.document.selectedSpan
        self.store.document.isCounting = true
        self.store.document.countFailed = false
        self.save()
        self.publish()
        let start = span.start(now: Date(), timeZone: self.timeZone)
        // Read before the list, so nothing falls between the two.
        let needsToken = self.store.document.changeToken == nil
        let token: Data? = needsToken ? await self.library.currentTokenAsync() : nil
        do {
            let assets = try await self.library.screenshots(onOrAfter: start)
            let delivered = self.store.document.deliveredLocalIDs
            let ids = assets.map(\.localIdentifier).filter { !delivered.contains($0) }
            guard self.store.document.selectedSpan == span else { return }
            self.store.document.countedSpan = span
            self.store.document.countedIDs = ids
            self.store.document.countedStart = start
            self.store.document.countedToken = token
            self.store.document.isCounting = false
            self.store.document.countFailed = false
        } catch {
            self.store.document.isCounting = false
            self.store.document.countFailed = true
            self.store.document.countedIDs = []
            self.store.document.countedStart = nil
            self.store.document.countedToken = nil
            self.store.document.countedSpan = nil
        }
        self.save()
        self.publish()
    }

    private func catchUp(forceFollowUp: Bool) async {
        guard !self.isConfirming else { return }
        if let existing = self.catchUpTask {
            if forceFollowUp {
                self.needsFollowUpCatchUp = true
            }
            await existing.value
            return
        }
        let task = Task { @MainActor in
            await self.runCatchUpLoop()
        }
        self.catchUpTask = task
        await task.value
    }

    private func runCatchUpLoop() async {
        defer { self.catchUpTask = nil }
        repeat {
            self.needsFollowUpCatchUp = false
            await self.runCatchUpPass()
        } while self.needsFollowUpCatchUp
    }

    private func canApplyCatchUp(epoch: UInt64) -> Bool {
        let document = self.store.document
        return self.catchUpEpoch == epoch
            && document.everOn
            && document.enabled
            && !document.needsSpan
    }

    private func runCatchUpPass() async {
        let document = self.store.document
        guard document.everOn, document.enabled, !document.needsSpan, !self.isConfirming, self.library.access() == .full else { return }
        let epoch = self.catchUpEpoch
        let changes = await self.library.changes(since: document.changeToken)
        guard self.canApplyCatchUp(epoch: epoch) else { return }
        let persistToken: Bool
        switch changes {
        case .expired:
            self.photosRevision.withLock { $0 &+= 1 }
            let rescanned = await self.rescan(epoch: epoch)
            guard self.canApplyCatchUp(epoch: epoch) else { return }
            persistToken = rescanned
        case .failed(let failure):
            screenshotsEngineLog.error("screenshots change read failed: domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)")
            return
        case .delta(let inserted, let updated, let deleted, let token):
            if !updated.isEmpty || !deleted.isEmpty || !inserted.isEmpty { self.photosRevision.withLock { $0 &+= 1 } }
            let knownIDs = Set(self.store.document.items.map(\.localIdentifier))
            let candidateIDs = Array(Set(inserted + updated)).filter { !knownIDs.contains($0) }
            let fetchedAssets = candidateIDs.isEmpty ? [] : await self.library.assets(localIdentifiers: candidateIDs)
            guard self.canApplyCatchUp(epoch: epoch) else { return }
            await self.apply(deleted: deleted)
            await self.refreshEdits(in: Set(inserted + updated))
            guard self.canApplyCatchUp(epoch: epoch) else { return }
            for asset in fetchedAssets {
                self.considerLive(asset)
            }
            self.store.document.changeToken = token
            persistToken = (inserted.count + updated.count + deleted.count) >= Self.tokenPersistDeltaThreshold
        }
        self.store.document.lastChecked = Date()
        self.save(persistingToken: persistToken)
        self.publish()
    }

    private func rescan(epoch: UInt64) async -> Bool {
        let start = self.store.document.liveFloor
            ?? self.store.document.selectedSpan.start(now: Date(), timeZone: self.timeZone)
        // Read before the list, so a screenshot added between the two is in the next changes. One
        // that is in both is known by then, and goes once.
        let freshToken = await self.library.currentTokenAsync()
        guard let assets = try? await self.library.screenshots(onOrAfter: start) else { return false }
        guard self.canApplyCatchUp(epoch: epoch), self.library.canBeRead else { return false }
        let presentIDs = Set(assets.map(\.localIdentifier))
        let absentWaitingIDs = self.store.document.items.compactMap { item -> String? in
            guard Self.phasesTrackedForDeletion.contains(item.phase), !presentIDs.contains(item.localIdentifier) else {
                return nil
            }
            return item.localIdentifier
        }
        if !absentWaitingIDs.isEmpty {
            let foundIDs = await self.library.existing(among: absentWaitingIDs)
            guard self.canApplyCatchUp(epoch: epoch), self.library.canBeRead else { return false }
            let confirmedDeleted = absentWaitingIDs.filter { !foundIDs.contains($0) }
            if !confirmedDeleted.isEmpty {
                await self.apply(deleted: confirmedDeleted)
                guard self.canApplyCatchUp(epoch: epoch) else { return false }
            }
        }
        await self.refreshEdits()
        guard self.canApplyCatchUp(epoch: epoch), self.library.canBeRead else { return false }
        for asset in assets {
            if self.store.document.items.contains(where: { $0.localIdentifier == asset.localIdentifier && $0.phase != .pending }) {
                continue
            }
            let frozen = self.store.document.items.first(where: { $0.localIdentifier == asset.localIdentifier })?.inFrozen ?? false
            if !frozen && ScreenshotsWire.takenWhilePaused(created: asset.created, windows: self.store.document.pauseWindows) {
                continue
            }
            self.considerLive(asset, ignorePause: frozen)
        }
        self.store.document.changeToken = freshToken
        return true
    }

    private func considerLive(_ asset: ScreenshotsAsset, ignorePause: Bool = false) {
        if let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) {
            let item = self.store.document.items[index]
            if item.phase.isTerminal || item.phase == .queued { return }
            if item.inFrozen || ignorePause { return }
            if self.store.document.paused || ScreenshotsWire.takenWhilePaused(created: asset.created, windows: self.store.document.pauseWindows) {
                return
            }
            return
        }
        // Photos reports an edit, a favourite or a new date on an old screenshot as a change.
        // One from before what the owner chose, that this source never took, stays out.
        if let floor = self.store.document.liveFloor, asset.created < floor { return }
        // One taken before the pause and first seen during it waits here until the source resumes.
        if ScreenshotsWire.takenWhilePaused(created: asset.created, windows: self.store.document.pauseWindows) {
            return
        }
        self.store.document.items.append(ScreenshotsItem(
            localIdentifier: asset.localIdentifier,
            created: asset.created,
            phase: .pending,
            hash: nil,
            inFrozen: false,
            countedInProgress: false,
            exportAttempts: 0
        ))
    }

    private func apply(deleted: [String]) async {
        var hashesToDrop: [String] = []
        var changed = false
        for id in deleted {
            guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == id }) else { continue }
            guard Self.phasesTrackedForDeletion.contains(self.store.document.items[index].phase) else { continue }
            if let hash = self.store.document.items[index].hash {
                hashesToDrop.append(hash)
            }
            self.store.document.items[index].phase = .deleted
            self.markProgress(at: index)
            changed = true
        }
        if changed {
            self.save()
            self.publish()
        }
        for hash in Set(hashesToDrop) {
            await self.dropQueuedItemIfUnused(hash: hash)
        }
    }

    /// A screenshot being handed over, on its way or refused can have a copy waiting to go. So can
    /// one that couldn't be read again after it was refused.
    private static let phasesWithACopy: Set<ScreenshotsPhase> = [.pending, .queued, .journalRefused, .unreadable]
    /// Any active or refused screenshot row whose deletion in Photos should transition to `.deleted`.
    private static let phasesTrackedForDeletion: Set<ScreenshotsPhase> = [
        .pending, .queued, .journalRefused, .unreadable, .tooBig, .refusedType,
    ]
    /// Per-journal outcomes cleared when pairing switches to a new journal.
    private static let phasesClearedOnNewPairing: Set<ScreenshotsPhase> = [
        .delivered, .journalRefused, .unreadable, .tooBig, .refusedType,
    ]

    /// A Photos change may be just a favourite. Compare exactly what the journal would get.
    /// Only waiting rows own bytes. Never reopen a screenshot already delivered.
    @discardableResult
    private func refreshEdits(in ids: Set<String>? = nil, matching hash: String? = nil) async -> Bool {
        var verified = Set<String>()
        let epoch = self.catchUpEpoch
        let waiting = self.store.document.items.filter {
            $0.hash != nil && Self.phasesWithACopy.contains($0.phase)
                && (ids?.contains($0.localIdentifier) ?? true) && (hash == nil || $0.hash == hash)
        }
        for item in waiting {
            guard self.library.canBeRead, self.catchUpEpoch == epoch else { return false }
            let id = item.localIdentifier
            let exported = await self.library.export(localIdentifier: id)
            guard self.library.canBeRead, self.catchUpEpoch == epoch else { return false }
            let current: String?
            switch exported {
            case .failed: continue
            case .missing: current = nil
            case .bytes(let data, let uti):
                current = await Task.detached(priority: .utility) {
                    ScreenshotsWire.uploadBytes(data: data, uniformTypeIdentifier: uti).map {
                        ScreenshotsWire.sha256Hex($0.data)
                    }
                }.value
                guard current != nil else { continue }
            }
            guard self.library.canBeRead, self.catchUpEpoch == epoch else { return false }
            guard let index = self.store.document.items.firstIndex(where: {
                $0.localIdentifier == id && $0.hash == item.hash && Self.phasesWithACopy.contains($0.phase)
            }) else { continue }
            if current == item.hash {
                verified.insert(id)
                continue
            }
            if case .missing = exported {
                await self.finishDeleted(index)
                continue
            }
            self.store.document.items[index].hash = nil
            self.store.document.items[index].phase = .pending
            self.store.document.items[index].exportAttempts = 0
            self.save()
            self.publish()
            await self.dropQueuedItemIfUnused(hash: item.hash)
            if hash != nil { Task { await self.pump() } }
        }
        guard let hash, self.library.canBeRead, self.catchUpEpoch == epoch else { return false }
        // One receipt settles every owner of this hash. Hold it if even one twin
        // could not be checked, so a temporary failure cannot hide that twin's edit.
        let owners = self.store.document.items.filter { $0.hash == hash && Self.phasesWithACopy.contains($0.phase) }
        return !owners.isEmpty && owners.allSatisfy { verified.contains($0.localIdentifier) }
    }

    /// Reconnection and individual retries can beat the Photos notification. The manifest
    /// names the first owner, but an unchanged twin can still own the same copy.
    func admitsCopy(_ manifest: TransferManifest) async -> ScreenshotsAdmission? {
        guard let hash = ScreenshotsTransfer.hash(manifest), self.library.canBeRead,
              self.store.opened != .notNow, self.store.opened != .damaged else { return nil }
        // An older read can complete after Photos reports an edit, even if the
        // read for that edit failed. Try once more on a racing notification.
        for _ in 0..<2 {
            let revision = self.photosRevision.withLock { $0 }
            guard await self.refreshEdits(matching: hash) else { return nil }
            if self.photosRevision.withLock({ $0 }) == revision {
                return ScreenshotsAdmission(revision: self.photosRevision, verified: revision)
            }
        }
        return nil
    }

    private func dropQueuedItemIfUnused(hash: String?) async {
        guard let hash else { return }
        let stillUsed = self.store.document.items.contains {
            $0.hash == hash && Self.phasesWithACopy.contains($0.phase)
        }
        guard !stillUsed else { return }
        await self.sender.drop(itemID: ScreenshotsWire.itemID(forHash: hash))
    }

    private func pump() async {
        // An answer or a retry can come while others are being handed over. It isn't lost.
        guard !self.pumping else {
            self.needsFollowUpPump = true
            return
        }
        self.pumping = true
        defer { self.pumping = false }
        repeat {
            self.needsFollowUpPump = false
            await self.runPumpPass()
            await self.putBackHeldRetries()
        } while self.needsFollowUpPump
    }

    private func runPumpPass() async {
        guard self.sourceCanHandOver else { return }
        let queued = self.store.document.items.filter { $0.phase == .queued }.count
        let room = max(0, ScreenshotsWire.copyWindow - queued)
        guard room > 0 else { return }
        let candidates = self.store.document.items.filter { $0.phase == .pending && !self.isHeldByAPause($0) }.prefix(room)
        for candidate in candidates {
            await self.export(candidate.localIdentifier)
        }
    }

    private var sourceCanHandOver: Bool {
        let document = self.store.document
        return document.enabled && !document.needsSpan && self.library.access() == .full
    }

    private func isHeldByAPause(_ item: ScreenshotsItem) -> Bool {
        if item.inFrozen { return false }
        if self.store.document.paused { return true }
        return ScreenshotsWire.takenWhilePaused(created: item.created, windows: self.store.document.pauseWindows)
    }

    private func canHandOver(_ item: ScreenshotsItem) -> Bool {
        self.sourceCanHandOver && !self.isHeldByAPause(item)
    }

    /// A retry the source can't hand over after all, as when the owner turned it off meanwhile,
    /// isn't on its way. Its copy is still held, so it is refused as before.
    private func putBackHeldRetries() async {
        let stopped = self.store.document.items.filter { $0.phase == .pending && $0.hash != nil && !self.canHandOver($0) }
        guard !stopped.isEmpty else { return }
        let held = Set(await self.sender.copies().filter(\.held).map(\.hash))
        for item in stopped where held.contains(item.hash ?? "") {
            guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == item.localIdentifier }),
                  self.store.document.items[index].phase == .pending,
                  !self.canHandOver(self.store.document.items[index])
            else { continue }
            self.finish(index, .journalRefused)
        }
    }

    private func export(_ localIdentifier: String) async {
        guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == localIdentifier }),
              self.store.document.items[index].phase == .pending,
              self.canHandOver(self.store.document.items[index])
        else { return }
        let found = await self.library.asset(localIdentifier: localIdentifier)
        // A new pairing may have dropped items while Photos was asked.
        guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == localIdentifier }),
              self.store.document.items[index].phase == .pending
        else { return }
        guard let asset = found else {
            if self.library.canBeRead {
                await self.finishDeleted(index)
            }
            return
        }
        if ScreenshotsWire.exceedsLimits(byteCount: 0, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight) {
            self.finish(index, .tooBig)
            return
        }
        let exported = await self.library.export(localIdentifier: localIdentifier)
        guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == localIdentifier }),
              self.store.document.items[index].phase == .pending
        else { return }
        switch exported {
        case .missing:
            if self.library.canBeRead {
                await self.finishDeleted(index)
            }
        case .failed:
            self.store.document.items[index].exportAttempts += 1
            if self.store.document.items[index].exportAttempts >= ScreenshotsWire.exportAttempts {
                await self.finishUnreadable(localIdentifier)
            } else {
                self.save()
                await self.export(localIdentifier)
            }
        case .bytes(let data, let uti):
            await self.accept(asset: asset, data: data, uti: uti)
        }
    }

    private nonisolated enum PreparedScreenshot: Sendable {
        case refusedType
        case tooBig
        case ready(data: Data, ext: String, contentType: String, hash: String)
    }

    private func accept(asset: ScreenshotsAsset, data: Data, uti: String) async {
        let pixelWidth = asset.pixelWidth
        let pixelHeight = asset.pixelHeight
        let preparedResult: PreparedScreenshot = await Task.detached(priority: .utility) {
            guard let prepared = ScreenshotsWire.uploadBytes(data: data, uniformTypeIdentifier: uti) else {
                return .refusedType
            }
            let pixels = ScreenshotsWire.pixels(in: prepared.data)
            let width = pixels?.0 ?? pixelWidth
            let height = pixels?.1 ?? pixelHeight
            if ScreenshotsWire.exceedsLimits(byteCount: prepared.data.count, pixelWidth: width, pixelHeight: height) {
                return .tooBig
            }
            let hash = ScreenshotsWire.sha256Hex(prepared.data)
            return .ready(data: prepared.data, ext: prepared.ext, contentType: prepared.contentType, hash: hash)
        }.value

        guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }),
              self.store.document.items[index].phase == .pending
        else { return }

        let preparedData: Data
        let preparedExt: String
        let preparedContentType: String
        let hash: String
        switch preparedResult {
        case .refusedType:
            self.finish(index, .refusedType)
            return
        case .tooBig:
            self.finish(index, .tooBig)
            return
        case .ready(let readyData, let readyExt, let readyContentType, let readyHash):
            preparedData = readyData
            preparedExt = readyExt
            preparedContentType = readyContentType
            hash = readyHash
        }
        // Edited in Photos since an earlier try, it goes as it is now and not as it was.
        let replacedHash = self.store.document.items[index].hash.flatMap { $0 == hash ? nil : $0 }
        // The same bytes under another screenshot are already in this journal.
        if self.store.document.hasDelivered(hash: hash) {
            self.store.document.items[index].hash = hash
            self.store.document.items[index].phase = .delivered
            self.markProgress(at: index)
            self.save()
            self.publish()
            await self.dropQueuedItemIfUnused(hash: replacedHash)
            return
        }
        // Photos can take a while to fetch one, and the owner can turn this off or pause it meanwhile.
        guard self.canHandOver(self.store.document.items[index]) else { return }
        let zone = self.timeZone
        let placement = ScreenshotsWire.placement(of: asset.created, timeZone: zone)
        let upload = ScreenshotsUpload(
            localIdentifier: asset.localIdentifier,
            itemID: ScreenshotsWire.itemID(forHash: hash),
            bytes: preparedData,
            filename: ScreenshotsWire.filename(ext: preparedExt),
            contentType: preparedContentType,
            hash: hash,
            capturedAt: placement.capturedAt,
            day: placement.day,
            segment: placement.segment,
            offsetSeconds: placement.offsetSeconds,
            timeZoneIdentifier: zone.identifier,
            created: asset.created
        )
        // Before the send, so an answer that comes back first finds every screenshot it is for.
        self.store.document.items[index].hash = hash
        await self.dropQueuedItemIfUnused(hash: replacedHash)
        // Saved for an answer that comes after a relaunch, and only once the replaced copy is gone:
        // the next try finds that one by the hash it replaces.
        self.save()
        do {
            try await self.sender.send(upload)
            guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }),
                  self.store.document.items[index].phase == .pending, self.store.document.items[index].hash == hash
            else {
                await self.dropQueuedItemIfUnused(hash: hash)
                return
            }
            self.store.document.items[index].phase = .queued
            self.intake?.recordScreenshot(hash: hash, now: Date())
            self.save()
            self.publish()
        } catch {
            // A new pairing may have dropped items while the send was awaited.
            guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) else { return }
            self.store.document.items[index].exportAttempts += 1
            if self.store.document.items[index].exportAttempts >= ScreenshotsWire.exportAttempts {
                await self.finishUnreadable(asset.localIdentifier)
            } else {
                self.save()
            }
        }
    }

    /// A retry that doesn't work out leaves the screenshot refused, as its copy here still is.
    private func finishUnreadable(_ localIdentifier: String) async {
        let held = Set(await self.sender.copies().filter(\.held).map(\.hash))
        guard let index = self.store.document.items.firstIndex(where: { $0.localIdentifier == localIdentifier }),
              self.store.document.items[index].phase == .pending
        else { return }
        self.finish(index, held.contains(self.store.document.items[index].hash ?? "") ? .journalRefused : .unreadable)
    }

    private func finishDeleted(_ index: Int) async {
        let hash = self.store.document.items[index].hash
        self.finish(index, .deleted)
        await self.dropQueuedItemIfUnused(hash: hash)
    }

    private func finish(_ index: Int, _ phase: ScreenshotsPhase) {
        guard self.store.document.items.indices.contains(index) else { return }
        self.store.document.items[index].phase = phase
        self.markProgress(at: index)
        self.save()
        self.publish()
    }

    private func markProgress(at index: Int) {
        guard self.store.document.items[index].inFrozen, !self.store.document.items[index].countedInProgress else { return }
        guard self.store.document.items[index].phase.isTerminal else { return }
        self.store.document.items[index].countedInProgress = true
        self.store.document.progressDone += 1
    }

    private func recountFrozen() {
        let frozen = self.store.document.items.filter(\.inFrozen)
        self.store.document.progressTotal = frozen.count
        self.store.document.progressDone = frozen.filter(\.countedInProgress).count
    }

    private func item(_ asset: ScreenshotsAsset, frozen: Bool) -> ScreenshotsItem {
        ScreenshotsItem(
            localIdentifier: asset.localIdentifier,
            created: asset.created,
            phase: .pending,
            hash: nil,
            inFrozen: frozen,
            countedInProgress: false,
            exportAttempts: 0
        )
    }

    private func closePause(at date: Date) {
        guard let index = self.store.document.pauseWindows.lastIndex(where: { $0.end == nil }) else { return }
        self.store.document.pauseWindows[index].end = date
    }

    private func publish() {
        let document = self.store.document
        let access = self.library.access()
        let paired = self.isPaired()
        let backfillOpen = document.progressTotal > 0 && document.progressDone < document.progressTotal
        let input = ScreenshotsViewInput(
            everOn: document.everOn,
            enabled: document.enabled,
            paused: document.paused,
            needsSpan: document.needsSpan,
            access: access,
            fullAccessWasHeld: document.fullAccessWasHeld,
            paired: paired,
            capabilityNotListed: self.snapshot.capabilityNotListed,
            backfillOpen: backfillOpen,
            progressDone: document.progressDone,
            progressTotal: document.progressTotal,
            listUnread: self.store.opened == .notNow
        )
        let confirm: ScreenshotsConfirm
        if document.countFailed {
            confirm = .failed
        } else if document.isCounting || document.countedSpan != document.selectedSpan {
            confirm = .checking
        } else {
            confirm = .ready(document.selectedSpan, document.countedIDs.count)
        }
        let waiting = document.items.filter { $0.phase == .pending || $0.phase == .queued }.count
        self.snapshot = ScreenshotsSnapshot(
            everOn: document.everOn,
            enabled: document.enabled,
            paused: document.paused,
            needsSpan: document.needsSpan,
            access: access,
            fullAccessWasHeld: document.fullAccessWasHeld,
            capabilityNotListed: self.snapshot.capabilityNotListed,
            paired: paired,
            selectedSpan: document.selectedSpan,
            confirm: confirm,
            progressDone: document.progressDone,
            progressTotal: document.progressTotal,
            backfillOpen: backfillOpen,
            lastChecked: document.lastChecked,
            waiting: waiting,
            finals: document.items.filter { ScreenshotsVocabulary.finalMessage($0.phase) != nil }.map {
                ScreenshotsFinal(localIdentifier: $0.localIdentifier, phase: $0.phase)
            },
            choiceUnsaved: self.snapshot.choiceUnsaved,
            holdsUncounted: input.listUnread || (document.everOn && document.enabled && document.needsSpan),
            view: ScreenshotsPresentation.viewState(input)
        )
    }
}
