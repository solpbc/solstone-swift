// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class ImportRecentPresentationTests: XCTestCase {
    func testFailuresWinOverPendingAndLastDeliveredAt() {
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 1,
                lastDeliveredAt: Date(timeIntervalSince1970: 1_800_000_000),
                failedCount: 1,
                awaitingMarkConfirmation: false,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            AppStrings.ios_app_importstatusleadattention()
        )
    }

    func testLastDeliveredAtNeverShadowsFailures() {
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 0,
                lastDeliveredAt: Date(timeIntervalSince1970: 1_800_000_000),
                failedCount: 1,
                awaitingMarkConfirmation: false,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            AppStrings.ios_app_importstatusleadattention()
        )
    }

    func testLastDeliveredAtNeverShadowsReadyToReview() {
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 0,
                lastDeliveredAt: Date(timeIntervalSince1970: 1_800_000_000),
                failedCount: 0,
                readyToReviewCount: 1,
                awaitingMarkConfirmation: false,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            AppStrings.ios_app_importtilereadytoreview()
        )
    }

    func testPendingUsesSendingProgressWhenNoFailuresOrReview() {
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 1,
                lastDeliveredAt: Date(timeIntervalSince1970: 1_800_000_000),
                failedCount: 0,
                awaitingMarkConfirmation: false,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            SourceVocabulary.shareSendingProgress
        )
    }

    func testLastDeliveredAtShowsDeliveredOnlyWhenIdle() {
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 0,
                lastDeliveredAt: Date(timeIntervalSince1970: 1_800_000_000),
                failedCount: 0,
                awaitingMarkConfirmation: false,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            SourceVocabulary.shareDeliveredProgress
        )
    }

    func testEmptyRecentTextUsesImportRecentEmpty() {
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 0,
                lastDeliveredAt: nil,
                failedCount: 0,
                awaitingMarkConfirmation: false,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            AppStrings.ios_app_importrecentempty()
        )
    }

    func testAwaitingMarkConfirmationNeverShadowsFailuresOrReview() {
        // Pending > 0
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 1,
                lastDeliveredAt: nil,
                failedCount: 0,
                awaitingMarkConfirmation: true,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            SourceVocabulary.awaitingMarkConfirmationLine
        )

        // Failed > 0 even when lastDeliveredAt != nil
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 0,
                lastDeliveredAt: Date(timeIntervalSince1970: 1_800_000_000),
                failedCount: 1,
                awaitingMarkConfirmation: true,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            SourceVocabulary.awaitingMarkConfirmationLine
        )

        // Ready to review even when lastDeliveredAt != nil
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 0,
                lastDeliveredAt: Date(timeIntervalSince1970: 1_800_000_000),
                failedCount: 0,
                readyToReviewCount: 1,
                awaitingMarkConfirmation: true,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            SourceVocabulary.awaitingMarkConfirmationLine
        )

        // Empty
        XCTAssertEqual(
            ImportRecentPresentation.recentText(
                pendingCount: 0,
                lastDeliveredAt: nil,
                failedCount: 0,
                awaitingMarkConfirmation: true,
                connectionStatus: .connectedIdle,
                isStalled: false
            ),
            AppStrings.ios_app_importrecentempty()
        )
    }

    func testRecentReceiptRowPresentationMapsAllThreeOutcomesToDistinctSymbolsAndCatalogKeys() {
        let filename = "notes.zip"
        let relative = "2m ago"

        let arrived = ImportRecentReceiptRowPresentation.build(filename: filename, outcome: .arrived, relative: relative)
        XCTAssertEqual(arrived.outcome, .arrived)
        XCTAssertEqual(arrived.iconSystemName, "arrow.up.circle")
        XCTAssertEqual(arrived.detailText, AppStrings.ios_app_importrecentdetail(relative))
        XCTAssertEqual(arrived.openableAccessibilityLabel, AppStrings.ios_app_importrecentrowlabelopen(filename, relative))
        XCTAssertEqual(arrived.nonOpenableAccessibilityLabel, AppStrings.ios_app_importrecentrowlabel(filename, relative))
        XCTAssertFalse(arrived.detailText.isEmpty)

        let completed = ImportRecentReceiptRowPresentation.build(filename: filename, outcome: .completed, relative: relative)
        XCTAssertEqual(completed.outcome, .completed)
        XCTAssertEqual(completed.iconSystemName, "checkmark.circle.fill")
        XCTAssertEqual(completed.detailText, AppStrings.ios_app_importrecentcomplete(relative))
        XCTAssertEqual(completed.openableAccessibilityLabel, AppStrings.ios_app_importrecentcompleteopen(filename, relative))
        XCTAssertEqual(completed.nonOpenableAccessibilityLabel, AppStrings.ios_app_importrecentcompletelabel(filename, relative))
        XCTAssertFalse(completed.detailText.isEmpty)

        let failed = ImportRecentReceiptRowPresentation.build(filename: filename, outcome: .failed, relative: relative)
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertEqual(failed.iconSystemName, "exclamationmark.circle.fill")
        XCTAssertEqual(failed.detailText, AppStrings.ios_app_importrecentfailed(relative))
        XCTAssertEqual(failed.openableAccessibilityLabel, AppStrings.ios_app_importrecentfailedopen(filename, relative))
        XCTAssertEqual(failed.nonOpenableAccessibilityLabel, AppStrings.ios_app_importrecentfailedlabel(filename, relative))
        XCTAssertFalse(failed.detailText.isEmpty)

        XCTAssertEqual(Set([arrived.iconSystemName, completed.iconSystemName, failed.iconSystemName]).count, 3)
        XCTAssertEqual(Set([arrived.detailText, completed.detailText, failed.detailText]).count, 3)
        XCTAssertEqual(
            Set([arrived.openableAccessibilityLabel, completed.openableAccessibilityLabel, failed.openableAccessibilityLabel]).count,
            3
        )
        XCTAssertEqual(
            Set([arrived.nonOpenableAccessibilityLabel, completed.nonOpenableAccessibilityLabel, failed.nonOpenableAccessibilityLabel]).count,
            3
        )
    }

    func testRecentReceiptCanonicalClassificationVectors() {
        let id = "20261122_140500"

        func classifyJSON(_ statusCode: Int, _ json: String, loopbackRefused: Bool = false) -> ImportRecentReceiptClassification {
            let fetchResult = AuthenticatedHomeClient.parseImportStatusResponse(
                statusCode: statusCode,
                body: Data(json.utf8),
                expectedImportID: id,
                loopbackRefused: loopbackRefused
            )
            return ImportRecentReceiptClassifier.classify(fetchResult, expectedImportID: id)
        }

        // body_state takes precedence over status
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"failed","body_state":"didnt_start"}"#),
            .arrived
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"noted","body_state":"failed"}"#),
            .failed
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"success","body_state":"saved"}"#),
            .completed
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"running","body_state":"saved"}"#),
            .arrived
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"success","body_state":"partly_saved"}"#),
            .arrived
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"success","body_state":"stopped"}"#),
            .arrived
        )

        // Explicit JSON null (NSNull) on optional keys is treated as absent, never malformed
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"failed","body_state":null}"#),
            .failed
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"failed","body_state":null,"import_id":null,"saved_start":null}"#),
            .failed
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"success","body_state":null,"import_id":"20261122_140500"}"#),
            .completed
        )

        // Non-null non-string body_state or import_id is malformed -> transient
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"failed","body_state":123}"#),
            .transient
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"success","import_id":123}"#),
            .transient
        )

        // Status rules when body_state is absent
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"success"}"#),
            .completed
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"failed"}"#),
            .failed
        )
        for inProgressStatus in ["pending", "running", "unconfirmed", "noted", "unavailable"] {
            XCTAssertEqual(
                classifyJSON(200, #"{"timestamp":"20261122_140500","status":"\#(inProgressStatus)"}"#),
                .arrived,
                "status=\(inProgressStatus) must stay arrived"
            )
        }
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":"unrecognized_future_status"}"#),
            .transient
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","status":""}"#),
            .transient
        )

        // Mismatched timestamp or import_id -> transient (both via JSON parser and direct classifier)
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140501","status":"success"}"#),
            .transient
        )
        XCTAssertEqual(
            classifyJSON(200, #"{"timestamp":"20261122_140500","import_id":"20261122_140501","status":"success"}"#),
            .transient
        )
        XCTAssertEqual(
            ImportRecentReceiptClassifier.classify(
                .ok(ImportStatusPollPayload(status: "success", timestamp: "20261122_140501")),
                expectedImportID: id
            ),
            .transient
        )
        XCTAssertEqual(
            ImportRecentReceiptClassifier.classify(
                .ok(ImportStatusPollPayload(status: "success", timestamp: id, importID: "20261122_140501")),
                expectedImportID: id
            ),
            .transient
        )

        // HTTP status codes
        XCTAssertEqual(classifyJSON(404, "{}"), .cleared)
        XCTAssertEqual(classifyJSON(401, "{}"), .authStop)
        XCTAssertEqual(classifyJSON(403, "{}"), .authStop)
        XCTAssertEqual(classifyJSON(403, "{}", loopbackRefused: true), .transient)
        XCTAssertEqual(classifyJSON(500, "{}"), .transient)
        XCTAssertEqual(ImportRecentReceiptClassifier.classify(.transientOrUnexpected(nil), expectedImportID: id), .transient)
    }

    func testPreChangePersistedRecentReceiptWithoutOutcomeDecodesToArrived() throws {
        let legacyJSON = Data("""
        [
          {
            "delivered_at_epoch_ms": 1800000000000,
            "filename": "archive.zip",
            "id": "legacy-1",
            "import_id": "20261122_140500",
            "instance_id": "journal-a"
          },
          {
            "delivered_at_epoch_ms": 1800000001000,
            "filename": "null-outcome.zip",
            "id": "legacy-null",
            "import_id": "20261122_140501",
            "instance_id": "journal-a",
            "outcome": null
          },
          {
            "delivered_at_epoch_ms": 1800000002000,
            "filename": "unknown-outcome.zip",
            "id": "legacy-unknown",
            "import_id": "20261122_140502",
            "instance_id": "journal-a",
            "outcome": "future_state"
          }
        ]
        """.utf8)

        let decoded = try JSONDecoder().decode([ImportRecentReceipt].self, from: legacyJSON)
        XCTAssertEqual(decoded.count, 3)
        for receipt in decoded {
            XCTAssertNil(receipt.outcome)
            XCTAssertEqual(receipt.effectiveOutcome, .arrived)
        }

        // Round-trip explicit outcomes
        let explicit = [
            ImportRecentReceipt(
                id: "done-1",
                filename: "done.zip",
                importID: "20261122_140510",
                instanceID: "journal-a",
                deliveredAtEpochMs: 1_800_000_010_000,
                outcome: .completed
            ),
            ImportRecentReceipt(
                id: "fail-1",
                filename: "fail.zip",
                importID: "20261122_140511",
                instanceID: "journal-a",
                deliveredAtEpochMs: 1_800_000_011_000,
                outcome: .failed
            ),
        ]
        let roundTripped = try JSONDecoder().decode([ImportRecentReceipt].self, from: JSONEncoder().encode(explicit))
        XCTAssertEqual(roundTripped.map(\.effectiveOutcome), [.completed, .failed])
    }
}
