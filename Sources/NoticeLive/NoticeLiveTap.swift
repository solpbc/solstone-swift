// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneMobile
import os

nonisolated enum NoticeLiveTap {
    /// The payload is ignored. Only an identifier this app stored for the current scope resolves.
    static func resolve(
        requestIdentifier: String,
        userInfo: [AnyHashable: Any],
        book: NoticeEngine.NoticeBook,
        pairingScope: String,
        journalGeneration: String
    ) -> String? {
        _ = userInfo
        guard !pairingScope.isEmpty,
              book.pairingScope == pairingScope,
              book.generation == journalGeneration
        else { return nil }
        for (id, entry) in book.entries where entry.osID == requestIdentifier {
            if NoticeLiveID.isNotice(id) {
                return id
            }
        }
        return nil
    }
}

nonisolated final class NoticeLiveOpening: Sendable {
    private struct State: Sendable {
        var pairingScope: String
        var journal: String
        var heldIdentifier: String?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let store: any NoticeLiveStoring
    private let opener: @Sendable (String) -> Void

    init(
        store: any NoticeLiveStoring,
        pairingScope: String,
        journal: String,
        opener: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.state = OSAllocatedUnfairLock(
            initialState: State(pairingScope: pairingScope, journal: journal, heldIdentifier: nil)
        )
        self.opener = opener
    }

    /// Retains a local tap while the store cannot be read. Returns true when this tap is ours,
    /// including a hold. A forged payload field is never the notice id.
    /// Store IPC and `opener` invocation always execute outside the lock.
    @discardableResult
    func retain(identifier: String, userInfo: [AnyHashable: Any]) -> Bool {
        guard NoticeLiveID.isLocalIdentifier(identifier) else { return false }
        switch self.store.load() {
        case .unreadable:
            self.state.withLock { state in
                if state.heldIdentifier != identifier {
                    state.heldIdentifier = identifier
                }
            }
            return true
        case .readable(let book):
            let (scope, journal): (String, String) = self.state.withLock { state in
                if state.pairingScope.isEmpty {
                    state.pairingScope = book.pairingScope
                    state.journal = book.generation
                } else if state.pairingScope == book.pairingScope, state.journal.isEmpty {
                    state.journal = book.generation
                }
                state.heldIdentifier = nil
                return (state.pairingScope, state.journal)
            }
            guard let resolvedID = NoticeLiveTap.resolve(
                requestIdentifier: identifier,
                userInfo: userInfo,
                book: book,
                pairingScope: scope,
                journalGeneration: journal
            ) else { return false }
            self.opener(resolvedID)
            return true
        }
    }

    func noteScope(pairingScope: String, journal: String) {
        self.state.withLock { state in
            let pairingChanged = !state.pairingScope.isEmpty && pairingScope != state.pairingScope
            let journalChanged = !state.journal.isEmpty && !journal.isEmpty && journal != state.journal
            if !pairingScope.isEmpty {
                state.pairingScope = pairingScope
            }
            if !journal.isEmpty || pairingChanged {
                state.journal = journal
            }
            if pairingChanged || journalChanged {
                state.heldIdentifier = nil
            }
        }
    }

    func discardPendingTap() {
        self.state.withLock { $0.heldIdentifier = nil }
    }

    func resetForUnpair() {
        self.state.withLock { state in
            state.pairingScope = ""
            state.journal = ""
            state.heldIdentifier = nil
        }
    }

    func storeBecameReadable() {
        let identifier = self.state.withLock { $0.heldIdentifier }
        guard let identifier else { return }
        _ = self.retain(identifier: identifier, userInfo: [:])
    }
}
