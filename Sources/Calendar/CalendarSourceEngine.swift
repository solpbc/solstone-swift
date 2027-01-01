// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

nonisolated private let calendarEngineLog = Logger(subsystem: "app.solstone.swift", category: "calendar")

nonisolated enum CalendarSetupStep: Equatable, Sendable {
    case notSetUp
    /// Reading the chosen span. No number is known yet.
    case counting
    /// Counted and frozen; nothing is sent until the owner confirms.
    case readyToConfirm(count: Int)
    /// Confirmed; the frozen notes are on their way into the transfer queue.
    case importing
    case on
}

/// A calendar switched on after setup brings its setup span in through its own count.
nonisolated enum CalendarImportStep: Equatable, Sendable {
    case counting
    case readyToConfirm(count: Int)
    case importing
}

nonisolated struct CalendarSourceCalendar: Equatable, Sendable, Identifiable {
    /// iOS's identifier for the calendar.
    let id: String
    let title: String
    let accountName: String
    let followed: Bool
    let importStep: CalendarImportStep?
}

/// A setup chosen and not yet confirmed: the span, the calendars it covers, and the count
/// frozen for them, when one has been taken.
nonisolated struct CalendarPendingSetup: Equatable, Sendable {
    let span: CalendarSpanChoice
    /// iOS identifiers of the calendars switched on.
    let selection: Set<String>
    let count: Int?
}

/// What the source's screens show.
nonisolated struct CalendarSourceState: Equatable, Sendable {
    var setupStep: CalendarSetupStep
    var access: CalendarAccess
    var everOn: Bool
    var paused: Bool
    var lastCompletedCheck: Date?
    var followedCount: Int
    var calendarCount: Int
    /// Newest first.
    var recent: [CalendarRecentNote]
    var notesWaiting: Int
    var notesNeedingAttention: Int
    /// The paired journal was read and does not take calendar notes yet.
    var waitingForJournalUpdate: Bool
}

/// The calendar source. It reads the owner's calendars, keeps a record of what it sent, builds
/// calendar notes and files, and hands them to the transfer queue.
///
/// Nothing is read or sent until the owner sets the source up. iOS never wakes an app when a
/// calendar changes, so the source checks whenever the app runs: at launch, on coming to the
/// foreground, when iOS reports a change while the app runs, and when iOS grants background
/// refresh time. It records when it last completed a check.
///
/// A routine check reads from a back edge to one year ahead. The back edge is the earlier of 30
/// days ago and one day before the last completed check, and never earlier than the span's
/// start. Edits to events that ended before the back edge are not followed.
@MainActor
@Observable
final class CalendarSourceEngine {
    struct Settings {
        /// How many of the source's files may sit in the transfer queue before an import adds more.
        var importWindow = 3
        /// The longest single read. iOS cuts a read at its first four years; three keeps clear.
        /// `nil` reads a range in one go.
        var pageYears: Int? = 3
        /// How long an identity must stay missing before it is removed.
        var removalConfirmationSeconds: Int64 = 600
        var lookBackDays = 30
        /// A burst of iOS change notices is one check, this long after the last of them.
        var changeDebounce: Duration = .seconds(2)
        /// How long background refresh time waits for the app's launch to finish before giving
        /// the time back. Well inside the time iOS grants.
        var launchWait: Duration = .seconds(15)
    }

    struct Dependencies {
        var now: @MainActor () -> Date = { Date() }
        var timeZone: @MainActor () -> TimeZone = { TimeZone.autoupdatingCurrent }
        /// Notes waiting and needing attention, and whether the journal needs an update first.
        var delivery: @MainActor () -> (waiting: Int, attention: Int, waitingForJournalUpdate: Bool) = { (0, 0, false) }
        /// Called after files are queued.
        var deliveryChanged: @MainActor () -> Void = {}
        /// Unless `off`, nothing of the calendar in the transfer queue may go.
        var holdSending: @MainActor (CalendarSendingHold) async -> Void = { _ in }
    }

    private(set) var access: CalendarAccess
    private(set) var document: CalendarSourceDocument {
        didSet { self.refreshHoldsUncounted() }
    }
    private(set) var isCountingSetup = false
    private(set) var countingCalendarKeys: Set<String> = []
    /// Whether this source holds work outside the send queue (unreadable store, owed restart,
    /// or returning setup after a new pairing with followed calendars still awaiting confirmation).
    private(set) var holdsUncounted = false

    // The main actor may see a revocation and a new grant while the worker is reading.
    @ObservationIgnored private var accessLosses = 0
    @ObservationIgnored private let accessProvider: any CalendarAccessProviding
    @ObservationIgnored let worker: CalendarWorker
    @ObservationIgnored let store: CalendarSourceStore
    @ObservationIgnored private let delivery: any CalendarNoteDelivering
    @ObservationIgnored private let settings: Settings
    @ObservationIgnored private let dependencies: Dependencies
    @ObservationIgnored private let intake: SourceIntakeStore?
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var operationCount = 0
    @ObservationIgnored private var checkQueued = false
    @ObservationIgnored private var pumpQueued = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var launched = false
    var hasLaunched: Bool { self.launched }
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var debounce: Task<Void, Never>?
    /// The span the owner asked for last. A count for any other span is superseded and kept
    /// nowhere.
    @ObservationIgnored private var latestSpanRequest: CalendarSpanChoice?
    /// A new pairing whose return to the chooser is not saved yet. Nothing else runs until it is,
    /// in this launch or the next.
    @ObservationIgnored private var restartOwed: Bool {
        didSet {
            self.store.isSetupOwed = self.restartOwed
            self.refreshHoldsUncounted()
        }
    }
    /// Whether `document` has been taken from a loaded store.
    @ObservationIgnored private var storeSynced: Bool {
        didSet { self.refreshHoldsUncounted() }
    }
    /// Routine checks that read the calendars. For tests.
    @ObservationIgnored private(set) var checkCount = 0

    init(
        access: any CalendarAccessProviding,
        reader: any CalendarEventReading,
        store: CalendarSourceStore,
        delivery: any CalendarNoteDelivering,
        settings: Settings = Settings(),
        dependencies: Dependencies = Dependencies(),
        intake: SourceIntakeStore? = nil
    ) {
        self.accessProvider = access
        self.worker = CalendarWorker(
            reader: reader,
            importsURL: store.rootURL.appendingPathComponent("imports", isDirectory: true),
            settings: CalendarWorker.Settings(
                pageYears: settings.pageYears,
                removalConfirmationSeconds: settings.removalConfirmationSeconds,
                lookBackDays: settings.lookBackDays
            )
        )
        self.store = store
        self.delivery = delivery
        self.settings = settings
        self.dependencies = dependencies
        self.intake = intake
        self.access = access.access()
        self.document = store.document
        self.storeSynced = store.isLoaded
        self.restartOwed = store.isSetupOwed
        self.refreshHoldsUncounted()
    }

    private func refreshHoldsUncounted() {
        let next = !self.storeSynced
            || self.restartOwed
            || (!self.document.everOn
                && self.document.returningSetup == true
                && self.document.calendars.contains(where: { $0.followed && $0.present }))
        if self.holdsUncounted != next {
            self.holdsUncounted = next
        }
    }

    // MARK: what the screens read

    var state: CalendarSourceState {
        let delivery = self.dependencies.delivery()
        let present = self.document.calendars.filter(\.present)
        return CalendarSourceState(
            setupStep: self.setupStep,
            access: self.access,
            everOn: self.document.everOn,
            paused: self.document.paused,
            lastCompletedCheck: self.document.lastCompletedCheck.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            followedCount: present.filter(\.followed).count,
            calendarCount: present.count,
            recent: self.document.recent,
            notesWaiting: delivery.waiting + self.document.imports.reduce(0) { $0 + $1.notesNotYetQueued },
            notesNeedingAttention: delivery.attention,
            waitingForJournalUpdate: delivery.waitingForJournalUpdate
        )
    }

    /// What the pages show of the imports. One the owner confirmed before a new pairing waits
    /// behind the chooser, and counts only in the notes waiting.
    private var shownImports: [CalendarImportRecord] {
        self.document.everOn ? self.document.imports : self.document.imports.filter { !$0.confirmed }
    }

    var setupStep: CalendarSetupStep {
        if self.isCountingSetup { return .counting }
        if let setup = self.shownImports.first(where: { $0.kind == .setup }) {
            return setup.confirmed ? .importing : .readyToConfirm(count: setup.count)
        }
        return self.document.everOn ? .on : .notSetUp
    }

    var calendars: [CalendarSourceCalendar] {
        self.document.calendars.filter(\.present)
            .sorted { Self.calendarPrecedes($0, $1) }
            .map { calendar in
                let importStep: CalendarImportStep?
                if self.countingCalendarKeys.contains(calendar.key) {
                    importStep = .counting
                } else if let record = self.shownImports.first(where: { $0.kind == .calendar(key: calendar.key) }) {
                    importStep = record.confirmed ? .importing : .readyToConfirm(count: record.count)
                } else {
                    importStep = nil
                }
                return CalendarSourceCalendar(
                    id: calendar.identifier,
                    title: calendar.title,
                    accountName: calendar.accountName,
                    followed: calendar.followed,
                    importStep: importStep
                )
            }
    }

    /// The setup the owner is choosing, before it is confirmed. Kept in the store, so a new
    /// instance of the engine sees the same span, selection and frozen count.
    ///
    /// With a frozen count, `selection` is the calendars that count was made across, so a count
    /// for another selection never reads as this one's.
    var pendingSetup: CalendarPendingSetup? {
        guard !self.document.everOn, let span = self.document.span else { return nil }
        let counted = self.document.imports.first { $0.kind == .setup && !$0.confirmed }
        let selection = counted?.selection.map(Set.init)
            ?? Set(self.document.calendars.filter { $0.followed && $0.present }.map(\.identifier))
        return CalendarPendingSetup(span: span, selection: selection, count: counted?.count)
    }

    /// Confirmed calendar files still in the source's own store, waiting to enter the transfer
    /// queue.
    var importFilesNotYetQueued: Int {
        self.document.imports.reduce(0) { $0 + $1.filesNotYetQueued }
    }

    /// Of `importFilesNotYetQueued`, the files nothing will queue until the owner acts: the
    /// source is paused, a new pairing waits for its first confirm, or the calendar cannot be read.
    var importFilesHeld: Int {
        guard self.document.paused || !self.document.everOn || !self.accessProvider.access().canRead else { return 0 }
        return self.importFilesNotYetQueued
    }

    /// Set up and not paused: iOS background refresh is worth asking for.
    var wantsBackgroundRefresh: Bool {
        self.document.everOn && !self.document.paused
    }

    // MARK: what the screens do

    /// Asks iOS for full calendar access. Never asks for write-only access.
    @discardableResult
    func requestFullAccess() async -> CalendarAccess {
        self.accessSeen(await self.accessProvider.requestFullAccess())
        return self.access
    }

    func refreshAccess() {
        self.accessSeen(self.accessProvider.access())
    }

    /// Saves the span the owner picked as soon as the launch has finished: iOS may end the app
    /// when a permission changes. A different span from the one counted drops that count and
    /// its frozen set. Reads nothing.
    func chooseSpan(_ span: CalendarSpanChoice) async {
        self.latestSpanRequest = span
        guard await self.untilLaunched() else { return }
        await self.perform { await self.saveSpan(span) }
    }

    /// Reads `span` across the chosen calendars, counts what the import will send and freezes
    /// it. With `calendarIDs` `nil`, the calendars are the ones switched on, and a calendar not
    /// seen before starts off. Nothing is sent until `confirm()`. Before confirm, a new setup
    /// replaces the pending one entirely.
    func setUp(span: CalendarSpanChoice, calendarIDs: Set<String>? = nil) async {
        self.latestSpanRequest = span
        guard await self.untilLaunched() else { return }
        await self.perform { await self.countSetup(span: span, calendarIDs: calendarIDs) }
    }

    /// Sends the frozen set the owner was shown the count of. Returns once its first files are
    /// queued. With no calendar switched on there is nothing to bring in, and the source stays
    /// off.
    func confirm() async {
        guard await self.untilLaunched() else { return }
        await self.perform { await self.confirmSetup() }
        self.requestPump()
        await self.waitUntilIdle()
    }

    func pause() {
        guard self.ensureStore(), !self.document.paused else { return }
        var document = self.document
        document.paused = true
        self.store.saveDocument(document)
        self.document = document
    }

    /// Runs one check covering everything since the last completed check.
    func resume() async {
        guard await self.untilLaunched(), self.ensureStore(), self.document.paused else { return }
        var document = self.document
        document.paused = false
        self.store.saveDocument(document)
        self.document = document
        self.requestCheck()
        self.requestPump()
        await self.waitUntilIdle()
    }

    /// Switches one calendar on or off. Off stops its notes and sends nothing. On, after setup,
    /// counts the calendar's setup span; `confirmCalendar` sends it.
    func setCalendar(_ identifier: String, followed: Bool) async {
        guard await self.untilLaunched() else { return }
        await self.perform { await self.changeCalendar(identifier, followed: followed) }
        // What it cancelled leaves room for the rest of an import.
        if !followed { self.requestPump() }
    }

    /// Cancels a calendar's pending switch-on: its frozen set is discarded and it is not
    /// followed.
    func cancelCalendar(_ identifier: String) async {
        await self.setCalendar(identifier, followed: false)
    }

    func confirmCalendar(_ identifier: String) async {
        guard await self.untilLaunched() else { return }
        await self.perform { await self.confirmCalendarImport(identifier) }
        self.requestPump()
        await self.waitUntilIdle()
    }

    /// A new pairing: the source goes back to its turn-on chooser, `ready to set up`, and sends
    /// nothing until the owner confirms a fresh count. The calendars switched on and a pause
    /// stay. Files already in the transfer queue still go, to the journal paired now.
    func restartFirstSetup() {
        self.latestSpanRequest = nil
        self.restartOwed = true
        // Before the launch, the launch itself does it, after a step a kill interrupted.
        guard self.started else { return }
        self.enqueue { _ = await self.finishPendingStep() }
    }

    // MARK: when the source checks

    /// At launch: clears what a kill left half-staged, finishes a step a kill interrupted, then
    /// carries on an import and checks. Returns once the interrupted step is finished, so it is
    /// queued before anything is sent.
    func launch() async {
        self.started = true
        self.accessSeen(self.accessProvider.access())
        self.delivery.clearStaging()
        await self.perform {
            await self.settleIntakeBaseline()
            _ = await self.finishPendingStep()
        }
        self.observeChangesIfSetUp()
        self.requestPump()
        self.requestCheck()
        self.launched = true
    }

    func foreground() {
        guard self.started else { return }
        self.accessSeen(self.accessProvider.access())
        self.requestPump()
        self.requestCheck()
    }

    /// iOS reported a calendar change. A burst of reports is one check, after the burst.
    func storeChanged() {
        guard self.started else { return }
        self.debounce?.cancel()
        let delay = self.settings.changeDebounce
        self.debounce = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.requestCheck()
        }
    }

    /// For background refresh time. iOS may launch the app just for this, before the app has
    /// finished launching; the refresh then waits for the launch, whose own check is the one it
    /// runs, and gives the time back if the launch does not finish within `launchWait`. `false`
    /// when it gave the time back without checking.
    @discardableResult
    func backgroundRefresh() async -> Bool {
        if !self.launched {
            let deadline = ContinuousClock.now + self.settings.launchWait
            while !self.launched, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard self.launched else {
                calendarEngineLog.notice("calendar refresh ended before the app finished launching")
                return false
            }
            await self.waitUntilIdle()
            return true
        }
        self.accessSeen(self.accessProvider.access())
        self.requestCheck()
        self.requestPump()
        await self.waitUntilIdle()
        return true
    }

    /// Owner operations wait for the launch, so a step a kill interrupted is never replayed
    /// before launch clears the staging folder and the transfer engine has loaded its queue.
    /// `false` when the launch did not finish within `launchWait`.
    private func untilLaunched() async -> Bool {
        let deadline = ContinuousClock.now + self.settings.launchWait
        while !self.launched, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if !self.launched {
            calendarEngineLog.notice("calendar operation ended before the app finished launching")
        }
        return self.launched
    }

    /// A calendar file reached the journal, or went to needs attention, so an import may add
    /// more.
    func deliveryProgressed() {
        guard self.started else { return }
        self.requestPump()
    }

    /// Returns once every queued operation has run.
    func waitUntilIdle() async {
        while true {
            let count = self.operationCount
            await self.tail?.value
            if count == self.operationCount { return }
        }
    }

    // MARK: serial operations

    private func perform(_ operation: @escaping @MainActor () async -> Void) async {
        await self.enqueue(operation).value
    }

    @discardableResult
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = self.tail
        self.operationCount += 1
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        self.tail = task
        return task
    }

    /// Overlapping triggers coalesce into one waiting check.
    private func requestCheck() {
        guard !self.checkQueued else { return }
        self.checkQueued = true
        self.enqueue {
            self.checkQueued = false
            await self.runCheck()
        }
    }

    private func requestPump() {
        guard !self.pumpQueued else { return }
        self.pumpQueued = true
        self.enqueue {
            self.pumpQueued = false
            await self.pumpImports()
        }
    }

    private func observeChangesIfSetUp() {
        guard self.document.everOn, !self.observing else { return }
        self.observing = true
        self.accessProvider.observeChanges { [weak self] in
            self?.storeChanged()
        }
    }

    // MARK: access

    /// Before confirm, a count is only good while the calendar can be read: once it cannot, the
    /// count and its frozen set are dropped, and the page counts again when access returns.
    private func accessSeen(_ access: CalendarAccess) {
        if self.access.canRead, !access.canRead { self.accessLosses += 1 }
        self.access = access
        guard !access.canRead, !self.document.everOn,
              self.document.imports.contains(where: { $0.kind == .setup && !$0.confirmed })
        else {
            return
        }
        self.enqueue { await self.dropUnreadableSetup() }
    }

    private func dropUnreadableSetup() async {
        guard await self.finishPendingStep(), !self.document.everOn, !self.accessProvider.access().canRead else { return }
        await self.dropUnconfirmedSetup()
    }

    private func dropUnconfirmedSetup() async {
        guard self.document.imports.contains(where: { $0.kind == .setup && !$0.confirmed }) else { return }
        var document = self.document
        document.imports.removeAll { $0.kind == .setup && !$0.confirmed }
        guard (try? self.store.writeDocument(document)) != nil else { return }
        self.document = document
        await self.worker.removeFrozen(except: Set(document.imports.map(\.id)))
    }

    private func saveSpan(_ span: CalendarSpanChoice) async {
        guard await self.finishPendingStep(), !self.document.everOn, self.document.span != span else { return }
        var document = self.document
        document.span = span
        document.imports.removeAll { $0.kind == .setup && !$0.confirmed }
        guard (try? self.store.writeDocument(document)) != nil else { return }
        self.document = document
        await self.worker.removeFrozen(except: Set(document.imports.map(\.id)))
    }

    // MARK: steps

    /// Loads the store, if it could not be read before. The source does nothing until it can.
    private func ensureStore() -> Bool {
        guard self.store.load() else {
            calendarEngineLog.notice("calendar store not readable yet")
            return false
        }
        if !self.storeSynced {
            self.document = self.store.document
            self.storeSynced = true
        }
        return true
    }

    /// The first launch snapshots which imports were already confirmed, then seeds the intake
    /// record. A later launch that finds the record seeded does not change its event total.
    private func settleIntakeBaseline() async {
        guard let intake = self.intake, self.ensureStore() else { return }
        if self.document.intakeBaselineImportIDs == nil {
            var document = self.document
            document.intakeBaselineImportIDs = document.imports.filter(\.confirmed).map(\.id)
            self.store.saveDocument(document)
            self.document = self.store.document
        }
        guard let history = try? await self.intakeHistoryKeys() else { return }
        let pending = self.store.record.compactMap { $0.value.intakePending == true ? $0.key : nil }
        let result = intake.seedCalendar(history: Array(history), pending: pending, now: self.dependencies.now())
        if result == .recorded || result == .unchanged {
            try? self.clearIntakeFlags()
        }
    }

    private func intakeHistoryKeys() async throws -> Set<String> {
        var keys = Set(self.store.record.compactMap { key, entry in
            (entry.wasSent && entry.intakePending != true) ? key : nil
        })
        for id in self.document.intakeBaselineImportIDs ?? [] {
            keys.formUnion(try await self.worker.frozenIdentityKeys(importID: id))
        }
        return keys
    }

    private func clearIntakeFlags() throws {
        guard let seen = self.intake?.calendarSeen() else { return }
        var clearing: [String: CalendarSentEntry] = [:]
        for (key, entry) in self.store.record where entry.intakePending == true && seen.contains(key) {
            var copy = entry
            copy.intakePending = nil
            clearing[key] = copy
        }
        guard !clearing.isEmpty else { return }
        try self.store.applyRecord(clearing)
    }

    /// Finishes a step a kill interrupted, then a calendar switched off, then a new pairing not saved yet. `false`
    /// while one of them still cannot be finished, or while the store cannot be read, and then nothing else runs.
    private func finishPendingStep() async -> Bool {
        guard await self.finishInterruptedStep(), let unread = await self.finishSwitchOff() else {
            // Only a switch-off cancels what is waiting. Nothing else has a reason to stop the queue.
            await self.dependencies.holdSending(!self.ensureStore() || self.switchOffOwed ? .on : .off)
            return false
        }
        await self.dependencies.holdSending(unread ? .on : .off)
        guard self.restartOwed else { return true }
        return await self.saveRestart()
    }

    private func finishInterruptedStep() async -> Bool {
        guard self.ensureStore() else { return false }
        do {
            guard let step = try self.store.pendingStep else { return true }
            try await self.apply(step)
            calendarEngineLog.notice("calendar step finished after relaunch files=\(step.files.count, privacy: .public)")
            return true
        } catch {
            calendarEngineLog.error("calendar step still unfinished: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
    }

    /// Settings saved before this existed don't say.
    private var switchOffOwed: Bool {
        self.document.switchOffOwed ?? self.document.calendars.contains { !$0.followed }
    }

    /// Switching a calendar off cancels its notes that have not gone out: in confirmed imports and in the transfer
    /// queue. The switch is saved first, so a kill leaves this to the next launch, before anything is sent. It is
    /// owed until a look finds nothing more to cancel in a queue that is all there. `nil` while it can't finish.
    /// Otherwise whether the queue has a file it could send and this could not read, which must not go before a look
    /// that can.
    private func finishSwitchOff() async -> Bool? {
        guard self.switchOffOwed else { return false }
        // Before the look: cancelling a file wakes the queue.
        await self.dependencies.holdSending(.whileLooking)
        do {
            let waiting = await self.delivery.waitingFiles()
            let result = try await self.worker.switchOff(document: self.document, record: self.store.record, waiting: waiting.files)
            var document = result.document
            document.switchOffOwed = !waiting.complete || !result.cancelled.isEmpty
            if !document.everOn, !document.calendars.contains(where: { $0.followed && $0.present }) {
                document.returningSetup = nil
            }
            guard document != self.document || !result.cancelled.isEmpty else { return waiting.unread }
            try await self.commit(files: result.files, upserts: result.upserts, document: document, cancelled: result.cancelled)
            calendarEngineLog.notice("calendar switched off, files cancelled=\(result.cancelled.count, privacy: .public)")
            return waiting.unread
        } catch {
            calendarEngineLog.error("calendar switch-off not finished: \(String(describing: type(of: error)), privacy: .public)")
            await self.removeSetsNoStepNames()
            return nil
        }
    }

    /// Every try writes its sets anew. A step that was saved names them and finishes later.
    private func removeSetsNoStepNames() async {
        do {
            guard try self.store.pendingStep == nil else { return }
        } catch {
            return
        }
        await self.worker.removeFrozen(except: Set(self.document.imports.map(\.id)))
    }

    /// Writes the step first, then the record, the settings and the queue. A kill at any point
    /// is finished from the written step on the next launch, so a step leaves either nothing
    /// or all of it, and no file is queued twice.
    private func commit(
        files: [CalendarPendingFile],
        upserts: [String: CalendarSentEntry],
        document: CalendarSourceDocument,
        cancelled: [UUID] = []
    ) async throws {
        var document = document
        document.paused = self.document.paused
        guard !files.isEmpty || !upserts.isEmpty || !cancelled.isEmpty else {
            try self.store.writeDocument(document)
            self.document = document
            await self.worker.removeFrozen(except: Set(document.imports.map(\.id)))
            return
        }
        let step = CalendarPendingStep(files: files, upserts: upserts, document: document, cancelled: cancelled.isEmpty ? nil : cancelled)
        try self.store.writePendingStep(step)
        try self.store.interrupt(at: .afterStepWritten)
        try await self.apply(step)
    }

    private func apply(_ step: CalendarPendingStep) async throws {
        let gate = self.intake?.calendarGate() ?? .flagOnly(seen: [])
        let history = try await self.intakeHistoryKeys()
        var upserts = step.upserts
        if self.intake != nil {
            for (key, entry) in upserts {
                var entry = entry
                let counts = entry.wasSent && !history.contains(key) && !gate.seen.contains(key)
                entry.intakePending = counts ? Optional(true) : nil
                upserts[key] = entry
            }
        }
        try self.store.applyRecord(upserts)
        try self.store.interrupt(at: .afterRecordWritten)
        if case .increment = gate, let intake = self.intake {
            let pending = self.store.record.compactMap { $0.value.intakePending == true ? $0.key : nil }
            let result = intake.recordCalendarNew(keys: pending, now: self.dependencies.now())
            if result == .recorded || result == .unchanged {
                try self.clearIntakeFlags()
            }
        }
        var document = step.document
        document.paused = self.document.paused
        try self.store.writeDocument(document)
        self.document = document
        for (index, file) in step.files.enumerated() {
            try await self.delivery.deliver(file)
            try self.store.interrupt(at: .afterFileQueued(index))
        }
        for itemID in step.cancelled ?? [] {
            try await self.delivery.cancel(itemID)
        }
        self.store.clearPendingStep()
        await self.worker.removeFrozen(except: Set(document.imports.map(\.id)))
        if !step.files.isEmpty || step.cancelled != nil {
            self.dependencies.deliveryChanged()
        }
    }

    // MARK: setup

    private func countSetup(span: CalendarSpanChoice, calendarIDs: Set<String>?) async {
        guard await self.finishPendingStep(), !self.document.everOn else { return }
        self.accessSeen(self.accessProvider.access())
        guard self.access.canRead, self.latestSpanRequest.map({ $0 == span }) ?? true else { return }
        let losses = self.accessLosses
        self.isCountingSetup = true
        defer { self.isCountingSetup = false }
        do {
            var document = try await self.worker.countSetup(
                document: self.document,
                span: span,
                calendarIDs: calendarIDs,
                now: self.dependencies.now(),
                timeZone: self.dependencies.timeZone()
            )
            self.refreshAccess()
            guard self.access.canRead, self.accessLosses == losses else { throw CalendarReadError.incomplete }
            guard self.latestSpanRequest.map({ $0 == span }) ?? true else {
                await self.worker.removeFrozen(except: Set(self.document.imports.map(\.id)))
                return
            }
            document.paused = self.document.paused
            if !document.everOn, !document.calendars.contains(where: { $0.followed && $0.present }) {
                document.returningSetup = nil
            }
            try self.store.writeDocument(document)
            self.document = document
            await self.worker.removeFrozen(except: Set(document.imports.map(\.id)))
        } catch {
            self.refreshAccess()
            await self.dropUnconfirmedSetup()
            await self.worker.removeFrozen(except: Set(self.document.imports.map(\.id)))
            calendarEngineLog.error("calendar setup could not be counted: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    private func confirmSetup() async {
        guard await self.finishPendingStep(),
              let index = self.document.imports.firstIndex(where: { $0.kind == .setup && !$0.confirmed }),
              self.document.imports[index].selection.map({ !$0.isEmpty }) ?? true
        else {
            return
        }
        var document = self.document
        var record = document.imports.remove(at: index)
        record.confirmed = true
        // Before anything still waiting from an earlier pairing: this count is newer, and the older
        // set then adds only what it leaves out.
        document.imports.insert(record, at: 0)
        document.everOn = true
        document.returningSetup = nil
        // The setup read counts as a completed check.
        document.lastCompletedCheck = record.frozenAt
        document.lastNoticed = max(document.lastNoticed ?? record.frozenAt, record.frozenAt)
        do {
            let skips = try await self.worker.skips(importID: record.id)
            // A setup starts from an empty record. A new pairing that could not empty it left the
            // last journal's, and every note in it would be taken as sent already.
            if !self.store.record.isEmpty {
                try self.store.clearRecord()
            }
            try await self.commit(files: [], upserts: skips, document: document)
            calendarEngineLog.notice("calendar setup confirmed notes=\(record.count, privacy: .public)")
            if self.started {
                self.observeChangesIfSetUp()
            }
        } catch {
            calendarEngineLog.error("calendar setup confirm failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// Back to the chooser for a new pairing. `false` when the settings could not be written. They
    /// then still point at every frozen set.
    private func saveRestart() async -> Bool {
        var document = self.document
        let wasReturning = (document.everOn || document.returningSetup == true)
            && document.calendars.contains(where: { $0.followed && $0.present })
        document.everOn = false
        document.returningSetup = wasReturning ? true : nil
        document.span = nil
        document.spanStart = nil
        document.setupAt = nil
        // What the owner confirmed and is still waiting stays, and goes once they confirm again.
        document.imports.removeAll { !$0.confirmed }
        document.lastCompletedCheck = nil
        document.recent = []
        self.document = document
        do {
            // Settings first: a kill before the record is cleared leaves the chooser, never a
            // source that sends without the owner's count.
            try self.store.writeDocument(document)
        } catch {
            calendarEngineLog.error("calendar setup restart not saved: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
        self.restartOwed = false
        await self.worker.removeFrozen(except: Set(document.imports.map(\.id)))
        do {
            try self.store.clearRecord()
            calendarEngineLog.notice("calendar setup restarted for a new pairing")
        } catch {
            // Confirming a setup clears it again.
            calendarEngineLog.error("calendar record not cleared: \(String(describing: type(of: error)), privacy: .public)")
        }
        return true
    }

    // MARK: calendars on and off

    private func changeCalendar(_ identifier: String, followed: Bool) async {
        guard await self.finishPendingStep(),
              let index = self.document.calendars.firstIndex(where: { $0.identifier == identifier && $0.present })
        else {
            return
        }
        var document = self.document
        let key = document.calendars[index].key
        if document.calendars[index].followed, !followed {
            document.switchOffOwed = true
        }
        document.calendars[index].followed = followed
        if !document.everOn, !document.calendars.contains(where: { $0.followed && $0.present }) {
            document.returningSetup = nil
        }
        if document.everOn, followed {
            guard !self.document.calendars[index].followed else { return }
            // Publish the switch and its unconfirmed import in one write. A relaunch
            // during the count must never see a followed calendar without that import.
            self.refreshAccess()
            guard self.access.canRead else { return }
            let losses = self.accessLosses
            self.countingCalendarKeys.insert(key)
            defer { self.countingCalendarKeys.remove(key) }
            do {
                let counted = try await self.worker.countCalendar(
                    document: document,
                    key: key,
                    record: self.store.record,
                    now: self.dependencies.now(),
                    timeZone: self.dependencies.timeZone()
                )
                self.refreshAccess()
                guard self.access.canRead, self.accessLosses == losses, let counted else {
                    await self.worker.removeFrozen(except: Set(self.document.imports.map(\.id)))
                    return
                }
                document = counted
                document.paused = self.document.paused
            } catch {
                self.refreshAccess()
                calendarEngineLog.error("calendar count failed: \(String(describing: type(of: error)), privacy: .public)")
                return
            }
        } else if document.everOn {
            document.imports.removeAll { $0.kind == .calendar(key: key) && !$0.confirmed }
        } else {
            document.imports.removeAll { $0.kind == .setup && !$0.confirmed }
        }
        do {
            try self.store.writeDocument(document)
            self.document = document
        } catch {
            await self.worker.removeFrozen(except: Set(self.document.imports.map(\.id)))
            calendarEngineLog.error("calendar switch failed: \(String(describing: type(of: error)), privacy: .public)")
            return
        }
        await self.worker.removeFrozen(except: Set(document.imports.map(\.id)))
        guard await self.finishPendingStep() else { return }
        if !document.everOn, let span = document.span {
            await self.countSetup(
                span: span,
                calendarIDs: Set(document.calendars.filter { $0.followed && $0.present }.map(\.identifier))
            )
        }
    }

    private func confirmCalendarImport(_ identifier: String) async {
        guard await self.finishPendingStep(),
              let calendar = self.document.calendars.first(where: { $0.identifier == identifier && $0.present }),
              let index = self.document.imports.firstIndex(where: { $0.kind == .calendar(key: calendar.key) && !$0.confirmed })
        else {
            return
        }
        var document = self.document
        let importRecord = document.imports[index]
        document.imports[index].confirmed = true
        do {
            let upserts = try await self.worker.confirmUpserts(
                importID: importRecord.id,
                calendarKey: calendar.key,
                record: self.store.record,
                liveKeys: Set(document.calendars.filter(\.present).map(\.key))
            )
            try await self.commit(files: [], upserts: upserts, document: document)
        } catch {
            calendarEngineLog.error("calendar import confirm failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    // MARK: imports

    /// Sends confirmed imports a few files at a time: the frozen set stays in the source's own
    /// store and enters the transfer queue only while fewer than `importWindow` of the source's
    /// files are waiting there, whether or not a journal is connected. An import has finished
    /// when its last file is queued. After a new pairing nothing goes until the owner confirms.
    private func pumpImports() async {
        guard await self.finishPendingStep(), self.document.everOn else { return }
        while let importRecord = self.document.imports.first(where: \.confirmed) {
            guard !self.document.paused, self.accessProvider.access().canRead else { return }
            var room = self.settings.importWindow
            if importRecord.cursor < importRecord.fileCount {
                room -= await self.delivery.queuedFileCount()
                guard room > 0 else { return }
            }
            let batch: CalendarImportBatch?
            do {
                batch = try await self.worker.importBatch(
                    importRecord,
                    record: self.store.record,
                    room: room,
                    timeZone: self.dependencies.timeZone()
                )
            } catch {
                calendarEngineLog.error("calendar import waits until its set can be read")
                return
            }
            // A pause or a new pairing while the worker built the batch stops it here.
            guard !self.document.paused, !self.restartOwed else { return }
            var document = self.document
            guard let index = document.imports.firstIndex(where: { $0.id == importRecord.id }) else { return }
            guard let batch else {
                calendarEngineLog.error("calendar import set missing; import ended")
                document.imports.remove(at: index)
                do {
                    try await self.commit(files: [], upserts: [:], document: document)
                } catch {
                    calendarEngineLog.error("calendar import not ended: \(String(describing: type(of: error)), privacy: .public)")
                    return
                }
                continue
            }
            if batch.finished {
                document.imports.remove(at: index)
            } else {
                document.imports[index].cursor = batch.cursor
                document.imports[index].queuedNotes = (document.imports[index].queuedNotes ?? 0) + batch.recent.count
            }
            document.noteRecent(batch.recent)
            do {
                try await self.commit(files: batch.files, upserts: batch.upserts, document: document)
            } catch {
                calendarEngineLog.error("calendar import step failed: \(String(describing: type(of: error)), privacy: .public)")
                return
            }
            if batch.finished {
                calendarEngineLog.notice("calendar import queued in full")
                await self.worker.removeFrozen(id: importRecord.id)
                self.requestCheck()
            }
        }
    }

    // MARK: routine checks

    private var isRunning: Bool {
        self.document.everOn && !self.document.imports.contains { $0.kind == .setup }
    }

    private func runCheck() async {
        guard await self.finishPendingStep(), self.isRunning, !self.document.paused else { return }
        self.accessSeen(self.accessProvider.access())
        guard self.access.canRead else { return }
        let losses = self.accessLosses
        self.checkCount += 1
        let outcome = try? await self.worker.routineCheck(
            document: self.document,
            record: self.store.record,
            now: self.dependencies.now(),
            timeZone: self.dependencies.timeZone()
        )
        self.refreshAccess()
        guard let outcome, self.access.canRead, self.accessLosses == losses,
              !self.document.paused, !self.restartOwed
        else { return }
        do {
            try await self.commit(files: outcome.files, upserts: outcome.upserts, document: outcome.document)
            if !outcome.files.isEmpty {
                calendarEngineLog.notice("calendar check queued notes=\(outcome.noteCount, privacy: .public) files=\(outcome.files.count, privacy: .public)")
            }
        } catch {
            calendarEngineLog.error("calendar check step failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    // MARK: ordering and changed_at

    nonisolated static func calendarPrecedes(_ lhs: CalendarFollowRecord, _ rhs: CalendarFollowRecord) -> Bool {
        if lhs.title != rhs.title {
            return CalendarWire.precedes(lhs.title, rhs.title)
        }
        return CalendarWire.precedes(lhs.identifier, rhs.identifier)
    }

    /// 2000-01-01T00:00:00Z: nothing earlier is believed.
    nonisolated static let earliestBelievable: Int64 = 946_684_800
    /// 2001-01-01T00:00:00Z, a placeholder some sources report.
    nonisolated static let placeholder: Int64 = 978_307_200

    /// A time is believable when, in whole seconds, it is on or after 2000-01-01, is not
    /// 2001-01-01T00:00:00Z (a placeholder some sources report), and is not after now.
    nonisolated static func believable(_ date: Date?, now: Date) -> Int64? {
        guard let date else { return nil }
        let seconds = CalendarWire.wholeSeconds(date)
        guard seconds >= Self.earliestBelievable, seconds != Self.placeholder, seconds <= CalendarWire.wholeSeconds(now) else {
            return nil
        }
        return seconds
    }

    /// When a version entered the owner's life: the first believable of the event's last change,
    /// its creation and the moment noticed. One identity's notes always carry strictly
    /// increasing `changed_at`: a time not later than the last one sent becomes the latest of
    /// the moment noticed, one second after the last one sent, and one second after the last
    /// moment noticed.
    nonisolated static func changedAt(
        lastModified: Date?,
        created: Date?,
        previous: Int64?,
        now: Date,
        lastNoticed: Int64?
    ) -> Int64 {
        let noticed = CalendarWire.wholeSeconds(now)
        var candidate = self.believable(lastModified, now: now) ?? self.believable(created, now: now) ?? noticed
        if let previous, candidate <= previous {
            candidate = max(noticed, previous + 1, (lastNoticed ?? noticed - 1) + 1)
        }
        return candidate
    }
}
