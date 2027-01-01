// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import os
@testable import solstone_swift
import XCTest

nonisolated final class WatchGlowSegmentComposerAndGateTests: XCTestCase {
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-glow-composer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func writePendingNote(_ note: WatchGlowTappedNoteEnvelope, root: URL) throws -> URL {
        let dir = root
            .appendingPathComponent(WatchGlowInbox.pendingDirectoryName, isDirectory: true)
            .appendingPathComponent(note.sessionID, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(note.id).note", isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(note).write(to: url)
        return url
    }

    private func writePendingVoice(meta: WatchGlowVoiceClipMeta, wavData: Data, root: URL) throws -> URL {
        let dir = root
            .appendingPathComponent(WatchGlowInbox.pendingDirectoryName, isDirectory: true)
            .appendingPathComponent(meta.sessionID, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(meta.id).voice", isDirectory: false)
        try WatchGlowVoiceClipCodec.encode(meta: meta, wavData: wavData).write(to: url)
        return url
    }

    private func writePendingSeal(_ seal: WatchGlowSessionSeal, root: URL) throws -> URL {
        let dir = root
            .appendingPathComponent(WatchGlowInbox.pendingDirectoryName, isDirectory: true)
            .appendingPathComponent(seal.sessionID, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(seal.id).seal", isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(seal).write(to: url)
        return url
    }

    private func makeEngine(
        root: URL,
        mirror: TransferStatusMirror? = nil,
        endpoint: TransferResolvedEndpoint? = nil,
        sourceGate: (any TransferSourceGate)? = nil,
        glowCapability: TransferEngine.GlowCapability? = { _ in true },
        watchGlowCapability: TransferEngine.GlowCapability? = { _ in true },
        glowWithdrawn: @escaping @MainActor @Sendable (TransferDispatchOwner) async -> Void = { _ in },
        loopback: LoopbackGuard = .shared,
        clock: any TransferClock = LiveTransferClock(),
        journalDeliveries: JournalDeliveryRecord? = nil
    ) -> (TransferEngine, TransferSpool) {
        let resolvedEndpoint = endpoint ?? TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7071")!,
            port: 7071,
            dispatchOwner: TransferDispatchOwner(
                pairingGeneration: 1, ownerID: UUID(), credentialCID: "test", journalInstanceID: "journal-a"
            )
        )
        let spool = TransferSpool(rootURL: root.appendingPathComponent("Transfers", isDirectory: true))
        let engine = TransferEngine(
            spool: spool,
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration(), loopback: loopback),
            endpointResolver: TransferEndpointResolverStub(.available(resolvedEndpoint)),
            clock: clock,
            statusMirror: mirror,
            maxConcurrent: 1,
            sourceGate: sourceGate,
            glowCapability: glowCapability,
            watchGlowCapability: watchGlowCapability,
            glowWithdrawn: glowWithdrawn,
            journalDeliveries: journalDeliveries
        )
        return (engine, spool)
    }

    // MARK: - A glow refused after iOS has called time

    /// Before each part the journal is asked whether it takes a glow, and nobody answers then. That
    /// is no attempt, and no timer runs. It goes on when there is a reason.
    @MainActor
    func testAGlowRefusedAfterTheCallWaitsWithoutATimer() async throws {
        for isWatch in [false, true] {
            let what = isWatch ? "watch" : "phone"
            let root = try self.scratch()
            let time = LoopbackFakeTime()
            let loopback = LoopbackGuard(isOurs: { _ in true }, time: time.time, allowsAnyPort: false)
            _ = loopback.bound(port: 7071)
            let url = URL(string: "http://127.0.0.1:7071/made-up")
            let pass = try await loopback.pass(for: url)
            time.call()
            pass.end()

            let asked = OSAllocatedUnfairLock(initialState: 0)
            let ask: TransferEngine.GlowCapability = { _ in
                asked.withLock { $0 += 1 }
                guard let pass = try? await loopback.pass(for: url) else { return nil }
                pass.end()
                return true
            }
            let taken: TransferEngine.GlowCapability = { _ in true }
            let id = UUID()
            let parts = OSAllocatedUnfairLock(initialState: 0)
            TransferURLProtocol.reset()
            TransferURLProtocol.handler = { request, body in
                var receipt: [String: Any] = ["id": id.uuidString.lowercased(), "sha256": GlowWire.digest(body)]
                if request.url?.path == GlowWire.root + "/part" {
                    let index: Int = parts.withLock { parts in
                        defer { parts += 1 }
                        return parts
                    }
                    receipt["index"] = index
                }
                return (transferTestResponse(for: request, statusCode: 201), (try? JSONSerialization.data(withJSONObject: receipt)) ?? Data())
            }
            defer { TransferURLProtocol.reset() }

            let clock = FakeTransferClock(wall: Date())
            let journal = JournalDeliveryFixture(self)
            let (engine, _) = self.makeEngine(
                root: root,
                glowCapability: isWatch ? taken : ask,
                watchGlowCapability: ask,
                loopback: loopback,
                clock: clock,
                journalDeliveries: journal.record
            )
            try await engine.start()
            var builder = GlowWire.Builder(id: id, directory: root.appendingPathComponent("made-up", isDirectory: true))
            try FileManager.default.createDirectory(at: builder.directory, withIntermediateDirectories: true)
            try builder.append(GlowWire.Item(kind: .voice, at_ms: 0, data: GlowWAVCodec.encode(pcm: Data(repeating: 1, count: 64_000), sampleOffset: 0)))
            let manifest = try builder.finish(
                opened: Date(), timestamp: "2026-12-20T10:00:00.000-07:00", duration: 3_000, device: isWatch ? .watch : nil
            )
            XCTAssertEqual(manifest.isWatchGlow, isWatch)
            _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: builder.files)

            try await transferTestWaitFor("held: \(what)") { await engine.snapshot().endpointHeld }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(asked.withLock { $0 }, 1, "\(what): it kept asking")
            XCTAssertEqual(TransferURLProtocol.requests.count, 0, what)
            let attempts = await engine.attemptCountByItemID[manifest.itemID]
            XCTAssertNil(attempts, "\(what): it counted as an attempt")
            XCTAssertEqual(clock.sleepDurations, [], "\(what): a timer ran")
            XCTAssertFalse(journal.hasTakenIn, what)

            let reason = loopback.reason(.backgroundGrant)
            reason.begin()
            try await transferTestWaitFor("delivered: \(what)") { await engine.snapshot().counters.deliveredCount == 1 }
            try await transferTestWaitFor("counted: \(what)") { await journal.hasTakenIn }
            XCTAssertEqual(journal.hasTakenInFromWatch, isWatch, what)
            await engine.pause()
            reason.end()
        }
    }

    // MARK: - 1. GlowWire strict device/modality & ordering guards

    func testGlowWireEnforcesWatchAndPhoneExclusivityAndOrdering() throws {
        let root = try self.scratch()
        let wav = try GlowWAVCodec.encode(pcm: Data(repeating: 0x01, count: 64_000), sampleOffset: 0)
        let noteLine = Data(#"{"at_ms":0,"category":"feel","id":"11111111-1111-4111-8111-111111111111","parts":["feel","calm"],"text":"i feel calm","via_recent":false}"#.utf8)

        // Phone glow omits "device" byte-for-byte and rejects `.notes`.
        var phoneBuilder = GlowWire.Builder(id: UUID(), directory: root.appendingPathComponent("phone", isDirectory: true))
        try FileManager.default.createDirectory(at: phoneBuilder.directory, withIntermediateDirectories: true)
        try phoneBuilder.append(GlowWire.Item(kind: .voice, at_ms: 0, data: wav))
        let phoneManifest = try phoneBuilder.finish(opened: Date(), timestamp: "2026-12-20T10:00:00.000-07:00", duration: 3_000)
        XCTAssertFalse(phoneManifest.isWatchGlow)
        let phoneFinish = try JSONSerialization.jsonObject(
            with: Data(contentsOf: XCTUnwrap(phoneBuilder.files["finish.json"]))
        ) as! [String: Any]
        XCTAssertNil(phoneFinish["device"], "phone finish.json must omit device key byte-for-byte")

        // Phone finish rejects notes.
        var badPhone = GlowWire.Builder(id: UUID(), directory: root.appendingPathComponent("bad-phone", isDirectory: true))
        try FileManager.default.createDirectory(at: badPhone.directory, withIntermediateDirectories: true)
        try badPhone.appendNotes(noteLine)
        XCTAssertThrowsError(try badPhone.finish(opened: Date(), timestamp: "2026-12-20T10:00:00.000-07:00", duration: 0, device: nil))

        // Watch finish rejects front/rear frames and writing.
        var badWatchFrame = GlowWire.Builder(id: UUID(), directory: root.appendingPathComponent("bad-watch-frame", isDirectory: true))
        try FileManager.default.createDirectory(at: badWatchFrame.directory, withIntermediateDirectories: true)
        try badWatchFrame.append(GlowWire.Item(kind: .front, at_ms: 0, data: Data([0xFF, 0xD8])))
        XCTAssertThrowsError(try badWatchFrame.finish(opened: Date(), timestamp: "2026-12-20T10:00:00.000-07:00", duration: 3_000, device: .watch))

        // Media after notes is rejected fail-fast.
        var badOrder = GlowWire.Builder(id: UUID(), directory: root.appendingPathComponent("bad-order", isDirectory: true))
        try FileManager.default.createDirectory(at: badOrder.directory, withIntermediateDirectories: true)
        try badOrder.appendNotes(noteLine)
        XCTAssertThrowsError(try badOrder.append(GlowWire.Item(kind: .voice, at_ms: 0, data: wav)))

        // Cumulative notes > 256 KiB rejected fail-fast.
        var oversizedNotes = GlowWire.Builder(id: UUID(), directory: root.appendingPathComponent("oversized", isDirectory: true))
        try FileManager.default.createDirectory(at: oversizedNotes.directory, withIntermediateDirectories: true)
        try oversizedNotes.append(GlowWire.Item(kind: .notes, at_ms: nil, data: Data(repeating: 0x61, count: 200_000)))
        XCTAssertThrowsError(
            try oversizedNotes.append(GlowWire.Item(kind: .notes, at_ms: nil, data: Data(repeating: 0x61, count: 70_000)))
        )
    }

    // MARK: - 2. Tap-only, mixed voice+notes, continuation pinning, orphan recovery, idempotency & Z->+00:00

    @MainActor
    func testComposerHandlesTapOnlyMixedContinuationOrphanReencodeAndIdempotency() async throws {
        let root = try self.scratch()
        let mirror = TransferStatusMirror()
        let (engine, spool) = self.makeEngine(root: root, mirror: mirror)
        let holder = WatchUploaderHolder(transferEngine: engine, mirror: mirror)
        try await engine.initialize()
        // Keep dispatch suspended so items stay inspectable in queuedItems.
        let composer = WatchGlowSegmentComposer(rootURL: root, transferEngine: engine,
            reportPending: { holder.pendingGlowPieces = $0 })
        let pending = root.appendingPathComponent(WatchGlowInbox.pendingDirectoryName)
        try Data().write(to: pending)
        await composer.composeAllPending()
        XCTAssertNil(holder.pendingGlowPieces)
        XCTAssertTrue(holder.keepsGlow)
        try FileManager.default.removeItem(at: pending)
        await composer.composeAllPending()
        XCTAssertFalse(holder.keepsGlow)

        let phoneDir = root.appendingPathComponent("phone-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: phoneDir, withIntermediateDirectories: true)
        var phone = GlowWire.Builder(id: UUID(), directory: phoneDir)
        try phone.append(GlowWire.Writing(typing_ms: [[0, 1000]], text: "from phone"))
        let manifest = try phone.finish(opened: Date(), timestamp: "2026-12-20T10:00:00.000-07:00", duration: 3_000)
        _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: phone.files)
        await engine.flushStatusUpdate()
        XCTAssertFalse(holder.hasWatchGlow)

        // A. Standalone tap-only window with `Z` opened_at normalized to exact 29-byte `+00:00`.
        let tapSessionID = UUID().uuidString.lowercased()
        let tapNoteID = UUID().uuidString.lowercased()
        _ = try self.writePendingNote(
            WatchGlowTappedNoteEnvelope(
                id: tapNoteID,
                sessionID: tapSessionID,
                windowIndex: 0,
                openedAt: "2026-12-20T17:00:00.000Z",
                tappedAt: "2026-12-20T17:00:00.000Z",
                atMs: 0,
                text: "i'm with Maya",
                category: .moment,
                parts: ["moment", "i_m_with"],
                word: WatchGlowTappedWord(kind: .person, value: "Maya"),
                viaRecent: false
            ),
            root: root
        )
        let other = UUID().uuidString.lowercased()
        let sealOnly = pending.appendingPathComponent(other)
        try FileManager.default.createDirectory(at: sealOnly, withIntermediateDirectories: true)
        try Data().write(to: sealOnly.appendingPathComponent("late.seal"))
        await composer.compose(sessionID: UUID().uuidString.lowercased())
        XCTAssertTrue(holder.keepsGlow)
        XCTAssertTrue(holder.hasWatchGlow)
        _ = try self.writePendingSeal(
            WatchGlowSessionSeal(
                id: UUID().uuidString.lowercased(),
                sessionID: tapSessionID,
                windowIndex: 0,
                isFinal: true,
                openedAt: "2026-12-20T17:00:00.000Z",
                closedAt: "2026-12-20T17:00:01.000Z",
                durationMs: 0,
                expectedNoteIDs: [tapNoteID],
                expectedClipIDs: [],
                hasVoice: false
            ),
            root: root
        )

        await composer.compose(sessionID: tapSessionID)
        XCTAssertFalse(holder.keepsGlow)
        XCTAssertTrue(holder.hasWatchGlow, "the queued glow takes over from its pieces")
        let tapUUID = WatchGlowSegmentComposer.sealedWindowUUID(sessionID: tapSessionID, windowIndex: 0)
        let rawTapItem = await engine.queuedItems[tapUUID]
        let tapItem = try XCTUnwrap(rawTapItem)
        XCTAssertTrue(tapItem.manifest.isWatchGlow)
        XCTAssertNil(tapItem.manifest.glowSession, "single complete window omits X-Solstone-Glow-Session")

        let finishPart = try XCTUnwrap(tapItem.manifest.payloadParts.last)
        let finishData = try spool.payloadData(for: finishPart, in: tapItem)
        let finishJSON = try JSONSerialization.jsonObject(with: finishData) as! [String: Any]
        XCTAssertEqual(finishJSON["device"] as? String, "watch")
        XCTAssertEqual(finishJSON["duration_ms"] as? Int, 0)
        XCTAssertEqual(finishJSON["opened_at"] as? String, "2026-12-20T17:00:00.000+00:00")
        XCTAssertEqual((finishJSON["opened_at"] as? String)?.utf8.count, 29)

        // B. Mixed 65 s voice stretch (+15 ms jitter on continuation) + tapped note -> pins continuation at_ms == 60_000,
        //    orders voice strictly before notes, and covers duration_ms.
        let mixedSessionID = UUID().uuidString.lowercased()
        let clip0ID = UUID().uuidString.lowercased()
        let clip1ID = UUID().uuidString.lowercased()
        let note1ID = UUID().uuidString.lowercased()
        let wav60s = try GlowWAVCodec.encode(pcm: Data(repeating: 0x11, count: GlowWAVCodec.maxPCMBytesPerClip), sampleOffset: 0)
        let wav5s = try GlowWAVCodec.encode(pcm: Data(repeating: 0x22, count: 80_000 * 2), sampleOffset: GlowWAVCodec.maxSamplesPerClip)
        _ = try self.writePendingVoice(
            meta: WatchGlowVoiceClipMeta(
                id: clip0ID, sessionID: mixedSessionID, windowIndex: 0,
                openedAt: "2026-12-20T10:00:00.000-07:00", atMs: 0, sampleOffset: 0,
                durationMs: 60_000, byteCount: wav60s.count
            ),
            wavData: wav60s,
            root: root
        )
        _ = try self.writePendingVoice(
            meta: WatchGlowVoiceClipMeta(
                id: clip1ID, sessionID: mixedSessionID, windowIndex: 0,
                openedAt: "2026-12-20T10:00:00.000-07:00", atMs: 60_015, sampleOffset: GlowWAVCodec.maxSamplesPerClip,
                durationMs: 5_000, byteCount: wav5s.count
            ),
            wavData: wav5s,
            root: root
        )
        _ = try self.writePendingNote(
            WatchGlowTappedNoteEnvelope(
                id: note1ID, sessionID: mixedSessionID, windowIndex: 0,
                openedAt: "2026-12-20T10:00:00.000-07:00", tappedAt: "2026-12-20T10:01:06.000-07:00",
                atMs: 66_000, text: "i feel calm", category: .feel, parts: ["feel", "calm"]
            ),
            root: root
        )
        _ = try self.writePendingSeal(
            WatchGlowSessionSeal(
                id: UUID().uuidString.lowercased(), sessionID: mixedSessionID, windowIndex: 0,
                isFinal: true, openedAt: "2026-12-20T10:00:00.000-07:00", closedAt: "2026-12-20T10:01:06.000-07:00",
                durationMs: 64_000, expectedNoteIDs: [note1ID], expectedClipIDs: [clip0ID, clip1ID], hasVoice: true
            ),
            root: root
        )

        // Concurrent overlapping compose calls serialize cleanly with zero staging collision!
        async let c1: Void = composer.compose(sessionID: mixedSessionID)
        async let c2: Void = composer.compose(sessionID: mixedSessionID)
        _ = await (c1, c2)

        let mixedUUID = WatchGlowSegmentComposer.sealedWindowUUID(sessionID: mixedSessionID, windowIndex: 0)
        let rawMixedItem = await engine.queuedItems[mixedUUID]
        let mixedItem = try XCTUnwrap(rawMixedItem)
        struct DecodedPart: Decodable { let items: [GlowWire.Item] }
        var allItems: [GlowWire.Item] = []
        for part in mixedItem.manifest.payloadParts.dropLast() {
            let bytes = try spool.payloadData(for: part, in: mixedItem)
            allItems.append(contentsOf: try JSONDecoder().decode(DecodedPart.self, from: bytes).items)
        }
        XCTAssertEqual(allItems.map(\.kind), [.voice, .voice, .notes], "voice items must strictly precede notes")
        XCTAssertEqual(allItems[0].at_ms, 0)
        XCTAssertEqual(allItems[1].at_ms, 60_000, "continuation clip at_ms must pin strictly to prev.at_ms + prev.samples / 16")
        let mixedFinish = try JSONSerialization.jsonObject(
            with: spool.payloadData(for: XCTUnwrap(mixedItem.manifest.payloadParts.last), in: mixedItem)
        ) as! [String: Any]
        XCTAssertEqual(mixedFinish["duration_ms"] as? Int, 66_000, "duration_ms must cover max(seal, maxClipEndMs, maxNoteAtMs)")

        // C. Orphaned continuation clip (sampleOffset = 960_000 with no clip 0) -> re-encoded with sampleOffset = 0!
        let orphanSessionID = UUID().uuidString.lowercased()
        let orphanClipID = UUID().uuidString.lowercased()
        let nowLock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_797_850_000))
        let timeoutComposer = WatchGlowSegmentComposer(
            rootURL: root,
            transferEngine: engine,
            unsealedTimeoutSeconds: 300,
            clock: { nowLock.withLock { $0 } }
        )
        let orphanURL = try self.writePendingVoice(
            meta: WatchGlowVoiceClipMeta(
                id: orphanClipID, sessionID: orphanSessionID, windowIndex: 0,
                openedAt: "2026-12-20T10:00:00.000-07:00", atMs: 60_000, sampleOffset: GlowWAVCodec.maxSamplesPerClip,
                durationMs: 5_000, byteCount: wav5s.count
            ),
            wavData: wav5s,
            root: root
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_797_849_000)],
            ofItemAtPath: orphanURL.path
        )
        await timeoutComposer.compose(sessionID: orphanSessionID)
        let orphanUUID = WatchGlowSegmentComposer.fallbackWindowUUID(
            sessionID: orphanSessionID,
            windowIndex: 0,
            itemIDs: [orphanClipID]
        )
        let rawOrphanItem = await engine.queuedItems[orphanUUID]
        let orphanItem = try XCTUnwrap(rawOrphanItem)
        let orphanPart0 = try spool.payloadData(for: XCTUnwrap(orphanItem.manifest.payloadParts.first), in: orphanItem)
        let orphanDecoded = try JSONDecoder().decode(DecodedPart.self, from: orphanPart0)
        let inspectedOrphan = try GlowWAVCodec.inspect(XCTUnwrap(orphanDecoded.items.first?.data))
        XCTAssertEqual(inspectedOrphan.sampleOffset, 0, "orphaned continuation clip must re-encode at sampleOffset = 0")
    }

    // MARK: - 3. Timeout-then-late-arrival fallback twin (0 conflict, 0 silent drop, 0 extra 5-min stall)

    func testShortVoiceSurvivesAWindowBoundaryButNotAnAccidentalOpening() async throws {
        struct Part: Decodable { let items: [GlowWire.Item] }
        let root = try self.scratch()
        let (engine, spool) = self.makeEngine(root: root)
        try await engine.initialize()
        let composer = WatchGlowSegmentComposer(rootURL: root, transferEngine: engine, unsealedTimeoutSeconds: 0)
        let opened = "2026-12-20T23:59:59.000-07:00"
        let wav = try GlowWAVCodec.encode(pcm: Data(repeating: 0x55, count: 8_000), sampleOffset: 0)
        for (index, sealed) in [(0, false), (0, true), (1, false)] {
            let session = UUID().uuidString.lowercased()
            let clip = UUID().uuidString.lowercased()
            let meta = WatchGlowVoiceClipMeta(id: clip, sessionID: session, windowIndex: index, openedAt: opened,
                atMs: 0, sampleOffset: 0, durationMs: 250, byteCount: wav.count)
            let seal = WatchGlowSessionSeal(id: UUID().uuidString.lowercased(), sessionID: session,
                windowIndex: index, isFinal: index > 0, openedAt: opened,
                closedAt: "2026-12-20T23:59:59.250-07:00", durationMs: 250,
                expectedNoteIDs: [], expectedClipIDs: [clip], hasVoice: true)
            _ = try self.writePendingVoice(meta: meta, wavData: wav, root: root)
            if sealed { _ = try self.writePendingSeal(seal, root: root) }
            await composer.compose(sessionID: session)
            let queued = await engine.queuedItems
            if index == 0 && !sealed {
                XCTAssertTrue(queued.isEmpty)
                continue
            }
            let id = sealed ? WatchGlowSegmentComposer.sealedWindowUUID(sessionID: session, windowIndex: index)
                : WatchGlowSegmentComposer.fallbackWindowUUID(sessionID: session, windowIndex: index, itemIDs: [clip])
            let item = try XCTUnwrap(queued[id])
            let parts = item.manifest.payloadParts
            let bytes = try spool.payloadData(for: XCTUnwrap(parts.first), in: item)
            XCTAssertEqual(try JSONDecoder().decode(Part.self, from: bytes).items.map(\.data), [wav])
            let end = try spool.payloadData(for: XCTUnwrap(parts.last), in: item)
            let finish = try XCTUnwrap(JSONSerialization.jsonObject(with: end) as? [String: Any])
            XCTAssertEqual(finish["duration_ms"] as? Int, 3_000)
            if !sealed {
                _ = try self.writePendingSeal(seal, root: root)
                await WatchGlowSegmentComposer(rootURL: root, transferEngine: engine).compose(sessionID: session)
                let count = await engine.queuedItems.count
                XCTAssertEqual(count, queued.count)
            }
        }
    }

    func testUnsealedOpeningSurvivesLaterWindowLeavingTheInboxBeforeTimeout() async throws {
        let root = try self.scratch()
        let (engine, _) = self.makeEngine(root: root)
        try await engine.initialize()
        let session = UUID().uuidString.lowercased()
        let wav = try GlowWAVCodec.encode(pcm: Data(repeating: 0x55, count: 32_000), sampleOffset: 0)
        for index in 0...1 {
            let clip = UUID().uuidString.lowercased()
            let opened = index == 0 ? "2026-12-20T23:59:59.000-07:00" : "2026-12-21T00:00:00.000-07:00"
            let meta = WatchGlowVoiceClipMeta(id: clip, sessionID: session, windowIndex: index, openedAt: opened,
                atMs: 0, sampleOffset: 0, durationMs: 1_000, byteCount: wav.count)
            _ = try self.writePendingVoice(meta: meta, wavData: wav, root: root)
            if index == 1 {
                let seal = WatchGlowSessionSeal(id: UUID().uuidString.lowercased(), sessionID: session,
                    windowIndex: index, isFinal: true, openedAt: opened,
                    closedAt: "2026-12-21T00:00:01.000-07:00", durationMs: 3_000,
                    expectedNoteIDs: [], expectedClipIDs: [clip], hasVoice: true)
                _ = try self.writePendingSeal(seal, root: root)
            }
        }
        await WatchGlowSegmentComposer(rootURL: root, transferEngine: engine).composeAllPending()
        let firstPass = await engine.queuedItems
        XCTAssertEqual(Array(firstPass.keys), [WatchGlowSegmentComposer.sealedWindowUUID(sessionID: session, windowIndex: 1)])
        let later = WatchGlowSegmentComposer(rootURL: root, transferEngine: engine, clock: { Date().addingTimeInterval(301) })
        await later.composeAllPending()
        let count = await engine.queuedItems.count
        XCTAssertEqual(count, 2)
    }

    func testOpeningClipArrivingAfterItsSealTimedOutStillBelongsToTheSplit() async throws {
        let root = try self.scratch()
        let (engine, _) = self.makeEngine(root: root)
        try await engine.initialize()
        let session = UUID().uuidString.lowercased()
        let clip = UUID().uuidString.lowercased()
        let opened = "2026-12-20T23:59:59.000-07:00"
        let seal = WatchGlowSessionSeal(id: UUID().uuidString.lowercased(), sessionID: session,
            windowIndex: 0, isFinal: false, openedAt: opened,
            closedAt: "2026-12-21T00:00:00.000-07:00", durationMs: 1_000,
            expectedNoteIDs: [], expectedClipIDs: [clip], hasVoice: true)
        let file = try self.writePendingSeal(seal, root: root)
        let later = Date().addingTimeInterval(301)
        await WatchGlowSegmentComposer(rootURL: root, transferEngine: engine, clock: { later }).composeAllPending()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let wav = try GlowWAVCodec.encode(pcm: Data(repeating: 0x55, count: 32_000), sampleOffset: 0)
        let meta = WatchGlowVoiceClipMeta(id: clip, sessionID: session, windowIndex: 0, openedAt: opened,
            atMs: 0, sampleOffset: 0, durationMs: 1_000, byteCount: wav.count)
        _ = try self.writePendingVoice(meta: meta, wavData: wav, root: root)
        await WatchGlowSegmentComposer(rootURL: root, transferEngine: engine, clock: { Date().addingTimeInterval(301) }).composeAllPending()
        let queued = await engine.queuedItems
        XCTAssertEqual(Array(queued.keys), [WatchGlowSegmentComposer.fallbackWindowUUID(
            sessionID: session, windowIndex: 0, itemIDs: [clip])])
    }

    func testSplitWaitsForDurableEvidenceWithoutBlockingAnotherGlow() async throws {
        let root = try self.scratch()
        let (engine, _) = self.makeEngine(root: root)
        try await engine.initialize()
        let session = UUID().uuidString.lowercased()
        let opened = "2026-12-21T00:00:00.000-07:00"
        let wav = try GlowWAVCodec.encode(pcm: Data(repeating: 0x55, count: 32_000), sampleOffset: 0)
        func stage(_ id: String, _ index: Int, sealed: Bool) throws -> URL {
            let clip = UUID().uuidString.lowercased()
            let meta = WatchGlowVoiceClipMeta(id: clip, sessionID: id, windowIndex: index, openedAt: opened,
                atMs: 0, sampleOffset: 0, durationMs: 1_000, byteCount: wav.count)
            if sealed {
                let seal = WatchGlowSessionSeal(id: UUID().uuidString.lowercased(), sessionID: id,
                    windowIndex: index, isFinal: true, openedAt: opened,
                    closedAt: "2026-12-21T00:00:03.000-07:00", durationMs: 3_000,
                    expectedNoteIDs: [], expectedClipIDs: [clip], hasVoice: true)
                _ = try self.writePendingSeal(seal, root: root)
            }
            return try self.writePendingVoice(meta: meta, wavData: wav, root: root)
        }
        let ledger = root.appendingPathComponent(WatchGlowSegmentComposer.composedLedgerFileName)
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
        let first = try stage(session, 0, sealed: false)
        let last = try stage(session, 1, sealed: true)
        let unrelated = try stage(UUID().uuidString.lowercased(), 0, sealed: true)
        let replay = try Data(contentsOf: unrelated)
        let composer = WatchGlowSegmentComposer(rootURL: root, transferEngine: engine)
        await composer.composeAllPending()
        // The unrelated item was queued. Even without a writable ledger, a
        // replay in the same process is recognized before the unsealed timeout.
        try FileManager.default.createDirectory(at: unrelated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try replay.write(to: unrelated)
        await composer.composeAllPending()
        XCTAssertFalse(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: last.path))
        let before = await engine.queuedItems.count
        XCTAssertEqual(before, 1)
        try FileManager.default.removeItem(at: ledger)
        await WatchGlowSegmentComposer(rootURL: root, transferEngine: engine).composeAllPending()
        XCTAssertFalse(FileManager.default.fileExists(atPath: last.path))
        let later = WatchGlowSegmentComposer(rootURL: root, transferEngine: engine, clock: { Date().addingTimeInterval(301) })
        await later.composeAllPending()
        let after = await engine.queuedItems.count
        XCTAssertEqual(after, 3)
    }

    func testTimeoutFallbackThenLateClipAndSealDeliverWithoutConflictOrStall() async throws {
        let root = try self.scratch()
        let (engine, _) = self.makeEngine(root: root)
        try await engine.initialize()

        let nowLock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_797_850_000))
        let composer = WatchGlowSegmentComposer(
            rootURL: root,
            transferEngine: engine,
            unsealedTimeoutSeconds: 300,
            clock: { nowLock.withLock { $0 } }
        )

        let sessionID = UUID().uuidString.lowercased()
        let noteID = UUID().uuidString.lowercased()
        let clipID = UUID().uuidString.lowercased()

        let noteURL = try self.writePendingNote(
            WatchGlowTappedNoteEnvelope(
                id: noteID, sessionID: sessionID, windowIndex: 0,
                openedAt: "2026-12-20T10:00:00.000-07:00", tappedAt: "2026-12-20T10:00:02.000-07:00",
                atMs: 2_000, text: "i feel calm", category: .feel, parts: ["feel", "calm"]
            ),
            root: root
        )
        // Before 300 s timeout -> stays pending, not composed yet.
        try FileManager.default.setAttributes(
            [.modificationDate: nowLock.withLock { $0 }.addingTimeInterval(-100)],
            ofItemAtPath: noteURL.path
        )
        await composer.compose(sessionID: sessionID)
        let queuedCount0 = await engine.queuedItems.count
        XCTAssertEqual(queuedCount0, 0)

        // Past 300 s timeout -> composes note under fallback UUID with X-Solstone-Glow-Session.
        nowLock.withLock { $0 = $0.addingTimeInterval(350) }
        await composer.compose(sessionID: sessionID)
        let fallback1 = WatchGlowSegmentComposer.fallbackWindowUUID(sessionID: sessionID, windowIndex: 0, itemIDs: [noteID])
        let rawFirstQueued = await engine.queuedItems[fallback1]
        let firstQueued = try XCTUnwrap(rawFirstQueued)
        XCTAssertEqual(firstQueued.manifest.glowSession?.uuidString.lowercased(), sessionID)

        // Late clip + seal arrive -> immediately composes ONLY [clipID] under a DISTINCT fallback UUID
        // without waiting another 5 minutes and without colliding with fallback1!
        let wav4s = try GlowWAVCodec.encode(pcm: Data(repeating: 0x33, count: 64_000 * 2), sampleOffset: 0)
        _ = try self.writePendingVoice(
            meta: WatchGlowVoiceClipMeta(
                id: clipID, sessionID: sessionID, windowIndex: 0,
                openedAt: "2026-12-20T10:00:00.000-07:00", atMs: 0, sampleOffset: 0,
                durationMs: 4_000, byteCount: wav4s.count
            ),
            wavData: wav4s,
            root: root
        )
        _ = try self.writePendingSeal(
            WatchGlowSessionSeal(
                id: UUID().uuidString.lowercased(), sessionID: sessionID, windowIndex: 0,
                isFinal: true, openedAt: "2026-12-20T10:00:00.000-07:00", closedAt: "2026-12-20T10:00:04.000-07:00",
                durationMs: 4_000, expectedNoteIDs: [noteID], expectedClipIDs: [clipID], hasVoice: true
            ),
            root: root
        )
        await composer.compose(sessionID: sessionID)

        let fallback2 = WatchGlowSegmentComposer.fallbackWindowUUID(sessionID: sessionID, windowIndex: 0, itemIDs: [clipID])
        XCTAssertNotEqual(fallback1, fallback2)
        let rawSecondQueued = await engine.queuedItems[fallback2]
        let secondQueued = try XCTUnwrap(rawSecondQueued)
        XCTAssertEqual(secondQueued.manifest.glowSession?.uuidString.lowercased(), sessionID)
    }

    // MARK: - 4. Pre-upgrade lane isolation, GlowSession.unsendableCount & dispatchGlow multi-part meta preservation

    @MainActor
    func testPreUpgradeWatchGlowNeverBlocksPhoneGlowAndUpgradeWakesWatchLane() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }
        let root = try self.scratch()

        let deliveredIDs = OSAllocatedUnfairLock(initialState: [String]())
        let withdrawnCount = OSAllocatedUnfairLock(initialState: 0)
        let supportsWatchGlow = OSAllocatedUnfairLock(initialState: false)

        TransferURLProtocol.handler = { request, body in
            let obj = try JSONSerialization.jsonObject(with: body) as! [String: Any]
            let id = obj["id"] as! String
            var receipt: [String: Any] = ["id": id, "sha256": GlowWire.digest(body)]
            if let index = obj["index"] {
                receipt["index"] = index
            } else {
                deliveredIDs.withLock { $0.append(id) }
            }
            return (transferTestResponse(for: request, statusCode: 201), try JSONSerialization.data(withJSONObject: receipt))
        }

        let endpoint = TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7071")!,
            port: 7071,
            dispatchOwner: TransferDispatchOwner(pairingGeneration: 1, ownerID: UUID(), credentialCID: "test")
        )
        let calendarGate = CalendarTransfer.makeGate(read: { _ in .read(version: "2.0.0", capabilities: ["glow"]) })
        let watchGlowGate = SourceCapabilityGate(
            sourceKey: "glow",
            capability: "glow_watch",
            read: { _ in
                supportsWatchGlow.withLock { $0 }
                    ? .read(version: "2.1.0", capabilities: ["glow", "glow_watch"])
                    : .read(version: "2.0.0", capabilities: ["glow"])
            }
        )
        let mirror = TransferStatusMirror()
        let (engine, _) = self.makeEngine(
            root: root,
            mirror: mirror,
            endpoint: endpoint,
            sourceGate: SafariBrowserSourceGate(calendar: calendarGate, watchGlow: watchGlowGate),
            glowCapability: { _ in true },
            watchGlowCapability: { _ in supportsWatchGlow.withLock { $0 } },
            glowWithdrawn: { _ in withdrawnCount.withLock { $0 += 1 } }
        )
        let glowSession = GlowSession(engine: engine, mirror: mirror)
        await watchGlowGate.connect(
            wake: { await engine.kick() },
            publish: { capability in
                Task { @MainActor in
                    glowSession.noteWatchGlowCapability(capability)
                }
            }
        )
        try await engine.start()

        // Enqueue an OLDER Watch Glow first, then a NEWER Phone Glow.
        let olderDate = Date(timeIntervalSince1970: 1_797_850_000)
        let newerDate = olderDate.addingTimeInterval(30)

        let watchID = UUID()
        let watchDir = root.appendingPathComponent("watch-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDir, withIntermediateDirectories: true)
        var watchBuilder = GlowWire.Builder(id: watchID, directory: watchDir)
        let noteBytes = Data(#"{"at_ms":0,"category":"feel","id":"22222222-2222-4222-8222-222222222222","parts":["feel","calm"],"text":"i feel calm","via_recent":false}"#.utf8)
        try watchBuilder.appendNotes(noteBytes)
        let watchManifest = try watchBuilder.finish(
            opened: olderDate,
            timestamp: "2026-12-20T10:00:00.000-07:00",
            duration: 0,
            device: .watch
        )
        _ = try await engine.enqueueIfAbsent(manifest: watchManifest, payloadFileURLs: watchBuilder.files)

        let phoneID = UUID()
        let phoneDir = root.appendingPathComponent("phone-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: phoneDir, withIntermediateDirectories: true)
        var phoneBuilder = GlowWire.Builder(id: phoneID, directory: phoneDir)
        try phoneBuilder.append(GlowWire.Writing(typing_ms: [[0, 1000]], text: "hello from phone"))
        let phoneManifest = try phoneBuilder.finish(
            opened: newerDate,
            timestamp: "2026-12-20T10:00:30.000-07:00",
            duration: 1_000,
            device: nil
        )
        _ = try await engine.enqueueIfAbsent(manifest: phoneManifest, payloadFileURLs: phoneBuilder.files)

        // Phone glow must deliver cleanly while older Watch Glow stays held on pre-upgrade journal!
        try await transferTestWaitFor("phone glow delivers without head-of-line block", timeout: .seconds(10)) {
            deliveredIDs.withLock { $0.contains(phoneID.uuidString.lowercased()) }
        }
        try await transferTestWaitFor("watch glow marked unsendable on pre-upgrade journal", timeout: .seconds(5)) {
            await MainActor.run { glowSession.unsendableCount == 1 }
        }
        let queuedWatch = await engine.queuedItems[watchID]
        XCTAssertNotNil(queuedWatch, "watch glow stays queued while journal lacks glow_watch")
        XCTAssertEqual(withdrawnCount.withLock { $0 }, 0, "pre-upgrade journal must never trigger glowWithdrawn")

        // Upgrade journal to advertise glow_watch -> journalChanged wakes watchGlowGate and delivers Watch Glow!
        supportsWatchGlow.withLock { $0 = true }
        await watchGlowGate.journalChanged(identity: "journal-1", version: "2.1.0")
        // The stub sees the request before the engine can process its receipt.
        try await transferTestWaitFor("upgraded journal receives held watch glow and the queue clears", timeout: .seconds(10)) {
            guard deliveredIDs.withLock({ $0.contains(watchID.uuidString.lowercased()) }) else { return false }
            return await engine.queuedItems[watchID] == nil
        }
        await engine.pause()
    }

    @MainActor
    func testDispatchGlowPreservesDeviceWatchAcrossMultiPartProgressAndReset() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }
        let root = try self.scratch()

        let resetOnce = OSAllocatedUnfairLock(initialState: false)
        let delivered = OSAllocatedUnfairLock(initialState: false)
        let observedDeviceAfterPartZeroAdvance = OSAllocatedUnfairLock(initialState: false)
        let observedDeviceAfterResetRewrite = OSAllocatedUnfairLock(initialState: false)

        let watchID = UUID()
        let sessionID = UUID()
        let stageDir = root.appendingPathComponent("multi-part", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        var builder = GlowWire.Builder(id: watchID, directory: stageDir)
        let wav60sA = try GlowWAVCodec.encode(pcm: Data(repeating: 0x05, count: GlowWAVCodec.maxPCMBytesPerClip), sampleOffset: 0)
        let wav60sB = try GlowWAVCodec.encode(pcm: Data(repeating: 0x06, count: GlowWAVCodec.maxPCMBytesPerClip), sampleOffset: GlowWAVCodec.maxSamplesPerClip)
        try builder.append(GlowWire.Item(kind: .voice, at_ms: 0, data: wav60sA))
        try builder.append(GlowWire.Item(kind: .voice, at_ms: 60_000, data: wav60sB))
        let noteBytes = Data(#"{"at_ms":120000,"category":"feel","id":"33333333-3333-4333-8333-333333333333","parts":["feel","calm"],"text":"i feel calm","via_recent":false}"#.utf8)
        try builder.appendNotes(noteBytes)
        var manifest = try builder.finish(
            opened: Date(),
            timestamp: "2026-12-20T10:00:00.000-07:00",
            duration: 120_000,
            device: .watch
        )
        manifest.meta = .object([
            "device": .string("watch"),
            "session": .string(sessionID.uuidString.lowercased()),
        ])
        XCTAssertGreaterThanOrEqual(manifest.payloadParts.count, 3, "needs >= 2 parts + finish to exercise progress meta")

        let (engine, spool) = self.makeEngine(root: root)
        let queuedItemDir = spool.queuedDirectoryURL
            .appendingPathComponent(watchID.uuidString, isDirectory: true)
        TransferURLProtocol.handler = { request, body in
            let obj = try JSONSerialization.jsonObject(with: body) as! [String: Any]
            let id = obj["id"] as! String
            if let index = obj["index"] as? Int {
                if index == 1 {
                    // Inspect rewritten spool manifest AFTER part 0 committed (`next == 1`).
                    if let current = try? spool.readManifest(in: queuedItemDir),
                       case let .object(meta) = current.meta,
                       case let .int(nextIndex) = meta["next"],
                       nextIndex == 1,
                       current.isWatchGlow {
                        observedDeviceAfterPartZeroAdvance.withLock { $0 = true }
                    }
                    let shouldReset = resetOnce.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldReset {
                        let err = try JSONSerialization.data(withJSONObject: ["reason_code": "glow_incomplete"])
                        return (transferTestResponse(for: request, statusCode: 409), err)
                    }
                } else if index == 0, resetOnce.withLock({ $0 }) {
                    // Inspect rewritten spool manifest AFTER 409 glow_incomplete reset (`next == 0`).
                    if let current = try? spool.readManifest(in: queuedItemDir),
                       case let .object(meta) = current.meta,
                       case let .int(nextIndex) = meta["next"],
                       nextIndex == 0,
                       current.isWatchGlow {
                        observedDeviceAfterResetRewrite.withLock { $0 = true }
                    }
                }
                let receipt: [String: Any] = ["id": id, "index": index, "sha256": GlowWire.digest(body)]
                return (transferTestResponse(for: request, statusCode: 201), try JSONSerialization.data(withJSONObject: receipt))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Solstone-Glow-Session"), sessionID.uuidString.lowercased())
            delivered.withLock { $0 = true }
            let receipt: [String: Any] = ["id": id, "sha256": GlowWire.digest(body)]
            return (transferTestResponse(for: request, statusCode: 201), try JSONSerialization.data(withJSONObject: receipt))
        }

        try await engine.start()
        _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: builder.files)

        try await transferTestWaitFor("multi-part watch glow completes after 409 glow_incomplete reset", timeout: .seconds(15)) {
            delivered.withLock { $0 }
        }
        XCTAssertTrue(resetOnce.withLock { $0 })
        XCTAssertTrue(observedDeviceAfterPartZeroAdvance.withLock { $0 }, "part-0 progress rewrite must preserve device=watch")
        XCTAssertTrue(observedDeviceAfterResetRewrite.withLock { $0 }, "409 glow_incomplete reset rewrite must preserve device=watch")
        await engine.pause()
    }

    @MainActor
    func testDispatchGlowMidConnectionWatchCapabilityFalseHoldsQueuedWithoutWithdrawalOrSpin() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }
        let root = try self.scratch()

        let watchID = UUID()
        let stageDir = root.appendingPathComponent("watch-preupgrade-direct", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        var builder = GlowWire.Builder(id: watchID, directory: stageDir)
        let noteBytes = Data(#"{"at_ms":0,"category":"feel","id":"44444444-4444-4444-8444-444444444444","parts":["feel","calm"],"text":"i feel calm","via_recent":false}"#.utf8)
        try builder.appendNotes(noteBytes)
        var manifest = try builder.finish(
            opened: Date(),
            timestamp: "2026-12-20T10:00:00.000-07:00",
            duration: 1_000,
            device: .watch
        )
        manifest.meta = .object([
            "device": .string("watch"),
            "session": .string(UUID().uuidString.lowercased()),
        ])

        let withdrawnCount = OSAllocatedUnfairLock(initialState: 0)
        let capabilityCheckCount = OSAllocatedUnfairLock(initialState: 0)
        let networkCalls = OSAllocatedUnfairLock(initialState: 0)

        let (engine, _) = self.makeEngine(
            root: root,
            sourceGate: nil,
            glowCapability: { _ in true },
            watchGlowCapability: { _ in
                capabilityCheckCount.withLock { $0 += 1 }
                return false
            },
            glowWithdrawn: { _ in
                withdrawnCount.withLock { $0 += 1 }
            }
        )
        TransferURLProtocol.handler = { request, _ in
            networkCalls.withLock { $0 += 1 }
            return (transferTestResponse(for: request, statusCode: 500), Data())
        }

        try await engine.start()
        _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: builder.files)

        try await transferTestWaitFor("dispatchGlow checks watchGlowCapability at least once", timeout: .seconds(5)) {
            capabilityCheckCount.withLock { $0 >= 1 }
        }
        try await Task.sleep(for: .milliseconds(350))

        XCTAssertEqual(withdrawnCount.withLock { $0 }, 0, "watchGlowCapability == false must NOT trigger glowWithdrawn")
        XCTAssertEqual(networkCalls.withLock { $0 }, 0, "watch glow must not hit HTTP while watchGlowCapability is false")
        let checks = capabilityCheckCount.withLock { $0 }
        XCTAssertLessThanOrEqual(checks, 2, "transient backoff must prevent tight spin when watchGlowCapability is false")
        let persistedItem = await engine.queuedItems[watchID]
        let persisted = try XCTUnwrap(persistedItem, "pre-upgrade watch glow must remain queued, not failed/withdrawn")
        XCTAssertNotNil(persisted.manifest.nextAttemptAt, "backoff timer must be scheduled")
        await engine.pause()
    }
}
