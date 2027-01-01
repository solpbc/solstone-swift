// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import os
import SolstonePhotosCore
import XCTest

/// Library photo copies travel through the send queue as an ordinary source once the journal
/// lists `photos_library_ingest`: the journal's answers, the receipt, the envelope, the gate,
/// the producer that leases from the journal, and what Finish Syncing counts.
nonisolated final class PhotosOutboxTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TransferURLProtocol.reset()
    }

    override func tearDown() {
        TransferURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - the journal's answers, from the contract fixture

    static let fixturePrefix = "declared.client.ingestUpload.photos."
    static let fixtureClasses: [String: String] = [
        "ok": "delivered",
        "duplicate_existing": "delivered",
        "duplicate_none": "delivered",
        "not_wanted": "not_wanted",
        "selection_pending": "hold",
        "retry": "hold",
        "restore_pending": "hold",
        "invalid": "attention",
    ]

    @MainActor
    func testEveryPhotosAnswerInTheContractFixtureProducesItsClientClass() async throws {
        let root = try XCTUnwrap(Bundle(for: Self.self).resourceURL).appendingPathComponent("LinkedDeviceIngest")
        let fixture = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("wire-behavior.json"))) as? [String: Any]
        )
        let entries = try XCTUnwrap(fixture["fixtures"] as? [[String: Any]])
        let cases = entries.filter { ($0["id"] as? String)?.hasPrefix(Self.fixturePrefix) == true }
        XCTAssertEqual(cases.count, 8)
        var seen: Set<String> = []
        for entry in cases {
            let row = String(try XCTUnwrap(entry["id"] as? String).dropFirst(Self.fixturePrefix.count))
            seen.insert(row)
            let decision = try XCTUnwrap(entry["consumer_decision"] as? [String: Any], row)
            let clientClass = try XCTUnwrap(decision["client_class"] as? String, row)
            XCTAssertEqual(clientClass, Self.fixtureClasses[row], row)
            let provenance = try XCTUnwrap(entry["provenance"] as? [String: Any], row)
            let status = try XCTUnwrap(provenance["http_status"] as? Int, row)
            let payload = try XCTUnwrap(entry["payload"] as? [String: Any], row)
            try await self.drive(row: row, status: status, payload: payload, expecting: clientClass)
        }
        XCTAssertEqual(seen, Set(Self.fixtureClasses.keys))
    }

    /// One fixture answer, sent back to one staged photo on a fresh queue.
    @MainActor
    private func drive(row: String, status: Int, payload: [String: Any], expecting clientClass: String) async throws {
        let rig = try await PhotosOutboxRig(self)
        let jpeg = Data("photo-\(row)".utf8)
        var answer = payload
        if row == "ok" {
            // The fixture's descriptor names the journal's test image. Only its size and hash
            // become the staged copy's; every other field is the fixture's.
            let descriptors = try XCTUnwrap(payload["file_descriptors"] as? [[String: Any]], row)
            answer["file_descriptors"] = descriptors.map { descriptor in
                var descriptor = descriptor
                descriptor["size"] = jpeg.count
                descriptor["sha256"] = ScreenshotsWire.sha256Hex(jpeg)
                return descriptor
            }
        }
        let body = try JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys])
        TransferURLProtocol.reset()
        TransferURLProtocol.handler = Self.answering(status: status, body: body)
        let itemID = try await rig.stageOne(assetID: "asset-\(row)", jpeg: jpeg)
        try await rig.expect(clientClass, itemID: itemID, label: row)
    }

    @MainActor
    func testTheTwoPhotosAnswersAndAPlainRefusalWithLiteralBodies() async throws {
        let answers: [(String, Int, String, String)] = [
            ("not wanted", 409, #"{"error":"x","reason_code":"photo_not_wanted"}"#, "not_wanted"),
            ("restore pending", 409, #"{"error":"x","reason_code":"journal_write_failed"}"#, "hold"),
            ("selection pending", 503, #"{"status":"retryable","reason_code":"photo_selection_pending"}"#, "hold"),
            ("invalid", 400, #"{"error":"x","reason_code":"envelope_invalid"}"#, "attention"),
            ("another 409", 409, #"{"error":"x","reason_code":"segment_conflict"}"#, "attention"),
        ]
        for (label, status, body, clientClass) in answers {
            let rig = try await PhotosOutboxRig(self)
            TransferURLProtocol.handler = Self.answering(status: status, body: Data(body.utf8))
            let itemID = try await rig.stageOne(assetID: "asset-\(label)", jpeg: Data("jpeg-\(label)".utf8))
            // A 409 is not a settled refusal, so only the 400 is paced.
            try await rig.expect(clientClass, itemID: itemID, label: label, paced: status == 400 ? true : nil)
            TransferURLProtocol.reset()
        }
    }

    @MainActor
    func testTheSameNotWantedAnswerToAScreenshotIsRetried() async throws {
        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = Self.answering(
            status: 409, body: Data(#"{"error":"x","reason_code":"photo_not_wanted"}"#.utf8)
        )
        let png = Data("screenshot".utf8)
        let hash = ScreenshotsWire.sha256Hex(png)
        let upload = ScreenshotsUpload(
            localIdentifier: "local",
            itemID: ScreenshotsWire.itemID(forHash: hash),
            bytes: png,
            filename: ScreenshotsWire.filename(ext: "png"),
            contentType: "image/png",
            hash: hash,
            capturedAt: "2026-11-03T14:32:07-07:00",
            day: "20261103",
            segment: "143207_1",
            offsetSeconds: -7 * 3600,
            timeZoneIdentifier: "America/Denver",
            created: Date(timeIntervalSince1970: 1_762_000_000)
        )
        // This fixture has one immutable screenshot and no Photos observer.
        await rig.transfer.registerScreenshotCheck { manifest in
            guard ScreenshotsTransfer.hash(manifest) == hash else { return nil }
            return ScreenshotsAdmission(revision: OSAllocatedUnfairLock(initialState: 0), verified: 0)
        }
        let itemID = try await rig.transfer.enqueue(
            manifest: ScreenshotsTransfer.manifest(for: upload), payloads: [ScreenshotsTransfer.partID: png]
        )
        try await rig.waitFor("answered") { TransferURLProtocol.requests.count >= 1 }
        try await rig.waitFor("held for a retry") {
            let item = await rig.transfer.itemSnapshot(itemID: itemID)
            return item?.state == .queued && item?.nextAttemptAt != nil
        }
        let snapshot = await rig.transfer.snapshot()
        XCTAssertEqual(snapshot.counters.attentionCount, 0)
        XCTAssertEqual(snapshot.counters.droppedCount, 0)
    }

    // MARK: - the receipt

    @MainActor
    func testADuplicateWithNoDescriptorsIsDelivered() async throws {
        for body in [#"{"status":"duplicate","file_descriptors":[]}"#, #"{"status":"duplicate"}"#] {
            let rig = try await PhotosOutboxRig(self)
            TransferURLProtocol.handler = Self.answering(status: 200, body: Data(body.utf8))
            let itemID = try await rig.stageOne(assetID: "dup", jpeg: Data("dup".utf8))
            try await rig.expect("delivered", itemID: itemID, label: body)
            TransferURLProtocol.reset()
        }
    }

    @MainActor
    func testAnOkWhoseDescriptorsDoNotMatchTheCopyNeedsAttention() async throws {
        let cases: [(String, @Sendable ([String: Any]) -> [String: Any])] = [
            ("receipt_absent", { receipt in
                var receipt = receipt
                receipt.removeValue(forKey: "file_descriptors")
                return receipt
            }),
            ("receipt_extra_part", { receipt in
                var receipt = receipt
                var descriptors = receipt["file_descriptors"] as? [[String: Any]] ?? []
                descriptors.append(["submitted": "extra.jpg", "size": 1, "sha256": String(repeating: "0", count: 64), "disposition": "written"])
                receipt["file_descriptors"] = descriptors
                return receipt
            }),
            ("receipt_sha256", { receipt in
                Self.editingDescriptor(receipt) { $0["sha256"] = String(repeating: "a", count: 64) }
            }),
            ("receipt_size", { receipt in
                Self.editingDescriptor(receipt) { $0["size"] = 999_999 }
            }),
        ]
        for (reason, edit) in cases {
            let rig = try await PhotosOutboxRig(self)
            TransferURLProtocol.handler = { request, body in
                let matching = transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))
                let receipt = (try? JSONSerialization.jsonObject(with: matching) as? [String: Any]) ?? [:]
                let edited = try JSONSerialization.data(withJSONObject: edit(receipt), options: [.sortedKeys])
                return (Self.response(for: request, statusCode: 200), edited)
            }
            let itemID = try await rig.stageOne(assetID: "receipt-\(reason)", jpeg: Data("jpeg-\(reason)".utf8))
            try await rig.waitFor(reason) { await rig.transfer.itemSnapshot(itemID: itemID)?.state == .attention }
            let item = await rig.transfer.itemSnapshot(itemID: itemID)
            XCTAssertEqual(item?.manifest.attention?.reason, reason)
            XCTAssertEqual(rig.photos.document.sentCount, 0, reason)
            TransferURLProtocol.reset()
        }
    }

    // MARK: - the envelope

    func testTheEnvelopeCarriesThePhotoAndNothingElseOfAnotherSource() throws {
        let now = Date(timeIntervalSince1970: 1_764_000_000)
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        for cloudID in ["cloud-1", nil] as [String?] {
            let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
            let copy = PhotosOutboxCopy(assetID: "asset-1", cloudID: cloudID, jpeg: jpeg, capturedAt: "2025-11-24T10:00:00Z")
            let manifest = PhotosOutboxWire.manifest(for: copy, hash: ScreenshotsWire.sha256Hex(jpeg), now: now, timeZone: utc)
            let spool = TransferSpool(rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("PhotosOutboxTests-\(UUID().uuidString)", isDirectory: true))
            let staged = try spool.stage(manifest: manifest, payloads: [PhotosOutboxWire.partID: jpeg])
            guard case .inMemory(let body) = try DefaultTransferBodyBuilder.build(item: staged.item, spool: spool) else {
                return XCTFail("expected an in-memory body")
            }
            let envelope = try XCTUnwrap(Self.envelope(body))
            XCTAssertEqual(envelope["source"] as? String, "photos")
            XCTAssertEqual(envelope["files"] as? [[String: String]], [["submitted": "library_photo.jpg"]])
            let meta = try XCTUnwrap(envelope["meta"] as? [String: Any])
            var expectedPhoto: [String: Any] = ["asset_id": "asset-1", "v": 1]
            if let cloudID { expectedPhoto["cloud_id"] = cloudID }
            XCTAssertEqual(meta["photo"] as? NSDictionary, expectedPhoto as NSDictionary)
            XCTAssertNil(meta["screenshot"])
            XCTAssertNil(meta["folder"])
            XCTAssertEqual(meta["platform"] as? String, "ios")
            XCTAssertEqual(meta["sources"] as? [String], ["photos"])
            XCTAssertEqual(meta["duration_s"] as? Int, 1)
            XCTAssertEqual(meta["tz"] as? String, utc.identifier)
            XCTAssertEqual(meta["utc_offset_seconds"] as? Int, 0)
            XCTAssertEqual(meta["started_at"] as? String, "2025-11-24T10:00:00Z")
            XCTAssertEqual(envelope["day"] as? String, "20251124")
            XCTAssertEqual(Self.text(body).components(separatedBy: "filename=\"").count - 1, 1, "one part")
            XCTAssertTrue(Self.text(body).contains("filename=\"library_photo.jpg\""))
            XCTAssertTrue(Self.text(body).contains("Content-Type: image/jpeg"))
        }
    }

    func testACaptureTimeLaterThanNowIsNow() {
        let now = Date(timeIntervalSince1970: 1_764_000_000)
        XCTAssertEqual(PhotosOutboxWire.createdAt(capturedAt: "2099-01-01T00:00:00Z", now: now), now)
        XCTAssertEqual(PhotosOutboxWire.createdAt(capturedAt: nil, now: now), now)
        XCTAssertEqual(PhotosOutboxWire.createdAt(capturedAt: "not a time", now: now), now)
        XCTAssertEqual(
            PhotosOutboxWire.createdAt(capturedAt: "2025-11-24T10:00:00.250Z", now: now),
            Date(timeIntervalSince1970: 1_763_978_400.25)
        )
        let copy = PhotosOutboxCopy(assetID: "a", cloudID: nil, jpeg: Data([1]), capturedAt: "2099-01-01T00:00:00Z")
        let manifest = PhotosOutboxWire.manifest(for: copy, hash: ScreenshotsWire.sha256Hex(Data([1])), now: now)
        XCTAssertEqual(manifest.createdAt, now)
        XCTAssertEqual(manifest.observerIngest?.startedAt, now)
        XCTAssertEqual(manifest.itemID, PhotosOutboxWire.itemID(assetID: "a"))
        XCTAssertNotEqual(PhotosOutboxWire.itemID(assetID: "a"), PhotosOutboxWire.itemID(assetID: "b"))
    }

    // MARK: - the gate

    func testThePhotosGateHoldsOnlyPhotosUntilTheJournalListsIt() async throws {
        let endpoint = PhotosOutboxRig.endpoint
        let photo = PhotosOutboxWire.manifest(
            for: PhotosOutboxCopy(assetID: "a", cloudID: nil, jpeg: Data([1]), capturedAt: nil),
            hash: ScreenshotsWire.sha256Hex(Data([1])),
            now: Date()
        )
        let shot = PhotosOutboxRig.manifest(sourceKey: ScreenshotsWire.sourceKey)

        // Listed.
        let listed = PhotosOutboxTests.gate(capabilities: [PhotosOutboxWire.capability])
        let woke = OSAllocatedUnfairLock(initialState: 0)
        await listed.gate.connect(wake: { woke.withLock { $0 += 1 } }, publish: { _ in })
        let first = await listed.gate.admits(manifest: photo, endpoint: endpoint)
        XCTAssertFalse(first, "unknown holds")
        try await Self.waitFor("read") { await listed.gate.capability(at: endpoint) == .listed }
        let second = await listed.gate.admits(manifest: photo, endpoint: endpoint)
        XCTAssertTrue(second)
        XCTAssertEqual(listed.reads.withLock { $0 }, 1)
        XCTAssertEqual(woke.withLock { $0 }, 1, "a listing wakes the queue")

        // Not listed; another source's capability does not count.
        let notListed = PhotosOutboxTests.gate(capabilities: [ScreenshotsWire.capability])
        _ = await notListed.gate.capability(at: endpoint)
        try await Self.waitFor("read") { await notListed.gate.capability(at: endpoint) == .notListed }
        let held = await notListed.gate.admits(manifest: photo, endpoint: endpoint)
        XCTAssertFalse(held)
        let other = await notListed.gate.admits(manifest: shot, endpoint: endpoint)
        XCTAssertTrue(other, "the photos gate never holds a screenshot")

        // Unknown starts exactly one read, however often it is asked.
        let slow = PhotosOutboxTests.gate(capabilities: [PhotosOutboxWire.capability], delay: .milliseconds(300))
        for _ in 0..<5 {
            let admitted = await slow.gate.admits(manifest: photo, endpoint: endpoint)
            XCTAssertFalse(admitted)
        }
        XCTAssertEqual(slow.reads.withLock { $0 }, 1)

        // A journal change resets to unknown, wakes, and the next ask reads again.
        let published = OSAllocatedUnfairLock<[SourceCapabilityGate.Capability]>(initialState: [])
        let changing = PhotosOutboxTests.gate(capabilities: [PhotosOutboxWire.capability])
        let wakes = OSAllocatedUnfairLock(initialState: 0)
        await changing.gate.connect(wake: { wakes.withLock { $0 += 1 } }, publish: { capability in
            published.withLock { $0.append(capability) }
        })
        _ = await changing.gate.capability(at: endpoint)
        try await Self.waitFor("read") { await changing.gate.capability(at: endpoint) == .listed }
        await changing.gate.journalChanged(identity: "journal-a", version: "2")
        XCTAssertEqual(published.withLock { $0 }, [.listed, .unknown])
        let afterChange = await changing.gate.admits(manifest: photo, endpoint: endpoint)
        XCTAssertFalse(afterChange)
        try await Self.waitFor("read again") { await changing.gate.capability(at: endpoint) == .listed }
        XCTAssertEqual(changing.reads.withLock { $0 }, 2)
        XCTAssertEqual(published.withLock { $0 }, [.listed, .unknown, .listed])
    }

    func testEachSourceGateHoldsOnlyItsOwnSourceThroughTheComposite() async throws {
        let endpoint = PhotosOutboxRig.endpoint
        let screenshots = PhotosOutboxTests.gate(
            capabilities: [ScreenshotsWire.capability], sourceKey: ScreenshotsWire.sourceKey, capability: ScreenshotsWire.capability
        )
        let photos = PhotosOutboxTests.gate(capabilities: [ScreenshotsWire.capability])
        let composite = SafariBrowserSourceGate(
            calendar: CalendarTransfer.makeGate(read: { _ in .read(version: "2", capabilities: []) }),
            screenshots: screenshots.gate,
            photos: photos.gate
        )
        let photo = PhotosOutboxRig.manifest(sourceKey: PhotosLibraryWire.sourceKey)
        let shot = PhotosOutboxRig.manifest(sourceKey: ScreenshotsWire.sourceKey)
        _ = await composite.admits(manifest: photo, endpoint: endpoint)
        _ = await composite.admits(manifest: shot, endpoint: endpoint)
        try await Self.waitFor("both read") {
            let photo = await photos.gate.capability(at: endpoint)
            let shot = await screenshots.gate.capability(at: endpoint)
            return photo == .notListed && shot == .listed
        }
        let photoAdmitted = await composite.admits(manifest: photo, endpoint: endpoint)
        let shotAdmitted = await composite.admits(manifest: shot, endpoint: endpoint)
        XCTAssertFalse(photoAdmitted)
        XCTAssertTrue(shotAdmitted)

        // And the other way round.
        let screenshotsOff = PhotosOutboxTests.gate(
            capabilities: [PhotosOutboxWire.capability], sourceKey: ScreenshotsWire.sourceKey, capability: ScreenshotsWire.capability
        )
        let photosOn = PhotosOutboxTests.gate(capabilities: [PhotosOutboxWire.capability])
        let reversed = SafariBrowserSourceGate(
            calendar: CalendarTransfer.makeGate(read: { _ in .read(version: "2", capabilities: []) }),
            screenshots: screenshotsOff.gate,
            photos: photosOn.gate
        )
        _ = await reversed.admits(manifest: photo, endpoint: endpoint)
        _ = await reversed.admits(manifest: shot, endpoint: endpoint)
        try await Self.waitFor("both read") {
            let photo = await photosOn.gate.capability(at: endpoint)
            let shot = await screenshotsOff.gate.capability(at: endpoint)
            return photo == .listed && shot == .notListed
        }
        let photoNow = await reversed.admits(manifest: photo, endpoint: endpoint)
        let shotNow = await reversed.admits(manifest: shot, endpoint: endpoint)
        XCTAssertTrue(photoNow)
        XCTAssertFalse(shotNow)
        XCTAssertEqual(photosOn.reads.withLock { $0 }, 1)
        XCTAssertEqual(screenshotsOff.reads.withLock { $0 }, 1)
    }

    @MainActor
    func testTheAppsJournalVersionChangeResetsThePhotosGateAndReadsOnce() async throws {
        let suite = "PhotosOutboxTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let version = OSAllocatedUnfairLock(initialState: "2.0.38")
        let metadata = JournalVersionMetadata(defaults: defaults) { _ in version.withLock { $0 } }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotosOutboxTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = MockWatchConnectivitySession()
        session.activationState = .activated
        let watchLink = WatchLink(
            session: session,
            receiver: nil,
            facts: WatchSourceFacts(defaults: defaults),
            phoneSessionHistoryStore: WatchPhoneSessionHistoryStore(
                fileURL: root.appendingPathComponent("history", isDirectory: true)
                    .appendingPathComponent(WatchPhoneSessionHistoryStore.historyFileName),
                clock: Date.init
            )
        )
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: root.appendingPathComponent("Transfers", isDirectory: true)),
            transport: TransferTransport(),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline"))
        )
        let endpoint = PhotosOutboxRig.endpoint
        let photos = PhotosOutboxTests.gate(capabilities: [PhotosOutboxWire.capability])
        let published = OSAllocatedUnfairLock<[SourceCapabilityGate.Capability]>(initialState: [])
        let gate = photos.gate
        // A wake stands in for the next photos pass, which asks the gate again.
        await gate.connect(wake: { _ = await gate.capability(at: endpoint) }, publish: { capability in
            published.withLock { $0.append(capability) }
        })

        SolstoneSwiftApp.wireJournalVersion(metadata, watchLink: watchLink, transferEngine: engine, photosGate: gate)
        metadata.setIdentity("pairing-a")
        await metadata.connected(localPort: 1)?.value
        try await Self.waitFor("the engine learns the version") { await engine.knownJournalVersion == "2.0.38" }
        try await Self.waitFor("settled") { await gate.capability(at: endpoint) == .listed }
        try await Task.sleep(for: .milliseconds(200))
        photos.reads.withLock { $0 = 0 }
        published.withLock { $0 = [] }

        version.withLock { $0 = "2.0.39" }
        await metadata.connected(localPort: 1)?.value
        try await Self.waitFor("read again") { photos.reads.withLock { $0 } == 1 }
        try await Self.waitFor("listed again") { published.withLock { $0 } == [.unknown, .listed] }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(photos.reads.withLock { $0 }, 1)
        XCTAssertEqual(published.withLock { $0 }, [.unknown, .listed])
    }

    // MARK: - the producer

    @MainActor
    func testCopiesAlreadyQueuedAreNeverExportedAgain() async {
        let rig = PhotosProducerRig()
        rig.outbox.update { $0.held = ["a", "b"]; $0.depth = 2 }
        rig.lease(["a", "b", "c"])
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.media.exportCalls.map { $0.id }, ["c"])
        XCTAssertEqual(rig.outbox.state.staged.map(\.assetID), ["c"])
        XCTAssertEqual(rig.transport.inner.copyUploads.count, 0)
        rig.close()
    }

    @MainActor
    func testItLeasesOnlyTheFreeSlots() async {
        let rig = PhotosProducerRig()
        rig.outbox.update { $0.depth = 20 }
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [12])

        let full = PhotosProducerRig()
        full.outbox.update { $0.depth = 32 }
        await full.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(full.transport.limits, [])
        full.outbox.update { $0.depth = 40 }
        await full.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(full.transport.limits, [])
        rig.close()
        full.close()
    }

    @MainActor
    func testAnUnknownCapabilityLeasesNothing() async {
        let rig = PhotosProducerRig()
        rig.outbox.update { $0.capability = .unknown }
        rig.lease(["a"])
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [])
        XCTAssertEqual(rig.media.exportCalls.count, 0)
        rig.close()
    }

    @MainActor
    func testWithoutTheCapabilityTheCopyRouteIsUnchanged() async {
        let rig = PhotosProducerRig()
        rig.outbox.update { $0.capability = .notListed }
        rig.lease(["a"])
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [PhotosLibraryWire.wantedBatchLimit])
        XCTAssertEqual(rig.transport.inner.copyUploads.map(\.assetID), ["a"])
        XCTAssertEqual(rig.outbox.state.staged.count, 0)
        rig.close()
    }

    @MainActor
    func testABackgroundGrantStagesThroughTheSendQueueWhenTheJournalTakesPhotosThere() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update { $0.depth = 20 }
        rig.lease((0..<20).map { "p\($0)" })
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.transport.limits, [12])
        XCTAssertEqual(rig.outbox.state.staged.map(\.assetID), (0..<12).map { "p\($0)" })
        XCTAssertEqual(rig.transport.inner.copyUploads.count, 0)
        XCTAssertGreaterThanOrEqual(rig.outbox.state.capabilityAsks, 1)
    }

    @MainActor
    func testABackgroundGrantWithoutTheIngestRouteCopiesAndSkipsQueuedPhotos() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update { $0.capability = .notListed; $0.held = ["queued"]; $0.depth = 1 }
        rig.lease(["queued", "other"])
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.transport.inner.copyUploads.map(\.assetID), ["other"])
        XCTAssertEqual(rig.media.exportCalls.map { $0.id }, ["other"])
        XCTAssertEqual(rig.outbox.state.staged.count, 0)
        XCTAssertEqual(rig.outbox.state.progressReads, 0, "the copy route does not wait on the send queue")
    }

    // MARK: - background grants on the send queue

    @MainActor
    func testAGrantWaitsForTheJournalsAnswerAboutTheIngestRoute() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update { $0.capabilitySequence = [.unknown, .unknown, .unknown] }
        rig.lease(["a"])
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.outbox.state.staged.map(\.assetID), ["a"])
        XCTAssertEqual(rig.transport.inner.copyUploads.count, 0)

        let silent = PhotosProducerRig()
        silent.photos.setForegroundActive(false)
        silent.outbox.update { $0.capability = .unknown }
        silent.lease(["a"])
        _ = await silent.photos.backgroundRefresh()
        XCTAssertEqual(silent.transport.limits, [], "no /wanted call without the journal's answer")
        XCTAssertEqual(silent.media.exportCalls.count, 0)
        XCTAssertEqual(silent.transport.inner.copyUploads.count, 0, "the copy route is no fallback")
        XCTAssertEqual(silent.outbox.state.progressReads, 0, "and the grant does not wait on the queue")
    }

    @MainActor
    func testCancellingAGrantWhileItWaitsForTheAnswerReturnsAtOnce() async throws {
        let rig = PhotosProducerRig(grantTiming: PhotosGrantTiming(
            settle: .milliseconds(20), retryHorizon: 30, inFlightGrace: 90,
            capabilityPoll: .milliseconds(50), capabilityWait: .seconds(5)
        ))
        rig.photos.setForegroundActive(false)
        rig.outbox.update { $0.capability = .unknown }
        let grant = Task { @MainActor in await rig.photos.backgroundRefresh() }
        try await Task.sleep(for: .milliseconds(150))
        let cancelledAt = ContinuousClock.now
        grant.cancel()
        _ = await grant.value
        XCTAssertLessThan(ContinuousClock.now - cancelledAt, .milliseconds(500))
        XCTAssertLessThanOrEqual(rig.outbox.state.capabilityAsks, 8)
        XCTAssertEqual(rig.transport.limits, [])
    }

    @MainActor
    func testAGrantAfterTheBreakerTrippedLeasesNothingAndWaitsForWhatIsQueued() async {
        let rig = PhotosProducerRig()
        // A foreground pass that left the journal with more to lease.
        rig.lease(["f"], remaining: 40)
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20])
        for _ in 0..<3 { rig.photos.noteOutboxAttention() }
        rig.photos.setForegroundActive(false)
        rig.outbox.update {
            $0.depth = 5
            $0.onRound = { state in state.depth = max(0, state.depth - 1); state.settled += 1 }
        }
        rig.lease(["x"], remaining: 40)
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.transport.limits, [20], "no /wanted call in the grant")
        XCTAssertEqual(rig.outbox.state.depth, 0, "the grant waited for the five to settle")
    }

    @MainActor
    func testAGrantStartingWithAFullWindowLeasesOnceWhenItFrees() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update {
            $0.depth = 32
            $0.onRound = { state in state.depth = max(0, state.depth - 4); state.settled += 4 }
        }
        rig.lease((0..<20).map { "p\($0)" }, remaining: 0)
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.transport.limits, [16], "nothing asked for until the window frees, then one lease")
        XCTAssertEqual(rig.outbox.state.staged.count, 16)
        let passes = rig.outbox.state.capabilityAsks
        let rounds = rig.outbox.state.progressReads - 1
        XCTAssertLessThanOrEqual(passes, rounds + 1, "never more than one pass a round")
    }

    func testTheGrantRoundRule() {
        func round(
            settled: Int = 5, inFlight: Int = 0, waiting: Int = 3, held: Bool = false, due: TimeInterval? = nil,
            since: TimeInterval = 0, starting: Bool = false
        ) -> PhotosGrantRound {
            evaluateGrantRound(
                previousSettled: 5,
                progress: PhotosSendProgress(
                    settled: settled, inFlight: inFlight, photosWaiting: waiting, endpointHeld: held, retryDueIn: due,
                    queueStarting: starting
                ),
                secondsSinceSettle: since, retryHorizon: 30, inFlightGrace: 90
            )
        }
        XCTAssertEqual(round(waiting: 0), .photosSent)
        XCTAssertEqual(round(settled: 6, waiting: 23), .progress, "a refill is not a stall when something settled")
        XCTAssertEqual(round(inFlight: 1), .progress)
        XCTAssertEqual(round(due: 10), .waitingOnRetry)
        XCTAssertEqual(round(held: true, due: 10), .stall)
        XCTAssertEqual(round(due: 60), .stall)
        XCTAssertEqual(round(due: -1), .stall, "an overdue retry a kick did not start is not about to move")
        XCTAssertEqual(round(), .stall, "a move to attention settles nothing")
        XCTAssertEqual(round(settled: 6), .progress)
        XCTAssertEqual(round(inFlight: 1, waiting: 0), .progress, "another source still sending is not photos sent")
        XCTAssertEqual(round(inFlight: 1, since: 91), .stall, "past its grace")
        XCTAssertEqual(round(inFlight: 1, held: true), .progress)
        XCTAssertEqual(round(starting: true), .queueStarting, "a launch still settling is not a stall")
        XCTAssertEqual(round(since: 91, starting: true), .stall, "a launch that never starts sending does not hold the grant")
        XCTAssertEqual(round(waiting: 0, starting: true), .photosSent)
    }

    @MainActor
    func testAGrantRefillsPageAfterPage() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update { $0.onRound = { state in state.depth = max(0, state.depth - 2); state.settled += 2 } }
        rig.lease((0..<20).map { "a\($0)" }, remaining: 60)
        rig.lease((0..<20).map { "b\($0)" }, remaining: 40)
        rig.lease((0..<20).map { "c\($0)" }, remaining: 0)
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.transport.limits, [20, 16, 16])
        XCTAssertEqual(rig.outbox.state.staged.count, 52)
        XCTAssertEqual(rig.outbox.state.depth, 0, "it ends once photos are sent")
        XCTAssertLessThanOrEqual(rig.outbox.state.capabilityAsks, rig.outbox.state.progressReads)
    }

    @MainActor
    func testAGrantKeepsGoingWhileOtherSourcesSettle() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update {
            $0.onRound = { state in
                state.settled += 1
                if state.settled >= 6 { state.depth = 0 }
            }
        }
        rig.lease((0..<20).map { "p\($0)" }, remaining: 5)
        rig.lease((0..<5).map { "q\($0)" }, remaining: 0)
        _ = await rig.photos.backgroundRefresh()
        // A refill while twenty were waiting would have asked for 12.
        XCTAssertEqual(rig.transport.limits, [20, 20], "nothing more asked for until the photos waiting fell")
        XCTAssertEqual(rig.outbox.state.progressReads, 8, "five rounds of another source's work, a refill, then photos sent")
    }

    @MainActor
    func testASlowUploadKeepsTheGrant() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update {
            $0.inFlight = 1
            $0.onRound = { state in
                if state.progressReads == 6 { state.inFlight = 0; state.depth = 0; state.settled += 1 }
            }
        }
        rig.lease(["slow"])
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.outbox.state.progressReads, 6)
        XCTAssertEqual(rig.outbox.state.depth, 0)
    }

    @MainActor
    func testAGrantEndsWhenNothingMoves() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.lease(["a", "b"], remaining: 0)
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.outbox.state.progressReads, 3, "the read on entry, then two stalled rounds")
        XCTAssertEqual(rig.transport.limits, [20])

        let retryLater = PhotosProducerRig()
        retryLater.photos.setForegroundActive(false)
        retryLater.outbox.update { $0.retryDueIn = 60 }
        retryLater.lease(["a"])
        _ = await retryLater.photos.backgroundRefresh()
        XCTAssertEqual(retryLater.outbox.state.progressReads, 3)

        let retrySoon = PhotosProducerRig()
        retrySoon.photos.setForegroundActive(false)
        retrySoon.outbox.update {
            $0.retryDueIn = 10
            $0.onRound = { state in if state.progressReads == 5 { state.depth = 0 } }
        }
        retrySoon.lease(["a"])
        _ = await retrySoon.photos.backgroundRefresh()
        XCTAssertEqual(retrySoon.outbox.state.progressReads, 5, "a retry due soon keeps the grant")

        let tooLong = PhotosProducerRig(grantTiming: PhotosGrantTiming(
            settle: .milliseconds(20), retryHorizon: 30, inFlightGrace: 0.1,
            capabilityPoll: .milliseconds(10), capabilityWait: .milliseconds(300)
        ))
        tooLong.photos.setForegroundActive(false)
        tooLong.outbox.update { $0.inFlight = 1 }
        tooLong.lease(["a"])
        let started = ContinuousClock.now
        _ = await tooLong.photos.backgroundRefresh()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "a transfer past its grace does not hold the grant")
    }

    @MainActor
    func testAPassThatStopsEarlyNeverSpins() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        let inner = rig.transport.inner
        // The journal is paused while the grant's first pass is out.
        rig.transport.afterWanted = {
            inner.dashboardSummary = PhotosJournalDashboardSummary(
                state: "paused", substate: "paused", attentionReason: nil,
                choice: .init(range: "all", canWiden: true),
                progress: .init(chosenTotal: 40, arrived: 0, inJournal: 0, waitingOnPhone: 40),
                scan: .init(itemsChecked: 40, itemsTotal: 40, paused: false)
            )
        }
        // Photos settle each round, so the grant lives long enough to try a refill.
        rig.outbox.update { $0.onRound = { state in state.depth = max(0, state.depth - 2); state.settled += 2 } }
        rig.lease((0..<20).map { "p\($0)" }, remaining: 40)
        rig.lease((0..<20).map { "q\($0)" }, remaining: 20)
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.transport.limits, [20], "paused by the journal: nothing more asked for")
        XCTAssertEqual(rig.photos.grantPasses, 1, "the pass that saw the pause leaves nothing more to lease")

        // The journal said it had more, then had nothing: that pass stops early, and no other follows.
        let empty = PhotosProducerRig()
        empty.photos.setForegroundActive(false)
        empty.outbox.update { $0.onRound = { state in state.depth = max(0, state.depth - 2); state.settled += 2 } }
        empty.lease((0..<20).map { "p\($0)" }, remaining: 40)
        _ = await empty.photos.backgroundRefresh()
        XCTAssertEqual(empty.transport.limits, [20, 16])
        XCTAssertEqual(empty.photos.grantPasses, 2, "one pass that leased, one that found an empty page, then none")
        XCTAssertEqual(empty.outbox.state.depth, 0, "the grant still waited for what was queued")
    }

    @MainActor
    func testAGateThatLosesItsAnswerMidGrantEndsTheGrantAfterOneWait() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update {
            $0.capabilitySequence = [.listed]
            $0.capability = .unknown
            // Photos keep settling, so the grant goes on past the pass that lost the answer.
            $0.onRound = { state in
                state.depth = max(0, min(state.depth, 10) - 1)
                state.settled += 1
            }
        }
        rig.lease((0..<20).map { "p\($0)" }, remaining: 40)
        let started = ContinuousClock.now
        _ = await rig.photos.backgroundRefresh()
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(1_500), "one wait, not one per pass")
        XCTAssertEqual(rig.transport.limits, [20])
        XCTAssertEqual(rig.photos.grantPasses, 2, "no pass after the one that found no answer")
        XCTAssertEqual(rig.outbox.state.depth, 0, "the grant stayed while photos settled")
    }

    @MainActor
    func testTheForegroundTakesOverFromAGrant() async throws {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update { $0.inFlight = 1 }
        rig.lease((0..<20).map { "p\($0)" }, remaining: 40)
        rig.lease((0..<20).map { "q\($0)" }, remaining: 0)
        let grant = Task { @MainActor in await rig.photos.backgroundRefresh() }
        while rig.outbox.state.progressReads < 2 { try await Task.sleep(for: .milliseconds(5)) }
        rig.outbox.update { $0.depth = 0 }
        rig.photos.setForegroundActive(true)
        _ = await grant.value
        XCTAssertEqual(rig.transport.limits, [20], "no grant pass after the foreground took over")
        XCTAssertEqual(rig.photos.grantPasses, 1)

        let flipped = PhotosProducerRig()
        flipped.photos.setForegroundActive(false)
        flipped.outbox.update { $0.inFlight = 1 }
        flipped.lease(["a"])
        let second = Task { @MainActor in await flipped.photos.backgroundRefresh() }
        while flipped.outbox.state.progressReads < 2 { try await Task.sleep(for: .milliseconds(5)) }
        flipped.photos.setForegroundActive(true)
        flipped.photos.setForegroundActive(false)
        _ = await second.value
        XCTAssertEqual(flipped.photos.grantPasses, 1, "a foreground visit ends the grant even once the app leaves again")
        rig.close()
    }

    @MainActor
    func testASecondGrantWhileOneRunsReturnsAtOnce() async throws {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        // Nineteen already waiting: the first grant asks for nothing more until they fall.
        rig.outbox.update { $0.inFlight = 1; $0.depth = 19 }
        rig.lease(["a"], remaining: 1)
        rig.lease(["b"], remaining: 0)
        let first = Task { @MainActor in await rig.photos.backgroundRefresh() }
        while rig.outbox.state.progressReads < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let reads = rig.outbox.state.progressReads
        let started = ContinuousClock.now
        let secondResult = await rig.photos.backgroundRefresh()
        XCTAssertTrue(secondResult)
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(100))
        XCTAssertLessThanOrEqual(rig.outbox.state.progressReads, reads + 2, "only one loop reads the queue")
        XCTAssertEqual(rig.photos.grantPasses, 1, "the second grant started no pass")
        rig.outbox.update { $0.depth = 1 }
        while rig.outbox.state.staged.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(rig.outbox.state.staged.map(\.assetID), ["a", "b"], "the first grant's refill still took the send queue")
        XCTAssertEqual(rig.photos.grantPasses, 2)
        first.cancel()
        _ = await first.value
    }

    @MainActor
    func testCancellingAGrantWhileItWaitsOnTheQueueReturnsAtOnce() async throws {
        let rig = PhotosProducerRig(grantTiming: PhotosGrantTiming(
            settle: .seconds(2), retryHorizon: 30, inFlightGrace: 90,
            capabilityPoll: .milliseconds(10), capabilityWait: .milliseconds(300)
        ))
        rig.photos.setForegroundActive(false)
        rig.lease(["a"], remaining: 0)
        let grant = Task { @MainActor in await rig.photos.backgroundRefresh() }
        while rig.outbox.state.kicks < 1 { try await Task.sleep(for: .milliseconds(5)) }
        let cancelledAt = ContinuousClock.now
        grant.cancel()
        _ = await grant.value
        XCTAssertLessThan(ContinuousClock.now - cancelledAt, .milliseconds(500))
        XCTAssertEqual(rig.outbox.state.staged.map(\.assetID), ["a"])
        XCTAssertEqual(rig.transport.limits, [20], "no pass after cancellation")
    }

    @MainActor
    func testAGrantSendsEveryPhotoThroughIngestEvenWhenTheJournalAnswersSlowly() async throws {
        let settle = Duration.milliseconds(100)
        let rig = try await PhotosOutboxRig(self, grantTiming: PhotosGrantTiming(
            settle: settle, retryHorizon: 30, inFlightGrace: 90,
            capabilityPoll: .milliseconds(20), capabilityWait: .seconds(5)
        ), gateDelay: .milliseconds(300))
        TransferURLProtocol.handler = { _, _ in nil }
        rig.photos.setForegroundActive(false)
        // Forty photos over three pages, each page sized to fit the window it is asked for.
        rig.lease((0..<20).map { "a\($0)" }, remaining: 20)
        rig.lease((0..<12).map { "b\($0)" }, remaining: 8)
        rig.lease((0..<8).map { "c\($0)" }, remaining: 0)
        let answering = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: settle * 3)
                TransferURLProtocol.completeHeld(2)
            }
        }
        defer { answering.cancel() }
        _ = await rig.photos.backgroundRefresh()
        let waitingAtReturn = await rig.outbox.depth()
        XCTAssertEqual(waitingAtReturn, 0, "the grant returned only once the queue held no photos")
        XCTAssertEqual(rig.transport.limits.count, 3)
        try await rig.waitFor("every photo delivered", timeout: .seconds(2)) { rig.delivered.withLock { $0.count } == 40 }
        try await rig.waitFor("counted", timeout: .seconds(2)) { rig.photos.document.sentCount == 40 }
        XCTAssertEqual(rig.transport.inner.copyUploads.filter { $0.status == "ok" }.count, 0, "no photo bytes on /copy")
        rig.close()
    }

    @MainActor
    func testAGrantOnAColdLaunchWaitsForTheQueueToStartSending() async throws {
        let settle = Duration.milliseconds(50)
        let rig = try await PhotosOutboxRig(self, start: false, grantTiming: PhotosGrantTiming(
            settle: settle, retryHorizon: 30, inFlightGrace: 90,
            capabilityPoll: .milliseconds(20), capabilityWait: .seconds(5)
        ))
        // The spool is read, but this launch has not let the queue send yet.
        try await rig.transfer.initialize()
        TransferURLProtocol.handler = { _, _ in nil }
        rig.photos.setForegroundActive(false)
        rig.lease((0..<5).map { "p\($0)" })
        let finished = OSAllocatedUnfairLock(initialState: false)
        let grant = Task { @MainActor in
            _ = await rig.photos.backgroundRefresh()
            finished.withLock { $0 = true }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while await rig.outbox.depth() < 5 {
            XCTAssertLessThan(ContinuousClock.now, deadline, "the grant staged its page")
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Three times the two rounds that would end a grant on a queue that has stopped.
        try await Task.sleep(for: settle * 6)
        XCTAssertFalse(finished.withLock { $0 }, "the grant waits for the queue to start")
        XCTAssertEqual(TransferURLProtocol.requests.count, 0, "nothing sent before the launch lets the queue send")
        await rig.transfer.enableDispatch()
        let answering = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: settle)
                TransferURLProtocol.completeHeld(5)
            }
        }
        defer { answering.cancel() }
        _ = await grant.value
        let left = await rig.outbox.depth()
        XCTAssertEqual(left, 0, "the grant held until the queue sent them")
        try await rig.waitFor("every photo delivered", timeout: .seconds(2)) { rig.delivered.withLock { $0.count } == 5 }
        rig.close()
    }

    @MainActor
    func testAGrantOnAJournalWithoutTheIngestRouteCopies() async throws {
        let rig = try await PhotosOutboxRig(self, capabilities: [], grantTiming: PhotosGrantTiming(
            settle: .milliseconds(50), retryHorizon: 30, inFlightGrace: 90,
            capabilityPoll: .milliseconds(20), capabilityWait: .seconds(5)
        ))
        rig.photos.setForegroundActive(false)
        rig.lease(["a", "b"])
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.transport.inner.copyUploads.map(\.assetID), ["a", "b"])
        XCTAssertEqual(rig.photos.outboxWaitingCount, 0)
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
        rig.close()
    }

    @MainActor
    func testThreeAttentionOutcomesInARowStopLeasingUntilTheNextForeground() async {
        let rig = PhotosProducerRig()
        for _ in 0..<3 { rig.photos.noteOutboxAttention() }
        rig.lease(["a"])
        await rig.photos.pollAndDeliverWantedCopies()
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [])
        rig.photos.setForegroundActive(false)
        rig.photos.setForegroundActive(true)
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20])
        rig.close()
    }

    @MainActor
    func testAttentionOutcomesSeparatedByDeliveriesKeepLeasing() async {
        let rig = PhotosProducerRig()
        rig.outbox.update { $0.depth = 30 }
        for index in 0..<3 {
            rig.photos.noteOutboxAttention()
            if index < 2 { rig.photos.noteOutboxDelivered(assetID: "d\(index)", successKind: .delivered(serverPath: nil, serverTimestamp: nil)) }
        }
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [2])

        // A journal change clears a stop as a foreground does.
        let stopped = PhotosProducerRig()
        for _ in 0..<3 { stopped.photos.noteOutboxAttention() }
        stopped.photos.noteJournalChanged()
        await stopped.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(stopped.transport.limits, [20])
        rig.close()
        stopped.close()
    }

    @MainActor
    func testAReconnectAfterAStopDoesNotLeaseButAJournalChangeDoes() async {
        let rig = PhotosProducerRig()
        for _ in 0..<3 { rig.photos.noteOutboxAttention() }
        // A reconnect: the gate starts over for the new endpoint and answers again.
        rig.photos.noteIngestCapability(.unknown)
        rig.photos.noteIngestCapability(.listed)
        await Task.yield()
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [])
        try? await Task.sleep(for: .milliseconds(100))
        rig.photos.noteJournalChanged()
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20])
        rig.close()
    }

    func testTheGateReportsAJournalChangeButNotAMovedEndpoint() async throws {
        let counted = PhotosOutboxTests.gate(capabilities: [PhotosOutboxWire.capability])
        let changes = OSAllocatedUnfairLock(initialState: 0)
        await counted.gate.connect(wake: {}, publish: { _ in }, journalChanged: { changes.withLock { $0 += 1 } })
        _ = await counted.gate.capability(at: PhotosOutboxRig.endpoint)
        try await Self.waitFor("read") { await counted.gate.capability(at: PhotosOutboxRig.endpoint) == .listed }
        let moved = TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7072")!, port: 7072)
        let atMoved = await counted.gate.capability(at: moved)
        XCTAssertEqual(atMoved, .unknown, "a new endpoint starts over")
        XCTAssertEqual(changes.withLock { $0 }, 0)
        await counted.gate.journalChanged(identity: "journal-a", version: "2")
        await counted.gate.journalChanged(identity: "journal-a", version: "2")
        XCTAssertEqual(changes.withLock { $0 }, 1)
        await counted.gate.journalChanged(identity: "journal-a", version: "3")
        await counted.gate.journalChanged(identity: "journal-b", version: "3")
        XCTAssertEqual(changes.withLock { $0 }, 3)
    }

    @MainActor
    func testCopiesThatCannotBeStagedStopLeasingAfterThree() async {
        let rig = PhotosProducerRig()
        rig.outbox.update { $0.stageFails = true }
        rig.lease(["a", "b", "c"])
        rig.lease(["d"])
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20])
        XCTAssertEqual(rig.outbox.state.staged.count, 0)
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20], "stopped after three in a row")
        XCTAssertEqual(rig.transport.inner.copyUploads.count, 0, "and never sent by the copy route instead")
        rig.close()
    }

    @MainActor
    func testAPassStartedInTheForegroundDoesNotRunAfterTheAppLeavesIt() async throws {
        let rig = PhotosProducerRig()
        rig.lease(["a"])
        rig.outbox.update { $0.depthDelay = .milliseconds(200) }
        rig.photos.noteOutboxDelivered(assetID: "d", successKind: .delivered(serverPath: nil, serverTimestamp: nil))
        rig.photos.setForegroundActive(false)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(rig.transport.limits, [])
        XCTAssertEqual(rig.media.exportCalls.count, 0)
        XCTAssertEqual(rig.photos.document.sentCount, 1)

        let published = PhotosProducerRig()
        published.lease(["a"])
        published.photos.noteIngestCapability(.listed)
        published.photos.setForegroundActive(false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(published.transport.limits, [])
        XCTAssertEqual(published.media.exportCalls.count, 0)
    }

    @MainActor
    func testABackgroundGrantCopiesNothingUntilTheQueueHasLoaded() async {
        let rig = PhotosProducerRig()
        rig.photos.setForegroundActive(false)
        rig.outbox.update { $0.loaded = false }
        rig.lease(["queued", "other"])
        _ = await rig.photos.backgroundRefresh()
        XCTAssertEqual(rig.transport.limits, [], "nothing leased")
        XCTAssertEqual(rig.transport.inner.copyUploads.count, 0)
        XCTAssertEqual(rig.media.exportCalls.count, 0)
    }

    @MainActor
    func testRefusalsSpreadOverTimeDoNotFillTheWindow() async throws {
        let rig = try await PhotosOutboxRig(self)
        let refused = Set((0..<32).map { PhotosOutboxWire.itemID(assetID: "bad-\($0)") })
        TransferURLProtocol.handler = { request, body in
            if let itemID = Self.boundaryItemID(from: request), refused.contains(itemID) {
                return (Self.response(for: request, statusCode: 400), Data(#"{"error":"x","reason_code":"envelope_invalid"}"#.utf8))
            }
            return (
                Self.response(for: request, statusCode: 200),
                transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))
            )
        }
        await rig.prime()
        for index in 0..<32 {
            try await rig.stage(["bad-\(index)"])
            try await rig.waitFor("refused \(index)") { await rig.transfer.snapshot().counters.attentionCount == index + 1 }
            try await rig.stage(["good-\(index)"])
            try await rig.waitFor("delivered \(index)") { rig.photos.document.sentCount == index + 1 }
        }
        let paced = await rig.transfer.itemSnapshots(sourceKey: PhotosLibraryWire.sourceKey).filter(\.refusalPaced).count
        XCTAssertEqual(paced, 32)
        try await Task.sleep(for: .milliseconds(300))
        rig.lease(["next"])
        let before = rig.transport.limits.count
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits.count, before + 1)
        XCTAssertEqual(rig.transport.limits.last, 20)
        XCTAssertEqual(rig.media.exportCalls.map { $0.id }.last, "next")
        rig.close()
    }

    @MainActor
    func testRefusedSendsStopLeasingAfterThreeAndANewForegroundLeasesOnceMore() async throws {
        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = Self.answering(status: 400, body: Data(#"{"error":"x","reason_code":"envelope_invalid"}"#.utf8))
        await rig.prime()
        rig.lease((0..<20).map { "first-\($0)" })
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20])
        try await rig.waitFor("all refused") { await rig.transfer.snapshot().counters.attentionCount == 20 }
        try await rig.waitFor("every refusal reached the producer") { rig.attention.withLock { $0 } == 20 }

        rig.lease((0..<20).map { "second-\($0)" })
        await rig.photos.pollAndDeliverWantedCopies()
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20], "stopped for the rest of this foreground")

        rig.photos.setForegroundActive(false)
        rig.photos.setForegroundActive(true)
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20, 20], "paced refusals leave the window free")
        try await rig.waitFor("refused again") { await rig.transfer.snapshot().counters.attentionCount == 40 }
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20, 20], "and the next three in a row stop it again")
        let items = await rig.transfer.itemSnapshots(sourceKey: PhotosLibraryWire.sourceKey)
        XCTAssertEqual(items.count, 40)
        XCTAssertTrue(items.allSatisfy { $0.state == .attention && $0.refusalPaced })
        rig.close()
    }

    @MainActor
    func testPassesBeforeAnyAnswerNeverQueueMoreThanTheWindow() async throws {
        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = { _, _ in nil }
        await rig.prime()
        rig.lease((0..<20).map { "first-\($0)" })
        rig.lease((0..<20).map { "second-\($0)" })
        rig.lease((0..<20).map { "third-\($0)" })
        for _ in 0..<3 {
            await rig.photos.pollAndDeliverWantedCopies()
            let count = await rig.transfer.itemSnapshots(sourceKey: PhotosLibraryWire.sourceKey).count
            XCTAssertLessThanOrEqual(count, 32)
        }
        XCTAssertEqual(rig.transport.limits, [20, 12])
        let count = await rig.transfer.itemSnapshots(sourceKey: PhotosLibraryWire.sourceKey).count
        XCTAssertEqual(count, 32)
        rig.close()
    }

    @MainActor
    func testADeliveryInTheForegroundRecordsThePhotoAndAsksForMoreOnce() async throws {
        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = { _, _ in nil }
        await rig.prime()
        rig.lease(["a"])
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [20])
        try await rig.waitFor("sending") { TransferURLProtocol.requests.count == 1 }
        TransferURLProtocol.completeHeld(1)
        try await rig.waitFor("delivered") { rig.photos.document.sentCount == 1 }
        try await rig.waitFor("asked for more") { rig.transport.limits.count == 2 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.transport.limits, [20, 20])
        XCTAssertEqual(rig.photos.document.sentCount, 1)
        guard case .ready(let snapshot) = rig.intake.load() else { return XCTFail("intake unreadable") }
        XCTAssertEqual(snapshot.photos.total, 1)
        rig.close()
    }

    @MainActor
    func testADeliveryDuringTheAppBackgroundDrainAsksForNothing() async throws {
        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = { _, _ in nil }
        await rig.prime()
        rig.lease(["a"])
        await rig.photos.pollAndDeliverWantedCopies()
        try await rig.waitFor("sending") { TransferURLProtocol.requests.count == 1 }
        rig.photos.setForegroundActive(false)
        let exports = rig.media.exportCalls.count
        TransferURLProtocol.completeHeld(1)
        try await rig.waitFor("delivered") { rig.photos.document.sentCount == 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.transport.limits, [20])
        XCTAssertEqual(rig.media.exportCalls.count, exports)
        rig.close()
    }

    @MainActor
    func testANotWantedAnswerBumpsNothingAndAsksForNothing() async throws {
        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = { _, _ in nil }
        await rig.prime()
        rig.lease(["a"])
        await rig.photos.pollAndDeliverWantedCopies()
        try await rig.waitFor("sending") { TransferURLProtocol.requests.count == 1 }
        TransferURLProtocol.completeHeld(1, statusCode: 409, data: Data(#"{"error":"x","reason_code":"photo_not_wanted"}"#.utf8))
        try await rig.waitFor("removed") { rig.delivered.withLock { $0.count } == 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.delivered.withLock { $0 }, [.removedInJournal])
        XCTAssertEqual(rig.photos.document.sentCount, 0)
        XCTAssertEqual(rig.transport.limits, [20], "nothing before the next scheduled check")
        guard case .ready(let snapshot) = rig.intake.load() else { return XCTFail("intake unreadable") }
        XCTAssertEqual(snapshot.photos.total, 0)
        rig.close()
    }

    @MainActor
    func testWithTheQueueNotLoadedInTimeNothingIsLeasedOrExported() async throws {
        let rig = try await PhotosOutboxRig(self, start: false, loadTimeout: .milliseconds(300))
        await rig.prime()
        rig.lease(["a"])
        await rig.photos.pollAndDeliverWantedCopies()
        XCTAssertEqual(rig.transport.limits, [])
        XCTAssertEqual(rig.media.exportCalls.count, 0)
        rig.close()
    }

    // MARK: - what Finish Syncing and the app-background drain count

    @MainActor
    func testListedPhotosCountAsSendableAndTheDrainSendsThemThenEnds() async throws {
        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = { _, _ in nil }
        await rig.prime()
        rig.photos.noteIngestCapability(.listed)
        try await rig.stage(["a", "b"])
        try await rig.waitFor("queued") { rig.photos.outboxWaitingCount == 2 }
        XCTAssertEqual(rig.totals().pending, 2)
        XCTAssertEqual(rig.sendableTotals().pending, 2)
        XCTAssertEqual(rig.otherTotals().pending, 0, "photos are counted once, as photos")

        let handle = CalendarFinishSyncingHandle()
        let coordinator = rig.coordinator()
        let answer = Task { @MainActor in
            try await rig.waitFor("sending") { TransferURLProtocol.requests.count == 2 }
            TransferURLProtocol.handler = Self.accepting()
            TransferURLProtocol.completeHeld(2)
        }
        await coordinator.runTask(handle)
        try await answer.value
        XCTAssertEqual(coordinator.lastOutcome, .completed)
        XCTAssertEqual(handle.completedSuccess, true)
        XCTAssertEqual(rig.photos.document.sentCount, 2)
        XCTAssertEqual(rig.totals().pending, 0)
        rig.close()
    }

    @MainActor
    func testAPhotoUploadTheJournalAnswersSlowlyKeepsTheDrain() async throws {
        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = { _, _ in nil }
        await rig.prime()
        rig.photos.noteIngestCapability(.listed)
        try await rig.stage(["a", "b"])
        try await rig.waitFor("queued") { rig.photos.outboxWaitingCount == 2 }

        let settle = Duration.milliseconds(100)
        let handle = CalendarFinishSyncingHandle()
        let coordinator = rig.coordinator(settle: settle)
        let answer = Task { @MainActor in
            try await rig.waitFor("sending") { TransferURLProtocol.requests.count == 2 }
            XCTAssertGreaterThan(uploadInFlight(mirror: rig.mirror), 0, "the photos count as being sent")
            // Ten rounds with nothing settled: the drain stays because the photos are still out.
            try await Task.sleep(for: settle * 10)
            TransferURLProtocol.handler = Self.accepting()
            TransferURLProtocol.completeHeld(2)
        }
        await coordinator.runTask(handle)
        try await answer.value
        XCTAssertEqual(coordinator.lastOutcome, .completed)
        XCTAssertEqual(rig.photos.document.sentCount, 2)
        rig.close()
    }

    @MainActor
    func testUnlistedPhotosAreUnsendableAndTheDrainEndsAtOnce() async throws {
        let rig = try await PhotosOutboxRig(self, capabilities: [])
        await rig.prime()
        rig.photos.noteIngestCapability(.notListed)
        try await rig.stage(["a", "b"])
        try await rig.waitFor("queued") { rig.photos.outboxWaitingCount == 2 }
        XCTAssertEqual(rig.photos.outboxUnsendableCount, 2)
        XCTAssertEqual(rig.totals().pending, 2)
        XCTAssertEqual(rig.sendableTotals().pending, 0)

        let settle = Duration.seconds(5)
        let handle = CalendarFinishSyncingHandle()
        let coordinator = rig.coordinator(settle: settle)
        let started = ContinuousClock.now
        await coordinator.runTask(handle)
        XCTAssertLessThan(ContinuousClock.now - started, settle)
        XCTAssertEqual(coordinator.lastOutcome, .paused)
        XCTAssertEqual(handle.completedSuccess, false)
        XCTAssertEqual(TransferURLProtocol.requests.count, 0)
        rig.close()
    }

    @MainActor
    func testAPhotoInAttentionLeavesTheSendableTotalsAsTheyWereWithoutIt() async throws {
        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = Self.answering(status: 400, body: Data(#"{"error":"x","reason_code":"envelope_invalid"}"#.utf8))
        await rig.prime()
        rig.photos.noteIngestCapability(.listed)
        let without = rig.sendableTotals()
        XCTAssertEqual(without.pending, 0)
        XCTAssertEqual(without.failed, 0)
        try await rig.stage(["a"])
        try await rig.waitFor("refused") { await rig.transfer.snapshot().counters.attentionCount == 1 }
        try await rig.waitFor("mirrored") { rig.mirror.sources[PhotosLibraryWire.sourceKey]?.attentionCount == 1 }
        let with = rig.sendableTotals()
        XCTAssertEqual(with.pending, without.pending)
        XCTAssertEqual(with.failed, without.failed)
        rig.close()
    }

    @MainActor
    func testWithNoPhotosEveryTotalIsWhatItWas() async throws {
        let rig = try await PhotosOutboxRig(self)
        await rig.prime()
        rig.photos.noteIngestCapability(.listed)
        XCTAssertEqual(rig.photos.outboxWaitingCount, 0)
        XCTAssertEqual(rig.photos.outboxUnsendableCount, 0)
        let before = rig.otherTotals()
        let sendableBefore = rig.otherSendableTotals()
        XCTAssertEqual(before.pending, 0)
        XCTAssertEqual(before.failed, 0)
        XCTAssertEqual(rig.totals().pending, before.pending)
        XCTAssertEqual(rig.totals().failed, before.failed)
        XCTAssertEqual(rig.sendableTotals().pending, sendableBefore.pending)
        XCTAssertEqual(rig.sendableTotals().failed, sendableBefore.failed)
        XCTAssertEqual(
            uploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, screenshotsPending: 3, foldersPending: 2).pending,
            5
        )
        XCTAssertEqual(
            sendableUploadTotals(
                mobileSegment: rig.mobile, watch: rig.watch, share: rig.share,
                screenshotsPending: 3, screenshotsUnsendable: 1, foldersPending: 2, foldersUnsendable: 2
            ).pending,
            2
        )
        rig.close()
    }
}

// MARK: - helpers

extension PhotosOutboxTests {
    static func response(for request: URLRequest, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
    }

    static func answering(status: Int, body: Data) -> TransferURLProtocol.Handler {
        { request, _ in (Self.response(for: request, statusCode: status), body) }
    }

    static func accepting() -> TransferURLProtocol.Handler {
        { request, body in
            (
                Self.response(for: request, statusCode: 200),
                transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))
            )
        }
    }

    static func boundaryItemID(from request: URLRequest) -> UUID? {
        guard let contentType = request.value(forHTTPHeaderField: "Content-Type"),
              let range = contentType.range(of: "boundary=Boundary-")
        else { return nil }
        return UUID(uuidString: String(contentType[range.upperBound...]))
    }

    static func editingDescriptor(_ receipt: [String: Any], _ edit: (inout [String: Any]) -> Void) -> [String: Any] {
        var receipt = receipt
        var descriptors = receipt["file_descriptors"] as? [[String: Any]] ?? []
        if !descriptors.isEmpty { edit(&descriptors[0]) }
        receipt["file_descriptors"] = descriptors
        return receipt
    }

    static func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    static func envelope(_ body: Data) -> [String: Any]? {
        let text = Self.text(body)
        guard let range = text.range(of: "name=\"envelope\"\r\n\r\n"),
              let end = text[range.upperBound...].range(of: "\r\n--")
        else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[range.upperBound..<end.lowerBound].utf8)) as? [String: Any]
    }

    struct CountedGate {
        let gate: SourceCapabilityGate
        let reads: OSAllocatedUnfairLock<Int>
    }

    static func gate(
        capabilities: [String],
        sourceKey: String = PhotosLibraryWire.sourceKey,
        capability: String = PhotosOutboxWire.capability,
        delay: Duration = .zero
    ) -> CountedGate {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let gate = SourceCapabilityGate(
            sourceKey: sourceKey,
            capability: capability,
            read: { _ in
                reads.withLock { $0 += 1 }
                if delay > .zero { try? await Task.sleep(for: delay) }
                return .read(version: "2", capabilities: capabilities)
            },
            retryDelay: .seconds(3_600)
        )
        return CountedGate(gate: gate, reads: reads)
    }

    static func waitFor(
        _ label: String,
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out waiting for \(label)", file: file, line: line)
        throw CancellationError()
    }

    @MainActor
    func testClearQueuedWaitsForColdSpoolLoadDropsOnlyPhotosAndAllowsRestaging() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotosOutboxClearQueued-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let spoolRoot = root.appendingPathComponent("Transfers", isDirectory: true)
        let stagingRoot = root.appendingPathComponent("PhotosStaging", isDirectory: true)

        // Seed persisted spool with both a photos item and a screenshots item while paused.
        let seedEngine = TransferEngine(
            spool: TransferSpool(rootURL: spoolRoot),
            transport: TransferTransport(),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline"))
        )
        await seedEngine.pause()
        try await seedEngine.initialize()

        let photoCopy = PhotosOutboxCopy(
            assetID: "asset-cold-1",
            cloudID: "cloud-cold-1",
            jpeg: Data("photo-bytes".utf8),
            capturedAt: "2026-12-01T12:00:00Z"
        )
        let photoCopy2 = PhotosOutboxCopy(
            assetID: "asset-cold-2",
            cloudID: "cloud-cold-2",
            jpeg: Data("photo-bytes-2".utf8),
            capturedAt: "2026-12-01T12:01:00Z"
        )
        let seedGate = PhotosOutboxTests.gate(capabilities: [PhotosOutboxWire.capability]).gate
        let seedOutbox = PhotosTransferOutbox(
            engine: seedEngine,
            gate: seedGate,
            stagingURL: stagingRoot,
            endpoint: { PhotosOutboxRig.endpoint }
        )
        try await seedOutbox.stage(photoCopy)
        try await seedOutbox.stage(photoCopy2)

        let png = Data("screenshot-bytes".utf8)
        let shotHash = ScreenshotsWire.sha256Hex(png)
        let shotUpload = ScreenshotsUpload(
            localIdentifier: "shot-cold-1",
            itemID: ScreenshotsWire.itemID(forHash: shotHash),
            bytes: png,
            filename: ScreenshotsWire.filename(ext: "png"),
            contentType: "image/png",
            hash: shotHash,
            capturedAt: "2026-12-01T12:05:00Z",
            day: "20261201",
            segment: "120500_1",
            offsetSeconds: 0,
            timeZoneIdentifier: "UTC",
            created: Date(timeIntervalSince1970: 1_796_126_700)
        )
        _ = try await seedEngine.enqueue(
            manifest: ScreenshotsTransfer.manifest(for: shotUpload),
            payloads: [ScreenshotsTransfer.partID: png]
        )

        // Cold launch: new TransferEngine has NOT initialized yet.
        let coldEngine = TransferEngine(
            spool: TransferSpool(rootURL: spoolRoot),
            transport: TransferTransport(),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline"))
        )
        await coldEngine.pause()
        let coldOutbox = PhotosTransferOutbox(
            engine: coldEngine,
            gate: PhotosOutboxTests.gate(capabilities: [PhotosOutboxWire.capability]).gate,
            stagingURL: stagingRoot,
            endpoint: { PhotosOutboxRig.endpoint }
        )

        // Start clearQueued() BEFORE coldEngine.initialize() runs, then initialize concurrently.
        let isInitBefore = await coldEngine.isInitializedForLaunch
        XCTAssertFalse(isInitBefore)
        let clearTask = Task { await coldOutbox.clearQueued() }
        try await Task.sleep(for: .milliseconds(50))
        try await coldEngine.initialize()
        await clearTask.value

        let remainingPhotos = await coldEngine.itemSnapshots(sourceKey: PhotosLibraryWire.sourceKey)
        let remainingShots = await coldEngine.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertTrue(remainingPhotos.isEmpty, "clearQueued must drop persisted photos after spool loads")
        XCTAssertEqual(remainingShots.count, 1, "clearQueued must not touch non-photos items")

        // Re-staging the same assetID after clearQueued must succeed and clear droppedItemIDs
        // so orderedCandidates will not silently skip the re-staged item on re-enable.
        let photoItemID = PhotosOutboxWire.itemID(assetID: "asset-cold-1")
        let droppedBeforeRestage = await coldEngine.droppedItemIDs.contains(photoItemID)
        XCTAssertTrue(droppedBeforeRestage)
        try await coldOutbox.stage(photoCopy)
        let restaged = await coldOutbox.holds(assetID: "asset-cold-1")
        XCTAssertTrue(restaged)
        let droppedAfterRestage = await coldEngine.droppedItemIDs.contains(photoItemID)
        XCTAssertFalse(droppedAfterRestage, "re-staging after clearQueued must clear droppedItemIDs")
    }

    @MainActor
    func testPairingResetClearsPhotosAttentionSoNewJournalIsNotPoisoned() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }

        let rig = try await PhotosOutboxRig(self)
        TransferURLProtocol.handler = { request, _ in
            (
                transferTestResponse(for: request, statusCode: 400),
                Data(#"{"error":"refused","reason_code":"envelope_invalid"}"#.utf8)
            )
        }
        let itemID = try await rig.stageOne(assetID: "journal-a-refused", jpeg: Data("jpeg-refused".utf8))
        try await rig.expect("attention", itemID: itemID, label: "journal A refuses photo", paced: nil)

        try await rig.waitFor("mirror reflects photos attention") {
            (rig.mirror.sources[PhotosLibraryWire.sourceKey]?.attentionCount ?? 0) == 1
        }
        let waiting = WaitingSources(
            mobileSegment: rig.mobile,
            watch: rig.watch,
            share: rig.share,
            photos: { rig.photos.outboxWaitingCount },
            hasRefusedItem: {
                rig.photos.document.enabled
                    && (rig.mirror.sources[PhotosLibraryWire.sourceKey]?.attentionCount ?? 0) > 0
            },
            journalHasTakenIn: { true }
        )
        XCTAssertEqual(waiting.current.quiet, .nothingYet)

        // Pairing switch resets Photos Library AND clears the outbox (including attention items).
        rig.photos.restartFirstSetup()
        await rig.outbox.clearQueued()
        try await rig.waitFor("mirror drops photos attention on pairing switch") {
            (rig.mirror.sources[PhotosLibraryWire.sourceKey]?.attentionCount ?? 0) == 0
        }

        // Re-enabling on Journal B must not inherit Journal A's refusal.
        let reenabled = await rig.photos.enableAndScan()
        XCTAssertTrue(reenabled)
        XCTAssertTrue(rig.photos.document.enabled)
        XCTAssertEqual(waiting.current.quiet, .caughtUp)
        rig.close()
    }
}

/// The journal's lease endpoint, recording how many copies each lease asked for.
nonisolated final class PhotosLeaseTransport: PhotosLibraryTransport, @unchecked Sendable {
    let inner = PhotosLibraryTests.FakeTransport()
    private let recorded = OSAllocatedUnfairLock<[Int]>(initialState: [])
    /// Runs after each `/wanted` answer, as the journal changing its mind mid-pass.
    var afterWanted: (@Sendable () -> Void)?

    var limits: [Int] { self.recorded.withLock { $0 } }

    func checkCapability() async -> Bool? { await self.inner.checkCapability() }
    func postScanStart(_ payload: PhotosScanStartPayload) async throws { try await self.inner.postScanStart(payload) }
    func postScanBatch(_ payload: PhotosScanBatchPayload) async throws { try await self.inner.postScanBatch(payload) }
    func postScanFinish(_ payload: PhotosScanFinishPayload) async throws { try await self.inner.postScanFinish(payload) }
    func postScanChanges(_ payload: PhotosScanChangesPayload) async throws { try await self.inner.postScanChanges(payload) }
    func postStatus(_ payload: PhotosDeviceStatusPayload) async throws { try await self.inner.postStatus(payload) }
    func postCopy(_ payload: PhotosCopyUploadPayload) async throws -> PhotosCopyReceipt { try await self.inner.postCopy(payload) }
    func fetchDashboardState() async -> PhotosJournalDashboardSummary? { await self.inner.fetchDashboardState() }
    func fetchDashboardStateResult() async -> PhotosDashboardFetchResult { await self.inner.fetchDashboardStateResult() }
    func postPause() async throws { try await self.inner.postPause() }
    func postResume() async throws { try await self.inner.postResume() }

    func fetchWanted(limit: Int) async throws -> PhotosWantedResponse {
        self.recorded.withLock { $0.append(limit) }
        // Like the journal, a lease never hands out more than it was asked for.
        let response = try await self.inner.fetchWanted(limit: limit)
        self.afterWanted?()
        return PhotosWantedResponse(
            paused: response.paused,
            range: response.range,
            wanted: Array(response.wanted.prefix(limit)),
            remaining: response.remaining,
            backpressured: response.backpressured
        )
    }
}

/// A send queue the test sets: what it holds, how deep it is, and what the journal said.
nonisolated final class FakePhotosOutbox: PhotosOutbox, @unchecked Sendable {
    struct State {
        var capability: PhotosIngestCapability = .listed
        var loaded = true
        var depth = 0
        var held: Set<String> = []
        var staged: [PhotosOutboxCopy] = []
        var capabilityAsks = 0
        var stageFails = false
        var depthDelay: Duration = .zero
        /// Answers to the next capability asks, before `capability` applies.
        var capabilitySequence: [PhotosIngestCapability] = []
        var settled = 0
        var inFlight = 0
        var endpointHeld = false
        var retryDueIn: TimeInterval?
        var kicks = 0
        var progressReads = 0
        /// Runs on each progress read before it is taken, as one round of the send queue's work.
        var onRound: (@Sendable (inout State) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var state: State { self.lock.withLock { $0 } }

    func update(_ change: (inout State) -> Void) {
        self.lock.withLockUnchecked { change(&$0) }
    }

    func awaitSpoolLoaded() async -> Bool { self.lock.withLock { $0.loaded } }
    func depth() async -> Int {
        let delay = self.lock.withLock { $0.depthDelay }
        if delay > .zero { try? await Task.sleep(for: delay) }
        return self.lock.withLock { $0.depth }
    }
    func holds(assetID: String) async -> Bool { self.lock.withLock { $0.held.contains(assetID) } }

    func stage(_ copy: PhotosOutboxCopy) async throws {
        if self.lock.withLock({ $0.stageFails }) { throw CocoaError(.fileWriteOutOfSpace) }
        self.lock.withLock {
            $0.staged.append(copy)
            $0.held.insert(copy.assetID)
            $0.depth += 1
        }
    }

    func ingestCapability() async -> PhotosIngestCapability {
        self.lock.withLock {
            $0.capabilityAsks += 1
            if !$0.capabilitySequence.isEmpty { return $0.capabilitySequence.removeFirst() }
            return $0.capability
        }
    }

    func kick() async {
        self.lock.withLock { $0.kicks += 1 }
    }

    func sendProgress() async -> PhotosSendProgress {
        self.lock.withLockUnchecked { state in
            state.progressReads += 1
            if state.progressReads > 1, let onRound = state.onRound { onRound(&state) }
            return PhotosSendProgress(
                settled: state.settled,
                inFlight: state.inFlight,
                photosWaiting: state.depth,
                endpointHeld: state.endpointHeld,
                retryDueIn: state.retryDueIn
            )
        }
    }
}

/// The photos engine over a fake send queue.
@MainActor
final class PhotosProducerRig {
    let media = PhotosLibraryTests.FakeMedia()
    let transport = PhotosLeaseTransport()
    let outbox = FakePhotosOutbox()
    let photos: PhotosLibraryEngine

    static let fastGrant = PhotosGrantTiming(
        settle: .milliseconds(20), retryHorizon: 30, inFlightGrace: 90,
        capabilityPoll: .milliseconds(10), capabilityWait: .milliseconds(300)
    )

    init(grantTiming: PhotosGrantTiming = PhotosProducerRig.fastGrant) {
        let store = PhotosLibraryStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotosProducerRig-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("state.json"))
        store.document = .init(everEnabled: true, enabled: true, scanComplete: true)
        self.photos = PhotosLibraryEngine(
            media: self.media, store: store, transport: self.transport, outbox: self.outbox, grantTiming: grantTiming
        )
        self.photos.isPaired = { true }
    }

    func lease(_ ids: [String], remaining: Int = 0) {
        for id in ids {
            self.media.exportResults[id] = .jpeg(Data("jpeg-\(id)".utf8))
        }
        self.transport.inner.wantedQueue.append(PhotosWantedResponse(
            paused: false,
            range: "all",
            wanted: ids.map { PhotosWantedItem(assetID: $0, cloudID: nil, maxEdge: 512, capturedAt: nil, reasonKind: "keep") },
            remaining: remaining
        ))
    }

    func close() {
        self.photos.setForegroundActive(false)
    }
}

/// The photos engine over a real send queue, a stub journal and the photos gate.
@MainActor
final class PhotosOutboxRig {
    nonisolated static let endpoint = TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!, port: 7071)

    let root: URL
    let report: CalendarReportBox
    let gate: SourceCapabilityGate
    let transfer: TransferEngine
    let mirror: TransferStatusMirror
    let outbox: PhotosTransferOutbox
    let media = PhotosLibraryTests.FakeMedia()
    let transport = PhotosLeaseTransport()
    let intake: SourceIntakeStore
    let photos: PhotosLibraryEngine
    let mobile: MobileSegmentTransferHolder
    let watch: WatchUploaderHolder
    let share: ShareTransferHolder
    let delivered = OSAllocatedUnfairLock<[TransferSuccessKind]>(initialState: [])
    let attention = OSAllocatedUnfairLock(initialState: 0)

    nonisolated static func manifest(sourceKey: String) -> TransferManifest {
        TransferManifest(
            itemID: UUID(),
            source: sourceKey,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .low, sourceKey: sourceKey),
            payloadParts: [],
            endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest")
        )
    }

    init(
        _ test: XCTestCase,
        capabilities: [String] = [PhotosOutboxWire.capability],
        start: Bool = true,
        loadTimeout: Duration = .seconds(10),
        grantTiming: PhotosGrantTiming = PhotosGrantTiming(),
        gateDelay: Duration = .zero
    ) async throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotosOutboxRig-\(UUID().uuidString)", isDirectory: true)
        let report = CalendarReportBox(.read(version: "2.1.0", capabilities: capabilities))
        self.report = report
        self.gate = SourceCapabilityGate(
            sourceKey: PhotosLibraryWire.sourceKey,
            capability: PhotosOutboxWire.capability,
            read: { _ in
                if gateDelay > .zero { try? await Task.sleep(for: gateDelay) }
                return report.read()
            },
            retryDelay: .milliseconds(100)
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransferURLProtocol.self]
        self.mirror = TransferStatusMirror()
        self.transfer = TransferEngine(
            spool: TransferSpool(rootURL: self.root.appendingPathComponent("Transfers", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: configuration),
            endpointResolver: TransferEndpointResolverStub(.available(Self.endpoint)),
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [30], maxDelay: 300)),
            clock: FakeTransferClock(wall: Date()),
            statusMirror: self.mirror,
            sourceGate: SafariBrowserSourceGate(
                calendar: CalendarTransfer.makeGate(read: { _ in report.read() }),
                photos: self.gate
            )
        )
        self.outbox = PhotosTransferOutbox(
            engine: self.transfer,
            gate: self.gate,
            stagingURL: self.root.appendingPathComponent("staging", isDirectory: true),
            endpoint: { Self.endpoint },
            loadTimeout: loadTimeout
        )
        self.intake = SourceIntakeStore(containerRoot: self.root.appendingPathComponent("intake", isDirectory: true))
        let store = PhotosLibraryStore(fileURL: self.root.appendingPathComponent("photos", isDirectory: true).appendingPathComponent("state.json"))
        store.document = .init(everEnabled: true, enabled: true, scanComplete: true)
        self.photos = PhotosLibraryEngine(
            media: self.media, store: store, transport: self.transport, intake: self.intake, outbox: self.outbox,
            grantTiming: grantTiming
        )
        self.photos.isPaired = { true }
        let mirror = self.mirror
        self.photos.outboxQueuedCount = { [weak mirror] in
            mirror?.sources[PhotosLibraryWire.sourceKey]?.queuedCount ?? 0
        }
        let uploader = MobileSegmentUploader(
            transferEngine: self.transfer,
            store: MobileSegmentStore(rootURL: self.root.appendingPathComponent("mobile", isDirectory: true)),
            clock: MockObserverClock()
        )
        self.mobile = MobileSegmentTransferHolder(transferEngine: self.transfer, mirror: self.mirror, uploader: uploader)
        self.watch = WatchUploaderHolder(transferEngine: self.transfer, mirror: self.mirror)
        self.share = ShareTransferHolder(
            transferEngine: self.transfer,
            mirror: self.mirror,
            store: ShareImportStore(cacheRootURL: self.root.appendingPathComponent("share", isDirectory: true))
        )
        let transfer = self.transfer
        await self.gate.connect(wake: { await transfer.kick() }, publish: { _ in })
        let delivered = self.delivered
        let attention = self.attention
        await self.transfer.registerDeliveredHook(sourceKey: PhotosLibraryWire.sourceKey) { [weak photos = self.photos] manifest, kind in
            delivered.withLock { $0.append(kind) }
            let assetID = PhotosOutboxWire.assetID(manifest)
            await MainActor.run { photos?.noteOutboxDelivered(assetID: assetID, successKind: kind) }
        }
        await self.transfer.registerAttentionHook(sourceKey: PhotosLibraryWire.sourceKey) { [weak photos = self.photos] _ in
            attention.withLock { $0 += 1 }
            await MainActor.run { photos?.noteOutboxAttention() }
        }
        if start {
            try await self.transfer.start()
        }
        let root = self.root
        test.addTeardownBlock {
            await transfer.pause()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Asks the journal once, as the first photos pass would.
    func prime() async {
        for _ in 0..<200 {
            if await self.outbox.ingestCapability() != .unknown { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the photos gate never read the journal")
    }

    func lease(_ ids: [String], remaining: Int = 0) {
        for id in ids {
            self.media.exportResults[id] = .jpeg(Data("jpeg-\(id)".utf8))
        }
        self.transport.inner.wantedQueue.append(PhotosWantedResponse(
            paused: false,
            range: "all",
            wanted: ids.map { PhotosWantedItem(assetID: $0, cloudID: nil, maxEdge: 512, capturedAt: nil, reasonKind: "keep") },
            remaining: remaining
        ))
    }

    /// Stages one copy through the producer and returns its send-queue item.
    func stageOne(assetID: String, jpeg: Data) async throws -> UUID {
        await self.prime()
        self.media.exportResults[assetID] = .jpeg(jpeg)
        self.transport.inner.wantedQueue.append(PhotosWantedResponse(
            paused: false,
            range: "all",
            wanted: [PhotosWantedItem(assetID: assetID, cloudID: nil, maxEdge: 512, capturedAt: nil, reasonKind: "keep")],
            remaining: 0
        ))
        let before = TransferURLProtocol.requests.count
        await self.photos.pollAndDeliverWantedCopies()
        let itemID = PhotosOutboxWire.itemID(assetID: assetID)
        try await self.waitFor("answered") { TransferURLProtocol.requests.count > before }
        return itemID
    }

    func stage(_ ids: [String]) async throws {
        for id in ids {
            try await self.outbox.stage(PhotosOutboxCopy(assetID: id, cloudID: nil, jpeg: Data("jpeg-\(id)".utf8), capturedAt: nil))
        }
    }

    /// What one answer must lead to, by the contract's client class.
    func expect(_ clientClass: String, itemID: UUID, label: String, paced: Bool? = true) async throws {
        switch clientClass {
        case "delivered":
            try await self.waitFor("\(label) delivered") { self.delivered.withLock { $0.count } == 1 }
            guard case .delivered = self.delivered.withLock({ $0[0] }) else {
                return XCTFail("\(label): \(self.delivered.withLock { $0 })")
            }
            try await self.waitFor("\(label) counted") { self.photos.document.sentCount == 1 }
            let item = await self.transfer.itemSnapshot(itemID: itemID)
            XCTAssertNil(item, label)
        case "not_wanted":
            try await self.waitFor("\(label) removed") { self.delivered.withLock { $0.count } == 1 }
            XCTAssertEqual(self.delivered.withLock { $0 }, [.removedInJournal], label)
            let item = await self.transfer.itemSnapshot(itemID: itemID)
            XCTAssertNil(item, "\(label): the copy here is gone")
            let spool = TransferSpool(rootURL: self.root.appendingPathComponent("Transfers", isDirectory: true))
            for directory in [spool.queuedDirectoryURL, spool.attentionDirectoryURL] {
                XCTAssertFalse(FileManager.default.fileExists(
                    atPath: directory.appendingPathComponent(itemID.uuidString, isDirectory: true).path
                ), label)
            }
            XCTAssertEqual(self.photos.document.sentCount, 0, label)
            XCTAssertEqual(self.attention.withLock { $0 }, 0, label)
            let snapshot = await self.transfer.snapshot()
            XCTAssertEqual(snapshot.counters.attentionCount, 0, label)
        case "hold":
            try await self.waitFor("\(label) held") {
                let item = await self.transfer.itemSnapshot(itemID: itemID)
                return item?.state == .queued && item?.nextAttemptAt != nil
            }
            XCTAssertEqual(self.attention.withLock { $0 }, 0, label)
            XCTAssertEqual(self.delivered.withLock { $0.count }, 0, label)
            XCTAssertEqual(self.photos.document.sentCount, 0, label)
        case "attention":
            try await self.waitFor("\(label) in attention") { await self.transfer.itemSnapshot(itemID: itemID)?.state == .attention }
            try await self.waitFor("\(label) reached the producer") { self.attention.withLock { $0 } == 1 }
            let item = await self.transfer.itemSnapshot(itemID: itemID)
            if let paced {
                XCTAssertEqual(item?.refusalPaced, paced, "\(label): paced as any settled refusal")
            }
            XCTAssertEqual(self.delivered.withLock { $0.count }, 0, label)
            XCTAssertEqual(self.photos.document.sentCount, 0, label)
        default:
            XCTFail("unknown client class \(clientClass) for \(label)")
        }
    }

    func totals() -> (failed: Int, pending: Int) {
        uploadTotals(
            mobileSegment: self.mobile, watch: self.watch, share: self.share,
            photosPending: self.photos.outboxWaitingCount
        )
    }

    func sendableTotals() -> (failed: Int, pending: Int) {
        sendableUploadTotals(
            mobileSegment: self.mobile, watch: self.watch, share: self.share,
            photosPending: self.photos.outboxWaitingCount, photosUnsendable: self.photos.outboxUnsendableCount
        )
    }

    func otherTotals() -> (failed: Int, pending: Int) {
        uploadTotals(mobileSegment: self.mobile, watch: self.watch, share: self.share)
    }

    func otherSendableTotals() -> (failed: Int, pending: Int) {
        sendableUploadTotals(mobileSegment: self.mobile, watch: self.watch, share: self.share)
    }

    func coordinator(settle: Duration = .milliseconds(250)) -> FinishSyncingCoordinator {
        FinishSyncingCoordinator(
            totals: { [unowned self] in self.sendableTotals() },
            heldTotals: { [unowned self] in self.totals() },
            inFlight: { [unowned self] in uploadInFlight(mirror: self.mirror) },
            backoff: { [unowned self] in uploadBackoff(mirror: self.mirror) },
            drive: { [transfer = self.transfer] in await transfer.kick() },
            setPacingMode: { [transfer = self.transfer] in await transfer.setPacingMode($0) },
            isConnected: { true },
            disconnect: {},
            scheduling: CalendarNoScheduling(),
            settleInterval: settle
        )
    }

    func close() {
        self.photos.setForegroundActive(false)
    }

    func waitFor(
        _ label: String,
        timeout: Duration = .seconds(10),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out waiting for \(label)", file: file, line: line)
        throw CancellationError()
    }
}
