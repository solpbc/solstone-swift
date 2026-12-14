// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import UIKit
import os

private let sceneLog = Logger(subsystem: "app.solstone.swift", category: "scene")

@MainActor
final class SolstoneSceneDelegate: NSObject, UIWindowSceneDelegate {
    struct WillConnectRecord {
        let sessionRoleRawValue: String
        let hadSizeRestrictions: Bool
        let appliedMinimumSize: CGSize?
    }

    static private(set) var lastWillConnect: WillConnectRecord?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        let windowScene = scene as? UIWindowScene
        let restrictions = windowScene?.sizeRestrictions
        let hadSizeRestrictions = restrictions != nil
        var appliedMinimumSize: CGSize?
        if let restrictions {
            // 420 x 600 is a provisional minimum; the number is unmeasured.
            let applied = CGSize(width: 420, height: 600)
            restrictions.minimumSize = applied
            appliedMinimumSize = applied
        }
        Self.lastWillConnect = WillConnectRecord(
            sessionRoleRawValue: session.role.rawValue,
            hadSizeRestrictions: hadSizeRestrictions,
            appliedMinimumSize: appliedMinimumSize
        )
        let appliedMinDescription = appliedMinimumSize == nil ? "none" : "set"
        sceneLog.info(
            "connected role=\(session.role.rawValue, privacy: .public) size-restrictions=\(hadSizeRestrictions) applied-min=\(appliedMinDescription, privacy: .public)"
        )

        let urlContextURLs = Array(connectionOptions.urlContexts.map(\.url))
        let browsingWebURLs = connectionOptions.userActivities.compactMap { activity in
            activity.activityType == NSUserActivityTypeBrowsingWeb ? activity.webpageURL : nil
        }
        let collected = ExternalPairLinkIntake.collect(
            urlContextURLs: urlContextURLs,
            browsingWebURLs: browsingWebURLs
        )
        ExternalPairLinkQueue.shared.enqueue(collected)

        if let response = connectionOptions.notificationResponse,
           let appDelegate = UIApplication.shared.delegate as? AppDelegate {
            appDelegate.tapRouter.intake(response)
        }
    }

    private var snapshotCovers: [UIView] = []
    static func shouldCoverSnapshot(for preference: DashboardLockPreference) -> Bool {
        preference.enabled && preference.hasPasscode
    }
    /// A journal PIN covers the switcher snapshot too, but only on entering the background, so
    /// Control Center, banners and system prompts never blank the app for a PIN-only owner.
    static func shouldCoverBackgroundSnapshot(for preference: DashboardLockPreference) -> Bool {
        shouldCoverSnapshot(for: preference) || preference.journalPinReported
    }
    var shouldCoverSnapshot: () -> Bool = { SolstoneSceneDelegate.shouldCoverSnapshot(for: .shared) }
    var shouldCoverBackgroundSnapshot: () -> Bool = { SolstoneSceneDelegate.shouldCoverBackgroundSnapshot(for: .shared) }

    func sceneWillResignActive(_ scene: UIScene) {
        if shouldCoverSnapshot() { coverSnapshot(of: scene) }
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        if shouldCoverBackgroundSnapshot() { coverSnapshot(of: scene) }
    }

    private func coverSnapshot(of scene: UIScene) {
        guard let scene = scene as? UIWindowScene, snapshotCovers.isEmpty else { return }
        // SwiftUI owns the scene's windows. Cover each existing presentation for its snapshot.
        for surface in scene.windows where !surface.isHidden {
            let cover = UIView(frame: surface.bounds)
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cover.backgroundColor = .systemBackground
            cover.isUserInteractionEnabled = false
            surface.addSubview(cover)
            snapshotCovers.append(cover)
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        guard let appDelegate = UIApplication.shared.delegate as? AppDelegate else { return }
        appDelegate.pendingRoute.dropScene(id: scene.session.persistentIdentifier)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        NoticeLiveRuntime.shared.storeBecameReadable()
        if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
            Task { @MainActor in
                await appDelegate.pushManager.refreshPermissionState()
            }
        }
        DashboardLockPreference.shared.refresh()
        for cover in snapshotCovers { cover.removeFromSuperview() }
        snapshotCovers.removeAll()
    }

    func preferredWindowingControlStyle(
        for windowScene: UIWindowScene
    ) -> UIWindowScene.WindowingControlStyle {
        UIWindowScene.WindowingControlStyle.automatic
    }
}
