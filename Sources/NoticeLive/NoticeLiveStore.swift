// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Security

nonisolated struct NoticeLiveReference: Equatable, Sendable, Codable {
    var pairingGeneration: UInt64
    var journalGeneration: String
    var id: String
    var feedRevision: UInt64
    var settled: Bool
    var wasRead: Bool
    var osIdentifier: String
}

nonisolated struct NoticeLiveBlob: Equatable, Sendable, Codable {
    var pairingGeneration: UInt64
    var journalGeneration: String
    var feedRevision: UInt64
    var references: [NoticeLiveReference]

    static func empty(pairing: UInt64) -> Self {
        Self(pairingGeneration: pairing, journalGeneration: "", feedRevision: 0, references: [])
    }

    func reference(id: String, pairing: UInt64, journal: String) -> NoticeLiveReference? {
        self.references.first {
            $0.id == id && $0.pairingGeneration == pairing && $0.journalGeneration == journal
        }
    }
}

nonisolated enum NoticeLiveLoad: Equatable, Sendable {
    case readable(NoticeLiveBlob)
    case unreadable
}

nonisolated enum NoticeLiveSave: Equatable, Sendable {
    case saved(evicted: [String])
    case failed
}

nonisolated protocol NoticeLiveStoring: Sendable {
    func load() -> NoticeLiveLoad
    func save(_ blob: NoticeLiveBlob) -> NoticeLiveSave
    func token() -> UInt64
}

nonisolated enum NoticeLiveCodec {
    static let cap = 64

    /// Oldest non-outstanding settled references go first. An outstanding reference
    /// (`!osIdentifier.isEmpty`) is evicted only when every remaining reference is
    /// outstanding, and its OS identifier is returned for removal.
    static func limit(_ blob: NoticeLiveBlob) -> (NoticeLiveBlob, [String]) {
        var blob = blob
        var evicted: [String] = []
        while blob.references.count > self.cap {
            let index = blob.references.firstIndex { $0.settled && $0.osIdentifier.isEmpty }
                ?? blob.references.firstIndex { $0.osIdentifier.isEmpty }
                ?? blob.references.startIndex
            let removed = blob.references.remove(at: index)
            if !removed.osIdentifier.isEmpty {
                evicted.append(removed.osIdentifier)
            }
        }
        return (blob, evicted)
    }

    static func encode(_ blob: NoticeLiveBlob) throws -> Data {
        try JSONEncoder().encode(blob)
    }

    static func decode(_ data: Data) throws -> NoticeLiveBlob {
        try JSONDecoder().decode(NoticeLiveBlob.self, from: data)
    }
}

nonisolated final class NoticeLiveMemoryStore: NoticeLiveStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var loadResult: NoticeLiveLoad
    private var revision: UInt64 = 0
    private var failSaves = false
    private(set) var saves: [NoticeLiveBlob] = []

    init(load: NoticeLiveLoad) {
        self.loadResult = load
    }

    func load() -> NoticeLiveLoad {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.loadResult
    }

    func save(_ blob: NoticeLiveBlob) -> NoticeLiveSave {
        self.lock.lock()
        defer { self.lock.unlock() }
        if self.failSaves { return .failed }
        let (capped, evicted) = NoticeLiveCodec.limit(blob)
        self.loadResult = .readable(capped)
        self.saves.append(capped)
        self.revision &+= 1
        return .saved(evicted: evicted)
    }

    func token() -> UInt64 {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.revision
    }

    func setUnreadable() {
        self.setLoad(.unreadable)
    }

    func setLoad(_ load: NoticeLiveLoad) {
        self.lock.lock()
        self.loadResult = load
        self.lock.unlock()
    }

    func setFailSaves(_ fail: Bool) {
        self.lock.lock()
        self.failSaves = fail
        self.lock.unlock()
    }
}

nonisolated enum NoticeLiveKeychain {
    static let service = "app.solstone.notice-live"
    static let account = "notice-references"

    static func matchQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    static func addQuery(data: Data) -> [String: Any] {
        var query = Self.matchQuery()
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecValueData as String] = data
        return query
    }
}

nonisolated final class NoticeLiveKeychainStore: NoticeLiveStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let seam: PushKeyStore.SecItemSeam
    private var revision: UInt64 = 0

    init(seam: PushKeyStore.SecItemSeam = .live) {
        self.seam = seam
    }

    func load() -> NoticeLiveLoad {
        self.lock.lock()
        defer { self.lock.unlock() }
        var query = NoticeLiveKeychain.matchQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = self.seam.copyItem(query)
        if status == errSecInteractionNotAllowed { return .unreadable }
        if status == errSecItemNotFound { return .readable(.empty(pairing: 0)) }
        guard status == errSecSuccess else { return .unreadable }
        guard let data, let blob = try? NoticeLiveCodec.decode(data) else {
            return .readable(.empty(pairing: 0))
        }
        return .readable(blob)
    }

    /// Updates the existing item in place when present, and adds only on `errSecItemNotFound`.
    /// Never deletes before writing, so a failed write preserves the previous durable blob.
    func save(_ blob: NoticeLiveBlob) -> NoticeLiveSave {
        self.lock.lock()
        defer { self.lock.unlock() }
        let (capped, evicted) = NoticeLiveCodec.limit(blob)
        guard let data = try? NoticeLiveCodec.encode(capped) else { return .failed }
        let match = NoticeLiveKeychain.matchQuery()
        if let update = self.seam.updateItem {
            let status = update(match, [kSecValueData as String: data])
            switch status {
            case errSecSuccess:
                self.revision &+= 1
                return .saved(evicted: evicted)
            case errSecItemNotFound:
                break
            default:
                return .failed
            }
        }
        let addStatus = self.seam.addItem(NoticeLiveKeychain.addQuery(data: data))
        guard addStatus == errSecSuccess else { return .failed }
        self.revision &+= 1
        return .saved(evicted: evicted)
    }

    func token() -> UInt64 {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.revision
    }
}
