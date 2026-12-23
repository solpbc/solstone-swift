// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import Foundation
import os
import SolstoneSmile
import WatchConnectivity
import XCTest

nonisolated final class WatchGlowFoundationTests: XCTestCase {
    private static let sampleRev = "cb746174c6d42978cfc1a322230c055f7c2dd4b4642e23fdde3c22b3bbdfb917"
    private static let validJPEGBase64 = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8A0s8g/9k="

    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-glow-foundation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    // MARK: - 1. SMILe 12-symbol FFI smoke test on watchOS

    func testSolstoneSmileFFISmokeTestLoadsMutatesTextQueuesInputsAndResets() throws {
        let svg = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120" width="120" height="120">
          <rect id="bg" x="0" y="0" width="120" height="120" fill="#f7f4ec"/>
          <circle id="ring" cx="60" cy="60" r="24" fill="#c89443">
            <animate id="tapA" attributeName="r" begin="indefinite" dur="0.4s" values="24;36;24" fill="freeze"/>
          </circle>
          <text id="label" x="60" y="64" text-anchor="middle" fill="#1e1b18">hello</text>
        </svg>
        """.utf8)
        let player = try Player(svg, mode: .strict)
        try player.setText("label", "glow")
        try player.input(0, "tapA", .begin, 0)
        try player.input(16, "ring", .radius, 30)
        player.reset()
        try player.setText("label", "again")
        try player.input(0, "tapA", .begin, 0)
    }

    // MARK: - 2. WatchGlowWordsStore persistence, corruption safety & purge rules

    @MainActor
    func testWatchGlowWordsStorePersistsProtectsSurvivesCorruptionAndPurgesCorrectly() throws {
        let root = try self.scratch()
        let suite = "watch-glow-words-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let jpeg = try XCTUnwrap(Data(base64Encoded: Self.validJPEGBase64))
        let payload = try GlowTypedWordsPayload(
            rev: Self.sampleRev,
            words: [
                GlowTypedWord(word: "maya", kind: .person, display: "Maya", photo: jpeg),
                GlowTypedWord(word: "santa fe", kind: .place, display: "Santa Fe"),
                GlowTypedWord(word: "pottery", kind: .project, display: "Pottery"),
            ]
        )
        let store = WatchGlowWordsStore(directoryURL: root.appendingPathComponent("words", isDirectory: true), defaults: defaults)
        let transferFile = root.appendingPathComponent("in-1.sgw")
        try GlowTypedWordsBinaryCodec.encode(payload).write(to: transferFile)
        XCTAssertTrue(store.receiveFile(at: transferFile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: transferFile.path))
        XCTAssertEqual(store.rev, Self.sampleRev)
        XCTAssertEqual(store.people.count, 1)
        XCTAssertEqual(store.places.count, 1)
        XCTAssertEqual(store.projects.count, 1)
        XCTAssertEqual(store.portraitData(for: "MAYA"), jpeg)

        // Reload from disk succeeds.
        let reloaded = WatchGlowWordsStore(directoryURL: root.appendingPathComponent("words", isDirectory: true), defaults: defaults)
        XCTAssertEqual(reloaded.rev, Self.sampleRev)
        XCTAssertEqual(reloaded.portraitData(for: "maya"), jpeg)

        // Corrupt incoming file leaves prior verified cache intact and removes scratch file.
        let corruptFile = root.appendingPathComponent("corrupt.sgw")
        try Data("BROKEN_SGW_BYTES".utf8).write(to: corruptFile)
        XCTAssertFalse(reloaded.receiveFile(at: corruptFile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptFile.path))
        XCTAssertEqual(reloaded.rev, Self.sampleRev)
        XCTAssertEqual(reloaded.people.count, 1)

        // Offline/cold-start non-live journal version NEVER purges words or guide key.
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)
        let session = WatchGlowStubConnectivitySession()
        let sessionModel = WatchSessionModel(
            session: session,
            relaySender: nil,
            glowWordsStore: reloaded,
            journalVersion: WatchJournalVersionState(defaults: defaults)
        )
        let initialVersion = WatchJournalVersionPayload(
            revision: 1, identity: "journal-A", version: "2.0.0", current: true,
            nonce: nil, versionObservedAt: 100, journalOS: nil, journalOSVersion: nil,
            journalArch: nil, journalBuild: nil, glowSupported: true, watchGlowSupported: true,
            glowCapabilitiesLive: true, glowScene: "garden"
        )
        sessionModel.journalVersion.receive(try JSONEncoder().encode(initialVersion), live: false)
        XCTAssertEqual(sessionModel.journalVersion.glowScene, "garden")
        // First-pair transition (nil -> journal-A) MUST preserve words that arrived over transferFile first.
        XCTAssertEqual(reloaded.rev, Self.sampleRev)
        XCTAssertEqual(reloaded.people.count, 1)
        XCTAssertTrue(defaults.bool(forKey: WatchGlowWordsStore.guideSeenKey))

        let offlineNotLive = WatchJournalVersionPayload(
            revision: 2, identity: "journal-A", version: "2.0.0", current: true,
            nonce: nil, versionObservedAt: 200, journalOS: nil, journalOSVersion: nil,
            journalArch: nil, journalBuild: nil, glowSupported: nil, watchGlowSupported: nil,
            glowCapabilitiesLive: false
        )
        sessionModel.journalVersion.receive(try JSONEncoder().encode(offlineNotLive), live: false)
        // An iPhone that couldn't read its pick sends none, and the watch keeps the last one.
        XCTAssertEqual(sessionModel.journalVersion.glowScene, "garden")
        XCTAssertEqual(WatchJournalVersionState(defaults: defaults).glowScene, "garden", "the pick survives a relaunch")
        XCTAssertEqual(reloaded.rev, Self.sampleRev)
        XCTAssertTrue(defaults.bool(forKey: WatchGlowWordsStore.guideSeenKey))

        // Re-pair (journal-A -> journal-B) MUST purge words, portraits, recent, and guide key.
        let repaired = WatchJournalVersionPayload(
            revision: 3, identity: "journal-B", version: "2.0.0", current: true,
            nonce: nil, versionObservedAt: 250, journalOS: nil, journalOSVersion: nil,
            journalArch: nil, journalBuild: nil, glowSupported: true, watchGlowSupported: true,
            glowCapabilitiesLive: true
        )
        sessionModel.journalVersion.receive(try JSONEncoder().encode(repaired), live: false)
        XCTAssertNil(reloaded.rev)
        XCTAssertTrue(reloaded.allWords.isEmpty)
        XCTAssertFalse(defaults.bool(forKey: WatchGlowWordsStore.guideSeenKey))

        // Unlink (journal-B -> nil) MUST purge words and guide key.
        let refillForUnlink = root.appendingPathComponent("in-unlink.sgw")
        try GlowTypedWordsBinaryCodec.encode(payload).write(to: refillForUnlink)
        XCTAssertTrue(reloaded.receiveFile(at: refillForUnlink))
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)
        let unlinked = WatchJournalVersionPayload(
            revision: 4, identity: nil, version: nil, current: false,
            nonce: nil, versionObservedAt: 260, journalOS: nil, journalOSVersion: nil,
            journalArch: nil, journalBuild: nil, glowSupported: nil, watchGlowSupported: nil,
            glowCapabilitiesLive: false
        )
        sessionModel.journalVersion.receive(try JSONEncoder().encode(unlinked), live: false)
        XCTAssertNil(reloaded.rev)
        XCTAssertTrue(reloaded.allWords.isEmpty)
        XCTAssertFalse(defaults.bool(forKey: WatchGlowWordsStore.guideSeenKey))

        // Re-seed under journal-C and verify confirmed live withdrawal purges words AND guide key.
        let refillForWithdraw = root.appendingPathComponent("in-withdraw.sgw")
        try GlowTypedWordsBinaryCodec.encode(payload).write(to: refillForWithdraw)
        XCTAssertTrue(reloaded.receiveFile(at: refillForWithdraw))
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)
        let journalC = WatchJournalVersionPayload(
            revision: 5, identity: "journal-C", version: "2.0.0", current: true,
            nonce: nil, versionObservedAt: 280, journalOS: nil, journalOSVersion: nil,
            journalArch: nil, journalBuild: nil, glowSupported: true, watchGlowSupported: true,
            glowCapabilitiesLive: true
        )
        sessionModel.journalVersion.receive(try JSONEncoder().encode(journalC), live: false)
        XCTAssertEqual(reloaded.rev, Self.sampleRev)

        let withdrawn = WatchJournalVersionPayload(
            revision: 6, identity: "journal-C", version: "2.0.0", current: true,
            nonce: nil, versionObservedAt: 300, journalOS: nil, journalOSVersion: nil,
            journalArch: nil, journalBuild: nil, glowSupported: false, watchGlowSupported: false,
            glowCapabilitiesLive: true
        )
        sessionModel.journalVersion.receive(try JSONEncoder().encode(withdrawn), live: false)
        XCTAssertNil(reloaded.rev)
        XCTAssertTrue(reloaded.allWords.isEmpty)
        XCTAssertFalse(defaults.bool(forKey: WatchGlowWordsStore.guideSeenKey))

        // Clear sentinel also purges words and guide key.
        let refill2 = root.appendingPathComponent("in-3.sgw")
        try GlowTypedWordsBinaryCodec.encode(payload).write(to: refill2)
        XCTAssertTrue(reloaded.receiveFile(at: refill2))
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)
        let clearFile = root.appendingPathComponent("clear.sgw")
        try GlowTypedWordsBinaryCodec.encodeClear().write(to: clearFile)
        XCTAssertTrue(reloaded.receiveFile(at: clearFile))
        XCTAssertNil(reloaded.rev)
        XCTAssertFalse(defaults.bool(forKey: WatchGlowWordsStore.guideSeenKey))
    }

    // MARK: - 3. WatchCaptureModel Glow exclusivity, race safety & haptic suppression

    @MainActor
    func testWatchCaptureGlowExclusivityGuardsControlsHapticsAndBackgroundResume() async throws {
        let root = try self.scratch()
        let storageRoot = root.appendingPathComponent("capture", isDirectory: true)
        let complicationRoot = root.appendingPathComponent("complication", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: complicationRoot, withIntermediateDirectories: true)

        let paths = WatchCaptureStoragePaths(rootURL: storageRoot)
        let storageActor = WatchCaptureStorageActor(paths: paths, fileWriter: FoundationWatchFileWriter())
        let session = WatchGlowStubConnectivitySession()
        let relaySender = WatchRelaySender(paths: paths, storageActor: storageActor, session: session)
        let envProvider = WatchGlowStubEnvironmentProvider()
        let collector = WatchRelayDiagnosticsCollector(
            paths: paths,
            storageActor: storageActor,
            session: session,
            environmentProvider: envProvider
        )
        let recorder = WatchGlowStubOrdinaryAudioRecorder()
        let audioSession = WatchGlowStubAudioSession()
        let location = WatchGlowStubLocationProvider()
        let center = NotificationCenter()
        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_840_000))
        var hapticCount = 0

        let model = WatchCaptureModel(
            paths: paths,
            storageActor: storageActor,
            relaySender: relaySender,
            session: session,
            diagnosticsCollector: collector,
            environmentProvider: envProvider,
            audioRecorder: recorder,
            audioSession: audioSession,
            locationProvider: location,
            notificationCenter: center,
            clock: clock,
            complicationRootURL: { complicationRoot },
            reloadComplicationTimelines: {},
            reloadCaptureControls: {},
            playMicrophoneLiveHaptic: { hapticCount += 1 }
        )
        await model.settled()

        // Start ordinary capture -> fires owner start haptic once.
        model.start()
        await model.settled()
        XCTAssertEqual(model.presentation.status, .active)
        XCTAssertEqual(hapticCount, 1)

        // holdForGlow stops ordinary capture cleanly with zero .needsAttention.
        let wasActive = await model.holdForGlow()
        XCTAssertTrue(wasActive)
        XCTAssertTrue(model.glowHolding)
        XCTAssertEqual(model.presentation.status, .off)
        XCTAssertFalse(recorder.isRecording)

        // While glowHolding == true, start / control / republish / interruption-end refuse cleanly.
        model.start()
        let ctrlStart = await model.startCaptureForControl()
        let ctrlToggle = await model.toggleCaptureForControl()
        let ctrlStop = await model.stopCaptureForControl()
        model.republishStatusOnActivation()
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
        )
        await model.settled()
        XCTAssertFalse(ctrlStart)
        XCTAssertFalse(ctrlToggle)
        XCTAssertFalse(ctrlStop)
        XCTAssertEqual(model.presentation.status, .off)
        XCTAssertFalse(recorder.isRecording)

        // releaseGlow(shouldResume: true, isForeground: true) resumes WITHOUT firing haptic.
        model.releaseGlow(shouldResume: true, isForeground: true)
        await model.settled()
        XCTAssertFalse(model.glowHolding)
        XCTAssertEqual(model.presentation.status, .active)
        XCTAssertEqual(hapticCount, 1, "Glow foreground resume must suppress start haptic")

        // Next explicit owner stop + start DOES fire haptic (flag cleared!).
        model.stop()
        await model.settled()
        model.start()
        await model.settled()
        XCTAssertEqual(hapticCount, 2, "Subsequent owner start must buzz again")

        // releaseGlow(shouldResume: true, isForeground: false) defers until handleOwnerVisibleRaise().
        let wasActive2 = await model.holdForGlow()
        XCTAssertTrue(wasActive2)
        model.releaseGlow(shouldResume: true, isForeground: false)
        await model.settled()
        XCTAssertEqual(model.presentation.status, .off, "Background release must not start in background or trip needsAttention")

        model.handleOwnerVisibleRaise()
        await model.settled()
        XCTAssertEqual(model.presentation.status, .active)
        XCTAssertEqual(hapticCount, 2, "Deferred raise resume suppresses start haptic too")

        // Race safety: releaseGlow arriving while holdForGlow is awaiting lifecycle settle leaves glowHolding false!
        let holdTask = Task { @MainActor in
            await model.holdForGlow()
        }
        await Task.yield()
        model.releaseGlow(shouldResume: false, isForeground: true)
        _ = await holdTask.value
        XCTAssertFalse(model.glowHolding)
        await model.settled()
    }

    // MARK: - 4. WatchGlowOutbox directory-scan SOT, dedup, ACK delete & exponential backoff

    @MainActor
    func testWatchGlowOutboxReconcilesAppliesExponentialBackoffAndDeletesOnlyOnACK() throws {
        let root = try self.scratch()
        let outboxDir = root.appendingPathComponent("outbox", isDirectory: true)
        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_850_000))
        let session = WatchGlowStubConnectivitySession()
        session.activationState = .activated

        let outbox = WatchGlowOutbox(directoryURL: outboxDir, session: session, clock: clock)
        let noteID = UUID().uuidString.lowercased()
        let note = WatchGlowTappedNoteEnvelope(
            id: noteID,
            sessionID: UUID().uuidString.lowercased(),
            windowIndex: 0,
            openedAt: "2026-12-20T10:00:00.000-07:00",
            tappedAt: "2026-12-20T10:00:05.000-07:00",
            atMs: 5_000,
            text: "calm",
            category: .feel,
            parts: ["feel", "calm"]
        )
        try outbox.enqueueNote(note)
        XCTAssertEqual(outbox.pendingCount, 1)
        XCTAssertEqual(session.transferredFiles.count, 1)

        // Relaunching a second WatchGlowOutbox while transfer is still outstanding sends 0 duplicates!
        let restarted = WatchGlowOutbox(directoryURL: outboxDir, session: session, clock: clock)
        restarted.drain()
        XCTAssertEqual(session.transferredFiles.count, 1)

        // Backoff ladder when Phone finishes transfer without ACK: 60s -> 120s -> 300s -> 900s -> 3600s -> 3600s.
        let expectedDelays: [TimeInterval] = [60, 120, 300, 900, 3_600, 3_600]
        for (attempt, expectedDelay) in expectedDelays.enumerated() {
            session.completeLatestGlowTransfer(id: UUID(uuidString: noteID)!, kind: WatchGlowRelayKind.note)
            restarted.handleFileTransferFinished(WatchConnectivityFileTransferCompletion(
                segmentID: UUID(uuidString: noteID),
                segmentIDState: .parseable,
                generation: nil,
                generationState: .missing,
                attemptID: nil,
                attemptIDState: .missing,
                attemptStartedAt: nil,
                attemptStartedAtState: .missing,
                fileURL: session.transferredFiles.last!.0,
                failure: nil,
                kind: WatchGlowRelayKind.note
            ))
            XCTAssertEqual(restarted.pendingCount, 1, "Unacked file must remain on disk")
            let retryAt = try XCTUnwrap(restarted.nextScheduledRetryDate(forID: noteID))
            XCTAssertEqual(retryAt.timeIntervalSince(clock.now()), expectedDelay, accuracy: 0.01, "attempt \(attempt)")

            // Drain before backoff expires does NOT re-transfer.
            let countBefore = session.transferredFiles.count
            clock.advance(by: expectedDelay - 1)
            restarted.drain()
            XCTAssertEqual(session.transferredFiles.count, countBefore)

            // Drain once backoff elapses re-transfers once.
            clock.advance(by: 1)
            restarted.drain()
            XCTAssertEqual(session.transferredFiles.count, countBefore + 1)
        }

        // Matching watch_glow_ack deletes file cleanly.
        XCTAssertTrue(restarted.handleUserInfo(WatchGlowACK.userInfo(id: noteID)))
        XCTAssertEqual(restarted.pendingCount, 0)
        XCTAssertTrue(restarted.queuedItemIDs().isEmpty)
    }

    // MARK: - 5. WatchGlowAudioRecorder slicing, rollover, voice->tap, accidental drop & crash recovery

    @MainActor
    func testWatchGlowAudioRecorderSlicingRolloverTapResetAndRecovery() async throws {
        let root = try self.scratch()
        let activeRoot = root.appendingPathComponent("active", isDirectory: true)
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true)
        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_860_000)) // 2026-12-20
        let monoClock = OSAllocatedUnfairLock<Double>(initialState: 100.0)
        let session = WatchGlowStubConnectivitySession()
        session.activationState = .notActivated // keep files inspectable in outbox
        let outbox = WatchGlowOutbox(directoryURL: outboxRoot, session: session, clock: clock)
        let audioSession = WatchGlowStubAudioSession()
        let pcmEngine = WatchGlowStubPCMEngine()
        let center = NotificationCenter()

        let recorder = WatchGlowAudioRecorder(
            activeRootURL: activeRoot,
            outbox: outbox,
            audioSession: audioSession,
            pcmEngine: pcmEngine,
            permissionStatus: { .granted },
            requestPermission: { .granted },
            clock: clock,
            monotonicSeconds: { monoClock.withLock { $0 } },
            notificationCenter: center
        )

        // 1. 65 s continuous voice slices into 60 s WAV (glw1samp=0) + 5 s WAV (glw1samp=960_000)
        //    with exact `at_ms == prev.at_ms + prev.samples / 16` continuity even under +15 ms clock jitter!
        let session1 = UUID().uuidString.lowercased()
        recorder.openSession(sessionID: session1, openedAt: clock.now(), timeZone: .gmt)
        let startState = await recorder.startVoice()
        XCTAssertEqual(startState, .listening)

        let oneSecondPCM = Data(repeating: 0x11, count: 32_000) // 16,000 samples = 1 s
        for second in 0..<65 {
            // Simulate +15 ms positive MainActor/tap jitter right at the 60 s continuation boundary!
            if second == 60 {
                monoClock.withLock { $0 += 0.015 }
            }
            recorder.ingestPCMBuffer(oneSecondPCM, rms: 0.2)
            monoClock.withLock { $0 += 1.0 }
        }
        let seal1 = try XCTUnwrap(recorder.closeSession(expectedNoteIDs: []))
        XCTAssertTrue(seal1.isFinal)
        XCTAssertEqual(seal1.expectedClipIDs.count, 2)

        let voiceEnvelopes1 = try self.readVoiceEnvelopes(in: outboxRoot, sessionID: session1)
        XCTAssertEqual(voiceEnvelopes1.count, 2)
        XCTAssertEqual(voiceEnvelopes1[0].meta.sampleOffset, 0)
        XCTAssertEqual(voiceEnvelopes1[0].meta.durationMs, 60_000)
        XCTAssertEqual(voiceEnvelopes1[0].meta.atMs, 0)
        XCTAssertEqual(voiceEnvelopes1[1].meta.sampleOffset, 960_000)
        XCTAssertEqual(voiceEnvelopes1[1].meta.durationMs, 5_000)
        XCTAssertEqual(
            voiceEnvelopes1[1].meta.atMs,
            voiceEnvelopes1[0].meta.atMs + 960_000 / 16,
            "Continuation clip with glw1samp > 0 must pin at_ms == prev.at_ms + prev.samples/16 despite clock jitter"
        )
        XCTAssertEqual(try GlowWAVCodec.inspect(voiceEnvelopes1[0].wavData).sampleOffset, 0)
        XCTAssertEqual(try GlowWAVCodec.inspect(voiceEnvelopes1[1].wavData).sampleOffset, 960_000)

        // 2. Voice -> Tap discards < 1,000 ms stretch; returning to voice resets glw1samp == 0;
        //    close keeps short post-tap speech when notes exist!
        let session2 = UUID().uuidString.lowercased()
        recorder.openSession(sessionID: session2, openedAt: clock.now(), timeZone: .gmt)
        _ = await recorder.startVoice()
        recorder.ingestPCMBuffer(Data(repeating: 0x22, count: 16_000), rms: 0.1) // 500 ms (< 1,000 ms)
        monoClock.withLock { $0 += 0.5 }
        recorder.pauseForTapMode()
        XCTAssertEqual(recorder.state, .pausedForTap)
        XCTAssertTrue(try self.readVoiceEnvelopes(in: outboxRoot, sessionID: session2).isEmpty)

        // Speak 2 s -> pauseForTapMode keeps it -> return to voice resets glw1samp == 0!
        _ = await recorder.startVoice()
        recorder.ingestPCMBuffer(Data(repeating: 0x33, count: 64_000), rms: 0.15) // 2 s
        monoClock.withLock { $0 += 2.0 }
        recorder.pauseForTapMode()
        _ = await recorder.startVoice()
        recorder.ingestPCMBuffer(Data(repeating: 0x44, count: 16_000), rms: 0.15) // 500 ms after tap
        monoClock.withLock { $0 += 0.5 }
        let noteID = UUID().uuidString.lowercased()
        let seal2 = try XCTUnwrap(recorder.closeSession(expectedNoteIDs: [noteID]))
        XCTAssertEqual(seal2.expectedNoteIDs, [noteID])
        let voiceEnvelopes2 = try self.readVoiceEnvelopes(in: outboxRoot, sessionID: session2)
        XCTAssertEqual(voiceEnvelopes2.count, 2)
        XCTAssertEqual(voiceEnvelopes2[0].meta.sampleOffset, 0)
        XCTAssertEqual(voiceEnvelopes2[1].meta.sampleOffset, 0, "Returning to voice after tap must reset glw1samp to 0")

        // 3. Accidental < 3,000 ms glow with no notes drops cleanly (returns nil seal).
        let session3 = UUID().uuidString.lowercased()
        recorder.openSession(sessionID: session3, openedAt: clock.now(), timeZone: .gmt)
        _ = await recorder.startVoice()
        recorder.ingestPCMBuffer(Data(repeating: 0x55, count: 32_000), rms: 0.1) // 1 s
        monoClock.withLock { $0 += 1.5 }
        XCTAssertNil(recorder.closeSession(expectedNoteIDs: []))
        XCTAssertTrue(try self.readVoiceEnvelopes(in: outboxRoot, sessionID: session3).isEmpty)

        // 4. 5-minute (297,000 ms reserve) rollover AND local-midnight rollover emit non-final seals and reset windowIndex/atMs/sampleOffset.
        let session4 = UUID().uuidString.lowercased()
        var rolloverDate = Date(timeIntervalSince1970: 1_797_897_590) // 23:59:50 GMT
        clock.setNow(rolloverDate)
        recorder.openSession(sessionID: session4, openedAt: rolloverDate, timeZone: .gmt)
        _ = await recorder.startVoice()
        recorder.ingestPCMBuffer(Data(repeating: 0x66, count: 64_000), rms: 0.2) // 2 s
        monoClock.withLock { $0 += 297.0 }
        XCTAssertTrue(recorder.rollWindowIfNeeded(at: rolloverDate.addingTimeInterval(2)))
        XCTAssertEqual(recorder.currentWindowIndex, 1)
        // Cross local midnight -> triggers second rollover to window 2!
        recorder.ingestPCMBuffer(Data(repeating: 0x77, count: 64_000), rms: 0.2) // 2 s in window 1
        rolloverDate = rolloverDate.addingTimeInterval(30) // 00:00:20 next day GMT
        clock.setNow(rolloverDate)
        monoClock.withLock { $0 += 5.0 }
        XCTAssertTrue(recorder.rollWindowIfNeeded(at: rolloverDate))
        XCTAssertEqual(recorder.currentWindowIndex, 2)
        recorder.ingestPCMBuffer(Data(repeating: 0x88, count: 96_000), rms: 0.2) // 3 s in window 2
        monoClock.withLock { $0 += 3.0 }
        let finalSeal4 = try XCTUnwrap(recorder.closeSession(expectedNoteIDs: []))
        XCTAssertEqual(finalSeal4.windowIndex, 2)
        let seals4 = try self.readSeals(in: outboxRoot, sessionID: session4)
        XCTAssertEqual(seals4.map(\.windowIndex), [0, 1, 2])
        XCTAssertEqual(seals4.map(\.isFinal), [false, false, true])

        // 5. Crash recovery: odd-byte trim, < 48k voice-only dropped, >= 48k voice-only kept, >= 16k with note kept!
        let recActive = root.appendingPathComponent("recovery-active", isDirectory: true)
        let recOutboxDir = root.appendingPathComponent("recovery-outbox", isDirectory: true)
        try FileManager.default.createDirectory(at: recActive, withIntermediateDirectories: true)
        let recOutbox = WatchGlowOutbox(directoryURL: recOutboxDir, session: session, clock: clock)

        func writeAbandoned(sessionID: String, stem: String, bytes: Int) throws {
            let meta = """
            {"v":1,"sessionID":"\(sessionID)","windowIndex":0,"openedAt":"2026-12-20T10:00:00.000+00:00","clipAtMs":0,"sampleOffset":0}
            """
            try Data(meta.utf8).write(to: recActive.appendingPathComponent("\(stem).meta.json"))
            try Data(repeating: 0x2A, count: bytes).write(to: recActive.appendingPathComponent("\(stem).pcm"))
        }

        let shortVoiceOnlySession = UUID().uuidString.lowercased()
        try writeAbandoned(sessionID: shortVoiceOnlySession, stem: "a-short", bytes: 47_999 * 2 + 1)

        let validVoiceOnlySession = UUID().uuidString.lowercased()
        try writeAbandoned(sessionID: validVoiceOnlySession, stem: "b-valid", bytes: 48_000 * 2 + 1) // odd trailing byte!

        let notedSession = UUID().uuidString.lowercased()
        try recOutbox.enqueueNote(WatchGlowTappedNoteEnvelope(
            id: UUID().uuidString.lowercased(),
            sessionID: notedSession,
            windowIndex: 0,
            openedAt: "2026-12-20T10:00:00.000+00:00",
            tappedAt: "2026-12-20T10:00:01.000+00:00",
            atMs: 1_000,
            text: "calm",
            category: .feel,
            parts: ["feel", "calm"]
        ))
        try writeAbandoned(sessionID: notedSession, stem: "c-noted", bytes: 16_000 * 2 + 1) // 1 s + odd byte

        let recovered = WatchGlowAudioRecorder.recoverAbandonedRecordings(activeRootURL: recActive, outbox: recOutbox)
        XCTAssertEqual(recovered, 2)
        XCTAssertTrue(try self.readVoiceEnvelopes(in: recOutboxDir, sessionID: shortVoiceOnlySession).isEmpty)
        XCTAssertEqual(try self.readVoiceEnvelopes(in: recOutboxDir, sessionID: validVoiceOnlySession).count, 1)
        XCTAssertEqual(try self.readVoiceEnvelopes(in: recOutboxDir, sessionID: notedSession).count, 1)

        // 6. Mic .denied, .unavailable, and .lost transition cleanly.
        let deniedRecorder = WatchGlowAudioRecorder(
            activeRootURL: activeRoot,
            outbox: outbox,
            audioSession: audioSession,
            pcmEngine: pcmEngine,
            permissionStatus: { .denied },
            requestPermission: { .denied },
            clock: clock,
            monotonicSeconds: { monoClock.withLock { $0 } }
        )
        deniedRecorder.openSession(sessionID: UUID().uuidString.lowercased())
        let deniedState = await deniedRecorder.startVoice()
        XCTAssertEqual(deniedState, .denied)

        audioSession.hasSuitableInput = false
        recorder.openSession(sessionID: UUID().uuidString.lowercased())
        let unavailableState = await recorder.startVoice()
        XCTAssertEqual(unavailableState, .unavailable)

        audioSession.hasSuitableInput = true
        recorder.openSession(sessionID: UUID().uuidString.lowercased())
        _ = await recorder.startVoice()
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(recorder.state, .lost)
    }

    // MARK: - Helpers

    private func readVoiceEnvelopes(in directory: URL, sessionID: String) throws -> [WatchGlowVoiceClipEnvelope] {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var results: [WatchGlowVoiceClipEnvelope] = []
        for url in urls where url.lastPathComponent.contains(WatchGlowRelayKind.voice) {
            let env = try WatchGlowVoiceClipCodec.decode(Data(contentsOf: url))
            if env.meta.sessionID == sessionID {
                results.append(env)
            }
        }
        return results.sorted { $0.meta.atMs < $1.meta.atMs }
    }

    private func readSeals(in directory: URL, sessionID: String) throws -> [WatchGlowSessionSeal] {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var results: [WatchGlowSessionSeal] = []
        for url in urls where url.lastPathComponent.contains(WatchGlowRelayKind.seal) {
            let seal = try WatchGlowRelayValidator.validateSealData(Data(contentsOf: url))
            if seal.sessionID == sessionID {
                results.append(seal)
            }
        }
        return results.sorted { $0.windowIndex < $1.windowIndex }
    }
}

@MainActor
final class WatchGlowStubPCMEngine: WatchGlowPCMInputEngine {
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func start(onBuffer: @escaping @Sendable (_ pcm16kMono: Data, _ rms: Float) -> Void) throws {
        self.startCount += 1
    }

    func stop() {
        self.stopCount += 1
    }
}

@MainActor
final class WatchGlowStubOrdinaryAudioRecorder: WatchAudioRecording {
    var url: URL?
    var currentTime: TimeInterval = 5
    var isRecording = false
    var microphonePermission: WatchMicrophonePermission = .granted
    weak var eventSink: (any WatchAudioRecorderEventSink)?

    func requestPermission() async -> WatchMicrophonePermission { self.microphonePermission }

    func start(url: URL, source: WatchCaptureSourceToken) throws {
        self.url = url
        self.isRecording = true
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: url)
    }

    func stop() throws -> TimeInterval {
        self.isRecording = false
        return self.currentTime
    }
}

@MainActor
final class WatchGlowStubAudioSession: WatchAudioSessionControlling {
    var hasSuitableInput = true
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {}
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {}
}

@MainActor
final class WatchGlowStubLocationProvider: WatchLocationProviding {
    var onFix: (@MainActor @Sendable (WatchLocationFix) -> Void)?
    var onAuthorizationChanged: (@MainActor @Sendable (WatchLocationAuthorization) -> Void)?
    var onFailure: (@MainActor @Sendable (any Error) -> Void)?
    var authorizationStatus: WatchLocationAuthorization = .denied
    func requestWhenInUseAuthorization() {}
    func start() throws {}
    func stop() {}
}

@MainActor
final class WatchGlowStubEnvironmentProvider: WatchRelayDiagnosticsEnvironmentProviding {
    func snapshot() -> WatchRelayDiagnosticsEnvironmentSnapshot {
        WatchRelayDiagnosticsEnvironmentSnapshot(
            watchAppMarketingVersion: .available("2.0.0"),
            watchAppBuild: .available("1"),
            watchOSVersion: .available("26.0"),
            watchBatteryLevel: .available(0.9),
            watchBatteryState: .available("unplugged"),
            watchLowPowerModeEnabled: .available(false),
            watchThermalState: .available("nominal")
        )
    }

    func sampleSegmentPower() throws -> WatchSegmentPowerSample {
        WatchSegmentPowerSample(level: .available(0.9), state: .available("unplugged"), lowPowerModeEnabled: false)
    }
}

@MainActor
final class WatchGlowStubConnectivitySession: WatchConnectivitySession {
    var isSupported = true
    var isReachable = false
    var isPaired = true
    var isWatchAppInstalled = true
    var activationState: WCSessionActivationState = .activated
    var hasContentPending = false
    var receivedApplicationContext: [String: Any] = [:]
    var outstandingUserInfoTransferSnapshots: [WatchConnectivityUserInfoTransferSnapshot] = []
    var isCompanionAppInstalledForDiagnostics: DiagnosticAvailability<Bool> = .available(true)
    var iOSDeviceNeedsUnlockAfterRebootForDiagnostics: DiagnosticAvailability<Bool> = .available(false)
    var onActivationChanged: (@Sendable (Bool) -> Void)?
    var onReachabilityChanged: (@Sendable (Bool) -> Void)?
    var onWatchStateChanged: (@Sendable () -> Void)?
    var onReceiveFile: ((URL, [String: Any]) -> Void)?
    var onReceiveUserInfo: (([String: Any]) -> Void)?
    var onReceiveApplicationContext: (([String: Any]) -> Void)?
    var onFileTransferFinished: ((WatchConnectivityFileTransferCompletion) -> Void)?
    var onSessionEvent: (() -> Void)?

    var transferredFiles: [(url: URL, metadata: [String: Any])] = []
    private var outstanding: [(token: Int, id: UUID?, kind: String?)] = []
    private var nextToken = 0

    var outstandingFileTransfers: [WatchConnectivityFileTransferObservation] {
        self.outstanding.map { entry in
            WatchConnectivityFileTransferObservation(
                runtimeToken: WatchConnectivityFileTransferRuntimeToken(value: entry.token),
                snapshot: WatchConnectivityFileTransferSnapshot(
                    asOf: Date(timeIntervalSince1970: 0),
                    segmentID: entry.id,
                    idState: entry.id == nil ? .missing : .parseable,
                    isTransferring: true,
                    progress: WatchConnectivityProgressSnapshot(
                        isIndeterminate: false,
                        isFinished: false,
                        isCancelled: false,
                        completedUnitCount: 0,
                        totalUnitCount: 1,
                        fractionCompleted: 0,
                        throughputBytesPerSecond: nil,
                        estimatedTimeRemainingSeconds: nil,
                        kind: nil,
                        fileTotalCount: nil,
                        fileCompletedCount: nil
                    ),
                    kind: entry.kind
                ),
                generation: nil,
                generationState: .missing,
                attemptID: nil,
                attemptIDState: .missing,
                attemptStartedAt: nil,
                attemptStartedAtState: .missing,
                cancel: {}
            )
        }
    }

    func activate() {
        self.activationState = .activated
        self.onActivationChanged?(true)
    }

    func transferFile(_ url: URL, metadata: [String: Any]) {
        self.transferredFiles.append((url, metadata))
        let id = (metadata["id"] as? String).flatMap(UUID.init(uuidString:))
        let kind = metadata["kind"] as? String
        self.outstanding.append((self.nextToken, id, kind))
        self.nextToken += 1
    }

    func completeLatestGlowTransfer(id: UUID, kind: String) {
        self.outstanding.removeAll { $0.id == id && $0.kind == kind }
    }

    func transferUserInfo(_ userInfo: [String: Any]) {}
    func sendMessage(_ message: [String: Any]) {}
    func updateApplicationContext(_ applicationContext: [String: Any]) throws {}
}

nonisolated final class WatchGlowManualClock: ObserverClock, @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<Date>

    init(now: Date) {
        self.state = OSAllocatedUnfairLock(initialState: now)
    }

    func now() -> Date {
        self.state.withLock { $0 }
    }

    func setNow(_ date: Date) {
        self.state.withLock { $0 = date }
    }

    func advance(by seconds: TimeInterval) {
        self.state.withLock { $0 = $0.addingTimeInterval(seconds) }
    }

    func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}
