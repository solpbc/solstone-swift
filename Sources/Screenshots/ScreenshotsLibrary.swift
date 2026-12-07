// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated struct ScreenshotsAsset: Equatable, Sendable, Identifiable {
    var localIdentifier: String
    var created: Date
    var uniformTypeIdentifier: String
    var pixelWidth: Int
    var pixelHeight: Int

    var id: String { self.localIdentifier }
}

nonisolated enum ScreenshotsExportResult: Equatable, Sendable {
    case bytes(Data, uniformTypeIdentifier: String)
    case missing
    case failed
}

nonisolated enum ScreenshotsChangeExpiryReason: String, Equatable, Sendable {
    case missingCursor = "missing"
    case unreadableCursor = "unreadable"
    case tokenExpired = "expired_3105"
    case detailsUnavailable = "details_unavailable_3210"
    case archiveFailed = "archive_failed"
}

nonisolated struct PhotoKitChangeReadError: Equatable, Sendable {
    let domain: String
    let code: Int
    let summary: String
}

nonisolated enum ScreenshotsChanges: Equatable, Sendable {
    case expired(ScreenshotsChangeExpiryReason)
    case delta(inserted: [String], updated: [String], deleted: [String], token: Data)
    case failed(PhotoKitChangeReadError)

    static let expired: Self = .expired(.tokenExpired)
}

/// The photo library as this source uses it. Tests stand in for PhotoKit.
nonisolated protocol ScreenshotsLibrary: AnyObject, Sendable {
    func access() -> ScreenshotsAccess
    func requestAccess() async -> ScreenshotsAccess
    func screenshots(onOrAfter start: Date) async throws -> [ScreenshotsAsset]
    func asset(localIdentifier: String) async -> ScreenshotsAsset?
    func assets(localIdentifiers: [String]) async -> [ScreenshotsAsset]
    func changes(since token: Data?) async -> ScreenshotsChanges
    func currentToken() -> Data?
    func currentTokenAsync() async -> Data?
    func export(localIdentifier: String) async -> ScreenshotsExportResult
    func setObserving(_ on: Bool)
}

nonisolated extension ScreenshotsLibrary {
    func setObserving(_ on: Bool) {}

    func assets(localIdentifiers: [String]) async -> [ScreenshotsAsset] {
        var found: [ScreenshotsAsset] = []
        found.reserveCapacity(localIdentifiers.count)
        for id in localIdentifiers {
            if let asset = await self.asset(localIdentifier: id) {
                found.append(asset)
            }
        }
        return found
    }

    func currentTokenAsync() async -> Data? {
        self.currentToken()
    }
}

nonisolated struct ScreenshotsUpload: Equatable, Sendable {
    var localIdentifier: String
    var itemID: UUID
    var bytes: Data
    var filename: String
    var contentType: String
    var hash: String
    var capturedAt: String
    var day: String
    var segment: String
    var offsetSeconds: Int
    var timeZoneIdentifier: String
    var created: Date
}

protocol ScreenshotsSending: AnyObject, Sendable {
    func send(_ upload: ScreenshotsUpload) async throws
    func drop(itemID: UUID) async
}
