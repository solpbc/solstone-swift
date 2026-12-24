// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import UIKit

/// Holds background time from the moment the app leaves the front until nothing a journal page
/// asked for is still waiting for the loopback port. iOS may take that port from a suspended app,
/// and whoever gets it next would be sent what is left.
@MainActor
final class JournalPageBackgroundTime {
    struct System {
        /// Nil if iOS gives none.
        let begin: @MainActor (_ timeCalled: @escaping @MainActor () -> Void) -> Int?
        let end: @MainActor (Int) -> Void

        static let ios = System(
            begin: { timeCalled in
                let id = UIApplication.shared.beginBackgroundTask(withName: "journal-page-block") {
                    MainActor.assumeIsolated { timeCalled() }
                }
                return id == .invalid ? nil : id.rawValue
            },
            end: { UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: $0)) }
        )
    }

    /// One trip to the background.
    private final class Stay {
        var id: Int?
        var isOver = false
        /// Nothing is waiting for the port any more.
        var isQuiet = false
        /// How many are about to disconnect, or doing it.
        var disconnects = 0
    }

    static let shared = JournalPageBackgroundTime(fence: .shared)

    private let fence: JournalPageFence
    private let system: System
    private var stay: Stay?
    private var blocking: Task<Void, Never>?

    init(fence: JournalPageFence, system: System = .ios) {
        self.fence = fence
        self.system = system
    }

    /// Blocks the pages, which first get a moment to save, and their saves a moment to be answered.
    /// It asks for time once. iOS gives no more to an app that asks again.
    func appLeft() {
        let closing = self.fence.beginClosing()
        let stay = Stay()
        self.stay = stay
        self.blocking = nil
        stay.id = self.system.begin { [fence] in
            // All of it here: once this returns, nothing else is sure to run. A later trip has a
            // call of its own, even if the pages were never opened in between.
            stay.isOver = true
            if self.stay === stay { fence.endInTime(during: closing) }
            self.giveBack(stay)
        }
        // Without background time the app can be suspended at any moment.
        guard stay.id != nil else {
            stay.isOver = true
            return self.fence.endInTime(during: closing)
        }
        let blocking = Task { await self.fence.block(during: closing, afterHiding: true) }
        self.blocking = blocking
        Task {
            await blocking.value
            await self.fence.waitUntilNothingWaits(during: closing)
            stay.isQuiet = true
            if stay.disconnects == 0 { self.giveBack(stay) }
        }
    }

    /// Disconnects once the pages have had their moment. The time is held until that is done too:
    /// an app suspended in the middle of it still has its old session when it comes back.
    func disconnectAfterPages(_ disconnect: @MainActor () async -> Void) async {
        guard let stay = self.stay, !stay.isOver else { return await disconnect() }
        stay.disconnects += 1
        await self.blocking?.value
        await disconnect()
        stay.disconnects -= 1
        if stay.isQuiet, stay.disconnects == 0 { self.giveBack(stay) }
    }

    private func giveBack(_ stay: Stay) {
        guard let id = stay.id else { return }
        stay.id = nil
        stay.isOver = true
        self.system.end(id)
    }
}
