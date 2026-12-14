// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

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

nonisolated protocol NoticeLiveStoring: Sendable {
    func load() -> NoticeLiveLoad
    func save(_ blob: NoticeLiveBlob) -> [String]
    func token() -> UInt64
}

nonisolated enum NoticeLiveCodec {
    static let cap = 64

    /// Oldest settled references go first. An outstanding reference is evicted only when
    /// every remaining reference is outstanding, and its OS identifier is returned for removal.
    static func limit(_ blob: NoticeLiveBlob) -> (NoticeLiveBlob, [String]) {
        var blob = blob
        var evicted: [String] = []
        while blob.references.count > self.cap {
            let index = blob.references.firstIndex { $0.settled } ?? blob.references.startIndex
            let removed = blob.references.remove(at: index)
            if !removed.settled, !removed.osIdentifier.isEmpty {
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
    private(set) var saves: [NoticeLiveBlob] = []

    init(load: NoticeLiveLoad) {
        self.loadResult = load
    }

    func load() -> NoticeLiveLoad {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.loadResult
    }

    func save(_ blob: NoticeLiveBlob) -> [String] {
        self.lock.lock()
        defer { self.lock.unlock() }
        let (capped, evicted) = NoticeLiveCodec.limit(blob)
        self.loadResult = .readable(capped)
        self.saves.append(capped)
        self.revision &+= 1
        return evicted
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
}

nonisolated enum NoticeLiveKeychain {
    static let service = "app.solstone.notice-live"
    static let account = "notice-references"

    static func addQuery(data: Data) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecValueData as String: data,
        ]
    }
}

nonisolated final class NoticeLiveKeychainStore: NoticeLiveStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var revision: UInt64 = 0

    func load() -> NoticeLiveLoad {
        self.lock.lock()
        defer { self.lock.unlock() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: NoticeLiveKeychain.service,
            kSecAttrAccount as String: NoticeLiveKeychain.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecInteractionNotAllowed { return .unreadable }
        if status == errSecItemNotFound { return .readable(.empty(pairing: 0)) }
        guard status == errSecSuccess, let data = item as? Data,
              let blob = try? NoticeLiveCodec.decode(data) else {
            return .unreadable
        }
        return .readable(blob)
    }

    func save(_ blob: NoticeLiveBlob) -> [String] {
        self.lock.lock()
        defer { self.lock.unlock() }
        let (capped, evicted) = NoticeLiveCodec.limit(blob)
        guard let data = try? NoticeLiveCodec.encode(capped) else { return evicted }
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: NoticeLiveKeychain.service,
            kSecAttrAccount as String: NoticeLiveKeychain.account,
        ]
        SecItemDelete(match as CFDictionary)
        SecItemAdd(NoticeLiveKeychain.addQuery(data: data) as CFDictionary, nil)
        self.revision &+= 1
        return evicted
    }

    func token() -> UInt64 {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.revision
    }
}
