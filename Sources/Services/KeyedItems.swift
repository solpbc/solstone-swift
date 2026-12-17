// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Security

nonisolated enum KeyedItem: String, Sendable {
    case device, portable

    var accessibility: String {
        (self == .device ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleAfterFirstUnlock) as String
    }
}

nonisolated enum KeyedStorageError: Error {
    case unavailable
}

nonisolated protocol KeyedItems: Sendable {
    var gateID: String { get }
    func read(_ item: KeyedItem) throws -> Data?
    func write(_ data: Data, to item: KeyedItem, creating: Bool) throws
    func removePortable() throws
}

nonisolated struct PrivateKeyedItems: KeyedItems {
    private let service: String
    private let group: String

    var gateID: String { "\(self.group)/\(self.service)" }

    init(service: String = "app.solstone.swift.spl2", bundle: Bundle = .main) throws {
        guard let prefix = bundle.object(forInfoDictionaryKey: "solstoneTeamPrefix") as? String,
              prefix.count == 11, prefix.hasSuffix(".")
        else { throw KeyedStorageError.unavailable }
        self.service = service
        self.group = prefix + "app.solstone.swift"
    }

    private func query(_ item: KeyedItem) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.service,
            kSecAttrAccount as String: item.rawValue,
            kSecAttrAccessGroup as String: self.group,
            kSecAttrSynchronizable as String: false,
        ]
    }

    // Matching on accessibility would make an unexpected class look like
    // a missing device key, which is a different restore decision.
    func read(_ item: KeyedItem) throws -> Data? {
        var query = self.query(item)
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let attrs = result as? [String: Any],
              attrs[kSecAttrAccessible as String] as? String == item.accessibility,
              attrs[kSecAttrAccessGroup as String] as? String == self.group,
              let data = attrs[kSecValueData as String] as? Data
        else { throw KeyedStorageError.unavailable }
        return data
    }

    func write(_ data: Data, to item: KeyedItem, creating: Bool) throws {
        var query = self.query(item)
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: item.accessibility,
            kSecValueData as String: data,
        ]
        let status: OSStatus
        if creating {
            query.merge(attributes) { _, new in new }
            status = SecItemAdd(query as CFDictionary, nil)
        } else {
            status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        }
        guard status == errSecSuccess else { throw KeyedStorageError.unavailable }
    }

    func removePortable() throws {
        let status = SecItemDelete(self.query(.portable) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyedStorageError.unavailable }
    }
}
