// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum ObserverStatusPresentation: Equatable, Sendable {
    case unavailable
    case notPaired
    case needsAttention
    case waiting(count: Int, minimum: Bool = false)
    case awaitingMarkConfirmation(count: Int, minimum: Bool = false)
    case waitingToSync
    /// Nothing is on its way, and nothing says that all is synced: this device keeps something, or the journal
    /// hasn't taken anything in from it yet.
    case connected
    case caughtUp

    var label: String {
        switch self {
        case .unavailable:
            SourceVocabulary.screencastUnavailableSubtext
        case .notPaired:
            SourceVocabulary.notPaired
        case .needsAttention:
            SourceVocabulary.needsAttention
        case .waiting:
            SourceVocabulary.waitingToSync
        case .awaitingMarkConfirmation:
            SourceVocabulary.confirmTheMarkAction
        case .waitingToSync:
            SourceVocabulary.waitingToSync
        case .connected:
            SourceVocabulary.connectedLabel
        case .caughtUp:
            SourceVocabulary.syncedHeadline
        }
    }

    var symbol: String {
        switch self {
        case .unavailable:
            "questionmark.circle"
        case .notPaired:
            "questionmark.circle"
        case .needsAttention:
            "exclamationmark.triangle"
        case .waiting:
            "arrow.triangle.2.circlepath"
        case .awaitingMarkConfirmation:
            "hand.raised"
        case .waitingToSync:
            "arrow.triangle.2.circlepath"
        case .connected:
            "link.circle"
        case .caughtUp:
            "checkmark.circle"
        }
    }

    var isMinimum: Bool {
        switch self {
        case .waiting(_, let minimum), .awaitingMarkConfirmation(_, let minimum): minimum
        default: false
        }
    }

    var countText: String? {
        self.count.map { self.isMinimum ? "\($0)+" : String($0) }
    }

    var spokenCount: String? {
        guard let count else { return nil }
        return self.isMinimum ? AppStrings.ios_home_waitingtosyncatleast(count) : String(count)
    }

    var count: Int? {
        switch self {
        case let .waiting(count, _):
            count
        case let .awaitingMarkConfirmation(count, _):
            count > 0 ? count : nil
        case .unavailable, .notPaired, .needsAttention, .waitingToSync, .connected, .caughtUp:
            nil
        }
    }
}

nonisolated enum ObserverStatusPresentations {
    private static func withoutBacklog(_ snapshot: AppGroupMirror.Snapshot) -> ObserverStatusPresentation {
        if snapshot.hasPendingFolderFiles { return .waitingToSync }
        return snapshot.canSayCaughtUp ? .caughtUp : .connected
    }

    static func small(snapshot: AppGroupMirror.Snapshot?, sourceKind: SourceKind?) -> ObserverStatusPresentation {
        guard let snapshot, let sourceKind, sourceKind != .watch else {
            return .unavailable
        }

        guard snapshot.pairing.isPaired else {
            return snapshot.pairing.pendingKeyedMark == true ? .awaitingMarkConfirmation(count: 0) : .notPaired
        }

        guard snapshot.sourceStates[sourceKind] != nil || snapshot.countedAt != nil else { return .unavailable }
        if snapshot.sourceStates[sourceKind] == .needsAttention {
            return .needsAttention
        }

        return Self.backlog(snapshot)
    }

    static func medium(snapshot: AppGroupMirror.Snapshot?) -> ObserverStatusPresentation {
        guard let snapshot else {
            return .unavailable
        }

        guard snapshot.pairing.isPaired else {
            return snapshot.pairing.pendingKeyedMark == true ? .awaitingMarkConfirmation(count: 0) : .notPaired
        }

        if snapshot.sourceStates.values.contains(.needsAttention) {
            return .needsAttention
        }

        return Self.backlog(snapshot)
    }

    static func circular(snapshot: AppGroupMirror.Snapshot?) -> ObserverStatusPresentation {
        Self.medium(snapshot: snapshot)
    }

    private static func backlog(_ snapshot: AppGroupMirror.Snapshot) -> ObserverStatusPresentation {
        let minimum = !snapshot.backlogKnown
        if minimum && (!snapshot.backlogMinimum || snapshot.backlogCount <= 0) { return .unavailable }
        if snapshot.awaitingMarkConfirmation {
            return .awaitingMarkConfirmation(count: snapshot.backlogCount, minimum: minimum)
        }
        if snapshot.backlogCount > 0 {
            return .waiting(count: snapshot.backlogCount, minimum: minimum)
        }
        return Self.withoutBacklog(snapshot)
    }
}
