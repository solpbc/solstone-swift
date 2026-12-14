// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UserNotifications
import os

nonisolated private let log = Logger(subsystem: "app.solstone.swift", category: "router")

final class NotificationTapRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    nonisolated static let sourcesCategoryIdentifier = "SOLSTONE_SOURCES"
    nonisolated static let observerActivityRearmCategoryIdentifier = ObserverLiveActivityWarningNotification.categoryIdentifier

    nonisolated struct TapPayload {
        let categoryIdentifier: String
        let userInfo: [AnyHashable: Any]
    }

    private let isPaired: @Sendable () -> Bool
    private let onRoute: @MainActor @Sendable (NotificationRoute) -> Void

    init(
        isPaired: @escaping @Sendable () -> Bool = { false },
        onRoute: @escaping @MainActor @Sendable (NotificationRoute) -> Void
    ) {
        self.isPaired = isPaired
        self.onRoute = onRoute
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        if NoticeLiveRuntime.shared.retainColdTap(
            identifier: response.notification.request.identifier,
            userInfo: content.userInfo
        ) {
            completionHandler()
            return
        }
        let route = Self.route(
            categoryId: content.categoryIdentifier,
            userInfo: content.userInfo,
            isPaired: self.isPaired()
        )
        let onRoute = self.onRoute

        Task { @MainActor [onRoute, route] in
            log.info("routed to \(route.logLabel, privacy: .public)")
            onRoute(route)
        }

        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        _ = notification
        // The tap handler decides a sealed notice from the published host.
        // Calling the live presentation decider here would replace that check.
        completionHandler([.banner, .list, .sound])
    }

    nonisolated static func route(from response: UNNotificationResponse, isPaired: Bool = false) -> NotificationRoute {
        let content = response.notification.request.content
        return self.route(
            categoryId: content.categoryIdentifier,
            userInfo: content.userInfo,
            isPaired: isPaired
        )
    }

    nonisolated static func route(from payload: TapPayload, isPaired: Bool = false) -> NotificationRoute {
        self.route(
            categoryId: payload.categoryIdentifier,
            userInfo: payload.userInfo,
            isPaired: isPaired
        )
    }

    nonisolated static func route(
        categoryId: String,
        userInfo: [AnyHashable: Any],
        isPaired: Bool = false
    ) -> NotificationRoute {
        if let openPath = userInfo["solstone.open"] as? String,
           !openPath.isEmpty,
           isValidOpenPath(openPath),
           isPaired {
            return .journal(path: openPath)
        }

        let data = userInfo["data"] as? [String: Any]
        if let action = data?["action"] as? String {
            log.info("resolving tap category=\(categoryId, privacy: .public) action=\(action, privacy: .public)")
        } else {
            log.info("resolving tap category=\(categoryId, privacy: .public)")
        }

        switch categoryId {
        case Self.sourcesCategoryIdentifier:
            return .sources
        case Self.observerActivityRearmCategoryIdentifier:
            return .observerActivityRearm
        default:
            return .today
        }
    }

#if DEBUG
    @MainActor
    func debugSynthesizeTap(_ kind: String) {
        let categoryId = switch kind {
        case "sources": Self.sourcesCategoryIdentifier
        case "observer-activity-rearm": Self.observerActivityRearmCategoryIdentifier
        default: kind
        }
        let route = Self.route(categoryId: categoryId, userInfo: [:], isPaired: self.isPaired())
        log.info("routed to \(route.logLabel, privacy: .public)")
        self.onRoute(route)
    }
#endif
}
