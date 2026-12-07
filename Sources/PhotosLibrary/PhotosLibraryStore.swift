// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated private let photosLibraryStoreLog = Logger(subsystem: "app.solstone.swift", category: "photos-library")

/// Persistent local state for the Photos Library source on this device.
/// Holds no photo pixels and no library metadata rows — only the incremental
/// change token, device-local sent counter, and enable/pause flags.
nonisolated struct PhotosLibraryDocument: Codable, Equatable, Sendable {
    var schema: Int = 1
    var everEnabled = false
    var enabled = false
    var paused = false
    var pendingJournalPause: Bool?
    var scanComplete = false
    var itemsChecked = 0
    var itemsTotal = 0
    var changeToken: Data?
    var lastScanAt: Date?
    var lastUploadAt: Date?
    var sentCount = 0
    var icloudWaitingCount = 0
    var lastDashboard: PhotosJournalDashboardSummary?
    var lastChangeCheckAt: Date?
    var lastChangeSentAt: Date?
    var lastFullScanAt: Date?
    var discoveryError: String?
    var discoveryErrorSince: Date?
    var discoveryFailureCount = 0
    var consecutiveChangeReadFailures = 0
    var fullRescanFailureCount = 0
    var nextFullRescanAllowedAt: Date?
    var pendingRecoveryScan = false
    var peerDeferralUntil: Date?
}

nonisolated extension PhotosLibraryDocument {
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        self.everEnabled = try c.decodeIfPresent(Bool.self, forKey: .everEnabled) ?? false
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        self.pendingJournalPause = try c.decodeIfPresent(Bool.self, forKey: .pendingJournalPause)
        self.scanComplete = try c.decodeIfPresent(Bool.self, forKey: .scanComplete) ?? false
        self.itemsChecked = try c.decodeIfPresent(Int.self, forKey: .itemsChecked) ?? 0
        self.itemsTotal = try c.decodeIfPresent(Int.self, forKey: .itemsTotal) ?? 0
        self.changeToken = try c.decodeIfPresent(Data.self, forKey: .changeToken)
        self.lastScanAt = try c.decodeIfPresent(Date.self, forKey: .lastScanAt)
        self.lastUploadAt = try c.decodeIfPresent(Date.self, forKey: .lastUploadAt)
        self.sentCount = try c.decodeIfPresent(Int.self, forKey: .sentCount) ?? 0
        self.icloudWaitingCount = try c.decodeIfPresent(Int.self, forKey: .icloudWaitingCount) ?? 0
        self.lastDashboard = try c.decodeIfPresent(PhotosJournalDashboardSummary.self, forKey: .lastDashboard)
        self.lastChangeCheckAt = try c.decodeIfPresent(Date.self, forKey: .lastChangeCheckAt)
        self.lastChangeSentAt = try c.decodeIfPresent(Date.self, forKey: .lastChangeSentAt)
        self.lastFullScanAt = try c.decodeIfPresent(Date.self, forKey: .lastFullScanAt)
        self.discoveryError = try c.decodeIfPresent(String.self, forKey: .discoveryError)
        self.discoveryErrorSince = try c.decodeIfPresent(Date.self, forKey: .discoveryErrorSince)
        self.discoveryFailureCount = try c.decodeIfPresent(Int.self, forKey: .discoveryFailureCount) ?? 0
        self.consecutiveChangeReadFailures = try c.decodeIfPresent(Int.self, forKey: .consecutiveChangeReadFailures) ?? 0
        self.fullRescanFailureCount = try c.decodeIfPresent(Int.self, forKey: .fullRescanFailureCount) ?? 0
        self.nextFullRescanAllowedAt = try c.decodeIfPresent(Date.self, forKey: .nextFullRescanAllowedAt)
        self.pendingRecoveryScan = try c.decodeIfPresent(Bool.self, forKey: .pendingRecoveryScan) ?? false
        self.peerDeferralUntil = try c.decodeIfPresent(Date.self, forKey: .peerDeferralUntil)
    }
}

@MainActor
final class PhotosLibraryStore {
    let fileURL: URL
    private let fileManager: FileManager
    var document = PhotosLibraryDocument()
    private var persisted: PhotosLibraryDocument?

    init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        self.load()
    }

    static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base
            .appendingPathComponent("PhotosLibrary", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    func load() {
        guard self.fileManager.fileExists(atPath: self.fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: self.fileURL)
            let decoded = try JSONDecoder().decode(PhotosLibraryDocument.self, from: data)
            guard decoded.schema == 1 else {
                photosLibraryStoreLog.error("photos library state unsupported schema: \(decoded.schema, privacy: .public)")
                return
            }
            self.document = decoded
            self.persisted = decoded
        } catch {
            photosLibraryStoreLog.error("photos library state decode failed")
        }
    }

    func save() {
        if self.persisted == self.document { return }
        do {
            try self.fileManager.createDirectory(
                at: self.fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(self.document)
            try data.write(to: self.fileURL, options: .atomic)
            self.persisted = self.document
            try? self.fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: self.fileURL.path
            )
            var written = self.fileURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? written.setResourceValues(values)
        } catch {
            photosLibraryStoreLog.error("photos library state write failed")
        }
    }

    /// Clear per-journal sync progress and change token on re-pairing to a new
    /// journal while preserving OS PhotoKit permission (Privacy Principle 9).
    func resetForNewPairing() {
        self.document = PhotosLibraryDocument()
        self.save()
    }
}
