// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import LocalAuthentication
import SwiftUI

/// Only the preference is shared. Each presented journal owns its own admission.
@MainActor @Observable
final class DashboardLockPreference {
    static let shared = DashboardLockPreference(directory: URL.applicationSupportDirectory
        .appending(path: "DashboardLock", directoryHint: .isDirectory))
    typealias Verify = @MainActor (LAContext) async -> Bool
    private let directory: URL
    let verify: Verify
    private let capability: @MainActor () -> (hasPasscode: Bool, method: String?)
    private(set) var enabled: Bool
    private(set) var changing = false
    var method: String?
    private(set) var hasPasscode = true
    private var currentPrompt: LAContext?
    private(set) var revision = 0
    var failure: String?
    /// The last journal policy asked for a PIN. Kept in memory only, and cleared only by a no-PIN policy:
    /// a cancelled navigation can leave a PIN page on screen.
    var journalPinReported = false
    /// The last journal policy's timeout, in memory only. A tile's own admission uses it.
    var journalInterval: Int?

    init(directory: URL, capability: @escaping @MainActor () -> (Bool, String?) = DashboardLockPreference.deviceCapability,
         verify: @escaping Verify = DashboardLockPreference.verifyOwner) {
        self.verify = verify
        self.capability = capability
        self.directory = directory
        self.enabled = FileManager.default.fileExists(atPath: directory.appending(path: "enabled").path)
        refresh()
    }

    func refresh() {
        // The process can launch for background work before protected files are available.
        if UIApplication.shared.isProtectedDataAvailable {
            let stored = FileManager.default.fileExists(atPath: directory.appending(path: "enabled").path)
            if enabled != stored {
                enabled = stored
                revision += 1
            }
        }
        let status = capability()
        hasPasscode = status.hasPasscode
        method = status.method
    }

    static func verifyOwner(_ context: LAContext) async -> Bool {
        (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason: AppStrings.ios_dashboard_reason())) == true
    }

    static func deviceCapability() -> (Bool, String?) {
        let context = LAContext()
        var error: NSError?
        let available = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
        // A transient system refusal must never expose an enabled journal.
        let configured = available || error?.code != LAError.passcodeNotSet.rawValue
        let enrolled = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return (configured, enrolled ? switchMethod(context.biometryType) : nil)
    }

    private static func switchMethod(_ type: LABiometryType) -> String? {
        switch type {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        default: nil
        }
    }

    func cancelChange() {
        currentPrompt?.invalidate()
        currentPrompt = nil
        changing = false
        failure = nil
    }

    @discardableResult
    func setEnabled(_ value: Bool) async -> Bool {
        guard !changing, enabled != value else { return false }
        changing = true
        failure = nil
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        currentPrompt = context
        let success = await verify(context)
        guard currentPrompt === context else { return false }
        currentPrompt = nil
        changing = false
        guard success else {
            failure = AppStrings.ios_dashboard_retry()
            refresh()
            return false
        }
        do {
            try persist(value)
            return true
        } catch {
            failure = AppStrings.ios_dashboard_save()
            return false
        }
    }

    @discardableResult
    func disableWithoutPasscode() -> Bool {
        refresh()
        guard enabled, !hasPasscode, !changing else { return false }
        failure = nil
        do {
            try persist(false)
            return true
        } catch {
            failure = AppStrings.ios_dashboard_save()
            return false
        }
    }

    private func persist(_ value: Bool) throws {
        var directory = self.directory
        let marker = directory.appending(path: "enabled")
        if value {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try directory.setResourceValues(attributes)
            try Data().write(to: marker, options: .atomic)
        } else if FileManager.default.fileExists(atPath: marker.path) {
            try FileManager.default.removeItem(at: marker)
        }
        enabled = value
        revision += 1
    }

    var action: String {
        method.map { AppStrings.ios_dashboard_method($0) } ?? AppStrings.ios_dashboard_passcode()
    }
}

@MainActor @Observable
final class DashboardAdmission {
    private(set) var unlocked = false
    private(set) var prompting = false
    private(set) var retry = false
    private(set) var pinEnabled = false
    private(set) var pinHandoffPending = false
    var settingsPresented = false
    weak var activeHost: JournalImportHost?
    var waitingForPage = false
    var interval = 300
    private var awaySince: Date?
    private var prompt: LAContext?
    var changed: (() -> Void)?
    var screenLocked: (() -> Void)?
    var preference: DashboardLockPreference
    private var admittedRevision: Int?
    init(preference: DashboardLockPreference = .shared) { self.preference = preference }

    var enabled: Bool { preference.enabled && preference.hasPasscode }
    var admitted: Bool { unlocked && admittedRevision == preference.revision && enabled }
    var covered: Bool { (enabled && !admitted) || (preference.enabled && !preference.hasPasscode && pinHandoffPending) }

    func applyPolicy(pinEnabled: Bool, timeoutSeconds: Int) {
        self.pinEnabled = pinEnabled
        self.interval = timeoutSeconds
        preference.journalPinReported = pinEnabled
        preference.journalInterval = timeoutSeconds
        if !pinEnabled { pinHandoffPending = false }
    }

    func pinHandoffAcknowledged() {
        pinHandoffPending = false
    }

    func admitAfterEnable() {
        guard enabled else { return }
        invalidatePrompt()
        admittedRevision = preference.revision
        unlocked = true
        retry = false
        awaySince = nil
        pinHandoffPending = false
        changed?()
    }

    /// A tile inherits the admission, including any time already spent away
    /// while its package was loading. Only a foreground return ends that clock.
    @discardableResult
    func admit(from other: DashboardAdmission) -> Bool {
        guard enabled, other.admitted else { return false }
        if let since = other.awaySince, Date.now.timeIntervalSince(since) >= Double(interval) { return false }
        invalidatePrompt()
        admittedRevision = preference.revision
        unlocked = true
        retry = false
        awaySince = other.awaySince
        changed?()
        return admitted
    }

    func handleRevisionChange(_ revision: Int) {
        if admittedRevision != revision {
            revoke()
        }
    }

    @discardableResult
    func handlePasscodeTransition(from hadPasscode: Bool, to hasPasscode: Bool) -> Bool {
        guard hadPasscode != hasPasscode else { return false }
        if !hasPasscode && preference.enabled {
            invalidatePrompt()
            unlocked = false
            admittedRevision = nil
            retry = false
            let needsPinHandoff = pinEnabled
            pinHandoffPending = needsPinHandoff
            if needsPinHandoff {
                screenLocked?()
            } else {
                changed?()
            }
        } else {
            pinHandoffPending = false
            revoke()
        }
        return true
    }

    func handleScenePhase(_ phase: ScenePhase, at now: Date = .now) {
        switch phase {
        case .active:
            let hadPasscode = preference.hasPasscode
            preference.refresh()
            let transitioned = handlePasscodeTransition(from: hadPasscode, to: preference.hasPasscode)
            returned(at: now)
            if !transitioned { changed?() }
        case .inactive:
            if !prompting && !preference.changing { away(at: now) }
        case .background:
            away(at: now)
        @unknown default:
            break
        }
    }

    func revoke() {
        invalidatePrompt()
        unlocked = false
        admittedRevision = nil
        retry = false
        pinHandoffPending = false
        changed?()
    }

    func invalidatePrompt() {
        prompt?.invalidate()
        prompt = nil
        prompting = false
    }

    func deviceLocked() {
        revoke()
        screenLocked?()
    }

    // MARK: - A window that changes shape

    /// How long what is behind the unlock may be out of sight on its way to another pane.
    static let moveLimit: Duration = .seconds(2)
    @ObservationIgnored private var move: Task<Void, Never>?
    @ObservationIgnored private var moveObservers: [any NSObjectProtocol] = []

    /// The window is changing shape, and the content goes from one pane to another. That isn't
    /// leaving, so a pane that goes meanwhile doesn't end the unlock.
    var isMoving: Bool { self.move != nil }

    /// For a moment there may be no pane to notice that the device locks or the app leaves the
    /// screen, so this watches for both itself, and either ends the unlock at once. Another window
    /// that goes, as when the owner gives this one its room, is not this one leaving.
    func beginMove(
        limit: Duration = DashboardAdmission.moveLimit, in scene: UIScene?, ended: @escaping @MainActor () -> Void
    ) {
        self.endMove()
        let ends: [(Notification.Name, UIScene?)] = [
            (UIApplication.protectedDataWillBecomeUnavailableNotification, nil),
            (UIScene.didEnterBackgroundNotification, scene),
        ]
        for (name, sender) in ends {
            self.moveObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: sender, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isMoving else { return }
                    self.endMove()
                    self.revoke()
                    ended()
                }
            })
        }
        self.move = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self else { return }
            self.endMove()
            ended()
        }
    }

    func endMove() {
        self.move?.cancel()
        self.move = nil
        self.moveObservers.forEach(NotificationCenter.default.removeObserver)
        self.moveObservers = []
    }

    func away(at now: Date = .now) {
        if awaySince == nil { awaySince = now }
        invalidatePrompt()
        if interval == 0 { revoke() }
    }

    func returned(at now: Date = .now) {
        if let awaySince, now.timeIntervalSince(awaySince) >= Double(interval) { revoke() }
        awaySince = nil
    }

    func unlock() async {
        guard covered, !prompting else { return }
        let revision = preference.revision
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        prompt = context
        prompting = true
        let success = await preference.verify(context)
        guard prompt === context else { return }
        prompt = nil
        prompting = false
        if success && enabled && revision == preference.revision {
            admittedRevision = revision
            unlocked = true
            retry = false
        } else {
            retry = true
            preference.refresh()
        }
        changed?()
    }
}

struct DashboardLockSettings: View {
    var preference: DashboardLockPreference = .shared
    var onEnabled: (() -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        PaneForm {
            if preference.hasPasscode {
                Section {
                    Toggle(preference.action, isOn: Binding(get: { preference.enabled }, set: { enabled in
                        Task {
                            let changed = await preference.setEnabled(enabled)
                            if changed && enabled { onEnabled?() }
                        }
                    }))
                    .disabled(preference.changing)
                    .accessibilityIdentifier("dashboardLock.switch")
                } footer: {
                    Group {
                        if let method = preference.method {
                            Text(
                                UIDevice.current.userInterfaceIdiom == .pad
                                    ? AppStrings.ios_dashboard_note_ipad(method)
                                    : AppStrings.ios_dashboard_note_iphone(method)
                            )
                        } else {
                            Text(AppStrings.ios_dashboard_passcodenote())
                        }
                    }
                    .foregroundStyle(Color(uiColor: .label))
                }
            } else if preference.enabled {
                Section(paneTitle: AppStrings.ios_dashboard_paused()) {
                    Text(AppStrings.ios_dashboard_pausednote())
                    Button(AppStrings.ios_dashboard_turnoff()) {
                        preference.disableWithoutPasscode()
                    }
                    .accessibilityIdentifier("dashboardLock.turnOff")
                }
            } else {
                Section(paneTitle: AppStrings.ios_dashboard_setup()) {
                    Text(AppStrings.ios_dashboard_setupnote())
                }
            }
            if let failure = preference.failure {
                Text(failure)
            }
        }
        .accessibilityIdentifier("dashboardLock.settings")
        .navigationTitle(AppStrings.ios_dashboard_title())
        .onAppear { preference.refresh() }
        .onDisappear { preference.cancelChange() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { preference.refresh() }
            if phase == .background { preference.cancelChange() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            preference.cancelChange()
        }
    }
}

private struct IsBehindCoverKey: EnvironmentKey { static let defaultValue = false }
private struct IsBehindLockKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Something opaque lies over this view.
    var isBehindCover: Bool {
        get { self[IsBehindCoverKey.self] }
        set { self[IsBehindCoverKey.self] = newValue }
    }

    /// The app's own lock lies over this view, and only the owner's unlock ends that. Not so while
    /// the journal's PIN takes over.
    var isBehindLock: Bool {
        get { self[IsBehindLockKey.self] }
        set { self[IsBehindLockKey.self] = newValue }
    }
}

extension View {
    /// Keeps what an opaque cover hides from being read out through it. `accessibilityHidden`
    /// doesn't reach into a web view, so a view that holds one hides it itself.
    func hiddenFromAssistiveTech(behindCover isCovered: Bool) -> some View {
        self
            .accessibilityHidden(isCovered)
            .transformEnvironment(\.isBehindCover) { $0 = $0 || isCovered }
    }
}

/// Native cover for the journal content. The hosting pane and its web view stay mounted.
struct DashboardCover: ViewModifier {
    @Bindable var admission: DashboardAdmission
    var waitingForWeb: Bool
    var retryLoad: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var showed = false
    @State private var foregroundReady = false

    var hidden: Bool {
        (admission.enabled && (phase != .active || !foregroundReady || !showed || admission.covered || (waitingForWeb && admission.waitingForPage)))
            || (admission.preference.enabled && !admission.preference.hasPasscode && admission.pinHandoffPending)
    }

    func body(content: Content) -> some View {
        content
            .hiddenFromAssistiveTech(behindCover: hidden)
            .environment(\.isBehindLock, admission.enabled && admission.covered)
            .allowsHitTesting(!hidden)
            .overlay {
                if hidden {
                    ZStack {
                        Color.deckGround.ignoresSafeArea()
                        if phase == .active {
                            if admission.enabled && admission.covered {
                                DashboardUnlockPanel(admission: admission)
                            } else if admission.pinHandoffPending {
                                ProgressView()
                            } else {
                                VStack {
                                    ProgressView()
                                    Button(AppStrings.ios_migration_offline_action(), action: retryLoad)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .sheet(isPresented: $admission.settingsPresented) {
                NavigationStack {
                    DashboardLockSettings(preference: admission.preference, onEnabled: {
                        admission.admitAfterEnable()
                        admission.settingsPresented = false
                    })
                }
            }
            .onAppear {
                let hadPasscode = admission.preference.hasPasscode
                admission.preference.refresh()
                admission.handlePasscodeTransition(from: hadPasscode, to: admission.preference.hasPasscode)
                if phase == .active { admission.returned() }
                foregroundReady = phase == .active
                showed = true
            }
            .onDisappear {
                showed = false
                if !admission.isMoving { admission.away() }
            }
            .onChange(of: phase) { _, phase in
                switch phase {
                case .active:
                    admission.handleScenePhase(.active)
                    foregroundReady = true
                case .inactive:
                    foregroundReady = false
                    admission.handleScenePhase(.inactive)
                case .background:
                    foregroundReady = false
                    admission.handleScenePhase(.background)
                @unknown default: break
                }
            }
            .onChange(of: admission.preference.revision) { _, revision in
                admission.handleRevisionChange(revision)
            }
            .onChange(of: admission.preference.hasPasscode) { old, new in
                admission.handlePasscodeTransition(from: old, to: new)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                admission.deviceLocked()
            }
    }
}


struct DashboardUnlockPanel: View {
    let admission: DashboardAdmission

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill").accessibilityHidden(true)
            Text(AppStrings.ios_dashboard_heading()).font(.headline)
            Button(admission.preference.action) { Task { await admission.unlock() } }
                .buttonStyle(BrandProminentButtonStyle())
                .disabled(admission.prompting)
                .accessibilityIdentifier("dashboardLock.unlock")
            if admission.retry { Text(AppStrings.ios_dashboard_retry()) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.deckGround.ignoresSafeArea())
    }
}
