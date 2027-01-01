// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import Crypto
import Foundation
import Observation
import os

private let mobileSegmentUploadLog = Logger(subsystem: "app.solstone.swift", category: "mobile-segment")
private let mobileSegmentTransferTempRootName = "MobileSegmentTransferEnqueue"

nonisolated enum PhoneAudioInspectionResult: Sendable, Equatable {
    case duration(TimeInterval, PhoneAudioFormat? = nil)
    case missingDuration(frames: Int64?)
    case permanent(domain: String, code: Int)
    case transient(domain: String, code: Int)
}

nonisolated struct PhoneAudioInspector: Sendable {
    var inspect: @Sendable (URL) async -> PhoneAudioInspectionResult

    static let live = PhoneAudioInspector { url in
        let verdict = await MobileSegmentDuration.classifyAudioContainer(at: url)
        switch verdict {
        case .permanentlyUndecodable(let domain, let code):
            return .permanent(domain: domain, code: code)
        case .unknownOrTransient(let domain, let code):
            return .transient(domain: domain, code: code)
        case .decodable(let duration):
            guard let duration, duration.isFinite, duration > 0 else {
                return .missingDuration(frames: try? AVAudioFile(forReading: url).length)
            }
            do {
                let file = try AVAudioFile(forReading: url)
                let length = file.length
                guard length > 0 else {
                    return .transient(domain: "AVFoundationErrorDomain", code: -1)
                }
                let format = file.processingFormat
                let chunkSize: AVAudioFrameCount = 4096
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkSize) else {
                    return .transient(domain: "AVFoundationErrorDomain", code: -1)
                }
                var remaining = length
                while remaining > 0 {
                    let toRead = AVAudioFrameCount(min(Int64(chunkSize), remaining))
                    try file.read(into: buffer, frameCount: toRead)
                    if buffer.frameLength == 0 {
                        return .transient(domain: "AVFoundationErrorDomain", code: -1)
                    }
                    remaining -= Int64(buffer.frameLength)
                }
                return .duration(duration, PhoneAudioFormat(frames: length, format: file.fileFormat))
            } catch {
                let nsError = error as NSError
                if nsError.domain == AVFoundationErrorDomain, nsError.code == -11829 {
                    return .permanent(domain: nsError.domain, code: nsError.code)
                }
                return .transient(domain: nsError.domain, code: nsError.code)
            }
        }
    }
}

private enum MobileSegmentUploaderError: Error, CustomStringConvertible {
    case storageUnavailable(String)
    case transferEngineUnavailable
    case copyVerificationFailed(URL)

    var description: String {
        switch self {
        case .storageUnavailable(let reason):
            reason
        case .transferEngineUnavailable:
            AppStrings.ios_transfer_description2()
        case .copyVerificationFailed(let url):
            AppStrings.ios_transfer_description("\(url.lastPathComponent)")
        }
    }
}

private struct MobileSegmentDeclaredPart {
    let source: MobileSegmentSource
    let descriptor: TransferPayloadPartDescriptor
    let artifactURL: URL
}

nonisolated enum FinalizeFailureResolution: Equatable, Sendable {
    case repend
    case retired
    case deferred
}

nonisolated struct MobileSegmentStoreCounts: Sendable, Equatable {
    var pendingCount = 0
    var failedCount = 0
    var finalizeFailedCount = 0
    var facetPending: [MobileSegmentSource: Int] = [:]
    var facetFailed: [MobileSegmentSource: Int] = [:]
    var primaryPending: [MobileSegmentSource: Int] = [:]
    /// Active and failed. Not a count. Listed before the rest, so a recording that moves meanwhile is here, counted,
    /// or both.
    var open: Set<UUID> = []

    static let empty = MobileSegmentStoreCounts()
}

@MainActor
@Observable
final class MobileSegmentUploader {
    private(set) var pendingCount = 0
    private(set) var failedCount = 0
    private(set) var finalizeFailedCount = 0
    private(set) var facetPendingCounts: [MobileSegmentSource: Int] = [:]
    private(set) var facetFailedCounts: [MobileSegmentSource: Int] = [:]
    private(set) var primaryPendingCounts: [MobileSegmentSource: Int] = [:]
    /// Recordings an ended app left that are too fresh to check yet. They may go once they are, and are in no count
    /// until then. One that was checked leaves this set, also when it has to stay.
    private(set) var uncheckedRecordings: Set<UUID> = []
    var lastUploadAt: Date?
    /// When each distinct message was last logged. A loop adds at most one event per message per
    /// collapse interval, and a recurrence after it shows with a current time.
    @ObservationIgnored private var errorLoggedAt: [String: Date] = [:]
    static let errorLogCollapseInterval: TimeInterval = 60 * 60
    nonisolated static let finalizeFailureStages: Set<String> = [
        "source-finalize",
        "segment-finalize",
        "schedule-gate",
        "reconcile",
    ]

    @ObservationIgnored private let store: MobileSegmentStore
    @ObservationIgnored let journalEvents: JournalEventStore
    @ObservationIgnored private let transferEngine: TransferEngine?
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private let storageDisabledReason: String?
    @ObservationIgnored private let cooperator: MaintenanceCooperator
    @ObservationIgnored private let diagnosticLog: DiagnosticLog?
    @ObservationIgnored private static var activeTransferEnqueueTempNames: Set<String> = []
    @ObservationIgnored private var enqueuingSegmentIDs: Set<UUID> = []
    @ObservationIgnored private var resolvingSegmentIDs: Set<UUID> = []
    @ObservationIgnored private var isReconcilingActive = false
    @ObservationIgnored private var needsFollowUpReconcileActive = false
    @ObservationIgnored private var isResumingFromDisk = false
    @ObservationIgnored private var resumeWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    /// The pass set for when the first recording left alone as too fresh is old enough.
    @ObservationIgnored private var freshAudioPass: (due: Date, task: Task<Void, Never>)?
    @ObservationIgnored private var countsGeneration: UInt64 = 0
    @ObservationIgnored private var countsRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var deferredCountRefreshDepth = 0
    @ObservationIgnored private var hasDeferredCountRefresh = false
    @ObservationIgnored var onReconcileStep: (@Sendable () async -> Void)?
    @ObservationIgnored var onResumeSlotHandedOff: (@MainActor () -> Void)?
    @ObservationIgnored var heldScreencastAdoptionSkipSegmentID: (@MainActor @Sendable () -> UUID?)?
    /// Scans pending/failed counts and facet summaries off the main thread. Tests may inject a seam.
    @ObservationIgnored var scanCounts: @Sendable (URL) -> MobileSegmentStoreCounts = MobileSegmentUploader.scanStoreCounts
    /// Prunes journal events off the main thread. Tests may inject a seam to verify thread and call count.
    @ObservationIgnored var pruneJournalEvents: @Sendable (JournalEventStore, Date) -> Void = { store, now in
        store.prune(now: now)
    }
    @ObservationIgnored var audioInspector: PhoneAudioInspector
    @ObservationIgnored var testFileDateOverride: ((URL) -> Date?)?
    @ObservationIgnored var testEnqueueError: (any Error)?
    @ObservationIgnored var onBeforeTransferEnqueue: (@MainActor (URL) async -> Void)?

    init(
        transferEngine: TransferEngine? = nil,
        store: MobileSegmentStore,
        clock: any ObserverClock = SystemObserverClock(),
        storageDisabledReason: String? = nil,
        cooperator: MaintenanceCooperator = MaintenanceCooperator(),
        diagnosticLog: DiagnosticLog? = nil,
        audioInspector: PhoneAudioInspector = .live,
        deferInitialCountScan: Bool = false
    ) {
        self.transferEngine = transferEngine
        self.store = store
        self.journalEvents = JournalEventStore(
            rootURL: JournalEventStore.directory(besideMobileSegmentRoot: store.rootURL)
        )
        self.clock = clock
        self.storageDisabledReason = storageDisabledReason
        self.cooperator = cooperator
        self.diagnosticLog = diagnosticLog
        self.audioInspector = audioInspector
        if let storageDisabledReason {
            // A state, not an event: logged once here, never again by the guards.
            self.noteError(storageDisabledReason)
            return
        }
        try? self.store.ensureRoot()
        if !deferInitialCountScan {
            self.refreshCounts()
        }
    }

    func openSegment(
        segmentID: UUID = UUID(),
        sources: Set<MobileSegmentSource>,
        startedAt: Date,
        sourceSetVersion: Int
    ) throws -> UUID {
        try self.requireStorageAvailable()
        let manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: sources,
            activeSourceSetVersion: sourceSetVersion
        )
        _ = try self.store.createActive(manifest: manifest)
        self.refreshCounts()
        return manifest.segmentID
    }

    func adoptActiveSegment(
        segmentID: UUID,
        sources: Set<MobileSegmentSource>,
        startedAt: Date,
        sourceSetVersion: Int
    ) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        if self.store.fileExists(directory), (try? self.store.readManifest(in: directory)) != nil {
            self.refreshCounts()
            return
        }
        let manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: sources,
            activeSourceSetVersion: sourceSetVersion
        )
        _ = try self.store.createActive(manifest: manifest)
        self.refreshCounts()
    }

    func activeDirectory(segmentID: UUID) -> URL {
        self.store.segmentDirectoryURL(.active, segmentID: segmentID)
    }

    var storeForTransferMigration: MobileSegmentStore {
        self.store
    }

    func activeAudioURL(segmentID: UUID) -> URL {
        self.store.audioURL(in: self.activeDirectory(segmentID: segmentID))
    }

    func recordAudioFinalized(
        segmentID: UUID,
        finalized: ObserverRecordedChunk?,
        startedAt: Date,
        endedAt: Date,
        mode: ObserverMode,
        minimumDuration: TimeInterval
    ) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        var manifest = try self.store.readManifest(in: directory)
        guard manifest.openedWithSources.contains(.audio) else { return }

        guard let finalized else {
            let resolution = MobileSegmentSourceResolution(
                state: .failedToFinalize,
                reason: AppStrings.ios_transfer_recordaudiofinalized(),
                stage: "source-finalize",
                lastAttemptAt: endedAt,
                mode: mode
            )
            try self.store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: endedAt)
            return
        }

        guard finalized.duration >= minimumDuration else {
            let existence = self.store.boxedFileExistence(
                at: finalized.url,
                rule: .phoneAudio,
                acceptedFrames: self.phoneAcceptedFrames(in: directory, segmentID: segmentID)
            )
            switch existence {
            case .unreadableSize:
                return
            case .absent:
                break
            case .present:
                self.recordDiagnostic(
                    segmentID: segmentID,
                    source: .audio,
                    reason: "audio_below_min_duration",
                    captureAt: startedAt,
                    now: endedAt
                )
                self.store.removeIfExists(finalized.url)
            }
            let resolution = MobileSegmentSourceResolution(
                state: .noArtifact,
                startedAt: startedAt,
                endedAt: endedAt,
                durationS: finalized.duration,
                reason: "audio_below_min_duration",
                mode: mode
            )
            try self.store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: endedAt)
            return
        }

        let target = self.store.audioURL(in: directory)
        if finalized.url != target {
            try self.store.moveOrReplaceItem(at: finalized.url, to: target)
        }
        let resolution = MobileSegmentSourceResolution(
            state: .finalizedArtifact,
            artifactFilename: target.lastPathComponent,
            bytes: self.store.fileSize(at: target),
            startedAt: startedAt,
            endedAt: endedAt,
            durationS: finalized.duration,
            mode: mode
        )
        try self.store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: endedAt)
    }

    func recordAudioFinalizeFailed(
        segmentID: UUID,
        startedAt: Date,
        endedAt: Date,
        mode: ObserverMode,
        reason: String
    ) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        var manifest = try self.store.readManifest(in: directory)
        guard manifest.openedWithSources.contains(.audio) else { return }
        let resolution = MobileSegmentSourceResolution(
            state: .failedToFinalize,
            startedAt: startedAt,
            endedAt: endedAt,
            reason: reason,
            stage: "source-finalize",
            lastAttemptAt: endedAt,
            mode: mode
        )
        try self.store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: endedAt)
    }

    func activeScreencastURL(segmentID: UUID) -> URL {
        self.store.screenURL(in: self.activeDirectory(segmentID: segmentID))
    }

    func screencastResolution(segmentID: UUID) -> MobileSegmentSourceResolution? {
        guard let found = self.store.findDirectory(segmentID: segmentID),
              let manifest = try? self.store.readManifest(in: found.url) else {
            return nil
        }
        return manifest.screencast
    }

    func recordScreencastFinalized(
        segmentID: UUID,
        artifactURL: URL,
        startedAt: Date,
        endedAt: Date,
        durationS: TimeInterval?
    ) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        var manifest = try self.store.readManifest(in: directory)
        guard manifest.openedWithSources.contains(.screencast) else { return }

        let target = self.store.screenURL(in: directory)
        if artifactURL != target {
            try self.store.moveOrReplaceItem(at: artifactURL, to: target)
        }
        let resolution = MobileSegmentSourceResolution(
            state: .finalizedArtifact,
            artifactFilename: target.lastPathComponent,
            bytes: self.store.fileSize(at: target),
            startedAt: startedAt,
            endedAt: endedAt,
            durationS: durationS
        )
        try self.store.writeOutcome(resolution, source: .screencast, manifest: &manifest, in: directory, now: endedAt)
    }

    func recordScreencastFinalizeFailed(
        segmentID: UUID,
        startedAt: Date,
        endedAt: Date,
        reason: String
    ) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        var manifest = try self.store.readManifest(in: directory)
        guard manifest.openedWithSources.contains(.screencast) else { return }
        let resolution = MobileSegmentSourceResolution(
            state: .failedToFinalize,
            startedAt: startedAt,
            endedAt: endedAt,
            reason: reason,
            stage: "source-finalize",
            lastAttemptAt: endedAt
        )
        try self.store.writeOutcome(resolution, source: .screencast, manifest: &manifest, in: directory, now: endedAt)
    }

    func recordScreencastNoArtifact(
        segmentID: UUID,
        startedAt: Date,
        endedAt: Date,
        durationS: TimeInterval?,
        reason: String
    ) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        var manifest = try self.store.readManifest(in: directory)
        guard manifest.openedWithSources.contains(.screencast) else { return }
        let resolution = MobileSegmentSourceResolution(
            state: .noArtifact,
            startedAt: startedAt,
            endedAt: endedAt,
            durationS: durationS,
            reason: reason
        )
        try self.store.writeOutcome(resolution, source: .screencast, manifest: &manifest, in: directory, now: endedAt)
    }

    func recordLocationFinalized(
        segmentID: UUID,
        batch: LocationSegmentBatch,
        endedAt: Date,
        reason: String?
    ) throws {
        let directory = self.activeDirectory(segmentID: segmentID)
        try self.recordLocationFinalized(segmentID: segmentID, directory: directory, batch: batch, endedAt: endedAt, reason: reason)
    }

    func recordLocationFinalized(
        segmentID: UUID,
        directory: URL,
        batch: LocationSegmentBatch,
        endedAt: Date,
        reason: String?
    ) throws {
        try self.requireStorageAvailable()
        var manifest = try self.store.readManifest(in: directory)
        guard manifest.openedWithSources.contains(.location) else { return }

        guard !batch.fixes.isEmpty || !batch.visits.isEmpty else {
            if batch.gap {
                try self.writeLocationArtifact(
                    batch: batch,
                    directory: directory,
                    endedAt: endedAt,
                    reason: reason,
                    manifest: &manifest
                )
            } else {
                let resolution = MobileSegmentSourceResolution(
                    state: .noArtifact,
                    startedAt: batch.segmentStart,
                    endedAt: endedAt,
                    durationS: MobileSegmentDuration.bounded(container: nil, elapsed: TimeInterval(batch.coveredSeconds)),
                    reason: reason ?? "location_no_fixes_or_visits",
                    fixCount: 0
                )
                try self.store.writeOutcome(resolution, source: .location, manifest: &manifest, in: directory, now: endedAt)
                self.removeLocationLiveFiles(in: directory)
            }
            return
        }

        try self.writeLocationArtifact(
            batch: batch,
            directory: directory,
            endedAt: endedAt,
            reason: reason,
            manifest: &manifest
        )
    }

    func appendLocationLiveState(
        segmentID: UUID,
        segmentStart: Date,
        tier: LocationTier,
        accuracy: LocationAccuracy,
        gap: Bool,
        recordedAt: Date
    ) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        guard self.store.fileExists(directory) else {
            throw MobileSegmentUploaderError.storageUnavailable(AppStrings.ios_transfer_mobilesegmentactivedirectorymissing())
        }
        let data = try MobileSegmentLocationWriter.liveStateLine(
            segmentID: segmentID,
            segmentStart: segmentStart,
            tier: tier,
            accuracy: accuracy,
            gap: gap,
            recordedAt: recordedAt
        )
        try self.store.appendData(data, to: self.store.locationPartURL(in: directory))
    }

    func appendLocationLiveFix(segmentID: UUID, fix: LocationFix) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        guard self.store.fileExists(directory) else {
            throw MobileSegmentUploaderError.storageUnavailable(AppStrings.ios_transfer_mobilesegmentactivedirectorymissing())
        }
        let data = try MobileSegmentLocationWriter.liveFixLine(fix)
        try self.store.appendData(data, to: self.store.locationPartURL(in: directory))
    }

    func appendLocationLiveVisit(segmentID: UUID, visit: LocationVisit) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        guard self.store.fileExists(directory) else {
            throw MobileSegmentUploaderError.storageUnavailable(AppStrings.ios_transfer_mobilesegmentactivedirectorymissing())
        }
        let data = try MobileSegmentLocationWriter.liveVisitLine(visit)
        try self.store.appendData(data, to: self.store.locationPartURL(in: directory))
    }

    func writeLocationLiveness(
        segmentID: UUID,
        sourceSetVersion: Int,
        lastSeenAt: Date,
        fixCount: Int,
        visitCount: Int,
        gap: Bool
    ) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        guard self.store.fileExists(directory) else {
            throw MobileSegmentUploaderError.storageUnavailable(AppStrings.ios_transfer_mobilesegmentactivedirectorymissing())
        }
        let liveness = MobileSegmentLocationSegmentLiveness(
            segmentID: segmentID,
            sourceSetVersion: sourceSetVersion,
            lastSeenAt: lastSeenAt,
            fixCount: fixCount,
            visitCount: visitCount,
            gap: gap
        )
        let data = try MobileSegmentLocationWriter.encoder().encode(liveness)
        try self.store.writeData(data, to: self.store.locationLivenessURL(in: directory))
    }

    func recordLocationFinalizeRemoved(
        segmentID: UUID,
        endedAt: Date,
        reason: String
    ) throws {
        try self.requireStorageAvailable()
        let directory = self.activeDirectory(segmentID: segmentID)
        var manifest = try self.store.readManifest(in: directory)
        guard manifest.openedWithSources.contains(.location) else { return }
        try self.writeLocationRemoved(
            segmentID: segmentID,
            directory: directory,
            manifest: &manifest,
            now: endedAt,
            reason: reason
        )
    }

    func finalizeActiveSegment(segmentID: UUID, endedAt: Date) async {
        guard self.guardStorageAvailable() else { return }
        guard !PhoneAudioWriterLease.isHeld(segmentID) else { return }
        let directory = self.activeDirectory(segmentID: segmentID)
        do {
            var manifest = try self.store.readManifest(in: directory)
            let windowURL = MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: directory)
            let isPromotedAudio = manifest.audio.reason == MobileSegmentManifest.promotedScreenAudioReason
            let appAudioDuration = (manifest.audio.state == .finalizedArtifact && manifest.audio.durationS != nil && !isPromotedAudio)
                ? manifest.audio.durationS
                : nil

            if self.store.fileExists(windowURL) {
                let sidecar = try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: windowURL)
                let windowEnd: Date
                if let endedAt = sidecar?.endedAt {
                    windowEnd = endedAt
                } else {
                    let screenURL = self.store.screenURL(in: directory)
                    let screenPartURL = self.store.screenPartURL(in: directory)
                    let probe: MobileSegmentContainerProbe
                    if self.store.fileExists(screenURL) {
                        probe = await MobileSegmentDuration.probeContainer(at: screenURL)
                    } else if self.store.fileExists(screenPartURL) {
                        probe = await MobileSegmentDuration.probeContainer(at: screenPartURL)
                    } else {
                        probe = .unplayable
                    }
                    switch probe {
                    case .playable(let seconds):
                        windowEnd = manifest.startedAt.addingTimeInterval(seconds)
                    case .unplayable:
                        windowEnd = manifest.startedAt
                    case .unreadable:
                        // Nothing else says how long this ran, and its length names the segment.
                        mobileSegmentUploadLog.notice("screen recording not readable now, segment waits segment=\(segmentID.uuidString, privacy: .public)")
                        self.refreshCounts()
                        return
                    }
                }
                let ceilingEnd = manifest.startedAt.addingTimeInterval(MobileSegmentDuration.rotationCeiling)
                let cappedEnd = min(ceilingEnd, min(endedAt, windowEnd))
                manifest.endedAt = cappedEnd
                manifest.durationS = appAudioDuration ?? max(0, cappedEnd.timeIntervalSince(manifest.startedAt))
            } else if appAudioDuration == nil, !manifest.openedWithSources.contains(.screencast) {
                // With no media length to go by (a location-only segment), the boundary can
                // arrive long after the ceiling when the app was suspended, so the wall-clock
                // span is bounded like every other segment length.
                manifest.endedAt = min(endedAt, manifest.startedAt.addingTimeInterval(MobileSegmentDuration.rotationCeiling))
                manifest.durationS = MobileSegmentDuration.bounded(
                    container: nil,
                    elapsed: endedAt.timeIntervalSince(manifest.startedAt)
                )
            } else {
                manifest.endedAt = endedAt
                manifest.durationS = appAudioDuration ?? max(0, endedAt.timeIntervalSince(manifest.startedAt))
            }
            let zone = TimeZone.current
            manifest.day = Self.dayString(for: manifest.startedAt, timeZone: zone)
            manifest.segment = ChunkSidecar.segmentString(for: manifest.startedAt, durationSeconds: manifest.durationS ?? 0, timeZone: zone)
            let stamp = SegmentTimeZoneStamp(timeZone: zone, startedAt: manifest.startedAt)
            manifest.tz = stamp.tz
            manifest.utcOffsetSeconds = stamp.utcOffsetSeconds
            manifest.updatedAt = endedAt

            let carriedEndedAt = manifest.endedAt
            let carriedDurationS = manifest.durationS
            let carriedDay = manifest.day
            let carriedSegment = manifest.segment

            var deferredLiveScreencast = false
            var deferredLiveLocation = false
            for source in manifest.declaredSources where !manifest.resolution(for: source).state.isTerminal {
                if source == .screencast {
                    let screenURL = self.store.screenURL(in: directory)
                    let screenPartURL = self.store.screenPartURL(in: directory)
                    if self.store.fileExists(screenURL) {
                        let resolution = MobileSegmentSourceResolution(
                            state: .finalizedArtifact,
                            artifactFilename: screenURL.lastPathComponent,
                            bytes: self.store.fileSize(at: screenURL),
                            startedAt: manifest.startedAt,
                            endedAt: endedAt,
                            durationS: MobileSegmentDuration.bounded(
                                container: await MobileSegmentDuration.probeContainerDuration(at: screenURL),
                                elapsed: endedAt.timeIntervalSince(manifest.startedAt)
                            )
                        )
                        try self.store.writeOutcome(resolution, source: source, manifest: &manifest, in: directory, now: endedAt)
                        manifest = try self.store.readManifest(in: directory)
                        manifest.endedAt = carriedEndedAt
                        manifest.durationS = carriedDurationS
                        manifest.day = carriedDay
                        manifest.segment = carriedSegment
                        continue
                    }
                    if self.hasFreshScreencastLiveness(segmentID: segmentID, directory: directory, now: endedAt) {
                        deferredLiveScreencast = true
                        continue
                    }
                    if self.store.fileExists(screenPartURL) {
                        let probe = await MobileSegmentDuration.probeContainer(at: screenPartURL)
                        guard !Task.isCancelled,
                              !self.hasFreshScreencastLiveness(segmentID: segmentID, directory: directory, now: self.clock.now())
                        else { return }
                        if probe == .unreadable {
                            mobileSegmentUploadLog.notice("screen part not readable now, segment waits segment=\(segmentID.uuidString, privacy: .public)")
                            deferredLiveScreencast = true
                            continue
                        }
                        if case .playable(let duration) = probe {
                            try self.store.promoteScreenPart(in: directory)
                            let resolution = MobileSegmentSourceResolution(
                                state: .finalizedArtifact,
                                artifactFilename: screenURL.lastPathComponent,
                                bytes: self.store.fileSize(at: screenURL),
                                startedAt: manifest.startedAt,
                                endedAt: endedAt,
                                durationS: duration
                            )
                            try self.store.writeOutcome(resolution, source: source, manifest: &manifest, in: directory, now: endedAt)
                            manifest = try self.store.readManifest(in: directory)
                            manifest.endedAt = carriedEndedAt
                            manifest.durationS = carriedDurationS
                            manifest.day = carriedDay
                            manifest.segment = carriedSegment
                            continue
                        } else {
                            let removal = try self.prepareScreenRemoval(
                                urls: [screenPartURL],
                                source: .screencast,
                                reason: "screencast_unplayable_part",
                                segmentID: segmentID,
                                captureAt: manifest.startedAt,
                                now: endedAt
                            )
                            guard removal == .proceed else { continue }
                            self.store.removeIfExists(screenPartURL)
                            let resolution = MobileSegmentSourceResolution(
                                state: .noArtifact,
                                reason: "screencast_unplayable_part",
                                stage: "segment-finalize",
                                lastAttemptAt: endedAt
                            )
                            try self.store.writeOutcome(resolution, source: source, manifest: &manifest, in: directory, now: endedAt)
                            manifest = try self.store.readManifest(in: directory)
                            manifest.endedAt = carriedEndedAt
                            manifest.durationS = carriedDurationS
                            manifest.day = carriedDay
                            manifest.segment = carriedSegment
                            continue
                        }
                    }
                    let resolution = MobileSegmentSourceResolution(
                        state: .noArtifact,
                        reason: "screencast_no_artifact",
                        stage: "segment-finalize",
                        lastAttemptAt: endedAt
                    )
                    try self.store.writeOutcome(resolution, source: source, manifest: &manifest, in: directory, now: endedAt)
                    manifest = try self.store.readManifest(in: directory)
                    manifest.endedAt = carriedEndedAt
                    manifest.durationS = carriedDurationS
                    manifest.day = carriedDay
                    manifest.segment = carriedSegment
                    continue
                }
                if source == .location {
                    let locationURL = self.store.locationURL(in: directory)
                    let locationPartURL = self.store.locationPartURL(in: directory)
                    if self.store.fileExists(locationURL) {
                        try self.writeLocationArtifactOutcome(
                            segmentID: segmentID,
                            directory: directory,
                            manifest: &manifest,
                            now: endedAt
                        )
                        manifest = try self.store.readManifest(in: directory)
                        manifest.endedAt = carriedEndedAt
                        manifest.durationS = carriedDurationS
                        manifest.day = carriedDay
                        manifest.segment = carriedSegment
                        continue
                    }
                    if self.store.fileExists(locationPartURL) {
                        if self.hasFreshLocationLiveness(segmentID: segmentID, directory: directory, now: endedAt) {
                            deferredLiveLocation = true
                            continue
                        }
                        try self.recoverLocationLive(
                            segmentID: segmentID,
                            directory: directory,
                            manifest: &manifest,
                            now: endedAt
                        )
                        manifest = try self.store.readManifest(in: directory)
                        manifest.endedAt = carriedEndedAt
                        manifest.durationS = carriedDurationS
                        manifest.day = carriedDay
                        manifest.segment = carriedSegment
                        continue
                    }
                    try self.writeLocationRemoved(
                        segmentID: segmentID,
                        directory: directory,
                        manifest: &manifest,
                        now: endedAt,
                        reason: "location_live_missing"
                    )
                    manifest = try self.store.readManifest(in: directory)
                    manifest.endedAt = carriedEndedAt
                    manifest.durationS = carriedDurationS
                    manifest.day = carriedDay
                    manifest.segment = carriedSegment
                    continue
                }
                let resolution = MobileSegmentSourceResolution(
                    state: .failedToFinalize,
                    reason: AppStrings.ios_transfer_finalizeactivesegment("\(source.rawValue)"),
                    stage: "segment-finalize",
                    lastAttemptAt: endedAt
                )
                try self.store.writeOutcome(resolution, source: source, manifest: &manifest, in: directory, now: endedAt)
                manifest = try self.store.readManifest(in: directory)
                manifest.endedAt = carriedEndedAt
                manifest.durationS = carriedDurationS
                manifest.day = carriedDay
                manifest.segment = carriedSegment
            }

            if deferredLiveScreencast || deferredLiveLocation {
                try self.store.writeManifest(manifest, in: directory)
                self.refreshCounts()
                return
            }

            let carried = MobileSegmentCarriedTiming(
                endedAt: carriedEndedAt,
                durationS: carriedDurationS,
                day: carriedDay,
                segment: carriedSegment
            )
            guard try await self.promoteScreenAudioIfAvailable(
                segmentID: segmentID,
                directory: directory,
                manifest: &manifest,
                endedAt: endedAt,
                carried: carried
            ) else {
                self.refreshCounts()
                return
            }

            guard !PhoneAudioWriterLease.isHeld(segmentID) else { return }
            if manifest.isEmptyResolved {
                manifest.upload = .empty
                try self.store.writeManifest(manifest, in: directory)
                let tombstoneReason = self.tombstoneReasonForEmptyRetirement(manifest: manifest, defaultReason: "no_artifacts")
                try self.store.writeTombstone(segmentID: segmentID, kind: "empty", reason: tombstoneReason, now: endedAt)
                try self.removeSegmentDirectory(directory, segmentID: segmentID, captureAt: manifest.startedAt, now: endedAt)
                if manifest.audio.reason == "audio_undecodable_container" {
                    self.emitUndecodableAudioDiagnostic(segmentID: segmentID, manifest: manifest)
                }
            } else if manifest.hasFinalizeFailure {
                manifest.upload = .failed
                try self.store.writeManifest(manifest, in: directory)
                try self.store.writeFailure(
                    MobileSegmentFailureSidecar(
                        reason: AppStrings.ios_transfer_finalizeactivesegment2(),
                        httpStatus: nil,
                        transportError: nil,
                        attemptCount: 0,
                        stage: "source-finalize",
                        lastAttemptAt: endedAt
                    ),
                    in: directory
                )
                _ = try self.store.move(segmentID: segmentID, from: .active, to: .failed)
            } else if manifest.hasArtifact {
                manifest.upload = .pending
                try self.store.writeManifest(manifest, in: directory)
                _ = try self.store.move(segmentID: segmentID, from: .active, to: .pending)
                await self.enqueuePendingSegmentIntoTransfer(segmentID: segmentID)
            }
        } catch {
            let diagnostic = AppStrings.ios_transfer_diagnostic3("\(segmentID.uuidString)")
            mobileSegmentUploadLog.error("\(diagnostic, privacy: .public)")
            self.noteError(diagnostic)
        }
        self.refreshCounts()
    }

    func resumeFromDisk() async {
        guard self.guardStorageAvailable() else { return }
        guard await self.acquireResumeSlot() else { return }
        defer { self.releaseResumeSlot() }
        guard !Task.isCancelled else { return }

        self.deferredCountRefreshDepth += 1
        var exitedDeferredScope = false
        func finishDeferredExit() async {
            if !exitedDeferredScope {
                exitedDeferredScope = true
                self.deferredCountRefreshDepth -= 1
            }
            await self.refreshCountsAsync()
        }
        defer {
            if !exitedDeferredScope {
                exitedDeferredScope = true
                self.deferredCountRefreshDepth -= 1
                if self.deferredCountRefreshDepth == 0 && self.hasDeferredCountRefresh {
                    self.scheduleRefreshCounts()
                }
            }
        }

        do {
            try self.store.ensureRoot()
            await self.pruneJournalEventsOffMain()
            if Task.isCancelled {
                await finishDeferredExit()
                return
            }
            if await self.importLegacyJournalEvents() == .cancelled {
                await finishDeferredExit()
                return
            }
            self.sweepStaleTransferEnqueueTemps()
            await self.clearSegmentsRemovedByOwner()
            try self.retireDeliveredResidue()
            await self.retireTransferOwnedResidue()
            try await self.reconcileActiveSegments(pruneJournalEvents: false)
            if Task.isCancelled {
                await finishDeferredExit()
                return
            }
            await self.resolveFinalizeFailurePile()
            if Task.isCancelled {
                await finishDeferredExit()
                return
            }
            let failedCountBeforePending = (try? self.store.list(.failed).count) ?? 0
            let pending = try self.store.list(.pending)
            for directory in pending {
                if Task.isCancelled {
                    await finishDeferredExit()
                    return
                }
                await self.cooperator.step()
                if Task.isCancelled {
                    await finishDeferredExit()
                    return
                }
                guard let segmentID = UUID(uuidString: directory.lastPathComponent) else { continue }
                await self.enqueuePendingSegmentIntoTransfer(segmentID: segmentID)
            }
            if !Task.isCancelled, ((try? self.store.list(.failed).count) ?? 0) > failedCountBeforePending {
                await self.resolveFinalizeFailurePile()
            }
        } catch {
            let diagnostic = AppStrings.ios_transfer_diagnostic10()
            self.noteError(diagnostic)
            mobileSegmentUploadLog.error("\(diagnostic, privacy: .public)")
        }
        await finishDeferredExit()
    }

    /// Sets one more pass for `due`, or keeps the one already set for sooner. An app that ended mid-recording leaves
    /// a file too fresh to touch when it is opened again, and nothing else starts a pass while it stays open.
    private func resumeFromDisk(at due: Date) {
        if let planned = self.freshAudioPass {
            guard due < planned.due else { return }
            planned.task.cancel()
        }
        let wait = max(0, due.timeIntervalSince(self.clock.now())) + 1
        let task = Task { [weak self, clock = self.clock] in
            try? await clock.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.freshAudioPass = nil
            await self.resumeFromDisk()
        }
        self.freshAudioPass = (due, task)
    }

    /// Whether this segment is still in the finalize-failure pile.
    func isFinalizeFailureHeld(segmentID: UUID) -> Bool {
        FileManager.default.fileExists(atPath: self.store.segmentDirectoryURL(.failed, segmentID: segmentID).path)
    }

    func resolveFinalizeFailurePile() async {
        guard self.guardStorageAvailable() else { return }
        let failed: [URL]
        do {
            failed = try self.store.list(.failed)
        } catch {
            let diagnostic = AppStrings.ios_transfer_diagnostic6()
            self.noteError(diagnostic)
            mobileSegmentUploadLog.error("\(diagnostic, privacy: .public)")
            self.refreshCounts()
            return
        }

        for directory in failed {
            if Task.isCancelled { break }
            await self.cooperator.step()
            if Task.isCancelled { break }
            guard let segmentID = UUID(uuidString: directory.lastPathComponent) else { continue }
            do {
                var manifest = try self.store.readManifest(in: directory)
                let failureStageMatches = self.store.loadFailure(in: directory)
                    .map { Self.finalizeFailureStages.contains($0.stage) } ?? false
                if manifest.hasFinalizeFailure || failureStageMatches {
                    let now = self.clock.now()
                    for source in manifest.declaredSources
                        where manifest.resolution(for: source).state == .finalizedArtifact
                        && !self.store.fileExists(self.store.artifactURL(in: directory, source: source))
                    {
                        let prior = manifest.resolution(for: source)
                        let resolution = Self.missingArtifactResolution(preserving: prior, now: now)
                        try self.store.writeOutcome(resolution, source: source, manifest: &manifest, in: directory, now: now)
                        manifest = try self.store.readManifest(in: directory)
                    }
                }
                guard manifest.hasFinalizeFailure || self.wasRecovered(manifest, in: directory, lifecycle: .failed) else { continue }
                let result = try await self.resolveFinalizeFailure(segmentID: segmentID, directory: directory, lifecycle: .failed)
                if result == .repend {
                    await self.enqueuePendingSegmentIntoTransfer(segmentID: segmentID)
                }
            } catch {
                let diagnostic = AppStrings.ios_transfer_diagnostic4("\(segmentID.uuidString)")
                self.noteError(diagnostic)
                mobileSegmentUploadLog.error("\(diagnostic, privacy: .public)")
            }
        }
        self.refreshCounts()
    }

    /// Whether every source is settled now and one had failed before. Recovery started on this segment and
    /// may not be done with it: it waits for a part it can't read, or the app ended. The record of the
    /// failure stays beside the one that settled it. One in the failed pile for another reason, or for one
    /// that can't be read, stays there. A sound that ended badly at a segment change gets there without a reason.
    private func wasRecovered(_ manifest: MobileSegmentManifest, in directory: URL, lifecycle: MobileSegmentLifecycle) -> Bool {
        guard manifest.isFullyResolved,
              manifest.declaredSources.contains(where: {
                  self.store.fileExists(self.store.outcomeURL(in: directory, source: $0, state: .failedToFinalize))
              })
        else { return false }
        guard lifecycle == .failed, self.store.fileExists(self.store.failureURL(in: directory)) else { return true }
        return self.store.loadFailure(in: directory).map { Self.finalizeFailureStages.contains($0.stage) } ?? false
    }

    private enum AudioDeriveResult {
        case resolved
        case missingFile
        case liveOrDeferred
        case retryableUnresolved
    }

    @discardableResult
    private func syncTopLevelAudioDurationAndSegment(manifest: inout MobileSegmentManifest) -> Bool {
        guard manifest.audio.state == .finalizedArtifact,
              let audioDuration = manifest.audio.durationS,
              audioDuration.isFinite,
              audioDuration > 0,
              manifest.audio.reason != MobileSegmentManifest.promotedScreenAudioReason
        else {
            return false
        }

        return self.setLength(audioDuration, manifest: &manifest)
    }

    /// The segment's length, and its name, which carries the length.
    private func setLength(_ seconds: TimeInterval, manifest: inout MobileSegmentManifest) -> Bool {
        let newDuration = min(seconds, MobileSegmentDuration.rotationCeiling)
        let roundedSuffix = SegmentWireTimeFormatter.durationSuffix(seconds: newDuration)

        let newSegment: String?
        if let existingSegment = manifest.segment {
            let parts = existingSegment.split(separator: "_")
            if !parts.isEmpty {
                let prefix = String(parts[0])
                newSegment = "\(prefix)_\(roundedSuffix)"
            } else {
                newSegment = existingSegment
            }
        } else {
            let zone: TimeZone? = {
                if let tz = manifest.tz, let timeZone = TimeZone(identifier: tz) {
                    return timeZone
                } else if let offset = manifest.utcOffsetSeconds, let timeZone = TimeZone(secondsFromGMT: offset) {
                    return timeZone
                } else {
                    return nil
                }
            }()
            if let zone {
                newSegment = ChunkSidecar.segmentString(for: manifest.startedAt, durationSeconds: newDuration, timeZone: zone)
            } else {
                newSegment = manifest.segment
            }
        }

        let changed = manifest.durationS != newDuration || manifest.segment != newSegment
        manifest.durationS = newDuration
        manifest.segment = newSegment
        return changed
    }

    private func publishAudioArtifact(
        appleDuration: TimeInterval,
        audioURL: URL,
        directory: URL,
        manifest: inout MobileSegmentManifest,
        now: Date
    ) throws -> AudioDeriveResult {
        let cappedDuration = min(appleDuration, MobileSegmentDuration.rotationCeiling)
        let finalized = MobileSegmentSourceResolution(
            state: .finalizedArtifact,
            artifactFilename: audioURL.lastPathComponent,
            bytes: self.store.fileSize(at: audioURL),
            startedAt: manifest.startedAt,
            endedAt: now,
            durationS: cappedDuration,
            mode: manifest.resolution(for: .audio).mode
        )
        manifest.setResolution(finalized, for: .audio, now: now)
        self.syncTopLevelAudioDurationAndSegment(manifest: &manifest)
        try self.store.writeOutcome(finalized, source: .audio, manifest: &manifest, in: directory, now: now)
        return .resolved
    }

    private enum MediaRemoval {
        case proceed
        case leave
    }

    private func phoneAcceptedFrames(in directory: URL, segmentID: UUID) -> Int {
        switch self.store.readAudioWriterReceipt(in: directory, expectedSegmentID: segmentID) {
        case .valid(let receipt):
            switch receipt.phase {
            case .writing:
                return 0
            case .completed, .faulted:
                return Int(min(receipt.acceptedFrames, Int64(Int.max)))
            }
        case .absent, .unusable:
            return 0
        }
    }

    /// Logs an uploader failure, collapsed per message: new messages and recurrences after the
    /// collapse interval are appended; a loop repeating one message is not.
    func noteError(_ message: String) {
        let now = self.clock.now()
        if let last = self.errorLoggedAt[message], now.timeIntervalSince(last) < Self.errorLogCollapseInterval {
            return
        }
        self.errorLoggedAt = self.errorLoggedAt.filter { now.timeIntervalSince($0.value) < Self.errorLogCollapseInterval }
        self.errorLoggedAt[message] = now
        self.diagnosticLog?.append(category: .upload, severity: .error, message: message)
    }

    private func recordDiagnostic(
        segmentID: UUID,
        source: JournalEventSource,
        reason: String,
        captureAt: Date?,
        now: Date,
        writerFault: Bool = false,
        detail: JournalEventDetail? = nil
    ) {
        do {
            try self.journalEvents.recordDiagnostic(
                segmentID: segmentID,
                source: source,
                reason: reason,
                captureAt: captureAt,
                now: now,
                writerFault: writerFault,
                detail: detail
            )
        } catch {
            mobileSegmentUploadLog.error("journal diagnostic record failed segment=\(segmentID.uuidString, privacy: .public) reason=\(reason, privacy: .public)")
        }
    }

    /// Records every kept part, then removes the directory. A part that is still unrecorded
    /// keeps the directory.
    private func removeSegmentDirectory(_ directory: URL, segmentID: UUID, captureAt: Date?, now: Date) throws {
        guard self.store.classifyKeptParts(
            in: directory,
            segmentID: segmentID,
            captureAt: captureAt,
            now: now,
            eventsRoot: self.journalEvents.rootURL
        ) else {
            throw MobileSegmentStoreError.unrecordedKeptPart
        }
        try self.store.remove(directory)
    }

    private func preparePhoneRemoval(
        url: URL,
        directory: URL,
        segmentID: UUID,
        reason: String,
        captureAt: Date?,
        now: Date
    ) throws -> MediaRemoval {
        let frames = self.phoneAcceptedFrames(in: directory, segmentID: segmentID)
        switch self.store.boxedFileExistence(at: url, rule: .phoneAudio, acceptedFrames: frames) {
        case .absent:
            return .proceed
        case .unreadableSize:
            return .leave
        case .present(let existed):
            if existed {
                try self.journalEvents.recordLoss(
                    segmentID: segmentID,
                    source: .audio,
                    reason: reason,
                    captureAt: captureAt,
                    now: now
                )
            } else {
                self.recordDiagnostic(
                    segmentID: segmentID,
                    source: .audio,
                    reason: reason,
                    captureAt: captureAt,
                    now: now
                )
            }
            return .proceed
        }
    }

    private func prepareScreenRemoval(
        urls: [URL],
        source: JournalEventSource,
        reason: String,
        segmentID: UUID,
        captureAt: Date?,
        now: Date
    ) throws -> MediaRemoval {
        var anyPresent = false
        var anyExisted = false
        var anyUnreadable = false
        for url in urls {
            switch self.store.boxedFileExistence(at: url, rule: .screen, acceptedFrames: 0) {
            case .absent:
                continue
            case .unreadableSize:
                anyPresent = true
                anyUnreadable = true
            case .present(let existed):
                anyPresent = true
                if existed { anyExisted = true }
            }
        }
        if !anyPresent { return .proceed }
        if anyExisted {
            try self.journalEvents.recordLoss(
                segmentID: segmentID,
                source: source,
                reason: reason,
                captureAt: captureAt,
                now: now
            )
            return .proceed
        }
        if anyUnreadable { return .leave }
        self.recordDiagnostic(
            segmentID: segmentID,
            source: source,
            reason: reason,
            captureAt: captureAt,
            now: now
        )
        return .proceed
    }

    /// A candidate is removed only when every captured file can be measured.
    /// A phone-audio file or receipt that did not exist, or any file whose size
    /// cannot be read, stays on disk and writes nothing. Each source that existed
    /// is recorded, and then the directory is removed.
    func discardUnprovenRollbackCandidate(segmentID: UUID, now: Date) throws {
        let directory = self.store.segmentDirectoryURL(.active, segmentID: segmentID)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            return
        }
        if PhoneAudioWriterLease.isHeld(segmentID) { return }
        let audioURL = self.store.audioURL(in: directory)
        let receiptURL = self.store.audioWriterReceiptURL(in: directory)
        let captureAt = (try? self.store.readManifest(in: directory))?.startedAt
        let frames = self.phoneAcceptedFrames(in: directory, segmentID: segmentID)
        var audioExisted = false
        var audioBlocks = false
        if names.contains(audioURL.lastPathComponent) {
            switch self.store.boxedFileExistence(at: audioURL, rule: .phoneAudio, acceptedFrames: frames) {
            case .present(true):
                audioExisted = true
            case .absent:
                break
            case .unreadableSize, .present(false):
                audioBlocks = true
            }
        } else if names.contains(receiptURL.lastPathComponent) {
            audioBlocks = true
        }
        var existedSources: [JournalEventSource] = []
        var emptyKeptPartSources: [JournalEventSource] = []
        var screenUnreadable = false
        let keptParts = JournalKeptPart.urls(in: directory) ?? []
        if JournalKeptPart.urls(in: directory) == nil { return }
        var screenFiles: [(URL, JournalEventSource)] = [
            (self.store.screenURL(in: directory), .screencast),
            (self.store.screenPartURL(in: directory), .screencast),
            (self.store.screenAudioURL(in: directory), .screenAudio),
            (self.store.screenAudioPartURL(in: directory), .screenAudio),
        ]
        for url in keptParts where !screenFiles.contains(where: { $0.0.path == url.path }) {
            screenFiles.append((url, JournalKeptPart.source(forFileName: url.lastPathComponent)))
        }
        for (url, source) in screenFiles {
            switch self.store.boxedFileExistence(at: url, rule: .screen, acceptedFrames: 0) {
            case .absent:
                break
            case .present(false):
                if keptParts.contains(where: { $0.path == url.path }) {
                    emptyKeptPartSources.append(source)
                }
            case .unreadableSize:
                screenUnreadable = true
            case .present(true):
                if !existedSources.contains(source) {
                    existedSources.append(source)
                }
            }
        }
        if audioBlocks || screenUnreadable { return }
        if audioExisted {
            try self.journalEvents.recordLoss(
                segmentID: segmentID,
                source: .audio,
                reason: "segment_rollback",
                captureAt: captureAt,
                now: now
            )
        }
        for source in existedSources {
            try self.journalEvents.recordLoss(
                segmentID: segmentID,
                source: source,
                reason: "segment_rollback",
                captureAt: captureAt,
                now: now
            )
        }
        for source in emptyKeptPartSources {
            self.recordDiagnostic(segmentID: segmentID, source: source, reason: "empty_part", captureAt: captureAt, now: now)
        }
        for url in keptParts {
            try? FileManager.default.removeItem(at: url)
        }
        try self.store.remove(directory)
    }

    private func removeAudioArtifactPermanent(
        reason: String,
        domain: String,
        code: Int,
        audioURL: URL,
        directory: URL,
        manifest: inout MobileSegmentManifest,
        now: Date
    ) throws -> AudioDeriveResult {
        let removal = try self.preparePhoneRemoval(
            url: audioURL,
            directory: directory,
            segmentID: manifest.segmentID,
            reason: reason,
            captureAt: manifest.startedAt,
            now: now
        )
        guard removal == .proceed else { return .retryableUnresolved }
        self.store.removeIfExists(audioURL)
        let resolution = MobileSegmentSourceResolution(
            state: .removed,
            reason: reason,
            stage: "\(domain) \(code)",
            lastAttemptAt: now,
            mode: manifest.resolution(for: .audio).mode
        )
        try self.store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: now)
        return .resolved
    }

    private func deriveAudioArtifact(
        directory: URL,
        manifest: inout MobileSegmentManifest,
        now: Date
    ) async throws -> AudioDeriveResult {
        let audioURL = self.store.audioURL(in: directory)
        if PhoneAudioWriterLease.isHeld(manifest.segmentID) { return .liveOrDeferred }
        // A killed cancellation can leave its retained inode under this name.
        // Restore it before missing-file classification; never retire on I/O error.
        let retained = audioURL.appendingPathExtension("retained")
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            if !names.contains(audioURL.lastPathComponent), names.contains(retained.lastPathComponent) {
                try FileManager.default.moveItem(at: retained, to: audioURL)
            }
        } catch { return .retryableUnresolved }
        guard self.store.fileExists(audioURL) else {
            return .missingFile
        }

        if PhoneAudioWriterLease.isHeld(manifest.segmentID) {
            return .liveOrDeferred
        }

        let mtime = self.fileDate(audioURL, fileManager: .default)
        let isFresh: Bool
        if let mtime {
            isFresh = now.timeIntervalSince(mtime) < MobileSegmentDuration.rotationCeiling
        } else {
            isFresh = true
        }
        if isFresh {
            self.uncheckedRecordings.insert(manifest.segmentID)
            if let mtime {
                self.resumeFromDisk(at: mtime.addingTimeInterval(MobileSegmentDuration.rotationCeiling))
            }
            return .liveOrDeferred
        }

        let receiptResult = self.store.readAudioWriterReceipt(in: directory, expectedSegmentID: manifest.segmentID)
        if case .unusable = receiptResult {
            return .retryableUnresolved
        }

        let inspection = await self.audioInspector.inspect(audioURL)

        if PhoneAudioWriterLease.isHeld(manifest.segmentID) {
            return .liveOrDeferred
        }

        switch receiptResult {
        case .absent:
            switch inspection {
            case .duration(let dur, _) where dur.isFinite && dur > 0:
                return try self.publishAudioArtifact(appleDuration: dur, audioURL: audioURL, directory: directory, manifest: &manifest, now: now)
            case .missingDuration, .duration:
                return .retryableUnresolved
            case .permanent(let domain, let code):
                return try self.removeAudioArtifactPermanent(reason: Self.undecodableAudioReason, domain: domain, code: code, audioURL: audioURL, directory: directory, manifest: &manifest, now: now)
            case .transient:
                return .retryableUnresolved
            }

        case .unusable:
            return .retryableUnresolved

        case .valid(let receipt):
            switch receipt.phase {
            case .writing:
                switch inspection {
                case .duration(let dur, _) where dur.isFinite && dur > 0:
                    self.recordDiagnostic(
                        segmentID: manifest.segmentID,
                        source: .audio,
                        reason: "audio_capture_unfinished",
                        captureAt: manifest.startedAt,
                        now: now
                    )
                    return try self.publishAudioArtifact(appleDuration: dur, audioURL: audioURL, directory: directory, manifest: &manifest, now: now)
                case .permanent(let domain, let code):
                    return try self.removeAudioArtifactPermanent(reason: "audio_capture_unfinished", domain: domain, code: code, audioURL: audioURL, directory: directory, manifest: &manifest, now: now)
                case .missingDuration, .duration, .transient:
                    return .retryableUnresolved
                }

            case .faulted:
                let faultReason = receipt.reason ?? "audio_writer_failed"
                switch inspection {
                case .duration(let dur, _) where dur.isFinite && dur > 0:
                    self.recordDiagnostic(
                        segmentID: manifest.segmentID,
                        source: .audio,
                        reason: faultReason,
                        captureAt: manifest.startedAt,
                        now: now
                    )
                    return try self.publishAudioArtifact(appleDuration: dur, audioURL: audioURL, directory: directory, manifest: &manifest, now: now)
                case .permanent(let domain, let code):
                    return try self.removeAudioArtifactPermanent(reason: faultReason, domain: domain, code: code, audioURL: audioURL, directory: directory, manifest: &manifest, now: now)
                case .missingDuration, .duration, .transient:
                    return .retryableUnresolved
                }

            case .completed:
                guard receipt.acceptedFrames > 0 else {
                    return .retryableUnresolved
                }
                switch inspection {
                case .duration(let dur, _) where dur.isFinite && dur > 0:
                    let appleDuration = dur
                    let frameDuration = Double(receipt.acceptedFrames) / Double(receipt.sampleRate)
                    let tolerance = 1.0 / Double(receipt.sampleRate)
                    if abs(appleDuration - frameDuration) > tolerance {
                        self.recordDiagnostic(
                            segmentID: manifest.segmentID,
                            source: .audio,
                            reason: "audio_writer_duration_mismatch",
                            captureAt: manifest.startedAt,
                            now: now
                        )
                    }
                    return try self.publishAudioArtifact(appleDuration: dur, audioURL: audioURL, directory: directory, manifest: &manifest, now: now)
                case .permanent, .missingDuration, .duration, .transient:
                    return .retryableUnresolved
                }
            }
        }
    }

    static let undecodableAudioReason = "audio_undecodable_container"

    private enum LegacyImportPass {
        case finished
        case cancelled
    }

    private func importLegacyJournalEvents() async -> LegacyImportPass {
        if case .complete = self.journalEvents.readImportMarker() { return .finished }
        if Task.isCancelled { return .cancelled }
        let roots = self.legacyImportRoots()
        let events = self.journalEvents
        let now = self.clock.now()
        let task = Task.detached {
            try events.importLegacy(from: roots, now: now, isCancelled: { Task.isCancelled })
        }
        do {
            let run = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            if Task.isCancelled || run == nil { return .cancelled }
            guard let run else { return .cancelled }
            try events.writeImportComplete(imported: run.imported, skipped: run.skipped)
            return .finished
        } catch {
            mobileSegmentUploadLog.error("journal legacy import failed stage=resume")
            try? self.journalEvents.writeImportFailed(reason: AppStrings.ios_transfer_importlegacyjournalevents())
            self.diagnosticLog?.append(
                category: .diagnostics,
                severity: .error,
                message: AppStrings.ios_transfer_importlegacyjournalevents2()
            )
            return .finished
        }
    }

    private func legacyImportRoots() -> [URL] {
        var roots = [self.store.rootURL]
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let cachesRoot = caches.appendingPathComponent(MobileSegmentStore.directoryName, isDirectory: true)
            if cachesRoot.standardizedFileURL != self.store.rootURL.standardizedFileURL {
                roots.append(cachesRoot)
            }
        }
        return roots
    }

    private func tombstoneReasonForEmptyRetirement(manifest: MobileSegmentManifest, defaultReason: String) -> String {
        if manifest.audio.reason == "audio_undecodable_container" {
            return "audio_undecodable_container"
        }
        return defaultReason
    }

    private func emitUndecodableAudioDiagnostic(segmentID: UUID, manifest: MobileSegmentManifest) {
        var domain = "AVFoundationErrorDomain"
        var code = "-11829"
        if let stage = manifest.audio.stage {
            let parts = stage.split(separator: " ")
            if parts.count >= 2 {
                domain = String(parts[0])
                code = String(parts[1])
            }
        }
        self.diagnosticLog?.append(
            category: .upload,
            severity: .warning,
            message: AppStrings.ios_transfer_needsattention(),
            detail: AppStrings.ios_transfer_emitundecodableaudiodiagnostic("\(segmentID.uuidString)", "\(domain)", "\(code)")
        )
    }

    func resolveFinalizeFailure(
        segmentID: UUID,
        directory: URL,
        lifecycle: MobileSegmentLifecycle
    ) async throws -> FinalizeFailureResolution {
        try self.requireStorageAvailable()
        var manifest = try self.store.readManifest(in: directory)
        guard manifest.hasFinalizeFailure || self.wasRecovered(manifest, in: directory, lifecycle: lifecycle) else { return .deferred }
        // A second pass over a segment the first is still reading would file it twice.
        guard self.resolvingSegmentIDs.insert(segmentID).inserted else { return .deferred }
        defer { self.resolvingSegmentIDs.remove(segmentID) }

        var deferredAudio = false
        for source in [MobileSegmentSource.location, .screencast, .audio] {
            guard manifest.declaredSources.contains(source),
                  manifest.resolution(for: source).state == .failedToFinalize else {
                continue
            }
            let now = self.clock.now()
            switch source {
            case .location:
                let locationURL = self.store.locationURL(in: directory)
                let locationPartURL = self.store.locationPartURL(in: directory)
                if self.store.fileExists(locationURL) {
                    try self.writeLocationArtifactOutcome(
                        segmentID: segmentID,
                        directory: directory,
                        manifest: &manifest,
                        now: now
                    )
                } else if self.store.fileExists(locationPartURL) {
                    try self.recoverLocationLive(
                        segmentID: segmentID,
                        directory: directory,
                        manifest: &manifest,
                        now: now
                    )
                } else {
                    try self.writeLocationRemoved(
                        segmentID: segmentID,
                        directory: directory,
                        manifest: &manifest,
                        now: now,
                        reason: "location_no_local_data"
                    )
                }
            case .screencast:
                let screenURL = self.store.screenURL(in: directory)
                let screenPartURL = self.store.screenPartURL(in: directory)
                let priorResolution = manifest.resolution(for: .screencast)
                let recordedMissingArtifact = !self.store.fileExists(screenURL)
                    && Self.hadProvenFinalizedMedia(priorResolution)
                if recordedMissingArtifact {
                    if self.store.fileExists(screenPartURL),
                       case .unreadableSize = self.store.boxedFileExistence(at: screenPartURL, rule: .screen, acceptedFrames: 0)
                    {
                        return .deferred
                    }
                    try self.journalEvents.recordLoss(
                        segmentID: segmentID,
                        source: .screencast,
                        reason: "missing_artifact",
                        captureAt: manifest.startedAt,
                        now: now
                    )
                } else {
                    let existingURL = [screenURL, screenPartURL].first { self.store.fileExists($0) }
                    var probe = MobileSegmentContainerProbe.unplayable
                    if let existingURL {
                        probe = await MobileSegmentDuration.probeContainer(at: existingURL)
                    }
                    guard probe != .unreadable,
                          !self.hasFreshScreencastLiveness(segmentID: segmentID, directory: directory, now: now)
                    else { return .deferred }
                    if case .playable(let duration) = probe {
                        if existingURL == screenPartURL { try self.store.promoteScreenPart(in: directory) }
                        // Nothing said how long it ran when it failed. Now it does.
                        if (manifest.durationS ?? 0) <= 0, self.setLength(duration, manifest: &manifest) {
                            manifest.endedAt = manifest.startedAt.addingTimeInterval(manifest.durationS ?? 0)
                        }
                        let resolution = MobileSegmentSourceResolution(
                            state: .finalizedArtifact,
                            artifactFilename: screenURL.lastPathComponent,
                            bytes: self.store.fileSize(at: screenURL),
                            startedAt: manifest.startedAt,
                            endedAt: manifest.startedAt.addingTimeInterval(duration),
                            durationS: duration
                        )
                        try self.store.writeOutcome(resolution, source: .screencast, manifest: &manifest, in: directory, now: now)
                        break
                    }
                    let removal = try self.prepareScreenRemoval(
                        urls: [screenURL, screenPartURL],
                        source: .screencast,
                        reason: "screencast_removed",
                        segmentID: segmentID,
                        captureAt: manifest.startedAt,
                        now: now
                    )
                    guard removal == .proceed else { return .deferred }
                }
                self.store.removeIfExists(screenURL)
                self.store.removeIfExists(screenPartURL)
                let resolution = MobileSegmentSourceResolution(
                    state: .removed,
                    reason: recordedMissingArtifact ? "missing_artifact" : "screencast_removed",
                    lastAttemptAt: now
                )
                try self.store.writeOutcome(resolution, source: .screencast, manifest: &manifest, in: directory, now: now)
            case .audio:
                let priorAudioResolution = manifest.resolution(for: .audio)
                let result = try await self.deriveAudioArtifact(
                    directory: directory,
                    manifest: &manifest,
                    now: now
                )
                switch result {
                case .missingFile:
                    let frames = self.phoneAcceptedFrames(in: directory, segmentID: segmentID)
                    let hadFinalizedMedia = Self.hadProvenFinalizedMedia(priorAudioResolution)
                    if frames > 0 || hadFinalizedMedia {
                        try self.journalEvents.recordLoss(
                            segmentID: segmentID,
                            source: .audio,
                            reason: hadFinalizedMedia ? "missing_artifact" : "audio_no_local_data",
                            captureAt: manifest.startedAt,
                            now: now
                        )
                    } else {
                        self.recordDiagnostic(
                            segmentID: segmentID,
                            source: .audio,
                            reason: "audio_no_local_data",
                            captureAt: manifest.startedAt,
                            now: now
                        )
                    }
                    self.store.removeIfExists(self.store.audioURL(in: directory))
                    let resolution = MobileSegmentSourceResolution(
                        state: .removed,
                        reason: hadFinalizedMedia ? "missing_artifact" : "audio_no_local_data",
                        lastAttemptAt: now
                    )
                    try self.store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: now)
                case .liveOrDeferred:
                    deferredAudio = true
                case .retryableUnresolved:
                    deferredAudio = true
                    self.uncheckedRecordings.remove(segmentID)
                    let existingFailure = self.store.loadFailure(in: directory)
                    if existingFailure == nil || !Self.finalizeFailureStages.contains(existingFailure!.stage) {
                        let updatedFailure = MobileSegmentFailureSidecar(
                            reason: existingFailure?.reason ?? "audio_retryable_unresolved",
                            httpStatus: existingFailure?.httpStatus,
                            transportError: existingFailure?.transportError,
                            attemptCount: existingFailure?.attemptCount ?? 1,
                            stage: "reconcile",
                            lastAttemptAt: now
                        )
                        try self.store.writeFailure(updatedFailure, in: directory)
                    }
                case .resolved:
                    break
                }
            }
            manifest = try self.store.readManifest(in: directory)
        }

        if deferredAudio {
            return .deferred
        }

        manifest = try self.store.readManifest(in: directory)
        let carried = MobileSegmentCarriedTiming(
            endedAt: manifest.endedAt,
            durationS: manifest.durationS,
            day: manifest.day,
            segment: manifest.segment
        )
        guard try await self.promoteScreenAudioIfAvailable(
            segmentID: segmentID,
            directory: directory,
            manifest: &manifest,
            endedAt: manifest.endedAt ?? self.clock.now(),
            carried: carried
        ) else {
            return .deferred
        }
        if manifest.declaredSources.contains(where: { manifest.resolution(for: $0).state == .finalizedArtifact }) {
            manifest.upload = .pending
            manifest.updatedAt = self.clock.now()
            try self.store.writeManifest(manifest, in: directory)
            if lifecycle == .failed {
                let pendingDirectory = try self.store.move(segmentID: segmentID, from: .failed, to: .pending)
                try self.store.removeFailure(in: pendingDirectory)
            }
            return .repend
        }

        let tombstoneReason = self.tombstoneReasonForEmptyRetirement(manifest: manifest, defaultReason: "unrecoverable_lost_data")
        try self.store.writeTombstone(
            segmentID: segmentID,
            kind: "empty",
            reason: tombstoneReason,
            now: self.clock.now()
        )
        try self.removeSegmentDirectory(directory, segmentID: segmentID, captureAt: manifest.startedAt, now: self.clock.now())
        if manifest.audio.reason == "audio_undecodable_container" {
            self.emitUndecodableAudioDiagnostic(segmentID: segmentID, manifest: manifest)
        }
        mobileSegmentUploadLog.notice("mobile segment retired unrecoverable segment=\(segmentID.uuidString, privacy: .public) reason=\(tombstoneReason, privacy: .public)")
        return .retired
    }

    func dropSegment(segmentID: UUID) {
        guard self.guardStorageAvailable() else { return }
        if let found = self.store.findDirectory(segmentID: segmentID) {
            if let manifest = try? self.store.readManifest(in: found.url),
               manifest.audio.reason == "audio_undecodable_container" {
                if !self.store.hasTombstone(segmentID: segmentID, kind: "empty") {
                    try? self.store.writeTombstone(segmentID: segmentID, kind: "empty", reason: "audio_undecodable_container", now: self.clock.now())
                }
                self.emitUndecodableAudioDiagnostic(segmentID: segmentID, manifest: manifest)
            }
            let manifest = try? self.store.readManifest(in: found.url)
            do {
                try self.store.removeForOwner(found.url)
                self.recordOwnerRemoval(segmentID: segmentID, sources: Self.ownerRemovalSources(manifest), captureAt: manifest?.startedAt)
            } catch {
                let diagnostic = AppStrings.ios_transfer_diagnostic7("\(segmentID.uuidString)")
                self.noteError(diagnostic)
                mobileSegmentUploadLog.error("\(diagnostic, privacy: .public)")
            }
        }
        self.refreshCounts()
    }

    /// An owner removal is a diagnostic, never a loss, and never waits on the event store.
    private func recordOwnerRemoval(segmentID: UUID, sources: [JournalEventSource], captureAt: Date?) {
        for source in sources {
            self.recordDiagnostic(
                segmentID: segmentID,
                source: source,
                reason: "owner_removed",
                captureAt: captureAt,
                now: self.clock.now()
            )
        }
    }

    private static func ownerRemovalSources(_ manifest: MobileSegmentManifest?) -> [JournalEventSource] {
        guard let manifest else { return [] }
        var sources: [JournalEventSource] = []
        if manifest.declaredSources.contains(.audio) {
            sources.append(.audio)
        }
        if manifest.declaredSources.contains(.screencast) {
            sources.append(.screencast)
        }
        return sources
    }

    func writeUploadedTombstone(segmentID: UUID) throws {
        try self.store.writeTombstone(segmentID: segmentID, kind: "uploaded", reason: "delivered", now: self.clock.now())
        try self.retireDeliveredResidue(segmentID: segmentID)
        self.refreshCounts()
    }

    func redactScreencastFacet(segmentID: UUID) async {
        guard self.guardStorageAvailable() else { return }
        guard let found = self.store.findDirectory(segmentID: segmentID) else { return }
        do {
            var manifest = try self.store.readManifest(in: found.url)
            guard manifest.screencast.state.isLocalFacet else { return }
            try self.store.removeScreenMaterialForOwner(in: found.url)
            self.recordOwnerRemoval(segmentID: segmentID, sources: [.screencast], captureAt: manifest.startedAt)
            let resolution = MobileSegmentSourceResolution(
                state: .removed,
                reason: "screencast_removed",
                lastAttemptAt: self.clock.now()
            )
            try self.store.writeOutcome(resolution, source: .screencast, manifest: &manifest, in: found.url, now: self.clock.now())
            if manifest.audio.state == .finalizedArtifact || manifest.location.state == .finalizedArtifact {
                manifest.upload = .pending
                try self.store.writeManifest(manifest, in: found.url)
                if found.lifecycle == .failed {
                    _ = try self.store.move(segmentID: segmentID, from: .failed, to: .pending)
                }
                await self.enqueuePendingSegmentIntoTransfer(segmentID: segmentID)
            } else {
                let tombstoneReason = self.tombstoneReasonForEmptyRetirement(manifest: manifest, defaultReason: "screencast_removed")
                try self.store.writeTombstone(segmentID: segmentID, kind: "empty", reason: tombstoneReason, now: self.clock.now())
                try self.store.removeForOwner(found.url)
                if manifest.audio.reason == "audio_undecodable_container" {
                    self.emitUndecodableAudioDiagnostic(segmentID: segmentID, manifest: manifest)
                }
            }
        } catch {
            let diagnostic = AppStrings.ios_transfer_diagnostic15("\(segmentID.uuidString)")
            self.noteError(diagnostic)
            mobileSegmentUploadLog.error("\(diagnostic, privacy: .public)")
        }
        self.refreshCounts()
    }

    func onThisPhoneSnapshot(for source: MobileSegmentSource) -> OnThisPhoneSourceResult {
        guard self.guardStorageAvailable() else { return .loaded(items: []) }
        do {
            var items: [OnThisPhoneItem] = []
            items.append(contentsOf: try self.onThisPhoneItems(source: source, lifecycle: .failed))
            return .loaded(items: OnThisPhoneItemSort.newestFirst(items))
        } catch {
            mobileSegmentUploadLog.error("mobile segment on-this-phone snapshot failed source=\(source.rawValue, privacy: .public)")
            return .failed
        }
    }

    /// The rows of one stretch still in its own folder, whether it stopped there or is about to go.
    func onThisPhoneItems(segmentID: UUID) throws -> [OnThisPhoneItem] {
        try self.requireStorageAvailable()
        guard let found = self.store.findDirectory(segmentID: segmentID), found.lifecycle != .active,
              !self.isDeliveredResidue(segmentID: segmentID)
        else {
            return []
        }
        // The list leaves out a stretch it can't read. Here that would say nothing of it is waiting.
        _ = try self.store.readManifest(in: found.url)
        return try MobileSegmentSource.allCases.flatMap { source in
            try self.onThisPhoneItems(source: source, lifecycle: found.lifecycle, directories: [found.url])
        }
    }

    func summary(for source: MobileSegmentSource) -> MobileSegmentSourceSummary {
        guard self.guardStorageAvailable() else {
            return MobileSegmentSourceSummary(
                pendingCount: 0,
                failedCount: 0,
                lastUploadAt: self.lastUploadAt
            )
        }
        return MobileSegmentSourceSummary(
            pendingCount: self.facetPendingCounts[source] ?? 0,
            failedCount: self.facetFailedCounts[source] ?? 0,
            lastUploadAt: self.lastUploadAt
        )
    }

    func primaryPendingCount(for source: MobileSegmentSource) -> Int {
        guard self.guardStorageAvailable() else { return 0 }
        return self.primaryPendingCounts[source] ?? 0
    }

    nonisolated static let failedSegmentExportLimit = 20

    /// The failed segments the owner sees as needing attention, newest first, with what each
    /// recorded about why: the move's `failure.json`, then each source's own resolution. Ids are
    /// cut to the 8 characters the journal-event rows print, so the two can be read together.
    func failedSegmentDiagnostics() async -> [String] {
        guard self.storageDisabledReason == nil else { return [] }
        let rootURL = self.store.rootURL
        return await Task.detached(priority: .userInitiated) {
            Self.failedSegmentLines(rootURL: rootURL, limit: Self.failedSegmentExportLimit)
        }.value
    }

    nonisolated static func failedSegmentLines(rootURL: URL, limit: Int) -> [String] {
        let fileManager = FileManager()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let failedDir = rootURL.appendingPathComponent(MobileSegmentLifecycle.failed.rawValue, isDirectory: true)
        let uploadedTombstonesDir = rootURL
            .appendingPathComponent("tombstones", isDirectory: true)
            .appendingPathComponent("uploaded", isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: failedDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        struct Row {
            let id: String
            let startedAt: Date?
            let line: String
        }
        let formatter = ISO8601DateFormatter()
        var rows: [Row] = []
        for directory in entries where (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard let segmentID = UUID(uuidString: directory.lastPathComponent) else { continue }
            let tombstone = uploadedTombstonesDir.appendingPathComponent("\(segmentID.uuidString).json", isDirectory: false)
            guard !fileManager.fileExists(atPath: tombstone.path) else { continue }

            let id = String(segmentID.uuidString.prefix(8))
            var parts = ["failed segment \(id)"]
            let manifest = (try? Data(contentsOf: directory.appendingPathComponent("manifest.json", isDirectory: false)))
                .flatMap { try? decoder.decode(MobileSegmentManifest.self, from: $0) }
            if let startedAt = manifest?.startedAt {
                parts.append("started=\(formatter.string(from: startedAt))")
            }
            if let failure = (try? Data(contentsOf: directory.appendingPathComponent("failure.json", isDirectory: false)))
                .flatMap({ try? decoder.decode(MobileSegmentFailureSidecar.self, from: $0) }) {
                parts.append("stage=\(failure.stage) reason=\"\(JournalEventStore.exportMessage(failure.reason))\" attempts=\(failure.attemptCount)")
                if let status = failure.httpStatus { parts.append("http=\(status)") }
                if let transport = failure.transportError {
                    parts.append("transport=\"\(JournalEventStore.exportMessage(transport))\"")
                }
            } else {
                parts.append("no failure record")
            }
            if let manifest {
                for source in manifest.declaredSources {
                    let resolution = manifest.resolution(for: source)
                    var facet = "\(source.rawValue)=\(resolution.state.rawValue)"
                    if let reason = resolution.reason { facet += " (\(JournalEventStore.exportMessage(reason)))" }
                    if let stage = resolution.stage { facet += " stage=\(stage)" }
                    parts.append(facet)
                }
            }
            rows.append(Row(id: id, startedAt: manifest?.startedAt, line: parts.joined(separator: " ")))
        }
        rows.sort { ($0.startedAt ?? .distantPast, $0.id) > ($1.startedAt ?? .distantPast, $1.id) }
        var lines = rows.prefix(limit).map(\.line)
        if rows.count > limit {
            lines.append("failed segments: \(limit) of \(rows.count) listed")
        }
        return lines
    }

    nonisolated static func scanStoreCounts(rootURL: URL) -> MobileSegmentStoreCounts {
        let fileManager = FileManager()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let uploadedTombstonesDir = rootURL
            .appendingPathComponent("tombstones", isDirectory: true)
            .appendingPathComponent("uploaded", isDirectory: true)

        func listDirectories(for lifecycle: MobileSegmentLifecycle) -> [URL] {
            let directory = rootURL.appendingPathComponent(lifecycle.rawValue, isDirectory: true)
            guard fileManager.fileExists(atPath: directory.path) else { return [] }
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            return entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }

        func isDeliveredResidue(_ directory: URL) -> Bool {
            guard let segmentID = UUID(uuidString: directory.lastPathComponent) else { return false }
            let tombstoneURL = uploadedTombstonesDir.appendingPathComponent("\(segmentID.uuidString).json", isDirectory: false)
            return fileManager.fileExists(atPath: tombstoneURL.path)
        }

        var counts = MobileSegmentStoreCounts()
        counts.open = Set([.active, .failed].flatMap(listDirectories(for:)).compactMap { UUID(uuidString: $0.lastPathComponent) })
        for lifecycle in [MobileSegmentLifecycle.pending, .failed] {
            for directory in listDirectories(for: lifecycle) where !isDeliveredResidue(directory) {
                let manifestURL = directory.appendingPathComponent("manifest.json", isDirectory: false)
                let manifest = (try? Data(contentsOf: manifestURL))
                    .flatMap { try? decoder.decode(MobileSegmentManifest.self, from: $0) }
                switch lifecycle {
                case .pending:
                    guard let manifest, manifest.isFullyResolved, !manifest.hasFinalizeFailure else { continue }
                    let finalizedPendingSources = MobileSegmentSource.allCases.filter {
                        manifest.resolution(for: $0).state == .finalizedArtifact
                    }
                    if let primary = MobileSegmentSource.primary(among: finalizedPendingSources) {
                        for source in finalizedPendingSources {
                            counts.facetPending[source, default: 0] += 1
                        }
                        counts.pendingCount += 1
                        counts.primaryPending[primary, default: 0] += 1
                    }
                case .failed:
                    counts.failedCount += 1
                    let failureURL = directory.appendingPathComponent("failure.json", isDirectory: false)
                    if fileManager.fileExists(atPath: failureURL.path),
                       let data = try? Data(contentsOf: failureURL),
                       let failure = try? decoder.decode(MobileSegmentFailureSidecar.self, from: data),
                       Self.finalizeFailureStages.contains(failure.stage)
                    {
                        counts.finalizeFailedCount += 1
                    }
                    guard let manifest else { continue }
                    for source in MobileSegmentSource.allCases {
                        let resolution = manifest.resolution(for: source)
                        guard resolution.state == .finalizedArtifact || resolution.state == .failedToFinalize else { continue }
                        counts.facetFailed[source, default: 0] += 1
                    }
                case .active:
                    break
                }
            }
        }
        return counts
    }

    private func applyStoreCounts(_ counts: MobileSegmentStoreCounts) {
        self.pendingCount = counts.pendingCount
        self.failedCount = counts.failedCount
        self.finalizeFailedCount = counts.finalizeFailedCount
        self.facetPendingCounts = counts.facetPending
        self.facetFailedCounts = counts.facetFailed
        self.primaryPendingCounts = counts.primaryPending
        if !self.uncheckedRecordings.isSubset(of: counts.open) {
            self.uncheckedRecordings.formIntersection(counts.open)
        }
    }

    private func resetDisabledCounts() {
        self.countsGeneration &+= 1
        self.applyStoreCounts(.empty)
    }

    func refreshCounts() {
        guard self.storageDisabledReason == nil else {
            self.resetDisabledCounts()
            return
        }
        if self.deferredCountRefreshDepth > 0 {
            self.hasDeferredCountRefresh = true
            return
        }
        self.countsGeneration &+= 1
        self.hasDeferredCountRefresh = false
        self.applyStoreCounts(self.scanCounts(self.store.rootURL))
    }

    /// Recomputes cached store counts off the main thread without blocking the caller.
    func scheduleRefreshCounts() {
        guard self.storageDisabledReason == nil else {
            self.resetDisabledCounts()
            return
        }
        self.countsGeneration &+= 1
        let generation = self.countsGeneration
        self.hasDeferredCountRefresh = false
        let rootURL = self.store.rootURL
        let scan = self.scanCounts
        self.countsRefreshTask = Task { @MainActor [weak self] in
            let counts = await Task.detached(priority: .userInitiated) {
                scan(rootURL)
            }.value
            guard let self, generation == self.countsGeneration else { return }
            self.applyStoreCounts(counts)
        }
    }

    /// Recomputes cached store counts off the main thread, waiting until the counts scan finishes.
    /// Runs even when the caller task is cancelled.
    func refreshCountsAsync() async {
        guard self.storageDisabledReason == nil else {
            self.resetDisabledCounts()
            return
        }
        self.countsGeneration &+= 1
        let generation = self.countsGeneration
        self.hasDeferredCountRefresh = false
        let rootURL = self.store.rootURL
        let scan = self.scanCounts
        let task = Task { @MainActor [weak self] in
            let counts = await Task.detached(priority: .userInitiated) {
                scan(rootURL)
            }.value
            guard let self, generation == self.countsGeneration else { return }
            self.applyStoreCounts(counts)
        }
        self.countsRefreshTask = task
        await task.value
    }

    func waitForCountsRefreshForTesting() async {
        await self.countsRefreshTask?.value
    }

    private func pruneJournalEventsOffMain() async {
        let events = self.journalEvents
        let now = self.clock.now()
        let prune = self.pruneJournalEvents
        await Task.detached(priority: .utility) {
            prune(events, now)
        }.value
    }

    private func acquireResumeSlot() async -> Bool {
        if Task.isCancelled { return false }
        if !self.isResumingFromDisk {
            self.isResumingFromDisk = true
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if !self.isResumingFromDisk {
                    self.isResumingFromDisk = true
                    continuation.resume(returning: true)
                    return
                }
                self.resumeWaiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelResumeWaiter(id: waiterID)
            }
        }
    }

    private func cancelResumeWaiter(id: UUID) {
        guard let index = self.resumeWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = self.resumeWaiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    private func releaseResumeSlot() {
        if !self.resumeWaiters.isEmpty {
            let next = self.resumeWaiters.removeFirst()
            next.continuation.resume(returning: true)
            self.onResumeSlotHandedOff?()
        } else {
            self.isResumingFromDisk = false
        }
    }

    func migrateLegacyMobileItems(
        locationCacheRootURL: URL? = nil
    ) async {
        guard self.guardStorageAvailable() else { return }
        self.deferredCountRefreshDepth += 1
        var exitedDeferredScope = false
        defer {
            if !exitedDeferredScope {
                exitedDeferredScope = true
                self.deferredCountRefreshDepth -= 1
                if self.deferredCountRefreshDepth == 0 && self.hasDeferredCountRefresh {
                    self.scheduleRefreshCounts()
                }
            }
        }
        let fileManager = FileManager.default
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
        let locationRoot = locationCacheRootURL ?? caches?.appendingPathComponent("Location", isDirectory: true)

        if let locationRoot {
            await self.migrateLegacyLocationItems(root: locationRoot, fileManager: fileManager)
            if Task.isCancelled {
                exitedDeferredScope = true
                self.deferredCountRefreshDepth -= 1
                if self.deferredCountRefreshDepth == 0 && self.hasDeferredCountRefresh {
                    await self.refreshCountsAsync()
                }
                return
            }
        }
        exitedDeferredScope = true
        self.deferredCountRefreshDepth -= 1
        await self.resumeFromDisk()
        if self.deferredCountRefreshDepth == 0 && self.hasDeferredCountRefresh {
            await self.refreshCountsAsync()
        }
    }

    func reconcileActiveSegments() async throws {
        try await self.reconcileActiveSegments(pruneJournalEvents: true)
    }

    private func reconcileActiveSegments(pruneJournalEvents: Bool) async throws {
        guard self.guardStorageAvailable() else { return }
        if self.isReconcilingActive {
            self.needsFollowUpReconcileActive = true
            return
        }
        self.isReconcilingActive = true
        defer { self.isReconcilingActive = false }

        var shouldPrune = pruneJournalEvents
        repeat {
            self.needsFollowUpReconcileActive = false
            try await self.performReconcileActiveSegments(pruneJournalEvents: shouldPrune)
            shouldPrune = true
        } while self.needsFollowUpReconcileActive && !Task.isCancelled
    }
}

private extension MobileSegmentUploader {
    func guardStorageAvailable() -> Bool {
        guard self.storageDisabledReason != nil else { return true }
        return false
    }

    func requireStorageAvailable() throws {
        guard let storageDisabledReason else { return }
        throw MobileSegmentUploaderError.storageUnavailable(storageDisabledReason)
    }

    func writeLocationArtifact(
        batch: LocationSegmentBatch,
        directory: URL,
        endedAt: Date,
        reason: String?,
        manifest: inout MobileSegmentManifest
    ) throws {
        let frozen = try MobileSegmentLocationWriter.freeze(batch)
        let target = self.store.locationURL(in: directory)
        try self.store.writeData(frozen.data, to: target)
        let resolution = MobileSegmentSourceResolution(
            state: .finalizedArtifact,
            artifactFilename: target.lastPathComponent,
            bytes: self.store.fileSize(at: target),
            startedAt: batch.segmentStart,
            endedAt: endedAt,
            durationS: MobileSegmentDuration.bounded(container: nil, elapsed: TimeInterval(batch.coveredSeconds)),
            reason: reason,
            fixCount: frozen.fixCount
        )
        try self.store.writeOutcome(resolution, source: .location, manifest: &manifest, in: directory, now: endedAt)
        self.store.intake?.recordLocation(
            segmentID: manifest.segmentID,
            readings: Self.intakeReadings(batch),
            now: endedAt
        )
        self.removeLocationLiveFiles(in: directory)
    }

    private static func intakeReadings(_ batch: LocationSegmentBatch) -> [SourceIntakeReading] {
        let fixes = batch.fixes.map {
            SourceIntakeReading(time: $0.t, latitude: $0.lat, longitude: $0.lon, horizontalAccuracy: $0.hAcc, isFix: true)
        }
        let visits = batch.visits.map {
            SourceIntakeReading(time: $0.arrival, latitude: $0.lat, longitude: $0.lon, horizontalAccuracy: $0.hAcc, isFix: false)
        }
        return fixes + visits
    }

    func removeLocationLiveFiles(in directory: URL) {
        self.store.removeIfExists(self.store.locationPartURL(in: directory))
        self.store.removeIfExists(self.store.locationLivenessURL(in: directory))
    }

    func removeLocationLocalFiles(in directory: URL) {
        self.store.removeIfExists(self.store.locationURL(in: directory))
        self.removeLocationLiveFiles(in: directory)
    }

    func writeLocationRemoved(
        segmentID: UUID,
        directory: URL,
        manifest: inout MobileSegmentManifest,
        now: Date,
        reason: String
    ) throws {
        self.removeLocationLocalFiles(in: directory)
        let resolution = MobileSegmentSourceResolution(
            state: .removed,
            reason: reason,
            lastAttemptAt: now
        )
        try self.store.writeOutcome(resolution, source: .location, manifest: &manifest, in: directory, now: now)
        mobileSegmentUploadLog.info("location facet removed segment=\(segmentID.uuidString, privacy: .public) reason=\(reason, privacy: .public)")
    }

    func writeLocationArtifactOutcome(
        segmentID: UUID,
        directory: URL,
        manifest: inout MobileSegmentManifest,
        now: Date
    ) throws {
        let locationURL = self.store.locationURL(in: directory)
        let header = try? MobileSegmentLocationWriter.loadSnapshotHeader(from: self.store.readData(at: locationURL))
        let resolution = MobileSegmentSourceResolution(
            state: .finalizedArtifact,
            artifactFilename: locationURL.lastPathComponent,
            bytes: self.store.fileSize(at: locationURL),
            startedAt: manifest.startedAt,
            endedAt: now,
            durationS: MobileSegmentDuration.bounded(container: nil, elapsed: now.timeIntervalSince(manifest.startedAt)),
            fixCount: header?.fixCount
        )
        try self.store.writeOutcome(resolution, source: .location, manifest: &manifest, in: directory, now: now)
        if let data = try? self.store.readData(at: locationURL) {
            self.store.intake?.recordLocation(
                segmentID: segmentID,
                readings: MobileSegmentLocationWriter.intakeReadings(from: data),
                now: now
            )
        }
        self.removeLocationLiveFiles(in: directory)
        mobileSegmentUploadLog.info("location canonical artifact recovered segment=\(segmentID.uuidString, privacy: .public)")
    }

    func readLocationLiveness(segmentID: UUID, directory: URL) -> MobileSegmentLocationSegmentLiveness? {
        let livenessURL = self.store.locationLivenessURL(in: directory)
        guard self.store.fileExists(livenessURL),
              let data = try? self.store.readData(at: livenessURL),
              let liveness = try? MobileSegmentLocationWriter.decoder().decode(
                MobileSegmentLocationSegmentLiveness.self,
                from: data
              ),
              liveness.segmentID == segmentID
        else {
            return nil
        }
        return liveness
    }

    func hasFreshLocationLiveness(segmentID: UUID, directory: URL, now: Date) -> Bool {
        guard let liveness = self.readLocationLiveness(segmentID: segmentID, directory: directory) else {
            return false
        }
        return MobileSegmentLocationLivenessPolicy.isFresh(lastSeenAt: liveness.lastSeenAt, now: now)
    }

    func recoverLocationLive(
        segmentID: UUID,
        directory: URL,
        manifest: inout MobileSegmentManifest,
        now: Date
    ) throws {
        let partURL = self.store.locationPartURL(in: directory)
        let data = try self.store.readData(at: partURL)
        let recovered: MobileSegmentLocationWriter.RecoveredLiveLocation
        do {
            recovered = try MobileSegmentLocationWriter.recoverLiveLocation(segmentID: segmentID, from: data)
        } catch {
            mobileSegmentUploadLog.error("location live recovery corrupt segment=\(segmentID.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
            try self.writeLocationRemoved(
                segmentID: segmentID,
                directory: directory,
                manifest: &manifest,
                now: now,
                reason: "location_live_corrupt"
            )
            return
        }

        let liveness = self.readLocationLiveness(segmentID: segmentID, directory: directory)
        let endedAt = liveness.map { max($0.lastSeenAt, recovered.latestRecordAt) } ?? recovered.latestRecordAt
        let batch = recovered.batch(endedAt: endedAt)
        let reason = recovered.droppedLineCount == 0 ? nil : "location_live_partial_salvage"
        if recovered.droppedLineCount > 0 {
            mobileSegmentUploadLog.info("location live partial salvage segment=\(segmentID.uuidString, privacy: .public) dropped_lines=\(recovered.droppedLineCount, privacy: .public)")
        }
        try self.recordLocationFinalized(segmentID: segmentID, directory: directory, batch: batch, endedAt: endedAt, reason: reason)
        manifest = try self.store.readManifest(in: directory)
        mobileSegmentUploadLog.info("location live recovered segment=\(segmentID.uuidString, privacy: .public)")
    }

    func migrateLegacyLocationItems(root: URL, fileManager: FileManager) async {
        guard fileManager.fileExists(atPath: root.path) else { return }
        for legacyState in ["pending", "failed"] {
            let directory = root.appendingPathComponent(legacyState, isDirectory: true)
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for locationURL in entries where locationURL.pathExtension == "jsonl" {
                guard !Task.isCancelled else { return }
                await self.cooperator.step()
                guard !Task.isCancelled else { return }
                do {
                    try self.migrateLegacyLocationItem(locationURL: locationURL, fileManager: fileManager)
                } catch {
                    mobileSegmentUploadLog.error("legacy location migration skipped \(locationURL.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    func migrateLegacyLocationItem(locationURL: URL, fileManager: FileManager) throws {
        let parsed = self.parseLegacyLocationFilename(locationURL)
        let data = try Data(contentsOf: locationURL)
        let header = try? MobileSegmentLocationWriter.loadSnapshotHeader(from: data)
        let fileID = locationURL.deletingPathExtension().lastPathComponent
        let segmentID = self.legacySegmentID(kind: "location", key: fileID)
        if self.hasDurableBundle(segmentID: segmentID, source: .location) {
            try fileManager.removeItem(at: locationURL)
            mobileSegmentUploadLog.info("legacy location already migrated \(locationURL.lastPathComponent, privacy: .public)")
            return
        }
        if let found = self.store.findDirectory(segmentID: segmentID) {
            mobileSegmentUploadLog.error("legacy location migration collision \(segmentID.uuidString, privacy: .public) lifecycle=\(found.lifecycle.rawValue, privacy: .public)")
            throw MobileSegmentStoreError.destinationCollision(segmentID: segmentID, lifecycle: found.lifecycle)
        }
        let activeDirectory = try self.createSingleSourceMigrationBundle(
            segmentID: segmentID,
            source: .location,
            startedAt: parsed.startedAt,
            duration: parsed.duration,
            day: parsed.day,
            segment: parsed.segment,
            lifecycle: .pending,
            tz: parsed.tz,
            utcOffsetSeconds: parsed.utcOffsetSeconds
        )
        let target = self.store.locationURL(in: activeDirectory)
        try self.store.copyOrReplaceItem(at: locationURL, to: target)
        var manifest = try self.store.readManifest(in: activeDirectory)
        let resolution = MobileSegmentSourceResolution(
            state: .finalizedArtifact,
            artifactFilename: target.lastPathComponent,
            bytes: self.store.fileSize(at: target),
            startedAt: parsed.startedAt,
            endedAt: parsed.startedAt.addingTimeInterval(parsed.duration),
            durationS: parsed.duration,
            fixCount: header?.fixCount
        )
        try self.store.writeOutcome(resolution, source: .location, manifest: &manifest, in: activeDirectory, now: self.clock.now())
        try self.finishMigratedBundle(segmentID: segmentID, activeDirectory: activeDirectory, lifecycle: .pending)
        try fileManager.removeItem(at: locationURL)
        mobileSegmentUploadLog.info("legacy location migrated \(locationURL.lastPathComponent, privacy: .public)")
    }

    func createSingleSourceMigrationBundle(
        segmentID: UUID,
        source: MobileSegmentSource,
        startedAt: Date,
        duration: TimeInterval,
        day: String,
        segment: String,
        lifecycle: MobileSegmentLifecycle,
        tz: String? = nil,
        utcOffsetSeconds: Int? = nil
    ) throws -> URL {
        var manifest = MobileSegmentManifest(
            segmentID: segmentID,
            startedAt: startedAt,
            openedWithSources: Set([source]),
            activeSourceSetVersion: 0,
            tz: tz,
            utcOffsetSeconds: utcOffsetSeconds
        )
        manifest.day = day
        manifest.segment = segment
        manifest.endedAt = startedAt.addingTimeInterval(duration)
        manifest.durationS = duration
        manifest.upload = lifecycle == .failed ? .failed : .pending
        let directory = try self.store.createActive(manifest: manifest)
        return directory
    }

    func finishMigratedBundle(
        segmentID: UUID,
        activeDirectory: URL,
        lifecycle: MobileSegmentLifecycle
    ) throws {
        _ = try self.store.move(segmentID: segmentID, from: .active, to: lifecycle)
        self.refreshCounts()
    }

    func parseLegacyLocationFilename(_ url: URL) -> (day: String, segment: String, startedAt: Date, duration: TimeInterval, tz: String?, utcOffsetSeconds: Int?) {
        let fileID = url.deletingPathExtension().lastPathComponent
        let parts = fileID.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let now = self.clock.now()
        let zone = TimeZone.current
        var didFormat = false

        let day: String
        if let first = parts.first {
            day = String(first)
        } else {
            day = Self.dayString(for: now, timeZone: zone)
            didFormat = true
        }

        let segment: String
        if parts.count == 2 {
            segment = String(parts[1])
        } else {
            segment = ChunkSidecar.segmentString(for: now, durationSeconds: 1, timeZone: zone)
            didFormat = true
        }

        let segmentParts = segment.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
        let duration = segmentParts.count == 2 ? TimeInterval(Int(segmentParts[1]) ?? 1) : 1
        let startedAt = self.date(day: day, segment: segment) ?? now
        let tz: String?
        let utcOffsetSeconds: Int?
        if didFormat {
            let stamp = SegmentTimeZoneStamp(timeZone: zone, startedAt: startedAt)
            tz = stamp.tz
            utcOffsetSeconds = stamp.utcOffsetSeconds
        } else {
            tz = nil
            utcOffsetSeconds = nil
        }
        return (day, segment, startedAt, max(duration, 1), tz, utcOffsetSeconds)
    }

    func date(day: String, segment: String) -> Date? {
        let time = segment.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "000000"
        guard day.count == 8, time.count == 6 else { return nil }
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = .current
        components.year = Int(day.prefix(4))
        components.month = Int(day.dropFirst(4).prefix(2))
        components.day = Int(day.suffix(2))
        components.hour = Int(time.prefix(2))
        components.minute = Int(time.dropFirst(2).prefix(2))
        components.second = Int(time.suffix(2))
        return components.calendar?.date(from: components)
    }

    func fileDate(_ url: URL, fileManager: FileManager) -> Date? {
        if let override = self.testFileDateOverride {
            return override(url)
        }
        return (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
    }

    func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    func hasDurableBundle(segmentID: UUID, source: MobileSegmentSource) -> Bool {
        guard let found = self.store.findDirectory(segmentID: segmentID),
              found.lifecycle != .active,
              let manifest = try? self.store.readManifest(in: found.url)
        else { return false }
        return manifest.resolution(for: source).state == .finalizedArtifact
    }

    func legacySegmentID(kind: String, key: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("mobile-segment:\(kind):\(key)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5],
            bytes[6], bytes[7],
            bytes[8], bytes[9],
            bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    func enqueuePendingSegmentIntoTransfer(segmentID: UUID) async {
        guard self.guardStorageAvailable() else { return }
        guard self.enqueuingSegmentIDs.insert(segmentID).inserted else { return }
        defer { self.enqueuingSegmentIDs.remove(segmentID) }

        let directory = self.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        guard self.store.fileExists(directory) else { return }
        // A delivered segment's leftover directory is retired, never sent again.
        guard !self.isDeliveredResidue(segmentID: segmentID) else { return }

        var manifest: MobileSegmentManifest
        do {
            manifest = try self.store.readManifest(in: directory)
        } catch {
            self.quarantinePendingDirectory(directory, reason: AppStrings.ios_transfer_manifestunreadable())
            self.refreshCounts()
            return
        }

        do {
            guard manifest.isFullyResolved else {
                let now = self.clock.now()
                for source in manifest.declaredSources where !manifest.resolution(for: source).state.isTerminal {
                    let resolution = MobileSegmentSourceResolution(
                        state: .failedToFinalize,
                        reason: AppStrings.ios_transfer_enqueuependingsegmentintotransfer(),
                        stage: "schedule-gate",
                        lastAttemptAt: now
                    )
                    try self.store.writeOutcome(resolution, source: source, manifest: &manifest, in: directory, now: now)
                    manifest = try self.store.readManifest(in: directory)
                }
                try self.failPendingSegment(
                    segmentID: segmentID,
                    reason: AppStrings.ios_transfer_enqueuependingsegmentintotransfer(),
                    stage: "schedule-gate"
                )
                return
            }

            if manifest.hasFinalizeFailure || self.wasRecovered(manifest, in: directory, lifecycle: .pending) {
                do {
                    let result = try await self.resolveFinalizeFailure(segmentID: segmentID, directory: directory, lifecycle: .pending)
                    switch result {
                    case .repend:
                        manifest = try self.store.readManifest(in: directory)
                    case .retired, .deferred:
                        return
                    }
                } catch {
                    let diagnostic = AppStrings.ios_transfer_diagnostic5("\(segmentID.uuidString)")
                    self.noteError(diagnostic)
                    mobileSegmentUploadLog.error("\(diagnostic, privacy: .public)")
                    return
                }
            }

            if self.syncTopLevelAudioDurationAndSegment(manifest: &manifest) {
                try self.store.writeManifest(manifest, in: directory)
            }

            let declaredParts = try self.declaredTransferParts(
                manifest: manifest,
                directory: directory,
                segmentID: segmentID
            )
            guard !declaredParts.isEmpty else { return }
            guard let transferEngine else { throw MobileSegmentUploaderError.transferEngineUnavailable }

            let payloadParts = declaredParts.map(\.descriptor)
            let transferManifest = ObserverAudioTransferEnqueuer.makeMobileSegmentManifest(
                itemID: segmentID,
                manifest: manifest,
                now: self.clock.now(),
                sources: declaredParts.map(\.source),
                payloadParts: payloadParts
            )
            let tempName = "\(segmentID.uuidString)-\(UUID().uuidString)"
            let tempDirectory = self.transferEnqueueTempRoot()
                .appendingPathComponent(tempName, isDirectory: true)
            Self.activeTransferEnqueueTempNames.insert(tempName)
            defer {
                Self.removeTransferEnqueueTempItem(at: tempDirectory)
                Self.activeTransferEnqueueTempNames.remove(tempName)
            }
            try self.copyDeclaredParts(declaredParts, into: tempDirectory)
            var payloadFileURLs: [String: URL] = [:]
            for part in declaredParts {
                payloadFileURLs[part.descriptor.partID] = tempDirectory
                    .appendingPathComponent(part.descriptor.relativePath, isDirectory: false)
            }
            if let onBeforeTransferEnqueue = self.onBeforeTransferEnqueue {
                await onBeforeTransferEnqueue(tempDirectory)
            }
            if let error = self.testEnqueueError {
                self.testEnqueueError = nil
                throw error
            }
            _ = try await transferEngine.enqueueIfAbsent(
                manifest: transferManifest,
                equivalentObserverSegmentID: segmentID,
                payloadFileURLs: payloadFileURLs
            )
            try self.removeSegmentDirectory(directory, segmentID: segmentID, captureAt: manifest.startedAt, now: self.clock.now())
            if manifest.audio.reason == "audio_undecodable_container" {
                self.emitUndecodableAudioDiagnostic(segmentID: segmentID, manifest: manifest)
            }
        } catch {
            let diagnostic = AppStrings.ios_transfer_diagnostic2("\(segmentID.uuidString)")
            self.noteError(diagnostic)
            mobileSegmentUploadLog.error("\(diagnostic, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        self.refreshCounts()
    }

    /// The broadcast's own audio becomes the segment's audio when the phone produced none: phone audio
    /// was not declared, or it resolved with nothing to deliver. A phone file that failed to finalize
    /// goes to the finalize-failure pile instead. Returns false when the broadcast's audio, or the
    /// promoted file's size, cannot be read; the segment then stays for the next pass.
    private func promoteScreenAudioIfAvailable(
        segmentID: UUID,
        directory: URL,
        manifest: inout MobileSegmentManifest,
        endedAt: Date,
        carried: MobileSegmentCarriedTiming
    ) async throws -> Bool {
        guard manifest.declaredSources.contains(.screencast),
              manifest.resolution(for: .screencast).state.isTerminal
        else {
            return true
        }
        if manifest.audio.state == .finalizedArtifact,
           manifest.audio.reason != MobileSegmentManifest.promotedScreenAudioReason {
            self.retireDuplicateScreenAudio(segmentID: segmentID, directory: directory, captureAt: manifest.startedAt, now: endedAt)
            return true
        }
        guard Self.screenAudioMayStandIn(for: manifest.resolution(for: .audio).state) else {
            if manifest.audio.state == .finalizedArtifact {
                // Standing in since a pass that ended before the segment moved on.
                self.timing(carried, orFrom: manifest.audio.durationS, in: manifest).apply(to: &manifest)
            }
            return true
        }
        let audioURL = self.store.audioURL(in: directory)
        let screenAudioPartURL = self.store.screenAudioPartURL(in: directory)
        guard let foundURL = [audioURL, self.store.screenAudioURL(in: directory), screenAudioPartURL].first(where: self.store.fileExists)
        else { return true }

        let isPart = foundURL == screenAudioPartURL
        let probe = await MobileSegmentDuration.probeContainer(at: foundURL)
        // Another pass may have taken it over meanwhile. Moving it now would replace that copy.
        guard self.store.fileExists(foundURL), foundURL == audioURL || !self.store.fileExists(audioURL) else { return false }
        switch probe {
        case .unreadable where isPart || (carried.durationS ?? 0) <= 0:
            // A part may hold nothing, and when nothing else says how long the broadcast ran, its sound has to.
            mobileSegmentUploadLog.notice("screencast audio not readable now, segment waits segment=\(segmentID.uuidString, privacy: .public)")
            return false
        case .unplayable where isPart:
            let removal = try self.prepareScreenRemoval(
                urls: [screenAudioPartURL],
                source: .screenAudio,
                reason: "screencast_unplayable_part",
                segmentID: segmentID,
                captureAt: manifest.startedAt,
                now: endedAt
            )
            if removal == .proceed {
                self.store.removeIfExists(screenAudioPartURL)
                mobileSegmentUploadLog.info("screencast audio unplayable part discarded segment=\(segmentID.uuidString, privacy: .public)")
            }
            return true
        case .playable, .unplayable, .unreadable:
            break
        }
        if foundURL != audioURL {
            try self.store.moveOrReplaceItem(at: foundURL, to: audioURL)
        }

        guard let bytes = self.store.fileSize(at: audioURL) else {
            return false
        }
        if bytes > 0 {
            let timing = self.timing(carried, orFrom: probe.seconds, in: manifest)
            manifest = try self.store.readManifest(in: directory)
            timing.apply(to: &manifest)
            // Without a length from the window or the sound, none is recorded: a later pass would name the segment by it.
            let elapsed = (carried.durationS ?? 0) > 0 ? max(0, endedAt.timeIntervalSince(manifest.startedAt)) : nil
            let resolution = manifest.promoteScreenAudio(
                bytes: bytes,
                startedAt: manifest.startedAt,
                endedAt: endedAt,
                durationS: probe.seconds ?? elapsed,
                now: endedAt
            )
            try self.store.writeOutcome(resolution, source: .audio, manifest: &manifest, in: directory, now: endedAt)
            manifest = try self.store.readManifest(in: directory)
            timing.apply(to: &manifest)
        } else if bytes == 0 {
            self.recordDiagnostic(
                segmentID: segmentID,
                source: .audio,
                reason: "audio_empty_promoted",
                captureAt: manifest.startedAt,
                now: endedAt
            )
            self.store.removeIfExists(audioURL)
        }
        return true
    }

    /// Nothing said how long the broadcast ran. The sound that stands in does.
    private func timing(
        _ carried: MobileSegmentCarriedTiming, orFrom soundSeconds: TimeInterval?, in manifest: MobileSegmentManifest
    ) -> MobileSegmentCarriedTiming {
        guard let soundSeconds, (carried.durationS ?? 0) <= 0 else { return carried }
        var named = manifest
        named.segment = carried.segment
        guard self.setLength(soundSeconds, manifest: &named) else { return carried }
        return MobileSegmentCarriedTiming(
            endedAt: named.startedAt.addingTimeInterval(named.durationS ?? 0),
            durationS: named.durationS,
            day: carried.day,
            segment: named.segment
        )
    }

    /// The phone's own audio for this window was delivered, so the broadcast's audio of the same
    /// window is a second copy: a diagnostic, never a loss.
    private func retireDuplicateScreenAudio(segmentID: UUID, directory: URL, captureAt: Date?, now: Date) {
        var urls = [self.store.screenAudioURL(in: directory)]
        urls += (JournalKeptPart.urls(in: directory) ?? []).filter {
            JournalKeptPart.source(forFileName: $0.lastPathComponent) == .screenAudio
        }
        let present = urls.filter { self.store.fileExists($0) }
        guard !present.isEmpty else { return }
        self.recordDiagnostic(segmentID: segmentID, source: .screenAudio, reason: "screen_audio_duplicate", captureAt: captureAt, now: now)
        for url in present {
            self.store.removeIfExists(url)
        }
    }

    static func screenAudioMayStandIn(for phoneAudio: MobileSegmentResolutionState) -> Bool {
        switch phoneAudio {
        case .notDeclared, .noArtifact, .removed:
            true
        default:
            false
        }
    }

    private func isDeliveredResidue(segmentID: UUID) -> Bool {
        self.store.hasTombstone(segmentID: segmentID, kind: "uploaded")
    }

    private func isDeliveredResidue(directory: URL) -> Bool {
        guard let segmentID = UUID(uuidString: directory.lastPathComponent) else { return false }
        return self.isDeliveredResidue(segmentID: segmentID)
    }

    private func retireDeliveredResidue() throws {
        for lifecycle in [MobileSegmentLifecycle.pending, .failed] {
            for directory in try self.store.list(lifecycle) {
                guard let segmentID = UUID(uuidString: directory.lastPathComponent),
                      self.store.hasTombstone(segmentID: segmentID, kind: "uploaded")
                else { continue }
                let captureAt = (try? self.store.readManifest(in: directory))?.startedAt
                do {
                    try self.removeSegmentDirectory(directory, segmentID: segmentID, captureAt: captureAt, now: self.clock.now())
                } catch {
                    // One residue that cannot be retired yet stays for the next pass; the rest of this pass runs.
                    mobileSegmentUploadLog.error(
                        "mobile segment delivered residue kept segment=\(segmentID.uuidString, privacy: .public) lifecycle=\(lifecycle.rawValue, privacy: .public) error=\(String(describing: error), privacy: .public)"
                    )
                    continue
                }
                mobileSegmentUploadLog.notice(
                    "mobile segment retired delivered residue segment=\(segmentID.uuidString, privacy: .public) lifecycle=\(lifecycle.rawValue, privacy: .public)"
                )
            }
        }
    }

    private func retireDeliveredResidue(segmentID: UUID) throws {
        for lifecycle in [MobileSegmentLifecycle.pending, .failed] {
            let directory = self.store.segmentDirectoryURL(lifecycle, segmentID: segmentID)
            let captureAt = (try? self.store.readManifest(in: directory))?.startedAt
            try self.removeSegmentDirectory(directory, segmentID: segmentID, captureAt: captureAt, now: self.clock.now())
        }
    }

    /// The owner dropped these and their own copy is still here: the app ended first, or it couldn't be deleted.
    private func clearSegmentsRemovedByOwner() async {
        guard let transferEngine else { return }
        for lifecycle in [MobileSegmentLifecycle.pending, .failed] {
            for directory in (try? self.store.list(lifecycle)) ?? [] {
                guard let segmentID = UUID(uuidString: directory.lastPathComponent),
                      await transferEngine.isRemovedByOwner(segmentID)
                else { continue }
                self.dropSegment(segmentID: segmentID)
            }
        }
    }

    private func retireTransferOwnedResidue() async {
        guard let transferEngine else { return }
        for lifecycle in [MobileSegmentLifecycle.pending, .failed] {
            guard let directories = try? self.store.list(lifecycle) else { continue }
            for directory in directories {
                guard let segmentID = UUID(uuidString: directory.lastPathComponent),
                      let manifest = try? self.store.readManifest(in: directory),
                      manifest.isFullyResolved,
                      !manifest.hasFinalizeFailure
                else { continue }
                let declaredParts = manifest.declaredSources.compactMap { source -> MobileSegmentDeclaredPart? in
                    guard manifest.resolution(for: source).state == .finalizedArtifact else { return nil }
                    let artifactURL = self.store.artifactURL(in: directory, source: source)
                    guard self.store.fileExists(artifactURL) else { return nil }
                    return MobileSegmentDeclaredPart(
                        source: source,
                        descriptor: self.transferPartDescriptor(for: source),
                        artifactURL: artifactURL
                    )
                }
                guard !declaredParts.isEmpty,
                      declaredParts.count == manifest.declaredSources.filter({
                          manifest.resolution(for: $0).state == .finalizedArtifact
                      }).count
                else { continue }
                let expectedManifest = ObserverAudioTransferEnqueuer.makeMobileSegmentManifest(
                    itemID: segmentID,
                    manifest: manifest,
                    now: self.clock.now(),
                    sources: declaredParts.map(\.source),
                    payloadParts: declaredParts.map(\.descriptor)
                )
                let payloadURLs = Dictionary(uniqueKeysWithValues: declaredParts.map {
                    ($0.descriptor.partID, $0.artifactURL)
                })
                do {
                    let verdict = try await transferEngine.verifyEquivalentOwnership(
                        expectedManifest: expectedManifest,
                        equivalentObserverSegmentID: segmentID,
                        expectedPayloadSourceURLs: payloadURLs
                    )
                    guard verdict == .ownedInQueued || verdict == .ownedInAttention else {
                        if case .conflict = verdict {
                            let diagnostic = AppStrings.ios_transfer_diagnostic8("\(segmentID.uuidString)")
                            self.noteError(diagnostic)
                            mobileSegmentUploadLog.error("\(diagnostic, privacy: .public)")
                        }
                        continue
                    }
                    try self.removeSegmentDirectory(directory, segmentID: segmentID, captureAt: manifest.startedAt, now: self.clock.now())
                    mobileSegmentUploadLog.notice(
                        "mobile segment retired verified transfer-owned residue segment=\(segmentID.uuidString, privacy: .public) lifecycle=\(lifecycle.rawValue, privacy: .public)"
                    )
                } catch {
                    let diagnostic = AppStrings.ios_transfer_diagnostic9("\(segmentID.uuidString)")
                    self.noteError(diagnostic)
                    mobileSegmentUploadLog.error(
                        "\(diagnostic, privacy: .public): \(String(describing: error), privacy: .public)"
                    )
                }
            }
        }
    }

    private func failPendingSegment(segmentID: UUID, reason: String, stage: String) throws {
        let pendingDirectory = self.store.segmentDirectoryURL(.pending, segmentID: segmentID)
        guard self.store.fileExists(pendingDirectory) else { return }
        var manifest = try self.store.readManifest(in: pendingDirectory)
        let now = self.clock.now()
        manifest.upload = .failed
        manifest.updatedAt = now
        try self.store.writeManifest(manifest, in: pendingDirectory)
        try self.store.writeFailure(
            MobileSegmentFailureSidecar(
                reason: reason,
                httpStatus: nil,
                transportError: nil,
                attemptCount: 0,
                stage: stage,
                lastAttemptAt: now
            ),
            in: pendingDirectory
        )
        _ = try self.store.move(segmentID: segmentID, from: .pending, to: .failed)
        self.refreshCounts()
    }

    private func declaredTransferParts(
        manifest: MobileSegmentManifest,
        directory: URL,
        segmentID: UUID
    ) throws -> [MobileSegmentDeclaredPart] {
        var parts: [MobileSegmentDeclaredPart] = []
        var missingSources: [MobileSegmentSource] = []
        for source in manifest.declaredSources where manifest.resolution(for: source).state == .finalizedArtifact {
            let artifactURL = self.store.artifactURL(in: directory, source: source)
            if self.store.fileExists(artifactURL) {
                parts.append(MobileSegmentDeclaredPart(
                    source: source,
                    descriptor: self.transferPartDescriptor(for: source),
                    artifactURL: artifactURL
                ))
            } else {
                missingSources.append(source)
            }
        }
        if let firstMissing = missingSources.first {
            let now = self.clock.now()
            var updatedManifest = manifest
            for missing in missingSources {
                let prior = updatedManifest.resolution(for: missing)
                let resolution = Self.missingArtifactResolution(preserving: prior, now: now)
                try self.store.writeOutcome(resolution, source: missing, manifest: &updatedManifest, in: directory, now: now)
                updatedManifest = try self.store.readManifest(in: directory)
            }
            try self.failPendingSegment(
                segmentID: segmentID,
                reason: AppStrings.ios_transfer_declaredtransferparts("\(firstMissing.rawValue)"),
                stage: "schedule-gate"
            )
            return []
        }
        return parts
    }

    private static func missingArtifactResolution(
        preserving prior: MobileSegmentSourceResolution,
        now: Date
    ) -> MobileSegmentSourceResolution {
        MobileSegmentSourceResolution(
            state: .failedToFinalize,
            artifactFilename: prior.artifactFilename,
            bytes: prior.bytes,
            startedAt: prior.startedAt,
            endedAt: prior.endedAt,
            durationS: prior.durationS,
            reason: "missing_artifact",
            stage: "schedule-gate",
            lastAttemptAt: now,
            mode: prior.mode,
            fixCount: prior.fixCount
        )
    }

    private static func hadProvenFinalizedMedia(_ resolution: MobileSegmentSourceResolution) -> Bool {
        resolution.reason == "missing_artifact" && ((resolution.bytes ?? 0) > 0 || (resolution.durationS ?? 0) > 0)
    }

    private func transferPartDescriptor(for source: MobileSegmentSource) -> TransferPayloadPartDescriptor {
        switch source {
        case .audio:
            ObserverAudioTransferEnqueuer.audioPart()
        case .location:
            ObserverAudioTransferEnqueuer.locationPart()
        case .screencast:
            ObserverAudioTransferEnqueuer.screencastPart()
        }
    }

    private func copyDeclaredParts(_ parts: [MobileSegmentDeclaredPart], into tempDirectory: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        for part in parts {
            let destination = tempDirectory.appendingPathComponent(part.descriptor.relativePath, isDirectory: false)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.copyItem(at: part.artifactURL, to: destination)
            guard try Data(contentsOf: part.artifactURL) == Data(contentsOf: destination) else {
                throw MobileSegmentUploaderError.copyVerificationFailed(part.artifactURL)
            }
        }
    }

    private func transferEnqueueTempRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(mobileSegmentTransferTempRootName, isDirectory: true)
    }

    private static func isFileNotFoundError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError)
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT))
        {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return Self.isFileNotFoundError(underlying)
        }
        return false
    }

    private static func removeTransferEnqueueTempItem(at url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            if !Self.isFileNotFoundError(error) {
                mobileSegmentUploadLog.error(
                    "mobile segment temp cleanup failed source=\(url.path, privacy: .public): \(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    private func sweepStaleTransferEnqueueTemps() {
        let fileManager = FileManager.default
        let root = self.transferEnqueueTempRoot()
        guard fileManager.fileExists(atPath: root.path) else { return }
        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            if !Self.isFileNotFoundError(error) {
                mobileSegmentUploadLog.error(
                    "mobile segment temp sweep failed source=\(root.path, privacy: .public): \(String(describing: error), privacy: .public)"
                )
            }
            return
        }
        for child in children {
            if Self.activeTransferEnqueueTempNames.contains(child.lastPathComponent) {
                continue
            }
            Self.removeTransferEnqueueTempItem(at: child)
        }
        guard Self.activeTransferEnqueueTempNames.isEmpty else { return }
        do {
            let remaining = try fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: []
            )
            guard remaining.isEmpty else { return }
            try fileManager.removeItem(at: root)
        } catch {
            if !Self.isFileNotFoundError(error) {
                mobileSegmentUploadLog.error(
                    "mobile segment temp sweep failed source=\(root.path, privacy: .public): \(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    private func quarantinePendingDirectory(_ directory: URL, reason: String) {
        let quarantineRoot = MobileSegmentTransferSpoolMigrator.quarantineRootURL(
            appGroupRootURL: self.store.rootURL.deletingLastPathComponent()
        )
        _ = MobileSegmentTransferSpoolMigrator.quarantine(
            directory,
            quarantineRootURL: quarantineRoot,
            diagnosticLog: self.diagnosticLog,
            reason: reason,
            fileManager: .default
        )
    }

    private static let youngMissingAudioDeferralWindow: TimeInterval = 60

    private func sweepLegacyScreencastLeases() {
        let leasesDirectory = self.store.rootURL
            .appendingPathComponent("screencast", isDirectory: true)
            .appendingPathComponent("leases", isDirectory: true)
        try? FileManager.default.removeItem(at: leasesDirectory)
    }

    private func performReconcileActiveSegments(pruneJournalEvents: Bool = true) async throws {
        if pruneJournalEvents {
            await self.pruneJournalEventsOffMain()
            guard !Task.isCancelled else { return }
        }
        self.sweepLegacyScreencastLeases()
        let active = try self.store.list(.active)

        for directory in active {
            guard !Task.isCancelled else { return }
            guard let segmentID = UUID(uuidString: directory.lastPathComponent) else { continue }
            let manifestURL = self.store.manifestURL(in: directory)
            if !self.store.fileExists(manifestURL) {
                let windowURL = MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: directory)
                let livenessURL = MobileSegmentScreencastPaths.screenLivenessURL(inSegmentDirectory: directory)
                if self.store.fileExists(windowURL),
                   let sidecar = try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: windowURL) {
                    if segmentID == self.heldScreencastAdoptionSkipSegmentID?() {
                        continue
                    }
                    let zone = TimeZone.current
                    let day = MobileSegmentUploader.dayString(for: sidecar.startedAt, timeZone: zone)
                    let segment = ChunkSidecar.segmentString(for: sidecar.startedAt, durationSeconds: 300, timeZone: zone)
                    let stamp = SegmentTimeZoneStamp(timeZone: zone, startedAt: sidecar.startedAt)
                    let manifest = MobileSegmentManifest(
                        segmentID: segmentID,
                        startedAt: sidecar.startedAt,
                        openedWithSources: [.screencast],
                        activeSourceSetVersion: Int(sidecar.revision),
                        day: day,
                        segment: segment,
                        tz: stamp.tz,
                        utcOffsetSeconds: stamp.utcOffsetSeconds
                    )
                    try self.store.writeManifest(manifest, in: directory)
                } else if self.store.fileExists(livenessURL) {
                    let items = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                    if items == ["screen.live.json"],
                       let liveness = try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastSegmentLiveness.self, from: livenessURL),
                       !MobileSegmentScreencastLivenessPolicy.isFresh(lastSeenAt: liveness.lastSeenAt, now: self.clock.now(), staleWindow: 10) {
                        try? FileManager.default.removeItem(at: directory)
                    }
                }
            }
        }

        let updatedActive = try self.store.list(.active)
        for directory in updatedActive {
            guard !Task.isCancelled else { return }
            await self.cooperator.step()
            guard !Task.isCancelled else { return }
            await self.onReconcileStep?()
            guard !Task.isCancelled else { return }
            guard let segmentID = UUID(uuidString: directory.lastPathComponent) else { continue }
            let now = self.clock.now()

            guard var manifest = try? self.store.readManifest(in: directory) else { continue }
            let screenURL = self.store.screenURL(in: directory)
            let screenPartURL = self.store.screenPartURL(in: directory)
            let screenWindowURL = MobileSegmentScreencastPaths.screenWindowURL(inSegmentDirectory: directory)
            let sidecar = try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastWindowSidecar.self, from: screenWindowURL)

            var hasLiveUnresolvedScreencast = false
            var hasLiveUnresolvedLocation = false
            var hasLiveUnresolvedAudio = false
            if !manifest.openedWithSources.contains(.screencast),
               manifest.screencast.state == .notDeclared,
               self.store.fileExists(screenURL) {
                let diagnostic = AppStrings.ios_transfer_diagnostic("\(segmentID.uuidString)")
                self.noteError(diagnostic)
                mobileSegmentUploadLog.error("\(diagnostic, privacy: .public)")
            }
            for source in manifest.declaredSources {
                let resolution = manifest.resolution(for: source)
                if source == .location,
                   resolution.state == .failedToFinalize,
                   !self.store.fileExists(self.store.locationURL(in: directory)),
                   !self.store.fileExists(self.store.locationPartURL(in: directory)) {
                    try self.writeLocationRemoved(
                        segmentID: segmentID,
                        directory: directory,
                        manifest: &manifest,
                        now: now,
                        reason: "location_live_missing"
                    )
                    manifest = try self.store.readManifest(in: directory)
                    continue
                }
                guard !resolution.state.isTerminal else { continue }
                switch source {
                case .audio:
                    let result = try await self.deriveAudioArtifact(
                        directory: directory,
                        manifest: &manifest,
                        now: now
                    )
                    switch result {
                    case .missingFile:
                        if now >= manifest.startedAt,
                           now.timeIntervalSince(manifest.startedAt) < Self.youngMissingAudioDeferralWindow {
                            hasLiveUnresolvedAudio = true
                            continue
                        }
                        let failed = MobileSegmentSourceResolution(
                            state: .failedToFinalize,
                            reason: AppStrings.ios_transfer_performreconcileactivesegments(),
                            stage: "reconcile",
                            lastAttemptAt: now
                        )
                        try self.store.writeOutcome(failed, source: .audio, manifest: &manifest, in: directory, now: now)
                    case .liveOrDeferred:
                        hasLiveUnresolvedAudio = true
                        continue
                    case .retryableUnresolved:
                        self.uncheckedRecordings.remove(segmentID)
                        let failed = MobileSegmentSourceResolution(
                            state: .failedToFinalize,
                            reason: "audio_retryable_unresolved",
                            stage: "reconcile",
                            lastAttemptAt: now
                        )
                        try self.store.writeOutcome(failed, source: .audio, manifest: &manifest, in: directory, now: now)
                    case .resolved:
                        break
                    }
                case .location:
                    let locationURL = self.store.locationURL(in: directory)
                    let locationPartURL = self.store.locationPartURL(in: directory)
                    if self.store.fileExists(locationURL) {
                        try self.writeLocationArtifactOutcome(
                            segmentID: segmentID,
                            directory: directory,
                            manifest: &manifest,
                            now: now
                        )
                    } else if self.store.fileExists(locationPartURL) {
                        if self.hasFreshLocationLiveness(segmentID: segmentID, directory: directory, now: now) {
                            hasLiveUnresolvedLocation = true
                            continue
                        }
                        try self.recoverLocationLive(
                            segmentID: segmentID,
                            directory: directory,
                            manifest: &manifest,
                            now: now
                        )
                    } else {
                        try self.writeLocationRemoved(
                            segmentID: segmentID,
                            directory: directory,
                            manifest: &manifest,
                            now: now,
                            reason: "location_live_missing"
                        )
                    }
                case .screencast:
                    let freshLiveness = self.hasFreshScreencastLiveness(segmentID: segmentID, directory: directory, now: now)

                    if self.store.fileExists(screenURL) {
                        let probe = await MobileSegmentDuration.probeContainer(at: screenURL)
                        if probe == .unreadable, sidecar?.endedAt == nil {
                            // Nothing else says how long this ran.
                            mobileSegmentUploadLog.notice("screen recording not readable now, segment waits segment=\(segmentID.uuidString, privacy: .public)")
                            hasLiveUnresolvedScreencast = true
                            continue
                        }
                        let finalized = MobileSegmentSourceResolution(
                            state: .finalizedArtifact,
                            artifactFilename: screenURL.lastPathComponent,
                            bytes: self.store.fileSize(at: screenURL),
                            startedAt: sidecar?.startedAt ?? manifest.startedAt,
                            endedAt: sidecar?.endedAt ?? now,
                            durationS: MobileSegmentDuration.bounded(
                                container: probe.seconds,
                                elapsed: (sidecar?.endedAt ?? now).timeIntervalSince(sidecar?.startedAt ?? manifest.startedAt)
                            )
                        )
                        try self.store.writeOutcome(finalized, source: .screencast, manifest: &manifest, in: directory, now: now)
                    } else if freshLiveness {
                        hasLiveUnresolvedScreencast = true
                        continue
                    } else if self.store.fileExists(screenPartURL) {
                        // Liveness refreshes every two seconds and remains fresh for ten, so a stale
                        // observation already spans several missed writes. An immediate second read
                        // would not be independent evidence and would only delay dead-part recovery.
                        let probe = await MobileSegmentDuration.probeContainer(at: screenPartURL)
                        guard !Task.isCancelled else { return }
                        if probe == .unreadable
                            || self.hasFreshScreencastLiveness(segmentID: segmentID, directory: directory, now: self.clock.now()) {
                            mobileSegmentUploadLog.notice("screen part live or not readable now, segment waits segment=\(segmentID.uuidString, privacy: .public)")
                            hasLiveUnresolvedScreencast = true
                            continue
                        }
                        if case .playable(let duration) = probe {
                            do {
                                try self.store.promoteScreenPart(in: directory)
                            } catch {
                                mobileSegmentUploadLog.error("screen recovery move failed: \(DiagnosticErrorCode.describe(error), privacy: .public)")
                                hasLiveUnresolvedScreencast = true
                                continue
                            }
                            let finalized = MobileSegmentSourceResolution(
                                state: .finalizedArtifact,
                                artifactFilename: screenURL.lastPathComponent,
                                bytes: self.store.fileSize(at: screenURL),
                                startedAt: sidecar?.startedAt ?? manifest.startedAt,
                                endedAt: sidecar?.endedAt ?? now,
                                durationS: duration
                            )
                            try self.store.writeOutcome(finalized, source: .screencast, manifest: &manifest, in: directory, now: now)
                        } else {
                            let removal = try self.prepareScreenRemoval(
                                urls: [screenPartURL],
                                source: .screencast,
                                reason: "screencast_unplayable_part",
                                segmentID: segmentID,
                                captureAt: manifest.startedAt,
                                now: now
                            )
                            guard removal == .proceed else { continue }
                            self.store.removeIfExists(screenPartURL)
                            let noArt = MobileSegmentSourceResolution(
                                state: .noArtifact,
                                reason: "screencast_unplayable_part",
                                stage: "reconcile",
                                lastAttemptAt: now
                            )
                            try self.store.writeOutcome(noArt, source: .screencast, manifest: &manifest, in: directory, now: now)
                        }
                    } else if sidecar != nil {
                        let noArt = MobileSegmentSourceResolution(
                            state: .noArtifact,
                            reason: "screencast_missing_artifact",
                            stage: "reconcile",
                            lastAttemptAt: now
                        )
                        try self.store.writeOutcome(noArt, source: .screencast, manifest: &manifest, in: directory, now: now)
                    } else {
                        let windowAge = now.timeIntervalSince(manifest.startedAt)
                        if windowAge <= 12.0 {
                            hasLiveUnresolvedScreencast = true
                            continue
                        }
                        let noArt = MobileSegmentSourceResolution(
                            state: .noArtifact,
                            reason: "screencast_missing_artifact",
                            stage: "reconcile",
                            lastAttemptAt: now
                        )
                        try self.store.writeOutcome(noArt, source: .screencast, manifest: &manifest, in: directory, now: now)
                    }
                }
                manifest = try self.store.readManifest(in: directory)
            }
            if !hasLiveUnresolvedScreencast && !hasLiveUnresolvedLocation && !hasLiveUnresolvedAudio {
                await self.finalizeActiveSegment(segmentID: segmentID, endedAt: now)
            }
        }
    }

    private func hasFreshScreencastLiveness(segmentID: UUID, directory: URL, now: Date) -> Bool {
        let diagnosticURL = MobileSegmentScreencastPaths.screenDiagnosticURL(inSegmentDirectory: directory)
        guard !self.store.fileExists(diagnosticURL) else { return false }
        let livenessURL = MobileSegmentScreencastPaths.screenLivenessURL(inSegmentDirectory: directory)
        guard self.store.fileExists(livenessURL),
              let liveness = try? MobileSegmentScreencastJSONStore.read(
                MobileSegmentScreencastSegmentLiveness.self,
                from: livenessURL
              ),
              liveness.segmentID == segmentID else {
            return false
        }
        return MobileSegmentScreencastLivenessPolicy.isFresh(lastSeenAt: liveness.lastSeenAt, now: now)
    }

    func onThisPhoneItems(
        source: MobileSegmentSource,
        lifecycle: MobileSegmentLifecycle,
        directories: [URL]? = nil
    ) throws -> [OnThisPhoneItem] {
        let directories = try directories ?? self.store.list(lifecycle)
        var items: [OnThisPhoneItem] = []
        for directory in directories {
            guard let segmentID = UUID(uuidString: directory.lastPathComponent) else { continue }
            guard !self.isDeliveredResidue(segmentID: segmentID) else { continue }
            guard let manifest = try? self.store.readManifest(in: directory) else { continue }
            let resolution = manifest.resolution(for: source)
            guard resolution.state == .finalizedArtifact || resolution.state == .failedToFinalize else { continue }
            let failure = lifecycle == .failed ? self.store.loadFailure(in: directory) : nil
            let url: URL?
            let contentType: String?
            let filename: String?
            let bytes: Int64?
            let sourceKind: OnThisPhoneSourceKind
            switch source {
            case .audio:
                url = resolution.state == .finalizedArtifact ? self.store.audioURL(in: directory) : nil
                contentType = "audio/mp4"
                filename = "audio.m4a"
                bytes = url.flatMap { self.store.fileSize(at: $0) } ?? resolution.bytes
                sourceKind = .audio
            case .location:
                url = resolution.state == .finalizedArtifact ? self.store.locationURL(in: directory) : nil
                contentType = "application/jsonl"
                filename = "location.jsonl"
                bytes = url.flatMap { self.store.fileSize(at: $0) } ?? resolution.bytes
                sourceKind = .location
            case .screencast:
                url = resolution.state == .finalizedArtifact ? self.store.screenURL(in: directory) : nil
                contentType = "video/mp4"
                filename = "screen.mp4"
                bytes = url.flatMap { self.store.fileSize(at: $0) } ?? resolution.bytes
                sourceKind = .screencast
            }
            items.append(OnThisPhoneItem(
                id: "mobile-segment:\(segmentID.uuidString):\(source.rawValue)",
                dropGroupID: "mobile-segment:\(segmentID.uuidString)",
                sourceKind: sourceKind,
                sendState: onThisPhoneSendState(location: lifecycle == .failed ? .failed : .pending, canRetry: lifecycle == .failed, isActivelyUploading: false),
                contentType: contentType,
                filename: filename,
                bytes: bytes,
                originApp: nil,
                basis: nil,
                itemTime: resolution.startedAt ?? manifest.startedAt,
                targetJournal: nil,
                stream: nil,
                day: manifest.day,
                segment: manifest.segment,
                deliveredAt: nil,
                rawFileURL: url,
                audioDurationS: source == .audio ? resolution.durationS : nil,
                locationFixCount: source == .location ? resolution.fixCount : nil,
                failureReason: failure?.reason ?? resolution.reason,
                failureAttemptCount: failure?.attemptCount,
                sourceLabel: nil,
                retryAvailable: lifecycle == .failed,
                lastAttemptAt: failure?.lastAttemptAt ?? resolution.lastAttemptAt
            ))
        }
        return items
    }
}

extension MobileSegmentUploader {
    static func dayString(for date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        SegmentWireTimeFormatter.configure(formatter)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd"
        return formatter.string(from: date)
    }
}

private extension MobileSegmentResolutionState {
    var isLocalFacet: Bool {
        switch self {
        case .finalizedArtifact, .noArtifact, .failedToFinalize:
            true
        case .notDeclared, .unresolved, .removed:
            false
        }
    }
}

nonisolated struct MobileSegmentCarriedTiming: Sendable {
    var endedAt: Date?
    var durationS: TimeInterval?
    var day: String?
    var segment: String?

    func apply(to manifest: inout MobileSegmentManifest) {
        manifest.endedAt = self.endedAt
        manifest.durationS = self.durationS
        manifest.day = self.day
        manifest.segment = self.segment
    }
}
