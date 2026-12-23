// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os
import WatchConnectivity

private let watchLog = Logger(subsystem: "app.solstone.swift", category: "watch")

@MainActor
@Observable
final class WatchLink {
    private(set) var isSupported: Bool
    private(set) var isReachable: Bool
    private(set) var isPaired: Bool
    private(set) var isWatchAppInstalled: Bool
    private(set) var activationState: WCSessionActivationState
    private(set) var activationFailed: Bool
    private(set) var watchStatus: WatchStatusContext?
    private(set) var watchDiagnosticsEnvelopeResult: WatchRelayDiagnosticsEnvelopeResult = .absent
    private var freshWatchDiagnosticsPayload: WatchRelayDiagnosticsPayload?
    private var hasFreshEligibleDiagnostics = false
    private var hasActiveEligibleActivation = false

    @ObservationIgnored private let session: any WatchConnectivitySession
    @ObservationIgnored private let receiver: WatchRelayReceiver?
    @ObservationIgnored private let facts: WatchSourceFacts
    @ObservationIgnored private let phoneSessionHistoryStore: WatchPhoneSessionHistoryStore
    @ObservationIgnored private let diagnosticLog: DiagnosticLog?
    @ObservationIgnored private var lastRelayStuck = false
    @ObservationIgnored private var lastHandoffStuck = false
    @ObservationIgnored private var lastOrphanStuck = false
    @ObservationIgnored private var lastStuckInputNow: Date?
    @ObservationIgnored var journalVersionProvider: (@MainActor () -> (
        identity: String?, version: String?, current: Bool, versionObservedAt: TimeInterval?,
        journalOS: String?, journalOSVersion: String?, journalArch: String?, journalBuild: String?,
        glowSupported: Bool?, watchGlowSupported: Bool?, glowCapabilitiesLive: Bool?,
        glowScene: String?
    ))?
    @ObservationIgnored var typedWordsProvider: (@MainActor () -> GlowTypedWordsPayload?)?
    @ObservationIgnored private var journalVersionNonce: String?
    @ObservationIgnored private let glowWordsStagingDirectory: URL
    @ObservationIgnored private var lastTransferredGlowWordsRev: String?
    @ObservationIgnored private var inFlightGlowWordsRevs: [URL: String] = [:]
    @ObservationIgnored private var inFlightGlowWordsClearURLs: Set<URL> = []
    @ObservationIgnored private var pendingGlowWordsClear = false
    @ObservationIgnored let stoppedItselfClock: WatchStoppedItselfClock
    @ObservationIgnored private let now: () -> Date
    /// Observed so the watch tile updates when the record changes.
    private(set) var stoppedItselfRecord: WatchStoppedItselfRecord?

    var aboutWatchFacts: WatchAboutFacts? {
        guard self.isPaired, self.isWatchAppInstalled,
              self.activationState == .activated,
              self.hasActiveEligibleActivation,
              self.hasFreshEligibleDiagnostics,
              let payload = self.freshWatchDiagnosticsPayload else { return nil }
        return WatchAboutFacts(
            marketingVersion: payload.watchAppMarketingVersion.value,
            build: payload.watchAppBuild.value,
            osVersion: payload.watchOSVersion.value
        )
    }

    func publishJournalVersion() {
        guard session.activationState == .activated,
              let values = journalVersionProvider?() else { return }
        let defaults = UserDefaults.standard
        let revision = defaults.integer(forKey: "sentJournalVersionRevision") + 1
        defaults.set(revision, forKey: "sentJournalVersionRevision")
        let payload = WatchJournalVersionPayload(
            revision: revision,
            identity: values.identity,
            version: values.version,
            current: values.current,
            nonce: journalVersionNonce,
            versionObservedAt: values.versionObservedAt,
            journalOS: values.journalOS,
            journalOSVersion: values.journalOSVersion,
            journalArch: values.journalArch,
            journalBuild: values.journalBuild,
            glowSupported: values.glowSupported,
            watchGlowSupported: values.watchGlowSupported,
            glowCapabilitiesLive: values.glowCapabilitiesLive,
            glowScene: values.glowScene
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let context: [String: Any] = [WatchJournalVersionPayload.contextKey: data]
        do { try session.updateApplicationContext(context) }
        catch { watchLog.debug("journal version context unavailable") }
        if session.isReachable { session.sendMessage(context) }
    }

    var lastReceivedAt: Date? {
        self.receiver?.lastReceivedAt
    }

    var iPhoneACKQueueSnapshot: WatchRelayACKQueueSnapshot {
        WatchRelayACKQueueSnapshot(userInfoTransfers: self.session.outstandingUserInfoTransferSnapshots)
    }

    init(
        session: any WatchConnectivitySession,
        receiver: WatchRelayReceiver?,
        facts: WatchSourceFacts,
        phoneSessionHistoryStore: WatchPhoneSessionHistoryStore,
        diagnosticLog: DiagnosticLog? = nil,
        stoppedItselfClock: WatchStoppedItselfClock = WatchStoppedItselfClock(),
        glowWordsStagingDirectory: URL? = nil,
        now: @escaping () -> Date = { Date() }
    ) {
        self.stoppedItselfClock = stoppedItselfClock
        self.now = now
        self.session = session
        self.receiver = receiver
        self.facts = facts
        self.phoneSessionHistoryStore = phoneSessionHistoryStore
        self.diagnosticLog = diagnosticLog
        self.glowWordsStagingDirectory = glowWordsStagingDirectory
            ?? (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("WatchGlowTransfer", isDirectory: true)
        self.isSupported = session.isSupported
        self.isReachable = session.isReachable
        self.isPaired = session.isPaired
        self.isWatchAppInstalled = session.isWatchAppInstalled
        self.activationState = session.activationState
        self.activationFailed = false
        self.watchStatus = nil
        self.freshWatchDiagnosticsPayload = nil
        self.hasFreshEligibleDiagnostics = false
        self.hasActiveEligibleActivation = session.activationState == .activated
        self.session.onActivationChanged = { [weak self] didActivate in
            Task { @MainActor [weak self] in
                self?.handleActivationChanged(didActivate)
            }
        }
        self.session.onReachabilityChanged = { [weak self] isReachable in
            Task { @MainActor [weak self] in
                self?.handleReachabilityChanged(isReachable)
            }
        }
        self.session.onWatchStateChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshWatchState()
            }
        }
        let previousUserInfo = self.session.onReceiveUserInfo
        self.session.onReceiveUserInfo = { [weak self] info in
            if let nonce = info[WatchJournalVersionPayload.requestKey] as? String {
                self?.journalVersionNonce = nonce
                self?.publishJournalVersion()
                self?.syncGlowTypedWordsIfNeeded()
            } else {
                previousUserInfo?(info)
            }
        }
        let previousFileTransferFinished = self.session.onFileTransferFinished
        self.session.onFileTransferFinished = { [weak self] completion in
            if completion.kind == WatchGlowRelayKind.glowWords {
                self?.handleGlowWordsTransferFinished(completion)
            } else {
                previousFileTransferFinished?(completion)
            }
        }
        self.session.onReceiveApplicationContext = { [weak self] applicationContext in
            Task { @MainActor [weak self] in
                self?.applyWatchStatus(
                    WatchStatusContext(applicationContext: applicationContext),
                    isLiveDelivery: true
                )
            }
        }
    }

    func pushGlowTypedWords(_ payload: GlowTypedWordsPayload) {
        self.pendingGlowWordsClear = false
        guard self.session.activationState == .activated else { return }
        if self.lastTransferredGlowWordsRev == payload.rev || self.inFlightGlowWordsRevs.values.contains(payload.rev) {
            return
        }
        do {
            let binary = try GlowTypedWordsBinaryCodec.encode(payload)
            let url = try self.stageGlowWordsFile(binary)
            self.inFlightGlowWordsRevs[url] = payload.rev
            self.session.transferFile(
                url,
                metadata: [
                    WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.glowWords,
                    "rev": payload.rev,
                ]
            )
        } catch {
            watchLog.error("watch glow words staging failed: \(String(describing: error), privacy: .public)")
        }
    }

    func pushGlowTypedWordsClear() {
        self.lastTransferredGlowWordsRev = nil
        self.pendingGlowWordsClear = true
        guard self.session.activationState == .activated else { return }
        guard self.inFlightGlowWordsClearURLs.isEmpty else { return }
        do {
            let binary = GlowTypedWordsBinaryCodec.encodeClear()
            let url = try self.stageGlowWordsFile(binary)
            self.inFlightGlowWordsClearURLs.insert(url)
            self.session.transferFile(
                url,
                metadata: [
                    WatchGlowRelayKind.metadataKey: WatchGlowRelayKind.glowWords,
                    "clear": true,
                ]
            )
        } catch {
            watchLog.error("watch glow words clear staging failed: \(String(describing: error), privacy: .public)")
        }
    }

    func syncGlowTypedWordsIfNeeded() {
        guard self.session.activationState == .activated else { return }
        if self.pendingGlowWordsClear {
            self.pushGlowTypedWordsClear()
            return
        }
        if let payload = self.typedWordsProvider?() {
            self.pushGlowTypedWords(payload)
        }
    }

    func noteStuck(_ input: WatchPipelineInput) {
        // Several screens assemble this input, each with its own clock, and some lag by
        // up to 30 s. Only the newest clock moves the edges, or two screens that disagree
        // around a threshold log the same onset again on every redraw.
        if let newest = self.lastStuckInputNow, input.now < newest { return }
        self.lastStuckInputNow = input.now

        let relayStuck = WatchPipelineReducer.isRelayStuck(input)
        let handoffStuck = WatchPipelineReducer.isHandoffStuck(input)
        let orphanStuck = WatchPipelineReducer.isOrphanStuck(input)

        if relayStuck, !self.lastRelayStuck {
            self.diagnosticLog?.append(
                category: .upload,
                severity: .warning,
                message: AppStrings.ios_transfer_needsattention(),
                detail: "kind=relay"
            )
        }
        if handoffStuck, !self.lastHandoffStuck {
            self.diagnosticLog?.append(
                category: .upload,
                severity: .warning,
                message: AppStrings.ios_transfer_needsattention(),
                detail: "kind=handoff"
            )
        }
        if orphanStuck, !self.lastOrphanStuck {
            self.diagnosticLog?.append(
                category: .upload,
                severity: .warning,
                message: AppStrings.ios_transfer_needsattention(),
                detail: "kind=orphan"
            )
        }

        self.lastRelayStuck = relayStuck
        self.lastHandoffStuck = handoffStuck
        self.lastOrphanStuck = orphanStuck
    }

    func activate() {
        guard self.session.isSupported else {
            watchLog.info("watch: connectivity unavailable")
            self.refreshWatchState()
            return
        }
        watchLog.info("watch: activating")
        self.session.activate()
        self.refreshWatchState()
        self.refreshWatchStatus()
    }

    func dismissStoppedItself() {
        self.stoppedItselfClock.dismiss(context: self.watchStatus, now: self.now())
        self.stoppedItselfRecord = self.stoppedItselfClock.record
    }

    func resetUninstalledWatchApp() {
        self.facts.noteWatchAppRemoved(at: self.now())
        self.watchStatus = nil
        self.watchDiagnosticsEnvelopeResult = .absent
        self.clearFreshWatchDiagnostics()
        self.stoppedItselfClock.clear()
        self.stoppedItselfRecord = nil
    }

}

private extension WatchLink {
    func refreshWatchState() {
        let oldPaired = self.isPaired
        let oldInstalled = self.isWatchAppInstalled
        let oldActivationState = self.activationState
        self.isSupported = self.session.isSupported
        self.isReachable = self.session.isReachable
        self.isPaired = self.session.isPaired
        self.isWatchAppInstalled = self.session.isWatchAppInstalled
        if self.isWatchAppInstalled {
            self.facts.clearWatchAppRemovedReset()
        }
        if (!oldPaired && self.isPaired) || (!oldInstalled && self.isWatchAppInstalled) {
            self.lastTransferredGlowWordsRev = nil
            self.syncGlowTypedWordsIfNeeded()
        }
        self.activationState = self.session.activationState
        if self.activationState == .activated {
            self.activationFailed = false
        }
        if oldPaired != self.isPaired || oldInstalled != self.isWatchAppInstalled
            || oldActivationState != self.activationState || self.activationState != .activated {
            self.clearFreshWatchDiagnostics()
        }
        if self.activationState != .activated {
            self.hasActiveEligibleActivation = false
        } else if oldActivationState != .activated {
            self.hasActiveEligibleActivation = true
        }
    }

    func refreshWatchStatus() {
        self.applyWatchStatus(
            WatchStatusContext(applicationContext: self.session.receivedApplicationContext),
            isLiveDelivery: false
        )
    }

    func applyWatchStatus(_ status: WatchStatusContext?, isLiveDelivery: Bool) {
        if !isLiveDelivery, !self.isWatchAppInstalled, let resetAt = self.facts.uninstalledResetAt {
            if let status, status.asOf > resetAt {
                self.facts.clearWatchAppRemovedReset()
            } else {
                return
            }
        }
        self.watchStatus = status
        self.stoppedItselfClock.note(status, receivedAt: self.now())
        self.stoppedItselfRecord = self.stoppedItselfClock.record
        if status != nil {
            self.facts.noteStatusContextCheckedIn()
        }
        if let envelopeData = status?.diagnosticsEnvelope {
            let diagnostics = WatchRelayDiagnosticsEnvelope.decodeResult(from: envelopeData)
            if isLiveDelivery, self.isPaired, self.isWatchAppInstalled, self.activationState == .activated,
               self.hasActiveEligibleActivation,
               let payload = diagnostics.payload {
                self.freshWatchDiagnosticsPayload = payload
                self.hasFreshEligibleDiagnostics = true
            }
            if diagnostics.payload != nil || self.watchDiagnosticsEnvelopeResult.payload == nil {
                self.watchDiagnosticsEnvelopeResult = diagnostics
            }
        }
        _ = self.phoneSessionHistoryStore.merge(diagnostics: self.watchDiagnosticsEnvelopeResult, status: status)
    }

    func handleActivationChanged(_ didActivate: Bool) {
        let detail = didActivate ? "completed" : "failed"
        watchLog.info("watch: activation \(detail, privacy: .public)")
        self.activationFailed = !didActivate
        if !didActivate {
            self.hasActiveEligibleActivation = false
            self.clearFreshWatchDiagnostics()
        }
        self.refreshWatchState()
        if didActivate, self.activationState == .activated {
            self.hasActiveEligibleActivation = true
            self.clearFreshWatchDiagnostics()
        }
        if didActivate {
            self.sweepStaleGlowWordsStagingFiles()
            self.publishJournalVersion()
            self.syncGlowTypedWordsIfNeeded()
        }
    }

    func stageGlowWordsFile(_ binary: Data) throws -> URL {
        var dir = self.glowWordsStagingDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        let url = dir.appendingPathComponent("\(UUID().uuidString).sgw", isDirectory: false)
        try binary.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }

    func handleGlowWordsTransferFinished(_ completion: WatchConnectivityFileTransferCompletion) {
        let url = completion.fileURL
        let completedRev = self.inFlightGlowWordsRevs.removeValue(forKey: url)
        let wasClear = self.inFlightGlowWordsClearURLs.remove(url) != nil
        try? FileManager.default.removeItem(at: url)
        if completion.failure == nil {
            if let completedRev {
                self.lastTransferredGlowWordsRev = completedRev
            }
            if wasClear {
                self.pendingGlowWordsClear = false
            }
        }
    }

    func sweepStaleGlowWordsStagingFiles() {
        let hasOutstandingGlowWords = self.session.outstandingFileTransfers.contains {
            $0.snapshot.kind == WatchGlowRelayKind.glowWords && !$0.snapshot.progress.isCancelled
        }
        guard !hasOutstandingGlowWords else { return }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: self.glowWordsStagingDirectory,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in entries where url.pathExtension == "sgw" {
            if self.inFlightGlowWordsRevs[url] == nil && !self.inFlightGlowWordsClearURLs.contains(url) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func clearFreshWatchDiagnostics() {
        self.hasFreshEligibleDiagnostics = false
        self.freshWatchDiagnosticsPayload = nil
    }

    func handleReachabilityChanged(_ isReachable: Bool) {
        self.isReachable = isReachable
        if !isReachable { self.journalVersionNonce = nil }
        self.publishJournalVersion()
        if isReachable { self.syncGlowTypedWordsIfNeeded() }
        let detail = isReachable ? "reachable" : "not reachable"
        watchLog.info("watch: reachability \(detail, privacy: .public)")
    }
}
