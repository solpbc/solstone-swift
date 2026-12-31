// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import os
import XCTest

nonisolated final class WatchGlowInboxAndCoexistenceTests: XCTestCase {
    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-glow-inbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func validNoteEnvelope(
        id: String = UUID().uuidString.lowercased(),
        sessionID: String = UUID().uuidString.lowercased(),
        parts: [String] = ["moment", "i_m_with"],
        category: WatchGlowTappedCategory = .moment,
        text: String = "i'm with Maya",
        word: WatchGlowTappedWord? = WatchGlowTappedWord(kind: .person, value: "Maya")
    ) -> WatchGlowTappedNoteEnvelope {
        WatchGlowTappedNoteEnvelope(
            id: id,
            sessionID: sessionID,
            windowIndex: 0,
            openedAt: "2026-12-20T10:00:00.000-07:00",
            tappedAt: "2026-12-20T10:00:12.400-07:00",
            atMs: 12_400,
            text: text,
            category: category,
            parts: parts,
            word: word,
            viaRecent: false
        )
    }

    // MARK: - WatchJournalVersion compatibility, relaunch persistence & negative twin

    @MainActor
    func testWatchJournalVersionPreChangeJSONRelaunchPersistenceAndNegativeTwin() throws {
        let suite = "watch-jv-glow-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Literal pre-change JSON (no glowSupported/watchGlowSupported/glowCapabilitiesLive) decodes cleanly.
        let legacyJSON = Data("""
        {
          "revision": 1,
          "identity": "journal-A",
          "version": "2.0.0",
          "current": true
        }
        """.utf8)
        let state = WatchJournalVersionState(defaults: defaults)
        var identityChanges = 0
        var withdrawals = 0
        state.onPairingIdentityChanged = { _, _ in identityChanges += 1 }
        state.onGlowSupportWithdrawn = { withdrawals += 1 }

        state.receive(legacyJSON, live: false)
        XCTAssertEqual(state.version, "2.0.0")
        XCTAssertFalse(state.glowSupported)
        XCTAssertFalse(state.watchGlowSupported)
        XCTAssertEqual(identityChanges, 1)
        XCTAssertEqual(withdrawals, 0)

        // 2. Receive live glow support, then a newer-revision payload omitting nil glow fields:
        //    merged values MUST persist across a fresh WatchJournalVersionState relaunch!
        let supportedPayload = WatchJournalVersionPayload(
            revision: 2,
            identity: "journal-A",
            version: "2.0.1",
            current: true,
            nonce: nil,
            versionObservedAt: 1_797_800_000,
            journalOS: nil,
            journalOSVersion: nil,
            journalArch: nil,
            journalBuild: nil,
            glowSupported: true,
            watchGlowSupported: true,
            glowCapabilitiesLive: true
        )
        state.receive(try JSONEncoder().encode(supportedPayload), live: false)
        XCTAssertTrue(state.glowSupported)
        XCTAssertTrue(state.watchGlowSupported)

        let offlineLaterRevision = WatchJournalVersionPayload(
            revision: 3,
            identity: "journal-A",
            version: "2.0.1",
            current: true,
            nonce: nil,
            versionObservedAt: 1_797_800_100,
            journalOS: nil,
            journalOSVersion: nil,
            journalArch: nil,
            journalBuild: nil,
            glowSupported: nil,
            watchGlowSupported: nil,
            glowCapabilitiesLive: false
        )
        state.receive(try JSONEncoder().encode(offlineLaterRevision), live: false)
        XCTAssertTrue(state.glowSupported)
        XCTAssertTrue(state.watchGlowSupported)
        XCTAssertEqual(withdrawals, 0)

        // Fresh state simulates Watch app relaunch from UserDefaults.
        let relaunched = WatchJournalVersionState(defaults: defaults)
        XCTAssertTrue(relaunched.glowSupported)
        XCTAssertTrue(relaunched.watchGlowSupported)

        // 3. Negative twin: JournalVersionMetadata.isCurrent == true with glowCapabilitiesLive == false
        //    and glowSupported == false MUST NOT trigger confirmed withdrawal purge!
        var relaunchedWithdrawals = 0
        relaunched.onGlowSupportWithdrawn = { relaunchedWithdrawals += 1 }
        let cachedFalseNotLive = WatchJournalVersionPayload(
            revision: 4,
            identity: "journal-A",
            version: "2.0.1",
            current: true,
            nonce: nil,
            versionObservedAt: 1_797_800_200,
            journalOS: nil,
            journalOSVersion: nil,
            journalArch: nil,
            journalBuild: nil,
            glowSupported: false,
            watchGlowSupported: false,
            glowCapabilitiesLive: false
        )
        relaunched.receive(try JSONEncoder().encode(cachedFalseNotLive), live: false)
        XCTAssertEqual(relaunchedWithdrawals, 0)

        // 4. Confirmed live withdrawal (glowCapabilitiesLive == true && glowSupported == false) DOES trigger purge!
        let confirmedWithdrawal = WatchJournalVersionPayload(
            revision: 5,
            identity: "journal-A",
            version: "2.0.1",
            current: true,
            nonce: nil,
            versionObservedAt: 1_797_800_300,
            journalOS: nil,
            journalOSVersion: nil,
            journalArch: nil,
            journalBuild: nil,
            glowSupported: false,
            watchGlowSupported: false,
            glowCapabilitiesLive: true
        )
        relaunched.receive(try JSONEncoder().encode(confirmedWithdrawal), live: false)
        XCTAssertEqual(relaunchedWithdrawals, 1)
    }

    // MARK: - LiveWatchConnectivitySession kind preservation & diagnostics coexistence

    @MainActor
    func testFileTransferCompletionPreservesKindAndDiagnosticsExcludesWatchGlowTransfers() async throws {
        // 1. LiveWatchConnectivitySession.fileTransferCompletion preserves `kind` even without `"id"`.
        let wordsCompletion = LiveWatchConnectivitySession.fileTransferCompletion(
            metadata: ["kind": WatchGlowRelayKind.glowWords, "rev": "abc"],
            fileURL: URL(fileURLWithPath: "/mock/words.sgw"),
            error: nil
        )
        XCTAssertEqual(wordsCompletion.kind, WatchGlowRelayKind.glowWords)
        XCTAssertEqual(wordsCompletion.segmentIDState, .missing)

        let noteID = UUID()
        let glowCompletion = LiveWatchConnectivitySession.fileTransferCompletion(
            metadata: ["kind": WatchGlowRelayKind.note, "id": noteID.uuidString.lowercased()],
            fileURL: URL(fileURLWithPath: "/mock/note.bin"),
            error: nil
        )
        XCTAssertEqual(glowCompletion.kind, WatchGlowRelayKind.note)
        XCTAssertEqual(glowCompletion.segmentID, noteID)

        // 2. Full WatchRelaySender + WatchRelayDiagnosticsCollector coexistence with active Watch Glow transfers.
        let root = try self.scratch()
        let paths = WatchCaptureStoragePaths(rootURL: root.appendingPathComponent("watch-capture", isDirectory: true))
        let storageActor = WatchCaptureStorageActor(paths: paths, fileWriter: FoundationWatchFileWriter())
        try await storageActor.prepareRoot()

        let session = MockWatchConnectivitySession()
        session.activationState = .activated
        session.isReachable = true
        session.seedOutstandingTransfer(id: UUID(), kind: WatchGlowRelayKind.note)
        session.seedOutstandingTransfer(id: UUID(), kind: WatchGlowRelayKind.voice)
        session.seedOutstandingTransfer(id: nil, idState: .missing, kind: WatchGlowRelayKind.glowWords)

        let sender = WatchRelaySender(paths: paths, storageActor: storageActor, session: session)
        await sender.requestDrain(trigger: .connectivityActivation)
        XCTAssertTrue(session.cancelledSegmentIDs.isEmpty, "WatchRelaySender must cancel 0 Watch Glow transfers")

        let collector = WatchRelayDiagnosticsCollector(
            paths: paths,
            storageActor: storageActor,
            session: session,
            environmentProvider: MockWatchRelayDiagnosticsEnvironmentProvider()
        )
        let rawEnvelopeData = await collector.makeEnvelopeData(asOf: Date(timeIntervalSince1970: 1_797_830_000))
        let envelopeData = try XCTUnwrap(rawEnvelopeData)
        let decoded = WatchRelayDiagnosticsEnvelope.decodeResult(from: envelopeData)
        let payload = try XCTUnwrap(decoded.payload)
        let appleQueue = try XCTUnwrap(payload.appleQueue.value)
        XCTAssertEqual(appleQueue.outstandingFileTransferCount, 0)
        XCTAssertTrue(payload.observedFileTransfers.isEmpty)
        XCTAssertEqual(appleQueue.reconciliation.orphaned, 0)
        XCTAssertEqual(appleQueue.reconciliation.unparseable, 0)
    }

    // MARK: - WatchGlowInbox pre-activation routing, validation & negative twins

    /// The watch deletes its only copy on the acknowledgement.
    @MainActor
    func testANoteIsAcknowledgedOnlyOnceItIsSafeOnThisDevice() async throws {
        let root = try self.scratch()
        let session = MockWatchConnectivitySession()
        let failing = OSAllocatedUnfairLock<String?>(initialState: nil)
        let flushed = OSAllocatedUnfairLock<[String]>(initialState: [])
        let inbox = try WatchGlowInbox(
            session: session,
            rootURL: root.appendingPathComponent("inbox", isDirectory: true),
            ageGate: AgeSignalGate(isEnabled: false, store: .appGroup),
            flush: { url in
                let name = url.lastPathComponent
                if let bad = failing.withLock({ $0 }), name == bad { throw CocoaError(.fileWriteUnknown) }
                flushed.withLock { $0.append(name) }
            }
        )
        let note = self.validNoteEnvelope()
        func deliver() async throws {
            let url = root.appendingPathComponent("incoming-\(UUID().uuidString).bin")
            try JSONEncoder().encode(note).write(to: url)
            await inbox.receiveFile(url, metadata: [WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.note, "id": note.id])
        }
        func acknowledged() -> [String] { session.transferredUserInfos.compactMap(WatchGlowACK.decodeID(from:)) }

        // The file, then the folders that lead to it.
        let pending = inbox.pendingDirectory(forSessionID: note.sessionID)
        for name in ["\(note.id).note", pending.lastPathComponent, pending.deletingLastPathComponent().lastPathComponent] {
            failing.withLock { $0 = name }
            try await deliver()
            XCTAssertEqual(acknowledged(), [], name)
        }
        failing.withLock { $0 = nil }
        flushed.withLock { $0 = [] }
        try await deliver()
        XCTAssertEqual(acknowledged(), [note.id])
        XCTAssertEqual(flushed.withLock { $0.first }, "\(note.id).note")
        XCTAssertEqual(flushed.withLock { $0.count }, 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pending.path), ["\(note.id).note"])
    }

    @MainActor
    func testPreActivationPipelineRoutingValidationAgeGateAndIdempotency() async throws {
        let root = try self.scratch()
        let session = MockWatchConnectivitySession()
        session.isSupported = true
        session.isReachable = true
        let spool = TransferSpool(rootURL: root.appendingPathComponent("spool", isDirectory: true))
        let engine = TransferEngine(
            spool: spool,
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline"))
        )
        let mirror = TransferStatusMirror()
        let enqueuer = ObserverAudioTransferEnqueuer(engine: engine)
        let facts = WatchSourceFacts(defaults: UserDefaults(suiteName: "inbox-facts-\(UUID().uuidString)")!)

        let inboxRoot = root.appendingPathComponent("WatchGlowRelay", isDirectory: true)
        let receiverRoot = root.appendingPathComponent("WatchRelay", isDirectory: true)
        let drainRoot = root.appendingPathComponent("WatchDrain", isDirectory: true)
        let ledgerURL = root.appendingPathComponent("ledger.json")

        let allowSuite = "age-allow-\(UUID().uuidString)"
        let allowStore = AgeSignalStore(suiteName: allowSuite)
        allowStore.saveOutcome(.run)
        defer { UserDefaults(suiteName: allowSuite)?.removePersistentDomain(forName: allowSuite) }

        let pipeline = makeWatchPhonePipeline(
            transferEngine: engine,
            transferStatusMirror: mirror,
            transferEnqueuer: enqueuer,
            watchConnectivitySession: session,
            watchSourceFacts: facts,
            ledgerFileURL: ledgerURL,
            drainStagingRootURL: drainRoot,
            receiverStagingRootURL: receiverRoot,
            watchGlowInboxRootURL: inboxRoot,
            watchGlowAgeGate: AgeSignalGate(isEnabled: true, store: allowStore)
        )
        let inbox = try XCTUnwrap(pipeline.watchGlowInbox)
        let receiver = try XCTUnwrap(pipeline.watchRelayReceiver)

        var receivedSessions: [String] = []
        inbox.onItemReceived = { receivedSessions.append($0) }

        // 1. Valid watch_glow_note persists under pending/<session_id>/<id>.note and sends watch_glow_ack.
        let note = self.validNoteEnvelope()
        let noteURL = root.appendingPathComponent("incoming-note.bin")
        try JSONEncoder().encode(note).write(to: noteURL)
        session.deliverFile(noteURL, metadata: [
            WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.note,
            "id": note.id,
        ])
        try await Task.sleep(for: .milliseconds(50))

        let committedNote = inbox.pendingDirectory(forSessionID: note.sessionID)
            .appendingPathComponent("\(note.id).note")
        XCTAssertTrue(FileManager.default.fileExists(atPath: committedNote.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: noteURL.path))
        XCTAssertEqual(receivedSessions, [note.sessionID])
        XCTAssertNil(receiver.lastStagingError)
        let ackIDs = session.transferredUserInfos.compactMap(WatchGlowACK.decodeID(from:))
        XCTAssertEqual(ackIDs, [note.id])

        // 2. Duplicate replay re-sends watch_glow_ack without triggering duplicate ingestion.
        let dupURL = root.appendingPathComponent("incoming-note-dup.bin")
        try JSONEncoder().encode(note).write(to: dupURL)
        session.deliverFile(dupURL, metadata: [
            WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.note,
            "id": note.id,
        ])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(session.transferredUserInfos.compactMap(WatchGlowACK.decodeID(from:)).count, 2)
        XCTAssertEqual(receivedSessions.count, 1)

        // 3. Valid watch_glow_voice persists under pending/<session_id>/<id>.voice and ACKs.
        let wav = try GlowWAVCodec.encode(pcm: Data(repeating: 1, count: 32_000), sampleOffset: 0)
        let clipID = UUID().uuidString.lowercased()
        let clipMeta = WatchGlowVoiceClipMeta(
            id: clipID,
            sessionID: note.sessionID,
            windowIndex: 0,
            openedAt: "2026-12-20T10:00:00.000-07:00",
            atMs: 0,
            sampleOffset: 0,
            durationMs: 1_000,
            byteCount: wav.count
        )
        let voiceURL = root.appendingPathComponent("incoming-voice.bin")
        try WatchGlowVoiceClipCodec.encode(meta: clipMeta, wavData: wav).write(to: voiceURL)
        session.deliverFile(voiceURL, metadata: [
            WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.voice,
            "id": clipID,
        ])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: inbox.pendingDirectory(forSessionID: note.sessionID).appendingPathComponent("\(clipID).voice").path
        ))

        // 4. Negative validation twins: invalid notes and invalid WAV receive 0 ACKs and persist nothing.
        let ackCountBeforeInvalid = session.transferredUserInfos.count
        let badNotes: [WatchGlowTappedNoteEnvelope] = [
            // parts[0] != category
            self.validNoteEnvelope(parts: ["feel", "i_m_with"], category: .moment),
            // text > 256 UTF-16
            self.validNoteEnvelope(text: String(repeating: "x", count: 257)),
            // untrimmed text
            self.validNoteEnvelope(text: " hello "),
            // control char in text
            self.validNoteEnvelope(text: "hello\u{0000}"),
            // empty parts
            self.validNoteEnvelope(parts: []),
            // > 8 parts
            self.validNoteEnvelope(parts: ["moment", "a", "b", "c", "d", "e", "f", "g", "h"]),
            // part > 96 UTF-16
            self.validNoteEnvelope(parts: ["moment", String(repeating: "p", count: 97)]),
            // word.value > 64 UTF-16
            self.validNoteEnvelope(word: WatchGlowTappedWord(kind: .person, value: String(repeating: "w", count: 65))),
            // non-v4 UUID id
            self.validNoteEnvelope(id: "12345678-1234-1234-8234-123456789abc"),
        ]
        for (idx, bad) in badNotes.enumerated() {
            let url = root.appendingPathComponent("bad-note-\(idx).bin")
            try JSONEncoder().encode(bad).write(to: url)
            await inbox.receiveFile(url, metadata: [
                WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.note,
                "id": bad.id,
            ])
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: inbox.pendingDirectory(forSessionID: bad.sessionID).appendingPathComponent("\(bad.id).note").path
            ))
        }
        // Invalid WAV header
        let badVoiceURL = root.appendingPathComponent("bad-voice.bin")
        try Data("SGV1\u{00}\u{00}\u{00}\u{02}{}NOTAWAV".utf8).write(to: badVoiceURL)
        await inbox.receiveFile(badVoiceURL, metadata: [
            WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.voice,
            "id": UUID().uuidString.lowercased(),
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: badVoiceURL.path))
        XCTAssertEqual(session.transferredUserInfos.count, ackCountBeforeInvalid, "Invalid items must receive 0 ACKs")

        // 5. AgeSignalGate held: deletes scratch, keeps nothing, sends 0 ACKs.
        let heldSuite = "age-held-\(UUID().uuidString)"
        let heldStore = AgeSignalStore(suiteName: heldSuite)
        heldStore.saveOutcome(.held)
        defer { UserDefaults(suiteName: heldSuite)?.removePersistentDomain(forName: heldSuite) }
        let heldInbox = try WatchGlowInbox(
            session: session,
            rootURL: root.appendingPathComponent("HeldInbox", isDirectory: true),
            ageGate: AgeSignalGate(isEnabled: true, store: heldStore)
        )
        let heldNote = self.validNoteEnvelope()
        let heldURL = root.appendingPathComponent("held-note.bin")
        try JSONEncoder().encode(heldNote).write(to: heldURL)
        await heldInbox.receiveFile(heldURL, metadata: [
            WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.note,
            "id": heldNote.id,
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: heldURL.path))
        XCTAssertTrue(heldInbox.pendingSessionIDs().isEmpty)
        XCTAssertEqual(session.transferredUserInfos.count, ackCountBeforeInvalid)

        // 6. WatchRelayReceiver standalone guard ignores `kind != nil` without touching lastStagingError or deleting file.
        let standaloneURL = root.appendingPathComponent("standalone-glow.bin")
        try Data([1, 2, 3]).write(to: standaloneURL)
        await receiver.receiveFile(standaloneURL, metadata: [WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.note])
        XCTAssertNil(receiver.lastStagingError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: standaloneURL.path))
    }
}
