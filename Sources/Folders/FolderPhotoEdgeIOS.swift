// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstonePhotosCore

/// iOS/iPadOS `FolderPhotoEdge` adapter over `FolderFileSystem`, enforcing non-hydrating
/// `O_NOFOLLOW_ANY` + `SF_DATALESS` bounded header inspection (`<= 256 KiB`), zero proactive
/// cloud hydration, and explicit `allowRemote` cloud-fetch gating for journal-selected photos.
nonisolated final class FolderPhotoEdgeIOS: FolderPhotoEdge, Sendable {
    private let fileSystem: any FolderFileSystem
    private let bookmarkData: Data?
    private let fallbackPath: String
    private let isCloudProvider: Bool
    private let counters: FolderPhotoIOCounters
    private let cloudDownloadTimeout: TimeInterval

    init(
        fileSystem: any FolderFileSystem,
        bookmarkData: Data?,
        fallbackPath: String,
        isCloudProvider: Bool,
        counters: FolderPhotoIOCounters = FolderPhotoIOCounters(),
        cloudDownloadTimeout: TimeInterval = FolderConstants.cloudDownloadTimeoutSeconds
    ) {
        self.fileSystem = fileSystem
        self.bookmarkData = bookmarkData
        self.fallbackPath = fallbackPath
        self.isCloudProvider = isCloudProvider
        self.counters = counters
        self.cloudDownloadTimeout = cloudDownloadTimeout
    }

    func statPhoto(relativePath: String) -> FolderPhotoFileStat {
        self.fileSystem.statPhotoFile(
            bookmarkData: self.bookmarkData,
            fallbackPath: self.fallbackPath,
            relPath: relativePath
        )
    }

    func inspectMetadata(
        relativePath: String,
        sidecarPath: String?,
        sidecarState: PhotoSidecarPairingState,
        allowRemote: Bool
    ) -> FolderPhotoEdgeMetadataResult {
        _ = allowRemote
        switch self.statPhoto(relativePath: relativePath) {
        case .unmounted:
            return .unavailable
        case .missing:
            return .unavailable
        case .unavailable:
            return .unavailable
        case .present(_, _, _, _, let isPlaceholder):
            if isPlaceholder {
                return .cloudOnly
            }
        }
        let (outcome, bytesRead) = self.fileSystem.inspectPhotoHeader(
            bookmarkData: self.bookmarkData,
            fallbackPath: self.fallbackPath,
            relPath: relativePath,
            sidecarPath: sidecarPath,
            sidecarState: sidecarState
        )
        if bytesRead > 0 {
            self.counters.recordHeaderRead(bytes: bytesRead)
        }
        return outcome
    }

    func preparePreview512(
        relativePath: String,
        maxEdge: Int,
        maxBytes: UInt64,
        allowRemote: Bool
    ) -> Result<FolderPhotoPreparedPayload, FolderPhotoPrepareFailure> {
        let result = self.fileSystem.preparePhotoPreview512(
            bookmarkData: self.bookmarkData,
            fallbackPath: self.fallbackPath,
            relPath: relativePath,
            maxEdge: maxEdge,
            maxBytes: maxBytes,
            allowRemote: allowRemote,
            timeout: self.cloudDownloadTimeout
        )
        if case .success = result {
            self.counters.recordFullRead()
        }
        return result
    }

    func readOriginalForUpload(
        relativePath: String,
        maxBytes: UInt64,
        allowRemote: Bool
    ) -> Result<FolderPhotoPreparedPayload, FolderPhotoPrepareFailure> {
        let result = self.fileSystem.readPhotoOriginal(
            bookmarkData: self.bookmarkData,
            fallbackPath: self.fallbackPath,
            relPath: relativePath,
            maxBytes: maxBytes,
            allowRemote: allowRemote,
            timeout: self.cloudDownloadTimeout
        )
        if case .success = result {
            self.counters.recordFullRead()
        }
        return result
    }
}
