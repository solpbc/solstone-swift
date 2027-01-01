// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstonePhotosCore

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

typealias ScreenshotsChangeExpiryReason = PhotoKitChangeExpiryReason
typealias ScreenshotsChanges = PhotoKitChanges

/// The photo library as this source uses it. Tests stand in for PhotoKit.
nonisolated protocol ScreenshotsLibrary: AnyObject, Sendable {
    func access() -> ScreenshotsAccess
    func libraryAvailability() -> PhotosLibraryAvailabilityState
    func requestAccess() async -> ScreenshotsAccess
    func screenshots(onOrAfter start: Date) async throws -> [ScreenshotsAsset]
    func asset(localIdentifier: String) async -> ScreenshotsAsset?
    func assets(localIdentifiers: [String]) async -> [ScreenshotsAsset]
    /// Which of these Photos still has, with nothing this source leaves out taken away.
    func existing(among localIdentifiers: [String]) async -> Set<String>
    func changes(since token: Data?) async -> ScreenshotsChanges
    func currentToken() -> Data?
    func currentTokenAsync() async -> Data?
    func export(localIdentifier: String) async -> ScreenshotsExportResult
    func setObserving(_ on: Bool)
}

nonisolated extension ScreenshotsLibrary {
    func setObserving(_ on: Bool) {}

    func libraryAvailability() -> PhotosLibraryAvailabilityState { .available }

    /// Photos answers a question it can't read the library for as if nothing were there. What it
    /// leaves out was deleted only when this holds.
    var canBeRead: Bool {
        self.access() == .full && self.libraryAvailability() == .available
    }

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

    func existing(among localIdentifiers: [String]) async -> Set<String> {
        Set(await self.assets(localIdentifiers: localIdentifiers).map(\.localIdentifier))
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

/// A screenshot's bytes in the queue, under the screenshot they were first sent for.
nonisolated struct ScreenshotsCopy: Equatable, Sendable {
    var localIdentifier: String
    var hash: String
    /// The journal turned it away.
    var held: Bool
}

protocol ScreenshotsSending: AnyObject, Sendable {
    /// Returns once the screenshot is on its way. It throws when it isn't.
    func send(_ upload: ScreenshotsUpload) async throws
    func drop(itemID: UUID) async
    /// What is still here, on its way or turned away.
    func copies() async -> [ScreenshotsCopy]
    /// Initializes the backing queue if needed and returns every copy currently held or queued.
    /// Throws when initialization fails so callers keep cleanup owed.
    func initializedCopies() async throws -> [ScreenshotsCopy]
}

nonisolated extension ScreenshotsSending {
    func initializedCopies() async throws -> [ScreenshotsCopy] {
        await self.copies()
    }
}
