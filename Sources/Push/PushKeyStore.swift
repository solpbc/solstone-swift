// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import Security
import os

private let keyStoreLog = Logger(subsystem: "app.solstone.swift", category: "push-key")

enum PushKeyStoreError: Error, Equatable, Sendable {
    case badPrefix
    case interactionNotAllowed
    case secItemError(OSStatus)
    case invalidLength
}

/// Shared generic-password Keychain wrapper over `PushKeyStore.SecItemSeam`.
/// Preserves each caller's exact service, account, access group, and accessibility class.
nonisolated struct KeychainGenericPasswordStore: Sendable {
    enum Accessibility: Equatable, Sendable {
        case afterFirstUnlockThisDeviceOnly
        case whenUnlockedThisDeviceOnly

        var cfValue: CFString {
            switch self {
            case .afterFirstUnlockThisDeviceOnly:
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            case .whenUnlockedThisDeviceOnly:
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }
        }
    }

    let service: String
    let account: String
    let accessGroup: String?
    let accessibility: Accessibility
    let includeAccessibleInMatch: Bool
    let seam: PushKeyStore.SecItemSeam

    init(
        service: String,
        account: String,
        accessGroup: String? = nil,
        accessibility: Accessibility,
        includeAccessibleInMatch: Bool = true,
        seam: PushKeyStore.SecItemSeam = .live
    ) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
        self.accessibility = accessibility
        self.includeAccessibleInMatch = includeAccessibleInMatch
        self.seam = seam
    }

    func matchQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.service,
            kSecAttrAccount as String: self.account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let accessGroup = self.accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        if self.includeAccessibleInMatch {
            query[kSecAttrAccessible as String] = self.accessibility.cfValue
        }
        return query
    }

    func addQuery(data: Data) -> [String: Any] {
        var query = self.matchQuery()
        query[kSecAttrAccessible as String] = self.accessibility.cfValue
        query[kSecValueData as String] = data
        return query
    }

    func read() -> (OSStatus, Data?) {
        var query = self.matchQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return self.seam.copyItem(query)
    }

    func add(_ data: Data) -> OSStatus {
        self.seam.addItem(self.addQuery(data: data))
    }

    /// Updates in place when present, and adds only on `errSecItemNotFound`.
    /// Never deletes before writing so a failed write preserves the previous item.
    func upsert(_ data: Data) -> OSStatus {
        let match = self.matchQuery()
        if let update = self.seam.updateItem {
            let status = update(match, [kSecValueData as String: data])
            if status != errSecItemNotFound {
                return status
            }
        }
        return self.add(data)
    }

    func delete() -> OSStatus {
        self.seam.deleteItem(self.matchQuery())
    }
}

nonisolated final class PushKeyStore: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    final class SecItemSeam: @unchecked Sendable {
        typealias CopyHandler = @Sendable ([String: Any]) -> (OSStatus, Data?)
        typealias AddHandler = @Sendable ([String: Any]) -> OSStatus
        typealias DeleteHandler = @Sendable ([String: Any]) -> OSStatus
        typealias UpdateHandler = @Sendable ([String: Any], [String: Any]) -> OSStatus

        let copyItem: CopyHandler
        let addItem: AddHandler
        let deleteItem: DeleteHandler
        let updateItem: UpdateHandler?

        init(
            copy: @escaping CopyHandler,
            add: @escaping AddHandler,
            delete: @escaping DeleteHandler,
            update: UpdateHandler? = nil
        ) {
            self.copyItem = copy
            self.addItem = add
            self.deleteItem = delete
            self.updateItem = update
        }

        static let live = SecItemSeam(
            copy: { query in
                var query = query
                query[kSecReturnData as String] = kCFBooleanTrue
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                return (status, item as? Data)
            },
            add: { attributes in
                SecItemAdd(attributes as CFDictionary, nil)
            },
            delete: { query in
                SecItemDelete(query as CFDictionary)
            },
            update: { query, attributes in
                SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            }
        )
    }

    private let bundle: Bundle
    private let seam: SecItemSeam
    private let prefixOverride: String?

    init(bundle: Bundle = .main, seam: SecItemSeam = .live, prefix: String? = nil) {
        self.bundle = bundle
        self.seam = seam
        self.prefixOverride = prefix
    }

    static func production(bundle: Bundle = .main) -> PushKeyStore {
        PushKeyStore(bundle: bundle, seam: .live)
    }

    static func memory(initialKey: Data? = nil, prefix: String = "7QCG8V4M6H.") -> PushKeyStore {
        let storage = OSAllocatedUnfairLock<Data?>(initialState: initialKey)
        let seam = SecItemSeam(
            copy: { _ in
                let current = storage.withLock { $0 }
                if let current {
                    return (errSecSuccess, current)
                }
                return (errSecItemNotFound, nil)
            },
            add: { query in
                let data = query[kSecValueData as String] as? Data
                return storage.withLock { current in
                    if current != nil {
                        return errSecDuplicateItem
                    }
                    current = data
                    return errSecSuccess
                }
            },
            delete: { _ in
                storage.withLock { current in
                    current = nil
                    return errSecSuccess
                }
            }
        )
        return PushKeyStore(seam: seam, prefix: prefix)
    }

    var description: String {
        "PushKeyStore"
    }

    var debugDescription: String {
        "PushKeyStore"
    }

    func loadOrCreate() throws -> Data {
        let item = try self.itemStore()
        let (copyStatus, existingData) = item.read()
        switch copyStatus {
        case errSecSuccess:
            if let existingData, existingData.count == 32 {
                return existingData
            }
            _ = item.delete()
            return try self.createNewKey(in: item)
        case errSecItemNotFound:
            return try self.createNewKey(in: item)
        case errSecInteractionNotAllowed:
            throw PushKeyStoreError.interactionNotAllowed
        default:
            throw PushKeyStoreError.secItemError(copyStatus)
        }
    }

    func load() throws -> Data? {
        let item = try self.itemStore()
        let (copyStatus, existingData) = item.read()
        switch copyStatus {
        case errSecSuccess:
            guard let existingData, existingData.count == 32 else {
                throw PushKeyStoreError.invalidLength
            }
            return existingData
        case errSecItemNotFound:
            return nil
        case errSecInteractionNotAllowed:
            throw PushKeyStoreError.interactionNotAllowed
        default:
            throw PushKeyStoreError.secItemError(copyStatus)
        }
    }

    func delete() throws {
        let item = try self.itemStore()
        let status = item.delete()
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw PushKeyStoreError.secItemError(status)
    }

    private func createNewKey(in item: KeychainGenericPasswordStore) throws -> Data {
        let newKey = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let addStatus = item.add(newKey)
        switch addStatus {
        case errSecSuccess:
            return newKey
        case errSecDuplicateItem:
            let (reReadStatus, reReadData) = item.read()
            if reReadStatus == errSecSuccess, let reReadData, reReadData.count == 32 {
                return reReadData
            }
            if reReadStatus == errSecInteractionNotAllowed {
                throw PushKeyStoreError.interactionNotAllowed
            }
            if reReadStatus == errSecSuccess {
                throw PushKeyStoreError.invalidLength
            }
            throw PushKeyStoreError.secItemError(reReadStatus)
        case errSecInteractionNotAllowed:
            throw PushKeyStoreError.interactionNotAllowed
        default:
            throw PushKeyStoreError.secItemError(addStatus)
        }
    }

    private func itemStore() throws -> KeychainGenericPasswordStore {
        let prefix = try self.validatedTeamPrefix()
        return KeychainGenericPasswordStore(
            service: "app.solstone.push",
            account: "push-key",
            accessGroup: "\(prefix)app.solstone.push",
            accessibility: .afterFirstUnlockThisDeviceOnly,
            includeAccessibleInMatch: true,
            seam: self.seam
        )
    }

    private func validatedTeamPrefix() throws -> String {
        let raw: String
        if let prefixOverride = self.prefixOverride {
            raw = prefixOverride
        } else if let fromBundle = self.bundle.object(forInfoDictionaryKey: "solstoneTeamPrefix") as? String {
            raw = fromBundle
        } else {
            throw PushKeyStoreError.badPrefix
        }

        guard !raw.isEmpty, self.isValidTeamPrefix(raw) else {
            throw PushKeyStoreError.badPrefix
        }
        return raw
    }

    private func isValidTeamPrefix(_ prefix: String) -> Bool {
        let regex = try? NSRegularExpression(pattern: "^[A-Z0-9]{10}\\.$")
        let range = NSRange(prefix.startIndex..<prefix.endIndex, in: prefix)
        return regex?.firstMatch(in: prefix, range: range) != nil
    }
}
