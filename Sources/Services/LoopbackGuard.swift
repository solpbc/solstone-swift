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
nonisolated final class LoopbackGuard: @unchecked Sendable {
    static let shared = LoopbackGuard()

    /// The bridge a port belongs to. A port can be bound again by a later one.
    struct Link: Equatable, Sendable {
        let port: Int
        fileprivate let id: UInt64
        fileprivate let key: LoopbackCapability

        static func == (one: Link, other: Link) -> Bool { one.id == other.id && one.port == other.port }
    }

    private struct Look {
        let id: UInt64
        let link: Link
        let trip: UInt64
        let task: Task<Bool, Never>
    }

    private struct Entry {
        let link: Link
        let hold: LoopbackBackgroundTime.Hold
        var task: URLSessionTask?
        var isCut = false
        /// Cancelled or ended. No task may start for it any more.
        var isOver = false

        /// Nothing more can be sent for it.
        var isDone: Bool { self.task.map { $0.state == .completed } ?? true }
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
    }

    /// In the background the app can be suspended again at any moment, so an answer is soon old.
    private static let backgroundLife: Duration = .seconds(1)
    /// The longest it waits for what it cancelled to end when iOS is about to suspend the app.
    private static let endLimit: Duration = .milliseconds(500)

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let isOurs: @Sendable (Int) async -> Bool
    private let time: LoopbackBackgroundTime
    private let allowsAnyPort: Bool

    /// Tests answer on ports the app never bound, some of them from another process. Both of these
    /// are always false in a release build.
    init(
        isOurs: @escaping @Sendable (Int) async -> Bool = { await LoopbackPort.isServedByThisApp($0) },
        time: LoopbackBackgroundTime = LoopbackBackgroundTime(),
        allowsAnyPort: Bool = SolstoneSwiftApp.isUnitTest || SolstoneSwiftApp.isIntegrationMode
    ) {
        self.isOurs = isOurs
        self.time = time
        self.allowsAnyPort = allowsAnyPort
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
        let cut = self.cancelAll(because: "bridge-stopping") { $0 == link }
        // The caller keeps the port until they have ended.
        while cut.contains(where: { $0.state != .completed }) { await Self.pause() }
    }

    func appMoved(toBackground isInBackground: Bool) {
        self.state.withLockUnchecked { state in
            guard state.isInBackground != isInBackground else { return }
            state.isInBackground = isInBackground
            state.trips &+= 1
        }
    }

    /// iOS is about to suspend the app. The bridge stays, and the next request looks again.
    /// All of it is done when this returns, which is before iOS can.
    @MainActor
    private func timeCalled() {
        self.state.withLockUnchecked { state in
            state.seen = nil
            state.trips &+= 1
        }
        let cut = self.cancelAll(because: "time-called") { _ in true }
        // They end on a queue of their session's own, so this thread may be held for a moment.
        let deadline = ContinuousClock.now + Self.endLimit
        while cut.contains(where: { $0.state != .completed }) {
            guard ContinuousClock.now < deadline else {
                loopbackGuardLog.notice("loopback requests were still ending when time ran out")
                return
            }
            usleep(2_000)
        }
    }

    /// Cancels what is running and refuses what hasn't started.
    private func cancelAll(because reason: StaticString, where isIncluded: (Link) -> Bool) -> [URLSessionTask] {
        let cut = self.state.withLockUnchecked { state in
            let ids = state.entries.filter { isIncluded($0.value.link) && !$0.value.isDone }.keys
            for id in ids { state.entries[id]?.isCut = true }
            return ids.compactMap { state.entries[$0]?.task }
        }
        guard !cut.isEmpty else { return [] }
        loopbackGuardLog.notice("loopback requests ended: \(reason, privacy: .public) count=\(cut.count, privacy: .public)")
        for task in cut { task.cancel() }
        return cut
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
        var refusal: URLError { self.state.withLock { $0.isCancelled } ? URLError(.cancelled) : LoopbackGuard.refusal }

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
        guard let hold = await self.time.hold(timeCalled: { [weak self] in self?.timeCalled() }) else { throw Self.refusal }
        guard await self.isHeld(link), hold.isValid else {
            hold.end()
            throw Self.refusal
        }
        let id = self.state.withLockUnchecked { state in
            state.lastID &+= 1
            state.entries[state.lastID] = Entry(link: link, hold: hold)
            return state.lastID
        }
        return Pass(id: id, link: link, owner: self)
    }

    static let refusal = URLError(.cannotConnectToHost)

    /// Makes the task and starts it in one step, so nothing can change in between. Nil, with
    /// nothing made, if the port is no longer known to be ours, if iOS has called time, or if the
    /// caller has given up.
    func start<T: URLSessionTask>(_ request: URLRequest, with pass: Pass, make: (URLRequest) -> T) -> T? {
        self.state.withLockUnchecked { state in
            guard request.url?.host == "127.0.0.1", request.url?.port == pass.link.port,
                  let entry = state.entries[pass.id], !entry.isOver, entry.task == nil, entry.hold.isValid,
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
            entry.hold.end()
        } else if !entry.isOver, let task = entry.task {
            Task.detached(priority: .utility) {
                while task.state != .completed { try? await Task.sleep(for: .milliseconds(5)) }
                self.state.withLockUnchecked { $0.entries[id] = nil }
                entry.hold.end()
            }
        }
        return entry.isCut
    }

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
