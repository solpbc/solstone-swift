// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreGraphics
import Foundation
import ImageIO
import os
import SolstoneMobile
import SolstonePhotosCore
import UniformTypeIdentifiers
import XCTest
@testable import solstone_swift

private nonisolated final class SoftwarePkgClock: FolderClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int64
    var timeZone: TimeZone { TimeZone(secondsFromGMT: 0)! }

    init(ms: Int64) { self.ms = ms }

    func nowMs() -> Int64 { self.lock.withLock { self.ms } }
    func offsetSeconds(at ms: Int64) -> Int { 0 }
    func advance(ms delta: Int64) { self.lock.withLock { self.ms += delta } }
}

private nonisolated final class SoftwarePkgTransport: FoldersTransport, @unchecked Sendable {
    private let lock = NSLock()
    var folderCapability: Bool? = true
    var folderPhotosCapability: Bool? = true
    var supported: FolderSupportedList? = .default
    var facets: (FolderFacetsAvailability, [FolderFacet]) = (.ready, [])

    var uploadedSegments: [FolderSegmentDelivery] = []
    var scanStarts: [FolderPhotoScanStartRequest] = []
    var scanBatches: [FolderPhotoScanBatchRequest] = []
    var scanFinishes: [FolderPhotoScanFinishRequest] = []
    var scanChanges: [FolderPhotoScanChangesRequest] = []
    var uploadedPixels: [(filename: String, bytes: Data, meta: MetaPhotoUpload, capturedAt: String?)] = []

    var deviceCID: String = "cid-ios-swpkg"
    var statusOverride: PhotoCollectionStatus?
    var wantedQueue: [FolderPhotoWantedResponse] = []
    var onFetchWanted: (@Sendable () async -> Void)?
    var onUploadSegment: (@Sendable (FolderSegmentDelivery) async -> Void)?

    private func defaultStatus(folderID: String) -> PhotoCollectionStatus {
        if let override = self.statusOverride { return override }
        return PhotoCollectionStatus(
            collection: .folder(deviceCID: self.deviceCID, folderID: folderID),
            state: "active",
            substate: "steady",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(scannedTotal: 1, available: 1)
        )
    }

    func checkCapability() async -> Bool? { self.lock.withLock { self.folderCapability } }
    func checkCapabilities() async -> (folder: Bool?, folderPhotos: Bool?) {
        self.lock.withLock { (self.folderCapability, self.folderPhotosCapability) }
    }
    func fetchFacets() async -> (FolderFacetsAvailability, [FolderFacet]) { self.lock.withLock { self.facets } }
    func fetchSupported() async -> FolderSupportedList? { self.lock.withLock { self.supported } }
    func fetchEstimate(folderID: String, items: [FolderEstimateItem]) async -> FolderBackfillEstimate? {
        FolderBackfillEstimate(segments: 1, days: 1, thoughts: items.filter(\.hasContent).count, alreadyInJournal: 0, fromJournal: true)
    }

    func uploadSegment(
        _ delivery: FolderSegmentDelivery,
        supported: FolderSupportedList,
        canSend: @escaping @Sendable () async -> Bool,
        readContent: @escaping @Sendable (FolderStagedContentFile) -> Data?
    ) async -> FolderDeliveryOutcome {
        let hook: (@Sendable (FolderSegmentDelivery) async -> Void)? = self.lock.withLock {
            let h = self.onUploadSegment
            self.onUploadSegment = nil
            return h
        }
        if let hook { await hook(delivery) }
        guard await canSend() else { return .hold }
        for staged in delivery.contentFiles { _ = readContent(staged) }
        self.lock.withLock { self.uploadedSegments.append(delivery) }
        return .delivered
    }

    func postFolderPhotoScanStart(_ request: FolderPhotoScanStartRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanStartResponse> {
        self.lock.withLock {
            self.scanStarts.append(request)
            return .ok(FolderPhotoScanStartResponse(ok: true, collection: .folder(deviceCID: self.deviceCID, folderID: request.folderID)))
        }
    }

    func postFolderPhotoScanBatch(_ request: FolderPhotoScanBatchRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanBatchResponse> {
        self.lock.withLock {
            self.scanBatches.append(request)
            return .ok(FolderPhotoScanBatchResponse(ok: true, accepted: request.candidates.count))
        }
    }

    func postFolderPhotoScanFinish(_ request: FolderPhotoScanFinishRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanFinishResponse> {
        self.lock.withLock {
            self.scanFinishes.append(request)
            return .ok(FolderPhotoScanFinishResponse(
                ok: true,
                selectionRevision: "srev-1",
                status: self.defaultStatus(folderID: request.folderID)
            ))
        }
    }

    func postFolderPhotoScanChanges(_ request: FolderPhotoScanChangesRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanChangesResponse> {
        self.lock.withLock {
            self.scanChanges.append(request)
            return .ok(FolderPhotoScanChangesResponse(
                ok: true,
                selectionRevision: "srev-2",
                status: self.defaultStatus(folderID: request.folderID)
            ))
        }
    }

    func postFolderPhotoConfigure(_ request: FolderPhotoConfigureRequest) async -> FolderPhotoHTTPResult<PhotoCollectionStatus> {
        .ok(self.defaultStatus(folderID: request.folderID))
    }

    func fetchFolderPhotoStatus(folderID: String) async -> FolderPhotoHTTPResult<FolderPhotoStatusResponse> {
        .ok(FolderPhotoStatusResponse(ok: true, status: self.defaultStatus(folderID: folderID)))
    }

    func fetchFolderPhotoWanted(folderID: String, limit: Int) async -> FolderPhotoHTTPResult<FolderPhotoWantedResponse> {
        let hook: (@Sendable () async -> Void)? = self.lock.withLock {
            let h = self.onFetchWanted
            self.onFetchWanted = nil
            return h
        }
        if let hook { await hook() }
        return self.lock.withLock {
            if !self.wantedQueue.isEmpty {
                return .ok(self.wantedQueue.removeFirst())
            }
            return .ok(FolderPhotoWantedResponse(
                collection: .folder(deviceCID: self.deviceCID, folderID: folderID),
                wanted: []
            ))
        }
    }

    func postFolderPhotoNonCopy(_ request: PhotoNonCopyReport) async -> FolderPhotoHTTPResult<FolderPhotoNonCopyResponse> {
        .ok(FolderPhotoNonCopyResponse(ok: true, status: request.status.rawValue, candidateID: request.candidateID, wantedRevision: request.wantedRevision))
    }

    func uploadFolderPhotoPixels(
        filename: String,
        bytes: Data,
        metaPhoto: MetaPhotoUpload,
        capturedAt: String?,
        canSend: @escaping @Sendable () async -> Bool
    ) async -> FolderPhotoPixelUploadResult {
        guard await canSend() else { return .retryable(statusCode: nil, retryAfterMs: nil) }
        self.lock.withLock { self.uploadedPixels.append((filename, bytes, metaPhoto, capturedAt)) }
        return .ack(PhotoPixelReceiptAck(
            collection: metaPhoto.collection,
            candidateID: metaPhoto.assetID,
            wantedRevision: metaPhoto.wantedRevision,
            clientClass: .delivered,
            receiptID: "rcpt-swpkg-1"
        ))
    }

    func allEvents() -> [FolderPendingEvent] {
        self.lock.withLock { self.uploadedSegments.flatMap(\.events) }
    }
}

private nonisolated final class SyncSignalBox: @unchecked Sendable {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var signaled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume: [CheckedContinuation<Void, Never>] = self.lock.withLock {
            self.signaled = true
            let list = self.continuations
            self.continuations.removeAll()
            return list
        }
        self.sem.signal()
        for c in toResume { c.resume() }
    }

    func waitBlocking() {
        self.sem.wait()
    }

    func waitAsync() async {
        await withCheckedContinuation { cont in
            let resumeNow: Bool = self.lock.withLock {
                if self.signaled { return true }
                self.continuations.append(cont)
                return false
            }
            if resumeNow { cont.resume() }
        }
    }
}

private nonisolated final class SoftwarePkgFS: FolderFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private let inner: LiveFolderFileSystem
    var placeholders: Set<String> = []
    var extraDeferredPaths: Set<String> = []
    var extraUnreachablePrefixes: [String] = []
    var forceWalkError: Error? = nil
    var failInspectOncePaths: Set<String> = []
    var gateOnIncludeTrue: SyncSignalBox? = nil
    var gateOnIncludeFalse: SyncSignalBox? = nil
    var gateEntered: SyncSignalBox? = nil
    private(set) var photoHeaderProbes: [String] = []
    private(set) var fetchedCloudPaths: [String] = []
    private(set) var releasedCloudPaths: [String] = []

    func resetPhotoHeaderProbes() {
        self.lock.withLock { self.photoHeaderProbes.removeAll() }
    }

    init() {
        let box = OSAllocatedUnfairLock<[String]>(initialState: [])
        self.headerProbeBox = box
        self.inner = LiveFolderFileSystem(onInspectStillHeader: { relPath in
            box.withLock { $0.append(relPath) }
        })
    }

    private let headerProbeBox: OSAllocatedUnfairLock<[String]>

    var inspectedStillHeaders: [String] {
        self.headerProbeBox.withLock { $0 }
    }

    func resetInspectedStillHeaders() {
        self.headerProbeBox.withLock { $0.removeAll() }
    }

    func probePickedFolder(url: URL) throws -> FolderProbeResult {
        try self.inner.probePickedFolder(url: url)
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
        let (err, gateTrue, gateFalse, entered) = self.lock.withLock {
            (self.forceWalkError, self.gateOnIncludeTrue, self.gateOnIncludeFalse, self.gateEntered)
        }
        if includeSoftwarePackages, let gateTrue {
            entered?.signal()
            gateTrue.waitBlocking()
        } else if !includeSoftwarePackages, let gateFalse {
            entered?.signal()
            gateFalse.waitBlocking()
        }
        if let err {
            throw err
        }
        var out = try self.inner.walk(
            bookmarkData: bookmarkData,
            fallbackPath: fallbackPath,
            isCloudProvider: isCloudProvider,
            includeSoftwarePackages: includeSoftwarePackages
        )
        let (ph, extraDef, extraUnreach) = self.lock.withLock {
            (self.placeholders, self.extraDeferredPaths, self.extraUnreachablePrefixes)
        }
        if !extraUnreach.isEmpty {
            out.files.removeAll { FolderSoftwarePackages.pathUnderPrefixesCI($0.relPath, prefixes: extraUnreach) }
            out.excludedPackages.removeAll { prefix in
                extraUnreach.contains { FolderSoftwarePackages.prefixesOverlapCI(prefix, $0) }
            }
            out.silentExcludedPackages.removeAll { prefix in
                extraUnreach.contains { FolderSoftwarePackages.prefixesOverlapCI(prefix, $0) }
            }
            out.unreachablePrefixes.append(contentsOf: extraUnreach)
            out.complete = false
        }
        if !extraDef.isEmpty {
            out.deferredPaths.formUnion(extraDef)
        }
        for i in out.files.indices where ph.contains(out.files[i].relPath) {
            out.files[i].isPlaceholder = true
            out.files[i].isScreenshot = false
            out.placeholdersSkipped += 1
        }
        return out
    }

    func readFile(bookmarkData: Data?, fallbackPath: String, relPath: String, maxBytes: UInt64) throws -> Data? {
        if self.lock.withLock({ self.placeholders.contains(relPath) }) { return nil }
        return try self.inner.readFile(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, maxBytes: maxBytes)
    }

    func fileExists(bookmarkData: Data?, fallbackPath: String, relPath: String, requireLocal: Bool) -> Bool {
        if requireLocal && self.lock.withLock({ self.placeholders.contains(relPath) }) { return false }
        return self.inner.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: requireLocal)
    }

    func fileMetadata(bookmarkData: Data?, fallbackPath: String, relPath: String) -> FolderPlatformMetadata? {
        self.inner.fileMetadata(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath)
    }

    func fetchFromCloud(bookmarkData: Data?, fallbackPath: String, relPath: String, timeout: TimeInterval) -> Bool {
        self.lock.withLock {
            self.fetchedCloudPaths.append(relPath)
            self.placeholders.remove(relPath)
        }
        return true
    }

    func releaseCloudDownload(bookmarkData: Data?, fallbackPath: String, relPath: String, sizeBytes: UInt64, mtimeMs: Int64) {
        self.lock.withLock { self.releasedCloudPaths.append(relPath) }
    }

    func inspectPhotoHeader(
        bookmarkData: Data?,
        fallbackPath: String,
        relPath: String,
        sidecarPath: String?,
        sidecarState: PhotoSidecarPairingState
    ) -> (outcome: FolderPhotoEdgeMetadataResult, bytesRead: UInt64) {
        let shouldFail: Bool = self.lock.withLock {
            self.photoHeaderProbes.append(relPath)
            if self.failInspectOncePaths.remove(relPath) != nil {
                return true
            }
            return false
        }
        if shouldFail {
            return (.unavailable, 0)
        }
        return self.inner.inspectPhotoHeader(
            bookmarkData: bookmarkData,
            fallbackPath: fallbackPath,
            relPath: relPath,
            sidecarPath: sidecarPath,
            sidecarState: sidecarState
        )
    }
}

final class FolderSoftwarePackagesTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in self.tempDirs {
            // Ensure any chmod 0o000/0o400 test subdir is restored before removal.
            if let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
                }
            }
            try? FileManager.default.removeItem(at: dir)
        }
        self.tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String = "swpkg") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstone-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempDirs.append(dir)
        return dir
    }

    private func writeText(_ root: URL, _ relPath: String, _ text: String, mtimeMs: Int64) throws {
        let url = root.appendingPathComponent(relPath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        let date = Date(timeIntervalSince1970: Double(mtimeMs) / 1_000.0)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func writeJPEG(_ root: URL, _ relPath: String, mtimeMs: Int64) throws {
        let url = root.appendingPathComponent(relPath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let img = ctx.makeImage()!
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        try (data as Data).write(to: url)
        let date = Date(timeIntervalSince1970: Double(mtimeMs) / 1_000.0)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func seedBoardCore(_ root: URL, prefix: String = "board-core", mtimeMs: Int64) throws {
        for i in 0..<12 {
            try self.writeText(root, "\(prefix)/cores/core\(i).c", "int core_\(i)(void) { return \(i); }\n", mtimeMs: mtimeMs)
            try self.writeText(root, "\(prefix)/cores/core\(i).h", "int core_\(i)(void);\n", mtimeMs: mtimeMs)
            try self.writeText(root, "\(prefix)/variants/pin\(i).h", "#define PIN_\(i) \(i)\n", mtimeMs: mtimeMs)
        }
        try self.writeText(root, "\(prefix)/libraries/Wire/Wire.h", "#pragma once\n", mtimeMs: mtimeMs)
        try self.writeText(root, "\(prefix)/README.md", "# Board Core SDK\n", mtimeMs: mtimeMs)
    }

    // MARK: - 1. FFI Bridge & ASCII-CI Path Helpers

    func testFFIBridgeAndPathHelpers() throws {
        // Empty prefix never matches.
        XCTAssertFalse(FolderSoftwarePackages.pathInPrefixCI("anything", prefix: ""))
        XCTAssertFalse(FolderSoftwarePackages.pathInPrefixCI("", prefix: ""))
        XCTAssertTrue(FolderSoftwarePackages.pathInPrefixCI("SDK/bin/tool", prefix: "sdk"))
        XCTAssertFalse(FolderSoftwarePackages.pathInPrefixCI("sdk-tools/readme.md", prefix: "sdk"))

        // NFC vs NFD paths must never crash UTF-8 prefix matching.
        let nfc = "caf\u{00E9}/lib/a.h"
        let nfd = "cafe\u{0301}/lib/a.h"
        XCTAssertTrue(FolderSoftwarePackages.pathInPrefixCI(nfc, prefix: "CAF\u{00E9}"))
        XCTAssertFalse(FolderSoftwarePackages.pathInPrefixCI(nfd, prefix: "caf\u{00E9}"))

        // Sibling sort trap: '-' sorts before '/', so `sdk-tools` sits between `sdk` and `sdk/node_modules`.
        XCTAssertEqual(
            FolderSoftwarePackages.mergePackagePrefixesCI(["sdk", "sdk-tools", "sdk/node_modules", "SDK/lib"]),
            ["sdk", "sdk-tools"]
        )

        // Direct FFI round-trip and fail-closed on malformed payloads.
        let cls = try FolderSoftwarePackages.classifyImmediateDir(
            dirName: "node_modules",
            childDirs: ["lodash"],
            childFiles: ["index.js"],
            siblingDirs: ["src"],
            siblingFiles: ["package.json"]
        )
        XCTAssertEqual(cls, .excludePackage)
        XCTAssertEqual(FolderSoftwarePackages.classifyRaw(Data([1, 2])), 255)
        XCTAssertFalse(FolderSoftwarePackages.detectRaw(Data([1, 2])))
    }

    // MARK: - 2. Stage 1-3 Walker: Zero Header Probes Inside Excluded Packages & Unreachable Subdir Safety

    func testWalkerExcludesPackagesWithoutProbingHeaders() throws {
        let root = try self.makeTempDir("walker")
        let t = Int64(1_760_000_000_000)
        try self.writeText(root, "node_modules/pkg/index.js", "module.exports = 1;\n", mtimeMs: t)
        try self.writeJPEG(root, "node_modules/pkg/icon.jpg", mtimeMs: t)
        try self.writeText(root, "package.json", "{}\n", mtimeMs: t)
        try self.seedBoardCore(root, prefix: "board-core", mtimeMs: t)
        try self.writeJPEG(root, "board-core/logo.jpg", mtimeMs: t)
        try self.writeJPEG(root, "board-core/cloud-logo.jpg", mtimeMs: t)
        try self.writeText(root, "__pycache__/mod.cpython-312.pyc", "pyc", mtimeMs: t)
        try self.writeText(root, "notes/plan.md", "# My project notes\n", mtimeMs: t)
        try self.writeJPEG(root, "notes/photo.jpg", mtimeMs: t)

        let probedLive = OSAllocatedUnfairLock<[String]>(initialState: [])
        let liveFS = LiveFolderFileSystem(
            isOnlyInICloudOverride: { $0 == "board-core/cloud-logo.jpg" },
            onInspectStillHeader: { relPath in probedLive.withLock { $0.append(relPath) } }
        )
        let offWalk = try liveFS.walk(
            bookmarkData: nil,
            fallbackPath: root.path,
            isCloudProvider: true,
            includeSoftwarePackages: false
        )
        XCTAssertEqual(offWalk.excludedPackages, ["board-core", "node_modules"])
        XCTAssertEqual(offWalk.silentExcludedPackages, ["__pycache__"])
        XCTAssertEqual(offWalk.placeholdersSkipped, 0, "cloud placeholder inside excluded Tier-2 package must not be counted or probed")
        XCTAssertTrue(offWalk.files.contains(where: { $0.relPath == "notes/plan.md" }))
        XCTAssertTrue(offWalk.files.contains(where: { $0.relPath == "notes/photo.jpg" }))
        XCTAssertFalse(offWalk.files.contains(where: { $0.relPath.hasPrefix("node_modules/") }))
        XCTAssertFalse(offWalk.files.contains(where: { $0.relPath.hasPrefix("board-core/") }))
        XCTAssertFalse(offWalk.files.contains(where: { $0.relPath.hasPrefix("__pycache__/") }))

        // Stage 1-3 guarantee: ZERO image header probes inside excluded packages; owner image IS probed.
        XCTAssertEqual(probedLive.withLock { $0 }, ["notes/photo.jpg"])

        // When switched ON, package images ARE seen and probed, and cloud placeholder IS counted.
        probedLive.withLock { $0.removeAll() }
        let onWalk = try liveFS.walk(
            bookmarkData: nil,
            fallbackPath: root.path,
            isCloudProvider: true,
            includeSoftwarePackages: true
        )
        XCTAssertGreaterThan(onWalk.placeholdersSkipped, 0, "cloud placeholder inside package must be counted when ON")
        XCTAssertTrue(probedLive.withLock { $0 }.contains("board-core/logo.jpg"))
        XCTAssertTrue(probedLive.withLock { $0 }.contains("node_modules/pkg/icon.jpg"))
        XCTAssertTrue(onWalk.excludedPackages.isEmpty)
        XCTAssertTrue(onWalk.files.contains(where: { $0.relPath == "board-core/logo.jpg" }))
        XCTAssertTrue(onWalk.files.contains(where: { $0.relPath == "node_modules/pkg/icon.jpg" }))
    }

    func testUnreachableSubdirInsidePreservedTier2PackageDoesNotLeakSiblings() async throws {
        let root = try self.makeTempDir("blocked-tier2")
        let storeDir = try self.makeTempDir("blocked-store")
        let nowMs: Int64 = 1_760_000_000_000
        let oldMs = nowMs - 5 * 24 * 60 * 60 * 1_000
        try self.seedBoardCore(root, prefix: "board-core", mtimeMs: oldMs)
        try self.writeText(root, "owner.md", "my note\n", mtimeMs: oldMs)

        let fs = SoftwarePkgFS()
        let transport = SoftwarePkgTransport()
        let clock = SoftwarePkgClock(ms: nowMs)
        let store = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine = await MainActor.run {
            let e = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }

        let folderID = await engine.handlePickedFolder(url: root)
        let fid = try XCTUnwrap(folderID)
        let ok = await engine.confirmFolder(folderID: fid, range: .last30Days)
        XCTAssertTrue(ok)
        let initialExcluded = await MainActor.run { engine.folder(id: fid)?.excludedPackagesList ?? [] }
        XCTAssertEqual(initialExcluded, ["board-core"])

        // Lock down `board-core/cores` (chmod 0o000) so Phase B cannot see enough files to re-classify `board-core`,
        // while `board-core/README.md` remains readable as a sibling.
        let blockedDir = root.appendingPathComponent("board-core/cores")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blockedDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blockedDir.path) }

        clock.advance(ms: 600_000)
        await engine.scanAll()
        await engine.drainPending()

        let folderAfter = await MainActor.run { engine.folder(id: fid) }
        XCTAssertEqual(folderAfter?.excludedPackagesList, ["board-core"])
        XCTAssertFalse(transport.allEvents().contains(where: { $0.relPath.hasPrefix("board-core/") }))
        XCTAssertFalse((folderAfter?.pending ?? []).contains(where: { $0.relPath.hasPrefix("board-core/") }))
    }

    // MARK: - 3. Upgrade Silent Retirement (Raw Pre-Change Bytes, Zero `"removed"`, GC Twins & Negative Controls)

    func testUpgradeSilentlyRetiresPackageEntriesWithZeroRemovedEvents() async throws {
        let root = try self.makeTempDir("upgrade")
        let storeDir = try self.makeTempDir("upgrade-store")
        let nowMs: Int64 = 1_760_000_000_000
        let fileMs = nowMs - 10 * 60 * 1_000
        try self.seedBoardCore(root, prefix: "board-core", mtimeMs: fileMs)
        // Phase-A package (`node_modules` alongside `package.json`).
        try self.writeText(root, "package.json", "{\"name\":\"demo\"}\n", mtimeMs: fileMs)
        try self.writeText(root, "node_modules/pkg/index.js", "module.exports = 1;\n", mtimeMs: fileMs)
        // Phase-B-only Tier-2 SDK package.
        for i in 0..<12 {
            try self.writeText(root, String(format: "sdk/bin/tool%02d", i), "bin", mtimeMs: fileMs)
            try self.writeText(root, String(format: "sdk/lib/lib%02d.a", i), "lib", mtimeMs: fileMs)
            try self.writeText(root, String(format: "sdk/include/h%02d.h", i), "h", mtimeMs: fileMs)
        }
        try self.writeText(root, "owner.md", "v1\n", mtimeMs: fileMs)
        // Note: `deleted_owner.md` is intentionally absent from disk -> MUST emit 1 "removed" negative control.

        let canonical = URL(fileURLWithPath: root.path).standardizedFileURL.path
        let folderID = "upgrade-folder-1"
        let ownerHash = folderSHA256Hex(Data("v1\n".utf8))
        let deletedHash = folderSHA256Hex(Data("gone\n".utf8))
        let spanFromMs = nowMs - 30 * 24 * 60 * 60 * 1_000

        // Genuine raw pre-change ledger.json bytes omitting ALL new fields
        // (includeSoftwarePackages, excludedPackages, silentExcludedPackages,
        // softwareSpanPrefixes, photoUncoveredSoftwarePrefixes, excludedSoftwarePackage, inventory).
        let rawPreChangeJSON = """
        {
          "v": 1,
          "folders": [
            {
              "id": "\(folderID)",
              "name": "workspace",
              "displayLabel": "workspace",
              "canonicalPath": "\(canonical)",
              "isCloudProvider": false,
              "mode": "on",
              "returning": true,
              "kinds": {
                "notes": true,
                "documents": true,
                "transcripts": true,
                "screenshots": true,
                "photos": true,
                "other": true
              },
              "spanFromMs": \(spanFromMs),
              "files": {
                "board-core/cores/core0.c": {
                  "relPath": "board-core/cores/core0.c",
                  "sizeBytes": 25,
                  "mtimeMs": \(fileMs),
                  "contentHash": "h1",
                  "kind": "other",
                  "delivery": "metadata_only",
                  "deliveredToJournal": true,
                  "excludedBeforeSpan": false
                },
                "node_modules/pkg/index.js": {
                  "relPath": "node_modules/pkg/index.js",
                  "sizeBytes": 20,
                  "mtimeMs": \(fileMs),
                  "contentHash": "h-nm",
                  "kind": "other",
                  "delivery": "metadata_only",
                  "deliveredToJournal": true,
                  "excludedBeforeSpan": false
                },
                "sdk/bin/tool00": {
                  "relPath": "sdk/bin/tool00",
                  "sizeBytes": 3,
                  "mtimeMs": \(fileMs),
                  "contentHash": "h-sdk",
                  "kind": "other",
                  "delivery": "metadata_only",
                  "deliveredToJournal": true,
                  "excludedBeforeSpan": false
                },
                "board-core/README.md": {
                  "relPath": "board-core/README.md",
                  "sizeBytes": 17,
                  "mtimeMs": \(fileMs),
                  "contentHash": "h2",
                  "kind": "note",
                  "delivery": "content",
                  "deliveredToJournal": false,
                  "excludedBeforeSpan": false
                },
                "owner.md": {
                  "relPath": "owner.md",
                  "sizeBytes": 3,
                  "mtimeMs": \(fileMs),
                  "contentHash": "\(ownerHash)",
                  "kind": "note",
                  "delivery": "content",
                  "deliveredToJournal": true,
                  "excludedBeforeSpan": false,
                  "lastSentHash": "\(ownerHash)",
                  "lastNoteText": "v1\\n",
                  "lastNoteMs": \(fileMs)
                },
                "deleted_owner.md": {
                  "relPath": "deleted_owner.md",
                  "sizeBytes": 5,
                  "mtimeMs": \(fileMs),
                  "contentHash": "\(deletedHash)",
                  "kind": "note",
                  "delivery": "content",
                  "deliveredToJournal": true,
                  "excludedBeforeSpan": false,
                  "lastSentHash": "\(deletedHash)",
                  "lastNoteText": "gone\\n",
                  "lastNoteMs": \(fileMs)
                }
              },
              "pending": [
                {
                  "id": "pending-pkg-readme",
                  "relPath": "board-core/README.md",
                  "verb": "added",
                  "kind": "note",
                  "delivery": "content",
                  "eventMs": \(fileMs),
                  "observedMs": \(fileMs),
                  "offsetSeconds": 0,
                  "window": { "day": "20251009", "segment": "000000_300" },
                  "windowEndMs": \(fileMs + 300_000),
                  "metadata": { "sizeBytes": 17, "modifiedMs": \(fileMs), "extensionLower": "md" },
                  "contentHash": "h2",
                  "notePayload": "# Board Core SDK\\n",
                  "isRevision": false,
                  "backfill": true,
                  "tries": 0
                }
              ],
              "backfillTotal": 1,
              "backfillDone": 0,
              "itemsTakenIn": 4,
              "fallbackToDetails": 0,
              "cantRead": 0,
              "photoPathOptedIn": false,
              "photoHistoryOptedIn": false,
              "keepOriginals": false,
              "photoInterpretation": "mixed"
            }
          ]
        }
        """
        let ledgerURL = storeDir.appendingPathComponent("ledger.json")
        try Data(rawPreChangeJSON.utf8).write(to: ledgerURL)

        let fs = SoftwarePkgFS()
        let transport = SoftwarePkgTransport()
        let clock = SoftwarePkgClock(ms: nowMs)
        let store = await MainActor.run { FoldersStore(fileURL: ledgerURL) }
        let engine = await MainActor.run {
            let e = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }

        // Modify owner note while switch is OFF.
        let editMs = nowMs - 10_000
        try self.writeText(root, "owner.md", "v2 edited\n", mtimeMs: editMs)

        await engine.foreground()
        clock.advance(ms: 600_000)
        await engine.drainPending()

        let folder = await MainActor.run { engine.folder(id: folderID) }
        XCTAssertEqual(folder?.includesSoftwarePackages, false)
        XCTAssertEqual(folder?.excludedPackagesList, ["board-core", "node_modules", "sdk"])
        XCTAssertEqual(folder?.files["board-core/cores/core0.c"]?.isExcludedSoftwarePackage, true)
        XCTAssertEqual(folder?.files["node_modules/pkg/index.js"]?.isExcludedSoftwarePackage, true)
        XCTAssertEqual(folder?.files["sdk/bin/tool00"]?.isExcludedSoftwarePackage, true)
        XCTAssertNil(folder?.files["board-core/README.md"])

        let savedText = try String(contentsOf: ledgerURL, encoding: .utf8)
        XCTAssertFalse(savedText.contains("\"includeSoftwarePackages\""), "default OFF must omit includeSoftwarePackages on disk")
        XCTAssertFalse(savedText.contains("\"softwareSpanPrefixes\""), "empty softwareSpanPrefixes must be omitted on disk")

        let events = transport.allEvents()
        let removedPaths = events.filter { $0.verb == .removed }.map(\.relPath)
        XCTAssertEqual(removedPaths, ["deleted_owner.md"], "only deleted outside owner file may emit removed")
        XCTAssertFalse(events.contains(where: { $0.relPath.hasPrefix("board-core/") || $0.relPath.hasPrefix("node_modules/") || $0.relPath.hasPrefix("sdk/") }))
        XCTAssertTrue(events.contains(where: { $0.relPath == "owner.md" && $0.verb == .edited }))

        // GC negative twin: delete board-core on disk while board-core is unreachable (walk.complete == false) ->
        // retired ledger record MUST remain protected.
        try FileManager.default.removeItem(at: root.appendingPathComponent("board-core"))
        fs.extraUnreachablePrefixes = ["board-core"]
        await engine.scanAll()
        let preserved = await MainActor.run { engine.folder(id: folderID)?.files["board-core/cores/core0.c"] }
        XCTAssertNotNil(preserved, "incomplete/unreachable walk must preserve retired entry")
        fs.extraUnreachablePrefixes = []

        // GC positive twin: complete walk with board-core gone reclaims retired entry with 0 removed events.
        let removedBeforeGC = transport.allEvents().filter { $0.verb == .removed }.count
        await engine.scanAll()
        clock.advance(ms: 600_000)
        await engine.drainPending()
        let reclaimed = await MainActor.run { engine.folder(id: folderID)?.files["board-core/cores/core0.c"] }
        XCTAssertNil(reclaimed, "complete walk must reclaim disappeared retired package entry")
        XCTAssertEqual(transport.allEvents().filter { $0.verb == .removed }.count, removedBeforeGC)
    }

    func testSingleEntryStatFailureInCandidatePackageDoesNotLeakFiles() async throws {
        let root = try self.makeTempDir("single-stat-err")
        let nowMs: Int64 = 1_760_000_000_000
        let t = nowMs - 60_000
        try self.writeText(root, "owner.md", "# owner\n", mtimeMs: t)
        try self.writeText(root, "node_modules/pkg/index.js", "module.exports=1;\n", mtimeMs: t)
        try self.writeText(root, "node_modules/__pycache__/x.pyc", "pyc", mtimeMs: t)
        try self.writeText(root, "secret_dir/target.txt", "target", mtimeMs: t)
        // Symlink inside node_modules pointing into an unreadable directory inside root:
        // listDirectory succeeds, lstat succeeds, canonicalPath stays under root, stat fails with EACCES.
        let secretDir = root.appendingPathComponent("secret_dir")
        let badLink = root.appendingPathComponent("node_modules/badlink")
        try FileManager.default.createSymbolicLink(
            at: badLink,
            withDestinationURL: secretDir.appendingPathComponent("target.txt")
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: secretDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: secretDir.path)
        }

        let liveFS = LiveFolderFileSystem()
        let outcome = try liveFS.walk(
            bookmarkData: nil,
            fallbackPath: root.path,
            isCloudProvider: false,
            includeSoftwarePackages: false
        )
        XCTAssertFalse(outcome.complete)
        XCTAssertTrue(outcome.unreachablePrefixes.contains("node_modules"))
        XCTAssertTrue(outcome.deferredPaths.contains("node_modules"))
        XCTAssertFalse(
            outcome.files.contains(where: { $0.relPath.hasPrefix("node_modules/") }),
            "partial directory with single-entry stat failure must never leak sibling files from node_modules"
        )
        XCTAssertTrue(outcome.files.contains(where: { $0.relPath == "owner.md" }))
    }

    // MARK: - 4. Active OFF -> ON -> OFF -> ON: Span, Unsettled, Revision Cancel, Paused, Returning & Deferred Stub

    func testActiveOffToOnHonorsSpanAndPreSpanCloudPlaceholderWithoutDuplicates() async throws {
        let root = try self.makeTempDir("roundtrip")
        let storeDir = try self.makeTempDir("roundtrip-store")
        let nowMs: Int64 = 1_760_000_000_000
        let dayMs: Int64 = 24 * 60 * 60 * 1_000
        let recentMs = nowMs - 5 * dayMs
        let oldMs = nowMs - 60 * dayMs

        try self.seedBoardCore(root, prefix: "board-core", mtimeMs: oldMs)
        try self.writeText(root, "board-core/recent.md", "# Recent note inside package\n", mtimeMs: recentMs)
        try self.writeText(root, "board-core/old.md", "# Old note inside package\n", mtimeMs: oldMs)
        try self.writeText(root, "board-core/old-cloud.md", "# Old iCloud note\n", mtimeMs: oldMs)
        try self.writeText(root, "board-core/guide.pdf", "%PDF-1.4 v1", mtimeMs: recentMs)
        try self.writeText(root, "owner.md", "# Owner note\n", mtimeMs: recentMs)

        let fs = SoftwarePkgFS()
        fs.placeholders = ["board-core/old-cloud.md"]
        let transport = SoftwarePkgTransport()
        let clock = SoftwarePkgClock(ms: nowMs)
        let store = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine = await MainActor.run {
            let e = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }

        let pickedFid1 = await engine.handlePickedFolder(url: root)
        let fid = try XCTUnwrap(pickedFid1)
        let previewOffOpt = await engine.computePreview(folderID: fid, range: .last30Days)
        let previewOff = try XCTUnwrap(previewOffOpt)
        XCTAssertEqual(previewOff.excludedPackages, ["board-core"])
        XCTAssertEqual(previewOff.totalItems, 1)

        // Failed setup preview must clear softwarePackagesRechecking.
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        fs.forceWalkError = FolderWalkError.refusedLocal
        let failPrev = await engine.computePreview(folderID: fid, range: .last30Days)
        XCTAssertEqual(failPrev?.failed, true)
        let recheckAfterFail = await MainActor.run { engine.isRecheckingSoftwarePackages(for: fid) }
        XCTAssertFalse(recheckAfterFail)
        fs.forceWalkError = nil

        let confirmed1 = await engine.confirmFolder(folderID: fid, range: .last30Days)
        XCTAssertTrue(confirmed1)
        clock.advance(ms: 600_000)
        await engine.drainPending()
        XCTAssertEqual(transport.allEvents().map(\.relPath), ["owner.md"])

        // Add an unsettled file inside board-core (within settleMs) + an old file copied in OUTSIDE board-core.
        try self.writeText(root, "board-core/fresh.md", "# fresh unsettled\n", mtimeMs: clock.nowMs() - 500)
        try self.writeText(root, "copied_old.md", "# copied old outside\n", mtimeMs: oldMs)

        // Flip ON on active folder: `recent.md` arrives with alreadyThere == true (eventMs == recentMs),
        // `copied_old.md` arrives with alreadyThere == false (eventMs == observedMs), `old.md` & `old-cloud.md`
        // stay excludedBeforeSpan, and unsettled `fresh.md` keeps `board-core` in softwareSpanPrefixes & inventory.skipped!
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        let spanWhileUnsettled = await MainActor.run { engine.folder(id: fid)?.softwareSpanPrefixes ?? [] }
        let skippedWhileUnsettled = await MainActor.run { engine.folder(id: fid)?.inventory?.skipped ?? [] }
        XCTAssertEqual(spanWhileUnsettled, ["board-core"])
        XCTAssertTrue(skippedWhileUnsettled.contains("board-core"))

        clock.advance(ms: 600_000)
        await engine.drainPending()

        let eventsAfterOn = transport.allEvents()
        let recentEv = try XCTUnwrap(eventsAfterOn.first(where: { $0.relPath == "board-core/recent.md" }))
        XCTAssertEqual(recentEv.alreadyThere, true)
        XCTAssertEqual(recentEv.eventMs, recentMs)
        let outsideEv = try XCTUnwrap(eventsAfterOn.first(where: { $0.relPath == "copied_old.md" }))
        XCTAssertEqual(outsideEv.alreadyThere, false)
        XCTAssertEqual(outsideEv.eventMs, outsideEv.observedMs)
        XCTAssertFalse(eventsAfterOn.contains(where: { $0.relPath == "board-core/old.md" }))
        XCTAssertFalse(eventsAfterOn.contains(where: { $0.relPath == "board-core/old-cloud.md" }))
        XCTAssertTrue(fs.fetchedCloudPaths.isEmpty, "pre-span iCloud placeholder under uncovered package must never be hydrated")

        // Next scan settles `board-core/fresh.md` with alreadyThere == true and clears softwareSpanPrefixes.
        await engine.scanAll()
        clock.advance(ms: 600_000)
        await engine.drainPending()
        let freshEv = try XCTUnwrap(transport.allEvents().first(where: { $0.relPath == "board-core/fresh.md" }))
        XCTAssertEqual(freshEv.alreadyThere, true)
        let spanCleared = await MainActor.run { engine.folder(id: fid)?.softwareSpanPrefixes ?? [] }
        XCTAssertTrue(spanCleared.isEmpty)

        let trackedOldCloud = await MainActor.run { engine.folder(id: fid)?.files["board-core/old-cloud.md"] }
        XCTAssertEqual(trackedOldCloud?.excludedBeforeSpan, true)

        // Hydrate `board-core/old-cloud.md` locally after span prefix has cleared: must STILL not enter journal!
        fs.placeholders.remove("board-core/old-cloud.md")
        clock.advance(ms: 600_000)
        await engine.scanAll()
        await engine.drainPending()
        XCTAssertFalse(transport.allEvents().contains(where: { $0.relPath == "board-core/old-cloud.md" }))

        // Arm 1h revision on `board-core/guide.pdf`, flip OFF -> revision MUST be cancelled even after > 1h!
        try self.writeText(root, "board-core/guide.pdf", "%PDF-1.4 v2-rev", mtimeMs: clock.nowMs() - 10_000)
        await engine.scanAll()
        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        clock.advance(ms: 5_400_000)
        await engine.scanAll()
        await engine.drainPending()
        XCTAssertFalse(transport.allEvents().contains(where: { $0.relPath == "board-core/guide.pdf" && $0.verb == .revised }))
        XCTAssertFalse(transport.allEvents().contains(where: { $0.verb == .removed }))

        // Deferred `.icloud` stub for an already-delivered retired file must NOT be dropped from `files` on OFF -> ON.
        fs.extraDeferredPaths = ["board-core/recent.md"]
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        let keptDeferred = await MainActor.run { engine.folder(id: fid)?.files["board-core/recent.md"] }
        XCTAssertNotNil(keptDeferred, "deferred already-delivered package file must not be dropped during clearableSpanPrefixes GC")
        fs.extraDeferredPaths = []

        await engine.scanAll()
        clock.advance(ms: 600_000)
        await engine.drainPending()
        let recentCount = transport.allEvents().filter { $0.relPath == "board-core/recent.md" }.count
        XCTAssertEqual(recentCount, 1)

        // AC #4 details-only (already delivered unchanged -> 0 duplicate events; edited while OFF -> net edited)
        // AND note edited while OFF (`lastNoteText` -> net `.edited`, NOT duplicate `.added`)!
        try self.writeText(root, "board-core/details.bin", "v1-bytes", mtimeMs: clock.nowMs() - 10_000)
        await engine.scanAll()
        clock.advance(ms: 600_000)
        await engine.drainPending()
        let detailsBeforeOff = transport.allEvents().filter { $0.relPath == "board-core/details.bin" }
        XCTAssertEqual(detailsBeforeOff.count, 1)
        XCTAssertEqual(detailsBeforeOff[0].delivery, .metadataOnly)

        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        // Edit both the note and details-only file while software packages are OFF; also drop AC #6 later-landing package.
        try self.writeText(root, "board-core/recent.md", "# Recent note edited while OFF\n", mtimeMs: clock.nowMs() - 5_000)
        try self.writeText(root, "later-pkg/package.json", "{}\n", mtimeMs: clock.nowMs() - 5_000)
        try self.writeText(root, "later-pkg/node_modules/dep/index.js", "module.exports = 2;\n", mtimeMs: clock.nowMs() - 5_000)
        await engine.scanAll()
        clock.advance(ms: 600_000)
        await engine.drainPending()
        let excludedWithLater = await MainActor.run { engine.folder(id: fid)?.excludedPackagesList ?? [] }
        XCTAssertTrue(excludedWithLater.contains("later-pkg/node_modules"), "AC #6: package landing later on already-on folder must be left out")
        XCTAssertFalse(transport.allEvents().contains(where: { $0.relPath.hasPrefix("later-pkg/node_modules/") }))

        // Flip ON: unchanged details-only file emits 0 duplicate events; note edited while OFF emits net `.edited` (never duplicate `.added`).
        let eventsBeforeReOn = transport.allEvents().count
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        clock.advance(ms: 600_000)
        await engine.drainPending()
        let deltaReOn = Array(transport.allEvents().dropFirst(eventsBeforeReOn))
        XCTAssertFalse(deltaReOn.contains(where: { $0.relPath == "board-core/details.bin" }), "unchanged details-only file must emit 0 events on OFF->ON")
        let recentReOn = deltaReOn.filter { $0.relPath == "board-core/recent.md" }
        XCTAssertEqual(recentReOn.map(\.verb), [.edited], "note edited while OFF must emit net .edited, not duplicate .added")
        try FileManager.default.removeItem(at: root.appendingPathComponent("later-pkg"))

        // Paused folder parity: OFF -> ON while paused runs local span baseline with 0 uploads while paused.
        await MainActor.run { engine.pause(folderID: fid) }
        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        try self.writeText(root, "board-core/old_paused.md", "# old paused\n", mtimeMs: oldMs)
        let uploadedBeforePauseOn = transport.uploadedSegments.count
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        clock.advance(ms: 600_000)
        await engine.drainPending()
        XCTAssertEqual(transport.uploadedSegments.count, uploadedBeforePauseOn)
        await engine.resume(folderID: fid)
        clock.advance(ms: 600_000)
        await engine.drainPending()
        XCTAssertFalse(transport.allEvents().contains(where: { $0.relPath == "board-core/old_paused.md" }))

        // Returning setup with switch ON skips already-delivered files and clears retired flag.
        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        await MainActor.run { engine.turnOff(folderID: fid) }
        await MainActor.run { engine.turnOn(folderID: fid) }
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        let retConfirm = await engine.confirmFolder(folderID: fid, range: .everything)
        XCTAssertTrue(retConfirm)
        let retRetiredFlag = await MainActor.run { engine.folder(id: fid)?.files["board-core/recent.md"]?.isExcludedSoftwarePackage }
        XCTAssertEqual(retRetiredFlag, false)
    }

    // MARK: - 5. Shared Photo Path: Hold-Out, `olderPhotoHistoryScanRequested` Transient Retry & Concurrent OFF Race

    func testSharedPhotoPathHoldOutTransientRetryAndConcurrentOffRace() async throws {
        let root = try self.makeTempDir("photos")
        let storeDir = try self.makeTempDir("photos-store")
        let nowMs: Int64 = 1_760_000_000_000
        let oldMs = nowMs - 60 * 24 * 60 * 60 * 1_000

        try self.seedBoardCore(root, prefix: "board-core", mtimeMs: oldMs)
        try self.writeJPEG(root, "board-core/old-pkg.jpg", mtimeMs: oldMs)
        try self.writeJPEG(root, "owner.jpg", mtimeMs: oldMs)

        let fs = SoftwarePkgFS()
        let transport = SoftwarePkgTransport()
        transport.statusOverride = PhotoCollectionStatus(
            collection: .folder(deviceCID: transport.deviceCID, folderID: "placeholder"),
            state: "active",
            substate: "steady",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(scannedTotal: 1, available: 1)
        )
        let clock = SoftwarePkgClock(ms: nowMs)
        let store = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine = await MainActor.run {
            let e = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }

        await engine.refreshJournalMetadata()
        let pickedFid2 = await engine.handlePickedFolder(url: root)
        let fid = try XCTUnwrap(pickedFid2)
        transport.statusOverride = PhotoCollectionStatus(
            collection: .folder(deviceCID: transport.deviceCID, folderID: fid),
            state: "active",
            substate: "steady",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(scannedTotal: 1, available: 1)
        )
        let confirmed2 = await engine.confirmFolder(folderID: fid, range: .last30Days)
        XCTAssertTrue(confirmed2)
        await engine.awaitPhotoSyncTasks()

        // Case A: `!hasHistory` -> flipping software ON holds `board-core/old-pkg.jpg` out in `preOptInExcluded`
        // BEFORE probing (`0` EXIF/header probes!) or reporting it as a prospective arrival.
        fs.resetPhotoHeaderProbes()
        let initialChangesCount = transport.scanChanges.count
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        await engine.awaitPhotoSyncTasks()
        XCTAssertTrue(
            fs.photoHeaderProbes.filter { $0.hasPrefix("board-core/") }.isEmpty,
            "range=none must emit 0 EXIF/header probes for uncovered package photos"
        )
        let stateAfterHoldOut = await MainActor.run { store.loadPhotoSyncState(folderID: fid) }
        if case .state(let st) = stateAfterHoldOut {
            XCTAssertTrue(st.preOptInExcluded.contains(where: { $0.relPath == "board-core/old-pkg.jpg" }))
            XCTAssertFalse(st.items.values.contains(where: { $0.relPath == "board-core/old-pkg.jpg" }))
        } else {
            XCTFail("expected saved photo sync state")
        }
        let addedInChanges = transport.scanChanges.dropFirst(initialChangesCount).flatMap(\.addedOrUpdated)
        XCTAssertFalse(addedInChanges.contains(where: { $0.relativePath == "board-core/old-pkg.jpg" }))

        // Brand-new outside photo arrives on scan/changes after `!hasHistory` uncovered drain,
        // while `board-core/old-pkg.jpg` stays held out.
        try self.writeJPEG(root, "outside_new.jpg", mtimeMs: nowMs - 10_000)
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        let addedAfterOutside = transport.scanChanges.dropFirst(initialChangesCount).flatMap(\.addedOrUpdated)
        XCTAssertTrue(addedAfterOutside.contains(where: { $0.relativePath == "outside_new.jpg" }))
        XCTAssertFalse(addedAfterOutside.contains(where: { $0.relativePath == "board-core/old-pkg.jpg" }))

        // Case B: `olderPhotoHistoryScanRequested == true` + transient `.unavailable` probe retries cleanly
        // without permanently moving the uncovered photo into `preOptInExcluded`, and fires 0 premature full scans.
        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        await engine.awaitPhotoSyncTasks()
        try self.writeJPEG(root, "board-core/retry-pkg.jpg", mtimeMs: oldMs)
        await MainActor.run { engine.scanOlderPhotoHistory(id: fid) }
        await engine.awaitPhotoSyncTasks()
        fs.failInspectOncePaths = ["board-core/retry-pkg.jpg"]
        let startsBeforeRetry = transport.scanStarts.count

        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        await engine.awaitPhotoSyncTasks()

        // After first pass with `.unavailable`: must NOT be in `preOptInExcluded`, 0 premature full scans, and `board-core` stays uncovered.
        XCTAssertEqual(transport.scanStarts.count, startsBeforeRetry)
        let uncoveredMid = await MainActor.run { engine.folder(id: fid)?.photoUncoveredSoftwarePrefixList ?? [] }
        XCTAssertEqual(uncoveredMid, ["board-core"])
        if case .state(let midState) = await MainActor.run(body: { store.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertFalse(midState.preOptInExcluded.contains(where: { $0.relPath == "board-core/retry-pkg.jpg" }))
        } else {
            XCTFail("expected saved photo state")
        }

        // Second pass succeeds and discovers `board-core/retry-pkg.jpg` via full scan (+1 scanStart).
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.scanStarts.count, startsBeforeRetry + 1)
        let uncoveredDone = await MainActor.run { engine.folder(id: fid)?.photoUncoveredSoftwarePrefixList ?? [] }
        XCTAssertTrue(uncoveredDone.isEmpty)
        if case .state(let finalState) = await MainActor.run(body: { store.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertTrue(finalState.items.values.contains(where: { $0.relPath == "board-core/retry-pkg.jpg" }))
        } else {
            XCTFail("expected saved photo state")
        }

        // Case C: concurrent ON -> OFF race while `fetchFolderPhotoWanted` is in flight blocks pixel upload.
        try self.writeJPEG(root, "board-core/race.jpg", mtimeMs: nowMs - 10_000)
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        var raceCandidateID: String?
        if case .state(let st) = await MainActor.run(body: { store.loadPhotoSyncState(folderID: fid) }) {
            raceCandidateID = st.items.values.first(where: { $0.relPath == "board-core/race.jpg" })?.candidateID
        }
        let cid = try XCTUnwrap(raceCandidateID)
        transport.wantedQueue = [
            FolderPhotoWantedResponse(
                collection: .folder(deviceCID: transport.deviceCID, folderID: fid),
                wanted: [
                    PhotoWantedContractItem(
                        candidateID: cid,
                        capturedAt: "2025-10-09T00:00:00Z",
                        reasonKind: "initial_range",
                        deliveryMode: "preview_512",
                        maxEdge: 512,
                        maxBytes: 262_144,
                        selectionRevision: "srev-1",
                        wantedRevision: "wrev-race",
                        canReportGone: true
                    ),
                ]
            ),
        ]
        transport.onFetchWanted = {
            await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        }
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertTrue(transport.uploadedPixels.isEmpty, "concurrent ON->OFF race must upload zero pixels")
        XCTAssertFalse(transport.uploadedPixels.contains(where: { $0.meta.assetID == cid }))
    }

    // MARK: - 6. Detector Failure Fails Closed & Vocabulary Hygiene

    func testDetectorFailureFailsClosedAndVocabularyIsClean() async throws {
        let root = try self.makeTempDir("fail-closed")
        let storeDir = try self.makeTempDir("fail-closed-store")
        let nowMs: Int64 = 1_760_000_000_000
        try self.writeText(root, "note.md", "hello\n", mtimeMs: nowMs - 10_000)

        let fs = SoftwarePkgFS()
        let transport = SoftwarePkgTransport()
        let clock = SoftwarePkgClock(ms: nowMs)
        let store = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine = await MainActor.run {
            let e = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }

        let pickedFid3 = await engine.handlePickedFolder(url: root)
        let fid = try XCTUnwrap(pickedFid3)
        let confirmed3 = await engine.confirmFolder(folderID: fid, range: .last30Days)
        XCTAssertTrue(confirmed3)
        clock.advance(ms: 600_000)
        await engine.drainPending()

        fs.forceWalkError = FolderWalkError.detectorFailed
        let failedPreview = await engine.computePreview(folderID: fid, range: .last30Days)
        XCTAssertEqual(failedPreview?.failed, true)

        await engine.scanAll()
        let folder = await MainActor.run { engine.folder(id: fid) }
        XCTAssertEqual(folder?.attention, .unreadable)
        XCTAssertNotNil(folder?.files["note.md"])
        XCTAssertFalse(transport.allEvents().contains(where: { $0.verb == .removed }))

        // All 10 iOS vocabulary strings exist and contain zero surveillance vocabulary.
        let strings = [
            FoldersVocabulary.softwareLeftOut,
            FoldersVocabulary.softwareHeading,
            FoldersVocabulary.softwareToggle,
            FoldersVocabulary.softwareShowAll(7),
            FoldersVocabulary.softwareOffNote,
            FoldersVocabulary.softwareOnNote,
            FoldersVocabulary.softwareStaysNote,
            FoldersVocabulary.softwareConfirmTitle,
            FoldersVocabulary.softwareConfirmBody,
            FoldersVocabulary.softwareConfirmAction,
        ]
        for text in strings {
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(text.lowercased().contains("watch"), "copy must not contain surveillance word 'watch': \(text)")
        }
    }

    // MARK: - 7. Deferred File Span Clearing, Photo Resets, Cloud Eviction, Rapid Toggle & Offline History

    func testDeferredFileDoesNotPinSpanAndPhotoResetsClearUncovered() async throws {
        let root = try self.makeTempDir("deferred-reset")
        let storeDir = try self.makeTempDir("deferred-reset-store")
        let nowMs: Int64 = 1_760_000_000_000
        let oldMs = nowMs - 60 * 24 * 60 * 60 * 1_000
        let recentMs = nowMs - 5 * 24 * 60 * 60 * 1_000

        try self.seedBoardCore(root, prefix: "board-core", mtimeMs: recentMs)
        try self.writeText(root, "board-core/old.md", "# old\n", mtimeMs: oldMs)
        try self.writeJPEG(root, "board-core/icon.jpg", mtimeMs: oldMs)
        try self.writeJPEG(root, "outside.jpg", mtimeMs: oldMs)

        let fs = SoftwarePkgFS()
        let transport = SoftwarePkgTransport()
        let clock = SoftwarePkgClock(ms: nowMs)
        let store = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine = await MainActor.run {
            let e = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }

        await engine.refreshJournalMetadata()
        let pickedFid2 = await engine.handlePickedFolder(url: root)
        let fid = try XCTUnwrap(pickedFid2)
        transport.statusOverride = PhotoCollectionStatus(
            collection: .folder(deviceCID: transport.deviceCID, folderID: fid),
            state: "active",
            substate: "steady",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(scannedTotal: 1, available: 1)
        )
        let confirmed2 = await engine.confirmFolder(folderID: fid, range: .last30Days)
        XCTAssertTrue(confirmed2)
        await engine.awaitPhotoSyncTasks()

        // Deferred individual file inside board-core must NOT pin softwareSpanPrefixes.
        fs.extraDeferredPaths = ["board-core/deferred_stub.png"]
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        let spanAfter = await MainActor.run { engine.folder(id: fid)?.softwareSpanPrefixes ?? [] }
        XCTAssertTrue(spanAfter.isEmpty, "deferred file must not permanently pin softwareSpanPrefixes")
        fs.extraDeferredPaths = []

        // Photo lifecycle resets (setPhotoPath off/on with includeHistory, includePhotoHistory) clear stale uncovered.
        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        await engine.awaitPhotoSyncTasks()
        try self.writeJPEG(root, "board-core/icon2.jpg", mtimeMs: oldMs)
        await MainActor.run {
            _ = engine.setPhotoPath(id: fid, enabled: false)
            _ = engine.setPhotoPath(id: fid, enabled: true, includeHistory: true)
        }
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        await engine.awaitPhotoSyncTasks()
        if case .state(let st) = await MainActor.run(body: { store.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertFalse(st.preOptInExcluded.contains(where: { $0.relPath == "board-core/icon2.jpg" }))
            XCTAssertTrue(st.items.values.contains(where: { $0.relPath == "board-core/icon2.jpg" }))
        } else {
            XCTFail("expected photo state")
        }
    }

    func testRetiringEvictsCloudDownloadAndPlaceholderClearsRetiredFlag() async throws {
        let root = try self.makeTempDir("cloud-retire")
        let storeDir = try self.makeTempDir("cloud-retire-store")
        let nowMs: Int64 = 1_760_000_000_000
        let t = nowMs - 600_000

        try self.writeText(root, "owner.md", "# owner\n", mtimeMs: t)
        try self.seedBoardCore(root, prefix: "board-core", mtimeMs: t)
        try self.writeText(root, "board-core/extra-note.md", "# pkg note\n", mtimeMs: t)

        let fs = SoftwarePkgFS()
        let transport = SoftwarePkgTransport()
        let clock = SoftwarePkgClock(ms: nowMs)
        let store = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine = await MainActor.run {
            let e = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }

        let pickedFid5 = await engine.handlePickedFolder(url: root)
        let fid = try XCTUnwrap(pickedFid5)
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        let confirmed5 = await engine.confirmFolder(folderID: fid, range: .everything)
        XCTAssertTrue(confirmed5)
        clock.advance(ms: 600_000)
        await engine.drainPending()
        XCTAssertTrue(transport.allEvents().contains(where: { $0.relPath == "board-core/extra-note.md" }))

        // Mark fetchedFromCloud = true, flip OFF -> retires and evicts app-downloaded cloud copy.
        await MainActor.run {
            if let idx = store.ledger.folders.firstIndex(where: { $0.id == fid }) {
                store.ledger.folders[idx].files["board-core/extra-note.md"]?.fetchedFromCloud = true
            }
        }
        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        for _ in 0..<40 where !fs.releasedCloudPaths.contains("board-core/extra-note.md") {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(fs.releasedCloudPaths.contains("board-core/extra-note.md"))
        let retiredFlag = await MainActor.run { engine.folder(id: fid)?.files["board-core/extra-note.md"]?.isExcludedSoftwarePackage }
        XCTAssertEqual(retiredFlag, true)

        // Evict to iCloud placeholder and flip ON -> clears excludedSoftwarePackage, then delete emits 1 removed.
        fs.placeholders = ["board-core/extra-note.md"]
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        let clearedFlag = await MainActor.run { engine.folder(id: fid)?.files["board-core/extra-note.md"]?.isExcludedSoftwarePackage }
        XCTAssertEqual(clearedFlag, false, "placeholder re-include must clear excludedSoftwarePackage")

        fs.placeholders = []
        try FileManager.default.removeItem(at: root.appendingPathComponent("board-core/extra-note.md"))
        await engine.scanAll()
        clock.advance(ms: 600_000)
        await engine.drainPending()
        let removedEvs = transport.allEvents().filter { $0.relPath == "board-core/extra-note.md" && $0.verb == .removed }
        XCTAssertEqual(removedEvs.count, 1)
    }

    func testUnreachableOffScanAndOfflinePendingHistoryPreserveProtection() async throws {
        let root = try self.makeTempDir("unreach-offline")
        let storeDir = try self.makeTempDir("unreach-offline-store")
        let nowMs: Int64 = 1_760_000_000_000
        let oldMs = nowMs - 60 * 24 * 60 * 60 * 1_000
        let recentMs = nowMs - 5 * 24 * 60 * 60 * 1_000

        try self.writeText(root, "owner.md", "# owner\n", mtimeMs: recentMs)
        try self.seedBoardCore(root, prefix: "board-core", mtimeMs: recentMs)
        try self.writeText(root, "board-core/old.md", "# old\n", mtimeMs: oldMs)
        try self.writeJPEG(root, "board-core/icon.jpg", mtimeMs: oldMs)
        try self.writeJPEG(root, "outside.jpg", mtimeMs: oldMs)

        let fs = SoftwarePkgFS()
        let transport = SoftwarePkgTransport()
        let clock = SoftwarePkgClock(ms: nowMs)
        let store = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine = await MainActor.run {
            let e = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }

        // Case 1: Known photo capability, then go offline during confirmFolder -> flip ON before initial
        // photo scan reaches journal -> icon.jpg must NOT be trapped in preOptInExcluded once online.
        await engine.refreshJournalMetadata()
        let pickedFid6 = await engine.handlePickedFolder(url: root)
        let fid = try XCTUnwrap(pickedFid6)
        await MainActor.run { engine.isPairedProvider = { false } }
        let confirmed6 = await engine.confirmFolder(folderID: fid, range: .last30Days)
        XCTAssertTrue(confirmed6)
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        await MainActor.run { engine.isPairedProvider = { true } }
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        if case .state(let st1) = await MainActor.run(body: { store.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertFalse(st1.preOptInExcluded.contains(where: { $0.relPath == "board-core/icon.jpg" }))
            XCTAssertTrue(st1.items.values.contains(where: { $0.relPath == "board-core/icon.jpg" }))
        } else {
            XCTFail("expected photo state")
        }

        // Case 2: OFF -> unreachable OFF scan preserves silent prefix -> ON still excludes pre-span old2.md.
        try self.writeText(root, "board-core/old2.md", "# pre-span 2\n", mtimeMs: oldMs)
        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        await engine.awaitPhotoSyncTasks()
        fs.extraUnreachablePrefixes = ["board-core"]
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        fs.extraUnreachablePrefixes = []
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        clock.advance(ms: 600_000)
        await engine.drainPending()
        XCTAssertFalse(transport.allEvents().contains(where: { $0.relPath == "board-core/old2.md" }))
    }

    func testOffActorWalkToggleRacePhotoWalkRaceMidUploadOffAndChooseSubstate() async throws {
        let root = try self.makeTempDir("races")
        let storeDir = try self.makeTempDir("races-store")
        let nowMs: Int64 = 1_760_000_000_000
        let t1 = nowMs - 1_200_000
        let t2 = nowMs - 600_000

        try self.writeText(root, "owner.md", "# owner\n", mtimeMs: t1)
        try self.seedBoardCore(root, prefix: "board-core", mtimeMs: t1)
        try self.writeText(root, "board-core/chunk1.md", "# c1\n", mtimeMs: t1)
        try self.writeText(root, "board-core/chunk2.md", "# c2\n", mtimeMs: t2)
        try self.writeJPEG(root, "board-core/icon.jpg", mtimeMs: t1)
        try self.writeJPEG(root, "outside.jpg", mtimeMs: t1)

        let fs = SoftwarePkgFS()
        let transport = SoftwarePkgTransport()
        let clock = SoftwarePkgClock(ms: nowMs)
        let store = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine = await MainActor.run {
            let e = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }

        await engine.refreshJournalMetadata()
        let picked = await engine.handlePickedFolder(url: root)
        let fid = try XCTUnwrap(picked)

        // 1. Mid-upload OFF race: confirm ON with 2 separate 5-min windows, flip OFF inside uploadSegment ->
        // in-flight chunk aborts and chunk 2 is NOT pulled while softwarePackagesRechecking is active.
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        transport.onUploadSegment = { _ in
            await engine.setIncludeSoftwarePackages(folderID: fid, on: false)
        }
        let confirmed = await engine.confirmFolder(folderID: fid, range: .everything)
        XCTAssertTrue(confirmed)
        clock.advance(ms: 600_000)
        await engine.drainPending()
        XCTAssertFalse(transport.allEvents().contains(where: { $0.relPath.hasPrefix("board-core/") }))

        // 2. AC #8(a): off-actor folder walk ON -> OFF discards stale walk via softwareChoiceEpoch.
        await engine.setIncludeSoftwarePackages(folderID: fid, on: true)
        try self.writeText(root, "board-core/race_walk.md", "# race\n", mtimeMs: clock.nowMs() - 10_000)
        let entered = SyncSignalBox()
        let gate = SyncSignalBox()
        fs.gateEntered = entered
        fs.gateOnIncludeTrue = gate
        let staleScan = Task { await engine.scanFolder(folderID: fid) }
        await entered.waitAsync()
        let flipOffTask = Task { await engine.setIncludeSoftwarePackages(folderID: fid, on: false) }
        try await Task.sleep(for: .milliseconds(30))
        fs.gateOnIncludeTrue = nil
        gate.signal()
        await staleScan.value
        await flipOffTask.value
        clock.advance(ms: 600_000)
        await engine.drainPending()
        XCTAssertFalse(transport.allEvents().contains(where: { $0.relPath == "board-core/race_walk.md" }))
        let recheckingDone = await MainActor.run { engine.isRecheckingSoftwarePackages(for: fid) }
        XCTAssertFalse(recheckingDone)

        // 3. AC #8(b): performWalkAndProbes concurrent ON -> OFF commit rejected via photoStateEpoch.
        transport.statusOverride = PhotoCollectionStatus(
            collection: .folder(deviceCID: transport.deviceCID, folderID: fid),
            state: "on",
            substate: "choose",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(scannedTotal: 1, available: 1)
        )
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        // Reload engine from disk (lastStatus == nil, photoAwaitingInitialRange persisted) ->
        // substate == "choose" must probe board-core/icon.jpg instead of trapping it in preOptInExcluded.
        let store2 = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine2 = await MainActor.run {
            let e = FoldersEngine(store: store2, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { true }
            return e
        }
        await engine2.refreshJournalMetadata()
        await engine2.setIncludeSoftwarePackages(folderID: fid, on: true)
        await engine2.awaitPhotoSyncTasks()
        if case .state(let stChoose) = await MainActor.run(body: { store2.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertFalse(stChoose.preOptInExcluded.contains(where: { $0.relPath == "board-core/icon.jpg" }))
            XCTAssertTrue(stChoose.items.values.contains(where: { $0.relPath == "board-core/icon.jpg" }))
        } else {
            XCTFail("expected photo state after choose restart")
        }

        // Now test concurrent photo walk ON -> OFF epoch rejection AND immediate retirement of already-indexed
        // `board-core/icon.jpg` + `pendingWanted` lease!
        try self.writeJPEG(root, "board-core/race_photo.jpg", mtimeMs: clock.nowMs() - 10_000)
        let pEntered = SyncSignalBox()
        let pGate = SyncSignalBox()
        fs.gateEntered = pEntered
        fs.gateOnIncludeTrue = pGate
        let photoTask = Task { await engine2.syncFolderPhotos(folderID: fid, allowRemote: false) }
        await pEntered.waitAsync()
        await engine2.setIncludeSoftwarePackages(folderID: fid, on: false)
        fs.gateOnIncludeTrue = nil
        pGate.signal()
        await photoTask.value
        if case .state(let stAfterRace) = await MainActor.run(body: { store2.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertFalse(stAfterRace.items.values.contains(where: { $0.relPath == "board-core/race_photo.jpg" }))
            XCTAssertFalse(stAfterRace.items.values.contains(where: { $0.relPath == "board-core/icon.jpg" }), "ON->OFF must immediately retire already-indexed package photos")
            XCTAssertTrue(stAfterRace.pendingWanted.isEmpty)
        } else {
            XCTFail("expected photo state after race")
        }

        // 4. Symmetric OFF -> ON race while an OFF photo pass is in flight: `photoSyncRequestedAgain` MUST
        // immediately run a follow-up pass once the stale pass exits, draining `photoUncoveredSoftwarePrefixes`
        // and clearing `needsWalkBeforeFullScan`.
        let offEntered = SyncSignalBox()
        let offGate = SyncSignalBox()
        fs.gateEntered = offEntered
        fs.gateOnIncludeFalse = offGate
        let offPhotoTask = Task { await engine2.syncFolderPhotos(folderID: fid, allowRemote: false) }
        await offEntered.waitAsync()
        await engine2.setIncludeSoftwarePackages(folderID: fid, on: true)
        fs.gateOnIncludeFalse = nil
        offGate.signal()
        await offPhotoTask.value
        let uncoveredAfterSymRace = await MainActor.run { engine2.folder(id: fid)?.photoUncoveredSoftwarePrefixList ?? [] }
        XCTAssertTrue(uncoveredAfterSymRace.isEmpty, "OFF->ON racing an in-flight photo pass must re-run and drain photoUncoveredSoftwarePrefixes")
        if case .state(let stAfterSymRace) = await MainActor.run(body: { store2.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertTrue(stAfterSymRace.items.values.contains(where: { $0.relPath == "board-core/icon.jpg" }))
            XCTAssertFalse(stAfterSymRace.needsWalkBeforeFullScan)
        } else {
            XCTFail("expected photo state after symmetric OFF->ON race")
        }

        // 5. Offline ON -> OFF retirement: even while unpaired/offline (`syncFolderPhotos` cannot run),
        // flipping software OFF runs `lookThrough` and IMMEDIATELY retires `board-core/icon.jpg` AND its
        // `pendingWanted` lease from persisted `photoStates[fid]`.
        if case .state(var stSeeded) = await MainActor.run(body: { store2.loadPhotoSyncState(folderID: fid) }),
           let iconEntry = stSeeded.items.values.first(where: { $0.relPath == "board-core/icon.jpg" })
        {
            stSeeded.pendingWanted[iconEntry.candidateID] = FolderPhotoPendingWantedLease(
                item: PhotoWantedContractItem(
                    candidateID: iconEntry.candidateID,
                    capturedAt: "2025-10-09T00:00:00Z",
                    reasonKind: "initial_range",
                    deliveryMode: "preview_512",
                    maxEdge: 512,
                    maxBytes: 262_144,
                    selectionRevision: "srev-offline",
                    wantedRevision: "wrev-offline",
                    canReportGone: true
                ),
                boundRevision: iconEntry.revision
            )
            await MainActor.run { _ = store2.savePhotoSyncState(stSeeded, folderID: fid) }
        } else {
            XCTFail("expected board-core/icon.jpg indexed before offline ON->OFF test")
        }
        // Reload engine3 offline so photoStates loads the seeded lease from disk, then flip OFF offline!
        let store3 = await MainActor.run { FoldersStore(fileURL: storeDir.appendingPathComponent("ledger.json")) }
        let engine3 = await MainActor.run {
            let e = FoldersEngine(store: store3, fileSystem: fs, transport: transport, clock: clock)
            e.isPairedProvider = { false }
            return e
        }
        await engine3.setIncludeSoftwarePackages(folderID: fid, on: false)
        if case .state(let stOfflineOff) = await MainActor.run(body: { store3.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertFalse(stOfflineOff.items.values.contains(where: { $0.relPath == "board-core/icon.jpg" }), "offline ON->OFF lookThrough must immediately retire package photo")
            XCTAssertTrue(stOfflineOff.pendingWanted.isEmpty, "offline ON->OFF lookThrough must immediately drop package pendingWanted lease")
        } else {
            XCTFail("expected photo state after offline ON->OFF")
        }

        // 6. bootstrapZeroScanPending ON -> OFF must clear `needsWalkBeforeFullScan` deterministically
        // (stay offline so the 0-item bootstrap scan cannot race ahead and complete before the OFF toggle).
        await MainActor.run {
            _ = engine3.setPhotoPath(id: fid, enabled: false)
            _ = engine3.setPhotoPath(id: fid, enabled: true, includeHistory: false)
        }
        await engine3.awaitPhotoSyncTasks()
        await engine3.setIncludeSoftwarePackages(folderID: fid, on: true)
        if case .state(let stBootstrapOn) = await MainActor.run(body: { store3.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertTrue(stBootstrapOn.bootstrapZeroScanPending)
            XCTAssertTrue(stBootstrapOn.needsWalkBeforeFullScan)
        } else {
            XCTFail("expected photo state after bootstrap ON")
        }
        await engine3.setIncludeSoftwarePackages(folderID: fid, on: false)
        if case .state(let stBootstrap) = await MainActor.run(body: { store3.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertTrue(stBootstrap.bootstrapZeroScanPending)
            XCTAssertFalse(stBootstrap.needsWalkBeforeFullScan, "ON->OFF during bootstrapZeroScanPending must clear needsWalkBeforeFullScan")
        } else {
            XCTFail("expected photo state after bootstrap ON->OFF")
        }

        // 7. Atomic multi-prefix (`pkgA`, `pkgB`) Pass-1 partial failure + unrelated unreachable dir (`denied`) +
        // flip-OFF: `pkgA/iconA.jpg` MUST retire immediately, `needsFullScan` stays false, and `needsWalkBeforeFullScan` clears.
        await MainActor.run { engine3.isPairedProvider = { true } }
        try self.seedBoardCore(root, prefix: "pkgA", mtimeMs: t1)
        try self.seedBoardCore(root, prefix: "pkgB", mtimeMs: t1)
        try self.writeJPEG(root, "pkgA/iconA.jpg", mtimeMs: t1)
        try self.writeJPEG(root, "pkgB/iconB.jpg", mtimeMs: t1)
        transport.statusOverride = PhotoCollectionStatus(
            collection: .folder(deviceCID: transport.deviceCID, folderID: fid),
            state: "on",
            substate: "steady",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(scannedTotal: 1, available: 1),
            historyEstimates: [
                "none": PhotoCollectionHistoryEstimate(covered: false),
                "30d": PhotoCollectionHistoryEstimate(covered: true),
            ]
        )
        await engine3.refreshJournalMetadata()
        await engine3.syncFolderPhotos(folderID: fid, allowRemote: false)
        await engine3.scanAll()
        fs.extraUnreachablePrefixes = ["denied"]
        fs.failInspectOncePaths = ["pkgB/iconB.jpg"]
        await engine3.setIncludeSoftwarePackages(folderID: fid, on: true)
        await engine3.awaitPhotoSyncTasks()
        fs.failInspectOncePaths = []
        await engine3.setIncludeSoftwarePackages(folderID: fid, on: false)
        await engine3.awaitPhotoSyncTasks()
        fs.extraUnreachablePrefixes = []
        if case .state(let stMultiOff) = await MainActor.run(body: { store3.loadPhotoSyncState(folderID: fid) }) {
            XCTAssertFalse(stMultiOff.items.values.contains(where: { $0.relPath == "pkgA/iconA.jpg" }), "atomic uncovered carry must retire pkgA immediately on flip-OFF")
            XCTAssertFalse(stMultiOff.needsWalkBeforeFullScan, "flip-OFF after partial multi-prefix pass must not wedge needsWalkBeforeFullScan")
            XCTAssertFalse(stMultiOff.needsFullScan, "partial multi-prefix pass must not arm needsFullScan before all prefixes finish")
        } else {
            XCTFail("expected photo state after multi-prefix flip-OFF")
        }
    }
}
