// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneMobile

nonisolated struct NoticeLivePlan: Equatable, Sendable {
    var effect: NoticeLiveEffect
    var accept: Bool
    var remember: Bool
    var wantsPost: Bool
    var title: String
    var body: String
    var remove: Set<String>

    static let none = Self(
        effect: .ignore, accept: false, remember: false, wantsPost: false, title: "", body: "", remove: []
    )
}

nonisolated struct NoticeLiveShown: Equatable, Sendable {
    var banner: Bool
    var list: Bool
    var sound: Bool
    var add: Bool
    var remove: Set<String>

    static let banner = Self(banner: true, list: true, sound: true, add: false, remove: [])
    static let quiet = Self(banner: false, list: false, sound: false, add: false, remove: [])
}

nonisolated struct NoticeLiveBook: Equatable, Sendable {
    var blob: NoticeLiveBlob
    var knownIDs: Set<String>
    var snapshotIDs: Set<String>
    var ready: Bool
    var links: Bool
    var needsSnapshot: Bool
    var unsupported: Bool

    init(blob: NoticeLiveBlob) {
        self.blob = blob
        self.knownIDs = Set(blob.references.map(\.id))
        self.snapshotIDs = []
        self.ready = false
        self.links = false
        self.needsSnapshot = true
        self.unsupported = false
    }

    var allowsInterrupt: Bool { self.ready && self.links }

    mutating func reset(pairing: UInt64) -> Set<String> {
        let remove = Set(self.blob.references.compactMap { $0.osIdentifier.isEmpty ? nil : $0.osIdentifier })
        self.blob = .empty(pairing: pairing)
        self.knownIDs = []
        self.snapshotIDs = []
        self.needsSnapshot = true
        self.links = false
        return remove
    }

    /// A generation change drops the previous scope. A same-generation reset keeps
    /// references. Neither adopts the changes body's revision: the next collection
    /// snapshot supplies the catch-up cursor.
    mutating func noteReset(pairing: UInt64, generation: String) -> Set<String> {
        if !self.blob.journalGeneration.isEmpty, self.blob.journalGeneration != generation {
            let remove = self.reset(pairing: pairing)
            self.blob.journalGeneration = generation
            self.needsSnapshot = true
            return remove
        }
        self.blob.pairingGeneration = pairing
        self.blob.journalGeneration = generation
        self.needsSnapshot = true
        return []
    }

    /// A sealed id can arrive before the first list names the journal. Keep that id
    /// under the generation the list supplies, in the pairing already held.
    mutating func adoptJournalIfEmpty(_ generation: String) {
        guard self.blob.journalGeneration.isEmpty,
              self.blob.pairingGeneration != 0,
              NoticeLiveID.isNotice(generation)
        else { return }
        let pairing = self.blob.pairingGeneration
        self.blob.journalGeneration = generation
        for index in self.blob.references.indices {
            let reference = self.blob.references[index]
            if reference.journalGeneration.isEmpty, reference.pairingGeneration == pairing {
                self.blob.references[index].journalGeneration = generation
            }
        }
    }

    mutating func withdrawForConsent(_ consent: NoticeLiveConsent) -> Set<String> {
        guard consent.clearsOutstanding else { return [] }
        var remove: Set<String> = []
        for index in self.blob.references.indices {
            let os = self.blob.references[index].osIdentifier
            guard !os.isEmpty else { continue }
            self.blob.references[index].osIdentifier = ""
            remove.insert(os)
        }
        return remove
    }

    mutating func planUpsert(
        change: NoticeLiveChange,
        detail: NoticeLiveDetail,
        phase: NoticeLivePhase,
        consent: NoticeLiveConsent,
        relevant: Bool,
        osItems: [NoticeLiveOSItem],
        allowGap: Bool = true
    ) -> NoticeLivePlan {
        let previous = self.current(change.id)
        let explicit = previous?.wasRead == true && !detail.read
        let hasVerifiedOS = self.hasVerifiedOSItem(id: change.id, osItems: osItems)
        let isClosedOrRead = detail.read || detail.state == .resolved || detail.state == .withdrawn
        let seenOnSnapshot = self.snapshotIDs.contains(change.id)
        let known = self.knownIDs.contains(change.id) || seenOnSnapshot || previous != nil || hasVerifiedOS
        // The server leaves alert false until this wait is parked. On a response with no
        // alert=true items, a brand-new occurrence committed before the wait parked still
        // interrupts once. On a mixed response containing an alert=true item, per-item
        // alert=false is authoritative and stays quiet.
        let gap = allowGap && phase == .parked && self.allowsInterrupt && consent.allowsInterrupt && !known && !change.alert && !explicit
        let alert = change.alert || gap
        var arrival = NoticeDecision.Arrival.catchUp
        if phase == .parked, alert, self.allowsInterrupt, consent.allowsInterrupt, !consent.forcesCatchUp {
            arrival = .live
        }
        // An unrecorded sealed alert delivered while asleep stays up when interruption is
        // merely off, never double-posts on wake, and still clears when read or closed.
        // Rows already present on the connect snapshot stay settled and never re-interrupt.
        let decision = self.decide(
            revision: self.compare(stored: previous?.feedRevision, incoming: change.revision),
            arrival: arrival,
            disposition: self.disposition(detail.state),
            alert: alert,
            read: detail.read,
            explicitUnread: explicit,
            settled: (previous?.settled ?? false) || hasVerifiedOS || seenOnSnapshot,
            outstanding: self.outstanding(previous) || (isClosedOrRead && hasVerifiedOS),
            consent: consent,
            relevant: relevant
        )
        var plan = self.plan(from: decision, previous: previous, id: change.id, osItems: osItems)
        if decision.effect == .local || decision.effect == .inline {
            if detail.title.isEmpty, detail.body.isEmpty {
                plan.effect = .ignore
                plan.remember = false
                plan.wantsPost = false
                plan.remove = []
            }
        }
        plan.title = detail.title
        plan.body = detail.body
        return plan
    }

    mutating func planCancel(
        change: NoticeLiveChange,
        consent: NoticeLiveConsent,
        osItems: [NoticeLiveOSItem]
    ) -> NoticeLivePlan {
        let previous = self.current(change.id)
        let hasVerifiedOS = self.hasVerifiedOSItem(id: change.id, osItems: osItems)
        let decision = self.decide(
            revision: self.compare(stored: previous?.feedRevision, incoming: change.revision),
            arrival: .catchUp,
            disposition: .withdrawn,
            alert: false,
            read: previous?.wasRead ?? false,
            explicitUnread: false,
            settled: (previous?.settled ?? false) || hasVerifiedOS,
            outstanding: self.outstanding(previous) || hasVerifiedOS,
            consent: consent,
            relevant: false
        )
        return self.plan(from: decision, previous: previous, id: change.id, osItems: osItems)
    }

    mutating func commit(change: NoticeLiveChange, detail: NoticeLiveDetail?, plan: NoticeLivePlan, osIdentifier: String?) {
        var ref = self.current(change.id) ?? NoticeLiveReference(
            pairingGeneration: self.blob.pairingGeneration,
            journalGeneration: self.blob.journalGeneration,
            id: change.id,
            feedRevision: 0,
            settled: false,
            wasRead: false,
            osIdentifier: ""
        )
        let wasSettled = ref.settled
        if plan.accept {
            ref.feedRevision = change.revision
        }
        ref.settled = plan.remember ? true : wasSettled
        if let detail {
            ref.wasRead = detail.read
        }
        if plan.effect == .clear {
            ref.osIdentifier = ""
        } else if let osIdentifier {
            ref.osIdentifier = osIdentifier
        }
        ref.pairingGeneration = self.blob.pairingGeneration
        ref.journalGeneration = self.blob.journalGeneration
        self.write(ref)
        self.knownIDs.insert(change.id)
    }

    mutating func withdraw(id: String, osItems: [NoticeLiveOSItem], read: Bool = false) -> Set<String> {
        let previous = self.current(id)
        let remove = self.matches(id: id, previous: previous, osItems: osItems)
        var ref = previous ?? NoticeLiveReference(
            pairingGeneration: self.blob.pairingGeneration,
            journalGeneration: self.blob.journalGeneration,
            id: id,
            feedRevision: self.blob.feedRevision,
            settled: true,
            wasRead: false,
            osIdentifier: ""
        )
        ref.settled = true
        ref.osIdentifier = ""
        if read { ref.wasRead = true }
        self.write(ref)
        self.knownIDs.insert(id)
        return remove
    }

    mutating func advance(to revision: UInt64) {
        if revision >= self.blob.feedRevision {
            self.blob.feedRevision = revision
        }
    }

    mutating func deliverSealed(
        id: String,
        osIdentifier: String,
        consent: NoticeLiveConsent,
        relevant: Bool,
        osItems: [NoticeLiveOSItem]
    ) -> NoticeLiveShown {
        guard NoticeLiveID.isNotice(id) else { return .banner }
        // An authenticated exact path is already an id before the first flagged
        // response. The flag still gates a new live interruption. Pairing 0 is
        // not an identity, so that path stays a legacy banner and is not stored.
        guard self.blob.pairingGeneration != 0 else { return .banner }
        let previous = self.current(id)
        let decision = self.decide(
            revision: .absent,
            arrival: consent.forcesCatchUp ? .catchUp : .sealed,
            disposition: .event,
            alert: false,
            read: previous?.wasRead ?? false,
            explicitUnread: false,
            settled: previous?.settled ?? false,
            outstanding: self.outstanding(previous),
            consent: consent,
            relevant: relevant
        )
        let plan = self.plan(from: decision, previous: previous, id: id, osItems: osItems)
        let change = NoticeLiveChange(id: id, revision: previous?.feedRevision ?? 0, op: .upsert, alert: false)
        var remove = plan.remove
        remove.remove(osIdentifier)
        if decision.effect == .sealed {
            self.commit(change: change, detail: nil, plan: plan, osIdentifier: osIdentifier)
        } else if decision.effect == .clear {
            self.commit(change: change, detail: nil, plan: plan, osIdentifier: nil)
        } else if decision.remember || decision.accept {
            self.commit(change: change, detail: nil, plan: plan, osIdentifier: nil)
        }
        switch decision.effect {
        case .sealed, .local:
            return NoticeLiveShown(banner: true, list: true, sound: true, add: false, remove: remove)
        case .clear:
            return NoticeLiveShown(banner: false, list: false, sound: false, add: false, remove: remove)
        case .ignore, .inline, .reset:
            return NoticeLiveShown(banner: false, list: false, sound: false, add: false, remove: remove)
        }
    }

    private func current(_ id: String) -> NoticeLiveReference? {
        self.blob.reference(id: id, pairing: self.blob.pairingGeneration, journal: self.blob.journalGeneration)
    }

    private func outstanding(_ reference: NoticeLiveReference?) -> Bool {
        guard let reference else { return false }
        return !reference.osIdentifier.isEmpty
    }

    private func hasVerifiedOSItem(id: String, osItems: [NoticeLiveOSItem]) -> Bool {
        osItems.contains { $0.verifiedNoticeID == id && !$0.liveActivity }
    }

    private func compare(stored: UInt64?, incoming: UInt64) -> NoticeDecision.Revision {
        guard let stored else { return .newer }
        if incoming > stored { return .newer }
        if incoming == stored { return .same }
        return .older
    }

    private func disposition(_ state: NoticeLiveState) -> NoticeDecision.Disposition {
        switch state {
        case .event: .event
        case .active: .active
        case .resolved: .resolved
        case .withdrawn: .withdrawn
        }
    }

    private func decide(
        revision: NoticeDecision.Revision,
        arrival: NoticeDecision.Arrival,
        disposition: NoticeDecision.Disposition,
        alert: Bool,
        read: Bool,
        explicitUnread: Bool,
        settled: Bool,
        outstanding: Bool,
        consent: NoticeLiveConsent,
        relevant: Bool
    ) -> NoticeDecision.Result {
        NoticeDecision.decide(NoticeDecision.Fact(
            scopeChanged: false,
            sameScope: true,
            revision: revision,
            arrival: arrival,
            disposition: disposition,
            alert: alert,
            read: read,
            explicitUnread: explicitUnread,
            settled: settled,
            outstanding: outstanding,
            permission: consent.permission,
            preference: consent.preference,
            foreground: relevant
        ))
    }

    private func plan(
        from decision: NoticeDecision.Result,
        previous: NoticeLiveReference?,
        id: String,
        osItems: [NoticeLiveOSItem]
    ) -> NoticeLivePlan {
        let effect = NoticeLiveEffect(decision.effect)
        let remove = effect == .clear || effect == .local || effect == .sealed
            ? self.matches(id: id, previous: previous, osItems: osItems)
            : []
        return NoticeLivePlan(
            effect: effect,
            accept: decision.accept,
            remember: decision.remember,
            wantsPost: effect == .local,
            title: "",
            body: "",
            remove: remove
        )
    }

    private func matches(id: String, previous: NoticeLiveReference?, osItems: [NoticeLiveOSItem]) -> Set<String> {
        var remove: Set<String> = []
        if let os = previous?.osIdentifier, !os.isEmpty {
            remove.insert(os)
        }
        for item in osItems where item.verifiedNoticeID == id && !item.liveActivity {
            remove.insert(item.identifier)
        }
        return remove
    }

    private mutating func write(_ reference: NoticeLiveReference) {
        self.blob.references.removeAll {
            $0.id == reference.id
                && $0.pairingGeneration == reference.pairingGeneration
                && $0.journalGeneration == reference.journalGeneration
        }
        self.blob.references.append(reference)
    }
}

nonisolated extension NoticeLiveEffect {
    init(_ effect: NoticeDecision.Effect) {
        switch effect {
        case .ignore: self = .ignore
        case .reset: self = .reset
        case .clear: self = .clear
        case .inline: self = .inline
        case .local: self = .local
        case .sealed: self = .sealed
        }
    }
}
