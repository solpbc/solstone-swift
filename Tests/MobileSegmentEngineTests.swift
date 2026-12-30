// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

@MainActor
final class MobileSegmentEngineTests: XCTestCase {
    private var tempDirectory: URL!
    private var clock: MockObserverClock!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileSegmentEngineTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        self.clock = MockObserverClock(now: Self.date(hour: 9, minute: 0, second: 0))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        self.clock = nil
        super.tearDown()
    }

    func testSourceSetChangeFinalizesOldWindowAndOpensOneMixedSegment() async throws {
        let harness = self.makeHarness()
        try await harness.engine.startLocation(tier: .balanced, accuracy: .full)
        harness.engine.recordLocationFix(Self.fix(at: self.clock.now()))
        self.clock.advance(by: 75)

        let audioURL = try await harness.engine.startAudio(mode: .meeting)

        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.deletingLastPathComponent().path))
        let pending = try harness.store.list(.pending)
        let active = try harness.store.list(.active)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(active.count, 1)

        let finalized = try harness.store.readManifest(in: try XCTUnwrap(pending.first))
        XCTAssertEqual(finalized.openedWithSources, [.location])
        XCTAssertEqual(finalized.location.state, .finalizedArtifact)
        XCTAssertEqual(finalized.location.fixCount, 1)
        XCTAssertEqual(finalized.durationS, 75)
        XCTAssertEqual(finalized.day, Self.dayString(for: finalized.startedAt))
        XCTAssertEqual(finalized.segment, ChunkSidecar.segmentString(for: finalized.startedAt, durationSeconds: 75))

        let current = try harness.store.readManifest(in: try XCTUnwrap(active.first))
        XCTAssertEqual(Set(current.openedWithSources), [.audio, .location])
    }

    func testSourceStartDuringAudioFinalizationCoalescesIntoOneFollowUpBoundary() async throws {
        let harness = self.makeHarness()
        let gate = AsyncGate()
        var rotateURLs: [URL] = []
        var currentAudioURL: URL?
        harness.engine.rotateAudio = { nextURL, _ in
            rotateURLs.append(nextURL)
            let finalizedURL = try XCTUnwrap(currentAudioURL)
            try Data("next-audio-\(rotateURLs.count)".utf8).write(to: nextURL, options: .atomic)
            currentAudioURL = nextURL
            if rotateURLs.count == 1 {
                await gate.wait()
                return ObserverRecordedChunk(url: finalizedURL, duration: 300)
            }
            return ObserverRecordedChunk(url: finalizedURL, duration: 1)
        }

        let initialAudioURL = try await harness.engine.startAudio(mode: .meeting)
        currentAudioURL = initialAudioURL
        try Data("first-audio".utf8).write(to: initialAudioURL, options: .atomic)
        await self.yieldToMainActor()
        self.clock.advance(by: 300)
        await self.yieldToMainActor()
        await gate.waitUntilParked()

        self.clock.advance(by: 1)
        try await harness.engine.startLocation(tier: .balanced, accuracy: .full)
        harness.engine.recordLocationFix(Self.fix(at: self.clock.now()))
        gate.release()
        try await self.waitFor("coalesced follow-up boundary") {
            (try? harness.store.list(.pending).count) == 2
                && (try? harness.store.list(.active).count) == 1
        }

        XCTAssertEqual(rotateURLs.count, 2)
        let pending = try harness.store.list(.pending)
        let manifests = try pending.map { try harness.store.readManifest(in: $0) }
        XCTAssertEqual(manifests.filter { $0.audio.state == .finalizedArtifact }.count, 2)
        XCTAssertTrue(manifests.allSatisfy { $0.location.state == .notDeclared })

        let active = try XCTUnwrap(try harness.store.list(.active).first)
        let activeManifest = try harness.store.readManifest(in: active)
        XCTAssertEqual(Set(activeManifest.openedWithSources), [.audio, .location])

        await harness.engine.stopLocation()
        try await self.waitFor("location follow-up finalization") {
            (try? harness.store.list(.pending).count) == 3
                && (try? harness.store.list(.active).count) == 1
        }
        let finalizedAfterStop = try harness.store.list(.pending).map { try harness.store.readManifest(in: $0) }
        let mixedLocationSegments = finalizedAfterStop.filter {
            Set($0.openedWithSources) == [.audio, .location]
                && $0.location.state == .finalizedArtifact
                && $0.location.fixCount == 1
        }
        XCTAssertEqual(mixedLocationSegments.count, 1)
        XCTAssertEqual(rotateURLs.count, 3)
    }

    func testChunkUnderMinimumDurationKeepsAudioOnTheNextSegment() async throws {
        let harness = self.makeHarness()
        var currentAudioURL: URL?
        harness.engine.rotateAudio = { nextURL, _ in
            let finalizedURL = try XCTUnwrap(currentAudioURL)
            try Data("next-audio".utf8).write(to: nextURL)
            currentAudioURL = nextURL
            return ObserverRecordedChunk(url: finalizedURL, duration: 0.05)
        }
        let initialAudioURL = try await harness.engine.startAudio(mode: .meeting)
        currentAudioURL = initialAudioURL
        try Data(repeating: 0x41, count: 48).write(to: initialAudioURL)
        let initialSegmentID = try XCTUnwrap(try harness.store.list(.active).first).lastPathComponent
        let losses = harness.uploader.journalEvents.rootURL.appendingPathComponent("losses", isDirectory: false)
        try FileManager.default.createDirectory(at: losses.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("blocked".utf8).write(to: losses)
        await self.yieldToMainActor()
        self.clock.advance(by: 300)
        let diagnostics = harness.uploader.journalEvents.rootURL.appendingPathComponent("diagnostics", isDirectory: true)
        try await self.waitFor("short chunk keeps the next audio") {
            guard let active = try? harness.store.list(.active),
                  active.count == 1,
                  let only = active.first,
                  only.lastPathComponent != initialSegmentID,
                  (try? harness.store.readManifest(in: only))?.openedWithSources.contains(.audio) == true
            else { return false }
            let files = try? FileManager.default.contentsOfDirectory(at: diagnostics, includingPropertiesForKeys: nil)
            return files?.contains { $0.lastPathComponent.contains("audio_below_min_duration") } == true
        }
        let active = try XCTUnwrap(try harness.store.list(.active).first)
        let manifest = try harness.store.readManifest(in: active)
        XCTAssertTrue(manifest.openedWithSources.contains(.audio))
        let files = try FileManager.default.contentsOfDirectory(at: diagnostics, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.contains { $0.lastPathComponent.contains("audio_below_min_duration") })
    }

    func testStableSourceSetRollsEvery300SecondsWithAdjacentWindows() async throws {
        let harness = self.makeHarness()
        try await harness.engine.startLocation(tier: .light, accuracy: .full)
        harness.engine.recordLocationFix(Self.fix(at: self.clock.now()))
        await self.yieldToMainActor()

        self.clock.advance(by: 300)
        try await self.waitFor("first location rollover") {
            (try? harness.store.list(.pending).count) == 1
                && (try? harness.store.list(.active).count) == 1
        }

        let pending = try XCTUnwrap(try harness.store.list(.pending).first)
        let active = try XCTUnwrap(try harness.store.list(.active).first)
        let finalized = try harness.store.readManifest(in: pending)
        let current = try harness.store.readManifest(in: active)

        XCTAssertEqual(finalized.openedWithSources, [.location])
        XCTAssertEqual(current.openedWithSources, [.location])
        XCTAssertEqual(finalized.durationS, 300)
        XCTAssertEqual(current.startedAt, finalized.startedAt.addingTimeInterval(300))
    }

    func testLocationRollAfterSuspensionKeepsTheSegmentWithinTheRotationCeiling() async throws {
        let harness = self.makeHarness()
        try await harness.engine.startLocation(tier: .balanced, accuracy: .full)
        harness.engine.recordLocationFix(Self.fix(at: self.clock.now()))
        await self.yieldToMainActor()

        // A suspended app's rotation timer fires only at the next wake, hours late.
        let suspended: TimeInterval = 42_324
        self.clock.advance(by: suspended)
        try await self.waitFor("late location rollover") {
            (try? harness.store.list(.pending).count) == 1
                && (try? harness.store.list(.active).count) == 1
        }

        let finalized = try harness.store.readManifest(in: try XCTUnwrap(try harness.store.list(.pending).first))
        let current = try harness.store.readManifest(in: try XCTUnwrap(try harness.store.list(.active).first))

        XCTAssertEqual(finalized.openedWithSources, [.location])
        XCTAssertEqual(finalized.location.state, .finalizedArtifact)
        XCTAssertEqual(finalized.location.fixCount, 1)
        XCTAssertEqual(finalized.durationS, MobileSegmentDuration.rotationCeiling)
        XCTAssertEqual(finalized.location.durationS, MobileSegmentDuration.rotationCeiling)
        XCTAssertEqual(finalized.endedAt, finalized.startedAt.addingTimeInterval(MobileSegmentDuration.rotationCeiling))
        XCTAssertEqual(
            finalized.segment,
            ChunkSidecar.segmentString(for: finalized.startedAt, durationSeconds: MobileSegmentDuration.rotationCeiling)
        )
        // The next segment opens at the wake; the silent hours are not filled in.
        XCTAssertEqual(current.startedAt, finalized.startedAt.addingTimeInterval(suspended))
    }

    func testLocationMutatorsAppendLiveLogAndRefreshLiveness() async throws {
        let harness = self.makeHarness()
        try await harness.engine.startLocation(tier: .balanced, accuracy: .full)
        let activeDirectory = try XCTUnwrap(try harness.store.list(.active).first)
        let segmentID = try XCTUnwrap(UUID(uuidString: activeDirectory.lastPathComponent))

        self.clock.advance(by: 5)
        harness.engine.updateLocation(tier: .full, accuracy: .reduced)
        let fix = Self.fix(at: self.clock.now())
        harness.engine.recordLocationFix(fix)
        self.clock.advance(by: 5)
        let visit = LocationVisit(
            arrival: self.clock.now().addingTimeInterval(-2),
            departure: self.clock.now(),
            lat: 37.5,
            lon: -122.2,
            hAcc: 18
        )
        harness.engine.recordLocationVisit(visit)
        harness.engine.recordLocationGap()

        let liveData = try harness.store.readData(at: harness.store.locationPartURL(in: activeDirectory))
        let recovered = try MobileSegmentLocationWriter.recoverLiveLocation(segmentID: segmentID, from: liveData)
        XCTAssertEqual(recovered.tier, .full)
        XCTAssertEqual(recovered.accuracy, .reduced)
        XCTAssertEqual(recovered.fixes, [fix])
        XCTAssertEqual(recovered.visits, [visit])
        XCTAssertTrue(recovered.gap)

        let livenessData = try harness.store.readData(at: harness.store.locationLivenessURL(in: activeDirectory))
        let liveness = try MobileSegmentLocationWriter.decoder().decode(
            MobileSegmentLocationSegmentLiveness.self,
            from: livenessData
        )
        XCTAssertEqual(liveness.segmentID, segmentID)
        XCTAssertEqual(liveness.sourceSetVersion, 1)
        XCTAssertEqual(liveness.fixCount, 1)
        XCTAssertEqual(liveness.visitCount, 1)
        XCTAssertTrue(liveness.gap)
    }

    /// Fixes arrive about once a second while moving. Each is appended to the live log; the
    /// liveness record is left to its own refresh rather than rewritten per fix.
    func testLocationFixesDoNotRewriteTheLivenessRecord() async throws {
        let harness = self.makeHarness()
        try await harness.engine.startLocation(tier: .balanced, accuracy: .full)
        let activeDirectory = try XCTUnwrap(try harness.store.list(.active).first)
        let segmentID = try XCTUnwrap(UUID(uuidString: activeDirectory.lastPathComponent))
        let livenessURL = harness.store.locationLivenessURL(in: activeDirectory)
        func identity() throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: livenessURL.path)[.systemFileNumber] as? Int)
        }
        let written = try identity()
        var fixes: [LocationFix] = []
        for _ in 0..<20 {
            self.clock.advance(by: 1)
            let fix = Self.fix(at: self.clock.now())
            fixes.append(fix)
            harness.engine.recordLocationFix(fix)
        }
        XCTAssertEqual(try identity(), written)
        let liveData = try harness.store.readData(at: harness.store.locationPartURL(in: activeDirectory))
        let recovered = try MobileSegmentLocationWriter.recoverLiveLocation(segmentID: segmentID, from: liveData)
        XCTAssertEqual(recovered.fixes, fixes)
    }

    func testAudioFinalizerFailureCreatesFailedMarkerAndNoUploadRequest() async throws {
        let harness = self.makeHarness()
        harness.engine.rotateAudio = { _, _ in
            throw TestError.audioFinalizeFailed
        }
        let audioURL = try await harness.engine.startAudio(mode: .meeting)
        try Data("audio".utf8).write(to: audioURL, options: .atomic)
        await self.yieldToMainActor()

        self.clock.advance(by: 300)
        try await self.waitFor("failed audio finalization") {
            (try? harness.store.list(.failed).count) == 1
        }

        let failed = try XCTUnwrap(try harness.store.list(.failed).first)
        let manifest = try harness.store.readManifest(in: failed)
        XCTAssertEqual(manifest.audio.state, .failedToFinalize)
        XCTAssertEqual(manifest.audio.stage, "source-finalize")
        XCTAssertTrue(manifest.audio.reason?.contains("audioFinalizeFailed") == true)
        XCTAssertEqual(try harness.store.list(.pending).count, 0)
        XCTAssertEqual(harness.engine.state, .idle)
        XCTAssertNil(harness.engine.currentSegmentID)
        XCTAssertEqual(try harness.store.list(.active).count, 0)
    }

    /// Every way the last source can stop, with the finished segment held at its hand-over so a new request lands in between.
    private enum LastStop: CaseIterable {
        case location, audio, boundary
    }

    private struct HeldStop {
        let engine: MobileSegmentEngine
        let uploader: MobileSegmentUploader
        let store: MobileSegmentStore
        let gate: AsyncGate
        let stopped: Task<Void, Never>
    }

    /// An engine whose first finished segment waits at its hand-over until the gate opens.
    private func makeHeldEngine() async throws -> (
        engine: MobileSegmentEngine, uploader: MobileSegmentUploader, store: MobileSegmentStore, gate: AsyncGate
    ) {
        let root = self.tempDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let transfer = TransferEngine(
            spool: TransferSpool(rootURL: root.appendingPathComponent("spool")),
            transport: TransferTransport(),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline"))
        )
        await transfer.pause()
        try await transfer.initialize()
        let store = MobileSegmentStore(rootURL: root.appendingPathComponent("MobileSegment"))
        let uploader = MobileSegmentUploader(transferEngine: transfer, store: store, clock: self.clock)
        let engine = MobileSegmentEngine(uploader: uploader, clock: self.clock)
        let gate = AsyncGate()
        var held = false
        uploader.onBeforeTransferEnqueue = { _ in
            guard !held else { return }
            held = true
            await gate.wait()
        }
        return (engine, uploader, store, gate)
    }

    private func holdLastStop(_ stop: LastStop) async throws -> HeldStop {
        let (engine, uploader, store, gate) = try await self.makeHeldEngine()
        let now: Date
        var chunk: ObserverRecordedChunk?
        if stop == .audio {
            let url = try await engine.startAudio(mode: .meeting)
            try Data("first".utf8).write(to: url)
            chunk = ObserverRecordedChunk(url: url, duration: 75)
        } else {
            try await engine.startLocation(tier: .balanced, accuracy: .full)
            engine.recordLocationFix(Self.fix(at: self.clock.now()))
        }
        self.clock.advance(by: 75)
        now = self.clock.now()
        let stopped = Task { @MainActor in
            switch stop {
            case .location: await engine.stopLocation()
            case .audio: await engine.stopAudio(finalized: chunk)
            case .boundary: await engine.finishCurrentAndMaybeOpenNext(nextSources: [], at: now)
            }
        }
        await gate.waitUntilParked()
        guard case .finalizing = engine.state else {
            XCTFail("\(stop) is not finalizing")
            throw MobileSegmentEngineError.noActiveSegment
        }
        return HeldStop(engine: engine, uploader: uploader, store: store, gate: gate, stopped: stopped)
    }

    private func waitForPendingSources(_ engine: MobileSegmentEngine, _ sources: Set<MobileSegmentSource>) async throws {
        try await self.waitFor("pending \(sources)") {
            if case .finalizing(_, _, _, _, let pending) = engine.state { return pending == sources }
            return false
        }
    }

    /// The answer to a start, or a failed test rather than a hung one if it never comes.
    private func answer(to start: Task<URL, any Error>) async throws -> Result<URL, any Error> {
        var result: Result<URL, any Error>?
        Task { @MainActor in result = await start.result }
        try await self.waitFor("the start to be answered") { result != nil }
        return try XCTUnwrap(result)
    }

    func testSoundStartedWhileTheLastSourceStopsBeginsRecording() async throws {
        for stop in LastStop.allCases {
            let held = try await self.holdLastStop(stop)
            let starts = (0..<2).map { _ in Task { @MainActor in try await held.engine.startAudio(mode: .meeting) } }
            try await self.waitForPendingSources(held.engine, [.audio])
            held.gate.release()
            await held.stopped.value
            let first = try await self.answer(to: starts[0]).get()
            let second = try await self.answer(to: starts[1]).get()
            XCTAssertEqual(first, second, "\(stop)")
            XCTAssertEqual(held.engine.currentSources, [.audio], "\(stop)")
            let active = try held.store.list(.active)
            XCTAssertEqual(active.map(\.lastPathComponent), [first.deletingLastPathComponent().lastPathComponent], "\(stop)")

            try Data("second".utf8).write(to: first)
            self.clock.advance(by: 30)
            await held.engine.stopAudio(finalized: ObserverRecordedChunk(url: first, duration: 30))
            XCTAssertEqual(held.engine.state, .idle)
            XCTAssertEqual(try held.store.list(.active).count, 0)
        }
    }

    func testLocationStartedWhileTheLastSourceStopsKeepsItsFixes() async throws {
        for stop in LastStop.allCases {
            let held = try await self.holdLastStop(stop)
            try await held.engine.startLocation(tier: .full, accuracy: .full)
            held.engine.recordLocationFix(Self.fix(at: self.clock.now()))
            held.gate.release()
            await held.stopped.value
            XCTAssertEqual(held.engine.currentSources, [.location], "\(stop)")
            held.engine.recordLocationFix(Self.fix(at: self.clock.now()))
            var recorded: [Int?] = []
            held.uploader.onBeforeTransferEnqueue = { directory in
                let location = directory.appendingPathComponent("location.jsonl")
                recorded.append((try? String(contentsOf: location, encoding: .utf8))?
                    .components(separatedBy: "solstone.location.fix").count)
            }
            await held.engine.stopLocation()
            XCTAssertEqual(held.engine.state, .idle)
            XCTAssertEqual(recorded, [3], "two fixes: the one taken before the new segment opened is kept, \(stop)")
        }
    }

    func testSoundStoppedAgainBeforeTheLastSourceFinishedStaysOff() async throws {
        for stop in LastStop.allCases {
            let held = try await self.holdLastStop(stop)
            let start = Task { @MainActor in try await held.engine.startAudio(mode: .meeting) }
            try await self.waitForPendingSources(held.engine, [.audio])
            await held.engine.stopAudio(finalized: nil)
            let refused = try await self.answer(to: start)
            XCTAssertThrowsError(try refused.get(), "\(stop)")
            held.gate.release()
            await held.stopped.value
            XCTAssertEqual(held.engine.state, .idle, "\(stop)")
            XCTAssertEqual(try held.store.list(.active).count, 0, "\(stop)")
        }
    }

    func testACancelledStartIsStillAnsweredWhenTheLastSourceFinishes() async throws {
        let held = try await self.holdLastStop(.location)
        let start = Task { @MainActor in try await held.engine.startAudio(mode: .meeting) }
        try await self.waitForPendingSources(held.engine, [.audio])
        start.cancel()
        held.gate.release()
        await held.stopped.value
        _ = try await self.answer(to: start)
        await held.engine.stopAudio(finalized: nil)
        XCTAssertEqual(held.engine.state, .idle)
    }

    func testAStartThatCannotOpenASegmentFailsAndLeavesTheEngineUsable() async throws {
        for stop in LastStop.allCases {
            let held = try await self.holdLastStop(stop)
            let start = Task { @MainActor in try await held.engine.startAudio(mode: .meeting) }
            try await self.waitForPendingSources(held.engine, [.audio])
            held.store.testCreateActiveError = NSError(domain: "test", code: 99)
            held.gate.release()
            await held.stopped.value
            let refused = try await self.answer(to: start)
            XCTAssertThrowsError(try refused.get(), "\(stop)")
            XCTAssertEqual(held.engine.state, .idle, "\(stop)")

            held.store.testCreateActiveError = nil
            _ = try await held.engine.startAudio(mode: .meeting)
            XCTAssertEqual(held.engine.currentSources, [.audio], "\(stop)")
            await held.engine.stopAudio(finalized: nil)
        }
    }

    func testALocationStartThatCannotOpenASegmentIsReported() async throws {
        for stop in LastStop.allCases {
            let held = try await self.holdLastStop(stop)
            var failures = 0
            held.engine.onLocationStartFailed = { failures += 1 }
            try await held.engine.startLocation(tier: .full, accuracy: .full)
            held.store.testCreateActiveError = NSError(domain: "test", code: 99)
            held.gate.release()
            await held.stopped.value
            XCTAssertEqual(held.engine.state, .idle, "\(stop)")
            XCTAssertEqual(failures, 1, "\(stop)")
        }
    }

    func testARefusedScreenStartLeavesNoSegmentBehind() async throws {
        for stop in LastStop.allCases {
            let held = try await self.holdLastStop(stop)
            do {
                _ = try await held.engine.startScreencast(at: self.clock.now())
                XCTFail("refused while the last segment finishes, \(stop)")
            } catch {}
            held.gate.release()
            await held.stopped.value
            XCTAssertEqual(held.engine.state, .idle, "\(stop)")
            XCTAssertEqual(try held.store.list(.active).count, 0, "\(stop)")
        }
    }

    /// The ordinary five-minute roll, with location carrying on in the next segment.
    func testSoundStartedDuringAnOrdinaryRollRecordsOrIsRefused() async throws {
        for canOpen in [true, false] {
            let (engine, _, store, gate) = try await self.makeHeldEngine()
            var reported = 0
            engine.onLocationStartFailed = { reported += 1 }
            engine.rotateAudio = { url, _ in
                let previous = try XCTUnwrap(try store.list(.active)
                    .map { store.audioURL(in: $0) }.first { store.fileExists($0) && $0 != url })
                try Data("next".utf8).write(to: url)
                return ObserverRecordedChunk(url: previous, duration: 300)
            }
            try await engine.startLocation(tier: .balanced, accuracy: .full)
            engine.recordLocationFix(Self.fix(at: self.clock.now()))
            self.clock.advance(by: 75)
            let now = self.clock.now()
            let rolled = Task { await engine.finishCurrentAndMaybeOpenNext(nextSources: [.location], at: now) }
            await gate.waitUntilParked()
            engine.recordLocationFix(Self.fix(at: self.clock.now()))
            let starts = (0..<2).map { _ in Task { @MainActor in try await engine.startAudio(mode: .meeting) } }
            try await self.waitForPendingSources(engine, [.audio, .location])
            if !canOpen { store.testCreateActiveError = NSError(domain: "test", code: 99) }
            gate.release()
            await rolled.value

            let answers = [try await self.answer(to: starts[0]), try await self.answer(to: starts[1])]
            XCTAssertEqual(try store.list(.active).count, 1)
            XCTAssertEqual(reported, 0, "location kept its segment")
            if canOpen {
                let url = try answers[0].get()
                XCTAssertEqual(try answers[1].get(), url)
                XCTAssertEqual(engine.currentSources, [.audio, .location])
                XCTAssertEqual(try store.list(.active).map(\.lastPathComponent), [url.deletingLastPathComponent().lastPathComponent])
                try Data("sound".utf8).write(to: url)
                self.clock.advance(by: 75)
                await engine.finishCurrentAndMaybeOpenNext(nextSources: [.audio, .location], at: self.clock.now())
                XCTAssertEqual(engine.currentSources, [.audio, .location])
            } else {
                for answer in answers { XCTAssertThrowsError(try answer.get()) }
                XCTAssertEqual(engine.currentSources, [.location])
                let active = try XCTUnwrap(try store.list(.active).first)
                XCTAssertEqual(try store.readManifest(in: active).openedWithSources, [.location])
            }
            XCTAssertEqual(try store.list(.failed).count, 0)
            await engine.stopLocation()
            if canOpen {
                let last = try XCTUnwrap(try store.list(.active).first)
                await engine.stopAudio(finalized: ObserverRecordedChunk(url: store.audioURL(in: last), duration: 5))
            }
            XCTAssertEqual(engine.state, .idle)
        }
    }

    func testARequestMadeDuringARotationThatFailsStillStands() async throws {
        for startsLocation in [true, false] {
            let (engine, _, store, handOver) = try await self.makeHeldEngine()
            handOver.release()
            let rotating = AsyncGate()
            var settled = 0
            engine.onAudioRotationFailureSettled = { settled += 1 }
            _ = try await engine.startAudio(mode: .meeting)
            if !startsLocation {
                try await engine.startLocation(tier: .balanced, accuracy: .full)
            }
            // Location starting beside sound is a rotation too, so only the next one is held.
            engine.rotateAudio = { _, _ in
                await rotating.wait()
                throw PhoneAudioRotationHandoffFailure(priorChunk: nil, stage: .engineRestart)
            }
            self.clock.advance(by: 75)
            let sources = engine.currentSources
            let now = self.clock.now()
            let rolled = Task { await engine.finishCurrentAndMaybeOpenNext(nextSources: sources, at: now) }
            await rotating.waitUntilParked()
            if startsLocation {
                try await engine.startLocation(tier: .full, accuracy: .full)
                engine.recordLocationFix(Self.fix(at: self.clock.now()))
            } else {
                await engine.stopLocation()
            }
            rotating.release()
            await rolled.value
            XCTAssertEqual(settled, 1)
            XCTAssertEqual(engine.currentSources, startsLocation ? [.location] : [])
            XCTAssertEqual(try store.list(.active).count, startsLocation ? 1 : 0)
            await engine.stopLocation()
            XCTAssertEqual(engine.state, .idle)
        }
    }

    /// Sound goes off and on again just after a segment change, while the segment before it is still handed over.
    func testSoundStoppedAndStartedAgainDuringAHandOverGetsItsOwnSegment() async throws {
        let (engine, uploader, _, gate) = try await self.makeHeldEngine()
        let hold = try XCTUnwrap(uploader.onBeforeTransferEnqueue)
        var withSound: [String] = []
        uploader.onBeforeTransferEnqueue = { directory in
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("audio.m4a").path) {
                withSound.append(String(directory.lastPathComponent.prefix(36)))
            }
            await hold(directory)
        }
        let suite = "MobileSegmentEngineTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = ObserverManager(
            recorder: MockObserverRecorder(),
            mobileSegmentEngine: engine,
            journalEvents: uploader.journalEvents,
            liveActivity: MockObserverLiveActivity(),
            defaults: defaults
        )
        _ = await manager.startSession(mode: .meeting)
        let first = try XCTUnwrap(engine.currentSegmentID)
        self.clock.advance(by: 75)
        let now = self.clock.now()
        let rolled = Task { await engine.finishCurrentAndMaybeOpenNext(nextSources: [.audio], at: now) }
        await gate.waitUntilParked()
        let second = try XCTUnwrap(engine.currentSegmentID)
        self.clock.advance(by: 5)
        let stopped = Task { await manager.stopSession() }
        await self.yieldToMainActor()
        let started = Task { await manager.startSession(mode: .meeting) }
        await self.yieldToMainActor()
        gate.release()
        await rolled.value
        let stop = await stopped.value
        let start = await started.value

        XCTAssertEqual(stop, .stopped)
        XCTAssertEqual(start, .started)
        XCTAssertEqual(withSound, [first.uuidString, second.uuidString])
        let third = try XCTUnwrap(engine.currentSegmentID)
        XCTAssertFalse([first, second].contains(third), "the new recording has a segment of its own")
        _ = await manager.stopSession()
        XCTAssertEqual(withSound, [first.uuidString, second.uuidString, third.uuidString])
        XCTAssertEqual(engine.state, .idle)
    }

    /// The answer to a waiting start and one more segment change land together.
    func testAStartAnsweredJustBeforeAnotherChangeGetsTheSegmentOpenByThen() async throws {
        let (engine, _, _, gate) = try await self.makeHeldEngine()
        try await engine.startLocation(tier: .balanced, accuracy: .full)
        engine.recordLocationFix(Self.fix(at: self.clock.now()))
        self.clock.advance(by: 75)
        let changing = Task { @MainActor in
            await engine.stopLocation()
            try await engine.startLocation(tier: .balanced, accuracy: .full)
        }
        await gate.waitUntilParked()
        let starting = Task { @MainActor in
            let url = try await engine.startAudio(mode: .meeting)
            return (url.deletingLastPathComponent().lastPathComponent, engine.currentSegmentID?.uuidString)
        }
        await self.yieldToMainActor()
        gate.release()
        let (answered, open) = try await starting.value
        try await changing.value
        XCTAssertEqual(answered, open)
        XCTAssertEqual(engine.currentSources, [.audio, .location])
        XCTAssertEqual(engine.currentSegmentID?.uuidString, open)
    }

    /// Sound has moved on by the time location is filed, so a failure there must not bring the finished segment back.
    func testLocationThatCannotBeFiledAtASegmentChangeKeepsBothClips() async throws {
        let harness = self.makeHarness()
        let (engine, store) = (harness.engine, harness.store)
        try await engine.startLocation(tier: .balanced, accuracy: .full)
        let first = try await engine.startAudio(mode: .meeting)
        try Data("first".utf8).write(to: first)
        engine.recordLocationFix(Self.fix(at: self.clock.now()))
        var second: URL?
        engine.rotateAudio = { url, _ in
            try Data("second".utf8).write(to: url)
            second = url
            return ObserverRecordedChunk(url: first, duration: 300)
        }
        // Something in the way of the one file that says how this location ended.
        let blocked = store.outcomeURL(in: first.deletingLastPathComponent(), source: .location, state: .finalizedArtifact)
        try FileManager.default.createDirectory(at: blocked.appendingPathComponent("x"), withIntermediateDirectories: true)
        self.clock.advance(by: 300)
        await engine.finishCurrentAndMaybeOpenNext(nextSources: [.audio, .location], at: self.clock.now())
        let next = try XCTUnwrap(second)
        XCTAssertEqual(engine.currentSegmentID?.uuidString, next.deletingLastPathComponent().lastPathComponent)
        XCTAssertEqual(engine.currentSources, [.audio, .location])

        self.clock.advance(by: 75)
        await engine.stopAudio(finalized: ObserverRecordedChunk(url: next, duration: 75))
        await engine.stopLocation()
        try FileManager.default.removeItem(at: blocked)
        await harness.uploader.resumeFromDisk()
        XCTAssertEqual(try store.list(.active).count, 0)
        XCTAssertEqual(try store.list(.failed).count, 0)
        for (url, bytes) in [(first, "first"), (next, "second")] {
            let id = try XCTUnwrap(UUID(uuidString: url.deletingLastPathComponent().lastPathComponent))
            let kept = try XCTUnwrap(store.findDirectory(segmentID: id)).url
            XCTAssertEqual(try Data(contentsOf: store.audioURL(in: kept)), Data(bytes.utf8))
        }
        let id = try XCTUnwrap(UUID(uuidString: first.deletingLastPathComponent().lastPathComponent))
        let kept = try XCTUnwrap(store.findDirectory(segmentID: id)).url
        XCTAssertEqual(try store.readManifest(in: kept).location.state, .finalizedArtifact, "its location is kept too")
    }

    /// Each sign that a recorder was there, alone. Without any of them the missing sound is no failure.
    func testAnyTraceOfARecorderKeepsAMissingClipAFailure() async throws {
        let harness = self.makeHarness()
        let (engine, store) = (harness.engine, harness.store)
        let url = try await engine.startAudio(mode: .meeting)
        let id = try XCTUnwrap(engine.currentSegmentID)
        let directory = url.deletingLastPathComponent()
        XCTAssertEqual(engine.emptyClip(for: id)?.duration, 0)

        for trace in [url, store.audioWriterReceiptURL(in: directory)] {
            try Data("x".utf8).write(to: trace)
            XCTAssertNil(engine.emptyClip(for: id), trace.lastPathComponent)
            try FileManager.default.removeItem(at: trace)
        }
        PhoneAudioWriterLease.acquire(id)
        XCTAssertNil(engine.emptyClip(for: id), "still being written")
        PhoneAudioWriterLease.release(id)
        XCTAssertNil(engine.emptyClip(for: UUID()), "a folder that can't be read")
        XCTAssertNotNil(engine.emptyClip(for: id))
        await engine.stopAudio(finalized: nil)
    }

    func testAStopWithoutItsClipIsAFailureOnlyWhenSomethingWasWritten() async throws {
        for wrote in [true, false] {
            let harness = self.makeHarness()
            let url = try await harness.engine.startAudio(mode: .meeting)
            if wrote { try Data("sound".utf8).write(to: url) }
            await harness.engine.stopAudio(finalized: nil)
            XCTAssertEqual(harness.engine.state, .idle)
            XCTAssertEqual(try harness.store.list(.active).count, 0)
            let failed = try harness.store.list(.failed).map(\.lastPathComponent)
            XCTAssertEqual(failed.contains(url.deletingLastPathComponent().lastPathComponent), wrote)
        }
    }

    func testAFailedRecordOfTheFinishedClipKeepsTheNextOneRecording() async throws {
        let (engine, _, store, handOver) = try await self.makeHeldEngine()
        handOver.release()
        var settled = 0
        engine.onAudioRotationFailureSettled = { settled += 1 }
        let first = try await engine.startAudio(mode: .meeting)
        try Data("first".utf8).write(to: first)
        engine.rotateAudio = { url, _ in
            try Data("next".utf8).write(to: url)
            store.testWriteManifestError = NSError(domain: "test", code: 28)
            return ObserverRecordedChunk(url: first, duration: 300)
        }
        self.clock.advance(by: 300)
        await engine.finishCurrentAndMaybeOpenNext(nextSources: [.audio], at: self.clock.now())
        XCTAssertNil(store.testWriteManifestError, "the record did fail")
        XCTAssertEqual(settled, 0, "the rotation itself worked")
        guard case .open(let next, [.audio], _) = engine.state else { return XCTFail("the next clip is not open") }
        XCTAssertNotEqual(next.uuidString, first.deletingLastPathComponent().lastPathComponent)
        XCTAssertEqual(try store.list(.active).map(\.lastPathComponent), [next.uuidString])
        let kept = try [MobileSegmentLifecycle.pending, .failed].flatMap { try store.list($0) }
        XCTAssertEqual(kept.count, 1)
        let directory = try XCTUnwrap(kept.first)
        XCTAssertTrue(store.fileExists(store.audioURL(in: directory)), "its sound is kept")
        let sound = try store.readManifest(in: directory).audio
        XCTAssertEqual(sound.stage, "source-finalize", "what went wrong is kept too")
        XCTAssertEqual(sound.mode, .meeting)
    }

    func testBoundaryCreateFailureKeepsOldSegmentOpenAndStopFinalizesIt() async throws {
        let harness = self.makeHarness()
        let audioURL = try await harness.engine.startAudio(mode: .meeting)
        try Data("old-audio".utf8).write(to: audioURL, options: .atomic)
        guard case .open(let oldSegmentID, let oldSources, _) = harness.engine.state else {
            XCTFail("expected old segment to be open")
            return
        }
        XCTAssertEqual(oldSources, [.audio])
        try await self.waitFor("initial rotation timer") {
            self.clock.pendingSleeperCount == 1
        }

        let activeRoot = harness.store.directoryURL(.active)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: activeRoot.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: activeRoot.path)
        }

        _ = try? await harness.engine.startLocation(tier: .balanced, accuracy: .full)

        guard case .open(let segmentID, let sources, _) = harness.engine.state else {
            XCTFail("expected old segment to remain open")
            return
        }
        XCTAssertEqual(segmentID, oldSegmentID)
        XCTAssertEqual(sources, [.audio])
        try await self.waitFor("rotation timer restarted after create failure") {
            self.clock.pendingSleeperCount >= 2
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: activeRoot.path)
        await harness.engine.stopAudio(finalized: ObserverRecordedChunk(url: audioURL, duration: 42))

        try await self.waitFor("old segment finalizes after create failure") {
            (try? harness.store.list(.pending).count) == 1
                && (try? harness.store.list(.active).count) == 0
        }
        let finalizedDirectory = try XCTUnwrap(try harness.store.list(.pending).first)
        let finalized = try harness.store.readManifest(in: finalizedDirectory)
        XCTAssertEqual(finalized.segmentID, oldSegmentID)
        XCTAssertEqual(finalized.audio.state, .finalizedArtifact)
        XCTAssertEqual(finalized.audio.durationS, 42)
    }

    func testCreateActiveThrowsManifestCollisionWhenManifestExists() async throws {
        let harness = self.makeHarness()
        let segmentID = UUID()
        let directory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: self.clock.now(),
            openedWithSources: [.screencast],
            activeSourceSetVersion: 1
        )
        try harness.store.writeManifest(manifest, in: directory)
        let originalBytes = try Data(contentsOf: harness.store.manifestURL(in: directory))

        let collidingManifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: self.clock.now(),
            openedWithSources: [.audio],
            activeSourceSetVersion: 2
        )

        do {
            _ = try harness.store.createActive(manifest: collidingManifest)
            XCTFail("expected manifest collision error")
        } catch MobileSegmentStoreError.manifestCollision(let collidedID) {
            XCTAssertEqual(collidedID, segmentID)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let postBytes = try Data(contentsOf: harness.store.manifestURL(in: directory))
        XCTAssertEqual(postBytes, originalBytes)
    }

    func testCreateActiveSucceedsWhenDirectoryHasOnlyScreenPartAndSidecar() async throws {
        let harness = self.makeHarness()
        let segmentID = UUID()
        let directory = harness.store.segmentDirectoryURL(.active, segmentID: segmentID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let partURL = harness.store.screenPartURL(in: directory)
        let partBytes = Data("screen-part-data".utf8)
        try partBytes.write(to: partURL, options: .atomic)

        let sidecarURL = MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: directory)
        let sidecarBytes = Data("{\"windowIndex\":0}".utf8)
        try sidecarBytes.write(to: sidecarURL, options: .atomic)

        let manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: self.clock.now(),
            openedWithSources: [.screencast],
            activeSourceSetVersion: 1
        )

        let createdDir = try harness.store.createActive(manifest: manifest)
        XCTAssertEqual(createdDir, directory)

        XCTAssertEqual(try Data(contentsOf: partURL), partBytes)
        XCTAssertEqual(try Data(contentsOf: sidecarURL), sidecarBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.store.manifestURL(in: directory).path))
    }
}

private extension MobileSegmentEngineTests {
    struct Harness {
        let engine: MobileSegmentEngine
        let uploader: MobileSegmentUploader
        let store: MobileSegmentStore
    }

    enum TestError: Error {
        case audioFinalizeFailed
    }

    func makeHarness() -> Harness {
        let store = MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment", isDirectory: true))
        let uploader = MobileSegmentUploader(store: store, clock: self.clock)
        return Harness(
            engine: MobileSegmentEngine(uploader: uploader, clock: self.clock),
            uploader: uploader,
            store: store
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

    func yieldToMainActor() async {
        await Task.yield()
    }

    static func fix(at date: Date) -> LocationFix {
        LocationFix(
            t: date,
            lat: 37.3349,
            lon: -122.0090,
            hAcc: 12,
            alt: nil,
            vAcc: nil,
            speed: nil,
            course: nil,
            stationary: false
        )
    }

    static func date(hour: Int, minute: Int, second: Int) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = .current
        components.year = 2026
        components.month = 6
        components.day = 28
        components.hour = hour
        components.minute = minute
        components.second = second
        return components.calendar!.date(from: components)!
    }

    static func dayString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd"
        return formatter.string(from: date)
    }
}

@MainActor
private final class AsyncGate {
    private var waitContinuation: CheckedContinuation<Void, Never>?
    private var parkedContinuation: CheckedContinuation<Void, Never>?
    private var isParked = false
    private var isReleased = false

    func wait() async {
        await withCheckedContinuation { continuation in
            if self.isReleased {
                continuation.resume()
                return
            }
            self.isParked = true
            self.parkedContinuation?.resume()
            self.parkedContinuation = nil
            self.waitContinuation = continuation
        }
    }

    func waitUntilParked() async {
        guard !self.isParked else { return }
        await withCheckedContinuation { continuation in
            self.parkedContinuation = continuation
        }
    }

    func release() {
        self.isReleased = true
        self.waitContinuation?.resume()
        self.waitContinuation = nil
        self.parkedContinuation?.resume()
        self.parkedContinuation = nil
    }
}
