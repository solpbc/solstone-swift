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
}
