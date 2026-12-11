// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import XCTest

nonisolated final class MobileSegmentScreencastStopReasonTests: XCTestCase {
    func testStorageLowSentence() {
        XCTAssertEqual(
            MobileSegmentScreencastStopPolicy.ownerSentence(for: .storageLow),
            "screen stopped. this device is low on storage."
        )
        XCTAssertEqual(
            MobileSegmentScreencastStopPolicy.ownerSentence(for: .storageLow),
            SourceVocabulary.screencastStorageLowText
        )
    }

    func testOutOfSpaceIsReadFromTheErrorAndWhatItWraps() {
        let diskFull = NSError(domain: "AVFoundationErrorDomain", code: -11807)
        let cocoaFull = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        let posixFull = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let wrapped = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSUnderlyingErrorKey: posixFull])
        XCTAssertTrue(MobileSegmentScreencastStoragePolicy.isOutOfSpace(diskFull))
        XCTAssertTrue(MobileSegmentScreencastStoragePolicy.isOutOfSpace(cocoaFull))
        XCTAssertTrue(MobileSegmentScreencastStoragePolicy.isOutOfSpace(posixFull))
        XCTAssertTrue(MobileSegmentScreencastStoragePolicy.isOutOfSpace(wrapped))

        let unknown = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -12780)])
        XCTAssertFalse(MobileSegmentScreencastStoragePolicy.isOutOfSpace(unknown))
        XCTAssertFalse(MobileSegmentScreencastStoragePolicy.isOutOfSpace(nil))
    }

    func testAFullDiskIsTheStorageReasonAndAnyOtherFailureIsNot() {
        let diskFull = NSError(domain: "AVFoundationErrorDomain", code: -11807)
        let other = NSError(domain: "AVFoundationErrorDomain", code: -11800)
        XCTAssertEqual(
            ScreencastBroadcastWriterOutcome.writerStopped("finish_status_3", error: diskFull),
            .storageFull("finish_status_3 AVFoundationErrorDomain -11807")
        )
        XCTAssertEqual(
            ScreencastBroadcastWriterOutcome.writerStopped("finish_status_3", error: other),
            .writerFailure("finish_status_3 AVFoundationErrorDomain -11800")
        )
        XCTAssertEqual(ScreencastBroadcastWriterOutcome.writerStopped("writer_status_0", error: nil), .writerFailure("writer_status_0"))
        XCTAssertEqual(
            ScreencastBroadcastWriterOutcome.handoffFailed(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)),
            .storageFull("NSCocoaErrorDomain 640")
        )
        XCTAssertEqual(
            ScreencastBroadcastWriterOutcome.handoffFailed(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)),
            .filesystemHandoffFailure("NSCocoaErrorDomain 513")
        )
        XCTAssertEqual(ScreencastBroadcastWriterOutcome.storageFull("x").diagnosticReason, .storageLow)
    }

    func testAWindowWhoseWriterCouldNotStartOnAFullDiskStopsInsteadOfRepeating() {
        XCTAssertEqual(
            ScreencastBroadcastWriterOutcome.noFrames(configureFailure: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))),
            .storageFull("writer_not_open NSPOSIXErrorDomain 28")
        )
        XCTAssertEqual(ScreencastBroadcastWriterOutcome.noFrames(configureFailure: nil), .noVideo)
        XCTAssertEqual(
            ScreencastBroadcastWriterOutcome.noFrames(configureFailure: NSError(domain: "AVFoundationErrorDomain", code: -11800)),
            .noVideo
        )
    }

    func testStopPolicyErrorCreation() {
        let error = MobileSegmentScreencastStopPolicy.stopError(for: .storageLow)
        XCTAssertEqual(error.domain, "app.solstone.swift.screencast")
        XCTAssertEqual(error.code, 100)
        XCTAssertEqual(
            error.userInfo[NSLocalizedDescriptionKey] as? String,
            "screen stopped. this device is low on storage."
        )
    }

    func testShouldErrorExitPolicy() {
        XCTAssertTrue(MobileSegmentScreencastStopPolicy.shouldErrorExit(for: .storageLow))
        XCTAssertTrue(MobileSegmentScreencastStopPolicy.shouldErrorExit(for: .appGroupUnavailable))
        XCTAssertTrue(MobileSegmentScreencastStopPolicy.shouldErrorExit(for: .finalizeTimeout))
        XCTAssertTrue(MobileSegmentScreencastStopPolicy.shouldErrorExit(for: .writerFailure))
        XCTAssertTrue(MobileSegmentScreencastStopPolicy.shouldErrorExit(for: .filesystemHandoffFailure))
        XCTAssertFalse(MobileSegmentScreencastStopPolicy.shouldErrorExit(for: .noVideo))
    }

    func testWriterSentencesArePairwiseUnequal() {
        let timeout = MobileSegmentScreencastStopPolicy.ownerSentence(for: .finalizeTimeout)
        let writer = MobileSegmentScreencastStopPolicy.ownerSentence(for: .writerFailure)
        let handoff = MobileSegmentScreencastStopPolicy.ownerSentence(for: .filesystemHandoffFailure)
        XCTAssertNotEqual(timeout, writer)
        XCTAssertNotEqual(timeout, handoff)
        XCTAssertNotEqual(writer, handoff)
    }

    func testAllReasonsHaveNonEmptyLowercaseFirstSentence() {
        for reason in MobileSegmentScreencastDiagnosticReason.allCases {
            let sentence = MobileSegmentScreencastStopPolicy.ownerSentence(for: reason)
            XCTAssertFalse(sentence.isEmpty)
            XCTAssertTrue(sentence.first?.isLowercase == true, "Sentence must start lowercase: \(sentence)")
        }
        let allRawValues = MobileSegmentScreencastDiagnosticReason.allCases.map(\.rawValue)
        XCTAssertFalse(allRawValues.contains("stale_or_missing_pointer"))
    }
}
