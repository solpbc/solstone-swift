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
nonisolated final class SampleHandler: RPBroadcastSampleHandler {
    private let workQueue = DispatchQueue(label: "app.solstone.swift.broadcast.work")
    private let sessionID = UUID()
    private let writer = ScreencastBroadcastWriter()
    private let audioWriter = ScreencastBroadcastAudioWriter()
    private var session: ScreencastBroadcastSession?
    private var timer: DispatchSourceTimer?
    #if DEBUG
    private let micProbe = ScreencastMicProbe()
    #endif

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        do {
            try GlowIsolation.beginBroadcast()
        } catch {
            self.finishBroadcastWithError(Self.error(MobileSegmentScreencastDiagnosticReason.appGroupUnavailable.ownerSentence))
            return
        }
        #if DEBUG
        self.micProbe.broadcastStarted()
        #endif
        // The app's launch check stopped or held it: no screen is recorded.
        if let line = Self.ageSignalLine() {
            self.finishBroadcastWithError(Self.error(line))
            return
        }
        self.workQueue.async {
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
                        self?.finishBroadcastWithError(error)
                    }
                )
                self.session = session
                session.broadcastStarted(sessionID: self.sessionID)

                let timer = DispatchSource.makeTimerSource(queue: self.workQueue)
                timer.schedule(
                    deadline: .now() + MobileSegmentScreencastLivenessPolicy.livenessRefreshIntervalSeconds,
                    repeating: MobileSegmentScreencastLivenessPolicy.livenessRefreshIntervalSeconds
                )
                timer.setEventHandler { [weak self] in
                    // A check that stops or holds the app mid-broadcast ends it on the next tick.
                    if let line = Self.ageSignalLine() {
                        self?.timer?.cancel()
                        self?.session?.broadcastFinished()
                        self?.session = nil
                        self?.finishBroadcastWithError(Self.error(line))
                        return
                    }
                    self?.session?.tick()
                }
                timer.resume()
                self.timer = timer
            } catch {
                screencastHandlerLog.error("broadcast start failed: \(String(describing: error), privacy: .public)")
                self.finishBroadcastWithError(Self.error(MobileSegmentScreencastDiagnosticReason.appGroupUnavailable.ownerSentence))
            }
        }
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
        guard !GlowIsolation.hidesSample(sampleBuffer) else { return }
        let kind = Self.sampleKind(from: sampleBufferType)
        #if DEBUG
        self.micProbe.record(sampleBuffer, kind: kind)
        #endif
        guard MobileSegmentScreencastSamplePolicy.accepts(kind) else { return }
        self.workQueue.async {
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

    private static func ageSignalLine() -> String? {
        switch AgeSignalGate.live.outcome {
        case .run: nil
        case .stopped: AppStrings.ios_app_agesignalunder13()
        case .held: AppStrings.ios_app_agesignalhold()
        }
    }

    private static func error(_ description: String) -> NSError {
        NSError(
            domain: "app.solstone.swift.broadcast",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: description]
        )
    }
}
