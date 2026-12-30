// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit
import XCTest
@testable import solstone_swift

private final class MockGarminTransport: GarminTransportAdapting, @unchecked Sendable {
    var canLinkWatch: Bool = true
    var isConnectMobileInstalled: Bool = true
    var bluetoothState: GarminBluetoothState = .poweredOn
    var connectionStatus: GarminConnectionStatus = .ready
    var watchAppStatus: GarminInstalledAppStatus = .installed(version: 1)
    var onEvent: (@Sendable (GarminTransportEvent) -> Void)?

    var restoreCalls: [GarminDeviceDescriptor] = []
    var selectionRequests: Int = 0
    var registerCalls: [GarminDeviceDescriptor] = []
    var reconnectCalls: [GarminDeviceDescriptor] = []
    var appStatusRefreshes: Int = 0
    var sentAcks: [(payload: [String: Any], device: GarminDeviceDescriptor)] = []
    var capturedCompletions: [@Sendable (GarminSendOutcome) -> Void] = []
    var parsedSelectionDevice: GarminDeviceDescriptor?
    var simulateSendStall: Bool = false
    var reconnectDropsToAwaiting: Bool = false
    var nextSendOutcome: GarminSendOutcome = .success

    func restoreIfSavedDevice(_ device: GarminDeviceDescriptor) {
        self.restoreCalls.append(device)
    }

    func requestDeviceSelection() {
        self.selectionRequests += 1
    }

    func openAppStoreForConnectMobile() {}
    func openConnectIQStore(for device: GarminDeviceDescriptor) {}

    func parseDeviceSelectionCallback(_ url: URL) -> GarminDeviceDescriptor? {
        self.parsedSelectionDevice
    }

    func registerDevice(_ device: GarminDeviceDescriptor) {
        self.registerCalls.append(device)
    }

    func reconnectDevice(_ device: GarminDeviceDescriptor) {
        self.reconnectCalls.append(device)
        if self.reconnectDropsToAwaiting {
            self.connectionStatus = .connectedAwaitingCharacteristics
        }
    }

    func refreshAppStatus(for device: GarminDeviceDescriptor) {
        self.appStatusRefreshes += 1
    }

    func sendAck(
        _ payload: [String: Any],
        to device: GarminDeviceDescriptor,
        completion: @escaping @Sendable (GarminSendOutcome) -> Void
    ) {
        self.sentAcks.append((payload, device))
        if self.simulateSendStall {
            // Simulate Garmin iOS SDK CIQQA-4834: completion callback hangs indefinitely.
            self.capturedCompletions.append(completion)
            return
        }
        completion(self.nextSendOutcome)
    }
}

final class GarminWatchTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        self.tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("garmin-watch-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot = self.tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    func testSlv3EncodeDecodeAndTagValidation() {
        let payload = Data([0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0xAA, 0xBB, 0xCC, 0xDD])
        let flags = GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq
        let encoded = GarminSlv3Protocol.encodeSlv3(
            flags: flags,
            segId: 42,
            seq: 17,
            segEpochSec: 1_764_374_400,
            tzOffsetMin: -420,
            relMs: 300_000,
            payload: payload
        )
        XCTAssertTrue(GarminSlv3Protocol.isSlv3(encoded))
        let parsed = GarminSlv3Protocol.parseSlv3(encoded)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.protoVer, 1)
        XCTAssertEqual(parsed?.flags, flags)
        XCTAssertEqual(parsed?.segId, 42)
        XCTAssertEqual(parsed?.seq, 17)
        XCTAssertEqual(parsed?.segEpochSec, 1_764_374_400)
        XCTAssertEqual(parsed?.tzOffsetMin, -420)
        XCTAssertEqual(parsed?.relMs, 300_000)
        XCTAssertEqual(parsed?.rateKhz, 16)
        XCTAssertEqual(parsed?.payload, payload)
        XCTAssertEqual(parsed?.tagOk, true)

        // Flip a sampled byte and confirm integrity tag catches it.
        var corrupted = encoded
        corrupted[GarminSlv3Protocol.headerSize] ^= 0xFF
        XCTAssertEqual(GarminSlv3Protocol.parseSlv3(corrupted)?.tagOk, false)
    }

    func testSlvsStatusFrameRoundTrip() {
        let raw = GarminSlv3Protocol.encodeSlvs(
            protoVer: 1,
            batPct: 83,
            segId: 9,
            freeKb: 2048,
            writeMaxMs: 41,
            droppedChunks: 0,
            bgWakeCount: 3,
            resetCount: 1,
            txErrs: 2,
            pendingSlabs: 14,
            statusFlags: 4 | 8,
            lastEndReason: GarminSlv3Protocol.endStorageFull
        )
        XCTAssertTrue(GarminSlv3Protocol.isSlvs(raw))
        let parsed = GarminSlv3Protocol.parseSlvs(raw)
        XCTAssertEqual(parsed?.batPct, 83)
        XCTAssertEqual(parsed?.pendingSlabs, 14)
        XCTAssertEqual(parsed?.storageFull, true)
        XCTAssertEqual(parsed?.liveAudio, true)
        XCTAssertEqual(parsed?.charging, false)
        XCTAssertEqual(parsed?.lastEndReason, GarminSlv3Protocol.endStorageFull)
    }

    func testWatchLocalSegmentClockRespectsWatchOffsetAcrossMidnight() {
        // 2026-11-29 05:30:00 UTC is 2026-11-28 22:30:00 at UTC-7, regardless of phone timezone (Tokyo UTC+9).
        let epoch: Int64 = 1_795_930_200
        let phoneZone = TimeZone(identifier: "Asia/Tokyo")!
        let clock = GarminSlv3Protocol.watchLocalSegmentClock(
            segEpochSec: epoch,
            tzOffsetMin: -420,
            durationSec: 300,
            referenceTimeZone: phoneZone
        )
        XCTAssertEqual(clock.day, "20261128")
        XCTAssertEqual(clock.segment, "223000_300")
        XCTAssertEqual(clock.utcOffsetSeconds, -25_200)
        XCTAssertEqual(clock.zoneId, "Etc/GMT+7")
    }

    func testGarminLinkRoutingNeverCollidesWithOtherSolstoneURLs() {
        XCTAssertEqual(
            GarminLinkRoute.route(URL(string: "https://go.solstone.app/garmin")!),
            .activation
        )
        XCTAssertEqual(
            GarminLinkRoute.route(URL(string: "https://go.solstone.app/garmin/")!),
            .activation
        )
        let gcmCallback = URL(string: "solstone://?d0ID=11111111-2222-3333-4444-555555555555&d0Model=FR970")!
        XCTAssertEqual(GarminLinkRoute.route(gcmCallback), .deviceSelectionCallback(gcmCallback))

        // Must never steal pairing, OAuth, observer, or journal links.
        XCTAssertNil(GarminLinkRoute.route(URL(string: "https://go.solstone.app/p#secret")!))
        XCTAssertNil(GarminLinkRoute.route(URL(string: "solstone://pair#secret")!))
        XCTAssertNil(GarminLinkRoute.route(URL(string: "solstone://oauth?code=123")!))
        XCTAssertNil(GarminLinkRoute.route(URL(string: "solstone://observer/stop")!))
        XCTAssertNil(GarminLinkRoute.route(URL(string: "solstone://journal")!))
        XCTAssertNil(GarminLinkRoute.route(URL(string: "app.solstone://callback?code=1")!))
    }

    func testSlabSpoolHandlesOutOfOrderDuplicateRetryFailureAndOrphanRecovery() async {
        actor Collector {
            var segments: [GarminCommittedSegment] = []
            var failNextCommit = false

            func setFailNextCommit(_ value: Bool) {
                self.failNextCommit = value
            }

            func record(_ segment: GarminCommittedSegment) -> GarminCommitOutcome {
                if self.failNextCommit {
                    self.failNextCommit = false
                    return .failed("disk_busy")
                }
                self.segments.append(segment)
                return .committed
            }
        }
        let collector = Collector()
        let spool = GarminSlabSpool(
            rootURL: self.tempRoot.appendingPathComponent("slabs", isDirectory: true),
            referenceTimeZone: { TimeZone(identifier: "America/Denver")! }
        ) { segment in
            await collector.record(segment)
        }

        let dev = "device-fr970-1"
        let s0 = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart,
            segId: 1, seq: 0, segEpochSec: 1_795_930_200, tzOffsetMin: -420, relMs: 100_000,
            payload: Data("OggS-part0-".utf8)
        )
        let s1 = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq,
            segId: 1, seq: 1, segEpochSec: 1_795_930_200, tzOffsetMin: -420, relMs: 300_000,
            payload: Data("part1".utf8)
        )

        // Fault 1: deliver slab 1 BEFORE slab 0 (out-of-order / gap) — nothing commits, watermark stays -1.
        let rOutOfOrder = await spool.onSlab(deviceKey: dev, rawSlab: s1)
        XCTAssertEqual(rOutOfOrder.segmentsCommitted, 0)
        XCTAssertEqual(rOutOfOrder.ackSeq, -1)

        // Fault 2: commit fails when closing gap — watermark advances only to 0, NOT past closing slab 1.
        await collector.setFailNextCommit(true)
        let rFail = await spool.onSlab(deviceKey: dev, rawSlab: s0)
        XCTAssertEqual(rFail.segmentsCommitted, 0)
        XCTAssertEqual(rFail.ackSeq, 0)
        let afterFail = await collector.segments
        XCTAssertEqual(afterFail.count, 0)

        // Watch retries slab 1 — now commit succeeds and watermark advances to 1.
        let rRetry = await spool.onSlab(deviceKey: dev, rawSlab: s1)
        XCTAssertEqual(rRetry.segmentsCommitted, 1)
        XCTAssertEqual(rRetry.ackSeq, 1)
        XCTAssertEqual(rRetry.shouldAck, true)
        let afterRetry = await collector.segments
        XCTAssertEqual(afterRetry.count, 1)
        XCTAssertEqual(afterRetry[0].audioData, Data("OggS-part0-part1".utf8))
        XCTAssertEqual(afterRetry[0].segment, "223000_300")
        XCTAssertEqual(afterRetry[0].isPartial, false)

        // Fault 3: ACK lost; watch resends slab 1 — idempotent re-ACK, zero duplicate commit.
        let rDup = await spool.onSlab(deviceKey: dev, rawSlab: s1)
        XCTAssertEqual(rDup.segmentsCommitted, 0)
        XCTAssertEqual(rDup.ackSeq, 1)
        XCTAssertEqual(rDup.shouldAck, true)
        let afterDup = await collector.segments
        XCTAssertEqual(afterDup.count, 1)

        // Fault 4: watch reboots mid-segment 2 (only seq 2 sent, no FLAG_SEG_END), then starts segment 3 (seq 3).
        let s2 = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart,
            segId: 2, seq: 2, segEpochSec: 1_795_930_500, tzOffsetMin: -420, relMs: 42_000,
            payload: Data("OggS-orphan".utf8)
        )
        let s3 = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq,
            segId: 3, seq: 3, segEpochSec: 1_795_930_600, tzOffsetMin: -420, relMs: 12_000,
            payload: Data("OggS-fresh".utf8)
        )
        _ = await spool.onSlab(deviceKey: dev, rawSlab: s2)
        let rRecovered = await spool.onSlab(deviceKey: dev, rawSlab: s3)
        XCTAssertEqual(rRecovered.segmentsCommitted, 2)
        let finalSegments = await collector.segments
        XCTAssertEqual(finalSegments.count, 3)
        // Oldest-first order preserved: orphan seg 2 recovered as partial before seg 3.
        XCTAssertEqual(finalSegments[1].segId, 2)
        XCTAssertEqual(finalSegments[1].isPartial, true)
        XCTAssertEqual(finalSegments[1].durationSeconds, 44)
        XCTAssertEqual(finalSegments[2].segId, 3)
    }

    @MainActor
    func testInactiveOwnerMakesZeroTransportCallsAndLeavesDeckUnchanged() {
        let store = GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("state.json"))
        let spool = GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("slabs")) { _ in .committed }
        let transport = MockGarminTransport()
        let manager = GarminWatchManager(
            contactStore: store,
            spool: spool,
            transport: transport,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )

        manager.restoreIfActivated()
        manager.refreshStatusIfActivated()

        XCTAssertFalse(manager.isActivated)
        XCTAssertTrue(transport.restoreCalls.isEmpty)
        XCTAssertEqual(transport.selectionRequests, 0)
        XCTAssertTrue(transport.registerCalls.isEmpty)
        XCTAssertEqual(transport.appStatusRefreshes, 0)

        // Effective watch source model returns Apple Watch lane unchanged when Garmin is inactive.
        let model = effectiveWatchSourceModel(
            watchLane: .noWatchPaired,
            appleWatchPaired: false,
            garminManager: manager,
            isJournalPaired: true
        )
        XCTAssertEqual(model, watchSourceModel(from: .noWatchPaired, isJournalPaired: true))
    }

    @MainActor
    func testAppleWatchPairedBlocksGarminActivation() {
        let store = GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("state.json"))
        let spool = GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("slabs")) { _ in .committed }
        let transport = MockGarminTransport()
        let manager = GarminWatchManager(
            contactStore: store,
            spool: spool,
            transport: transport,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )

        manager.handleActivationLink(appleWatchPaired: true)

        XCTAssertFalse(manager.isActivated)
        XCTAssertTrue(manager.showsTwoWatchesUnsupportedNotice)
        XCTAssertEqual(transport.selectionRequests, 0)
    }

    /// When a build uses the no-op transport, a Garmin link an owner opens (from the store
    /// listing or anywhere else) must change nothing they can see: no Watch page, no notice, no
    /// home tile swap, nothing persisted. The live ConnectIQ transport re-enables both routes.
    @MainActor
    func testGarminLinksOnNoopTransportLeaveHomeAndStateUnchanged() throws {
        let stateURL = self.tempRoot.appendingPathComponent("state.json")
        let store = GarminWatchContactStore(fileURL: stateURL)
        let spool = GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("slabs")) { _ in .committed }
        let transport = NoopGarminTransportAdapter()
        XCTAssertFalse(transport.canLinkWatch)
        let manager = GarminWatchManager(
            contactStore: store,
            spool: spool,
            transport: transport,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )

        let savedHidden = UserSettings.hiddenHomeSourceIDs
        defer { UserSettings.hiddenHomeSourceIDs = savedHidden }
        UserSettings.hiddenHomeSourceIDs = savedHidden.union(["watch"])
        let hiddenBefore = UserSettings.hiddenHomeSourceIDs
        let homeBefore = effectiveWatchSourceModel(
            watchLane: .noWatchPaired,
            appleWatchPaired: false,
            garminManager: manager,
            isJournalPaired: true
        )

        let activation = try XCTUnwrap(URL(string: "https://go.solstone.app/garmin"))
        let callback = try XCTUnwrap(URL(string: "solstone://?d0id=1&ciq=2"))
        XCTAssertEqual(GarminLinkRoute.route(activation), .activation)
        XCTAssertEqual(GarminLinkRoute.route(callback), .deviceSelectionCallback(callback))

        for appleWatchPaired in [false, true] {
            manager.handleActivationLink(appleWatchPaired: appleWatchPaired)
            manager.handleDeviceSelectionCallback(callback, appleWatchPaired: appleWatchPaired)
        }

        XCTAssertFalse(manager.isActivated)
        XCTAssertEqual(manager.contact, .inactive)
        XCTAssertFalse(manager.consumePendingWatchPageOpen())
        XCTAssertFalse(manager.showsTwoWatchesUnsupportedNotice)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        XCTAssertEqual(UserSettings.hiddenHomeSourceIDs, hiddenBefore)
        XCTAssertEqual(
            effectiveWatchSourceModel(
                watchLane: .noWatchPaired,
                appleWatchPaired: false,
                garminManager: manager,
                isJournalPaired: true
            ),
            homeBefore
        )
        XCTAssertEqual(homeBefore, watchSourceModel(from: .noWatchPaired, isJournalPaired: true))
    }

    @MainActor
    func testGarminActivationLinkOnLiveTransportStillActivates() {
        let store = GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("state.json"))
        let spool = GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("slabs")) { _ in .committed }
        let transport = MockGarminTransport()
        let manager = GarminWatchManager(
            contactStore: store,
            spool: spool,
            transport: transport,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )
        let savedHidden = UserSettings.hiddenHomeSourceIDs
        defer { UserSettings.hiddenHomeSourceIDs = savedHidden }

        manager.handleActivationLink(appleWatchPaired: false)

        XCTAssertTrue(manager.isActivated)
        XCTAssertTrue(manager.consumePendingWatchPageOpen())
        XCTAssertEqual(transport.selectionRequests, 1)
    }

    @MainActor
    func testShippedTransportFactoryEnablesLiveGarminLinking() {
        let transport = SolstoneSwiftApp.makeGarminTransportAdapter()
        XCTAssertTrue(transport.canLinkWatch)
    }

    @MainActor
    func testCiqqa4834StallDetectedWhileInboundAudioStillLandsAndClearsOnRestart() async {
        actor Collector {
            var segIds: [Int] = []
            func record(_ segId: Int) {
                self.segIds.append(segId)
            }
        }
        let collector = Collector()
        let stateURL = self.tempRoot.appendingPathComponent("state.json")
        let slabsURL = self.tempRoot.appendingPathComponent("slabs", isDirectory: true)
        let device = GarminDeviceDescriptor(uuid: "11111111-2222-3333-4444-555555555555", friendlyName: "Forerunner 970")

        let spool1 = GarminSlabSpool(rootURL: slabsURL) { segment in
            await collector.record(segment.segId)
            return .committed
        }
        let transport1 = MockGarminTransport()
        transport1.simulateSendStall = true

        let manager1 = GarminWatchManager(
            contactStore: GarminWatchContactStore(fileURL: stateURL),
            spool: spool1,
            transport: transport1,
            ackWatchdogSeconds: 0.05,
            bgDoorbellDelaySeconds: 0.0,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )

        // Segment 1 triggers a stalled outbound ACK (CIQQA-4834).
        let seg1 = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq,
            segId: 1, seq: 0, segEpochSec: 1_795_930_200, tzOffsetMin: -420, relMs: 300_000,
            payload: Data("OggS-seg1".utf8)
        )
        await manager1.processIncomingPayload(device: device, rawData: seg1)
        try? await Task.sleep(for: .milliseconds(120))

        XCTAssertTrue(manager1.isLinkStalled)
        let afterSeg1 = await collector.segIds
        XCTAssertEqual(afterSeg1, [1])

        // Segment 2 arrives WHILE outbound send is wedged: audio STILL lands deduped, zero data loss!
        let seg2 = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq,
            segId: 2, seq: 1, segEpochSec: 1_795_930_500, tzOffsetMin: -420, relMs: 300_000,
            payload: Data("OggS-seg2".utf8)
        )
        await manager1.processIncomingPayload(device: device, rawData: seg2)
        let afterSeg2 = await collector.segIds
        XCTAssertEqual(afterSeg2, [1, 2])
        // No second wedged sendMessage piled onto the stuck SDK queue.
        XCTAssertEqual(transport1.sentAcks.count, 1)

        // Simulate app restart (fresh process sharing the same disk spool & contact store).
        let spool2 = GarminSlabSpool(rootURL: slabsURL) { segment in
            await collector.record(segment.segId)
            return .committed
        }
        let transport2 = MockGarminTransport()
        let manager2 = GarminWatchManager(
            contactStore: GarminWatchContactStore(fileURL: stateURL),
            spool: spool2,
            transport: transport2,
            ackWatchdogSeconds: 0.5,
            bgDoorbellDelaySeconds: 0.0,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )
        manager2.restoreIfActivated()
        XCTAssertFalse(manager2.isLinkStalled)
        XCTAssertEqual(transport2.restoreCalls.count, 1)

        // Watch resends un-ACKed seg2 after restart: deduped (still [1, 2]) AND ACK resumes!
        await manager2.processIncomingPayload(device: device, rawData: seg2)
        let afterRestart = await collector.segIds
        XCTAssertEqual(afterRestart, [1, 2])
        XCTAssertEqual(transport2.sentAcks.count, 1)
        XCTAssertEqual(transport2.sentAcks[0].payload["a"] as? Int, 1)
    }

    @MainActor
    func testGarminManifestAndMultipartBodyUseWatchAudioOggSchema() throws {
        let segment = GarminCommittedSegment(
            itemID: GarminSlv3Protocol.deterministicSegmentID(deviceKey: "dev", segEpochSec: 1_795_930_200, segId: 7),
            deviceKey: "dev",
            segId: 7,
            day: "20261128",
            segment: "223000_300",
            startedAt: Date(timeIntervalSince1970: 1_795_930_200),
            durationSeconds: 300,
            zoneId: "America/Denver",
            utcOffsetSeconds: -25_200,
            isPartial: false,
            audioData: Data("OggS-fake-opus-stream".utf8)
        )

        let manifest = ObserverAudioTransferEnqueuer.makeGarminWatchManifest(segment)
        XCTAssertEqual(manifest.source, ObserverAudioTransferSource.watch)
        XCTAssertEqual(manifest.observerIngest?.platform, "garmin")
        XCTAssertEqual(manifest.observerIngest?.day, "20261128")
        XCTAssertEqual(manifest.observerIngest?.segment, "223000_300")
        XCTAssertEqual(manifest.observerIngest?.tz, "America/Denver")
        XCTAssertEqual(manifest.observerIngest?.utcOffsetSeconds, -25_200)
        XCTAssertEqual(manifest.payloadParts.first?.filename, "audio.ogg")
        XCTAssertEqual(manifest.payloadParts.first?.contentType, "audio/ogg")

        let spool = TransferSpool(rootURL: self.tempRoot.appendingPathComponent("transfer-spool", isDirectory: true))
        let staged = try spool.stage(manifest: manifest, payloads: ["audio": segment.audioData])
        let built = try DefaultTransferBodyBuilder.build(item: staged.item, spool: spool)
        let rawBody: Data
        switch built {
        case .inMemory(let data):
            rawBody = data
        case .written(let url, _):
            rawBody = try Data(contentsOf: url)
        case .streamed(let streamed):
            rawBody = try streamed.materialize()
        }
        let bodyString = String(decoding: rawBody, as: UTF8.self)
        XCTAssertTrue(bodyString.contains("\"source\":\"watch-audio\""))
        XCTAssertTrue(bodyString.contains("\"platform\":\"garmin\""))
        XCTAssertTrue(bodyString.contains("\"day\":\"20261128\""))
        XCTAssertTrue(bodyString.contains("\"segment\":\"223000_300\""))
        XCTAssertTrue(bodyString.contains("filename=\"audio.ogg\""))
        XCTAssertTrue(bodyString.contains("Content-Type: audio/ogg"))
    }

    func testDeadEndPrecedenceCoversAllIosStates() {
        let now = Date(timeIntervalSince1970: 1_795_930_500)
        let linkedDevice = GarminDeviceDescriptor(uuid: "abc", friendlyName: "Forerunner 970")
        let freshContact = GarminWatchContactRecord(
            isActivated: true,
            device: linkedDevice,
            lastContactAt: now.addingTimeInterval(-60),
            firstReceiptAt: now.addingTimeInterval(-300),
            watchProtoVersion: 1,
            waitingSlabs: 20,
            storageFull: false,
            lastEndReason: 0,
            lastAckTzKey: nil
        )

        // Healthy linked watch
        let healthy = GarminWatchPageState.evaluate(
            contact: freshContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertNil(healthy.deadEnd)
        XCTAssertFalse(healthy.usesAttentionTint)
        XCTAssertNotNil(healthy.heldOnWatchText)

        // Bluetooth denied wins over quiet/stalled
        let btDenied = GarminWatchPageState.evaluate(
            contact: freshContact,
            isConnectMobileInstalled: true,
            bluetoothState: .unauthorized,
            connectionStatus: .notConnected,
            watchAppStatus: .unknown,
            isLinkStalled: true,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(btDenied.deadEnd, .bluetoothDenied)
        XCTAssertEqual(btDenied.actionKind, .openSettings)

        // A device restriction can't be lifted from Settings, so no action is offered.
        let btRestricted = GarminWatchPageState.evaluate(
            contact: freshContact,
            isConnectMobileInstalled: true,
            bluetoothState: .restricted,
            connectionStatus: .bluetoothNotReady,
            watchAppStatus: .unknown,
            isLinkStalled: true,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(btRestricted.deadEnd, .bluetoothRestricted)
        XCTAssertNil(btRestricted.actionKind)
        XCTAssertNil(btRestricted.actionLabel)
        XCTAssertNotNil(btRestricted.notice)
        XCTAssertNotEqual(btRestricted.notice, btDenied.notice)

        // CIQQA-4834 stall surfaces linkStalled
        let stalled = GarminWatchPageState.evaluate(
            contact: freshContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: true,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(stalled.deadEnd, .linkStalled)
        XCTAssertTrue(stalled.usesAttentionTint)

        // Watch app missing surfaces appMissing with Connect IQ Store action
        let appMissing = GarminWatchPageState.evaluate(
            contact: freshContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .notInstalled,
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(appMissing.deadEnd, .appMissing)
        XCTAssertEqual(appMissing.actionKind, .openStore)

        // Genuine faults keep attention tint and .needsAttention on Home tile
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: btDenied, isJournalPaired: true).state, .needsAttention)
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: stalled, isJournalPaired: true).state, .needsAttention)
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: appMissing, isJournalPaired: true).state, .needsAttention)

        // Unpaired journal stays calm (no attention tint) and coherent with local contact state
        let unpaired = GarminWatchPageState.evaluate(
            contact: freshContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: false,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(unpaired.deadEnd, .unpairedJournal)
        XCTAssertFalse(unpaired.usesAttentionTint)
        let unpairedFreshTile = GarminWatchPageState.sourceModel(pageState: unpaired, isJournalPaired: false)
        XCTAssertEqual(unpairedFreshTile.state, .active)
        XCTAssertNil(unpairedFreshTile.attention)

        // Device selected, never checked in yet -> awaitingFirstCheckIn (tile shows waiting, not ready)
        let neverContacted = GarminWatchContactRecord(
            isActivated: true,
            device: linkedDevice,
            lastContactAt: nil,
            firstReceiptAt: nil,
            watchProtoVersion: nil,
            waitingSlabs: nil,
            storageFull: false,
            lastEndReason: 0,
            lastAckTzKey: nil
        )
        let unpairedNeverContacted = GarminWatchPageState.evaluate(
            contact: neverContacted,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .unknown,
            isLinkStalled: false,
            isJournalPaired: false,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(unpairedNeverContacted.deadEnd, .unpairedJournal)
        XCTAssertFalse(unpairedNeverContacted.usesAttentionTint)
        XCTAssertEqual(unpairedNeverContacted.headline, AppStrings.ios_source_garmin_status_waiting())
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: unpairedNeverContacted, isJournalPaired: false).state, .off)
        let waiting = GarminWatchPageState.evaluate(
            contact: neverContacted,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .unknown,
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(waiting.deadEnd, .awaitingFirstCheckIn)
        XCTAssertFalse(waiting.usesAttentionTint)
        XCTAssertEqual(waiting.headline, AppStrings.ios_source_garmin_status_waiting())
        let waitingTile = GarminWatchPageState.sourceModel(pageState: waiting, isJournalPaired: true)
        XCTAssertEqual(waitingTile.subtextOverride, AppStrings.ios_source_garmin_status_waiting())

        // Previous check-in >24h ago -> quiet
        let staleContact = GarminWatchContactRecord(
            isActivated: true,
            device: linkedDevice,
            lastContactAt: now.addingTimeInterval(-30 * 3600),
            firstReceiptAt: now.addingTimeInterval(-48 * 3600),
            watchProtoVersion: 1,
            waitingSlabs: 0,
            storageFull: false,
            lastEndReason: 0,
            lastAckTzKey: nil
        )
        let quiet = GarminWatchPageState.evaluate(
            contact: staleContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(quiet.deadEnd, .quiet)
        XCTAssertFalse(quiet.usesAttentionTint)

        // Stale contact while unpaired stays calm .off and matches Detail quiet headline
        let unpairedStale = GarminWatchPageState.evaluate(
            contact: staleContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: false,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(unpairedStale.deadEnd, .unpairedJournal)
        XCTAssertFalse(unpairedStale.usesAttentionTint)
        XCTAssertEqual(unpairedStale.headline, AppStrings.ios_source_garmin_status_quiet())
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: unpairedStale, isJournalPaired: false).state, .off)

        // Watch full remains genuine attention fault
        var fullContact = freshContact
        fullContact.storageFull = true
        let watchFull = GarminWatchPageState.evaluate(
            contact: fullContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(watchFull.deadEnd, .watchFull)
        XCTAssertTrue(watchFull.usesAttentionTint)
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: watchFull, isJournalPaired: true).state, .needsAttention)
    }

    func testTimelineNowSlightlyBehindLastContactIsNotStale() {
        let contact = GarminWatchContactRecord(
            isActivated: true,
            device: GarminDeviceDescriptor(uuid: "B8FAA38F-5B48-1113-B6C9-F887021F5113", friendlyName: "Forerunner 970"),
            lastContactAt: Date(timeIntervalSince1970: 1_796_400_020),
            firstReceiptAt: Date(timeIntervalSince1970: 1_796_400_000),
            watchProtoVersion: 1,
            waitingSlabs: 0,
            storageFull: false,
            lastEndReason: GarminSlv3Protocol.endNone,
            lastAckTzKey: nil
        )
        // TimelineView(.periodic(by: 60)) can render with a tick date slightly earlier than a live BLE check-in.
        let state = GarminWatchPageState.evaluate(
            contact: contact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: Date(timeIntervalSince1970: 1_796_400_000)
        )
        XCTAssertNil(state.deadEnd)
        XCTAssertNil(state.notice)
        XCTAssertEqual(state.lastContactText, AppStrings.ios_source_garmin_justnow())
    }

    @MainActor
    func testBackgroundReconnectReceivingLiveSlabPromotesReadyAndTriggersAckOrStallWatchdog() async {
        let device = GarminDeviceDescriptor(uuid: "B8FAA38F-5B48-1113-B6C9-F887021F5113", friendlyName: "Forerunner 970")
        let slab = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq,
            segId: 1, seq: 0, segEpochSec: 1_796_410_000, tzOffsetMin: -420, relMs: 300_000,
            payload: Data("OggS-reconnect-slab".utf8)
        )

        // (a) Background reconnect stuck in .connectedAwaitingCharacteristics without
        // deviceCharacteristicsDiscovered: live slab still promotes .ready and sends ACK.
        let transport1 = MockGarminTransport()
        transport1.connectionStatus = .connectedAwaitingCharacteristics
        let manager1 = GarminWatchManager(
            contactStore: GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("state-a.json")),
            spool: GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("slabs-a", isDirectory: true)) { _ in .committed },
            transport: transport1,
            ackWatchdogSeconds: 0.2,
            bgDoorbellDelaySeconds: 0.0,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )
        await manager1.processIncomingPayload(device: device, rawData: slab)
        XCTAssertEqual(manager1.connectionStatus, .ready)
        XCTAssertEqual(transport1.sentAcks.count, 1)
        XCTAssertEqual(transport1.sentAcks[0].payload["a"] as? Int, 0)
        XCTAssertFalse(manager1.isLinkStalled)

        // (b) Same background reconnect when CIQQA-4834 wedges sendMessage: promotes .ready,
        // invokes sendAck, and trips the stall watchdog instead of silently dropping ACKs.
        let transport2 = MockGarminTransport()
        transport2.connectionStatus = .connectedAwaitingCharacteristics
        transport2.simulateSendStall = true
        let manager2 = GarminWatchManager(
            contactStore: GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("state-b.json")),
            spool: GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("slabs-b", isDirectory: true)) { _ in .committed },
            transport: transport2,
            ackWatchdogSeconds: 0.05,
            bgDoorbellDelaySeconds: 0.0,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )
        await manager2.processIncomingPayload(device: device, rawData: slab)
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(manager2.connectionStatus, .ready)
        XCTAssertEqual(transport2.sentAcks.count, 1)
        XCTAssertTrue(manager2.isLinkStalled)
    }

    @MainActor
    func testRetryStalledLinkReconnectsIgnoresInboundAndStaleCompletionsAndReStallsIfStillWedged() async throws {
        func waitFor(_ label: String, condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(condition(), "Timed out waiting for \(label)")
        }

        let device = GarminDeviceDescriptor(uuid: "B8FAA38F-5B48-1113-B6C9-F887021F5113", friendlyName: "Forerunner 970")
        let transport = MockGarminTransport()
        transport.simulateSendStall = true
        let manager = GarminWatchManager(
            contactStore: GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("retry-state.json")),
            spool: GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("retry-slabs", isDirectory: true)) { _ in .committed },
            transport: transport,
            ackWatchdogSeconds: 0.05,
            bgDoorbellDelaySeconds: 0.0,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )
        let slab1 = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq,
            segId: 1, seq: 0, segEpochSec: 1_796_410_000, tzOffsetMin: -420, relMs: 300_000,
            payload: Data("OggS-1".utf8)
        )
        await manager.processIncomingPayload(device: device, rawData: slab1)
        try await waitFor("initial stall watchdog") { manager.isLinkStalled }
        XCTAssertEqual(transport.sentAcks.count, 1)
        let wedgedCompletion = transport.capturedCompletions.first

        // Negative twin: inbound packet while stalled must NOT clear isLinkStalled or issue sendAck (CIQQA-4834).
        let statusFrame = GarminSlv3Protocol.encodeSlvs(
            protoVer: 1, batPct: 80, segId: 1, freeKb: 1024, writeMaxMs: 20,
            droppedChunks: 0, bgWakeCount: 1, resetCount: 0, txErrs: 0,
            pendingSlabs: 1, statusFlags: 0, lastEndReason: GarminSlv3Protocol.endNone
        )
        await manager.processIncomingPayload(device: device, rawData: statusFrame)
        XCTAssertTrue(manager.isLinkStalled)
        XCTAssertEqual(transport.sentAcks.count, 1)

        // Retry when reconnect drops to .connectedAwaitingCharacteristics (matching LiveGarminConnectIQAdapter)
        // and .ready never arrives: bounded watchdog must re-surface isLinkStalled instead of staying quiet.
        transport.reconnectDropsToAwaiting = true
        manager.retryStalledLink()
        XCTAssertEqual(transport.reconnectCalls, [device])
        XCTAssertEqual(manager.connectionStatus, .connectedAwaitingCharacteristics)
        try await waitFor("reconnect awaiting-characteristics watchdog") { manager.isLinkStalled }
        XCTAssertEqual(transport.sentAcks.count, 1)

        // Inbound-driven .connectedAwaitingCharacteristics -> .ready after a failed retry must NOT
        // clear isLinkStalled (CIQQA-4834: watch packets keep arriving on an already-connected link).
        transport.connectionStatus = .ready
        transport.onEvent?(.connectionStatusChanged(deviceUUID: device.uuid, status: .ready))
        try await waitFor("connection status reflects ready while staying stalled") { manager.connectionStatus == .ready }
        XCTAssertTrue(manager.isLinkStalled)
        XCTAssertEqual(transport.sentAcks.count, 1)

        // A genuine disconnect (.notConnected -> .connectedAwaitingCharacteristics -> .ready) while
        // stalled DOES clear isLinkStalled once the BLE link re-establishes.
        transport.connectionStatus = .notConnected
        transport.onEvent?(.connectionStatusChanged(deviceUUID: device.uuid, status: .notConnected))
        try await waitFor("genuine disconnect observed") { manager.connectionStatus == .notConnected }
        XCTAssertTrue(manager.isLinkStalled)
        transport.connectionStatus = .connectedAwaitingCharacteristics
        transport.onEvent?(.connectionStatusChanged(deviceUUID: device.uuid, status: .connectedAwaitingCharacteristics))
        try await waitFor("awaiting characteristics after disconnect") { manager.connectionStatus == .connectedAwaitingCharacteristics }
        XCTAssertTrue(manager.isLinkStalled)
        transport.connectionStatus = .ready
        transport.onEvent?(.connectionStatusChanged(deviceUUID: device.uuid, status: .ready))
        try await waitFor("genuine reconnect clears isLinkStalled") { !manager.isLinkStalled }

        // Re-stall for the remaining ackGeneration and failure-probe checks.
        transport.reconnectDropsToAwaiting = false
        transport.simulateSendStall = true
        let slab2 = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq,
            segId: 2, seq: 1, segEpochSec: 1_796_410_300, tzOffsetMin: -420, relMs: 300_000,
            payload: Data("OggS-2".utf8)
        )
        await manager.processIncomingPayload(device: device, rawData: slab2)
        try await waitFor("second stall watchdog") { manager.isLinkStalled }
        XCTAssertEqual(transport.sentAcks.count, 2)
        let wedgedCompletion2 = transport.capturedCompletions.last

        // Non-vacuous ackGeneration check: start a stalled retry probe, deliver the OLD wedged completion
        // as .success while the new probe is in flight, and confirm the new probe's watchdog STILL trips.
        manager.retryStalledLink()
        XCTAssertEqual(transport.sentAcks.count, 3)
        wedgedCompletion?(.success)
        wedgedCompletion2?(.success)
        try await waitFor("second stalled probe ignores stale success and re-stalls") { manager.isLinkStalled }

        // Retry probe receiving transport .failure fails closed back to isLinkStalled == true.
        transport.simulateSendStall = false
        transport.nextSendOutcome = .failure("sdk_unavailable")
        manager.retryStalledLink()
        try await waitFor("failed retry probe restores isLinkStalled") { transport.sentAcks.count == 4 && manager.isLinkStalled }

        // A disconnect (.notConnected) that occurs while retryStalledLink() is in flight must be
        // preserved when the reconnect watchdog re-stalls, so a later .ready clears isLinkStalled.
        transport.reconnectDropsToAwaiting = true
        transport.simulateSendStall = true
        manager.retryStalledLink()
        XCTAssertTrue(manager.isRetryingStalledLink)
        transport.connectionStatus = .notConnected
        transport.onEvent?(.connectionStatusChanged(deviceUUID: device.uuid, status: .notConnected))
        try await waitFor("disconnect during retry observed") { manager.connectionStatus == .notConnected }
        try await waitFor("reconnect watchdog re-stalls after disconnect") { manager.isLinkStalled && !manager.isRetryingStalledLink }
        transport.connectionStatus = .connectedAwaitingCharacteristics
        transport.onEvent?(.connectionStatusChanged(deviceUUID: device.uuid, status: .connectedAwaitingCharacteristics))
        try await waitFor("awaiting characteristics after retry-window disconnect") { manager.connectionStatus == .connectedAwaitingCharacteristics }
        XCTAssertTrue(manager.isLinkStalled)
        transport.connectionStatus = .ready
        transport.onEvent?(.connectionStatusChanged(deviceUUID: device.uuid, status: .ready))
        try await waitFor("ready after retry-window disconnect clears isLinkStalled") { !manager.isLinkStalled }

        // Re-stall once more so the remaining recovery-and-switch checks run from a stalled state.
        transport.reconnectDropsToAwaiting = false
        transport.simulateSendStall = true
        let slab3 = GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq,
            segId: 3, seq: 2, segEpochSec: 1_796_410_600, tzOffsetMin: -420, relMs: 300_000,
            payload: Data("OggS-3".utf8)
        )
        await manager.processIncomingPayload(device: device, rawData: slab3)
        try await waitFor("third stall watchdog") { manager.isLinkStalled }
        XCTAssertEqual(transport.sentAcks.count, 5)

        // Retry when .ready arrives during reconnect and probe ACK succeeds clears isLinkStalled.
        transport.reconnectDropsToAwaiting = true
        transport.simulateSendStall = false
        transport.nextSendOutcome = .success
        manager.retryStalledLink()
        XCTAssertEqual(transport.reconnectCalls.count, 5)
        transport.connectionStatus = .ready
        transport.onEvent?(.connectionStatusChanged(deviceUUID: device.uuid, status: .ready))
        try await waitFor("probe ACK sent after reconnect ready") { transport.sentAcks.count == 6 && !manager.isLinkStalled }

        // Switching watches mid-retry cancels the old retry watchdog and drops the old queued ACK.
        let newDevice = GarminDeviceDescriptor(uuid: "22222222-3333-4444-5555-666666666666", friendlyName: "Fenix 8")
        transport.parsedSelectionDevice = newDevice
        transport.reconnectDropsToAwaiting = true
        transport.simulateSendStall = true
        manager.retryStalledLink()
        let ackCountBeforeSwitch = transport.sentAcks.count
        manager.handleDeviceSelectionCallback(URL(string: "solstone://garmin-select")!, appleWatchPaired: false)
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(manager.isLinkStalled, "old retry watchdog must not stall newly selected watch")
        transport.connectionStatus = .ready
        transport.onEvent?(.connectionStatusChanged(deviceUUID: newDevice.uuid, status: .ready))
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(transport.sentAcks.count, ackCountBeforeSwitch, "old watch queuedAck must not flush to new watch")
    }

    func testBluetoothOffNeverGrantedNotPairedAndWatchTooOldPresentation() {
        let now = Date(timeIntervalSince1970: 1_796_400_000)
        let device = GarminDeviceDescriptor(uuid: "B8FAA38F-5B48-1113-B6C9-F887021F5113", friendlyName: "Forerunner 970")
        let pairedContact = GarminWatchContactRecord(
            isActivated: true,
            device: device,
            lastContactAt: now.addingTimeInterval(-30),
            firstReceiptAt: now.addingTimeInterval(-3600),
            watchProtoVersion: 1,
            waitingSlabs: 0,
            storageFull: false,
            lastEndReason: GarminSlv3Protocol.endNone,
            lastAckTzKey: nil
        )
        let unpairedDeviceContact = GarminWatchContactRecord(
            isActivated: true,
            device: nil,
            lastContactAt: nil,
            firstReceiptAt: nil,
            watchProtoVersion: nil,
            waitingSlabs: 0,
            storageFull: false,
            lastEndReason: GarminSlv3Protocol.endNone,
            lastAckTzKey: nil
        )

        // Bluetooth off -> calm .off on Home, non-quiet Bluetooth-off Detail headline/symbol.
        let btOff = GarminWatchPageState.evaluate(
            contact: pairedContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOff,
            connectionStatus: .notConnected,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(btOff.deadEnd, .bluetoothOff)
        XCTAssertFalse(btOff.usesAttentionTint)
        XCTAssertEqual(btOff.symbolName, "antenna.radiowaves.left.and.right.slash")
        XCTAssertEqual(btOff.headline, AppStrings.ios_source_garmin_status_bluetoothoff())
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: btOff, isJournalPaired: true).state, .off)

        // Never-granted connectMissing / bluetoothDenied (no paired device) -> calm .readyToSetUp on Home.
        let neverConnect = GarminWatchPageState.evaluate(
            contact: unpairedDeviceContact,
            isConnectMobileInstalled: false,
            bluetoothState: .poweredOn,
            connectionStatus: .notConnected,
            watchAppStatus: .unknown,
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(neverConnect.deadEnd, .connectMissing)
        XCTAssertFalse(neverConnect.usesAttentionTint)
        XCTAssertEqual(neverConnect.actionKind, .getConnect)
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: neverConnect, isJournalPaired: true).state, .readyToSetUp)

        let neverBluetooth = GarminWatchPageState.evaluate(
            contact: unpairedDeviceContact,
            isConnectMobileInstalled: true,
            bluetoothState: .unauthorized,
            connectionStatus: .notConnected,
            watchAppStatus: .unknown,
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(neverBluetooth.deadEnd, .bluetoothDenied)
        XCTAssertFalse(neverBluetooth.usesAttentionTint)
        XCTAssertEqual(neverBluetooth.actionKind, .openSettings)
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: neverBluetooth, isJournalPaired: true).state, .readyToSetUp)

        // Once a watch WAS paired, connectMissing and bluetoothDenied remain genuine .needsAttention.
        let revokedBluetooth = GarminWatchPageState.evaluate(
            contact: pairedContact,
            isConnectMobileInstalled: true,
            bluetoothState: .unauthorized,
            connectionStatus: .notConnected,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertTrue(revokedBluetooth.usesAttentionTint)
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: revokedBluetooth, isJournalPaired: true).state, .needsAttention)

        // .notPaired has calm tint matching .readyToSetUp on Home.
        let notPaired = GarminWatchPageState.evaluate(
            contact: unpairedDeviceContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .notConnected,
            watchAppStatus: .unknown,
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(notPaired.deadEnd, .notPaired)
        XCTAssertFalse(notPaired.usesAttentionTint)
        XCTAssertEqual(GarminWatchPageState.sourceModel(pageState: notPaired, isJournalPaired: true).state, .readyToSetUp)

        // .watchTooOld offers Connect IQ Store button; .linkStalled offers retryLink.
        var oldWatchContact = pairedContact
        oldWatchContact.watchProtoVersion = 0
        let watchTooOld = GarminWatchPageState.evaluate(
            contact: oldWatchContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(watchTooOld.deadEnd, .watchTooOld)
        XCTAssertEqual(watchTooOld.actionKind, .openStore)

        let stalled = GarminWatchPageState.evaluate(
            contact: pairedContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: true,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        XCTAssertEqual(stalled.deadEnd, .linkStalled)
        XCTAssertEqual(stalled.actionKind, .retryLink)

        // While retryStalledLink() is in flight (awaiting characteristics OR probe ACK in flight on .ready),
        // Home must NOT flip to green .active and Detail must NOT show "linked" or "quiet".
        for inFlightStatus in [GarminConnectionStatus.connectedAwaitingCharacteristics, GarminConnectionStatus.ready] {
            let retrying = GarminWatchPageState.evaluate(
                contact: pairedContact,
                isConnectMobileInstalled: true,
                bluetoothState: .poweredOn,
                connectionStatus: inFlightStatus,
                watchAppStatus: .installed(version: 1),
                isLinkStalled: false,
                isRetryingStalledLink: true,
                isJournalPaired: true,
                waitingOnPhoneCount: 0,
                now: now
            )
            XCTAssertEqual(retrying.deadEnd, .reconnectingLink)
            XCTAssertFalse(retrying.usesAttentionTint)
            XCTAssertEqual(retrying.headline, SourceVocabulary.sourceStateCheckingLabel)
            XCTAssertNotEqual(retrying.headline, AppStrings.ios_source_garmin_status_linked())
            XCTAssertNotEqual(retrying.headline, AppStrings.ios_source_garmin_status_quiet())
            XCTAssertNil(retrying.actionKind)
            XCTAssertEqual(
                GarminWatchPageState.sourceModel(pageState: retrying, isJournalPaired: true).state,
                .checking
            )
        }
    }

    func testLostFirstReplyReplayRetainsFullSegmentAfterRestart() async {
        func syntheticPayload(seq: Int, size: Int) -> Data {
            Data((0..<size).map { UInt8(($0 * 23 + seq) & 0xFF) })
        }
        func makeSlab(seq: Int, flags: UInt8, size: Int = 8192) -> Data {
            GarminSlv3Protocol.encodeSlv3(
                flags: flags,
                segId: 1,
                seq: Int64(seq),
                segEpochSec: 1_797_000_000,
                tzOffsetMin: -420,
                relMs: Int64(seq * 2400),
                payload: syntheticPayload(seq: seq, size: size)
            )
        }
        actor Collector {
            var segments: [GarminCommittedSegment] = []
            func record(_ segment: GarminCommittedSegment) -> GarminCommitOutcome {
                if let existing = self.segments.first(where: { $0.itemID == segment.itemID }) {
                    return existing.audioData == segment.audioData ? .duplicate : .conflict
                }
                self.segments.append(segment)
                return .committed
            }
        }
        let dev = "1"
        let tail = makeSlab(
            seq: 8,
            flags: GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagSegPartial | GarminSlv3Protocol.flagAckReq,
            size: 431
        )

        // Uninterrupted control
        let ctrlCollector = Collector()
        let ctrlSpool = GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("ctrl-slabs", isDirectory: true)) {
            await ctrlCollector.record($0)
        }
        for i in 0..<8 {
            let flags: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 7 ? GarminSlv3Protocol.flagAckReq : 0)
            _ = await ctrlSpool.onSlab(deviceKey: dev, rawSlab: makeSlab(seq: i, flags: flags))
        }
        _ = await ctrlSpool.onSlab(deviceKey: dev, rawSlab: tail)
        let ctrlAudio = await ctrlCollector.segments.first!.audioData
        let ctrlSha = GarminSlv3Protocol.dataSha256Hex(ctrlAudio)

        let slabsURL = self.tempRoot.appendingPathComponent("fresh-retry-slabs", isDirectory: true)
        let collector = Collector()
        let spool1 = GarminSlabSpool(rootURL: slabsURL) { await collector.record($0) }
        let first = (0..<8).map { i in
            let flags: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 7 ? GarminSlv3Protocol.flagAckReq : 0)
            return makeSlab(seq: i, flags: flags)
        }
        for slab in first {
            _ = await spool1.onSlab(deviceKey: dev, rawSlab: slab)
        }
        // Reopen on same disk after lost ACK 7; replay 0..7 with MORE on 7, then closing slab 8 (431 B).
        let spool2 = GarminSlabSpool(rootURL: slabsURL) { await collector.record($0) }
        let replay = Array(first.prefix(7)) + [makeSlab(seq: 7, flags: GarminSlv3Protocol.flagAckReq | GarminSlv3Protocol.flagMorePending)]
        for (idx, slab) in replay.enumerated() {
            let res = await spool2.onSlab(deviceKey: dev, rawSlab: slab)
            XCTAssertEqual(res.ackSeq, Int64(idx), "must track verified seq \(idx)")
            XCTAssertEqual(res.shouldAck, idx == 7, "fg shouldAck on seq \(idx)")
            XCTAssertEqual(res.segmentsCommitted, 0, "must not prematurely seal on replay seq \(idx)")
        }
        let endRes = await spool2.onSlab(deviceKey: dev, rawSlab: tail)
        XCTAssertEqual(endRes.ackSeq, 8)
        XCTAssertEqual(endRes.shouldAck, true)
        let committed = await collector.segments
        XCTAssertEqual(committed.count, 1)
        XCTAssertEqual(committed.first?.audioData.count, 65_967)
        XCTAssertEqual(GarminSlv3Protocol.dataSha256Hex(committed[0].audioData), ctrlSha)
        XCTAssertEqual(committed.first?.durationSeconds, 21)

        // Restart and repeat ending 8 -> idempotent
        let spool3 = GarminSlabSpool(rootURL: slabsURL) { await collector.record($0) }
        let dupRes = await spool3.onSlab(deviceKey: dev, rawSlab: tail)
        XCTAssertEqual(dupRes.ackSeq, 8)
        XCTAssertEqual(dupRes.shouldAck, true)
        XCTAssertEqual(dupRes.segmentsCommitted, 0)
        let afterDup = await collector.segments
        XCTAssertEqual(afterDup.count, 1)
    }

    func testReplayCoversOvershootBurstBoundariesBackgroundAndRestarts() async {
        func makeSlab(seq: Int, flags: UInt8, size: Int = 9216, segId: Int = 1, epoch: Int64 = 1_797_100_000, seed: Int? = nil) -> Data {
            let s = seed ?? seq
            return GarminSlv3Protocol.encodeSlv3(
                flags: flags,
                segId: segId,
                seq: Int64(seq),
                segEpochSec: epoch,
                tzOffsetMin: -420,
                relMs: Int64(seq * 2000),
                payload: Data((0..<size).map { UInt8(($0 * 17 + s * 31) & 0xFF) })
            )
        }
        actor Collector {
            var segments: [GarminCommittedSegment] = []
            func record(_ segment: GarminCommittedSegment) -> GarminCommitOutcome {
                self.segments.append(segment)
                return .committed
            }
        }

        // Canonical comparison ignores only 0x1C volatile flags and handles non-zero startIndex Data slices.
        let base = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart)
        let patched = makeSlab(
            seq: 0,
            flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagAckReq
                | GarminSlv3Protocol.flagMorePending | GarminSlv3Protocol.flagBgOrigin
        )
        let prefixed = Data([0xAA, 0xBB]) + patched
        let slice = prefixed.dropFirst(2)
        XCTAssertEqual(slice.startIndex, 2)
        XCTAssertTrue(GarminSlv3Protocol.slabsCanonicallyEqual(base, slice))
        XCTAssertEqual(GarminSlv3Protocol.canonicalSlabSha256(base), GarminSlv3Protocol.canonicalSlabSha256(slice))
        let nonVolatile = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegPartial)
        XCTAssertFalse(GarminSlv3Protocol.slabsCanonicallyEqual(base, nonVolatile))

        // retry, growth, background with 9,216 B overshoot slabs
        for variant in ["retry", "growth", "background"] {
            let url = self.tempRoot.appendingPathComponent("slabs-\(variant)", isDirectory: true)
            let col = Collector()
            let s1 = GarminSlabSpool(rootURL: url) { await col.record($0) }
            for i in 0..<8 {
                let f: UInt8 = (i == 0 ? GarminSlv3Protocol.flagSegStart : 0) | (i == 7 ? GarminSlv3Protocol.flagAckReq : 0)
                _ = await s1.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: f))
            }
            let s2 = GarminSlabSpool(rootURL: url) { await col.record($0) }
            let bgBit: UInt8 = variant == "background" ? GarminSlv3Protocol.flagBgOrigin : 0
            let moreBit: UInt8 = variant == "growth" ? GarminSlv3Protocol.flagMorePending : 0
            for i in 0..<8 {
                let f: UInt8 = (i == 0 ? GarminSlv3Protocol.flagSegStart : 0)
                    | (i == 7 ? GarminSlv3Protocol.flagAckReq | moreBit : 0) | bgBit
                let r = await s2.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: f))
                XCTAssertEqual(r.ackSeq, Int64(i), "\(variant) seq \(i)")
                XCTAssertEqual(r.shouldAck, variant == "background" || i == 7, "\(variant) shouldAck \(i)")
                XCTAssertEqual(r.segmentsCommitted, 0)
            }
            let end = await s2.onSlab(
                deviceKey: "dev",
                rawSlab: makeSlab(seq: 8, flags: GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq | bgBit, size: 500)
            )
            XCTAssertEqual(end.ackSeq, 8)
            let segs = await col.segments
            XCTAssertEqual(segs.count, 1)
            XCTAssertEqual(segs[0].audioData.count, 8 * 9216 + 500)
        }

        // shift (12) and wake (24) bursts + 0..11 same burst
        for burst in [12, 24] {
            let url = self.tempRoot.appendingPathComponent("slabs-burst-\(burst)", isDirectory: true)
            let col = Collector()
            let s1 = GarminSlabSpool(rootURL: url) { await col.record($0) }
            for i in 0..<8 {
                let f: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 7 ? GarminSlv3Protocol.flagAckReq : 0)
                _ = await s1.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: f, size: 256))
            }
            let s2 = GarminSlabSpool(rootURL: url) { await col.record($0) }
            for i in 0..<burst {
                let f: UInt8 = (i == 0 ? GarminSlv3Protocol.flagSegStart : 0)
                    | (i == burst - 1 ? GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq : 0)
                let r = await s2.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: f, size: 256))
                XCTAssertEqual(r.ackSeq, Int64(i))
            }
            let segs = await col.segments
            XCTAssertEqual(segs.count, 1)
            XCTAssertEqual(segs[0].audioData.count, burst * 256)
        }

        // Cross-wake split with process restart mid-replay: 0, restart, 1..3, restart, 4..8
        let splitURL = self.tempRoot.appendingPathComponent("slabs-split-wake", isDirectory: true)
        let splitCol = Collector()
        let s0 = GarminSlabSpool(rootURL: splitURL) { await splitCol.record($0) }
        for i in 0..<8 { _ = await s0.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: i == 0 ? GarminSlv3Protocol.flagSegStart : 0, size: 256)) }
        let s1 = GarminSlabSpool(rootURL: splitURL) { await splitCol.record($0) }
        let r0 = await s1.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagBgOrigin, size: 256))
        XCTAssertEqual(r0.ackSeq, 0)
        let s2 = GarminSlabSpool(rootURL: splitURL) { await splitCol.record($0) }
        for i in 1...3 {
            let r = await s2.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: GarminSlv3Protocol.flagBgOrigin, size: 256))
            XCTAssertEqual(r.ackSeq, Int64(i))
        }
        let s3 = GarminSlabSpool(rootURL: splitURL) { await splitCol.record($0) }
        for i in 4...7 {
            let r = await s3.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: GarminSlv3Protocol.flagBgOrigin, size: 256))
            XCTAssertEqual(r.ackSeq, Int64(i))
        }
        let end = await s3.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 8, flags: GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq, size: 100))
        XCTAssertEqual(end.ackSeq, 8)
        let splitSegs = await splitCol.segments
        XCTAssertEqual(splitSegs.count, 1)
        XCTAssertEqual(splitSegs[0].audioData.count, 8 * 256 + 100)
    }

    func testReplayConflictsLegacyStateEvictionAndMapper() async throws {
        // Pin literal pre-change UUID output for deterministicSegmentID.
        XCTAssertEqual(
            GarminSlv3Protocol.deterministicSegmentID(deviceKey: "device-fr970-1", segEpochSec: 1_797_000_000, segId: 1).uuidString.lowercased(),
            "66b2674e-4ea6-50dd-b4ba-3e071ef99b6c"
        )
        let altUUID = GarminSlv3Protocol.deterministicSegmentID(
            deviceKey: "device-fr970-1",
            segEpochSec: 1_797_000_000,
            segId: 1,
            contentSha256: String(repeating: "a", count: 64)
        )
        XCTAssertNotEqual(altUUID.uuidString.lowercased(), "66b2674e-4ea6-50dd-b4ba-3e071ef99b6c")

        // Exercise ObserverAudioTransferEnqueuer.mapGarminCommitError directly.
        XCTAssertEqual(
            ObserverAudioTransferEnqueuer.mapGarminCommitError(TransferEnqueueIfAbsentError.unverifiedOwnership(.conflict(.payloadMismatch))),
            .conflict
        )
        XCTAssertEqual(
            ObserverAudioTransferEnqueuer.mapGarminCommitError(TransferEnqueueIfAbsentError.unverifiedOwnership(.conflict(.manifestMismatch))),
            .conflict
        )
        for verdict in [
            TransferOwnershipVerdict.conflict(.payloadUnreadable),
            .conflict(.manifestUndecodable),
            .conflict(.ownerConflict),
            .stagingOnly,
        ] {
            if case .failed = ObserverAudioTransferEnqueuer.mapGarminCommitError(TransferEnqueueIfAbsentError.unverifiedOwnership(verdict)) {
                // expected
            } else {
                XCTFail("expected .failed for \(verdict)")
            }
        }
        struct DummyError: Error {}
        if case .failed = ObserverAudioTransferEnqueuer.mapGarminCommitError(DummyError()) {
            // expected
        } else {
            XCTFail("expected .failed for generic error")
        }

        func makePayload(seq: Int, size: Int = 8192, seed: Int? = nil) -> Data {
            let s = seed ?? seq
            return Data((0..<size).map { UInt8(($0 * 23 + s) & 0xFF) })
        }
        func makeSlab(seq: Int, flags: UInt8, segId: Int = 1, epoch: Int64 = 1_797_000_000, payload: Data) -> Data {
            GarminSlv3Protocol.encodeSlv3(
                flags: flags, segId: segId, seq: Int64(seq), segEpochSec: epoch,
                tzOffsetMin: -420, relMs: Int64(seq * 2400), payload: payload
            )
        }
        actor Store {
            var segments: [GarminCommittedSegment] = []
            var forceDoubleConflict = false
            func setDoubleConflict(_ v: Bool) { self.forceDoubleConflict = v }
            func record(_ seg: GarminCommittedSegment) -> GarminCommitOutcome {
                if self.forceDoubleConflict { return .conflict }
                if let existing = self.segments.first(where: { $0.itemID == seg.itemID }) {
                    return existing.audioData == seg.audioData ? .duplicate : .conflict
                }
                self.segments.append(seg)
                return .committed
            }
        }

        // Unsampled byte flip in slab 1 (preserving fastTag16) in changed, changedBG, splitRestart
        for mode in ["changed", "changedBG", "splitRestart"] {
            let url = self.tempRoot.appendingPathComponent("slabs-\(mode)", isDirectory: true)
            let store = Store()
            let orig = (0..<8).map { makePayload(seq: $0) }
            var alt1 = orig[1]
            alt1[7] ^= 0x5A
            XCTAssertEqual(
                GarminSlv3Protocol.fastTag16(orig[1], offset: 0, length: orig[1].count),
                GarminSlv3Protocol.fastTag16(alt1, offset: 0, length: alt1.count)
            )
            let tailPayload = makePayload(seq: 8, size: 431)
            let s1 = GarminSlabSpool(rootURL: url) { await store.record($0) }
            for i in 0..<8 {
                let f: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 7 ? GarminSlv3Protocol.flagAckReq : 0)
                _ = await s1.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: f, payload: orig[i]))
            }
            let bg: UInt8 = mode == "changedBG" ? GarminSlv3Protocol.flagBgOrigin : 0
            let s2 = GarminSlabSpool(rootURL: url) { await store.record($0) }
            let r0 = await s2.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | bg, payload: orig[0]))
            XCTAssertEqual(r0.ackSeq, 0)
            let s3 = mode == "splitRestart" ? GarminSlabSpool(rootURL: url) { await store.record($0) } : s2
            let r1 = await s3.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: bg, payload: alt1))
            XCTAssertEqual(r1.ackSeq, 1)
            for i in 2..<8 {
                _ = await s3.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: (i == 7 ? GarminSlv3Protocol.flagAckReq : 0) | bg, payload: orig[i]))
            }
            let tail = makeSlab(seq: 8, flags: GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagSegPartial | GarminSlv3Protocol.flagAckReq | bg, payload: tailPayload)
            let end = await s3.onSlab(deviceKey: "dev", rawSlab: tail)
            XCTAssertEqual(end.ackSeq, 8)
            let dup = await s3.onSlab(deviceKey: "dev", rawSlab: tail)
            XCTAssertEqual(dup.segmentsCommitted, 0)
            let segs = await store.segments
            XCTAssertEqual(segs.count, 2)
            let expectedOrig = orig.reduce(Data(), +)
            let expectedAlt = orig[0] + alt1 + orig.dropFirst(2).reduce(Data(), +) + tailPayload
            XCTAssertTrue(segs.contains { $0.audioData == expectedOrig })
            XCTAssertTrue(segs.contains { $0.audioData == expectedAlt })
        }

        // Literal legacy state.json -> invokes commitSegment on base ID, retries disambiguated ID on .conflict; double conflict fails closed
        let legURL = self.tempRoot.appendingPathComponent("slabs-legacy", isDirectory: true)
        let legDev = legURL.appendingPathComponent("dev_dev", isDirectory: true)
        try FileManager.default.createDirectory(at: legDev, withIntermediateDirectories: true)
        let baseID = GarminSlv3Protocol.deterministicSegmentID(deviceKey: "dev", segEpochSec: 1_797_000_000, segId: 9).uuidString.lowercased()
        let rawLegacy = #"{"contiguousAckSeq": 7, "committedSegmentIDs": ["\#(baseID)"]}"#
        try Data(rawLegacy.utf8).write(to: legDev.appendingPathComponent("state.json"))
        let legStore = Store()
        let legSpool = GarminSlabSpool(rootURL: legURL) { seg in
            if seg.itemID.uuidString.lowercased() == baseID {
                return .conflict
            }
            return await legStore.record(seg)
        }
        let s8 = makeSlab(seq: 8, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq, segId: 9, payload: Data("new-audio".utf8))
        let r8 = await legSpool.onSlab(deviceKey: "dev", rawSlab: s8)
        XCTAssertEqual(r8.ackSeq, 8)
        let legSegs = await legStore.segments
        XCTAssertEqual(legSegs.count, 1)
        XCTAssertNotEqual(legSegs[0].itemID.uuidString.lowercased(), baseID)

        // Double conflict fails closed
        await legStore.setDoubleConflict(true)
        let dblSpool = GarminSlabSpool(rootURL: legURL) { await legStore.record($0) }
        let s9 = makeSlab(seq: 9, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq, segId: 10, payload: Data("dbl".utf8))
        let r9 = await dblSpool.onSlab(deviceKey: "dev", rawSlab: s9)
        XCTAssertEqual(r9.ackSeq, 8)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: legDev.path).contains { $0.hasPrefix("seg_") })

        // Eviction: seed [idKey, x_1..x_500], re-commit idKey (.duplicate), push 20 -> present once + digest intact; push 492 more (512 after idKey) -> both evicted
        let evURL = self.tempRoot.appendingPathComponent("slabs-evict", isDirectory: true)
        let evDev = evURL.appendingPathComponent("dev_dev", isDirectory: true)
        try FileManager.default.createDirectory(at: evDev, withIntermediateDirectories: true)
        let idKey = GarminSlv3Protocol.deterministicSegmentID(deviceKey: "dev", segEpochSec: 1_797_000_000, segId: 1).uuidString.lowercased()
        let fillerIDs = (1...500).map { "00000000-0000-5000-8000-\(String(format: "%012d", $0))" }
        let seedObj: [String: Any] = [
            "contiguousAckSeq": 1000,
            "committedSegmentIDs": [idKey] + fillerIDs,
        ]
        try JSONSerialization.data(withJSONObject: seedObj).write(to: evDev.appendingPathComponent("state.json"))
        let evSpool = GarminSlabSpool(rootURL: evURL) { seg in
            seg.itemID.uuidString.lowercased() == idKey ? .duplicate : .committed
        }
        // Re-commit idKey at seq 1001 returning .duplicate (no digest yet in legacy seed, so commitSegment is called)
        _ = await evSpool.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1001, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 1, payload: Data("orig".utf8)))
        for i in 1...20 {
            _ = await evSpool.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1001 + i, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 2000 + i, payload: Data("n\(i)".utf8)))
        }
        func readStateJSON() throws -> (ids: [String], digests: [String: String]) {
            let data = try Data(contentsOf: evDev.appendingPathComponent("state.json"))
            let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (dict["committedSegmentIDs"] as? [String] ?? [], dict["committedSegmentDigests"] as? [String: String] ?? [:])
        }
        let after20 = try readStateJSON()
        XCTAssertEqual(after20.ids.filter { $0 == idKey }.count, 1)
        XCTAssertNotNil(after20.digests[idKey])
        for i in 21...512 {
            _ = await evSpool.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1001 + i, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 2000 + i, payload: Data("n\(i)".utf8)))
        }
        let after512 = try readStateJSON()
        XCTAssertFalse(after512.ids.contains(idKey))
        XCTAssertNil(after512.digests[idKey])
        XCTAssertEqual(after512.ids.count, 512)
        XCTAssertEqual(after512.digests.count, 512)
    }

    /// A phone with no saved state meets a watch in the middle of a clip. It can't tell slabs another phone
    /// confirmed from slabs that are only late, so it keeps what comes, confirms nothing, and waits.
    func testAPhoneWithNoStateKeepsWhatItGetsAndWaitsForTheEarlierSlabs() async throws {
        let epoch: Int64 = 1_797_200_000
        func slab(_ seq: Int, _ flags: UInt8 = 0, segId: Int = 1, size: Int = 9216) -> Data {
            GarminSlv3Protocol.encodeSlv3(
                flags: flags, segId: segId, seq: Int64(seq), segEpochSec: epoch + Int64(segId * 200),
                tzOffsetMin: -420, relMs: Int64(seq * 1000),
                payload: Data((0..<size).map { UInt8(($0 * 13 + seq * 7) & 0xFF) })
            )
        }
        func payload(_ slabs: [Data]) -> Data { slabs.reduce(into: Data()) { $0.append(GarminSlv3Protocol.parseSlv3($1)!.payload) } }
        actor Store {
            var segments: [GarminCommittedSegment] = []
            func record(_ segment: GarminCommittedSegment) -> GarminCommitOutcome {
                self.segments.append(segment)
                return .committed
            }
        }
        let (start, end, ack) = (GarminSlv3Protocol.flagSegStart, GarminSlv3Protocol.flagSegEnd, GarminSlv3Protocol.flagAckReq)
        let early = (0..<8).map { slab($0, $0 == 0 ? start : 0) }
        // The rest of that clip, its last slab over 8,192 bytes, and a whole clip after it.
        let late = [slab(8), slab(9, end, size: 8193), slab(10, start | end | ack, segId: 2)]
        let root = self.tempRoot.appendingPathComponent("no-state", isDirectory: true)
        let store = Store()

        func held() throws -> [Data] {
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            return try files.filter { $0.lastPathComponent.hasPrefix("slab_") }.map { try Data(contentsOf: $0) }
                .sorted { GarminSlv3Protocol.parseSlv3($0)!.seq < GarminSlv3Protocol.parseSlv3($1)!.seq }
        }
        for _ in 0..<3 {
            // Each time the phone app starts again and the watch sends the same slabs.
            let spool = GarminSlabSpool(rootURL: root) { await store.record($0) }
            for item in late {
                let answer = await spool.onSlab(deviceKey: "dev", rawSlab: item)
                XCTAssertEqual(answer.ackSeq, -1, "nothing is confirmed, so the watch keeps its copies")
                XCTAssertEqual(answer.segmentsCommitted, 0)
            }
            XCTAssertEqual(try held(), late)
        }

        let spool = GarminSlabSpool(rootURL: root) { await store.record($0) }
        var last: Int64 = -1
        for item in early { last = await spool.onSlab(deviceKey: "dev", rawSlab: item).ackSeq }
        XCTAssertEqual(last, 10)
        let segments = await store.segments
        XCTAssertEqual(segments.map(\.segId), [1, 2])
        XCTAssertEqual(segments.map(\.isPartial), [false, false])
        XCTAssertEqual(segments.map(\.audioData), [payload(early + late.prefix(2)), payload([late[2]])])
    }

    func testReplayMultiSegmentOutOfOrderResetsAndFailureModes() async throws {
        func makeSlab(seq: Int, flags: UInt8, segId: Int = 1, epoch: Int64 = 1_797_200_000, seed: Int? = nil, size: Int = 64) -> Data {
            let s = seed ?? seq
            return GarminSlv3Protocol.encodeSlv3(
                flags: flags, segId: segId, seq: Int64(seq), segEpochSec: epoch,
                tzOffsetMin: -420, relMs: 1000,
                payload: Data((0..<size).map { UInt8(($0 * 13 + s * 7) & 0xFF) })
            )
        }
        actor Store {
            var segments: [GarminCommittedSegment] = []
            func record(_ seg: GarminCommittedSegment) -> GarminCommitOutcome {
                if let e = self.segments.first(where: { $0.itemID == seg.itemID }) {
                    return e.audioData == seg.audioData ? .duplicate : .conflict
                }
                self.segments.append(seg)
                return .committed
            }
        }

        // 1. Twice / multi-seg / orphan-sealed divergence / re-replay replayBaseSeq reset
        let dTwice = self.tempRoot.appendingPathComponent("twice", isDirectory: true)
        let stTwice = Store()
        let a0 = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart)
        let a1 = makeSlab(seq: 1, flags: 0)
        let a2 = makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq)
        let spT1 = GarminSlabSpool(rootURL: dTwice) { await stTwice.record($0) }
        _ = await spT1.onSlab(deviceKey: "dev", rawSlab: a0)
        _ = await spT1.onSlab(deviceKey: "dev", rawSlab: a1)
        _ = await spT1.onSlab(deviceKey: "dev", rawSlab: a2)
        let spT2 = GarminSlabSpool(rootURL: dTwice) { await stTwice.record($0) }
        let rt0 = await spT2.onSlab(deviceKey: "dev", rawSlab: a0)
        let rt1 = await spT2.onSlab(deviceKey: "dev", rawSlab: a1)
        XCTAssertEqual(rt0.ackSeq, 0)
        XCTAssertEqual(rt1.ackSeq, 1)
        let spT3 = GarminSlabSpool(rootURL: dTwice) { await stTwice.record($0) }
        _ = await spT3.onSlab(deviceKey: "dev", rawSlab: a0)
        _ = await spT3.onSlab(deviceKey: "dev", rawSlab: a1)
        let rt2 = await spT3.onSlab(deviceKey: "dev", rawSlab: a2)
        XCTAssertEqual(rt2.ackSeq, 2)
        XCTAssertEqual(rt2.segmentsCommitted, 0)
        let twiceEntries = try FileManager.default.contentsOfDirectory(atPath: dTwice.appendingPathComponent("dev_dev").path)
        XCTAssertFalse(twiceEntries.contains { $0 == "replay" || $0.hasPrefix("replay_") })

        // Re-replay replayBaseSeq reset
        let dBase = self.tempRoot.appendingPathComponent("rereplay-base", isDirectory: true)
        let stBase = Store()
        let spBase = GarminSlabSpool(rootURL: dBase) { await stBase.record($0) }
        _ = await spBase.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, segId: 1))
        _ = await spBase.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, segId: 1))
        _ = await spBase.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegEnd, segId: 1))
        _ = await spBase.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 3, flags: GarminSlv3Protocol.flagSegStart, segId: 2, epoch: 1_797_200_100))
        _ = await spBase.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, segId: 1))
        _ = await spBase.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, segId: 1))
        _ = await spBase.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegEnd, segId: 1))
        _ = await spBase.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, segId: 1))
        let rDiv = await spBase.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: GarminSlv3Protocol.flagSegEnd, segId: 1, seed: 999))
        XCTAssertEqual(rDiv.ackSeq, 1)
        let baseSegs = await stBase.segments
        XCTAssertEqual(baseSegs.count, 3)

        // Orphan-sealed divergence retains 0,1 raw bytes
        let dOrph = self.tempRoot.appendingPathComponent("orphan-div", isDirectory: true)
        let stOrph = Store()
        let spOrph = GarminSlabSpool(rootURL: dOrph) { await stOrph.record($0) }
        _ = await spOrph.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, segId: 1))
        _ = await spOrph.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, segId: 1))
        _ = await spOrph.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegStart, segId: 2, epoch: 1_797_200_100))
        _ = await spOrph.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, segId: 1))
        _ = await spOrph.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, segId: 1))
        let ro2 = await spOrph.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegEnd, segId: 1, seed: 777))
        XCTAssertEqual(ro2.ackSeq, 2)
        let orphSegs = await stOrph.segments
        XCTAssertEqual(orphSegs.count, 3)

        // 2. Out-of-order replay (0, 2, then 1; 8 while replayVerifiedSeq == 2)
        let dOoo = self.tempRoot.appendingPathComponent("ooo-replay", isDirectory: true)
        let stOoo = Store()
        let spOoo = GarminSlabSpool(rootURL: dOoo) { await stOoo.record($0) }
        for i in 0...7 { _ = await spOoo.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: i == 0 ? GarminSlv3Protocol.flagSegStart : 0)) }
        _ = await spOoo.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        let o2 = await spOoo.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagAckReq))
        XCTAssertEqual(o2.ackSeq, 0)
        XCTAssertFalse(o2.queueDrained)
        let o1 = await spOoo.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0))
        XCTAssertEqual(o1.ackSeq, 2)
        let o8 = await spOoo.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 8, flags: GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq))
        XCTAssertEqual(o8.ackSeq, 2)
        for i in 3...6 { _ = await spOoo.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: 0)) }
        let o7 = await spOoo.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 7, flags: GarminSlv3Protocol.flagAckReq))
        XCTAssertEqual(o7.ackSeq, 8)
        let oooSegs = await stOoo.segments
        XCTAssertEqual(oooSegs.count, 1)

        // Out-of-order divergence during replay: 0, 2', then matching 1 -> both recordings preserved unspliced
        let dOooDiv = self.tempRoot.appendingPathComponent("ooo-div", isDirectory: true)
        let stOooDiv = Store()
        let spOooDiv = GarminSlabSpool(rootURL: dOooDiv) { await stOooDiv.record($0) }
        for i in 0...3 { _ = await spOooDiv.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: i == 0 ? GarminSlv3Protocol.flagSegStart : 0)) }
        _ = await spOooDiv.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        _ = await spOooDiv.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq, seed: 222))
        let rOooDiv = await spOooDiv.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0))
        XCTAssertEqual(rOooDiv.ackSeq, 2)
        let oooDivSegs = await stOooDiv.segments
        XCTAssertEqual(oooDivSegs.count, 2)
        XCTAssertTrue(oooDivSegs.contains { $0.audioData.count == 4 * 64 })
        XCTAssertTrue(oooDivSegs.contains { $0.audioData.count == 3 * 64 })

        // Multi-segment first burst (0..2(END) committed, 3..7 open): replay 0..7 keeps 3..7 open and commits full 3..8 on 8
        let dMulti = self.tempRoot.appendingPathComponent("multiseg", isDirectory: true)
        let stMulti = Store()
        let spMulti = GarminSlabSpool(rootURL: dMulti) { await stMulti.record($0) }
        _ = await spMulti.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, segId: 1))
        _ = await spMulti.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, segId: 1))
        _ = await spMulti.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegEnd, segId: 1))
        for i in 3...7 {
            _ = await spMulti.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: i == 3 ? GarminSlv3Protocol.flagSegStart : 0, segId: 2, epoch: 1_797_200_100))
        }
        for i in 0...2 {
            let f: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 2 ? GarminSlv3Protocol.flagSegEnd : 0)
            let r = await spMulti.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: f, segId: 1))
            XCTAssertEqual(r.ackSeq, Int64(i))
        }
        for i in 3...7 {
            let r = await spMulti.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: i == 3 ? GarminSlv3Protocol.flagSegStart : 0, segId: 2, epoch: 1_797_200_100))
            XCTAssertEqual(r.ackSeq, Int64(i))
            XCTAssertEqual(r.segmentsCommitted, 0)
        }
        let multiMid = await stMulti.segments.count
        XCTAssertEqual(multiMid, 1)
        let multiEnd = await spMulti.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 8, flags: GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq, segId: 2, epoch: 1_797_200_100))
        XCTAssertEqual(multiEnd.ackSeq, 8)
        let multiSegs = await stMulti.segments
        XCTAssertEqual(multiSegs.count, 2)
        XCTAssertEqual(multiSegs[1].audioData.count, 6 * 64)

        // Genuine reset discarding stale replay slabs and replayBaseSeq = 1 from an aborted replay
        let dStale = self.tempRoot.appendingPathComponent("stale-reset", isDirectory: true)
        let stStale = Store()
        let spStale = GarminSlabSpool(rootURL: dStale) { await stStale.record($0) }
        _ = await spStale.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, segId: 1))
        _ = await spStale.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: GarminSlv3Protocol.flagSegEnd, segId: 1))
        _ = await spStale.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegStart, segId: 2, epoch: 1_797_200_100))
        _ = await spStale.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 3, flags: 0, segId: 2, epoch: 1_797_200_100))
        _ = await spStale.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, segId: 1))
        _ = await spStale.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: GarminSlv3Protocol.flagSegEnd, segId: 1))
        _ = await spStale.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 3, flags: 0, segId: 2, epoch: 1_797_200_100))
        let rStaleReset = await spStale.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, epoch: 1_797_700_000, seed: 88))
        XCTAssertEqual(rStaleReset.ackSeq, 0)
        _ = await spStale.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: GarminSlv3Protocol.flagSegEnd, epoch: 1_797_700_000, seed: 89))
        let staleSegs = await stStale.segments
        XCTAssertEqual(staleSegs.count, 3)

        // 3. Phase 2 pre-existing unacked seg_*/slab_4 conflict (same & different seg_*) preserves 4_A, unwinds, and allows reset
        for diffSeg in [false, true] {
            let dP2c = self.tempRoot.appendingPathComponent("p2-conflict-\(diffSeg)", isDirectory: true)
            let spP2c = GarminSlabSpool(rootURL: dP2c) { _ in .committed }
            let slab4A = makeSlab(seq: 4, flags: 0, seed: 40)
            _ = await spP2c.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
            _ = await spP2c.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0))
            _ = await spP2c.onSlab(deviceKey: "dev", rawSlab: slab4A)
            _ = await spP2c.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
            _ = await spP2c.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 4, flags: 0, segId: diffSeg ? 2 : 1, epoch: diffSeg ? 1_797_300_000 : 1_797_200_000, seed: 41))
            let conf = await spP2c.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: GarminSlv3Protocol.flagAckReq))
            XCTAssertEqual(conf.rejectedReason, "slab_conflict")
            XCTAssertEqual(conf.ackSeq, 1)
            let held4A = try Data(contentsOf: dP2c.appendingPathComponent("dev_dev/seg_1797200000_00001/slab_0000000004.bin"))
            XCTAssertEqual(held4A, slab4A, "Phase 2 conflict must not overwrite existing slab_4")
            let reset = await spP2c.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, epoch: 1_797_400_000, seed: 99))
            XCTAssertNil(reset.rejectedReason)
            XCTAssertEqual(reset.ackSeq, 0)
        }
        // Phase 2 canonical match (same seg_*) idempotently removes replay file
        let dP2m = self.tempRoot.appendingPathComponent("p2-match", isDirectory: true)
        let spP2m = GarminSlabSpool(rootURL: dP2m) { _ in .committed }
        _ = await spP2m.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        _ = await spP2m.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0))
        _ = await spP2m.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 4, flags: 0, seed: 40))
        _ = await spP2m.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        _ = await spP2m.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 4, flags: GarminSlv3Protocol.flagBgOrigin, seed: 40))
        let p2mOk = await spP2m.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: GarminSlv3Protocol.flagAckReq))
        XCTAssertNil(p2mOk.rejectedReason)
        XCTAssertEqual(p2mOk.ackSeq, 1)

        // 4. Genuine reset at H == 0, multi-seg burst, committed-prefix divergence, mismatch codes, and bootstrap guard
        let dH0 = self.tempRoot.appendingPathComponent("h0", isDirectory: true)
        let stH0 = Store()
        let spH0 = GarminSlabSpool(rootURL: dH0) { await stH0.record($0) }
        let old0 = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, seed: 1)
        _ = await spH0.onSlab(deviceKey: "dev", rawSlab: old0)
        let match0 = await spH0.onSlab(deviceKey: "dev", rawSlab: old0)
        XCTAssertEqual(match0.ackSeq, 0)
        let h0CountBefore = await stH0.segments.count
        XCTAssertEqual(h0CountBefore, 0)
        let new0 = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, epoch: 1_797_600_000, seed: 2)
        let resetH0 = await spH0.onSlab(deviceKey: "dev", rawSlab: new0)
        XCTAssertEqual(resetH0.ackSeq, 0)
        let h0CountAfter = await stH0.segments.count
        XCTAssertEqual(h0CountAfter, 1)

        // Mid-run duplicate mismatch (ackSeq == -1), out-of-order mismatch, replay-duplicate mismatch (ackSeq == -1)
        let dMis = self.tempRoot.appendingPathComponent("mismatch", isDirectory: true)
        let spMis = GarminSlabSpool(rootURL: dMis) { _ in .committed }
        _ = await spMis.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        _ = await spMis.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0))
        _ = await spMis.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 3, flags: 0, seed: 30))
        let dupMis = await spMis.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, seed: 99))
        XCTAssertEqual(dupMis.rejectedReason, "slab_conflict")
        XCTAssertEqual(dupMis.ackSeq, -1)
        let oooMis = await spMis.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 3, flags: 0, seed: 31))
        XCTAssertEqual(oooMis.rejectedReason, "slab_conflict")
        XCTAssertEqual(oooMis.ackSeq, 1)
        // Matching pre-existing out-of-order seg_*/slab_2 after slab 3 is staged still advances when re-delivered
        let rOoo2 = await spMis.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: 0, seed: 2))
        XCTAssertEqual(rOoo2.ackSeq, 3)
        _ = await spMis.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        _ = await spMis.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0))
        let repMis = await spMis.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, seed: 77))
        XCTAssertEqual(repMis.rejectedReason, "replay_slab_mismatch")
        XCTAssertEqual(repMis.ackSeq, -1)

        // prior_segment_commit_failed during genuine reset 0_B (Phase 1) + interrupted Phase 1 recovery on 1_B + falsifiable bootstrap guard + differing 0_C rejected
        let dP1 = self.tempRoot.appendingPathComponent("p1-recover", isDirectory: true)
        let stP1 = Store()
        actor Flag { var fail = false; var failEpoch: Int64? = nil; func set(_ v: Bool) { self.fail = v }; func setFailEpoch(_ e: Int64?) { self.failEpoch = e } }
        let p1Flag = Flag()
        let spP1 = GarminSlabSpool(rootURL: dP1) { seg in
            if await p1Flag.fail { return .failed("busy") }
            if let fe = await p1Flag.failEpoch, Int64(seg.startedAt.timeIntervalSince1970) == fe { return .failed("busy_b0") }
            return await stP1.record(seg)
        }
        _ = await spP1.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, seed: 1))
        _ = await spP1.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, seed: 2))
        await p1Flag.set(true)
        let b0 = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, epoch: 1_797_800_000, seed: 10)
        let b1 = makeSlab(seq: 1, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | GarminSlv3Protocol.flagAckReq, segId: 2, epoch: 1_797_800_100, seed: 11)
        let rP1Fail = await spP1.onSlab(deviceKey: "dev", rawSlab: b0)
        XCTAssertEqual(rP1Fail.rejectedReason, "prior_segment_commit_failed")
        XCTAssertEqual(rP1Fail.ackSeq, -1)
        // Resume Phase 1 on 1_B while keeping 0_B failing so bootstrap guard is falsifiable (without it ackSeq becomes 0)
        await p1Flag.set(false)
        await p1Flag.setFailEpoch(1_797_800_000)
        let rB1Held = await spP1.onSlab(deviceKey: "dev", rawSlab: b1)
        XCTAssertEqual(rB1Held.ackSeq, -1)
        XCTAssertFalse(rB1Held.shouldAck)
        let curHeld = await spP1.currentAckSeq(deviceKey: "dev")
        XCTAssertEqual(curHeld, -1)
        let c0 = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, epoch: 1_797_800_000, seed: 20)
        let rc0 = await spP1.onSlab(deviceKey: "dev", rawSlab: c0)
        XCTAssertEqual(rc0.rejectedReason, "slab_conflict")
        XCTAssertEqual(rc0.ackSeq, -1)
        await p1Flag.setFailEpoch(nil)
        let rb1 = await spP1.onSlab(deviceKey: "dev", rawSlab: b1)
        XCTAssertEqual(rb1.ackSeq, 1)
        let p1Segs = await stP1.segments
        XCTAssertEqual(p1Segs.count, 3)

        // 959 vs 960 boundary
        let d960 = self.tempRoot.appendingPathComponent("b960", isDirectory: true)
        let sp960 = GarminSlabSpool(rootURL: d960) { _ in .committed }
        for i in 0...959 {
            _ = await sp960.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: i, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: i + 1, epoch: 1_797_500_000 + Int64(i), size: 8))
        }
        let s959Text = try String(contentsOf: d960.appendingPathComponent("dev_dev/state.json"), encoding: .utf8)
        XCTAssertTrue(s959Text.contains("\"seq\":959"))
        _ = await sp960.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 960, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 961, epoch: 1_797_500_960, size: 8))
        let s960Text = try String(contentsOf: d960.appendingPathComponent("dev_dev/state.json"), encoding: .utf8)
        XCTAssertTrue(s960Text.contains("\"committedPrefixDigests\":[]"))
        let rAfter960 = await sp960.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 1, epoch: 1_798_000_000, size: 8))
        XCTAssertEqual(rAfter960.ackSeq, 0)

        // 5. Invalid state.json payloads fail closed
        let badStates = [
            "{}",
            #"{"contiguousAckSeq": -2}"#,
            #"{"contiguousAckSeq": 5, "replayPhase": 9}"#,
            #"{"contiguousAckSeq": 5, "replayGen": -1}"#,
            #"{"contiguousAckSeq": 5, "replayVerifiedSeq": 5}"#,
            #"{"contiguousAckSeq": 5, "replayVerifiedSeq": 2, "replayBaseSeq": 3}"#,
            #"{"contiguousAckSeq": 5, "replayPhase": 2, "replayVerifiedSeq": 1}"#,
            #"{"contiguousAckSeq": 5, "committedPrefixDigests": [{"seq": 1, "sha256": "\#(String(repeating: "a", count: 64))", "isSegEnd": false}]}"#,
            #"{"contiguousAckSeq": 960, "committedPrefixDigests": [{"seq": 0, "sha256": "\#(String(repeating: "a", count: 64))", "isSegEnd": true}]}"#,
        ]
        for (idx, body) in badStates.enumerated() {
            let d = self.tempRoot.appendingPathComponent("bad-\(idx)", isDirectory: true)
            let dd = d.appendingPathComponent("dev_dev", isDirectory: true)
            try FileManager.default.createDirectory(at: dd, withIntermediateDirectories: true)
            try Data(body.utf8).write(to: dd.appendingPathComponent("state.json"))
            let sp = GarminSlabSpool(rootURL: d) { _ in .committed }
            let cur = await sp.currentAckSeq(deviceKey: "dev")
            XCTAssertEqual(cur, -1)
            let r = await sp.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
            XCTAssertEqual(r.rejectedReason, "storage_read_failed", "bad[\(idx)]")
            XCTAssertEqual(r.ackSeq, -1)
        }
        // Directory-shadowed state.json fails closed
        let dShadState = self.tempRoot.appendingPathComponent("bad-dir-state", isDirectory: true)
        try FileManager.default.createDirectory(at: dShadState.appendingPathComponent("dev_dev/state.json", isDirectory: true), withIntermediateDirectories: true)
        let spShadState = GarminSlabSpool(rootURL: dShadState) { _ in .committed }
        let rShadState = await spShadState.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        XCTAssertEqual(rShadState.rejectedReason, "storage_read_failed")
        XCTAssertEqual(rShadState.ackSeq, -1)

        // 6. Unreadable slab & devDir (EACCES, permissions restored in defer) + corrupt slab_0 + state_write_failed preserving segDir & replay_<oldGen>
        let dPerm = self.tempRoot.appendingPathComponent("perm", isDirectory: true)
        let ddPerm = dPerm.appendingPathComponent("dev_dev", isDirectory: true)
        let spPerm = GarminSlabSpool(rootURL: dPerm) { _ in .committed }
        _ = await spPerm.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        let segName = try FileManager.default.contentsOfDirectory(atPath: ddPerm.path).first { $0.hasPrefix("seg_") }!
        let slab0URL = ddPerm.appendingPathComponent(segName).appendingPathComponent("slab_0000000000.bin")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: slab0URL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: slab0URL.path) }
        let rUnreadable = await spPerm.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        XCTAssertEqual(rUnreadable.rejectedReason, "storage_read_failed")
        XCTAssertEqual(rUnreadable.ackSeq, -1)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: slab0URL.path)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: ddPerm.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ddPerm.path) }
        let rDirDenied = await spPerm.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart))
        XCTAssertTrue(rDirDenied.rejectedReason == "storage_read_failed" || rDirDenied.rejectedReason == "storage_unavailable")
        XCTAssertEqual(rDirDenied.ackSeq, -1)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ddPerm.path)

        // state_write_failed preserves segDir
        let dWF = self.tempRoot.appendingPathComponent("wf", isDirectory: true)
        let ddWF = dWF.appendingPathComponent("dev_dev", isDirectory: true)
        let spWF = GarminSlabSpool(rootURL: dWF) { _ in
            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ddWF.path)
            return .committed
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ddWF.path) }
        let rWF = await spWF.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd))
        XCTAssertEqual(rWF.rejectedReason, "state_write_failed")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ddWF.path)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: ddWF.path).contains { $0.hasPrefix("seg_") })

        // replay_<oldGen> untouched when reset writeState fails; mid-loop corrupt replay/slab_2 returns persisted ackSeq
        let dGen = self.tempRoot.appendingPathComponent("rgen", isDirectory: true)
        let ddGen = dGen.appendingPathComponent("dev_dev", isDirectory: true)
        let spGen = GarminSlabSpool(rootURL: dGen) { _ in .committed }
        _ = await spGen.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, seed: 1))
        _ = await spGen.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, seed: 2))
        _ = await spGen.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegEnd, seed: 3))
        _ = await spGen.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, seed: 1))
        let oldSlab0 = ddGen.appendingPathComponent("replay_1/slab_0000000000.bin")
        // Lock ddGen to 0555 and send a matching 0 against a 1-slab committed (isSegEnd=true) segment in a sibling test so writeState itself fails with "state_write_failed"
        let dGenWS = self.tempRoot.appendingPathComponent("rgen-ws", isDirectory: true)
        let ddGenWS = dGenWS.appendingPathComponent("dev_dev", isDirectory: true)
        let spGenWS = GarminSlabSpool(rootURL: dGenWS) { _ in .committed }
        _ = await spGenWS.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 1, seed: 1))
        _ = await spGenWS.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: GarminSlv3Protocol.flagSegStart, segId: 2, epoch: 1_797_200_100, seed: 2))
        _ = await spGenWS.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 1, seed: 1))
        _ = await spGenWS.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 2, flags: 0, segId: 2, epoch: 1_797_200_100, seed: 3))
        let wsOldSlab2 = ddGenWS.appendingPathComponent("replay_1/slab_0000000002.bin")
        let wsOldBytes = try Data(contentsOf: wsOldSlab2)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ddGenWS.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ddGenWS.path) }
        // Matching seq 0 against .committed(isSegEnd: true) skips ensureDirectory(replay_2) and directly hits writeState!
        let rWSFail = await spGenWS.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 1, seed: 1))
        XCTAssertEqual(rWSFail.rejectedReason, "state_write_failed")
        XCTAssertFalse(rWSFail.shouldAck)
        XCTAssertEqual(rWSFail.ackSeq, -1)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ddGenWS.path)
        XCTAssertEqual(try Data(contentsOf: wsOldSlab2), wsOldBytes)

        // Corrupt replay_1/slab_2 returns persisted ackSeq 0 (not 1)
        let badReplay2 = ddGen.appendingPathComponent("replay_1/slab_0000000002.bin")
        try Data([0x00, 0x01]).write(to: badReplay2)
        let rMid = await spGen.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, seed: 2))
        XCTAssertEqual(rMid.rejectedReason, "storage_read_failed")
        XCTAssertEqual(rMid.ackSeq, 0)
        try FileManager.default.removeItem(at: badReplay2)

        // Missing committed prefix replay_1/slab_0 fails closed on divergence without entering Phase 1
        try FileManager.default.removeItem(at: oldSlab0)
        let rMissingPrefix = await spGen.onSlab(deviceKey: "dev", rawSlab: makeSlab(seq: 1, flags: 0, seed: 77))
        XCTAssertEqual(rMissingPrefix.rejectedReason, "storage_read_failed")
        let genStateText = try String(contentsOf: ddGen.appendingPathComponent("state.json"), encoding: .utf8)
        XCTAssertFalse(genStateText.contains("\"replayPhase\":1"))

        // Interrupted replayPhase == 2 recovery + leftover .tmp cleanup + currentAckSeq
        let dP2 = self.tempRoot.appendingPathComponent("p2-rec", isDirectory: true)
        let ddP2 = dP2.appendingPathComponent("dev_dev", isDirectory: true)
        let r3Dir = ddP2.appendingPathComponent("replay_3", isDirectory: true)
        let destSeg = ddP2.appendingPathComponent("seg_1797200000_00001", isDirectory: true)
        try FileManager.default.createDirectory(at: r3Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destSeg, withIntermediateDirectories: true)
        let p2s0 = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, seed: 10)
        let p2s1 = makeSlab(seq: 1, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 2, epoch: 1_797_200_100, seed: 11)
        try p2s0.write(to: r3Dir.appendingPathComponent("slab_0000000000.bin"))
        try Data([1, 2, 3]).write(to: r3Dir.appendingPathComponent("slab_0000000000.bin.tmp"))
        try p2s0.write(to: destSeg.appendingPathComponent("slab_0000000000.bin"))
        try Data(#"{"contiguousAckSeq": 5, "replayPhase": 2, "replayBaseSeq": -1, "replayGen": 3}"#.utf8).write(to: ddP2.appendingPathComponent("state.json"))
        let stP2 = Store()
        let spP2 = GarminSlabSpool(rootURL: dP2) { await stP2.record($0) }
        let curP2 = await spP2.currentAckSeq(deviceKey: "dev")
        XCTAssertEqual(curP2, -1)
        let rP2 = await spP2.onSlab(deviceKey: "dev", rawSlab: p2s1)
        XCTAssertNil(rP2.rejectedReason)
        XCTAssertEqual(rP2.ackSeq, 1)
        let p2Segs = await stP2.segments
        XCTAssertEqual(p2Segs.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: r3Dir.path))

        // Interrupted replayPhase == 2 with non-sentinel replayBaseSeq == 2 (contiguousAckSeq: 5)
        let dP2ns = self.tempRoot.appendingPathComponent("p2-non-sentinel", isDirectory: true)
        let ddP2ns = dP2ns.appendingPathComponent("dev_dev", isDirectory: true)
        let r1ns = ddP2ns.appendingPathComponent("replay_1", isDirectory: true)
        try FileManager.default.createDirectory(at: r1ns, withIntermediateDirectories: true)
        let p2s3 = makeSlab(seq: 3, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 3, epoch: 1_797_200_200, seed: 33)
        let p2s4 = makeSlab(seq: 4, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 4, epoch: 1_797_200_300, seed: 44)
        try p2s3.write(to: r1ns.appendingPathComponent("slab_0000000003.bin"))
        try Data(#"{"contiguousAckSeq": 5, "replayPhase": 2, "replayBaseSeq": 2, "replayGen": 1}"#.utf8).write(to: ddP2ns.appendingPathComponent("state.json"))
        let spP2ns = GarminSlabSpool(rootURL: dP2ns) { _ in .committed }
        let curP2ns = await spP2ns.currentAckSeq(deviceKey: "dev")
        XCTAssertEqual(curP2ns, 2)
        let rP2ns = await spP2ns.onSlab(deviceKey: "dev", rawSlab: p2s4)
        XCTAssertNil(rP2ns.rejectedReason)
        XCTAssertEqual(rP2ns.ackSeq, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: r1ns.path))
    }

    func testOnSlabSerializesConcurrentCallsInFifoOrder() async {
        actor Gate {
            var order: [Int] = []
            private var cont: CheckedContinuation<Void, Never>?
            private var started = false
            private var startedWaiter: CheckedContinuation<Void, Never>?

            func onCommit(_ segId: Int) async -> GarminCommitOutcome {
                self.order.append(segId)
                if segId == 1 {
                    self.started = true
                    self.startedWaiter?.resume()
                    self.startedWaiter = nil
                    await withCheckedContinuation { self.cont = $0 }
                }
                return .committed
            }

            func waitForFirstStart() async {
                if self.started { return }
                await withCheckedContinuation { self.startedWaiter = $0 }
            }

            func releaseFirst() {
                self.cont?.resume()
                self.cont = nil
            }
        }
        let gate = Gate()
        let spool = GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("fifo", isDirectory: true)) { seg in
            await gate.onCommit(seg.segId)
        }
        let s0 = GarminSlv3Protocol.encodeSlv3(flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 1, seq: 0, segEpochSec: 1_797_000_000, tzOffsetMin: -420, relMs: 1000, payload: Data("a".utf8))
        let s1 = GarminSlv3Protocol.encodeSlv3(flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 2, seq: 1, segEpochSec: 1_797_000_010, tzOffsetMin: -420, relMs: 1000, payload: Data("b".utf8))
        let s2 = GarminSlv3Protocol.encodeSlv3(flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd, segId: 3, seq: 2, segEpochSec: 1_797_000_020, tzOffsetMin: -420, relMs: 1000, payload: Data("c".utf8))
        let t1 = Task { await spool.onSlab(deviceKey: "dev", rawSlab: s0) }
        await gate.waitForFirstStart()
        let t2 = Task { await spool.onSlab(deviceKey: "dev", rawSlab: s1) }
        try? await Task.sleep(for: .milliseconds(30))
        let t3 = Task { await spool.onSlab(deviceKey: "dev", rawSlab: s2) }
        try? await Task.sleep(for: .milliseconds(30))
        let midOrder = await gate.order
        XCTAssertEqual(midOrder, [1], "later onSlab calls must wait while first is suspended in commitSegment")
        await gate.releaseFirst()
        _ = await t1.value
        _ = await t2.value
        let r3 = await t3.value
        XCTAssertEqual(r3.ackSeq, 2)
        let finalOrder = await gate.order
        XCTAssertEqual(finalOrder, [1, 2, 3])
    }

    @MainActor
    func testWatchManagerCancelsStaleAckGatesDoorbellAndKicksOnPartialCommit() async {
        actor CommitGate {
            var blockNext = false
            var failAfterFirst = false
            var count = 0
            private var cont: CheckedContinuation<Void, Never>?
            private var started = false
            private var startedWaiter: CheckedContinuation<Void, Never>?

            func setBlockNext(_ v: Bool) { self.blockNext = v; self.started = false }
            func setFailAfterFirst(_ v: Bool) { self.failAfterFirst = v; self.count = 0 }

            func handle(_ seg: GarminCommittedSegment) async -> GarminCommitOutcome {
                if self.blockNext {
                    self.blockNext = false
                    self.started = true
                    self.startedWaiter?.resume()
                    self.startedWaiter = nil
                    await withCheckedContinuation { self.cont = $0 }
                }
                self.count += 1
                if self.failAfterFirst && self.count > 1 {
                    return .failed("busy")
                }
                return .committed
            }

            func waitForBlock() async {
                if self.started { return }
                await withCheckedContinuation { self.startedWaiter = $0 }
            }

            func release() {
                self.cont?.resume()
                self.cont = nil
            }
        }
        actor Counter {
            var value = 0
            private var waiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
            func inc() {
                self.value += 1
                let ready = self.waiters.filter { self.value >= $0.target }
                self.waiters.removeAll { self.value >= $0.target }
                ready.forEach { $0.cont.resume() }
            }
            func waitUntil(_ target: Int) async {
                if self.value >= target { return }
                await withCheckedContinuation { self.waiters.append((target, $0)) }
            }
        }

        let gate = CommitGate()
        let kicks = Counter()
        let device = GarminDeviceDescriptor(uuid: "22222222-3333-4444-5555-666666666666", friendlyName: "FR970")
        let transport = MockGarminTransport()
        let store = GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("mgr-contact.json"))
        let spool = GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("mgr-slabs", isDirectory: true)) {
            await gate.handle($0)
        }
        let manager = GarminWatchManager(
            contactStore: store,
            spool: spool,
            transport: transport,
            kickTransferEngine: { await kicks.inc() },
            ackWatchdogSeconds: 1.0,
            bgDoorbellDelaySeconds: 0.05,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )

        func makeSlab(seq: Int, flags: UInt8, segId: Int = 1, epoch: Int64 = 1_797_000_000, seed: Int = 0) -> Data {
            GarminSlv3Protocol.encodeSlv3(
                flags: flags, segId: segId, seq: Int64(seq), segEpochSec: epoch,
                tzOffsetMin: -420, relMs: 1000, payload: Data(repeating: UInt8((seq + seed) & 0xFF), count: 32)
            )
        }

        // Send 0..7 with BG_ORIGIN on 7 (arms 50 ms doorbell for ACK 7).
        for i in 0..<8 {
            let f: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 7 ? GarminSlv3Protocol.flagBgOrigin : 0)
            await manager.processIncomingPayload(device: device, rawData: makeSlab(seq: i, flags: f))
        }
        // Immediately suspend a genuine reset 0_B inside commitSegment so the 50 ms doorbell expires mid-onSlab.
        await gate.setBlockNext(true)
        let reset0 = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, epoch: 1_797_999_000, seed: 55)
        let rxTask = Task { @MainActor in
            await manager.processIncomingPayload(device: device, rawData: reset0)
        }
        await gate.waitForBlock()
        try? await Task.sleep(for: .milliseconds(90))
        // Doorbell must NOT have sent stale ACK 7 while seq == 0 was in flight.
        XCTAssertTrue(transport.sentAcks.isEmpty, "stale ACK 7 leaked while onSlab was suspended")
        await gate.release()
        await rxTask.value
        XCTAssertTrue(transport.sentAcks.isEmpty, "stale ACK 7 must stay cancelled after reset0")

        // Verify retryStalledLink invoked while seq == 0 is suspended does not re-send lastSentAckSeq 7 and clears isRetryingStalledLink.
        let gateRetry = CommitGate()
        let transportRetry = MockGarminTransport()
        let managerRetry = GarminWatchManager(
            contactStore: GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("mgr-retry.json")),
            spool: GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("mgr-retry-slabs", isDirectory: true)) {
                await gateRetry.handle($0)
            },
            transport: transportRetry,
            ackWatchdogSeconds: 1.0,
            bgDoorbellDelaySeconds: 0.05,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )
        for i in 0..<8 {
            let f: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 7 ? GarminSlv3Protocol.flagAckReq : 0)
            await managerRetry.processIncomingPayload(device: device, rawData: makeSlab(seq: i, flags: f))
        }
        XCTAssertEqual(transportRetry.sentAcks.map { $0.payload["a"] as? Int }, [7])
        await gateRetry.setBlockNext(true)
        let retryTask = Task { @MainActor in
            await managerRetry.processIncomingPayload(device: device, rawData: reset0)
        }
        await gateRetry.waitForBlock()
        managerRetry.retryStalledLink()
        XCTAssertTrue(managerRetry.isRetryingStalledLink)
        await gateRetry.release()
        await retryTask.value
        XCTAssertEqual(transportRetry.sentAcks.map { $0.payload["a"] as? Int }, [7], "retryStalledLink must not re-send stale ACK 7")
        XCTAssertFalse(managerRetry.isRetryingStalledLink)

        // Verify partial Phase 1 commit still calls kickTransferEngine even when prior_segment_commit_failed is returned.
        let kicksBefore = await kicks.value
        // Add an out-of-order open slab in a second segment so Phase 1 has two open seg_* dirs (seg 1 succeeds, seg 2 fails).
        _ = await spool.onSlab(deviceKey: device.uuid, rawSlab: makeSlab(seq: 2, flags: GarminSlv3Protocol.flagSegStart, segId: 2, epoch: 1_797_999_100))
        await gate.setFailAfterFirst(true)
        let reset0c = makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, epoch: 1_798_500_000, seed: 77)
        await manager.processIncomingPayload(device: device, rawData: reset0c)
        await kicks.waitUntil(kicksBefore + 1)
        let kicksAfter = await kicks.value
        XCTAssertGreaterThan(kicksAfter, kicksBefore, "kickTransferEngine must run on partial Phase 1 commit")

        // Verify handleIncomingPayload (real ingress chokepoint) with shouldAck == true (ackSeq == 0) replaces stale BG ACK 7,
        // and age-gate closed defer does not flush a queued ACK.
        var ageClosed = false
        let transport3 = MockGarminTransport()
        let manager3 = GarminWatchManager(
            contactStore: GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("mgr3-contact.json")),
            spool: GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("mgr3-slabs", isDirectory: true)) { _ in .committed },
            transport: transport3,
            bgDoorbellDelaySeconds: 0.08,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in },
            isAgeGateClosed: { ageClosed }
        )
        for i in 0..<8 {
            let f: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 7 ? GarminSlv3Protocol.flagBgOrigin : 0)
            manager3.handleIncomingPayload(device: device, rawData: makeSlab(seq: i, flags: f))
        }
        // Matching seq 0 with BG_ORIGIN (shouldAck == true, ackSeq == 0) via handleIncomingPayload cancels pending 7 and queues 0.
        manager3.handleIncomingPayload(device: device, rawData: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagBgOrigin))
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(transport3.sentAcks.map { $0.payload["a"] as? Int }, [0])

        // Age-gate closed: queued ACK 0 on disconnected link must not be flushed when a new payload returns early on closed age gate.
        transport3.connectionStatus = .notConnected
        transport3.onEvent?(.connectionStatusChanged(deviceUUID: device.uuid, status: .notConnected))
        try? await Task.sleep(for: .milliseconds(20))
        manager3.handleIncomingPayload(device: device, rawData: makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagAckReq))
        try? await Task.sleep(for: .milliseconds(50))
        ageClosed = true
        transport3.connectionStatus = .ready
        await manager3.processIncomingPayload(device: device, rawData: makeSlab(seq: 1, flags: 0))
        XCTAssertEqual(transport3.sentAcks.map { $0.payload["a"] as? Int }, [0], "closed age gate must not flush queued ACK")

        // Verify storage_read_failed, state_write_failed, and prior_segment_commit_failed cancel pending BG ACK 7.
        for errMode in ["storage_read_failed", "state_write_failed", "prior_segment_commit_failed"] {
            let errRoot = self.tempRoot.appendingPathComponent("mgr-err-\(errMode)", isDirectory: true)
            let errDevDir = errRoot.appendingPathComponent("dev_\(device.uuid.lowercased())", isDirectory: true)
            let errTransport = MockGarminTransport()
            actor ErrFlag { var fail = false; func set(_ v: Bool) { self.fail = v } }
            let errFlag = ErrFlag()
            let errManager = GarminWatchManager(
                contactStore: GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("mgr-err-\(errMode).json")),
                spool: GarminSlabSpool(rootURL: errRoot) { _ in await errFlag.fail ? .failed("busy") : .committed },
                transport: errTransport,
                bgDoorbellDelaySeconds: 0.08,
                startBackgroundTask: { _, _ in .invalid },
                endBackgroundTask: { _ in }
            )
            for i in 0..<8 {
                let f: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 7 ? GarminSlv3Protocol.flagBgOrigin : 0)
                await errManager.processIncomingPayload(device: device, rawData: makeSlab(seq: i, flags: f))
            }
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: errDevDir.path) }
            if errMode == "storage_read_failed" {
                try? Data("{corrupt".utf8).write(to: errDevDir.appendingPathComponent("state.json"))
            } else if errMode == "state_write_failed" {
                try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: errDevDir.path)
            } else {
                await errFlag.set(true)
            }
            let incoming = errMode == "state_write_failed"
                ? makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart)
                : makeSlab(seq: 0, flags: GarminSlv3Protocol.flagSegStart, epoch: 1_799_000_000, seed: 88)
            await errManager.processIncomingPayload(device: device, rawData: incoming)
            try? await Task.sleep(for: .milliseconds(130))
            XCTAssertTrue(errTransport.sentAcks.isEmpty, "\(errMode) must cancel pending BG ACK 7")
        }

        // Verify idle SLVS hello (ackSeq == -1) preserves queued valid ACK 3.
        let transport2 = MockGarminTransport()
        transport2.connectionStatus = .connectedAwaitingCharacteristics
        let manager2 = GarminWatchManager(
            contactStore: GarminWatchContactStore(fileURL: self.tempRoot.appendingPathComponent("mgr2-contact.json")),
            spool: GarminSlabSpool(rootURL: self.tempRoot.appendingPathComponent("mgr2-slabs", isDirectory: true)) { _ in .committed },
            transport: transport2,
            bgDoorbellDelaySeconds: 0.2,
            startBackgroundTask: { _, _ in .invalid },
            endBackgroundTask: { _ in }
        )
        for i in 0...3 {
            let f: UInt8 = i == 0 ? GarminSlv3Protocol.flagSegStart : (i == 3 ? GarminSlv3Protocol.flagBgOrigin : 0)
            await manager2.processIncomingPayload(device: device, rawData: makeSlab(seq: i, flags: f))
        }
        // Now idle SLVS hello arrives while BG ACK 3 is queued in doorbell -> must flush 3, not -1.
        let slvs = GarminSlv3Protocol.encodeSlvs(pendingSlabs: 0)
        await manager2.processIncomingPayload(device: device, rawData: slvs)
        XCTAssertEqual(transport2.sentAcks.last?.payload["a"] as? Int, 3)
    }
}
