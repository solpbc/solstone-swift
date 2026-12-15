// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Security
import SolstoneMobile
import os

nonisolated private let noticeStoreLog = Logger(subsystem: "app.solstone.swift", category: "notice-store")

nonisolated enum NoticeLiveLoad: Equatable, Sendable {
    case readable(NoticeEngine.NoticeBook)
    case unreadable
}

nonisolated enum NoticeLiveSave: Equatable, Sendable {
    case saved
    case failed
}

nonisolated protocol NoticeLiveStoring: Sendable {
    func load() -> NoticeLiveLoad
    func save(_ book: NoticeEngine.NoticeBook) -> NoticeLiveSave
    func token() -> UInt64
}

nonisolated enum NoticeLiveBookCodec {
    /// Legacy TestFlight 2.0.34 Keychain payload migrated into `NoticeEngine.NoticeBook` v1 on load.
    private struct LegacyReference: Decodable {
        let pairingGeneration: UInt64
        let journalGeneration: String
        let id: String
        let feedRevision: UInt64
        let settled: Bool
        let wasRead: Bool
        let osIdentifier: String
    }

    private struct LegacyBlob: Decodable {
        let pairingGeneration: UInt64
        let journalGeneration: String
        let feedRevision: UInt64
        let references: [LegacyReference]
    }

    static func isValid(_ book: NoticeEngine.NoticeBook) -> Bool {
        guard book.version == NoticeEngine.NoticeBook.currentVersion else { return false }
        for (id, entry) in book.entries {
            guard NoticeLiveID.isNotice(id) else { return false }
            let validOSID = entry.osID.map { entry.outstanding && !$0.isEmpty } ?? !entry.outstanding
            if !validOSID { return false }
        }
        return true
    }

    static func encode(_ book: NoticeEngine.NoticeBook) throws -> Data {
        try JSONEncoder().encode(book)
    }

    /// Decodes a persisted v1 `NoticeBook`, migrating legacy 2.0.34 `NoticeLiveBlob` bytes
    /// on upgrade while filtering invalid or cross-scope rows. Returns `nil` for corrupt data.
    static func decode(_ data: Data) -> NoticeEngine.NoticeBook? {
        let decoder = JSONDecoder()
        if let book = try? decoder.decode(NoticeEngine.NoticeBook.self, from: data),
           self.isValid(book)
        {
            return book
        }
        guard let legacy = try? decoder.decode(LegacyBlob.self, from: data) else {
            return nil
        }
        let scope = NoticeLiveID.pairingScope(fromToken: legacy.pairingGeneration)
        var entries: [String: NoticeEngine.BookEntry] = [:]
        var seq: UInt64 = 1
        for ref in legacy.references {
            guard ref.pairingGeneration == legacy.pairingGeneration,
                  ref.journalGeneration == legacy.journalGeneration,
                  NoticeLiveID.isNotice(ref.id)
            else { continue }
            let osID = ref.osIdentifier.isEmpty ? nil : ref.osIdentifier
            entries[ref.id] = NoticeEngine.BookEntry(
                settled: ref.settled,
                outstanding: osID != nil,
                revision: ref.feedRevision == 0 ? nil : ref.feedRevision,
                osID: osID,
                seenRead: ref.wasRead,
                touchedSeq: seq
            )
            seq &+= 1
        }
        return NoticeEngine.NoticeBook(
            version: NoticeEngine.NoticeBook.currentVersion,
            pairingScope: scope,
            generation: legacy.journalGeneration,
            feedRevision: legacy.feedRevision,
            entries: entries
        )
    }
}

nonisolated final class NoticeLiveMemoryStore: NoticeLiveStoring, Sendable {
    private struct State: Sendable {
        var loadResult: NoticeLiveLoad
        var revision: UInt64 = 0
        var failSaves = false
        var saves: [NoticeEngine.NoticeBook] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(load: NoticeLiveLoad) {
        self.state = OSAllocatedUnfairLock(initialState: State(loadResult: load))
    }

    var saves: [NoticeEngine.NoticeBook] {
        self.state.withLock { $0.saves }
    }

    func load() -> NoticeLiveLoad {
        self.state.withLock { $0.loadResult }
    }

    func save(_ book: NoticeEngine.NoticeBook) -> NoticeLiveSave {
        self.state.withLock { state in
            if state.failSaves { return .failed }
            state.loadResult = .readable(book)
            state.saves.append(book)
            state.revision &+= 1
            return .saved
        }
    }

    func token() -> UInt64 {
        self.state.withLock { $0.revision }
    }

    func setUnreadable() {
        self.setLoad(.unreadable)
    }

    func setLoad(_ load: NoticeLiveLoad) {
        self.state.withLock { $0.loadResult = load }
    }

    func setFailSaves(_ fail: Bool) {
        self.state.withLock { $0.failSaves = fail }
    }
}

nonisolated enum NoticeLiveKeychain {
    static let service = "app.solstone.notice-live"
    static let account = "notice-references"

    static func store(seam: PushKeyStore.SecItemSeam = .live) -> KeychainGenericPasswordStore {
        KeychainGenericPasswordStore(
            service: Self.service,
            account: Self.account,
            accessGroup: nil,
            accessibility: .afterFirstUnlockThisDeviceOnly,
            includeAccessibleInMatch: false,
            seam: seam
        )
    }

    static func matchQuery() -> [String: Any] {
        self.store().matchQuery()
    }

    static func addQuery(data: Data) -> [String: Any] {
        self.store().addQuery(data: data)
    }
}

nonisolated final class NoticeLiveKeychainStore: NoticeLiveStoring, Sendable {
    private let item: KeychainGenericPasswordStore
    private let revision = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    init(seam: PushKeyStore.SecItemSeam = .live) {
        self.item = NoticeLiveKeychain.store(seam: seam)
    }

    func load() -> NoticeLiveLoad {
        let (status, data) = self.item.read()
        if status == errSecInteractionNotAllowed { return .unreadable }
        if status == errSecItemNotFound { return .readable(.empty()) }
        guard status == errSecSuccess else { return .unreadable }
        guard let data, let book = NoticeLiveBookCodec.decode(data) else {
            noticeStoreLog.warning("corrupt notice book in keychain; recovering to empty book")
            return .readable(.empty())
        }
        return .readable(book)
    }

    /// Updates the existing item in place when present, and adds only on `errSecItemNotFound`.
    /// Never deletes before writing, so a failed write preserves the previous durable book.
    func save(_ book: NoticeEngine.NoticeBook) -> NoticeLiveSave {
        guard NoticeLiveBookCodec.isValid(book),
              let data = try? NoticeLiveBookCodec.encode(book)
        else { return .failed }
        guard self.item.upsert(data) == errSecSuccess else { return .failed }
        self.revision.withLock { $0 &+= 1 }
        return .saved
    }

    func token() -> UInt64 {
        self.revision.withLock { $0 }
    }
}
