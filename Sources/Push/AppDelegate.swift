// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import UIKit
import UserNotifications
import os

private let noticeTapLog = Logger(subsystem: "app.solstone.swift", category: "notice-tap")

#if DEBUG
nonisolated private let appIntentProbeLog = Logger(subsystem: "app.solstone.swift", category: "app-intents")
#endif

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, shouldAllowExtensionPointIdentifier identifier: UIApplication.ExtensionPointIdentifier) -> Bool {
        guard GlowFeature.enabled, identifier == .keyboard,
              let glow = GlowController.current, glow.viewIfLoaded?.window?.isKeyWindow == true else { return true }
        return false
    }

    nonisolated private static let retiredShareUploadSessionIdentifier = [
        "app.solstone.swift",
        ["share", "upload"].joined(separator: "-"),
    ].joined(separator: ".")

    let pushManager = PushNotificationManager(
        journalSendAllowed: {
            SPLRuntime.pairingStore.hasActiveOwner
                && SPLRuntime.confirmationStore.allowsSend(pairing: SPLRuntime.pairingStore.snapshot().pairing)
        },
        registrationOwner: {
            let snapshot = SPLRuntime.pairingStore.snapshot()
            guard SPLRuntime.pairingStore.hasActiveOwner,
                  let ownerID = snapshot.deviceOwnerID,
                  let pairing = snapshot.pairing,
                  SPLRuntime.confirmationStore.allowsSend(pairing: pairing) else { return nil }
            return PushRegistrationOwner(
                pairingGeneration: snapshot.pairingGeneration,
                ownerID: ownerID,
                credentialCID: pairing.fingerprint
            )
        },
        noticeLive: NoticeLiveRuntime.shared
    )
    lazy var pendingRoute = PendingNotificationRouteState(
        selectionStore: NoticeSelectionStore.production()
    )
    lazy var tapRouter = NotificationTapRouter(
        isPaired: { (try? SPLRuntime.pairingStore.load()) != nil },
        onRoute: { [weak self] route in
            self?.pendingRoute.acceptLocalRoute(route)
        },
        onNotice: { [weak self] intake in
            guard let self else { return }
            switch self.currentPairingGate() {
            case .paired(let generation, let fingerprint):
                self.pendingRoute.accept(
                    intake,
                    pairingGeneration: generation,
                    paired: true,
                    pairingFingerprint: fingerprint
                )
            case .unpaired:
                self.pendingRoute.accept(intake, pairingGeneration: 0, paired: false)
            case .protectedUnavailable:
                self.pendingRoute.accept(
                    intake,
                    pairingGeneration: 0,
                    paired: false,
                    protectedAvailable: false
                )
            }
        },
        readSeal: NoticeRecovery.readProductionSeal,
        retainColdTap: { [weak self] identifier, _ in
            guard NoticeLiveID.isLocalIdentifier(identifier) else { return false }
            Task { @MainActor in
                self?.pendingRoute.supersede()
                _ = NoticeLiveRuntime.shared.retainColdTap(identifier: identifier, userInfo: [:])
            }
            return true
        }
    )

    /// An empty snapshot at launch is not an unpair when the keychain is still locked.
    /// `load()` only rereads that snapshot. A nil reload, once protected data is readable,
    /// is the confirmed unpair. A thrown reload is not.
    private func currentPairingGate() -> PairingGate {
        let snapshot = SPLRuntime.pairingStore.snapshot()
        let protected = UIApplication.shared.isProtectedDataAvailable
        return NoticeRecovery.classifyRefresh(
            protectedAvailable: protected,
            snapshotPaired: snapshot.pairing != nil,
            generation: snapshot.pairingGeneration,
            fingerprint: snapshot.pairing?.fingerprint,
            reload: self.pairingReload(protected: protected, snapshotPaired: snapshot.pairing != nil)
        )
    }

    private func pairingReload(protected: Bool, snapshotPaired: Bool) -> PairingReload {
        do {
            return try NoticeRecovery.reloadPairing(protected: protected, snapshotPaired: snapshotPaired) {
                guard let pairing = try SPLRuntime.pairingStore.reloadPairingFromKeychain() else { return nil }
                let loaded = SPLRuntime.pairingStore.snapshot()
                return (generation: loaded.pairingGeneration, fingerprint: pairing.fingerprint)
            }
        } catch {
            noticeTapLog.error("pairing read unavailable: \(String(describing: error), privacy: .public)")
            return .unavailable
        }
    }

    nonisolated func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Attach CoreBluetooth state restoration synchronously before didFinishLaunching returns
        // ONLY when a Garmin watch is already linked on disk (strictly no-op otherwise).
        LiveGarminConnectIQAdapter.shared.restoreSynchronouslyIfSavedDevice()
        MainActor.assumeIsolated {
            UNUserNotificationCenter.current().delegate = self.tapRouter
            NotificationCenter.default.addObserver(
                forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let gate = self.currentPairingGate()
                    NoticeLiveRuntime.shared.storeBecameReadable()
                    self.pendingRoute.resolveUnlock(gate: gate)
                }
            }
            let gate = self.currentPairingGate()
            NoticeLiveRuntime.shared.storeBecameReadable()
            self.pendingRoute.resolveUnlock(gate: gate)
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--integration-test-observer-dependency") {
                do {
                    try await ObserverManagerDependencyProbeIntent()(donate: false)
                } catch {
                    appIntentProbeLog.error("integration observer dependency resolve failed: \(String(describing: error), privacy: .public)")
                }
            }
#endif
            await self.pushManager.refreshPermissionState()
            self.pushManager.reregisterIfAuthorized()

#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--integration-test-push-register") {
                self.pushManager.setOwnerEnabledForTesting(true)
                try? await Task.sleep(for: .seconds(1))
                let syntheticToken = Self.integrationTestToken()
                await self.pushManager.submitToken(syntheticToken)
            }
            if ProcessInfo.processInfo.arguments.contains("--integration-test-onboarding") {
                UserDefaults.standard.set(true, forKey: "integration.onboarding.enabled")
            }
            if let pairingArgument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--onboarding-mock-pair-token=") }) {
                UserDefaults.standard.set(
                    String(pairingArgument.dropFirst("--onboarding-mock-pair-token=".count)),
                    forKey: "integration.onboarding.mockToken"
                )
            }
            if let tapArgument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--integration-test-push-tap=") }) {
                try? await Task.sleep(for: .seconds(1))
                let kind = String(tapArgument.dropFirst("--integration-test-push-tap=".count))
                self.tapRouter.debugSynthesizeTap(kind)
            }
#endif
        }
        return true
    }

    /// The live store resolved a local identifier. `fingerprint` is the pairing
    /// fingerprint. The intake fingerprint is the notice id, which is the only
    /// tap identity the live store has.
    func acceptResolvedLiveNotice(id: String, pairingGeneration: UInt64, fingerprint: String) {
        let intake = NoticeIntake(fingerprint: id, open: .notice(id: id), heldEnvelope: nil)
        self.pendingRoute.accept(intake, pairingGeneration: pairingGeneration, fingerprint: fingerprint)
    }

    nonisolated func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken token: Data
    ) {
        Task { @MainActor [weak self] in
            await self?.pushManager.submitToken(token)
        }
    }

    nonisolated func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            self?.pushManager.handleRemoteRegistrationFailure(error)
        }
    }

    // TODO(push-cutover): add silent cross-device dedup through application(_:didReceiveRemoteNotification:fetchCompletionHandler:).

    nonisolated func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        if identifier == Self.retiredShareUploadSessionIdentifier {
            // A previous app version uploaded shares through the `share-upload` background URLSession. iOS can still wake this binary with `handleEventsForBackgroundURLSession` for that identifier, carrying outstanding tasks from that older binary, even though no code creates the session anymore. Always call the completion handler for an identifier we do not own — the system waits on it otherwise.
            completionHandler()
            return
        }

        completionHandler()
    }

    // Returns UISceneConfiguration (NS_SWIFT_UI_ACTOR), so this cannot be nonisolated and cannot Task-hop.
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(
            name: nil,
            sessionRole: connectingSceneSession.role
        )
        configuration.delegateClass = SolstoneSceneDelegate.self
        return configuration
    }
}

#if DEBUG
private struct ObserverManagerDependencyProbeIntent: AppIntent {
    static var title: LocalizedStringResource { "observer dependency probe" }

    @Dependency private var observerManager: ObserverManager

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let observerManager = self.observerManager
        await MainActor.run {
            _ = ObjectIdentifier(observerManager)
        }
        appIntentProbeLog.info("integration observer dependency resolve succeeded")
        return .result(value: "resolved")
    }
}

private extension AppDelegate {
    nonisolated static func integrationTestToken() -> Data {
        var value = UInt64(Date().timeIntervalSince1970 * 1_000).bigEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }
}
#endif
