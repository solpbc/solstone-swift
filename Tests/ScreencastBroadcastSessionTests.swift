// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreMedia
import CoreVideo
import os
@testable import solstone_swift
import XCTest

private enum SessionTestEvent: Equatable {
    case audioOpen(UUID)
    case audioAppend
    case audioFinish
    case videoAppend
    case videoFinish
}

private final class SessionTestEventTracker: @unchecked Sendable {
    var events: [SessionTestEvent] = []
}

private final class TestBroadcastWriter: ScreencastBroadcastWriting, @unchecked Sendable {
    var isOpen = false
    var openedHandoff: MobileSegmentScreencastHandoffRecord?
    var acceptedFrameCount: Int = 0
    var droppedFrameCount: Int = 0
    var writtenLivenessCount: Int = 0
    var shouldFailLiveness: Bool = false
    var livenessError: NSError?
    var shouldAcceptVideo: Bool = true
    var statusError: NSError?
    func checkStatus() throws {
        if let statusError { throw statusError }
    }
    func wouldAcceptVideo(_ sampleBuffer: CMSampleBuffer) -> Bool {
        self.shouldAcceptVideo
    }
    var appendError: NSError?
    var openError: NSError?
    var onFinish: (@Sendable () -> Void)?
    var tracker: SessionTestEventTracker?
    var finishOutcome: ScreencastBroadcastWriterOutcome?
    var openCount = 0

    func open(rootURL: URL, handoff: MobileSegmentScreencastHandoffRecord, now: Date) throws {
        if let openError = self.openError {
            throw openError
        }
        self.acceptedFrameCount = 0
        self.droppedFrameCount = 0
        try self.writeLiveness(now: now, force: true)
        self.isOpen = true
        self.openedHandoff = handoff
        self.openCount += 1
    }

    func appendVideo(_ sampleBuffer: CMSampleBuffer, now: Date) throws {
        if let appendError { throw appendError }
        guard self.isOpen else { return }
        self.acceptedFrameCount += 1
        self.tracker?.events.append(.videoAppend)
    }

    func finish(now: Date) -> ScreencastBroadcastWriterOutcome {
        self.isOpen = false
        self.tracker?.events.append(.videoFinish)
        self.onFinish?()
        if let finishOutcome = self.finishOutcome {
            return finishOutcome
        }
        return self.acceptedFrameCount > 0 ? .completed : .noVideo
    }

    func writeLiveness(now: Date, force: Bool) throws {
        if let livenessError = self.livenessError {
            throw livenessError
        }
        if self.shouldFailLiveness {
            throw NSError(domain: "test", code: -1, userInfo: nil)
        }
        self.writtenLivenessCount += 1
    }
}

private final class TestBroadcastAudioWriter: ScreencastBroadcastAudioWriting, @unchecked Sendable {
    var isOpen = false
    var openedCount = 0
    var appendCount = 0
    var finishCount = 0
    var openedHandoff: MobileSegmentScreencastHandoffRecord?
    var shouldFailOpen = false
    var shouldFailAppend = false
    var onFinish: (@Sendable () -> Void)?
    var tracker: SessionTestEventTracker?

    func open(rootURL: URL, handoff: MobileSegmentScreencastHandoffRecord, now: Date) throws {
        if self.shouldFailOpen {
            throw NSError(domain: "TestBroadcastAudioWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: "open_failed"])
        }
        self.isOpen = true
        self.openedCount += 1
        self.openedHandoff = handoff
        self.tracker?.events.append(.audioOpen(handoff.segmentID))
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer, now: Date) throws {
        if self.shouldFailAppend {
            throw NSError(domain: "TestBroadcastAudioWriter", code: 2, userInfo: [NSLocalizedDescriptionKey: "append_failed"])
        }
        guard self.isOpen else { return }
        self.appendCount += 1
        self.tracker?.events.append(.audioAppend)
    }

    func finish(now: Date) {
        self.isOpen = false
        self.finishCount += 1
        self.tracker?.events.append(.audioFinish)
        self.onFinish?()
    }
}

private final class TestSessionClock: @unchecked Sendable {
    var currentDate: Date

    init(initialDate: Date) {
        self.currentDate = initialDate
    }

    func now() -> Date {
        self.currentDate
    }

    func advance(by seconds: TimeInterval) {
        self.currentDate = self.currentDate.addingTimeInterval(seconds)
    }

    func set(to date: Date) {
        self.currentDate = date
    }
}

private final class TestSessionState: @unchecked Sendable {
    var finishedError: NSError?
}

nonisolated final class ScreencastBroadcastSessionTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        self.tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir = self.tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testAsyncWriterFailureWhileStaticStopsOnTick() throws {
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir, writer: writer, finishWithError: { state.finishedError = $0 }
        )
        session.broadcastStarted(sessionID: UUID())
        session.processSampleBuffer(Self.makeDummySampleBuffer(), kind: .video)
        let beats = writer.writtenLivenessCount
        writer.statusError = NSError(domain: "AVFoundationErrorDomain", code: -11807)
        session.tick()
        XCTAssertFalse(session.isBroadcastActive)
        XCTAssertEqual(writer.writtenLivenessCount, beats)
        XCTAssertTrue(try XCTUnwrap(state.finishedError).localizedDescription.contains("storage"))
    }

    func testAppendFailureExitsOnceWithSystemReason() throws {
        let writer = TestBroadcastWriter()
        writer.appendError = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let state = TestSessionState()
        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir, writer: writer, finishWithError: { state.finishedError = $0 }
        )
        session.broadcastStarted(sessionID: UUID())
        session.processSampleBuffer(Self.makeDummySampleBuffer(), kind: .video)
        XCTAssertFalse(session.isBroadcastActive)
        XCTAssertFalse(writer.isOpen)
        let error = try XCTUnwrap(state.finishedError)
        XCTAssertEqual(error.localizedFailureReason, error.localizedDescription)
        XCTAssertTrue(error.localizedDescription.contains("storage"))
        session.broadcastFinished()
        let url = MobileSegmentScreencastPaths.url(root: self.tempDir, relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        XCTAssertEqual(try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastRuntimeRecord.self, from: url).state, .failed)
    }

    func testReanchorCannotProceedAfterFailedClose() throws {
        let clock = TestSessionClock(initialDate: ScreencastFixtures.start.addingTimeInterval(-4))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir, writer: writer, clock: { clock.now() }, finishWithError: { state.finishedError = $0 }
        )
        let id = UUID()
        session.broadcastStarted(sessionID: id)
        session.processSampleBuffer(Self.makeDummySampleBuffer(), kind: .video)
        writer.finishOutcome = .storageFull("full")
        try MobileSegmentScreencastJSONStore.write(
            ScreencastFixtures.handoff(sessionID: id, revision: 2),
            to: MobileSegmentScreencastPaths.url(root: self.tempDir, relativePath: MobileSegmentScreencastPaths.handoffRelativePath())
        )
        clock.advance(by: 4)
        session.tick()
        XCTAssertNotNil(state.finishedError)
        XCTAssertFalse(session.isBroadcastActive)
        XCTAssertEqual(writer.openCount, 1)
    }

    @MainActor
    func testFirstFrameBetweenHostReadAndPublicationConverges() async throws {
        let root = try XCTUnwrap(self.tempDir)
        let start = ScreencastFixtures.start
        let clock = TestSessionClock(initialDate: start)
        let writer = TestBroadcastWriter()
        let session = ScreencastBroadcastSession(sampleExclusion: { _ in nil }, rootURL: root, writer: writer, clock: { clock.now() })
        let id = UUID()
        session.broadcastStarted(sessionID: id)
        let hostClock = MockObserverClock(now: start.addingTimeInterval(0.5))
        let uploader = MobileSegmentUploader(store: MobileSegmentStore(rootURL: root.appendingPathComponent("MobileSegment")), clock: hostClock)
        let engine = MobileSegmentEngine(uploader: uploader, clock: hostClock)
        let manager = ScreencastManager(
            engine: engine, uploader: uploader, clock: hostClock, defaults: nil,
            rootURLProvider: { root }, darwin: StubScreencastDarwin(),
            sessionLivenessScanner: { _, _, _, _ in
                session.processSampleBuffer(Self.makeDummySampleBuffer(), kind: .video)
                return .observed(newestLastSeenAt: start, hasSessionUndecodableLiveness: false, hasFreshLiveness: true)
            }
        )
        await manager.reconcileScreencast(reason: .darwinNotification)
        let host = try XCTUnwrap(engine.currentScreencastHandoff())
        XCTAssertNotEqual(host.scheduleAnchorMs, session.scheduleAnchorMs)
        clock.advance(by: 1)
        session.tick()
        XCTAssertEqual(session.scheduleAnchorMs, host.scheduleAnchorMs)
        XCTAssertEqual(session.currentHandoff?.segmentID, host.segmentID)
        XCTAssertEqual(writer.openCount, 2)
    }

    @MainActor
    func testLateHostJoinsExactSecondWindowWithoutCuttingMovie() async throws {
        let root = try XCTUnwrap(self.tempDir)
        let clock = TestSessionClock(initialDate: ScreencastFixtures.start.addingTimeInterval(0.731))
        let writer = TestBroadcastWriter()
        let session = ScreencastBroadcastSession(sampleExclusion: { _ in nil }, rootURL: root, writer: writer, clock: { clock.now() })
        let id = UUID()
        session.broadcastStarted(sessionID: id)
        session.processSampleBuffer(Self.makeDummySampleBuffer(), kind: .video)
        let url = MobileSegmentScreencastPaths.url(root: root, relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        let initial = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastRuntimeRecord.self, from: url)
        XCTAssertEqual(initial.sessionHasVideo, true)
        XCTAssertEqual(initial.acceptedFrameCount, 1)
        clock.advance(by: 310)
        session.tick()
        let window = try XCTUnwrap(session.currentHandoff)
        XCTAssertEqual(session.currentWindowIndex, 1)
        let rotated = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastRuntimeRecord.self, from: url)
        XCTAssertEqual(rotated.sessionHasVideo, true)
        XCTAssertEqual(rotated.acceptedFrameCount, 0)
        session.processSampleBuffer(Self.makeDummySampleBuffer(), kind: .video)
        let next = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastRuntimeRecord.self, from: url)
        XCTAssertEqual(next.currentSegmentID, window.segmentID)
        XCTAssertEqual(next.acceptedFrameCount, 1)
        let hostClock = MockObserverClock(now: clock.now())
        let store = MobileSegmentStore(rootURL: root.appendingPathComponent("MobileSegment"))
        let uploader = MobileSegmentUploader(store: store, clock: hostClock)
        let engine = MobileSegmentEngine(uploader: uploader, clock: hostClock)
        let manager = ScreencastManager(
            engine: engine, uploader: uploader, clock: hostClock, defaults: nil,
            rootURLProvider: { root }, darwin: StubScreencastDarwin()
        )
        try writeLiveness(root: root, sessionID: id, segmentID: window.segmentID, lastSeenAt: clock.now())
        let part = MobileSegmentScreencastPaths.url(root: root, relativePath: window.screenPartRelativePath)
        try writeFragmentedMovie(to: part)
        let original = try Data(contentsOf: part)
        await manager.reconcileScreencast(reason: .foreground)
        let joined = try XCTUnwrap(engine.currentScreencastHandoff())
        XCTAssertEqual(joined.segmentID, window.segmentID)
        XCTAssertEqual(joined.scheduleAnchorMs, window.scheduleAnchorMs)
        session.tick()
        XCTAssertEqual(writer.openCount, 2)
        XCTAssertEqual(try Data(contentsOf: part), original)
        XCTAssertGreaterThan(session.currentHandoff?.revision ?? 0, window.revision)
    }

    func testSelfMintWindowZeroAndSidecar() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        // Wait 2s to self-mint
        clock.advance(by: 2.1)
        session.tick()

        XCTAssertNil(state.finishedError)
        XCTAssertTrue(writer.isOpen)

        let segmentID = try XCTUnwrap(session.currentHandoff?.segmentID)
        let sidecarURL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID)
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))

        let sidecar = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: sidecarURL)
        XCTAssertEqual(sidecar.windowIndex, 0)
        XCTAssertEqual(sidecar.sessionID, sessionID)
        XCTAssertNil(sidecar.endedAt)
    }

    /// Free space is never read up front (the extension's sandbox denies it); a window that fails
    /// for lack of space stops the share with the storage sentence.
    func testFullDiskAtPeriodBoundaryStopsWithTheStorageSentence() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()
        XCTAssertNil(state.finishedError)
        XCTAssertTrue(writer.isOpen)

        writer.finishOutcome = .storageFull("finish_status_3 AVFoundationErrorDomain -11807")
        clock.advance(by: 305.0)
        session.tick()

        XCTAssertEqual(state.finishedError?.domain, "app.solstone.swift.screencast")
        XCTAssertEqual(state.finishedError?.userInfo[NSLocalizedDescriptionKey] as? String, "screen stopped. this device is low on storage.")
        XCTAssertFalse(writer.isOpen)

        let diagURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.runtimeDiagnosticRelativePath(sessionID: sessionID)
        )
        let diag = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastDiagnostic.self, from: diagURL)
        XCTAssertEqual(diag.reason, .storageLow)
        XCTAssertEqual(diag.message, "finish_status_3 AVFoundationErrorDomain -11807")
    }

    /// A window that cannot open on a full disk is the storage stop, not a writer failure.
    func testFullDiskOpeningTheFirstWindowStopsWithTheStorageSentence() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        writer.openError = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )
        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        XCTAssertEqual(state.finishedError?.userInfo[NSLocalizedDescriptionKey] as? String, "screen stopped. this device is low on storage.")
    }

    /// On a full disk the small status writes usually fail first: that too is the storage stop.
    func testFullDiskOnTheLivenessWriteStopsWithTheStorageSentence() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )
        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()
        XCTAssertNil(state.finishedError)

        writer.livenessError = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        clock.advance(by: 2.1)
        session.tick()

        XCTAssertEqual(state.finishedError?.userInfo[NSLocalizedDescriptionKey] as? String, "screen stopped. this device is low on storage.")
        let diagURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.runtimeDiagnosticRelativePath(sessionID: sessionID)
        )
        let diag = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastDiagnostic.self, from: diagURL)
        XCTAssertEqual(diag.reason, .storageLow)
    }

    func testStaticScreenThreePeriodsNoSamplesRegression() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()
        let window0ID = try XCTUnwrap(session.currentHandoff?.segmentID)

        // Window 0 gets some frames
        writer.acceptedFrameCount = 120

        // Advance past window 0 into window 1 (at 301s)
        clock.advance(by: 301.0)
        session.tick()
        XCTAssertNil(state.finishedError)
        let window1ID = try XCTUnwrap(session.currentHandoff?.segmentID)
        XCTAssertNotEqual(window0ID, window1ID)

        let sidecar0URL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: window0ID)
            )
        )
        let sidecar0 = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: sidecar0URL)
        XCTAssertEqual(sidecar0.windowIndex, 0)
        XCTAssertNotNil(sidecar0.endedAt)
        XCTAssertEqual(sidecar0.acceptedFrameCount, 120)

        // Window 1 has NO samples (static screen). Liveness ticks occur every 2s
        writer.acceptedFrameCount = 0
        for _ in 1...10 {
            clock.advance(by: 2.0)
            session.tick()
            XCTAssertNil(state.finishedError)
        }

        // Advance past window 1 into window 2 (at 601s)
        clock.advance(by: 281.0)
        session.tick()
        XCTAssertNil(state.finishedError)
        let window2ID = try XCTUnwrap(session.currentHandoff?.segmentID)
        XCTAssertNotEqual(window1ID, window2ID)

        let sidecar1URL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: window1ID)
            )
        )
        let sidecar1 = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: sidecar1URL)
        XCTAssertEqual(sidecar1.windowIndex, 1)
        XCTAssertNotNil(sidecar1.endedAt)
        XCTAssertEqual(sidecar1.acceptedFrameCount, 0)

        // Window 2 has NO samples
        writer.acceptedFrameCount = 0
        for _ in 1...10 {
            clock.advance(by: 2.0)
            session.tick()
            XCTAssertNil(state.finishedError)
        }

        // Advance past window 2 into window 3 (at 901s)
        clock.advance(by: 281.0)
        session.tick()
        XCTAssertNil(state.finishedError)
        let window3ID = try XCTUnwrap(session.currentHandoff?.segmentID)
        XCTAssertNotEqual(window2ID, window3ID)

        let sidecar2URL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: window2ID)
            )
        )
        let sidecar2 = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: sidecar2URL)
        XCTAssertEqual(sidecar2.windowIndex, 2)
        XCTAssertNotNil(sidecar2.endedAt)
        XCTAssertEqual(sidecar2.acceptedFrameCount, 0)

        let sidecar3URL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: window3ID)
            )
        )
        let sidecar3 = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: sidecar3URL)
        XCTAssertEqual(sidecar3.windowIndex, 3)
        XCTAssertNil(sidecar3.endedAt)

        // Liveness kept writing throughout static screen and session never stopped
        XCTAssertGreaterThan(writer.writtenLivenessCount, 20)
        XCTAssertNil(state.finishedError)
    }

    func testOwnSessionRecordAdoptedOnTickAndForeignIgnored() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)

        // Write a foreign session record
        let foreignHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 1,
            eventID: UUID(),
            sessionID: UUID(),
            segmentID: UUID(),
            sourceSetVersion: 1,
            sourceSet: [.screencast],
            startedAt: clock.now(),
            segmentDirectoryRelativePath: "active/\(UUID().uuidString)",
            screenPartRelativePath: "screen.part",
            screenFinalRelativePath: "screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: 1_700_000_000_000,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: clock.now()
        )
        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        try MobileSegmentScreencastJSONStore.write(foreignHandoff, to: handoffURL)

        // Tick: foreign record must NOT be adopted
        clock.advance(by: 0.5)
        session.tick()
        XCTAssertFalse(writer.isOpen)

        // Now write own session record
        let expectedOwnSegmentID = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: 1_700_000_000_500,
            windowIndex: 0,
            schedulePeriodSeconds: 300
        )
        let ownHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 1,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: expectedOwnSegmentID,
            sourceSetVersion: 1,
            sourceSet: [.audio, .screencast],
            startedAt: clock.now(),
            segmentDirectoryRelativePath: "active/\(expectedOwnSegmentID.uuidString)",
            screenPartRelativePath: "active/\(expectedOwnSegmentID.uuidString)/screen.part",
            screenFinalRelativePath: "active/\(expectedOwnSegmentID.uuidString)/screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: 1_700_000_000_500,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: clock.now()
        )
        try MobileSegmentScreencastJSONStore.write(ownHandoff, to: handoffURL)

        clock.advance(by: 0.5)
        session.tick()

        XCTAssertTrue(writer.isOpen)
        XCTAssertEqual(session.currentHandoff?.segmentID, expectedOwnSegmentID)
        XCTAssertEqual(session.scheduleAnchorMs, 1_700_000_000_500)
    }

    func testKeptBothAtABoundaryOpensTheNextWindowAndAtTheEndStopsWithoutAnError() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        writer.finishOutcome = .keptBoth
        let state = TestSessionState()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: UUID())
        clock.advance(by: 2.1)
        session.tick()
        let opensBeforeBoundary = writer.openCount
        clock.advance(by: 300)
        session.tick()

        XCTAssertNil(state.finishedError)
        XCTAssertEqual(session.currentWindowIndex, 1)
        XCTAssertEqual(writer.openCount, opensBeforeBoundary + 1)

        session.broadcastFinished()
        XCTAssertNil(state.finishedError)
    }

    func testAHandoffThatCouldNotMoveTheBytesStillStopsTheBroadcast() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        writer.finishOutcome = .filesystemHandoffFailure("move_failed")
        let state = TestSessionState()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: UUID())
        clock.advance(by: 2.1)
        session.tick()
        clock.advance(by: 300)
        session.tick()

        XCTAssertNotNil(state.finishedError)
    }

    func testAWriterFailureAtStopNamesItsCauseInTheDiagnosticsExport() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        writer.finishOutcome = .writerFailure("writer_status_3 AVFoundationErrorDomain -11800 < NSOSStatusErrorDomain -12780")
        let state = TestSessionState()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: UUID())
        clock.advance(by: 2.1)
        session.tick()
        clock.advance(by: 30)
        session.broadcastFinished()

        let export = JournalEventStore(rootURL: JournalEventStore.directory(inAppGroupRoot: self.tempDir))
            .diagnosticSection(now: clock.now())
        XCTAssertTrue(export.contains("screencast writer_failure"), export)
        XCTAssertTrue(export.contains("message=\"writer_status_3 AVFoundationErrorDomain -11800 < NSOSStatusErrorDomain -12780\""), export)
    }

    func testForwardClockRotatesOnceIntoWindowContainingNow() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()
        XCTAssertEqual(session.currentWindowIndex, 0)

        // Jump clock forward by 1250 seconds (index 4)
        clock.advance(by: 1250.0)
        session.tick()

        XCTAssertNil(state.finishedError)
        XCTAssertEqual(session.currentWindowIndex, 4)
    }

    func testBackwardClockDoesNotReopenEarlierWindow() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        // Move to window 1
        clock.advance(by: 301.0)
        session.tick()
        XCTAssertEqual(session.currentWindowIndex, 1)

        // Move clock backward to window 0 time
        clock.set(to: Date(timeIntervalSince1970: 1_700_000_100))
        session.tick()

        XCTAssertNil(state.finishedError)
        XCTAssertEqual(session.currentWindowIndex, 1)
    }

    func testSelfMintFramesThenSupersededFinalizesPlayableSliver() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()
        let selfMintedID = try XCTUnwrap(session.currentHandoff?.segmentID)

        writer.acceptedFrameCount = 30
        clock.advance(by: 3.0)

        // Host writes a new handoff record at t=5.1
        let expectedHostSegmentID = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: 1_700_000_005_100,
            windowIndex: 0,
            schedulePeriodSeconds: 300
        )
        let hostHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 2,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: expectedHostSegmentID,
            sourceSetVersion: 1,
            sourceSet: [.audio, .screencast],
            startedAt: clock.now(),
            segmentDirectoryRelativePath: "active/\(expectedHostSegmentID.uuidString)",
            screenPartRelativePath: "active/\(expectedHostSegmentID.uuidString)/screen.part",
            screenFinalRelativePath: "active/\(expectedHostSegmentID.uuidString)/screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: 1_700_000_005_100,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: clock.now()
        )
        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        try MobileSegmentScreencastJSONStore.write(hostHandoff, to: handoffURL)

        session.tick()

        XCTAssertEqual(session.currentHandoff?.segmentID, expectedHostSegmentID)

        // Self-minted window was closed and finalized with frames
        let selfMintedSidecarURL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: selfMintedID)
            )
        )
        let selfMintedSidecar = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: selfMintedSidecarURL)
        XCTAssertNotNil(selfMintedSidecar.endedAt)
        XCTAssertEqual(selfMintedSidecar.acceptedFrameCount, 30)
    }

    func testFailedHeartbeatWriteErrorExits() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()
        XCTAssertNil(state.finishedError)

        // Make heartbeat fail
        writer.shouldFailLiveness = true
        clock.advance(by: 2.0)
        session.tick()

        XCTAssertNotNil(state.finishedError)
        XCTAssertEqual(state.finishedError?.domain, "app.solstone.swift.screencast")
        XCTAssertEqual(state.finishedError?.userInfo[NSLocalizedDescriptionKey] as? String, "screen is unavailable")
        XCTAssertFalse(writer.isOpen)
    }

    func testTickSupersedingHandoffWithSameAnchorUpdatesRevisionOnly() throws {
        let anchorMs: Int64 = 1_700_000_000_000
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_010))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let segmentID0 = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: anchorMs,
            windowIndex: 0,
            schedulePeriodSeconds: 300
        )
        let initialHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 1,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID0,
            sourceSetVersion: 1,
            sourceSet: [.screencast],
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            segmentDirectoryRelativePath: "active/\(segmentID0.uuidString)",
            screenPartRelativePath: "active/\(segmentID0.uuidString)/screen.part",
            screenFinalRelativePath: "active/\(segmentID0.uuidString)/screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: anchorMs,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: clock.now()
        )
        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        try MobileSegmentScreencastJSONStore.write(initialHandoff, to: handoffURL)

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        session.tick()
        XCTAssertEqual(session.currentWindowIndex, 0)
        XCTAssertTrue(writer.isOpen)

        writer.acceptedFrameCount = 15

        // Same anchor, updated revision and source set
        let updatedHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 2,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID0,
            sourceSetVersion: 2,
            sourceSet: [.audio, .screencast],
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            segmentDirectoryRelativePath: "active/\(segmentID0.uuidString)",
            screenPartRelativePath: "active/\(segmentID0.uuidString)/screen.part",
            screenFinalRelativePath: "active/\(segmentID0.uuidString)/screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: anchorMs,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: clock.now()
        )
        try MobileSegmentScreencastJSONStore.write(updatedHandoff, to: handoffURL)

        clock.advance(by: 5.0)
        session.tick()

        // Writer was NOT closed, window index still 0, revision updated
        XCTAssertTrue(writer.isOpen)
        XCTAssertEqual(session.currentWindowIndex, 0)
        XCTAssertEqual(session.currentHandoff?.revision, 2)
        XCTAssertEqual(session.currentHandoff?.sourceSet, [.audio, .screencast])
    }

    func testAdoptInitialHandoffOpensDerivedWindowContainingNow() throws {
        let anchorMs: Int64 = 1_700_000_000_000
        // Clock is 350s in -> window 1
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_350))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let segmentID0 = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: anchorMs,
            windowIndex: 0,
            schedulePeriodSeconds: 300
        )
        let initialHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 1,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID0,
            sourceSetVersion: 1,
            sourceSet: [.screencast],
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            segmentDirectoryRelativePath: "active/\(segmentID0.uuidString)",
            screenPartRelativePath: "active/\(segmentID0.uuidString)/screen.part",
            screenFinalRelativePath: "active/\(segmentID0.uuidString)/screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: anchorMs,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        try MobileSegmentScreencastJSONStore.write(initialHandoff, to: handoffURL)

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        session.tick()

        let expectedSegmentID1 = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: anchorMs,
            windowIndex: 1,
            schedulePeriodSeconds: 300
        )
        XCTAssertEqual(session.currentWindowIndex, 1)
        XCTAssertEqual(session.currentHandoff?.segmentID, expectedSegmentID1)
        XCTAssertTrue(writer.isOpen)
    }

    // MARK: - Acceptance Test H: Earlier-anchor superseding closes current and opens derived window
    func testSupersedingHandoffWithEarlierAnchorClosesCurrentAndOpensDerivedWindow() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_010))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        // Session starts self-minting anchor at T=10s
        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()
        XCTAssertTrue(writer.isOpen)
        let initialSelfMintedID = try XCTUnwrap(session.currentHandoff?.segmentID)
        writer.acceptedFrameCount = 20

        // Host posts earlier anchor at T=0s with revision 2
        let earlierAnchorMs: Int64 = 1_700_000_000_000
        let segmentID0 = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: earlierAnchorMs,
            windowIndex: 0,
            schedulePeriodSeconds: 300
        )
        let hostHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 2,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID0,
            sourceSetVersion: 2,
            sourceSet: [.screencast],
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            segmentDirectoryRelativePath: "active/\(segmentID0.uuidString)",
            screenPartRelativePath: "active/\(segmentID0.uuidString)/screen.part",
            screenFinalRelativePath: "active/\(segmentID0.uuidString)/screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: earlierAnchorMs,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: clock.now()
        )
        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        try MobileSegmentScreencastJSONStore.write(hostHandoff, to: handoffURL)

        clock.advance(by: 1.0)
        session.tick()

        // Old self-minted sidecar closed with endedAt and acceptedFrameCount == 20
        let oldSidecarURL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: initialSelfMintedID)
            )
        )
        let oldSidecar = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: oldSidecarURL)
        XCTAssertNotNil(oldSidecar.endedAt)
        XCTAssertEqual(oldSidecar.acceptedFrameCount, 20)

        // Session opened window containing now under earlier anchor (window 0)
        XCTAssertEqual(session.currentHandoff?.segmentID, segmentID0)
        XCTAssertEqual(session.currentHandoff?.scheduleAnchorMs, earlierAnchorMs)
        XCTAssertEqual(session.currentWindowIndex, 0)
    }

    // MARK: - Acceptance Test I: Same-anchor higher revision at window k points at k+1, updates revision only until boundary
    func testSupersedingHandoffWithSameAnchorAtWindow1PointsAtWindow2UpdatesRevisionOnlyUntilBoundary() throws {
        let anchorMs: Int64 = 1_700_000_000_000
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let segmentID0 = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: anchorMs,
            windowIndex: 0,
            schedulePeriodSeconds: 300
        )
        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        let initialHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 1,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID0,
            sourceSetVersion: 1,
            sourceSet: [.screencast],
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            segmentDirectoryRelativePath: "active/\(segmentID0.uuidString)",
            screenPartRelativePath: "active/\(segmentID0.uuidString)/screen.part",
            screenFinalRelativePath: "active/\(segmentID0.uuidString)/screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: anchorMs,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: clock.now()
        )
        try MobileSegmentScreencastJSONStore.write(initialHandoff, to: handoffURL)

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        session.tick()
        XCTAssertEqual(session.currentWindowIndex, 0)

        // Advance to window 1 (T=301s)
        clock.advance(by: 301.0)
        session.tick()
        XCTAssertEqual(session.currentWindowIndex, 1)
        let segmentID1 = try XCTUnwrap(session.currentHandoff?.segmentID)
        writer.acceptedFrameCount = 50

        // Host writes revision 2 pointing at window 2 with same anchor
        let segmentID2 = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: anchorMs,
            windowIndex: 2,
            schedulePeriodSeconds: 300
        )
        let republishHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 2,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID2,
            sourceSetVersion: 2,
            sourceSet: [.screencast],
            startedAt: Date(timeIntervalSince1970: 1_700_000_600),
            segmentDirectoryRelativePath: "active/\(segmentID2.uuidString)",
            screenPartRelativePath: "active/\(segmentID2.uuidString)/screen.part",
            screenFinalRelativePath: "active/\(segmentID2.uuidString)/screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: anchorMs,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: clock.now()
        )
        try MobileSegmentScreencastJSONStore.write(republishHandoff, to: handoffURL)

        // Tick at T=305s (still within window 1)
        clock.advance(by: 4.0)
        session.tick()

        XCTAssertEqual(session.currentWindowIndex, 1)
        XCTAssertEqual(session.currentHandoff?.segmentID, segmentID1)
        XCTAssertEqual(session.currentHandoff?.revision, 2)
        XCTAssertTrue(writer.isOpen)

        let sidecar1URL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID1)
            )
        )
        let sidecar1 = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: sidecar1URL)
        XCTAssertNil(sidecar1.endedAt)

        // Advance to T=601s (window 2)
        clock.advance(by: 296.0)
        session.tick()

        XCTAssertEqual(session.currentWindowIndex, 2)
        XCTAssertEqual(session.currentHandoff?.segmentID, segmentID2)

        let closedSidecar1 = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: sidecar1URL)
        XCTAssertNotNil(closedSidecar1.endedAt)
    }

    // MARK: - Acceptance Test J: Anchor two periods behind on adoptInitial opens derived window 2
    func testAdoptInitialHandoffTwoPeriodsBehindOpensDerivedWindow() throws {
        let anchorMs: Int64 = 1_700_000_000_000
        // Clock is at +650s -> window index 2
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_650))
        let writer = TestBroadcastWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let segmentID0 = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: anchorMs,
            windowIndex: 0,
            schedulePeriodSeconds: 300
        )
        let initialHandoff = MobileSegmentScreencastHandoffRecord(
            revision: 1,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID0,
            sourceSetVersion: 1,
            sourceSet: [.screencast],
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            segmentDirectoryRelativePath: "active/\(segmentID0.uuidString)",
            screenPartRelativePath: "active/\(segmentID0.uuidString)/screen.part",
            screenFinalRelativePath: "active/\(segmentID0.uuidString)/screen.mp4",
            desiredState: .writing,
            scheduleAnchorMs: anchorMs,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        try MobileSegmentScreencastJSONStore.write(initialHandoff, to: handoffURL)

        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        session.tick()

        let expectedSegmentID2 = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: anchorMs,
            windowIndex: 2,
            schedulePeriodSeconds: 300
        )
        XCTAssertEqual(session.currentWindowIndex, 2)
        XCTAssertEqual(session.currentHandoff?.segmentID, expectedSegmentID2)

        let sidecar2URL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: expectedSegmentID2)
            )
        )
        let sidecar2 = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: sidecar2URL)
        XCTAssertEqual(sidecar2.windowIndex, 2)
    }

    func testLiveSamplesSkipGlowIncludingDelayedDeliveryAndResume() async throws {
        let writer = TestBroadcastWriter()
        let audio = TestBroadcastAudioWriter()
        let session = ScreencastBroadcastSession(rootURL: self.tempDir, writer: writer, audioWriter: audio)
        let isolation = try GlowIsolation(root: AppGroupContainer.rootURL())
        try GlowIsolation.beginBroadcast()
        session.broadcastStarted(sessionID: UUID())
        defer { session.broadcastFinished() }

        func samples() throws -> (CMSampleBuffer, CMSampleBuffer) {
            let pts = CMClockGetTime(CMClockGetHostTimeClock())
            var image: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &image), kCVReturnSuccess)
            let frame = try XCTUnwrap(image)
            let format = try CMVideoFormatDescription(imageBuffer: frame)
            let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            let video = try CMSampleBuffer(imageBuffer: frame, formatDescription: format, sampleTiming: timing)
            return (video, self.makePCMSampleBuffer(frameCount: 1, pts: pts))
        }

        func deliver(_ pair: (CMSampleBuffer, CMSampleBuffer), expected: Int) {
            session.processSampleBuffer(pair.0, kind: .video)
            session.processSampleBuffer(pair.1, kind: .audioMic)
            XCTAssertEqual(writer.acceptedFrameCount, expected)
            XCTAssertEqual(audio.appendCount, expected)
        }

        deliver(try samples(), expected: 1)
        let fd = try isolation.begin()
        let during: (CMSampleBuffer, CMSampleBuffer)
        do {
            defer { try? isolation.end(fd) }
            during = try samples()
            deliver(during, expected: 1)
        }
        // Isolation deliberately includes the whole closing second.
        try await Task.sleep(for: .milliseconds(1100))
        deliver(during, expected: 1)
        deliver(try samples(), expected: 2)
    }

    func testUnverifiedSamplesNeverReachEitherWriter() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let audioWriter = TestBroadcastAudioWriter()
        let session = ScreencastBroadcastSession(
            rootURL: self.tempDir,
            writer: writer,
            audioWriter: audioWriter,
            clock: { clock.now() }
        )
        session.broadcastStarted(sessionID: UUID())
        clock.advance(by: 2.1)
        session.tick()
        let sample = Self.makeDummySampleBuffer()
        session.processSampleBuffer(sample, kind: .video)
        session.processSampleBuffer(sample, kind: .audioMic)
        XCTAssertEqual(writer.acceptedFrameCount, 0)
        XCTAssertEqual(audioWriter.openedCount, 0)
        session.broadcastFinished()
    }

    // Routing fixtures use a synthetic clock and buffers with no live broadcast baseline.
    func testSampleKindRoutingAndLazyAudioOpen() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let audioWriter = TestBroadcastAudioWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: writer,
            audioWriter: audioWriter,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        let dummySample = Self.makeDummySampleBuffer()

        // Before any mic sample, audio writer is not opened
        XCTAssertFalse(audioWriter.isOpen)
        XCTAssertEqual(audioWriter.openedCount, 0)

        // Video sample routed to writer only
        session.processSampleBuffer(dummySample, kind: .video)
        XCTAssertEqual(writer.acceptedFrameCount, 1)
        XCTAssertFalse(audioWriter.isOpen)
        XCTAssertEqual(audioWriter.appendCount, 0)

        // Dropped types do not route to either writer
        session.processSampleBuffer(dummySample, kind: .audioApp)
        session.processSampleBuffer(dummySample, kind: .unknown)
        XCTAssertEqual(writer.acceptedFrameCount, 1)
        XCTAssertFalse(audioWriter.isOpen)
        XCTAssertEqual(audioWriter.appendCount, 0)

        // First mic sample lazily opens audio writer and appends
        session.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertTrue(audioWriter.isOpen)
        XCTAssertEqual(audioWriter.openedCount, 1)
        XCTAssertEqual(audioWriter.appendCount, 1)
        XCTAssertEqual(writer.acceptedFrameCount, 1)

        // Second mic sample appends without re-opening
        session.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertEqual(audioWriter.openedCount, 1)
        XCTAssertEqual(audioWriter.appendCount, 2)
    }

    func testFiveFinishPathsAudioThenScreenOrdering() throws {
        final class FinishTracker: @unchecked Sendable {
            var order: [String] = []
            func record(_ name: String) {
                self.order.append(name)
            }
        }

        for pathIndex in 0..<5 {
            let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
            let writer = TestBroadcastWriter()
            let audioWriter = TestBroadcastAudioWriter()
            let state = TestSessionState()
            let sessionID = UUID()

            let tracker = FinishTracker()
            audioWriter.onFinish = { tracker.record("audio") }
            writer.onFinish = { tracker.record("video") }

            let session = ScreencastBroadcastSession(
                sampleExclusion: { _ in nil },
                rootURL: self.tempDir,
                writer: writer,
                audioWriter: audioWriter,
                clock: { clock.now() },
                postChanged: {},
                finishWithError: { state.finishedError = $0 }
            )

            session.broadcastStarted(sessionID: sessionID)
            clock.advance(by: 2.1)
            session.tick()

            let dummySample = Self.makeDummySampleBuffer()
            session.processSampleBuffer(dummySample, kind: .audioMic)
            XCTAssertTrue(audioWriter.isOpen)

            switch pathIndex {
            case 0:
                // Path 1: tick liveness write failure
                writer.shouldFailLiveness = true
                session.tick()
            case 1:
                // Path 2: tick schedule anchor change
                let newHandoff = MobileSegmentScreencastHandoffRecord(
                    schemaVersion: 1,
                    revision: 2,
                    eventID: UUID(),
                    sessionID: sessionID,
                    segmentID: UUID(),
                    sourceSetVersion: 1,
                    sourceSet: [.screencast],
                    startedAt: clock.now(),
                    segmentDirectoryRelativePath: "MobileSegment/active/\(UUID().uuidString)",
                    screenPartRelativePath: "MobileSegment/active/\(UUID().uuidString)/screen.mp4.part",
                    screenFinalRelativePath: "MobileSegment/active/\(UUID().uuidString)/screen.mp4",
                    desiredState: .writing,
                    scheduleAnchorMs: 1_700_000_500_000,
                    schedulePeriodSeconds: 300,
                    lastHostUpdateAt: clock.now()
                )
                let handoffURL = MobileSegmentScreencastPaths.url(
                    root: self.tempDir,
                    relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
                )
                try MobileSegmentScreencastJSONStore.write(newHandoff, to: handoffURL)
                session.tick()
            case 2:
                // Path 3: broadcastFinished
                session.broadcastFinished()
            case 3:
                // Path 4: rotate on a full disk
                writer.finishOutcome = .storageFull("disk_full")
                clock.advance(by: 305)
                session.tick()
            case 4:
                // Path 5: rotate period boundary
                clock.advance(by: 305)
                session.tick()
            default:
                break
            }

            XCTAssertEqual(tracker.order, ["audio", "video"], "Failed finish ordering for path \(pathIndex)")
        }
    }

    func testAudioOpenFailureDoesNotFailSession() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let audioWriter = TestBroadcastAudioWriter()
        audioWriter.shouldFailOpen = true
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: writer,
            audioWriter: audioWriter,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        let dummySample = Self.makeDummySampleBuffer()
        session.processSampleBuffer(dummySample, kind: .audioMic)

        // Session must NOT fail with diagnostic when audio open fails
        XCTAssertNil(state.finishedError)
        XCTAssertFalse(audioWriter.isOpen)

        // Further mic samples are stopped for this window
        session.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertEqual(audioWriter.openedCount, 0)
        XCTAssertEqual(audioWriter.appendCount, 0)

        // Video processing continues normally
        session.processSampleBuffer(dummySample, kind: .video)
        XCTAssertEqual(writer.acceptedFrameCount, 1)
    }

    func testAudioAppendFailureDoesNotFailSession() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let audioWriter = TestBroadcastAudioWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: writer,
            audioWriter: audioWriter,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        let dummySample = Self.makeDummySampleBuffer()
        session.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertTrue(audioWriter.isOpen)
        XCTAssertEqual(audioWriter.appendCount, 1)

        // Trigger append failure on second sample
        audioWriter.shouldFailAppend = true
        session.processSampleBuffer(dummySample, kind: .audioMic)

        // Session must NOT fail with diagnostic
        XCTAssertNil(state.finishedError)

        // Further mic samples do not append (stopped for window)
        audioWriter.shouldFailAppend = false
        session.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertEqual(audioWriter.appendCount, 1)

        // Video processing continues normally
        session.processSampleBuffer(dummySample, kind: .video)
        XCTAssertEqual(writer.acceptedFrameCount, 1)
    }

    func testMicBeforeFirstVideoOpensWindow() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let audioWriter = TestBroadcastAudioWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: writer,
            audioWriter: audioWriter,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        let dummySample = Self.makeDummySampleBuffer()
        session.processSampleBuffer(dummySample, kind: .audioMic)

        let segmentID = try XCTUnwrap(session.currentHandoff?.segmentID)
        let sidecarURL = MobileSegmentScreencastPaths.screenWindowURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID)
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
        XCTAssertEqual(writer.acceptedFrameCount, 0)
        XCTAssertTrue(audioWriter.isOpen)
        XCTAssertEqual(audioWriter.appendCount, 1)
    }

    func testPostFinishAndDroppedSamplesReachNeitherWriter() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let audioWriter = TestBroadcastAudioWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: writer,
            audioWriter: audioWriter,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        let dummySample = Self.makeDummySampleBuffer()
        session.processSampleBuffer(dummySample, kind: .video)
        session.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertEqual(writer.acceptedFrameCount, 1)
        XCTAssertEqual(audioWriter.appendCount, 1)

        session.broadcastFinished()

        // Samples after broadcastFinished must reach neither writer
        session.processSampleBuffer(dummySample, kind: .video)
        session.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertEqual(writer.acceptedFrameCount, 1)
        XCTAssertEqual(audioWriter.appendCount, 1)

        // Reset session for liveness fail test
        let writer2 = TestBroadcastWriter()
        writer2.shouldFailLiveness = true
        let audioWriter2 = TestBroadcastAudioWriter()
        let session2 = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: writer2,
            audioWriter: audioWriter2,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )
        session2.broadcastStarted(sessionID: UUID())
        clock.advance(by: 2.1)
        session2.tick() // Heartbeat liveness fails -> shouldDropSamples = true

        session2.processSampleBuffer(dummySample, kind: .video)
        session2.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertEqual(writer2.acceptedFrameCount, 0)
        XCTAssertEqual(audioWriter2.appendCount, 0)
    }

    func testMicOnlyZeroFramesKeepsAudio() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let realAudioWriter = ScreencastBroadcastAudioWriter()
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: writer,
            audioWriter: realAudioWriter,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        let segmentID = try XCTUnwrap(session.currentHandoff?.segmentID)
        let screenAudioURL = MobileSegmentScreencastPaths.screenAudioURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID)
            )
        )

        let sample = self.makePCMSampleBuffer(pts: CMTime(value: 0, timescale: 16000))
        session.processSampleBuffer(sample, kind: .audioMic)

        session.broadcastFinished()

        XCTAssertEqual(writer.acceptedFrameCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: screenAudioURL.path))
    }

    func testDifferentAnchorNextMicOpensNewDirectory() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let audioWriter = TestBroadcastAudioWriter()
        let tracker = SessionTestEventTracker()
        writer.tracker = tracker
        audioWriter.tracker = tracker
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: writer,
            audioWriter: audioWriter,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        let handoff1 = try XCTUnwrap(session.currentHandoff)
        let dummySample = Self.makeDummySampleBuffer()
        session.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertEqual(audioWriter.openedCount, 1)
        XCTAssertEqual(audioWriter.openedHandoff?.segmentID, handoff1.segmentID)

        // Trigger path 2: different scheduleAnchorMs in stored handoff
        let anchor2 = handoff1.scheduleAnchorMs + 300_000
        let seg2ID = MobileSegmentScreencastIdentity.segmentID(sessionID: sessionID, scheduleAnchorMs: anchor2, windowIndex: 0)
        let handoff2 = MobileSegmentScreencastHandoffRecord(
            revision: 2,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: seg2ID,
            sourceSetVersion: 1,
            sourceSet: [.screencast],
            startedAt: clock.now(),
            segmentDirectoryRelativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: seg2ID),
            screenPartRelativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: seg2ID),
            screenFinalRelativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: seg2ID),
            desiredState: .writing,
            scheduleAnchorMs: anchor2,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: clock.now()
        )
        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        try MobileSegmentScreencastJSONStore.write(handoff2, to: handoffURL)

        session.tick() // Adopts handoff2, closes old window (audio finish then screen finish)

        // Send mic sample on the new anchor
        session.processSampleBuffer(dummySample, kind: .audioMic)
        XCTAssertEqual(audioWriter.openedCount, 2)
        XCTAssertEqual(audioWriter.openedHandoff?.segmentID, seg2ID)

        // Verify events order: audioOpen(1), audioAppend, audioFinish, videoFinish, audioOpen(2), audioAppend
        XCTAssertEqual(tracker.events, [
            .audioOpen(handoff1.segmentID),
            .audioAppend,
            .audioFinish,
            .videoFinish,
            .audioOpen(seg2ID),
            .audioAppend
        ])
    }

    func testTimeoutBound() throws {
        XCTAssertEqual(ScreencastBroadcastAudioWriter.finishTimeoutSeconds, 1)
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        let realAudioWriter = ScreencastBroadcastAudioWriter(finishWriting: { _ in })
        let state = TestSessionState()
        let sessionID = UUID()

        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: writer,
            audioWriter: realAudioWriter,
            clock: { clock.now() },
            postChanged: {},
            finishWithError: { state.finishedError = $0 }
        )

        session.broadcastStarted(sessionID: sessionID)
        clock.advance(by: 2.1)
        session.tick()

        let segmentID = try XCTUnwrap(session.currentHandoff?.segmentID)
        let screenAudioPartURL = MobileSegmentScreencastPaths.screenAudioPartURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID)
            )
        )
        let screenAudioURL = MobileSegmentScreencastPaths.screenAudioURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID)
            )
        )

        let sample = self.makePCMSampleBuffer(pts: CMTime(value: 0, timescale: 16000))
        session.processSampleBuffer(sample, kind: .audioMic)

        session.broadcastFinished()

        XCTAssertNil(state.finishedError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: screenAudioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: screenAudioPartURL.path))
    }

    func testRecoveryProbe() async throws {
        let realAudioWriter = ScreencastBroadcastAudioWriter()
        let sessionID = UUID()
        let segmentID = UUID()
        let handoff = MobileSegmentScreencastHandoffRecord(
            revision: 1,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID,
            sourceSetVersion: 1,
            sourceSet: [.screencast],
            startedAt: Date(),
            segmentDirectoryRelativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID),
            screenPartRelativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: segmentID),
            screenFinalRelativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: segmentID),
            desiredState: .writing,
            scheduleAnchorMs: 0,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: Date()
        )

        try realAudioWriter.open(rootURL: self.tempDir, handoff: handoff, now: Date())

        // Append 30 buffers of 0.1s each = 3.0s of audio, spanning movieFragmentInterval
        for i in 0..<30 {
            let pts = CMTime(value: Int64(i * 1600), timescale: 16000)
            let sample = self.makePCMSampleBuffer(pts: pts)
            try realAudioWriter.appendAudio(sample, now: Date())
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        // Do NOT call finish
        XCTAssertGreaterThan(realAudioWriter.acceptedSampleCount, 0, "expected audio writer to accept samples")

        let partURL = MobileSegmentScreencastPaths.screenAudioPartURL(
            inSegmentDirectory: MobileSegmentScreencastPaths.url(
                root: self.tempDir,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID)
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: partURL.path))
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.intValue ?? 0

        // With shouldOptimizeForNetworkUse = false and movieFragmentInterval = 1s, AVAssetWriter
        // flushes completed AAC fragments before finishWriting so a lock-kill leaves a probeable .part.
        XCTAssertGreaterThan(fileSize, 0, "expected fragmented AAC .part bytes before finishWriting")
        let probed = await MobileSegmentDuration.probeContainerDuration(at: partURL)
        XCTAssertGreaterThan(probed ?? 0, 0, "expected unfinalized fragmented AAC .part to be probeable")
    }

    func testProbeContainerDurationReadsM4aPartSymlink() async throws {
        let partURL = self.tempDir.appendingPathComponent("probe-test.m4a.part")
        try MobileSegmentTestFixtures.writeReadableAudio(at: partURL, seconds: 5)
        let probed = await MobileSegmentDuration.probeContainerDuration(at: partURL)
        XCTAssertNotNil(probed, "probeContainerDuration failed on .m4a.part")
        if let probed {
            XCTAssertGreaterThan(probed, 0)
        }
    }

    func testSkipsSampleExclusionWhenWriterDeclinesVideoAndTracksHiddenCount() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let writer = TestBroadcastWriter()
        writer.shouldAcceptVideo = false
        let exclusionCalls = OSAllocatedUnfairLock(initialState: 0)
        let currentReason = OSAllocatedUnfairLock<GlowIsolation.SampleExclusionReason?>(initialState: .futurePTS)
        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in
                exclusionCalls.withLock { $0 += 1 }
                return currentReason.withLock { $0 }
            },
            rootURL: self.tempDir,
            writer: writer,
            clock: { clock.now() }
        )
        let sessionID = UUID()
        session.broadcastStarted(sessionID: sessionID)
        let sample = Self.makeDummySampleBuffer()

        // Declined video frame skips sampleExclusion completely.
        session.processSampleBuffer(sample, kind: .video)
        XCTAssertEqual(exclusionCalls.withLock { $0 }, 0)
        XCTAssertEqual(session.hiddenFrameCount, 0)
        XCTAssertNil(session.lastHiddenReason)

        // When hiddenFrameCount == 0, runtime JSON omits both keys.
        let runtimeURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )
        let initialJSON = try String(contentsOf: runtimeURL, encoding: .utf8)
        XCTAssertFalse(initialJSON.contains("hiddenFrameCount"), initialJSON)
        XCTAssertFalse(initialJSON.contains("lastHiddenReason"), initialJSON)

        // Accepting video triggers sampleExclusion and records first hidden frame immediately while acceptedFrameCount == 0.
        writer.shouldAcceptVideo = true
        session.processSampleBuffer(sample, kind: .video)
        XCTAssertEqual(exclusionCalls.withLock { $0 }, 1)
        XCTAssertEqual(session.hiddenFrameCount, 1)
        XCTAssertEqual(session.lastHiddenReason, "futurePTS")
        let afterFirst = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastRuntimeRecord.self, from: runtimeURL)
        XCTAssertEqual(afterFirst.hiddenFrameCount, 1)
        XCTAssertEqual(afterFirst.lastHiddenReason, "futurePTS")

        // Second hidden frame accumulates and flushes on heartbeat tick.
        currentReason.withLock { $0 = .activeOrPastGlow }
        session.processSampleBuffer(sample, kind: .video)
        XCTAssertEqual(session.hiddenFrameCount, 2)
        XCTAssertEqual(session.lastHiddenReason, "activeOrPastGlow")
        clock.advance(by: 2.1)
        session.tick()
        let afterTick = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastRuntimeRecord.self, from: runtimeURL)
        XCTAssertEqual(afterTick.hiddenFrameCount, 2)
        XCTAssertEqual(afterTick.lastHiddenReason, "activeOrPastGlow")

        // Hidden count survives window rollover and resets on a new broadcastStarted.
        clock.advance(by: 300)
        session.tick()
        XCTAssertEqual(session.hiddenFrameCount, 2)
        session.broadcastStarted(sessionID: UUID())
        XCTAssertEqual(session.hiddenFrameCount, 0)
        XCTAssertNil(session.lastHiddenReason)

        // Literal pre-change runtime JSON without hiddenFrameCount/lastHiddenReason decodes as nil.
        let legacyJSON = """
        {"acceptedFrameCount":0,"currentHandoffRevision":null,"currentSegmentID":null,"droppedFrameCount":0,"lastSeenAt":"2026-12-17T00:00:00Z","revision":1,"schemaVersion":1,"sessionID":"\(sessionID.uuidString)","startedAt":"2026-12-17T00:00:00Z","state":"broadcastStarted"}
        """
        let decoded = try MobileSegmentScreencastJSONStore.decoder().decode(
            MobileSegmentScreencastRuntimeRecord.self,
            from: Data(legacyJSON.utf8)
        )
        XCTAssertNil(decoded.hiddenFrameCount)
        XCTAssertNil(decoded.lastHiddenReason)
    }

    func testReadHandoffCachesStatAndDoesNotCacheInvalidJSON() throws {
        let clock = TestSessionClock(initialDate: Date(timeIntervalSince1970: 1_700_000_000))
        let session = ScreencastBroadcastSession(
            sampleExclusion: { _ in nil },
            rootURL: self.tempDir,
            writer: TestBroadcastWriter(),
            clock: { clock.now() }
        )
        let handoffURL = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        let sessionID = UUID()
        func makeHandoff(revision: Int64) -> MobileSegmentScreencastHandoffRecord {
            let seg = UUID()
            return MobileSegmentScreencastHandoffRecord(
                revision: revision,
                eventID: UUID(),
                sessionID: sessionID,
                segmentID: seg,
                sourceSetVersion: 1,
                sourceSet: [.screencast],
                startedAt: clock.now(),
                segmentDirectoryRelativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: seg),
                screenPartRelativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: seg),
                screenFinalRelativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: seg),
                desiredState: .writing,
                scheduleAnchorMs: 1_700_000_000_000,
                schedulePeriodSeconds: 300,
                lastHostUpdateAt: clock.now()
            )
        }

        // Unchanged file read twice decodes once.
        try MobileSegmentScreencastJSONStore.write(makeHandoff(revision: 1), to: handoffURL)
        XCTAssertEqual(session.readHandoff()?.revision, 1)
        XCTAssertEqual(session.readHandoff()?.revision, 1)
        XCTAssertEqual(session.handoffDecodeCount, 1)

        // Atomic replacement updates immediately and increments decode count.
        try MobileSegmentScreencastJSONStore.write(makeHandoff(revision: 2), to: handoffURL)
        XCTAssertEqual(session.readHandoff()?.revision, 2)
        XCTAssertEqual(session.handoffDecodeCount, 2)

        // Invalid JSON returns nil without caching nil or stale record across a subsequent read or valid write.
        try Data("not-json".utf8).write(to: handoffURL)
        XCTAssertNil(session.readHandoff())
        XCTAssertEqual(session.handoffDecodeCount, 3)
        XCTAssertNil(session.readHandoff())
        XCTAssertEqual(session.handoffDecodeCount, 4)
        try MobileSegmentScreencastJSONStore.write(makeHandoff(revision: 3), to: handoffURL)
        XCTAssertEqual(session.readHandoff()?.revision, 3)
        XCTAssertEqual(session.handoffDecodeCount, 5)

        // Deletion returns nil.
        try FileManager.default.removeItem(at: handoffURL)
        XCTAssertNil(session.readHandoff())
    }

    func testAudioWriterFinishWithZeroAcceptedSamplesDoesNotPublishFinalFile() throws {
        let writer = ScreencastBroadcastAudioWriter()
        let sessionID = UUID()
        let segmentID = UUID()
        let now = Date()
        let handoff = MobileSegmentScreencastHandoffRecord(
            revision: 1,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID,
            sourceSetVersion: 1,
            sourceSet: [.screencast],
            startedAt: now,
            segmentDirectoryRelativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID),
            screenPartRelativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: segmentID),
            screenFinalRelativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: segmentID),
            desiredState: .writing,
            scheduleAnchorMs: 0,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: now
        )

        try writer.open(rootURL: self.tempDir, handoff: handoff, now: now)
        let segmentDir = MobileSegmentScreencastPaths.url(
            root: self.tempDir,
            relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID)
        )
        let partURL = MobileSegmentScreencastPaths.screenAudioPartURL(inSegmentDirectory: segmentDir)
        let finalURL = MobileSegmentScreencastPaths.screenAudioURL(inSegmentDirectory: segmentDir)
        try Data().write(to: partURL)

        writer.finish(now: now.addingTimeInterval(1))

        XCTAssertEqual(writer.acceptedSampleCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL.path))
    }

    private static func makeDummySampleBuffer() -> CMSampleBuffer {
        var formatDescription: CMFormatDescription?
        CMFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            mediaType: kCMMediaType_Audio,
            mediaSubType: kAudioFormatLinearPCM,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        )
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 16000),
            presentationTimeStamp: CMTime(value: 0, timescale: 16000),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        return sampleBuffer!
    }

    private func makePCMSampleBuffer(
        sampleRate: Float64 = 16000.0,
        channels: UInt32 = 1,
        frameCount: Int = 1600,
        pts: CMTime
    ) -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2 * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2 * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        let formatStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        XCTAssertEqual(formatStatus, noErr)
        guard let formatDesc else { fatalError("failed format description") }

        let byteCount = frameCount * Int(asbd.mBytesPerFrame)
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        XCTAssertEqual(blockStatus, noErr)
        guard let blockBuffer else { fatalError("failed block buffer") }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: Int64(frameCount), timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        XCTAssertEqual(sampleStatus, noErr)
        guard let sampleBuffer else { fatalError("failed sample buffer") }
        return sampleBuffer
    }
}
