// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit

struct NotificationsPane: View {
    @Environment(PushNotificationManager.self) private var pushManager
    @Environment(AppConfig.self) private var appConfig
    @Environment(PendingNotificationRouteState.self) private var pendingRoute
    @AccessibilityFocusState private var headingFocused: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var testSend: TestSend = .idle
    @State private var historyLead: HistoryLead = .unknown
    @State private var lastProbe: (list: ProbeClass, ready: ProbeClass, listStatus: Int?)?

    enum TestSend: Equatable {
        case idle
        case sending
        case sent(NoticeTestMode)
        case failed

        var message: String? {
            switch self {
            case .idle, .sent: nil
            case .sending: AppStrings.ios_home_message2()
            case .failed: AppStrings.ios_home_message()
            }
        }
    }

    private var ownerSwitch: Binding<Bool> {
        Binding(
            get: { self.pushManager.ownerEnabled },
            set: { on in
                Task {
                    if on {
                        await self.pushManager.turnOn()
                    } else {
                        await self.pushManager.turnOff()
                    }
                }
            }
        )
    }

    private var isRegistered: Bool {
        if case .registered = self.pushManager.registrationState { return true }
        return false
    }

    private var testMode: NoticeTestMode {
        NoticeRecovery.testMode(
            ownerEnabled: self.pushManager.ownerEnabled,
            permissionDenied: self.pushManager.permissionState == .denied,
            paired: self.appConfig.isPaired,
            registered: self.isRegistered,
            historyLead: self.historyLead,
            listProbe: self.lastProbe?.list,
            readyProbe: self.lastProbe?.ready,
            listStatus: self.lastProbe?.listStatus
        )
    }

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    private var historyTaskID: String {
        let port = self.pushManager.activeLocalPort ?? 0
        return "\(UIApplication.shared.isProtectedDataAvailable)|\(self.appConfig.isPaired)|\(self.appConfig.journalIdentityEpoch)|\(port)|\(self.scenePhase)"
    }

    var body: some View {
        PaneList {
            Section {
                Text(NoticeCopy.historyTitle())
                    .accessibilityIdentifier("shell.notifications.history")
                if let subtitle = NoticeCopy.historySubtitle(self.historyLead) {
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("shell.notifications.historyNote")
                }
                self.historyActions
            }

            Section {
                self.localAlerts
            } header: {
                Text(UIDevice.current.userInterfaceIdiom == .pad
                    ? AppStrings.ios_home_localsectionipad()
                    : AppStrings.ios_home_localsectioniphone())
                    .foregroundStyle(Color(uiColor: .label))
            } footer: {
                if NoticeCopy.showsLegacyPrivacyFooter(self.historyLead) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(AppStrings.ios_home_body64())
                        Text(AppStrings.ios_home_body2())
                        Text(AppStrings.ios_home_body50())
                    }
                    .font(.footnote)
                    .foregroundStyle(Color(uiColor: .label))
                }
            }
        }
        .task {
            await self.pushManager.refreshPermissionState()
        }
        .task(id: self.historyTaskID) {
            await self.refreshHistory()
        }
        .onChange(of: self.pushManager.ownerEnabled) {
            self.testSend = .idle
        }
        .onChange(of: self.pushManager.activeLocalPort) {
            self.lastProbe = nil
            self.testSend = .idle
        }
        .onChange(of: self.appConfig.isPaired) {
            self.lastProbe = nil
            self.testSend = .idle
        }
        .onChange(of: self.appConfig.journalIdentityEpoch) {
            self.lastProbe = nil
            self.historyLead = .unknown
            self.testSend = .idle
        }
        .onChange(of: self.scenePhase) { _, phase in
            // Coming back from iOS Settings: pick up a permission the owner just granted.
            guard phase == .active else { return }
            Task {
                await self.pushManager.refreshPermissionState()
                self.pushManager.reregisterIfAuthorized()
            }
        }
        .navigationTitle(ShellDestination.shelfNotifications.shelfTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(ShellDestination.shelfNotifications.shelfTitle)
                    .paneBarTitle()
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("shell.pane.shelfNotifications.heading")
                    .accessibilityFocused(self.$headingFocused)
            }
        }
        .onAppear { self.headingFocused = true }
    }

    @ViewBuilder private var historyActions: some View {
        switch NoticeRecovery.historyControl(self.historyLead) {
        case .pair:
            CreateJournalButton(identifier: "shell.notifications.createJournal")
                .buttonStyle(JournalSetupPrimaryButtonStyle())
            NavigationLink(value: ShellDestination.pairFlow) {
                Text(AppStrings.ios_home_historypair())
            }
            .accessibilityIdentifier("shell.notifications.pair")
        case .connection:
            NavigationLink(value: ShellDestination.status) {
                Text(AppStrings.ios_home_historyconnection())
            }
            .accessibilityIdentifier("shell.notifications.connection")
        case .none:
            EmptyView()
        case .open:
            Button(AppStrings.ios_home_historyopen()) {
                Task { await self.openHistory() }
            }
            .accessibilityIdentifier("shell.notifications.historyOpen")
            .hoverEffect(.highlight)
        }
    }

    @ViewBuilder private var localAlerts: some View {
        switch NoticeRecovery.localAlerts(
            permissionDenied: self.pushManager.permissionState == .denied,
            ownerEnabled: self.pushManager.ownerEnabled
        ) {
        case .denied:
            Text(AppStrings.ios_home_localdenied())
                .foregroundStyle(.secondary)
            Button(AppStrings.ios_home_opensettings()) {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .hoverEffect(.highlight)
        case .on, .off:
            if self.appConfig.journalSendConfirmed || self.pushManager.ownerEnabled {
                Toggle(AppStrings.ios_home_localtoggle(), isOn: self.ownerSwitch)
                    .accessibilityIdentifier("shell.notifications.journalToggle")
            } else {
                JournalPrerequisite(style: .embedded)
            }
            Text(NoticeCopy.localStatus(
                historyLead: self.historyLead,
                ownerEnabled: self.pushManager.ownerEnabled,
                registration: self.pushManager.localRegistrationState,
                isPad: self.isPad
            ))
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("shell.notifications.journalStatus")
            let activeMode = self.testMode
            if activeMode != .none {
                Button(NoticeCopy.testButtonLabel(activeMode)) {
                    self.testSend = .sending
                    let port = self.pushManager.activeLocalPort
                    let epoch = self.appConfig.journalIdentityEpoch
                    Task {
                        let sent: Bool
                        switch activeMode {
                        case .paired:
                            sent = await self.pushManager.sendTestNotification()
                        case .legacyBroadcast:
                            sent = await self.pushManager.sendLegacyBroadcastTestNotification()
                        case .none:
                            sent = false
                        }
                        guard self.pushManager.activeLocalPort == port,
                              self.appConfig.journalIdentityEpoch == epoch
                        else { return }
                        self.testSend = sent ? .sent(activeMode) : .failed
                        let message = sent
                            ? NoticeCopy.testSuccessMessage(activeMode, isPad: self.isPad)
                            : self.testSend.message
                        if let message {
                            UIAccessibility.post(notification: .announcement, argument: message)
                        }
                    }
                }
                .accessibilityIdentifier("shell.notifications.sendTest")
                .disabled(self.pushManager.activeLocalPort == nil || self.testSend == .sending)
                .hoverEffect(.highlight)
                if case .sent(let sentMode) = self.testSend,
                   let message = NoticeCopy.testSuccessMessage(sentMode, isPad: self.isPad) {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("shell.notifications.testResult")
                } else if let message = self.testSend.message {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("shell.notifications.testResult")
                }
            }
        }
    }

    private func currentPairingStatus() -> (known: Bool, paired: Bool) {
        let protected = UIApplication.shared.isProtectedDataAvailable
        if protected, !self.appConfig.isPaired {
            _ = self.appConfig.retrySettleIfNeeded()
        }
        let snapshot = self.appConfig.store.snapshot()
        let reload: PairingReload
        do {
            reload = try NoticeRecovery.reloadPairing(protected: protected, snapshotPaired: snapshot.pairing != nil) {
                guard let pairing = try self.appConfig.store.reloadPairingFromKeychain() else { return nil }
                let loaded = self.appConfig.store.snapshot()
                return (generation: loaded.pairingGeneration, fingerprint: pairing.fingerprint)
            }
        } catch {
            reload = .unavailable
        }
        switch NoticeRecovery.classifyRefresh(
            protectedAvailable: protected,
            snapshotPaired: snapshot.pairing != nil,
            generation: snapshot.pairingGeneration,
            fingerprint: snapshot.pairing?.fingerprint,
            reload: reload
        ) {
        case .paired:
            return (true, true)
        case .unpaired:
            return (true, false)
        case .protectedUnavailable:
            return (false, false)
        }
    }

    private func refreshHistory() async {
        let pairing = self.currentPairingStatus()
        let port = self.pushManager.activeLocalPort
        guard pairing.known, pairing.paired, let port else {
            self.lastProbe = nil
            self.historyLead = NoticeRecovery.historyLead(
                pairingKnown: pairing.known,
                paired: pairing.paired,
                reachable: port != nil,
                probed: nil,
                unread: nil
            )
            return
        }
        let epoch = self.appConfig.journalIdentityEpoch
        let report = await NoticeProbe.classify(port: port)
        guard !Task.isCancelled,
              self.appConfig.isPaired,
              self.appConfig.journalIdentityEpoch == epoch,
              self.pushManager.activeLocalPort == port
        else { return }
        let destination = NoticeRecovery.decideSettings(list: report.list, ready: report.ready)
        let unread: Int? = {
            if case .url = destination { return report.unread }
            return nil
        }()
        self.lastProbe = (list: report.list, ready: report.ready, listStatus: report.listStatus)
        self.historyLead = NoticeRecovery.historyLead(
            pairingKnown: true,
            paired: true,
            reachable: true,
            probed: destination,
            unread: unread
        )
    }

    private func openHistory() async {
        let revision = self.pendingRoute.revision
        await self.refreshHistory()
        guard revision == self.pendingRoute.revision, NoticeRecovery.historyControl(self.historyLead) == .open else { return }
        let generation = self.appConfig.store.snapshot().pairingGeneration
        self.pendingRoute.storeSettingsOpen(pairingGeneration: generation)
    }
}

struct NoticeRecoverySheet: View {
    var title: String?
    var limitation: Limitation
    var hasDestination: Bool = true
    var onRetry: () -> Void
    var onHistory: () -> Void
    var onConnection: () -> Void
    var onBack: () -> Void
    @State private var showingPair = false

    var body: some View {
        NavigationStack {
            List {
                if let title, let heading = NoticeCopy.recoveryTitle(title) {
                    Text(heading)
                        .accessibilityIdentifier("shell.notifications.recovery.title")
                }
                Text(NoticeCopy.recoveryBody(self.limitation, hasDestination: self.hasDestination))
                    .accessibilityIdentifier("shell.notifications.recovery")
                ForEach(NoticeRecovery.recoveryActions(self.limitation), id: \.self) { action in
                    Button(NoticeCopy.recoveryAction(action)) {
                        switch action {
                        case .retry: self.onRetry()
                        case .history: self.onHistory()
                        case .connection: self.onConnection()
                        case .pair: self.showingPair = true
                        case .back: self.onBack()
                        }
                    }
                    .accessibilityIdentifier("shell.notifications.recovery.\(self.actionID(action))")
                }
            }
            .navigationTitle(NoticeCopy.historyTitle())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppStrings.ios_home_taprecoveryback(), action: self.onBack)
                        .accessibilityIdentifier("shell.notifications.recovery.back")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sheet(isPresented: self.$showingPair) {
            NavigationStack {
                PairFlowView(
                    onBack: { self.showingPair = false },
                    onComplete: { self.showingPair = false }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppStrings.ios_migration_picker_cancel()) {
                            self.showingPair = false
                        }
                    }
                }
            }
        }
    }

    private func actionID(_ action: RecoveryAction) -> String {
        switch action {
        case .retry: "retry"
        case .history: "history"
        case .connection: "connection"
        case .pair: "pair"
        case .back: "back"
        }
    }
}
