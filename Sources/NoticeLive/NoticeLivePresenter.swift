// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UserNotifications

nonisolated enum NoticeLivePresenter {
    static let sourcesCategory = "SOLSTONE_SOURCES"
    static let observerCategory = "SOLSTONE_OBSERVER_ACTIVITY_REARM"
    static let screencastCategory = "SOLSTONE_SCREENCAST_UNCONFIRMED"
    static let noticeCategory = "SOLSTONE_NOTICE"
    static let tokenKey = "solstone.notice.token"

    static let bannerOptions: UNNotificationPresentationOptions = [.banner, .list, .sound]
    static let provisionalListOptions: UNNotificationPresentationOptions = [.list]
    static let quietOptions: UNNotificationPresentationOptions = []

    static func content(identifier: String, title: String, body: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = self.noticeCategory
        content.userInfo = [self.tokenKey: identifier]
        content.threadIdentifier = ""
        return content
    }
}
