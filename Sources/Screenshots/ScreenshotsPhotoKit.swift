// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Photos
import SolstonePhotoKit
import SolstonePhotosCore

/// PhotoKit adapter for the Screenshots source and shared `PHPhotoLibrary` bridge to
/// `SolstonePhotoKit.PhotoKitLibrary` so Screenshots and Photos Library share one
/// authorization check, persistent change-history reader, and observer registration.
nonisolated final class ScreenshotsPhotoKit: NSObject, ScreenshotsLibrary, PhotosLibraryMediaAccess, @unchecked Sendable {
    let library: PHPhotoLibrary
    let photoKit: PhotoKitLibrary
    private let lock = NSLock()
    private var onChange: (@Sendable () -> Void)?

    static let batchFetchChunkSize = PhotoKitLibrary.batchFetchChunkSize

    init(library: PHPhotoLibrary = .shared()) {
        self.library = library
        self.photoKit = PhotoKitLibrary(library: library, loggerSubsystem: "app.solstone.swift")
        super.init()
        self.photoKit.addOnChange { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let primary = self.onChange
            self.lock.unlock()
            primary?()
        }
    }

    static func runOffMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await PhotoKitLibrary.runOffMain(work)
    }

    static func runOffMainThrowing<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await PhotoKitLibrary.runOffMainThrowing(work)
    }

    /// Filter non-screenshots before invoking expensive per-asset resource extraction.
    static func filterAndMapAssets<Candidate>(
        _ candidates: [Candidate],
        isScreenshot: (Candidate) -> Bool,
        map: (Candidate) -> ScreenshotsAsset?
    ) -> [ScreenshotsAsset] {
        var result: [ScreenshotsAsset] = []
        for candidate in candidates where isScreenshot(candidate) {
            if let mapped = map(candidate) {
                result.append(mapped)
            }
        }
        return result
    }

    func setOnChange(_ onChange: @escaping @Sendable () -> Void) {
        self.lock.lock()
        self.onChange = onChange
        self.lock.unlock()
    }

    func addPhotosLibraryOnChange(_ listener: @escaping @Sendable () -> Void) {
        self.photoKit.addPhotosLibraryOnChange(listener)
    }

    func access() -> ScreenshotsAccess {
        self.photoKit.access()
    }

    func requestAccess() async -> ScreenshotsAccess {
        await self.photoKit.requestAccess()
    }

    func screenshots(onOrAfter start: Date) async throws -> [ScreenshotsAsset] {
        try await Self.runOffMainThrowing {
            try self.assets(matching: Self.fetchOptions(onOrAfter: start))
        }
    }

    func asset(localIdentifier: String) async -> ScreenshotsAsset? {
        await Self.runOffMain {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
            guard let asset = fetched.firstObject, Self.isScreenshot(asset) else { return nil }
            return Self.makeAsset(asset)
        }
    }

    func assets(localIdentifiers: [String]) async -> [ScreenshotsAsset] {
        guard !localIdentifiers.isEmpty else { return [] }
        return await Self.runOffMain {
            var assets: [ScreenshotsAsset] = []
            var offset = 0
            while offset < localIdentifiers.count {
                let end = min(offset + Self.batchFetchChunkSize, localIdentifiers.count)
                let chunk = Array(localIdentifiers[offset..<end])
                offset = end
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
                var candidates: [PHAsset] = []
                candidates.reserveCapacity(fetched.count)
                fetched.enumerateObjects { asset, _, _ in
                    candidates.append(asset)
                }
                assets.append(contentsOf: Self.filterAndMapAssets(
                    candidates,
                    isScreenshot: Self.isScreenshot,
                    map: Self.makeAsset
                ))
            }
            return assets
        }
    }

    func existing(among localIdentifiers: [String]) async -> Set<String> {
        await Self.runOffMain {
            var existing: Set<String> = []
            for start in stride(from: 0, to: localIdentifiers.count, by: Self.batchFetchChunkSize) {
                let chunk = Array(localIdentifiers[start..<min(start + Self.batchFetchChunkSize, localIdentifiers.count)])
                PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil).enumerateObjects { asset, _, _ in
                    existing.insert(asset.localIdentifier)
                }
            }
            return existing
        }
    }

    static func classifyChangeError(_ error: NSError) -> ScreenshotsChanges {
        PhotoKitLibrary.classifyChangeError(error)
    }

    static func deltaOverflowCount(inserted: [String], updated: [String], deleted: [String]) -> Int? {
        PhotoKitLibrary.deltaOverflowCount(inserted: inserted, updated: updated, deleted: deleted)
    }

    static func filterVisibleChangedAssets<Asset>(
        requestedIDs: [String],
        fetched: [Asset],
        id: (Asset) -> String,
        isHidden: (Asset) -> Bool,
        isCancelled: () -> Bool
    ) -> (visible: [Asset], hiddenOrGone: [String])? {
        PhotoKitLibrary.filterVisibleChangedAssets(
            requestedIDs: requestedIDs,
            fetched: fetched,
            id: id,
            isHidden: isHidden,
            isCancelled: isCancelled
        )
    }

    static func resolveWantedAsset<Asset>(
        localIdentifier: String,
        cloudID: String?,
        find: (String) -> Asset?,
        mapCloudID: (String) -> String?
    ) -> Asset? {
        PhotoKitLibrary.resolveWantedAsset(
            localIdentifier: localIdentifier,
            cloudID: cloudID,
            find: find,
            mapCloudID: mapCloudID
        )
    }

    static func wireSourceType(_ sourceType: PHAssetSourceType) -> String? {
        PhotoKitLibrary.wireSourceType(sourceType)
    }

    func changes(since token: Data?) async -> ScreenshotsChanges {
        await self.photoKit.changes(since: token)
    }

    func currentToken() -> Data? {
        self.photoKit.currentToken()
    }

    func currentTokenAsync() async -> Data? {
        await self.photoKit.currentTokenAsync()
    }

    func export(localIdentifier: String) async -> ScreenshotsExportResult {
        await Task.detached(priority: .utility) {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
            guard let asset = fetched.firstObject else { return .missing }
            let resources = PHAssetResource.assetResources(for: asset)
            guard let resource = resources.first(where: { $0.type == .fullSizePhoto }) ?? resources.first(where: { $0.type == .photo }) else {
                return .failed
            }
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let typeIdentifier = resource.uniformTypeIdentifier
            return await withCheckedContinuation { continuation in
                let box = ExportBox()
                // @Sendable: PhotoKit runs these on its own queue, not the caller's actor.
                PHAssetResourceManager.default().requestData(for: resource, options: options) { @Sendable chunk in
                    box.append(chunk)
                } completionHandler: { @Sendable error in
                    if error != nil {
                        continuation.resume(returning: .failed)
                    } else {
                        continuation.resume(returning: .bytes(box.data, uniformTypeIdentifier: typeIdentifier))
                    }
                }
            }
        }.value
    }

    func setObserving(_ on: Bool) {
        self.photoKit.setObserving(on, channel: "screenshots")
    }

    // MARK: - PhotosLibraryMediaAccess

    func photosAccess() -> PhotosAccessState {
        self.photoKit.photosAccess()
    }

    func requestPhotosAccess() async -> PhotosAccessState {
        await self.photoKit.requestPhotosAccess()
    }

    func fetchSmartAlbumCatalog() async throws -> [PhotosSmartAlbumEntry] {
        try await self.photoKit.fetchSmartAlbumCatalog()
    }

    func scanAllVisibleMetadata(
        batchSize: Int,
        onBatch: @escaping @concurrent @Sendable (Int, [PhotosScanAssetRow], Int) async throws -> Void
    ) async throws -> PhotosFullScanSummary {
        try await self.photoKit.scanAllVisibleMetadata(batchSize: batchSize, onBatch: onBatch)
    }

    func fetchMetadataChanges(since token: Data?) async -> PhotosMetadataChanges {
        await self.photoKit.fetchMetadataChanges(since: token)
    }

    func currentPhotosChangeToken() async -> Data? {
        await self.photoKit.currentPhotosChangeToken()
    }

    func exportPhotoCopy(
        localIdentifier: String,
        cloudID: String?,
        maxEdge: Int,
        allowNetwork: Bool
    ) async -> PhotosCopyExportResult {
        await self.photoKit.exportPhotoCopy(
            localIdentifier: localIdentifier,
            cloudID: cloudID,
            maxEdge: maxEdge,
            allowNetwork: allowNetwork
        )
    }

    func setPhotosLibraryObserving(_ on: Bool) {
        self.photoKit.setPhotosLibraryObserving(on)
    }

    func libraryAvailability() -> PhotosLibraryAvailabilityState {
        self.photoKit.libraryAvailability()
    }

    func addPhotosLibraryAvailabilityOnChange(
        _ listener: @escaping @Sendable (PhotosLibraryAvailabilityState) -> Void
    ) {
        self.photoKit.addPhotosLibraryAvailabilityOnChange(listener)
    }

    func originalUnmodifiedBytesSHA256(localIdentifier: String, cloudID: String?) async -> String? {
        await self.photoKit.originalUnmodifiedBytesSHA256(localIdentifier: localIdentifier, cloudID: cloudID)
    }

    // MARK: - Screenshots queries

    static func fetchOptions(onOrAfter start: Date?) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        options.predicate = self.predicate(onOrAfter: start)
        return options
    }

    static func predicate(onOrAfter start: Date?) -> NSPredicate {
        let subtype = NSPredicate(
            format: "(mediaSubtypes & %d) != 0",
            Int(PHAssetMediaSubtype.photoScreenshot.rawValue)
        )
        guard let start else { return subtype }
        let created = NSPredicate(format: "creationDate >= %@", start as NSDate)
        return NSCompoundPredicate(andPredicateWithSubpredicates: [subtype, created])
    }

    private func assets(matching options: PHFetchOptions) throws -> [ScreenshotsAsset] {
        let fetched = PHAsset.fetchAssets(with: .image, options: options)
        var assets: [ScreenshotsAsset] = []
        fetched.enumerateObjects { asset, _, _ in
            guard Self.isScreenshot(asset), let made = Self.makeAsset(asset) else { return }
            assets.append(made)
        }
        return assets
    }

    private static func isScreenshot(_ asset: PHAsset) -> Bool {
        ScreenshotsWire.isScreenshot(
            mediaSubtypeRaw: asset.mediaSubtypes.rawValue,
            screenshotRaw: PHAssetMediaSubtype.photoScreenshot.rawValue
        )
    }

    private static func makeAsset(_ asset: PHAsset) -> ScreenshotsAsset? {
        guard let created = asset.creationDate, !GlowIsolation.hidesScreenshot(created) else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        let resource = resources.first(where: { $0.type == .fullSizePhoto }) ?? resources.first(where: { $0.type == .photo })
        return ScreenshotsAsset(
            localIdentifier: asset.localIdentifier,
            created: created,
            uniformTypeIdentifier: resource?.uniformTypeIdentifier ?? "public.image",
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight
        )
    }
}

private nonisolated final class ExportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    var data: Data {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.storage
    }

    func append(_ chunk: Data) {
        self.lock.lock()
        self.storage.append(chunk)
        self.lock.unlock()
    }
}
