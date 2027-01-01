// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import CryptoKit
import Darwin
import Foundation
import os
import UIKit
import XCTest

nonisolated final class GlowTests: XCTestCase {
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testOnlyBundledScenesCanRun() throws {
        for scene in GlowScene.allCases {
            let bytes = try scene.bundledBytes()
            XCTAssertNoThrow(try scene.checkedPackage(bytes))
            XCTAssertThrowsError(try scene.checkedPackage(bytes.dropLast()))
            XCTAssertThrowsError(try scene.package(Data([1, 2, 3])))
        }
        XCTAssertThrowsError(try GlowBundle(bytes: Data(count: GlowBundle.limit + 1)))
        XCTAssertThrowsError(try GlowBundle(bytes: Data(#"{"v":1,"stars":"","garden":""}"#.utf8)))
        try GlowBundle.validate([])
        try GlowBundle.validate((0..<256).map { "word\($0)" })
        for invalid in [[" "], ["a "], ["a", "a"], ["a\nb"], ["Caps"], [String(repeating: "a", count: 49)]] {
            XCTAssertThrowsError(try GlowBundle.validate(invalid))
        }
    }

    func testBundledScenesNeedCapabilityButNotTheFirstDownload() async throws {
        let root = try self.scratch()
        let cache = GlowCache(directory: root)
        let owner = GlowOwner(id: UUID(), identity: "here")
        let unsupported = try await cache.cached(for: owner)
        XCTAssertNil(unsupported)
        _ = try await cache.admit(owner, supported: true, now: Date())
        let first = try await cache.cached(for: owner)
        XCTAssertEqual(first?.words, [])
        let restarted = GlowCache(directory: root)
        let offline = try await restarted.cached(for: owner)
        XCTAssertEqual(offline?.words, [])
        let response: [String: Any] = [
            "v": 1, "words": ["marigold"],
            "stars": try GlowScene.stars.bundledBytes().base64EncodedString(),
            "garden": try GlowScene.garden.bundledBytes().base64EncodedString(),
        ]
        _ = try await cache.install(JSONSerialization.data(withJSONObject: response), for: owner)
        let refreshed = try await cache.cached(for: owner)
        XCTAssertEqual(refreshed?.words, ["marigold"])
        _ = try await cache.admit(owner, supported: false, now: Date())
        let withdrawn = try await cache.cached(for: owner)
        XCTAssertNil(withdrawn)
    }

    func testDailyAdmissionPersistsAcrossRestartsAndFailures() async throws {
        let root = try self.scratch()
        let cache = GlowCache(directory: root)
        let owner = GlowOwner(id: UUID(), identity: "here")
        let now = Date(timeIntervalSince1970: 10)
        async let one = cache.admit(owner, supported: true, now: now)
        async let two = cache.admit(owner, supported: true, now: now)
        let outcomes = try await [one, two]
        XCTAssertEqual(outcomes.filter { $0 }.count, 1)
        let restarted = GlowCache(directory: root)
        let early = try await restarted.admit(owner, supported: true, now: now.addingTimeInterval(59))
        XCTAssertFalse(early)
        let due = try await restarted.admit(owner, supported: true, now: now.addingTimeInterval(60))
        XCTAssertTrue(due)
        XCTAssertFalse(GlowCache.due(lastSuccess: now, attempted: now, now: now.addingTimeInterval(86399)))
        XCTAssertTrue(GlowCache.due(lastSuccess: now, attempted: now, now: now.addingTimeInterval(86400)))
        let next = try await restarted.admit(GlowOwner(id: UUID(), identity: "here"), supported: true, now: now)
        XCTAssertTrue(next)
        try await restarted.clear()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testWindowsIncludeBoundarySecondsAndSurviveRestart() throws {
        let root = try self.scratch()
        let hold = GlowIsolation(root: root)
        let reader = GlowIsolation(root: root)
        let start = Date(timeIntervalSince1970: 1000.5)
        let fd = try hold.begin(now: start)
        XCTAssertThrowsError(try reader.begin(now: start))
        XCTAssertTrue(try reader.excludes(start.addingTimeInterval(10)))
        try hold.end(fd, now: start.addingTimeInterval(15))
        XCTAssertTrue(try reader.excludes(start.addingTimeInterval(-0.4)))
        XCTAssertTrue(try reader.excludes(start.addingTimeInterval(15.4)))
        XCTAssertFalse(try reader.excludes(start.addingTimeInterval(-1)))
        XCTAssertFalse(try reader.excludes(start.addingTimeInterval(16)))
        let abandoned = try hold.begin(now: start.addingTimeInterval(30))
        close(abandoned)
        XCTAssertTrue(try reader.excludes(start.addingTimeInterval(32), now: start.addingTimeInterval(35)))
        XCTAssertFalse(try reader.excludes(start.addingTimeInterval(36)))
    }

    func testFailedBroadcastBaselineCanBeRetriedAfterRepair() throws {
        let root = try self.scratch()
        let isolation = GlowIsolation(root: root)
        let obstruction = root.appendingPathComponent("GlowIsolation")
        try Data([1]).write(to: obstruction)
        XCTAssertThrowsError(try isolation.baseline())
        try FileManager.default.removeItem(at: obstruction)
        XCTAssertEqual(try isolation.baseline().firstWindow, 0)
    }

    func testDelayedSamplesAndClockChange() throws {
        let reader = try GlowIsolation(root: self.scratch())
        let start = Date(timeIntervalSince1970: 5000)
        let fd = try reader.begin(now: start, host: 20)
        try reader.end(fd, now: start.addingTimeInterval(-100), host: 30)
        XCTAssertTrue(try reader.excludes(start.addingTimeInterval(7)))
        XCTAssertTrue(try reader.excludes(start.addingTimeInterval(-105)))
        XCTAssertTrue(try reader.excludes(.distantPast, sample: 24 ... 25))
        XCTAssertTrue(try reader.excludes(start.addingTimeInterval(104), sample: 24 ... 25))
        let restarted = try reader.baseline()
        XCTAssertFalse(try reader.excludes(start.addingTimeInterval(104), sample: 24 ... 25,
                                           firstWindow: restarted.firstWindow))
        let second = try reader.begin(now: start.addingTimeInterval(600))
        XCTAssertEqual(try reader.baseline().firstWindow, restarted.firstWindow)
        let backward = start.addingTimeInterval(-900)
        XCTAssertTrue(try reader.excludes(backward, now: backward))
        try reader.clockChanged(now: backward)
        try reader.end(second, now: start.addingTimeInterval(605))
        XCTAssertTrue(try reader.excludes(backward))
        XCTAssertTrue(try reader.excludes(.distantPast, until: .distantFuture))
        XCTAssertFalse(try reader.excludes(.distantPast, sample: 32 ... 33))
    }

    func testSampleExclusionReasonsAndFuturePTSTolerance() throws {
        let root = try self.scratch()
        let isolation = GlowIsolation(root: root)
        let now = Date(timeIntervalSince1970: 10_000)
        let baseline = GlowIsolation.Broadcast(firstWindow: 0, started: 100.0)
        let hostTime = 105.0

        func makeVideo(ptsSeconds: Double) throws -> CMSampleBuffer {
            var image: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &image), kCVReturnSuccess)
            let frame = try XCTUnwrap(image)
            let format = try CMVideoFormatDescription(imageBuffer: frame)
            let pts = ptsSeconds.isFinite ? CMTime(seconds: ptsSeconds, preferredTimescale: 1_000_000) : .invalid
            let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            return try CMSampleBuffer(imageBuffer: frame, formatDescription: format, sampleTiming: timing)
        }

        // Valid sample up to 0.25s ahead of hostTime is accepted.
        let atTolerance = try makeVideo(ptsSeconds: hostTime + 0.25)
        XCTAssertNil(GlowIsolation.sampleExclusion(atTolerance, baseline: baseline, hostTime: hostTime, now: now, rootURL: { root }))

        // Beyond 0.25s ahead is rejected as .futurePTS.
        let beyondTolerance = try makeVideo(ptsSeconds: hostTime + 0.30)
        XCTAssertEqual(GlowIsolation.sampleExclusion(beyondTolerance, baseline: baseline, hostTime: hostTime, now: now, rootURL: { root }), .futurePTS)

        // Before baseline.started is rejected as .preStart.
        let preStart = try makeVideo(ptsSeconds: 99.9)
        XCTAssertEqual(GlowIsolation.sampleExclusion(preStart, baseline: baseline, hostTime: hostTime, now: now, rootURL: { root }), .preStart)

        // Nil baseline is rejected as .noBaseline.
        let normal = try makeVideo(ptsSeconds: hostTime)
        XCTAssertEqual(GlowIsolation.sampleExclusion(normal, baseline: nil, hostTime: hostTime, now: now, rootURL: { root }), .noBaseline)

        // Open Glow window returns .activeOrPastGlow.
        let fd = try isolation.begin(now: now, host: hostTime)
        XCTAssertEqual(GlowIsolation.sampleExclusion(normal, baseline: baseline, hostTime: hostTime, now: now, rootURL: { root }), .activeOrPastGlow)
        // Closed overlapping Glow window also returns .activeOrPastGlow.
        try isolation.end(fd, now: now, host: hostTime)
        XCTAssertEqual(GlowIsolation.sampleExclusion(normal, baseline: baseline, hostTime: hostTime + 2, now: now.addingTimeInterval(2), rootURL: { root }), .activeOrPastGlow)

        // Corrupt windows plist with no held lease fails closed with .error.
        let corruptRoot = try self.scratch()
        let glowDir = corruptRoot.appendingPathComponent("GlowIsolation", isDirectory: true)
        try FileManager.default.createDirectory(at: glowDir, withIntermediateDirectories: true)
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: glowDir.appendingPathComponent("windows"))
        XCTAssertEqual(GlowIsolation.sampleExclusion(normal, baseline: baseline, hostTime: hostTime, now: now, rootURL: { corruptRoot }), .error)
    }

    @MainActor
    func testFirstOpenAndCameraChoice() {
        XCTAssertEqual(GlowPreferences().cameras, .front)
        XCTAssertEqual(PillCameras.front.tapping(topHalf: true, supportsDual: true), .frontAboveRear)
        XCTAssertEqual(PillCameras.front.tapping(topHalf: true, supportsDual: false), .rear)
        XCTAssertEqual(PillCameras.frontAboveRear.tapping(topHalf: false, supportsDual: true), .rear)
    }

    @MainActor
    func testCameraPreferenceWritesAndFailures() throws {
        let file = try self.scratch().appendingPathComponent("controls")
        var preferences = GlowPreferences.load(from: file)
        XCTAssertFalse(preferences.bubbleMuted)
        preferences.bubbleMuted = true
        XCTAssertTrue(preferences.save(to: file))
        preferences.bubbleMuted = false
        XCTAssertFalse(preferences.save(to: file.appendingPathComponent("blocked")))
        XCTAssertTrue(GlowPreferences.load(from: file).bubbleMuted)
        try Data([1]).write(to: file)
        XCTAssertTrue(GlowPreferences.load(from: file).bubbleMuted)
    }

    func testStorageFailureSelection() {
        XCTAssertEqual(GlowCapture.saveNotice(POSIXError(.ENOSPC)), AppStrings.ios_glow_state_savefailed_storagefull())
        XCTAssertEqual(GlowCapture.saveNotice(CocoaError(.fileWriteNoPermission)), AppStrings.ios_glow_state_savefailed_generic())
    }

    func testVoiceBoundaries() {
        XCTAssertEqual(GlowCapture.eligibleFrames(count: 16000, start: 2, opened: 2, through: 2.5), 8000)
        XCTAssertEqual(GlowCapture.eligibleFrames(count: 16000, start: 2, opened: 2.1, through: 3), 0)
        XCTAssertEqual(GlowCapture.eligibleFrames(count: 16000, start: 3, opened: 2, through: 3), 0)
        XCTAssertEqual(GlowCapture.eligibleFrames(count: 16000, start: 3, opened: 2, through: 6), 16000)
    }

    func testMissingAndMalformedCapabilitiesAreDifferent() {
        XCTAssertEqual(GlowOwner.capabilities([:]), [])
        XCTAssertEqual(GlowOwner.capabilities(["capabilities": []]), [])
        XCTAssertEqual(GlowOwner.capabilities(["capabilities": ["glow"]]), ["glow"])
        XCTAssertNil(GlowOwner.capabilities(["capabilities": ["glow", 3] as [Any]]))
        XCTAssertNil(GlowOwner.capabilities(["capabilities": NSNull()]))
    }

    func testEmptyAndAccidental() {
        XCTAssertFalse(GlowWire.allows(duration: 2999, media: true, text: ""))
        XCTAssertTrue(GlowWire.allows(duration: 3000, media: true, text: ""))
        XCTAssertFalse(GlowWire.allows(duration: 360000, media: false, text: ""))
        XCTAssertTrue(GlowWire.allows(duration: 0, media: false, text: "x"))
    }

    func testDeviceClockOverlapAndChangedGeneration() throws {
        let root = try self.scratch()
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString)
        var draft = try GlowDraft(id: id, opened: Date(), root: root)
        let a = Data(repeating: 1, count: 3200)
        let b = Data(repeating: 2, count: 3200)
        try draft.voice(a, atFrame: 0, source: 0..<4800, sampleRate: 48_000)
        try draft.voice(b, atFrame: 1585, source: 4752..<9552, sampleRate: 48_000)
        try draft.voice(b, atFrame: 1600, source: 4752..<9552, sampleRate: 48_000)
        try draft.voice(a, atFrame: 3184, generation: 1, source: 9552..<14352, sampleRate: 48_000)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("mic-0")), a + b.dropFirst(32))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("mic-1")), a)
    }

    func testRecoverSampleBoundaryAndLegacyDraft() throws {
        for count in [47_999, 48_000] {
            let root = try self.scratch()
            let id = UUID()
            var draft = try GlowDraft(id: id, opened: Date(), root: root)
            try draft.voice(Data(count: count * 2), atFrame: 0)
            let recovered = try GlowDraft(recovering: root.appendingPathComponent(id.uuidString))
            XCTAssertEqual(try !recovered.freeze().isEmpty, count == 48_000)
        }
        let root = try self.scratch()
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString)
        var draft = try GlowDraft(id: id, opened: Date(), root: root)
        try draft.close(at: 3000)
        let legacy = try XCTUnwrap(Data(base64Encoded: "UklGRiYAAABXQVZFZm10IBAAAAABAAEAgD4AAAB9AAACABAAZGF0YQIAAAD+/w=="))
        try legacy.write(to: folder.appendingPathComponent("0-voice"))
        let recovered = try GlowDraft(recovering: folder)
        let (_, files) = try XCTUnwrap(recovered.freeze().first)
        struct Part: Decodable { let items: [GlowWire.Item] }
        let bytes = try Data(contentsOf: XCTUnwrap(files["part-0.json"]))
        XCTAssertEqual(try JSONDecoder().decode(Part.self, from: bytes).items.first?.data, legacy)
    }

    func testDeviceClockIgnoresJitterAndIdentifiesShortRestart() throws {
        let root = try self.scratch()
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString)
        var draft = try GlowDraft(id: id, opened: Date(), root: root)
        var expected = Data()
        for (i, frame) in [0, 1601, 3200, 4780].enumerated() {
            let block = Data(repeating: UInt8(i + 1), count: 3200)
            let position = Int64(i * 4800)
            try draft.voice(block, atFrame: frame, source: position..<(position + 4800))
            expected.append(block)
        }
        try draft.voice(Data([5, 6]), atFrame: 6400, source: 19203..<19206)
        try draft.close(at: 3000)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("mic-0")), expected)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("mic-1")), Data([5, 6]))
        let recovered = try GlowDraft(recovering: folder)
        let (_, files) = try XCTUnwrap(recovered.freeze().first)
        let bytes = try Data(contentsOf: XCTUnwrap(files["part-0.json"]))
        struct Part: Decodable { let items: [GlowWire.Item] }
        let items = try JSONDecoder().decode(Part.self, from: bytes).items
        XCTAssertEqual(items.map { Data($0.data.suffix(8)) }, [Data(count: 8), Data(count: 8)])
    }

    func testRolloverResumesOnlyUnsentWindows() throws {
        let root = try self.scratch()
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString)
        var draft = try GlowDraft(id: id, opened: Date(timeIntervalSince1970: 0), root: root, zone: TimeZone(secondsFromGMT: -25200)!)
        let pcm = Data(repeating: 7, count: 64_000)
        try draft.voice(pcm, atFrame: 299_000 * 16)
        try draft.frame(Data([1]), lens: .front, at: 299_999)
        try draft.frame(Data([2]), lens: .front, at: 300_000)
        try draft.edit(text: "draft", typing: true, at: 501_000)
        try draft.edit(text: "final", typing: true, at: 600_000)
        try draft.close(at: 601_000)
        let sends = try GlowDraft(recovering: folder).freeze()
        XCTAssertEqual(Set(sends.map { $0.0.itemID }).count, 3)
        struct Part: Decodable { let items: [GlowWire.Item] }
        var speech = Data()
        var words = [String]()
        for (i, send) in sends.enumerated() {
            XCTAssertEqual(send.0.glowSession, id)
            let finish = try Data(contentsOf: XCTUnwrap(send.1["finish.json"]))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: finish) as? [String: Any])
            XCTAssertEqual(json["duration_ms"] as? Int, [300000, 297000, 4000][i])
            XCTAssertEqual(json["opened_at"] as? String, "1969-12-31T17:" + ["00:00","05:00","09:57"][i] + ".000-07:00")
            let part = try Data(contentsOf: XCTUnwrap(send.1["part-0.json"]))
            for item in try JSONDecoder().decode(Part.self, from: part).items {
                switch item.kind {
                case .voice:
                    XCTAssertEqual(item.at_ms, i == 0 ? 299000 : 0)
                    speech.append(item.data.dropFirst(44).dropLast(28))
                case .front: XCTAssertEqual(item.at_ms, i == 0 ? 299999 : 0)
                case .writing: words.append(try JSONDecoder().decode(GlowWire.Writing.self, from: item.data).text)
                case .rear, .notes: XCTFail()
                }
            }
        }
        XCTAssertEqual(speech, pcm)
        XCTAssertEqual(words, ["", "final"])
        let spool = TransferSpool(rootURL: root.appendingPathComponent("Transfers", isDirectory: true))
        _ = try spool.initialize()
        let (manifest, files) = sends[0]
        let staged = try spool.stage(manifest: manifest, payloadFileURLs: files)
        // Model an interrupted copy, then restart both producer and spool.
        let finish = staged.item.directoryURL.appendingPathComponent("finish.json")
        try FileManager.default.moveItem(at: finish, to: finish.appendingPathExtension("partial"))
        try Data([123]).write(to: finish.appendingPathExtension("partial"))
        _ = try spool.initialize()
        let resumed = try GlowDraft(recovering: folder).freeze()
        XCTAssertEqual(resumed.map { $0.0 }, sends.map { $0.0 })
        _ = try spool.stage(manifest: manifest, payloadFileURLs: files)
        _ = try spool.commitStagedItem(itemID: manifest.itemID)
        XCTAssertEqual(try spool.verifyOwnership(expectedManifest: manifest, expectedPayloadSourceURLs: files), .ownedInQueued)
        try GlowDraft.retire(sends[0].0.itemID, session: id, root: root)
        let recovered = try GlowDraft(recovering: folder).freeze()
        XCTAssertEqual(recovered.map { $0.0 }, sends.dropFirst().map { $0.0 })
    }

    @MainActor
    func testUpgradeAfterOriginalFilesMovedToSpool() async throws {
        let root = try self.scratch()
        let id = UUID(uuidString: "12345678-1234-4123-8123-123456789abc")!
        let opened = Date(timeIntervalSince1970: 0)
        var draft = try GlowDraft(id: id, opened: opened, root: root, zone: TimeZone(secondsFromGMT: 0)!)
        try draft.frame(Data([1]), lens: .front, at: 1000)
        try draft.frame(Data([2]), lens: .front, at: 301000)
        try draft.close(at: 325000)
        let spool = TransferSpool(rootURL: root.appendingPathComponent("Transfers", isDirectory: true))
        _ = try spool.initialize()
        // Pre-rotation v1 bytes, independent of the current serializer. At
        // this crash point the producer no longer has either payload file.
        let bytes = [
            "part-0.json": Data(#"{"id":"12345678-1234-4123-8123-123456789abc","index":0,"items":[{"at_ms":1000,"data":"AQ==","kind":"front"},{"at_ms":301000,"data":"Ag==","kind":"front"}],"source":"glow","v":1}"#.utf8),
            "finish.json": Data(#"{"duration_ms":325000,"id":"12345678-1234-4123-8123-123456789abc","opened_at":"1970-01-01T00:00:00.000+00:00","owner":true,"parts":1,"parts_sha256":"31e9fe3699da42a5f9e1264e62bb810b87af7abcb66bd9684adb26a2287e75d2","source":"glow","v":1}"#.utf8)
        ]
        let parts = ["part-0.json", "finish.json"].map { name in
            let data = bytes[name]!
            return TransferPayloadPartDescriptor(
                partID: name, kind: .file, relativePath: name, filename: name, contentType: "application/json",
                byteCount: data.count, contentHash: GlowWire.digest(data)
            )
        }
        let prior = TransferManifest(
            itemID: id, source: "glow", createdAt: opened,
            priority: TransferPriorityInputs(sourceKey: "glow"), payloadParts: parts,
            endpoint: TransferEndpointDescriptor(destinationKind: .glow, path: GlowWire.root)
        )
        _ = try spool.stage(manifest: prior, payloads: bytes)
        _ = try spool.commitStagedItem(itemID: id)
        let engine = TransferEngine(
            spool: spool, transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.unavailable("held"))
        )
        let recovered = try GlowDraft(recovering: root.appendingPathComponent(id.uuidString))
        let sends = try recovered.freeze(spool: spool)
        XCTAssertEqual(sends.map { $0.0.itemID }, [id])
        try await engine.initialize()
        let outcome = try await engine.enqueueIfAbsent(manifest: sends[0].0, payloadFileURLs: sends[0].1)
        XCTAssertEqual(outcome, .alreadyPresent)
        XCTAssertEqual(try spool.initialize().queued.map { $0.manifest.itemID }, [id])
        for (name, expected) in bytes {
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(sends[0].1[name])), expected)
        }
    }

    /// An earlier version queued a long glow whole, under its own id. Removed, it doesn't come back in pieces.
    @MainActor
    func testALongGlowRemovedWholeIsNotSentAgainInWindows() async throws {
        for removed in [true, false] {
            let root = try self.scratch()
            let id = UUID()
            var draft = try GlowDraft(id: id, opened: Date(timeIntervalSince1970: 0), root: root, zone: TimeZone(secondsFromGMT: 0)!)
            try draft.frame(Data([1]), lens: .front, at: 1000)
            try draft.frame(Data([2]), lens: .front, at: 301000)
            try draft.close(at: 325000)
            let engine = TransferEngine(
                spool: TransferSpool(rootURL: root.appendingPathComponent("Transfers", isDirectory: true)),
                transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
                endpointResolver: TransferEndpointResolverStub(.unavailable("held"))
            )
            try await engine.initialize()
            if removed {
                let recorded = await engine.removeForOwner(itemID: id)
                XCTAssertTrue(recorded)
            }
            let spool = await engine.spool
            let sends = try GlowDraft(recovering: root.appendingPathComponent(id.uuidString)).freeze(spool: spool)
            for (manifest, files) in sends {
                _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
            }
            let queued = await engine.itemSnapshots(sourceKey: "glow").count
            XCTAssertEqual(queued, removed ? 0 : 2)
        }
    }

    func testOnlyLastWritingWindowKeepsOriginalID() throws {
        let id = UUID()
        var draft = try GlowDraft(id: id, opened: Date(), root: self.scratch())
        try draft.edit(text: "final", typing: true, at: 0)
        try draft.close(at: 325_000)
        let sends = try draft.freeze()
        XCTAssertEqual(sends.map { $0.0.itemID }, [id])
        XCTAssertNil(sends.first?.0.glowSession)
        XCTAssertEqual(try draft.freeze().map { $0.0 }, sends.map { $0.0 })
        let finish = try Data(contentsOf: XCTUnwrap(sends[0].1["finish.json"]))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: finish) as? [String: Any])
        XCTAssertEqual(json["duration_ms"] as? Int, 25000)
    }

    @MainActor
    func testGlowWindowTransferHeaders() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }
        let root = try self.scratch()
        let id = UUID()
        let finished = OSAllocatedUnfairLock(initialState: Set<String>())
        let dropped = OSAllocatedUnfairLock(initialState: [String: Data]())
        TransferURLProtocol.handler = { request, body in
            let part = try JSONSerialization.jsonObject(with: body) as! [String: Any]
            let child = part["id"] as! String
            var result: [String: Any] = ["id": child, "sha256": GlowWire.digest(body)]
            if let index = part["index"] {
                XCTAssertNil(request.value(forHTTPHeaderField: "X-Solstone-Glow-Session"))
                result["index"] = index
            } else if request.value(forHTTPHeaderField: "X-Solstone-Glow-Session") == id.uuidString.lowercased() {
                let lost = dropped.withLock { prior in
                    if prior.isEmpty { prior[child] = body; return true }
                    if let bytes = prior[child] { XCTAssertEqual(bytes, body) }
                    return false
                }
                if lost { throw URLError(.networkConnectionLost) }
                _ = finished.withLock { $0.insert(child) }
            }
            return (transferTestResponse(for: request, statusCode: 201), try JSONSerialization.data(withJSONObject: result))
        }
        let mirror = TransferStatusMirror()
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7071")!,
            port: 7071,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "test")
        )
        func makeEngine() -> TransferEngine {
            TransferEngine(
                spool: TransferSpool(rootURL: root.appendingPathComponent("Transfers", isDirectory: true)),
                transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
                endpointResolver: TransferEndpointResolverStub(.available(endpoint)),
                statusMirror: mirror,
                maxConcurrent: 1,
                glowCapability: { $0 == 7071 }
            )
        }
        let engine = makeEngine()
        try await engine.start()
        var draft = try GlowDraft(id: id, opened: Date(), root: root)
        try draft.frame(Data([1]), lens: .front, at: 299_999)
        try draft.frame(Data([2]), lens: .front, at: 300_000)
        try draft.close(at: 305_000)
        for (manifest, files) in try draft.freeze() {
            _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
        }
        try await transferTestWaitFor("lose first finish receipt") { dropped.withLock { !$0.isEmpty } }
        await engine.pause()
        let restarted = makeEngine()
        try await restarted.start()
        try await transferTestWaitFor("both window finishes carry the original session", timeout: .seconds(15)) {
            finished.withLock { $0.count == 2 }
        }
    }

    func testRecoverContinuousVoice() throws {
        let root = try self.scratch()
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString)
        var draft = try GlowDraft(id: id, opened: Date(), root: root)
        for i in 0..<120 {
            try draft.voice(Data(repeating: UInt8(i), count: 32_000), atFrame: i * 16_000)
        }
        try draft.voice(Data([254, 255]), atFrame: 1_920_000)
        let handle = try FileHandle(forWritingTo: folder.appendingPathComponent("mic-0"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([99]))
        try handle.close()
        let recovered = try GlowDraft(recovering: folder)
        let (_, files) = try XCTUnwrap(recovered.freeze().first)
        struct Part: Decodable { let items: [GlowWire.Item] }
        let items = try ["part-0.json", "part-1.json"].flatMap { key in
            let bytes = try Data(contentsOf: XCTUnwrap(files[key]))
            return try JSONDecoder().decode(Part.self, from: bytes).items
        }
        XCTAssertEqual(items.compactMap(\.at_ms), [0, 60_000, 120_000])
        XCTAssertEqual(items.map { $0.data.count }, [1_920_072, 1_920_072, 74])
        XCTAssertEqual(items[1].data[44], 60)
        for (i, item) in items.enumerated() {
            var offset = UInt64(i * 960_000).littleEndian
            XCTAssertEqual(Data(item.data.suffix(8)), withUnsafeBytes(of: &offset) { Data($0) })
        }
        let original = try files.mapValues { try Data(contentsOf: $0) }
        let (_, retry) = try XCTUnwrap(recovered.freeze().first)
        XCTAssertEqual(try retry.mapValues { try Data(contentsOf: $0) }, original)
        XCTAssertEqual(try GlowWire.wav(pcm: Data([254, 255]), offset: 960_000).base64EncodedString(),
                       "UklGRkIAAABXQVZFZm10IBAAAAABAAEAgD4AAAB9AAACABAAZGF0YQIAAAD+/0xJU1QUAAAAZ2x3MXNhbXAIAAAAAKYOAAAAAAA=")
        try Data().write(to: folder.appendingPathComponent("mic-0"))
        XCTAssertThrowsError(try recovered.freeze().first)
    }

    func testOverlappingVoiceSurvivesInterruptionAndModeChanges() throws {
        let root = try self.scratch()
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString)
        var draft = try GlowDraft(id: id, opened: Date(), root: root)
        let a = Data(repeating: 1, count: 3200)
        let b = Data(repeating: 2, count: 32) + Data(repeating: 3, count: 3168)
        let c = Data(repeating: 4, count: 3200)
        try draft.voice(a, atFrame: 0)
        try draft.voice(b, atFrame: 99 * 16)
        try draft.voice(b, atFrame: 99 * 16)
        try draft.voice(c, atFrame: 199 * 16)
        try draft.edit(text: "kept", typing: true, at: 300)
        try draft.voice(a, atFrame: 300 * 16)
        try draft.edit(text: "kept", typing: false, at: 400)
        try draft.voice(a, atFrame: 300 * 16) // stale after typing
        try draft.voice(b, atFrame: 350 * 16) // only the last 50 ms are new
        try draft.voice(c, atFrame: 500 * 16)
        try draft.voice(Data(repeating: 5, count: 32), atFrame: 600 * 16 - 8)
        func recoveredVoice() throws -> [GlowWire.Item] {
            let recovered = try GlowDraft(recovering: folder)
            let (_, files) = try XCTUnwrap(recovered.freeze().first)
            let part = try Data(contentsOf: XCTUnwrap(files["part-0.json"]))
            struct Part: Decodable { let items: [GlowWire.Item] }
            return try JSONDecoder().decode(Part.self, from: part).items.filter { $0.kind == .voice }
        }
        let tail = Data(repeating: 5, count: 16)
        let interrupted = try recoveredVoice()
        XCTAssertEqual(interrupted.compactMap(\.at_ms), [0, 400, 500])
        XCTAssertEqual(interrupted.map { Data($0.data.dropFirst(44).dropLast(28)) },
                       [a + b.dropFirst(32) + c, Data(b.dropFirst(1600)), c + tail])
        try draft.voice(a, atFrame: 600 * 16)
        try draft.close(at: 3000)
        let recovered = try recoveredVoice()
        XCTAssertEqual(recovered.count, 3)
        XCTAssertEqual(recovered.last?.data, try GlowWire.wav(pcm: c + tail + a.dropFirst(16)))
        XCTAssertEqual(GlowCapture.admittedFrames(generation: 1, current: nil, count: 1600, start: 1, through: 2), 0)
        XCTAssertEqual(GlowCapture.admittedFrames(generation: 1, current: 3, count: 1600, start: 1, through: 4), 0)
        XCTAssertEqual(GlowCapture.admittedFrames(generation: 3, current: 3, count: 1600, start: 3, through: 4), 1600)
    }

    func testRecoveryKeepsOnlyCurrentTextAndEachVisibleLensOncePerBin() throws {
        let root = try self.scratch()
        let id = UUID()
        var draft = try GlowDraft(id: id, opened: Date(timeIntervalSince1970: 0), root: root, zone: .gmt)
        try draft.voice(Data(repeating: 0, count: 32000), atFrame: 0)
        try draft.edit(text: "erased", typing: true, at: 1000)
        try draft.voice(Data(repeating: 1, count: 32000), atFrame: 16000)
        try draft.frame(Data([1]), lens: .front, at: 1010)
        try draft.frame(Data([2]), lens: .front, at: 1011)
        try draft.frame(Data([3]), lens: .rear, at: 1010)
        try draft.edit(text: "kept", typing: true, at: 1200)
        let folder = root.appendingPathComponent(id.uuidString)
        let recovered = try GlowDraft(recovering: folder)
        let (manifest, files) = try XCTUnwrap(recovered.freeze().first)
        XCTAssertEqual(manifest.itemID, id)
        let part = try Data(contentsOf: XCTUnwrap(files["part-0.json"]))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: part) as? [String: Any])
        let items = try XCTUnwrap(json["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["kind"] as? String }, ["voice", "front", "rear", "writing"])
        let record = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(items.last?["data"] as? String)))
        let writing = try JSONDecoder().decode(GlowWire.Writing.self, from: record)
        XCTAssertEqual(writing.text, "kept")
        XCTAssertEqual(writing.typing_ms, [[1000, 1200]])
        let finish = try Data(contentsOf: XCTUnwrap(files["finish.json"]))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: finish) as? [String: Any])
        XCTAssertEqual(fields["opened_at"] as? String, "1970-01-01T00:00:00.000+00:00")
        XCTAssertEqual(fields["parts_sha256"] as? String, GlowWire.digest(Data(SHA256.hash(data: part))))
        let stale = UUID()
        try draft.invalidate(stale)
        try draft.invalidate(UUID())
        try draft.edit(text: "removed", typing: true, at: 3400, version: stale)
        let interrupted = try GlowDraft(recovering: folder)
        let (_, retained) = try XCTUnwrap(interrupted.freeze().first)
        let after = try Data(contentsOf: XCTUnwrap(retained["part-0.json"]))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: after) as? [String: Any])
        let fieldsAfter = try XCTUnwrap(envelope["items"] as? [[String: Any]])
        let raw = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(fieldsAfter.last?["data"] as? String)))
        XCTAssertEqual(try JSONDecoder().decode(GlowWire.Writing.self, from: raw).text, "")
        XCTAssertEqual(fieldsAfter.count, 4)
        try GlowDraft.retire(id, root: root)
        try GlowDraft.retire(id, root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    // Handing a glow to the queue and sending it both take its draft away, often at the same moment.
    func testRetiringOneGlowFromSeveralPlacesAtOnceSucceedsEverywhere() throws {
        let root = try self.scratch()
        for round in 0..<20 {
            let id = UUID()
            let session = round.isMultiple(of: 2) ? nil : UUID()
            let parent = session.map { root.appendingPathComponent($0.uuidString).appendingPathComponent("packed") } ?? root
            let folder = parent.appendingPathComponent(id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in 0..<50 { try Data().write(to: folder.appendingPathComponent("\(file)")) }
            let failures = OSAllocatedUnfairLock(initialState: [String]())
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                do { try GlowDraft.retire(id, session: session, root: root) }
                catch { failures.withLock { $0.append(String(describing: error)) } }
            }
            XCTAssertEqual(failures.withLock { $0 }, [], session == nil ? "a whole glow" : "a part of a split glow")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @MainActor
    func testRecoveryReportsASaveFailureOnlyWhileTheDraftIsStillHere() async throws {
        let root = try self.scratch()
        let draftRoot = root.appendingPathComponent("drafts", isDirectory: true)
        let sent = UUID(), stuck = UUID()
        let storageFails = OSAllocatedUnfairLock(initialState: true)
        let mirror = TransferStatusMirror()
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: root.appendingPathComponent("spool", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline")),
            statusMirror: mirror
        )
        let session = GlowSession(
            engine: engine,
            mirror: mirror,
            draftRoot: draftRoot,
            isEnabled: { true },
            enqueueDraft: { url, engine in
                if url.lastPathComponent == sent.uuidString {
                    // The queue already has this one, and sending it takes the draft away mid-read.
                    try GlowDraft.retire(sent, root: draftRoot)
                    _ = try GlowDraft(recovering: url)
                } else if storageFails.withLock({ $0 }) {
                    throw CocoaError(.fileWriteNoPermission)
                } else {
                    for (manifest, files) in try GlowDraft(recovering: url).freeze() {
                        _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
                    }
                    try GlowDraft.retire(stuck, root: draftRoot)
                }
            }
        )
        func keep(_ id: UUID) throws {
            var draft = try GlowDraft(id: id, opened: Date(timeIntervalSince1970: 100), root: draftRoot, zone: .gmt)
            try draft.edit(text: "synthetic", typing: true, at: 1200)
            try draft.close(at: 1700)
        }

        try keep(sent)
        await session.recoverAndWait()
        XCTAssertNil(session.issue, "a glow on its way to the journal is not a save failure")

        try keep(stuck)
        let folder = draftRoot.appendingPathComponent(stuck.uuidString)
        await session.recoverAndWait()
        XCTAssertEqual(session.issue, AppStrings.ios_glow_state_savefailed_generic())
        XCTAssertNoThrow(try GlowDraft(recovering: folder), "the owner's words are still here")

        session.issue = nil
        storageFails.withLock { $0 = false }
        await session.recoverAndWait()
        XCTAssertNil(session.issue)
        let queued = await engine.queuedItems
        XCTAssertEqual(Array(queued.keys), [stuck])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    // A request may only start once the draft is out of recovery's reach, so this failure can't be quiet.
    func testRetireFailsWhenTheDraftCannotBeMoved() throws {
        let root = try self.scratch()
        let id = UUID()
        _ = try GlowDraft(id: id, opened: Date(timeIntervalSince1970: 100), root: root, zone: .gmt)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        XCTAssertThrowsError(try GlowDraft.retire(id, root: root))
        XCTAssertNoThrow(try GlowDraft(recovering: root.appendingPathComponent(id.uuidString)))
    }

    func testLiteralSlashesAndLargeWritingRoundTrip() throws {
        let root = try self.scratch()
        var builder = GlowWire.Builder(id: UUID(), directory: root)
        try builder.append(GlowWire.Item(kind: .voice, at_ms: 0, data: GlowWire.wav(pcm: Data(repeating: 255, count: 1920000))))
        let text = String(repeating: "🪻a", count: 480000)
        try builder.append(GlowWire.Writing(typing_ms: [[60000, 60000]], text: text))
        let manifest = try builder.finish(opened: .distantPast, timestamp: "2026-01-01T00:00:00.000+00:00", duration: 60000)
        var encoded = Data()
        for entry in manifest.payloadParts.dropLast() {
            let data = try Data(contentsOf: XCTUnwrap(builder.files[entry.filename]))
            XCTAssertLessThanOrEqual(data.count, GlowWire.maxBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for item in try XCTUnwrap(object["items"] as? [[String: Any]]) where item["kind"] as? String == "writing" {
                encoded.append(try XCTUnwrap(Data(base64Encoded: XCTUnwrap(item["data"] as? String))))
            }
        }
        XCTAssertEqual(try JSONDecoder().decode(GlowWire.Writing.self, from: encoded).text, text)
    }

    func testReceiptMustMatchRequest() throws {
        let id = UUID()
        let digest = GlowWire.digest(Data([1]))
        let data = try GlowWire.encode(["id": id.uuidString.lowercased(), "sha256": digest])
        let result = TransferHTTPResult(statusCode: 201, data: data)
        XCTAssertTrue(GlowWire.received(result, id: id, index: nil, digest: digest))
        XCTAssertFalse(GlowWire.received(result, id: UUID(), index: nil, digest: digest))
        XCTAssertFalse(GlowWire.received(result, id: id, index: 0, digest: digest))
        XCTAssertFalse(GlowWire.received(result, id: id, index: nil, digest: ""))
        XCTAssertFalse(GlowWire.received(TransferHTTPResult(statusCode: 409, data: data), id: id, index: nil, digest: digest))
    }

    @MainActor
    func testGlowSessionRetryAndDiscardAttentionRecoverOrDropConflictedItems() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }

        let root = try self.scratch()
        let failAll = OSAllocatedUnfairLock(initialState: true)
        let refusal = OSAllocatedUnfairLock(initialState: Data("refused".utf8))
        let activeID = OSAllocatedUnfairLock(initialState: UUID())
        TransferURLProtocol.handler = { request, body in
            if failAll.withLock({ $0 }) {
                return (transferTestResponse(for: request, statusCode: 409), refusal.withLock { $0 })
            }
            let digest = GlowWire.digest(body)
            let id = activeID.withLock { $0 }
            var value: [String: Any] = ["id": id.uuidString.lowercased(), "sha256": digest]
            if request.url?.path == GlowWire.root + "/part" {
                value["index"] = 0
            }
            let receipt = (try? JSONSerialization.data(withJSONObject: value)) ?? Data()
            return (transferTestResponse(for: request, statusCode: 201), receipt)
        }

        let mirror = TransferStatusMirror()
        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7071")!,
            port: 7071,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "test")
        )
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: root.appendingPathComponent("Transfers", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.available(endpoint)),
            statusMirror: mirror,
            maxConcurrent: 1,
            glowCapability: { $0 == 7071 }
        )
        let session = GlowSession(engine: engine, mirror: mirror)
        try await engine.start()

        // 1. Enqueue a glow that gets 409 -> enters attention and sets session.needsAttention.
        let glowID = activeID.withLock { $0 }
        var draft1 = try GlowDraft(id: glowID, opened: Date(timeIntervalSince1970: 100), root: root.appendingPathComponent("Drafts", isDirectory: true), zone: .gmt)
        try draft1.edit(text: "hello glow", typing: true, at: 1200)
        try draft1.close(at: 1700)
        let (manifest1, files1) = try XCTUnwrap(draft1.freeze().first)
        _ = try await engine.enqueueIfAbsent(manifest: manifest1, payloadFileURLs: files1)

        try await transferTestWaitFor("glow enters attention on 409") {
            await MainActor.run { session.needsAttention }
        }

        XCTAssertTrue(session.canRetryAttention)

        // Retry after server accepts: clears needsAttention & issue.
        failAll.withLock { $0 = false }
        await session.retryAttention()
        try await transferTestWaitFor("glow delivers after retryAttention") {
            await MainActor.run { !session.needsAttention && session.waiting == 0 }
        }
        XCTAssertNil(session.issue)

        // 2. A glow_conflict is not offered a retry, stays on the device, and can be discarded.
        refusal.withLock { $0 = Data(#"{"error":"glow_conflict","reason_code":"glow_conflict"}"#.utf8) }
        failAll.withLock { $0 = true }
        let permanentID = UUID()
        activeID.withLock { $0 = permanentID }
        var draft2 = try GlowDraft(id: permanentID, opened: Date(timeIntervalSince1970: 200), root: root.appendingPathComponent("Drafts2", isDirectory: true), zone: .gmt)
        try draft2.edit(text: "permanent conflict", typing: true, at: 1200)
        try draft2.close(at: 1700)
        let (manifest2, files2) = try XCTUnwrap(draft2.freeze().first)
        _ = try await engine.enqueueIfAbsent(manifest: manifest2, payloadFileURLs: files2)

        try await transferTestWaitFor("second glow enters attention") {
            await MainActor.run { session.needsAttention }
        }
        XCTAssertFalse(session.canRetryAttention)
        failAll.withLock { $0 = false }
        await session.retryAttention()
        let held = await engine.itemSnapshots(sourceKey: "glow")
        XCTAssertEqual(held.map(\.state), [.attention])
        XCTAssertEqual(held.first?.manifest.attention?.journalReasonCode, TransferReasonCodes.glowConflict)

        // Another glow is refused while the owner reads the question. It was not part of the answer.
        let confirmed = await session.attentionIDs()
        XCTAssertEqual(confirmed, [permanentID])
        let laterID = UUID()
        failAll.withLock { $0 = true }
        activeID.withLock { $0 = laterID }
        var draft3 = try GlowDraft(id: laterID, opened: Date(timeIntervalSince1970: 300), root: root.appendingPathComponent("Drafts3", isDirectory: true), zone: .gmt)
        try draft3.edit(text: "refused later", typing: true, at: 1200)
        try draft3.close(at: 1700)
        let (manifest3, files3) = try XCTUnwrap(draft3.freeze().first)
        _ = try await engine.enqueueIfAbsent(manifest: manifest3, payloadFileURLs: files3)
        try await transferTestWaitFor("third glow enters attention") {
            await session.attentionIDs() == [permanentID, laterID]
        }
        await session.discardAttention(confirmed)
        let survivors = await session.attentionIDs()
        XCTAssertEqual(survivors, [laterID])
        await session.discardAttention(survivors)
        try await transferTestWaitFor("discardAttention clears glow attention") {
            await MainActor.run { !session.needsAttention && session.waiting == 0 }
        }
        XCTAssertNil(session.issue)
        await engine.pause()
    }

    @MainActor
    func testGlowDraftAndCaptureStartInTypingModeWithoutAudio() async throws {
        // 1. GlowDraft rejects voice frames while typing started at 0, then admits after switching to voice.
        let draftRoot = try self.scratch()
        var draft = try GlowDraft(id: UUID(), opened: Date(timeIntervalSince1970: 500), root: draftRoot, zone: .gmt)
        try draft.edit(text: "", typing: true, at: 0, version: nil)
        try draft.voice(Data(repeating: 1, count: 3200), atFrame: 0)
        try draft.edit(text: "typed first", typing: false, at: 500)
        try draft.voice(Data(repeating: 2, count: 3200), atFrame: 10_000)
        try draft.close(at: 800)
        let (_, files) = try XCTUnwrap(draft.freeze().first)
        let part = try Data(contentsOf: XCTUnwrap(files["part-0.json"]))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: part) as? [String: Any])
        let items = try XCTUnwrap(envelope["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["kind"] as? String }, ["voice", "writing"])
        XCTAssertEqual(items.first?["at_ms"] as? Int, 625)
        let writingRaw = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(items.last?["data"] as? String)))
        let writing = try JSONDecoder().decode(GlowWire.Writing.self, from: writingRaw)
        XCTAssertEqual(writing.text, "typed first")
        XCTAssertEqual(writing.typing_ms, [[0, 500]])

        // 2. GlowCapture started with typing: true never attempts audio start; negative control typing: false attempts once.
        let typingCapture = GlowCapture(
            rear: AVCaptureVideoPreviewLayer(),
            front: AVCaptureVideoPreviewLayer(),
            microphone: nil,
            draftRoot: try self.scratch(),
            level: { _ in }, available: { _, _, _ in }, audible: {}, unavailable: { _ in }, failure: { _ in }
        )
        await typingCapture.start(front: true, split: false, muted: true, typing: true)
        XCTAssertFalse(typingCapture.isVoiceOpen)
        XCTAssertFalse(typingCapture.hasAudioEngine)
        XCTAssertEqual(typingCapture.audioStartAttemptCount, 0)

        // Switching from typing to voice opens voice admission and attempts audio start once.
        await typingCapture.edit("", typing: false)
        XCTAssertTrue(typingCapture.isVoiceOpen)
        _ = try await typingCapture.finish()
        XCTAssertEqual(typingCapture.audioStartAttemptCount, 1)

        let voiceCapture = GlowCapture(
            rear: AVCaptureVideoPreviewLayer(),
            front: AVCaptureVideoPreviewLayer(),
            microphone: nil,
            draftRoot: try self.scratch(),
            level: { _ in }, available: { _, _, _ in }, audible: {}, unavailable: { _ in }, failure: { _ in }
        )
        await voiceCapture.start(front: true, split: false, muted: true, typing: false)
        XCTAssertTrue(voiceCapture.isVoiceOpen)
        _ = try await voiceCapture.finish()
        XCTAssertEqual(voiceCapture.audioStartAttemptCount, 1)
    }

    func testClosedLedgerStatCacheDecodesOnceAndMatchesUncachedOracle() throws {
        let root = try self.scratch()
        let glowDir = root.appendingPathComponent("GlowIsolation", isDirectory: true)
        try FileManager.default.createDirectory(at: glowDir, withIntermediateDirectories: true)

        let baseWall = 100_000.0
        let baseHost = 1_000.0
        let windows: [GlowIsolation.Window] = (0..<200).map { i in
            let start = Date(timeIntervalSince1970: baseWall + Double(i) * 100.0 + 0.5)
            let end = start.addingTimeInterval(15.0)
            let hostStart = baseHost + Double(i) * 100.0
            let hostEnd = hostStart + 15.0
            return GlowIsolation.Window(start: start, end: end, hostStart: hostStart, hostEnd: hostEnd)
        }
        try PropertyListEncoder().encode(windows).write(
            to: glowDir.appendingPathComponent("windows"),
            options: [.atomic]
        )

        func uncachedOracle(
            date: Date,
            until: Date? = nil,
            sample: ClosedRange<Double>? = nil,
            firstWindow: Int = 0
        ) -> Bool {
            guard firstWindow <= windows.count else { return true }
            return windows.dropFirst(firstWindow).contains { window in
                if let sample, let hostEnd = window.hostEnd, hostEnd >= window.hostStart,
                   sample.overlaps(window.hostStart ... hostEnd) { return true }
                let elapsed = max(0, (window.hostEnd ?? window.hostStart) - window.hostStart)
                let first = min(window.start, window.end?.addingTimeInterval(-elapsed) ?? window.start)
                let last = max(window.start.addingTimeInterval(elapsed), window.end ?? .distantFuture)
                return floor((until ?? date).timeIntervalSince1970) >= floor(first.timeIntervalSince1970)
                    && floor(date.timeIntervalSince1970) <= floor(last.timeIntervalSince1970)
            }
        }

        struct Query {
            let date: Date
            let until: Date?
            let sample: ClosedRange<Double>?
            let firstWindow: Int
        }

        var queries: [Query] = []
        // 10 queries strictly before all windows.
        for step in 1...10 {
            queries.append(Query(
                date: Date(timeIntervalSince1970: baseWall - Double(step) * 10.0),
                until: nil,
                sample: nil,
                firstWindow: 0
            ))
        }
        // 20 queries strictly inside windows across the full 200-window ledger.
        for index in stride(from: 0, to: 200, by: 10) {
            queries.append(Query(
                date: windows[index].start.addingTimeInterval(7.0),
                until: nil,
                sample: nil,
                firstWindow: 0
            ))
        }
        // 20 queries strictly in gaps between windows and after the final window.
        for index in stride(from: 0, to: 200, by: 10) {
            queries.append(Query(
                date: windows[index].start.addingTimeInterval(50.0),
                until: nil,
                sample: nil,
                firstWindow: 0
            ))
        }
        // 16 sub-second floor boundary queries on representative windows.
        for index in [0, 66, 133, 199] {
            let window = windows[index]
            let end = try XCTUnwrap(window.end)
            queries.append(Query(date: window.start.addingTimeInterval(-0.4), until: nil, sample: nil, firstWindow: 0))
            queries.append(Query(date: window.start.addingTimeInterval(-0.6), until: nil, sample: nil, firstWindow: 0))
            queries.append(Query(date: end.addingTimeInterval(0.4), until: nil, sample: nil, firstWindow: 0))
            queries.append(Query(date: end.addingTimeInterval(0.6), until: nil, sample: nil, firstWindow: 0))
        }
        // 10 wall-clock range (`until`) queries: 5 overlapping windows, 5 strictly within gaps.
        for index in [0, 45, 99, 150, 199] {
            let window = windows[index]
            queries.append(Query(
                date: window.start.addingTimeInterval(-5.0),
                until: window.start.addingTimeInterval(2.0),
                sample: nil,
                firstWindow: 0
            ))
            queries.append(Query(
                date: window.start.addingTimeInterval(25.0),
                until: window.start.addingTimeInterval(40.0),
                sample: nil,
                firstWindow: 0
            ))
        }
        // 12 host-time (`sample`) queries with non-overlapping wall-clock date: 6 overlapping, 6 in gaps.
        for index in [0, 33, 75, 110, 160, 199] {
            let hostStart = windows[index].hostStart
            queries.append(Query(
                date: .distantPast,
                until: nil,
                sample: (hostStart + 4.0) ... (hostStart + 6.0),
                firstWindow: 0
            ))
            queries.append(Query(
                date: .distantPast,
                until: nil,
                sample: (hostStart + 30.0) ... (hostStart + 35.0),
                firstWindow: 0
            ))
        }
        // 12 `firstWindow` queries: skipped earlier windows, included later windows, exact count, and out-of-bounds fail-closed.
        for index in [0, 25, 50, 99] {
            queries.append(Query(
                date: windows[index].start.addingTimeInterval(5.0),
                until: nil,
                sample: nil,
                firstWindow: 100
            ))
        }
        for index in [100, 125, 150, 199] {
            queries.append(Query(
                date: windows[index].start.addingTimeInterval(5.0),
                until: nil,
                sample: nil,
                firstWindow: 100
            ))
        }
        queries.append(Query(date: windows[199].start.addingTimeInterval(5.0), until: nil, sample: nil, firstWindow: 200))
        queries.append(Query(date: Date(timeIntervalSince1970: baseWall + 50_000), until: nil, sample: nil, firstWindow: 200))
        queries.append(Query(date: Date(timeIntervalSince1970: baseWall + 50_000), until: nil, sample: nil, firstWindow: 201))
        queries.append(Query(date: .distantPast, until: nil, sample: nil, firstWindow: 250))

        XCTAssertEqual(queries.count, 100)

        let isolation = GlowIsolation(root: root)
        let decodeBefore = GlowIsolation.ledgerDecodeCount
        var trueCount = 0
        var falseCount = 0
        for (idx, query) in queries.enumerated() {
            let actual = try isolation.excludes(
                query.date,
                until: query.until,
                sample: query.sample,
                firstWindow: query.firstWindow
            )
            let expected = uncachedOracle(
                date: query.date,
                until: query.until,
                sample: query.sample,
                firstWindow: query.firstWindow
            )
            XCTAssertEqual(actual, expected, "mismatch on query \(idx)")
            if actual { trueCount += 1 } else { falseCount += 1 }
        }
        let decodeAfter = GlowIsolation.ledgerDecodeCount
        XCTAssertEqual(decodeAfter - decodeBefore, 1)
        XCTAssertGreaterThan(trueCount, 0)
        XCTAssertGreaterThan(falseCount, 0)

        // A second GlowIsolation instance targeting the same root shares the warmed closed-ledger cache.
        let sibling = GlowIsolation(root: root)
        XCTAssertTrue(try sibling.excludes(windows[100].start.addingTimeInterval(5.0)))
        XCTAssertEqual(GlowIsolation.ledgerDecodeCount, decodeAfter)
    }

    func testLedgerCacheUsesBoundedFIFOEviction() throws {
        var isolations: [GlowIsolation] = []
        let t0 = Date(timeIntervalSince1970: 200_000)
        for index in 0..<17 {
            let root = try self.scratch()
            let glowDir = root.appendingPathComponent("GlowIsolation", isDirectory: true)
            try FileManager.default.createDirectory(at: glowDir, withIntermediateDirectories: true)
            let window = GlowIsolation.Window(
                start: t0.addingTimeInterval(Double(index) * 100),
                end: t0.addingTimeInterval(Double(index) * 100 + 10),
                hostStart: Double(index) * 100,
                hostEnd: Double(index) * 100 + 10
            )
            try PropertyListEncoder().encode([window]).write(
                to: glowDir.appendingPathComponent("windows"),
                options: [.atomic]
            )
            isolations.append(GlowIsolation(root: root))
        }

        // Warm 16 entries, then insert the 17th to trigger single-entry FIFO eviction of entry 0.
        for (index, isolation) in isolations.enumerated() {
            XCTAssertTrue(try isolation.excludes(t0.addingTimeInterval(Double(index) * 100 + 5)))
        }

        // Entries 1..<17 remain warm (zero decodes), proving eviction is single-entry FIFO rather than clearing all.
        let beforeWarmChecks = GlowIsolation.ledgerDecodeCount
        for index in 1..<17 {
            XCTAssertTrue(try isolations[index].excludes(t0.addingTimeInterval(Double(index) * 100 + 5)))
        }
        XCTAssertEqual(GlowIsolation.ledgerDecodeCount, beforeWarmChecks)

        // Entry 0 was evicted and decodes once on re-read.
        XCTAssertTrue(try isolations[0].excludes(t0.addingTimeInterval(5)))
        XCTAssertEqual(GlowIsolation.ledgerDecodeCount, beforeWarmChecks + 1)
    }

    func testCrossInstanceInvalidationOnBeginEndAndExternalWrite() throws {
        let root = try self.scratch()
        let readerA = GlowIsolation(root: root)
        let writerB = GlowIsolation(root: root)
        let t0 = Date(timeIntervalSince1970: 300_000)

        // Seed window 1 and warm instance A's cache.
        let firstFD = try writerB.begin(now: t0, host: 100)
        try writerB.end(firstFD, now: t0.addingTimeInterval(10), host: 110)
        XCTAssertTrue(try readerA.excludes(t0.addingTimeInterval(5)))
        XCTAssertFalse(try readerA.excludes(t0.addingTimeInterval(50)))
        let warmDecodes = GlowIsolation.ledgerDecodeCount
        XCTAssertFalse(try readerA.excludes(t0.addingTimeInterval(50)))
        XCTAssertEqual(GlowIsolation.ledgerDecodeCount, warmDecodes)

        // Instance B starts a new open window; instance A observes it immediately and never caches the open ledger.
        let secondFD = try writerB.begin(now: t0.addingTimeInterval(100), host: 200)
        var secondClosed = false
        defer { if !secondClosed { close(secondFD) } }

        let openDecodeStart = GlowIsolation.ledgerDecodeCount
        XCTAssertTrue(try readerA.excludes(t0.addingTimeInterval(105), now: t0.addingTimeInterval(105)))
        XCTAssertTrue(try readerA.excludes(
            t0.addingTimeInterval(50),
            until: t0.addingTimeInterval(51),
            now: t0.addingTimeInterval(105)
        ))
        XCTAssertEqual(GlowIsolation.ledgerDecodeCount - openDecodeStart, 2)

        // Instance B closes window 2; instance A sees the new closed window immediately.
        try writerB.end(secondFD, now: t0.addingTimeInterval(120), host: 220)
        secondClosed = true
        XCTAssertTrue(try readerA.excludes(t0.addingTimeInterval(110)))
        XCTAssertFalse(try readerA.excludes(t0.addingTimeInterval(50)))
        XCTAssertFalse(try readerA.excludes(t0.addingTimeInterval(130)))

        // Simulate an external-process atomic ledger rewrite without touching in-process cache state.
        let windowsURL = root.appendingPathComponent("GlowIsolation", isDirectory: true).appendingPathComponent("windows")
        let externalWindows = [
            GlowIsolation.Window(start: t0, end: t0.addingTimeInterval(10), hostStart: 100, hostEnd: 110),
            GlowIsolation.Window(start: t0.addingTimeInterval(100), end: t0.addingTimeInterval(120), hostStart: 200, hostEnd: 220),
            GlowIsolation.Window(start: t0.addingTimeInterval(200), end: t0.addingTimeInterval(215), hostStart: 300, hostEnd: 315),
        ]
        try PropertyListEncoder().encode(externalWindows).write(to: windowsURL, options: [.atomic])
        XCTAssertTrue(try readerA.excludes(t0.addingTimeInterval(205)))
        XCTAssertFalse(try readerA.excludes(t0.addingTimeInterval(225)))
    }

    func testAbandonedLeaseRecoveryFromOpenWindow() throws {
        let root = try self.scratch()
        let holder = GlowIsolation(root: root)
        let reader = GlowIsolation(root: root)
        let start = Date(timeIntervalSince1970: 400_000)

        // Warm cache with a prior closed window first.
        let priorFD = try holder.begin(now: start.addingTimeInterval(-100), host: 50)
        try holder.end(priorFD, now: start.addingTimeInterval(-90), host: 60)
        XCTAssertFalse(try reader.excludes(start.addingTimeInterval(-50)))

        // Open a new window, then release the lease without calling end(_:).
        let abandonedFD = try holder.begin(now: start)
        var abandonedClosed = false
        defer { if !abandonedClosed { close(abandonedFD) } }
        XCTAssertTrue(try reader.excludes(
            start.addingTimeInterval(-50),
            until: start.addingTimeInterval(-49),
            now: start.addingTimeInterval(5)
        ))
        close(abandonedFD)
        abandonedClosed = true

        // Next excludes recovers the abandoned open window via flock and closes it at `now`.
        let recoveryNow = start.addingTimeInterval(10)
        XCTAssertTrue(try reader.excludes(start.addingTimeInterval(5), now: recoveryNow))
        XCTAssertFalse(try reader.excludes(start.addingTimeInterval(15), now: start.addingTimeInterval(15)))

        // The recovered closed ledger is cached for subsequent checks.
        let afterRecoveryDecodes = GlowIsolation.ledgerDecodeCount
        XCTAssertTrue(try reader.excludes(start.addingTimeInterval(5)))
        XCTAssertFalse(try reader.excludes(start.addingTimeInterval(15)))
        XCTAssertEqual(GlowIsolation.ledgerDecodeCount, afterRecoveryDecodes)
    }

    func testGlowIsolationFailClosedNegativeTwins() throws {
        func makeVideo(ptsSeconds: Double) throws -> CMSampleBuffer {
            var image: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &image), kCVReturnSuccess)
            let frame = try XCTUnwrap(image)
            let format = try CMVideoFormatDescription(imageBuffer: frame)
            let pts = CMTime(seconds: ptsSeconds, preferredTimescale: 1_000_000)
            let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            return try CMSampleBuffer(imageBuffer: frame, formatDescription: format, sampleTiming: timing)
        }

        let now = Date(timeIntervalSince1970: 500_000)
        let hostTime = 500.0
        let sample = try makeVideo(ptsSeconds: hostTime)
        let baseline = GlowIsolation.Broadcast(firstWindow: 0, started: 495.0)

        // (a) Corrupt windows plist after warming cache fails closed (throws / sampleExclusion == .error).
        do {
            let root = try self.scratch()
            let isolation = GlowIsolation(root: root)
            let fd = try isolation.begin(now: now.addingTimeInterval(-100), host: 10)
            try isolation.end(fd, now: now.addingTimeInterval(-90), host: 20)
            XCTAssertFalse(try isolation.excludes(now))

            let windowsURL = root.appendingPathComponent("GlowIsolation", isDirectory: true).appendingPathComponent("windows")
            try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: windowsURL, options: [.atomic])
            XCTAssertThrowsError(try isolation.excludes(now))
            XCTAssertEqual(
                GlowIsolation.sampleExclusion(sample, baseline: baseline, hostTime: hostTime, now: now, rootURL: { root }),
                .error
            )
        }

        // (b) chmod 0o000 on windows after warming cache fails closed (mode change invalidates cache and throws).
        do {
            let root = try self.scratch()
            let isolation = GlowIsolation(root: root)
            let fd = try isolation.begin(now: now.addingTimeInterval(-100), host: 10)
            try isolation.end(fd, now: now.addingTimeInterval(-90), host: 20)
            XCTAssertFalse(try isolation.excludes(now))

            let windowsURL = root.appendingPathComponent("GlowIsolation", isDirectory: true).appendingPathComponent("windows")
            XCTAssertEqual(chmod(windowsURL.path, 0o000), 0)
            defer { _ = chmod(windowsURL.path, 0o600) }
            XCTAssertThrowsError(try isolation.excludes(now))
            XCTAssertEqual(
                GlowIsolation.sampleExclusion(sample, baseline: baseline, hostTime: hostTime, now: now, rootURL: { root }),
                .error
            )
        }

        // (c) Symlink windows pointing to a valid empty plist fails closed in both excludes and transaction (ELOOP).
        do {
            let root = try self.scratch()
            let isolation = GlowIsolation(root: root)
            let fd = try isolation.begin(now: now.addingTimeInterval(-100), host: 10)
            try isolation.end(fd, now: now.addingTimeInterval(-90), host: 20)
            XCTAssertFalse(try isolation.excludes(now))

            let decoyURL = root.appendingPathComponent("empty-windows-decoy")
            try PropertyListEncoder().encode([GlowIsolation.Window]()).write(to: decoyURL, options: [.atomic])
            let windowsURL = root.appendingPathComponent("GlowIsolation", isDirectory: true).appendingPathComponent("windows")
            try FileManager.default.removeItem(at: windowsURL)
            try FileManager.default.createSymbolicLink(at: windowsURL, withDestinationURL: decoyURL)

            XCTAssertThrowsError(try isolation.excludes(now))
            XCTAssertEqual(
                GlowIsolation.sampleExclusion(sample, baseline: baseline, hostTime: hostTime, now: now, rootURL: { root }),
                .error
            )
            XCTAssertThrowsError(try isolation.baseline()) { error in
                XCTAssertEqual((error as? POSIXError)?.code, .ELOOP)
            }
        }

        // (d) Deleting windows while GlowIsolation/ directory still exists fails closed for firstWindow: 1.
        do {
            let root = try self.scratch()
            let isolation = GlowIsolation(root: root)
            let fd = try isolation.begin(now: now.addingTimeInterval(-100), host: 10)
            try isolation.end(fd, now: now.addingTimeInterval(-90), host: 20)
            XCTAssertFalse(try isolation.excludes(now, firstWindow: 1))

            let windowsURL = root.appendingPathComponent("GlowIsolation", isDirectory: true).appendingPathComponent("windows")
            try FileManager.default.removeItem(at: windowsURL)

            XCTAssertTrue(try isolation.excludes(now, firstWindow: 1))
            XCTAssertFalse(try isolation.excludes(now, firstWindow: 0))
            let laterBaseline = GlowIsolation.Broadcast(firstWindow: 1, started: 495.0)
            XCTAssertEqual(
                GlowIsolation.sampleExclusion(sample, baseline: laterBaseline, hostTime: hostTime, now: now, rootURL: { root }),
                .activeOrPastGlow
            )
        }
    }

    func testAppGroupContainerRootURLCachesDefaultAndBypassesCustomFileManager() throws {
        let resolvesBefore = AppGroupContainer.resetDefaultURLCacheForTesting()

        let first = try AppGroupContainer.rootURL()
        let resolvesAfterCold = AppGroupContainer.defaultResolveCount
        XCTAssertGreaterThanOrEqual(resolvesAfterCold - resolvesBefore, 1)

        let second = try AppGroupContainer.rootURL()
        let third = try AppGroupContainer.rootURL(fileManager: .default)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first, third)
        XCTAssertEqual(AppGroupContainer.defaultResolveCount, resolvesAfterCold)

        let customA = try self.scratch()
        let customB = try self.scratch()
        let stub = StubAppGroupContainerFileManager(urls: [customA, nil, customB])

        XCTAssertEqual(try AppGroupContainer.rootURL(fileManager: stub), customA)
        XCTAssertThrowsError(try AppGroupContainer.rootURL(fileManager: stub)) { error in
            XCTAssertEqual(error as? AppGroupContainerError, .unavailable(identifier: AppGroupContainer.identifier))
        }
        XCTAssertEqual(try AppGroupContainer.rootURL(fileManager: stub), customB)
        XCTAssertEqual(stub.callCount, 3)
        XCTAssertEqual(stub.observedIdentifiers, Array(repeating: AppGroupContainer.identifier, count: 3))

        // Custom FileManager calls must not overwrite or invalidate the cached default URL.
        let afterCustom = try AppGroupContainer.rootURL()
        XCTAssertEqual(afterCustom, first)
        XCTAssertEqual(AppGroupContainer.defaultResolveCount, resolvesAfterCold)
    }
}

private nonisolated final class StubAppGroupContainerFileManager: FileManager, @unchecked Sendable {
    private nonisolated struct State: Sendable {
        let urls: [URL?]
        var calls: Int = 0
        var identifiers: [String] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(urls: [URL?]) {
        self.state = OSAllocatedUnfairLock(initialState: State(urls: urls))
        super.init()
    }

    var callCount: Int {
        self.state.withLock { $0.calls }
    }

    var observedIdentifiers: [String] {
        self.state.withLock { $0.identifiers }
    }

    override func containerURL(forSecurityApplicationGroupIdentifier groupIdentifier: String) -> URL? {
        self.state.withLock { state in
            state.identifiers.append(groupIdentifier)
            let index = state.calls
            state.calls += 1
            guard index < state.urls.count else { return state.urls.last ?? nil }
            return state.urls[index]
        }
    }
}
