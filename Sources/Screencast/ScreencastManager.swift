// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import UserNotifications
import os

private let screencastLog = Logger(subsystem: "app.solstone.swift", category: "screencast")

nonisolated enum ScreencastReconcileReason: String, Equatable, Sendable {
    case launch
    case foreground
    case darwinNotification
    case mobileSegmentResume
    case startingTimeout
    case livenessWatchdog
    case captureStateChanged
    case manualRetry
}

nonisolated enum ScreencastScenePhase: String, Equatable, Sendable {
    case active
    case inactive
    case background
}

nonisolated enum ScreencastLivenessScanResult: Equatable, Sendable {
    var hasLiveWindow: Bool {
        if case .observed(_, _, true) = self { return true }
        return false
    }

    case listingFailed
    case observed(
        newestLastSeenAt: Date?,
        hasSessionUndecodableLiveness: Bool,
        hasFreshLiveness: Bool
    )
}

nonisolated func scanActiveLiveness(
    root: URL,
    sessionID: UUID,
    candidateSegmentIDs: Set<UUID>,
    now: Date
) -> ScreencastLivenessScanResult {
    let activeDirectory = root
        .appendingPathComponent(MobileSegmentScreencastPaths.mobileSegmentDirectoryName, isDirectory: true)
        .appendingPathComponent("active", isDirectory: true)

    guard FileManager.default.fileExists(atPath: activeDirectory.path) else {
        return .observed(newestLastSeenAt: nil, hasSessionUndecodableLiveness: false, hasFreshLiveness: false)
    }

    let contents: [URL]
    do {
        contents = try FileManager.default.contentsOfDirectory(
            at: activeDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
    } catch {
        return .listingFailed
    }

    var newestLastSeenAt: Date?
    var hasSessionUndecodableLiveness = false
    var hasFreshLiveness = false

    for item in contents {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir), isDir.boolValue else {
            continue
        }
        let segmentID = UUID(uuidString: item.lastPathComponent)
        let liveURL = item.appendingPathComponent(MobileSegmentScreencastPaths.screenLivenessFilename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: liveURL.path) else {
            continue
        }
        if let liveness = try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastSegmentLiveness.self, from: liveURL) {
            if liveness.sessionID == sessionID {
                if let currentNewest = newestLastSeenAt {
                    newestLastSeenAt = max(currentNewest, liveness.lastSeenAt)
                } else {
                    newestLastSeenAt = liveness.lastSeenAt
                }
                if MobileSegmentScreencastLivenessPolicy.isFresh(lastSeenAt: liveness.lastSeenAt, now: now) {
                    hasFreshLiveness = true
                }
            }
        } else {
            if let segmentID, candidateSegmentIDs.contains(segmentID) {
                hasSessionUndecodableLiveness = true
            }
        }
    }

    return .observed(
        newestLastSeenAt: newestLastSeenAt,
        hasSessionUndecodableLiveness: hasSessionUndecodableLiveness,
        hasFreshLiveness: hasFreshLiveness
    )
}

nonisolated func isDeadShapedDisk(
    runtime: MobileSegmentScreencastRuntimeRecord?,
    diagnostic: MobileSegmentScreencastDiagnostic?,
    scanResult: ScreencastLivenessScanResult,
    now: Date
) -> Bool {
    guard let runtime else { return false }
    switch runtime.state {
    case .broadcastStarted, .writerOpen, .finishing, .finalized:
        // A finalized runtime is an ended session. When the uploader's pre-pass has already
        // resolved its last window, the derivation has nothing left to act on, so the hold
        // on screencast must be dropped here or the app reads on forever.
        break
    case .failed:
        return false
    }
    if diagnostic != nil {
        return false
    }
    let threshold = MobileSegmentScreencastLivenessPolicy.livenessRefreshIntervalSeconds + MobileSegmentScreencastLivenessPolicy.livenessStaleWindowSeconds
    guard now.timeIntervalSince(runtime.lastSeenAt) >= threshold else {
        return false
    }
    guard case .observed(_, let hasSessionUndecodableLiveness, let hasFreshLiveness) = scanResult else {
        return false
    }
    return !hasSessionUndecodableLiveness && !hasFreshLiveness
}

nonisolated func isDeadScreencastSession(
    runtime: MobileSegmentScreencastRuntimeRecord?,
    diagnostic: MobileSegmentScreencastDiagnostic?,
    scanResult: ScreencastLivenessScanResult,
    engineSources: Set<MobileSegmentSource>,
    managerState: ScreencastManager.State,
    now: Date
) -> Bool {
    guard isDeadShapedDisk(runtime: runtime, diagnostic: diagnostic, scanResult: scanResult, now: now) else {
        return false
    }
    let isActive = engineSources.contains(.screencast) || {
        if case .active = managerState { return true }
        return false
    }()
    return isActive
}

nonisolated enum ScreencastAttention: String, Codable, Equatable, Sendable {
    case storageLow
    case noVideo
    case unconfirmed
    case finalizeFailed
    case appGroupUnavailable
}

nonisolated enum ScreencastUnavailableReason: String, Codable, Equatable, Sendable {
    case appGroupUnavailable
}

nonisolated struct ScreencastFilesystemState: Equatable, Sendable {
    let segmentID: UUID?
    let screenExists: Bool
    let partExists: Bool
    let hasFreshLiveness: Bool
    let terminalDiagnostic: MobileSegmentScreencastDiagnostic?

    init(
        segmentID: UUID?,
        screenExists: Bool,
        partExists: Bool,
        hasFreshLiveness: Bool,
        terminalDiagnostic: MobileSegmentScreencastDiagnostic?
    ) {
        self.segmentID = segmentID
        self.screenExists = screenExists
        self.partExists = partExists
        self.hasFreshLiveness = hasFreshLiveness
        self.terminalDiagnostic = terminalDiagnostic
    }

    static let empty = Self(
        segmentID: nil,
        screenExists: false,
        partExists: false,
        hasFreshLiveness: false,
        terminalDiagnostic: nil
    )
}

nonisolated struct ScreencastReconcileInput: Equatable, Sendable {
    let runtime: MobileSegmentScreencastRuntimeRecord?
    let handoff: MobileSegmentScreencastHandoffRecord?
    let filesystem: ScreencastFilesystemState
    let engineSources: Set<MobileSegmentSource>
    let manifestResolution: MobileSegmentSourceResolution?
    let lastProcessedRuntimeRevision: Int64
    let lastProcessedHandoffRevision: Int64
    let lastSessionID: UUID?
    let now: Date

    init(
        runtime: MobileSegmentScreencastRuntimeRecord?,
        handoff: MobileSegmentScreencastHandoffRecord?,
        filesystem: ScreencastFilesystemState,
        engineSources: Set<MobileSegmentSource>,
        manifestResolution: MobileSegmentSourceResolution?,
        lastProcessedRuntimeRevision: Int64,
        lastProcessedHandoffRevision: Int64,
        lastSessionID: UUID? = nil,
        now: Date
    ) {
        self.runtime = runtime
        self.handoff = handoff
        self.filesystem = filesystem
        self.engineSources = engineSources
        self.manifestResolution = manifestResolution
        self.lastProcessedRuntimeRevision = lastProcessedRuntimeRevision
        self.lastProcessedHandoffRevision = lastProcessedHandoffRevision
        self.lastSessionID = lastSessionID
        self.now = now
    }
}

nonisolated enum ScreencastReconcileAction: Equatable, Sendable {
    case startBoundary(startedAt: Date, sessionID: UUID)
    case recordFinalized(segmentID: UUID)
    case recordNoArtifact(segmentID: UUID, reason: String)
    case recordFailed(segmentID: UUID, reason: String)
    case stopBoundary(endedAt: Date)
    case keepLivePart(segmentID: UUID)
    case surfaceAttention(MobileSegmentScreencastDiagnosticReason)
    case noOp
}

nonisolated enum ScreencastDiagnosticResolution: Equatable, Sendable {
    case noArtifact(reason: String)
    case failedToFinalize(reason: String)
    case runtimeAttention(MobileSegmentScreencastDiagnosticReason)
}

nonisolated func deriveScreencastReconcileActions(input: ScreencastReconcileInput) -> [ScreencastReconcileAction] {
    let currentSessionID = input.runtime?.sessionID ?? input.handoff?.sessionID
    let handoff = (input.runtime != nil && input.handoff?.sessionID != input.runtime?.sessionID) ? nil : input.handoff
    let terminalDiagnostic = (currentSessionID != nil && input.filesystem.terminalDiagnostic?.sessionID != currentSessionID)
        ? nil
        : input.filesystem.terminalDiagnostic

    let terminalSegmentID = terminalDiagnostic?.segmentID
        ?? input.runtime?.currentSegmentID
        ?? handoff?.segmentID

    if terminalSegmentID != nil && input.manifestResolution?.state.isTerminal == true {
        return [.noOp]
    }

    if let segmentID = terminalSegmentID {
        if input.filesystem.screenExists {
            return terminalActions(
                primary: .recordFinalized(segmentID: segmentID),
                engineSources: input.engineSources,
                boundaryAt: input.now
            )
        }

        if let terminalDiagnostic {
            switch screencastDiagnosticResolution(for: terminalDiagnostic.reason, hasSegment: true) {
            case .noArtifact(let reason):
                return terminalActions(
                    primary: .recordNoArtifact(segmentID: segmentID, reason: reason),
                    engineSources: input.engineSources,
                    boundaryAt: input.now
                )
            case .failedToFinalize(let reason):
                if input.filesystem.partExists {
                    // A temporary promotion failure must leave recovery in the
                    // uploader's hands. It can still validate and move this movie.
                    var actions: [ScreencastReconcileAction] = [.surfaceAttention(terminalDiagnostic.reason)]
                    if input.engineSources.contains(.screencast) { actions.append(.stopBoundary(endedAt: input.now)) }
                    return actions
                }
                var actions = terminalActions(
                    primary: .recordFailed(segmentID: segmentID, reason: reason),
                    engineSources: input.engineSources,
                    boundaryAt: input.now
                )
                actions.append(.surfaceAttention(terminalDiagnostic.reason))
                return actions
            case .runtimeAttention(let reason):
                return [.surfaceAttention(reason)]
            }
        }

        if input.filesystem.partExists, input.filesystem.hasFreshLiveness {
            if let runtime = input.runtime,
               runtime.state == .writerOpen,
               runtime.scheduleAnchorMs != nil,
               !input.engineSources.contains(.screencast) || input.lastSessionID != runtime.sessionID {
                var actions: [ScreencastReconcileAction] = input.engineSources.contains(.screencast)
                    ? [.stopBoundary(endedAt: input.now)]
                    : []
                actions.append(.startBoundary(startedAt: runtime.startedAt, sessionID: runtime.sessionID))
                return actions
            }
            return [.keepLivePart(segmentID: segmentID)]
        }
    } else if let terminalDiagnostic {
        return [.surfaceAttention(terminalDiagnostic.reason)]
    }

    guard let runtime = input.runtime else {
        return [.noOp]
    }

    switch runtime.state {
    case .broadcastStarted, .writerOpen:
        let isSameSession = (input.lastSessionID != nil && runtime.sessionID == input.lastSessionID)
        if isSameSession,
           runtime.revision <= input.lastProcessedRuntimeRevision,
           handoff?.revision ?? 0 <= input.lastProcessedHandoffRevision {
            return [.noOp]
        }
        if !input.engineSources.contains(.screencast) {
            return [.startBoundary(startedAt: runtime.startedAt, sessionID: runtime.sessionID)]
        }
        if input.lastSessionID != nil, !isSameSession {
            return [
                .stopBoundary(endedAt: runtime.startedAt),
                .startBoundary(startedAt: runtime.startedAt, sessionID: runtime.sessionID),
            ]
        }
        return [.noOp]
    case .finishing:
        if let segmentID = terminalSegmentID, input.filesystem.partExists, input.filesystem.hasFreshLiveness {
            return [.keepLivePart(segmentID: segmentID)]
        }
        return [.noOp]
    case .finalized:
        if let segmentID = terminalSegmentID, input.filesystem.screenExists {
            return terminalActions(
                primary: .recordFinalized(segmentID: segmentID),
                engineSources: input.engineSources,
                boundaryAt: input.now
            )
        }
        return [.noOp]
    case .failed:
        if let terminalDiagnostic {
            return [.surfaceAttention(terminalDiagnostic.reason)]
        }
        return [.surfaceAttention(.writerFailure)]
    }
}

nonisolated func screencastDiagnosticResolution(
    for reason: MobileSegmentScreencastDiagnosticReason,
    hasSegment: Bool
) -> ScreencastDiagnosticResolution {
    switch reason {
    case .noVideo:
        hasSegment ? .noArtifact(reason: reason.rawValue) : .runtimeAttention(reason)
    // Storage is only ever a failed write now, so its window resolves as the writer failure it is.
    case .storageLow, .finalizeTimeout, .writerFailure, .filesystemHandoffFailure:
        hasSegment ? .failedToFinalize(reason: reason.rawValue) : .runtimeAttention(reason)
    case .appGroupUnavailable:
        .runtimeAttention(reason)
    }
}

@MainActor
protocol ScreencastDarwinNotifying: AnyObject {
    func start(handler: @escaping @MainActor @Sendable (ScreencastDarwinEvent) -> Void)
    func stop()
    func postChanged()
}

@MainActor
final class ScreencastDarwinNotificationCenter: ScreencastDarwinNotifying {
    private var tokens: [ScreencastDarwinObserverToken] = []

    func start(handler: @escaping @MainActor @Sendable (ScreencastDarwinEvent) -> Void) {
        self.stop()
        self.tokens = ScreencastDarwinEvent.allCases.map { event in
            let box = ScreencastDarwinCallbackBox { handler(event) }
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(box).toOpaque(),
                screencastDarwinCallback,
                event.rawValue as CFString,
                nil,
                .deliverImmediately
            )
            return ScreencastDarwinObserverToken(box: box, name: event.rawValue)
        }
    }

    func stop() {
        self.tokens.removeAll()
    }

    func postChanged() {
        ScreencastDarwinEvent.changed.post()
    }
}

@MainActor
protocol ScreencastEngineDriving: AnyObject {
    var currentScreencastSources: Set<MobileSegmentSource> { get }
    var screencastRolloverHandler: (@MainActor @Sendable (MobileSegmentScreencastHandoffRecord) -> Bool)? { get set }
    func startScreencast(at startedAt: Date, sessionID: UUID?) async throws -> MobileSegmentScreencastHandoffRecord
    func joinScreencast(_ runtime: MobileSegmentScreencastRuntimeRecord) async throws -> MobileSegmentScreencastHandoffRecord
    func stopScreencast(at endedAt: Date) async throws
    func currentScreencastHandoff() -> MobileSegmentScreencastHandoffRecord?
}

extension ScreencastEngineDriving {
    func joinScreencast(_ runtime: MobileSegmentScreencastRuntimeRecord) async throws -> MobileSegmentScreencastHandoffRecord {
        try await self.startScreencast(at: runtime.startedAt, sessionID: runtime.sessionID)
    }

    func startScreencast(at startedAt: Date) async throws -> MobileSegmentScreencastHandoffRecord {
        try await self.startScreencast(at: startedAt, sessionID: nil)
    }
}

@MainActor
protocol ScreencastFacetResolving: AnyObject {
    func recordScreencastFinalized(
        segmentID: UUID,
        artifactURL: URL,
        startedAt: Date,
        endedAt: Date,
        durationS: TimeInterval?
    ) throws
    func recordScreencastNoArtifact(
        segmentID: UUID,
        startedAt: Date,
        endedAt: Date,
        durationS: TimeInterval?,
        reason: String
    ) throws
    func recordScreencastFinalizeFailed(
        segmentID: UUID,
        startedAt: Date,
        endedAt: Date,
        reason: String
    ) throws
    func screencastResolution(segmentID: UUID) -> MobileSegmentSourceResolution?
    func reconcileActiveSegments() async throws
}

extension MobileSegmentEngine: ScreencastEngineDriving {
    var currentScreencastSources: Set<MobileSegmentSource> {
        switch self.state {
        case .idle:
            []
        case .open(_, let sources, _):
            sources
        case .finalizing(_, _, let activeSources, _, let pendingSources):
            pendingSources ?? activeSources
        }
    }
}

extension MobileSegmentUploader: ScreencastFacetResolving {}

nonisolated protocol ScreencastUnconfirmedAlertScheduling: Sendable {
    func isAuthorizedForAlerts() async -> Bool
    func postAlert() async
    func clearAlert() async
}

nonisolated enum ScreencastUnconfirmedAlertNotification {
    static let identifier = "solstone.screencast.unconfirmed"
    static let categoryIdentifier = "SOLSTONE_SCREENCAST_UNCONFIRMED"
}

actor SystemScreencastUnconfirmedAlertScheduler: ScreencastUnconfirmedAlertScheduling {
    private let log = Logger(subsystem: "app.solstone.swift", category: "screencast")

    func isAuthorizedForAlerts() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return switch settings.authorizationStatus {
        case .authorized, .ephemeral, .provisional:
            true
        case .denied, .notDetermined:
            false
        @unknown default:
            false
        }
    }

    func postAlert() async {
        let content = UNMutableNotificationContent()
        content.title = AppStrings.ios_app_screenunconfirmedalerttitle()
        content.body = AppStrings.ios_app_screenunconfirmedalertbody()
        content.sound = .default
        content.categoryIdentifier = ScreencastUnconfirmedAlertNotification.categoryIdentifier
        let request = UNNotificationRequest(
            identifier: ScreencastUnconfirmedAlertNotification.identifier,
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            self.log.error("screencast unconfirmed alert post failed: \(String(describing: error), privacy: .public)")
        }
    }

    func clearAlert() async {
        let center = UNUserNotificationCenter.current()
        let ids = [ScreencastUnconfirmedAlertNotification.identifier]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
}

@MainActor
@Observable
final class ScreencastManager {
    nonisolated enum State: Equatable, Sendable {
        case off
        case starting(startedAt: Date, deadline: Date)
        case active(sessionID: UUID, segmentID: UUID, startedAt: Date)
        case needsAttention(ScreencastAttention)
        case unavailable(ScreencastUnavailableReason)
    }

    /// Owner picker attempts only. The extension can also start from Control Center.
    private struct Attempt: Codable, Equatable {
        let opened: Date
        let alreadyCaptured: Bool?
        var captureOn: Date?
        var captureOff: Date?
        var initialized: Date?
        var broadcast: Date?
        var video: Date?
        var outcome = "pending"
        var alerted: Bool?

        var line: String {
            let times = [("on", captureOn), ("off", captureOff), ("init", initialized),
                         ("broadcast", broadcast), ("video", video)]
            let offsets = times.compactMap { name, date in
                date.map { "\(name)=\(Int($0.timeIntervalSince(opened) * 1000))ms" }
            }
            let initial = alreadyCaptured.map { String($0) } ?? "unknown"
            let alertTag = alerted == true ? ["alerted=true"] : []
            return (["screen attempt: opened=\(opened.ISO8601Format()) capturedAtOpen=\(initial) outcome=\(outcome)"] + offsets + alertTag).joined(separator: " ")
        }
    }

    @ObservationIgnored private var attempts: [Attempt] = [] {
        didSet {
            guard attempts != oldValue, let bytes = try? JSONEncoder().encode(attempts) else { return }
            defaults?.set(bytes, forKey: Key.attempts)
        }
    }

    private func updateAttempt(_ change: (inout Attempt) -> Void) {
        guard let index = attempts.indices.last else { return }
        change(&attempts[index])
    }

    var state: State = .off

    @ObservationIgnored private let engine: any ScreencastEngineDriving
    @ObservationIgnored private let segmentUploader: any ScreencastFacetResolving
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let rootURLProvider: () throws -> URL
    @ObservationIgnored private let localDefaults: UserDefaults
    @ObservationIgnored private let darwin: any ScreencastDarwinNotifying
    @ObservationIgnored private let systemCapture: @MainActor () -> Bool?
    @ObservationIgnored private let systemCaptureDetail: @MainActor () -> String?
    @ObservationIgnored private let startAssertion: any BackgroundTaskAsserting
    @ObservationIgnored private let alertScheduler: any ScreencastUnconfirmedAlertScheduling
    @ObservationIgnored private var holdsStartAssertion = false
    @ObservationIgnored private var reconciling = false
    @ObservationIgnored private var pendingReconcile: (ScreencastReconcileReason, Date?)?
    @ObservationIgnored private var startingTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundCapturePollTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundAlertTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundAlertFlightID: UUID?
    @ObservationIgnored private var backgroundAlertAttemptOpened: Date?
    @ObservationIgnored private var deliveringAlertFlightID: UUID?
    @ObservationIgnored private var needsAlertClear = false
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var scenePhase: ScreencastScenePhase = .inactive
    @ObservationIgnored private let sessionLivenessScanner: (@MainActor @Sendable (URL, UUID, Set<UUID>, Date) -> ScreencastLivenessScanResult)?

    private enum Key {
        static let lastProcessedRuntimeRevision = "screencast.lastProcessedRuntimeRevision"
        static let lastProcessedHandoffRevision = "screencast.lastProcessedHandoffRevision"
        static let lastSessionID = "screencast.lastSessionID"
        static let enrolled = "screencast.enrolled"
        static let priorTerminal = "screencast.priorTerminal"
        static let handlerSignals = "screencast.handlerSignals"
        static let missingPickerButton = "screencast.missingPickerButton"
        static let attempts = "screencast.attempts"
        static let startingDeadline = "screencast.startingDeadline"
        static let lastAttentionReason = "screencast.lastAttentionReason"
        static let lastAttentionAt = "screencast.lastAttentionAt"
        static let systemEndedAt = "screencast.systemEndedAt"
    }

    var isEnrolled: Bool {
        self.defaults?.bool(forKey: Key.enrolled) ?? false
    }

    var systemEndedAt: Date? {
        self.defaults?.object(forKey: Key.systemEndedAt) as? Date
    }

    private func persistEnrolled() {
        self.defaults?.set(true, forKey: Key.enrolled)
    }

    private func persistSystemEnded(at date: Date) {
        self.defaults?.set(date, forKey: Key.systemEndedAt)
    }

    func clearSystemEnded() {
        self.defaults?.removeObject(forKey: Key.systemEndedAt)
    }

    nonisolated static let startingTimeoutSeconds: TimeInterval = 20
    nonisolated static let startingTimeoutJitterSeconds: TimeInterval = 0.5
    nonisolated static let startingCaptureGraceSeconds: TimeInterval = 5
    nonisolated static let backgroundCapturePollIntervalSeconds: TimeInterval = 1
    nonisolated static let backgroundAlertDelaySeconds: TimeInterval = 10
    nonisolated static let systemEndedVisibleWindowSeconds: TimeInterval = 12 * 3600

    convenience init(
        rootURL: URL,
        clock: any ObserverClock = SystemObserverClock(),
        defaults: UserDefaults? = UserDefaults(suiteName: AppGroupContainer.identifier),
        darwin: any ScreencastDarwinNotifying = ScreencastDarwinNotificationCenter(),
        sessionLivenessScanner: (@MainActor @Sendable (URL, UUID, Set<UUID>, Date) -> ScreencastLivenessScanResult)? = nil
    ) {
        let store = MobileSegmentStore(
            rootURL: rootURL.appendingPathComponent(MobileSegmentStore.directoryName, isDirectory: true)
        )
        let uploader = MobileSegmentUploader(store: store, clock: clock)
        let engine = MobileSegmentEngine(uploader: uploader, clock: clock)
        self.init(
            engine: engine,
            uploader: uploader,
            clock: clock,
            defaults: defaults,
            rootURLProvider: { rootURL },
            darwin: darwin,
            sessionLivenessScanner: sessionLivenessScanner
        )
    }

    init(
        engine: any ScreencastEngineDriving,
        uploader: any ScreencastFacetResolving,
        clock: any ObserverClock = SystemObserverClock(),
        defaults: UserDefaults? = UserDefaults(suiteName: AppGroupContainer.identifier),
        localDefaults: UserDefaults = .standard,
        rootURLProvider: @escaping () throws -> URL = { try AppGroupContainer.rootURL() },
        systemCapture: @escaping @MainActor () -> Bool? = { nil },
        systemCaptureDetail: @escaping @MainActor () -> String? = { nil },
        startAssertion: any BackgroundTaskAsserting = UIBackgroundTaskAsserter(),
        alertScheduler: any ScreencastUnconfirmedAlertScheduling = SystemScreencastUnconfirmedAlertScheduler(),
        darwin: any ScreencastDarwinNotifying = ScreencastDarwinNotificationCenter(),
        sessionLivenessScanner: (@MainActor @Sendable (URL, UUID, Set<UUID>, Date) -> ScreencastLivenessScanResult)? = nil
    ) {
        self.engine = engine
        self.segmentUploader = uploader
        self.clock = clock
        self.defaults = defaults
        self.localDefaults = localDefaults
        self.rootURLProvider = rootURLProvider
        self.systemCapture = systemCapture
        self.systemCaptureDetail = systemCaptureDetail
        self.startAssertion = startAssertion
        self.alertScheduler = alertScheduler
        self.darwin = darwin
        self.sessionLivenessScanner = sessionLivenessScanner
        if let bytes = defaults?.data(forKey: Key.attempts),
           let saved = try? JSONDecoder().decode([Attempt].self, from: bytes) {
            self.attempts = saved
            self.needsAlertClear = saved.contains { $0.alerted == true }
        }
        self.restoreStartingState()
        if self.defaults?.object(forKey: Key.lastSessionID) != nil {
            self.persistEnrolled()
        }
        self.engine.screencastRolloverHandler = { [weak self] handoff in
            self?.publishRolloverHandoff(handoff) ?? false
        }
    }

    func startObservingDarwin() {
        self.darwin.start { [weak self] event in
            guard let self else { return }
            switch event {
            case .handlerInitialized:
                // Darwin signals can arrive late or coalesce. Keep receipt times separate
                // from attempts and from the shared files that confirm a recording.
                let recent = Array(self.handlerSignals.suffix(4)) + [self.clock.now()]
                self.localDefaults.set(recent, forKey: Key.handlerSignals)
            case .changed:
                Task { @MainActor [weak self] in
                    await self?.reconcileScreencast(reason: .darwinNotification)
                }
            }
        }
    }

    func stopObservingDarwin() {
        self.darwin.stop()
    }

    private func acquireStartAssertionIfNeeded() {
        guard !self.holdsStartAssertion else { return }
        self.holdsStartAssertion = self.startAssertion.begin { [weak self] in
            self?.handleStartAssertionExpired()
        }
    }

    private func endStartAssertion() {
        guard self.holdsStartAssertion else { return }
        self.holdsStartAssertion = false
        self.startAssertion.end()
    }

    private func clearUnconfirmedAlert() {
        self.backgroundAlertFlightID = nil
        self.backgroundAlertAttemptOpened = nil
        self.backgroundAlertTask?.cancel()
        self.backgroundAlertTask = nil
        guard self.needsAlertClear else { return }
        self.needsAlertClear = false
        let scheduler = self.alertScheduler
        Task {
            await scheduler.clearAlert()
        }
    }

    private func syncBackgroundCapturePoll() {
        let shouldPoll: Bool = {
            guard self.scenePhase != .active,
                  case .starting(let opened, let deadline) = self.state,
                  self.clock.now() < deadline,
                  let attempt = self.attempts.last,
                  attempt.opened == opened,
                  attempt.alreadyCaptured == false,
                  attempt.captureOn == nil,
                  attempt.captureOff == nil
            else { return false }
            return true
        }()

        if shouldPoll {
            guard self.backgroundCapturePollTask == nil else { return }
            self.backgroundCapturePollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    do {
                        try await self.clock.sleep(for: .milliseconds(Int(Self.backgroundCapturePollIntervalSeconds * 1_000)))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    guard self.scenePhase != .active,
                          case .starting(let opened, let deadline) = self.state,
                          self.clock.now() < deadline,
                          let attempt = self.attempts.last,
                          attempt.opened == opened,
                          attempt.alreadyCaptured == false,
                          attempt.captureOn == nil,
                          attempt.captureOff == nil
                    else {
                        self.backgroundCapturePollTask = nil
                        return
                    }
                    if self.systemCapture() == true {
                        self.backgroundCapturePollTask = nil
                        let detail = self.systemCaptureDetail() ?? "trait=unknown screen=unknown"
                        screencastLog.info("screencast background capture poll source=poll phase=\(self.scenePhase.rawValue, privacy: .public) captured=true \(detail, privacy: .public)")
                        await self.observeCapture(true)
                        await self.reconcileScreencast(reason: .captureStateChanged)
                        return
                    }
                }
            }
        } else {
            self.backgroundCapturePollTask?.cancel()
            self.backgroundCapturePollTask = nil
        }
    }

    private var hasActiveAlertDeliveryInFlight: Bool {
        guard let flightID = self.backgroundAlertFlightID else { return false }
        return self.deliveringAlertFlightID == flightID
    }

    private func scheduleBackgroundAlertIfNeeded(allowPastDeadline: Bool, acquireAssertion: Bool) {
        guard !self.hasActiveAlertDeliveryInFlight else { return }
        guard self.scenePhase == .background,
              self.state == .needsAttention(.unconfirmed),
              let attempt = self.attempts.last,
              let captureOn = attempt.captureOn,
              attempt.captureOff == nil,
              attempt.alerted != true
        else {
            self.backgroundAlertFlightID = nil
            self.backgroundAlertAttemptOpened = nil
            self.backgroundAlertTask?.cancel()
            self.backgroundAlertTask = nil
            self.endStartAssertion()
            return
        }
        if self.backgroundAlertTask != nil,
           self.backgroundAlertFlightID != nil,
           self.backgroundAlertAttemptOpened == attempt.opened {
            if acquireAssertion {
                self.acquireStartAssertionIfNeeded()
            }
            return
        }
        let alertAt = captureOn.addingTimeInterval(Self.backgroundAlertDelaySeconds)
        let now = self.clock.now()
        if !allowPastDeadline, now >= alertAt {
            self.backgroundAlertFlightID = nil
            self.backgroundAlertAttemptOpened = nil
            self.backgroundAlertTask?.cancel()
            self.backgroundAlertTask = nil
            self.endStartAssertion()
            return
        }
        if acquireAssertion {
            self.acquireStartAssertionIfNeeded()
        }
        self.backgroundAlertTask?.cancel()
        let flightID = UUID()
        self.backgroundAlertFlightID = flightID
        self.backgroundAlertAttemptOpened = attempt.opened
        let opened = attempt.opened
        let delay = max(0, alertAt.timeIntervalSince(now))
        self.backgroundAlertTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if delay > 0 {
                do {
                    try await self.clock.sleep(for: .milliseconds(Int(delay * 1_000)))
                } catch {
                    if self.backgroundAlertFlightID == flightID {
                        self.backgroundAlertFlightID = nil
                        self.backgroundAlertAttemptOpened = nil
                        self.backgroundAlertTask = nil
                    }
                    return
                }
            }
            guard !Task.isCancelled, self.backgroundAlertFlightID == flightID else { return }
            await self.deliverBackgroundAlertIfStillValid(forOpened: opened, flightID: flightID, runReconcile: true)
            if !Task.isCancelled, self.backgroundAlertFlightID == flightID {
                self.backgroundAlertFlightID = nil
                self.backgroundAlertAttemptOpened = nil
                self.backgroundAlertTask = nil
                self.endStartAssertion()
            }
        }
    }

    private func deliverBackgroundAlertIfStillValid(
        forOpened opened: Date,
        flightID: UUID,
        runReconcile: Bool,
        preclaimed: Bool = false
    ) async {
        defer {
            if self.deliveringAlertFlightID == flightID {
                self.deliveringAlertFlightID = nil
            }
        }
        guard self.backgroundAlertFlightID == flightID,
              preclaimed ? self.deliveringAlertFlightID == flightID : self.deliveringAlertFlightID != flightID
        else { return }
        self.deliveringAlertFlightID = flightID
        if runReconcile {
            await self.reconcileScreencast(reason: .livenessWatchdog)
        }
        guard !Task.isCancelled,
              self.backgroundAlertFlightID == flightID,
              self.isEligibleForBackgroundAlert(forOpened: opened)
        else { return }

        let authorized = await self.alertScheduler.isAuthorizedForAlerts()
        guard authorized,
              !Task.isCancelled,
              self.backgroundAlertFlightID == flightID,
              self.isEligibleForBackgroundAlert(forOpened: opened)
        else { return }

        self.updateAttempt { $0.alerted = true }
        self.needsAlertClear = true
        await self.alertScheduler.postAlert()
        if self.state != .needsAttention(.unconfirmed)
            || self.scenePhase != .background
            || !self.needsAlertClear
            || self.attempts.last?.opened != opened {
            if self.attempts.last?.opened == opened || self.attempts.last?.alerted != true {
                self.needsAlertClear = false
            }
            await self.alertScheduler.clearAlert()
        }
    }

    private func isEligibleForBackgroundAlert(forOpened opened: Date) -> Bool {
        guard self.state == .needsAttention(.unconfirmed),
              self.scenePhase == .background,
              let attempt = self.attempts.last,
              attempt.opened == opened,
              attempt.captureOn != nil,
              attempt.captureOff == nil,
              attempt.alerted != true,
              self.systemCapture() != false,
              !self.hasConfirmedVideoOnDisk(forOpened: opened)
        else { return false }
        return true
    }

    private func confirmedLiveVideoOnDisk(forOpened opened: Date) -> (sessionID: UUID, segmentID: UUID, startedAt: Date)? {
        guard let root = try? self.rootURLProvider(),
              let runtime = self.readRuntime(root: root),
              runtime.sessionID.uuidString != self.defaults?.string(forKey: Key.priorTerminal),
              runtime.state == .writerOpen || runtime.state == .broadcastStarted
        else { return nil }
        let heartbeat = self.readHeartbeat(root: root).flatMap { $0.sessionID == runtime.sessionID ? $0 : nil }
        let launchedAt = runtime.launchedAt ?? heartbeat?.launchedAt ?? runtime.startedAt
        guard launchedAt >= opened.addingTimeInterval(-Self.attemptSkewSeconds) else { return nil }
        let published = self.readHandoff(root: root)
        let diagnostic = self.readDiagnostic(root: root, runtime: runtime, handoff: published)
        let filesystem = self.filesystemState(root: root, runtime: runtime, handoff: published, diagnostic: diagnostic)
        guard filesystem.terminalDiagnostic == nil,
              !filesystem.screenExists,
              filesystem.hasFreshLiveness
                || MobileSegmentScreencastLivenessPolicy.isFresh(lastSeenAt: runtime.lastSeenAt, now: self.clock.now())
        else { return nil }
        guard let segment = runtime.currentSegmentID ?? (published?.sessionID == runtime.sessionID ? published?.segmentID : nil),
              self.hasVideo(runtime, segment: segment, root: root)
        else { return nil }
        return (runtime.sessionID, segment, runtime.startedAt)
    }

    private func hasConfirmedVideoOnDisk(forOpened opened: Date) -> Bool {
        guard let root = try? self.rootURLProvider(),
              let runtime = self.readRuntime(root: root),
              runtime.sessionID.uuidString != self.defaults?.string(forKey: Key.priorTerminal),
              runtime.state != .failed
        else { return false }
        let heartbeat = self.readHeartbeat(root: root).flatMap { $0.sessionID == runtime.sessionID ? $0 : nil }
        let launchedAt = runtime.launchedAt ?? heartbeat?.launchedAt ?? runtime.startedAt
        guard launchedAt >= opened.addingTimeInterval(-Self.attemptSkewSeconds) else { return false }
        let published = self.readHandoff(root: root)
        let segment = runtime.currentSegmentID ?? (published?.sessionID == runtime.sessionID ? published?.segmentID : nil)
        return self.hasVideo(runtime, segment: segment, root: root)
    }

    private func handleStartAssertionExpired() {
        guard self.holdsStartAssertion else { return }
        // If an alert delivery is already in flight (suspended across disk reconcile or
        // authorization XPC), cancel it and end the UIBackgroundTask synchronously per UIKit contract.
        if self.hasActiveAlertDeliveryInFlight {
            self.backgroundAlertFlightID = nil
            self.backgroundAlertAttemptOpened = nil
            self.backgroundAlertTask?.cancel()
            self.backgroundAlertTask = nil
            self.endStartAssertion()
            return
        }
        if self.state == .needsAttention(.unconfirmed),
           self.scenePhase == .background,
           let attempt = self.attempts.last,
           attempt.captureOn != nil,
           attempt.captureOff == nil,
           attempt.alerted != true {
            if let confirmed = self.confirmedLiveVideoOnDisk(forOpened: attempt.opened) {
                self.clearStarting()
                self.clearSystemEnded()
                self.confirmVideo(sessionID: confirmed.sessionID, segmentID: confirmed.segmentID, startedAt: confirmed.startedAt)
                self.syncWatchdog()
                return
            }
            if !self.hasConfirmedVideoOnDisk(forOpened: attempt.opened), self.systemCapture() != false {
                self.backgroundAlertTask?.cancel()
                let flightID = UUID()
                self.backgroundAlertFlightID = flightID
                self.backgroundAlertAttemptOpened = attempt.opened
                self.deliveringAlertFlightID = flightID
                let opened = attempt.opened
                self.backgroundAlertTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.deliverBackgroundAlertIfStillValid(
                        forOpened: opened,
                        flightID: flightID,
                        runReconcile: false,
                        preclaimed: true
                    )
                    if !Task.isCancelled, self.backgroundAlertFlightID == flightID {
                        self.backgroundAlertFlightID = nil
                        self.backgroundAlertAttemptOpened = nil
                        self.backgroundAlertTask = nil
                        self.endStartAssertion()
                    }
                }
                return
            }
        }
        self.backgroundAlertFlightID = nil
        self.backgroundAlertAttemptOpened = nil
        self.backgroundAlertTask?.cancel()
        self.backgroundAlertTask = nil
        self.endStartAssertion()
    }

    func receiveCaptureStateChanged(_ isCaptured: Bool, source: String = "observer", signalDetail: String? = nil) async {
        if self.scenePhase != .active {
            let detail = signalDetail ?? self.systemCaptureDetail() ?? "trait=unknown screen=unknown"
            screencastLog.info("screencast capture edge source=\(source, privacy: .public) phase=\(self.scenePhase.rawValue, privacy: .public) captured=\(isCaptured, privacy: .public) \(detail, privacy: .public)")
        }
        await self.observeCapture(isCaptured)
        await self.reconcileScreencast(reason: .captureStateChanged)
    }

    private func observeCapture(_ captured: Bool, allowTimeoutJitter: Bool = false) async {
        guard let attempt = attempts.last, attempt.captureOff == nil else { return }
        let now = clock.now()
        if !captured {
            // The stop prompt hides the scene from capture just before it
            // becomes inactive. Let the transition settle, even on a watchdog read.
            // Also settle genuine stops while backgrounded (skipping `.inactive`).
            let initialPhase = self.scenePhase
            guard initialPhase == .active || initialPhase == .background, attempt.captureOn != nil else { return }
            do { try await clock.sleep(for: .milliseconds(250)) } catch { return }
            guard self.scenePhase == initialPhase, systemCapture() == false,
                  attempts.last?.opened == attempt.opened, attempts.last?.captureOff == nil else { return }
            updateAttempt { $0.captureOff = now }
            if state == .needsAttention(.unconfirmed) {
                self.clearUnconfirmedAlert()
                self.endStartAssertion()
                state = .off
                syncWatchdog()
            }
            return
        }
        // Capture can also mean mirroring. Associate only the first new edge
        // inside our picker window, and never treat the edge as proof of video.
        let maxCaptureOn = attempt.opened.addingTimeInterval(
            Self.startingTimeoutSeconds + (allowTimeoutJitter ? Self.startingTimeoutJitterSeconds : 0)
        )
        guard attempt.alreadyCaptured == false, attempt.captureOn == nil,
              now <= maxCaptureOn,
              attempt.outcome == "pending" || attempt.outcome == "video" else { return }
        updateAttempt { $0.captureOn = now }
        self.syncBackgroundCapturePoll()
        guard case .starting(let opened, _) = state, opened == attempt.opened else { return }
        let deadline = now.addingTimeInterval(Self.startingCaptureGraceSeconds)
        state = .starting(startedAt: opened, deadline: deadline)
        defaults?.set(deadline, forKey: Key.startingDeadline)
        startStartingTimeoutTask(until: deadline)
    }

    func receiveScenePhase(_ phase: ScreencastScenePhase) {
        self.scenePhase = phase
        if phase == .active {
            self.clearUnconfirmedAlert()
            self.endStartAssertion()
        } else if phase == .background {
            if case .starting(_, let deadline) = self.state {
                let alertWindowOpen = self.attempts.last.flatMap { attempt -> Bool? in
                    guard let captureOn = attempt.captureOn, attempt.captureOff == nil else { return nil }
                    return self.clock.now() < captureOn.addingTimeInterval(Self.backgroundAlertDelaySeconds)
                } ?? false
                if deadline > self.clock.now() || alertWindowOpen {
                    // Only finish the pending handoff (or hold the 10 s alert window if the
                    // 5 s grace just ticked while reconciling). The extension records independently
                    // even if iOS denies this request or suspends us during the countdown.
                    self.acquireStartAssertionIfNeeded()
                }
            } else if self.state == .needsAttention(.unconfirmed) {
                self.scheduleBackgroundAlertIfNeeded(allowPastDeadline: false, acquireAssertion: true)
            }
        }
        self.syncBackgroundCapturePoll()
        self.syncWatchdog()
    }

    func syncWatchdog() {
        let shouldRun: Bool = {
            guard self.scenePhase == .active else { return false }
            if case .active = self.state { return true }
            if self.state == .needsAttention(.unconfirmed) { return true }
            if self.state == .needsAttention(.noVideo) {
                return self.engine.currentScreencastSources.contains(.screencast) || self.systemCapture() == true
            }
            return false
        }()

        if shouldRun {
            guard self.watchdogTask == nil else { return }
            self.watchdogTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    do {
                        try await self.clock.sleep(for: .seconds(MobileSegmentScreencastLivenessPolicy.livenessStaleWindowSeconds))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    guard self.scenePhase == .active else { return }
                    self.syncWatchdog()
                    guard !Task.isCancelled else { return }
                    if self.watchdogNeedsReconcile() {
                        await self.reconcileScreencast(reason: .livenessWatchdog)
                    }
                }
            }
        } else {
            self.watchdogTask?.cancel()
            self.watchdogTask = nil
        }
    }

    func watchdogNeedsReconcile() -> Bool {
        if state == .needsAttention(.unconfirmed), systemCapture() == false { return true }
        guard let root = try? self.rootURLProvider() else { return false }
        let runtime = self.readRuntime(root: root)
        guard let runtime else { return false }
        if self.state == .needsAttention(.noVideo) || self.state == .needsAttention(.unconfirmed) {
            if runtime.state == .writerOpen, runtime.sessionID.uuidString != self.defaults?.string(forKey: Key.priorTerminal),
               self.hasVideo(runtime, segment: runtime.currentSegmentID, root: root) { return true }
            guard self.engine.currentScreencastSources.contains(.screencast) else { return false }
            // A stalled zero-frame session can also die without sending a stop.
        }
        if runtime.state == .finalized || runtime.state == .failed { return true }
        if case .active(let current, _, _) = self.state, current != runtime.sessionID { return true }
        let handoff = self.readHandoff(root: root)
        let diagnostic = self.readDiagnostic(root: root, runtime: runtime, handoff: handoff)
        // The extension can die between the diagnostic and the final runtime write.
        if diagnostic != nil { return true }

        var candidateSegmentIDs: Set<UUID> = []
        if let seg = runtime.currentSegmentID { candidateSegmentIDs.insert(seg) }
        if let seg = handoff?.segmentID { candidateSegmentIDs.insert(seg) }
        if let seg = diagnostic?.segmentID { candidateSegmentIDs.insert(seg) }

        let scanResult = self.performScanActiveLiveness(
            root: root,
            sessionID: runtime.sessionID,
            candidateSegmentIDs: candidateSegmentIDs
        )

        return isDeadScreencastSession(
            runtime: runtime,
            diagnostic: diagnostic,
            scanResult: scanResult,
            engineSources: self.engine.currentScreencastSources,
            managerState: self.state,
            now: self.clock.now()
        )
    }

    func performScanActiveLiveness(
        root: URL,
        sessionID: UUID,
        candidateSegmentIDs: Set<UUID>
    ) -> ScreencastLivenessScanResult {
        let now = self.clock.now()
        if let custom = self.sessionLivenessScanner {
            return custom(root, sessionID, candidateSegmentIDs, now)
        }
        return scanActiveLiveness(root: root, sessionID: sessionID, candidateSegmentIDs: candidateSegmentIDs, now: now)
    }

    private var handlerSignals: [Date] {
        self.localDefaults.array(forKey: Key.handlerSignals) as? [Date] ?? []
    }

    func notePickerButtonMissing() {
        self.localDefaults.set(self.clock.now(), forKey: Key.missingPickerButton)
    }

    func notePickerWillOpen() {
        if case .active = self.state {
            return
        }
        let captured = systemCapture()
        // Opening a stop sheet must not overwrite the attempt it describes.
        if captured != false, state == .needsAttention(.unconfirmed) || state == .needsAttention(.noVideo) { return }
        if case .starting = state, captured == true, attempts.last?.captureOn != nil { return }
        if attempts.last?.outcome == "pending" {
            if let root = try? rootURLProvider() {
                recordStartEvidence(root: root, runtime: readRuntime(root: root))
            }
            if attempts.last?.outcome == "pending" { updateAttempt { $0.outcome = "retried" } }
        }
        self.beginStarting()
        guard case .starting(let opened, _) = state else { return }
        attempts = Array(attempts.suffix(4)) + [Attempt(opened: opened, alreadyCaptured: captured)]
        self.syncBackgroundCapturePoll()
    }

    func beginStarting() {
        self.clearUnconfirmedAlert()
        self.endStartAssertion()
        self.clearSystemEnded()
        let prior: UUID? = (try? self.rootURLProvider()).flatMap { root in
            guard let runtime = self.readRuntime(root: root) else { return nil }
            if runtime.state == .failed || runtime.state == .finalized { return runtime.sessionID }
            return self.readDiagnostic(root: root, runtime: runtime, handoff: self.readHandoff(root: root))?.sessionID
        }
        self.defaults?.set(prior?.uuidString, forKey: Key.priorTerminal)
        let startedAt = self.clock.now()
        let deadline = startedAt.addingTimeInterval(Self.startingTimeoutSeconds)
        self.state = .starting(startedAt: startedAt, deadline: deadline)
        self.defaults?.set(deadline, forKey: Key.startingDeadline)
        self.startStartingTimeoutTask(until: deadline)
        self.syncWatchdog()
    }

    func dismissAttention() {
        guard case .needsAttention = self.state else { return }
        if state == .needsAttention(.unconfirmed) {
            updateAttempt { $0.outcome = "dismissed" }
        }
        if let root = try? self.rootURLProvider() {
            let runtime = self.readRuntime(root: root)
            let handoff = self.readHandoff(root: root)
            let diagnostic = self.readDiagnostic(root: root, runtime: runtime, handoff: handoff)
            if let runtime {
                // Only record priorTerminal when the session is actually terminal (matching
                // beginStarting()), so a live non-terminal broadcast is never blacklisted from
                // adopting late video frames or finalizing. Keep non-orphan diagnostic files on
                // disk so diagnosticLines(captured:) retains diagnostic=<reason> for export.
                if runtime.state == .failed || runtime.state == .finalized || diagnostic != nil {
                    self.defaults?.set(runtime.sessionID.uuidString, forKey: Key.priorTerminal)
                }
            } else {
                if let sessionID = handoff?.sessionID ?? diagnostic?.sessionID {
                    self.defaults?.set(sessionID.uuidString, forKey: Key.priorTerminal)
                }
                if let diagnostic {
                    if let segmentID = diagnostic.segmentID {
                        let segmentDiagnosticURL = MobileSegmentScreencastPaths.url(
                            root: root,
                            relativePath: MobileSegmentScreencastPaths.screenDiagnosticRelativePath(segmentID: segmentID)
                        )
                        try? FileManager.default.removeItem(at: segmentDiagnosticURL)
                    }
                    let runtimeDiagnosticURL = MobileSegmentScreencastPaths.url(
                        root: root,
                        relativePath: MobileSegmentScreencastPaths.runtimeDiagnosticRelativePath(sessionID: diagnostic.sessionID)
                    )
                    try? FileManager.default.removeItem(at: runtimeDiagnosticURL)
                }
            }
        }
        self.clearUnconfirmedAlert()
        self.endStartAssertion()
        self.clearAttention()
        self.state = .off
        self.syncWatchdog()
    }

    func concludeDeadScreencastSession(
        sessionID: UUID,
        runtime: MobileSegmentScreencastRuntimeRecord?,
        handoff: MobileSegmentScreencastHandoffRecord?,
        scanResult: ScreencastLivenessScanResult
    ) async {
        let now = self.clock.now()
        do {
            try await self.engine.stopScreencast(at: now)
        } catch {
            screencastLog.error("screencast dead session stop failed: \(String(describing: error), privacy: .public)")
        }

        switch self.state {
        case .needsAttention:
            break
        case .unavailable(.appGroupUnavailable):
            self.clearAttention()
            self.state = .off
        case .starting:
            break
        case .off, .active:
            self.state = .off
            // A session that finished on its own terms (an owner's stop, or the system's at lock)
            // just reads off. The ended line is for a session that died without finishing.
            if runtime?.state != .finalized {
                self.persistSystemEnded(at: now)
            }
        }

        let newestLiveness = if case .observed(let newest, _, _) = scanResult { newest } else { nil as Date? }
        let ageStr = newestLiveness.map { "\($0) age=\(now.timeIntervalSince($0))s" } ?? "none"
        let lastSeenStr = runtime.map { "\($0.lastSeenAt)" } ?? "none"
        screencastLog.info("screencast dead session concluded session=\(sessionID.uuidString, privacy: .public) newestLiveness=\(ageStr, privacy: .public) runtimeLastSeen=\(lastSeenStr, privacy: .public)")

        self.persistProcessed(runtime: runtime, handoff: handoff)
        self.syncWatchdog()
    }

    func reconcileScreencast(reason: ScreencastReconcileReason) async {
        // The timeout speaks only for the attempt whose timer fired: the owner may open the
        // picker again while this pass is suspended.
        let timedOutDeadline: Date? = if reason == .startingTimeout, case .starting(_, let deadline) = self.state { deadline } else { nil }
        if reason != .captureStateChanged, let captured = systemCapture() {
            await observeCapture(captured, allowTimeoutJitter: reason == .startingTimeout)
        }
        // A Darwin wake can arrive during the uploader or the engine boundary.
        // Read disk again afterwards instead of racing two adoptions of one window.
        if self.pendingReconcile?.0 != .startingTimeout || reason == .startingTimeout {
            self.pendingReconcile = (reason, timedOutDeadline)
        }
        guard !self.reconciling else { return }
        self.reconciling = true
        defer { self.reconciling = false }
        while let (trigger, deadline) = self.pendingReconcile {
            self.pendingReconcile = nil
            await self.reconcileScreencastOnce()
            self.resolveExpiredStarting(timedOutDeadline: deadline, trigger: trigger)
            if case .starting(let opened, _) = state, opened == attempts.last?.opened,
               attempts.last?.captureOff != nil, attempts.last?.broadcast == nil {
                clearStarting()
                state = .off
                updateAttempt { $0.outcome = "stoppedBeforeConfirmation" }
            }
        }
    }

    private func recordStartEvidence(root: URL, runtime: MobileSegmentScreencastRuntimeRecord?) {
        guard let attempt = attempts.last,
              attempt.outcome == "pending" || attempt.outcome == "unconfirmed" || attempt.outcome == "no_video" else { return }
        let latestStart = attempt.opened.addingTimeInterval(Self.startingTimeoutSeconds)
        let launch = attempt.initialized == nil ? readLaunch(root: root)?.initializedAt : nil
        let prior = defaults?.string(forKey: Key.priorTerminal)
        updateAttempt { item in
            if let launch, launch >= item.opened, launch <= latestStart { item.initialized = launch }
            guard let runtime, runtime.sessionID.uuidString != prior,
                  let start = runtime.launchedAt, start >= item.opened.addingTimeInterval(-1),
                  start <= latestStart, item.broadcast == nil || item.broadcast == start else { return }
            item.broadcast = start
            item.video = runtime.firstVideoAt
            if hasVideo(runtime, segment: runtime.currentSegmentID, root: root) {
                item.outcome = "video"
            } else if runtime.state == .failed || runtime.state == .finalized {
                item.outcome = runtime.state.rawValue
            }
        }
    }

    private func reconcileScreencastOnce() async {
        let root: URL
        do {
            root = try self.rootURLProvider()
        } catch {
            screencastLog.error("screencast app group unavailable: \(String(describing: error), privacy: .public)")
            self.clearUnconfirmedAlert()
            self.persistAttention(.appGroupUnavailable)
            self.clearStarting()
            self.state = .unavailable(.appGroupUnavailable)
            self.syncWatchdog()
            return
        }

        do {
            try await self.segmentUploader.reconcileActiveSegments()
        } catch {
            screencastLog.error("screencast active segment reconcile failed: \(String(describing: error), privacy: .public)")
        }

        let runtime = self.readRuntime(root: root)
        recordStartEvidence(root: root, runtime: runtime)
        // Returning from the system sheet can precede extension startup.
        if case .starting = self.state, runtime == nil { return }
        if let runtime, runtime.sessionID.uuidString == self.defaults?.string(forKey: Key.priorTerminal) {
            // A second wake can run after the deadline or a dismissal. The old
            // result is still on disk until the next extension writes its start.
            if self.engine.currentScreencastSources.contains(.screencast) {
                try? await self.engine.stopScreencast(at: self.clock.now())
            }
            if case .unavailable(.appGroupUnavailable) = self.state {
                self.clearAttention()
                self.state = .off
            }
            return
        }

        let handoff = self.readHandoff(root: root)
        let diagnostic = self.readDiagnostic(root: root, runtime: runtime, handoff: handoff)

        let scanResult: ScreencastLivenessScanResult? = {
            guard let currentSessionID = runtime?.sessionID ?? handoff?.sessionID else { return nil }
            var candidateSegmentIDs: Set<UUID> = []
            if let seg = runtime?.currentSegmentID { candidateSegmentIDs.insert(seg) }
            if let seg = handoff?.segmentID { candidateSegmentIDs.insert(seg) }
            if let seg = diagnostic?.segmentID { candidateSegmentIDs.insert(seg) }
            return self.performScanActiveLiveness(
                root: root,
                sessionID: currentSessionID,
                candidateSegmentIDs: candidateSegmentIDs
            )
        }()

        if runtime?.state != .finalized,
           let currentSessionID = runtime?.sessionID ?? handoff?.sessionID,
           let scanResult {
            if isDeadScreencastSession(
                runtime: runtime,
                diagnostic: diagnostic,
                scanResult: scanResult,
                engineSources: self.engine.currentScreencastSources,
                managerState: self.state,
                now: self.clock.now()
            ) {
                await self.concludeDeadScreencastSession(
                    sessionID: currentSessionID,
                    runtime: runtime,
                    handoff: handoff,
                    scanResult: scanResult
                )
                return
            }
        }

        if case .starting(let opened, _) = self.state, let runtime,
           runtime.lastSeenAt < opened.addingTimeInterval(-Self.attemptSkewSeconds) {
            return
        }
        let filesystem = self.filesystemState(root: root, runtime: runtime, handoff: handoff, diagnostic: diagnostic)
        let manifestResolution = filesystem.segmentID.flatMap {
            self.segmentUploader.screencastResolution(segmentID: $0)
        }
        let lastSessionID = self.defaults?.string(forKey: Key.lastSessionID).flatMap(UUID.init)
        let input = ScreencastReconcileInput(
            runtime: runtime,
            handoff: handoff,
            filesystem: filesystem,
            engineSources: self.engine.currentScreencastSources,
            manifestResolution: manifestResolution,
            lastProcessedRuntimeRevision: self.readRevision(Key.lastProcessedRuntimeRevision),
            lastProcessedHandoffRevision: self.readRevision(Key.lastProcessedHandoffRevision),
            lastSessionID: lastSessionID,
            now: self.clock.now()
        )

        var actions = deriveScreencastReconcileActions(input: input)

        if let scanResult,
           isDeadShapedDisk(
            runtime: runtime,
            diagnostic: diagnostic,
            scanResult: scanResult,
            now: self.clock.now()
        ) {
            actions.removeAll { action in
                if case .startBoundary = action { return true }
                return false
            }
        }

        do {
            try await self.apply(actions: actions, root: root, runtime: runtime, handoff: handoff, diagnostic: diagnostic)
            self.persistProcessed(runtime: runtime, handoff: handoff)
            if let runtime {
                try await self.updateRecordingState(runtime, root: root, filesystem: filesystem, scan: scanResult)
            }
            if case .unavailable(.appGroupUnavailable) = self.state {
                self.clearAttention()
                self.state = .off
            }
        } catch {
            screencastLog.error("screencast reconcile failed: \(String(describing: error), privacy: .public)")
            self.recordScreencastEvent(
                root: root,
                segmentID: filesystem.segmentID,
                reason: "reconcile_failed",
                message: DiagnosticErrorCode.describe(error)
            )
            // On a full disk this record is the write most likely to fail; say so, not "couldn't be saved".
            let attention: ScreencastAttention = MobileSegmentScreencastStoragePolicy.isOutOfSpace(error) ? .storageLow : .finalizeFailed
            self.clearUnconfirmedAlert()
            self.clearStarting()
            self.persistAttention(attention)
            self.state = .needsAttention(attention)
        }
        self.syncWatchdog()
    }
}

extension ScreencastManager {
    /// A picker deadline bounds the wait for evidence. A live writer without
    /// video or unmatched system recording warrants attention. A later frame
    /// can still confirm the session after the deadline.
    func resolveExpiredStarting(timedOutDeadline: Date? = nil, trigger: ScreencastReconcileReason? = nil) {
        guard case .starting(let attemptStartedAt, let deadline) = self.state else { return }
        let now = self.clock.now()
        guard timedOutDeadline == deadline || now >= deadline else { return }

        let root = try? self.rootURLProvider()
        let runtime = root.flatMap { self.readRuntime(root: $0) }
        let launch = root.flatMap { self.readLaunch(root: $0) }
        let heartbeat = root.flatMap { self.readHeartbeat(root: $0) }.flatMap { $0.sessionID == runtime?.sessionID ? $0 : nil }
        // Only a session the extension launched after this attempt opened the sheet belongs to it.
        // Its heartbeat carries the launch time. A runtime record alone carries its current window's
        // start, which is the launch only for the first window; a session the app never took up
        // rarely gets past it.
        let thisAttempt: MobileSegmentScreencastRuntimeRecord? = runtime.flatMap { runtime in
            guard runtime.sessionID.uuidString != self.defaults?.string(forKey: Key.priorTerminal) else { return nil }
            let launchedAt = runtime.launchedAt ?? heartbeat?.launchedAt ?? runtime.startedAt
            return launchedAt >= attemptStartedAt.addingTimeInterval(-Self.attemptSkewSeconds) ? runtime : nil
        }

        var reason = "start_timed_out"
        var detail = runtime.map { "runtime=\($0.state.rawValue) runtimeSeen=\(Self.age($0.lastSeenAt, now)) thisAttempt=\(thisAttempt != nil)" } ?? "runtime=none"
        if let trigger { detail += " trigger=\(trigger.rawValue)" }
        if let launch { detail += " launch=\(Self.age(launch.initializedAt, now))" }
        if let root, let runtime = thisAttempt {
            let scan = self.performScanActiveLiveness(
                root: root,
                sessionID: runtime.sessionID,
                candidateSegmentIDs: Set([runtime.currentSegmentID].compactMap { $0 })
            )
            let heartbeatFresh = heartbeat.map { MobileSegmentScreencastLivenessPolicy.isFresh(lastSeenAt: $0.lastSeenAt, now: now) } ?? false
            if (runtime.state == .writerOpen || runtime.state == .broadcastStarted),
               heartbeatFresh || scan.hasLiveWindow {
                // The process can be alive without ever receiving a usable frame.
                reason = "no_video"
                if let hidden = runtime.hiddenFrameCount, hidden > 0 {
                    detail += " hidden=\(hidden)(\(runtime.lastHiddenReason ?? "unknown"))"
                }
            }
            let unfinished = runtime.state == .broadcastStarted || runtime.state == .writerOpen || runtime.state == .finishing
            if unfinished, !heartbeatFresh, isDeadShapedDisk(runtime: runtime, diagnostic: nil, scanResult: scan, now: now) {
                reason = "ended_before_adopted"
                if let heartbeat { detail += " " + Self.heartbeatSummary(heartbeat, now: now) }
                self.persistSystemEnded(at: now)
            }
        }
        let captured = self.systemCapture() == true
        if captured { detail += " captured=true" }
        screencastLog.info("screencast starting resolved reason=\(reason, privacy: .public) \(detail, privacy: .public)")
        if let root {
            self.recordScreencastEvent(root: root, segmentID: thisAttempt?.currentSegmentID, reason: reason, message: detail)
        }
        let unconfirmed = thisAttempt == nil && attempts.last?.opened == attemptStartedAt
            && attempts.last?.captureOn != nil && attempts.last?.captureOff == nil
        self.clearStarting(keepStartAssertion: unconfirmed && self.scenePhase == .background)
        if attempts.last?.opened == attemptStartedAt {
            updateAttempt { $0.outcome = unconfirmed ? "unconfirmed" : reason }
        }
        if unconfirmed {
            self.state = .needsAttention(.unconfirmed)
            if self.scenePhase == .background {
                let alertWindowOpen = attempts.last?.captureOn.map {
                    self.clock.now() < $0.addingTimeInterval(Self.backgroundAlertDelaySeconds)
                } ?? false
                self.scheduleBackgroundAlertIfNeeded(allowPastDeadline: true, acquireAssertion: alertWindowOpen)
            }
        } else if reason == "no_video" {
            self.clearUnconfirmedAlert()
            self.persistAttention(.noVideo)
            self.state = .needsAttention(.noVideo)
        } else {
            self.clearUnconfirmedAlert()
            self.state = .off
        }
        self.syncWatchdog()
    }

    /// A broadcast's start is stamped by the extension's clock and the attempt's by the app's;
    /// both are this device's, so a little slack covers rounding, not drift.
    nonisolated static let attemptSkewSeconds: TimeInterval = 2

    func restoreStartingState() {
        guard let deadline = self.defaults?.object(forKey: Key.startingDeadline) as? Date else {
            if attempts.last?.outcome == "unconfirmed", attempts.last?.captureOff == nil {
                state = .needsAttention(.unconfirmed)
            }
            return
        }
        let pending = attempts.last.flatMap { $0.outcome == "pending" ? $0.opened : nil }
        state = .starting(startedAt: pending ?? deadline.addingTimeInterval(-Self.startingTimeoutSeconds), deadline: deadline)
        if pending != nil || deadline > clock.now() {
            // Even an expired picker gets a disk reconciliation before deciding.
            startStartingTimeoutTask(until: deadline)
        } else {
            resolveExpiredStarting()
        }
    }

    func startStartingTimeoutTask(until deadline: Date) {
        self.startingTimeoutTask?.cancel()
        let delay = max(0, deadline.timeIntervalSince(self.clock.now()))
        self.startingTimeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: .milliseconds(Int(delay * 1_000)))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self.reconcileScreencast(reason: .startingTimeout)
        }
    }

    func clearStarting(keepStartAssertion: Bool = false) {
        if !keepStartAssertion {
            self.endStartAssertion()
        }
        self.backgroundCapturePollTask?.cancel()
        self.backgroundCapturePollTask = nil
        self.startingTimeoutTask?.cancel()
        self.startingTimeoutTask = nil
        self.defaults?.removeObject(forKey: Key.startingDeadline)
    }

    func readRuntime(root: URL) -> MobileSegmentScreencastRuntimeRecord? {
        let url = MobileSegmentScreencastPaths.url(root: root, relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        return try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastRuntimeRecord.self, from: url)
    }

    func readLaunch(root: URL) -> MobileSegmentScreencastLaunchRecord? {
        let url = MobileSegmentScreencastPaths.url(root: root, relativePath: MobileSegmentScreencastPaths.launchRelativePath())
        return try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastLaunchRecord.self, from: url)
    }

    func readHeartbeat(root: URL) -> MobileSegmentScreencastHeartbeat? {
        let url = MobileSegmentScreencastPaths.url(root: root, relativePath: MobileSegmentScreencastPaths.heartbeatRelativePath())
        return try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastHeartbeat.self, from: url)
    }

    func readHandoff(root: URL) -> MobileSegmentScreencastHandoffRecord? {
        let url = MobileSegmentScreencastPaths.url(root: root, relativePath: MobileSegmentScreencastPaths.handoffRelativePath())
        return try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastHandoffRecord.self, from: url)
    }

    func readDiagnostic(
        root: URL,
        runtime: MobileSegmentScreencastRuntimeRecord?,
        handoff: MobileSegmentScreencastHandoffRecord?
    ) -> MobileSegmentScreencastDiagnostic? {
        let currentSessionID = runtime?.sessionID ?? handoff?.sessionID
        let currentHandoff = (runtime != nil && handoff?.sessionID != runtime?.sessionID) ? nil : handoff

        var candidateIDs: [UUID] = []
        if let runtimeSegmentID = runtime?.currentSegmentID {
            candidateIDs.append(runtimeSegmentID)
        }
        if let handoffSegmentID = currentHandoff?.segmentID {
            candidateIDs.append(handoffSegmentID)
        }

        for segmentID in candidateIDs {
            let segmentDiagnostic = MobileSegmentScreencastPaths.url(
                root: root,
                relativePath: MobileSegmentScreencastPaths.screenDiagnosticRelativePath(segmentID: segmentID)
            )
            if let diagnostic = try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastDiagnostic.self, from: segmentDiagnostic) {
                if currentSessionID == nil || diagnostic.sessionID == currentSessionID {
                    return diagnostic
                }
            }
        }
        guard let sessionID = currentSessionID else { return nil }
        let runtimeDiagnostic = MobileSegmentScreencastPaths.url(
            root: root,
            relativePath: MobileSegmentScreencastPaths.runtimeDiagnosticRelativePath(sessionID: sessionID)
        )
        if let diagnostic = try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastDiagnostic.self, from: runtimeDiagnostic) {
            if diagnostic.sessionID == sessionID {
                return diagnostic
            }
        }
        return nil
    }

    func filesystemState(
        root: URL,
        runtime: MobileSegmentScreencastRuntimeRecord?,
        handoff: MobileSegmentScreencastHandoffRecord?,
        diagnostic: MobileSegmentScreencastDiagnostic?
    ) -> ScreencastFilesystemState {
        let currentSessionID = runtime?.sessionID ?? handoff?.sessionID
        let currentHandoff = (runtime != nil && handoff?.sessionID != runtime?.sessionID) ? nil : handoff
        let currentDiagnostic = (currentSessionID != nil && diagnostic?.sessionID != currentSessionID) ? nil : diagnostic

        let segmentID = currentDiagnostic?.segmentID
            ?? runtime?.currentSegmentID
            ?? currentHandoff?.segmentID
        guard let segmentID else {
            return ScreencastFilesystemState(
                segmentID: nil,
                screenExists: false,
                partExists: false,
                hasFreshLiveness: false,
                terminalDiagnostic: currentDiagnostic
            )
        }
        let screenURL = MobileSegmentScreencastPaths.url(
            root: root,
            relativePath: MobileSegmentScreencastPaths.screenRelativePath(segmentID: segmentID)
        )
        let partURL = MobileSegmentScreencastPaths.url(
            root: root,
            relativePath: MobileSegmentScreencastPaths.screenPartRelativePath(segmentID: segmentID)
        )
        let livenessURL = MobileSegmentScreencastPaths.url(
            root: root,
            relativePath: MobileSegmentScreencastPaths.screenLivenessRelativePath(segmentID: segmentID)
        )
        let liveness = try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastSegmentLiveness.self, from: livenessURL)
        let hasFreshLiveness = liveness.map {
            $0.segmentID == segmentID
                && (currentSessionID == nil || $0.sessionID == currentSessionID)
                && MobileSegmentScreencastLivenessPolicy.isFresh(lastSeenAt: $0.lastSeenAt, now: self.clock.now())
        } ?? false
        return ScreencastFilesystemState(
            segmentID: segmentID,
            screenExists: FileManager.default.fileExists(atPath: screenURL.path),
            partExists: FileManager.default.fileExists(atPath: partURL.path),
            hasFreshLiveness: hasFreshLiveness,
            terminalDiagnostic: currentDiagnostic
        )
    }

    /// A process heartbeat proves the extension is alive. Only the writer can
    /// confirm the first frame, even when we missed every wake during startup.
    private func updateRecordingState(
        _ runtime: MobileSegmentScreencastRuntimeRecord,
        root: URL,
        filesystem: ScreencastFilesystemState,
        scan: ScreencastLivenessScanResult?
    ) async throws {
        if runtime.state == .finalized || runtime.state == .failed || filesystem.terminalDiagnostic != nil {
            if self.engine.currentScreencastSources.contains(.screencast) {
                try await self.engine.stopScreencast(at: self.clock.now())
            }
            self.clearUnconfirmedAlert()
            self.clearStarting()
            if runtime.state == .failed || filesystem.terminalDiagnostic != nil {
                self.state = .needsAttention(screencastAttention(for: filesystem.terminalDiagnostic?.reason ?? .writerFailure))
            } else if runtime.sessionHasVideo == false {
                // Once stopped, even a short broadcast is known to have saved
                // no video. Dismissing the picker never produces this record.
                self.persistAttention(.noVideo)
                self.state = .needsAttention(.noVideo)
            } else {
                if runtime.sessionHasVideo == true {
                    self.clearAttention()
                }
                self.state = .off
            }
            return
        }
        guard !filesystem.screenExists,
              scan?.hasLiveWindow == true ||
              MobileSegmentScreencastLivenessPolicy.isFresh(lastSeenAt: runtime.lastSeenAt, now: self.clock.now())
        else { return }
        let published = self.readHandoff(root: root)
        let segment = runtime.currentSegmentID ?? (published?.sessionID == runtime.sessionID ? published?.segmentID : nil)
        guard let segment else { return }
        guard self.hasVideo(runtime, segment: segment, root: root) else {
            if case .starting = self.state { return }
            if state == .needsAttention(.unconfirmed), let start = runtime.launchedAt, attempts.last?.broadcast == start {
                // This writer arrived after its grace. Keep watching for its
                // first frame without giving the same attempt another deadline.
                self.clearUnconfirmedAlert()
                self.endStartAssertion()
                updateAttempt { $0.outcome = "no_video" }
                persistAttention(.noVideo)
                state = .needsAttention(.noVideo)
            } else if state != .needsAttention(.noVideo) {
                beginStarting()
            }
            return
        }
        self.clearStarting()
        self.clearSystemEnded()
        self.confirmVideo(sessionID: runtime.sessionID, segmentID: segment, startedAt: runtime.startedAt)
    }

    private func hasVideo(_ runtime: MobileSegmentScreencastRuntimeRecord, segment: UUID?, root: URL) -> Bool {
        if runtime.sessionHasVideo == true || runtime.acceptedFrameCount > 0 { return true }
        guard let segment else { return false }
        // Liveness is published before the runtime snapshot. A missed wake or
        // failed snapshot must not hide a confirmed frame from the watchdog.
        let url = MobileSegmentScreencastPaths.url(
            root: root, relativePath: MobileSegmentScreencastPaths.screenLivenessRelativePath(segmentID: segment)
        )
        guard let live = try? MobileSegmentScreencastJSONStore.read(MobileSegmentScreencastSegmentLiveness.self, from: url),
              live.sessionID == runtime.sessionID, live.segmentID == segment,
              MobileSegmentScreencastLivenessPolicy.isFresh(lastSeenAt: live.lastSeenAt, now: self.clock.now())
        else { return false }
        return live.acceptedFrameCount > 0
    }

    private func confirmVideo(sessionID: UUID, segmentID: UUID, startedAt: Date) {
        self.clearUnconfirmedAlert()
        self.endStartAssertion()
        self.clearAttention()
        self.persistEnrolled()
        self.state = .active(sessionID: sessionID, segmentID: segmentID, startedAt: startedAt)
    }

    func apply(
        actions: [ScreencastReconcileAction],
        root: URL,
        runtime: MobileSegmentScreencastRuntimeRecord?,
        handoff: MobileSegmentScreencastHandoffRecord?,
        diagnostic: MobileSegmentScreencastDiagnostic?
    ) async throws {
        guard !(actions.count == 1 && actions.first == .noOp) else { return }
        var currentHandoff = handoff
        if let runtime, let handoff,
           handoff.sessionID != runtime.sessionID || (runtime.currentSegmentID != nil && handoff.segmentID != runtime.currentSegmentID) {
            currentHandoff = nil
        }
        for action in actions {
            switch action {
            case .startBoundary(_, let sessionID):
                guard let runtime else { continue }
                let handoff = try await self.engine.joinScreencast(runtime)
                // Revision one belongs to the extension. A first frame may have
                // opened its own window since we read the startup record.
                let published = self.handoff(
                    handoff, sessionID: sessionID,
                    minimumRevision: max(1, self.readRevision(Key.lastProcessedHandoffRevision), runtime.currentHandoffRevision ?? 0) + 1,
                    now: self.clock.now()
                )
                try self.writeHandoff(published, root: root)
                self.darwin.postChanged()
                currentHandoff = published
                self.defaults?.set(sessionID.uuidString, forKey: Key.lastSessionID)
                self.persistEnrolled()
            case .recordFinalized(let segmentID):
                let artifactURL = MobileSegmentScreencastPaths.url(
                    root: root,
                    relativePath: currentHandoff?.screenFinalRelativePath ?? MobileSegmentScreencastPaths.screenRelativePath(segmentID: segmentID)
                )
                let startedAt = currentHandoff?.startedAt ?? runtime?.startedAt ?? self.clock.now()
                let endedAt = diagnostic?.endedAt ?? runtime?.lastSeenAt ?? self.clock.now()
                try self.segmentUploader.recordScreencastFinalized(
                    segmentID: segmentID,
                    artifactURL: artifactURL,
                    startedAt: startedAt,
                    endedAt: endedAt,
                    durationS: min(endedAt.timeIntervalSince(startedAt), MobileSegmentDuration.rotationCeiling)
                )
            case .recordNoArtifact(let segmentID, let reason):
                let startedAt = currentHandoff?.startedAt ?? runtime?.startedAt ?? self.clock.now()
                let endedAt = diagnostic?.endedAt ?? runtime?.lastSeenAt ?? self.clock.now()
                try self.segmentUploader.recordScreencastNoArtifact(
                    segmentID: segmentID,
                    startedAt: startedAt,
                    endedAt: endedAt,
                    durationS: endedAt.timeIntervalSince(startedAt),
                    reason: reason
                )
            case .recordFailed(let segmentID, let reason):
                let startedAt = currentHandoff?.startedAt ?? runtime?.startedAt ?? self.clock.now()
                let endedAt = diagnostic?.endedAt ?? runtime?.lastSeenAt ?? self.clock.now()
                try self.segmentUploader.recordScreencastFinalizeFailed(
                    segmentID: segmentID,
                    startedAt: startedAt,
                    endedAt: endedAt,
                    reason: reason
                )
            case .stopBoundary(let endedAt):
                try await self.engine.stopScreencast(at: endedAt)
                if case .active = self.state { self.state = .off }
            case .keepLivePart:
                self.persistEnrolled()
            case .surfaceAttention(let reason):
                let attention = screencastAttention(for: reason)
                if diagnostic == nil, self.state != .needsAttention(attention) {
                    // The extension stopped without writing why: say so, rather than nothing.
                    self.recordScreencastEvent(
                        root: root,
                        segmentID: runtime?.currentSegmentID,
                        reason: "failed_without_diagnostic",
                        message: nil
                    )
                }
                self.clearUnconfirmedAlert()
                self.persistAttention(attention)
                self.clearStarting()
                self.state = .needsAttention(attention)
            case .noOp:
                break
            }
        }
    }

    /// A screen fault the app found, for the diagnostics export. Off the main actor, like the
    /// other sources' records.
    private func recordScreencastEvent(root: URL, segmentID: UUID?, reason: String, message: String?) {
        let events = JournalEventStore(rootURL: JournalEventStore.directory(inAppGroupRoot: root))
        let now = self.clock.now()
        Task.detached {
            do {
                try events.recordDiagnostic(
                    segmentID: segmentID,
                    source: .screencast,
                    reason: reason,
                    captureAt: nil,
                    now: now,
                    detail: message.map { JournalEventDetail(message: $0) }
                )
            } catch {
                Logger(subsystem: "app.solstone.swift", category: "screencast")
                    .error("screencast event not recorded reason=\(reason, privacy: .public)")
            }
        }
    }

    func writeHandoff(_ handoff: MobileSegmentScreencastHandoffRecord, root: URL) throws {
        let url = MobileSegmentScreencastPaths.url(root: root, relativePath: MobileSegmentScreencastPaths.handoffRelativePath())
        try MobileSegmentScreencastJSONStore.write(handoff, to: url)
    }

    @discardableResult
    func publishRolloverHandoff(_ handoff: MobileSegmentScreencastHandoffRecord) -> Bool {
        do {
            let root = try self.rootURLProvider()
            let current = self.readHandoff(root: root)
            // A previous broadcast can still own the file. The engine minted
            // this segment ID from the incoming session and schedule.
            let sessionID = handoff.sessionID
            let published = self.handoff(
                handoff,
                sessionID: sessionID,
                minimumRevision: max(current?.revision ?? 0, self.readRevision(Key.lastProcessedHandoffRevision)) + 1,
                now: self.clock.now()
            )
            try self.writeHandoff(published, root: root)
            let onDisk = self.readHandoff(root: root)
            guard let onDisk, onDisk.revision == published.revision else {
                return false
            }
            self.darwin.postChanged()
            self.persistEnrolled()
            if case .active(let active, _, _) = self.state, active == sessionID {
                self.confirmVideo(sessionID: sessionID, segmentID: published.segmentID, startedAt: published.startedAt)
            }
            self.syncWatchdog()
            return true
        } catch {
            screencastLog.error("screencast rollover handoff publish failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func handoff(
        _ record: MobileSegmentScreencastHandoffRecord,
        sessionID: UUID,
        minimumRevision: Int64,
        now: Date
    ) -> MobileSegmentScreencastHandoffRecord {
        MobileSegmentScreencastHandoffRecord(
            revision: max(record.revision, minimumRevision),
            eventID: UUID(),
            sessionID: sessionID,
            segmentID: record.segmentID,
            sourceSetVersion: record.sourceSetVersion,
            sourceSet: record.sourceSet.sorted { $0.rawValue < $1.rawValue },
            startedAt: record.startedAt,
            segmentDirectoryRelativePath: record.segmentDirectoryRelativePath,
            screenPartRelativePath: record.screenPartRelativePath,
            screenFinalRelativePath: record.screenFinalRelativePath,
            desiredState: .writing,
            scheduleAnchorMs: record.scheduleAnchorMs,
            schedulePeriodSeconds: record.schedulePeriodSeconds,
            lastHostUpdateAt: now
        )
    }

    func persistProcessed(
        runtime: MobileSegmentScreencastRuntimeRecord?,
        handoff: MobileSegmentScreencastHandoffRecord?
    ) {
        if let runtime {
            self.defaults?.set(runtime.revision, forKey: Key.lastProcessedRuntimeRevision)
        }
        if let handoff, (runtime == nil || handoff.sessionID == runtime?.sessionID) {
            self.defaults?.set(handoff.revision, forKey: Key.lastProcessedHandoffRevision)
        }
    }

    func readRevision(_ key: String) -> Int64 {
        Int64(self.defaults?.integer(forKey: key) ?? 0)
    }

    func persistAttention(_ attention: ScreencastAttention) {
        self.defaults?.set(attention.rawValue, forKey: Key.lastAttentionReason)
        self.defaults?.set(self.clock.now(), forKey: Key.lastAttentionAt)
    }

    func clearAttention() {
        self.defaults?.removeObject(forKey: Key.lastAttentionReason)
        self.defaults?.removeObject(forKey: Key.lastAttentionAt)
    }
}

extension ScreencastManager {
    /// The screen block of the diagnostics export. Unlike the other sources it prints whenever a
    /// broadcast session is on disk, not only on attention: an extension that died reads as fine
    /// from the app, and the export is the one place its last heartbeat can show. `captured` is
    /// the system's capture state, read by the caller: true under any screen capture (the red
    /// pill, Control Center recording, mirroring), so it says capture is on, not whose it is.
    func diagnosticLines(captured: Bool?) -> [String] {
        let now = self.clock.now()
        let root = try? self.rootURLProvider()
        let runtime = root.flatMap { self.readRuntime(root: $0) }
        let launch = root.flatMap { self.readLaunch(root: $0) }
        let receipts = self.handlerSignals
        let missing = self.localDefaults.object(forKey: Key.missingPickerButton) as? Date
        guard runtime != nil || launch != nil || self.state != .off || self.isEnrolled ||
            !attempts.isEmpty || !receipts.isEmpty || missing != nil else { return [] }

        var head = "screen: state=\(Self.diagnosticLabel(self.state, now: now))"
        head += " enrolled=\(self.isEnrolled)"
        if let captured { head += " captured=\(captured)" }
        if let launch { head += " launch=\(Self.age(launch.initializedAt, now))" }
        if let ended = self.systemEndedAt { head += " systemEnded=\(Self.age(ended, now))" }
        if let reason = self.defaults?.string(forKey: Key.lastAttentionReason) {
            let at = (self.defaults?.object(forKey: Key.lastAttentionAt) as? Date).map { " \(Self.age($0, now))" } ?? ""
            head += " lastAttention=\(reason)\(at)"
        }
        if let missing { head += " pickerButtonMissing=\(missing.ISO8601Format())" }
        if !receipts.isEmpty {
            head += " handlerSignalReceived=" + receipts.map { $0.ISO8601Format() }.joined(separator: ",")
        }
        var lines = [head] + attempts.reversed().map(\.line)

        guard let root, let runtime else { return lines }
        let lastSessionID = self.defaults?.string(forKey: Key.lastSessionID).flatMap(UUID.init)
        var line = "screen runtime: state=\(runtime.state.rawValue)"
        line += " session=\(runtime.sessionID.uuidString.prefix(8))"
        line += " lastSession=\(runtime.sessionID == lastSessionID)"
        line += " started=\(Self.age(runtime.startedAt, now))"
        line += " runtimeSeen=\(Self.age(runtime.lastSeenAt, now))"
        if let segmentID = runtime.currentSegmentID { line += " segment=\(segmentID.uuidString.prefix(8))" }
        line += " frames=\(runtime.acceptedFrameCount)/\(runtime.droppedFrameCount)"
        if let hidden = runtime.hiddenFrameCount, hidden > 0 {
            line += " hidden=\(hidden)(\(runtime.lastHiddenReason ?? "unknown"))"
        }
        if let hasVideo = runtime.sessionHasVideo { line += " sessionHasVideo=\(hasVideo)" }
        if let heartbeat = self.readHeartbeat(root: root), heartbeat.sessionID == runtime.sessionID {
            line += " " + Self.heartbeatSummary(heartbeat, now: now)
        } else {
            line += " heartbeat=none"
        }
        let handoff = self.readHandoff(root: root)
        if let diagnostic = self.readDiagnostic(root: root, runtime: runtime, handoff: handoff) {
            line += " diagnostic=\(diagnostic.reason.rawValue)"
        }
        lines.append(line)
        return lines
    }

    nonisolated static func diagnosticLabel(_ state: State, now: Date) -> String {
        switch state {
        case .off: "off"
        case .starting(_, let deadline):
            deadline > now ? "starting(deadline in \(Int(deadline.timeIntervalSince(now)))s)" : "starting(deadline passed \(Int(now.timeIntervalSince(deadline)))s ago)"
        case .active(let sessionID, _, _): "active(\(sessionID.uuidString.prefix(8)))"
        case .needsAttention(let attention): "needsAttention(\(attention.rawValue))"
        case .unavailable(let reason): "unavailable(\(reason.rawValue))"
        }
    }

    nonisolated static func age(_ date: Date, _ now: Date) -> String {
        "\(Int(now.timeIntervalSince(date)))s ago"
    }

    nonisolated static func heartbeatSummary(_ heartbeat: MobileSegmentScreencastHeartbeat, now: Date) -> String {
        var text = "heartbeat=\(Self.age(heartbeat.lastSeenAt, now)) alive=\(Int(heartbeat.lastSeenAt.timeIntervalSince(heartbeat.launchedAt)))s"
        if let bytes = heartbeat.footprintBytes { text += String(format: " footprint=%.1fMB", Double(bytes) / 1_048_576) }
        if let bytes = heartbeat.availableBytes { text += String(format: " headroom=%.1fMB", Double(bytes) / 1_048_576) }
        return text
    }
}

private nonisolated final class ScreencastDarwinCallbackBox: Sendable {
    let handler: @MainActor @Sendable () -> Void

    init(handler: @escaping @MainActor @Sendable () -> Void) {
        self.handler = handler
    }

    @MainActor
    func notify() {
        self.handler()
    }
}

private nonisolated final class ScreencastDarwinObserverToken: Sendable {
    private let box: ScreencastDarwinCallbackBox
    private let name: String
    private let active = OSAllocatedUnfairLock(initialState: true)

    init(box: ScreencastDarwinCallbackBox, name: String) {
        self.box = box
        self.name = name
    }

    func invalidate() {
        let shouldRemove = self.active.withLock { isActive in
            guard isActive else { return false }
            isActive = false
            return true
        }
        guard shouldRemove else { return }
        let box = self.box
        let name = self.name
        let remove: @Sendable () -> Void = {
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(box).toOpaque(),
                CFNotificationName(name as CFString),
                nil
            )
        }
        if Thread.isMainThread {
            remove()
        } else {
            DispatchQueue.main.async(execute: remove)
        }
    }

    deinit {
        self.invalidate()
    }
}

private let screencastDarwinCallback: CFNotificationCallback = { _, observer, _, _, _ in
    guard let observer else { return }
    let box = Unmanaged<ScreencastDarwinCallbackBox>.fromOpaque(observer).takeUnretainedValue()
    Task { @MainActor in
        box.notify()
    }
}

private nonisolated func terminalActions(
    primary: ScreencastReconcileAction,
    engineSources: Set<MobileSegmentSource>,
    boundaryAt: Date
) -> [ScreencastReconcileAction] {
    if engineSources.contains(.screencast) {
        return [primary, .stopBoundary(endedAt: boundaryAt)]
    }
    return [primary]
}

private nonisolated func screencastAttention(
    for reason: MobileSegmentScreencastDiagnosticReason
) -> ScreencastAttention {
    switch reason {
    case .storageLow:
        .storageLow
    case .noVideo:
        .noVideo
    case .appGroupUnavailable:
        .appGroupUnavailable
    case .finalizeTimeout, .writerFailure, .filesystemHandoffFailure:
        .finalizeFailed
    }
}
