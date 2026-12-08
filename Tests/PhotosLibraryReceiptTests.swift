// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstonePhotosCore
import XCTest
@testable import solstone_swift

@MainActor
final class PhotosLibraryReceiptTests: XCTestCase {
    private static func summary(
        total: Int = 20, arrived: Int = 3, inJournal: Int = 2
    ) -> PhotosJournalDashboardSummary {
        .init(
            state: "on", substate: "bringing_in", attentionReason: nil,
            choice: .init(range: "all", canWiden: false),
            progress: .init(chosenTotal: total, arrived: arrived, inJournal: inJournal, waitingOnPhone: total - arrived),
            scan: .init(itemsChecked: 30, itemsTotal: 30, paused: false)
        )
    }

    func testDecodesCopyAndNonCopyAcknowledgementsFromJournal() throws {
        let replies: [(String, String, PhotosCopyReceipt)] = [
            ("ok", #"{"status":"received","receipt_id":"r1","day":"20261129","stream":"photos","segment":"114500_0"}"#, .received),
            ("ok", #"{"status":"received","receipt_id":"r1","day":"20261129","stream":"photos","segment":"114500_0","duplicate":true}"#, .alreadyReceived),
            ("ok", #"{"status":"landed","day":"20261129","stream":"photos","segment":"123"}"#, .landed),
            ("ok", #"{"status":"already_received","day":"20261129","stream":"photos","segment":"123"}"#, .alreadyReceived),
            ("ok", #"{"status":"left_out","reason":"noise"}"#, .leftOut(reason: "noise")),
            ("gone", #"{"ok":true,"status":"gone"}"#, .gone),
            ("gone", #"{"ok":true}"#, .acknowledgedGone),
            ("gone", #"{"ok":true,"status":"deferred"}"#, .deferred),
            ("icloud_waiting", #"{"ok":true}"#, .icloudWaiting),
            ("icloud_waiting", #"{"ok":true,"status":"icloud_waiting"}"#, .icloudWaiting),
        ]
        for (sent, body, expected) in replies {
            XCTAssertEqual(try PhotosCopyReceipt.decode(Data(body.utf8), submittedStatus: sent), expected)
        }
        for (sent, body) in [("ok", #"{"ok":true}"#), ("gone", #"{"ok":false}"#), ("ok", #"{"status":"left_out"}"#),
                             ("ok", #"{"status":"received","receipt_id":"r1"}"#),
                             ("ok", #"{"status":"received","day":"20261129","stream":"photos","segment":"114500_0"}"#)] {
            XCTAssertThrowsError(try PhotosCopyReceipt.decode(Data(body.utf8), submittedStatus: sent))
        }
    }

    func testRawReceiptTransfersACopyBeforeAnalysis() throws {
        var snapshot = Self.summary()
        snapshot.progress.transferred = 3
        snapshot.progress.pendingAnalysis = 1
        XCTAssertTrue(snapshot.applyReceipt(.received, reasonKind: "others_face_check", range: "all"))
        XCTAssertEqual(snapshot.progress.transferred, 4)
        XCTAssertEqual(snapshot.progress.pendingAnalysis, 2)
        XCTAssertEqual(snapshot.progress.inJournal, 2)
        XCTAssertEqual(snapshot.progress.arrived, 3)
        XCTAssertEqual(snapshot.progress.waitingOnPhone, 16)
        XCTAssertFalse(snapshot.applyReceipt(.alreadyReceived, reasonKind: "others_face_check", range: "all"))
        XCTAssertFalse(snapshot.applyReceipt(.leftOut(reason: "others_no_face_match"), reasonKind: "others_face_check", range: "all"))
        XCTAssertEqual(snapshot.progress.transferred, 4)
        XCTAssertEqual(snapshot.progress.waitingOnPhone, 16)
        let disk = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(PhotosJournalDashboardSummary.self, from: disk), snapshot)
    }

    func testProgressMatchesDashboardDispositionForKeptAndStagedPhotos() {
        var summary = Self.summary()
        XCTAssertTrue(summary.applyReceipt(.landed, reasonKind: "keep", range: "all"))
        XCTAssertTrue(summary.applyReceipt(.leftOut(reason: "noise"), reasonKind: "keep", range: "all"))
        XCTAssertTrue(summary.applyReceipt(.gone, reasonKind: "keep", range: "all"))
        XCTAssertEqual(summary.progress, .init(chosenTotal: 20, arrived: 6, inJournal: 3, waitingOnPhone: 14))
        for receipt: PhotosCopyReceipt in [.gone, .leftOut(reason: "noise"), .leftOut(reason: "others_no_face_match")] {
            XCTAssertTrue(summary.applyReceipt(receipt, reasonKind: "others_face_check", range: "all"))
        }
        let before = summary.progress
        XCTAssertEqual(before, .init(chosenTotal: 17, arrived: 6, inJournal: 3, waitingOnPhone: 11))
        XCTAssertTrue(summary.applyReceipt(.icloudWaiting, reasonKind: "keep", range: "all"))
        XCTAssertTrue(summary.applyReceipt(.deferred, reasonKind: "keep", range: "all"))
        XCTAssertFalse(summary.applyReceipt(.alreadyReceived, reasonKind: "keep", range: "all"))
        XCTAssertFalse(summary.applyReceipt(.acknowledgedGone, reasonKind: "keep", range: "all"))
        XCTAssertFalse(summary.applyReceipt(.landed, reasonKind: "keep", range: "1y"))
        XCTAssertEqual(summary.progress, before)
    }

    func testEnginePublishesEachAcknowledgementBeforeNextPostAndHandlesOverlappingSnapshot() async {
        let media = PhotosLibraryTests.FakeMedia()
        let transport = PhotosLibraryTests.FakeTransport()
        var baseline = Self.summary()
        baseline.progress.transferred = 3
        baseline.progress.pendingAnalysis = 0
        transport.dashboardSummary = baseline
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PhotosLibraryStore(fileURL: root.appendingPathComponent("state.json"))
        store.document = .init(everEnabled: true, enabled: true, scanComplete: true)
        let engine = PhotosLibraryEngine(media: media, store: store, transport: transport, deviceNameProvider: { "iPad" })
        engine.isPaired = { true }
        await engine.refreshJournalState()
        var wanted: [PhotosWantedItem] = []
        for id in ["first", "second", "third"] {
            media.exportResults[id] = .jpeg(Data([0xff, 0xd8]))
            wanted.append(.init(assetID: id, cloudID: nil, maxEdge: 512, capturedAt: nil, reasonKind: "keep"))
        }
        transport.wantedQueue = [.init(paused: false, range: "all", wanted: wanted, remaining: 0)]
        transport.copyReply = { payload in
            switch payload.assetID {
            case "first":
                let body = try JSONEncoder().encode(payload)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(json["receipt_mode"] as? String, "raw_segment")
                return .received
            case "second":
                await MainActor.run {
                    XCTAssertEqual(engine.journalSummary?.progress.transferred, 4, "first copy visible before second POST")
                    XCTAssertEqual(engine.journalSummary?.progress.inJournal, 2)
                    XCTAssertEqual(engine.journalSummary?.progress.pendingAnalysis, 1)
                    XCTAssertEqual(PhotosLibraryStore(fileURL: store.fileURL).document.lastDashboard?.progress.transferred, 4)
                    XCTAssertEqual(transport.dashboardFetchCount, 1, "one baseline, no dashboard poll per landed photo")
                    transport.dashboardSummary = Self.summary(arrived: 5, inJournal: 4)
                }
                // A foreground refresh can already see this second POST before its acknowledgement returns.
                await engine.refreshJournalState()
                return .landed
            default:
                await MainActor.run {
                    XCTAssertEqual(engine.journalSummary?.progress.arrived, 5)
                }
                return .alreadyReceived
            }
        }
        defer { transport.copyReply = nil }
        let handled = await engine.pollAndDeliverWantedCopies()
        XCTAssertEqual(handled, 3)
        XCTAssertEqual(engine.document.sentCount, 2)
        XCTAssertEqual(engine.journalSummary?.progress.arrived, 5)
    }
}
