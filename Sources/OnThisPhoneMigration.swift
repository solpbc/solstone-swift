// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated struct OnThisPhoneMigration: Equatable, Sendable {
    let onThisPhone: Int // savedOnThisPhone + sending — the honest backlog
    let needsAttention: Int // stays 0 in prod; feeds L4
    let failedRepresented: Int // items with retryAvailable == true — reconciliation input

    init(
        onThisPhone: Int,
        needsAttention: Int,
        failedRepresented: Int = 0
    ) {
        self.onThisPhone = onThisPhone
        self.needsAttention = needsAttention
        self.failedRepresented = failedRepresented
    }

    var backlog: Int { self.onThisPhone }
    var total: Int { self.onThisPhone + self.needsAttention }
    var isEmpty: Bool { self.total == 0 }
}

nonisolated func onThisPhoneMigration(
    snapshot: OnThisPhoneAggregateSnapshot
) -> OnThisPhoneMigration {
    var onThisPhone = 0
    var needsAttention = 0
    var failedRepresented = 0

    for item in snapshot.items {
        if item.retryAvailable {
            failedRepresented += 1
        }

        switch item.sendState {
        case .inYourJournal:
            break
        // A review is waiting on the owner, so the page must not say it is all caught up.
        case .needsAttention, .readyToReview, .reviewExpired:
            needsAttention += 1
        case .savedOnThisPhone:
            onThisPhone += 1
        case .sending:
            onThisPhone += 1
        }
    }

    return OnThisPhoneMigration(
        onThisPhone: onThisPhone,
        needsAttention: needsAttention,
        failedRepresented: failedRepresented
    )
}
