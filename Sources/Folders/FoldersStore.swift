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

    /// Why there is no list to go by although there is a file.
    nonisolated enum Fault: Equatable, Sendable {
        /// It can't be read right now. Nothing takes its place, and it is read again later.
        case unreadable
        /// It is damaged, or a newer version wrote it. It stays until the owner starts a new list.
        case unusable
    }

    private(set) var fault: Fault?
    var isLoaded: Bool { self.fault == nil }

    var inventoryThroughURL: URL {
        self.fileURL.deletingLastPathComponent().appendingPathComponent("inventory-through.json")
    }

    nonisolated private struct InventoryThroughSidecar: Codable, Sendable {
        static let currentVersion = 1
        let v: Int
        let throughByFolderID: [String: Int64]
    }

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

    /// Where photo state that made no sense is kept.
    func unreadPhotoSyncStateURL(for folderID: String) -> URL {
        self.photoSyncStateURL(for: folderID).appendingPathExtension("unread")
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
        let data: Data
        do {
            data = try Data(contentsOf: self.fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            self.ledger = FolderLedger()
            self.fault = nil
            return
        } catch {
            foldersStoreLog.error("failed to read folders ledger: \(DiagnosticErrorCode.describe(error), privacy: .public)")
            self.fault = .unreadable
            return
        }
        do {
            var decoded = try JSONDecoder().decode(FolderLedger.self, from: data)
            guard decoded.v == FolderLedger.currentVersion else {
                foldersStoreLog.error("unsupported folders ledger version \(decoded.v, privacy: .public)")
                self.fault = .unusable
                return
            }
            self.mergeInventoryThroughSidecar(into: &decoded)
            self.ledger = decoded
            self.fault = nil
        } catch {
            foldersStoreLog.error("failed to load folders ledger: \(String(describing: type(of: error)), privacy: .public)")
            self.fault = .unusable
        }
    }

    private func mergeInventoryThroughSidecar(into ledger: inout FolderLedger) {
        let data: Data
        do {
            data = try Data(contentsOf: self.inventoryThroughURL)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            foldersStoreLog.error("failed to read folders inventory sidecar: \(DiagnosticErrorCode.describe(error), privacy: .public)")
            return
        }
        let sidecar: InventoryThroughSidecar
        do {
            sidecar = try JSONDecoder().decode(InventoryThroughSidecar.self, from: data)
        } catch {
            foldersStoreLog.error("failed to decode folders inventory sidecar: \(String(describing: type(of: error)), privacy: .public)")
            return
        }
        guard sidecar.v == InventoryThroughSidecar.currentVersion else {
            foldersStoreLog.error("unsupported folders inventory sidecar version \(sidecar.v, privacy: .public)")
            return
        }
        for idx in ledger.folders.indices {
            let folderID = ledger.folders[idx].id
            guard let sidecarThrough = sidecar.throughByFolderID[folderID],
                  let existing = ledger.folders[idx].inventory?.through,
                  sidecarThrough > existing
            else { continue }
            ledger.folders[idx].inventory?.through = sidecarThrough
        }
    }

    /// Starts a new list in place of one that makes no sense, which is kept beside it.
    func startNewList() -> Bool {
        guard self.fault == .unusable else { return false }
        let aside = self.fileURL.deletingLastPathComponent()
            .appendingPathComponent("\(Self.setAsidePrefix)\(UUID().uuidString).json")
        do {
            try self.fileManager.moveItem(at: self.fileURL, to: aside)
        } catch {
            foldersStoreLog.error("failed to set folders ledger aside: \(DiagnosticErrorCode.describe(error), privacy: .public)")
            return false
        }
        self.ledger = FolderLedger()
        self.fault = nil
        guard self.save() else {
            try? self.fileManager.moveItem(at: aside, to: self.fileURL)
            self.fault = .unusable
            return false
        }
        return true
    }

    private static let setAsidePrefix = "ledger.unreadable-"

    /// Deletes photo state left behind by a folder that is gone or has photo choices off. While a list
    /// is set aside, it may still belong to that.
    func deleteStrayPhotoStates() {
        let names = (try? self.fileManager.contentsOfDirectory(atPath: self.photosDirectoryURL.path)) ?? []
        guard !names.isEmpty, self.isLoaded,
              let beside = try? self.fileManager.contentsOfDirectory(atPath: self.fileURL.deletingLastPathComponent().path),
              !beside.contains(where: { $0.hasPrefix(Self.setAsidePrefix) })
        else { return }
        let kept = Set(self.ledger.folders.filter(\.photoPathOptedIn).flatMap { folder in
            [self.photoSyncStateURL(for: folder.id), self.unreadPhotoSyncStateURL(for: folder.id)].map(\.lastPathComponent)
        })
        for name in names where !kept.contains(name) {
            try? self.fileManager.removeItem(at: self.photosDirectoryURL.appendingPathComponent(name))
        }
    }

    /// Beside the list until what a new pairing asks of it is saved there, in case the app stops first.
    private var setupOwedURL: URL {
        self.fileURL.deletingLastPathComponent().appendingPathComponent("setup-owed")
    }

    var isSetupOwed: Bool {
        get { self.fileManager.fileExists(atPath: self.setupOwedURL.path) }
        set {
            guard newValue else {
                try? self.fileManager.removeItem(at: self.setupOwedURL)
                return
            }
            try? self.fileManager.createDirectory(at: self.setupOwedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data().write(to: self.setupOwedURL)
        }
    }

    @discardableResult
    func save() -> Bool {
        // Fail closed: never overwrite a file that wasn't taken in.
        guard self.isLoaded else { return false }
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
        } catch {
            foldersStoreLog.error("failed to save folders ledger: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
        self.removeInventoryThroughSidecar()
        return true
    }

    /// Persists only per-folder `inventory.through` timestamps beside `ledger.json` so clean scans
    /// avoid rewriting the full ledger.
    @discardableResult
    func saveInventoryThrough() -> Bool {
        guard self.isLoaded else { return false }
        var throughByFolderID: [String: Int64] = [:]
        throughByFolderID.reserveCapacity(self.ledger.folders.count)
        for folder in self.ledger.folders {
            if let through = folder.inventory?.through {
                throughByFolderID[folder.id] = through
            }
        }
        do {
            let dir = self.inventoryThroughURL.deletingLastPathComponent()
            try self.fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            var dirValues = URLResourceValues()
            dirValues.isExcludedFromBackup = true
            var mutableDir = dir
            try? mutableDir.setResourceValues(dirValues)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let sidecar = InventoryThroughSidecar(
                v: InventoryThroughSidecar.currentVersion,
                throughByFolderID: throughByFolderID
            )
            let data = try encoder.encode(sidecar)
            let url = self.inventoryThroughURL
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

            var fileValues = URLResourceValues()
            fileValues.isExcludedFromBackup = true
            var mutableFile = url
            try? mutableFile.setResourceValues(fileValues)
            return true
        } catch {
            foldersStoreLog.error("failed to save folders inventory sidecar: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
    }

    private func removeInventoryThroughSidecar() {
        do {
            try self.fileManager.removeItem(at: self.inventoryThroughURL)
        } catch {
            if Self.isMissingFileError(error) { return }
            foldersStoreLog.error("failed to remove folders inventory sidecar: \(DiagnosticErrorCode.describe(error), privacy: .public)")
        }
    }

    nonisolated private static func isMissingFileError(_ error: any Error) -> Bool {
        if let cocoa = error as? CocoaError,
           cocoa.code == .fileNoSuchFile || cocoa.code == .fileReadNoSuchFile
        {
            return true
        }
        if let posix = error as? POSIXError, posix.code == .ENOENT {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == CocoaError.fileNoSuchFile.rawValue
            || nsError.code == CocoaError.fileReadNoSuchFile.rawValue
        {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == Int(POSIXErrorCode.ENOENT.rawValue)
        {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError, underlying !== nsError {
            return Self.isMissingFileError(underlying)
        }
        return false
    }

    enum SavedPhotoSyncState {
        case state(FolderPhotoSyncState)
        case missing
        /// There, but it can't be read right now.
        case unavailable
        /// Read, and it makes no sense.
        case broken
    }

    /// Loads per-folder photo sync state from `Application Support/Folders/photos/<folder_id>.json`.
    func loadPhotoSyncState(folderID: String) -> SavedPhotoSyncState {
        let data: Data
        do {
            data = try Data(contentsOf: self.photoSyncStateURL(for: folderID))
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            foldersStoreLog.error("failed to read folder photo sync state: \(String(describing: type(of: error)), privacy: .public)")
            return .unavailable
        }
        guard var state = try? JSONDecoder().decode(FolderPhotoSyncState.self, from: data),
              state.schema == FolderPhotoSyncState.currentSchema
        else {
            foldersStoreLog.error("folder photo sync state makes no sense")
            return .broken
        }
        // Clear boundRevision on any saved lease whose item lacks syncedRevision or needs reprobe.
        for cid in Array(state.pendingWanted.keys) {
            let valid = state.items[cid].map { $0.syncedRevision != nil && !$0.reprobeRequired } ?? false
            if !valid {
                state.pendingWanted[cid]?.boundRevision = nil
            }
        }
        return .state(state)
    }

    /// Keeps photo state that made no sense beside the file that takes its place.
    func setAsidePhotoSyncState(folderID: String) -> Bool {
        let aside = self.unreadPhotoSyncStateURL(for: folderID)
        try? self.fileManager.removeItem(at: aside)
        return (try? self.fileManager.moveItem(at: self.photoSyncStateURL(for: folderID), to: aside)) != nil
    }

    /// Persists per-folder photo sync state atomically with file protection and backup exclusion.
    /// Stores zero journal/device identity.
    @discardableResult
    func savePhotoSyncState(_ state: FolderPhotoSyncState, folderID: String) -> Bool {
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
        try? self.fileManager.removeItem(at: self.photoSyncStateURL(for: folderID))
        try? self.fileManager.removeItem(at: self.unreadPhotoSyncStateURL(for: folderID))
    }
}
