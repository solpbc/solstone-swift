// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ReplayKit
import os

nonisolated private let screencastWriterLog = Logger(subsystem: "app.solstone.swift", category: "screencast-writer")

/// Video-only writer for ReplayKit broadcast upload samples.
///
/// `nonisolated` keeps this class off the app's default main-actor isolation.
/// ReplayKit calls the handler on its sample delivery queue; this writer is
/// synchronized exclusively on the broadcast extension's serial work queue.
nonisolated final class ScreencastBroadcastWriter: ScreencastBroadcastWriting, @unchecked Sendable {
    static let finishTimeoutSeconds: TimeInterval = 3

    private let fileManager: FileManager
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var rootURL: URL?
    private var handoff: MobileSegmentScreencastHandoffRecord?
    private(set) var partURL: URL?
    private var finalURL: URL?
    private var livenessURL: URL?
    private var lastAcceptedPTSSeconds: Double?
    private var lastLivenessWriteAt: Date?
    private var sessionStarted = false
    private var inFlightFrameCount = 0
    private(set) var acceptedFrameCount = 0
    private(set) var droppedFrameCount = 0
    /// Why the writer could not be set up, for a stop that finds no writer.
    private var configureError: String?
    private var configureFailure: (any Error)?
    private var loggedAppendFailure = false

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func open(
        rootURL: URL,
        handoff: MobileSegmentScreencastHandoffRecord,
        now: Date
    ) throws {
        try MobileSegmentScreencastPaths.validateRelativePath(handoff.screenPartRelativePath)
        try MobileSegmentScreencastPaths.validateRelativePath(handoff.screenFinalRelativePath)
        let partURL = MobileSegmentScreencastPaths.url(root: rootURL, relativePath: handoff.screenPartRelativePath)
        let finalURL = MobileSegmentScreencastPaths.url(root: rootURL, relativePath: handoff.screenFinalRelativePath)
        let livenessURL = MobileSegmentScreencastPaths.url(
            root: rootURL,
            relativePath: MobileSegmentScreencastPaths.screenLivenessRelativePath(segmentID: handoff.segmentID)
        )
        try self.fileManager.createDirectory(at: partURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let captureURL = JournalPartClaim.urlForNewCapture(
            canonical: partURL,
            source: .screencast,
            reason: "screencast_part_replaced",
            segmentID: handoff.segmentID,
            captureAt: handoff.startedAt,
            now: now,
            eventsRoot: JournalEventStore.directory(inAppGroupRoot: rootURL),
            fileManager: self.fileManager
        )
        self.rootURL = rootURL
        self.handoff = handoff
        self.partURL = captureURL
        self.finalURL = finalURL
        self.livenessURL = livenessURL
        self.writer = nil
        self.videoInput = nil
        self.lastAcceptedPTSSeconds = nil
        self.acceptedFrameCount = 0
        self.droppedFrameCount = 0
        self.sessionStarted = false
        self.configureError = nil
        self.configureFailure = nil
        self.loggedAppendFailure = false
        try self.writeLiveness(now: now, force: true)
    }

    func appendVideo(_ sampleBuffer: CMSampleBuffer, now: Date) {
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              let sourceBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsSeconds = pts.seconds
        guard MobileSegmentScreencastFramePolicy.acceptsVideoFrame(
            ptsSeconds: ptsSeconds,
            lastAcceptedPTSSeconds: self.lastAcceptedPTSSeconds
        ) else { return }

        if MobileSegmentScreencastFramePolicy.shouldDropFrame(inFlightFrameCount: self.inFlightFrameCount) {
            self.droppedFrameCount += 1
            try? self.writeLiveness(now: now)
            return
        }

        self.inFlightFrameCount += 1
        defer { self.inFlightFrameCount -= 1 }

        if self.writer == nil {
            let orientation = Self.orientation(from: sampleBuffer)
            let canvas = MobileSegmentScreencastGeometry.outputDimensions(
                sourceWidth: CVPixelBufferGetWidth(sourceBuffer),
                sourceHeight: CVPixelBufferGetHeight(sourceBuffer),
                orientation: orientation
            )
            do {
                try self.configure(
                    canvas: canvas,
                    sourceWidth: CVPixelBufferGetWidth(sourceBuffer),
                    sourceHeight: CVPixelBufferGetHeight(sourceBuffer),
                    orientation: orientation,
                    sourceFormatHint: CMSampleBufferGetFormatDescription(sampleBuffer)
                )
                // An earlier frame's failed setup no longer speaks for this writer.
                self.configureError = nil
                self.configureFailure = nil
            } catch {
                let code = DiagnosticErrorCode.describe(error)
                self.configureError = code
                self.configureFailure = error
                screencastWriterLog.error("writer configure failed: \(code, privacy: .public)")
                return
            }
        }

        guard let writer,
              let videoInput
        else { return }

        if !self.sessionStarted {
            // A writer that could not start stays failed for this window: keep why, and do not
            // call it again, so the window's finish can say what stopped it.
            guard self.configureFailure == nil else { return }
            guard writer.startWriting() else {
                screencastWriterLog.error("writer startWriting failed: \(DiagnosticErrorCode.describe(writer.error), privacy: .public)")
                self.configureError = writer.error.map { DiagnosticErrorCode.describe($0) } ?? "start_writing_failed"
                self.configureFailure = writer.error ?? NSError(domain: MobileSegmentScreencastStopPolicy.errorDomain, code: 101)
                return
            }
            writer.startSession(atSourceTime: pts)
            self.sessionStarted = true
        }

        guard writer.status == .writing,
              videoInput.isReadyForMoreMediaData
        else { return }

        if videoInput.append(sampleBuffer) {
            self.lastAcceptedPTSSeconds = ptsSeconds
            self.acceptedFrameCount += 1
            try? self.writeLiveness(now: now)
        } else if !self.loggedAppendFailure {
            self.loggedAppendFailure = true
            screencastWriterLog.error(
                "writer append failed: status=\(writer.status.rawValue, privacy: .public) error=\(DiagnosticErrorCode.describe(writer.error), privacy: .public)"
            )
        }
    }

    func finish(now: Date) -> ScreencastBroadcastWriterOutcome {
        guard self.acceptedFrameCount > 0 else {
            if let partURL, let rootURL, let handoff {
                try? JournalPartRemoval.removeExisting(
                    at: partURL,
                    source: .screencast,
                    reason: "screencast_no_frames",
                    segmentID: handoff.segmentID,
                    captureAt: handoff.startedAt,
                    now: now,
                    eventsRoot: JournalEventStore.directory(inAppGroupRoot: rootURL),
                    fileManager: self.fileManager
                )
            }
            return .noFrames(configureFailure: self.configureFailure)
        }
        guard let writer,
              let videoInput,
              let partURL,
              let finalURL,
              let rootURL,
              let handoff else {
            return .writerFailure(Self.failureMessage("writer_not_open", code: self.configureError))
        }
        guard writer.status == .writing else {
            return .writerStopped(
                "writer_status_\(writer.status.rawValue)",
                error: writer.error
            )
        }

        videoInput.markAsFinished()
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting {
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + Self.finishTimeoutSeconds) == .success else {
            return .finalizeTimeout
        }
        guard writer.status == .completed else {
            return .writerStopped(
                "finish_status_\(writer.status.rawValue)",
                error: writer.error
            )
        }

        do {
            let handoffResult = try MobileSegmentScreencastJSONStore.finalizePart(
                partURL: partURL,
                finalURL: finalURL,
                fileManager: self.fileManager,
                replacement: JournalFinalReplacement(
                    segmentID: handoff.segmentID,
                    source: .screencast,
                    captureAt: handoff.startedAt,
                    now: now,
                    eventsRoot: JournalEventStore.directory(inAppGroupRoot: rootURL)
                )
            )
            try? self.writeLiveness(now: now, force: true)
            if handoffResult == .keptBoth {
                return .keptBoth
            }
            return ScreencastBroadcastWriterOutcome.handoff(
                partRemains: self.fileManager.fileExists(atPath: partURL.path),
                finalExists: self.fileManager.fileExists(atPath: finalURL.path)
            )
        } catch {
            return .handoffFailed(error)
        }
    }

    /// What a stop says: the writer's state, then the system's error code when there is one.
    static func failureMessage(_ state: String, code: String?) -> String {
        guard let code else { return state }
        return "\(state) \(code)"
    }

    func writeLiveness(now: Date, force: Bool = false) throws {
        guard let livenessURL,
              let handoff else { return }
        if !force,
           let lastLivenessWriteAt,
           now.timeIntervalSince(lastLivenessWriteAt) < MobileSegmentScreencastLivenessPolicy.livenessRefreshIntervalSeconds {
            return
        }
        self.lastLivenessWriteAt = now
        let liveness = MobileSegmentScreencastSegmentLiveness(
            sessionID: handoff.sessionID,
            segmentID: handoff.segmentID,
            handoffRevision: handoff.revision,
            lastSeenAt: now,
            acceptedFrameCount: self.acceptedFrameCount,
            droppedFrameCount: self.droppedFrameCount
        )
        try MobileSegmentScreencastJSONStore.write(liveness, to: livenessURL, fileManager: self.fileManager)
    }
}

private extension ScreencastBroadcastWriter {
    nonisolated func configure(
        canvas: MobileSegmentScreencastCanvasDimensions,
        sourceWidth: Int,
        sourceHeight: Int,
        orientation: MobileSegmentScreencastSampleOrientation,
        sourceFormatHint: CMFormatDescription?
    ) throws {
        guard let partURL else {
            throw NSError(domain: "ScreencastBroadcastWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing_part_url"])
        }
        let writer = try AVAssetWriter(outputURL: partURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        writer.movieFragmentInterval = CMTime(
            seconds: MobileSegmentScreencastWriterConfiguration.movieFragmentIntervalSeconds,
            preferredTimescale: 600
        )

        let videoCompression: [String: Any] = [
            AVVideoAverageBitRateKey: 1_000_000,
            AVVideoExpectedSourceFrameRateKey: 1,
            AVVideoMaxKeyFrameIntervalKey: 1,
            AVVideoMaxKeyFrameIntervalDurationKey: 1.0,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoAllowFrameReorderingKey: false,
        ]
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: canvas.width,
            AVVideoHeightKey: canvas.height,
            AVVideoCompressionPropertiesKey: videoCompression,
        ]
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings, sourceFormatHint: sourceFormatHint)
        video.expectsMediaDataInRealTime = true
        video.transform = Self.videoTransform(
            sourceWidth: CGFloat(sourceWidth),
            sourceHeight: CGFloat(sourceHeight),
            canvasWidth: CGFloat(canvas.width),
            canvasHeight: CGFloat(canvas.height),
            orientation: orientation
        )

        guard writer.canAdd(video), !MobileSegmentScreencastWriterConfiguration.writesAudioTrack else {
            throw NSError(domain: "ScreencastBroadcastWriter", code: 2, userInfo: [NSLocalizedDescriptionKey: "writer_rejected_video"])
        }
        writer.add(video)
        self.writer = writer
        self.videoInput = video
    }

    nonisolated static func videoTransform(
        sourceWidth: CGFloat,
        sourceHeight: CGFloat,
        canvasWidth: CGFloat,
        canvasHeight: CGFloat,
        orientation: MobileSegmentScreencastSampleOrientation
    ) -> CGAffineTransform {
        let displayedWidth = orientation.swapsAxes ? sourceHeight : sourceWidth
        let displayedHeight = orientation.swapsAxes ? sourceWidth : sourceHeight
        let fit = MobileSegmentScreencastGeometry.aspectFit(
            sourceWidth: displayedWidth,
            sourceHeight: displayedHeight,
            canvasWidth: canvasWidth,
            canvasHeight: canvasHeight
        )
        return Self.orientationTransform(width: sourceWidth, height: sourceHeight, orientation: orientation)
            .scaledBy(x: fit.scale, y: fit.scale)
            .translatedBy(x: fit.offsetX / fit.scale, y: fit.offsetY / fit.scale)
    }

    nonisolated static func orientationTransform(
        width: CGFloat,
        height: CGFloat,
        orientation: MobileSegmentScreencastSampleOrientation
    ) -> CGAffineTransform {
        switch orientation {
        case .up:
            return .identity
        case .upMirrored:
            return CGAffineTransform(translationX: width, y: 0).scaledBy(x: -1, y: 1)
        case .down:
            return CGAffineTransform(translationX: width, y: height).rotated(by: .pi)
        case .downMirrored:
            return CGAffineTransform(translationX: 0, y: height).scaledBy(x: 1, y: -1)
        case .right:
            return CGAffineTransform(translationX: height, y: 0).rotated(by: .pi / 2)
        case .rightMirrored:
            return CGAffineTransform(translationX: height, y: width)
                .rotated(by: .pi / 2)
                .scaledBy(x: -1, y: 1)
        case .left:
            return CGAffineTransform(translationX: 0, y: width).rotated(by: -.pi / 2)
        case .leftMirrored:
            return CGAffineTransform(rotationAngle: -.pi / 2).scaledBy(x: -1, y: 1)
        }
    }

    nonisolated static func orientation(from sampleBuffer: CMSampleBuffer) -> MobileSegmentScreencastSampleOrientation {
        let key = RPVideoSampleOrientationKey as CFString
        guard let value = CMGetAttachment(sampleBuffer, key: key, attachmentModeOut: nil) as? NSNumber,
              let orientation = MobileSegmentScreencastSampleOrientation(rawValue: value.uint32Value) else {
            return .up
        }
        return orientation
    }
}
