// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit
import os

/// Background time shared by the app's running loopback requests, so that the app always gets to
/// run before iOS suspends it with a request unanswered. With none running it holds none.
nonisolated final class LoopbackBackgroundTime: Sendable {
    struct System: Sendable {
        /// Nil if iOS gives none.
        let begin: @MainActor @Sendable (_ timeCalled: @escaping @MainActor @Sendable () -> Void) -> Int?
        let end: @MainActor @Sendable (Int) -> Void

        static let ios = System(
            begin: { timeCalled in
                let id = UIApplication.shared.beginBackgroundTask(withName: "loopback-requests") {
                    MainActor.assumeIsolated { timeCalled() }
                }
                return id == .invalid ? nil : id.rawValue
            },
            end: { UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: $0)) }
        )
    }

    private struct State {
        var id: Int?
        /// Which stretch of time a hold belongs to, so a late one can't end the next.
        var stretch: UInt64 = 0
        var holds = 0
        var isCalled = false
    }

    private let system: System
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(system: System = .ios) { self.system = system }

    /// Nil if iOS gives none, or has called time on what is held. `timeCalled` ends the requests.
    /// It runs inside iOS's own call, and the time is given back before that returns, because
    /// nothing after it is sure to run.
    func hold(timeCalled: @escaping @MainActor @Sendable () -> Void) async -> Hold? {
        if let hold = self.join() { return hold }
        return await self.begin(timeCalled: timeCalled)
    }

    private func join() -> Hold? {
        self.state.withLock { state in
            guard state.id != nil, !state.isCalled else { return nil }
            state.holds += 1
            return Hold(stretch: state.stretch, owner: self)
        }
    }

    @MainActor
    private func begin(timeCalled: @escaping @MainActor @Sendable () -> Void) -> Hold? {
        // Another request may have begun it while this one waited for the main actor.
        if let hold = self.join() { return hold }
        guard !self.state.withLock({ $0.isCalled }) else { return nil }
        let stretch = self.state.withLock { state in
            state.stretch &+= 1
            return state.stretch
        }
        let id = self.system.begin { [self] in
            // A call that comes late is about time already given back, and never about the next.
            guard self.state.withLock({ state in
                guard state.stretch == stretch, state.id != nil, !state.isCalled else { return false }
                state.isCalled = true
                return true
            }) else { return }
            timeCalled()
            self.giveBack(stretch)
        }
        guard let id else { return nil }
        return self.state.withLock { state in
            state.id = id
            state.holds = 1
            return Hold(stretch: stretch, owner: self)
        }
    }

    private func isRunning(_ stretch: UInt64) -> Bool {
        self.state.withLock { $0.stretch == stretch && $0.id != nil && !$0.isCalled }
    }

    private func release(_ stretch: UInt64) {
        let isLast = self.state.withLock { state in
            guard state.stretch == stretch, state.id != nil else { return false }
            state.holds -= 1
            return state.holds == 0 && !state.isCalled
        }
        if isLast { Task { @MainActor in self.giveBack(stretch) } }
    }

    @MainActor
    private func giveBack(_ stretch: UInt64) {
        let id: Int? = self.state.withLock { state in
            // A request may have joined since the last one ended.
            guard state.stretch == stretch, state.holds == 0 || state.isCalled else { return nil }
            defer { state.id = nil; state.holds = 0; state.isCalled = false }
            return state.id
        }
        if let id { self.system.end(id) }
    }

    /// One request's share, given back once.
    final class Hold: Sendable {
        private let stretch: UInt64
        private let owner: LoopbackBackgroundTime
        private let isEnded = OSAllocatedUnfairLock(initialState: false)

        fileprivate init(stretch: UInt64, owner: LoopbackBackgroundTime) {
            self.stretch = stretch
            self.owner = owner
        }

        deinit { self.end() }

        /// False from the moment iOS calls time.
        var isValid: Bool { !self.isEnded.withLock { $0 } && self.owner.isRunning(self.stretch) }

        func end() {
            guard self.isEnded.withLock({ ended in defer { ended = true }; return !ended }) else { return }
            self.owner.release(self.stretch)
        }
    }
}
