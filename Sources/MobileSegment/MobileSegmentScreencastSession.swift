// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreMedia
import Darwin
import Foundation
import os

nonisolated private let screencastSessionLog = Logger(subsystem: "app.solstone.swift", category: "screencast-session")

nonisolated protocol ScreencastBroadcastWriting: AnyObject, Sendable {
    var acceptedFrameCount: Int { get }
    var droppedFrameCount: Int { get }
    func open(rootURL: URL, handoff: MobileSegmentScreencastHandoffRecord, now: Date) throws
    func checkStatus() throws
    func wouldAcceptVideo(_ sampleBuffer: CMSampleBuffer) -> Bool
    func appendVideo(_ sampleBuffer: CMSampleBuffer, now: Date) throws
    func finish(now: Date) -> ScreencastBroadcastWriterOutcome
    func writeLiveness(now: Date, force: Bool) throws
}

extension ScreencastBroadcastWriting {
    nonisolated func checkStatus() throws {}
    nonisolated func wouldAcceptVideo(_ sampleBuffer: CMSampleBuffer) -> Bool { true }
}

nonisolated protocol ScreencastBroadcastAudioWriting: AnyObject, Sendable {
    func open(rootURL: URL, handoff: MobileSegmentScreencastHandoffRecord, now: Date) throws
    func appendAudio(_ sampleBuffer: CMSampleBuffer, now: Date) throws
    func finish(now: Date)
}

nonisolated final class ScreencastBroadcastSession: @unchecked Sendable {
    private struct HandoffStatKey: Equatable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private let clock: @Sendable () -> Date
    private let rootURL: URL
    private let sampleExclusion: @Sendable (CMSampleBuffer) -> GlowIsolation.SampleExclusionReason?
    private let writer: any ScreencastBroadcastWriting
    private let audioWriter: any ScreencastBroadcastAudioWriting
    private let postChangedHook: @Sendable () -> Void
    private let finishWithErrorHook: @Sendable (NSError) -> Void

    private var sessionID: UUID?
    private var broadcastStartedAt: Date?
    private var isWaitingForHandoff: Bool = false
    private var isAudioOpenForCurrentWindow: Bool = false
    private var isAudioStoppedForWindow: Bool = false
    private(set) var currentHandoff: MobileSegmentScreencastHandoffRecord?
    private(set) var currentSidecar: MobileSegmentScreencastWindowSidecar?
    private(set) var currentWindowIndex: Int = 0
    private(set) var scheduleAnchorMs: Int64 = 0
    private(set) var schedulePeriodSeconds: Int = 300
    private(set) var isBroadcastActive: Bool = false
    private(set) var shouldDropSamples: Bool = false
    private var lastHeartbeatAt: Date?
    private var lastPollAt: Date?
    private var firstVideoAt: Date?
    private(set) var hiddenFrameCount: Int = 0
    private(set) var lastHiddenReason: String?
    private var reportedHiddenFrameCount: Int = 0
    private(set) var handoffDecodeCount: Int = 0
    private var cachedHandoffStat: HandoffStatKey?
    private var cachedHandoff: MobileSegmentScreencastHandoffRecord?

    init(
        sampleExclusion: @escaping @Sendable (CMSampleBuffer) -> GlowIsolation.SampleExclusionReason? = { GlowIsolation.sampleExclusion($0) },
        rootURL: URL,
        writer: any ScreencastBroadcastWriting,
        audioWriter: any ScreencastBroadcastAudioWriting = ScreencastBroadcastAudioWriter(),
        clock: @escaping @Sendable () -> Date = { Date() },
        postChanged: @escaping @Sendable () -> Void = {},
        finishWithError: @escaping @Sendable (NSError) -> Void = { _ in }
    ) {
        self.sampleExclusion = sampleExclusion
        self.rootURL = rootURL
        self.writer = writer
        self.audioWriter = audioWriter
        self.clock = clock
        self.postChangedHook = postChanged
        self.finishWithErrorHook = finishWithError
    }

    func broadcastStarted(sessionID: UUID) {
        self.sessionID = sessionID
        self.firstVideoAt = nil
        self.hiddenFrameCount = 0
        self.lastHiddenReason = nil
        self.reportedHiddenFrameCount = 0
        self.cachedHandoffStat = nil
        self.cachedHandoff = nil
        self.lastPollAt = nil
        self.lastHeartbeatAt = nil
        self.shouldDropSamples = false
        self.isAudioOpenForCurrentWindow = false
        self.isAudioStoppedForWindow = false
        let now = self.clock()
        self.broadcastStartedAt = now
        self.isBroadcastActive = true

        self.writeRuntime(state: .broadcastStarted, sessionID: sessionID, segmentID: nil, revision: nil, now: now)
        self.writeHeartbeat(now: now)
        self.postChangedHook()

        if let handoff = self.readHandoff(), handoff.sessionID == sessionID {
            self.isWaitingForHandoff = false
            self.adoptInitialHandoff(handoff, now: now)
        } else {
            self.isWaitingForHandoff = true
        }
    }

    func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, kind: MobileSegmentScreencastSampleKind) {
        guard self.isBroadcastActive, !self.shouldDropSamples, let sessionID = self.sessionID else { return }

        if self.isWaitingForHandoff {
            let now = self.clock()
            self.isWaitingForHandoff = false
            if let handoff = self.readHandoff(), handoff.sessionID == sessionID {
                self.adoptInitialHandoff(handoff, now: now)
            } else {
                let handoff = self.selfMintHandoff(sessionID: sessionID, now: now)
                self.adoptInitialHandoff(handoff, now: now)
            }
        }

        let now = self.clock()
        // Never queue borrowed ReplayKit buffers or parse the host JSON at display rate.
        // Check a scheduled boundary on its first sample even between polls.
        let elapsed = now.timeIntervalSince(self.lastPollAt ?? .distantPast)
        let window = MobileSegmentScreencastIdentity.windowIndex(
            nowMs: MobileSegmentScreencastIdentity.nowMs(from: now),
            scheduleAnchorMs: self.scheduleAnchorMs,
            schedulePeriodSeconds: self.schedulePeriodSeconds
        )
        if elapsed < 0 || elapsed >= 0.1 || window > self.currentWindowIndex { self.tick() }
        guard !self.shouldDropSamples else { return }
        if kind == .audioApp || kind == .unknown { return }
        if kind == .video, !self.writer.wouldAcceptVideo(sampleBuffer) { return }
        if let reason = self.sampleExclusion(sampleBuffer) {
            if kind == .video {
                self.hiddenFrameCount += 1
                self.lastHiddenReason = reason.rawValue
                if self.hiddenFrameCount == 1, self.writer.acceptedFrameCount == 0 {
                    self.writeRuntime(
                        state: self.currentHandoff != nil ? .writerOpen : .broadcastStarted,
                        sessionID: sessionID,
                        segmentID: self.currentHandoff?.segmentID,
                        revision: self.currentHandoff?.revision,
                        now: now
                    )
                    self.postChangedHook()
                }
            }
            return
        }

        switch kind {
        case .video:
            let before = self.writer.acceptedFrameCount
            do {
                try self.writer.appendVideo(sampleBuffer, now: now)
                if before == 0, self.writer.acceptedFrameCount > 0, let handoff = self.currentHandoff {
                    if self.firstVideoAt == nil { self.firstVideoAt = now }
                    try self.writer.writeLiveness(now: now, force: true)
                    self.writeRuntime(state: .writerOpen, sessionID: sessionID, segmentID: handoff.segmentID, revision: handoff.revision, now: now)
                    self.postChangedHook()
                }
            } catch {
                self.stopForWriterError(error, sessionID: sessionID, now: now)
                return
            }
            self.currentSidecar?.acceptedFrameCount = self.writer.acceptedFrameCount
            self.currentSidecar?.droppedFrameCount = self.writer.droppedFrameCount
        case .audioMic:
            guard !self.isAudioStoppedForWindow, let handoff = self.currentHandoff else { return }
            if !self.isAudioOpenForCurrentWindow {
                do {
                    try self.audioWriter.open(rootURL: self.rootURL, handoff: handoff, now: now)
                    self.isAudioOpenForCurrentWindow = true
                } catch {
                    screencastSessionLog.error("failed to open audio writer: \(String(describing: error), privacy: .public)")
                    self.isAudioStoppedForWindow = true
                    return
                }
            }
            do {
                try self.audioWriter.appendAudio(sampleBuffer, now: now)
            } catch {
                screencastSessionLog.error("failed to append audio sample: \(String(describing: error), privacy: .public)")
                self.isAudioStoppedForWindow = true
            }
        case .audioApp, .unknown:
            return
        }
    }

    private func stopForWriterError(_ error: any Error, sessionID: UUID, now: Date) {
        self.closeCurrentSidecar(now: now)
        _ = self.finishAudioThenScreen(now: now)
        self.failWithDiagnostic(
            reason: MobileSegmentScreencastStoragePolicy.reason(for: error, otherwise: .writerFailure),
            message: DiagnosticErrorCode.describe(error),
            sessionID: sessionID,
            segmentID: self.currentHandoff?.segmentID,
            revision: self.currentHandoff?.revision,
            now: now
        )
    }

    func tick() {
        guard self.isBroadcastActive, !self.shouldDropSamples, let sessionID = self.sessionID else { return }
        let now = self.clock()
        self.lastPollAt = now
        let nowMs = MobileSegmentScreencastIdentity.nowMs(from: now)
        let heartbeatWrote = self.writeHeartbeat(now: now)

        if self.isWaitingForHandoff {
            if let stored = self.readHandoff(), stored.sessionID == sessionID {
                self.isWaitingForHandoff = false
                self.adoptInitialHandoff(stored, now: now)
            } else if now.timeIntervalSince(self.broadcastStartedAt ?? now) >= 2.0 {
                self.isWaitingForHandoff = false
                let handoff = self.selfMintHandoff(sessionID: sessionID, now: now)
                self.adoptInitialHandoff(handoff, now: now)
            }
            return
        }

        // A paused or static screen can go minutes without another sample.
        // Don't advertise a live writer after an asynchronous encoder failure.
        do {
            try self.writer.checkStatus()
        } catch {
            self.stopForWriterError(error, sessionID: sessionID, now: now)
            return
        }
        do {
            try self.writer.writeLiveness(now: now, force: false)
        } catch {
            screencastSessionLog.error("heartbeat liveness write failed: \(String(describing: error), privacy: .public)")
            self.closeCurrentSidecar(now: now)
            _ = self.finishAudioThenScreen(now: now)
            self.failWithDiagnostic(
                reason: MobileSegmentScreencastStoragePolicy.reason(for: error, otherwise: .appGroupUnavailable),
                message: "heartbeat_liveness_write_failed \(DiagnosticErrorCode.describe(error))",
                sessionID: sessionID,
                segmentID: self.currentHandoff?.segmentID,
                revision: self.currentHandoff?.revision,
                now: now
            )
            return
        }

        if heartbeatWrote, self.hiddenFrameCount != self.reportedHiddenFrameCount {
            self.writeRuntime(
                state: self.currentHandoff != nil ? .writerOpen : .broadcastStarted,
                sessionID: sessionID,
                segmentID: self.currentHandoff?.segmentID,
                revision: self.currentHandoff?.revision,
                now: now
            )
        }

        // 2. Check for newer start record for this session
        if let storedHandoff = self.readHandoff(),
           storedHandoff.sessionID == sessionID,
           let current = self.currentHandoff,
           storedHandoff.revision > current.revision {
            if storedHandoff.scheduleAnchorMs != self.scheduleAnchorMs {
                guard self.finishWindow(now: now) else { return }
                self.adoptInitialHandoff(storedHandoff, now: now)
                return
            } else {
                let updatedHandoff = MobileSegmentScreencastHandoffRecord(
                    schemaVersion: current.schemaVersion,
                    revision: storedHandoff.revision,
                    eventID: storedHandoff.eventID,
                    sessionID: current.sessionID,
                    segmentID: current.segmentID,
                    sourceSetVersion: storedHandoff.sourceSetVersion,
                    sourceSet: storedHandoff.sourceSet,
                    startedAt: current.startedAt,
                    segmentDirectoryRelativePath: current.segmentDirectoryRelativePath,
                    screenPartRelativePath: current.screenPartRelativePath,
                    screenFinalRelativePath: current.screenFinalRelativePath,
                    desiredState: storedHandoff.desiredState,
                    scheduleAnchorMs: current.scheduleAnchorMs,
                    schedulePeriodSeconds: current.schedulePeriodSeconds,
                    lastHostUpdateAt: storedHandoff.lastHostUpdateAt
                )
                self.currentHandoff = updatedHandoff
            }
        }

        // 3. Check schedule rollover
        let targetIndex = MobileSegmentScreencastIdentity.windowIndex(
            nowMs: nowMs,
            scheduleAnchorMs: self.scheduleAnchorMs,
            schedulePeriodSeconds: self.schedulePeriodSeconds
        )
        if targetIndex > self.currentWindowIndex {
            self.rotate(toWindowIndex: targetIndex, now: now)
        }
    }

    func broadcastFinished() {
        guard self.isBroadcastActive else { return }
        self.isBroadcastActive = false
        let now = self.clock()
        guard let sessionID = self.sessionID else { return }

        guard self.finishWindow(now: now) else { return }
        self.writeRuntime(
            state: .finalized,
            sessionID: sessionID,
            segmentID: self.currentHandoff?.segmentID,
            revision: self.currentHandoff?.revision,
            now: now
        )
        self.postChangedHook()
    }

    /// Re-anchoring, rotation and stop must all respect the same close failure.
    private func finishWindow(now: Date) -> Bool {
        guard let sessionID else { return false }
        self.closeCurrentSidecar(now: now)
        if self.writer.acceptedFrameCount > 0, self.firstVideoAt == nil { self.firstVideoAt = now }
        let outcome = self.finishAudioThenScreen(now: now)
        let message: String
        switch outcome {
        case .completed, .noVideo, .keptBoth:
            return true
        case .finalizeTimeout:
            message = "finalize_timeout"
        case .writerFailure(let detail), .filesystemHandoffFailure(let detail), .storageFull(let detail):
            message = detail
        }
        self.failWithDiagnostic(
            reason: outcome.diagnosticReason ?? .writerFailure,
            message: message,
            sessionID: sessionID,
            segmentID: self.currentHandoff?.segmentID,
            revision: self.currentHandoff?.revision,
            now: now
        )
        return false
    }

    private func adoptInitialHandoff(_ handoff: MobileSegmentScreencastHandoffRecord, now: Date) {
        let nowMs = MobileSegmentScreencastIdentity.nowMs(from: now)
        let liveWindowIndex = MobileSegmentScreencastIdentity.windowIndex(
            nowMs: nowMs,
            scheduleAnchorMs: handoff.scheduleAnchorMs,
            schedulePeriodSeconds: handoff.schedulePeriodSeconds
        )
        let liveSegmentID = MobileSegmentScreencastIdentity.segmentID(
            sessionID: handoff.sessionID,
            scheduleAnchorMs: handoff.scheduleAnchorMs,
            windowIndex: liveWindowIndex,
            schedulePeriodSeconds: handoff.schedulePeriodSeconds
        )
        let liveWindowStart = MobileSegmentScreencastIdentity.windowStart(
            scheduleAnchorMs: handoff.scheduleAnchorMs,
            windowIndex: liveWindowIndex,
            schedulePeriodSeconds: handoff.schedulePeriodSeconds
        )
        let derivedHandoff = MobileSegmentScreencastHandoffRecord(
            schemaVersion: handoff.schemaVersion,
            revision: handoff.revision,
            eventID: handoff.eventID,
            sessionID: handoff.sessionID,
            segmentID: liveSegmentID,
            sourceSetVersion: handoff.sourceSetVersion,
            sourceSet: handoff.sourceSet,
            startedAt: liveWindowStart,
            segmentDirectoryRelativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: liveSegmentID),
            screenPartRelativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: liveSegmentID),
            screenFinalRelativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: liveSegmentID),
            desiredState: handoff.desiredState,
            scheduleAnchorMs: handoff.scheduleAnchorMs,
            schedulePeriodSeconds: handoff.schedulePeriodSeconds,
            lastHostUpdateAt: handoff.lastHostUpdateAt
        )

        self.currentHandoff = derivedHandoff
        self.scheduleAnchorMs = handoff.scheduleAnchorMs
        self.schedulePeriodSeconds = handoff.schedulePeriodSeconds
        self.currentWindowIndex = liveWindowIndex

        do {
            try self.openWindow(index: liveWindowIndex, handoff: derivedHandoff, now: now)
            self.writeRuntime(state: .writerOpen, sessionID: handoff.sessionID, segmentID: liveSegmentID, revision: handoff.revision, now: now)
            self.postChangedHook()
        } catch {
            screencastSessionLog.error("failed to open initial window: \(String(describing: error), privacy: .public)")
            self.failWithDiagnostic(
                reason: MobileSegmentScreencastStoragePolicy.reason(for: error, otherwise: .writerFailure),
                message: String(describing: error),
                sessionID: handoff.sessionID,
                segmentID: liveSegmentID,
                revision: handoff.revision,
                now: now
            )
        }
    }

    private func rotate(toWindowIndex: Int, now: Date) {
        guard let sessionID = self.sessionID else { return }

        guard self.finishWindow(now: now) else { return }

        let nextSegmentID = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: self.scheduleAnchorMs,
            windowIndex: toWindowIndex,
            schedulePeriodSeconds: self.schedulePeriodSeconds
        )
        let nextHandoff = MobileSegmentScreencastHandoffRecord(
            revision: self.currentHandoff?.revision ?? 1,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: nextSegmentID,
            sourceSetVersion: self.currentHandoff?.sourceSetVersion ?? 1,
            sourceSet: self.currentHandoff?.sourceSet ?? [.screencast],
            startedAt: MobileSegmentScreencastIdentity.windowStart(
                scheduleAnchorMs: self.scheduleAnchorMs,
                windowIndex: toWindowIndex,
                schedulePeriodSeconds: self.schedulePeriodSeconds
            ),
            segmentDirectoryRelativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: nextSegmentID),
            screenPartRelativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: nextSegmentID),
            screenFinalRelativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: nextSegmentID),
            desiredState: .writing,
            scheduleAnchorMs: self.scheduleAnchorMs,
            schedulePeriodSeconds: self.schedulePeriodSeconds,
            lastHostUpdateAt: now
        )

        do {
            try self.openWindow(index: toWindowIndex, handoff: nextHandoff, now: now)
            self.currentWindowIndex = toWindowIndex
            self.currentHandoff = nextHandoff
            self.writeRuntime(state: .writerOpen, sessionID: sessionID, segmentID: nextSegmentID, revision: nextHandoff.revision, now: now)
            self.postChangedHook()
        } catch {
            screencastSessionLog.error("failed to open rotated window: \(String(describing: error), privacy: .public)")
            self.failWithDiagnostic(
                reason: MobileSegmentScreencastStoragePolicy.reason(for: error, otherwise: .writerFailure),
                message: String(describing: error),
                sessionID: sessionID,
                segmentID: nextSegmentID,
                revision: nextHandoff.revision,
                now: now
            )
        }
    }

    private func openWindow(index: Int, handoff: MobileSegmentScreencastHandoffRecord, now: Date) throws {
        self.isAudioOpenForCurrentWindow = false
        self.isAudioStoppedForWindow = false
        let segmentDir = MobileSegmentScreencastPaths.url(root: self.rootURL, relativePath: handoff.segmentDirectoryRelativePath)
        try FileManager.default.createDirectory(at: segmentDir, withIntermediateDirectories: true)

        // The app may discover the sidecar immediately, before the first video sample.
        try self.writer.open(rootURL: self.rootURL, handoff: handoff, now: now)
        let sidecar = MobileSegmentScreencastWindowSidecar(
            sessionID: handoff.sessionID,
            revision: handoff.revision,
            windowIndex: index,
            startedAt: handoff.startedAt
        )
        let sidecarURL = MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: segmentDir)
        try MobileSegmentScreencastJSONStore.write(sidecar, to: sidecarURL)
        self.currentSidecar = sidecar
    }

    private func finishAudioThenScreen(now: Date) -> ScreencastBroadcastWriterOutcome {
        if self.isAudioOpenForCurrentWindow {
            self.audioWriter.finish(now: now)
            self.isAudioOpenForCurrentWindow = false
        }
        self.isAudioStoppedForWindow = false
        return self.writer.finish(now: now)
    }

    private func closeCurrentSidecar(now: Date) {
        guard var sidecar = self.currentSidecar, let currentHandoff = self.currentHandoff else { return }
        sidecar.endedAt = now
        sidecar.acceptedFrameCount = self.writer.acceptedFrameCount
        sidecar.droppedFrameCount = self.writer.droppedFrameCount
        let segmentDir = MobileSegmentScreencastPaths.url(root: self.rootURL, relativePath: currentHandoff.segmentDirectoryRelativePath)
        let sidecarURL = MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: segmentDir)
        try? MobileSegmentScreencastJSONStore.write(sidecar, to: sidecarURL)
        self.currentSidecar = sidecar
    }

    private func selfMintHandoff(sessionID: UUID, now: Date) -> MobileSegmentScreencastHandoffRecord {
        let anchorMs = MobileSegmentScreencastIdentity.nowMs(from: now)
        let window0Start = MobileSegmentScreencastIdentity.windowStart(scheduleAnchorMs: anchorMs, windowIndex: 0, schedulePeriodSeconds: 300)
        let segmentID = MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: anchorMs,
            windowIndex: 0,
            schedulePeriodSeconds: 300
        )
        return MobileSegmentScreencastHandoffRecord(
            revision: 1,
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID,
            sourceSetVersion: 1,
            sourceSet: [.screencast],
            startedAt: window0Start,
            segmentDirectoryRelativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID),
            screenPartRelativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: segmentID),
            screenFinalRelativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: segmentID),
            desiredState: .writing,
            scheduleAnchorMs: anchorMs,
            schedulePeriodSeconds: 300,
            lastHostUpdateAt: now
        )
    }

    func readHandoff() -> MobileSegmentScreencastHandoffRecord? {
        let url = MobileSegmentScreencastPaths.url(
            root: self.rootURL,
            relativePath: MobileSegmentScreencastPaths.handoffRelativePath()
        )
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            self.cachedHandoffStat = nil
            self.cachedHandoff = nil
            return nil
        }
        let key = HandoffStatKey(
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            mtimeSec: Int(info.st_mtimespec.tv_sec),
            mtimeNsec: Int(info.st_mtimespec.tv_nsec)
        )
        if self.cachedHandoffStat == key, let cached = self.cachedHandoff {
            return cached
        }
        self.handoffDecodeCount += 1
        do {
            let record = try MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastHandoffRecord.self, from: url)
            self.cachedHandoffStat = key
            self.cachedHandoff = record
            return record
        } catch {
            self.cachedHandoffStat = nil
            self.cachedHandoff = nil
            return nil
        }
    }

    /// At most once per liveness interval; the timer's tick keeps it going while no window is open.
    @discardableResult
    private func writeHeartbeat(now: Date) -> Bool {
        guard let sessionID = self.sessionID, let launchedAt = self.broadcastStartedAt else { return false }
        if let last = self.lastHeartbeatAt,
           now.timeIntervalSince(last) < MobileSegmentScreencastLivenessPolicy.livenessRefreshIntervalSeconds {
            return false
        }
        self.lastHeartbeatAt = now
        let heartbeat = MobileSegmentScreencastHeartbeat(
            sessionID: sessionID,
            launchedAt: launchedAt,
            lastSeenAt: now,
            footprintBytes: MobileSegmentScreencastProcessMemory.footprintBytes(),
            availableBytes: MobileSegmentScreencastProcessMemory.availableBytes()
        )
        let url = MobileSegmentScreencastPaths.url(root: self.rootURL, relativePath: MobileSegmentScreencastPaths.heartbeatRelativePath())
        try? MobileSegmentScreencastJSONStore.write(heartbeat, to: url)
        return true
    }

    private func writeRuntime(
        state: MobileSegmentScreencastRuntimeState,
        sessionID: UUID,
        segmentID: UUID?,
        revision: Int64?,
        now: Date
    ) {
        var record = MobileSegmentScreencastRuntimeRecord(
            revision: (revision ?? 0) + 1,
            sessionID: sessionID,
            state: state,
            startedAt: self.currentHandoff?.startedAt ?? now,
            lastSeenAt: now,
            currentSegmentID: segmentID,
            currentHandoffRevision: revision,
            acceptedFrameCount: self.writer.acceptedFrameCount,
            droppedFrameCount: self.writer.droppedFrameCount
        )
        record.scheduleAnchorMs = self.currentHandoff?.scheduleAnchorMs
        record.launchedAt = self.broadcastStartedAt
        record.sessionHasVideo = self.firstVideoAt != nil
        record.firstVideoAt = self.firstVideoAt
        if self.hiddenFrameCount > 0 {
            record.hiddenFrameCount = self.hiddenFrameCount
            record.lastHiddenReason = self.lastHiddenReason
        }
        let url = MobileSegmentScreencastPaths.url(
            root: self.rootURL,
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )
        do {
            try MobileSegmentScreencastJSONStore.write(record, to: url)
            self.reportedHiddenFrameCount = self.hiddenFrameCount
        } catch {
            screencastSessionLog.error("screen state write failed: \(DiagnosticErrorCode.describe(error), privacy: .public)")
        }
    }

    /// Says why the broadcast stopped where the owner's diagnostics export and the system log can show it.
    /// The diagnostic files are the reconcile handshake and never reach either. Runs after that
    /// handshake is written, so the event store's prune never delays the owner's state.
    private func recordStop(_ diagnostic: MobileSegmentScreencastDiagnostic) {
        screencastSessionLog.error(
            "screencast stopped: reason=\(diagnostic.reason.rawValue, privacy: .public) message=\(diagnostic.message, privacy: .public) accepted_frames=\(diagnostic.acceptedFrameCount, privacy: .public) dropped_frames=\(diagnostic.droppedFrameCount, privacy: .public)"
        )
        do {
            try JournalEventStore(rootURL: JournalEventStore.directory(inAppGroupRoot: self.rootURL)).recordDiagnostic(
                segmentID: diagnostic.segmentID,
                source: .screencast,
                reason: diagnostic.reason.rawValue,
                captureAt: diagnostic.startedAt,
                now: diagnostic.createdAt,
                detail: JournalEventDetail(
                    message: diagnostic.message,
                    acceptedFrames: diagnostic.acceptedFrameCount,
                    droppedFrames: diagnostic.droppedFrameCount
                )
            )
        } catch {
            screencastSessionLog.error("screencast stop not recorded: \(String(describing: error), privacy: .public)")
        }
    }

    private func failWithDiagnostic(
        reason: MobileSegmentScreencastDiagnosticReason,
        message: String,
        sessionID: UUID,
        segmentID: UUID?,
        revision: Int64?,
        now: Date
    ) {
        self.shouldDropSamples = true
        self.isBroadcastActive = false
        let diagnostic = MobileSegmentScreencastDiagnostic(
            sessionID: sessionID,
            segmentID: segmentID,
            handoffRevision: revision,
            reason: reason,
            message: message,
            startedAt: self.currentHandoff?.startedAt ?? now,
            endedAt: now,
            acceptedFrameCount: self.writer.acceptedFrameCount,
            droppedFrameCount: self.writer.droppedFrameCount,
            createdAt: now
        )
        if let segmentID {
            let segDir = MobileSegmentScreencastPaths.url(
                root: self.rootURL,
                relativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID)
            )
            let segDiagURL = MobileSegmentScreencastPaths.screenDiagnosticURL(inSegmentDirectory: segDir)
            try? MobileSegmentScreencastJSONStore.write(diagnostic, to: segDiagURL)
        }
        let runtimeDiagnosticURL = MobileSegmentScreencastPaths.url(
            root: self.rootURL,
            relativePath: MobileSegmentScreencastPaths.runtimeDiagnosticRelativePath(sessionID: sessionID)
        )
        try? MobileSegmentScreencastJSONStore.write(diagnostic, to: runtimeDiagnosticURL)
        self.writeRuntime(state: .failed, sessionID: sessionID, segmentID: segmentID, revision: revision, now: now)
        self.postChangedHook()
        self.recordStop(diagnostic)

        if MobileSegmentScreencastStopPolicy.shouldErrorExit(for: reason) {
            let error = MobileSegmentScreencastStopPolicy.stopError(for: reason)
            self.finishWithErrorHook(error)
        }
    }
}
