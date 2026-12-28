// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Darwin
import Foundation
import SolstoneMobile
import SolstonePhotosCore

/// One regular file discovered during a recursive folder walk.
nonisolated struct FolderWalkedFile: Equatable, Sendable {
    var relPath: String
    var identity: FolderFileIdentity?
    var sizeBytes: UInt64
    var mtimeMs: Int64
    var metadata: FolderPlatformMetadata
    var isScreenshot: Bool
    /// The file's bytes are only in iCloud (`SF_DATALESS`): name, size and dates are real,
    /// and nothing may read it without downloading it first.
    var isPlaceholder: Bool = false
    var photoBirth: FolderPhotoBirth? = nil
    var onMount = false
}

/// What a check decided about a folder's iCloud-only files.
nonisolated struct FolderCloudOutcome: Equatable, Sendable {
    /// Paths this app downloaded (or asked for) that a later check reads.
    var requested: [String]
    /// iCloud-only files that would come in once downloaded.
    var waiting: Int
    /// Files downloaded during this check.
    var fetched: Int = 0
    /// A download failed or timed out; stop asking for a while.
    var failed: Bool = false
    /// The file whose download failed, set aside so it can't hold up the rest.
    var failedPath: String? = nil
}

/// Result of a complete or partial recursive walk of one folder.
nonisolated struct FolderWalkOutcome: Equatable, Sendable {
    var files: [FolderWalkedFile]
    var unreadable: Int
    var deferredPartials: Int
    var placeholdersSkipped: Int
    var deferredPaths: Set<String> = []
    var skippedPaths: Set<String> = []
    var mountedDirectories: [String: UInt64] = [:]
    /// Which files deferred paths are, where the listing could tell.
    var deferredIdentities: [String: FolderFileIdentity] = [:]
    /// Owner-visible relative paths of non-empty software packages left out during this walk.
    var excludedPackages: [String] = []
    /// Silent software caches (`__pycache__`) and empty excluded packages left out during this walk.
    var silentExcludedPackages: [String] = []
    /// Merged union of `excludedPackages` and `silentExcludedPackages` retired without `"removed"`.
    var retirePackages: [String] = []
    /// Relative prefixes of subdirectories or entries that could not be listed or stat'd.
    var unreachablePrefixes: [String] = []
    /// Subfolders the app isn't allowed into, which are also counted as unreadable.
    var deniedFolders = 0
    /// Deletion & rename reconciliation only runs when `complete == true`.
    var complete: Bool
    var refreshedBookmark: Data?

    var isWholeButForDeniedFolders: Bool { self.unreadable == self.deniedFolders }
}

/// Result of attempting to hydrate one iCloud-only file so callers only evict copies this app fetched.
nonisolated enum FolderCloudFetchResult: Equatable, Sendable {
    case downloaded
    case alreadyLocal
    case failed
}

/// Errors produced when attempting to inspect or walk a chosen folder.
nonisolated enum FolderWalkError: Error, Equatable, Sendable {
    case bookmarkInvalid
    case missing
    case refusedLocal
    case refusedProvider
    case detectorFailed
    case cancelled
}

/// Result of probing a newly picked URL before adding it to the folder ledger.
nonisolated struct FolderProbeResult: Equatable, Sendable {
    var name: String
    var displayLabel: String
    var canonicalPath: String
    var bookmarkData: Data?
    var isCloudProvider: Bool
}

/// Filesystem abstraction enabling deterministic unit tests and off-main-actor live I/O.
nonisolated protocol FolderFileSystem: Sendable {
    func probePickedFolder(url: URL) throws -> FolderProbeResult
    func walk(bookmarkData: Data?, fallbackPath: String, isCloudProvider: Bool) throws -> FolderWalkOutcome
    func walk(bookmarkData: Data?, fallbackPath: String, isCloudProvider: Bool, includeSoftwarePackages: Bool) throws -> FolderWalkOutcome
    func readFile(bookmarkData: Data?, fallbackPath: String, relPath: String, maxBytes: UInt64) throws -> Data?
    /// Whether the file is still there. `requireLocal`: and its bytes are on this device
    /// (content needs them; details-only events need only the file to exist, even in iCloud alone).
    func fileExists(bookmarkData: Data?, fallbackPath: String, relPath: String, requireLocal: Bool) -> Bool
    func fileMetadata(bookmarkData: Data?, fallbackPath: String, relPath: String) -> FolderPlatformMetadata?
    /// Download one iCloud-only file so it can be read. Blocks until it is local, fails, or `timeout` passes.
    func fetchFromCloud(bookmarkData: Data?, fallbackPath: String, relPath: String, timeout: TimeInterval) -> Bool
    /// Download one iCloud-only file while distinguishing `.downloaded` from `.alreadyLocal`
    /// so callers never evict a copy that became resident before this app hydrated it.
    func fetchFromCloudResult(bookmarkData: Data?, fallbackPath: String, relPath: String, timeout: TimeInterval) -> FolderCloudFetchResult
    /// Remove the local copy of a file this app downloaded, if it is still exactly what was read.
    func releaseCloudDownload(bookmarkData: Data?, fallbackPath: String, relPath: String, sizeBytes: UInt64, mtimeMs: Int64)
    /// Non-hydrating stat of one photo candidate inside the folder root.
    func statPhotoFile(bookmarkData: Data?, fallbackPath: String, relPath: String) -> FolderPhotoFileStat
    /// Bounded (`<= 256 KiB`) non-hydrating header + optional exact `.xmp` sidecar inspection.
    func inspectPhotoHeader(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        sidecarPath: String?,
        sidecarState: PhotoSidecarPairingState
    ) -> (outcome: FolderPhotoEdgeMetadataResult, bytesRead: UInt64)
    /// On-demand `preview_512` generation for a journal-selected photo (hydrating from iCloud ONLY when `allowRemote == true`).
    func preparePhotoPreview512(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        maxEdge: Int,
        maxBytes: UInt64,
        allowRemote: Bool,
        timeout: TimeInterval
    ) -> Result<FolderPhotoPreparedPayload, FolderPhotoPrepareFailure>
    /// On-demand original byte read (`<= maxBytes`) for a journal-selected photo with `keep_originals` authorized.
    func readPhotoOriginal(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        maxBytes: UInt64,
        allowRemote: Bool,
        timeout: TimeInterval
    ) -> Result<FolderPhotoPreparedPayload, FolderPhotoPrepareFailure>
}

nonisolated extension FolderFileSystem {
    func walk(
        bookmarkData: Data?,
        fallbackPath: String,
        isCloudProvider: Bool,
        includeSoftwarePackages: Bool
    ) throws -> FolderWalkOutcome {
        try self.walk(bookmarkData: bookmarkData, fallbackPath: fallbackPath, isCloudProvider: isCloudProvider)
    }

    func fetchFromCloudResult(bookmarkData: Data?, fallbackPath: String, relPath: String, timeout: TimeInterval) -> FolderCloudFetchResult {
        self.fetchFromCloud(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, timeout: timeout) ? .downloaded : .failed
    }

    func statPhotoFile(bookmarkData: Data?, fallbackPath: String, relPath: String) -> FolderPhotoFileStat {
        let local = self.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: true)
        if !local {
            let existsAnywhere = self.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: false)
            if !existsAnywhere { return .missing }
            if let walk = try? self.walk(
                bookmarkData: bookmarkData,
                fallbackPath: fallbackPath,
                isCloudProvider: true,
                includeSoftwarePackages: true
            ),
               let hit = walk.files.first(where: { $0.relPath == relPath })
            {
                let ino = hit.identity.flatMap { id -> FolderPhotoInode? in
                    guard let d = id.device, let i = id.inode else { return nil }
                    return FolderPhotoInode(device: d, inode: i)
                }
                return .present(inode: ino, sizeBytes: hit.sizeBytes, mtimeMs: hit.mtimeMs, resident: false, isPlaceholder: true)
            }
            return .present(inode: nil, sizeBytes: 0, mtimeMs: 0, resident: false, isPlaceholder: true)
        }
        guard let meta = self.fileMetadata(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath) else {
            return .missing
        }
        return .present(inode: nil, sizeBytes: meta.sizeBytes, mtimeMs: meta.modifiedMs, resident: true, isPlaceholder: false)
    }

    func inspectPhotoHeader(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        sidecarPath: String?,
        sidecarState: PhotoSidecarPairingState
    ) -> (outcome: FolderPhotoEdgeMetadataResult, bytesRead: UInt64) {
        guard self.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: true) else {
            let existsAnywhere = self.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: false)
            return (existsAnywhere ? .cloudOnly : .unavailable, 0)
        }
        guard let data = try? self.readFile(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, maxBytes: FolderConstants.maxContentBytes) else {
            return (.unavailable, 0)
        }
        guard var extracted = FolderPhotoMetadataExtractor.inspectStillHeader(data: data) else {
            return (.notSupportedStill, UInt64(min(data.count, Int(FolderPhotoMetadataConstants.maxHeaderReadBytes))))
        }
        var totalRead = extracted.headerBytesRead
        if sidecarState == .unique, let sidecarPath,
           let xmp = try? self.readFile(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: sidecarPath, maxBytes: FolderPhotoMetadataConstants.maxSidecarBytes)
        {
            totalRead += UInt64(xmp.count)
            FolderPhotoMetadataExtractor.mergeSidecarXMP(into: &extracted, sidecarState: .unique, sidecarData: xmp)
        }
        return (.extracted(extracted), totalRead)
    }

    func preparePhotoPreview512(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        maxEdge: Int,
        maxBytes: UInt64,
        allowRemote: Bool,
        timeout: TimeInterval
    ) -> Result<FolderPhotoPreparedPayload, FolderPhotoPrepareFailure> {
        var downloaded = false
        if !self.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: true) {
            guard self.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: false) else {
                return .failure(.missing)
            }
            guard allowRemote else { return .failure(.cloudWaiting) }
            switch self.fetchFromCloudResult(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, timeout: timeout) {
            case .downloaded:
                downloaded = true
            case .alreadyLocal:
                downloaded = false
            case .failed:
                return .failure(.cloudWaiting)
            }
        }
        guard let raw = try? self.readFile(
            bookmarkData: bookmarkData,
            fallbackPath: fallbackPath,
            relPath: relPath,
            maxBytes: max(FolderConstants.maxContentBytes * 2, 128 * 1024 * 1024)
        ) else {
            return .failure(.unavailable)
        }
        let origSHA = PhotosHashing.sha256Hex(raw)
        switch FolderPhotoPreviewEncoder.encodePreview512(data: raw, maxEdge: maxEdge, maxBytes: maxBytes) {
        case .success(let jpeg):
            return .success(FolderPhotoPreparedPayload(bytes: jpeg, originalSHA256: origSHA, downloadedFromCloud: downloaded))
        case .failure(.exceedsMaxBytes):
            return .failure(.exceedsMaxBytes)
        case .failure(.unsupportedOrInvalidImage):
            return .failure(.decodeFailed)
        }
    }

    func readPhotoOriginal(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        maxBytes: UInt64,
        allowRemote: Bool,
        timeout: TimeInterval
    ) -> Result<FolderPhotoPreparedPayload, FolderPhotoPrepareFailure> {
        var downloaded = false
        if !self.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: true) {
            guard self.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: false) else {
                return .failure(.missing)
            }
            guard allowRemote else { return .failure(.cloudWaiting) }
            switch self.fetchFromCloudResult(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, timeout: timeout) {
            case .downloaded:
                downloaded = true
            case .alreadyLocal:
                downloaded = false
            case .failed:
                return .failure(.cloudWaiting)
            }
        }
        guard let raw = try? self.readFile(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, maxBytes: maxBytes) else {
            return .failure(.unavailable)
        }
        guard UInt64(raw.count) <= maxBytes else {
            return .failure(.exceedsMaxBytes)
        }
        return .success(FolderPhotoPreparedPayload(
            bytes: raw,
            originalSHA256: PhotosHashing.sha256Hex(raw),
            downloadedFromCloud: downloaded
        ))
    }
}

/// Live iOS/iPadOS filesystem adapter using security-scoped bookmarks,
/// `NSFileCoordinator(.withoutChanges)`, iCloud placeholder detection by `SF_DATALESS`
/// (never by `ubiquitousItemDownloadingStatus`, which can stay stale), folder listings
/// that never download file contents, symlink root confinement, and POSIX `getxattr` download metadata.
nonisolated final class LiveFolderFileSystem: FolderFileSystem, Sendable {
    private static let sfDataless: UInt32 = 0x4000_0000
    private let statPhotoOverride: (@Sendable (Data?, String, String) -> FolderPhotoFileStat)?
    private let onReleaseCloudDownload: (@Sendable (String) -> Void)?
    private let isOnlyInICloudOverride: (@Sendable (String) -> Bool)?
    private let onInspectStillHeader: (@Sendable (String) -> Void)?

    init(
        statPhotoOverride: (@Sendable (Data?, String, String) -> FolderPhotoFileStat)? = nil,
        onReleaseCloudDownload: (@Sendable (String) -> Void)? = nil,
        isOnlyInICloudOverride: (@Sendable (String) -> Bool)? = nil,
        onInspectStillHeader: (@Sendable (String) -> Void)? = nil
    ) {
        self.statPhotoOverride = statPhotoOverride
        self.onReleaseCloudDownload = onReleaseCloudDownload
        self.isOnlyInICloudOverride = isOnlyInICloudOverride
        self.onInspectStillHeader = onInspectStillHeader
    }

    func probePickedFolder(url: URL) throws -> FolderProbeResult {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let isCloud = Self.detectCloudProvider(url: url)

        var coordError: NSError?
        var probeResult: Result<FolderProbeResult, Error> = .failure(
            isCloud ? FolderWalkError.refusedProvider : FolderWalkError.refusedLocal
        )

        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordError) { accessible in
            probeResult = Result {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: accessible.path, isDirectory: &isDir),
                      isDir.boolValue
                else {
                    throw isCloud ? FolderWalkError.refusedProvider : FolderWalkError.refusedLocal
                }
                // Prove directory listing succeeds; never fake an empty folder if the storage app refuses.
                do {
                    _ = try FileManager.default.contentsOfDirectory(
                        at: accessible,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: []
                    )
                } catch {
                    throw Self.classifyRefusal(error: error, isCloudProvider: isCloud)
                }

                let canonical = Self.canonicalPath(of: accessible)
                let name = FoldersClassifier.sanitizedFolderName(accessible.lastPathComponent)
                let label = FoldersClassifier.displayLabel(for: accessible, isCloudProvider: isCloud)
                let bookmark = try? accessible.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                return FolderProbeResult(
                    name: name,
                    displayLabel: label,
                    canonicalPath: canonical,
                    bookmarkData: bookmark,
                    isCloudProvider: isCloud
                )
            }
        }

        if let coordError {
            throw Self.classifyRefusal(error: coordError, isCloudProvider: isCloud)
        }
        return try probeResult.get()
    }

    func walk(bookmarkData: Data?, fallbackPath: String, isCloudProvider: Bool) throws -> FolderWalkOutcome {
        try self.walk(
            bookmarkData: bookmarkData,
            fallbackPath: fallbackPath,
            isCloudProvider: isCloudProvider,
            includeSoftwarePackages: false
        )
    }

    func walk(
        bookmarkData: Data?,
        fallbackPath: String,
        isCloudProvider: Bool,
        includeSoftwarePackages: Bool
    ) throws -> FolderWalkOutcome {
        try Task.checkCancellation()
        return try self.withResolvedRoot(
            bookmarkData: bookmarkData,
            fallbackPath: fallbackPath,
            isCloudProvider: isCloudProvider
        ) { accessible, refreshedBookmark in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: accessible.path, isDirectory: &isDir),
                  isDir.boolValue
            else {
                throw FolderWalkError.missing
            }
            let canonicalRoot = Self.canonicalPath(of: accessible)
            var rootStat = stat()
            guard stat(canonicalRoot, &rootStat) == 0 else { throw FolderWalkError.missing }
            var photoVolumes = FolderPhotoVolumes(rootDevice: rootStat.st_dev)
            var outcome = FolderWalkOutcome(
                files: [],
                unreadable: 0,
                deferredPartials: 0,
                placeholdersSkipped: 0,
                complete: true,
                refreshedBookmark: refreshedBookmark
            )

            struct BufferedFile {
                var url: URL
                var relPath: String
                var name: String
                var statBuf: stat
                var isDataless: Bool
            }

            struct ChildDirCandidate {
                var name: String
                var relPath: String
                var url: URL
                var canonicalPath: String
                var dev: dev_t
            }

            var bufferedFiles: [BufferedFile] = []
            var emptyDirs: [String] = []
            var phaseAShown: [String] = []
            var phaseASilent: [String] = []
            var stubPlaceholderPaths: [String] = []
            var partialPaths: [String] = []
            var visitedDirs: Set<String> = [canonicalRoot]
            let normRoot = FoldersClassifier.normalizedComparablePath(canonicalRoot)

            struct WalkFrame {
                let dirURL: URL
                let relPrefix: String
                let dirName: String
                let siblingDirs: [String]
                let siblingFiles: [String]
            }

            // Stage 1: iterative metadata-only directory traversal + Phase A pruning (zero file opens).
            var stack: [WalkFrame] = [
                WalkFrame(dirURL: accessible, relPrefix: "", dirName: "", siblingDirs: [], siblingFiles: []),
            ]
            while let frame = stack.popLast() {
                let dirURL = frame.dirURL
                let relPrefix = frame.relPrefix
                let dirName = frame.dirName
                let siblingDirs = frame.siblingDirs
                let siblingFiles = frame.siblingFiles

                try Task.checkCancellation()
                let children: [URL]
                do {
                    children = try Self.listDirectory(dirURL).sorted { $0.lastPathComponent < $1.lastPathComponent }
                } catch {
                    if relPrefix.isEmpty {
                        throw Self.classifyRefusal(error: error, isCloudProvider: isCloudProvider)
                    }
                    // Not listed yet (offline, provider busy): never treat as empty; try again next check.
                    outcome.unreadable += 1
                    if Self.isPermissionRefusal(error) { outcome.deniedFolders += 1 }
                    outcome.complete = false
                    outcome.deferredPaths.insert(relPrefix)
                    outcome.unreachablePrefixes.append(relPrefix)
                    continue
                }

                var childDirs: [String] = []
                var childFiles: [String] = []
                var dirCandidates: [ChildDirCandidate] = []
                var dirBufferedFiles: [BufferedFile] = []
                var dirStubTargets: [String] = []
                var dirSkipped: [String] = []
                var dirPartials: [String] = []
                var dirPhaseASilent: [String] = []
                var dirComplete = true

                for entryURL in children {
                    try Task.checkCancellation()
                    let name = entryURL.lastPathComponent
                    let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                    if FoldersClassifier.isICloudStubName(name) {
                        let original = String(name.dropFirst().dropLast(".icloud".count))
                        let targetRel = relPrefix.isEmpty ? original : "\(relPrefix)/\(original)"
                        dirStubTargets.append(targetRel)
                        if !FoldersClassifier.isJunkEntry(original) {
                            childFiles.append(original)
                        }
                        continue
                    }
                    if FoldersClassifier.isJunkEntry(name) {
                        continue
                    }
                    if FoldersClassifier.isPartialDownload(name) {
                        dirPartials.append(relPath)
                        continue
                    }

                    // Metadata only: lstat never downloads, even on an iCloud-only entry.
                    var lstatBuf = stat()
                    guard lstat(entryURL.path, &lstatBuf) == 0 else {
                        dirComplete = false
                        outcome.skippedPaths.insert(relPath)
                        outcome.unreachablePrefixes.append(relPath)
                        outcome.unreadable += 1
                        outcome.complete = false
                        continue
                    }

                    let isSymlink = (lstatBuf.st_mode & S_IFMT) == S_IFLNK
                    var statBuf = lstatBuf
                    if isSymlink {
                        let resolved = Self.canonicalPath(of: entryURL)
                        guard Self.isPath(resolved, confinedUnder: canonicalRoot) else {
                            continue
                        }
                        guard stat(entryURL.path, &statBuf) == 0 else {
                            // A link to something that is gone is no file, and will be there at every look.
                            let code = errno
                            if code == ENOENT || code == ENOTDIR || code == ELOOP { continue }
                            dirComplete = false
                            outcome.skippedPaths.insert(relPath)
                            outcome.unreachablePrefixes.append(relPath)
                            outcome.unreadable += 1
                            outcome.complete = false
                            continue
                        }
                    }

                    guard FoldersClassifier.isValidRelativePath(relPath) else {
                        continue
                    }

                    // Type before the dataless flag: a folder iCloud hasn't listed on this device
                    // is dataless too, and must still be walked.
                    let fileType = statBuf.st_mode & S_IFMT
                    if fileType == S_IFDIR {
                        // Short-circuit silent cache directories before package checks or descent.
                        if !includeSoftwarePackages && FolderSoftwarePackages.isSilentCacheDirName(name) {
                            childDirs.append(name)
                            dirPhaseASilent.append(relPath)
                            continue
                        }
                        // A package (a Pages document, an app, or a photo library package) is skipped.
                        if FolderPhotoMetadataConstants.isPhotoLibraryPackageDirectory(name)
                            || (try? entryURL.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
                        {
                            dirSkipped.append(relPath)
                            continue
                        }
                        let canonDir = Self.canonicalPath(of: entryURL)
                        let normDir = FoldersClassifier.normalizedComparablePath(canonDir)
                        if normDir == normRoot || normDir.hasPrefix(normRoot + "/") {
                            childDirs.append(name)
                            dirCandidates.append(ChildDirCandidate(
                                name: name,
                                relPath: relPath,
                                url: entryURL,
                                canonicalPath: canonDir,
                                dev: statBuf.st_dev
                            ))
                        }
                        continue
                    }

                    guard fileType == S_IFREG else {
                        continue
                    }

                    childFiles.append(name)
                    let isDataless = (statBuf.st_flags & Self.sfDataless) != 0
                        || self.isOnlyInICloudOverride?(relPath) == true
                    dirBufferedFiles.append(BufferedFile(
                        url: entryURL,
                        relPath: relPath,
                        name: name,
                        statBuf: statBuf,
                        isDataless: isDataless
                    ))
                }

                if !dirComplete && !relPrefix.isEmpty {
                    outcome.deferredPaths.insert(relPrefix)
                    outcome.unreachablePrefixes.append(relPrefix)
                    continue
                }

                if !includeSoftwarePackages && !relPrefix.isEmpty && dirComplete {
                    let cls: FolderImmediateDirClass
                    do {
                        cls = try FolderSoftwarePackages.classifyImmediateDir(
                            dirName: dirName,
                            childDirs: childDirs,
                            childFiles: childFiles,
                            siblingDirs: siblingDirs,
                            siblingFiles: siblingFiles
                        )
                    } catch {
                        throw FolderWalkError.detectorFailed
                    }
                    switch cls {
                    case .keep:
                        break
                    case .silentCache, .excludeEmptyPackage:
                        phaseASilent.append(relPrefix)
                        continue
                    case .excludePackage:
                        phaseAShown.append(relPrefix)
                        continue
                    }
                }

                phaseASilent.append(contentsOf: dirPhaseASilent)
                outcome.deferredPaths.formUnion(dirStubTargets)
                stubPlaceholderPaths.append(contentsOf: dirStubTargets)
                outcome.skippedPaths.formUnion(dirSkipped)
                partialPaths.append(contentsOf: dirPartials)
                bufferedFiles.append(contentsOf: dirBufferedFiles)

                if !relPrefix.isEmpty
                    && dirComplete
                    && childDirs.isEmpty
                    && childFiles.isEmpty
                    && dirStubTargets.isEmpty
                    && dirSkipped.isEmpty
                    && dirPartials.isEmpty
                {
                    emptyDirs.append(relPrefix)
                }

                for child in dirCandidates.reversed() {
                    if visitedDirs.insert(child.canonicalPath).inserted {
                        photoVolumes.directory(child.relPath, device: child.dev)
                        stack.append(WalkFrame(
                            dirURL: child.url,
                            relPrefix: child.relPath,
                            dirName: child.name,
                            siblingDirs: childDirs,
                            siblingFiles: childFiles
                        ))
                    }
                }
            }

            // Stage 2: Phase B tree detection & filtering before any file/header/xattr probe.
            if !includeSoftwarePackages {
                let phaseBStubPaths = stubPlaceholderPaths.filter {
                    !FoldersClassifier.isJunkEntry(($0 as NSString).lastPathComponent)
                }
                let phaseBHits: [FolderPackageHit]
                do {
                    phaseBHits = try FolderSoftwarePackages.detectTreePackages(
                        filePaths: bufferedFiles.map(\.relPath) + phaseBStubPaths,
                        emptyDirs: emptyDirs
                    )
                } catch {
                    throw FolderWalkError.detectorFailed
                }

                var phaseBShown: [String] = []
                var phaseBSilent: [String] = []
                for hit in phaseBHits {
                    if outcome.unreachablePrefixes.contains(where: { FolderSoftwarePackages.prefixesOverlapCI(hit.relPath, $0) }) {
                        continue
                    }
                    if hit.silent || hit.empty {
                        phaseBSilent.append(hit.relPath)
                    } else {
                        phaseBShown.append(hit.relPath)
                    }
                }

                let excluded = FolderSoftwarePackages.mergePackagePrefixesCI(phaseAShown + phaseBShown)
                let silent = FolderSoftwarePackages.mergePackagePrefixesCI(phaseASilent + phaseBSilent)
                    .filter { !FolderSoftwarePackages.pathUnderPrefixesCI($0, prefixes: excluded) }
                let retire = FolderSoftwarePackages.mergePackagePrefixesCI(excluded + silent)
                outcome.excludedPackages = excluded
                outcome.silentExcludedPackages = silent
                outcome.retirePackages = retire

                if !retire.isEmpty {
                    bufferedFiles.removeAll { FolderSoftwarePackages.pathUnderPrefixesCI($0.relPath, prefixes: retire) }
                    outcome.deferredPaths = outcome.deferredPaths.filter {
                        !FolderSoftwarePackages.pathUnderPrefixesCI($0, prefixes: retire)
                    }
                    outcome.skippedPaths = outcome.skippedPaths.filter {
                        !FolderSoftwarePackages.pathUnderPrefixesCI($0, prefixes: retire)
                    }
                    stubPlaceholderPaths.removeAll { FolderSoftwarePackages.pathUnderPrefixesCI($0, prefixes: retire) }
                    partialPaths.removeAll { FolderSoftwarePackages.pathUnderPrefixesCI($0, prefixes: retire) }
                }
            }

            outcome.placeholdersSkipped = stubPlaceholderPaths.count
            outcome.deferredPartials = partialPaths.count

            // Stage 3: post-filter volume attribution, xattr reads, and Glow/screenshot header probes
            // strictly on surviving non-package files.
            if outcome.retirePackages.isEmpty {
                outcome.mountedDirectories = photoVolumes.mounts
            } else {
                outcome.mountedDirectories = photoVolumes.mounts.filter { key, _ in
                    !FolderSoftwarePackages.pathUnderPrefixesCI(key, prefixes: outcome.retirePackages)
                }
            }

            for bf in bufferedFiles {
                try Task.checkCancellation()
                let entryURL = bf.url
                let relPath = bf.relPath
                let name = bf.name
                let statBuf = bf.statBuf
                let photoIdentity = photoVolumes.identify(statBuf, path: entryURL.path)
                let mtimeMs = Self.statMtimeMs(statBuf, fallback: nil)
                let sizeBytes = UInt64(max(0, statBuf.st_size))
                let ext = FoldersClassifier.extensionLower(for: name)

                if bf.isDataless {
                    let identity = FolderFileIdentity(
                        documentIdentifier: nil,
                        device: UInt64(bitPattern: Int64(statBuf.st_dev)),
                        inode: UInt64(statBuf.st_ino)
                    )
                    if GlowFeature.enabled, let ext,
                       FolderSupportedList.default.acceptedImageExtensions.contains(ext)
                        || FolderSupportedList.default.convertibleImageExtensions.contains(ext),
                       Self.inGlow(Self.statBirthMs(statBuf), mtimeMs)
                    {
                        // It is there, but it can't be told from a screenshot until it is downloaded.
                        outcome.deferredPaths.insert(relPath)
                        outcome.deferredIdentities[relPath] = identity
                        continue
                    }
                    // Only in iCloud. Its name, size and dates are real; its bytes stay untouched.
                    outcome.placeholdersSkipped += 1
                    outcome.files.append(FolderWalkedFile(
                        relPath: relPath,
                        identity: identity,
                        sizeBytes: sizeBytes,
                        mtimeMs: mtimeMs,
                        metadata: FolderPlatformMetadata(
                            sizeBytes: sizeBytes,
                            modifiedMs: mtimeMs,
                            createdMs: Self.statBirthMs(statBuf),
                            extensionLower: ext
                        ),
                        isScreenshot: false,
                        isPlaceholder: true,
                        photoBirth: photoIdentity.birth,
                        onMount: photoIdentity.onMount
                    ))
                    continue
                }

                let values = try? entryURL.resourceValues(forKeys: [
                    .documentIdentifierKey,
                    .contentModificationDateKey,
                    .creationDateKey,
                ])
                let docID: UInt64? = values?.documentIdentifier.flatMap { $0 > 0 ? UInt64($0) : nil }
                let identity = FolderFileIdentity(
                    documentIdentifier: docID,
                    device: UInt64(bitPattern: Int64(statBuf.st_dev)),
                    inode: UInt64(statBuf.st_ino)
                )
                let localMtimeMs = Self.statMtimeMs(statBuf, fallback: values?.contentModificationDate)
                let createdMs = values?.creationDate.map { Int64(($0.timeIntervalSince1970 * 1_000.0).rounded(.towardZero)) }
                let platformMeta = Self.collectMetadata(
                    at: entryURL, root: canonicalRoot,
                    sizeBytes: sizeBytes,
                    modifiedMs: localMtimeMs,
                    createdMs: createdMs,
                    extensionLower: ext
                )

                let isImageExt = ext.map {
                    FolderSupportedList.default.acceptedImageExtensions.contains($0)
                        || FolderSupportedList.default.convertibleImageExtensions.contains($0)
                } ?? false
                let header: ExtractedFolderPhotoMetadata?
                if isImageExt {
                    self.onInspectStillHeader?(relPath)
                    header = Self.inspectStillHeaderNonHydrating(at: entryURL, under: canonicalRoot)?.0
                } else {
                    header = nil
                }
                let isScreenshot = header?.hasScreenshotMark == true
                if GlowFeature.enabled, isScreenshot,
                   Self.inGlow(createdMs, localMtimeMs, header: header) {
                    outcome.skippedPaths.insert(relPath)
                    continue
                }
                outcome.files.append(FolderWalkedFile(
                    relPath: relPath,
                    identity: identity,
                    sizeBytes: sizeBytes,
                    mtimeMs: localMtimeMs,
                    metadata: platformMeta,
                    isScreenshot: isScreenshot,
                    isPlaceholder: false,
                    photoBirth: photoIdentity.birth,
                    onMount: photoIdentity.onMount
                ))
            }
            return outcome
        }
    }

    func readFile(bookmarkData: Data?, fallbackPath: String, relPath: String, maxBytes: UInt64) throws -> Data? {
        guard FoldersClassifier.isValidRelativePath(relPath) else { return nil }
        return try self.withResolvedRoot(
            bookmarkData: bookmarkData,
            fallbackPath: fallbackPath,
            isCloudProvider: false
        ) { accessible, _ in
            let fileURL = accessible.appendingPathComponent(relPath, isDirectory: false)
            guard Self.isParentConfined(fileURL: fileURL, underRoot: accessible) else { return nil }
            if Self.hidesGlowImage(fileURL, root: Self.canonicalPath(of: accessible)) { return nil }
            return Self.readLocalNonHydrating(at: fileURL, under: Self.canonicalPath(of: accessible), maxBytes: maxBytes)
        }
    }

    func fileExists(bookmarkData: Data?, fallbackPath: String, relPath: String, requireLocal: Bool) -> Bool {
        guard FoldersClassifier.isValidRelativePath(relPath) else { return false }
        let exists = try? self.withResolvedRoot(
            bookmarkData: bookmarkData,
            fallbackPath: fallbackPath,
            isCloudProvider: false
        ) { accessible, _ -> Bool in
            let fileURL = accessible.appendingPathComponent(relPath, isDirectory: false)
            guard Self.isParentConfined(fileURL: fileURL, underRoot: accessible) else { return false }
            var st = stat()
            guard lstat(fileURL.path, &st) == 0 else { return false }
            if requireLocal && (st.st_flags & Self.sfDataless) != 0 { return false }
            return (st.st_mode & S_IFMT) == S_IFREG
        }
        return exists ?? false
    }

    func fileMetadata(bookmarkData: Data?, fallbackPath: String, relPath: String) -> FolderPlatformMetadata? {
        guard FoldersClassifier.isValidRelativePath(relPath) else { return nil }
        return try? self.withResolvedRoot(
            bookmarkData: bookmarkData,
            fallbackPath: fallbackPath,
            isCloudProvider: false
        ) { accessible, _ -> FolderPlatformMetadata? in
            let fileURL = accessible.appendingPathComponent(relPath, isDirectory: false)
            guard Self.isParentConfined(fileURL: fileURL, underRoot: accessible) else { return nil }
            var st = stat()
            guard lstat(fileURL.path, &st) == 0,
                  (st.st_flags & Self.sfDataless) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG
            else { return nil }
            let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let mtimeMs = Self.statMtimeMs(st, fallback: values?.contentModificationDate)
            let createdMs = values?.creationDate.map { Int64(($0.timeIntervalSince1970 * 1_000.0).rounded(.towardZero)) }
            let ext = FoldersClassifier.extensionLower(for: fileURL.lastPathComponent)
            return Self.collectMetadata(
                at: fileURL, root: Self.canonicalPath(of: accessible),
                sizeBytes: UInt64(max(0, st.st_size)),
                modifiedMs: mtimeMs,
                createdMs: createdMs,
                extensionLower: ext
            )
        }
    }

    func fetchFromCloud(bookmarkData: Data?, fallbackPath: String, relPath: String, timeout: TimeInterval) -> Bool {
        self.fetchFromCloudResult(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, timeout: timeout) != .failed
    }

    func fetchFromCloudResult(bookmarkData: Data?, fallbackPath: String, relPath: String, timeout: TimeInterval) -> FolderCloudFetchResult {
        guard FoldersClassifier.isValidRelativePath(relPath),
              let rootURL = try? Self.resolveRootURL(bookmarkData: bookmarkData, fallbackPath: fallbackPath)
        else { return .failed }
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                rootURL.stopAccessingSecurityScopedResource()
            }
        }
        let fileURL = rootURL.appendingPathComponent(relPath, isDirectory: false)
        guard Self.isParentConfined(fileURL: fileURL, underRoot: rootURL) else { return .failed }
        var before = stat()
        guard lstat(fileURL.path, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG else { return .failed }
        if (before.st_flags & Self.sfDataless) == 0 { return .alreadyLocal }

        // One file, one coordinator, with a watchdog: iCloud downloads it before the reader runs.
        let coordinator = NSFileCoordinator()
        let watchdog = FolderCoordinatorWatchdog(coordinator)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            watchdog.fire()
        }
        var coordError: NSError?
        var outcome: FolderCloudFetchResult = .failed
        coordinator.coordinate(readingItemAt: fileURL, options: .withoutChanges, error: &coordError) { url in
            var coordBefore = stat()
            if lstat(url.path, &coordBefore) == 0,
               (coordBefore.st_mode & S_IFMT) == S_IFREG,
               (coordBefore.st_flags & Self.sfDataless) == 0
            {
                outcome = .alreadyLocal
                return
            }
            let local = (try? Self.withMaterialization(true) {
                let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { return false }
                defer { close(fd) }
                var byte: UInt8 = 0
                _ = read(fd, &byte, 1)
                var after = stat()
                return fstat(fd, &after) == 0 && (after.st_flags & Self.sfDataless) == 0
            }) ?? false
            outcome = local ? .downloaded : .failed
        }
        watchdog.finish()
        guard coordError == nil else { return .failed }
        return outcome
    }

    func releaseCloudDownload(bookmarkData: Data?, fallbackPath: String, relPath: String, sizeBytes: UInt64, mtimeMs: Int64) {
        self.onReleaseCloudDownload?(relPath)
        guard FoldersClassifier.isValidRelativePath(relPath),
              let rootURL = try? Self.resolveRootURL(bookmarkData: bookmarkData, fallbackPath: fallbackPath)
        else { return }
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                rootURL.stopAccessingSecurityScopedResource()
            }
        }
        let fileURL = rootURL.appendingPathComponent(relPath, isDirectory: false)
        guard Self.isParentConfined(fileURL: fileURL, underRoot: rootURL) else { return }
        var st = stat()
        // Only the exact copy this app downloaded and read; an edit since then stays put.
        guard lstat(fileURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_flags & Self.sfDataless) == 0,
              UInt64(max(0, st.st_size)) == sizeBytes,
              Self.statMtimeMs(st, fallback: nil) == mtimeMs
        else { return }
        try? FileManager.default.evictUbiquitousItem(at: fileURL)
    }

    // MARK: - Internal helpers

    /// List one folder's entries. A folder iCloud hasn't listed on this device is dataless; listing it
    /// fetches its entries' names, sizes and dates, never their contents, so materialization is on for
    /// that one call only and off everywhere else in a walk.
    private static func listDirectory(_ dirURL: URL) throws -> [URL] {
        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .isPackageKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey,
            .documentIdentifierKey,
        ]
        var st = stat()
        let unlisted = lstat(dirURL.path, &st) == 0 && (st.st_flags & Self.sfDataless) != 0
        guard unlisted else {
            return try FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [])
        }
        return try Self.withMaterialization(true) {
            try FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [])
        }
    }

    /// Run `body` with this thread's dataless materialization set, then put the previous setting back.
    private static func withMaterialization<T>(_ on: Bool, _ body: () throws -> T) throws -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, scope)
        let wanted = on ? IOPOL_MATERIALIZE_DATALESS_FILES_ON : IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        guard previous >= 0, setiopolicy_np(type, scope, wanted) == 0 else {
            throw FolderWalkError.refusedProvider
        }
        defer { _ = setiopolicy_np(type, scope, previous) }
        return try body()
    }

    private static func resolveRootURL(bookmarkData: Data?, fallbackPath: String) throws -> URL {
        guard let bookmarkData else {
            return URL(fileURLWithPath: fallbackPath, isDirectory: true)
        }
        var stale = false
        return try URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withoutUI, .withoutImplicitStartAccessing],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
    }

    private static func inGlow(_ created: Int64?, _ modified: Int64, header: ExtractedFolderPhotoMetadata? = nil) -> Bool {
        if let header {
            let capture: Date?
            switch header.captureTime {
            case .exactInstant(let value, _, _, _):
                capture = try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")))
            case .localWallTime(let local, _, _):
                capture = try? Date(local, strategy: Date.ISO8601FormatStyle(timeZone: .current).year().month().day().time(includingFractionalSeconds: local.contains(".")))
            case .missing: capture = nil
            }
            if let capture, GlowIsolation.hidesScreenshot(capture) { return true }
        }
        return [created, modified].compactMap { $0 }.contains {
            GlowIsolation.hidesScreenshot(Date(timeIntervalSince1970: Double($0) / 1000))
        }
    }

    private static func statBirthMs(_ st: stat) -> Int64? {
        let sec = Int64(st.st_birthtimespec.tv_sec)
        guard sec > 0 else { return nil }
        return sec * 1_000 + Int64(st.st_birthtimespec.tv_nsec) / 1_000_000
    }

    private func withResolvedRoot<T>(
        bookmarkData: Data?,
        fallbackPath: String,
        isCloudProvider: Bool,
        body: (URL, Data?) throws -> T
    ) throws -> T {
        let rootURL: URL
        var stale = false
        if let bookmarkData {
            do {
                rootURL = try URL(
                    resolvingBookmarkData: bookmarkData,
                    options: [.withoutUI, .withoutImplicitStartAccessing],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                )
            } catch {
                throw FolderWalkError.bookmarkInvalid
            }
        } else {
            rootURL = URL(fileURLWithPath: fallbackPath, isDirectory: true)
        }

        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                rootURL.stopAccessingSecurityScopedResource()
            }
        }

        var coordError: NSError?
        var innerResult: Result<T, Error> = .failure(FolderWalkError.bookmarkInvalid)
        NSFileCoordinator().coordinate(readingItemAt: rootURL, options: .withoutChanges, error: &coordError) { accessible in
            innerResult = Result {
                try Task.checkCancellation()
                // Eviction after a successful metadata probe must never trigger a download.
                let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
                let scope = IOPOL_SCOPE_THREAD
                let previous = getiopolicy_np(type, scope)
                guard previous >= 0, setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
                    throw FolderWalkError.refusedProvider
                }
                defer { _ = setiopolicy_np(type, scope, previous) }
                let refreshed: Data? = stale ? (try? accessible.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )) : nil
                return try body(accessible, refreshed)
            }
        }
        if let coordError {
            throw Self.classifyRefusal(error: coordError, isCloudProvider: isCloudProvider)
        }
        return try innerResult.get()
    }

    private static func readLocalNonHydrating(at url: URL, under root: String, maxBytes: UInt64) -> Data? {
        var lstatBuf = stat()
        guard lstat(url.path, &lstatBuf) == 0 else { return nil }
        if (lstatBuf.st_flags & Self.sfDataless) != 0 { return nil }
        if (lstatBuf.st_mode & S_IFMT) == S_IFLNK { return nil }

        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        guard Self.isPath(String(cString: resolved), confinedUnder: root) else { return nil }
        let fd = open(resolved, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_flags & Self.sfDataless) == 0,
              st.st_size >= 0,
              UInt64(st.st_size) <= maxBytes
        else { return nil }

        let expected = Int(st.st_size)
        var data = Data()
        data.reserveCapacity(min(expected, 1_048_576))
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                if UInt64(data.count + n) > maxBytes {
                    return nil
                }
                data.append(contentsOf: buffer[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        var finalStat = stat()
        guard fstat(fd, &finalStat) == 0, finalStat.st_size == st.st_size,
              finalStat.st_mtimespec.tv_sec == st.st_mtimespec.tv_sec,
              finalStat.st_mtimespec.tv_nsec == st.st_mtimespec.tv_nsec,
              finalStat.st_nlink > 0, data.count == expected else { return nil }
        return data
    }

    private static func statMtimeMs(_ st: stat, fallback: Date?) -> Int64 {
        let sec = Int64(st.st_mtimespec.tv_sec)
        let nsec = Int64(st.st_mtimespec.tv_nsec)
        if sec > 0 {
            return sec * 1_000 + nsec / 1_000_000
        }
        if let fallback {
            return Int64((fallback.timeIntervalSince1970 * 1_000.0).rounded(.towardZero))
        }
        return 0
    }

    private static func isPath(_ candidateCanonical: String, confinedUnder rootCanonical: String) -> Bool {
        let normRoot = FoldersClassifier.normalizedComparablePath(rootCanonical)
        let normCandidate = FoldersClassifier.normalizedComparablePath(candidateCanonical)
        return normCandidate == normRoot || normCandidate.hasPrefix(normRoot + "/")
    }

    private static func isParentConfined(fileURL: URL, underRoot rootURL: URL) -> Bool {
        let rootCanonical = Self.canonicalPath(of: rootURL)
        let parentCanonical = Self.canonicalPath(of: fileURL.deletingLastPathComponent())
        return Self.isPath(parentCanonical, confinedUnder: rootCanonical)
    }

    private static func canonicalPath(of url: URL) -> String {
        if let resolved = realpath(url.path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        if let values = try? url.resourceValues(forKeys: [.canonicalPathKey]),
           let canon = values.canonicalPath, !canon.isEmpty
        {
            return canon
        }
        return url.standardizedFileURL.path
    }

    static func detectCloudProvider(url: URL) -> Bool {
        let lower = url.path.lowercased()
        if lower.contains("file provider storage")
            || lower.contains("livefiles")
            || lower.contains("mobile documents")
            || lower.contains("com~apple~clouddocs")
        {
            return true
        }
        if let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .volumeIsLocalKey]) {
            if values.isUbiquitousItem == true { return true }
            if values.volumeIsLocal == false { return true }
        }
        return false
    }

    private static func isPermissionRefusal(_ error: Error) -> Bool {
        let nsError = error as NSError
        return (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError)
            || (nsError.domain == NSPOSIXErrorDomain && [EACCES, EPERM].contains(Int32(nsError.code)))
    }

    private static func classifyRefusal(error: Error, isCloudProvider: Bool) -> FolderWalkError {
        if error is CancellationError {
            return .cancelled
        }
        if let walkError = error as? FolderWalkError {
            return walkError
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            return .missing
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return .missing
        }
        if isCloudProvider || nsError.domain == "NSFileProviderErrorDomain" {
            return .refusedProvider
        }
        return .refusedLocal
    }

    /// Best-effort read of macOS/iOS download origin extended attributes (`kMDItemWhereFroms` and `com.apple.quarantine`).
    static func collectMetadata(
        at url: URL, root: String,
        sizeBytes: UInt64,
        modifiedMs: Int64,
        createdMs: Int64?,
        extensionLower: String?
    ) -> FolderPlatformMetadata {
        var meta = FolderPlatformMetadata(
            sizeBytes: sizeBytes,
            modifiedMs: modifiedMs,
            createdMs: createdMs,
            extensionLower: extensionLower
        )

        guard let resolved = realpath(url.path, nil) else { return meta }
        defer { free(resolved) }
        guard Self.isPath(String(cString: resolved), confinedUnder: root) else { return meta }
        let fd = open(resolved, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return meta }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG,
              (opened.st_flags & Self.sfDataless) == 0 else { return meta }

        if let rawWhere = Self.readXattr(fd: fd, name: "com.apple.metadata:kMDItemWhereFroms"),
           let plist = try? PropertyListSerialization.propertyList(from: rawWhere, options: [], format: nil) as? [String]
        {
            let cleaned = plist
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(16)
            if !cleaned.isEmpty {
                let list = Array(cleaned)
                meta.whereFroms = list
                meta.originURL = list.first
                if list.count > 1 {
                    meta.referrerURL = list[1]
                }
            }
        }

        if let rawQuarantine = Self.readXattr(fd: fd, name: "com.apple.quarantine"),
           let text = String(data: rawQuarantine, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty
        {
            meta.quarantine = String(text.prefix(512))
            let parts = text.split(separator: ";", omittingEmptySubsequences: false)
            if parts.count >= 3 {
                let agent = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !agent.isEmpty {
                    meta.downloadedBy = String(agent.prefix(128))
                }
            }
        }

        return meta
    }

    private static func readXattr(fd: Int32, name: String) -> Data? {
        let size = fgetxattr(fd, name, nil, 0, 0, 0)
        guard size > 0, size <= 16_384 else { return nil }
        var data = Data(count: size)
        let readCount = data.withUnsafeMutableBytes { buf in
            fgetxattr(fd, name, buf.baseAddress, size, 0, 0)
        }
        guard readCount > 0 else { return nil }
        if readCount < size {
            data.removeSubrange(readCount..<size)
        }
        return data
    }

    // MARK: - Bounded Non-Hydrating Photo Helpers (`FolderPhotoEdgeIOS`)

    private static func hidesGlowImage(_ url: URL, root: String) -> Bool {
        guard GlowFeature.enabled,
              let header = Self.inspectStillHeaderNonHydrating(at: url, under: root)?.0,
              header.hasScreenshotMark else { return false }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return true }
        return Self.inGlow(Self.statBirthMs(info), Self.statMtimeMs(info, fallback: nil), header: header)
    }

    private static func inspectStillHeaderNonHydrating(
        at url: URL,
        under root: String
    ) -> (ExtractedFolderPhotoMetadata, UInt64)? {
        var lstatBuf = stat()
        guard lstat(url.path, &lstatBuf) == 0,
              (lstatBuf.st_flags & Self.sfDataless) == 0,
              (lstatBuf.st_mode & S_IFMT) != S_IFLNK
        else { return nil }
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        guard Self.isPath(String(cString: resolved), confinedUnder: root) else { return nil }

        let fd = open(resolved, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_flags & Self.sfDataless) == 0,
              st.st_size > 0
        else { return nil }

        let inspected = FolderPhotoPOSIXFileProcessor.inspectStillHeader(
            fd: fd,
            fileLength: UInt64(st.st_size)
        )
        guard case .extracted(let extracted) = inspected.outcome else {
            return nil
        }
        return (extracted, inspected.bytesRead)
    }

    func statPhotoFile(bookmarkData: Data?, fallbackPath: String, relPath: String) -> FolderPhotoFileStat {
        if let override = self.statPhotoOverride {
            return override(bookmarkData, fallbackPath, relPath)
        }
        guard FoldersClassifier.isValidRelativePath(relPath) else { return .unavailable }
        do {
            return try self.withResolvedRoot(
                bookmarkData: bookmarkData,
                fallbackPath: fallbackPath,
                isCloudProvider: false
            ) { accessible, _ -> FolderPhotoFileStat in
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: accessible.path, isDirectory: &isDir),
                      isDir.boolValue
                else { return .unmounted }
                let fileURL = accessible.appendingPathComponent(relPath, isDirectory: false)
                guard Self.isParentConfined(fileURL: fileURL, underRoot: accessible) else {
                    return .unavailable
                }
                var st = stat()
                guard lstat(fileURL.path, &st) == 0 else {
                    return errno == ENOENT ? .missing : .unavailable
                }
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    return .unavailable
                }
                guard (st.st_mode & S_IFMT) == S_IFREG else {
                    return .unavailable
                }
                let isPlaceholder = (st.st_flags & Self.sfDataless) != 0
                let ino = FolderPhotoInode(
                    device: UInt64(bitPattern: Int64(st.st_dev)),
                    inode: UInt64(st.st_ino)
                )
                return .present(
                    inode: ino,
                    sizeBytes: UInt64(max(0, st.st_size)),
                    mtimeMs: Self.statMtimeMs(st, fallback: nil),
                    resident: !isPlaceholder,
                    isPlaceholder: isPlaceholder
                )
            }
        } catch let err as FolderWalkError {
            switch err {
            case .missing, .bookmarkInvalid, .refusedProvider, .refusedLocal:
                return .unmounted
            case .detectorFailed, .cancelled:
                return .unavailable
            }
        } catch {
            return .unmounted
        }
    }

    func inspectPhotoHeader(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        sidecarPath: String?,
        sidecarState: PhotoSidecarPairingState
    ) -> (outcome: FolderPhotoEdgeMetadataResult, bytesRead: UInt64) {
        guard FoldersClassifier.isValidRelativePath(relPath) else { return (.unavailable, 0) }
        do {
            return try self.withResolvedRoot(
                bookmarkData: bookmarkData,
                fallbackPath: fallbackPath,
                isCloudProvider: false
            ) { accessible, _ in
                let canonicalRoot = Self.canonicalPath(of: accessible)
                let fileURL = accessible.appendingPathComponent(relPath, isDirectory: false)
                guard Self.isParentConfined(fileURL: fileURL, underRoot: accessible),
                      !Self.hidesGlowImage(fileURL, root: canonicalRoot) else {
                    return (.unavailable, 0)
                }
                var lstatBuf = stat()
                guard lstat(fileURL.path, &lstatBuf) == 0 else {
                    return (.unavailable, 0)
                }
                if (lstatBuf.st_flags & Self.sfDataless) != 0 {
                    return (.cloudOnly, 0)
                }
                if (lstatBuf.st_mode & S_IFMT) != S_IFREG {
                    return (.unavailable, 0)
                }
                guard let resolved = realpath(fileURL.path, nil) else { return (.unavailable, 0) }
                defer { free(resolved) }
                guard Self.isPath(String(cString: resolved), confinedUnder: canonicalRoot) else {
                    return (.unavailable, 0)
                }
                let fd = open(resolved, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { return (.unavailable, 0) }
                defer { close(fd) }

                var st = stat()
                guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                    return (.unavailable, 0)
                }
                if (st.st_flags & Self.sfDataless) != 0 {
                    return (.cloudOnly, 0)
                }
                guard st.st_size > 0 else { return (.notSupportedStill, 0) }
                return FolderPhotoPOSIXFileProcessor.inspectStillHeader(
                    fd: fd,
                    fileLength: UInt64(st.st_size),
                    sidecarState: sidecarState,
                    readSidecar: {
                        guard let sidecarPath, FoldersClassifier.isValidRelativePath(sidecarPath) else {
                            return nil
                        }
                        let sidecarURL = accessible.appendingPathComponent(sidecarPath, isDirectory: false)
                        guard Self.isParentConfined(fileURL: sidecarURL, underRoot: accessible) else {
                            return nil
                        }
                        return Self.readLocalNonHydrating(
                            at: sidecarURL,
                            under: canonicalRoot,
                            maxBytes: FolderPhotoMetadataConstants.maxSidecarBytes
                        )
                    }
                )
            }
        } catch {
            return (.unavailable, 0)
        }
    }

    func preparePhotoPreview512(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        maxEdge: Int,
        maxBytes: UInt64,
        allowRemote: Bool,
        timeout: TimeInterval
    ) -> Result<FolderPhotoPreparedPayload, FolderPhotoPrepareFailure> {
        guard FoldersClassifier.isValidRelativePath(relPath) else { return .failure(.unavailable) }
        var downloaded = false
        switch self.statPhotoFile(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath) {
        case .unmounted:
            return .failure(.unmounted)
        case .missing:
            return .failure(.missing)
        case .unavailable:
            return .failure(.unavailable)
        case .present(_, _, _, _, let isPlaceholder):
            if isPlaceholder {
                guard allowRemote else { return .failure(.cloudWaiting) }
                switch self.fetchFromCloudResult(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, timeout: timeout) {
                case .downloaded:
                    downloaded = true
                case .alreadyLocal:
                    downloaded = false
                case .failed:
                    return .failure(.cloudWaiting)
                }
            }
        }

        do {
            return try self.withResolvedRoot(
                bookmarkData: bookmarkData,
                fallbackPath: fallbackPath,
                isCloudProvider: false
            ) { accessible, _ in
                let canonicalRoot = Self.canonicalPath(of: accessible)
                let fileURL = accessible.appendingPathComponent(relPath, isDirectory: false)
                guard Self.isParentConfined(fileURL: fileURL, underRoot: accessible),
                      !Self.hidesGlowImage(fileURL, root: canonicalRoot) else {
                    return .failure(.unavailable)
                }
                var lstatBuf = stat()
                guard lstat(fileURL.path, &lstatBuf) == 0 else {
                    return errno == ENOENT ? .failure(.missing) : .failure(.unavailable)
                }
                if (lstatBuf.st_flags & Self.sfDataless) != 0 { return .failure(.cloudWaiting) }
                guard (lstatBuf.st_mode & S_IFMT) == S_IFREG else { return .failure(.unavailable) }
                guard let resolvedPtr = realpath(fileURL.path, nil) else { return .failure(.unavailable) }
                defer { free(resolvedPtr) }
                let resolvedPath = String(cString: resolvedPtr)
                guard Self.isPath(resolvedPath, confinedUnder: canonicalRoot) else { return .failure(.unavailable) }

                let fd = open(resolvedPath, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { return .failure(.unavailable) }
                defer { close(fd) }

                var beforeSt = stat()
                guard fstat(fd, &beforeSt) == 0, (beforeSt.st_mode & S_IFMT) == S_IFREG else {
                    return .failure(.unavailable)
                }
                if (beforeSt.st_flags & Self.sfDataless) != 0 { return .failure(.cloudWaiting) }

                let result = FolderPhotoPOSIXFileProcessor.preparePreview512(
                    fd: fd,
                    resolvedPath: resolvedPath,
                    beforeStat: beforeSt,
                    maxEdge: maxEdge,
                    maxBytes: maxBytes,
                    downloadedFromCloud: downloaded
                )
                if case .failure(let err) = result, downloaded, err == .exceedsMaxBytes || err == .decodeFailed {
                    self.releaseCloudDownload(
                        bookmarkData: bookmarkData,
                        fallbackPath: fallbackPath,
                        relPath: relPath,
                        sizeBytes: UInt64(max(0, beforeSt.st_size)),
                        mtimeMs: Self.statMtimeMs(beforeSt, fallback: nil)
                    )
                }
                return result
            }
        } catch {
            return .failure(.unmounted)
        }
    }

    func readPhotoOriginal(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        maxBytes: UInt64,
        allowRemote: Bool,
        timeout: TimeInterval
    ) -> Result<FolderPhotoPreparedPayload, FolderPhotoPrepareFailure> {
        guard FoldersClassifier.isValidRelativePath(relPath) else { return .failure(.unavailable) }
        var downloaded = false
        switch self.statPhotoFile(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath) {
        case .unmounted:
            return .failure(.unmounted)
        case .missing:
            return .failure(.missing)
        case .unavailable:
            return .failure(.unavailable)
        case .present(_, let sizeBytes, _, _, let isPlaceholder):
            if sizeBytes > maxBytes { return .failure(.exceedsMaxBytes) }
            if isPlaceholder {
                guard allowRemote else { return .failure(.cloudWaiting) }
                switch self.fetchFromCloudResult(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, timeout: timeout) {
                case .downloaded:
                    downloaded = true
                case .alreadyLocal:
                    downloaded = false
                case .failed:
                    return .failure(.cloudWaiting)
                }
            }
        }
        do {
            return try self.withResolvedRoot(
                bookmarkData: bookmarkData,
                fallbackPath: fallbackPath,
                isCloudProvider: false
            ) { accessible, _ in
                let canonicalRoot = Self.canonicalPath(of: accessible)
                let fileURL = accessible.appendingPathComponent(relPath, isDirectory: false)
                guard Self.isParentConfined(fileURL: fileURL, underRoot: accessible),
                      !Self.hidesGlowImage(fileURL, root: canonicalRoot) else {
                    return .failure(.unavailable)
                }
                var lstatBuf = stat()
                guard lstat(fileURL.path, &lstatBuf) == 0 else {
                    return errno == ENOENT ? .failure(.missing) : .failure(.unavailable)
                }
                if (lstatBuf.st_flags & Self.sfDataless) != 0 { return .failure(.cloudWaiting) }
                guard (lstatBuf.st_mode & S_IFMT) == S_IFREG else { return .failure(.unavailable) }
                guard let resolvedPtr = realpath(fileURL.path, nil) else { return .failure(.unavailable) }
                defer { free(resolvedPtr) }
                let resolvedPath = String(cString: resolvedPtr)
                guard Self.isPath(resolvedPath, confinedUnder: canonicalRoot) else { return .failure(.unavailable) }

                let fd = open(resolvedPath, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { return .failure(.unavailable) }
                defer { close(fd) }

                var beforeSt = stat()
                guard fstat(fd, &beforeSt) == 0, (beforeSt.st_mode & S_IFMT) == S_IFREG else {
                    return .failure(.unavailable)
                }
                if (beforeSt.st_flags & Self.sfDataless) != 0 { return .failure(.cloudWaiting) }

                let result = FolderPhotoPOSIXFileProcessor.readOriginal(
                    fd: fd,
                    resolvedPath: resolvedPath,
                    beforeStat: beforeSt,
                    maxBytes: maxBytes,
                    downloadedFromCloud: downloaded
                )
                if case .failure(.exceedsMaxBytes) = result, downloaded {
                    self.releaseCloudDownload(
                        bookmarkData: bookmarkData,
                        fallbackPath: fallbackPath,
                        relPath: relPath,
                        sizeBytes: UInt64(max(0, beforeSt.st_size)),
                        mtimeMs: Self.statMtimeMs(beforeSt, fallback: nil)
                    )
                }
                return result
            }
        } catch {
            return .failure(.unmounted)
        }
    }
}

/// Cancels a coordinated read that is still waiting when its time is up.
private nonisolated final class FolderCoordinatorWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private let coordinator: NSFileCoordinator
    private var done = false

    init(_ coordinator: NSFileCoordinator) {
        self.coordinator = coordinator
    }

    func fire() {
        self.lock.withLock {
            if !self.done {
                self.coordinator.cancel()
            }
        }
    }

    func finish() {
        self.lock.withLock { self.done = true }
    }
}
