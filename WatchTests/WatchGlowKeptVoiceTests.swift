// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import os
import XCTest

/// What was said in a watch glow stays on the watch until the outbox has it.
nonisolated final class WatchGlowKeptVoiceTests: XCTestCase {
    private static let second = Data(repeating: 0x11, count: 32_000)

    @MainActor
    private struct World {
        let root: URL
        let session = WatchGlowStubConnectivitySession()
        let clock = WatchGlowManualClock(now: Date(timeIntervalSince1970: 1_797_860_000))
        let seconds = OSAllocatedUnfairLock<Double>(initialState: 100)
        let outbox: WatchGlowOutbox
        let recorder: WatchGlowAudioRecorder

        init(root: URL) {
            self.root = root
            self.session.activationState = .notActivated
            self.outbox = WatchGlowOutbox(
                directoryURL: root.appendingPathComponent("outbox", isDirectory: true), session: self.session, clock: self.clock
            )
            let seconds = self.seconds
            self.recorder = WatchGlowAudioRecorder(
                activeRootURL: root.appendingPathComponent("active", isDirectory: true),
                outbox: self.outbox,
                audioSession: WatchGlowStubAudioSession(),
                pcmEngine: WatchGlowStubPCMEngine(),
                permissionStatus: { .granted },
                requestPermission: { .granted },
                clock: self.clock,
                monotonicSeconds: { seconds.withLock { $0 } },
                notificationCenter: NotificationCenter()
            )
        }

        var active: URL { self.root.appendingPathComponent("active", isDirectory: true) }

        /// A file where the outbox's folder goes: nothing can be queued until it is gone.
        func blockOutbox() throws {
            let url = self.root.appendingPathComponent("outbox")
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.moveItem(at: url, to: self.root.appendingPathComponent("outbox-aside"))
            }
            try Data("in the way".utf8).write(to: url)
        }

        func unblockOutbox() throws {
            let url = self.root.appendingPathComponent("outbox"), aside = self.root.appendingPathComponent("outbox-aside")
            try FileManager.default.removeItem(at: url)
            if FileManager.default.fileExists(atPath: aside.path) { try FileManager.default.moveItem(at: aside, to: url) }
        }

        func open() async -> String {
            let id = UUID().uuidString.lowercased()
            self.recorder.openSession(sessionID: id, openedAt: self.clock.now(), timeZone: .gmt)
            _ = await self.recorder.startVoice()
            return id
        }

        func speak(_ count: Int) {
            for _ in 0..<count {
                self.recorder.ingestPCMBuffer(WatchGlowKeptVoiceTests.second, rms: 0.2)
                self.seconds.withLock { $0 += 1 }
            }
        }

        func recover() -> Int {
            WatchGlowAudioRecorder.recoverAbandonedRecordings(activeRootURL: self.active, outbox: self.outbox)
        }

        func queued() throws -> [WatchGlowVoiceClipEnvelope] {
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: self.root.appendingPathComponent("outbox"), includingPropertiesForKeys: nil
            )) ?? []
            return try urls.filter { $0.lastPathComponent.contains(WatchGlowRelayKind.voice) }
                .map { try WatchGlowVoiceClipCodec.decode(Data(contentsOf: $0)) }
                .sorted { $0.meta.atMs < $1.meta.atMs }
        }

        func onDisk() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: self.active.path)) ?? []).sorted()
        }

        func abandon(
            _ stem: String, session: String = UUID().uuidString.lowercased(), samples: Int, clipAtMs: Int = 0, sampleOffset: Int = 0
        ) throws {
            try FileManager.default.createDirectory(at: self.active, withIntermediateDirectories: true)
            let meta = #"{"v":1,"sessionID":"\#(session)","windowIndex":0,"openedAt":"2026-12-20T10:00:00.000+00:00","clipAtMs":\#(clipAtMs),"sampleOffset":\#(sampleOffset)}"#
            try Data(meta.utf8).write(to: self.active.appendingPathComponent("\(stem).meta.json"))
            try Data(repeating: 0x2A, count: samples * 2).write(to: self.active.appendingPathComponent("\(stem).pcm"))
        }
    }

    @MainActor
    private func world() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("watch-glow-kept-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return World(root: root)
    }

    @MainActor
    func testShortTailSurvivesCloseAndRelaunch() async throws {
        for crash in [false, true] {
            let world = try self.world()
            _ = await world.open()
            world.speak(297)
            world.recorder.ingestPCMBuffer(Data(repeating: 0x22, count: 8_000), rms: 0.2)
            world.seconds.withLock { $0 += 0.25 }
            if crash {
                XCTAssertEqual(world.recover(), 1)
                XCTAssertEqual(world.recover(), 0)
            } else {
                let seal = try XCTUnwrap(world.recorder.closeSession(expectedNoteIDs: []))
                XCTAssertEqual(seal.durationMs, 3_000)
                XCTAssertEqual(seal.expectedClipIDs.count, 1)
            }
            let clips = try world.queued()
            XCTAssertEqual(clips.filter { $0.meta.windowIndex == 0 }.map(\.meta.durationMs).reduce(0, +), 297_000)
            let tail = clips.filter { $0.meta.windowIndex == 1 }
            XCTAssertEqual(tail.map(\.meta.durationMs), [250])
            XCTAssertEqual(tail.first?.meta.sampleOffset, 0)
        }
    }

    @MainActor
    func testMidnightDoesNotTurnAnAccidentIntoTwoGlows() async throws {
        for deliberate in [false, true] {
            let world = try self.world()
            world.clock.setNow(Date(timeIntervalSince1970: 86_399))
            _ = await world.open()
            world.speak(1)
            world.clock.advance(by: 1)
            world.speak(1)
            XCTAssertEqual(world.recorder.currentWindowIndex, 0)
            if deliberate {
                world.speak(2)
                XCTAssertEqual(world.recorder.currentWindowIndex, 1)
                XCTAssertEqual(world.recorder.closeSession(expectedNoteIDs: [])?.durationMs, 3_000)
                XCTAssertEqual(try world.queued().map(\.meta.durationMs).sorted(), [1_000, 3_000])
            } else {
                XCTAssertNil(world.recorder.closeSession(expectedNoteIDs: []))
                XCTAssertTrue(world.outbox.queuedItemIDs().isEmpty)
            }
        }
    }

    @MainActor
    func testAPieceThatCouldNotBeSavedAtTheMinuteFollowsOnceTheOutboxWorks() async throws {
        let world = try self.world()
        var reports: [Bool] = []
        world.recorder.onStorageError = { _, lost in reports.append(lost) }
        _ = await world.open()
        world.speak(59)
        try world.blockOutbox()
        world.speak(1)
        XCTAssertEqual(reports, [false], "it is kept, so it isn't lost")
        try world.unblockOutbox()
        world.speak(5)
        let seal = try XCTUnwrap(world.recorder.closeSession(expectedNoteIDs: []))

        let clips = try world.queued()
        XCTAssertEqual(clips.map(\.meta.id), seal.expectedClipIDs)
        XCTAssertEqual(Set(seal.expectedClipIDs).count, 2)
        XCTAssertEqual(clips.map(\.meta.atMs), [0, 60_000])
        XCTAssertEqual(clips.map(\.meta.sampleOffset), [0, 960_000])
        XCTAssertEqual(clips.map(\.meta.durationMs), [60_000, 5_000])
        XCTAssertEqual(world.onDisk(), [])
    }

    @MainActor
    func testAGlowThatClosesWhileTheOutboxFailsIsQueuedByTheNextTry() async throws {
        for relaunched in [false, true] {
            let world = try self.world()
            _ = await world.open()
            world.speak(5)
            try world.blockOutbox()
            let seal = try XCTUnwrap(world.recorder.closeSession(expectedNoteIDs: []))
            XCTAssertEqual(try world.queued().count, 0)
            // A try that fails again changes nothing.
            world.recorder.retryUnsavedPieces()
            XCTAssertEqual(world.recover(), 0)
            try world.unblockOutbox()
            if relaunched { XCTAssertEqual(world.recover(), 1) } else { world.recorder.retryUnsavedPieces() }
            XCTAssertEqual(try world.queued().map(\.meta.id), seal.expectedClipIDs)
            XCTAssertEqual(try world.queued().map(\.meta.durationMs), [5_000])
            XCTAssertEqual(world.onDisk(), [])
        }
    }

    /// The app can end after the outbox took a piece and before the piece was deleted.
    @MainActor
    func testAPieceSavedTwiceIsQueuedOnce() async throws {
        let world = try self.world()
        _ = await world.open()
        world.speak(5)
        let aside = world.root.appendingPathComponent("aside", isDirectory: true)
        try FileManager.default.copyItem(at: world.active, to: aside)
        let seal = try XCTUnwrap(world.recorder.closeSession(expectedNoteIDs: []))
        XCTAssertEqual(world.onDisk(), [])
        try FileManager.default.removeItem(at: world.active)
        try FileManager.default.copyItem(at: aside, to: world.active)
        XCTAssertEqual(world.onDisk().count, 2)

        world.clock.advance(by: 60)
        _ = world.recover()
        XCTAssertEqual(try world.queued().map(\.meta.id), seal.expectedClipIDs)
        XCTAssertEqual(world.onDisk(), [])
    }

    /// The app also tries again in the middle of a glow.
    @MainActor
    func testTryingAgainLeavesThePieceBeingRecorded() async throws {
        let world = try self.world()
        _ = await world.open()
        world.speak(4)
        world.recorder.retryUnsavedPieces()
        XCTAssertEqual(try world.queued().count, 0)
        world.speak(4)
        let seal = try XCTUnwrap(world.recorder.closeSession(expectedNoteIDs: []))
        XCTAssertEqual(try world.queued().map(\.meta.id), seal.expectedClipIDs)
        XCTAssertEqual(try world.queued().map(\.meta.durationMs), [8_000])
    }

    /// Half a second of the write that failed did reach the disk, so the clip has it and the window covers it.
    @MainActor
    func testAWriteThatFailsPartwayCountsWhatReachedTheDisk() async throws {
        let world = try self.world()
        _ = await world.open()
        world.speak(4)
        let name = try XCTUnwrap(world.onDisk().first { $0.hasSuffix(".pcm") })
        let file = try FileHandle(forWritingTo: world.active.appendingPathComponent(name))
        try file.seekToEnd()
        try file.write(contentsOf: Data(repeating: 0x11, count: 16_000))
        try file.close()
        try Self.makeReadOnly(filesUnder: world.active)
        world.recorder.ingestPCMBuffer(Self.second, rms: 0.2)
        XCTAssertEqual(world.recorder.state, .lost)
        let seal = try XCTUnwrap(world.recorder.closeSession(expectedNoteIDs: []))
        XCTAssertEqual(try world.queued().map(\.meta.durationMs), [4_500])
        XCTAssertEqual(seal.durationMs, 4_500)
    }

    @MainActor
    func testAWriteThatFailsKeepsWhatCameInBeforeIt() async throws {
        let world = try self.world()
        var lost: [Bool] = []
        world.recorder.onStorageError = { lost.append($1) }
        _ = await world.open()
        world.speak(4)
        try Self.makeReadOnly(filesUnder: world.active)
        world.speak(1)
        XCTAssertEqual(world.recorder.state, .lost)
        XCTAssertEqual(lost, [false])
        XCTAssertEqual(try world.queued().map(\.meta.durationMs), [4_000])
        let seal = try XCTUnwrap(world.recorder.closeSession(expectedNoteIDs: []))
        XCTAssertEqual(try world.queued().map(\.meta.id), seal.expectedClipIDs)
    }

    @MainActor
    func testWhatTheOwnerMeantToDropIsDroppedAlsoWhenItsSaveFailed() async throws {
        let world = try self.world()
        try world.blockOutbox()

        // A second of speech, kept when tapping began, in a glow that closes within three.
        _ = await world.open()
        world.speak(1)
        world.recorder.pauseForTapMode()
        XCTAssertEqual(world.onDisk().count, 2)
        XCTAssertNil(world.recorder.closeSession(expectedNoteIDs: []))
        XCTAssertEqual(world.onDisk(), [])

        // Half a second before tapping began.
        _ = await world.open()
        world.recorder.ingestPCMBuffer(Data(repeating: 0x22, count: 16_000), rms: 0.1)
        world.recorder.pauseForTapMode()
        XCTAssertEqual(world.onDisk(), [])
        _ = world.recorder.closeSession(expectedNoteIDs: [])

        try world.unblockOutbox()
        XCTAssertEqual(world.recover(), 0)
        XCTAssertEqual(try world.queued().count, 0)
    }

    /// Two seconds are too short for a whole glow, but this piece's glow went on.
    @MainActor
    func testAShortPieceKeptBeforeTappingSurvivesARelaunch() async throws {
        let world = try self.world()
        try world.blockOutbox()
        _ = await world.open()
        world.speak(2)
        world.recorder.pauseForTapMode()
        try world.unblockOutbox()
        XCTAssertEqual(world.recover(), 1)
        world.seconds.withLock { $0 += 5 }
        let seal = try XCTUnwrap(world.recorder.closeSession(expectedNoteIDs: []))
        XCTAssertEqual(try world.queued().map(\.meta.id), seal.expectedClipIDs)
    }

    /// The same piece, when it can't even be renamed to say that it is kept.
    @MainActor
    func testAShortPieceKeptWithoutItsMarkIsStillTriedAgain() async throws {
        let world = try self.world()
        try world.blockOutbox()
        let id = await world.open()
        world.speak(2)
        try FileManager.default.createDirectory(
            at: world.active.appendingPathComponent("\(id)-w0-s0.kept.json", isDirectory: true), withIntermediateDirectories: true
        )
        world.recorder.pauseForTapMode()
        XCTAssertTrue(world.onDisk().contains("\(id)-w0-s0.meta.json"))
        try world.unblockOutbox()
        world.seconds.withLock { $0 += 5 }
        let seal = try XCTUnwrap(world.recorder.closeSession(expectedNoteIDs: []))
        XCTAssertEqual(seal.expectedClipIDs.count, 1)
        XCTAssertEqual(try world.queued().map(\.meta.id), seal.expectedClipIDs)
    }

    @MainActor
    func testWhatACrashLeftIsJudgedByItsGlowNotItsOwnLength() throws {
        let world = try self.world()
        try world.abandon("a-opening", samples: 32_000)
        XCTAssertEqual(world.recover(), 0)
        try world.abandon("b-later", samples: 32_000, clipAtMs: 60_000)
        try world.abandon("c-continuing", samples: 8_000, clipAtMs: 60_000, sampleOffset: 960_000)
        // Recorded so late that its end is past the window: moved back to fit, not dropped.
        try world.abandon("d-late", samples: 80_000, clipAtMs: 299_000)
        XCTAssertEqual(world.recover(), 3)
        XCTAssertEqual(try world.queued().map(\.meta.durationMs).sorted(), [500, 2_000, 5_000])
        XCTAssertEqual(try world.queued().last?.meta.atMs, 295_000)
        XCTAssertEqual(world.onDisk(), [])
    }

    @MainActor
    func testAPieceThatCannotBeReadStaysAndOneThatNeverCanIsCleared() throws {
        let world = try self.world()
        try world.abandon("a-locked", samples: 80_000)
        let locked = world.active.appendingPathComponent("a-locked.pcm")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        try world.abandon("b-garbled", samples: 80_000)
        try Data("{".utf8).write(to: world.active.appendingPathComponent("b-garbled.meta.json"))
        try world.abandon("c-no-audio", samples: 80_000)
        try FileManager.default.removeItem(at: world.active.appendingPathComponent("c-no-audio.pcm"))

        XCTAssertEqual(world.recover(), 0)
        XCTAssertEqual(world.onDisk(), ["a-locked.meta.json", "a-locked.pcm"])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path)
        XCTAssertEqual(world.recover(), 1)
        XCTAssertEqual(world.onDisk(), [])
    }

    /// Points this process's open files under `folder` at a descriptor that refuses writes.
    private static func makeReadOnly(filesUnder folder: URL) throws {
        let readOnly = open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(readOnly, 0)
        defer { close(readOnly) }
        var changed = 0
        for descriptor in 3..<Int32(getdtablesize()) where descriptor != readOnly {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &path) == 0 else { continue }
            let name = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            guard name.contains(folder.deletingLastPathComponent().lastPathComponent), name.hasSuffix(".pcm") else { continue }
            if dup2(readOnly, descriptor) == descriptor { changed += 1 }
        }
        XCTAssertEqual(changed, 1, "one piece is open")
    }
}
