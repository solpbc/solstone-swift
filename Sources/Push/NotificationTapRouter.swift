// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UserNotifications
import os

nonisolated private let log = Logger(subsystem: "app.solstone.swift", category: "router")

/// The notification payload crosses a task boundary once. It is only read.
nonisolated private final class PresentedUserInfo: @unchecked Sendable {
    let userInfo: [AnyHashable: Any]
    init(_ userInfo: [AnyHashable: Any]) { self.userInfo = userInfo }
}

/// Completes the system callback exactly once.
nonisolated private final class PresentedFinish: @unchecked Sendable {
    private let finish: OSAllocatedUnfairLock<((UNNotificationPresentationOptions) -> Void)?>

    init(_ finish: @escaping (UNNotificationPresentationOptions) -> Void) {
        self.finish = OSAllocatedUnfairLock(uncheckedState: finish)
    }

    func call(_ options: UNNotificationPresentationOptions) {
        let handler = self.finish.withLockUnchecked { current -> ((UNNotificationPresentationOptions) -> Void)? in
            let next = current
            current = nil
            return next
        }
        handler?(options)
    }
}

final class NotificationTapRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    nonisolated static let sourcesCategoryIdentifier = NoticeRecovery.sourcesCategoryIdentifier
    nonisolated static let observerActivityRearmCategoryIdentifier = NoticeRecovery.observerActivityRearmCategoryIdentifier
    nonisolated static let screencastUnconfirmedCategoryIdentifier = NoticeRecovery.screencastUnconfirmedCategoryIdentifier

    nonisolated struct TapPayload {
        let categoryIdentifier: String
        let userInfo: [AnyHashable: Any]
    }

    private let isPaired: @Sendable () -> Bool
    private let onRoute: @MainActor @Sendable (NotificationRoute) -> Void
    private let onNotice: @MainActor @Sendable (NoticeIntake) -> Void
    private let readSeal: @Sendable (String) -> SealRead
    /// Live delivery owns the body. True means this identifier is a stored local notice
    /// or a hold while that store cannot be read. The payload is not a destination.
    private let retainColdTap: @Sendable (String, [AnyHashable: Any]) -> Bool
    private let presentForeground: @Sendable (String, String, [AnyHashable: Any]) async -> UNNotificationPresentationOptions

    init(
        isPaired: @escaping @Sendable () -> Bool = { false },
        onRoute: @escaping @MainActor @Sendable (NotificationRoute) -> Void,
        onNotice: @escaping @MainActor @Sendable (NoticeIntake) -> Void = { _ in },
        readSeal: @escaping @Sendable (String) -> SealRead = { _ in .rejected },
        retainColdTap: @escaping @Sendable (String, [AnyHashable: Any]) -> Bool = { identifier, userInfo in
            NoticeLiveRuntime.shared.retainColdTap(identifier: identifier, userInfo: userInfo)
        },
        presentForeground: @escaping @Sendable (String, String, [AnyHashable: Any]) async -> UNNotificationPresentationOptions = { category, identifier, userInfo in
            await NoticeLiveRuntime.shared.presentationOptions(
                category: category,
                identifier: identifier,
                userInfo: userInfo
            )
        }
    ) {
        self.isPaired = isPaired
        self.onRoute = onRoute
        self.onNotice = onNotice
        self.readSeal = readSeal
        self.retainColdTap = retainColdTap
        self.presentForeground = presentForeground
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
        self.intake(
            identifier: response.notification.request.identifier,
            action: response.actionIdentifier,
            deliveredAt: response.notification.date.timeIntervalSince1970,
            categoryId: content.categoryIdentifier,
            userInfo: content.userInfo,
            title: content.title
        )
    }

    /// A retained local tap is not interpreted. Interpret would send an unsealed local
    /// notice to today. The payload is ignored: only the identifier is offered to the live store.
    nonisolated func intake(
        identifier: String,
        action: String,
        deliveredAt: TimeInterval,
        categoryId: String,
        userInfo: [AnyHashable: Any],
        title: String
    ) {
        if self.retainColdTap(identifier, userInfo) {
            log.info("retained local notice tap")
            return
        }
        if NoticeLiveID.isLocalIdentifier(identifier)
            || (categoryId == NoticeLivePresenter.noticeCategory && userInfo["e"] == nil) {
            log.info("dropped unresolved local notice tap")
            return
        }
        let decision = NoticeRecovery.interpret(
            categoryId: categoryId,
            userInfo: userInfo,
            readSeal: self.readSeal
        )
        let fingerprint = NoticeRecovery.fingerprint(
            identifier: identifier,
            action: action,
            deliveredAt: deliveredAt
        )
        self.deliver(
            decision,
            fingerprint: fingerprint,
            displayTitle: NoticeRecovery.displayTitle(title)
        )
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let content = notification.request.content
        let category = content.categoryIdentifier
        let identifier = notification.request.identifier
        let userInfo = PresentedUserInfo(content.userInfo)
        let finish = PresentedFinish(completionHandler)
        // One decision, the same one a live arrival uses. The callback is
        // completed from this task and does not wait on the network or layout.
        Task {
            let options = await self.resolveForegroundPresentation(
                category: category,
                identifier: identifier,
                userInfo: userInfo.userInfo
            )
            finish.call(options)
        }
    }

    nonisolated func resolveForegroundPresentation(
        category: String,
        identifier: String,
        userInfo: [AnyHashable: Any]
    ) async -> UNNotificationPresentationOptions {
        await self.presentForeground(category, identifier, userInfo)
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

    private nonisolated func deliver(_ decision: TapDecision, fingerprint: String, displayTitle: String? = nil) {
        switch decision {
        case .local(let route):
            let onRoute = self.onRoute
            Task { @MainActor [onRoute, route] in
                log.info("routed to \(route.logLabel, privacy: .public)")
                onRoute(route)
            }
        case .journal(let open, let held):
            let intake = NoticeIntake(
                fingerprint: fingerprint,
                open: open,
                heldEnvelope: held,
                displayTitle: displayTitle
            )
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
        case "screencast-unconfirmed": Self.screencastUnconfirmedCategoryIdentifier
        default: kind
        }
        let userInfo = kind == "observer-activity-rearm"
            ? ObserverLiveActivityWarningNotification.request(for: "debug").content.userInfo : [:]
        let route = Self.route(categoryId: categoryId, userInfo: userInfo, isPaired: self.isPaired())
        log.info("routed to \(route.logLabel, privacy: .public)")
        self.onRoute(route)
    }
#endif
}
