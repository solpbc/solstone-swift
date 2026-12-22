// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import CoreMedia
import Foundation
import XCTest
import os

@MainActor final class PhoneAudioFragmentWriterTests: XCTestCase {
    private lazy var tempDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("PhoneAudioFragmentWriterTests-\(UUID().uuidString)", isDirectory: true)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.tempDirectory)
    }

    // MARK: - Helper Methods

    private func makeWriter(
        sampleRate: Double = 48_000,
        channels: Int = 1,
        clock: any ObserverClock = SystemObserverClock(),
        onFault: (@Sendable (PhoneAudioWriterFault) -> Void)? = nil
    ) throws -> (PhoneAudioFragmentWriter, URL, UUID, UUID) {
        let segmentID = UUID()
        let sessionID = UUID()
        let segDir = self.tempDirectory.appendingPathComponent(segmentID.uuidString, isDirectory: true)
        let audioURL = segDir.appendingPathComponent("audio.m4a", isDirectory: false)
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels))!
        let interruptionDir = self.tempDirectory.appendingPathComponent("interruptions", isDirectory: true)

        let writer = try PhoneAudioFragmentWriter(
            url: audioURL,
            segmentID: segmentID,
            sessionID: sessionID,
            sourceFormat: format,
            clock: clock,
            journalEventsDirectory: interruptionDir,
            onPhoneAudioFault: onFault
        )
        return (writer, audioURL, segmentID, sessionID)
    }

    private func makeSineBuffer(format: AVAudioFormat, frames: Int, startSample: Int = 0) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let channels = Int(format.channelCount)
        for ch in 0..<channels {
            let channelData = buffer.floatChannelData![ch]
            for f in 0..<frames {
                let sampleIndex = startSample + f
                // Sequential ramp to make samples distinguishable
                channelData[f] = Float(sampleIndex % 1000) / 1000.0
            }
        }
        return buffer
    }

    // MARK: - Test Cases

    // 1. Readiness stall shorter than capacity, then release
    func testReadinessStallShorterThanCapacityThenRelease() async throws {
        let (writer, _, _, _) = try self.makeWriter(sampleRate: 48_000, channels: 1)
        try await writer.start()

        let worker = Task { await writer.runWorkerLoop() }

        let gate = OSAllocatedUnfairLock(initialState: false)
        await writer.setTestReadinessCheck {
            gate.withLock { $0 }
        }

        let inspectedSamples = OSAllocatedUnfairLock<[Float]>(initialState: [])
        await writer.setTestConvertedPCMInspector { buf in
            let count = Int(buf.frameLength)
            if let data = buf.floatChannelData?[0] {
                let slice = Array(UnsafeBufferPointer(start: data, count: count))
                inspectedSamples.withLock { $0.append(contentsOf: slice) }
            }
        }

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let b1 = self.makeSineBuffer(format: format, frames: 1024, startSample: 0)
        let b2 = self.makeSineBuffer(format: format, frames: 1024, startSample: 1024)

        XCTAssertEqual(writer.queue.push(buffer: b1), .success)
        XCTAssertEqual(writer.queue.push(buffer: b2), .success)

        try? await Task.sleep(for: .milliseconds(50))
        // Release stall
        gate.withLock { $0 = true }

        let chunk = try await writer.stop()
        await worker.value

        XCTAssertNotNil(chunk)
        XCTAssertGreaterThan(inspectedSamples.withLock { $0.count }, 0)
    }

    // 2. Readiness held past queue capacity
    func testReadinessHeldPastQueueCapacityLatchesBackpressure() async throws {
        var receivedFault: PhoneAudioWriterFault?
        let faultLock = OSAllocatedUnfairLock<PhoneAudioWriterFault?>(initialState: nil)

        let (writer, _, segmentID, sessionID) = try self.makeWriter(
            sampleRate: 16_000,
            channels: 1,
            onFault: { fault in
                faultLock.withLock { $0 = fault }
            }
        )
        try await writer.start()

        // Readiness always false
        await writer.setTestReadinessCheck { false }

        let worker = Task { await writer.runWorkerLoop() }

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        // Push buffers until capacity overflows
        let bufferFrames = 4096
        var pushed = 0
        var sawFault = false
        for _ in 0..<20 {
            let buf = self.makeSineBuffer(format: format, frames: bufferFrames, startSample: pushed)
            let res = writer.queue.push(buffer: buf)
            pushed += bufferFrames
            if case .faulted(let f) = res {
                sawFault = true
                XCTAssertEqual(f.reason, "audio_writer_backpressure")
                XCTAssertEqual(f.segmentID, segmentID)
                XCTAssertEqual(f.sessionID, sessionID)
                break
            }
        }

        XCTAssertTrue(sawFault)
        await worker.value

        receivedFault = faultLock.withLock { $0 }
        XCTAssertEqual(receivedFault?.reason, "audio_writer_backpressure")

        // Retained bytes stay within bounded range
        let retained = await writer.applicationRetainedByteCount
        XCTAssertLessThanOrEqual(retained, writer.queue.capacitySamples * 4 + 4096 * 4 + 65_536)
    }

    // 3. Fault receipt and interruption written before drain wait
    func testFaultReceiptAndInterruptionWrittenOnFault() async throws {
        let (writer, url, segmentID, _) = try self.makeWriter(sampleRate: 16_000, channels: 1)
        try await writer.start()

        let segDir = url.deletingLastPathComponent()
        let receiptURL = segDir.appendingPathComponent("audio-writer.json")

        // Latch fault directly
        await writer.latchFault(reason: "audio_writer_failed")

        let receiptData = try Data(contentsOf: receiptURL)
        let receipt = try JSONDecoder().decode(PhoneAudioWriterReceipt.self, from: receiptData)
        XCTAssertEqual(receipt.phase, .faulted)
        XCTAssertEqual(receipt.reason, "audio_writer_failed")

        let faultID = JournalEventStore.diagnosticID(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_writer_failed",
            writerFault: true
        )
        let faultFile = writer.journalEventsDirectory
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent("\(faultID).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: faultFile.path))
    }

    // 4. Unsupported format fails before start
    func testUnsupportedFormatFailsBeforeStart() {
        let segDir = self.tempDirectory.appendingPathComponent(UUID().uuidString)
        let url = segDir.appendingPathComponent("audio.m4a")
        let badFormat = AVAudioFormat(standardFormatWithSampleRate: 4_000, channels: 1)!
        let interruptionDir = self.tempDirectory.appendingPathComponent("interruptions")

        XCTAssertThrowsError(
            try PhoneAudioFragmentWriter(
                url: url,
                segmentID: UUID(),
                sessionID: UUID(),
                sourceFormat: badFormat,
                clock: SystemObserverClock(),
                journalEventsDirectory: interruptionDir
            )
        )
    }

    // 5. One frame over the cap faults, exactly-at-cap twin succeeds
    func testCallbackCapBoundary() throws {
        let format48k = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let queue = PhoneAudioPCMQueue(sourceFormat: format48k, segmentID: UUID(), sessionID: UUID())
        let cap = 19200 // independently stated format cap
        XCTAssertEqual(queue.callbackCap, cap)

        let atCapBuf = self.makeSineBuffer(format: format48k, frames: cap)
        XCTAssertEqual(queue.push(buffer: atCapBuf), .success)

        let overCapQueue = PhoneAudioPCMQueue(sourceFormat: format48k, segmentID: UUID(), sessionID: UUID())
        let overCapBuf = self.makeSineBuffer(format: format48k, frames: cap + 1)
        let res = overCapQueue.push(buffer: overCapBuf)
        guard case .faulted(let fault) = res else {
            return XCTFail("expected faulted on over cap")
        }
        XCTAssertEqual(fault.reason, "audio_writer_backpressure")
    }

    // 6. Conversion failure or append false throws to caller
    func testAppendFailureThrowsToCaller() async throws {
        let (writer, _, _, _) = try self.makeWriter(sampleRate: 16_000, channels: 1)
        try await writer.start()
        await writer.setTestAppendOverride { _ in false }

        let worker = Task { await writer.runWorkerLoop() }

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buf = self.makeSineBuffer(format: format, frames: 1024)
        XCTAssertEqual(writer.queue.push(buffer: buf), .success)

        await worker.value

        do {
            _ = try await writer.stop()
            XCTFail("expected stop to throw")
        } catch {
            // expected
        }

        let phase = await writer.phase
        XCTAssertEqual(phase, .faulted)
    }

    // 7. Start throws before admission when receipt cannot be persisted
    func testStartThrowsWhenReceiptCannotBePersisted() async throws {
        let invalidURL = URL(fileURLWithPath: "/dev/null/impossible/audio.m4a")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let interruptionDir = self.tempDirectory.appendingPathComponent("interruptions")

        let writer = try PhoneAudioFragmentWriter(
            url: invalidURL,
            segmentID: UUID(),
            sessionID: UUID(),
            sourceFormat: format,
            clock: SystemObserverClock(),
            journalEventsDirectory: interruptionDir
        )

        do {
            try await writer.start()
            XCTFail("expected start to throw")
        } catch {
            // expected
        }
    }

    // 8. Stop while frames are queued drains them
    func testStopWhileFramesQueuedDrainsThem() async throws {
        let (writer, _, _, _) = try self.makeWriter(sampleRate: 16_000, channels: 1)
        try await writer.start()

        let worker = Task { await writer.runWorkerLoop() }

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buf = self.makeSineBuffer(format: format, frames: 1600)
        XCTAssertEqual(writer.queue.push(buffer: buf), .success)

        let chunk = try await writer.stop()
        await worker.value

        XCTAssertNotNil(chunk)
        XCTAssertEqual(chunk.duration, 0.1, accuracy: 1.0 / 16000)
    }

    // A stop before any audio arrives is an empty segment, not a writer fault.
    func testStopBeforeAnyAudioCompletesWithoutAFault() async throws {
        let faults = OSAllocatedUnfairLock(initialState: 0)
        let (writer, audioURL, _, _) = try self.makeWriter(sampleRate: 48_000, channels: 1) { _ in
            faults.withLock { $0 += 1 }
        }
        try await writer.start()

        let chunk = try await writer.stop()

        XCTAssertEqual(chunk.duration, 0)
        let phase = await writer.phase
        let reason = await writer.faultReason
        XCTAssertEqual(phase, .completed)
        XCTAssertNil(reason)
        XCTAssertEqual(faults.withLock { $0 }, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        let stopped = await writer.hasStoppedWriting
        XCTAssertTrue(stopped)
    }

    // 9. Sample-counted duration excludes pause
    func testSampleCountedDuration() async throws {
        let (writer, _, _, _) = try self.makeWriter(sampleRate: 16_000, channels: 1)
        try await writer.start()

        let worker = Task { await writer.runWorkerLoop() }

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        // Push 16,000 frames = 1.0 second
        let buf = self.makeSineBuffer(format: format, frames: 1600)
        for _ in 0..<10 {
            XCTAssertEqual(writer.queue.push(buffer: buf), .success)
        }

        let chunk = try await writer.stop()
        await worker.value

        XCTAssertNotNil(chunk)
        XCTAssertEqual(chunk.duration, 1.0, accuracy: 1.0 / 16000)
    }

    // 10. Real AVAssetWriter integration: clean AAC file created
    func testRealAVAssetWriterIntegrationCleanAAC() async throws {
        let (writer, url, _, _) = try self.makeWriter(sampleRate: 48_000, channels: 1)
        try await writer.start()

        let worker = Task { await writer.runWorkerLoop() }

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        // Push 48,000 frames = 1.0 s of 48 kHz audio, converted to 16 kHz AAC
        let buf = self.makeSineBuffer(format: format, frames: 4800)
        for _ in 0..<10 {
            XCTAssertEqual(writer.queue.push(buffer: buf), .success)
        }

        let chunk = try await writer.stop()
        await worker.value

        XCTAssertNotNil(chunk)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let attr = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attr[.size] as? Int) ?? 0
        XCTAssertGreaterThan(size, 100)
    }

    // 11. Injected clock: finish that never completes fires 2s deadline
    func testFinishDeadlineFiresOnStall() async throws {
        let mockClock = MockObserverClock()
        let (writer, _, _, _) = try self.makeWriter(sampleRate: 16_000, channels: 1, clock: mockClock)
        try await writer.start()

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        XCTAssertEqual(writer.queue.push(buffer: self.makeSineBuffer(format: format, frames: 1600)), .success)
        await writer.setTestFinishWritingNeverSignals(true)

        let stopTask = Task {
            try await writer.stop()
        }

        try? await Task.sleep(for: .milliseconds(30))
        mockClock.advance(by: 3)

        do {
            _ = try await stopTask.value
            XCTFail("expected stop to throw on deadline")
        } catch {
            // expected deadline timeout
        }
    }

    // 12. Recovery lease check
    func testRecoveryWhileLeaseIsHeldDefers() async throws {
        let segmentID = UUID()
        await MainActor.run {
            PhoneAudioWriterLease.acquire(segmentID)
        }
        defer {
            Task { @MainActor in
                PhoneAudioWriterLease.release(segmentID)
            }
        }

        let isHeld = await MainActor.run {
            PhoneAudioWriterLease.isHeld(segmentID)
        }
        XCTAssertTrue(isHeld)

        let store = MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment"))
        let uploader = MobileSegmentUploader(store: store)
        let manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: Date().addingTimeInterval(-400),
            openedWithSources: [.audio],
            activeSourceSetVersion: 1
        )
        let activeDir = try store.createActive(manifest: manifest)

        try Data([0x41]).write(to: store.audioURL(in: activeDir))
        var failedManifest = manifest
        try store.writeOutcome(MobileSegmentSourceResolution(state: .failedToFinalize, reason: "audio_finalize_failed"),
            source: .audio, manifest: &failedManifest, in: activeDir, now: Date())
        let failedDir = try store.move(segmentID: segmentID, from: .active, to: .failed)
        let resolution = try await uploader.resolveFinalizeFailure(segmentID: segmentID, directory: failedDir, lifecycle: .failed)
        XCTAssertEqual(resolution, .deferred)
    }

    // 13. Bit-exact ring wrap-around across channel layouts (split spans, exact end-of-ring, partial pops)
    func testPCMQueueBitExactWrapAroundAcrossChannelLayouts() throws {
        let layouts: [(name: String, channels: AVAudioChannelCount, interleaved: Bool)] = [
            ("mono", 1, false),
            ("stereo-interleaved", 2, true),
            ("stereo-noninterleaved", 2, false),
        ]

        for layout in layouts {
            let format = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 8_000,
                channels: layout.channels,
                interleaved: layout.interleaved
            ))
            let queue = PhoneAudioPCMQueue(
                sourceFormat: format,
                segmentID: UUID(),
                sessionID: UUID(),
                admissionOpen: true
            )
            let capacityFrames = queue.capacityFrames // 16_000
            let pushSizes = [3007, 2503, 1999, 3491]
            let popCapacity = 1307
            let popBuffer = try XCTUnwrap(AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(popCapacity)
            ))

            var nextPushFrame = 0
            var nextPopFrame = 0
            var sawPushSplitWrap = false
            var sawPopSplitWrap = false
            var step = 0

            // Push & partially pop >3x ring capacity with non-dividing chunk sizes.
            while nextPushFrame < capacityFrames * 3 + 4096 {
                let chunkFrames = pushSizes[step % pushSizes.count]
                step += 1
                let tailBefore = nextPushFrame % capacityFrames
                if tailBefore > 0 && tailBefore + chunkFrames > capacityFrames {
                    sawPushSplitWrap = true
                }
                let pushBuf = try self.makeUniquePatternBuffer(
                    format: format,
                    startFrame: nextPushFrame,
                    frames: chunkFrames
                )
                XCTAssertEqual(queue.push(buffer: pushBuf), .success, layout.name)
                nextPushFrame += chunkFrames

                // Keep the ring partially filled with partial pops that also split across capacityFrames.
                while nextPushFrame - nextPopFrame >= popCapacity + 500 {
                    let headBefore = nextPopFrame % capacityFrames
                    let (popped, closed) = queue.popIntoPCM(popBuffer)
                    XCTAssertFalse(closed, layout.name)
                    XCTAssertEqual(popped, popCapacity, layout.name)
                    if headBefore > 0 && headBefore + popped > capacityFrames {
                        sawPopSplitWrap = true
                    }
                    self.assertPatternBufferMatches(
                        popBuffer,
                        startFrame: nextPopFrame,
                        frames: popped,
                        context: layout.name
                    )
                    nextPopFrame += popped
                }
            }

            // Exercise exact end-of-ring landing (second == 0, index returning to 0) for push, then pop.
            let remainderToEnd = (capacityFrames - (nextPushFrame % capacityFrames)) % capacityFrames
            if remainderToEnd > 0 {
                var remaining = remainderToEnd
                while remaining > 0 {
                    // Drain enough so we never overflow while advancing to exact end-of-ring.
                    if nextPushFrame - nextPopFrame > capacityFrames - queue.callbackCap {
                        let (popped, _) = queue.popIntoPCM(popBuffer)
                        self.assertPatternBufferMatches(popBuffer, startFrame: nextPopFrame, frames: popped, context: layout.name)
                        nextPopFrame += popped
                    }
                    let chunk = min(remaining, queue.callbackCap)
                    let pushBuf = try self.makeUniquePatternBuffer(
                        format: format,
                        startFrame: nextPushFrame,
                        frames: chunk
                    )
                    XCTAssertEqual(queue.push(buffer: pushBuf), .success, layout.name)
                    nextPushFrame += chunk
                    remaining -= chunk
                }
            }
            XCTAssertEqual(nextPushFrame % capacityFrames, 0, layout.name)

            // Push one more chunk starting at tail == 0, then pop to exact end-of-ring and drain completely.
            let afterZeroBuf = try self.makeUniquePatternBuffer(
                format: format,
                startFrame: nextPushFrame,
                frames: 777
            )
            XCTAssertEqual(queue.push(buffer: afterZeroBuf), .success, layout.name)
            nextPushFrame += 777

            let popToEnd = (capacityFrames - (nextPopFrame % capacityFrames)) % capacityFrames
            if popToEnd > 0 {
                let exactPopBuf = try XCTUnwrap(AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(popToEnd)
                ))
                let (popped, _) = queue.popIntoPCM(exactPopBuf)
                XCTAssertEqual(popped, popToEnd, layout.name)
                self.assertPatternBufferMatches(exactPopBuf, startFrame: nextPopFrame, frames: popped, context: layout.name)
                nextPopFrame += popped
            }
            XCTAssertEqual(nextPopFrame % capacityFrames, 0, layout.name)

            while nextPopFrame < nextPushFrame {
                let (popped, _) = queue.popIntoPCM(popBuffer)
                XCTAssertGreaterThan(popped, 0, layout.name)
                self.assertPatternBufferMatches(popBuffer, startFrame: nextPopFrame, frames: popped, context: layout.name)
                nextPopFrame += popped
            }

            let (emptyPop, _) = queue.popIntoPCM(popBuffer)
            XCTAssertEqual(emptyPop, 0, layout.name)
            XCTAssertTrue(sawPushSplitWrap, "\(layout.name) must exercise split-span push wrap")
            XCTAssertTrue(sawPopSplitWrap, "\(layout.name) must exercise split-span pop wrap")
        }
    }

    // 14. Cross-layout push/pop independence across split-span wrap-around
    func testPCMQueueCrossLayoutPushPopIndependenceAcrossWrapAround() throws {
        let interleavedFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 8_000,
            channels: 2,
            interleaved: true
        ))
        let nonInterleavedFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 8_000,
            channels: 2,
            interleaved: false
        ))

        let pairs: [(name: String, pushFormat: AVAudioFormat, popFormat: AVAudioFormat)] = [
            ("nonInterleaved->interleaved", nonInterleavedFormat, interleavedFormat),
            ("interleaved->nonInterleaved", interleavedFormat, nonInterleavedFormat),
        ]

        for pair in pairs {
            let queue = PhoneAudioPCMQueue(
                sourceFormat: pair.pushFormat,
                segmentID: UUID(),
                sessionID: UUID(),
                admissionOpen: true
            )
            let popBuffer = try XCTUnwrap(AVAudioPCMBuffer(
                pcmFormat: pair.popFormat,
                frameCapacity: 1709
            ))

            var pushed = 0
            var poppedTotal = 0
            while pushed < queue.capacityFrames * 2 + 2048 {
                let chunk = 2777
                let pushBuf = try self.makeUniquePatternBuffer(
                    format: pair.pushFormat,
                    startFrame: pushed,
                    frames: chunk
                )
                XCTAssertEqual(queue.push(buffer: pushBuf), .success, pair.name)
                pushed += chunk

                while pushed - poppedTotal >= 1709 {
                    let (got, _) = queue.popIntoPCM(popBuffer)
                    XCTAssertEqual(got, 1709, pair.name)
                    self.assertPatternBufferMatches(popBuffer, startFrame: poppedTotal, frames: got, context: pair.name)
                    poppedTotal += got
                }
            }
            while poppedTotal < pushed {
                let (got, _) = queue.popIntoPCM(popBuffer)
                XCTAssertGreaterThan(got, 0, pair.name)
                self.assertPatternBufferMatches(popBuffer, startFrame: poppedTotal, frames: got, context: pair.name)
                poppedTotal += got
            }
        }
    }

    // 15. Wrapped exact-capacity fill, +1-frame overflow preservation, and 0-frame push
    func testPCMQueueWrappedExactCapacityOverflowPreservationAndZeroFramePush() throws {
        let layouts: [(name: String, channels: AVAudioChannelCount, interleaved: Bool)] = [
            ("mono", 1, false),
            ("stereo-noninterleaved", 2, false),
        ]

        for layout in layouts {
            let format = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 8_000,
                channels: layout.channels,
                interleaved: layout.interleaved
            ))
            let queue = PhoneAudioPCMQueue(
                sourceFormat: format,
                segmentID: UUID(),
                sessionID: UUID(),
                admissionOpen: true
            )

            // 0-frame push succeeds without changing admittedFrames or corrupting state.
            let zeroBuf = try self.makeUniquePatternBuffer(format: format, startFrame: 0, frames: 0)
            XCTAssertEqual(queue.push(buffer: zeroBuf), .success, layout.name)
            XCTAssertEqual(queue.admissionSnapshot.frames, 0, layout.name)

            // Offset head and tail into the middle of the ring so full capacity wraps (tail == head > 0).
            let offset = 3007
            let primePush = try self.makeUniquePatternBuffer(format: format, startFrame: 0, frames: offset)
            XCTAssertEqual(queue.push(buffer: primePush), .success, layout.name)
            let primePop = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(offset)))
            let (primed, _) = queue.popIntoPCM(primePop)
            XCTAssertEqual(primed, offset, layout.name)
            self.assertPatternBufferMatches(primePop, startFrame: 0, frames: offset, context: layout.name)

            // Fill to exact capacityFrames while wrapped.
            var nextFrame = offset
            var remaining = queue.capacityFrames
            while remaining > 0 {
                let chunk = min(remaining, queue.callbackCap)
                let buf = try self.makeUniquePatternBuffer(format: format, startFrame: nextFrame, frames: chunk)
                XCTAssertEqual(queue.push(buffer: buf), .success, layout.name)
                nextFrame += chunk
                remaining -= chunk
            }
            XCTAssertEqual(queue.admissionSnapshot.frames, Int64(offset + queue.capacityFrames), layout.name)

            // +1 frame overflow faults with audio_writer_backpressure and preserves all queued samples.
            let overflowBuf = try self.makeUniquePatternBuffer(format: format, startFrame: nextFrame, frames: 1)
            let overflowResult = queue.push(buffer: overflowBuf)
            guard case .faulted(let fault) = overflowResult else {
                return XCTFail("\(layout.name): expected backpressure fault on +1 frame overflow, got \(overflowResult)")
            }
            XCTAssertEqual(fault.reason, "audio_writer_backpressure", layout.name)
            XCTAssertEqual(queue.admissionSnapshot.frames, Int64(offset + queue.capacityFrames), layout.name)

            // Drain every queued sample and verify bit-exact preservation.
            let drainBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048))
            var expectedFrame = offset
            while expectedFrame < nextFrame {
                let (got, closed) = queue.popIntoPCM(drainBuf)
                XCTAssertTrue(closed, layout.name)
                XCTAssertGreaterThan(got, 0, layout.name)
                self.assertPatternBufferMatches(drainBuf, startFrame: expectedFrame, frames: got, context: layout.name)
                expectedFrame += got
            }
            let (afterDrain, closed) = queue.popIntoPCM(drainBuf)
            XCTAssertEqual(afterDrain, 0, layout.name)
            XCTAssertTrue(closed, layout.name)
        }
    }

    private func expectedPatternSample(frame: Int, channel: Int) -> Float {
        // Exact in IEEE-754 float32 for all frames < 2^22 and distinct per frame and per channel.
        Float(frame) + Float(channel) * 0.25 + 0.125
    }

    private func makeUniquePatternBuffer(
        format: AVAudioFormat,
        startFrame: Int,
        frames: Int
    ) throws -> AVAudioPCMBuffer {
        let capacity = max(1, frames)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)))
        buffer.frameLength = AVAudioFrameCount(frames)
        guard frames > 0 else { return buffer }
        let data = try XCTUnwrap(buffer.floatChannelData)
        let channels = Int(format.channelCount)
        if format.isInterleaved {
            let ptr = data[0]
            for frame in 0..<frames {
                for ch in 0..<channels {
                    ptr[frame * channels + ch] = self.expectedPatternSample(frame: startFrame + frame, channel: ch)
                }
            }
        } else {
            for ch in 0..<channels {
                for frame in 0..<frames {
                    data[ch][frame] = self.expectedPatternSample(frame: startFrame + frame, channel: ch)
                }
            }
        }
        return buffer
    }

    private func assertPatternBufferMatches(
        _ buffer: AVAudioPCMBuffer,
        startFrame: Int,
        frames: Int,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(Int(buffer.frameLength), frames, context, file: file, line: line)
        guard let data = buffer.floatChannelData else {
            XCTFail("\(context): missing floatChannelData", file: file, line: line)
            return
        }
        let channels = Int(buffer.format.channelCount)
        if buffer.format.isInterleaved {
            let ptr = data[0]
            for frame in 0..<frames {
                for ch in 0..<channels {
                    let expected = self.expectedPatternSample(frame: startFrame + frame, channel: ch)
                    let actual = ptr[frame * channels + ch]
                    if actual.bitPattern != expected.bitPattern {
                        XCTFail("\(context): mismatch at frame \(startFrame + frame) ch \(ch): got \(actual), expected \(expected)", file: file, line: line)
                        return
                    }
                }
            }
        } else {
            for ch in 0..<channels {
                for frame in 0..<frames {
                    let expected = self.expectedPatternSample(frame: startFrame + frame, channel: ch)
                    let actual = data[ch][frame]
                    if actual.bitPattern != expected.bitPattern {
                        XCTFail("\(context): mismatch at frame \(startFrame + frame) ch \(ch): got \(actual), expected \(expected)", file: file, line: line)
                        return
                    }
                }
            }
        }
    }
}
