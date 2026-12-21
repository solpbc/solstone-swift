// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import os
#if SOLSTONE_SPL2
import SolstoneSPL
#endif
import SwiftUI
import UIKit

private let log = Logger(subsystem: "app.solstone.swift", category: "ui")

private struct ContentPairingIdentity: Equatable {
    let instanceID: String
    let certificateFingerprint: String
    let pairedAt: Date?
}

@Observable
@MainActor
final class ShellStatusContext {
    var via: ConnectionEndpoint = .lan
    var connectedSince = Date()
}

nonisolated enum HeldJournalReAskDecision {
    static func shouldPresent(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        scenePhase: ScenePhase,
        tunnelState: TunnelState,
        isPaired: Bool,
        journalSendConfirmed: Bool,
        presenceCount: Int,
        isShowingPairingSheet: Bool
    ) -> Bool {
        let isTestSeeded = arguments.contains("--ui-test")
            || arguments.contains("--integration-test")
            || arguments.contains("--integration-test-live")
        guard !isTestSeeded else { return false }
        guard scenePhase == .active,
              case .connected = tunnelState,
              isPaired,
              !journalSendConfirmed,
              presenceCount == 0,
              !isShowingPairingSheet
        else { return false }
        return true
    }
}

struct PairFlowRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let start: PairFlowView.PairFlowStart
}

enum PairFlowRequests {
    static func next(after current: PairFlowRequest?, start: PairFlowView.PairFlowStart) -> PairFlowRequest {
        var id = UUID()
        while id == current?.id {
            id = UUID()
        }
        return PairFlowRequest(id: id, start: start)
    }
}

struct AwaitingMarkConfirmationPrompt: Equatable, Sendable {
    var kickConfirmedSend: Bool
    var present: Bool

    static func decide(retrySettled: Bool, awaitingMarkConfirmation: Bool) -> Self {
        if retrySettled {
            return Self(kickConfirmedSend: true, present: false)
        } else if awaitingMarkConfirmation {
            return Self(kickConfirmedSend: false, present: true)
        } else {
            return Self(kickConfirmedSend: false, present: false)
        }
    }
}

@MainActor
@Observable
final class PairFlowRouter {
    var request: PairFlowRequest?

    func present(_ start: PairFlowView.PairFlowStart) {
        self.request = PairFlowRequests.next(after: self.request, start: start)
    }

    func dismiss() {
        self.request = nil
    }
}

struct ContentView: View {
    @Environment(AppConfig.self) private var appConfig
    @Environment(OnboardingFlow.self) private var onboardingFlow
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(ConnectionStallMonitor.self) private var connectionStallMonitor
    @Environment(ConnectionSyncModel.self) private var connectionSyncModel
    @Environment(PushNotificationManager.self) private var pushManager
    @Environment(PairingHandoffState.self) private var pairingHandoff
    @Environment(PendingObserverCommandState.self) private var pendingObserverCommand
    @Environment(PendingJournalOpenState.self) private var pendingJournalOpen
    @Environment(PendingSocialJoinState.self) private var pendingSocialJoin
    @Environment(WatchLink.self) private var watchLink
    @Environment(GarminWatchManager.self) private var garminWatchManager
    @Environment(JournalSendRelease.self) private var journalSendRelease
    @Environment(PairFlowPresence.self) private var pairFlowPresence
    @Environment(\.scenePhase) private var scenePhase
    @State private var shellStatusContext = ShellStatusContext()
    @State private var pairFlowRouter = PairFlowRouter()
    @State private var showingReinstallNotice = false
#if SOLSTONE_SPL2
    @State private var showingKeyedRevocation = false
#endif
    @State private var lastPort: Int = 0
#if DEBUG
    @State private var showGenericJournalMarkPreview = false
#endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var effectivePort: Int {
        if case .connected(let port, _) = self.tunnelManager.state {
            return port
        }
        return self.lastPort
    }

    private var isRevoked: Bool {
        self.tunnelManager.state.asksToPairAgain
    }

    private var pairingIdentity: ContentPairingIdentity? {
        guard self.appConfig.isPaired else { return nil }
        return ContentPairingIdentity(
            instanceID: self.appConfig.deviceID,
            certificateFingerprint: self.appConfig.clientCertFingerprintHex,
            pairedAt: self.appConfig.pairedAt
        )
    }

    private struct GlowRefresh: Equatable {
        let active: Bool
        let pairedAt: Date?
        let confirmed: Bool
        let epoch: UInt64?
    }

    var body: some View {
        Group {
            if !self.onboardingFlow.isCompleted {
                OnboardingRootView()
            } else {
                RootShellView()
            }
        }
        .environment(self.shellStatusContext)
        .alert(self.appConfig.glowSession?.issue ?? "", isPresented: Binding(
            get: { self.appConfig.glowSession?.issue != nil },
            set: { if !$0 { self.appConfig.glowSession?.issue = nil } }
        )) {}
        .onChange(of: GlowFeature.enabled ? GlowRefresh(
            active: self.scenePhase == .active, pairedAt: self.appConfig.pairedAt,
            confirmed: self.appConfig.journalSendConfirmed, epoch: self.tunnelManager.activeConnection?.epoch
        ) : nil, initial: true) { _, state in
            if state?.active == true {
                self.appConfig.glowSession?.recover()
                self.appConfig.glow.synchronize(config: self.appConfig, tunnel: self.tunnelManager)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if self.appConfig.isPaired && self.isRevoked {
                RePairBanner {
                    self.pairFlowRouter.present(.ceremony)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: self.isRevoked)
        .sheet(item: Bindable(self.pairFlowRouter).request) { request in
            NavigationStack {
                PairFlowView(
                    startMode: request.start,
                    onBack: {
                        self.dismissPairing()
                    },
                    onComplete: {
                        self.tunnelManager.armOwnerConnectSuccessBanner()
                        self.onboardingFlow.completeViaPairing()
                        self.dismissPairing()
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppStrings.ios_migration_picker_cancel()) {
                            self.dismissPairing()
                        }
                        .accessibilityIdentifier("pairFlow.cancel")
                    }
                }
            }
        }
        .environment(self.pairFlowRouter)
        .tint(Color.solOrangeAdaptive)
        .onChange(of: self.scenePhase) { _, newPhase in
            if newPhase == .active {
                self.drainExternalPairLinks()
                self.presentHeldJournalReAskIfNeeded()
            }
        }
        .onChange(of: self.tunnelManager.state) { _, newState in
#if SOLSTONE_SPL2
            if case .error(.revoked) = newState,
               self.appConfig.store.isKeyedRevoked, self.appConfig.store.snapshot().pairing == nil {
                if self.appConfig.clearPairing() {
                    self.onboardingFlow.reset()
                    self.showingKeyedRevocation = true
                }
            }
#endif
            if case .connected(let port, let via) = newState {
                self.lastPort = port
                self.shellStatusContext.via = via
                Task {
                    await self.pushManager.handleTunnelConnected(localPort: port)
                }
                self.presentHeldJournalReAskIfNeeded()
            } else {
                self.pushManager.activeLocalPort = nil
            }
            let message: String? = switch newState {
            case .connecting:
                AppStrings.ios_app_connecting()
            case .waitingForHome:
                ConnectionSyncStatus.waitingForHome.statusLine
            case .connected(_, let via):
                via == .lan ? AppStrings.ios_app_body5_native() : AppStrings.ios_contentview_connectedthroughtherelay()
            case .error(let error):
                AppStrings.ios_app_body2("\(error.userMessage)")
            case .disconnected:
                AppStrings.ios_tunnel_disconnected()
            }
            if let message {
                UIAccessibility.post(notification: .announcement, argument: message)
            }
            switch newState {
            case .connected:
                if UserSettings.haptics {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            case .error:
                if UserSettings.haptics {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            case .connecting, .waitingForHome, .disconnected:
                break
            }
        }
        .onChange(of: self.pairingIdentity) { priorPairing, currentPairing in
            // Turning on notifications was consent for the journal it was given to. Forgetting that
            // journal, or pairing a different one in its place, ends it before anything reconnects.
            if let priorPairing, priorPairing.instanceID != currentPairing?.instanceID, !Self.isTestSeededLaunch {
                self.pushManager.forgetJournal()
            }
            self.startTunnelIfPaired(
                replacingExistingPairing: priorPairing != nil && currentPairing != nil
            )
        }
        .task(id: PairingHandoffPresentation.shouldPresent(
            pairURL: self.pairingHandoff.pairURL,
            pairURLError: self.pairingHandoff.pairURLError,
            stagedDraft: self.pairingHandoff.stagedDraft,
            presenceCount: self.pairFlowPresence.count
        )) {
            self.presentPairingIfHandoffPending()
        }
        .onAppear {
            self.drainExternalPairLinks()
#if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("--ui-test") {
                let port = Self.uiTestPort
                let journalRoot = Self.uiTestJournalRoot(port: port)
                let sessionKey = Self.uiTestPairSessionKey
                let deviceID = Self.uiTestDeviceID
                let onboardingStep = Self.uiTestOnboardingStep
                let noJournal = arguments.contains("--ui-test-no-journal")
                let shouldSeedPairing = !noJournal && (onboardingStep == nil || onboardingStep == .done)
                let openPane = arguments.first { $0.hasPrefix("--ui-test-open-pane=") } ?? ""
                log.info(
                    "ui-test seeding journalRoot=\(journalRoot, privacy: .public) deviceID=\(deviceID, privacy: .public) hasSession=\(sessionKey != nil) openPane=\(openPane, privacy: .public) journalMark=\(arguments.contains("--ui-test-journal-mark"), privacy: .public) genericMark=\(arguments.contains("--ui-test-journal-mark-generic"), privacy: .public)"
                )

                if !shouldSeedPairing {
                    self.appConfig.clearPairing()
                }

                if let onboardingStep {
                    if shouldSeedPairing {
                        self.appConfig.seedUITestPairing(
                            journalRoot: journalRoot,
                            deviceID: deviceID,
                            sessionKey: sessionKey,
                            confirmsSend: !arguments.contains("--ui-test-awaiting-mark-confirmation")
                        )
                    }
                    self.onboardingFlow.seedUITest(step: onboardingStep)
                } else {
                    if shouldSeedPairing {
                        self.appConfig.seedUITestPairing(
                            journalRoot: journalRoot,
                            deviceID: deviceID,
                            sessionKey: sessionKey,
                            confirmsSend: !arguments.contains("--ui-test-awaiting-mark-confirmation")
                        )
                    }
                    self.onboardingFlow.markCompletedForUITest()
                }

                if arguments.contains("--ui-test-glow") {
                    self.appConfig.glow.seedUITest()
                    var controls = GlowPreferences.load()
                    controls.scene = nil
                    controls.lastMode = nil
                    precondition(controls.save(), "Failed to reset Glow scene preference for UI test")
                }

                if arguments.contains("--ui-test-journal-mark-generic") {
                    self.showGenericJournalMarkPreview = true
                }

                if let raw = arguments.first(where: { $0.hasPrefix("--ui-test-pair-link=") }),
                   let url = URL(string: String(raw.dropFirst("--ui-test-pair-link=".count))) {
                    self.pairingHandoff.stageExternalLink(url, awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation)
                }

                if arguments.contains("--ui-test-mark-confirm") {
                    self.appConfig.seedUITestPairing(
                        journalRoot: journalRoot,
                        deviceID: deviceID,
                        sessionKey: sessionKey
                    )
                    self.onboardingFlow.markCompletedForUITest()
                    self.tunnelManager.forceConnected(port: port, via: .lan)
                    self.tunnelManager.forceNetworkStatus(
                        isSatisfied: !arguments.contains("--ui-test-network-unsatisfied"),
                        isWiFi: true
                    )
                    self.lastPort = port
                    self.shellStatusContext.via = .lan
                    self.pairFlowRouter.present(.ceremony)
                    self.connectionSyncModel.refreshNow()
                    return
                }
                if arguments.contains("--ui-test-revoked") {
                    self.appConfig.seedUITestPairing(
                        journalRoot: journalRoot,
                        deviceID: deviceID,
                        sessionKey: sessionKey
                    )
                    self.onboardingFlow.markCompletedForUITest()
                    self.tunnelManager.forceDisconnectedForUITest()
                    self.tunnelManager.forceNetworkStatus(
                        isSatisfied: !arguments.contains("--ui-test-network-unsatisfied"),
                        isWiFi: true
                    )
                    self.tunnelManager.state = .error(.revoked)
                    self.lastPort = port
                    self.shellStatusContext.via = .lan
                    self.connectionSyncModel.refreshNow()
                    return
                }

                if let stall = arguments.first(where: { $0.hasPrefix("--ui-test-stall=") }) {
                    let value = String(stall.dropFirst("--ui-test-stall=".count))
                    self.applyUITestStall(value, port: port)
                } else if shouldSeedPairing {
                    if arguments.contains("--ui-test-shell-disconnected") {
                        self.tunnelManager.forceDisconnectedForUITest()
                        self.tunnelManager.forceNetworkStatus(
                            isSatisfied: !arguments.contains("--ui-test-network-unsatisfied"),
                            isWiFi: true
                        )
                    } else {
                        self.tunnelManager.forceConnected(port: port, via: .lan)
                        self.tunnelManager.forceNetworkStatus(
                            isSatisfied: !arguments.contains("--ui-test-network-unsatisfied"),
                            isWiFi: true
                        )
                    }
                    self.lastPort = port
                    self.shellStatusContext.via = .lan
                } else if arguments.contains("--ui-test-network-unsatisfied") {
                    self.tunnelManager.forceNetworkStatus(isSatisfied: false, isWiFi: true)
                }
                self.connectionSyncModel.refreshNow()
                return
            }
            if arguments.contains("--integration-test") {
                let mockPort = Int(ProcessInfo.processInfo.environment["MOCK_PORT"] ?? "") ?? 7071
                self.appConfig.seedUITestPairing(journalRoot: "http://127.0.0.1:\(mockPort)")
                self.onboardingFlow.markCompletedForUITest()
                self.tunnelManager.forceConnected(port: mockPort, via: .lan)
                self.lastPort = mockPort
                self.shellStatusContext.via = .lan
                self.connectionSyncModel.refreshNow()
                Task {
                    await self.pushManager.handleTunnelConnected(localPort: mockPort)
                }
                return
            }
            if arguments.contains("--integration-test-live") {
                let livePort = Int(ProcessInfo.processInfo.environment["LIVE_PORT"] ?? "") ?? 7071
                self.appConfig.seedUITestPairing(journalRoot: "http://127.0.0.1:\(livePort)")
                self.onboardingFlow.markCompletedForUITest()
                self.tunnelManager.forceConnected(port: livePort, via: .lan)
                self.lastPort = livePort
                self.shellStatusContext.via = .lan
                self.connectionSyncModel.refreshNow()
                Task {
                    await self.pushManager.handleTunnelConnected(localPort: livePort)
                }
                return
            }
#endif
            self.checkForReinstall()
            self.completeOnboardingIfPaired()
            self.startTunnelIfPaired()
            self.presentHeldJournalReAskIfNeeded()
#if SOLSTONE_SPL2
            self.presentPendingKeyedSlotIfNeeded()
#endif
        }
        .alert(AppStrings.ios_contentview_thisjournallinkisntvalid(), isPresented: Bindable(self.pendingJournalOpen).showsInvalidLinkNotice) {
            Button(AppStrings.ios_contentview_close(), role: .cancel) {}
        } message: {
            Text(AppStrings.ios_contentview_copythefulllinkfromyourchatandopenitagain())
        }
        .alert(
            AppStrings.ios_source_garmin_twowatches_title(),
            isPresented: Bindable(self.garminWatchManager).showsTwoWatchesUnsupportedNotice
        ) {
            Button(AppStrings.ios_contentview_close(), role: .cancel) {}
        } message: {
            Text(AppStrings.ios_source_garmin_twowatches_body())
        }
#if SOLSTONE_SPL2
        .alert(AppStrings.ios_pairing_approval_ended(), isPresented: self.$showingKeyedRevocation) {
            Button(AppStrings.ios_contentview_close(), role: .cancel) {}
        }
        .alert(AppStrings.ios_lookup_migration_storage_unavailable_title(),
               isPresented: Bindable(self.appConfig).pairingStorageUnavailable) {
            Button(AppStrings.ios_home_taprecoveryretry()) {
                Task { @MainActor in
                    if let handle = self.appConfig.failedRemovalHandle {
                        guard handle == self.appConfig.store.snapshot().pairing?.keyed?.handle else { return }
                        await unpairAndReturnToOnboarding(appConfig: self.appConfig,
                                                          onboardingFlow: self.onboardingFlow,
                                                          tunnelManager: self.tunnelManager)
                    } else {
                        self.appConfig.recoverKeyedRemoval()
                    }
                }
            }
        } message: {
            Text(AppStrings.ios_lookup_migration_storage_unavailable_body())
        }
#endif
        .alert(SourceVocabulary.reinstallNoticeTitle, isPresented: self.$showingReinstallNotice) {
            Button(SourceVocabulary.reinstallNoticeKeep, role: .cancel) {}
            Button(SourceVocabulary.reinstallNoticeForget, role: .destructive) {
                Task {
                    // The alert is on the first frame, before the tunnel is up. The wait
                    // gives the DELETE a chance to reach the journal. The local pairing
                    // is cleared either way.
                    for _ in 0..<40 where !self.tunnelManager.state.isConnected {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                    await unpairAndReturnToOnboarding(
                        appConfig: self.appConfig,
                        onboardingFlow: self.onboardingFlow,
                        tunnelManager: self.tunnelManager
                    )
                }
            }
        } message: {
            Text(SourceVocabulary.reinstallNoticeBody)
        }
#if DEBUG
        .overlay {
            if self.showGenericJournalMarkPreview {
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    JournalMarkView(identity: .generic)
                }
                .accessibilityIdentifier("journalMark.generic")
            }
        }
#endif
    }
}

private extension ContentView {
    func clearPairingHandoff() {
        self.pairingHandoff.pairURL = nil
        self.pairingHandoff.pairURLError = nil
        self.pairingHandoff.stagedDraft = nil
    }

    func dismissPairing() {
        self.pairFlowRouter.dismiss()
        self.clearPairingHandoff()
    }

    private func drainExternalPairLinks() {
        let urls = ExternalPairLinkQueue.shared.drain()
        for url in urls {
            ExternalPairLinkIntake.handle(
                url: url,
                pairingHandoff: self.pairingHandoff,
                appConfig: self.appConfig,
                pendingObserverCommand: self.pendingObserverCommand,
                pendingJournalOpen: self.pendingJournalOpen,
                pendingSocialJoin: self.pendingSocialJoin,
                onGarminLink: { route in
                    switch route {
                    case .activation:
                        self.garminWatchManager.handleActivationLink(appleWatchPaired: self.watchLink.isPaired)
                    case .deviceSelectionCallback(let callbackURL):
                        self.garminWatchManager.handleDeviceSelectionCallback(
                            callbackURL,
                            appleWatchPaired: self.watchLink.isPaired
                        )
                    }
                }
            )
        }
    }

    func presentPairingIfHandoffPending() {
        if PairingHandoffPresentation.shouldPresent(
            pairURL: self.pairingHandoff.pairURL,
            pairURLError: self.pairingHandoff.pairURLError,
            stagedDraft: self.pairingHandoff.stagedDraft,
            presenceCount: self.pairFlowPresence.count
        ) {
            self.pairFlowRouter.present(.ceremony)
        }
    }

    func presentHeldJournalReAskIfNeeded() {
        if self.appConfig.retrySettleIfNeeded() {
            self.journalSendRelease.kickConfirmedSend()
        }
        guard HeldJournalReAskDecision.shouldPresent(
            scenePhase: self.scenePhase,
            tunnelState: self.tunnelManager.state,
            isPaired: self.appConfig.isPaired,
            journalSendConfirmed: self.appConfig.journalSendConfirmed,
            presenceCount: self.pairFlowPresence.count,
            isShowingPairingSheet: self.pairFlowRouter.request != nil
        ) else { return }
        self.pairFlowRouter.present(.confirmHeldJournal)
    }

    /// Runs before `completeOnboardingIfPaired`, which is what turns a reinstall's leftover
    /// pairing into a finished onboarding.
    /// UI and integration tests seed their own pairing on launch; none of it is an owner's act.
    static var isTestSeededLaunch: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("--ui-test")
            || arguments.contains("--integration-test")
            || arguments.contains("--integration-test-live")
    }

#if SOLSTONE_SPL2
    private func presentPendingKeyedSlotIfNeeded() {
        guard !Self.isTestSeededLaunch,
              !SolstoneSwiftApp.isUnitTest,
              !self.appConfig.isPaired,
              self.pairFlowRouter.request == nil,
              self.pairFlowPresence.count == 0,
              let slot = self.appConfig.store.keyedSlot else { return }
        Task { @MainActor in
            guard let snapshot = try? await KeyedConnection.runBlocking({ try slot.current() }) else { return }
            guard !self.appConfig.isPaired,
                  self.pairFlowRouter.request == nil,
                  self.pairFlowPresence.count == 0 else { return }
            switch snapshot.phase {
            case .unconfirmed:
                // Keychain can survive a reinstall. Welcome offers a choice before resuming.
                if self.appConfig.resumeKeyedMarkOnLaunch(onboardingCompleted: self.onboardingFlow.isCompleted) {
                    self.pairFlowRouter.present(.resumeKeyed)
                }
            case .restored, .moving, .incomplete, .needsRoute, .recovery:
                self.pairFlowRouter.present(.resumeKeyed)
            default:
                break
            }
        }
    }
#endif

    func checkForReinstall() {
        guard !Self.isTestSeededLaunch else { return }
        if ReinstallNotice.isFirstLaunchAfterReinstall(
            isPaired: self.appConfig.isPaired,
            isOnboardingCompleted: self.onboardingFlow.isCompleted
        ) {
            self.showingReinstallNotice = true
        }
    }

    func completeOnboardingIfPaired() {
        let arguments = ProcessInfo.processInfo.arguments
        guard !arguments.contains("--ui-test"),
              !arguments.contains("--integration-test"),
              !arguments.contains("--integration-test-live")
        else { return }
        if OnboardingPairingReconciliation.shouldComplete(
            isPaired: self.appConfig.isPaired,
            journalSendConfirmed: self.appConfig.journalSendConfirmed,
            isOnboardingCompleted: self.onboardingFlow.isCompleted
        ) {
            self.onboardingFlow.completeViaPairing()
        }
    }

    func startTunnelIfPaired(replacingExistingPairing: Bool = false) {
        let arguments = ProcessInfo.processInfo.arguments
        guard !arguments.contains("--ui-test"),
              !arguments.contains("--integration-test"),
              !arguments.contains("--integration-test-live")
        else { return }
        guard self.appConfig.isPaired else {
            log.info("ContentView: unpaired shell, skipping tunnel start")
            return
        }
        self.tunnelManager.startNetworkMonitoring()
        log.info("[solstone-swift] tunnel start check state=\(self.tunnelManager.state)")
        if replacingExistingPairing {
            log.info("[solstone-swift] replacing active tunnel pairing")
            Task {
                await self.tunnelManager.reconnectAfterPairingChange()
            }
            return
        }
        switch self.tunnelManager.state {
        case .disconnected, .error(.revoked):
            log.info("[solstone-swift] launching connect task")
            Task {
                await self.tunnelManager.connect()
            }
        case .connecting, .waitingForHome, .connected, .error:
            break
        }
    }

    static var uiTestPort: Int {
        if let raw = ProcessInfo.processInfo.environment["UI_TEST_PORT"],
           let value = Int(raw)
        {
            return value
        }
        return 7071
    }

    static func uiTestJournalRoot(port: Int) -> String {
        if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--ui-test-journal-root=") }) {
            return String(argument.dropFirst("--ui-test-journal-root=".count))
        }
        return "http://127.0.0.1:\(port)"
    }

    static var uiTestPairSessionKey: String? {
        guard let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--ui-test-pair-session=") }) else {
            return nil
        }
        return String(argument.dropFirst("--ui-test-pair-session=".count))
    }

    static var uiTestDeviceID: String {
        guard let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--ui-test-device-id=") }) else {
            return "ui-test-device"
        }
        return String(argument.dropFirst("--ui-test-device-id=".count))
    }

    static var uiTestOnboardingStep: OnboardingFlow.Step? {
        guard let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--ui-test-onboarding-step=") }) else {
            return nil
        }
        let rawValue = String(argument.dropFirst("--ui-test-onboarding-step=".count))
        return OnboardingFlow.Step(rawValue: rawValue)
    }

#if DEBUG
    private func applyUITestStall(_ value: String, port: Int) {
        let now = Date()
        let threeDaysAgo = now.addingTimeInterval(-3 * 24 * 60 * 60)
        self.tunnelManager.forceNetworkStatus(isSatisfied: true, isWiFi: true)
        switch value {
        case "stalled":
            self.tunnelManager.forceDisconnectedForUITest()
            self.tunnelManager.state = .error(.unreachable)
            self.tunnelManager.reconnectCountdown = 30
            self.connectionStallMonitor.seedUITestStall(
                lastHeardAt: threeDaysAgo,
                stallClockSeededAt: threeDaysAgo,
                carriedStall: true
            )
        case "refused":
            self.tunnelManager.forceDisconnectedForUITest()
            self.tunnelManager.state = .error(.refusalsExhausted)
            self.connectionStallMonitor.seedUITestStall(
                lastHeardAt: threeDaysAgo,
                stallClockSeededAt: threeDaysAgo,
                carriedStall: true
            )
        case "stalled-connected":
            self.tunnelManager.forceConnected(port: port, via: .lan)
            self.tunnelManager.reconnectCountdown = nil
            self.connectionStallMonitor.seedUITestStall(
                lastHeardAt: threeDaysAgo,
                stallClockSeededAt: threeDaysAgo,
                carriedStall: true
            )
        case "fresh":
            self.tunnelManager.forceDisconnectedForUITest()
            self.tunnelManager.state = .error(.unreachable)
            self.tunnelManager.reconnectCountdown = 30
            self.connectionStallMonitor.seedUITestStall(
                lastHeardAt: now,
                stallClockSeededAt: now,
                carriedStall: false
            )
        default:
            log.error("unknown ui-test stall \(value, privacy: .public)")
            return
        }
        self.lastPort = port
        self.shellStatusContext.via = .lan
    }
#endif
}
