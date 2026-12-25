// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneSPL
@testable import solstone_swift

extension LoopbackCapability {
    /// What the app sends to the made-up ports of these tests.
    nonisolated static var process: LoopbackCapability { self.standIn ?? .fresh() }
}

extension LoopbackGuard {
    nonisolated func bound(port: Int) -> Link { self.bound(port: port, key: .process) }
}

extension JournalPageFence {
    @discardableResult
    func bound(port: Int, endLink: @escaping @Sendable () -> Bool) -> JournalBoundPort {
        let bridge = JournalBoundPort(port: port, journal: "made-up", key: .process, endLink: endLink)
        self.bound(bridge)
        return bridge
    }
}
