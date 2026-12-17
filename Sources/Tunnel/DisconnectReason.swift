// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

/// The part of the app that ended a connection, or an attempt at one, on purpose. Every caller
/// names itself: there is no catch-all case, so a new caller has to add one. The raw values are
/// stored and exported, so they stay as they are.
nonisolated enum DisconnectReason: String, CaseIterable, Sendable {
    case finishSyncingExit
    case exportDownloadExit
    case ageGate
    case backgroundDrain
    case calendarRefresh
    case pairingChanged
    case pairingInvalidated
    case rerace
}
