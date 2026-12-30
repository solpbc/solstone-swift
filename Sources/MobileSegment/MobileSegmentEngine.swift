// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

private let mobileSegmentEngineLog = Logger(subsystem: "app.solstone.swift", category: "mobile-segment-engine")

@MainActor
@Observable
final class MobileSegmentEngine {
    enum EngineState: Equatable, Sendable {
        case idle
        case open(segmentID: UUID, sources: Set<MobileSegmentSource>, startedAt: Date)
        case finalizing(
            segmentID: UUID,
            activeSegmentID: UUID?,
            activeSources: Set<MobileSegmentSource>,
            activeStartedAt: Date?,
            pendingNextSourceSet: Set<MobileSegmentSource>?
        )
    }

    var state: EngineState = .idle {
        didSet {
            if case .finalizing = self.state { return }
            let waiting = self.finishedSegmentWaiters
            self.finishedSegmentWaiters = []
            for waiter in waiting { waiter.resume() }
        }
    }

    @ObservationIgnored private let segmentUploader: MobileSegmentUploader
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var locationLivenessTask: Task<Void, Never>?
    @ObservationIgnored private var sourceSetVersion = 0
    @ObservationIgnored private var audioMode: ObserverMode?
    @ObservationIgnored private var audioSegmentStartedAt: Date?
    @ObservationIgnored private var locationBuffer: LocationBuffer?
    @ObservationIgnored private var pendingBoundaryAt: Date?
    @ObservationIgnored private var pendingLocationStart: LocationStart?
    @ObservationIgnored private var pendingAudioStartContinuations: [CheckedContinuation<Void, any Error>] = []
    @ObservationIgnored private var finishedSegmentWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var screencastSessionID: UUID?
    @ObservationIgnored private var screencastScheduleAnchorMs: Int64 = 0
    @ObservationIgnored private var screencastSchedulePeriodSeconds: Int = 300
    @ObservationIgnored var rotateAudio: (@MainActor @Sendable (URL, UUID) async throws -> ObserverRecordedChunk?)?
    @ObservationIgnored var onAudioRotationFailureSettled: (@MainActor () -> Void)?
    /// A location start that was accepted while another segment finished could not be given one.
    @ObservationIgnored var onLocationStartFailed: (@MainActor () -> Void)?
    @ObservationIgnored var screencastRolloverHandler: (@MainActor @Sendable (MobileSegmentScreencastHandoffRecord) -> Bool)?

    var heldScreencastAdoptionSkipSegmentID: UUID? {
        guard self.currentSources.contains(.screencast),
              let sessionID = self.screencastSessionID else { return nil }
        let nowMs = MobileSegmentScreencastIdentity.nowMs(from: self.clock.now())
        let k = MobileSegmentScreencastIdentity.windowIndex(
            nowMs: nowMs,
            scheduleAnchorMs: self.screencastScheduleAnchorMs,
            schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
        )
        return MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: self.screencastScheduleAnchorMs,
            windowIndex: k,
            schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
        )
    }

    init(
        uploader: MobileSegmentUploader,
        clock: any ObserverClock = SystemObserverClock()
    ) {
        self.segmentUploader = uploader
        self.clock = clock
        uploader.heldScreencastAdoptionSkipSegmentID = { [weak self] in
            self?.heldScreencastAdoptionSkipSegmentID
        }
    }

    func resumeFromDisk() async {
        await self.segmentUploader.resumeFromDisk()
    }

    /// An extension can have recorded for several windows before our first wake.
    /// Join its existing screen-only segment without resetting its clock or manifest.
    func joinScreencast(_ runtime: MobileSegmentScreencastRuntimeRecord) async throws -> MobileSegmentScreencastHandoffRecord {
        if case .idle = self.state, let anchor = runtime.scheduleAnchorMs, let id = runtime.currentSegmentID {
            let index = MobileSegmentScreencastIdentity.windowIndex(
                nowMs: MobileSegmentScreencastIdentity.nowMs(from: self.clock.now()), scheduleAnchorMs: anchor
            )
            if id == MobileSegmentScreencastIdentity.segmentID(sessionID: runtime.sessionID, scheduleAnchorMs: anchor, windowIndex: index) {
                let start = MobileSegmentScreencastIdentity.windowStart(scheduleAnchorMs: anchor, windowIndex: index)
                try self.segmentUploader.adoptActiveSegment(
                    segmentID: id, sources: [.screencast], startedAt: start, sourceSetVersion: self.sourceSetVersion + 1
                )
                self.sourceSetVersion += 1
                self.screencastSessionID = runtime.sessionID
                self.screencastScheduleAnchorMs = anchor
                self.activateSegment(segmentID: id, sources: [.screencast], startedAt: start, startTimer: true)
                return self.screencastHandoff(segmentID: id, sources: [.screencast], startedAt: start)
            }
        }
        return try await self.startScreencast(at: runtime.startedAt, sessionID: runtime.sessionID)
    }

    func startScreencast(at startedAt: Date, sessionID: UUID? = nil) async throws -> MobileSegmentScreencastHandoffRecord {
        if case .open(let segmentID, let sources, let segmentStartedAt) = self.state,
           sources.contains(.screencast) {
            return self.screencastHandoff(segmentID: segmentID, sources: sources, startedAt: segmentStartedAt)
        }
        let actualSessionID = sessionID ?? self.screencastSessionID ?? UUID()
        self.screencastSessionID = actualSessionID
        let clockNow = self.clock.now()
        let nowMs = MobileSegmentScreencastIdentity.nowMs(from: clockNow)
        let candidateAnchorMs = max(nowMs, self.screencastScheduleAnchorMs + 1)
        self.screencastSchedulePeriodSeconds = 300
        let window0Start = MobileSegmentScreencastIdentity.windowStart(
            scheduleAnchorMs: candidateAnchorMs,
            windowIndex: 0,
            schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
        )

        switch self.state {
        case .idle:
            let candidateID = MobileSegmentScreencastIdentity.segmentID(
                sessionID: actualSessionID,
                scheduleAnchorMs: candidateAnchorMs,
                windowIndex: 0,
                schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
            )
            let segmentID = try self.openSegment(
                segmentID: candidateID,
                sources: [.screencast],
                startedAt: window0Start
            )
            self.screencastScheduleAnchorMs = candidateAnchorMs
            return self.screencastHandoff(segmentID: segmentID, sources: [.screencast], startedAt: window0Start)
        case .open(_, let sources, _):
            let nextSources = sources.union([.screencast])
            try await self.boundary(to: nextSources, at: clockNow)
            guard case .open(let activeSegmentID, let activeSources, let activeStartedAt) = self.state,
                  activeSources.contains(.screencast) else {
                throw MobileSegmentEngineError.noActiveSegment
            }
            return self.screencastHandoff(segmentID: activeSegmentID, sources: activeSources, startedAt: activeStartedAt)
        case .finalizing(_, let activeSegmentID, let activeSources, let activeStartedAt, let pendingSources):
            let desiredSources = (pendingSources ?? activeSources).union([.screencast])
            self.coalesceFinalizingSources(desiredSources, at: clockNow)
            if activeSources.contains(.screencast),
               let activeSegmentID,
               let activeStartedAt {
                return self.screencastHandoff(segmentID: activeSegmentID, sources: activeSources, startedAt: activeStartedAt)
            }
            throw MobileSegmentEngineError.noActiveSegment
        }
    }

    func currentScreencastHandoff() -> MobileSegmentScreencastHandoffRecord? {
        guard self.currentSources.contains(.screencast),
              let segmentID = self.currentSegmentID,
              let startedAt = self.currentStartedAt else { return nil }
        return self.screencastHandoff(segmentID: segmentID, sources: self.currentSources, startedAt: startedAt)
    }

    func stopScreencast(at endedAt: Date) async throws {
        if case .finalizing(_, _, let activeSources, _, let pendingSources) = self.state {
            self.coalesceFinalizingSources((pendingSources ?? activeSources).subtracting([.screencast]), at: endedAt)
            return
        }
        guard case .open(_, let sources, _) = self.state,
              sources.contains(.screencast) else { return }
        try await self.boundary(to: sources.subtracting([.screencast]), at: endedAt)
    }

    func startAudio(mode: ObserverMode) async throws -> URL {
        let previousMode = self.audioMode
        self.audioMode = mode
        let now = self.clock.now()
        do {
            switch self.state {
            case .idle:
                let segmentID = try self.openSegment(sources: [.audio], startedAt: now)
                self.audioSegmentStartedAt = now
                return self.segmentUploader.activeAudioURL(segmentID: segmentID)
            case .open(_, let sources, _):
                if sources.contains(.audio), let segmentID = self.currentSegmentID {
                    return self.segmentUploader.activeAudioURL(segmentID: segmentID)
                }
                try await self.boundary(to: sources.union([.audio]), at: now)
                let url = try self.currentAudioURL()
                self.audioSegmentStartedAt = now
                return url
            case .finalizing(_, let activeSegmentID, let activeSources, _, let pendingSources):
                let desiredSources = (pendingSources ?? activeSources).union([.audio])
                self.coalesceFinalizingSources(desiredSources, at: now)
                if activeSources.contains(.audio), let activeSegmentID {
                    self.audioSegmentStartedAt = self.audioSegmentStartedAt ?? now
                    return self.segmentUploader.activeAudioURL(segmentID: activeSegmentID)
                }
                try await withCheckedThrowingContinuation { continuation in
                    self.pendingAudioStartContinuations.append(continuation)
                }
                // The segment can have changed once more since that answer.
                return try self.currentAudioURL()
            }
        } catch {
            if !self.currentSources.contains(.audio) {
                self.audioMode = previousMode
                self.audioSegmentStartedAt = nil
            }
            throw error
        }
    }

    func stopAudio(finalized: ObserverRecordedChunk?, minimumDuration: TimeInterval = 0.1) async {
        if case .finalizing(_, let activeSegmentID, let activeSources, _, let pendingSources) = self.state {
            let now = self.clock.now()
            if activeSources.contains(.audio),
               let activeSegmentID,
               let mode = self.audioMode,
               let startedAt = self.audioSegmentStartedAt {
                do {
                    try self.segmentUploader.recordAudioFinalized(
                        segmentID: activeSegmentID,
                        finalized: finalized ?? self.emptyClip(for: activeSegmentID),
                        startedAt: startedAt,
                        endedAt: now,
                        mode: mode,
                        minimumDuration: minimumDuration
                    )
                } catch {
                    mobileSegmentEngineLog.error("audio stop resolution failed: \(String(describing: error), privacy: .public)")
                    try? self.segmentUploader.recordAudioFinalizeFailed(
                        segmentID: activeSegmentID,
                        startedAt: startedAt,
                        endedAt: now,
                        mode: mode,
                        reason: String(describing: error)
                    )
                }
            }
            self.audioMode = nil
            self.audioSegmentStartedAt = nil
            self.failPendingAudioStarts(MobileSegmentEngineError.noActiveSegment)
            self.coalesceFinalizingSources((pendingSources ?? activeSources).subtracting([.audio]), at: now)
            // Its sound is over in the segment being opened, so a start that follows must find that one closed.
            if activeSources.contains(.audio) { await self.finishSegment() }
            return
        }

        guard let segmentID = self.currentSegmentID,
              let mode = self.audioMode,
              let startedAt = self.audioSegmentStartedAt
        else {
            self.audioMode = nil
            self.audioSegmentStartedAt = nil
            self.failPendingAudioStarts(MobileSegmentEngineError.noActiveSegment)
            return
        }

        let now = self.clock.now()
        do {
            try self.segmentUploader.recordAudioFinalized(
                segmentID: segmentID,
                finalized: finalized ?? self.emptyClip(for: segmentID),
                startedAt: startedAt,
                endedAt: now,
                mode: mode,
                minimumDuration: minimumDuration
            )
        } catch {
            mobileSegmentEngineLog.error("audio stop resolution failed: \(String(describing: error), privacy: .public)")
            try? self.segmentUploader.recordAudioFinalizeFailed(
                segmentID: segmentID,
                startedAt: startedAt,
                endedAt: now,
                mode: mode,
                reason: String(describing: error)
            )
        }

        self.audioMode = nil
        self.audioSegmentStartedAt = nil
        self.failPendingAudioStarts(MobileSegmentEngineError.noActiveSegment)
        let remainingSources = self.currentSources.subtracting([.audio])
        if case .open = self.state {
            if remainingSources.isEmpty {
                self.beginFinalizingLastSource(segmentID: segmentID)
                await self.segmentUploader.finalizeActiveSegment(segmentID: segmentID, endedAt: now)
                self.settleFinalized(segmentID: segmentID, endedAt: now)
            } else {
                do {
                    try await self.boundary(to: remainingSources, at: now)
                } catch {
                    self.lastError(error)
                }
            }
        }
    }

    /// Returns once no segment is being closed.
    func finishSegment() async {
        while case .finalizing = self.state {
            await withCheckedContinuation { self.finishedSegmentWaiters.append($0) }
        }
    }

    func startLocation(tier: LocationTier, accuracy: LocationAccuracy, startedAt: Date? = nil) async throws {
        let startedAt = startedAt ?? self.clock.now()
        self.pendingLocationStart = LocationStart(tier: tier, accuracy: accuracy, startedAt: startedAt)
        do {
            switch self.state {
            case .idle:
                let segmentID = try self.openSegment(sources: [.location], startedAt: startedAt)
                self.locationBuffer = LocationBuffer(tier: tier, accuracy: accuracy, startedAt: startedAt)
                self.pendingLocationStart = nil
                self.syncLocationLiveState(now: startedAt)
                _ = segmentID
            case .open(let segmentID, let sources, _):
                if sources.contains(.location) {
                    if let buffer = self.locationBuffer {
                        self.locationBuffer = LocationBuffer(
                            tier: tier,
                            accuracy: accuracy,
                            startedAt: buffer.startedAt,
                            fixes: buffer.fixes,
                            visits: buffer.visits,
                            gap: buffer.gap
                        )
                    } else {
                        self.locationBuffer = LocationBuffer(tier: tier, accuracy: accuracy, startedAt: startedAt)
                    }
                    self.pendingLocationStart = nil
                    self.syncLocationLiveState(now: startedAt)
                    return
                }
                try await self.boundary(to: sources.union([.location]), at: startedAt)
                guard case .open(_, let activeSources, _) = self.state, activeSources.contains(.location) else {
                    throw MobileSegmentEngineError.noActiveSegment
                }
                self.locationBuffer = LocationBuffer(tier: tier, accuracy: accuracy, startedAt: startedAt)
                self.pendingLocationStart = nil
                self.syncLocationLiveState(now: startedAt)
                _ = segmentID
            case .finalizing(_, _, let activeSources, _, let pendingSources):
                let desiredSources = (pendingSources ?? activeSources).union([.location])
                self.coalesceFinalizingSources(desiredSources, at: startedAt)
                if let buffer = self.locationBuffer {
                    self.locationBuffer = LocationBuffer(
                        tier: tier,
                        accuracy: accuracy,
                        startedAt: buffer.startedAt,
                        fixes: buffer.fixes,
                        visits: buffer.visits,
                        gap: buffer.gap
                    )
                } else {
                    self.locationBuffer = LocationBuffer(tier: tier, accuracy: accuracy, startedAt: startedAt)
                }
                if activeSources.contains(.location) {
                    self.pendingLocationStart = nil
                    self.syncLocationLiveState(now: startedAt)
                }
            }
        } catch {
            if !self.currentSources.contains(.location) {
                self.pendingLocationStart = nil
                self.locationBuffer = nil
            }
            throw error
        }
    }

    func updateLocation(tier: LocationTier, accuracy: LocationAccuracy) {
        if let buffer = self.locationBuffer {
            self.locationBuffer = LocationBuffer(
                tier: tier,
                accuracy: accuracy,
                startedAt: buffer.startedAt,
                fixes: buffer.fixes,
                visits: buffer.visits,
                gap: buffer.gap
            )
            self.syncLocationLiveState(now: self.clock.now())
        }
    }

    func stopLocation(at endedAt: Date? = nil) async {
        let endedAt = endedAt ?? self.clock.now()
        if case .finalizing(let segmentID, let activeSegmentID, let activeSources, let activeStartedAt, let pendingSources) = self.state {
            if activeSources.contains(.location), let activeSegmentID {
                let buffer = self.locationBuffer
                do {
                    try self.finalizeLocationIfNeeded(segmentID: activeSegmentID, endedAt: endedAt, buffer: buffer)
                } catch {
                    mobileSegmentEngineLog.error("location stop resolution failed: \(String(describing: error), privacy: .public)")
                }
            }
            self.locationBuffer = nil
            self.pendingLocationStart = nil
            self.syncLocationLivenessTask()
            self.coalesceFinalizingSources((pendingSources ?? activeSources).subtracting([.location]), at: endedAt)
            _ = segmentID
            _ = activeStartedAt
            return
        }

        guard case .open(let segmentID, let sources, _) = self.state,
              sources.contains(.location) else {
            self.locationBuffer = nil
            self.pendingLocationStart = nil
            self.syncLocationLivenessTask()
            return
        }

        let remainingSources = sources.subtracting([.location])
        if remainingSources.isEmpty {
            let buffer = self.locationBuffer
            self.locationBuffer = nil
            self.pendingLocationStart = nil
            self.beginFinalizingLastSource(segmentID: segmentID)
            self.syncLocationLivenessTask()
            do {
                try self.finalizeLocationIfNeeded(segmentID: segmentID, endedAt: endedAt, buffer: buffer)
            } catch {
                mobileSegmentEngineLog.error("location stop resolution failed: \(String(describing: error), privacy: .public)")
            }
            await self.segmentUploader.finalizeActiveSegment(segmentID: segmentID, endedAt: endedAt)
            self.settleFinalized(segmentID: segmentID, endedAt: endedAt)
        } else {
            do {
                try await self.boundary(to: remainingSources, at: endedAt)
            } catch {
                self.lastError(error)
            }
        }
    }

    func recordLocationFix(_ fix: LocationFix) {
        guard var buffer = self.locationBuffer else { return }
        buffer.fixes.append(fix)
        self.locationBuffer = buffer
        let now = self.clock.now()
        self.appendLocationLiveFix(fix, now: now)
    }

    func recordLocationVisit(_ visit: LocationVisit) {
        guard var buffer = self.locationBuffer else { return }
        buffer.visits.append(visit)
        self.locationBuffer = buffer
        let now = self.clock.now()
        self.appendLocationLiveVisit(visit, now: now)
    }

    func recordLocationGap() {
        guard var buffer = self.locationBuffer else { return }
        buffer.gap = true
        self.locationBuffer = buffer
        self.syncLocationLiveState(now: self.clock.now())
    }

    var currentSegmentID: UUID? {
        switch self.state {
        case .idle:
            nil
        case .open(let segmentID, _, _):
            segmentID
        case .finalizing(_, let activeSegmentID, _, _, _):
            activeSegmentID
        }
    }

    var currentSources: Set<MobileSegmentSource> {
        switch self.state {
        case .idle:
            []
        case .open(_, let sources, _):
            sources
        case .finalizing(_, _, let activeSources, _, let pendingSources):
            pendingSources ?? activeSources
        }
    }

    var currentStartedAt: Date? {
        switch self.state {
        case .idle:
            nil
        case .open(_, _, let startedAt):
            startedAt
        case .finalizing(_, _, _, let activeStartedAt, _):
            activeStartedAt
        }
    }

    private struct LocationLiveTarget {
        let segmentID: UUID
        let startedAt: Date
    }

    private var locationLiveTarget: LocationLiveTarget? {
        switch self.state {
        case .idle:
            return nil
        case .open(let segmentID, let sources, let startedAt):
            return sources.contains(.location) ? LocationLiveTarget(segmentID: segmentID, startedAt: startedAt) : nil
        case .finalizing(_, let activeSegmentID, let activeSources, let activeStartedAt, _):
            guard activeSources.contains(.location),
                  let activeSegmentID,
                  let activeStartedAt else { return nil }
            return LocationLiveTarget(segmentID: activeSegmentID, startedAt: activeStartedAt)
        }
    }

    private struct LocationBuffer {
        let tier: LocationTier
        let accuracy: LocationAccuracy
        let startedAt: Date
        var fixes: [LocationFix] = []
        var visits: [LocationVisit] = []
        var gap: Bool = false
    }

    private struct LocationStart {
        let tier: LocationTier
        let accuracy: LocationAccuracy
        let startedAt: Date
    }

    func openSegment(segmentID: UUID? = nil, sources: Set<MobileSegmentSource>, startedAt: Date) throws -> UUID {
        let segmentID = try self.createSegment(segmentID: segmentID, sources: sources, startedAt: startedAt)
        self.activateSegment(segmentID: segmentID, sources: sources, startedAt: startedAt, startTimer: true)
        return segmentID
    }

    func createSegment(
        segmentID: UUID? = nil,
        sources: Set<MobileSegmentSource>,
        startedAt: Date
    ) throws -> UUID {
        let actualSegmentID: UUID
        if let segmentID {
            actualSegmentID = segmentID
        } else if sources.contains(.screencast), let derived = self.screencastSegmentID(at: startedAt) {
            actualSegmentID = derived
        } else {
            actualSegmentID = UUID()
        }
        let targetVersion = self.sourceSetVersion + 1
        let openedID = try self.segmentUploader.openSegment(
            segmentID: actualSegmentID,
            sources: sources,
            startedAt: startedAt,
            sourceSetVersion: targetVersion
        )
        self.sourceSetVersion = targetVersion
        return openedID
    }

    func activateSegment(
        segmentID: UUID,
        sources: Set<MobileSegmentSource>,
        startedAt: Date,
        startTimer shouldStartTimer: Bool,
        preservePendingAudio: Bool = false,
        preservePendingLocation: Bool = false
    ) {
        self.state = .open(segmentID: segmentID, sources: sources, startedAt: startedAt)
        if sources.contains(.audio) {
            self.audioSegmentStartedAt = self.audioSegmentStartedAt ?? startedAt
            self.resolvePendingAudioStarts()
        } else if !preservePendingAudio {
            self.failPendingAudioStarts(MobileSegmentEngineError.noActiveSegment)
        }
        if sources.contains(.location), self.locationBuffer == nil, let pendingLocationStart {
            self.locationBuffer = LocationBuffer(
                tier: pendingLocationStart.tier,
                accuracy: pendingLocationStart.accuracy,
                startedAt: pendingLocationStart.startedAt
            )
        }
        if !sources.contains(.location), !preservePendingLocation {
            self.locationBuffer = nil
            self.pendingLocationStart = nil
        }
        if shouldStartTimer {
            self.startTimer()
        }
        if sources.contains(.location) {
            self.syncLocationLiveState(now: self.clock.now())
        } else {
            self.syncLocationLivenessTask()
        }
    }

    func boundary(to nextSources: Set<MobileSegmentSource>, at now: Date) async throws {
        if case .finalizing = self.state {
            self.coalesceFinalizingSources(nextSources, at: now)
            return
        }
        guard case .open(let segmentID, let oldSources, let oldStartedAt) = self.state else { return }
        try await self.performBoundary(
            segmentID: segmentID,
            oldSources: oldSources,
            oldStartedAt: oldStartedAt,
            nextSources: nextSources,
            at: now,
            applyPendingFollowUp: true
        )
    }

    func rollStableSegment(segmentID: UUID, sources: Set<MobileSegmentSource>, at now: Date) async throws {
        guard case .open(_, _, let oldStartedAt) = self.state else { return }
        try await self.performBoundary(
            segmentID: segmentID,
            oldSources: sources,
            oldStartedAt: oldStartedAt,
            nextSources: sources,
            at: now,
            applyPendingFollowUp: true
        )
    }

    func finishCurrentAndMaybeOpenNext(nextSources: Set<MobileSegmentSource>, at now: Date) async {
        if case .finalizing = self.state {
            self.coalesceFinalizingSources(nextSources, at: now)
            return
        }
        guard case .open(let segmentID, let oldSources, let oldStartedAt) = self.state else { return }
        do {
            try await self.performBoundary(
                segmentID: segmentID,
                oldSources: oldSources,
                oldStartedAt: oldStartedAt,
                nextSources: nextSources,
                at: now,
                applyPendingFollowUp: true
            )
        } catch {
            self.lastError(error)
        }
    }

    func performBoundary(
        segmentID: UUID,
        oldSources: Set<MobileSegmentSource>,
        oldStartedAt: Date,
        nextSources: Set<MobileSegmentSource>,
        at now: Date,
        applyPendingFollowUp: Bool
    ) async throws {
        self.cancelTimer()
        self.pendingBoundaryAt = nil

        let oldAudioStartedAt = self.audioSegmentStartedAt
        let oldAudioMode = self.audioMode
        let oldLocationBuffer = oldSources.contains(.location) ? self.locationBuffer : nil
        let previousAnchorMs = self.screencastScheduleAnchorMs
        let previousSourceSetVersion = self.sourceSetVersion

        let isReAnchor = oldSources.contains(.screencast) && nextSources.contains(.screencast) && oldSources != nextSources

        var candidateSegmentIDToRemoveOnRollback: UUID?
        var needsAudioRotationFailureSettle = false
        defer {
            if needsAudioRotationFailureSettle {
                self.onAudioRotationFailureSettled?()
            }
        }

        do {
            let nextSegmentID: UUID?
            let nextStartedAt: Date?

            if nextSources.isEmpty {
                nextSegmentID = nil
                nextStartedAt = nil
                self.state = .finalizing(
                    segmentID: segmentID,
                    activeSegmentID: nil,
                    activeSources: [],
                    activeStartedAt: nil,
                    pendingNextSourceSet: nil
                )
            } else if isReAnchor {
                let nowMs = MobileSegmentScreencastIdentity.nowMs(from: now)
                let candidateAnchorMs = max(nowMs, previousAnchorMs + 1)
                let sessionID = self.screencastSessionID ?? UUID()
                self.screencastSessionID = sessionID
                let candidateID = MobileSegmentScreencastIdentity.segmentID(
                    sessionID: sessionID,
                    scheduleAnchorMs: candidateAnchorMs,
                    windowIndex: 0,
                    schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
                )
                let window0Start = MobileSegmentScreencastIdentity.windowStart(
                    scheduleAnchorMs: candidateAnchorMs,
                    windowIndex: 0,
                    schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
                )
                let candidateVersion = previousSourceSetVersion + 1

                _ = try self.segmentUploader.openSegment(
                    segmentID: candidateID,
                    sources: nextSources,
                    startedAt: window0Start,
                    sourceSetVersion: candidateVersion
                )
                candidateSegmentIDToRemoveOnRollback = candidateID
                nextSegmentID = candidateID
                nextStartedAt = window0Start

                self.state = .finalizing(
                    segmentID: segmentID,
                    activeSegmentID: candidateID,
                    activeSources: nextSources,
                    activeStartedAt: window0Start,
                    pendingNextSourceSet: nil
                )

                self.screencastScheduleAnchorMs = candidateAnchorMs
                self.sourceSetVersion = candidateVersion

                let handoff = MobileSegmentScreencastHandoffRecord(
                    revision: Int64(candidateVersion),
                    eventID: UUID(),
                    sessionID: sessionID,
                    segmentID: candidateID,
                    sourceSetVersion: candidateVersion,
                    sourceSet: self.sortedSources(nextSources),
                    startedAt: window0Start,
                    segmentDirectoryRelativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: candidateID),
                    screenPartRelativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: candidateID),
                    screenFinalRelativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: candidateID),
                    desiredState: .writing,
                    scheduleAnchorMs: candidateAnchorMs,
                    schedulePeriodSeconds: self.screencastSchedulePeriodSeconds,
                    lastHostUpdateAt: self.clock.now()
                )

                let published = self.screencastRolloverHandler?(handoff) ?? true
                guard published else {
                    throw MobileSegmentEngineError.handoffPublishFailed
                }
            } else if nextSources.contains(.screencast) && !oldSources.contains(.screencast) {
                let nowMs = MobileSegmentScreencastIdentity.nowMs(from: now)
                let candidateAnchorMs = max(nowMs, previousAnchorMs + 1)
                let sessionID = self.screencastSessionID ?? UUID()
                self.screencastSessionID = sessionID
                let candidateID = MobileSegmentScreencastIdentity.segmentID(
                    sessionID: sessionID,
                    scheduleAnchorMs: candidateAnchorMs,
                    windowIndex: 0,
                    schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
                )
                let window0Start = MobileSegmentScreencastIdentity.windowStart(
                    scheduleAnchorMs: candidateAnchorMs,
                    windowIndex: 0,
                    schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
                )
                let candidateVersion = previousSourceSetVersion + 1

                _ = try self.segmentUploader.openSegment(
                    segmentID: candidateID,
                    sources: nextSources,
                    startedAt: window0Start,
                    sourceSetVersion: candidateVersion
                )
                candidateSegmentIDToRemoveOnRollback = candidateID
                nextSegmentID = candidateID
                nextStartedAt = window0Start

                self.state = .finalizing(
                    segmentID: segmentID,
                    activeSegmentID: candidateID,
                    activeSources: nextSources,
                    activeStartedAt: window0Start,
                    pendingNextSourceSet: nil
                )

                self.screencastScheduleAnchorMs = candidateAnchorMs
                self.sourceSetVersion = candidateVersion
            } else {
                let newID = try self.createSegment(sources: nextSources, startedAt: now)
                candidateSegmentIDToRemoveOnRollback = newID
                nextSegmentID = newID
                nextStartedAt = now
                self.state = .finalizing(
                    segmentID: segmentID,
                    activeSegmentID: newID,
                    activeSources: nextSources,
                    activeStartedAt: now,
                    pendingNextSourceSet: nil
                )
            }

            if nextSources.contains(.audio) {
                self.audioSegmentStartedAt = now
            } else if !oldSources.contains(.audio) {
                self.audioSegmentStartedAt = nil
                self.audioMode = nil
            }

            if nextSources.contains(.location) {
                if oldSources.contains(.location), let oldLocationBuffer {
                    self.locationBuffer = LocationBuffer(tier: oldLocationBuffer.tier, accuracy: oldLocationBuffer.accuracy, startedAt: now)
                    self.pendingLocationStart = nil
                } else if self.locationBuffer == nil, let pendingLocationStart {
                    self.locationBuffer = LocationBuffer(
                        tier: pendingLocationStart.tier,
                        accuracy: pendingLocationStart.accuracy,
                        startedAt: pendingLocationStart.startedAt
                    )
                    self.pendingLocationStart = nil
                }
            } else if oldSources.contains(.location) {
                self.locationBuffer = nil
            }

            if nextSources.contains(.location) {
                self.syncLocationLiveState(now: now)
            } else {
                self.syncLocationLivenessTask()
            }

            var activeNextSegmentID: UUID? = nextSegmentID
            var activeNextStartedAt: Date? = nextStartedAt
            var activeNextSources = nextSources

            if oldSources.contains(.audio), nextSources.contains(.audio), let nextSegmentID {
                do {
                    let nextAudioURL = self.segmentUploader.activeAudioURL(segmentID: nextSegmentID)
                    let finalized = try await self.rotateAudio?(nextAudioURL, nextSegmentID)
                    if let mode = oldAudioMode, let startedAt = oldAudioStartedAt {
                        self.recordRotatedAudio(
                            finalized, segmentID: segmentID, startedAt: startedAt, endedAt: now, mode: mode
                        )
                    }
                } catch {
                    needsAudioRotationFailureSettle = true
                    let priorChunk = (error as? PhoneAudioRotationHandoffFailure)?.priorChunk ?? self.emptyClip(for: segmentID)

                    if let priorChunk, let mode = oldAudioMode, let startedAt = oldAudioStartedAt {
                        try? self.segmentUploader.recordAudioFinalized(
                            segmentID: segmentID,
                            finalized: priorChunk,
                            startedAt: startedAt,
                            endedAt: now,
                            mode: mode,
                            minimumDuration: 0.1
                        )
                    } else if let mode = oldAudioMode, let startedAt = oldAudioStartedAt {
                        try? self.segmentUploader.recordAudioFinalizeFailed(
                            segmentID: segmentID,
                            startedAt: startedAt,
                            endedAt: now,
                            mode: mode,
                            reason: String(describing: error)
                        )
                    }

                    self.audioMode = nil
                    self.audioSegmentStartedAt = nil
                    activeNextSources.remove(.audio)
                    candidateSegmentIDToRemoveOnRollback = nil

                    // Only discard a candidate proven to contain no audio or
                    // writer receipt. Failed or ambiguous media stays recoverable.
                    let store = self.segmentUploader.storeForTransferMigration
                    let candidateDir = store.segmentDirectoryURL(.active, segmentID: nextSegmentID)
                    let emptyClip = self.emptyClip(for: nextSegmentID)
                    let hasAudioEvidence = emptyClip == nil
                    if let mode = oldAudioMode, let nextStartedAt {
                        if let emptyClip {
                            try? self.segmentUploader.recordAudioFinalized(
                                segmentID: nextSegmentID, finalized: emptyClip,
                                startedAt: nextStartedAt, endedAt: now, mode: mode, minimumDuration: 0.1
                            )
                        } else {
                            try self.segmentUploader.recordAudioFinalizeFailed(
                                segmentID: nextSegmentID, startedAt: nextStartedAt,
                                endedAt: now, mode: mode, reason: "audio_finalize_failed"
                            )
                        }
                    }

                    // Whatever was asked for during the rotation still stands, without the sound that ended.
                    let pendingSources = self.finalizingPendingSources(for: segmentID)?.subtracting([.audio])
                    if activeNextSources.isEmpty {
                        if hasAudioEvidence {
                            if !PhoneAudioWriterLease.isHeld(nextSegmentID) {
                                _ = try store.move(segmentID: nextSegmentID, from: .active, to: .failed)
                            }
                        } else {
                            try store.remove(candidateDir)
                        }
                        candidateSegmentIDToRemoveOnRollback = nil
                        activeNextSegmentID = nil
                        activeNextStartedAt = nil
                        self.state = .finalizing(
                            segmentID: segmentID,
                            activeSegmentID: nil,
                            activeSources: [],
                            activeStartedAt: nil,
                            pendingNextSourceSet: pendingSources
                        )
                    } else {
                        self.state = .finalizing(
                            segmentID: segmentID,
                            activeSegmentID: nextSegmentID,
                            activeSources: activeNextSources,
                            activeStartedAt: nextStartedAt,
                            pendingNextSourceSet: pendingSources
                        )
                    }
                }
            }

            if oldSources.contains(.location) {
                do {
                    try self.finalizeLocationIfNeeded(segmentID: segmentID, endedAt: now, buffer: oldLocationBuffer)
                } catch {
                    // Sound may be recording into the next segment already, so there is no way back. What was saved of
                    // this location is settled as the segment closes, or at a later pass.
                    self.lastError(error)
                }
            }

            await self.segmentUploader.finalizeActiveSegment(segmentID: segmentID, endedAt: now)

            if let activeNextSegmentID, let activeNextStartedAt {
                let pendingNextSources = self.finalizingPendingSources(for: segmentID)
                let pendingAt = self.pendingBoundaryAt ?? now
                self.pendingBoundaryAt = nil
                if let pendingNextSources, pendingNextSources != activeNextSources {
                    self.activateSegment(
                        segmentID: activeNextSegmentID,
                        sources: activeNextSources,
                        startedAt: activeNextStartedAt,
                        startTimer: false,
                        preservePendingAudio: pendingNextSources.contains(.audio),
                        preservePendingLocation: true
                    )
                    if needsAudioRotationFailureSettle {
                        needsAudioRotationFailureSettle = false
                        self.onAudioRotationFailureSettled?()
                    }
                    do {
                        try await self.performBoundary(
                            segmentID: activeNextSegmentID,
                            oldSources: activeNextSources,
                            oldStartedAt: activeNextStartedAt,
                            nextSources: pendingNextSources,
                            at: pendingAt,
                            applyPendingFollowUp: false
                        )
                    } catch {
                        // It has put the segment opened here back and answered the starts. This boundary succeeded.
                        if pendingNextSources.contains(.location), !activeNextSources.contains(.location) {
                            self.onLocationStartFailed?()
                        }
                    }
                } else {
                    self.activateSegment(
                        segmentID: activeNextSegmentID,
                        sources: activeNextSources,
                        startedAt: activeNextStartedAt,
                        startTimer: true,
                        preservePendingAudio: false,
                        preservePendingLocation: true
                    )
                }
            } else {
                self.settleFinalized(segmentID: segmentID, endedAt: now)
            }
        } catch {
            self.lastError(error)
            self.screencastScheduleAnchorMs = previousAnchorMs
            self.sourceSetVersion = previousSourceSetVersion

            if let candidateID = candidateSegmentIDToRemoveOnRollback {
                try? self.segmentUploader.discardUnprovenRollbackCandidate(segmentID: candidateID, now: now)
            }

            let isStartDirection = !nextSources.isSubset(of: oldSources)
            if isStartDirection {
                self.activateSegment(
                    segmentID: segmentID,
                    sources: oldSources,
                    startedAt: oldStartedAt,
                    startTimer: true,
                    preservePendingAudio: false,
                    preservePendingLocation: false
                )
                throw error
            } else {
                if oldSources.contains(.location), !nextSources.contains(.location) {
                    if let oldLocationBuffer {
                        try? self.finalizeLocationIfNeeded(segmentID: segmentID, endedAt: now, buffer: oldLocationBuffer)
                    }
                    self.locationBuffer = nil
                    self.pendingLocationStart = nil
                }
                self.activateSegment(
                    segmentID: segmentID,
                    sources: nextSources,
                    startedAt: oldStartedAt,
                    startTimer: true,
                    preservePendingAudio: false,
                    preservePendingLocation: false
                )
            }
        }
    }

    func beginFinalizingLastSource(segmentID: UUID) {
        self.cancelTimer()
        self.pendingBoundaryAt = nil
        self.state = .finalizing(
            segmentID: segmentID,
            activeSegmentID: nil,
            activeSources: [],
            activeStartedAt: nil,
            pendingNextSourceSet: nil
        )
    }

    /// The only way out once a segment has finished and nothing replaced it: open whatever was asked for
    /// meanwhile, or go idle. Either way every waiting audio start gets its answer.
    func settleFinalized(segmentID: UUID, endedAt: Date) {
        // A screen start made meanwhile was refused, and its caller asks again with its own segment.
        let pendingSources = (self.finalizingPendingSources(for: segmentID) ?? []).subtracting([.screencast])
        let startedAt = self.pendingBoundaryAt ?? endedAt
        self.pendingBoundaryAt = nil
        var failure: any Error = MobileSegmentEngineError.noActiveSegment
        if !pendingSources.isEmpty {
            do {
                _ = try self.openSegment(sources: pendingSources, startedAt: startedAt)
                self.pendingLocationStart = nil
                return
            } catch {
                self.lastError(error)
                failure = error
            }
        }
        self.state = .idle
        self.locationBuffer = nil
        self.pendingLocationStart = nil
        self.screencastSessionID = nil
        self.failPendingAudioStarts(failure)
        self.cancelTimer()
        self.syncLocationLivenessTask()
        if pendingSources.contains(.location) {
            self.onLocationStartFailed?()
        }
    }

    /// Files the segment a good rotation just finished. The next one is already recording, so a failure here is
    /// kept with the finished segment and never ends the recording.
    func recordRotatedAudio(
        _ finalized: ObserverRecordedChunk?, segmentID: UUID, startedAt: Date, endedAt: Date, mode: ObserverMode
    ) {
        do {
            try self.segmentUploader.recordAudioFinalized(
                segmentID: segmentID,
                finalized: finalized ?? self.emptyClip(for: segmentID),
                startedAt: startedAt,
                endedAt: endedAt,
                mode: mode,
                minimumDuration: 0.1
            )
        } catch {
            self.lastError(error)
            try? self.segmentUploader.recordAudioFinalizeFailed(
                segmentID: segmentID,
                startedAt: startedAt,
                endedAt: endedAt,
                mode: mode,
                reason: String(describing: error)
            )
        }
    }

    /// A clip of no length for a segment the recorder never wrote into, so its missing sound isn't taken for a
    /// failure. Nil when the segment holds some, or when that can't be told.
    func emptyClip(for segmentID: UUID) -> ObserverRecordedChunk? {
        let store = self.segmentUploader.storeForTransferMigration
        let directory = store.segmentDirectoryURL(.active, segmentID: segmentID)
        let audioURL = store.audioURL(in: directory)
        guard !PhoneAudioWriterLease.isHeld(segmentID),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              !names.contains(audioURL.lastPathComponent),
              !names.contains(store.audioWriterReceiptURL(in: directory).lastPathComponent)
        else { return nil }
        return ObserverRecordedChunk(url: audioURL, duration: 0)
    }

    func coalesceFinalizingSources(_ sources: Set<MobileSegmentSource>, at now: Date) {
        guard case .finalizing(let segmentID, let activeSegmentID, let activeSources, let activeStartedAt, _) = self.state else { return }
        if self.pendingBoundaryAt == nil {
            self.pendingBoundaryAt = now
        }
        self.state = .finalizing(
            segmentID: segmentID,
            activeSegmentID: activeSegmentID,
            activeSources: activeSources,
            activeStartedAt: activeStartedAt,
            pendingNextSourceSet: sources
        )
    }

    func finalizingPendingSources(for segmentID: UUID) -> Set<MobileSegmentSource>? {
        guard case .finalizing(let currentSegmentID, _, _, _, let pendingNextSourceSet) = self.state,
              currentSegmentID == segmentID
        else { return nil }
        return pendingNextSourceSet
    }

    func currentAudioURL() throws -> URL {
        guard let segmentID = self.currentSegmentID else { throw MobileSegmentEngineError.noActiveSegment }
        return self.segmentUploader.activeAudioURL(segmentID: segmentID)
    }

    func resolvePendingAudioStarts() {
        let continuations = self.pendingAudioStartContinuations
        self.pendingAudioStartContinuations = []
        for continuation in continuations {
            continuation.resume()
        }
    }

    func failPendingAudioStarts(_ error: any Error) {
        let continuations = self.pendingAudioStartContinuations
        self.pendingAudioStartContinuations = []
        for continuation in continuations {
            continuation.resume(throwing: error)
        }
    }

    private func finalizeLocationIfNeeded(segmentID: UUID, endedAt: Date, buffer: LocationBuffer?) throws {
        guard let buffer else { return }
        let batch = LocationSegmentBatch(
            tier: buffer.tier,
            accuracy: buffer.accuracy,
            segmentStart: buffer.startedAt,
            coveredSeconds: max(0, Int(exactly: endedAt.timeIntervalSince(buffer.startedAt).rounded()) ?? 0),
            fixes: buffer.fixes,
            visits: buffer.visits,
            gap: buffer.gap
        )
        try self.segmentUploader.recordLocationFinalized(segmentID: segmentID, batch: batch, endedAt: endedAt, reason: nil)
    }

    func startTimer() {
        self.cancelTimer()
        self.timerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if self.currentSources.contains(.screencast) {
                    let now = self.clock.now()
                    let nowMs = MobileSegmentScreencastIdentity.nowMs(from: now)
                    let k = MobileSegmentScreencastIdentity.windowIndex(
                        nowMs: nowMs,
                        scheduleAnchorMs: self.screencastScheduleAnchorMs,
                        schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
                    )
                    let nextStart = MobileSegmentScreencastIdentity.windowStart(
                        scheduleAnchorMs: self.screencastScheduleAnchorMs,
                        windowIndex: k + 1,
                        schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
                    )
                    let sleepSeconds = max(0.001, nextStart.timeIntervalSince(now))
                    try await self.clock.sleep(for: .seconds(sleepSeconds))
                } else {
                    try await self.clock.sleep(for: .seconds(MobileSegmentDuration.rotationCeiling))
                }
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard case .open(let segmentID, let sources, _) = self.state else { return }
            let now = self.clock.now()
            do {
                try await self.rollStableSegment(segmentID: segmentID, sources: sources, at: now)
                if sources.contains(.screencast),
                   let handoff = self.currentScreencastHandoff() {
                    _ = self.screencastRolloverHandler?(handoff)
                }
            } catch {
                self.lastError(error)
            }
        }
    }

    func cancelTimer() {
        self.timerTask?.cancel()
        self.timerTask = nil
    }

    func syncLocationLiveState(now: Date) {
        guard let target = self.locationLiveTarget,
              let buffer = self.locationBuffer
        else {
            self.syncLocationLivenessTask()
            return
        }
        do {
            try self.segmentUploader.appendLocationLiveState(
                segmentID: target.segmentID,
                segmentStart: buffer.startedAt,
                tier: buffer.tier,
                accuracy: buffer.accuracy,
                gap: buffer.gap,
                recordedAt: now
            )
            try self.writeLocationLiveness(target: target, buffer: buffer, now: now)
        } catch {
            mobileSegmentEngineLog.error("location live state write failed segment=\(target.segmentID.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        self.syncLocationLivenessTask()
    }

    func appendLocationLiveFix(_ fix: LocationFix, now: Date) {
        guard let target = self.locationLiveTarget, self.locationBuffer != nil else {
            self.syncLocationLivenessTask()
            return
        }
        // Fixes arrive about once a second while moving. The liveness record is kept by its
        // own refresh, and recovery takes its end from the later of that and the last fix.
        do {
            try self.segmentUploader.appendLocationLiveFix(segmentID: target.segmentID, fix: fix)
        } catch {
            mobileSegmentEngineLog.error("location live fix write failed segment=\(target.segmentID.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        self.syncLocationLivenessTask()
    }

    func appendLocationLiveVisit(_ visit: LocationVisit, now: Date) {
        guard let target = self.locationLiveTarget,
              let buffer = self.locationBuffer
        else {
            self.syncLocationLivenessTask()
            return
        }
        do {
            try self.segmentUploader.appendLocationLiveVisit(segmentID: target.segmentID, visit: visit)
            try self.writeLocationLiveness(target: target, buffer: buffer, now: now)
        } catch {
            mobileSegmentEngineLog.error("location live visit write failed segment=\(target.segmentID.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        self.syncLocationLivenessTask()
    }

    func refreshLocationLiveness(now: Date) {
        guard let target = self.locationLiveTarget,
              let buffer = self.locationBuffer
        else {
            self.syncLocationLivenessTask()
            return
        }
        do {
            try self.writeLocationLiveness(target: target, buffer: buffer, now: now)
        } catch {
            mobileSegmentEngineLog.error("location liveness refresh failed segment=\(target.segmentID.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private func writeLocationLiveness(target: LocationLiveTarget, buffer: LocationBuffer, now: Date) throws {
        try self.segmentUploader.writeLocationLiveness(
            segmentID: target.segmentID,
            sourceSetVersion: self.sourceSetVersion,
            lastSeenAt: now,
            fixCount: buffer.fixes.count,
            visitCount: buffer.visits.count,
            gap: buffer.gap
        )
    }

    func syncLocationLivenessTask() {
        guard self.locationLiveTarget != nil, self.locationBuffer != nil else {
            self.cancelLocationLivenessTask()
            return
        }
        guard self.locationLivenessTask == nil else { return }
        self.locationLivenessTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    try await self.clock.sleep(
                        for: .seconds(Int64(MobileSegmentLocationLivenessPolicy.livenessRefreshIntervalSeconds))
                    )
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                guard self.locationLiveTarget != nil, self.locationBuffer != nil else {
                    self.locationLivenessTask = nil
                    return
                }
                self.refreshLocationLiveness(now: self.clock.now())
            }
        }
    }

    func cancelLocationLivenessTask() {
        self.locationLivenessTask?.cancel()
        self.locationLivenessTask = nil
    }

    func screencastHandoff(
        segmentID: UUID,
        sources: Set<MobileSegmentSource>,
        startedAt: Date
    ) -> MobileSegmentScreencastHandoffRecord {
        let sessionID = self.screencastSessionID ?? UUID()
        self.screencastSessionID = sessionID
        return MobileSegmentScreencastHandoffRecord(
            revision: Int64(self.sourceSetVersion),
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: segmentID,
            sourceSetVersion: self.sourceSetVersion,
            sourceSet: self.sortedSources(sources),
            startedAt: startedAt,
            segmentDirectoryRelativePath: MobileSegmentScreencastPaths.activeSegmentRelativeDirectory(segmentID: segmentID),
            screenPartRelativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: segmentID),
            screenFinalRelativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: segmentID),
            desiredState: .writing,
            scheduleAnchorMs: self.screencastScheduleAnchorMs,
            schedulePeriodSeconds: self.screencastSchedulePeriodSeconds,
            lastHostUpdateAt: self.clock.now()
        )
    }

    private func screencastSegmentID(at now: Date) -> UUID? {
        guard let sessionID = self.screencastSessionID else { return nil }
        let nowMs = MobileSegmentScreencastIdentity.nowMs(from: now)
        let k = MobileSegmentScreencastIdentity.windowIndex(
            nowMs: nowMs,
            scheduleAnchorMs: self.screencastScheduleAnchorMs,
            schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
        )
        return MobileSegmentScreencastIdentity.segmentID(
            sessionID: sessionID,
            scheduleAnchorMs: self.screencastScheduleAnchorMs,
            windowIndex: k,
            schedulePeriodSeconds: self.screencastSchedulePeriodSeconds
        )
    }

    func sortedSources(_ sources: Set<MobileSegmentSource>) -> [MobileSegmentSource] {
        sources.sorted { $0.rawValue < $1.rawValue }
    }

    func lastError(_ error: any Error) {
        mobileSegmentEngineLog.error("mobile segment engine failed: \(String(describing: error), privacy: .public)")
    }
}

enum MobileSegmentEngineError: Error, Equatable {
    case noActiveSegment
    case finalizing
    case handoffPublishFailed
}
