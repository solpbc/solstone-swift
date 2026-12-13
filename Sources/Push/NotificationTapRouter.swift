// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UserNotifications
import os

nonisolated private let log = Logger(subsystem: "app.solstone.swift", category: "router")

final class NotificationTapRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    nonisolated static let sourcesCategoryIdentifier = NoticeRecovery.sourcesCategoryIdentifier
    nonisolated static let observerActivityRearmCategoryIdentifier = NoticeRecovery.observerActivityRearmCategoryIdentifier

    nonisolated struct TapPayload {
        let categoryIdentifier: String
        let userInfo: [AnyHashable: Any]
    }

    private let isPaired: @Sendable () -> Bool
    private let onRoute: @MainActor @Sendable (NotificationRoute) -> Void
    private let onNotice: @MainActor @Sendable (NoticeIntake) -> Void
    private let host: PublishedNoticeHost
    private let readSeal: @Sendable (String) -> SealRead

    init(
        isPaired: @escaping @Sendable () -> Bool = { false },
        onRoute: @escaping @MainActor @Sendable (NotificationRoute) -> Void,
        onNotice: @escaping @MainActor @Sendable (NoticeIntake) -> Void = { _ in },
        host: PublishedNoticeHost = PublishedNoticeHost(),
        readSeal: @escaping @Sendable (String) -> SealRead = { _ in .rejected }
    ) {
        self.isPaired = isPaired
        self.onRoute = onRoute
        self.onNotice = onNotice
        self.host = host
        self.readSeal = readSeal
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        self.intake(response)
        completionHandler()
    }

    nonisolated func intake(_ response: UNNotificationResponse) {
        let content = response.notification.request.content
        let decision = NoticeRecovery.interpret(
            categoryId: content.categoryIdentifier,
            userInfo: content.userInfo,
            readSeal: self.readSeal
        )
        let fingerprint = NoticeRecovery.fingerprint(
            identifier: response.notification.request.identifier,
            action: response.actionIdentifier,
            deliveredAt: response.notification.date.timeIntervalSince1970
        )
        self.deliver(decision, fingerprint: fingerprint)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let host = self.host.read()
        let incoming = NoticeRecovery.sealedNoticeID(
            userInfo: notification.request.content.userInfo,
            readSeal: self.readSeal
        )
        switch NoticeRecovery.presentation(host: host, incomingSealedID: incoming) {
        case .quiet:
            completionHandler([])
        case .banner:
            completionHandler([.banner, .list, .sound])
        }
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

    /// Local actions only. A raw `solstone.open` is not a destination: the sealed envelope is.
    nonisolated static func route(
        categoryId: String,
        userInfo: [AnyHashable: Any],
        isPaired: Bool = false
    ) -> NotificationRoute {
        _ = isPaired
        switch NoticeRecovery.interpret(categoryId: categoryId, userInfo: userInfo, readSeal: { _ in .rejected }) {
        case .local(let route):
            return route
        case .journal, .dropped:
            return .today
        }
    }

    private nonisolated func deliver(_ decision: TapDecision, fingerprint: String) {
        switch decision {
        case .local(let route):
            let onRoute = self.onRoute
            Task { @MainActor [onRoute, route] in
                log.info("routed to \(route.logLabel, privacy: .public)")
                onRoute(route)
            }
        case .journal(let open, let held):
            let intake = NoticeIntake(fingerprint: fingerprint, open: open, heldEnvelope: held)
            let onNotice = self.onNotice
            Task { @MainActor [onNotice, intake] in
                log.info("routed to journal")
                onNotice(intake)
            }
        case .dropped:
            log.info("routed to dropped")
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
