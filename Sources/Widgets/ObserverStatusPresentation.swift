// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum ObserverStatusPresentation: Equatable, Sendable {
    case unavailable
    case notPaired
    case needsAttention
    case waiting(count: Int)
    case awaitingMarkConfirmation(count: Int)
    case waitingToSync
    /// Nothing is on its way, and this device keeps something. Nothing says that all is synced.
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

    var count: Int? {
        switch self {
        case let .waiting(count):
            count
        case let .awaitingMarkConfirmation(count):
            count > 0 ? count : nil
        case .unavailable, .notPaired, .needsAttention, .waitingToSync, .connected, .caughtUp:
            nil
        }
    }
}

nonisolated enum ObserverStatusPresentations {
    private static func withoutBacklog(_ snapshot: AppGroupMirror.Snapshot) -> ObserverStatusPresentation {
        if snapshot.hasPendingFolderFiles { return .waitingToSync }
        return snapshot.keepsGlow ? .connected : .caughtUp
    }

    static func small(snapshot: AppGroupMirror.Snapshot?, sourceKind: SourceKind?) -> ObserverStatusPresentation {
        guard let snapshot,
              let sourceKind,
              snapshot.sourceStates[sourceKind] != nil
        else {
            return .unavailable
        }

        guard sourceKind != .watch else {
            return .unavailable
        }

        guard snapshot.pairing.isPaired else {
            return snapshot.pairing.pendingKeyedMark == true ? .awaitingMarkConfirmation(count: 0) : .notPaired
        }

        if snapshot.sourceStates[sourceKind] == .needsAttention {
            return .needsAttention
        }

        if !snapshot.backlogKnown { return .unavailable }

        if snapshot.awaitingMarkConfirmation {
            return .awaitingMarkConfirmation(count: snapshot.backlogCount)
        }

        if snapshot.backlogCount > 0 {
            return .waiting(count: snapshot.backlogCount)
        }

        return Self.withoutBacklog(snapshot)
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

        if !snapshot.backlogKnown { return .unavailable }

        if snapshot.awaitingMarkConfirmation {
            return .awaitingMarkConfirmation(count: snapshot.backlogCount)
        }

        if snapshot.backlogCount > 0 {
            return .waiting(count: snapshot.backlogCount)
        }

        return Self.withoutBacklog(snapshot)
    }

    static func circular(snapshot: AppGroupMirror.Snapshot?) -> ObserverStatusPresentation {
        guard let snapshot else {
            return .unavailable
        }

        guard snapshot.pairing.isPaired else {
            return snapshot.pairing.pendingKeyedMark == true ? .awaitingMarkConfirmation(count: 0) : .notPaired
        }

        if snapshot.sourceStates.values.contains(.needsAttention) {
            return .needsAttention
        }

        if !snapshot.backlogKnown { return .unavailable }

        if snapshot.awaitingMarkConfirmation {
            return .awaitingMarkConfirmation(count: snapshot.backlogCount)
        }

        if snapshot.backlogCount > 0 {
            return .waiting(count: snapshot.backlogCount)
        }

        return Self.withoutBacklog(snapshot)
    }
}
