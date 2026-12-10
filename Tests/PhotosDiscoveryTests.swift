// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import Photos
import SolstonePhotosCore
import XCTest
@testable import solstone_swift

@MainActor
final class PhotosDiscoveryTests: XCTestCase {
    private nonisolated final class ClockBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_796_600_000))
        var now: Date {
            get { self.lock.withLock { $0 } }
            set { self.lock.withLock { $0 = newValue } }
        }
        func advance(by seconds: TimeInterval) {
            self.lock.withLock { $0 = $0.addingTimeInterval(seconds) }
        }
    }

    private nonisolated final class StubMedia: PhotosLibraryMediaAccess, @unchecked Sendable {
        private let lock = NSLock()
        var accessState: ScreenshotsAccess = .full
        var smartAlbums: [PhotosSmartAlbumEntry] = [
            PhotosSmartAlbumEntry(id: "sa-recents", subtype: 209, title: "Recents", count: 2),
        ]
        var rows: [PhotosScanAssetRow] = []
        var scanToken: Data? = Data([10])
        var changesHandler: (@Sendable (Data?) async -> PhotosMetadataChanges)?
        var changesResult: PhotosMetadataChanges = .delta(addedOrUpdated: [], removedIDs: [], token: Data([2]))
        var exportResults: [String: PhotosCopyExportResult] = [:]
        var scanCallCount = 0
        var fetchChangesCallCount = 0
        var fetchChangesSawCancellation = false
        var catalogError: (any Error)?

        func photosAccess() -> ScreenshotsAccess { self.lock.withLock { self.accessState } }
        func requestPhotosAccess() async -> ScreenshotsAccess { self.lock.withLock { self.accessState } }
        func currentPhotosChangeToken() async -> Data? { self.lock.withLock { self.scanToken } }
        func setPhotosLibraryObserving(_ on: Bool) {}
        func addPhotosLibraryOnChange(_ listener: @escaping @Sendable () -> Void) {}

        func fetchSmartAlbumCatalog() async throws -> [PhotosSmartAlbumEntry] {
            try self.lock.withLock {
                if let err = self.catalogError { throw err }
                return self.smartAlbums
            }
        }

        func scanAllVisibleMetadata(
            batchSize: Int,
            onBatch: @escaping @concurrent @Sendable (Int, [PhotosScanAssetRow], Int) async throws -> Void
        ) async throws -> PhotosFullScanSummary {
            let (rows, token) = self.lock.withLock { () -> ([PhotosScanAssetRow], Data?) in
                self.scanCallCount += 1
                return (self.rows, self.scanToken)
            }
            let step = max(1, batchSize)
            var idx = 0
            var offset = 0
            while offset < rows.count {
                let end = min(offset + step, rows.count)
                try await onBatch(idx, Array(rows[offset..<end]), end)
                idx += 1
                offset = end
            }
            return PhotosFullScanSummary(totalItems: rows.count, earliestItemAt: rows.first?.capturedAt, changeToken: token)
        }

        func fetchMetadataChanges(since token: Data?) async -> PhotosMetadataChanges {
            let handler = self.lock.withLock { () -> (@Sendable (Data?) async -> PhotosMetadataChanges)? in
                self.fetchChangesCallCount += 1
                return self.changesHandler
            }
            if let handler {
                let out = await handler(token)
                if Task.isCancelled {
                    self.lock.withLock { self.fetchChangesSawCancellation = true }
                }
                return out
            }
            return self.lock.withLock { self.changesResult }
        }

        func exportPhotoCopy(localIdentifier: String, cloudID: String?, maxEdge: Int, allowNetwork: Bool) async -> PhotosCopyExportResult {
            self.lock.withLock { self.exportResults[localIdentifier] ?? .missingOnDevice }
        }
    }

    private nonisolated final class StubTransport: PhotosLibraryTransport, @unchecked Sendable {
        private let lock = NSLock()
        var capabilityListed: Bool? = true
        var dashboardResult: PhotosDashboardFetchResult = .ok(PhotosDiscoveryTests.steadyDashboard())
        var scanStarts: [PhotosScanStartPayload] = []
        var scanBatches: [PhotosScanBatchPayload] = []
        var scanFinishes: [PhotosScanFinishPayload] = []
        var scanChanges: [PhotosScanChangesPayload] = []
        var copyUploads: [PhotosCopyUploadPayload] = []
        var fetchWantedCallCount = 0
        var wantedQueue: [PhotosWantedResponse] = []
        var wantedError: (any Error)?
        var statusError: (any Error)?
        var onScanStart: (@Sendable (PhotosScanStartPayload) async throws -> Void)?
        var onScanBatch: (@Sendable (PhotosScanBatchPayload) async throws -> Void)?
        var onScanFinish: (@Sendable (PhotosScanFinishPayload) async throws -> Void)?
        var onScanChanges: (@Sendable (PhotosScanChangesPayload) async throws -> Void)?

        func checkCapability() async -> Bool? { self.lock.withLock { self.capabilityListed } }
        func fetchDashboardStateResult() async -> PhotosDashboardFetchResult { self.lock.withLock { self.dashboardResult } }

        func postScanStart(_ payload: PhotosScanStartPayload) async throws {
            let hook = self.lock.withLock { () -> (@Sendable (PhotosScanStartPayload) async throws -> Void)? in
                self.scanStarts.append(payload)
                return self.onScanStart
            }
            try await hook?(payload)
        }

        func postScanBatch(_ payload: PhotosScanBatchPayload) async throws {
            let hook = self.lock.withLock { () -> (@Sendable (PhotosScanBatchPayload) async throws -> Void)? in
                self.scanBatches.append(payload)
                return self.onScanBatch
            }
            try await hook?(payload)
        }

        func postScanFinish(_ payload: PhotosScanFinishPayload) async throws {
            let hook = self.lock.withLock { () -> (@Sendable (PhotosScanFinishPayload) async throws -> Void)? in
                self.scanFinishes.append(payload)
                return self.onScanFinish
            }
            try await hook?(payload)
        }

        func postScanChanges(_ payload: PhotosScanChangesPayload) async throws {
            let hook = self.lock.withLock { () -> (@Sendable (PhotosScanChangesPayload) async throws -> Void)? in
                self.scanChanges.append(payload)
                return self.onScanChanges
            }
            try await hook?(payload)
        }

        func postStatus(_ payload: PhotosDeviceStatusPayload) async throws {
            let err = self.lock.withLock { self.statusError }
            if let err { throw err }
        }

        func fetchWanted(limit: Int) async throws -> PhotosWantedResponse {
            try self.lock.withLock {
                self.fetchWantedCallCount += 1
                if let err = self.wantedError { throw err }
                if !self.wantedQueue.isEmpty { return self.wantedQueue.removeFirst() }
                return PhotosWantedResponse(paused: false, range: "all", wanted: [], remaining: 0)
            }
        }

        func postCopy(_ payload: PhotosCopyUploadPayload) async throws -> PhotosCopyReceipt {
            self.lock.withLock { self.copyUploads.append(payload) }
            return .received
        }
    }

    private nonisolated final class StubOutbox: PhotosOutbox, @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<PhotosIngestCapability>(initialState: .unknown)
        var capability: PhotosIngestCapability {
            get { self.lock.withLock { $0 } }
            set { self.lock.withLock { $0 = newValue } }
        }
        func awaitSpoolLoaded() async -> Bool { true }
        func depth() async -> Int { 0 }
        func holds(assetID: String) async -> Bool { false }
        func stage(_ copy: PhotosOutboxCopy) async throws {}
        func ingestCapability() async -> PhotosIngestCapability { self.capability }
        func kick() async {}
        func sendProgress() async -> PhotosSendProgress {
            PhotosSendProgress(settled: 0, inFlight: 0, photosWaiting: 0, endpointHeld: false, retryDueIn: nil)
        }
    }

    private nonisolated final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var waitRelease: CheckedContinuation<Void, Never>?
        private var waitEnter: CheckedContinuation<Void, Never>?

        func arrive() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let enterCont: CheckedContinuation<Void, Never>? = self.lock.withLock {
                    self.entered = true
                    let ec = self.waitEnter
                    self.waitEnter = nil
                    if self.released {
                        cont.resume()
                    } else {
                        self.waitRelease = cont
                    }
                    return ec
                }
                enterCont?.resume()
            }
        }

        func waitUntilArrived() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.lock.withLock {
                    if self.entered {
                        cont.resume()
                    } else {
                        self.waitEnter = cont
                    }
                }
            }
        }

        func release() {
            let cont: CheckedContinuation<Void, Never>? = self.lock.withLock {
                self.released = true
                let c = self.waitRelease
                self.waitRelease = nil
                return c
            }
            cont?.resume()
        }
    }

    private nonisolated static func steadyDashboard(
        state: String = "on",
        substate: String = "steady",
        attentionReason: String? = nil,
        range: String? = "all",
        chosen: Int = 2,
        arrived: Int = 2,
        waiting: Int = 0,
        pendingAnalysis: Int? = nil,
        itemsTotal: Int = 2
    ) -> PhotosJournalDashboardSummary {
        PhotosJournalDashboardSummary(
            state: state,
            substate: substate,
            attentionReason: attentionReason,
            choice: .init(range: range, canWiden: false),
            progress: .init(
                chosenTotal: chosen,
                arrived: arrived,
                inJournal: arrived,
                waitingOnPhone: waiting,
                transferred: pendingAnalysis != nil ? arrived : nil,
                pendingAnalysis: pendingAnalysis
            ),
            scan: .init(itemsChecked: itemsTotal, itemsTotal: itemsTotal, paused: false)
        )
    }

    private nonisolated static func makeRow(id: String, caption: String? = nil) -> PhotosScanAssetRow {
        PhotosScanAssetRow(
            id: id,
            cloudId: "cloud-\(id)",
            capturedAt: "2026-12-06T12:00:00.000Z",
            modifiedAt: "2026-12-06T12:00:00.000Z",
            mediaType: "photo",
            width: 4032,
            height: 3024,
            duration: nil,
            favorite: false,
            hidden: false,
            edited: false,
            screenshot: false,
            livePhoto: false,
            panorama: false,
            hdr: false,
            depth: false,
            burstIdentifier: nil,
            representsBurst: false,
            burstSelection: 0,
            location: nil,
            albums: [],
            extended: caption.map { PhotosAssetExtended(caption: $0, keywords: [], rating: nil, uti: nil, originalFilename: nil) }
        )
    }

    private func tempStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("photos-discovery-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    private func makeEngine(
        media: StubMedia = StubMedia(),
        transport: StubTransport = StubTransport(),
        outbox: (any PhotosOutbox)? = nil,
        clock: ClockBox = ClockBox(),
        scanComplete: Bool = true,
        itemsTotal: Int = 2,
        token: Data? = Data([1]),
        batchRetryDelays: [Duration] = [.milliseconds(1), .milliseconds(1), .milliseconds(1)],
        events: OSAllocatedUnfairLock<[(PhotosDiagnosticSeverity, String, String?)]>? = nil
    ) -> (PhotosLibraryEngine, PhotosLibraryStore, URL) {
        let url = self.tempStoreURL()
        let store = PhotosLibraryStore(fileURL: url)
        store.document = PhotosLibraryDocument(
            everEnabled: true,
            enabled: true,
            paused: false,
            scanComplete: scanComplete,
            itemsChecked: itemsTotal,
            itemsTotal: itemsTotal,
            changeToken: token
        )
        store.save()
        let timing = PhotosDiscoveryTiming(
            rescanBackoffSeconds: [300, 900, 1_800],
            rescanSuccessCooldownSeconds: 1_800,
            readFailuresBeforeRescan: 3,
            persistentErrorThreshold: 3,
            persistentErrorAgeSeconds: 86_400,
            batchRetryDelays: batchRetryDelays,
            initialRetrySeconds: 5,
            maxRetrySeconds: 120,
            now: { clock.now }
        )
        let logClosure: (@MainActor (PhotosDiagnosticSeverity, String, String?) -> Void)?
        if let events {
            logClosure = { severity, message, detail in
                events.withLock { $0.append((severity, message, detail)) }
            }
        } else {
            logClosure = nil
        }
        let engine = PhotosLibraryEngine(
            media: media,
            store: store,
            transport: transport,
            outbox: outbox,
            discoveryTiming: timing,
            diagnosticLog: logClosure
        )
        engine.isPaired = { true }
        return (engine, store, url)
    }

    // AC1: Adding a photo after first scan posts scan/changes, advances cursor ONLY after 200 OK, and delivers copy.
    func testNewPhotoAfterFirstScanAdvancesTokenOnlyAfterPostAndDeliversCopy() async {
        let clock = ClockBox()
        let media = StubMedia()
        let row = Self.makeRow(id: "new-photo-1")
        media.changesResult = .delta(addedOrUpdated: [row], removedIDs: [], token: Data([2]))
        media.exportResults["new-photo-1"] = .jpeg(Data([0xFF, 0xD8, 0xFF, 0xD9]))

        let gate = AsyncGate()
        let transport = StubTransport()
        transport.onScanChanges = { _ in await gate.arrive() }
        transport.wantedQueue = [
            PhotosWantedResponse(
                paused: false,
                range: "all",
                wanted: [PhotosWantedItem(assetID: "new-photo-1", cloudID: "cloud-new-photo-1", maxEdge: 512, capturedAt: "2026-12-06T12:00:00Z", reasonKind: "keep")],
                remaining: 0
            ),
        ]

        let (engine, _, _) = self.makeEngine(media: media, transport: transport, clock: clock)
        clock.advance(by: 42)
        let expectedAt = clock.now

        let run = Task { await engine.foreground() }
        await gate.waitUntilArrived()
        XCTAssertEqual(engine.document.changeToken, Data([1]), "cursor must not advance while scan/changes is in flight")
        XCTAssertNil(engine.document.lastChangeSentAt)

        gate.release()
        await run.value

        XCTAssertEqual(transport.scanChanges.count, 1)
        XCTAssertEqual(transport.scanChanges.first?.addedOrUpdated.map(\.id), ["new-photo-1"])
        XCTAssertEqual(engine.document.changeToken, Data([2]))
        XCTAssertEqual(engine.document.lastChangeCheckAt, expectedAt)
        XCTAssertEqual(engine.document.lastChangeSentAt, expectedAt)
        XCTAssertEqual(transport.copyUploads.map(\.assetID), ["new-photo-1"])
        XCTAssertNil(engine.document.discoveryError)
    }

    // AC2: PhotoKit error classification never swallows 3210 or arbitrary errors into empty .delta.
    func testClassifyChangeErrorMapsExpiredDetailsUnavailableAndFailed() async {
        let expired = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.persistentChangeTokenExpired.rawValue)
        XCTAssertEqual(ScreenshotsPhotoKit.classifyChangeError(expired), ScreenshotsChanges.expired(.tokenExpired))

        let detailsUnavailable = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.persistentChangeDetailsUnavailable.rawValue)
        XCTAssertEqual(ScreenshotsPhotoKit.classifyChangeError(detailsUnavailable), ScreenshotsChanges.expired(.detailsUnavailable))

        let transient = NSError(domain: PHPhotosErrorDomain, code: 3301, userInfo: [NSLocalizedDescriptionKey: "library busy"])
        guard case .failed(let transientFailure) = ScreenshotsPhotoKit.classifyChangeError(transient) else {
            return XCTFail("expected .failed for non-expiry PHPhotosError 3301")
        }
        XCTAssertEqual(transientFailure.domain, PHPhotosErrorDomain)
        XCTAssertEqual(transientFailure.code, 3301)

        let cocoa = NSError(domain: NSCocoaErrorDomain, code: 4099)
        guard case .failed(let cocoaFailure) = ScreenshotsPhotoKit.classifyChangeError(cocoa) else {
            return XCTFail("expected .failed for NSCocoaErrorDomain 4099")
        }
        XCTAssertEqual(cocoaFailure.domain, NSCocoaErrorDomain)
        XCTAssertEqual(cocoaFailure.code, 4099)

        let pk = ScreenshotsPhotoKit()
        let nilResult = await pk.changes(since: nil)
        XCTAssertEqual(nilResult, .expired(.missingCursor))
        let corruptResult = await pk.changes(since: Data("not-an-archive".utf8))
        XCTAssertEqual(corruptResult, .expired(.unreadableCursor))
    }

    // AC3: .expired (3105 / 3210) recovery respects post-success cooldown, unblocks after cooldown, and checkNow/enableAndScan bypass cooldown even after an unwinding failure.
    func testExpiredRecoveryRespectsCooldownUnblocksAndCheckNowClearsAfterUnwind() async {
        let clock = ClockBox()
        let media = StubMedia()
        media.rows = [Self.makeRow(id: "a1")]
        media.changesResult = .expired(reason: ScreenshotsChangeExpiryReason.detailsUnavailable.rawValue)
        let transport = StubTransport()
        let events = OSAllocatedUnfairLock<[(PhotosDiagnosticSeverity, String, String?)]>(initialState: [])

        let (engine, _, _) = self.makeEngine(media: media, transport: transport, clock: clock, scanComplete: false, token: nil, events: events)
        let enabled = await engine.enableAndScan()
        XCTAssertTrue(enabled)
        XCTAssertEqual(transport.scanStarts.map(\.activate), [true])
        XCTAssertNil(engine.document.nextFullRescanAllowedAt, "explicit enableAndScan must not impose recovery cooldown")

        // First automatic recovery runs immediately.
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.map(\.activate), [true, false])
        XCTAssertEqual(engine.document.lastFullScanAt, clock.now)
        XCTAssertNotNil(engine.document.nextFullRescanAllowedAt)

        // Second immediate .expired hits 30m post-success cooldown.
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.count, 2, "cooldown must block immediate second full scan")
        XCTAssertTrue(engine.document.pendingRecoveryScan)
        XCTAssertNotNil(engine.document.discoveryError)
        XCTAssertNotNil(engine.document.discoveryErrorSince)
        XCTAssertTrue(events.withLock { $0.contains { $0.1.contains("cooldown") } })

        // Repeated reconnect inside same cooldown window does not inflate failure count or spam scan/start.
        let failuresBefore = engine.document.discoveryFailureCount
        await engine.foreground()
        XCTAssertEqual(transport.scanStarts.count, 2)
        XCTAssertEqual(engine.document.discoveryFailureCount, failuresBefore)

        // Advancing past cooldown unblocks the next recovery scan.
        clock.advance(by: 1_801)
        await engine.foreground()
        XCTAssertEqual(transport.scanStarts.count, 3)

        // checkNow() called while a failing recovery scan is unwinding clears cooldown AFTER unwind and runs a fresh scan.
        clock.advance(by: 1_801)
        let failGate = AsyncGate()
        let shouldFail = OSAllocatedUnfairLock(initialState: true)
        transport.onScanBatch = { _ in
            if shouldFail.withLock({ $0 }) {
                await failGate.arrive()
                throw PhotosLibraryTransportError.httpStatus(400)
            }
        }
        let failingTask = Task { await engine.libraryChanged() }
        await failGate.waitUntilArrived()
        shouldFail.withLock { $0 = false }
        let manualTask = Task { await engine.checkNow() }
        await Task.yield()
        XCTAssertTrue(engine.isManualCheckRunning)
        failGate.release()
        await failingTask.value
        await manualTask.value

        XCTAssertFalse(engine.isManualCheckRunning)
        XCTAssertEqual(transport.scanStarts.count, 5, "failing scan (#4) followed by manual checkNow scan (#5)")
        XCTAssertNil(engine.document.discoveryError)
    }

    // AC4: .failed read keeps token intact, resets on clean delta, escalates at threshold 3, backs off after scan_start, and does not cool down pre-start dashboard failures.
    func testFailedPhotoKitReadEscalationResetAndBackoffLadder() async {
        let clock = ClockBox()
        let media = StubMedia()
        media.rows = [Self.makeRow(id: "a1")]
        media.changesResult = .failed(domain: PHPhotosErrorDomain, code: 3301, summary: "busy")
        let transport = StubTransport()
        let (engine, _, _) = self.makeEngine(media: media, transport: transport, clock: clock)

        await engine.libraryChanged()
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.count, 0)
        XCTAssertEqual(engine.document.changeToken, Data([1]))
        XCTAssertEqual(engine.document.consecutiveChangeReadFailures, 2)
        XCTAssertEqual(engine.document.discoveryError, "photokit:\(PHPhotosErrorDomain):3301")

        // Clean empty delta resets the streak so 2 more failures still do not escalate.
        media.changesResult = .delta(addedOrUpdated: [], removedIDs: [], token: Data([2]))
        await engine.libraryChanged()
        XCTAssertEqual(engine.document.consecutiveChangeReadFailures, 0)
        XCTAssertNil(engine.document.discoveryError)

        media.changesResult = .failed(domain: PHPhotosErrorDomain, code: 3301, summary: "busy")
        await engine.libraryChanged()
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.count, 0)

        // Pre-scan_start dashboard failure records error without touching cooldown ladder.
        transport.dashboardResult = .failed
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.count, 0)
        XCTAssertNil(engine.document.nextFullRescanAllowedAt)
        XCTAssertEqual(engine.document.fullRescanFailureCount, 0)
        XCTAssertNotNil(engine.document.discoveryError)

        // Failing AFTER scan_start steps backoff ladder: 300s -> 900s.
        transport.dashboardResult = .ok(Self.steadyDashboard())
        transport.onScanBatch = { _ in throw PhotosLibraryTransportError.httpStatus(400) }
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.count, 1)
        XCTAssertEqual(engine.document.fullRescanFailureCount, 1)
        XCTAssertEqual(engine.document.nextFullRescanAllowedAt, clock.now.addingTimeInterval(300))

        // Inside 300s window: zero extra scan/start and zero extra PhotoKit fetchChanges (short-circuited via pendingRecoveryScan).
        let fetchesBefore = media.fetchChangesCallCount
        clock.advance(by: 120)
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.count, 1)
        XCTAssertEqual(media.fetchChangesCallCount, fetchesBefore)

        // Past 300s -> second failure sets 900s cooldown.
        clock.advance(by: 181)
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.count, 2)
        XCTAssertEqual(engine.document.fullRescanFailureCount, 2)
        XCTAssertEqual(engine.document.nextFullRescanAllowedAt, clock.now.addingTimeInterval(900))
    }

    // AC6: Overflow boundaries, client byte cap, 413/409/423/422 handling, aborted-scan guard, postScanFinish 200 commit & pairingEpoch, cancellation safety.
    func testDeltaOverflowBoundariesAndCancellationHelper() {
        let twoThousand = (0..<2_000).map { "id-\($0)" }
        XCTAssertNil(ScreenshotsPhotoKit.deltaOverflowCount(inserted: twoThousand, updated: ["id-0"], deleted: []))
        XCTAssertEqual(ScreenshotsPhotoKit.deltaOverflowCount(inserted: twoThousand, updated: ["id-2000"], deleted: []), 2_001)

        let eightThousand = (0..<8_000).map { "del-\($0)" }
        XCTAssertNil(ScreenshotsPhotoKit.deltaOverflowCount(inserted: ["one"], updated: [], deleted: eightThousand + ["del-0"]))
        XCTAssertEqual(ScreenshotsPhotoKit.deltaOverflowCount(inserted: ["one"], updated: [], deleted: eightThousand + ["del-8000"]), 8_001)

        // Cancellation mid-enumeration returns nil rather than leaking unvisited IDs into hiddenOrGone.
        var checks = 0
        let aborted = ScreenshotsPhotoKit.filterVisibleChangedAssets(
            requestedIDs: ["a", "b", "c"],
            fetched: ["a", "b", "c"],
            id: { $0 },
            isHidden: { _ in false },
            isCancelled: {
                checks += 1
                return checks >= 2
            }
        )
        XCTAssertNil(aborted)
        let completed = ScreenshotsPhotoKit.filterVisibleChangedAssets(
            requestedIDs: ["a", "b", "c"],
            fetched: ["a", "c"],
            id: { $0 },
            isHidden: { $0 == "c" },
            isCancelled: { false }
        )
        XCTAssertEqual(completed?.visible, ["a"])
        XCTAssertEqual(Set(completed?.hiddenOrGone ?? []), Set(["b", "c"]))
    }

    func testClientPostScanChangesEnforcesByteLimitBeforeDialing() async throws {
        let sessionsCreated = OSAllocatedUnfairLock(initialState: 0)
        let client = AuthenticatedPhotosLibraryClient(
            localPortProvider: { nil },
            admitSend: { true },
            sessionFactory: { _ in
                sessionsCreated.withLock { $0 += 1 }
                return URLSession(configuration: .ephemeral)
            }
        )
        let huge = PhotosScanChangesPayload(
            addedOrUpdated: [Self.makeRow(id: "big", caption: String(repeating: "x", count: PhotosLibraryWire.maxDeltaBytesForChanges + 1024))],
            removedIDs: [],
            smartAlbums: nil,
            accessState: "authorized",
            icloudWaitingCount: 0
        )
        do {
            try await client.postScanChanges(huge)
            XCTFail("expected payloadTooLarge")
        } catch PhotosLibraryTransportError.payloadTooLarge(let bytes, let limit) {
            XCTAssertGreaterThan(bytes, limit)
            XCTAssertEqual(limit, PhotosLibraryWire.maxDeltaBytesForChanges)
        }
        XCTAssertEqual(sessionsCreated.withLock { $0 }, 0)

        // Negative twin: small payload proceeds past size check to transport (throws .unpaired on nil port).
        let small = PhotosScanChangesPayload(
            addedOrUpdated: [Self.makeRow(id: "ok")],
            removedIDs: [],
            smartAlbums: nil,
            accessState: "authorized",
            icloudWaitingCount: 0
        )
        do {
            try await client.postScanChanges(small)
            XCTFail("expected unpaired when port is nil")
        } catch PhotosLibraryTransportError.unpaired {
            // Expected: passed size guard.
        }
    }

    func testTooLarge413And409RouteToRecoveryAnd422And423AndCancelledBehaveCorrectly() async {
        let clock = ClockBox()
        let media = StubMedia()
        media.rows = [Self.makeRow(id: "r1")]
        media.changesResult = .tooLarge(changedCount: 2_500)
        let transport = StubTransport()
        let (engine, _, _) = self.makeEngine(media: media, transport: transport, clock: clock)

        await engine.libraryChanged()
        XCTAssertEqual(transport.scanChanges.count, 0)
        XCTAssertEqual(transport.scanStarts.count, 1)

        // 413 triggers recovery scan once cooldown expires.
        clock.advance(by: 1_801)
        media.changesResult = .delta(addedOrUpdated: [Self.makeRow(id: "d1")], removedIDs: [], token: Data([3]))
        transport.onScanChanges = { _ in throw PhotosLibraryTransportError.httpStatus(413) }
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.count, 2)

        // 409 triggers recovery scan once cooldown expires.
        clock.advance(by: 1_801)
        transport.onScanChanges = { _ in throw PhotosLibraryTransportError.httpStatus(409) }
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.count, 3)

        // 422 with isAlbumCheckHold == false (lock timeout) retries with short backoff.
        clock.advance(by: 1_801)
        transport.onScanChanges = { _ in throw PhotosLibraryTransportError.httpStatus(422) }
        transport.dashboardResult = .ok(Self.steadyDashboard())
        await engine.libraryChanged()
        XCTAssertEqual(engine.document.discoveryError, "scan_changes:http_422")
        XCTAssertEqual(engine.lastScheduledDelay, .seconds(5))

        // 422 with isAlbumCheckHold == true does NOT spin short retry.
        transport.dashboardResult = .ok(Self.steadyDashboard(state: "needs_attention", substate: "album_contract_error", attentionReason: "smart_album_contract_failed"))
        await engine.libraryChanged()
        XCTAssertEqual(engine.document.discoveryError, "scan_changes:album_check")
        XCTAssertEqual(engine.lastScheduledDelay, .seconds(60))

        // 423 preserves an existing full_scan:* root error.
        let (e2, store2, _) = self.makeEngine(media: media, transport: transport, clock: clock)
        store2.document.discoveryError = "full_scan:http_500"
        store2.save()
        transport.dashboardResult = .ok(Self.steadyDashboard())
        transport.onScanChanges = { _ in throw PhotosLibraryTransportError.httpStatus(423) }
        await e2.libraryChanged()
        XCTAssertEqual(e2.document.discoveryError, "full_scan:http_500")
        XCTAssertEqual(e2.document.changeToken, Data([1]))

        // .cancelled is a silent abort (neither records nor clears errors, nor advances token).
        media.changesResult = .cancelled
        await e2.libraryChanged()
        XCTAssertEqual(e2.document.discoveryError, "full_scan:http_500")
        XCTAssertEqual(e2.document.changeToken, Data([1]))
    }

    func testAbortedRecoveryScanDoesNotClearOnEmptyDeltaAndPreservesFinish200AndPairingEpoch() async {
        let clock = ClockBox()
        let media = StubMedia()
        media.rows = [Self.makeRow(id: "r1")]
        media.changesResult = .expired(reason: ScreenshotsChangeExpiryReason.tokenExpired.rawValue)
        let transport = StubTransport()
        transport.onScanBatch = { _ in throw PhotosLibraryTransportError.httpStatus(400) }
        let (engine, _, _) = self.makeEngine(media: media, transport: transport, clock: clock)

        await engine.libraryChanged()
        XCTAssertTrue(engine.document.pendingRecoveryScan)
        XCTAssertEqual(engine.document.discoveryError, "full_scan:http_400")

        // Subsequent empty delta while journal scan is unfinished must NOT clear error or show steady.
        media.changesResult = .delta(addedOrUpdated: [], removedIDs: [], token: Data([9]))
        transport.dashboardResult = .ok(Self.steadyDashboard(state: "setting_up", substate: "scanning"))
        await engine.libraryChanged()
        XCTAssertNotNil(engine.document.discoveryError)
        XCTAssertNotEqual(engine.viewState().pageSubline, PhotosVocabulary.steadyAll)

        // Generation bump between final batch and scan/finish throws into catch when scanStartedOnJournal == true.
        clock.advance(by: 301)
        transport.onScanBatch = { _ in
            await MainActor.run { engine.setForegroundActive(false) }
        }
        await engine.libraryChanged()
        XCTAssertEqual(engine.document.discoveryError, "full_scan:interrupted")
        XCTAssertTrue(engine.document.pendingRecoveryScan)
        XCTAssertEqual(engine.document.fullRescanFailureCount, 2)

        // HTTP 200 on postScanFinish still commits even when scene switches to background mid-finish.
        engine.setForegroundActive(true)
        clock.advance(by: 901)
        let finishGate = AsyncGate()
        transport.onScanBatch = nil
        transport.onScanFinish = { _ in await finishGate.arrive() }
        let finishTask = Task { await engine.libraryChanged() }
        await finishGate.waitUntilArrived()
        engine.setForegroundActive(false)
        finishGate.release()
        await finishTask.value
        XCTAssertFalse(engine.document.pendingRecoveryScan)
        XCTAssertNil(engine.document.discoveryError)
        XCTAssertEqual(engine.document.changeToken, Data([10]))
        XCTAssertEqual(engine.document.lastFullScanAt, clock.now)

        // Late HTTP 200 postScanFinish after restartFirstSetup() + re-enable is rejected by pairingEpoch.
        engine.setForegroundActive(true)
        clock.advance(by: 1_801)
        media.changesResult = .expired(reason: ScreenshotsChangeExpiryReason.tokenExpired.rawValue)
        media.scanToken = Data([99])
        let epochGate = AsyncGate()
        transport.onScanFinish = { _ in await epochGate.arrive() }
        let oldTask = Task { await engine.libraryChanged() }
        await epochGate.waitUntilArrived()
        engine.restartFirstSetup()
        epochGate.release()
        await oldTask.value
        XCTAssertFalse(engine.document.enabled)
        XCTAssertNil(engine.document.changeToken)
        XCTAssertNil(engine.document.discoveryError)
    }

    // AC7: Transient retries on postScanStart and postScanBatch (including .unpaired while isPaired() == true).
    func testScanStartAndBatchRetryOnTransientAndDisconnectedButNotNonTransient() async {
        let media = StubMedia()
        media.rows = [Self.makeRow(id: "b1")]
        media.changesResult = .expired(reason: ScreenshotsChangeExpiryReason.tokenExpired.rawValue)
        let transport = StubTransport()
        let startAttempts = OSAllocatedUnfairLock(initialState: 0)
        transport.onScanStart = { _ in
            let n = startAttempts.withLock { v -> Int in v += 1; return v }
            if n == 1 { throw PhotosLibraryTransportError.unpaired }
        }
        let batchAttempts = OSAllocatedUnfairLock(initialState: 0)
        transport.onScanBatch = { _ in
            let n = batchAttempts.withLock { v -> Int in v += 1; return v }
            if n == 1 { throw URLError(.networkConnectionLost) }
            if n == 2 { throw PhotosLibraryTransportError.unpaired }
        }
        let (engine, _, _) = self.makeEngine(media: media, transport: transport)
        await engine.libraryChanged()

        XCTAssertEqual(media.scanCallCount, 1, "must not re-read PhotoKit when retrying scan/start")
        XCTAssertEqual(transport.scanStarts.count, 2)
        XCTAssertEqual(Set(transport.scanStarts.compactMap(\.scanID)).count, 1)
        XCTAssertEqual(transport.scanBatches.count, 3)
        XCTAssertEqual(Set(transport.scanBatches.compactMap(\.scanID)).count, 1)
        XCTAssertEqual(transport.scanFinishes.count, 1)
        XCTAssertNil(engine.document.discoveryError)

        // Non-transient 423 on scan/start stops immediately and applies cooldown so 40k read does not loop.
        let clock = ClockBox()
        let m2 = StubMedia()
        m2.rows = [Self.makeRow(id: "b2")]
        m2.changesResult = .expired(reason: ScreenshotsChangeExpiryReason.tokenExpired.rawValue)
        let t2 = StubTransport()
        t2.onScanStart = { _ in throw PhotosLibraryTransportError.httpStatus(423) }
        let (e2, _, _) = self.makeEngine(media: m2, transport: t2, clock: clock)
        await e2.libraryChanged()
        XCTAssertEqual(t2.scanStarts.count, 1, "423 must not be retried per-request")
        XCTAssertNotNil(e2.document.nextFullRescanAllowedAt, "post-enumeration 423 applies cooldown")
        XCTAssertFalse(e2.document.pendingRecoveryScan, "did not start a scan on journal")
        XCTAssertEqual(e2.document.discoveryError, "full_scan:http_423")

        // When actually unpaired, .unpaired does not retry.
        let m3 = StubMedia()
        m3.rows = [Self.makeRow(id: "b3")]
        m3.changesResult = .expired(reason: ScreenshotsChangeExpiryReason.tokenExpired.rawValue)
        let t3 = StubTransport()
        let paired = OSAllocatedUnfairLock(initialState: true)
        t3.onScanBatch = { _ in
            paired.withLock { $0 = false }
            throw PhotosLibraryTransportError.unpaired
        }
        let (e3, _, _) = self.makeEngine(media: m3, transport: t3)
        e3.isPaired = { paired.withLock { $0 } }
        await e3.libraryChanged()
        XCTAssertEqual(t3.scanBatches.count, 1)
    }

    // AC8: Single backoff (no 5->20 double bump), healthy delta + failed wanted keeps retry, and stale-generation / cancelled-caller coalescing runs pass 2 immediately.
    func testSingleBackoffAndStaleGenerationAndCancelledCallerRecovery() async {
        let media = StubMedia()
        media.changesResult = .delta(addedOrUpdated: [Self.makeRow(id: "p1")], removedIDs: [], token: Data([2]))
        let transport = StubTransport()
        transport.onScanChanges = { _ in throw URLError(.networkConnectionLost) }
        let (engine, _, _) = self.makeEngine(media: media, transport: transport)

        await engine.libraryChanged()
        XCTAssertEqual(engine.lastScheduledDelay, .seconds(5))
        XCTAssertEqual(engine.retrySeconds, 10, "retrySeconds must increment once (5 -> 10), not twice")

        // Reverse combo: healthy empty delta + failed wanted keeps short retry and does not reset retrySeconds.
        media.changesResult = .delta(addedOrUpdated: [], removedIDs: [], token: Data([2]))
        transport.onScanChanges = nil
        transport.wantedError = URLError(.timedOut)
        await engine.libraryChanged()
        XCTAssertEqual(engine.lastScheduledDelay, .seconds(10))
        XCTAssertEqual(engine.retrySeconds, 20)

        // Stale-generation race + cancelled caller task (SwiftUI .task pop): Pass 2 executes immediately on release.
        let pass1Gate = AsyncGate()
        let callIdx = OSAllocatedUnfairLock(initialState: 0)
        let m2 = StubMedia()
        m2.changesHandler = { _ in
            let n = callIdx.withLock { v -> Int in v += 1; return v }
            if n == 1 {
                await pass1Gate.arrive()
                return .delta(addedOrUpdated: [], removedIDs: [], token: Data([1]))
            }
            return .delta(addedOrUpdated: [Self.makeRow(id: "after-bounce")], removedIDs: [], token: Data([5]))
        }
        let t2 = StubTransport()
        let (e2, _, _) = self.makeEngine(media: m2, transport: t2)

        let caller1 = Task { await e2.foreground() }
        await pass1Gate.waitUntilArrived()
        e2.setForegroundActive(false)
        e2.setForegroundActive(true)
        caller1.cancel()
        await caller1.value
        await e2.foreground() // coalesces onto running loop
        pass1Gate.release()

        let deadline = ContinuousClock.now + .seconds(2)
        while t2.scanChanges.isEmpty && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(t2.scanChanges.first?.addedOrUpdated.map(\.id), ["after-bounce"])
        XCTAssertEqual(e2.document.changeToken, Data([5]))

        // Same stale-generation race directly on libraryChanged() (without foregroundLoopTask wrapping it).
        let libGate = AsyncGate()
        let libIdx = OSAllocatedUnfairLock(initialState: 0)
        let m3 = StubMedia()
        m3.changesHandler = { _ in
            let n = libIdx.withLock { v -> Int in v += 1; return v }
            if n == 1 {
                await libGate.arrive()
                return .delta(addedOrUpdated: [], removedIDs: [], token: Data([1]))
            }
            return .delta(addedOrUpdated: [Self.makeRow(id: "after-lib-bounce")], removedIDs: [], token: Data([6]))
        }
        let t3 = StubTransport()
        let (e3, _, _) = self.makeEngine(media: m3, transport: t3)
        let libCaller1 = Task { await e3.libraryChanged() }
        await libGate.waitUntilArrived()
        e3.setForegroundActive(false)
        e3.setForegroundActive(true)
        await e3.libraryChanged() // sets hasPendingLibraryChange = true on running changeLoopTask
        libGate.release()
        await libCaller1.value
        XCTAssertEqual(t3.scanChanges.first?.addedOrUpdated.map(\.id), ["after-lib-bounce"])
        XCTAssertEqual(e3.document.changeToken, Data([6]))
    }

    // AC9: backgroundRefresh awaits unwinding foreground(), propagates cancellation inline, serializes concurrent grants, and defers large-library BGAppRefreshTask rescans.
    func testBackgroundGrantAwaitsUnwindPropagatesCancellationAndDefersLargeRescan() async {
        let fgGate = AsyncGate()
        let callNum = OSAllocatedUnfairLock(initialState: 0)
        let media = StubMedia()
        media.changesHandler = { _ in
            let n = callNum.withLock { v -> Int in v += 1; return v }
            if n == 1 {
                await fgGate.arrive()
                return .delta(addedOrUpdated: [], removedIDs: [], token: Data([1]))
            }
            return .delta(addedOrUpdated: [Self.makeRow(id: "bg-photo")], removedIDs: [], token: Data([7]))
        }
        let transport = StubTransport()
        let (engine, _, _) = self.makeEngine(media: media, transport: transport)

        let fg = Task { await engine.foreground() }
        await fgGate.waitUntilArrived()
        engine.setForegroundActive(false)

        let g1 = Task { await engine.backgroundRefresh(allowLargeRescan: false) }
        let g2 = Task { await engine.backgroundRefresh(allowLargeRescan: false) }
        await Task.yield()
        fgGate.release()
        _ = await (fg.value, g1.value, g2.value)

        XCTAssertEqual(engine.grantPasses, 1, "concurrent overlapping grants must serialize to one run")
        XCTAssertEqual(transport.scanChanges.first?.addedOrUpdated.map(\.id), ["bg-photo"])

        // Cancellation of backgroundRefresh propagates inline into fetchMetadataChanges (never escapes to unstructured task).
        let cancelMedia = StubMedia()
        let startedCancelGate = AsyncGate()
        cancelMedia.changesHandler = { _ in
            await startedCancelGate.arrive()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return .cancelled
        }
        let (cancelEngine, _, _) = self.makeEngine(media: cancelMedia, transport: StubTransport())
        cancelEngine.setForegroundActive(false)
        let bgTask = Task { await cancelEngine.backgroundRefresh() }
        await startedCancelGate.waitUntilArrived()
        startedCancelGate.release()
        bgTask.cancel()
        let bgOk = await bgTask.value
        XCTAssertFalse(bgOk)
        XCTAssertTrue(cancelMedia.fetchChangesSawCancellation)

        // Large-library BGAppRefreshTask defers .expired recovery scan and persists pendingRecoveryScan without cooldown.
        let largeMedia = StubMedia()
        largeMedia.rows = [Self.makeRow(id: "x")]
        largeMedia.changesResult = .expired(reason: ScreenshotsChangeExpiryReason.detailsUnavailable.rawValue)
        let largeTransport = StubTransport()
        largeTransport.dashboardResult = .ok(Self.steadyDashboard(itemsTotal: 40_000))
        let (largeEngine, _, storeURL) = self.makeEngine(media: largeMedia, transport: largeTransport, itemsTotal: 40_000)
        largeEngine.setForegroundActive(false)
        _ = await largeEngine.backgroundRefresh(allowLargeRescan: false)

        XCTAssertEqual(largeTransport.scanStarts.count, 0)
        XCTAssertNil(largeEngine.document.nextFullRescanAllowedAt)
        XCTAssertTrue(largeEngine.document.pendingRecoveryScan)
        XCTAssertTrue(largeEngine.needsRecoveryScan)
        let reloaded = PhotosLibraryStore(fileURL: storeURL)
        XCTAssertTrue(reloaded.document.pendingRecoveryScan)

        // BGProcessingTask (allowLargeRescan: true) runs the deferred recovery scan.
        _ = await largeEngine.backgroundRefresh(allowLargeRescan: true)
        XCTAssertEqual(largeTransport.scanStarts.count, 1)
    }

    // AC10: Foreground outbox capability .unknown uses short retry backoff (not 60s).
    func testOutboxUnknownCapabilitySchedulesShortRetry() async {
        let outbox = StubOutbox()
        outbox.capability = .unknown
        let (engine, _, _) = self.makeEngine(outbox: outbox)
        await engine.libraryChanged()
        XCTAssertEqual(engine.lastScheduledDelay, .seconds(5))
    }

    // AC11: Populated syncDiagnostics and emitted DiagnosticLog events carry every required key and survive DiagnosticLog.redact intact.
    func testSyncDiagnosticsAndEventsAreCompleteAndRedactionSafe() async {
        let clock = ClockBox()
        let events = OSAllocatedUnfairLock<[(PhotosDiagnosticSeverity, String, String?)]>(initialState: [])
        let media = StubMedia()
        media.rows = [Self.makeRow(id: "d1")]
        media.changesResult = .delta(addedOrUpdated: [Self.makeRow(id: "d1")], removedIDs: [], token: Data([2]))
        let transport = StubTransport()
        let (engine, store, _) = self.makeEngine(media: media, transport: transport, clock: clock, events: events)

        await engine.foreground()
        for err in ["photokit:PHPhotosErrorDomain:3301", "scan_changes:http_413", "full_scan:disconnected", "full_scan:url_-1005", "deferred:expired_3105"] {
            store.document.lastFullScanAt = clock.now
            store.document.nextFullRescanAllowedAt = clock.now.addingTimeInterval(300)
            store.document.discoveryError = err
            store.save()
            let line = try! XCTUnwrap(engine.syncDiagnostics)
            XCTAssertTrue(line.contains("cursor=present"))
            XCTAssertTrue(line.contains("lastChangeCheck="))
            XCTAssertTrue(line.contains("lastChangeSent="))
            XCTAssertTrue(line.contains("lastFullScan="))
            XCTAssertTrue(line.contains("rescanAfter="))
            XCTAssertTrue(line.contains("pendingRescan="))
            XCTAssertTrue(line.contains("failures="))
            XCTAssertTrue(line.contains("error=\(err)"))
            XCTAssertEqual(DiagnosticLog.redact(line), line, "syncDiagnostics must never trip DiagnosticLog.redact")
        }
        for (_, message, detail) in events.withLock({ $0 }) {
            XCTAssertEqual(DiagnosticLog.redact(message), message)
            if let detail {
                XCTAssertEqual(DiagnosticLog.redact(detail), detail)
            }
        }
    }

    // AC12: Two-tier Option B UI states, branch 5/6/7/8/8a precedence, clear on 404/notListed/off, and build-171/180 backward-compatible decoding.
    func testTwoTierViewStatePrecedenceAndClearPathsAndLegacyDecode() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_796_600_000)
        var doc = PhotosLibraryDocument(everEnabled: true, enabled: true, scanComplete: true, changeToken: Data([1]))
        doc.discoveryError = "scan_changes:url_-1005"
        doc.discoveryErrorSince = baseNow
        doc.discoveryFailureCount = 1

        // Below escalation: calm .active, toggle stays on, the home tile keeps its steady line, and the page
        // still never says "up to date". Source.attention == nil.
        let transient = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: doc,
            isScanning: false, scanChecked: 2, scanTotal: 2,
            journal: Self.steadyDashboard(), lastPromptResult: nil, now: baseNow
        )
        XCTAssertEqual(transient.sourceState, .active)
        XCTAssertEqual(transient.tileControl, .toggle)
        XCTAssertEqual(transient.tileSubtext, PhotosVocabulary.tileSteady)
        XCTAssertEqual(transient.pageSubline, PhotosVocabulary.checkRetryingLine)
        XCTAssertNotEqual(transient.pageSubline, PhotosVocabulary.steadyAll)
        XCTAssertNotEqual(transient.pageSubline, PhotosVocabulary.steadyCanWiden)
        XCTAssertEqual(transient.primaryAction, .none)

        // Persistent via count >= 3: .needsAttention, tileControl == .none, .checkNow action.
        doc.discoveryFailureCount = 3
        let persistent = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: doc,
            isScanning: false, scanChecked: 2, scanTotal: 2,
            journal: Self.steadyDashboard(), lastPromptResult: nil, now: baseNow
        )
        XCTAssertEqual(persistent.sourceState, .needsAttention)
        XCTAssertEqual(persistent.tileControl, .none)
        XCTAssertEqual(persistent.tileSubtext, PhotosVocabulary.checkFailedTile)
        XCTAssertEqual(persistent.pageReason, PhotosVocabulary.checkFailedReason)
        XCTAssertEqual(persistent.primaryAction, .checkNow)

        // Persistent once checks have kept failing for 24h, even when count == 1: the span runs from the
        // first failure to the latest one, so elapsed time alone with no failed check does not escalate.
        let clock = ClockBox()
        clock.now = baseNow
        let (ageEngine, ageStore, _) = self.makeEngine(clock: clock)
        ageStore.document.discoveryError = "scan_changes:url_-1005"
        ageStore.document.discoveryErrorSince = baseNow
        ageStore.document.discoveryFailureCount = 1
        ageStore.save()
        await ageEngine.refreshJournalState()
        XCTAssertEqual(makePhotosSource(ageEngine).attention, nil)
        clock.advance(by: 86_401)
        XCTAssertEqual(ageEngine.viewState().sourceState, .active)
        ageStore.document.discoveryErrorLastAt = baseNow.addingTimeInterval(86_401)
        ageStore.save()
        await ageEngine.refreshJournalState()
        XCTAssertEqual(ageEngine.viewState().sourceState, .needsAttention)
        XCTAssertNotNil(makePhotosSource(ageEngine).attention)

        // Simultaneous bringing_in (pendingAnalysis > 0) keeps progress subline and surfaces pageReason.
        let bringingJournal = Self.steadyDashboard(substate: "bringing_in", chosen: 10, arrived: 8, waiting: 0, pendingAnalysis: 2)
        let bringingPersistent = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: doc,
            isScanning: false, scanChecked: 10, scanTotal: 10,
            journal: bringingJournal, lastPromptResult: nil, now: baseNow
        )
        XCTAssertEqual(bringingPersistent.sourceState, .needsAttention)
        XCTAssertEqual(bringingPersistent.tileControl, .none)
        XCTAssertNotNil(bringingPersistent.pageSubline)
        XCTAssertEqual(bringingPersistent.pageReason, PhotosVocabulary.checkFailedReason)
        XCTAssertEqual(bringingPersistent.primaryAction, .checkNow)

        // Branch 5 (!scanComplete && !isScanning && error): no dead pause/toggle, initial-scan copy; paused still wins.
        var initialDoc = doc
        initialDoc.scanComplete = false
        let initialFail = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: initialDoc,
            isScanning: false, scanChecked: 0, scanTotal: 10,
            journal: nil, lastPromptResult: nil, now: baseNow
        )
        XCTAssertEqual(initialFail.sourceState, .needsAttention)
        XCTAssertEqual(initialFail.tileControl, .none)
        XCTAssertFalse(initialFail.showsPauseResume)
        XCTAssertEqual(initialFail.tileSubtext, PhotosVocabulary.scanFailedTile)

        initialDoc.paused = true
        let initialPaused = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: initialDoc,
            isScanning: false, scanChecked: 0, scanTotal: 10,
            journal: nil, lastPromptResult: nil, now: baseNow
        )
        XCTAssertEqual(initialPaused.sourceState, .paused)

        // Branch 6: aborted recovery scan before range choice does NOT show .chooseInJournal.
        var preChoiceDoc = doc
        preChoiceDoc.pendingRecoveryScan = true
        let preChoice = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: preChoiceDoc,
            isScanning: false, scanChecked: 2, scanTotal: 2,
            journal: Self.steadyDashboard(state: "setting_up", substate: "scanning", range: nil),
            lastPromptResult: nil, now: baseNow
        )
        XCTAssertNotEqual(preChoice.primaryAction, .chooseInJournal)
        XCTAssertEqual(preChoice.sourceState, .needsAttention)
        XCTAssertEqual(preChoice.tileSubtext, PhotosVocabulary.scanFailedTile)
        XCTAssertFalse(preChoice.showsPauseResume)

        // Post-choice pendingRecoveryScan keeps pause button visible and uses new-photos copy.
        let postChoice = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: preChoiceDoc,
            isScanning: false, scanChecked: 2, scanTotal: 2,
            journal: Self.steadyDashboard(state: "on", substate: "steady", range: "all"),
            lastPromptResult: nil, now: baseNow
        )
        XCTAssertEqual(postChoice.sourceState, .needsAttention)
        XCTAssertEqual(postChoice.tileSubtext, PhotosVocabulary.checkFailedTile)
        XCTAssertTrue(postChoice.showsPauseResume)

        // reportDeviceStatus inline 404 and refreshCapability .notListed both clear discoveryError.
        let statusTransport = StubTransport()
        statusTransport.statusError = PhotosLibraryTransportError.httpStatus(404)
        let (e404, s404, _) = self.makeEngine(transport: statusTransport)
        s404.document.discoveryError = "full_scan:http_500"
        s404.document.pendingRecoveryScan = true
        s404.save()
        await e404.foreground()
        XCTAssertNil(e404.document.discoveryError)
        XCTAssertFalse(e404.document.pendingRecoveryScan)

        let capTransport = StubTransport()
        capTransport.capabilityListed = false
        let (eCap, sCap, _) = self.makeEngine(transport: capTransport)
        sCap.document.discoveryError = "full_scan:http_500"
        sCap.document.nextFullRescanAllowedAt = baseNow.addingTimeInterval(300)
        sCap.save()
        _ = await eCap.refreshCapability()
        XCTAssertNil(eCap.document.discoveryError)
        XCTAssertNil(eCap.document.nextFullRescanAllowedAt)

        // Backward-compatible decode: build-171 minimal JSON (omitting optional nil keys, pendingJournalPause, lastDashboard, and all new keys).
        let legacy171 = """
        {"schema":1,"everEnabled":true,"enabled":true,"paused":false,"scanComplete":true,"itemsChecked":39912,"itemsTotal":39912,"sentCount":120,"icloudWaitingCount":0,"changeToken":"AQID"}
        """
        let u171 = self.tempStoreURL()
        try FileManager.default.createDirectory(at: u171.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(legacy171.utf8).write(to: u171)
        let loaded171 = PhotosLibraryStore(fileURL: u171)
        XCTAssertTrue(loaded171.document.enabled)
        XCTAssertEqual(loaded171.document.itemsTotal, 39_912)
        XCTAssertEqual(loaded171.document.changeToken, Data([1, 2, 3]))
        XCTAssertNil(loaded171.document.discoveryError)
        XCTAssertFalse(loaded171.document.pendingRecoveryScan)
        XCTAssertEqual(loaded171.document.discoveryFailureCount, 0)
        XCTAssertEqual(loaded171.document.consecutiveChangeReadFailures, 0)
        XCTAssertEqual(loaded171.document.fullRescanFailureCount, 0)

        // Build-180 JSON with nil optional fields omitted and pendingJournalPause present.
        let legacy180 = """
        {"schema":1,"everEnabled":true,"enabled":true,"paused":false,"pendingJournalPause":false,"scanComplete":true,"itemsChecked":2,"itemsTotal":2,"sentCount":2,"icloudWaitingCount":0}
        """
        let u180 = self.tempStoreURL()
        try FileManager.default.createDirectory(at: u180.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(legacy180.utf8).write(to: u180)
        let loaded180 = PhotosLibraryStore(fileURL: u180)
        XCTAssertTrue(loaded180.document.enabled)
        XCTAssertNil(loaded180.document.changeToken)
        XCTAssertEqual(loaded180.document.pendingJournalPause, false)
        XCTAssertNil(loaded180.document.discoveryError)
        XCTAssertNil(loaded180.document.peerDeferralUntil)
    }

    func testSourceTypeOptionSetWireEncodingAndClientFailureClassification() throws {
        XCTAssertEqual(ScreenshotsPhotoKit.wireSourceType([]), nil)
        XCTAssertEqual(ScreenshotsPhotoKit.wireSourceType(.typeUserLibrary), "user_library")
        XCTAssertEqual(ScreenshotsPhotoKit.wireSourceType(.typeiTunesSynced), "itunes_synced")
        XCTAssertEqual(ScreenshotsPhotoKit.wireSourceType(.typeCloudShared), "cloud_shared")
        XCTAssertEqual(
            ScreenshotsPhotoKit.wireSourceType([.typeUserLibrary, .typeCloudShared]),
            "cloud_shared"
        )
        XCTAssertEqual(
            ScreenshotsPhotoKit.wireSourceType([.typeUserLibrary, .typeiTunesSynced]),
            "itunes_synced"
        )

        let row = PhotosScanAssetRow(
            id: "a1",
            cloudId: "c1",
            capturedAt: "2026-12-07T12:00:00.000Z",
            modifiedAt: nil,
            mediaType: "photo",
            width: 100,
            height: 100,
            duration: nil,
            favorite: false,
            hidden: false,
            edited: false,
            screenshot: false,
            livePhoto: false,
            panorama: false,
            hdr: false,
            depth: false,
            burstIdentifier: nil,
            representsBurst: false,
            burstSelection: 0,
            sourceType: "itunes_synced",
            location: nil,
            albums: [],
            extended: nil
        )
        let rowJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]
        XCTAssertEqual(rowJSON?["sourceType"] as? String, "itunes_synced")

        let startPayload = PhotosScanStartPayload(
            scanID: nil,
            activate: true,
            deviceName: "Pad",
            deviceKind: "ipad",
            accessState: "authorized",
            totalItems: 1,
            smartAlbums: [],
            clientOSMajor: 26,
            clientPlatform: "ipados"
        )
        let startJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(startPayload)) as? [String: Any]
        XCTAssertEqual(startJSON?["client_os_major"] as? Int, 26)
        XCTAssertEqual(startJSON?["client_platform"] as? String, "ipados")

        let changesPayload = PhotosScanChangesPayload(
            addedOrUpdated: [row],
            removedIDs: [],
            smartAlbums: nil,
            accessState: "authorized",
            icloudWaitingCount: 0,
            clientOSMajor: 26,
            clientPlatform: "ios"
        )
        let changesJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(changesPayload)) as? [String: Any]
        XCTAssertEqual(changesJSON?["client_os_major"] as? Int, 26)
        XCTAssertEqual(changesJSON?["client_platform"] as? String, "ios")

        XCTAssertEqual(
            AuthenticatedPhotosLibraryClient.classifyHTTPFailure(
                statusCode: 422,
                data: Data(#"{"reason_code":"photos_higher_fidelity_peer_active"}"#.utf8)
            ),
            .higherFidelityPeerActive
        )
        XCTAssertEqual(
            AuthenticatedPhotosLibraryClient.classifyHTTPFailure(
                statusCode: 422,
                data: Data(#"{"reason_code":"smart_album_contract_failed"}"#.utf8)
            ),
            .httpStatus(422)
        )
        XCTAssertEqual(
            AuthenticatedPhotosLibraryClient.classifyHTTPFailure(
                statusCode: 409,
                data: Data(#"{"reason_code":"photos_higher_fidelity_peer_active"}"#.utf8)
            ),
            .httpStatus(409)
        )
    }

    func testHigherFidelityPeerDeferralStaysActivePollsWantedAndAvoidsErrorChurn() async {
        // Initial scan (!scanComplete) against active journal ("on"): stays green, polls wanted, skips tick-2 enumeration.
        let clock = ClockBox()
        let events = OSAllocatedUnfairLock<[(PhotosDiagnosticSeverity, String, String?)]>(initialState: [])
        let media = StubMedia()
        media.rows = [Self.makeRow(id: "p1")]
        let transport = StubTransport()
        transport.dashboardResult = .ok(Self.steadyDashboard(state: "on", substate: "steady"))
        transport.onScanStart = { _ in throw PhotosLibraryTransportError.higherFidelityPeerActive }
        let (engine, store, _) = self.makeEngine(
            media: media,
            transport: transport,
            clock: clock,
            scanComplete: false,
            itemsTotal: 0,
            token: nil,
            events: events
        )
        // Pre-seed stale pre-update discovery error state (e.g. upgraded companion that previously hit http_422).
        store.document.discoveryError = "full_scan:http_422"
        store.document.discoveryErrorSince = clock.now.addingTimeInterval(-3600)
        store.document.discoveryFailureCount = 4
        store.document.pendingRecoveryScan = true
        store.save()

        await engine.libraryChanged()
        XCTAssertEqual(media.scanCallCount, 1)
        XCTAssertEqual(transport.scanStarts.count, 1)
        XCTAssertEqual(transport.scanStarts[0].clientPlatform, "ios")
        XCTAssertNotNil(transport.scanStarts[0].clientOSMajor)
        XCTAssertNil(engine.document.discoveryError)
        XCTAssertNil(engine.document.discoveryErrorSince)
        XCTAssertEqual(engine.document.discoveryFailureCount, 0)
        XCTAssertNil(engine.document.nextFullRescanAllowedAt)
        XCTAssertNil(engine.lastError)
        XCTAssertFalse(engine.document.pendingRecoveryScan)
        XCTAssertNotNil(engine.document.peerDeferralUntil)
        XCTAssertFalse(engine.needsRecoveryScan, "deferred companion must not request background rescan backlog")
        XCTAssertNil(engine.nextProcessingEarliestDate)
        XCTAssertEqual(engine.viewState().sourceState, .active)
        XCTAssertEqual(transport.fetchWantedCallCount, 1)
        XCTAssertEqual(engine.lastScheduledDelay, .seconds(60))
        let recordedEvents = events.withLock { $0 }
        XCTAssertTrue(recordedEvents.allSatisfy { $0.0 != .error })

        // Tick 2 inside the deferral window (60s later): skips PhotoKit enumeration, keeps green .active, still polls wanted.
        clock.advance(by: 60)
        await engine.libraryChanged()
        XCTAssertEqual(media.scanCallCount, 1, "must skip PhotoKit walk while peerDeferralUntil is active")
        XCTAssertNil(engine.document.discoveryError)
        XCTAssertFalse(engine.document.pendingRecoveryScan)
        XCTAssertEqual(engine.viewState().sourceState, .active)
        XCTAssertEqual(transport.fetchWantedCallCount, 2)

        // checkNow() clears peerDeferralUntil and retries.
        transport.onScanStart = nil
        await engine.checkNow()
        XCTAssertEqual(media.scanCallCount, 2)
        XCTAssertTrue(engine.document.scanComplete)
        XCTAssertNil(engine.document.peerDeferralUntil)

        // Incremental scan/changes deferral (scanComplete == true): preserves changeToken, no error, no 5s spin, skips tick-2 fetchChanges.
        let chEvents = OSAllocatedUnfairLock<[(PhotosDiagnosticSeverity, String, String?)]>(initialState: [])
        let chMedia = StubMedia()
        chMedia.changesResult = .delta(addedOrUpdated: [Self.makeRow(id: "d1")], removedIDs: [], token: Data([9]))
        let chTransport = StubTransport()
        chTransport.onScanChanges = { _ in throw PhotosLibraryTransportError.higherFidelityPeerActive }
        let (chEngine, _, _) = self.makeEngine(
            media: chMedia,
            transport: chTransport,
            clock: clock,
            scanComplete: true,
            token: Data([1]),
            events: chEvents
        )

        await chEngine.libraryChanged()
        XCTAssertEqual(chMedia.fetchChangesCallCount, 1)
        XCTAssertEqual(chEngine.document.changeToken, Data([1]), "changeToken must not advance on deferral")
        XCTAssertNil(chEngine.document.discoveryError)
        XCTAssertNil(chEngine.lastError)
        XCTAssertNotNil(chEngine.document.peerDeferralUntil)
        XCTAssertEqual(chEngine.lastScheduledDelay, .seconds(60))
        XCTAssertEqual(chTransport.fetchWantedCallCount, 1)
        let recordedChEvents = chEvents.withLock { $0 }
        XCTAssertTrue(recordedChEvents.allSatisfy { $0.0 != .error })

        clock.advance(by: 60)
        await chEngine.libraryChanged()
        XCTAssertEqual(chMedia.fetchChangesCallCount, 1, "must skip PhotoKit change read while deferred")
        XCTAssertEqual(chTransport.fetchWantedCallCount, 2)

        // Turning off Photos on journal clears peerDeferralUntil.
        chTransport.dashboardResult = .ok(Self.steadyDashboard(state: "off", substate: "off", range: nil))
        _ = await chEngine.refreshJournalState()
        XCTAssertNil(chEngine.document.peerDeferralUntil)

        // restartFirstSetup() also clears peerDeferralUntil.
        let (rEngine, rStore, _) = self.makeEngine(clock: clock, scanComplete: false)
        rStore.document.peerDeferralUntil = clock.now.addingTimeInterval(600)
        rStore.save()
        rEngine.restartFirstSetup()
        XCTAssertNil(rEngine.document.peerDeferralUntil)
    }
}
