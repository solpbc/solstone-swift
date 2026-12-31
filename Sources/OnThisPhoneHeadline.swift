// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated struct OnThisPhoneHeadline: Equatable, Sendable {
    let onThisPhone: Int
    let needsAttention: Int
    let role: Role

    enum Role: Equatable, Sendable {
        case syncing
        case waiting
        case upToDate
        case offline
        case needsAttentionOnly
        case none
        case awaitingMarkConfirmation
    }
}

nonisolated func onThisPhoneHeadline(
    migration: OnThisPhoneMigration,
    isPaired: Bool,
    isConnected: Bool,
    awaitingMarkConfirmation: Bool,
    isStalled: Bool,
    connectionStatus: ConnectionSyncStatus
) -> OnThisPhoneHeadline {
    let role: OnThisPhoneHeadline.Role

    if !isPaired {
        role = migration.needsAttention > 0 ? .needsAttentionOnly : .none
    } else if migration.onThisPhone > 0 {
        if MarkConfirmationDisplay.showsAwaitingWords(
            awaitingMarkConfirmation: awaitingMarkConfirmation,
            status: connectionStatus,
            isStalled: isStalled
        ) {
            role = .awaitingMarkConfirmation
        } else if !isConnected || isStalled {
            role = .offline
        } else {
            role = connectionStatus == .connectedTransferring ? .syncing : .waiting
        }
    } else if migration.needsAttention == 0 {
        role = .upToDate
    } else {
        role = .needsAttentionOnly
    }

    return OnThisPhoneHeadline(
        onThisPhone: migration.onThisPhone,
        needsAttention: migration.needsAttention,
        role: role
    )
}
