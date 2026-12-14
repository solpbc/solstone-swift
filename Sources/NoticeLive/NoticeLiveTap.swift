// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum NoticeLiveTap {
    /// The payload is ignored. Only an identifier this app stored for the current scope resolves.
    static func resolve(
        requestIdentifier: String,
        userInfo: [AnyHashable: Any],
        blob: NoticeLiveBlob,
        pairingGeneration: UInt64,
        journalGeneration: String
    ) -> String? {
        _ = userInfo
        guard let reference = blob.references.first(where: { $0.osIdentifier == requestIdentifier }) else {
            return nil
        }
        guard reference.pairingGeneration == pairingGeneration,
              reference.journalGeneration == journalGeneration,
              NoticeLiveID.isNotice(reference.id)
        else { return nil }
        return reference.id
    }
}

nonisolated final class NoticeLiveOpening: @unchecked Sendable {
    private let lock = NSLock()
    private let store: any NoticeLiveStoring
    private let opener: @Sendable (String) -> Void
    private var pairing: UInt64
    private var journal: String
    private var heldIdentifier: String?

    init(store: any NoticeLiveStoring, pairing: UInt64, journal: String, opener: @escaping @Sendable (String) -> Void) {
        self.store = store
        self.pairing = pairing
        self.journal = journal
        self.opener = opener
    }

    /// Retains a local tap while the store cannot be read. Returns true when this tap is ours,
    /// including a hold. A forged payload field is never the notice id.
    @discardableResult
    func retain(identifier: String, userInfo: [AnyHashable: Any]) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard NoticeLiveID.isLocalIdentifier(identifier) else { return false }
        switch self.store.load() {
        case .unreadable:
            if self.heldIdentifier != identifier {
                self.heldIdentifier = identifier
            }
            return true
        case .readable(let blob):
            if self.pairing == 0 {
                self.pairing = blob.pairingGeneration
                self.journal = blob.journalGeneration
            } else if self.pairing == blob.pairingGeneration, self.journal.isEmpty {
                self.journal = blob.journalGeneration
            }
            return self.openIfResolved(identifier: identifier, userInfo: userInfo, blob: blob)
        }
    }

    func noteScope(pairing: UInt64, journal: String) {
        self.lock.lock()
        defer { self.lock.unlock() }
        let pairingChanged = self.pairing != 0 && pairing != self.pairing
        let journalChanged = !self.journal.isEmpty && journal != self.journal
        self.pairing = pairing
        self.journal = journal
        if pairingChanged || journalChanged {
            self.heldIdentifier = nil
        }
    }

    func storeBecameReadable() {
        self.lock.lock()
        let identifier = self.heldIdentifier
        self.lock.unlock()
        guard let identifier else { return }
        _ = self.retain(identifier: identifier, userInfo: [:])
    }

    private func openIfResolved(identifier: String, userInfo: [AnyHashable: Any], blob: NoticeLiveBlob) -> Bool {
        guard let id = NoticeLiveTap.resolve(
            requestIdentifier: identifier,
            userInfo: userInfo,
            blob: blob,
            pairingGeneration: self.pairing,
            journalGeneration: self.journal
        ) else {
            self.heldIdentifier = nil
            return false
        }
        self.heldIdentifier = nil
        let opener = self.opener
        self.lock.unlock()
        opener(id)
        self.lock.lock()
        return true
    }
}
