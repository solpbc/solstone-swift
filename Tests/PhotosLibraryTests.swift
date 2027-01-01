// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Photos
import SolstonePhotosCore
import UIKit
import XCTest
@testable import solstone_swift

@MainActor
final class PhotosLibraryTests: XCTestCase {
    nonisolated final class FakeMedia: PhotosLibraryMediaAccess, @unchecked Sendable {
        private let lock = NSLock()
        var accessState: ScreenshotsAccess = .full
        var smartAlbums: [PhotosSmartAlbumEntry] = [
            PhotosSmartAlbumEntry(id: "sa-cbm", subtype: 1_000_000_220, title: "Captured by Me", count: 2),
            PhotosSmartAlbumEntry(id: "sa-saved", subtype: 1_000_000_218, title: "Recently Saved", count: 0),
        ]
        var rows: [PhotosScanAssetRow] = []
        var exportResults: [String: PhotosCopyExportResult] = [:]
        var exportCalls: [(id: String, maxEdge: Int, allowNetwork: Bool)] = []
        var changesResult: PhotosMetadataChanges = .delta(addedOrUpdated: [], removedIDs: [], token: Data([2]))
        var observing = false
        var changeListeners: [@Sendable () -> Void] = []

        func photosAccess() -> ScreenshotsAccess { self.lock.withLock { self.accessState } }
        func requestPhotosAccess() async -> ScreenshotsAccess { self.lock.withLock { self.accessState } }
        func fetchSmartAlbumCatalog() async throws -> [PhotosSmartAlbumEntry] { self.lock.withLock { self.smartAlbums } }
        func currentPhotosChangeToken() async -> Data? { Data([1]) }

        func scanAllVisibleMetadata(
            batchSize: Int,
            onBatch: @escaping @concurrent @Sendable (Int, [PhotosScanAssetRow], Int) async throws -> Void
        ) async throws -> PhotosFullScanSummary {
            let currentRows = self.lock.withLock { self.rows }
            let step = max(1, batchSize)
            var idx = 0
            var offset = 0
            var earliest: String?
            for r in currentRows {
                if let cap = r.capturedAt, earliest == nil || cap < earliest! {
                    earliest = cap
                }
            }
            while offset < currentRows.count {
                let end = min(offset + step, currentRows.count)
                try await onBatch(idx, Array(currentRows[offset..<end]), end)
                idx += 1
                offset = end
            }
            return PhotosFullScanSummary(totalItems: currentRows.count, earliestItemAt: earliest, changeToken: Data([1]))
        }

        func fetchMetadataChanges(since token: Data?) async -> PhotosMetadataChanges {
            self.lock.withLock { self.changesResult }
        }

        func exportPhotoCopy(localIdentifier: String, cloudID: String?, maxEdge: Int, allowNetwork: Bool) async -> PhotosCopyExportResult {
            self.lock.withLock {
                self.exportCalls.append((localIdentifier, maxEdge, allowNetwork))
                return self.exportResults[localIdentifier] ?? .missingOnDevice
            }
        }

        func setPhotosLibraryObserving(_ on: Bool) {
            self.lock.withLock { self.observing = on }
        }

        func addPhotosLibraryOnChange(_ listener: @escaping @Sendable () -> Void) {
            self.lock.withLock { self.changeListeners.append(listener) }
        }
    }

    nonisolated final class FakeTransport: PhotosLibraryTransport, @unchecked Sendable {
        private let lock = NSLock()
        var capabilityListed: Bool? = true
        var scanStarts: [PhotosScanStartPayload] = []
        var scanBatches: [PhotosScanBatchPayload] = []
        var scanFinishes: [PhotosScanFinishPayload] = []
        var scanChanges: [PhotosScanChangesPayload] = []
        var statuses: [PhotosDeviceStatusPayload] = []
        var wantedQueue: [PhotosWantedResponse] = []
        var copyUploads: [PhotosCopyUploadPayload] = []
        var transientCopyFailures = 0
        var rejectsPauseChoice = false
        var pauseChoices: [Bool] = []

        func postPause() async throws {
            try self.lock.withLock {
                self.pauseChoices.append(true)
                if self.rejectsPauseChoice { throw URLError(.notConnectedToInternet) }
            }
        }

        func postResume() async throws {
            self.lock.withLock { self.pauseChoices.append(false) }
        }
        var copyReply: (@Sendable (PhotosCopyUploadPayload) async throws -> PhotosCopyReceipt)?
        var dashboardSummary: PhotosJournalDashboardSummary?
        var dashboardResultOverride: PhotosDashboardFetchResult?
        var statusError: (any Error)?
        var dashboardFetchCount = 0

        func checkCapability() async -> Bool? { self.lock.withLock { self.capabilityListed } }
        func fetchDashboardState() async -> PhotosJournalDashboardSummary? {
            self.lock.withLock {
                self.dashboardFetchCount += 1
                return self.dashboardSummary
            }
        }
        func fetchDashboardStateResult() async -> PhotosDashboardFetchResult {
            self.lock.withLock {
                self.dashboardFetchCount += 1
                if let override = self.dashboardResultOverride { return override }
                if let summary = self.dashboardSummary { return .ok(summary) }
                return .failed
            }
        }
        func postScanStart(_ payload: PhotosScanStartPayload) async throws {
            self.lock.withLock {
                self.scanStarts.append(payload)
                // Match real journal activation: `scan/start` with `activate: true` leaves `"off"`.
                if payload.activate,
                   case .ok(let current) = self.dashboardResultOverride,
                   current.state == "off"
                {
                    self.dashboardResultOverride = .ok(
                        PhotosJournalDashboardSummary(
                            state: "setting_up",
                            substate: "scanning",
                            attentionReason: nil,
                            choice: current.choice,
                            progress: current.progress,
                            scan: current.scan
                        )
                    )
                }
            }
        }
        func postScanBatch(_ payload: PhotosScanBatchPayload) async throws { self.lock.withLock { self.scanBatches.append(payload) } }
        var scanFinishError: (any Error)?
        func postScanFinish(_ payload: PhotosScanFinishPayload) async throws {
            let err: (any Error)? = self.lock.withLock {
                self.scanFinishes.append(payload)
                return self.scanFinishError
            }
            if let err { throw err }
        }
        func postScanChanges(_ payload: PhotosScanChangesPayload) async throws { self.lock.withLock { self.scanChanges.append(payload) } }
        func postStatus(_ payload: PhotosDeviceStatusPayload) async throws {
            let err: (any Error)? = self.lock.withLock {
                self.statuses.append(payload)
                return self.statusError
            }
            if let err { throw err }
        }

        func fetchWanted(limit: Int) async throws -> PhotosWantedResponse {
            self.lock.withLock {
                if self.wantedQueue.isEmpty {
                    return PhotosWantedResponse(paused: false, range: "all", wanted: [], remaining: 0)
                }
                return self.wantedQueue.removeFirst()
            }
        }

        func postCopy(_ payload: PhotosCopyUploadPayload) async throws -> PhotosCopyReceipt {
            try self.lock.withLock {
                if self.transientCopyFailures > 0 {
                    self.transientCopyFailures -= 1
                    throw URLError(.timedOut)
                }
                self.copyUploads.append(payload)
            }
            if let copyReply { return try await copyReply(payload) }
            switch payload.status {
            case "gone": return .gone
            case "icloud_waiting": return .icloudWaiting
            default: return .landed
            }
        }
    }

    private func makeRow(id: String, cloudID: String? = nil, capturedAt: String) -> PhotosScanAssetRow {
        PhotosScanAssetRow(
            id: id,
            cloudId: cloudID,
            capturedAt: capturedAt,
            modifiedAt: capturedAt,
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
            albums: [PhotosAlbumRef(id: "sa-cbm", kind: "smart", subtype: 1_000_000_220, title: "Captured by Me")],
            extended: nil
        )
    }

    private func tempStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("photos-library-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    func testScanMovesMetadataOnlyZeroPixelsAndWantedDelivers512pxAndGone() async {
        let media = FakeMedia()
        media.rows = [
            self.makeRow(id: "asset-1", cloudID: "cloud-1", capturedAt: "2026-11-19T12:00:00Z"),
            self.makeRow(id: "asset-2", cloudID: "cloud-2", capturedAt: "2026-11-19T12:15:00Z"),
        ]
        media.exportResults["asset-1"] = .jpeg(Data([0xFF, 0xD8, 0xFF, 0xD9]))
        media.exportResults["asset-2"] = .missingOnDevice

        let transport = FakeTransport()
        let store = PhotosLibraryStore(fileURL: self.tempStoreURL())
        let engine = PhotosLibraryEngine(
            media: media,
            store: store,
            transport: transport,
            deviceNameProvider: { "Test iPhone" }
        )
        engine.isPaired = { true }

        // 1. Metadata scan sends smart albums + rows and NEVER touches pixels!
        let scanned = await engine.enableAndScan()
        XCTAssertTrue(scanned)
        XCTAssertTrue(media.observing)
        XCTAssertEqual(media.exportCalls.count, 0)
        XCTAssertEqual(transport.scanStarts.count, 1)
        XCTAssertEqual(transport.scanBatches.count, 1)
        XCTAssertEqual(transport.scanBatches[0].rows.count, 2)
        XCTAssertEqual(transport.scanFinishes.count, 1)
        XCTAssertEqual(engine.document.itemsTotal, 2)
        XCTAssertTrue(engine.document.scanComplete)

        // 2. Wanted list pulls 512 px copy for asset-1 and reports "gone" for removed asset-2.
        transport.wantedQueue = [
            PhotosWantedResponse(
                paused: false,
                range: "all",
                wanted: [
                    PhotosWantedItem(assetID: "asset-1", cloudID: "cloud-1", maxEdge: 512, capturedAt: "2026-11-19T12:00:00Z", reasonKind: "keep"),
                    PhotosWantedItem(assetID: "asset-2", cloudID: "cloud-2", maxEdge: 512, capturedAt: "2026-11-19T12:15:00Z", reasonKind: "keep", canReportGone: true),
                ],
                remaining: 0
            )
        ]
        let handled = await engine.pollAndDeliverWantedCopies()
        XCTAssertEqual(handled, 2)
        XCTAssertEqual(media.exportCalls.count, 2)
        XCTAssertEqual(media.exportCalls[0].maxEdge, 512)
        XCTAssertEqual(transport.copyUploads.count, 2)
        XCTAssertEqual(transport.copyUploads[0].assetID, "asset-1")
        XCTAssertEqual(transport.copyUploads[0].status, "ok")
        XCTAssertNotNil(transport.copyUploads[0].jpegBase64)
        XCTAssertEqual(transport.copyUploads[1].assetID, "asset-2")
        XCTAssertEqual(transport.copyUploads[1].status, "gone")
        XCTAssertNil(transport.copyUploads[1].jpegBase64)
        XCTAssertEqual(engine.document.sentCount, 1)
    }

    func testAScanTheJournalRefusesShowsWhyInsteadOfScanningForever() async {
        let media = FakeMedia()
        media.rows = [self.makeRow(id: "asset-1", capturedAt: "2026-11-19T12:00:00Z")]
        let transport = FakeTransport()
        transport.scanFinishError = PhotosLibraryTransportError.httpStatus(422)
        let held = PhotosJournalDashboardSummary(
            state: "needs_attention", substate: "album_contract_error", attentionReason: "smart_album_contract_failed",
            choice: .init(range: nil, canWiden: true),
            progress: .init(chosenTotal: 0, arrived: 0, inJournal: 0, waitingOnPhone: 0),
            scan: .init(itemsChecked: 1, itemsTotal: 1, paused: false)
        )
        transport.dashboardSummary = held
        let engine = PhotosLibraryEngine(
            media: media,
            store: PhotosLibraryStore(fileURL: self.tempStoreURL()),
            transport: transport
        )
        engine.isPaired = { true }

        let ok = await engine.enableAndScan()
        XCTAssertFalse(ok)
        XCTAssertEqual(transport.scanFinishes.count, 1)
        let view = engine.viewState()
        XCTAssertEqual(view.sourceState, .needsAttention)
        XCTAssertEqual(view.pageReason, PhotosVocabulary.albumCheckReason)
        XCTAssertEqual(view.tileSubtext, PhotosVocabulary.albumCheckTile)
        XCTAssertNil(view.pageSubline)
        XCTAssertTrue(view.showsOpenJournalDoor)

        // A rescan that is running shows its progress, since a clean scan clears the hold.
        let rescanning = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: engine.document,
            isScanning: true, scanChecked: 0, scanTotal: 1, journal: held, lastPromptResult: nil
        )
        XCTAssertEqual(rescanning.sourceState, .enrolling)
        XCTAssertNil(rescanning.pageReason)
    }

    func testLimitedAccessReportsStatusAndRefusesScan() async {
        let media = FakeMedia()
        media.accessState = .limited
        let transport = FakeTransport()
        let engine = PhotosLibraryEngine(
            media: media,
            store: PhotosLibraryStore(fileURL: self.tempStoreURL()),
            transport: transport
        )
        engine.isPaired = { true }

        let ok = await engine.enableAndScan()
        XCTAssertFalse(ok)
        XCTAssertEqual(transport.scanStarts.count, 0)
        XCTAssertEqual(transport.statuses.last?.accessState, "limited")
    }

    func testCapabilityMissingBlocksScanAndCopies() async {
        let media = FakeMedia()
        let transport = FakeTransport()
        transport.capabilityListed = false
        let engine = PhotosLibraryEngine(
            media: media,
            store: PhotosLibraryStore(fileURL: self.tempStoreURL()),
            transport: transport
        )
        engine.isPaired = { true }

        let ok = await engine.enableAndScan()
        XCTAssertFalse(ok)
        XCTAssertEqual(engine.capability, .notListed)
        XCTAssertEqual(transport.scanStarts.count, 0)
    }

    func testRepairingRestartFirstSetupClearsTokenAndCounts() async {
        let media = FakeMedia()
        media.rows = [self.makeRow(id: "asset-1", capturedAt: "2026-11-19T12:00:00Z")]
        let transport = FakeTransport()
        let storeURL = self.tempStoreURL()
        let engine = PhotosLibraryEngine(
            media: media,
            store: PhotosLibraryStore(fileURL: storeURL),
            transport: transport
        )
        engine.isPaired = { true }
        _ = await engine.enableAndScan()
        XCTAssertTrue(engine.document.scanComplete)
        XCTAssertNotNil(engine.document.changeToken)

        engine.restartFirstSetup()
        XCTAssertFalse(media.observing)
        XCTAssertFalse(engine.document.enabled)
        XCTAssertFalse(engine.document.scanComplete)
        XCTAssertNil(engine.document.changeToken)
        XCTAssertEqual(engine.document.sentCount, 0)
        XCTAssertEqual(engine.capability, .unknown)
    }

    func testExpiredTokenFallsBackToFullRescanAndPauseStopsDelivery() async throws {
        let media = FakeMedia()
        media.rows = [self.makeRow(id: "asset-1", capturedAt: "2026-11-19T12:00:00Z")]
        media.changesResult = .expired
        let transport = FakeTransport()
        let engine = PhotosLibraryEngine(
            media: media,
            store: PhotosLibraryStore(fileURL: self.tempStoreURL()),
            transport: transport
        )
        engine.isPaired = { true }
        _ = await engine.enableAndScan()
        XCTAssertEqual(transport.scanStarts.count, 1)

        transport.dashboardSummary = Self.dashboard(state: "on")
        await engine.libraryChanged()
        XCTAssertEqual(transport.scanStarts.map(\.activate), [true, false])

        func wireID(_ payload: some Encodable) throws -> String {
            let data = try JSONEncoder().encode(payload)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap(object["scan_id"] as? String)
        }
        let starts = try transport.scanStarts.map { try wireID($0) }
        XCTAssertEqual(Set(starts).count, 2)
        XCTAssertTrue(starts.allSatisfy { UUID(uuidString: $0) != nil })
        XCTAssertEqual(try transport.scanBatches.map { try wireID($0) }, starts)
        XCTAssertEqual(try transport.scanFinishes.map { try wireID($0) }, starts)

        engine.pause()
        transport.wantedQueue = [
            PhotosWantedResponse(
                paused: false,
                range: "all",
                wanted: [PhotosWantedItem(assetID: "asset-1", cloudID: nil, maxEdge: 512, capturedAt: nil, reasonKind: "keep")],
                remaining: 0
            )
        ]
        let handledWhilePaused = await engine.pollAndDeliverWantedCopies()
        XCTAssertEqual(handledWhilePaused, 0)
        XCTAssertEqual(transport.copyUploads.count, 0)
    }

    func testForegroundDrainsWantedCopiesOnEmptyDeltaAndReconcilesJournalResume() async {
        let media = FakeMedia()
        media.rows = [self.makeRow(id: "asset-1", cloudID: "cloud-1", capturedAt: "2026-11-19T12:00:00Z")]
        media.changesResult = .delta(addedOrUpdated: [], removedIDs: [], token: Data([3]))
        media.exportResults["asset-1"] = .jpeg(Data([0xFF, 0xD8, 0xFF, 0xD9]))

        let transport = FakeTransport()
        let engine = PhotosLibraryEngine(
            media: media,
            store: PhotosLibraryStore(fileURL: self.tempStoreURL()),
            transport: transport,
            deviceNameProvider: { "Test iPhone" }
        )
        engine.isPaired = { true }
        _ = await engine.enableAndScan()
        XCTAssertTrue(engine.document.scanComplete)

        // Pause locally, then journal resumes ("on") -> foreground clears local pause and drains wanted even with empty PhotoKit delta.
        engine.pause()
        XCTAssertTrue(engine.document.paused)
        transport.dashboardSummary = PhotosJournalDashboardSummary(
            state: "on",
            substate: "bringing_in",
            attentionReason: nil,
            choice: .init(range: "1y", canWiden: true),
            progress: .init(chosenTotal: 1, arrived: 0, inJournal: 0, waitingOnPhone: 1),
            scan: .init(itemsChecked: 1, itemsTotal: 1, paused: false)
        )
        transport.wantedQueue = [
            PhotosWantedResponse(
                paused: false,
                range: "1y",
                wanted: [
                    PhotosWantedItem(assetID: "asset-1", cloudID: "cloud-1", maxEdge: 512, capturedAt: "2026-11-19T12:00:00Z", reasonKind: "keep")
                ],
                remaining: 0
            )
        ]

        await engine.foreground()
        XCTAssertFalse(engine.document.paused)
        XCTAssertEqual(transport.scanChanges.count, 0)
        XCTAssertEqual(transport.copyUploads.count, 1)
        XCTAssertEqual(transport.copyUploads[0].assetID, "asset-1")
        XCTAssertEqual(transport.copyUploads[0].status, "ok")
    }

    func testMissingLocalAssetIsOnlyReportedGoneForAuthoritativeScanner() async {
        let store = PhotosLibraryStore(fileURL: self.tempStoreURL())
        store.document = .init(everEnabled: true, enabled: true, scanComplete: true)
        let transport = FakeTransport()
        let media = FakeMedia()
        let items = [true, false, nil].enumerated().map { index, authority in
            let id = "missing-\(index)"
            media.exportResults[id] = .missingOnDevice
            return PhotosWantedItem(assetID: id, cloudID: nil, maxEdge: 512, capturedAt: nil,
                                    reasonKind: "keep", canReportGone: authority)
        }
        transport.wantedQueue = [.init(paused: false, range: "all", wanted: items, remaining: 0)]
        let engine = PhotosLibraryEngine(media: media, store: store, transport: transport)
        engine.isPaired = { true }
        await engine.foreground()
        engine.setForegroundActive(false)
        XCTAssertEqual(transport.copyUploads.map(\.assetID), ["missing-0"])
        XCTAssertEqual(transport.copyUploads.map(\.status), ["gone"])
    }

    func testOneForegroundDrainsMoreThanOneHundredAcrossBatches() async throws {
        let media = FakeMedia()
        let transport = FakeTransport()
        for start in stride(from: 0, to: 121, by: 20) {
            let end = min(start + 20, 121)
            let wanted = (start..<end).map { index in
                let id = "test-photo-\(index)"
                media.exportResults[id] = .jpeg(Data([1]))
                return PhotosWantedItem(assetID: id, cloudID: nil, maxEdge: 512, capturedAt: nil, reasonKind: "keep")
            }
            transport.wantedQueue.append(.init(paused: false, range: "all", wanted: wanted, remaining: 121 - end))
        }
        let store = PhotosLibraryStore(fileURL: self.tempStoreURL())
        store.document = .init(everEnabled: true, enabled: true, scanComplete: true)
        let engine = PhotosLibraryEngine(media: media, store: store, transport: transport)
        engine.isPaired = { true }
        await engine.foreground()
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.document.sentCount < 121 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        engine.setForegroundActive(false)
        XCTAssertTrue(media.observing)
        XCTAssertEqual(engine.document.sentCount, 121)
        XCTAssertEqual(Set(transport.copyUploads.map(\.assetID)).count, 121)
    }

    func testBackgroundGrantContinuesWhileCopiesAreReadyAndRetainsDashboardOnRelaunch() async throws {
        let url = self.tempStoreURL()
        let store = PhotosLibraryStore(fileURL: url)
        store.document = .init(everEnabled: true, enabled: true, scanComplete: true)
        let media = FakeMedia()
        let transport = FakeTransport()
        let engine = PhotosLibraryEngine(media: media, store: store, transport: transport)
        engine.isPaired = { true }
        engine.setForegroundActive(false)
        for id in ["first", "second"] {
            media.exportResults[id] = .jpeg(Data([1]))
            let item = PhotosWantedItem(assetID: id, cloudID: nil, maxEdge: 512, capturedAt: nil, reasonKind: "keep")
            transport.wantedQueue.append(.init(paused: false, range: "all", wanted: [item], remaining: id == "first" ? 1 : 0))
        }
        transport.dashboardSummary = .init(state: "on", substate: "bringing_in", attentionReason: nil,
            choice: .init(range: "all", canWiden: false), progress: .init(chosenTotal: 12, arrived: 10, inJournal: 9, waitingOnPhone: 2),
            scan: .init(itemsChecked: 20, itemsTotal: 20, paused: false))
        let success = await engine.backgroundRefresh()
        XCTAssertTrue(success)
        XCTAssertEqual(transport.copyUploads.map(\.assetID), ["first", "second"])
        let relaunched = PhotosLibraryEngine(media: media, store: PhotosLibraryStore(fileURL: url), transport: transport)
        XCTAssertEqual(relaunched.journalSummary, transport.dashboardSummary)
    }

    private static func dashboard(state: String) -> PhotosJournalDashboardSummary {
        .init(state: state, substate: state == "on" ? "bringing_in" : state, attentionReason: nil,
              choice: .init(range: "all", canWiden: false),
              progress: .init(chosenTotal: 2, arrived: 0, inJournal: 0, waitingOnPhone: 2),
              scan: .init(itemsChecked: 2, itemsTotal: 2, paused: false))
    }

    func testAutomaticRescanRequiresCurrentJournalStateBeforeStarting() async throws {
        let store = PhotosLibraryStore(fileURL: self.tempStoreURL())
        store.document = .init(everEnabled: true, enabled: true, lastDashboard: Self.dashboard(state: "on"))
        let transport = FakeTransport()
        let engine = PhotosLibraryEngine(media: FakeMedia(), store: store, transport: transport)
        engine.isPaired = { true }
        engine.setForegroundActive(false)
        transport.dashboardResultOverride = .failed
        let failedRead = await engine.backgroundRefresh()
        XCTAssertFalse(failedRead)
        XCTAssertTrue(transport.scanStarts.isEmpty)

        transport.dashboardResultOverride = .ok(Self.dashboard(state: "off"))
        _ = await engine.backgroundRefresh()
        XCTAssertFalse(engine.wantsBackgroundRefresh)
        XCTAssertTrue(transport.scanStarts.isEmpty)
        let enabled = await engine.enableAndScan()
        XCTAssertTrue(enabled)
        let start = try XCTUnwrap(transport.scanStarts.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(start)) as? [String: Any])
        XCTAssertEqual(body["activate"] as? Bool, true)
    }

    func testPausedBackgroundCheckCanDiscoverResumeAndSkipUnavailablePages() async {
        let store = PhotosLibraryStore(fileURL: self.tempStoreURL())
        store.document = .init(everEnabled: true, enabled: true, paused: true, scanComplete: true)
        let media = FakeMedia()
        media.exportResults["here"] = .jpeg(Data([1]))
        let transport = FakeTransport()
        let engine = PhotosLibraryEngine(media: media, store: store, transport: transport)
        engine.isPaired = { true }
        engine.setForegroundActive(false)
        XCTAssertTrue(engine.wantsBackgroundRefresh)
        transport.dashboardSummary = Self.dashboard(state: "paused")
        _ = await engine.backgroundRefresh()
        XCTAssertTrue(transport.copyUploads.isEmpty)
        XCTAssertTrue(media.exportCalls.isEmpty)
        transport.dashboardSummary = Self.dashboard(state: "on")

        func page(_ id: String, remaining: Int) -> PhotosWantedResponse {
            .init(paused: false, range: "all", wanted: [
                .init(assetID: id, cloudID: nil, maxEdge: 512, capturedAt: nil, reasonKind: "keep")
            ], remaining: remaining)
        }
        transport.wantedQueue = [page("unavailable", remaining: 2), page("here", remaining: 1),
                                 page("unavailable", remaining: 1), page("later", remaining: 0)]
        _ = await engine.backgroundRefresh()
        XCTAssertEqual(transport.copyUploads.map(\.assetID), ["here"])
        XCTAssertEqual(media.exportCalls.map(\.id), ["unavailable", "here"])
        XCTAssertEqual(transport.wantedQueue.count, 1, "a legacy journal repeating an unavailable page ends this grant")
    }

    func testLastBatchUploadFailureRetriesWithoutAnotherEvent() async throws {
        let media = FakeMedia()
        media.exportResults["retry"] = .jpeg(Data([1]))
        let transport = FakeTransport()
        let wanted = PhotosWantedItem(assetID: "retry", cloudID: nil, maxEdge: 512, capturedAt: nil, reasonKind: "keep")
        let batch = PhotosWantedResponse(paused: false, range: "all", wanted: [wanted], remaining: 0)
        transport.wantedQueue = [batch, batch]
        transport.transientCopyFailures = 1
        let store = PhotosLibraryStore(fileURL: self.tempStoreURL())
        store.document = .init(everEnabled: true, enabled: true, scanComplete: true)
        let engine = PhotosLibraryEngine(media: media, store: store, transport: transport)
        engine.isPaired = { true }
        await engine.foreground()
        XCTAssertEqual(engine.document.sentCount, 0)
        let deadline = ContinuousClock.now + .seconds(10)
        while engine.document.sentCount == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        engine.setForegroundActive(false)
        XCTAssertEqual(engine.document.sentCount, 1)
        XCTAssertEqual(transport.copyUploads.map(\.assetID), ["retry"])
    }

    func testOfflinePauseSurvivesRelaunchAndReplaysBeforeWork() async {
        let url = self.tempStoreURL()
        let media = FakeMedia()
        let store = PhotosLibraryStore(fileURL: url)
        store.document = .init(everEnabled: true, enabled: true, scanComplete: true)
        let transport = FakeTransport()
        transport.rejectsPauseChoice = true
        let engine = PhotosLibraryEngine(media: media, store: store, transport: transport)
        engine.isPaired = { true }
        await engine.pauseWithJournalSync()
        engine.setForegroundActive(false)
        XCTAssertEqual(store.document.pendingJournalPause, true)
        let restored = PhotosLibraryStore(fileURL: url)
        let relaunched = PhotosLibraryEngine(media: media, store: restored, transport: transport)
        relaunched.isPaired = { true }
        transport.rejectsPauseChoice = false
        await relaunched.foreground()
        relaunched.setForegroundActive(false)
        XCTAssertEqual(transport.pauseChoices, [true, true])
        XCTAssertNil(restored.document.pendingJournalPause)
        XCTAssertTrue(restored.document.paused)
        XCTAssertTrue(transport.copyUploads.isEmpty)
    }

    func testWantedPollReportsICloudWaitingCountToJournal() async {
        let media = FakeMedia()
        media.rows = [self.makeRow(id: "asset-cloud", cloudID: "cloud-9", capturedAt: "2026-11-19T12:00:00Z")]
        media.exportResults["asset-cloud"] = .icloudWaiting

        let transport = FakeTransport()
        let engine = PhotosLibraryEngine(
            media: media,
            store: PhotosLibraryStore(fileURL: self.tempStoreURL()),
            transport: transport,
            deviceNameProvider: { "Test iPhone" }
        )
        engine.isPaired = { true }
        _ = await engine.enableAndScan()

        transport.wantedQueue = [
            PhotosWantedResponse(
                paused: false,
                range: "1y",
                wanted: [
                    PhotosWantedItem(assetID: "asset-cloud", cloudID: "cloud-9", maxEdge: 512, capturedAt: "2026-11-19T12:00:00Z", reasonKind: "keep")
                ],
                remaining: 0
            )
        ]

        let handled = await engine.pollAndDeliverWantedCopies()
        XCTAssertEqual(handled, 1)
        XCTAssertEqual(engine.document.icloudWaitingCount, 1)
        XCTAssertEqual(transport.statuses.last?.icloudWaitingCount, 1)
    }

    func testAuthenticatedClientHonorsSendAdmissionGate() async {
        let client = AuthenticatedPhotosLibraryClient(
            localPortProvider: { 12345 },
            admitSend: { false }
        )
        do {
            _ = try await client.fetchWanted(limit: 10)
            XCTFail("expected sendNotAdmitted")
        } catch let error as PhotosLibraryTransportError {
            XCTAssertEqual(error, .sendNotAdmitted)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testDefaultBuildFlagEnablesPhotosLibrary() {
        #if !SOLSTONE_PHOTOS_LIBRARY
        XCTFail("SOLSTONE_PHOTOS_LIBRARY must be ON by default on main")
        #endif
    }

    func testForegroundAnnouncesCapableDeviceBeforeReadingDashboardState() async {
        let media = FakeMedia()
        media.accessState = .notDetermined
        let transport = FakeTransport()
        transport.capabilityListed = true
        transport.dashboardSummary = PhotosJournalDashboardSummary(
            state: "ready_to_set_up",
            substate: "never_set_up",
            attentionReason: nil,
            choice: .init(range: nil, canWiden: true),
            progress: .init(chosenTotal: 0, arrived: 0, inJournal: 0, waitingOnPhone: 0),
            scan: .init(itemsChecked: 0, itemsTotal: 0, paused: false)
        )
        let engine = PhotosLibraryEngine(
            media: media,
            store: PhotosLibraryStore(fileURL: self.tempStoreURL()),
            transport: transport,
            deviceNameProvider: { "Test iPad" },
            deviceKind: "ipad"
        )
        engine.isPaired = { true }

        await engine.foreground()
        XCTAssertEqual(engine.capability, .listed)
        XCTAssertFalse(engine.document.enabled)
        XCTAssertEqual(transport.statuses.count, 1)
        XCTAssertEqual(transport.statuses[0].deviceKind, "ipad")
        XCTAssertEqual(transport.statuses[0].sourceEnabled, false)
        XCTAssertEqual(transport.dashboardFetchCount, 1)
        XCTAssertEqual(transport.scanStarts.count, 0)
    }

    func testOldJournal404AndMissingCapabilityHandleCleanlyWithoutBrokenState() async {
        let media = FakeMedia()
        media.accessState = .notDetermined
        let transport = FakeTransport()
        transport.capabilityListed = false
        transport.dashboardResultOverride = .notFound
        transport.statusError = PhotosLibraryTransportError.httpStatus(404)

        let engine = PhotosLibraryEngine(
            media: media,
            store: PhotosLibraryStore(fileURL: self.tempStoreURL()),
            transport: transport,
            deviceNameProvider: { "Test iPhone" }
        )
        engine.isPaired = { true }

        // 1. Foreground against an old journal sets .notListed without touching /status, /state, or /scan.
        await engine.foreground()
        XCTAssertEqual(engine.capability, .notListed)
        XCTAssertNil(engine.journalSummary)
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(transport.statuses.count, 0)
        XCTAssertEqual(transport.dashboardFetchCount, 0)
        XCTAssertEqual(transport.scanStarts.count, 0)

        // 2. Tile & page stay calm: readyToSetUp, no scanning wedge, no turn-on/open-journal buttons, waiting-for-update copy.
        let view = engine.viewState()
        XCTAssertEqual(view.sourceState, .readyToSetUp)
        XCTAssertFalse(view.showsTileSubtext)
        XCTAssertNil(view.tileSubtext)
        XCTAssertEqual(view.tileControl, .none)
        XCTAssertEqual(view.primaryAction, .none)
        XCTAssertFalse(view.showsAlreadyGrantedLine)
        XCTAssertFalse(view.showsOpenJournalDoor)
        XCTAssertTrue(view.showsWaitingForJournalUpdate)

        // 3. Attempting enableAndScan on an old journal refuses cleanly before flipping document.enabled.
        let started = await engine.enableAndScan()
        XCTAssertFalse(started)
        XCTAssertFalse(engine.document.enabled)
        XCTAssertFalse(engine.document.everEnabled)
        XCTAssertEqual(engine.viewState().sourceState, .readyToSetUp)
        XCTAssertEqual(engine.viewState().primaryAction, .none)
        XCTAssertTrue(engine.viewState().showsWaitingForJournalUpdate)

        // 4. Mid-flight HTTP 404 on /status transitions cleanly to .notListed with no error state.
        transport.capabilityListed = true
        await engine.foreground()
        XCTAssertEqual(engine.capability, .notListed)
        XCTAssertNil(engine.journalSummary)
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(engine.viewState().primaryAction, .none)
        XCTAssertFalse(engine.viewState().showsOpenJournalDoor)
        XCTAssertTrue(engine.viewState().showsWaitingForJournalUpdate)
    }

    /// Real PhotoKit simulator proof, skipped unless `PHOTOS_LIBRARY_LIVE_SIM_TEST=1`
    /// is passed by the test harness after granting simulator Photos access and seeding
    /// test media. Exercises the concrete `ScreenshotsPhotoKit` + `PhotosLibraryEngine`
    /// path end-to-end: full-access check, smart-album catalog excluding Hidden,
    /// metadata-only scan, 512 px upright JPEG export, and `.gone` for missing assets.
    func testRealPhotoKitMetadataScanAnd512pxExport() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["PHOTOS_LIBRARY_LIVE_SIM_TEST"] == "1",
            "Live simulator PhotoKit test runs only when PHOTOS_LIBRARY_LIVE_SIM_TEST=1"
        )
        let photoKit = ScreenshotsPhotoKit()
        XCTAssertEqual(photoKit.photosAccess(), .full, "simulator harness must grant Full Access")

        let catalog = try await photoKit.fetchSmartAlbumCatalog()
        XCTAssertFalse(catalog.isEmpty)
        XCTAssertFalse(
            catalog.contains { $0.subtype == PHAssetCollectionSubtype.smartAlbumAllHidden.rawValue },
            "Hidden smart album must never appear in catalog"
        )

        let transport = FakeTransport()
        let engine = PhotosLibraryEngine(
            media: photoKit,
            store: PhotosLibraryStore(fileURL: self.tempStoreURL()),
            transport: transport,
            deviceNameProvider: { "Simulator Test iPhone" },
            deviceKind: "iphone"
        )
        engine.isPaired = { true }

        let started = await engine.enableAndScan()
        XCTAssertTrue(started)
        XCTAssertEqual(transport.scanStarts.count, 1)
        XCTAssertEqual(transport.scanFinishes.count, 1)
        let scannedRows = transport.scanBatches.flatMap(\.rows)
        XCTAssertGreaterThanOrEqual(scannedRows.count, 2, "expected seeded test photos in simulator library")
        XCTAssertTrue(scannedRows.allSatisfy { !$0.hidden }, "scan must never include hidden assets")

        let firstPhoto = try XCTUnwrap(scannedRows.first { $0.mediaType == "photo" && !$0.screenshot })
        transport.wantedQueue = [
            PhotosWantedResponse(
                paused: false,
                range: "all",
                wanted: [
                    PhotosWantedItem(
                        assetID: firstPhoto.id,
                        cloudID: firstPhoto.cloudId,
                        maxEdge: 512,
                        capturedAt: firstPhoto.capturedAt,
                        reasonKind: "keep"
                    ),
                    PhotosWantedItem(
                        assetID: "MISSING-ASSET-ID/L0/001",
                        cloudID: nil,
                        maxEdge: 512,
                        capturedAt: nil,
                        reasonKind: "keep",
                        canReportGone: true
                    ),
                ],
                remaining: 0
            )
        ]

        let handled = await engine.pollAndDeliverWantedCopies()
        XCTAssertEqual(handled, 2)
        XCTAssertEqual(transport.copyUploads.count, 2)

        let delivered = try XCTUnwrap(transport.copyUploads.first { $0.assetID == firstPhoto.id })
        XCTAssertEqual(delivered.status, "ok")
        let jpegB64 = try XCTUnwrap(delivered.jpegBase64)
        let jpegData = try XCTUnwrap(Data(base64Encoded: jpegB64))
        XCTAssertGreaterThan(jpegData.count, 100)
        XCTAssertEqual(jpegData[0], 0xFF)
        XCTAssertEqual(jpegData[1], 0xD8)
        let image = try XCTUnwrap(UIImage(data: jpegData))
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), 512.0 + 1.0)
        XCTAssertGreaterThanOrEqual(max(image.size.width, image.size.height), 510.0)

        let gone = try XCTUnwrap(transport.copyUploads.first { $0.assetID == "MISSING-ASSET-ID/L0/001" })
        XCTAssertEqual(gone.status, "gone")
        XCTAssertNil(gone.jpegBase64)
    }

    func testViewStateCoversAllSetupActivePausedOffAndAttentionStates() {
        let baseDoc = PhotosLibraryDocument()

        // Unpaired -> ready to set up with unpaired reason and no primary action.
        let unpaired = PhotosLibraryViewState.resolve(
            paired: false, access: .notDetermined, capability: .unknown, document: baseDoc,
            isScanning: false, scanChecked: 0, scanTotal: 0, journal: nil, lastPromptResult: nil
        )
        XCTAssertEqual(unpaired.sourceState, .readyToSetUp)
        XCTAssertEqual(unpaired.primaryAction, .none)
        XCTAssertNotNil(unpaired.pageReason)
        XCTAssertEqual(unpaired.tileControl, .none)

        // Paired, not determined -> turn on photos primary action, no already-granted line.
        let fresh = PhotosLibraryViewState.resolve(
            paired: true, access: .notDetermined, capability: .listed, document: baseDoc,
            isScanning: false, scanChecked: 0, scanTotal: 0, journal: nil, lastPromptResult: nil
        )
        XCTAssertEqual(fresh.sourceState, .readyToSetUp)
        XCTAssertEqual(fresh.primaryAction, .turnOn)
        XCTAssertFalse(fresh.showsAlreadyGrantedLine)
        XCTAssertFalse(fresh.showsTurnOff)

        // Paired, full access already granted -> factual line + scan your library.
        let alreadyGranted = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: baseDoc,
            isScanning: false, scanChecked: 0, scanTotal: 0, journal: nil, lastPromptResult: nil
        )
        XCTAssertEqual(alreadyGranted.sourceState, .readyToSetUp)
        XCTAssertEqual(alreadyGranted.primaryAction, .scanLibrary)
        XCTAssertTrue(alreadyGranted.showsAlreadyGrantedLine)
        XCTAssertFalse(alreadyGranted.showsTurnOff)

        // Scanning -> setting up, no toggle, progress subline, turn off available.
        let scanningDoc = PhotosLibraryDocument(everEnabled: true, enabled: true, paused: false, scanComplete: false)
        let scanning = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: scanningDoc,
            isScanning: true, scanChecked: 1_200, scanTotal: 4_500, journal: nil, lastPromptResult: nil
        )
        XCTAssertEqual(scanning.sourceState, .enrolling)
        XCTAssertEqual(scanning.tileControl, .none)
        XCTAssertNotNil(scanning.pageSubline)
        XCTAssertEqual(scanning.primaryAction, .none)
        XCTAssertTrue(scanning.showsTurnOff)

        // Scan finished, awaiting journal choice -> setting up + chooseInJournal button.
        let scannedDoc = PhotosLibraryDocument(everEnabled: true, enabled: true, paused: false, scanComplete: true)
        let chooseJournal = PhotosJournalDashboardSummary(
            state: "setting_up", substate: "choose", attentionReason: nil,
            choice: .init(range: nil, canWiden: true),
            progress: .init(chosenTotal: 0, arrived: 0, inJournal: 0, waitingOnPhone: 0),
            scan: .init(itemsChecked: 4_500, itemsTotal: 4_500, paused: false)
        )
        let choose = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: scannedDoc,
            isScanning: false, scanChecked: 4_500, scanTotal: 4_500, journal: chooseJournal, lastPromptResult: nil
        )
        XCTAssertEqual(choose.sourceState, .enrolling)
        XCTAssertEqual(choose.primaryAction, .chooseInJournal)
        XCTAssertFalse(choose.showsPauseResume)
        XCTAssertTrue(choose.showsTurnOff)

        // Bringing in -> active with toggle, pause/resume, turn off, and open-journal door.
        let bringingJournal = PhotosJournalDashboardSummary(
            state: "on", substate: "bringing_in", attentionReason: nil,
            choice: .init(range: "1y", canWiden: true),
            progress: .init(chosenTotal: 240, arrived: 80, inJournal: 80, waitingOnPhone: 160),
            scan: .init(itemsChecked: 4_500, itemsTotal: 4_500, paused: false)
        )
        let bringing = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: scannedDoc,
            isScanning: false, scanChecked: 4_500, scanTotal: 4_500, journal: bringingJournal, lastPromptResult: nil
        )
        XCTAssertEqual(bringing.sourceState, .active)
        XCTAssertEqual(bringing.tileControl, .toggle)
        XCTAssertTrue(bringing.showsPauseResume)
        XCTAssertTrue(bringing.showsTurnOff)
        XCTAssertTrue(bringing.showsOpenJournalDoor)
        XCTAssertFalse(bringing.isPaused)

        // Steady (canWiden vs all) -> active with steady line & open-journal door.
        let steadyWidenJournal = PhotosJournalDashboardSummary(
            state: "on", substate: "steady", attentionReason: nil,
            choice: .init(range: "1y", canWiden: true),
            progress: .init(chosenTotal: 240, arrived: 240, inJournal: 235, waitingOnPhone: 0),
            scan: .init(itemsChecked: 4_500, itemsTotal: 4_500, paused: false)
        )
        let steadyAllJournal = PhotosJournalDashboardSummary(
            state: "on", substate: "steady", attentionReason: nil,
            choice: .init(range: "all", canWiden: false),
            progress: .init(chosenTotal: 900, arrived: 900, inJournal: 900, waitingOnPhone: 0),
            scan: .init(itemsChecked: 4_500, itemsTotal: 4_500, paused: false)
        )
        let steadyWiden = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: scannedDoc,
            isScanning: false, scanChecked: 4_500, scanTotal: 4_500, journal: steadyWidenJournal, lastPromptResult: nil
        )
        let steadyAll = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: scannedDoc,
            isScanning: false, scanChecked: 4_500, scanTotal: 4_500, journal: steadyAllJournal, lastPromptResult: nil
        )
        XCTAssertEqual(steadyWiden.sourceState, .active)
        XCTAssertEqual(steadyAll.sourceState, .active)
        XCTAssertNotEqual(steadyWiden.pageSubline, steadyAll.pageSubline)

        // Paused -> paused with toggle and resume control.
        var pausedDoc = scannedDoc
        pausedDoc.paused = true
        let paused = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: pausedDoc,
            isScanning: false, scanChecked: 4_500, scanTotal: 4_500, journal: bringingJournal, lastPromptResult: nil
        )
        XCTAssertEqual(paused.sourceState, .paused)
        XCTAssertEqual(paused.tileControl, .toggle)
        XCTAssertTrue(paused.isPaused)
        XCTAssertTrue(paused.showsTurnOff)
        XCTAssertTrue(paused.showsOpenJournalDoor)

        // Turned off in journal -> off with journal door and re-entry scan action.
        let offJournal = PhotosJournalDashboardSummary(
            state: "off", substate: "off", attentionReason: nil,
            choice: .init(range: nil, canWiden: true),
            progress: .init(chosenTotal: 0, arrived: 0, inJournal: 235, waitingOnPhone: 0),
            scan: .init(itemsChecked: 0, itemsTotal: 0, paused: false)
        )
        let off = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .listed, document: PhotosLibraryDocument(everEnabled: true),
            isScanning: false, scanChecked: 0, scanTotal: 0, journal: offJournal, lastPromptResult: nil
        )
        XCTAssertEqual(off.sourceState, .off)
        XCTAssertEqual(off.primaryAction, .scanLibrary)
        XCTAssertFalse(off.showsTurnOff)
        XCTAssertTrue(off.showsOpenJournalDoor)

        // Limited / denied after being on -> needs attention + openSettings + turn off.
        let limitedLater = PhotosLibraryViewState.resolve(
            paired: true, access: .limited, capability: .listed, document: scannedDoc,
            isScanning: false, scanChecked: 4_500, scanTotal: 4_500, journal: steadyWidenJournal, lastPromptResult: nil
        )
        XCTAssertEqual(limitedLater.sourceState, .needsAttention)
        XCTAssertEqual(limitedLater.primaryAction, .openSettings)
        XCTAssertEqual(limitedLater.tileControl, .none)
        XCTAssertTrue(limitedLater.showsTurnOff)

        let revokedLater = PhotosLibraryViewState.resolve(
            paired: true, access: .denied, capability: .listed, document: scannedDoc,
            isScanning: false, scanChecked: 4_500, scanTotal: 4_500, journal: steadyWidenJournal, lastPromptResult: nil
        )
        XCTAssertEqual(revokedLater.sourceState, .needsAttention)
        XCTAssertEqual(revokedLater.primaryAction, .openSettings)
        XCTAssertNotEqual(limitedLater.pageReason, revokedLater.pageReason)

        let restrictedLater = PhotosLibraryViewState.resolve(
            paired: true, access: .restricted, capability: .listed, document: scannedDoc,
            isScanning: false, scanChecked: 4_500, scanTotal: 4_500, journal: steadyWidenJournal, lastPromptResult: nil
        )
        XCTAssertEqual(restrictedLater.sourceState, .needsAttention)
        XCTAssertEqual(restrictedLater.primaryAction, .none)
        XCTAssertEqual(restrictedLater.pageReason, PhotosVocabulary.restricted)
        XCTAssertEqual(restrictedLater.tileSubtext, PhotosVocabulary.restricted)

        // Journal too old -> waitingForJournalUpdate flag set across ready, scanning, choose, and active states;
        // no turn-on/scan/choose/open-journal buttons offered.
        let oldJournalFresh = PhotosLibraryViewState.resolve(
            paired: true, access: .notDetermined, capability: .notListed, document: baseDoc,
            isScanning: false, scanChecked: 0, scanTotal: 0, journal: nil, lastPromptResult: nil
        )
        XCTAssertEqual(oldJournalFresh.sourceState, .readyToSetUp)
        XCTAssertEqual(oldJournalFresh.primaryAction, .none)
        XCTAssertFalse(oldJournalFresh.showsOpenJournalDoor)
        XCTAssertTrue(oldJournalFresh.showsWaitingForJournalUpdate)

        let oldJournalGranted = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .notListed, document: baseDoc,
            isScanning: false, scanChecked: 0, scanTotal: 0, journal: nil, lastPromptResult: nil
        )
        XCTAssertEqual(oldJournalGranted.sourceState, .readyToSetUp)
        XCTAssertEqual(oldJournalGranted.primaryAction, .none)
        XCTAssertFalse(oldJournalGranted.showsAlreadyGrantedLine)
        XCTAssertFalse(oldJournalGranted.showsOpenJournalDoor)
        XCTAssertTrue(oldJournalGranted.showsWaitingForJournalUpdate)

        let oldJournal = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .notListed, document: scannedDoc,
            isScanning: false, scanChecked: 0, scanTotal: 0, journal: nil, lastPromptResult: nil
        )
        XCTAssertEqual(oldJournal.sourceState, .readyToSetUp)
        XCTAssertEqual(oldJournal.primaryAction, .none)
        XCTAssertFalse(oldJournal.showsOpenJournalDoor)
        XCTAssertTrue(oldJournal.showsWaitingForJournalUpdate)

        let oldJournalActive = PhotosLibraryViewState.resolve(
            paired: true, access: .full, capability: .notListed,
            document: PhotosLibraryDocument(everEnabled: true, enabled: true, paused: false, scanComplete: true, sentCount: 5),
            isScanning: false, scanChecked: 0, scanTotal: 0, journal: nil, lastPromptResult: nil
        )
        XCTAssertFalse(oldJournalActive.showsOpenJournalDoor)
        XCTAssertTrue(oldJournalActive.showsWaitingForJournalUpdate)
    }

    func testSourceIntakeRecordsLibraryPhotosOncePerAssetID() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SourceIntakeStore(containerRoot: dir)
        let t1 = Date(timeIntervalSince1970: 1_795_000_000)
        XCTAssertEqual(store.recordPhoto(assetID: "asset-1", now: t1), .recorded)
        XCTAssertEqual(store.recordPhoto(assetID: "asset-1", now: t1.addingTimeInterval(60)), .unchanged)
        XCTAssertEqual(store.recordPhoto(assetID: "asset-2", now: t1.addingTimeInterval(120)), .recorded)

        guard case .ready(let snapshot) = store.load() else {
            return XCTFail("expected readable intake snapshot")
        }
        XCTAssertEqual(snapshot.photos.total, 2)
        XCTAssertNotNil(snapshot.photos.last)
    }

    func testConcurrentLibraryChangedAndForegroundCoalesceWithoutDuplicateDeltaStorms() async {
        final class GatedTransport: PhotosLibraryTransport, @unchecked Sendable {
            private let lock = NSLock()
            var scanChangesStarted = 0
            var maxConcurrentScanChanges = 0
            private var inFlightScanChanges = 0
            private var gateContinuation: CheckedContinuation<Void, Never>?
            var statusCount = 0
            var maxConcurrentStatus = 0
            private var inFlightStatus = 0
            private var statusGateContinuation: CheckedContinuation<Void, Never>?

            func checkCapability() async -> Bool? { true }
            func postScanStart(_ payload: PhotosScanStartPayload) async throws {}
            func postScanBatch(_ payload: PhotosScanBatchPayload) async throws {}
            func postScanFinish(_ payload: PhotosScanFinishPayload) async throws {}
            func postStatus(_ payload: PhotosDeviceStatusPayload) async throws {
                let shouldBlock: Bool = self.lock.withLock {
                    self.statusCount += 1
                    self.inFlightStatus += 1
                    self.maxConcurrentStatus = max(self.maxConcurrentStatus, self.inFlightStatus)
                    return self.statusCount == 1
                }
                if shouldBlock {
                    await withCheckedContinuation { cont in
                        self.lock.withLock { self.statusGateContinuation = cont }
                    }
                }
                self.lock.withLock { self.inFlightStatus -= 1 }
            }
            func fetchWanted(limit: Int) async throws -> PhotosWantedResponse {
                PhotosWantedResponse(paused: false, range: "all", wanted: [], remaining: 0)
            }
            func postCopy(_ payload: PhotosCopyUploadPayload) async throws -> PhotosCopyReceipt { .landed }

            func postScanChanges(_ payload: PhotosScanChangesPayload) async throws {
                let shouldBlock: Bool = self.lock.withLock {
                    self.scanChangesStarted += 1
                    self.inFlightScanChanges += 1
                    self.maxConcurrentScanChanges = max(self.maxConcurrentScanChanges, self.inFlightScanChanges)
                    return self.scanChangesStarted == 1
                }
                if shouldBlock {
                    await withCheckedContinuation { cont in
                        self.lock.withLock { self.gateContinuation = cont }
                    }
                }
                self.lock.withLock { self.inFlightScanChanges -= 1 }
            }

            func releaseGate() {
                let cont: CheckedContinuation<Void, Never>? = self.lock.withLock {
                    let c = self.gateContinuation
                    self.gateContinuation = nil
                    return c
                }
                cont?.resume()
            }

            func releaseStatusGate() {
                let cont: CheckedContinuation<Void, Never>? = self.lock.withLock {
                    let c = self.statusGateContinuation
                    self.statusGateContinuation = nil
                    return c
                }
                cont?.resume()
            }
        }

        let media = FakeMedia()
        let row = self.makeRow(id: "asset-delta-1", cloudID: "cloud-delta-1", capturedAt: "2026-11-27T12:00:00Z")
        media.changesResult = .delta(addedOrUpdated: [row], removedIDs: [], token: Data([2]))

        let transport = GatedTransport()
        let store = PhotosLibraryStore(fileURL: self.tempStoreURL())
        store.document.everEnabled = true
        store.document.enabled = true
        store.document.scanComplete = true
        store.document.changeToken = Data([1])
        store.save()

        let engine = PhotosLibraryEngine(
            media: media,
            store: store,
            transport: transport
        )
        engine.isPaired = { true }

        // Fire 5 overlapping libraryChanged notifications while the first postScanChanges is in flight.
        let first = Task { await engine.libraryChanged() }
        while transport.scanChangesStarted == 0 {
            await Task.yield()
        }
        // Once the first delta commits, subsequent delta check sees no changes.
        media.changesResult = .delta(addedOrUpdated: [], removedIDs: [], token: Data([3]))

        let burst = (0..<4).map { _ in Task { await engine.libraryChanged() } }
        for task in burst { await task.value }
        transport.releaseGate()
        await first.value

        XCTAssertEqual(transport.maxConcurrentScanChanges, 1, "libraryChanged must serialize delta uploads")
        XCTAssertEqual(transport.scanChangesStarted, 1, "coalesced bursts must not replay the same delta")
        XCTAssertEqual(engine.document.changeToken, Data([3]))

        // Fire 5 overlapping foreground() calls while the first postStatus is in flight.
        let firstForeground = Task { await engine.foreground() }
        while transport.statusCount == 0 {
            await Task.yield()
        }
        let fgBurst = (0..<4).map { _ in Task { await engine.foreground() } }
        for task in fgBurst { await task.value }
        transport.releaseStatusGate()
        await firstForeground.value

        XCTAssertEqual(transport.maxConcurrentStatus, 1, "foreground must serialize status check-ins")
        XCTAssertEqual(transport.statusCount, 2, "4 overlapping foreground calls must coalesce into one follow-up pass")
    }

    func testAPhotoCountsForItsJournalOnlyWhenItWentIn() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }
        let kept = #""day":"20260420","stream":"photos","segment":"120000_1","receipt_id":"r1""#
        for (sent, reply, tookIn) in [
            ("ok", #"{"status":"received","# + kept + "}", true),
            ("ok", #"{"status":"received","duplicate":true,"# + kept + "}", true),
            ("ok", #"{"status":"landed"}"#, true),
            ("ok", #"{"status":"already_received"}"#, true),
            ("ok", #"{"status":"left_out","reason":"noise"}"#, false),
            ("gone", #"{"status":"gone","ok":true}"#, false),
            ("gone", #"{"ok":true}"#, false),
            ("gone", #"{"status":"deferred","ok":true}"#, false),
            ("icloud_waiting", #"{"ok":true}"#, false),
        ] {
            TransferURLProtocol.handler = { request, _ in
                (transferTestResponse(for: request, statusCode: 200), Data(reply.utf8))
            }
            let journal = JournalDeliveryFixture(self)
            let client = AuthenticatedPhotosLibraryClient(
                localPortProvider: { 18421 },
                admitSend: { true },
                journalDeliveries: journal.record,
                sessionFactory: { _ in URLSession(configuration: makeTransferTestURLSessionConfiguration()) }
            )
            _ = try await client.postCopy(PhotosCopyUploadPayload(
                assetID: "photo-1", cloudID: nil, status: sent, jpegBase64: sent == "ok" ? "AA==" : nil, receiptMode: nil
            ))
            XCTAssertEqual(journal.hasTakenIn, tookIn, reply)
        }
    }

    func testAuthenticatedClientPostTurnOffPostsExpectedRouteDecodesOffAndThrowsOnError() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }

        let client = AuthenticatedPhotosLibraryClient(
            localPortProvider: { 18421 },
            admitSend: { true },
            sessionFactory: { _ in
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [TransferURLProtocol.self]
                return URLSession(configuration: config)
            }
        )

        let offBody = Data(#"""
        {
          "state": "off",
          "substate": "off",
          "attention_reason": null,
          "choice": { "range": null, "can_widen": true },
          "progress": { "chosen_total": 0, "arrived": 0, "in_journal": 12, "waiting_on_phone": 0 },
          "scan": { "items_checked": 0, "items_total": 0, "paused": false }
        }
        """#.utf8)
        TransferURLProtocol.handler = { request, _ in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, offBody)
        }

        let summary = try await client.postTurnOff()
        XCTAssertEqual(summary?.state, "off")
        XCTAssertEqual(summary?.progress.inJournal, 12)
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)
        XCTAssertEqual(TransferURLProtocol.requests[0].httpMethod, "POST")
        XCTAssertEqual(TransferURLProtocol.requests[0].url?.path, "/app/sources/photos/api/turn-off")

        for status in [400, 500] {
            TransferURLProtocol.handler = { request, _ in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"reason_code":"invalid_request"}"#.utf8))
            }
            do {
                _ = try await client.postTurnOff()
                XCTFail("expected httpStatus(\(status))")
            } catch let error as PhotosLibraryTransportError {
                XCTAssertEqual(error, .httpStatus(status))
            }
        }
    }
}
