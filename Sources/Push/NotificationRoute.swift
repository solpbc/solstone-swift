// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum NotificationRoute: Sendable, Equatable {
    case today
    case sources
    case observerActivityRearm(cardID: String)
    case screencast
    case journal(path: String)

    var logLabel: String {
        switch self {
        case .today:
            "today"
        case .sources:
            "sources"
        case .observerActivityRearm:
            "observerActivityRearm"
        case .screencast:
            "screencast"
        case .journal:
            "journal"
        }
    }
}
