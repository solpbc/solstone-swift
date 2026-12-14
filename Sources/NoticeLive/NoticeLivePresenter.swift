// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UserNotifications

nonisolated enum NoticeLivePresenter {
    static let sourcesCategory = "SOLSTONE_SOURCES"
    static let observerCategory = "SOLSTONE_OBSERVER_ACTIVITY_REARM"
    static let noticeCategory = "SOLSTONE_NOTICE"
    static let tokenKey = "solstone.notice.token"

    static func show(category: String, effect: NoticeLiveEffect?, owned: Bool) -> NoticeLiveShown {
        if category == self.sourcesCategory || category == self.observerCategory {
            return .banner
        }
        guard owned, let effect else { return .banner }
        switch effect {
        case .ignore, .inline, .clear, .reset:
            return .quiet
        case .sealed, .local:
            return .banner
        }
    }

    static func options(for shown: NoticeLiveShown) -> UNNotificationPresentationOptions {
        var options: UNNotificationPresentationOptions = []
        if shown.banner { options.insert(.banner) }
        if shown.list { options.insert(.list) }
        if shown.sound { options.insert(.sound) }
        return options
    }

    static func content(identifier: String, title: String, body: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = self.noticeCategory
        content.userInfo = [self.tokenKey: identifier]
        content.threadIdentifier = ""
        return content
    }
}
