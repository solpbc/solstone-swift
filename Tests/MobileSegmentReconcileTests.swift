// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import CoreMedia
import Foundation
import os
import XCTest

@MainActor
final class MobileSegmentReconcileTests: XCTestCase {
    private var tempDirectory: URL!
    private var clock: MockObserverClock!

    override func setUp() {
        super.setUp()
        MobileSegmentReconcileURLProtocol.reset()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileSegmentReconcileTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        self.clock = MockObserverClock(now: Date(timeIntervalSince1970: 1_780_480_800))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        self.clock = nil
        MobileSegmentReconcileURLProtocol.reset()
        super.tearDown()
    }

    func testResumeReconcilesActiveDirectoriesDeterministicallyWithoutDuplicateUpload() async throws {
        let harness = try await self.makeHarness()
        let finalizedWithFile = UUID()
        let finalizedMissingFile = UUID()
        let noArtifact = UUID()
        let unresolvedNoMarker = UUID()
        let uncleanAudio = UUID()

        try self.writeActiveAudio(segmentID: finalizedWithFile, store: harness.store, state: .finalizedArtifact, includeFile: true)
        try self.writeActiveAudio(segmentID: finalizedMissingFile, store: harness.store, state: .finalizedArtifact, includeFile: false)
        try self.writeActiveAudio(segmentID: noArtifact, store: harness.store, state: .noArtifact, includeFile: false)
        try self.writeActiveAudio(segmentID: unresolvedNoMarker, store: harness.store, state: .unresolved, includeFile: false)
        try self.writeActiveAudio(segmentID: uncleanAudio, store: harness.store, state: .unresolved, includeFile: true, readable: true)
        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await self.waitFor("first reconcile uploads") {
            MobileSegmentReconcileURLProtocol.callCount == 2
        }
        await harness.uploader.resumeFromDisk()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: finalizedWithFile).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: uncleanAudio).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: finalizedMissingFile).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: unresolvedNoMarker).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(finalizedMissingFile.uuidString).json").path))
        if case .events(let events) = harness.uploader.journalEvents.readEvents() {
            XCTAssertTrue(
                events.contains {
                    $0.kind == .loss
                        && $0.source == .audio
                        && $0.reason == "missing_artifact"
                        && $0.segmentID == finalizedMissingFile.uuidString
                },
                "retiring a missing finalized audio artifact must record a durable journal loss before deletion"
            )
        } else {
            XCTFail("expected readable journal events")
        }
        XCTAssertEqual(try harness.store.list(.active).count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(noArtifact.uuidString).json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(unresolvedNoMarker.uuidString).json").path))
    }

    func testResumeReconcileAudioUsesReadableContainerDuration() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-3_600)
        let directory = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.audio],
            startedAt: startedAt
        )
        try self.writeReadableAudio(at: harness.store.audioURL(in: directory), seconds: 12)

        await harness.uploader.resumeFromDisk()

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        let manifest = try harness.store.readManifest(in: pendingDirectory)
        XCTAssertEqual(manifest.audio.durationS ?? 0, 12, accuracy: 0.25)
        XCTAssertEqual(manifest.durationS ?? 0, 12, accuracy: 0.25)
        XCTAssertEqual(manifest.segment, ChunkSidecar.segmentString(for: startedAt, durationSeconds: 12))
    }

    func testResumeReconcileAudioClampsReadableContainerOverCeiling() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-3_600)
        let directory = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.audio],
            startedAt: startedAt
        )
        try self.writeReadableAudio(at: harness.store.audioURL(in: directory), seconds: 301)

        await harness.uploader.resumeFromDisk()

        let manifest = try harness.store.readManifest(in: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID))
        XCTAssertEqual(manifest.audio.durationS, 300)
        XCTAssertEqual(manifest.durationS, 300)
        XCTAssertEqual(manifest.segment, ChunkSidecar.segmentString(for: startedAt, durationSeconds: 300))
    }

    // AC5: Inverted from unreadable fallback promotion to Gate 1 empty retirement [.audio]
    func testResumeReconcilePermanentlyUndecodableAudioRetiresViaGate1() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-3_600)
        let directory = try self.writeActiveSegment(segmentID: segmentID, store: harness.store, sources: [.audio], startedAt: startedAt)
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeFtypOnlyAudio(at: audioURL)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)

        await harness.uploader.resumeFromDisk()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: segmentID).path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: tombstoneURL))
        XCTAssertEqual(tombstone.reason, "audio_undecodable_container")
        XCTAssertNotEqual(tombstone.reason, "unrecoverable_lost_data")
        XCTAssertNotEqual(tombstone.reason, "no_artifacts")
    }

    // AC1: Fresh audio modification date remains active without retirement [.audio]
    func testResumeReconcileFreshAudioRemainsActiveWithoutRetirement() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-10)
        let directory = try self.writeActiveSegment(segmentID: segmentID, store: harness.store, sources: [.audio], startedAt: startedAt)
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeFtypOnlyAudio(at: audioURL)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -10, clock: self.clock)

        await harness.uploader.resumeFromDisk()

        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        let manifest = try harness.store.readManifest(in: directory)
        XCTAssertEqual(manifest.audio.state, .unresolved)
        XCTAssertNotEqual(manifest.audio.state, .finalizedArtifact)
        XCTAssertNotEqual(manifest.audio.state, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: segmentID).path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tombstoneURL.path))
    }

    // AC2: Transient unreadable audio (mode 000) retains file without empty tombstone [.audio]
    func testResumeReconcileTransientUnreadableAudioRetainsFile() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-400)
        let directory = try self.writeActiveSegment(segmentID: segmentID, store: harness.store, sources: [.audio], startedAt: startedAt)
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeUnreadableRegularAudio(at: audioURL)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: audioURL.path)
        }

        let countBefore = self.journalEventCount(harness.store)
        await harness.uploader.resumeFromDisk()

        let failedDir = harness.store.segmentDirectoryURL(.failed, segmentID: segmentID)
        let failedAudioURL = harness.store.audioURL(in: failedDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: failedDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: failedAudioURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tombstoneURL.path))
        XCTAssertEqual(self.journalEventCount(harness.store), countBefore)

        let failure = try XCTUnwrap(harness.store.loadFailure(in: failedDir))
        XCTAssertTrue(MobileSegmentUploader.finalizeFailureStages.contains(failure.stage))

        let newUploader = MobileSegmentUploader(store: harness.store, clock: self.clock)
        XCTAssertGreaterThan(newUploader.finalizeFailedCount, 0)
    }

    // AC6: Undecodable audio dropped, location uploads, diagnostic log emitted [.audio, .location]
    func testResumeReconcileUndecodableAudioDropsAudioAndUploadsLocation() async throws {
        let diagnosticLog = DiagnosticLog()
        let harness = try await self.makeHarness(connected: true, diagnosticLog: diagnosticLog)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-300)
        let directory = try self.liveLocation.writeActiveLocation(segmentID: segmentID, store: harness.store, sources: [.audio, .location], startedAt: startedAt)
        try self.liveLocation.writeLocationPart(
            segmentID: segmentID,
            store: harness.store,
            directory: directory,
            startedAt: startedAt,
            fixes: [self.liveLocation.locationFix(at: startedAt.addingTimeInterval(60))]
        )
        try self.liveLocation.writeLocationLiveness(
            segmentID: segmentID,
            store: harness.store,
            directory: directory,
            lastSeenAt: self.clock.now().addingTimeInterval(-121)
        )
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeFtypOnlyAudio(at: audioURL)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)

        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await self.waitFor("location survivor upload") {
            MobileSegmentReconcileURLProtocol.callCount == 1
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tombstoneURL.path))

        let body = String(decoding: try XCTUnwrap(MobileSegmentReconcileURLProtocol.capturedBodies.first), as: UTF8.self)
        XCTAssertTrue(body.contains(#"filename="location.jsonl""#))
        XCTAssertFalse(body.contains(#"filename="audio.m4a""#))

        let uploadEvents = diagnosticLog.filtered(by: [.upload])
        XCTAssertTrue(uploadEvents.contains(where: {
            $0.detail?.contains("audio_undecodable_container") == true &&
            $0.detail?.contains("AVFoundationErrorDomain") == true &&
            $0.detail?.contains("-11829") == true &&
            $0.detail?.contains(segmentID.uuidString) == true
        }))
    }

    // AC7: Idempotent re-drive of undecodable audio mixed survivor [.audio, .location]
    func testResumeReconcileUndecodableAudioReDriveIsIdempotent() async throws {
        let harness = try await self.makeHarness(connected: true)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-300)
        let directory = try self.liveLocation.writeActiveLocation(segmentID: segmentID, store: harness.store, sources: [.audio, .location], startedAt: startedAt)
        try self.liveLocation.writeLocationPart(
            segmentID: segmentID,
            store: harness.store,
            directory: directory,
            startedAt: startedAt,
            fixes: [self.liveLocation.locationFix(at: startedAt.addingTimeInterval(60))]
        )
        try self.liveLocation.writeLocationLiveness(
            segmentID: segmentID,
            store: harness.store,
            directory: directory,
            lastSeenAt: self.clock.now().addingTimeInterval(-121)
        )
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeFtypOnlyAudio(at: audioURL)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)

        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await self.waitFor("first upload") {
            MobileSegmentReconcileURLProtocol.callCount == 1
        }

        await harness.uploader.resumeFromDisk()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 1)
        let body = String(decoding: try XCTUnwrap(MobileSegmentReconcileURLProtocol.capturedBodies.first), as: UTF8.self)
        XCTAssertTrue(body.contains(#"filename="location.jsonl""#))
        XCTAssertFalse(body.contains(#"filename="audio.m4a""#))
    }

    // AC13: Inverse of uncleanAudio (.unresolved + ftyp-only + stale mtime) [.audio]
    func testResumeReconcileUndecodableAudioAloneRetiresWithAudioUndecodableTombstone() async throws {
        let harness = try await self.makeHarness(connected: true)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-300)
        let directory = try self.writeActiveSegment(segmentID: segmentID, store: harness.store, sources: [.audio], startedAt: startedAt)
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeFtypOnlyAudio(at: audioURL)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: segmentID).path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: tombstoneURL))
        XCTAssertEqual(tombstone.reason, "audio_undecodable_container")
    }

    // AC13: Inverse of bounded metadata upload (.finalizedArtifact + ftyp-only + stale mtime) [.audio]
    func testResumeReconcileUndecodableAudioDoesNotUploadBoundedMetadata() async throws {
        let harness = try await self.makeHarness(connected: true)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-3_600)
        let directory = try self.writeActiveSegment(segmentID: segmentID, store: harness.store, sources: [.audio], startedAt: startedAt)
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeFtypOnlyAudio(at: audioURL)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: tombstoneURL))
        XCTAssertEqual(tombstone.reason, "audio_undecodable_container")
    }

    func testResumeReconcileUploadedMetadataUsesBoundedSegmentKey() async throws {
        let harness = try await self.makeHarness(connected: true)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-3_600)
        let directory = try self.writeActiveSegment(segmentID: segmentID, store: harness.store, sources: [.audio], startedAt: startedAt)
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeReadableAudio(at: audioURL, seconds: 400)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await self.waitFor("bounded metadata upload") {
            MobileSegmentReconcileURLProtocol.callCount == 1
        }

        let body = try XCTUnwrap(MobileSegmentReconcileURLProtocol.capturedBodies.first)
        let envelope = try self.multipartEnvelope(in: body)
        let meta = try XCTUnwrap(envelope["meta"] as? [String: Any])
        XCTAssertEqual(envelope["segment"] as? String, ChunkSidecar.segmentString(for: startedAt, durationSeconds: 300))
        XCTAssertEqual(meta["duration_s"] as? Double, 300)
    }

    func testResumeReconcileScreencastBoundsElapsedFallback() async throws {
        let harness = try await self.makeHarness(connected: false)
        let hoursOldID = UUID()
        let futureID = UUID()
        let hoursOld = self.clock.now().addingTimeInterval(-3_600)
        let future = self.clock.now().addingTimeInterval(10)
        let hoursDirectory = try self.writeActiveSegment(segmentID: hoursOldID, store: harness.store, sources: [.screencast], startedAt: hoursOld)
        let futureDirectory = try self.writeActiveSegment(segmentID: futureID, store: harness.store, sources: [.screencast], startedAt: future)
        try Data("screen-\(hoursOldID.uuidString)".utf8).write(to: harness.store.screenURL(in: hoursDirectory), options: .atomic)
        try Data("screen-\(futureID.uuidString)".utf8).write(to: harness.store.screenURL(in: futureDirectory), options: .atomic)

        await harness.uploader.resumeFromDisk()

        let hoursManifest = try harness.store.readManifest(in: harness.store.segmentDirectoryURL(.pending, segmentID: hoursOldID))
        let futureManifest = try harness.store.readManifest(in: harness.store.segmentDirectoryURL(.pending, segmentID: futureID))
        XCTAssertEqual(hoursManifest.resolution(for: .screencast).durationS, 300)
        XCTAssertEqual(futureManifest.resolution(for: .screencast).durationS, 1)
    }

    func testResumeReconcileLocationCanonicalArtifactBoundsElapsedFallback() async throws {
        let harness = try await self.makeHarness(connected: false)
        let hoursOldID = UUID()
        let futureID = UUID()
        let hoursOld = self.clock.now().addingTimeInterval(-3_600)
        let future = self.clock.now().addingTimeInterval(10)
        let hoursDirectory = try self.writeActiveSegment(segmentID: hoursOldID, store: harness.store, sources: [.location], startedAt: hoursOld)
        let futureDirectory = try self.writeActiveSegment(segmentID: futureID, store: harness.store, sources: [.location], startedAt: future)
        try Data("location-\(hoursOldID.uuidString)".utf8).write(to: harness.store.locationURL(in: hoursDirectory), options: .atomic)
        try Data("location-\(futureID.uuidString)".utf8).write(to: harness.store.locationURL(in: futureDirectory), options: .atomic)

        await harness.uploader.resumeFromDisk()

        let hoursManifest = try harness.store.readManifest(in: harness.store.segmentDirectoryURL(.pending, segmentID: hoursOldID))
        let futureManifest = try harness.store.readManifest(in: harness.store.segmentDirectoryURL(.pending, segmentID: futureID))
        XCTAssertEqual(hoursManifest.resolution(for: .location).durationS, 300)
        XCTAssertEqual(futureManifest.resolution(for: .location).durationS, 1)
        XCTAssertEqual(hoursManifest.location.state, .finalizedArtifact)
        XCTAssertEqual(hoursManifest.location.artifactFilename, "location.jsonl")
    }

    func testFinalizeActiveSegmentPrefersPersistedAudioDurationForSegmentName() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-3_600)
        let directory = try self.writeActiveSegment(segmentID: segmentID, store: harness.store, sources: [.audio], startedAt: startedAt)
        var manifest = try harness.store.readManifest(in: directory)
        let resolution = MobileSegmentSourceResolution(
            state: .finalizedArtifact,
            artifactFilename: "audio.m4a",
            bytes: 42,
            startedAt: startedAt,
            endedAt: self.clock.now(),
            durationS: 42,
            mode: .meeting
        )
        try harness.store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: self.clock.now())
        try Data(repeating: 0, count: 42).write(to: harness.store.audioURL(in: directory), options: .atomic)

        await harness.uploader.finalizeActiveSegment(segmentID: segmentID, endedAt: self.clock.now())

        let found = try XCTUnwrap(harness.store.findDirectory(segmentID: segmentID))
        let finalized = try harness.store.readManifest(in: found.url)
        XCTAssertEqual(finalized.durationS, 42)
        XCTAssertEqual(finalized.segment, ChunkSidecar.segmentString(for: startedAt, durationSeconds: 42))
        XCTAssertEqual(finalized.audio.durationS, 42)
    }

    func testResumeReconcilesUnresolvedScreencastWithScreenFileToPendingBundle() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        try self.writeActiveScreencast(segmentID: segmentID, store: harness.store, artifact: .screen)

        await harness.uploader.resumeFromDisk()

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        let manifest = try harness.store.readManifest(in: pendingDirectory)
        XCTAssertEqual(manifest.screencast.state, .finalizedArtifact)
        XCTAssertEqual(manifest.screencast.artifactFilename, "screen.mp4")
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.screenURL(in: pendingDirectory).path))
        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
    }

    func testResumeReconcilesScreencastPartOnlyToNoArtifactTombstoneWithoutUpload() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        try self.writeActiveScreencast(segmentID: segmentID, store: harness.store, artifact: .part)

        await harness.uploader.resumeFromDisk()

        let failedDirectory = harness.store.segmentDirectoryURL(.failed, segmentID: segmentID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedDirectory.path))
        XCTAssertTrue(harness.store.hasTombstone(segmentID: segmentID, kind: "empty"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: MobileSegmentScreencastPaths.screenDiagnosticURL(inSegmentDirectory: harness.store.segmentDirectoryURL(.active, segmentID: segmentID)).path))
        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
    }

    func testFreshLiveScreencastPartIsNotFailed() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        try self.writeActiveScreencast(segmentID: segmentID, store: harness.store, artifact: .part)
        try self.writeScreencastLiveness(segmentID: segmentID, store: harness.store, lastSeenAt: self.clock.now())

        await harness.uploader.resumeFromDisk()

        let activeDirectory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        let manifest = try harness.store.readManifest(in: activeDirectory)
        XCTAssertEqual(manifest.screencast.state, .unresolved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.screenPartURL(in: activeDirectory).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: segmentID).path))
        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
    }

    func testFreshLivenessWithoutPartDeferredByFinalizeReconcileAndResume() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        let activeDir = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.screencast],
            startedAt: self.clock.now().addingTimeInterval(-60)
        )
        try self.writeScreencastLiveness(segmentID: segmentID, store: harness.store, lastSeenAt: self.clock.now())

        // Finalize defers because liveness is fresh
        await harness.uploader.finalizeActiveSegment(segmentID: segmentID, endedAt: self.clock.now())
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeDir.path))
        XCTAssertEqual(try harness.store.readManifest(in: activeDir).screencast.state, .unresolved)

        // Reconcile defers because liveness is fresh
        try await harness.uploader.reconcileActiveSegments()
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeDir.path))
        XCTAssertEqual(try harness.store.readManifest(in: activeDir).screencast.state, .unresolved)

        // Resume defers because liveness is fresh
        await harness.uploader.resumeFromDisk()
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeDir.path))
        XCTAssertEqual(try harness.store.readManifest(in: activeDir).screencast.state, .unresolved)
    }

    func testStaleScreencastPartTombstonesAsNoArtifact() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        try self.writeActiveScreencast(segmentID: segmentID, store: harness.store, artifact: .part)
        try self.writeScreencastLiveness(
            segmentID: segmentID,
            store: harness.store,
            lastSeenAt: self.clock.now().addingTimeInterval(-11)
        )

        await harness.uploader.resumeFromDisk()

        let failedDirectory = harness.store.segmentDirectoryURL(.failed, segmentID: segmentID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedDirectory.path))
        XCTAssertTrue(harness.store.hasTombstone(segmentID: segmentID, kind: "empty"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: MobileSegmentScreencastPaths.screenDiagnosticURL(inSegmentDirectory: harness.store.segmentDirectoryURL(.active, segmentID: segmentID)).path))
        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
    }

    func testFinalizeActiveSegmentDefersFreshLiveScreencastPart() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        try self.writeActiveScreencast(segmentID: segmentID, store: harness.store, artifact: .part)
        try self.writeScreencastLiveness(segmentID: segmentID, store: harness.store, lastSeenAt: self.clock.now())

        await harness.uploader.finalizeActiveSegment(segmentID: segmentID, endedAt: self.clock.now())

        let activeDirectory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        let manifest = try harness.store.readManifest(in: activeDirectory)
        XCTAssertEqual(manifest.screencast.state, .unresolved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.screenPartURL(in: activeDirectory).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: segmentID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
    }

    func testFinalizeActiveSegmentTombstonesStaleScreencastPartAsNoArtifact() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        try self.writeActiveScreencast(segmentID: segmentID, store: harness.store, artifact: .part)
        try self.writeScreencastLiveness(
            segmentID: segmentID,
            store: harness.store,
            lastSeenAt: self.clock.now().addingTimeInterval(-15)
        )

        await harness.uploader.finalizeActiveSegment(segmentID: segmentID, endedAt: self.clock.now())

        let failedDirectory = harness.store.segmentDirectoryURL(.failed, segmentID: segmentID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.active, segmentID: segmentID).path))
        XCTAssertTrue(harness.store.hasTombstone(segmentID: segmentID, kind: "empty"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: MobileSegmentScreencastPaths.screenDiagnosticURL(inSegmentDirectory: harness.store.segmentDirectoryURL(.active, segmentID: segmentID)).path))
    }

    func testFutureDatedStartTreatedAsYoungAndDeferred() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        let activeDir = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.screencast],
            startedAt: self.clock.now().addingTimeInterval(60)
        )

        try await harness.uploader.reconcileActiveSegments()
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeDir.path))
        let manifest = try harness.store.readManifest(in: activeDir)
        XCTAssertEqual(manifest.screencast.state, .unresolved)
    }

    func testLeasePreCreatedManifestOnlyScreencastPastAgeGateResolvesNoArtifact() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let activeDir = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.audio, .screencast],
            startedAt: self.clock.now().addingTimeInterval(-30)
        )
        try self.writeReadableAudio(at: harness.store.audioURL(in: activeDir), seconds: 30)

        try await harness.uploader.reconcileActiveSegments()

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingDirectory.path))
        let manifest = try harness.store.readManifest(in: pendingDirectory)
        XCTAssertEqual(manifest.screencast.state, .noArtifact)
        XCTAssertNotEqual(manifest.screencast.state, .failedToFinalize)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MobileSegmentScreencastPaths.screenDiagnosticURL(inSegmentDirectory: pendingDirectory).path))
    }

    func testCoalesceReconcileActiveSegments() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-300)
        let directory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sidecar = MobileSegmentScreencastWindowSidecar(
            sessionID: UUID(),
            revision: 1,
            windowIndex: 0,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(300),
            acceptedFrameCount: 10,
            droppedFrameCount: 0
        )
        try MobileSegmentScreencastJSONStore.write(
            sidecar,
            to: MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: directory)
        )
        try Data("screen-coalesce".utf8).write(to: harness.store.screenURL(in: directory))

        let step1 = expectation(description: "first reconcile stepped")
        let resume1 = expectation(description: "resume first reconcile")

        harness.uploader.onReconcileStep = {
            step1.fulfill()
            _ = await XCTWaiter.fulfillment(of: [resume1], timeout: 2.0)
        }

        async let task1: Void = harness.uploader.reconcileActiveSegments()
        await fulfillment(of: [step1], timeout: 2.0)

        harness.uploader.onReconcileStep = nil
        resume1.fulfill()
        async let task2: Void = harness.uploader.reconcileActiveSegments()

        _ = try await (task1, task2)

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingDirectory.path))
        let manifest = try harness.store.readManifest(in: pendingDirectory)
        XCTAssertEqual(manifest.screencast.state, .finalizedArtifact)
    }

    func testResumeReconcileStalePlayableScreencastPartProbesDurationAndFinalizes() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-300)
        let directory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let sidecar = MobileSegmentScreencastWindowSidecar(
            sessionID: UUID(),
            revision: 1,
            windowIndex: 0,
            startedAt: startedAt,
            endedAt: nil,
            acceptedFrameCount: 3,
            droppedFrameCount: 0
        )
        try MobileSegmentScreencastJSONStore.write(
            sidecar,
            to: MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: directory)
        )
        try writeFragmentedMovie(to: harness.store.screenPartURL(in: directory), frames: 3)
        try self.writeScreencastLiveness(
            segmentID: segmentID,
            store: harness.store,
            lastSeenAt: self.clock.now().addingTimeInterval(-15)
        )

        await harness.uploader.resumeFromDisk()

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingDirectory.path))
        let manifest = try harness.store.readManifest(in: pendingDirectory)
        XCTAssertEqual(manifest.screencast.state, .finalizedArtifact)
        let probed = await MobileSegmentDuration.probeContainerDuration(at: harness.store.screenURL(in: pendingDirectory))
        XCTAssertNotNil(probed)
        XCTAssertEqual(manifest.screencast.durationS, probed)
        XCTAssertGreaterThan(manifest.durationS ?? 0, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.screenURL(in: pendingDirectory).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.screenPartURL(in: pendingDirectory).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: MobileSegmentScreencastPaths.screenDiagnosticURL(inSegmentDirectory: pendingDirectory).path))
    }

    func testFreshLiveLocationPartIsNotFailed() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        try self.liveLocation.writeActiveLocationPart(segmentID: segmentID, store: harness.store)
        try self.liveLocation.writeLocationLiveness(segmentID: segmentID, store: harness.store, lastSeenAt: self.clock.now())

        await harness.uploader.resumeFromDisk()

        let activeDirectory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        let manifest = try harness.store.readManifest(in: activeDirectory)
        XCTAssertEqual(manifest.location.state, .unresolved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.locationPartURL(in: activeDirectory).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.locationLivenessURL(in: activeDirectory).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: segmentID).path))
        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
    }

    func testStaleLiveLocationPartRecoversToCanonicalArtifact() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        try self.liveLocation.writeActiveLocationPart(segmentID: segmentID, store: harness.store)
        try self.liveLocation.writeLocationLiveness(
            segmentID: segmentID,
            store: harness.store,
            lastSeenAt: self.clock.now().addingTimeInterval(-121)
        )

        await harness.uploader.resumeFromDisk()

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        let manifest = try harness.store.readManifest(in: pendingDirectory)
        XCTAssertEqual(manifest.location.state, .finalizedArtifact)
        XCTAssertEqual(manifest.location.artifactFilename, "location.jsonl")
        XCTAssertEqual(manifest.location.fixCount, 1)
        let canonicalData = try harness.store.readData(at: harness.store.locationURL(in: pendingDirectory))
        let header = try MobileSegmentLocationWriter.loadSnapshotHeader(from: canonicalData)
        XCTAssertEqual(header.fixCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.locationPartURL(in: pendingDirectory).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.locationLivenessURL(in: pendingDirectory).path))
        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
    }

    func testFinalizeActiveSegmentDefersFreshLiveLocationPart() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        try self.liveLocation.writeActiveLocationPart(segmentID: segmentID, store: harness.store)
        try self.liveLocation.writeLocationLiveness(segmentID: segmentID, store: harness.store, lastSeenAt: self.clock.now())

        await harness.uploader.finalizeActiveSegment(segmentID: segmentID, endedAt: self.clock.now())

        let activeDirectory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        let manifest = try harness.store.readManifest(in: activeDirectory)
        XCTAssertEqual(manifest.location.state, .unresolved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.locationPartURL(in: activeDirectory).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: segmentID).path))
    }

    func testFinalizeActiveSegmentRecoversStaleLiveLocationPart() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        try self.liveLocation.writeActiveLocationPart(segmentID: segmentID, store: harness.store)
        try self.liveLocation.writeLocationLiveness(
            segmentID: segmentID,
            store: harness.store,
            lastSeenAt: self.clock.now().addingTimeInterval(-121)
        )

        await harness.uploader.finalizeActiveSegment(segmentID: segmentID, endedAt: self.clock.now())

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        let manifest = try harness.store.readManifest(in: pendingDirectory)
        XCTAssertEqual(manifest.location.state, .finalizedArtifact)
        XCTAssertEqual(manifest.location.fixCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.locationURL(in: pendingDirectory).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.locationPartURL(in: pendingDirectory).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.locationLivenessURL(in: pendingDirectory).path))
    }

    func testAudioUploadsWhenUnrecoverableLocationIsRemoved() async throws {
        let harness = try await self.makeHarness(connected: true)
        let segmentID = UUID()
        let directory = try self.liveLocation.writeActiveLocation(segmentID: segmentID, store: harness.store, sources: [.audio, .location])
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeReadableAudio(at: audioURL, seconds: 12)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await self.waitFor("audio upload after location removal") {
            MobileSegmentReconcileURLProtocol.callCount == 1
        }

        let body = String(decoding: try XCTUnwrap(MobileSegmentReconcileURLProtocol.capturedBodies.first), as: UTF8.self)
        XCTAssertTrue(body.contains(#"filename="audio.m4a""#))
        XCTAssertFalse(body.contains(#"filename="location.jsonl""#))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: segmentID).path))
    }

    // AC13: Inverse of location unrecoverable with audio [.audio, .location]
    func testUndecodableAudioDoesNotUploadWhenUnrecoverableLocationIsRemoved() async throws {
        let harness = try await self.makeHarness(connected: true)
        let segmentID = UUID()
        let directory = try self.liveLocation.writeActiveLocation(segmentID: segmentID, store: harness.store, sources: [.audio, .location])
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeFtypOnlyAudio(at: audioURL)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: tombstoneURL))
        XCTAssertEqual(tombstone.reason, "audio_undecodable_container")
    }

    func testTornTrailingLocationLineRecoversCompleteRecords() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        try self.liveLocation.writeActiveLocationPart(segmentID: segmentID, store: harness.store, appendTornFix: true)
        try self.liveLocation.writeLocationLiveness(
            segmentID: segmentID,
            store: harness.store,
            lastSeenAt: self.clock.now().addingTimeInterval(-121)
        )

        await harness.uploader.resumeFromDisk()

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        let manifest = try harness.store.readManifest(in: pendingDirectory)
        XCTAssertEqual(manifest.location.state, .finalizedArtifact)
        XCTAssertEqual(manifest.location.fixCount, 1)
        let canonicalData = try harness.store.readData(at: harness.store.locationURL(in: pendingDirectory))
        let header = try MobileSegmentLocationWriter.loadSnapshotHeader(from: canonicalData)
        XCTAssertEqual(header.fixCount, 1)
    }

    func testLocationLiveStateLastWinsTierAccuracy() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-300)
        let directory = try self.liveLocation.writeActiveLocation(segmentID: segmentID, store: harness.store, startedAt: startedAt)
        try self.liveLocation.writeLocationPart(
            segmentID: segmentID,
            store: harness.store,
            directory: directory,
            startedAt: startedAt,
            tier: .light,
            accuracy: .reduced,
            fixes: [self.liveLocation.locationFix(at: startedAt.addingTimeInterval(60))]
        )
        try harness.store.appendData(
            try MobileSegmentLocationWriter.liveStateLine(
                segmentID: segmentID,
                segmentStart: startedAt,
                tier: .full,
                accuracy: .full,
                gap: false,
                recordedAt: startedAt.addingTimeInterval(90)
            ),
            to: harness.store.locationPartURL(in: directory)
        )
        try self.liveLocation.writeLocationLiveness(
            segmentID: segmentID,
            store: harness.store,
            lastSeenAt: self.clock.now().addingTimeInterval(-121)
        )

        await harness.uploader.resumeFromDisk()

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        let canonical = String(decoding: try harness.store.readData(at: harness.store.locationURL(in: pendingDirectory)), as: UTF8.self)
        let header = try XCTUnwrap(canonical.split(separator: "\n").first)
        XCTAssertTrue(header.contains(#""tier":"full""#))
        XCTAssertTrue(header.contains(#""accuracy":"full""#))
    }

    func testTwoActiveLocationDirsDeferFreshAndRecoverStaleIndependently() async throws {
        let harness = try await self.makeHarness(connected: false)
        let freshSegmentID = UUID()
        let staleSegmentID = UUID()
        try self.liveLocation.writeActiveLocationPart(segmentID: freshSegmentID, store: harness.store)
        try self.liveLocation.writeLocationLiveness(segmentID: freshSegmentID, store: harness.store, lastSeenAt: self.clock.now())
        try self.liveLocation.writeActiveLocationPart(segmentID: staleSegmentID, store: harness.store)
        try self.liveLocation.writeLocationLiveness(
            segmentID: staleSegmentID,
            store: harness.store,
            lastSeenAt: self.clock.now().addingTimeInterval(-121)
        )

        await harness.uploader.resumeFromDisk()

        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.active, segmentID: freshSegmentID).path))
        let freshManifest = try harness.store.readManifest(in: harness.store.segmentDirectoryURL(.active, segmentID: freshSegmentID))
        XCTAssertEqual(freshManifest.location.state, .unresolved)
        let stalePending = harness.store.segmentDirectoryURL(.pending, segmentID: staleSegmentID)
        let staleManifest = try harness.store.readManifest(in: stalePending)
        XCTAssertEqual(staleManifest.location.state, .finalizedArtifact)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.locationURL(in: stalePending).path))
    }

    func testLocationDrainPileRemovesNoLiveLocationAndUnblocksAudio() async throws {
        let harness = try await self.makeHarness(connected: true)
        let unresolvedLocationID = UUID()
        let failedLocationID = UUID()
        let mixedID = UUID()
        _ = try self.liveLocation.writeActiveLocation(segmentID: unresolvedLocationID, store: harness.store)
        let failedDirectory = try self.liveLocation.writeActiveLocation(segmentID: failedLocationID, store: harness.store)
        var failedManifest = try harness.store.readManifest(in: failedDirectory)
        try harness.store.writeOutcome(
            MobileSegmentSourceResolution(
                state: .failedToFinalize,
                reason: "unclean relaunch unresolved source",
                stage: "reconcile",
                lastAttemptAt: self.clock.now().addingTimeInterval(-60)
            ),
            source: .location,
            manifest: &failedManifest,
            in: failedDirectory,
            now: self.clock.now().addingTimeInterval(-60)
        )
        let mixedDirectory = try self.liveLocation.writeActiveLocation(segmentID: mixedID, store: harness.store, sources: [.audio, .location])
        let audioURL = harness.store.audioURL(in: mixedDirectory)
        try MobileSegmentTestFixtures.writeReadableAudio(at: audioURL, seconds: 12)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await self.waitFor("drain pile audio upload") {
            MobileSegmentReconcileURLProtocol.callCount == 1
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(unresolvedLocationID.uuidString).json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(failedLocationID.uuidString).json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: unresolvedLocationID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: failedLocationID).path))
        let body = String(decoding: try XCTUnwrap(MobileSegmentReconcileURLProtocol.capturedBodies.first), as: UTF8.self)
        XCTAssertTrue(body.contains(#"filename="audio.m4a""#))
        XCTAssertFalse(body.contains(#"filename="location.jsonl""#))
    }

    // AC13: Inverse of drain pile audio unblock [.audio, .location]
    func testLocationDrainPileRemovesNoLiveLocationAndDoesNotUnblockUndecodableAudio() async throws {
        let harness = try await self.makeHarness(connected: true)
        let unresolvedLocationID = UUID()
        let failedLocationID = UUID()
        let mixedID = UUID()
        _ = try self.liveLocation.writeActiveLocation(segmentID: unresolvedLocationID, store: harness.store)
        let failedDirectory = try self.liveLocation.writeActiveLocation(segmentID: failedLocationID, store: harness.store)
        var failedManifest = try harness.store.readManifest(in: failedDirectory)
        try harness.store.writeOutcome(
            MobileSegmentSourceResolution(
                state: .failedToFinalize,
                reason: "unclean relaunch unresolved source",
                stage: "reconcile",
                lastAttemptAt: self.clock.now().addingTimeInterval(-60)
            ),
            source: .location,
            manifest: &failedManifest,
            in: failedDirectory,
            now: self.clock.now().addingTimeInterval(-60)
        )
        let mixedDirectory = try self.liveLocation.writeActiveLocation(segmentID: mixedID, store: harness.store, sources: [.audio, .location])
        let audioURL = harness.store.audioURL(in: mixedDirectory)
        try MobileSegmentTestFixtures.writeFtypOnlyAudio(at: audioURL)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(unresolvedLocationID.uuidString).json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(failedLocationID.uuidString).json").path))
        let mixedTombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(mixedID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mixedTombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: mixedTombstoneURL))
        XCTAssertEqual(tombstone.reason, "audio_undecodable_container")
    }

    func testDeclaredScreencastDoesNotUploadUntilTerminal() async throws {
        let harness = try await self.makeHarness(connected: true)
        let segmentID = UUID()
        try self.writeActiveScreencast(segmentID: segmentID, store: harness.store, artifact: .part)
        try self.writeScreencastLiveness(segmentID: segmentID, store: harness.store, lastSeenAt: self.clock.now())

        await harness.uploader.resumeFromDisk()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
        let activeDirectory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        XCTAssertEqual(try harness.store.readManifest(in: activeDirectory).screencast.state, .unresolved)
    }

    func testResumeAdoptsOrphanDirectoryWithSidecar() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let sessionID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-30)
        let directory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let sidecar = MobileSegmentScreencastWindowSidecar(
            sessionID: sessionID,
            revision: 3,
            windowIndex: 0,
            startedAt: startedAt,
            endedAt: self.clock.now(),
            acceptedFrameCount: 100,
            droppedFrameCount: 0
        )
        try MobileSegmentScreencastJSONStore.write(
            sidecar,
            to: MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: directory)
        )
        try Data("screen-final-video".utf8).write(to: harness.store.screenURL(in: directory))

        await harness.uploader.resumeFromDisk()

        let pendingDirectory = harness.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingDirectory.path))
        let manifest = try harness.store.readManifest(in: pendingDirectory)
        XCTAssertEqual(manifest.openedWithSources, [.screencast])
        XCTAssertEqual(manifest.activeSourceSetVersion, 3)
        XCTAssertEqual(manifest.screencast.state, .finalizedArtifact)
    }

    func testResumeSkipsHeldScreencastAdoptionSkipSegmentID() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let sessionID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-30)
        let directory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let sidecar = MobileSegmentScreencastWindowSidecar(
            sessionID: sessionID,
            revision: 1,
            windowIndex: 0,
            startedAt: startedAt,
            endedAt: nil,
            acceptedFrameCount: 10,
            droppedFrameCount: 0
        )
        try MobileSegmentScreencastJSONStore.write(
            sidecar,
            to: MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: directory)
        )

        harness.uploader.heldScreencastAdoptionSkipSegmentID = { segmentID }

        await harness.uploader.resumeFromDisk()

        // Manifest should NOT have been generated for the skipped segment ID
        let manifestURL = harness.store.manifestURL(in: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL.path))
    }

    func testResumeSweepsLegacyLeasesDirectory() async throws {
        let harness = try await self.makeHarness(connected: false)
        let leasesDir = harness.store.rootURL
            .appendingPathComponent("screencast", isDirectory: true)
            .appendingPathComponent("leases", isDirectory: true)
        try FileManager.default.createDirectory(at: leasesDir, withIntermediateDirectories: true)
        try Data("dummy".utf8).write(to: leasesDir.appendingPathComponent("lease1.json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: leasesDir.path))

        await harness.uploader.resumeFromDisk()

        XCTAssertFalse(FileManager.default.fileExists(atPath: leasesDir.path))
    }

    func testTwoSegmentsRepeatingOneFailureEachLogOnceAcrossPasses() async throws {
        let log = DiagnosticLog()
        let harness = try await self.makeHarness(diagnosticLog: log)
        for _ in 0..<2 {
            let directory = try harness.store.createActive(manifest: MobileSegmentManifest(
                segmentID: UUID(),
                startedAt: self.clock.now().addingTimeInterval(-60),
                openedWithSources: [],
                activeSourceSetVersion: 1
            ))
            try Data("stray-screen".utf8).write(to: harness.store.screenURL(in: directory), options: .atomic)
        }
        for _ in 0..<5 {
            await harness.uploader.resumeFromDisk()
        }
        let strays = log.filtered(by: [.upload]).filter { $0.message.hasPrefix("ignored undeclared screencast artifact") }
        XCTAssertEqual(strays.count, 2)
    }

    func testResumeIgnoresUndeclaredStrayScreenFileAndReportsDiagnostic() async throws {
        let log = DiagnosticLog()
        let harness = try await self.makeHarness(diagnosticLog: log)
        let segmentID = UUID()
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: self.clock.now().addingTimeInterval(-60),
            openedWithSources: [],
            activeSourceSetVersion: 1
        )
        let directory = try harness.store.createActive(manifest: manifest)
        try Data("stray-screen".utf8).write(to: harness.store.screenURL(in: directory), options: .atomic)
        manifest = try harness.store.readManifest(in: directory)
        XCTAssertEqual(manifest.screencast.state, .notDeclared)

        await harness.uploader.resumeFromDisk()

        let expected = "ignored undeclared screencast artifact segment=\(segmentID.uuidString) source=screencast"
        XCTAssertEqual(log.filtered(by: [.upload]).filter { $0.message == expected }.count, 1)

        // Every reconcile repeats it; within the collapse interval it is logged once.
        await harness.uploader.resumeFromDisk()
        await harness.uploader.resumeFromDisk()
        XCTAssertEqual(log.filtered(by: [.upload]).filter { $0.message == expected }.count, 1)

        // After the interval the same message is logged again, so a current failure carries a current time.
        self.clock.advance(by: MobileSegmentUploader.errorLogCollapseInterval + 1)
        harness.uploader.noteError(expected)
        XCTAssertEqual(log.filtered(by: [.upload]).filter { $0.message == expected }.count, 2)
        harness.uploader.noteError(expected)
        XCTAssertEqual(log.filtered(by: [.upload]).filter { $0.message == expected }.count, 2)
        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: harness.store.tombstoneDirectory(kind: "empty")
                .appendingPathComponent("\(segmentID.uuidString).json", isDirectory: false)
                .path
        ))
    }

    func testResumeReconcileYoungMissingAudioRemainsActiveWithoutRetirement() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now()
        let directory = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.audio],
            startedAt: startedAt
        )

        await harness.uploader.resumeFromDisk()

        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        let manifest = try harness.store.readManifest(in: directory)
        XCTAssertEqual(manifest.audio.state, .unresolved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.failed, segmentID: segmentID).path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tombstoneURL.path))
        XCTAssertNil(manifest.endedAt)
    }

    func testResumeReconcileAgedMissingAudioRetiresViaEmptyTombstone() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(-61)
        let directory = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.audio],
            startedAt: startedAt
        )

        await harness.uploader.resumeFromDisk()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: tombstoneURL))
        XCTAssertEqual(tombstone.reason, "unrecoverable_lost_data")
    }

    func testResumeReconcileFutureDatedMissingAudioRetiresViaEmptyTombstone() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now().addingTimeInterval(120)
        let directory = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.audio],
            startedAt: startedAt
        )

        await harness.uploader.resumeFromDisk()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: tombstoneURL))
        XCTAssertEqual(tombstone.reason, "unrecoverable_lost_data")
    }

    func testResumeReconcileYoungMissingAudioRetiresAfterClockAdvancesPastDeadline() async throws {
        let harness = try await self.makeHarness(connected: false)
        let segmentID = UUID()
        let startedAt = self.clock.now()
        let directory = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.audio],
            startedAt: startedAt
        )

        await harness.uploader.resumeFromDisk()

        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        let manifest = try harness.store.readManifest(in: directory)
        XCTAssertEqual(manifest.audio.state, .unresolved)
        XCTAssertNil(manifest.endedAt)

        self.clock.advance(by: 65)

        await harness.uploader.resumeFromDisk()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstoneURL.path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tombstone = try decoder.decode(MobileSegmentTombstone.self, from: Data(contentsOf: tombstoneURL))
        XCTAssertEqual(tombstone.reason, "unrecoverable_lost_data")
    }

    func testResumeReconcileYoungMissingAudioAllowsSubsequentRecorderFinalizationAndUpload() async throws {
        let harness = try await self.makeHarness(connected: true)
        let segmentID = UUID()
        let startedAt = self.clock.now()
        let directory = try self.writeActiveSegment(
            segmentID: segmentID,
            store: harness.store,
            sources: [.audio],
            startedAt: startedAt
        )

        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()

        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        var manifest = try harness.store.readManifest(in: directory)
        XCTAssertEqual(manifest.audio.state, .unresolved)
        XCTAssertEqual(MobileSegmentReconcileURLProtocol.callCount, 0)

        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.writeReadableAudio(at: audioURL, seconds: 12)

        let chunk = ObserverRecordedChunk(url: audioURL, duration: 12)
        try harness.uploader.recordAudioFinalized(
            segmentID: segmentID,
            finalized: chunk,
            startedAt: startedAt,
            endedAt: self.clock.now(),
            mode: .meeting,
            minimumDuration: 0.1
        )

        manifest = try harness.store.readManifest(in: directory)
        XCTAssertEqual(manifest.audio.state, .finalizedArtifact)

        await harness.uploader.finalizeActiveSegment(segmentID: segmentID, endedAt: self.clock.now())

        try await self.waitFor("audio upload") {
            MobileSegmentReconcileURLProtocol.callCount == 1
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.pending, segmentID: segmentID).path))
        let tombstoneURL = harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(segmentID.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tombstoneURL.path))
    }

    func testLeasedAndYoungAndNilMtimeAudioSegmentsReturnBeforeInspect() async throws {
        let harness = try await self.makeHarness()
        let leasedID = UUID()
        let unleashedID = UUID()
        let youngID = UUID()
        let nilMtimeID = UUID()

        try self.writeActiveAudio(segmentID: leasedID, store: harness.store, state: .unresolved, includeFile: true, readable: true)
        try self.writeActiveAudio(segmentID: unleashedID, store: harness.store, state: .unresolved, includeFile: true, readable: true)
        try self.writeActiveAudio(segmentID: youngID, store: harness.store, state: .unresolved, includeFile: true, readable: true)
        try self.writeActiveAudio(segmentID: nilMtimeID, store: harness.store, state: .unresolved, includeFile: true, readable: true)

        let leasedAudioURL = harness.store.audioURL(in: harness.store.segmentDirectoryURL(.active, segmentID: leasedID))
        let unleashedAudioURL = harness.store.audioURL(in: harness.store.segmentDirectoryURL(.active, segmentID: unleashedID))
        let youngAudioURL = harness.store.audioURL(in: harness.store.segmentDirectoryURL(.active, segmentID: youngID))
        let nilMtimeAudioURL = harness.store.audioURL(in: harness.store.segmentDirectoryURL(.active, segmentID: nilMtimeID))

        try MobileSegmentTestFixtures.setAudioModificationDate(at: leasedAudioURL, offset: -400, clock: self.clock)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: unleashedAudioURL, offset: -400, clock: self.clock)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: youngAudioURL, offset: -10, clock: self.clock)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: nilMtimeAudioURL, offset: -400, clock: self.clock)

        PhoneAudioWriterLease.acquire(leasedID)
        defer { PhoneAudioWriterLease.release(leasedID) }

        harness.uploader.testFileDateOverride = { url in
            if url == nilMtimeAudioURL {
                return nil
            }
            return (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
        }

        let inspectedURLs = OSAllocatedUnfairLock<[URL]>(initialState: [])
        harness.uploader.audioInspector = PhoneAudioInspector { url in
            if url == leasedAudioURL {
                XCTFail("Leased segment should return before inspect")
            }
            if url == youngAudioURL {
                XCTFail("Young segment should return before inspect")
            }
            if url == nilMtimeAudioURL {
                XCTFail("nil mtime segment should return before inspect")
            }
            inspectedURLs.withLock { $0.append(url) }
            return .duration(12.0)
        }

        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        await harness.uploader.resumeFromDisk()

        let recordedURLs = inspectedURLs.withLock { $0 }
        XCTAssertTrue(recordedURLs.contains(unleashedAudioURL))
        XCTAssertFalse(recordedURLs.contains(leasedAudioURL))
        XCTAssertFalse(recordedURLs.contains(youngAudioURL))
        XCTAssertFalse(recordedURLs.contains(nilMtimeAudioURL))

        // Assert leased, young, and nil-mtime directories are still active, and the unleashed id is not still active
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.active, segmentID: leasedID).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.active, segmentID: youngID).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.active, segmentID: nilMtimeID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.active, segmentID: unleashedID).path))

        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.store.tombstoneDirectory(kind: "empty").appendingPathComponent("\(leasedID.uuidString).json").path))

        if let engine = harness.engine {
            try await self.waitFor("unleashed delivery", timeout: .seconds(5)) {
                MobileSegmentReconcileURLProtocol.callCount >= 1
            }
            await engine.pause()
        }
    }

    /// The app ended while recording and was opened again at once. It stays open and nothing else calls for a pass.
    func testRecordingsTooFreshAtLaunchGoOnceTheyAreOldEnough() async throws {
        let harness = try await self.makeHarness()
        let sooner = UUID(), later = UUID(), live = UUID()
        func leave(_ id: UUID, age: TimeInterval) throws {
            try self.writeActiveAudio(segmentID: id, store: harness.store, state: .unresolved, includeFile: true, readable: true)
            let url = harness.store.audioURL(in: harness.store.segmentDirectoryURL(.active, segmentID: id))
            try MobileSegmentTestFixtures.setAudioModificationDate(at: url, offset: -age, clock: self.clock)
        }
        PhoneAudioWriterLease.acquire(live)
        defer { PhoneAudioWriterLease.release(live) }
        let liveURL = harness.store.audioURL(in: harness.store.segmentDirectoryURL(.active, segmentID: live))
        harness.uploader.audioInspector = PhoneAudioInspector { url in
            if url == liveURL { XCTFail("a recording being written is never looked at") }
            return .duration(12.0)
        }
        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }
        func isActive(_ id: UUID) -> Bool {
            FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.active, segmentID: id).path)
        }

        let opened = self.clock.now()
        try leave(later, age: 10)
        await harness.uploader.resumeFromDisk()
        try await self.waitFor("a pass set") { self.clock.hasSleeper(at: opened.addingTimeInterval(291)) }
        try leave(sooner, age: 100)
        try leave(live, age: 100)
        await harness.uploader.resumeFromDisk()
        try await self.waitFor("a pass set for sooner") { self.clock.hasSleeper(at: opened.addingTimeInterval(201)) }
        await harness.uploader.resumeFromDisk()
        for _ in 0..<20 { await Task.yield() }
        // This clock keeps the replaced one asleep. It does nothing when it wakes.
        XCTAssertEqual(self.clock.pendingSleeperCount, 2, "another pass meanwhile sets no further one")
        XCTAssertEqual(harness.uploader.uncheckedRecordings, [sooner, later], "a live recording is not one that waits")
        self.clock.advance(by: 199)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(isActive(sooner))

        self.clock.advance(by: 2)
        try await self.waitFor("the first one goes", timeout: .seconds(5)) { !isActive(sooner) }
        XCTAssertTrue(isActive(later))
        try await self.waitFor("a pass set for the other one") { self.clock.pendingSleeperCount == 2 }
        self.clock.advance(by: 90)
        try await self.waitFor("the second one goes", timeout: .seconds(5)) { !isActive(later) }
        try await self.waitFor("both arrive", timeout: .seconds(5)) { MobileSegmentReconcileURLProtocol.callCount == 2 }
        try await self.waitFor("none left to check") { harness.uploader.uncheckedRecordings.isEmpty }

        self.clock.advance(by: 1_000)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(self.clock.pendingSleeperCount, 0, "a live recording sets no pass")
        XCTAssertTrue(isActive(live))
        await harness.engine?.pause()
    }

    /// Checked once it is old enough, and it has to stay. It counts as failed and is no longer marked as waiting.
    func testAFreshRecordingThatCannotBeSettledIsNoLongerMarkedAsWaiting() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        try self.writeActiveAudio(segmentID: segmentID, store: harness.store, state: .unresolved, includeFile: true, readable: true)
        let directory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: harness.store.audioURL(in: directory), offset: -10, clock: self.clock)
        try Data("not a receipt".utf8).write(to: harness.store.audioWriterReceiptURL(in: directory))
        let due = self.clock.now().addingTimeInterval(291)
        await harness.uploader.resumeFromDisk()
        XCTAssertEqual(harness.uploader.uncheckedRecordings, [segmentID])
        try await self.waitFor("a pass set") { self.clock.hasSleeper(at: due) }
        self.clock.advance(by: 291)
        try await self.waitFor("it counts as failed") { harness.uploader.finalizeFailedCount == 1 }
        XCTAssertEqual(harness.uploader.uncheckedRecordings, [])
        await harness.engine?.pause()
    }

    /// A pass over the active recordings alone, as a broadcast starts one. Nothing else clears the mark.
    func testAPassOverActiveRecordingsAloneTakesTheMarkOffACheckedOne() async throws {
        let harness = try await self.makeHarness()
        let segmentID = UUID()
        try self.writeActiveAudio(segmentID: segmentID, store: harness.store, state: .unresolved, includeFile: true, readable: true)
        let directory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        let audioURL = harness.store.audioURL(in: directory)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -10, clock: self.clock)
        try Data("not a receipt".utf8).write(to: harness.store.audioWriterReceiptURL(in: directory))
        try await harness.uploader.reconcileActiveSegments()
        XCTAssertEqual(harness.uploader.uncheckedRecordings, [segmentID])
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        try await harness.uploader.reconcileActiveSegments()
        XCTAssertEqual(harness.uploader.uncheckedRecordings, [])
        await harness.engine?.pause()
    }

    func testActiveAgedSegmentWithMalformedReceiptParksToFailedAndRecoversCleanly() async throws {
        let harness = try await self.makeHarness()
        let cleanFixtureURL = try self.audioRecoveryFixtureURL(named: "clean12.m4a")

        let events = JournalEventStore(rootURL: JournalEventStore.directory(besideMobileSegmentRoot: harness.store.rootURL))
        let interruptedID = UUID()
        try events.recordLoss(
            segmentID: interruptedID,
            source: .audio,
            reason: "audio_capture_unfinished",
            captureAt: self.clock.now(),
            now: self.clock.now()
        )

        let malformedID = UUID()
        try self.writeActiveAudio(segmentID: malformedID, store: harness.store, state: .unresolved, includeFile: true, readable: true)
        let malformedDir = harness.store.segmentDirectoryURL(.active, segmentID: malformedID)
        try Data("not a valid json receipt".utf8).write(to: malformedDir.appendingPathComponent("audio-writer.json"), options: .atomic)

        // Second aged readable active segment, leased
        let leasedID = UUID()
        try self.writeActiveAudio(segmentID: leasedID, store: harness.store, state: .unresolved, includeFile: true, readable: true)
        let leasedAudioURL = harness.store.audioURL(in: harness.store.segmentDirectoryURL(.active, segmentID: leasedID))
        try MobileSegmentTestFixtures.setAudioModificationDate(at: leasedAudioURL, offset: -400, clock: self.clock)
        PhoneAudioWriterLease.acquire(leasedID)
        defer { PhoneAudioWriterLease.release(leasedID) }

        await harness.uploader.resumeFromDisk()

        let failedDir = harness.store.segmentDirectoryURL(.failed, segmentID: malformedID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: failedDir.path))
        let failure = try XCTUnwrap(harness.store.loadFailure(in: failedDir))
        XCTAssertTrue(MobileSegmentUploader.finalizeFailureStages.contains(failure.stage))

        let uploader1 = MobileSegmentUploader(store: harness.store, clock: self.clock)
        XCTAssertEqual(uploader1.finalizeFailedCount, 1)

        guard case .events(let rowsBefore) = events.readEvents() else {
            XCTFail("journal events unreadable")
            return
        }
        XCTAssertEqual(rowsBefore.filter { $0.kind == .loss }.map(\.id), [JournalEventStore.lossID(segmentID: interruptedID, source: .audio)])

        // While real queued backlog is actively transferring, the pill is syncing;
        // when queued without active transfer, the pill is calm waiting.
        let backlog = 1
        let pillWithBacklog = HomeStatusPillState.resolve(
            isPaired: true,
            status: .connectedTransferring,
            hasBacklog: backlog > 0,
            isStalled: false,
            awaitingMarkConfirmation: false
        )
        XCTAssertEqual(pillWithBacklog, .syncing)

        let waitingPillWithBacklog = HomeStatusPillState.resolve(
            isPaired: true,
            status: .connectedWaiting,
            hasBacklog: backlog > 0,
            isStalled: false,
            awaitingMarkConfirmation: false
        )
        XCTAssertEqual(waitingPillWithBacklog, .waiting)

        let leadWithBacklog = StatusPaneLead.resolve(
            pillState: pillWithBacklog,
            waitingTotal: backlog,
            showsConnectionDetails: true
        )
        XCTAssertEqual(leadWithBacklog.headline, SourceVocabulary.syncingToYourJournal)

        let headlineWithBacklog = onThisPhoneHeadline(
            migration: OnThisPhoneMigration(onThisPhone: backlog, needsAttention: 0),
            isPaired: true,
            isConnected: true,
            awaitingMarkConfirmation: false,
            isStalled: false,
            connectionStatus: .connectedTransferring
        )
        XCTAssertEqual(headlineWithBacklog.role, .syncing)
        XCTAssertEqual(
            onThisPhoneEmptyInviteBranch(isJournalPaired: true, hasWelcomeFraming: false),
            .allQuiet
        )

        let widgetSnapshotWithBacklog = self.makeSnapshot(backlogCount: backlog)
        XCTAssertEqual(ObserverStatusPresentations.small(snapshot: widgetSnapshotWithBacklog, sourceKind: .observer), .waiting(count: backlog))
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: widgetSnapshotWithBacklog), .waiting(count: backlog))
        XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: widgetSnapshotWithBacklog), .waiting(count: backlog))

        let zeroBacklogPill = HomeStatusPillState.resolve(
            isPaired: true,
            status: .connectedIdle,
            hasBacklog: false,
            isStalled: false,
            awaitingMarkConfirmation: false
        )
        XCTAssertEqual(zeroBacklogPill, .caughtUp)
        let zeroBacklogSnapshot = self.makeSnapshot(backlogCount: 0)
        XCTAssertEqual(ObserverStatusPresentations.small(snapshot: zeroBacklogSnapshot, sourceKind: .observer), .caughtUp)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: zeroBacklogSnapshot), .caughtUp)
        XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: zeroBacklogSnapshot), .caughtUp)

        // Overwrite the generated audio with the bundle fixture clean12.m4a and set mtime offset -400
        let audioInFailed = harness.store.audioURL(in: failedDir)
        try Data(contentsOf: cleanFixtureURL).write(to: audioInFailed, options: .atomic)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: audioInFailed, offset: -400, clock: self.clock)

        // Replace receipt with valid completed receipt
        let validReceipt = PhoneAudioWriterReceipt(
            version: 1,
            segmentID: malformedID,
            phase: .completed,
            sampleRate: 16000,
            acceptedFrames: 192000
        )
        try harness.store.writeAudioWriterReceipt(validReceipt, in: failedDir)

        MobileSegmentReconcileURLProtocol.handler = { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"status":"ok"}"#.utf8)
            )
        }

        let recoveryUploader = MobileSegmentUploader(transferEngine: harness.engine, store: harness.store, clock: self.clock)
        await recoveryUploader.resumeFromDisk()

        // Exactly one transfer snapshot for that segment id
        if let engine = harness.engine {
            let snapshots = await engine.itemSnapshots(sourceKey: ObserverAudioTransferSource.mobileSegment)
            let matching = snapshots.filter { $0.manifest.itemID == malformedID }
            XCTAssertEqual(matching.count, 1)
            try await self.waitFor("recovery delivery", timeout: .seconds(5)) {
                MobileSegmentReconcileURLProtocol.callCount >= 1
            }
            await engine.pause()
        }

        XCTAssertEqual(recoveryUploader.finalizeFailedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedDir.path))

        // Leased segment is still active
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.segmentDirectoryURL(.active, segmentID: leasedID).path))

        guard case .events(let rowsAfter) = events.readEvents() else {
            XCTFail("journal events unreadable")
            return
        }
        XCTAssertEqual(rowsAfter.filter { $0.kind == .loss }.map(\.id), [JournalEventStore.lossID(segmentID: interruptedID, source: .audio)])

        let finalZeroBacklogPill = HomeStatusPillState.resolve(
            isPaired: true,
            status: .connectedIdle,
            hasBacklog: false,
            isStalled: false,
            awaitingMarkConfirmation: false
        )
        XCTAssertEqual(finalZeroBacklogPill, .caughtUp)
        let finalSnapshot = self.makeSnapshot(backlogCount: 0)
        XCTAssertEqual(ObserverStatusPresentations.small(snapshot: finalSnapshot, sourceKind: .observer), .caughtUp)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: finalSnapshot), .caughtUp)
        XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: finalSnapshot), .caughtUp)
    }

    private func audioRecoveryFixtureURL(named filename: String) throws -> URL {
        let resourceURL = try XCTUnwrap(Bundle(for: Self.self).resourceURL, "test bundle resources are unavailable")
        let candidates = [
            resourceURL.appendingPathComponent(filename, isDirectory: false),
            resourceURL.appendingPathComponent("AudioRecovery", isDirectory: true).appendingPathComponent(filename, isDirectory: false),
            resourceURL.appendingPathComponent("Fixtures/AudioRecovery", isDirectory: true).appendingPathComponent(filename, isDirectory: false),
        ]
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        XCTFail("Missing audio recovery fixture \(filename) in bundle at \(resourceURL.path)")
        throw NSError(domain: "AudioRecoveryFixture", code: 404)
    }

    private func makeSnapshot(
        isPaired: Bool = true,
        backlogCount: Int = 0,
        awaitingMarkConfirmation: Bool = false
    ) -> AppGroupMirror.Snapshot {
        AppGroupMirror.Snapshot(
            schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion,
            writtenAt: Date(),
            pairing: AppGroupMirror.PairingSnapshot(journalName: isPaired ? "sol" : nil, isPaired: isPaired),
            microphonePermission: .granted,
            session: .notLive,
            sourceStates: [.observer: .active],
            backlogCount: backlogCount,
            canSayCaughtUp: true,
            awaitingMarkConfirmation: awaitingMarkConfirmation
        )
    }

    private func journalEventCount(
        _ store: MobileSegmentStore,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Int {
        let events = JournalEventStore(rootURL: JournalEventStore.directory(besideMobileSegmentRoot: store.rootURL))
        guard case .events(let records) = events.readEvents() else {
            XCTFail("journal events unreadable", file: file, line: line)
            return 0
        }
        return records.count
    }
}

private extension MobileSegmentReconcileTests {
    enum ScreencastArtifact {
        case screen
        case part
        case none
    }

    struct Harness {
        let uploader: MobileSegmentUploader
        let store: MobileSegmentStore
        let engine: TransferEngine?
    }

    var liveLocation: MobileSegmentLiveLocationTestSupport {
        MobileSegmentLiveLocationTestSupport(clock: self.clock)
    }

    func makeHarness(connected: Bool = true, diagnosticLog: DiagnosticLog? = nil) async throws -> Harness {
        let store = MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment", isDirectory: true))
        if connected {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MobileSegmentReconcileURLProtocol.self]
            let transferHarness = makeTransferCutoverHarness(
                rootURL: self.tempDirectory.appendingPathComponent("transfer-\(UUID().uuidString)", isDirectory: true),
                sessionConfiguration: configuration,
                endpointResolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)))
            )
            try await transferHarness.engine.start()
            return Harness(
                uploader: MobileSegmentUploader(transferEngine: transferHarness.engine, store: store, clock: self.clock, diagnosticLog: diagnosticLog),
                store: store,
                engine: transferHarness.engine
            )
        }
        return Harness(
            uploader: MobileSegmentUploader(store: store, clock: self.clock, diagnosticLog: diagnosticLog),
            store: store,
            engine: nil
        )
    }

    func writeActiveSegment(
        segmentID: UUID,
        store: MobileSegmentStore,
        sources: Set<MobileSegmentSource>,
        startedAt: Date
    ) throws -> URL {
        let manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: sources,
            activeSourceSetVersion: 1
        )
        return try store.createActive(manifest: manifest)
    }

    func writeReadableAudio(at url: URL, seconds: TimeInterval, sampleRate: Double = 16_000) throws {
        try MobileSegmentTestFixtures.writeReadableAudio(at: url, seconds: seconds, sampleRate: sampleRate)
        try MobileSegmentTestFixtures.setAudioModificationDate(at: url, offset: -400, clock: self.clock)
    }

    func writeActiveAudio(
        segmentID: UUID,
        store: MobileSegmentStore,
        state: MobileSegmentResolutionState,
        includeFile: Bool,
        readable: Bool = false
    ) throws {
        let startedAt = self.clock.now().addingTimeInterval(-300)
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: [.audio],
            activeSourceSetVersion: 1
        )
        let directory = try store.createActive(manifest: manifest)
        let audioURL = store.audioURL(in: directory)
        if includeFile {
            if readable {
                try MobileSegmentTestFixtures.writeReadableAudio(at: audioURL, seconds: 12)
            } else {
                try store.writeData(Data("audio-\(segmentID.uuidString)".utf8), to: audioURL)
            }
            try MobileSegmentTestFixtures.setAudioModificationDate(at: audioURL, offset: -400, clock: self.clock)
        }
        switch state {
        case .finalizedArtifact:
            let resolution = MobileSegmentSourceResolution(
                state: .finalizedArtifact,
                artifactFilename: "audio.m4a",
                bytes: includeFile ? store.fileSize(at: audioURL) : 12,
                startedAt: startedAt,
                endedAt: self.clock.now(),
                durationS: 300,
                mode: .meeting
            )
            try store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: self.clock.now())
        case .noArtifact:
            let resolution = MobileSegmentSourceResolution(
                state: .noArtifact,
                startedAt: startedAt,
                endedAt: self.clock.now(),
                durationS: 300,
                reason: "test_no_artifact",
                mode: .meeting
            )
            try store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: self.clock.now())
        case .unresolved, .notDeclared, .failedToFinalize, .removed:
            break
        }
    }

    func writeActiveScreencast(segmentID: UUID, store: MobileSegmentStore, artifact: ScreencastArtifact) throws {
        let startedAt = self.clock.now().addingTimeInterval(-300)
        let manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: [.screencast],
            activeSourceSetVersion: 1
        )
        let directory = try store.createActive(manifest: manifest)
        switch artifact {
        case .screen:
            try Data("screen-\(segmentID.uuidString)".utf8).write(to: store.screenURL(in: directory), options: .atomic)
        case .part:
            try Data("partial-\(segmentID.uuidString)".utf8).write(to: store.screenPartURL(in: directory), options: .atomic)
        case .none:
            break
        }
    }

    func writeScreencastLiveness(segmentID: UUID, store: MobileSegmentStore, lastSeenAt: Date) throws {
        let directory = store.segmentDirectoryURL(.active, segmentID: segmentID)
        let liveness = MobileSegmentScreencastSegmentLiveness(
            sessionID: UUID(),
            segmentID: segmentID,
            handoffRevision: 1,
            lastSeenAt: lastSeenAt,
            acceptedFrameCount: 1,
            droppedFrameCount: 0
        )
        try MobileSegmentScreencastJSONStore.write(
            liveness,
            to: MobileSegmentScreencastPaths.screenLivenessURL(inSegmentDirectory: directory)
        )
    }

    func waitFor(_ label: String, timeout: Duration = .seconds(2), condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(label)")
    }

}

private final class MobileSegmentReconcileURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handlerBox = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    private static let callCountBox = OSAllocatedUnfairLock<Int>(initialState: 0)
    private static let bodiesBox = OSAllocatedUnfairLock<[Data]>(initialState: [])

    static var handler: Handler? {
        get { self.handlerBox.withLock { $0 } }
        set { self.handlerBox.withLock { $0 = newValue } }
    }

    static var callCount: Int {
        self.callCountBox.withLock { $0 }
    }

    static var capturedBodies: [Data] {
        self.bodiesBox.withLock { $0 }
    }

    static func reset() {
        self.handler = nil
        self.callCountBox.withLock { $0 = 0 }
        self.bodiesBox.withLock { $0 = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "127.0.0.1"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        // Record the request and its body BEFORE counting it: tests wait on `callCount`, and a count that
        // runs ahead of the recorded body lets the main actor read an empty body list in the gap (the race
        // 11ce918 fixed in MobileSegmentFinalizeResolverTests; same ordering here).
        let body = Self.bodyData(from: self.request)
        Self.bodiesBox.withLock { $0.append(body) }
        Self.callCountBox.withLock { $0 += 1 }
        guard let handler = Self.handler else {
            XCTFail("MobileSegmentReconcileURLProtocol handler not set")
            return
        }
        do {
            var (response, data) = try handler(self.request)
            if response.statusCode == 200 && data == Data(#"{"status":"ok"}"#.utf8) {
                data = transferTestMatchingReceipt(
                    body: body,
                    contentType: self.request.value(forHTTPHeaderField: "Content-Type")
                )
            }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        } catch {
            self.client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func bodyData(from request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var output = Data()
        let bufferSize = 4_096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 {
                break
            }
            output.append(buffer, count: read)
        }
        return output
    }
}
