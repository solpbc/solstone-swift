// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Security
import os

enum NoticeSelectionStoreError: Error, Equatable {
    case interactionNotAllowed
    case unreadable
}

/// One verified notice id and its intent, readable only while this device is unlocked.
/// The envelope and any raw path stay out of this item.
nonisolated final class NoticeSelectionStore: Sendable {
    private let seam: PushKeyStore.SecItemSeam
    private let prefix: String

    init(seam: PushKeyStore.SecItemSeam, prefix: String) {
        self.seam = seam
        self.prefix = prefix
    }

    static func production(bundle: Bundle = .main) -> NoticeSelectionStore? {
        guard let prefix = bundle.object(forInfoDictionaryKey: "solstoneTeamPrefix") as? String,
              prefix.count == 11, prefix.hasSuffix(".")
        else { return nil }
        return NoticeSelectionStore(seam: .live, prefix: prefix)
    }

    static func memory() -> (NoticeSelectionStore, OSAllocatedUnfairLock<Data?>) {
        let storage = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let seam = PushKeyStore.SecItemSeam(
            copy: { _ in
                let current = storage.withLock { $0 }
                if let current { return (errSecSuccess, current) }
                return (errSecItemNotFound, nil)
            },
            add: { query in
                let data = query[kSecValueData as String] as? Data
                return storage.withLock { current in
                    if current != nil { return errSecDuplicateItem }
                    current = data
                    return errSecSuccess
                }
            },
            delete: { _ in
                storage.withLock { current in
                    current = nil
                    return errSecSuccess
                }
            },
            update: { _, attributes in
                let data = attributes[kSecValueData as String] as? Data
                return storage.withLock { current in
                    guard current != nil else { return errSecItemNotFound }
                    guard let data else { return errSecParam }
                    current = data
                    return errSecSuccess
                }
            }
        )
        return (NoticeSelectionStore(seam: seam, prefix: "7QCG8V4M6H."), storage)
    }

    func load() throws -> StoredNoticeSelection? {
        let (status, data) = self.seam.copyItem(self.query())
        switch status {
        case errSecSuccess:
            guard let data, let stored = NoticeRecovery.decodeSelection(data) else {
                try self.delete()
                return nil
            }
            return stored
        case errSecItemNotFound:
            return nil
        case errSecInteractionNotAllowed:
            throw NoticeSelectionStoreError.interactionNotAllowed
        default:
            throw NoticeSelectionStoreError.unreadable
        }
    }

    func save(_ stored: StoredNoticeSelection) throws {
        guard let data = NoticeRecovery.encodeSelection(stored) else {
            throw NoticeSelectionStoreError.unreadable
        }
        let replacement = [kSecValueData as String: data]
        if let update = self.seam.updateItem {
            let status = update(self.query(), replacement)
            switch status {
            case errSecSuccess:
                return
            case errSecItemNotFound:
                break
            case errSecInteractionNotAllowed:
                throw NoticeSelectionStoreError.interactionNotAllowed
            default:
                throw NoticeSelectionStoreError.unreadable
            }
        }
        var attributes = self.query()
        attributes[kSecValueData as String] = data
        let status = self.seam.addItem(attributes)
        switch status {
        case errSecSuccess:
            return
        case errSecInteractionNotAllowed:
            throw NoticeSelectionStoreError.interactionNotAllowed
        default:
            // A failed add must not delete the item that is already there.
            throw NoticeSelectionStoreError.unreadable
        }
    }

    func delete() throws {
        let status = self.seam.deleteItem(self.query())
        switch status {
        case errSecSuccess, errSecItemNotFound:
            return
        case errSecInteractionNotAllowed:
            throw NoticeSelectionStoreError.interactionNotAllowed
        default:
            throw NoticeSelectionStoreError.unreadable
        }
    }

    private func query() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.solstone.swift",
            kSecAttrAccount as String: "notice-selection",
            kSecAttrAccessGroup as String: "\(self.prefix)app.solstone.swift",
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: kCFBooleanFalse!,
        ]
    }
}
