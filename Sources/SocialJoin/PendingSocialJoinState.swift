// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation

/// Holds a pending shared-space join separately from `PendingJournalOpenState`, so
/// opening an ordinary `/app/open/...` link never overwrites or clears a held invite.
@MainActor
@Observable
final class PendingSocialJoinState {
    struct OpenRequest: Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let id: UUID
        let spaceRef: String
        /// True when re-queued after the owner tapped pair or confirm-mark from inside
        /// an explicit join flow, so cancelling that sheet does not re-open the journal pane.
        let requiresConfirmedJournal: Bool

        init(id: UUID = UUID(), spaceRef: String, requiresConfirmedJournal: Bool = false) {
            self.id = id
            self.spaceRef = spaceRef
            self.requiresConfirmedJournal = requiresConfirmedJournal
        }

        var description: String {
            "PendingSocialJoinState.OpenRequest(id: \(self.id.uuidString), spaceRef: <redacted>)"
        }

        var debugDescription: String { self.description }
    }

    @ObservationIgnored let store: any HeldSocialJoinPersisting
    @ObservationIgnored let probeStatus: @Sendable (Int) async -> SocialJoinCapabilityStatus

    /// Pending explicit `solstone://social/join` open waiting for the shell to present.
    var pendingOpen: OpenRequest?
    @ObservationIgnored weak var routes: PendingNotificationRouteState?
    /// Tracks whether a valid held invite is currently persisted on disk.
    private(set) var hasHeldInvite: Bool

    init(
        store: any HeldSocialJoinPersisting = HeldSocialJoinStore(),
        probeStatus: @escaping @Sendable (Int) async -> SocialJoinCapabilityStatus = { port in
            await AuthenticatedHomeClient().fetchSocialStatus(localPort: port)
        }
    ) {
        self.store = store
        self.probeStatus = probeStatus
        self.hasHeldInvite = store.load() != nil
    }

    @discardableResult
    func enqueueJoin(spaceRef: String) -> Bool {
        guard SocialJoinLink.isValidSpaceRef(spaceRef),
              self.store.save(spaceRef)
        else {
            return false
        }
        self.hasHeldInvite = true
        routes?.supersede()
        self.pendingOpen = OpenRequest(spaceRef: spaceRef, requiresConfirmedJournal: false)
        return true
    }

    func requeueAfterAuth(spaceRef: String) {
        guard SocialJoinLink.isValidSpaceRef(spaceRef) else { return }
        self.hasHeldInvite = self.store.load() != nil
        routes?.supersede()
        self.pendingOpen = OpenRequest(spaceRef: spaceRef, requiresConfirmedJournal: true)
    }

    func loadHeldSpaceRef() -> String? {
        let ref = self.store.load()?.spaceRef
        self.hasHeldInvite = ref != nil
        return ref
    }

    @discardableResult
    func clearIfMatching(_ spaceRef: String) -> Bool {
        let cleared = self.store.clearIfMatching(spaceRef)
        self.hasHeldInvite = self.store.load() != nil
        return cleared
    }

    func consume(
        pairingPresented: Bool,
        isPaired: Bool,
        journalSendConfirmed: Bool
    ) -> OpenRequest? {
        guard !pairingPresented, let request = self.pendingOpen else { return nil }
        self.pendingOpen = nil
        if request.requiresConfirmedJournal {
            guard isPaired && journalSendConfirmed else {
                return nil
            }
            guard self.loadHeldSpaceRef() == request.spaceRef else {
                return nil
            }
            return request
        }
        return request
    }
}
