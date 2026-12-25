// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreMedia
import Foundation
import ReplayKit
import os

nonisolated private let screencastHandlerLog = Logger(subsystem: "app.solstone.swift", category: "screencast-extension")

/// Broadcast Upload Extension entry point.
///
/// `nonisolated` keeps ReplayKit sample delivery off the app's default main
/// actor. Durable App Group JSON is the only cross-process source of truth;
/// Darwin notifications only wake host reconciliation.
/// Session, writers and timer are confined to workQueue. The debug probe
/// serializes its own reads. Only ReplayKit's stop request runs off-queue.
nonisolated final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    private let workQueue = DispatchQueue(label: "app.solstone.swift.broadcast.work")
    private let sessionID = UUID()
    private let writer = ScreencastBroadcastWriter()
    private let audioWriter = ScreencastBroadcastAudioWriter()
    private struct EarlyDiagnostic: Sendable {
        let rootURL: URL
        let reason: String
        let message: String
        let captureAt: Date
    }

    private struct StartOutcome: Sendable {
        let stopError: NSError?
        let diagnostic: EarlyDiagnostic?
    }

    private var session: ScreencastBroadcastSession?
    private var timer: DispatchSourceTimer?
    private var isStarting = false
    private var deferredStartError: NSError?
    #if DEBUG
    private let micProbe = ScreencastMicProbe()
    #endif

    override init() {
        super.init()
        Self.recordLaunch()
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let startedAt = Date()
        screencastHandlerLog.notice("broadcast started session=\(self.sessionID.uuidString.prefix(8), privacy: .public)")

        let outcome: StartOutcome = self.workQueue.sync {
            self.isStarting = true
            self.deferredStartError = nil
            var stopError: NSError?
            var diagnostic: EarlyDiagnostic?
            defer {
                self.isStarting = false
                self.deferredStartError = nil
            }

            do {
                try GlowIsolation.beginBroadcast()
            } catch {
                let detail = DiagnosticErrorCode.describe(error)
                screencastHandlerLog.error("glow isolation beginBroadcast failed: \(detail, privacy: .public)")
                if let rootURL = try? AppGroupContainer.rootURL() {
                    Self.writeEarlyFailure(rootURL: rootURL, sessionID: self.sessionID, message: detail, now: startedAt)
                    Self.postChanged()
                    diagnostic = EarlyDiagnostic(rootURL: rootURL, reason: "glow_isolation_failed", message: detail, captureAt: startedAt)
                }
                stopError = Self.error(MobileSegmentScreencastDiagnosticReason.appGroupUnavailable.ownerSentence)
                return StartOutcome(stopError: stopError, diagnostic: diagnostic)
            }
            #if DEBUG
            self.micProbe.broadcastStarted()
            #endif
            // The app's launch check stopped or held it: no screen is recorded.
            if let blocked = Self.ageSignalBlock() {
                let gateOutcome = blocked.outcome.rawValue
                screencastHandlerLog.notice("broadcast blocked by age signal outcome=\(gateOutcome, privacy: .public)")
                if let rootURL = try? AppGroupContainer.rootURL() {
                    Self.writeEarlyFinalized(rootURL: rootURL, sessionID: self.sessionID, now: startedAt)
                    Self.postChanged()
                    diagnostic = EarlyDiagnostic(rootURL: rootURL, reason: "age_signal_blocked", message: gateOutcome, captureAt: startedAt)
                }
                stopError = Self.error(blocked.line)
                return StartOutcome(stopError: stopError, diagnostic: diagnostic)
            }
            do {
                let rootURL = try AppGroupContainer.rootURL()
                let session = ScreencastBroadcastSession(
                    rootURL: rootURL,
                    writer: self.writer,
                    audioWriter: self.audioWriter,
                    clock: { Date() },
                    postChanged: {
                        Self.postChanged()
                    },
                    finishWithError: { [weak self] error in
                        self?.requestStop(error)
                    }
                )
                self.session = session
                session.broadcastStarted(sessionID: self.sessionID)
                guard session.isBroadcastActive else {
                    return StartOutcome(stopError: self.deferredStartError, diagnostic: nil)
                }

                let timer = DispatchSource.makeTimerSource(queue: self.workQueue)
                timer.schedule(
                    deadline: .now() + MobileSegmentScreencastLivenessPolicy.livenessRefreshIntervalSeconds,
                    repeating: MobileSegmentScreencastLivenessPolicy.livenessRefreshIntervalSeconds
                )
                timer.setEventHandler { [weak self] in
                    guard self?.session?.isBroadcastActive == true else {
                        self?.timer?.cancel()
                        return
                    }
                    // A check that stops or holds the app mid-broadcast ends it on the next tick.
                    if let blocked = Self.ageSignalBlock() {
                        screencastHandlerLog.notice("broadcast stopped mid-session by age signal outcome=\(blocked.outcome.rawValue, privacy: .public)")
                        self?.timer?.cancel()
                        self?.session?.broadcastFinished()
                        self?.session = nil
                        self?.stopFromWriter(Self.error(blocked.line))
                        return
                    }
                    self?.session?.tick()
                }
                timer.resume()
                self.timer = timer
            } catch {
                screencastHandlerLog.error("broadcast start failed: \(String(describing: error), privacy: .public)")
                stopError = Self.error(MobileSegmentScreencastDiagnosticReason.appGroupUnavailable.ownerSentence)
            }
            return StartOutcome(stopError: stopError ?? self.deferredStartError, diagnostic: diagnostic)
        }

        if let diagnostic = outcome.diagnostic {
            let stopError = outcome.stopError
            self.workQueue.async { [self] in
                do {
                    try JournalEventStore(rootURL: JournalEventStore.directory(inAppGroupRoot: diagnostic.rootURL)).recordDiagnostic(
                        segmentID: nil,
                        source: .screencast,
                        reason: diagnostic.reason,
                        captureAt: diagnostic.captureAt,
                        now: diagnostic.captureAt,
                        detail: JournalEventDetail(message: diagnostic.message)
                    )
                } catch {
                    screencastHandlerLog.error("early exit diagnostic not recorded: \(String(describing: error), privacy: .public)")
                }
                if let stopError {
                    self.stopFromWriter(stopError)
                }
            }
        } else if let stopError = outcome.stopError {
            self.stopFromWriter(stopError)
        }
    }

    private func requestStop(_ error: NSError) {
        if self.isStarting {
            self.deferredStartError = error
            return
        }
        self.stopFromWriter(error)
    }

    // ReplayKit can call back into broadcastFinished, which drains workQueue.
    private func stopFromWriter(_ error: NSError) {
        DispatchQueue.global().async { [weak self] in self?.finishBroadcastWithError(error) }
    }

    override func broadcastPaused() {
        #if DEBUG
        self.micProbe.lifecycle("paused")
        #endif
        self.workQueue.async {
            self.session?.tick()
        }
    }

    override func broadcastResumed() {
        #if DEBUG
        self.micProbe.lifecycle("resumed")
        #endif
        self.workQueue.async {
            self.session?.tick()
        }
    }

    override func broadcastFinished() {
        screencastHandlerLog.notice("broadcast finished session=\(self.sessionID.uuidString.prefix(8), privacy: .public)")
        #if DEBUG
        self.micProbe.broadcastFinished()
        #endif
        self.workQueue.sync {
            self.timer?.cancel()
            self.timer = nil
            self.session?.broadcastFinished()
            self.session = nil
        }
    }

    override func processSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        with sampleBufferType: RPSampleBufferType
    ) {
        let kind = Self.sampleKind(from: sampleBufferType)
        #if DEBUG
        if !GlowIsolation.hidesSample(sampleBuffer) {
            self.micProbe.record(sampleBuffer, kind: kind)
        }
        #endif
        guard MobileSegmentScreencastSamplePolicy.accepts(kind) else { return }
        // ReplayKit owns the samples only through this callback. Its serial delivery
        // also bounds memory while a window is being sealed on the writer queue.
        self.workQueue.sync {
            self.session?.processSampleBuffer(sampleBuffer, kind: kind)
        }
    }

    private static func sampleKind(from sampleBufferType: RPSampleBufferType) -> MobileSegmentScreencastSampleKind {
        switch sampleBufferType {
        case .video:
            .video
        case .audioApp:
            .audioApp
        case .audioMic:
            .audioMic
        @unknown default:
            .unknown
        }
    }

    private static func postChanged() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(MobileSegmentScreencastNotifications.changed as CFString),
            nil,
            nil,
            true
        )
    }

    private static func ageSignalBlock() -> (outcome: AgeSignalOutcome, line: String)? {
        let outcome = AgeSignalGate.live.outcome
        switch outcome {
        case .run: return nil
        case .stopped: return (outcome, AppStrings.ios_app_agesignalunder13())
        case .held: return (outcome, AppStrings.ios_app_agesignalhold())
        }
    }

    private static func recordLaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundleVersion = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        screencastHandlerLog.notice(
            "broadcast handler initialized pid=\(pid, privacy: .public) build=\(bundleVersion ?? "unknown", privacy: .public)"
        )
        do {
            let rootURL = try AppGroupContainer.rootURL()
            let record = MobileSegmentScreencastLaunchRecord(
                initializedAt: Date(),
                pid: pid,
                bundleVersion: bundleVersion
            )
            let url = MobileSegmentScreencastPaths.url(
                root: rootURL,
                relativePath: MobileSegmentScreencastPaths.launchRelativePath()
            )
            try MobileSegmentScreencastJSONStore.write(record, to: url)
        } catch {
            screencastHandlerLog.error("broadcast launch stamp failed: \(DiagnosticErrorCode.describe(error), privacy: .public)")
        }
    }

    private static func writeEarlyFailure(rootURL: URL, sessionID: UUID, message: String, now: Date) {
        let diagnostic = MobileSegmentScreencastDiagnostic(
            sessionID: sessionID,
            segmentID: nil,
            handoffRevision: nil,
            reason: .appGroupUnavailable,
            message: message,
            startedAt: now,
            endedAt: now,
            acceptedFrameCount: 0,
            droppedFrameCount: 0,
            createdAt: now
        )
        let diagnosticURL = MobileSegmentScreencastPaths.url(
            root: rootURL,
            relativePath: MobileSegmentScreencastPaths.runtimeDiagnosticRelativePath(sessionID: sessionID)
        )
        try? MobileSegmentScreencastJSONStore.write(diagnostic, to: diagnosticURL)

        var record = MobileSegmentScreencastRuntimeRecord(
            revision: 1,
            sessionID: sessionID,
            state: .failed,
            startedAt: now,
            lastSeenAt: now,
            currentSegmentID: nil,
            currentHandoffRevision: nil,
            acceptedFrameCount: 0,
            droppedFrameCount: 0
        )
        record.launchedAt = now
        let runtimeURL = MobileSegmentScreencastPaths.url(
            root: rootURL,
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )
        try? MobileSegmentScreencastJSONStore.write(record, to: runtimeURL)
    }

    private static func writeEarlyFinalized(rootURL: URL, sessionID: UUID, now: Date) {
        var record = MobileSegmentScreencastRuntimeRecord(
            revision: 1,
            sessionID: sessionID,
            state: .finalized,
            startedAt: now,
            lastSeenAt: now,
            currentSegmentID: nil,
            currentHandoffRevision: nil,
            acceptedFrameCount: 0,
            droppedFrameCount: 0
        )
        record.launchedAt = now
        // Leave sessionHasVideo nil so the host settles to .off rather than needsAttention(.noVideo).
        let runtimeURL = MobileSegmentScreencastPaths.url(
            root: rootURL,
            relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
        )
        try? MobileSegmentScreencastJSONStore.write(record, to: runtimeURL)
    }

    private static func error(_ description: String) -> NSError {
        NSError(
            domain: "app.solstone.swift.broadcast",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: description, NSLocalizedFailureReasonErrorKey: description]
        )
    }
}
