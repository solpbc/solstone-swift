// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation

@MainActor
final class MockObserverLiveActivity: ObserverLiveActivitying {
    var startDelay: Duration?
    var startCalls: [(ObserverMode, UUID, Date)] = []
    var endCalls: [(sessionID: UUID, reason: ObserverActivityEndReason)] = []
    var recoverCalls: [(UUID, String?)] = []
    var endAllCallCount = 0
    var onEndCall: (() async -> Void)?

    func start(mode: ObserverMode, sessionID: UUID, startedAt: Date) async {
        self.startCalls.append((mode, sessionID, startedAt))
        if let startDelay {
            try? await Task.sleep(for: startDelay)
        }
    }

    func recover(sessionID: UUID, warningID: String?, stillActive: () -> Bool) async {
        if stillActive() { self.recoverCalls.append((sessionID, warningID)) }
    }

    func end(sessionID: UUID, reason: ObserverActivityEndReason) async {
        self.endCalls.append((sessionID: sessionID, reason: reason))
        await self.onEndCall?()
    }

    func endAll() async {
        self.endAllCallCount += 1
    }
}
