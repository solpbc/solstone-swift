// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreGraphics
import Foundation
import ImageIO
import SolstonePhotosCore
import UniformTypeIdentifiers
import XCTest
@testable import solstone_swift

private nonisolated final class FolderPhotosStubClock: FolderClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int64
    var timeZone: TimeZone { TimeZone(secondsFromGMT: 0)! }

    init(ms: Int64) { self.ms = ms }

    func nowMs() -> Int64 { self.lock.withLock { self.ms } }
    func offsetSeconds(at ms: Int64) -> Int { 0 }
    func advance(ms delta: Int64) { self.lock.withLock { self.ms += delta } }
}

private nonisolated final class FolderPhotosStubTransport: FoldersTransport, @unchecked Sendable {
    private let lock = NSLock()
    var folderCapability: Bool? = true
    var folderPhotosCapability: Bool? = true
    var supported: FolderSupportedList? = .default
    var facets: (FolderFacetsAvailability, [FolderFacet]) = (.ready, [])

    var scanStarts: [FolderPhotoScanStartRequest] = []
    var scanBatches: [FolderPhotoScanBatchRequest] = []
    var scanFinishes: [FolderPhotoScanFinishRequest] = []
    var scanChanges: [FolderPhotoScanChangesRequest] = []
    var configures: [FolderPhotoConfigureRequest] = []
    var nonCopies: [PhotoNonCopyReport] = []
    var uploadedSegments: [FolderSegmentDelivery] = []
    var uploadedPixels: [(filename: String, bytes: Data, meta: MetaPhotoUpload, capturedAt: String?)] = []

    var deviceCID: String = "cid-ios-test"
    var statusOverride: PhotoCollectionStatus?
    var wantedQueue: [FolderPhotoWantedResponse] = []
    var configureResultOverride: FolderPhotoHTTPResult<PhotoCollectionStatus>?
    var scanStartResultOverride: FolderPhotoHTTPResult<FolderPhotoScanStartResponse>?
    var statusResultOverride: FolderPhotoHTTPResult<FolderPhotoStatusResponse>?
    var pixelUploadResultOverride: FolderPhotoPixelUploadResult?
    var ownerActionWhileWanted: (@Sendable () async -> Void)?
    var journalTurnedOff = false
    var dropNextScanStartReply = false
    var journalPaused = false

    private func defaultStatus(folderID: String) -> PhotoCollectionStatus {
        if let override = self.statusOverride { return override }
        return PhotoCollectionStatus(
            collection: .folder(deviceCID: self.deviceCID, folderID: folderID),
            state: "setting_up",
            substate: "choose",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(scannedTotal: 1, available: 1)
        )
    }

    func checkCapability() async -> Bool? {
        self.lock.withLock { self.folderCapability }
    }

    func checkCapabilities() async -> (folder: Bool?, folderPhotos: Bool?) {
        self.lock.withLock { (self.folderCapability, self.folderPhotosCapability) }
    }

    func fetchFacets() async -> (FolderFacetsAvailability, [FolderFacet]) {
        self.lock.withLock { self.facets }
    }

    func fetchSupported() async -> FolderSupportedList? {
        self.lock.withLock { self.supported }
    }

    func fetchEstimate(folderID: String, items: [FolderEstimateItem]) async -> FolderBackfillEstimate? {
        FolderBackfillEstimate(segments: 1, days: 1, thoughts: 0, alreadyInJournal: 0, fromJournal: true)
    }

    func uploadSegment(
        _ delivery: FolderSegmentDelivery,
        supported: FolderSupportedList,
        canSend: @escaping @Sendable () async -> Bool,
        readContent: @escaping @Sendable (FolderStagedContentFile) -> Data?
    ) async -> FolderDeliveryOutcome {
        guard await canSend() else { return .hold }
        for staged in delivery.contentFiles { _ = readContent(staged) }
        self.lock.withLock { self.uploadedSegments.append(delivery) }
        return .delivered
    }

    func postFolderPhotoScanStart(_ request: FolderPhotoScanStartRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanStartResponse> {
        self.lock.withLock {
            self.scanStarts.append(request)
            if let override = self.scanStartResultOverride { return override }
            if self.journalTurnedOff {
                if !request.activate {
                    return .permanentFailure(statusCode: 400, reasonCode: "photo collection is turned off")
                }
                self.journalTurnedOff = false
            }
            if self.dropNextScanStartReply {
                self.dropNextScanStartReply = false
                return .retryable(statusCode: nil, retryAfterMs: nil)
            }
            return .ok(FolderPhotoScanStartResponse(
                ok: true,
                collection: .folder(deviceCID: self.deviceCID, folderID: request.folderID)
            ))
        }
    }

    func postFolderPhotoScanBatch(_ request: FolderPhotoScanBatchRequest) async -> FolderPhotoHTTPResult<FolderPhotoScanBatchResponse> {
        self.lock.withLock {
            self.scanBatches.append(request)
            return .ok(FolderPhotoScanBatchResponse(
                ok: true,
                accepted: request.candidates.count
            ))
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
        self.lock.withLock {
            self.configures.append(request)
            if let override = self.configureResultOverride { return override }
            return .ok(self.defaultStatus(folderID: request.folderID))
        }
    }

    func fetchFolderPhotoWanted(folderID: String, limit: Int) async -> FolderPhotoHTTPResult<FolderPhotoWantedResponse> {
        let hook: (@Sendable () async -> Void)? = self.lock.withLock {
            let h = self.ownerActionWhileWanted
            self.ownerActionWhileWanted = nil
            return h
        }
        if let hook {
            await hook()
        }
        return self.lock.withLock {
            if self.journalTurnedOff {
                return .permanentFailure(statusCode: 400, reasonCode: "photo collection is turned off")
            }
            if self.journalPaused {
                return .ok(FolderPhotoWantedResponse(
                    collection: .folder(deviceCID: self.deviceCID, folderID: folderID),
                    backpressured: false,
                    paused: true,
                    wanted: []
                ))
            }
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
        self.lock.withLock {
            self.nonCopies.append(request)
            return .ok(FolderPhotoNonCopyResponse(
                ok: true,
                status: request.status.rawValue,
                candidateID: request.candidateID,
                wantedRevision: request.wantedRevision
            ))
        }
    }

    func fetchFolderPhotoStatus(folderID: String) async -> FolderPhotoHTTPResult<FolderPhotoStatusResponse> {
        self.lock.withLock {
            if let override = self.statusResultOverride { return override }
            if self.journalTurnedOff {
                return .ok(FolderPhotoStatusResponse(
                    ok: true,
                    status: PhotoCollectionStatus(
                        collection: .folder(deviceCID: self.deviceCID, folderID: folderID),
                        state: "off",
                        substate: "turned_off",
                        upgradeState: .sharedPhotoPathActive
                    )
                ))
            }
            return .ok(FolderPhotoStatusResponse(ok: true, status: self.defaultStatus(folderID: folderID)))
        }
    }

    func uploadFolderPhotoPixels(
        filename: String,
        bytes: Data,
        metaPhoto: MetaPhotoUpload,
        capturedAt: String?,
        canSend: @escaping @Sendable () async -> Bool
    ) async -> FolderPhotoPixelUploadResult {
        guard await canSend() else { return .retryable(statusCode: nil, retryAfterMs: nil) }
        return self.lock.withLock {
            self.uploadedPixels.append((filename, bytes, metaPhoto, capturedAt))
            if let override = self.pixelUploadResultOverride { return override }
            return .ack(PhotoPixelReceiptAck(
                collection: metaPhoto.collection,
                candidateID: metaPhoto.assetID,
                wantedRevision: metaPhoto.wantedRevision,
                clientClass: .delivered,
                receiptID: "rcpt-ios-1"
            ))
        }
    }
}

private nonisolated final class CloudPlaceholderFolderFS: FolderFileSystem, @unchecked Sendable {
    private let inner = LiveFolderFileSystem()
    private let lock = NSLock()
    var placeholderPaths: Set<String> = []
    private(set) var fetchFromCloudCalls: [String] = []
    private(set) var releaseCloudCalls: [String] = []
    var onPreparePreview: (@Sendable () -> Void)?

    func probePickedFolder(url: URL) throws -> FolderProbeResult {
        try self.inner.probePickedFolder(url: url)
    }

    func walk(bookmarkData: Data?, fallbackPath: String, isCloudProvider: Bool) throws -> FolderWalkOutcome {
        var out = try self.inner.walk(bookmarkData: bookmarkData, fallbackPath: fallbackPath, isCloudProvider: isCloudProvider)
        let placeholders = self.lock.withLock { self.placeholderPaths }
        for i in out.files.indices where placeholders.contains(out.files[i].relPath) {
            out.files[i].isPlaceholder = true
            out.files[i].isScreenshot = false
            out.placeholdersSkipped += 1
        }
        return out
    }

    func readFile(bookmarkData: Data?, fallbackPath: String, relPath: String, maxBytes: UInt64) throws -> Data? {
        if self.lock.withLock({ self.placeholderPaths.contains(relPath) }) { return nil }
        return try self.inner.readFile(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, maxBytes: maxBytes)
    }

    func fileExists(bookmarkData: Data?, fallbackPath: String, relPath: String, requireLocal: Bool) -> Bool {
        if requireLocal && self.lock.withLock({ self.placeholderPaths.contains(relPath) }) { return false }
        return self.inner.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: requireLocal)
    }

    func fileMetadata(bookmarkData: Data?, fallbackPath: String, relPath: String) -> FolderPlatformMetadata? {
        self.inner.fileMetadata(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath)
    }

    func fetchFromCloud(bookmarkData: Data?, fallbackPath: String, relPath: String, timeout: TimeInterval) -> Bool {
        self.lock.withLock {
            self.fetchFromCloudCalls.append(relPath)
            self.placeholderPaths.remove(relPath)
        }
        return true
    }

    func releaseCloudDownload(bookmarkData: Data?, fallbackPath: String, relPath: String, sizeBytes: UInt64, mtimeMs: Int64) {
        self.lock.withLock { self.releaseCloudCalls.append(relPath) }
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
        let hook: (@Sendable () -> Void)? = self.lock.withLock {
            let h = self.onPreparePreview
            self.onPreparePreview = nil
            return h
        }
        hook?()
        if self.lock.withLock({ self.placeholderPaths.contains(relPath) }) {
            guard allowRemote else { return .failure(.cloudWaiting) }
            guard self.fetchFromCloud(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, timeout: timeout) else {
                return .failure(.cloudWaiting)
            }
            switch self.inner.preparePhotoPreview512(
                bookmarkData: bookmarkData,
                fallbackPath: fallbackPath,
                relPath: relPath,
                maxEdge: maxEdge,
                maxBytes: maxBytes,
                allowRemote: false,
                timeout: timeout
            ) {
            case .success(let p):
                return .success(FolderPhotoPreparedPayload(bytes: p.bytes, originalSHA256: p.originalSHA256, downloadedFromCloud: true))
            case .failure(let f):
                return .failure(f)
            }
        }
        return self.inner.preparePhotoPreview512(
            bookmarkData: bookmarkData,
            fallbackPath: fallbackPath,
            relPath: relPath,
            maxEdge: maxEdge,
            maxBytes: maxBytes,
            allowRemote: allowRemote,
            timeout: timeout
        )
    }
}

@MainActor
final class FolderPhotosTests: XCTestCase {
    private let validSHA = String(repeating: "a", count: 64)

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstone-folder-photos-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeJPEG(
        width: Int = 80,
        height: Int = 60,
        dateTimeOriginal: String? = "2026:07:14 10:00:00",
        offset: String? = "+00:00",
        software: String? = nil
    ) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw XCTSkip("CGContext unavailable")
        }
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        var exif: [CFString: Any] = [:]
        if let dateTimeOriginal { exif[kCGImagePropertyExifDateTimeOriginal] = dateTimeOriginal }
        if let offset { exif[kCGImagePropertyExifOffsetTimeOriginal] = offset }
        if !exif.isEmpty { props[kCGImagePropertyExifDictionary] = exif }
        if let software {
            props[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFSoftware: software]
        }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    // MARK: - B1 / Pre-upgrade Compatibility, Store Fail-Closed, & Classifier Guards

    func testPreUpgradeLedgerDecodesWithSafeDefaultsAndPhotoStoreKeepsWhatItCannotUse() throws {
        let dir = try self.makeTempDir("preupgrade")
        let ledgerURL = dir.appendingPathComponent("ledger.json")
        let legacyJSON = Data("""
        {
          "v": 1,
          "folders": [
            {
              "id": "legacy-1",
              "name": "Legacy",
              "displayLabel": "Legacy",
              "canonicalPath": "/tmp/legacy",
              "mode": "on",
              "returning": true,
              "kinds": {
                "notes": true,
                "documents": true,
                "transcripts": true,
                "screenshots": true,
                "photos": true,
                "other": true
              }
            }
          ]
        }
        """.utf8)
        try legacyJSON.write(to: ledgerURL)

        let store = FoldersStore(fileURL: ledgerURL)
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.ledger.folders.count, 1)
        let rec = try XCTUnwrap(store.ledger.folders.first)
        XCTAssertFalse(rec.photoPathOptedIn)
        XCTAssertFalse(rec.photoHistoryOptedIn)
        XCTAssertFalse(rec.keepOriginals)
        XCTAssertEqual(rec.photoInterpretation, .mixed)
        XCTAssertTrue(store.ledger.pendingPhotoTurnOffs.isEmpty)

        // Photo state that makes no sense is reported as such, and kept once it is set aside.
        let corruptURL = store.photoSyncStateURL(for: "legacy-1")
        try FileManager.default.createDirectory(at: corruptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let corruptPayload = Data("{not-valid-json".utf8)
        try corruptPayload.write(to: corruptURL)
        guard case .broken = store.loadPhotoSyncState(folderID: "legacy-1") else { return XCTFail("not reported") }
        XCTAssertEqual(try Data(contentsOf: corruptURL), corruptPayload)
        XCTAssertTrue(store.setAsidePhotoSyncState(folderID: "legacy-1"))
        XCTAssertEqual(try Data(contentsOf: store.unreadPhotoSyncStateURL(for: "legacy-1")), corruptPayload)
        guard case .missing = store.loadPhotoSyncState(folderID: "legacy-1") else { return XCTFail("still there") }

        // Valid save persists zero journal/device identity.
        var cleanState = FolderPhotoSyncState()
        cleanState.hydrateCollection(.folder(deviceCID: "secret-cid-never-on-disk", folderID: "fresh-1"))
        XCTAssertTrue(store.savePhotoSyncState(cleanState, folderID: "fresh-1"))
        let savedText = String(decoding: try Data(contentsOf: store.photoSyncStateURL(for: "fresh-1")), as: UTF8.self)
        XCTAssertFalse(savedText.contains("secret-cid-never-on-disk"))
    }

    func testClassifierSharedPhotoPathRoutesMetadataOnlyAndBlocksProactiveCloudHydration() {
        let photosOnlyKinds = FolderKinds(notes: false, documents: false, transcripts: false, screenshots: false, photos: true, other: false)
        let (kind, delivery) = FoldersClassifier.classifyFile(
            extensionLower: "jpg",
            sizeBytes: 500_000,
            isScreenshot: false,
            noteBytes: nil,
            kinds: photosOnlyKinds,
            supported: .default,
            sharedPhotoPath: true
        )!
        XCTAssertEqual(kind, .photo)
        XCTAssertEqual(delivery, .metadataOnly, "Shared photo path must keep copy-day metadata activity even when kinds.other == false")

        // Even with kinds.screenshots == true && kinds.photos == true, cloud-only still images MUST NOT proactively download!
        XCTAssertFalse(FoldersClassifier.couldBeContent(
            extensionLower: "jpg",
            sizeBytes: 500_000,
            kinds: .allOn,
            supported: .default,
            sharedPhotoPath: true
        ))
        XCTAssertFalse(FoldersClassifier.couldBeContent(
            extensionLower: "png",
            sizeBytes: 500_000,
            kinds: .allOn,
            supported: .default,
            sharedPhotoPath: true
        ))
        // Legacy path (sharedPhotoPath == false) still treats images as content candidates.
        XCTAssertTrue(FoldersClassifier.couldBeContent(
            extensionLower: "jpg",
            sizeBytes: 500_000,
            kinds: .allOn,
            supported: .default,
            sharedPhotoPath: false
        ))

        // MetadataAck with releases_pending_pixels == true MUST be rejected by classifyUploadReply.
        let badMetaBody = Data("""
        {"status":"ok","metadata_ack":{"ack_kind":"metadata_activity","collection":{"kind":"folder","device_cid":"cid-1","folder_id":"f1"},"events_accepted":1,"pending_pixels_remaining":1,"releases_pending_pixels":true,"segment":{"day":"20261208","stream":"folder","segment":"120000_300"}}}
        """.utf8)
        XCTAssertEqual(FoldersWire.classifyUploadReply(statusCode: 200, body: badMetaBody), .hold)

        let goodMetaBody = Data("""
        {"status":"ok","metadata_ack":{"ack_kind":"metadata_activity","collection":{"kind":"folder","device_cid":"cid-1","folder_id":"f1"},"events_accepted":1,"pending_pixels_remaining":1,"releases_pending_pixels":false,"segment":{"day":"20261208","stream":"folder","segment":"120000_300"}}}
        """.utf8)
        XCTAssertEqual(FoldersWire.classifyUploadReply(statusCode: 200, body: goodMetaBody), .delivered)
    }

    func testLiveWalkerExcludesPhotoLibraryPackagesAndUsesBoundedScreenshotCheck() throws {
        let dir = try self.makeTempDir("walker")
        let pkg = dir.appendingPathComponent("Archive.photoslibrary/originals", isDirectory: true)
        let lr = dir.appendingPathComponent("Catalog.lrdata", isDirectory: true)
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lr, withIntermediateDirectories: true)

        let normalJPG = try self.makeJPEG()
        var paddedScreenshot = try self.makeJPEG(software: "Apple Screenshot")
        paddedScreenshot.append(Data(repeating: 0x00, count: 2_200_000)) // >2 MiB padding past EOI

        try normalJPG.write(to: pkg.appendingPathComponent("inside.jpg"))
        try normalJPG.write(to: lr.appendingPathComponent("thumb.jpg"))
        try normalJPG.write(to: dir.appendingPathComponent("photo.jpg"))
        try paddedScreenshot.write(to: dir.appendingPathComponent("shot.jpg"))

        let fs = LiveFolderFileSystem()
        let walk = try fs.walk(bookmarkData: nil, fallbackPath: dir.path, isCloudProvider: false)
        let names = Set(walk.files.map(\.relPath))
        XCTAssertEqual(names, ["photo.jpg", "shot.jpg"])
        XCTAssertEqual(walk.files.first(where: { $0.relPath == "shot.jpg" })?.isScreenshot, true)
        XCTAssertEqual(walk.files.first(where: { $0.relPath == "photo.jpg" })?.isScreenshot, false)
    }

    // MARK: - B2: End-to-End Engine Workflows, History Guard, Cloud Guard, & Lifecycle

    func testNewFolderSetupActivitySpanNeverAuthorizesPhotosAndDeliversPreviewAndOriginal() async throws {
        let root = try self.makeTempDir("new-folder")
        let folderDir = root.appendingPathComponent("Trips", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let imgBytes = try self.makeJPEG(width: 120, height: 90, dateTimeOriginal: "2026:07:14 10:00:00", offset: "+00:00")
        try imgBytes.write(to: folderDir.appendingPathComponent("IMG_001.jpg"))

        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let transport = FolderPhotosStubTransport()
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { true }
        await engine.refreshJournalMetadata()
        XCTAssertEqual(engine.folderPhotosCapabilityListed, true)

        let pickedID = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(pickedID)
        let setupRecord = try XCTUnwrap(engine.folder(id: fid))
        XCTAssertTrue(setupRecord.photoPathOptedIn)
        XCTAssertFalse(setupRecord.keepOriginals)
        XCTAssertFalse(setupRecord.photoHistoryOptedIn)

        // Confirm with FolderBackfillRange.everything: ordinary activity span MUST NOT authorize photo history!
        let confirmed = await engine.confirmFolder(folderID: fid, range: .everything)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(transport.scanStarts.count, 1)
        XCTAssertEqual(transport.scanFinishes.count, 1)
        XCTAssertEqual(transport.uploadedPixels.count, 0, "Zero historical photo pixels may leave before journal selection")
        XCTAssertEqual(engine.photoIOCounters.snapshot().fullReads, 0, "Zero pre-selection full reads during discovery")
        // Ordinary folder segment must have ZERO photo content parts (copy-day metadata only).
        XCTAssertTrue(transport.uploadedSegments.allSatisfy { $0.contentFiles.allSatisfy { $0.kind != .photo } })
        XCTAssertEqual(engine.photoStatus(for: fid)?.collectionDeviceCID, "cid-ios-test")
        XCTAssertEqual(engine.photoStatus(for: fid)?.substate, "choose")

        // Now journal leases IMG_001.jpg as preview_512 -> uploads library_photo.jpg!
        let candidateID = try XCTUnwrap(transport.scanBatches.first?.candidates.first?.candidateID)
        transport.wantedQueue = [
            FolderPhotoWantedResponse(
                collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
                wanted: [
                    PhotoWantedContractItem(
                        candidateID: candidateID,
                        capturedAt: "2026-07-14T10:00:00Z",
                        reasonKind: "initial_range",
                        deliveryMode: "preview_512",
                        maxEdge: 512,
                        maxBytes: 262_144,
                        selectionRevision: "srev-1",
                        wantedRevision: "wrev-1",
                        canReportGone: true
                    ),
                ]
            ),
        ]
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.uploadedPixels.count, 1)
        XCTAssertEqual(transport.uploadedPixels[0].filename, "library_photo.jpg")
        XCTAssertEqual(transport.uploadedPixels[0].meta.deliveryMode, .preview512)
        XCTAssertTrue(PhotosImageEncoder.isRasterOnlyJPEG(transport.uploadedPixels[0].bytes))
        XCTAssertEqual(transport.uploadedPixels[0].meta.senderOriginalSHA256, PhotosHashing.sha256Hex(imgBytes))

        // Turn on keep_originals -> journal leases original -> uploads exact photo_original.jpg bytes!
        engine.setKeepOriginals(id: fid, enabled: true)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.configures.last?.keepOriginals, true)

        transport.wantedQueue = [
            FolderPhotoWantedResponse(
                collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
                wanted: [
                    PhotoWantedContractItem(
                        candidateID: candidateID,
                        capturedAt: "2026-07-14T10:00:00Z",
                        reasonKind: "keep_originals",
                        deliveryMode: "original",
                        maxBytes: 64 * 1024 * 1024,
                        selectionRevision: "srev-2",
                        wantedRevision: "wrev-2",
                        canReportGone: true
                    ),
                ]
            ),
        ]
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.uploadedPixels.count, 2)
        XCTAssertEqual(transport.uploadedPixels[1].filename, "photo_original.jpg")
        XCTAssertEqual(transport.uploadedPixels[1].bytes, imgBytes)
        XCTAssertEqual(transport.uploadedPixels[1].meta.deliveryMode, .original)
        XCTAssertEqual(transport.uploadedPixels[1].meta.renditionKind, .original)
    }

    func testAListThatCannotBeUsedCountsAsKeptBack() throws {
        let url = try self.makeTempDir("list").appendingPathComponent("ledger.json")
        func holds() -> Bool {
            FoldersEngine(store: FoldersStore(fileURL: url), transport: FolderPhotosStubTransport()).holdsUncounted
        }
        XCTAssertFalse(holds(), "no folder was ever set up")
        XCTAssertTrue(FoldersStore(fileURL: url).save())
        XCTAssertFalse(holds(), "a list without folders")
        try Data("{".utf8).write(to: url)
        XCTAssertTrue(holds(), "a damaged list")
    }

    func testAFolderPhotoCountsForItsJournalOnlyWhenItWentInAndIsKeptBackUntilThen() async throws {
        for (answer, tookIn) in [(.delivered, true), (.notWanted, false)] as [(PhotoPixelReceiptClientClass, Bool)] {
            let root = try self.makeTempDir("counts-\(answer.rawValue)")
            let folderDir = root.appendingPathComponent("Trips", isDirectory: true)
            try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
            try self.makeJPEG().write(to: folderDir.appendingPathComponent("IMG_001.jpg"))
            let transport = FolderPhotosStubTransport()
            let engine = FoldersEngine(
                store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")), transport: transport,
                clock: FolderPhotosStubClock(ms: 1_796_700_000_000)
            )
            engine.isPairedProvider = { true }
            await engine.refreshJournalMetadata()
            let picked = await engine.handlePickedFolder(url: folderDir)
            let fid = try XCTUnwrap(picked)
            _ = await engine.confirmFolder(folderID: fid, range: .everything)
            await engine.awaitPhotoSyncTasks()
            let candidateID = try XCTUnwrap(transport.scanBatches.first?.candidates.first?.candidateID)
            let journal = JournalDeliveryFixture(self)
            engine.journalDeliveries = journal.record
            XCTAssertFalse(engine.holdsUncounted)

            // The journal asks for the photo, and the first try doesn't get through.
            transport.wantedQueue = [
                FolderPhotoWantedResponse(
                    collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
                    wanted: [
                        PhotoWantedContractItem(
                            candidateID: candidateID,
                            capturedAt: "2026-07-14T10:00:00Z",
                            reasonKind: "initial_range",
                            deliveryMode: "preview_512",
                            maxEdge: 512,
                            maxBytes: 262_144,
                            selectionRevision: "srev-1",
                            wantedRevision: "wrev-1",
                            canReportGone: true
                        ),
                    ]
                ),
            ]
            transport.pixelUploadResultOverride = .retryable(statusCode: 503, retryAfterMs: nil)
            await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
            XCTAssertEqual(transport.uploadedPixels.count, 1)
            XCTAssertTrue(engine.holdsUncounted, answer.rawValue)
            XCTAssertFalse(journal.hasTakenIn, answer.rawValue)

            // Started again offline, the journal hasn't said yet whether it takes folder photos.
            let laterTransport = FolderPhotosStubTransport()
            laterTransport.folderPhotosCapability = nil
            let later = FoldersEngine(
                store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")), transport: laterTransport,
                clock: FolderPhotosStubClock(ms: 1_796_700_000_000)
            )
            later.isPairedProvider = { true }
            XCTAssertTrue(later.holdsUncounted, "before the journal is asked")
            await later.refreshJournalMetadata()
            XCTAssertNil(later.folderPhotosCapabilityListed)
            XCTAssertTrue(later.holdsUncounted, "no answer")
            laterTransport.folderPhotosCapability = false
            await later.refreshJournalMetadata()
            XCTAssertFalse(later.holdsUncounted, "this journal doesn't take folder photos")

            transport.pixelUploadResultOverride = .ack(PhotoPixelReceiptAck(
                collection: .folder(deviceCID: "cid-ios-test", folderID: fid), candidateID: candidateID,
                wantedRevision: "wrev-1", clientClass: answer, receiptID: "rcpt-1"
            ))
            await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
            XCTAssertEqual(transport.uploadedPixels.count, 2)
            XCTAssertFalse(engine.holdsUncounted, answer.rawValue)
            XCTAssertEqual(journal.hasTakenIn, tookIn, answer.rawValue)
        }
    }

    func testAStoppedFolderIsKeptBackByWhatTheJournalChoseAndHasNotAskedFor() async throws {
        let root = try self.makeTempDir("stopped")
        let folderDir = root.appendingPathComponent("Trips", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        let photo = folderDir.appendingPathComponent("IMG_001.jpg")
        try self.makeJPEG().write(to: photo)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_796_699_700)], ofItemAtPath: photo.path
        )
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
        func launch(_ transport: FolderPhotosStubTransport) -> FoldersEngine {
            let engine = FoldersEngine(
                store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")), transport: transport, clock: clock
            )
            engine.isPairedProvider = { true }
            return engine
        }
        let transport = FolderPhotosStubTransport()
        let engine = launch(transport)
        await engine.refreshJournalMetadata()
        let picked = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(picked)
        _ = await engine.confirmFolder(folderID: fid, range: .everything)
        await engine.awaitPhotoSyncTasks()
        clock.advance(ms: 600_000)
        await engine.drainPending()
        XCTAssertEqual(engine.folder(id: fid)?.pending.count, 0)
        func answer(_ state: String, chosen: Int) -> PhotoCollectionStatus {
            PhotoCollectionStatus(
                collection: .folder(deviceCID: "cid-ios-test", folderID: fid), state: state,
                upgradeState: .sharedPhotoPathActive, counts: PhotoCollectionCounts(waitingOnDevice: chosen)
            )
        }

        transport.statusOverride = answer("on", chosen: 84)
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(engine.photoStatus(for: fid)?.counts.waitingOnDevice, 84)
        XCTAssertFalse(engine.holdsUncounted, "a folder that is on")

        for chosen in [84, 0] {
            transport.statusOverride = answer("paused", chosen: chosen)
            await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
            XCTAssertEqual(engine.holdsUncounted, chosen > 0, "paused by the journal, \(chosen)")
        }

        engine.pause(folderID: fid)
        await engine.awaitPhotoSyncTasks()
        XCTAssertFalse(engine.holdsUncounted, "nothing is left to send")
        transport.statusOverride = answer("paused", chosen: 84)
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertTrue(engine.holdsUncounted, "paused")

        // Started again while paused, it asks for the folder's status, which isn't saved.
        for chosen in [84, 0] {
            let laterTransport = FolderPhotosStubTransport()
            laterTransport.statusOverride = answer("paused", chosen: chosen)
            let later = launch(laterTransport)
            XCTAssertNil(later.photoStatus(for: fid))
            XCTAssertTrue(later.holdsUncounted, "before the journal answers")
            later.store.ledger.folders[0].attention = .unreadable
            XCTAssertFalse(later.holdsUncounted, "a folder that needs attention doesn't ask")
            later.store.ledger.folders[0].attention = nil
            await later.foreground()
            XCTAssertEqual(later.photoStatus(for: fid)?.counts.waitingOnDevice, chosen)
            XCTAssertEqual(later.holdsUncounted, chosen > 0, "\(chosen)")
        }

        transport.statusOverride = answer("on", chosen: 84)
        await engine.resume(folderID: fid)
        XCTAssertEqual(engine.photoStatus(for: fid)?.counts.waitingOnDevice, 84)
        XCTAssertFalse(engine.holdsUncounted, "on again")
        XCTAssertTrue(transport.uploadedPixels.isEmpty)
    }

    func testExistingFolderOptInDowngradesQueuedPhotoAndScanOlderPhotoHistoryKeepsRangeNone() async throws {
        let root = try self.makeTempDir("existing-optin")
        let folderDir = root.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let oldJPG = try self.makeJPEG(dateTimeOriginal: "2025:01:10 10:00:00")
        try oldJPG.write(to: folderDir.appendingPathComponent("old.jpg"))

        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let transport = FolderPhotosStubTransport()
        transport.folderPhotosCapability = false // Start on legacy journal
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { true }
        await engine.refreshJournalMetadata()

        let pickedID = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(pickedID)
        XCTAssertEqual(engine.folder(id: fid)?.photoPathOptedIn, false)
        _ = await engine.confirmFolder(folderID: fid, range: .everything)

        // Simulate an unsent queued (.photo, .content) pending event before upgrading.
        if let idx = store.ledger.folders.firstIndex(where: { $0.id == fid }) {
            let stamp = clock.now()
            store.ledger.folders[idx].pending.append(FolderPendingEvent(
                id: "ev-legacy-photo",
                relPath: "old.jpg",
                verb: .added,
                kind: .photo,
                delivery: .content,
                eventMs: stamp.ms,
                observedMs: stamp.ms,
                offsetSeconds: 0,
                window: stamp.window(),
                windowEndMs: stamp.windowEndMs(),
                metadata: FolderPlatformMetadata(sizeBytes: UInt64(oldJPG.count), modifiedMs: stamp.ms, extensionLower: "jpg"),
                contentHash: "deadbeef"
            ))
            store.save()
        }

        // Journal upgrades to folder_photos -> existing folder opts in prospectively (includeHistory: false).
        transport.folderPhotosCapability = true
        await engine.refreshJournalMetadata()
        engine.setPhotoPath(id: fid, enabled: true, includeHistory: false)
        await engine.awaitPhotoSyncTasks()

        // Already-queued legacy photo event MUST be downgraded to metadataOnly!
        let queued = try XCTUnwrap(engine.folder(id: fid)?.pending.first(where: { $0.id == "ev-legacy-photo" }))
        XCTAssertEqual(queued.delivery, .metadataOnly)
        XCTAssertNil(queued.contentHash)

        // Bootstrap sent 0 candidates + conditional configure(initial_range: "none") without range/paused/keep_originals;
        // old.jpg stays held out!
        XCTAssertEqual(transport.scanStarts.first?.totalItems, 0)
        XCTAssertNil(transport.scanStarts.first?.keepOriginals, "scan/start must omit keep_originals so H is never overwritten")
        XCTAssertEqual(transport.configures.count, 1)
        XCTAssertEqual(transport.configures.first?.initialRange, .newOnly)
        XCTAssertNil(transport.configures.first?.range)
        XCTAssertNil(transport.configures.first?.widenRange)
        XCTAssertNil(transport.configures.first?.paused)
        XCTAssertNil(transport.configures.first?.keepOriginals)
        XCTAssertNil(transport.configures.first?.interpretation)
        XCTAssertTrue(engine.hasHeldOutPhotoHistory(for: fid))
        XCTAssertFalse(engine.olderPhotoHistoryScanned(for: fid))
        XCTAssertEqual(transport.uploadedPixels.count, 0)

        // Trigger scanOlderPhotoHistory: rescans old.jpg metadata ONLY, never commits history range!
        let postScanZeroCounts = PhotoCollectionStatus(
            collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
            state: "on",
            substate: "steady",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(scannedTotal: 1, selected: 0, inJournal: 0, available: 1),
            historyEstimates: [
                "none": PhotoCollectionHistoryEstimate(covered: true),
                "all": PhotoCollectionHistoryEstimate(covered: false, deltaPhotos: 1, photos: 1),
            ]
        )
        transport.statusOverride = postScanZeroCounts
        engine.scanOlderPhotoHistory(id: fid)
        await engine.awaitPhotoSyncTasks()

        XCTAssertFalse(engine.hasHeldOutPhotoHistory(for: fid))
        XCTAssertTrue(engine.olderPhotoHistoryScanned(for: fid))
        XCTAssertEqual(engine.folder(id: fid)?.photoHistoryOptedIn, false)
        XCTAssertEqual(transport.scanBatches.last?.candidates.map(\.relativePath), ["old.jpg"])
        XCTAssertNil(transport.scanStarts.last?.keepOriginals)
        XCTAssertEqual(transport.configures.count, 1, "post-bootstrap scanOlderPhotoHistory must stay scan-only with zero extra configure")
        XCTAssertNil(transport.configures.last?.range, "scanOlderPhotoHistory after bootstrap must not commit a range")
        XCTAssertNil(transport.configures.last?.widenRange)
        XCTAssertEqual(transport.uploadedPixels.count, 0)

        // Explicit single-field edits emit ONLY the edited field and omit all unrelated fields so H settings stay intact.
        engine.setKeepOriginals(id: fid, enabled: true)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.configures.count, 2)
        XCTAssertEqual(transport.configures.last?.keepOriginals, true)
        XCTAssertNil(transport.configures.last?.interpretation)
        XCTAssertNil(transport.configures.last?.paused)
        XCTAssertNil(transport.configures.last?.initialRange)
        XCTAssertNil(transport.configures.last?.range)

        engine.setPhotoInterpretation(id: fid, interpretation: .personalPhotoCollection)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.configures.count, 3)
        XCTAssertEqual(transport.configures.last?.interpretation, .personalPhotoCollection)
        XCTAssertNil(transport.configures.last?.keepOriginals)
        XCTAssertNil(transport.configures.last?.paused)

        engine.pause(folderID: fid)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.configures.count, 4)
        XCTAssertEqual(transport.configures.last?.paused, true)
        XCTAssertNil(transport.configures.last?.keepOriginals)
        XCTAssertNil(transport.configures.last?.interpretation)

        await engine.resume(folderID: fid)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.configures.count, 5)
        XCTAssertEqual(transport.configures.last?.paused, false)
        XCTAssertNil(transport.configures.last?.keepOriginals)
        XCTAssertNil(transport.configures.last?.interpretation)

        // Older pre-15.10.0 journal fallback: substate=="choose" with held-out history leaves explicit review open.
        let olderChooseStatus = PhotoCollectionStatus(
            collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
            state: "setting_up",
            substate: "choose",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(),
            historyEstimates: [:]
        )
        let olderChoosePolicy = FolderPhotoControlsPolicy(
            folderID: fid,
            folderPhotosCapabilityListed: true,
            isSetup: false,
            kindsPhotosEnabled: true,
            photoPathOptedIn: true,
            photoHistoryOptedIn: false,
            hasHeldOutPhotoHistory: true,
            olderPhotoHistoryScanned: false,
            photoStatus: FolderPhotoStatusSummary(status: olderChooseStatus)
        )
        XCTAssertTrue(olderChoosePolicy.showsChooseInitialRangeInJournal)
        XCTAssertTrue(olderChoosePolicy.showsScanOlderPhotosAction)

        let policyZero = engine.controlsPolicy(for: try XCTUnwrap(engine.folder(id: fid)), isSetup: false)
        XCTAssertFalse(policyZero.showsActiveCounts)
        XCTAssertTrue(policyZero.showsOlderPhotosScannedPrompt)
        XCTAssertEqual(policyZero.journalHistoryReviewPath, "/app/sources/folders/\(fid)?device_cid=cid-ios-test&action=history")

        // Later nonzero arrival on the same range="none" scanned folder keeps active counts visible
        // above the post-scan older-photos prompt.
        transport.statusOverride = PhotoCollectionStatus(
            collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
            state: "on",
            substate: "steady",
            upgradeState: .sharedPhotoPathActive,
            counts: PhotoCollectionCounts(scannedTotal: 2, selected: 1, inJournal: 1, available: 2),
            historyEstimates: [
                "none": PhotoCollectionHistoryEstimate(covered: true, photos: 1),
                "all": PhotoCollectionHistoryEstimate(covered: false, deltaPhotos: 1, photos: 2),
            ]
        )
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        let policyNonzero = engine.controlsPolicy(for: try XCTUnwrap(engine.folder(id: fid)), isSetup: false)
        XCTAssertTrue(policyNonzero.showsActiveCounts)
        XCTAssertTrue(policyNonzero.showsOlderPhotosScannedPrompt)

        // Contrast: a fresh folder explicitly set to "new photos only" (olderPhotoHistoryScanned == false)
        // must NOT show the post-scan "older photos scanned" prompt (with zero or nonzero counts),
        // and instead keeps the quiet "open in your journal" link (plus active counts when nonzero).
        let freshZeroSummary = FolderPhotoStatusSummary(status: postScanZeroCounts)
        let freshPolicyZero = FolderPhotoControlsPolicy(
            folderID: "fresh-new-only",
            folderPhotosCapabilityListed: true,
            isSetup: false,
            kindsPhotosEnabled: true,
            photoPathOptedIn: true,
            photoHistoryOptedIn: false,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            photoStatus: freshZeroSummary
        )
        XCTAssertFalse(freshPolicyZero.showsActiveCounts)
        XCTAssertFalse(freshPolicyZero.showsOlderPhotosScannedPrompt)
        XCTAssertFalse(freshPolicyZero.showsReviewOlderPhotosInJournal)
        XCTAssertTrue(freshPolicyZero.showsOpenInJournalAction)

        let freshNonzeroSummary = FolderPhotoStatusSummary(status: try XCTUnwrap(transport.statusOverride))
        let freshPolicyNonzero = FolderPhotoControlsPolicy(
            folderID: "fresh-new-only",
            folderPhotosCapabilityListed: true,
            isSetup: false,
            kindsPhotosEnabled: true,
            photoPathOptedIn: true,
            photoHistoryOptedIn: false,
            hasHeldOutPhotoHistory: false,
            olderPhotoHistoryScanned: false,
            photoStatus: freshNonzeroSummary
        )
        XCTAssertTrue(freshPolicyNonzero.showsActiveCounts)
        XCTAssertFalse(freshPolicyNonzero.showsOlderPhotosScannedPrompt)
        XCTAssertTrue(freshPolicyNonzero.showsOpenInJournalAction)
    }

    func testBackgroundRefreshNeverHydratesCloudPhotosAndOfflineTurnOffPersistsAcrossRestart() async throws {
        let root = try self.makeTempDir("cloud-and-turnoff")
        let folderDir = root.appendingPathComponent("CloudPhotos", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        let img = try self.makeJPEG()
        try img.write(to: folderDir.appendingPathComponent("cloud.jpg"))

        let fs = CloudPlaceholderFolderFS()
        fs.placeholderPaths = ["cloud.jpg"]
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transport = FolderPhotosStubTransport()
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)

        let engine1 = FoldersEngine(store: FoldersStore(fileURL: ledgerURL), fileSystem: fs, transport: transport, clock: clock)
        engine1.isPairedProvider = { true }
        await engine1.refreshJournalMetadata()
        let pickedID = await engine1.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(pickedID)
        await engine1.setDownloadsFromCloud(folderID: fid, on: true)
        _ = await engine1.confirmFolder(folderID: fid, range: .everything)

        // Lease cloud.jpg as wanted, then run backgroundRefresh(): MUST report cloud_waiting with 0 fetchFromCloud calls!
        let cid = try XCTUnwrap(transport.scanBatches.first?.candidates.first?.candidateID)
        transport.wantedQueue = [
            FolderPhotoWantedResponse(
                collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
                wanted: [
                    PhotoWantedContractItem(
                        candidateID: cid,
                        reasonKind: "initial_range",
                        deliveryMode: "preview_512",
                        selectionRevision: "srev-1",
                        wantedRevision: "w-cloud",
                        canReportGone: true
                    ),
                ]
            ),
        ]
        _ = await engine1.backgroundRefresh()
        XCTAssertTrue(fs.fetchFromCloudCalls.isEmpty, "backgroundRefresh must NEVER hydrate cloud-only photos")
        XCTAssertEqual(transport.nonCopies.last?.status, .cloudWaiting)

        // Offline turn-off persists across engine restart and flushes configure(turn_off: true) on reconnect!
        engine1.isPairedProvider = { false }
        engine1.setPhotoPath(id: fid, enabled: false)
        await engine1.awaitPhotoSyncTasks()
        XCTAssertTrue(engine1.store.ledger.pendingPhotoTurnOffs.contains(fid))

        let engine2 = FoldersEngine(store: FoldersStore(fileURL: ledgerURL), fileSystem: fs, transport: transport, clock: clock)
        engine2.isPairedProvider = { true }
        XCTAssertTrue(engine2.store.ledger.pendingPhotoTurnOffs.contains(fid))
        await engine2.flushPendingPhotoTurnOffs()
        XCTAssertFalse(engine2.store.ledger.pendingPhotoTurnOffs.contains(fid))
        XCTAssertEqual(transport.configures.last?.turnOff, true)
        XCTAssertEqual(transport.configures.last?.folderID, fid)
    }

    func testAFoldersPhotosWaitUntilTheJournalSaysWhatItTakes() async throws {
        let root = try self.makeTempDir("no-list")
        let folderDir = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        try self.makeJPEG().write(to: folderDir.appendingPathComponent("a.jpg"))

        let transport = FolderPhotosStubTransport()
        transport.supported = nil
        let engine = FoldersEngine(
            store: FoldersStore(fileURL: root.appendingPathComponent("store/ledger.json")),
            transport: transport,
            clock: FolderPhotosStubClock(ms: 1_796_700_000_000)
        )
        engine.isPairedProvider = { true }
        await engine.refreshJournalMetadata()
        let picked = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(picked)
        _ = await engine.confirmFolder(folderID: fid, range: .everything)
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.scanStarts.count, 0)

        transport.supported = .default
        await engine.drainPending()
        XCTAssertEqual(transport.scanStarts.count, 1)
    }

    func test404DisablesCapability409RestartsScanAndOptionAUITestHookWorks() async throws {
        let root = try self.makeTempDir("errors-and-uitest")
        let folderDir = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        try self.makeJPEG().write(to: folderDir.appendingPathComponent("a.jpg"))

        let store = FoldersStore(fileURL: root.appendingPathComponent("store/ledger.json"))
        let transport = FolderPhotosStubTransport()
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { true }
        await engine.refreshJournalMetadata()
        let pickedID = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(pickedID)
        _ = await engine.confirmFolder(folderID: fid, range: .everything)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.photoSyncStateURL(for: fid).path))

        // 409 photos_scan_restart clears synced markers and triggers fresh full scan next sync.
        transport.statusResultOverride = .scanRestartRequired
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        transport.statusResultOverride = nil
        let startsBefore = transport.scanStarts.count
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.scanStarts.count, startsBefore + 1)

        // 404 folder_photos_disabled flips folderPhotosCapabilityListed to false.
        transport.statusResultOverride = .folderPhotosDisabled
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(engine.folderPhotosCapabilityListed, false)

        // Option A UI-test hook allows external test fixtures without editing FoldersEngine.swift.
        defer { FoldersEngine.uiTestPhotoStateHandler = nil }
        var hookCalled = false
        FoldersEngine.uiTestPhotoStateHandler = { eng, mode in
            guard mode == "synthetic-photo-folder" else { return false }
            hookCalled = true
            eng.seedUITestFolderPhotoState(folders: [], folderPhotosCapabilityListed: true)
            return true
        }
        engine.applyUITestState("synthetic-photo-folder")
        XCTAssertTrue(hookCalled)
        XCTAssertEqual(engine.folderPhotosCapabilityListed, true)
    }

    // MARK: - B2: iOS Photos Library sender_original_sha256 & TransferSpool Pre-Upgrade Coexistence

    func testPhotosOutboxWireEmitsSenderOriginalSHA256AndCoexistsWithPreUpgradeSpoolManifest() async throws {
        let root = try self.makeTempDir("spool-coexist")
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let hash = PhotosHashing.sha256Hex(jpeg)
        let fixedNow = Date(timeIntervalSince1970: 1_796_700_000)

        // 1. Pre-upgrade manifest (no sender_original_sha256) vs post-upgrade manifest (with sender_original_sha256):
        // TransferSpool ownership comparison MUST treat them as the same item (never .manifestMismatch)!
        let preUpgradeCopy = PhotosOutboxCopy(
            assetID: "asset-coexist-1",
            cloudID: "cloud-1",
            jpeg: jpeg,
            capturedAt: "2026-07-01T10:00:00Z",
            senderOriginalSHA256: nil
        )
        let postUpgradeCopy = PhotosOutboxCopy(
            assetID: "asset-coexist-1",
            cloudID: "cloud-1",
            jpeg: jpeg,
            capturedAt: "2026-07-01T10:00:00Z",
            senderOriginalSHA256: self.validSHA
        )
        let preManifest = PhotosOutboxWire.manifest(for: preUpgradeCopy, hash: hash, now: fixedNow, timeZone: TimeZone(secondsFromGMT: 0)!)
        let postManifest = PhotosOutboxWire.manifest(for: postUpgradeCopy, hash: hash, now: fixedNow, timeZone: TimeZone(secondsFromGMT: 0)!)

        let payloadFile = root.appendingPathComponent("payload.jpg")
        try jpeg.write(to: payloadFile)
        let spool = TransferSpool(rootURL: root.appendingPathComponent("Transfers", isDirectory: true))
        _ = try spool.stage(manifest: preManifest, payloadFileURLs: [PhotosOutboxWire.partID: payloadFile])
        _ = try spool.commitStagedItem(itemID: preManifest.itemID, now: fixedNow)

        // Verify ownership using post-upgrade manifest carrying senderOriginalSHA256 against the
        // pre-upgrade queued item (which had senderOriginalSHA256 == nil): MUST return .ownedInQueued!
        let payloadCopy = root.appendingPathComponent("payload-verify.jpg")
        try jpeg.write(to: payloadCopy)
        let verdict = try spool.verifyOwnership(
            expectedManifest: postManifest,
            expectedPayloadSourceURLs: [PhotosOutboxWire.partID: payloadCopy]
        )
        XCTAssertEqual(verdict, .ownedInQueued, "Post-upgrade manifest with sender_original_sha256 must match pre-upgrade spooled item")

        // 2. ObserverIngestMultipartBody emits sender_original_sha256 ONLY when valid 64-lowercase-hex and omits when nil.
        let withSHA = try ObserverIngestMultipartBody.build(payload: ObserverIngestMultipartPayload(
            boundary: "B1",
            day: "20260701",
            segment: "100000_0",
            source: "photos",
            platform: "ios",
            startedAt: fixedNow,
            durationS: 1,
            sources: ["photos"],
            parts: [ObserverIngestMultipartPart(filename: "library_photo.jpg", contentType: "image/jpeg", data: jpeg)],
            photo: TransferPhotoMeta(v: 1, assetID: "a1", cloudID: "c1", senderOriginalSHA256: self.validSHA)
        ))
        let withSHAString = String(decoding: withSHA, as: UTF8.self)
        XCTAssertTrue(withSHAString.contains("\"sender_original_sha256\":\"\(self.validSHA)\""))

        let withoutSHA = try ObserverIngestMultipartBody.build(payload: ObserverIngestMultipartPayload(
            boundary: "B2",
            day: "20260701",
            segment: "100000_0",
            source: "photos",
            platform: "ios",
            startedAt: fixedNow,
            durationS: 1,
            sources: ["photos"],
            parts: [ObserverIngestMultipartPart(filename: "library_photo.jpg", contentType: "image/jpeg", data: jpeg)],
            photo: TransferPhotoMeta(v: 1, assetID: "a1", cloudID: "c1", senderOriginalSHA256: nil)
        ))
        let withoutSHAString = String(decoding: withoutSHA, as: UTF8.self)
        XCTAssertFalse(withoutSHAString.contains("sender_original_sha256"))
    }

    func testOwnerStopDuringWantedOrPrepareHaltsReadsUploadsAndNeverRecreatesDeletedState() async throws {
        enum StopAction: CaseIterable {
            case disablePhotoPath
            case pauseFolder
            case turnOffFolder
            case removeFolder
            case disableThenReenable
        }

        for action in StopAction.allCases {
            let root = try self.makeTempDir("ios-stop-wanted-\(action)")
            let folderDir = root.appendingPathComponent("Trips", isDirectory: true)
            try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
            try self.makeJPEG().write(to: folderDir.appendingPathComponent("IMG_001.jpg"))

            let store = FoldersStore(fileURL: root.appendingPathComponent("store/ledger.json"))
            let transport = FolderPhotosStubTransport()
            let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
            let engine = FoldersEngine(store: store, transport: transport, clock: clock)
            engine.isPairedProvider = { true }
            await engine.refreshJournalMetadata()
            let pickedID = await engine.handlePickedFolder(url: folderDir)
            let fid = try XCTUnwrap(pickedID)
            _ = await engine.confirmFolder(folderID: fid, range: .everything)

            let cid = try XCTUnwrap(transport.scanBatches.first?.candidates.first?.candidateID)
            let stateFile = store.photoSyncStateURL(for: fid)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stateFile.path))

            transport.wantedQueue = [
                FolderPhotoWantedResponse(
                    collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
                    wanted: [
                        PhotoWantedContractItem(
                            candidateID: cid,
                            capturedAt: "2026-07-14T10:00:00Z",
                            reasonKind: "initial_range",
                            deliveryMode: "preview_512",
                            maxEdge: 512,
                            maxBytes: 262_144,
                            selectionRevision: "srev-1",
                            wantedRevision: "w-race",
                            canReportGone: true
                        ),
                    ]
                ),
            ]
            transport.ownerActionWhileWanted = { @MainActor in
                switch action {
                case .disablePhotoPath:
                    engine.setPhotoPath(id: fid, enabled: false)
                case .pauseFolder:
                    engine.pause(folderID: fid)
                case .turnOffFolder:
                    engine.turnOff(folderID: fid)
                case .removeFolder:
                    engine.removeFolder(folderID: fid)
                case .disableThenReenable:
                    engine.setPhotoPath(id: fid, enabled: false)
                    engine.setPhotoPath(id: fid, enabled: true, includeHistory: false)
                }
            }

            await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
            await engine.awaitPhotoSyncTasks()
            XCTAssertTrue(transport.uploadedPixels.isEmpty, "Owner action \(action) during /wanted must upload 0 pixels")
            XCTAssertEqual(engine.photoIOCounters.snapshot().fullReads, 0, "Owner action \(action) during /wanted must do 0 full reads")
            if action == .disablePhotoPath || action == .removeFolder {
                XCTAssertFalse(FileManager.default.fileExists(atPath: stateFile.path), "Deleted state must not be recreated for \(action)")
            }
        }

        // Stop during off-actor preview preparation: 0 uploaded pixels and deleted state stays deleted.
        let root = try self.makeTempDir("ios-stop-prepare")
        let folderDir = root.appendingPathComponent("Trips", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        try self.makeJPEG().write(to: folderDir.appendingPathComponent("IMG_002.jpg"))

        let fs = CloudPlaceholderFolderFS()
        let store = FoldersStore(fileURL: root.appendingPathComponent("store/ledger.json"))
        let transport = FolderPhotosStubTransport()
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
        let engine = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
        engine.isPairedProvider = { true }
        await engine.refreshJournalMetadata()
        let pickedID = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(pickedID)
        _ = await engine.confirmFolder(folderID: fid, range: .everything)
        let cid = try XCTUnwrap(transport.scanBatches.first?.candidates.first?.candidateID)
        let stateFile = store.photoSyncStateURL(for: fid)

        transport.wantedQueue = [
            FolderPhotoWantedResponse(
                collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
                wanted: [
                    PhotoWantedContractItem(
                        candidateID: cid,
                        capturedAt: "2026-07-14T10:00:00Z",
                        reasonKind: "initial_range",
                        deliveryMode: "preview_512",
                        maxEdge: 512,
                        maxBytes: 262_144,
                        selectionRevision: "srev-1",
                        wantedRevision: "w-prep",
                        canReportGone: true
                    ),
                ]
            ),
        ]
        fs.onPreparePreview = {
            let sem = DispatchSemaphore(value: 0)
            Task { @MainActor in
                engine.setPhotoPath(id: fid, enabled: false)
                sem.signal()
            }
            sem.wait()
        }

        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        await engine.awaitPhotoSyncTasks()
        XCTAssertTrue(transport.uploadedPixels.isEmpty, "Stopping folder during preview preparation must upload 0 pixels")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateFile.path), "Stopping folder during preview preparation must not recreate deleted state")
    }

    func testCloudFileBecomingLocalBeforeFetchNeverEvictsForPreviewOrOriginal() async throws {
        let root = try self.makeTempDir("ios-already-local-no-evict")
        let folderDir = root.appendingPathComponent("Trips", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let previewFile = folderDir.appendingPathComponent("already_local_preview.jpg")
        let originalFile = folderDir.appendingPathComponent("already_local_original.jpg")
        let corruptFile = folderDir.appendingPathComponent("already_local_corrupt.jpg")
        let jpegBytes = try self.makeJPEG(width: 120, height: 90, dateTimeOriginal: "2026:07:14 10:00:00")
        try jpegBytes.write(to: previewFile)
        try jpegBytes.write(to: originalFile)
        try Data("not-a-valid-jpeg-payload".utf8).write(to: corruptFile)

        // Track every releaseCloudDownload invocation through the real LiveFolderFileSystem.
        final class ReleaseRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var released: [String] = []
            func record(_ relPath: String) { self.lock.withLock { self.released.append(relPath) } }
        }
        let recorder = ReleaseRecorder()

        // Simulate the exact race where initial statPhotoFile saw a cloud placeholder,
        // then the file became resident on disk BEFORE LiveFolderFileSystem.fetchFromCloudResult ran.
        let racingFS = LiveFolderFileSystem(
            statPhotoOverride: { _, fallbackPath, relPath in
                let fullURL = URL(fileURLWithPath: fallbackPath).appendingPathComponent(relPath)
                let attrs = try? FileManager.default.attributesOfItem(atPath: fullURL.path)
                let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                let mtime = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
                return .present(inode: nil, sizeBytes: size, mtimeMs: mtime, resident: false, isPlaceholder: true)
            },
            onReleaseCloudDownload: { relPath in
                recorder.record(relPath)
            }
        )

        // 1. Direct LiveFolderFileSystem proof: fetchFromCloudResult distinguishes .alreadyLocal
        //    so preview_512, readPhotoOriginal, and decode failure all report downloadedFromCloud == false
        //    and trigger ZERO evictions.
        XCTAssertEqual(
            racingFS.fetchFromCloudResult(bookmarkData: nil, fallbackPath: folderDir.path, relPath: "already_local_preview.jpg", timeout: 5),
            .alreadyLocal
        )
        let previewRes = racingFS.preparePhotoPreview512(
            bookmarkData: nil,
            fallbackPath: folderDir.path,
            relPath: "already_local_preview.jpg",
            maxEdge: 512,
            maxBytes: 262_144,
            allowRemote: true,
            timeout: 5
        )
        guard case .success(let previewPayload) = previewRes else {
            return XCTFail("Expected preview_512 success, got \(previewRes)")
        }
        XCTAssertFalse(previewPayload.downloadedFromCloud, "File already resident before fetch must NOT mark downloadedFromCloud")
        XCTAssertEqual(previewPayload.originalSHA256, PhotosHashing.sha256Hex(jpegBytes))

        let originalRes = racingFS.readPhotoOriginal(
            bookmarkData: nil,
            fallbackPath: folderDir.path,
            relPath: "already_local_original.jpg",
            maxBytes: 10_000_000,
            allowRemote: true,
            timeout: 5
        )
        guard case .success(let originalPayload) = originalRes else {
            return XCTFail("Expected readPhotoOriginal success, got \(originalRes)")
        }
        XCTAssertFalse(originalPayload.downloadedFromCloud, "Original already resident before fetch must NOT mark downloadedFromCloud")
        XCTAssertEqual(originalPayload.bytes, jpegBytes)
        XCTAssertEqual(originalPayload.originalSHA256, PhotosHashing.sha256Hex(jpegBytes))

        let corruptRes = racingFS.preparePhotoPreview512(
            bookmarkData: nil,
            fallbackPath: folderDir.path,
            relPath: "already_local_corrupt.jpg",
            maxEdge: 512,
            maxBytes: 262_144,
            allowRemote: true,
            timeout: 5
        )
        XCTAssertEqual(corruptRes, .failure(.decodeFailed))
        XCTAssertTrue(recorder.released.isEmpty, "Decode failure on an alreadyLocal file must NOT evict it")

        // 2. Full FoldersEngine + FolderPhotoSyncRunner end-to-end proof for both preview_512 and original:
        //    uploads succeed, ACK lands, and ZERO evictions occur.
        try? FileManager.default.removeItem(at: corruptFile)
        let store = FoldersStore(fileURL: root.appendingPathComponent("store/ledger.json"))
        let transport = FolderPhotosStubTransport()
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
        let engine = FoldersEngine(store: store, fileSystem: racingFS, transport: transport, clock: clock)
        engine.isPairedProvider = { true }
        await engine.refreshJournalMetadata()
        let pickedID = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(pickedID)
        await engine.setDownloadsFromCloud(folderID: fid, on: true)
        _ = await engine.confirmFolder(folderID: fid, range: .everything)
        let batchCandidates = transport.scanBatches.flatMap(\.candidates)
        let previewCID = try XCTUnwrap(batchCandidates.first(where: { $0.relativePath == "already_local_preview.jpg" })?.candidateID)
        let originalCID = try XCTUnwrap(batchCandidates.first(where: { $0.relativePath == "already_local_original.jpg" })?.candidateID)

        transport.wantedQueue = [
            FolderPhotoWantedResponse(
                collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
                wanted: [
                    PhotoWantedContractItem(
                        candidateID: previewCID,
                        capturedAt: "2026-07-14T10:00:00Z",
                        reasonKind: "initial_range",
                        deliveryMode: "preview_512",
                        maxEdge: 512,
                        maxBytes: 262_144,
                        selectionRevision: "srev-1",
                        wantedRevision: "w-prev-local",
                        canReportGone: true
                    ),
                    PhotoWantedContractItem(
                        candidateID: originalCID,
                        capturedAt: "2026-07-14T10:00:00Z",
                        reasonKind: "initial_range",
                        deliveryMode: "original",
                        maxBytes: 10_000_000,
                        selectionRevision: "srev-1",
                        wantedRevision: "w-orig-local",
                        canReportGone: true
                    ),
                ]
            ),
        ]

        await engine.syncFolderPhotos(folderID: fid, allowRemote: true)
        await engine.awaitPhotoSyncTasks()
        // Wait briefly so any stray detached eviction task would have fired.
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(transport.uploadedPixels.count, 2, "Both preview_512 and original must upload")
        XCTAssertTrue(recorder.released.isEmpty, "Zero evictions allowed when file became local before fetchFromCloudResult")
    }

    private nonisolated final class FolderPhotoWireCaptureProtocol: URLProtocol, @unchecked Sendable {
        struct Captured: Sendable {
            let method: String
            let url: URL
            let protocolVersion: String?
            let folderPhotosHeader: String?
            let contentType: String?
            let body: Data
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var captured: [Captured] = []
        nonisolated(unsafe) private static var replyBody: Data = Data()

        static func reset(replyJSON: String) {
            self.lock.withLock {
                self.captured = []
                self.replyBody = Data(replyJSON.utf8)
            }
        }

        static func snapshot() -> [Captured] {
            self.lock.withLock { self.captured }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var body = self.request.httpBody ?? Data()
            if body.isEmpty, let stream = self.request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    if n <= 0 { break }
                    body.append(buffer, count: n)
                }
                stream.close()
            }
            let record = Captured(
                method: self.request.httpMethod ?? "",
                url: self.request.url ?? URL(string: "http://127.0.0.1")!,
                protocolVersion: self.request.value(forHTTPHeaderField: "X-Solstone-Protocol-Version"),
                folderPhotosHeader: self.request.value(forHTTPHeaderField: FolderPhotoWire.headerName),
                contentType: self.request.value(forHTTPHeaderField: "Content-Type"),
                body: body
            )
            let data = Self.lock.withLock { () -> Data in
                Self.captured.append(record)
                return Self.replyBody
            }
            let response = HTTPURLResponse(
                url: record.url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testAuthenticatedFoldersClientUsesPostForPhotoStatusAndGetForWanted() async throws {
        let statusReply = """
        {
          "ok": true,
          "status": {
            "contract_version": 1,
            "collection": {"kind": "folder", "device_cid": "sha256:ios", "folder_id": "photos-wire-test"},
            "display_name": "Photos",
            "state": "setting_up",
            "substate": "choose",
            "keep_originals": false,
            "counts": {
              "scanned_total": 1, "selected": 0, "received": 0, "pending_analysis": 0,
              "in_journal": 0, "waiting_on_device": 0, "available": 1, "left_out": 0,
              "undated": 0, "unavailable": 0, "selected_originals": 0, "moved_to_trash_by_owner": 0
            },
            "upgrade_state": "shared_photo_path_active"
          }
        }
        """
        FolderPhotoWireCaptureProtocol.reset(replyJSON: statusReply)
        let client = AuthenticatedFoldersClient(
            localPortProvider: { 19999 },
            isPairedProvider: { true },
            admitSend: { true },
            pairingGeneration: { 1 },
            sessionFactory: { _ in
                let cfg = URLSessionConfiguration.ephemeral
                cfg.protocolClasses = [FolderPhotoWireCaptureProtocol.self]
                return URLSession(configuration: cfg)
            }
        )

        let statusResult = await client.fetchFolderPhotoStatus(folderID: "photos-wire-test")
        guard case .ok(let decodedStatus) = statusResult else {
            return XCTFail("Expected .ok status response, got \(statusResult)")
        }
        XCTAssertEqual(decodedStatus.status.substate, "choose")
        XCTAssertEqual(decodedStatus.status.collection, .folder(deviceCID: "sha256:ios", folderID: "photos-wire-test"))

        let statusReq = try XCTUnwrap(FolderPhotoWireCaptureProtocol.snapshot().first)
        XCTAssertEqual(statusReq.method, "POST")
        XCTAssertEqual(statusReq.url.path, FolderPhotoWire.statusPath)
        XCTAssertNil(statusReq.url.query)
        XCTAssertEqual(statusReq.protocolVersion, "3")
        XCTAssertEqual(statusReq.folderPhotosHeader, "2")
        XCTAssertEqual(statusReq.contentType, "application/json")
        let reqBody = try JSONDecoder().decode(FolderPhotoStatusRequest.self, from: statusReq.body)
        XCTAssertEqual(reqBody.folderID, "photos-wire-test")

        let wantedReply = """
        {
          "collection": {"kind": "folder", "device_cid": "sha256:ios", "folder_id": "photos-wire-test"},
          "backpressured": false,
          "paused": false,
          "remaining": 0,
          "wanted": []
        }
        """
        FolderPhotoWireCaptureProtocol.reset(replyJSON: wantedReply)
        let wantedResult = await client.fetchFolderPhotoWanted(folderID: "photos-wire-test", limit: 12)
        guard case .ok(let decodedWanted) = wantedResult else {
            return XCTFail("Expected .ok wanted response, got \(wantedResult)")
        }
        XCTAssertTrue(decodedWanted.wanted.isEmpty)
        let wantedReq = try XCTUnwrap(FolderPhotoWireCaptureProtocol.snapshot().first)
        XCTAssertEqual(wantedReq.method, "GET")
        XCTAssertEqual(wantedReq.url.path, FolderPhotoWire.wantedPath)
        XCTAssertEqual(wantedReq.url.query, "folder_id=photos-wire-test&limit=12")
        XCTAssertEqual(wantedReq.protocolVersion, "3")
        XCTAssertEqual(wantedReq.folderPhotosHeader, "2")

        // Verify actual serialized JSON wire bodies for scan/start and configure through AuthenticatedFoldersClient:
        // 1. scan/start omits keep_originals (never clobbers H).
        let startReply = """
        {"ok": true, "collection": {"kind": "folder", "device_cid": "sha256:ios", "folder_id": "photos-wire-test"}}
        """
        FolderPhotoWireCaptureProtocol.reset(replyJSON: startReply)
        var st = FolderPhotoSyncState()
        st.optInExistingFolder(existing: [(relPath: "old.jpg", inode: nil)])
        let full = try XCTUnwrap(st.buildFullScan(
            folderID: "photos-wire-test", scanID: "s-1", displayName: "Photos",
            deviceName: "iPhone", deviceKind: "iphone", interpretation: .mixed, keepOriginals: false, facet: nil
        ))
        _ = await client.postFolderPhotoScanStart(full.start)
        let startReq = try XCTUnwrap(FolderPhotoWireCaptureProtocol.snapshot().first)
        XCTAssertEqual(startReq.folderPhotosHeader, "2")
        let startJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: startReq.body) as? [String: Any])
        XCTAssertNil(startJSON["keep_originals"])
        XCTAssertNil(startJSON["paused"])

        // 2. Automatic bootstrap configure serializes strictly initial_range="none" and omits range/paused/keep_originals/interpretation.
        let cfgReply = """
        {
          "contract_version": 1,
          "collection": {"kind": "folder", "device_cid": "sha256:ios", "folder_id": "photos-wire-test"},
          "state": "paused",
          "substate": "steady",
          "keep_originals": true,
          "counts": {"scanned_total": 0, "selected": 0, "received": 0, "pending_analysis": 0, "in_journal": 0, "waiting_on_device": 0, "available": 0, "left_out": 0, "undated": 0, "unavailable": 0, "selected_originals": 0, "moved_to_trash_by_owner": 0},
          "upgrade_state": "shared_photo_path_active"
        }
        """
        FolderPhotoWireCaptureProtocol.reset(replyJSON: cfgReply)
        st.markFullScanFinished(sentRevisions: full.sentRevisions, status: decodedStatus.status)
        let autoCfg = try XCTUnwrap(st.buildConfigure(
            folderID: "photos-wire-test", displayName: "Photos",
            interpretation: .mixed, keepOriginals: false, paused: false, facet: nil
        ))
        _ = await client.postFolderPhotoConfigure(autoCfg)
        let cfgReq = try XCTUnwrap(FolderPhotoWireCaptureProtocol.snapshot().first)
        XCTAssertEqual(cfgReq.folderPhotosHeader, "2")
        let cfgJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: cfgReq.body) as? [String: Any])
        XCTAssertEqual(cfgJSON["initial_range"] as? String, "none")
        XCTAssertNil(cfgJSON["range"])
        XCTAssertNil(cfgJSON["widen_range"])
        XCTAssertNil(cfgJSON["paused"])
        XCTAssertNil(cfgJSON["keep_originals"])
        XCTAssertNil(cfgJSON["interpretation"])
        XCTAssertNil(cfgJSON["display_name"])
        XCTAssertNil(cfgJSON["facet"])

        // 3. Explicit single-field keep_originals edit serializes ONLY keep_originals and omits unrelated keys.
        FolderPhotoWireCaptureProtocol.reset(replyJSON: cfgReply)
        st.markConfigured(status: decodedStatus.status, sentRequest: autoCfg)
        st.markKeepOriginalsDirty()
        let koCfg = try XCTUnwrap(st.buildConfigure(
            folderID: "photos-wire-test", displayName: "Photos",
            interpretation: .mixed, keepOriginals: true, paused: false, facet: nil
        ))
        _ = await client.postFolderPhotoConfigure(koCfg)
        let koReq = try XCTUnwrap(FolderPhotoWireCaptureProtocol.snapshot().first)
        let koJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: koReq.body) as? [String: Any])
        XCTAssertEqual(koJSON["keep_originals"] as? Bool, true)
        XCTAssertNil(koJSON["interpretation"])
        XCTAssertNil(koJSON["paused"])
        XCTAssertNil(koJSON["initial_range"])
        XCTAssertNil(koJSON["range"])
    }

    func testTurnOffTombstoneSurvivesRoutineQueuedRestartedFullScanAndResumesOnExplicitReenable() async throws {
        let root = try self.makeTempDir("ios-turnoff-tombstone")
        let folderDir = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        let imgURL = folderDir.appendingPathComponent("IMG_001.jpg")
        try self.makeJPEG().write(to: imgURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_796_699_700)],
            ofItemAtPath: imgURL.path
        )

        let storeURL = root.appendingPathComponent("store/ledger.json")
        let store = FoldersStore(fileURL: storeURL)
        let transport = FolderPhotosStubTransport()
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { true }
        await engine.refreshJournalMetadata()

        // 1. Initial brand-new folder setup uses `activate: false` (succeeds for new collections without
        //    ever clearing a tombstone).
        let picked = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(picked)
        _ = await engine.confirmFolder(folderID: fid, range: .everything)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.scanStarts.map(\.activate), [false])
        let cid = try XCTUnwrap(transport.scanBatches.first?.candidates.first?.candidateID)

        // 2. H turns off the collection while a routine full rescan (`scanOlderPhotoHistory`) is queued.
        transport.journalTurnedOff = true
        transport.wantedQueue = [
            FolderPhotoWantedResponse(
                collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
                wanted: [
                    PhotoWantedContractItem(
                        candidateID: cid,
                        capturedAt: "2026-07-14T10:00:00Z",
                        reasonKind: "initial_range",
                        deliveryMode: "preview_512",
                        maxEdge: 512,
                        maxBytes: 262_144,
                        selectionRevision: "srev-1",
                        wantedRevision: "w-ios-tomb-1",
                        canReportGone: true
                    ),
                ]
            ),
        ]
        engine.scanOlderPhotoHistory(id: fid)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.scanStarts.map(\.activate), [false, false])
        XCTAssertTrue(transport.journalTurnedOff, "Queued routine full scan on iOS must leave journal turn_off tombstone intact")
        XCTAssertTrue(transport.uploadedPixels.isEmpty, "Turned-off collection on iOS must upload 0 pixels")
        XCTAssertEqual(engine.photoStatus(for: fid)?.state, "off")

        // App restart reloading persisted state from disk: routine rescan STILL sends `activate: false`
        // and leaves tombstone intact with 0 pixels.
        let restartedStore = FoldersStore(fileURL: storeURL)
        let restartedEngine = FoldersEngine(store: restartedStore, transport: transport, clock: clock)
        restartedEngine.isPairedProvider = { true }
        await restartedEngine.refreshJournalMetadata()
        await restartedEngine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.scanStarts.map(\.activate), [false, false, false])
        XCTAssertTrue(transport.journalTurnedOff, "Restarted full scan on iOS must leave journal turn_off tombstone intact")
        XCTAssertTrue(transport.uploadedPixels.isEmpty)
        XCTAssertEqual(restartedEngine.photoStatus(for: fid)?.state, "off")

        // Ordinary repoint (`rechooseFolder`) MUST NOT set re-enable (`activate: false`, leaves tombstone intact)!
        let repointedDir = root.appendingPathComponent("PhotosMoved", isDirectory: true)
        try FileManager.default.createDirectory(at: repointedDir, withIntermediateDirectories: true)
        let movedImg = repointedDir.appendingPathComponent("IMG_001.jpg")
        try self.makeJPEG().write(to: movedImg)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_796_699_700)],
            ofItemAtPath: movedImg.path
        )
        let rechosen = await restartedEngine.rechooseFolder(folderID: fid, url: repointedDir)
        XCTAssertTrue(rechosen)
        await restartedEngine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.scanStarts.last?.activate, false, "Ordinary repoint on iOS must send activate: false")
        XCTAssertTrue(transport.journalTurnedOff, "Ordinary repoint on iOS must leave journal turn_off tombstone intact")
        XCTAssertTrue(transport.uploadedPixels.isEmpty)

        // 3. Explicit re-enable with start accepted + reply lost + H off + retry MUST NOT resurrect!
        var kindsWithoutPhotos = FolderKinds.allOn
        kindsWithoutPhotos.photos = false
        restartedEngine.setKinds(folderID: fid, kinds: kindsWithoutPhotos)
        transport.dropNextScanStartReply = true
        restartedEngine.setKinds(folderID: fid, kinds: .allOn)
        await restartedEngine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.scanStarts.last?.activate, true, "Explicit re-enable first attempt on iOS sends activate: true")
        XCTAssertFalse(transport.journalTurnedOff, "Journal accepted start before reply was lost")
        let startsBeforeLostRetry = transport.scanStarts.count
        transport.journalTurnedOff = true
        await restartedEngine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.scanStarts.count, startsBeforeLostRetry, "Lost-reply retry seeing status=off on iOS must send 0 scan/start")
        XCTAssertTrue(transport.journalTurnedOff, "Lost-reply retry on iOS must NOT resurrect H turn_off tombstone")
        XCTAssertTrue(transport.uploadedPixels.isEmpty)

        // 4. Normal explicit device re-enable (Photos kind off -> on) sends `activate: true`,
        //    deletes tombstone, then transient upload retains wanted lease across H folder pause
        //    (`paused: true, wanted: []` -> 0 reads/uploads) and delivers once H resumes!
        transport.wantedQueue.removeAll()
        restartedEngine.setKinds(folderID: fid, kinds: kindsWithoutPhotos)
        restartedEngine.setKinds(folderID: fid, kinds: .allOn)
        await restartedEngine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.scanStarts.last?.activate, true, "Explicit device re-enable on iOS must send activate: true")
        XCTAssertFalse(transport.journalTurnedOff, "Explicit device re-enable on iOS must clear journal tombstone")
        let resumedCID = try XCTUnwrap(transport.scanBatches.last?.candidates.first?.candidateID)

        // Lease resumedCID, fail transiently -> lease retained in pendingWanted.
        transport.pixelUploadResultOverride = .retryable(statusCode: 503, retryAfterMs: nil)
        transport.wantedQueue = [
            FolderPhotoWantedResponse(
                collection: .folder(deviceCID: "cid-ios-test", folderID: fid),
                wanted: [
                    PhotoWantedContractItem(
                        candidateID: resumedCID,
                        capturedAt: "2026-07-14T10:00:00Z",
                        reasonKind: "initial_range",
                        deliveryMode: "preview_512",
                        maxEdge: 512,
                        maxBytes: 262_144,
                        selectionRevision: "srev-2",
                        wantedRevision: "w-pause-ios-1",
                        canReportGone: true
                    ),
                ]
            ),
        ]
        let reoffer = transport.wantedQueue
        await restartedEngine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.uploadedPixels.count, 1)
        let fullReadsBeforePause = restartedEngine.photoIOCounters.snapshot().fullReads

        // H pauses folder -> /wanted returns `paused: true, wanted: []`:
        // Retained lease MUST NOT be prepared/read/uploaded on this pass, and MUST stay queued for resume!
        transport.pixelUploadResultOverride = nil
        transport.journalPaused = true
        await restartedEngine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(restartedEngine.photoIOCounters.snapshot().fullReads, fullReadsBeforePause, "Paused folder on iOS must NOT prepare/read retained wanted lease")
        XCTAssertEqual(transport.uploadedPixels.count, 1, "Paused folder on iOS must NOT send retained wanted lease")

        // H resumes folder (`paused: false, wanted: []`) -> retained lease now uploads and settles!
        transport.journalPaused = false
        await restartedEngine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.uploadedPixels.count, 2, "Resumed folder on iOS must deliver retained wanted lease")

        transport.pixelUploadResultOverride = .permanentFailure(statusCode: 400, reasonCode: "file_metadata_invalid")
        transport.wantedQueue = reoffer
        await restartedEngine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.uploadedPixels.count, 3)
        let afterRefusal = FoldersEngine(store: FoldersStore(fileURL: storeURL), transport: transport, clock: clock)
        afterRefusal.isPairedProvider = { true }
        await afterRefusal.refreshJournalMetadata()
        XCTAssertTrue(afterRefusal.hasRefusedPhoto)
        XCTAssertFalse(afterRefusal.holdsUncounted)
        afterRefusal.setKinds(folderID: fid, kinds: kindsWithoutPhotos)
        XCTAssertFalse(afterRefusal.hasRefusedPhoto)
    }

    func testFailedSpendOfSavedActivationSendsZeroScanStartThenRecovers() async throws {
        let root = try self.makeTempDir("ios-failed-spend-activation")
        let storeURL = root.appendingPathComponent("store/ledger.json")
        let store = FoldersStore(fileURL: storeURL)
        let photosStateDir = store.photosDirectoryURL
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: photosStateDir.path)
        }
        let folderDir = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        let imgURL = folderDir.appendingPathComponent("IMG_001.jpg")
        try self.makeJPEG().write(to: imgURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_796_699_700)],
            ofItemAtPath: imgURL.path
        )

        let transport = FolderPhotosStubTransport()
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
        var pairedNow = true
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { pairedNow }
        await engine.refreshJournalMetadata()

        // 1. Initial setup completes (items populated and unchanged on disk).
        let picked = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(picked)
        _ = await engine.confirmFolder(folderID: fid, range: .everything)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.scanStarts.count, 1)
        let stateFile = store.photoSyncStateURL(for: fid)

        // 2. Save the reactivation and finish its walk with the same files.
        // The next write must be the pre-send spend, not the walk checkpoint.
        transport.journalTurnedOff = true
        pairedNow = false
        engine.setPhotoPath(id: fid, enabled: true, includeHistory: true)
        await engine.awaitPhotoSyncTasks()
        var pending = FolderPhotoSyncState.fromJSONData(try Data(contentsOf: stateFile))
        XCTAssertTrue(pending.pendingActivate && pending.needsWalkBeforeFullScan)
        XCTAssertEqual(pending.items.count, 1)
        let files = pending.items.values.map {
            FolderPhotoWalkedFile(relativePath: $0.relPath, inode: $0.inode, sizeBytes: $0.sizeBytes, mtimeMs: $0.mtimeMs)
        }
        pending.applyWalkAndProbes(allWalkedFiles: files, photoFiles: files, probeResults: [], completeListing: true)
        XCTAssertTrue(store.savePhotoSyncState(pending, folderID: fid))
        let restartedEngine = FoldersEngine(store: FoldersStore(fileURL: storeURL), transport: transport, clock: clock)
        restartedEngine.isPairedProvider = { pairedNow }
        await restartedEngine.refreshJournalMetadata()
        let savedBeforeSpend = FolderPhotoSyncState.fromJSONData(try Data(contentsOf: stateFile))
        XCTAssertTrue(savedBeforeSpend.pendingActivate)
        XCTAssertFalse(savedBeforeSpend.needsWalkBeforeFullScan)

        // 3. Make `store/photos` read-only (`0o500`) so `savePhotoSyncState` fails during the pre-send
        //    spend of `pendingActivate = false`.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: photosStateDir.path)
        pairedNow = true
        let startsBeforeFailedSpend = transport.scanStarts.count
        await restartedEngine.syncFolderPhotos(folderID: fid, allowRemote: false)

        // Failed durable spend MUST send ZERO `scan/start`, leave tombstone untouched, AND keep
        // `pendingActivate == true` in BOTH in-memory cache and on-disk state.
        XCTAssertEqual(transport.scanStarts.count, startsBeforeFailedSpend, "Failed spend of saved activation on iOS must send 0 scan/start")
        XCTAssertTrue(transport.journalTurnedOff, "Failed spend on iOS must not touch journal tombstone")
        let diskAfterFail = FolderPhotoSyncState.fromJSONData(try Data(contentsOf: stateFile))
        XCTAssertTrue(diskAfterFail.pendingActivate)

        // 4. Restore directory writable (`0o700`) -> next sync spends durably, sends `activate: true`,
        //    clears tombstone, and recovers cleanly!
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: photosStateDir.path)
        await restartedEngine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.scanStarts.count, startsBeforeFailedSpend + 1)
        XCTAssertEqual(transport.scanStarts.last?.activate, true)
        XCTAssertFalse(transport.journalTurnedOff, "Recovery after writable disk on iOS must clear tombstone")
        let diskAfterRecover = FolderPhotoSyncState.fromJSONData(try Data(contentsOf: stateFile))
        XCTAssertFalse(diskAfterRecover.pendingActivate)
        XCTAssertTrue(diskAfterRecover.scanCompleted)
    }

    func testAuthenticatedFoldersClientAcceptsOldOnlyNewOnlyOrBothCapabilityMarkersAndRejectsNeither() async {
        let cases: [(label: String, statusJSON: String, expectedFolder: Bool, expectedPhotos: Bool)] = [
            ("old-only", #"{"capabilities":["folder","folder_photos"]}"#, true, true),
            ("new-only", #"{"capabilities":["folder","folder_photos_v2"]}"#, true, true),
            ("both", #"{"capabilities":["folder","folder_photos","folder_photos_v2"]}"#, true, true),
            ("neither", #"{"capabilities":["folder","photos_library_ingest"]}"#, true, false),
            ("missing-capabilities", #"{"version":{"current":"2.0.0"}}"#, false, false),
        ]

        for entry in cases {
            FolderPhotoWireCaptureProtocol.reset(replyJSON: entry.statusJSON)
            let sessionFactory: @Sendable (Duration) -> URLSession = { _ in
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [FolderPhotoWireCaptureProtocol.self]
                return URLSession(configuration: config)
            }
            let homeClient = AuthenticatedHomeClient(sessionFactory: sessionFactory)
            let client = AuthenticatedFoldersClient(
                homeClient: homeClient,
                localPortProvider: { 19999 },
                isPairedProvider: { true },
                admitSend: { true },
                pairingGeneration: { 1 },
                sessionFactory: sessionFactory
            )

            let caps = await client.checkCapabilities()
            XCTAssertEqual(caps.folder, entry.expectedFolder, "Unexpected folder capability for \(entry.label)")
            XCTAssertEqual(caps.folderPhotos, entry.expectedPhotos, "Unexpected folderPhotos capability for \(entry.label)")
            let captured = FolderPhotoWireCaptureProtocol.snapshot()
            XCTAssertEqual(captured.first?.url.path, "/api/system/status", "Expected /api/system/status request for \(entry.label)")
            XCTAssertNil(captured.first?.folderPhotosHeader, "Status check must not send X-Solstone-Folder-Photos")

            if entry.label == "new-only" {
                // Capture actual `X-Solstone-Folder-Photos: 2` header on scoped `/folder/photos/*` calls
                // alongside the v2-only capability case, and verify ordinary folder & multipart photo
                // ingest requests omit it.
                FolderPhotoWireCaptureProtocol.reset(replyJSON: "{}")
                _ = await client.fetchFacets()
                _ = await client.fetchFolderPhotoStatus(folderID: "f-v2")
                _ = await client.fetchFolderPhotoWanted(folderID: "f-v2", limit: 5)
                _ = await client.uploadFolderPhotoPixels(
                    filename: "library_photo.jpg",
                    bytes: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                    metaPhoto: MetaPhotoUpload(
                        assetID: "cand-1",
                        collection: .folder(deviceCID: "sha256:ios", folderID: "f-v2"),
                        wantedRevision: "w-1",
                        deliveryMode: .preview512,
                        renditionKind: .preview
                    ),
                    capturedAt: nil,
                    canSend: { true }
                )
                let scoped = FolderPhotoWireCaptureProtocol.snapshot()
                let facetsCall = scoped.first(where: { $0.url.path == "/app/devices/ingest/folder/facets" })
                XCTAssertNotNil(facetsCall)
                XCTAssertNil(facetsCall?.folderPhotosHeader, "Ordinary folder route must not send X-Solstone-Folder-Photos")
                let statusCall = scoped.first(where: { $0.url.path == FolderPhotoWire.statusPath })
                XCTAssertEqual(statusCall?.folderPhotosHeader, "2")
                let wantedCall = scoped.first(where: { $0.url.path == FolderPhotoWire.wantedPath })
                XCTAssertEqual(wantedCall?.folderPhotosHeader, "2")
                let multipartCall = scoped.first(where: { $0.url.path == FolderPhotoWire.ingestPath })
                XCTAssertNotNil(multipartCall)
                XCTAssertNil(multipartCall?.folderPhotosHeader, "Multipart /app/devices/ingest must not send X-Solstone-Folder-Photos")
            }
        }
    }

    func testNondefaultInitialOriginalsAndFacetNeverReplayAfterLostScanStartOnIOS() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ios-pf-nondef-\(UUID().uuidString)", isDirectory: true)
        let folderDir = root.appendingPathComponent("Studio", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imgURL = folderDir.appendingPathComponent("IMG_001.jpg")
        try self.makeJPEG().write(to: imgURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_796_699_700)],
            ofItemAtPath: imgURL.path
        )

        let store = FoldersStore(fileURL: root.appendingPathComponent("store/ledger.json"))
        let transport = FolderPhotosStubTransport()
        let clock = FolderPhotosStubClock(ms: 1_796_700_000_000)
        var pairedNow = true
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { pairedNow }
        await engine.refreshJournalMetadata()

        let picked = await engine.handlePickedFolder(url: folderDir)
        let fid = try XCTUnwrap(picked)
        // Choose nondefault initial settings BEFORE confirming / before first scan.
        engine.setKeepOriginals(id: fid, enabled: true)
        engine.setFacet(folderID: fid, facet: FolderFacet(name: "work", title: "Work"))
        engine.setPhotoInterpretation(id: fid, interpretation: .personalPhotoCollection)
        let preState = FolderPhotoSyncState.fromJSONData(try Data(contentsOf: store.photoSyncStateURL(for: fid)))
        XCTAssertFalse(preState.hasDirtyConfigFields, "Pre-setup edits on iOS must not mark configure dirty")

        pairedNow = false
        _ = await engine.confirmFolder(folderID: fid, range: .everything)
        await engine.awaitPhotoSyncTasks()

        pairedNow = true
        transport.dropNextScanStartReply = true
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.scanStarts.count, 1)
        XCTAssertEqual(transport.scanStarts[0].keepOriginals, true)
        XCTAssertEqual(transport.scanStarts[0].facet, "work")
        XCTAssertEqual(transport.scanStarts[0].interpretation, .personalPhotoCollection)
        XCTAssertTrue(transport.configures.isEmpty)

        // Retry after lost scan/start reply omits all initial fields and emits 0 automatic configures.
        await engine.syncFolderPhotos(folderID: fid, allowRemote: false)
        XCTAssertEqual(transport.scanStarts.count, 2)
        XCTAssertNil(transport.scanStarts[1].keepOriginals)
        XCTAssertNil(transport.scanStarts[1].facet)
        XCTAssertNil(transport.scanStarts[1].interpretation)
        XCTAssertNil(transport.scanStarts[1].displayName)
        XCTAssertTrue(transport.configures.isEmpty, "New-folder initial setup on iOS must not send automatic configure")

        // Post-setup explicit toggle sends ONLY keep_originals via configure (omits unchanged facet).
        engine.setKeepOriginals(id: fid, enabled: false)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.configures.count, 1)
        XCTAssertEqual(transport.configures[0].keepOriginals, false)
        XCTAssertNil(transport.configures[0].facet)
        XCTAssertFalse(transport.configures[0].clearFacet)
        XCTAssertNil(transport.configures[0].interpretation)
        XCTAssertNil(transport.configures[0].paused)
        let unchangedFacetJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(try FolderPhotoWire.configureRequest(transport.configures[0]).body)) as? [String: Any])
        XCTAssertNil(unchangedFacetJSON["facet"], "Unchanged facet on iOS must omit `facet` key in JSON")

        // Deliberate named->none facet clear (`work -> nil`) serializes explicit `"facet": null` (NSNull).
        engine.setFacet(folderID: fid, facet: nil)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.configures.count, 2)
        XCTAssertNil(transport.configures[1].facet)
        XCTAssertTrue(transport.configures[1].clearFacet)
        let clearFacetJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(try FolderPhotoWire.configureRequest(transport.configures[1]).body)) as? [String: Any])
        XCTAssertTrue(clearFacetJSON["facet"] is NSNull, "Deliberate work->none facet clear on iOS must emit JSON null (NSNull)")
        XCTAssertNil(clearFacetJSON["keep_originals"])
        XCTAssertNil(clearFacetJSON["interpretation"])
        XCTAssertNil(clearFacetJSON["paused"])

        // No-op nil->nil setFacet emits 0 configures; subsequent unrelated edit omits `facet`.
        engine.setFacet(folderID: fid, facet: nil)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.configures.count, 2)
        engine.setKeepOriginals(id: fid, enabled: true)
        await engine.awaitPhotoSyncTasks()
        XCTAssertEqual(transport.configures.count, 3)
        let postClearJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(try FolderPhotoWire.configureRequest(transport.configures[2]).body)) as? [String: Any])
        XCTAssertNil(postClearJSON["facet"], "Unchanged nil facet on iOS must omit `facet` key after clear")
    }
}
