// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneSPL
import os

nonisolated private let loopbackGuardLog = Logger(subsystem: "app.solstone.swift", category: "loopback")

/// Keeps the app's own requests off a loopback port the app no longer holds.
///
/// iOS can take the listener from a suspended app, and another app can then be given the same
/// port. Every request to the bridge carries the key that opens the journal, and iOS sends a read
/// again by itself when it is cut off without an answer. So each request goes through here. It
/// starts only on a port just seen to be ours, and is cancelled before the port is let go or the
/// app can be suspended. Nothing else may attach the key.
///
/// In the background no request runs without either valid background time or a running reason.
nonisolated final class LoopbackGuard: @unchecked Sendable {
    static let shared = LoopbackGuard()

    /// The bridge a port belongs to. A port can be bound again by a later one.
    struct Link: Equatable, Sendable {
        let port: Int
        fileprivate let id: UInt64
        fileprivate let key: LoopbackCapability

        static func == (one: Link, other: Link) -> Bool { one.id == other.id && one.port == other.port }
    }

    /// Work that keeps the app running by itself.
    enum Work: Sendable { case finishSyncing, export, backgroundGrant, recording }

    /// One stretch of such work. It counts from `begin` until `end`, and never again after that,
    /// whichever comes first and on whichever thread.
    final class Reason: Sendable {
        fileprivate let id: UInt64
        fileprivate let work: Work
        fileprivate let isEnded = OSAllocatedUnfairLock(initialState: false)
        private let owner: LoopbackGuard

        fileprivate init(id: UInt64, work: Work, owner: LoopbackGuard) {
            self.id = id
            self.work = work
            self.owner = owner
        }

        /// Only once the work's own end is sure to be reported.
        func begin() { self.owner.begin(self) }

        /// Before the work is reported done, and first of all when iOS ends it. If nothing else
        /// keeps the app running, every request without background time has ended when it returns.
        func end() { self.owner.end(self) }
    }

    /// What is written down, as numbers only.
    enum Note: Equatable, Sendable {
        /// A recording is told too, though it doesn't count any more after this.
        case timeCalled(hasReason: Bool)
        /// Requests that were still open without time or reason when the app came to the front.
        case openOnReturn(Int)
    }

    private struct Look {
        let id: UInt64
        let link: Link
        let trip: UInt64
        let task: Task<Bool, Never>
    }

    private struct Entry {
        let link: Link
        /// Nil if iOS gave none. It then runs on a reason only.
        let hold: LoopbackBackgroundTime.Hold?
        var task: URLSessionTask?
        var isCut = false
        /// Cancelled or ended. No task may start for it any more.
        var isOver = false

        /// Nothing more can be sent for it.
        var isDone: Bool { self.task.map { $0.state == .completed } ?? true }
        var hasTime: Bool { self.hold?.isValid ?? false }
    }

    private struct State {
        var link: Link?
        var lastID: UInt64 = 0
        /// Rises each time the app goes to the background, comes back, or is about to be
        /// suspended. What was seen of the port before says nothing after.
        var trips: UInt64 = 0
        /// Until a window says otherwise. iOS can start the app in the background without one.
        var isInBackground = true
        var seen: (link: Link, trip: UInt64, at: ContinuousClock.Instant)?
        var looking: Look?
        var entries: [UInt64: Entry] = [:]
        /// What keeps the app running now.
        var reasons: [UInt64: Work] = [:]
        /// Those refused after iOS called time, until there is a reason or the app is in front.
        var waiting: [UInt64: CheckedContinuation<Void, Never>] = [:]
    }

    /// In the background the app can be suspended again at any moment, so an answer is soon old.
    private static let backgroundLife: Duration = .seconds(1)
    /// The longest it waits for what it cancelled to end when iOS is about to suspend the app.
    private static let endLimit: Duration = .milliseconds(500)

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let isOurs: @Sendable (Int) async -> Bool
    private let time: LoopbackBackgroundTime
    private let allowsAnyPort: Bool
    private let note: @Sendable (Note) -> Void

    /// Tests answer on ports the app never bound, some of them from another process. Both of these
    /// are always false in a release build.
    init(
        isOurs: @escaping @Sendable (Int) async -> Bool = { await LoopbackPort.isServedByThisApp($0) },
        time: LoopbackBackgroundTime = LoopbackBackgroundTime(),
        allowsAnyPort: Bool = SolstoneSwiftApp.isUnitTest || SolstoneSwiftApp.isIntegrationMode,
        note: @escaping @Sendable (Note) -> Void = LoopbackGuard.log
    ) {
        self.isOurs = isOurs
        self.time = time
        self.allowsAnyPort = allowsAnyPort
        self.note = note
    }

    // MARK: The bridge and the app

    /// The bridge has bound `port`. Nothing has been seen of it yet, so the first request looks.
    func bound(port: Int, key: LoopbackCapability) -> Link {
        self.state.withLockUnchecked { state in
            state.lastID &+= 1
            let link = Link(port: port, id: state.lastID, key: key)
            state.link = link
            state.seen = nil
            return link
        }
    }

    /// The bridge behind `link` is about to stop. Refuses what comes next and ends what is running
    /// first. A close that comes late leaves a newer bridge alone.
    func close(_ link: Link) async {
        self.state.withLockUnchecked { state in
            guard state.link == link else { return }
            state.link = nil
            state.seen = nil
        }
        let cut = self.state.withLockUnchecked { Self.cut(in: &$0) { $0.link == link } }
        Self.cancel(cut, because: "bridge-stopping")
        // The caller keeps the port until they have ended.
        while cut.contains(where: { $0.state != .completed }) { await Self.pause() }
    }

    /// Leaving the front ends every request that has neither time nor a reason before it returns.
    func appMoved(toBackground isInBackground: Bool) {
        let moved = self.state.withLockUnchecked { state -> (cut: [URLSessionTask], open: Int, waiting: [CheckedContinuation<Void, Never>])? in
            guard state.isInBackground != isInBackground else { return nil }
            state.isInBackground = isInBackground
            state.trips &+= 1
            if isInBackground { return (Self.cutWithoutLeave(in: &state), 0, []) }
            let open = state.reasons.isEmpty ? state.entries.values.count { !$0.isDone && !$0.hasTime } : 0
            return ([], open, Self.takeWaiting(from: &state))
        }
        guard let moved else { return }
        if isInBackground { return Self.cancelAndSettle(moved.cut, because: "left-the-front") }
        self.time.forgetCall()
        if moved.open > 0 { self.note(.openOnReturn(moved.open)) }
        for waiting in moved.waiting { waiting.resume() }
    }

    /// iOS is about to suspend the app, unless something else keeps it running. A recording doesn't
    /// count as that any more: iOS doesn't call while sound keeps the app awake. The bridge stays,
    /// and the next request looks again. All of it is done when this returns, which is before iOS
    /// can suspend the app. True if the app is in front.
    @MainActor
    private func timeCalled() -> Bool {
        let (cut, hasReason, isInFront) = self.state.withLockUnchecked { state in
            state.seen = nil
            state.trips &+= 1
            let hasReason = !state.reasons.isEmpty
            state.reasons = state.reasons.filter { $0.value != .recording }
            let cut = state.isInBackground ? Self.cutWithoutLeave(in: &state) : Self.cut(in: &state) { _ in true }
            return (cut, hasReason, !state.isInBackground)
        }
        self.note(.timeCalled(hasReason: hasReason))
        Self.cancelAndSettle(cut, because: "time-called")
        return isInFront
    }

    // MARK: Reasons

    /// A new stretch of work. It doesn't count before its `begin`.
    func reason(_ work: Work) -> Reason {
        let id = self.state.withLockUnchecked { state in
            state.lastID &+= 1
            return state.lastID
        }
        return Reason(id: id, work: work, owner: self)
    }

    private func begin(_ reason: Reason) {
        let waiting = self.state.withLockUnchecked { state -> [CheckedContinuation<Void, Never>] in
            guard !reason.isEnded.withLock({ $0 }) else { return [] }
            state.reasons[reason.id] = reason.work
            return Self.takeWaiting(from: &state)
        }
        for waiting in waiting { waiting.resume() }
    }

    private func end(_ reason: Reason) {
        let cut = self.state.withLockUnchecked { state -> [URLSessionTask] in
            reason.isEnded.withLock { $0 = true }
            state.reasons.removeValue(forKey: reason.id)
            // Also if it had ended already: iOS and the work itself can end it at the same time, and
            // the later one waits as well for what the first has cut.
            return state.isInBackground ? Self.cutWithoutLeave(in: &state) : []
        }
        Self.cancelAndSettle(cut, because: "reason-ended")
    }

    /// Returns when a request refused because iOS had called time may be asked for again: at once
    /// if a reason runs or the app is in front by now, or if the caller is cancelled.
    func untilAllowedAgain() async {
        let id = self.state.withLockUnchecked { state in
            state.lastID &+= 1
            return state.lastID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isWaiting = self.state.withLockUnchecked { state in
                    guard state.isInBackground, state.reasons.isEmpty, !Task.isCancelled else { return false }
                    state.waiting[id] = continuation
                    return true
                }
                if !isWaiting { continuation.resume() }
            }
        } onCancel: {
            self.state.withLockUnchecked { $0.waiting.removeValue(forKey: id) }?.resume()
        }
    }

    private static func takeWaiting(from state: inout State) -> [CheckedContinuation<Void, Never>] {
        defer { state.waiting = [:] }
        return Array(state.waiting.values)
    }

    // MARK: Ending requests

    /// Those that have neither time nor a reason.
    private static func cutWithoutLeave(in state: inout State) -> [URLSessionTask] {
        guard state.reasons.isEmpty else { return [] }
        return self.cut(in: &state) { !$0.hasTime }
    }

    /// Refuses what hasn't started, and hands over what is running to be cancelled.
    private static func cut(in state: inout State, where isIncluded: (Entry) -> Bool) -> [URLSessionTask] {
        let ids = state.entries.filter { isIncluded($0.value) }.keys
        for id in ids where state.entries[id]?.task == nil || state.entries[id]?.isDone == false { state.entries[id]?.isCut = true }
        return ids.compactMap { id in state.entries[id].flatMap { $0.isDone ? nil : $0.task } }
    }

    private static func cancel(_ tasks: [URLSessionTask], because reason: StaticString) {
        guard !tasks.isEmpty else { return }
        loopbackGuardLog.notice("loopback requests ended: \(reason, privacy: .public) count=\(tasks.count, privacy: .public)")
        for task in tasks { task.cancel() }
    }

    /// They end on a queue of their session's own, so this thread may be held for a moment.
    private static func cancelAndSettle(_ tasks: [URLSessionTask], because reason: StaticString) {
        self.cancel(tasks, because: reason)
        let deadline = ContinuousClock.now + self.endLimit
        while tasks.contains(where: { $0.state != .completed }) {
            guard ContinuousClock.now < deadline else {
                loopbackGuardLog.notice("loopback requests were still ending when time ran out")
                return
            }
            usleep(2_000)
        }
    }

    static func log(_ note: Note) {
        switch note {
        case .timeCalled(let hasReason):
            loopbackGuardLog.notice("background time called, reason=\(hasReason, privacy: .public)")
        case .openOnReturn(let count):
            loopbackGuardLog.notice("loopback requests still open on return: count=\(count, privacy: .public)")
        }
    }

    /// Waits also in a task that has been cancelled, where a plain sleep would return at once.
    private static func pause() async {
        await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value
    }

    // MARK: Requests

    /// Leave for one request. It holds background time until its task has ended.
    final class Pass: Sendable {
        fileprivate let id: UInt64
        fileprivate let link: Link
        let owner: LoopbackGuard
        private let state = OSAllocatedUnfairLock(initialState: (isCut: false, isCancelled: false))

        fileprivate init(id: UInt64, link: Link, owner: LoopbackGuard) {
            self.id = id
            self.link = link
            self.owner = owner
        }

        deinit { self.end() }

        /// The task has ended, or there will be none. Nothing starts with this pass afterwards.
        func end() {
            if self.owner.end(self.id, cancels: false) { self.state.withLock { $0.isCut = true } }
        }

        /// The caller gives up. A task that has started is cancelled, and stays accounted for until
        /// it has ended. One that hasn't never does, however close to it this comes.
        func cancel() {
            self.state.withLock { $0.isCancelled = true }
            _ = self.owner.end(self.id, cancels: true)
        }

        /// Why `start` made nothing.
        var refusal: URLError { self.state.withLock { $0.isCancelled } ? URLError(.cancelled) : self.owner.refusalNow }

        /// What the caller is told. A request the guard cut is a lost connection: what became of
        /// it isn't known. One the caller cancelled is still that.
        func outcome(of error: any Error) -> any Error {
            self.end()
            guard self.state.withLock({ $0.isCut && !$0.isCancelled }), (error as? URLError)?.code == .cancelled else { return error }
            return URLError(.networkConnectionLost)
        }
    }

    /// Throws if the app can't be shown to hold the port `url` names. It is for the bridge that is
    /// there now. One that comes later, on the same port or not, gets none of its requests.
    func pass(for url: URL?) async throws -> Pass {
        guard let url, url.host == "127.0.0.1", let port = url.port else { throw URLError(.badURL) }
        guard let link = self.link(at: port) else { throw Self.refusal }
        // It asks also while a reason runs. It would need the time the moment that ends.
        let hold = await self.time.hold(timeCalled: { [weak self] in self?.timeCalled() ?? false })
        guard self.mayRun(on: hold), await self.isHeld(link), self.mayRun(on: hold) else {
            hold?.end()
            throw self.refusalNow
        }
        let id = self.state.withLockUnchecked { state in
            state.lastID &+= 1
            state.entries[state.lastID] = Entry(link: link, hold: hold)
            return state.lastID
        }
        return Pass(id: id, link: link, owner: self)
    }

    static let refusal = URLError(.cannotConnectToHost)
    /// The same to every caller but those that wait for `untilAllowedAgain`.
    private static let calledRefusal = URLError(.cannotConnectToHost, userInfo: ["LoopbackTimeCalled": true])

    /// Refused because iOS had called time and nothing else kept the app running.
    static func isBecauseTimeWasCalled(_ error: any Error) -> Bool {
        (error as? URLError)?.userInfo["LoopbackTimeCalled"] as? Bool == true
    }

    /// For a caller who only learns that nobody has answered. Throws if a request would be refused
    /// now because iOS has called time.
    func checkTimeCalled() throws {
        let refusal = self.refusalNow
        if Self.isBecauseTimeWasCalled(refusal) { throw refusal }
    }

    private var refusalNow: URLError {
        let isWithoutReason = self.state.withLockUnchecked { $0.isInBackground && $0.reasons.isEmpty }
        return isWithoutReason && self.time.isCalled ? Self.calledRefusal : Self.refusal
    }

    private func mayRun(on hold: LoopbackBackgroundTime.Hold?) -> Bool {
        hold?.isValid == true || self.state.withLockUnchecked { !$0.reasons.isEmpty }
    }

    /// Makes the task and starts it in one step, so nothing can change in between. Nil, with
    /// nothing made, if the port is no longer known to be ours, if it has neither time nor a reason
    /// any more, or if the caller has given up.
    func start<T: URLSessionTask>(_ request: URLRequest, with pass: Pass, make: (URLRequest) -> T) -> T? {
        self.state.withLockUnchecked { state in
            guard request.url?.host == "127.0.0.1", request.url?.port == pass.link.port,
                  let entry = state.entries[pass.id], !entry.isOver, !entry.isCut, entry.task == nil,
                  entry.hasTime || !state.reasons.isEmpty,
                  self.isKnown(pass.link, in: state) else { return nil }
            var request = request
            request.setValue(pass.link.key.cookieHeaderValue, forHTTPHeaderField: "Cookie")
            // The cookie jar can never replace the header.
            request.httpShouldHandleCookies = false
            let task = make(request)
            state.entries[pass.id]?.task = task
            task.resume()
            return task
        }
    }

    /// Lets no task start for it from here on. It is forgotten once its task has ended, which it
    /// may not have yet if the caller gave up. True if the guard cut it.
    private func end(_ id: UInt64, cancels: Bool) -> Bool {
        let found = self.state.withLockUnchecked { state -> (entry: Entry, isDone: Bool)? in
            guard let entry = state.entries[id] else { return nil }
            let isDone = entry.isDone
            state.entries[id]?.isOver = true
            if isDone { state.entries[id] = nil }
            return (entry, isDone)
        }
        guard let (entry, isDone) = found else { return false }
        if cancels { entry.task?.cancel() }
        if isDone {
            entry.hold?.end()
        } else if !entry.isOver, let task = entry.task {
            Task.detached(priority: .utility) {
                while task.state != .completed { try? await Task.sleep(for: .milliseconds(5)) }
                self.state.withLockUnchecked { $0.entries[id] = nil }
                entry.hold?.end()
            }
        }
        return entry.isCut
    }

    /// What keeps the app running now, one entry for each.
    var reasons: [Work] { self.state.withLockUnchecked { Array($0.reasons.values) } }
    /// How many requests the guard still answers for.
    var count: Int { self.state.withLockUnchecked { $0.entries.count } }
    /// How many of them may still be sending.
    var running: Int { self.state.withLockUnchecked { state in state.entries.values.count { !$0.isDone } } }

    private func isKnown(_ link: Link, in state: State) -> Bool {
        if self.allowsAnyPort { return true }
        guard state.link == link, let seen = state.seen, seen.link == link, seen.trip == state.trips else { return false }
        return !state.isInBackground || seen.at.duration(to: .now) < Self.backgroundLife
    }

    private func link(at port: Int) -> Link? {
        if self.allowsAnyPort, let key = LoopbackCapability.standIn { return Link(port: port, id: 0, key: key) }
        return self.state.withLockUnchecked { $0.link }.flatMap { $0.port == port ? $0 : nil }
    }

    /// Whether the app is currently known to hold `port`, sharing `backgroundLife` and
    /// `appMoved`/`timeCalled` invalidation with `pass(for:)` and `send(_:in:)`.
    func confirmPortHeld(_ port: Int) async -> Bool {
        guard let link = self.link(at: port) else { return false }
        return await self.isHeld(link)
    }

    /// Whether the app has been seen to hold the port of this very bridge. Requests that ask
    /// together share one look.
    private func isHeld(_ link: Link) async -> Bool {
        if self.allowsAnyPort { return true }
        for _ in 0..<3 {
            let (isCurrent, isKnown) = self.state.withLockUnchecked { ($0.link == link, self.isKnown(link, in: $0)) }
            guard isCurrent else { return false }
            if isKnown { return true }
            guard await self.look(at: link) else { return false }
        }
        return false
    }

    private func look(at link: Link) async -> Bool {
        let task = self.state.withLockUnchecked { state in
            let trip = state.trips
            if let looking = state.looking, looking.link == link, looking.trip == trip { return looking.task }
            state.lastID &+= 1
            let id = state.lastID
            let task = Task.detached(priority: .userInitiated) { [self] in
                var began = ContinuousClock.now
                var isOurs = await self.isOurs(link.port)
                // A busy device can miss a listener that is still there, so only a second miss is a no.
                if !isOurs {
                    began = .now
                    isOurs = await self.isOurs(link.port)
                }
                self.state.withLockUnchecked { state in
                    // Another look may have begun since. This one speaks only for itself.
                    if state.looking?.id == id { state.looking = nil }
                    // An answer from before the app last left or came back says nothing about now.
                    // Neither does one that took so long that the app may have been suspended.
                    guard isOurs, state.link == link, state.trips == trip,
                          began.duration(to: .now) < Self.backgroundLife else { return }
                    state.seen = (link, trip, began)
                }
                if !isOurs { loopbackGuardLog.notice("loopback port is not held") }
                return isOurs
            }
            state.looking = Look(id: id, link: link, trip: trip, task: task)
            return task
        }
        return await task.value
    }
}

nonisolated extension LoopbackCapability {
    /// For a port that no bridge of the app's has bound, which only tests have. Nil in any other run.
    static let standIn: LoopbackCapability? = SolstoneSwiftApp.isUnitTest || SolstoneSwiftApp.isIntegrationMode ? .fresh() : nil

    /// The app's own bridge turned the request away. That says nothing about the pairing.
    static func isRefused(_ response: HTTPURLResponse) -> Bool {
        response.statusCode == 403 && response.value(forHTTPHeaderField: "X-SPL-Loopback-Refused") != nil
    }
}
