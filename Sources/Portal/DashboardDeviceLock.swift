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
    }

    func setEnabled(_ value: Bool) async {
        guard !changing, enabled != value else { return }
        changing = true
        failure = nil
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        currentPrompt = context
        let success = await verify(context)
        guard currentPrompt === context else { return }
        currentPrompt = nil
        changing = false
        guard success else {
            failure = AppStrings.ios_dashboard_retry()
            refresh()
            return
        }
        do {
            try persist(value)
        } catch {
            failure = AppStrings.ios_dashboard_save()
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
        } else {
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
    var covered: Bool { enabled && !admitted }

    func revoke() {
        invalidatePrompt()
        unlocked = false
        admittedRevision = nil
        retry = false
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
    private let preference = DashboardLockPreference.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            if preference.hasPasscode {
                Section {
                    Toggle(preference.action, isOn: Binding(get: { preference.enabled }, set: { enabled in
                        Task { await preference.setEnabled(enabled) }
                    }))
                    .disabled(preference.changing)
                    .accessibilityIdentifier("dashboardLock.switch")
                } footer: {
                    if let method = preference.method {
                        Text(AppStrings.ios_dashboard_note(method, UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"))
                    } else {
                        Text(AppStrings.ios_dashboard_passcodenote())
                    }
                }
            } else {
                Section(AppStrings.ios_dashboard_setup()) {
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

/// Native cover for the journal content. The hosting pane and its web view stay mounted.
struct DashboardCover: ViewModifier {
    @Bindable var admission: DashboardAdmission
    var waitingForWeb: Bool
    var retryLoad: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var showed = false
    @State private var foregroundReady = false

    var hidden: Bool {
        admission.enabled && (phase != .active || !foregroundReady || !showed || admission.covered || (waitingForWeb && admission.waitingForPage))
    }

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(hidden)
            .allowsHitTesting(!hidden)
            .overlay {
                if hidden {
                    ZStack {
                        Color.deckGround.ignoresSafeArea()
                        if phase == .active {
                            if admission.covered {
                                DashboardUnlockPanel(admission: admission)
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
                NavigationStack { DashboardLockSettings() }
            }
            .onAppear {
                admission.preference.refresh()
                admission.returned()
                foregroundReady = phase == .active
                showed = true
            }
            .onDisappear {
                showed = false
                admission.away()
            }
            .onChange(of: phase) { _, phase in
                switch phase {
                case .active:
                    admission.preference.refresh()
                    admission.returned()
                    foregroundReady = true
                    admission.changed?()
                case .inactive:
                    foregroundReady = false
                    if !admission.prompting { admission.away() }
                case .background:
                    foregroundReady = false
                    admission.away()
                @unknown default: break
                }
            }
            .onChange(of: admission.preference.revision) { _, _ in admission.revoke() }
            .onChange(of: admission.preference.hasPasscode) { _, _ in admission.revoke() }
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
