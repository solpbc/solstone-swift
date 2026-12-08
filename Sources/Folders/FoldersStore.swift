// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import SolstonePhotosCore

nonisolated private let foldersStoreLog = Logger(subsystem: "app.solstone.swift", category: "folders")

/// Atomic persistence for configured folders and per-file state (`Application Support/Folders/ledger.json`).
/// Stores zero journal identity.
@MainActor
final class FoldersStore {
    let fileURL: URL
    private let fileManager: FileManager
    var ledger = FolderLedger()
    private(set) var isLoaded = true
    private(set) var loadFailed = false
    /// Folder IDs whose on-disk `photos/<folder_id>.json` failed to decode; fail-closed per folder.
    private(set) var corruptPhotoStateFolderIDs: Set<String> = []

    var photosDirectoryURL: URL {
        self.fileURL.deletingLastPathComponent().appendingPathComponent("photos", isDirectory: true)
    }

    func photoSyncStateURL(for folderID: String) -> URL {
        let safe = folderID.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D
                || v == 0x5F
            return ok ? Character(scalar) : "_"
        }
        return self.photosDirectoryURL.appendingPathComponent("\(String(safe)).json")
    }

    init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        self.load()
    }

    nonisolated static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base
            .appendingPathComponent("Folders", isDirectory: true)
            .appendingPathComponent("ledger.json")
    }

    func load() {
        guard self.fileManager.fileExists(atPath: self.fileURL.path) else {
            self.ledger = FolderLedger()
            self.isLoaded = true
            self.loadFailed = false
            return
        }
        do {
            let data = try Data(contentsOf: self.fileURL)
            let decoded = try JSONDecoder().decode(FolderLedger.self, from: data)
            guard decoded.v == FolderLedger.currentVersion else {
                foldersStoreLog.error("unsupported folders ledger version \(decoded.v, privacy: .public)")
                self.isLoaded = false
                self.loadFailed = true
                return
            }
            self.ledger = decoded
            self.isLoaded = true
            self.loadFailed = false
        } catch {
            foldersStoreLog.error("failed to load folders ledger: \(String(describing: type(of: error)), privacy: .public)")
            self.isLoaded = false
            self.loadFailed = true
        }
    }

    @discardableResult
    func save() -> Bool {
        // Fail closed: never overwrite a corrupt existing file.
        guard self.isLoaded, !self.loadFailed else { return false }
        do {
            let dir = self.fileURL.deletingLastPathComponent()
            try self.fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            var dirValues = URLResourceValues()
            dirValues.isExcludedFromBackup = true
            var mutableDir = dir
            try? mutableDir.setResourceValues(dirValues)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(self.ledger)
            try data.write(to: self.fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

            var fileValues = URLResourceValues()
            fileValues.isExcludedFromBackup = true
            var mutableFile = self.fileURL
            try? mutableFile.setResourceValues(fileValues)
            return true
        } catch {
            foldersStoreLog.error("failed to save folders ledger: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
    }

    /// Loads per-folder photo sync state from `Application Support/Folders/photos/<folder_id>.json`.
    /// Fails closed on corrupt/unreadable existing files so we never silently overwrite corrupt state.
    func loadPhotoSyncState(folderID: String) -> FolderPhotoSyncState? {
        let url = self.photoSyncStateURL(for: folderID)
        guard self.fileManager.fileExists(atPath: url.path) else {
            self.corruptPhotoStateFolderIDs.remove(folderID)
            return FolderPhotoSyncState()
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(FolderPhotoSyncState.self, from: data)
            guard decoded.schema == FolderPhotoSyncState.currentSchema else {
                foldersStoreLog.error("unsupported folder photo sync schema \(decoded.schema, privacy: .public)")
                self.corruptPhotoStateFolderIDs.insert(folderID)
                return nil
            }
            // Clear boundRevision on any saved lease whose item lacks syncedRevision or needs reprobe.
            var sanitized = decoded
            for cid in Array(sanitized.pendingWanted.keys) {
                let valid = sanitized.items[cid].map { $0.syncedRevision != nil && !$0.reprobeRequired } ?? false
                if !valid {
                    sanitized.pendingWanted[cid]?.boundRevision = nil
                }
            }
            self.corruptPhotoStateFolderIDs.remove(folderID)
            return sanitized
        } catch {
            foldersStoreLog.error("failed to load folder photo sync state: \(String(describing: type(of: error)), privacy: .public)")
            self.corruptPhotoStateFolderIDs.insert(folderID)
            return nil
        }
    }

    /// Persists per-folder photo sync state atomically with file protection and backup exclusion.
    /// Stores zero journal/device identity.
    @discardableResult
    func savePhotoSyncState(_ state: FolderPhotoSyncState, folderID: String) -> Bool {
        guard !self.corruptPhotoStateFolderIDs.contains(folderID) else { return false }
        do {
            let dir = self.photosDirectoryURL
            try self.fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            var dirValues = URLResourceValues()
            dirValues.isExcludedFromBackup = true
            var mutableDir = dir
            try? mutableDir.setResourceValues(dirValues)

            let data = try state.toJSONData()
            let url = self.photoSyncStateURL(for: folderID)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

            var fileValues = URLResourceValues()
            fileValues.isExcludedFromBackup = true
            var mutableFile = url
            try? mutableFile.setResourceValues(fileValues)
            return true
        } catch {
            foldersStoreLog.error("failed to save folder photo sync state: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
    }

    func deletePhotoSyncState(folderID: String) {
        let url = self.photoSyncStateURL(for: folderID)
        try? self.fileManager.removeItem(at: url)
        self.corruptPhotoStateFolderIDs.remove(folderID)
    }
}
