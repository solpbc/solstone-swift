// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Observation

/// Where a resolved local notice opens. The tap handler's recovery types own this
/// shape when that file is the one that lands.
nonisolated enum NoticeOpen: Equatable, Sendable {
    case notice(id: String)
    case legacy(path: String)
    case historyList
    case missing
}

nonisolated struct NoticeIntake: Equatable, Sendable {
    var fingerprint: String
    var open: NoticeOpen?
    var heldEnvelope: String?
    var displayTitle: String? = nil
}

struct ResolvedLiveNotice: Equatable {
    var id: String
    var pairingGeneration: UInt64
    var fingerprint: String
}

@MainActor
@Observable
final class PendingNotificationRouteState {
    var route: NotificationRoute?
    private(set) var resolvedLiveNotice: ResolvedLiveNotice?

    /// A stored local identifier resolved. `fingerprint` is the current pairing
    /// fingerprint. The intake's open value is the notice id. This does not assign
    /// a route.
    func accept(
        _ intake: NoticeIntake,
        pairingGeneration: UInt64,
        fingerprint: String
    ) {
        guard pairingGeneration != 0, !fingerprint.isEmpty, case .notice(let id) = intake.open,
              NoticeLiveID.isNotice(id)
        else { return }
        self.resolvedLiveNotice = ResolvedLiveNotice(
            id: id,
            pairingGeneration: pairingGeneration,
            fingerprint: fingerprint
        )
    }
}
