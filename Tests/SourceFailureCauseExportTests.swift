// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

/// A source that needs attention says why in the diagnostics export, and never names the owner's files.
@MainActor
final class SourceFailureCauseExportTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourceFailureCauseExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        try await super.tearDown()
    }

    // MARK: - Error codes

    func testAnErrorIsItsDomainAndCodeThenItsUnderlyingError() {
        let underlying = NSError(domain: NSOSStatusErrorDomain, code: -12780)
        let error = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSUnderlyingErrorKey: underlying])
        XCTAssertEqual(DiagnosticErrorCode.describe(error), "AVFoundationErrorDomain -11800 < NSOSStatusErrorDomain -12780")
        XCTAssertEqual(DiagnosticErrorCode.describe(nil), "none")
    }

    func testAFileErrorNeverCarriesTheFileName() {
        let error = NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileReadNoPermission.rawValue,
            userInfo: [
                NSFilePathErrorKey: "/private/var/mobile/Vault/Private/secret-title.md",
                NSLocalizedDescriptionKey: "The file “secret-title.md” couldn’t be opened.",
            ]
        )
        let described = DiagnosticErrorCode.describe(error)
        XCTAssertFalse(described.contains("secret-title"))
        XCTAssertEqual(described, "NSCocoaErrorDomain 257")
    }

    // MARK: - Failed segments on this phone

    func testAFailedSegmentListsItsFailureAndEachSourcesResolution() throws {
        let id = UUID()
        var manifest = MobileSegmentManifest(
            segmentID: id,
            startedAt: Date(timeIntervalSince1970: 1_780_000_000),
            openedWithSources: [.audio, .screencast],
            activeSourceSetVersion: 1
        )
        manifest.screencast = MobileSegmentSourceResolution(state: .failedToFinalize, reason: "finalize_timeout", stage: "source-finalize")
        manifest.audio = MobileSegmentSourceResolution(state: .finalizedArtifact)
        try self.writeFailed(id: id, manifest: manifest, failure: MobileSegmentFailureSidecar(
            reason: "screen_finalize_failed", httpStatus: nil, transportError: nil,
            attemptCount: 1, stage: "source-finalize", lastAttemptAt: nil
        ))

        let lines = MobileSegmentUploader.failedSegmentLines(rootURL: self.tempDirectory, limit: 20)
        XCTAssertEqual(lines.count, 1, "\(lines)")
        let line = try XCTUnwrap(lines.first)
        XCTAssertTrue(line.contains("failed segment \(id.uuidString.prefix(8))"), line)
        XCTAssertTrue(line.contains("stage=source-finalize"), line)
        XCTAssertTrue(line.contains("reason=\"screen_finalize_failed\""), line)
        XCTAssertTrue(line.contains("screencast=failed_to_finalize (finalize_timeout)"), line)
        XCTAssertTrue(line.contains("audio=finalized_artifact"), line)
    }

    func testADeliveredSegmentLeftInFailedIsNotListed() throws {
        let id = UUID()
        try self.writeFailed(id: id, manifest: self.manifest(id: id, offset: 0), failure: nil)
        let tombstones = self.tempDirectory
            .appendingPathComponent("tombstones", isDirectory: true)
            .appendingPathComponent("uploaded", isDirectory: true)
        try FileManager.default.createDirectory(at: tombstones, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: tombstones.appendingPathComponent("\(id.uuidString).json"))

        XCTAssertEqual(MobileSegmentUploader.failedSegmentLines(rootURL: self.tempDirectory, limit: 20), [])
    }

    func testMoreFailedSegmentsThanTheLimitSaysHowManyThereAre() throws {
        for offset in 0..<21 {
            let id = UUID()
            try self.writeFailed(id: id, manifest: self.manifest(id: id, offset: offset), failure: nil)
        }
        let lines = MobileSegmentUploader.failedSegmentLines(rootURL: self.tempDirectory, limit: 20)
        XCTAssertEqual(lines.count, 21)
        XCTAssertEqual(lines.last, "failed segments: 20 of 21 listed")
    }

    // MARK: - Spool rows

    func testSpoolSourcesWithoutANamedRowAreListedByKeyOnce() {
        let keys = ["mobile-segment", "watch-audio", "share", "calendar", "obsidian", "browser"]
        let named: Set<String> = ["mobile-segment", "watch-audio", "share", "calendar"]
        XCTAssertEqual(unnamedSpoolSourceKeys(keys, named: named), ["browser", "obsidian"])
    }

    // MARK: - Per-source lines

    func testAudioAndLocationSayWhyTheyStopped() {
        XCTAssertEqual(
            SourceDiagnosticLines.audio(.error(.unavailable(reason: "Error Domain=NSOSStatusErrorDomain Code=561017449"))),
            ["audio: needs attention: unavailable \"Error Domain=NSOSStatusErrorDomain Code=561017449\""]
        )
        XCTAssertEqual(SourceDiagnosticLines.audio(.idle), [])
        XCTAssertEqual(
            SourceDiagnosticLines.location(.error(.unavailable(reason: "kCLErrorDomain 1"))),
            ["location: needs attention: kCLErrorDomain 1"]
        )
        XCTAssertEqual(SourceDiagnosticLines.location(.idle), [])
    }

    func testObsidianFoldersAndBrowserCarryTheirErrorCode() {
        XCTAssertEqual(
            SourceDiagnosticLines.obsidian(attention: .incompleteScan, incompleteScanError: "NSCocoaErrorDomain 256", persistenceError: nil),
            ["obsidian: needs attention: incomplete_scan NSCocoaErrorDomain 256"]
        )
        XCTAssertEqual(SourceDiagnosticLines.obsidian(attention: nil, incompleteScanError: "stale", persistenceError: nil), [])
        XCTAssertEqual(
            SourceDiagnosticLines.folders([(id: "notes-0a1b2c3d", attention: .unreadable, lastCheckedMs: nil, walkError: "NSCocoaErrorDomain 257")]),
            ["folder 0a1b2c3d: needs attention: unreadable error=NSCocoaErrorDomain 257"]
        )
        XCTAssertEqual(
            SourceDiagnosticLines.safari(attention: SafariVocabulary.unreadable, lastLoadError: "NSCocoaErrorDomain 260"),
            ["browser: needs attention: store_unreadable NSCocoaErrorDomain 260"]
        )
        XCTAssertEqual(SourceDiagnosticLines.safari(attention: nil, lastLoadError: nil), [])
    }

    func testAFolderNeedingAttentionIsNotNamed() {
        let id = FoldersClassifier.makeFolderID(name: "therapy notes", canonicalPath: "/private/therapy notes")
        for id in [id, "therapy-notes", "therapy-notes-2026"] {
            let line = SourceDiagnosticLines.folders([(id: id, attention: .unreadable, lastCheckedMs: nil, walkError: nil)]).joined()
            XCTAssertFalse(line.contains("therapy"), line)
            XCTAssertFalse(line.contains("notes"), line)
        }
        XCTAssertTrue(id.hasSuffix(SourceDiagnosticLines.folderLabel(id)), "the same folder can still be told apart")
        XCTAssertNotEqual(SourceDiagnosticLines.folderLabel("therapy-notes"), SourceDiagnosticLines.folderLabel("therapy-notes-2026"))
    }

    func testTheBrowserForgetsItsErrorOnceTheStoreReadsAgain() {
        final class Switch { var fail = true }
        let store = Switch()
        let model = SafariSourceModel(
            load: {
                if store.fail { throw NSError(domain: NSCocoaErrorDomain, code: 260) }
                return SafariBrowserSnapshot(confirmed: true, heldBytes: 0, queuedBytes: 0, lastAccepted: Date(), lastContact: Date(), full: false)
            },
            readExtensionOn: { nil },
            openSettings: { false }
        )
        XCTAssertEqual(model.lastLoadError, "NSCocoaErrorDomain 260")
        store.fail = false
        model.refresh()
        XCTAssertNil(model.lastLoadError)
        XCTAssertEqual(model.diagnosticLines, [])
    }

    // MARK: - Helpers

    private func manifest(id: UUID, offset: Int) -> MobileSegmentManifest {
        MobileSegmentManifest(
            segmentID: id,
            startedAt: Date(timeIntervalSince1970: 1_780_000_000 + TimeInterval(offset) * 300),
            openedWithSources: [.screencast],
            activeSourceSetVersion: 1
        )
    }

    private func writeFailed(id: UUID, manifest: MobileSegmentManifest, failure: MobileSegmentFailureSidecar?) throws {
        let directory = self.tempDirectory
            .appendingPathComponent(MobileSegmentLifecycle.failed.rawValue, isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: directory.appendingPathComponent("manifest.json"))
        if let failure {
            try encoder.encode(failure).write(to: directory.appendingPathComponent("failure.json"))
        }
    }
}
