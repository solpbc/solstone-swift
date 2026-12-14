// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Observation

@MainActor
@Observable
final class PendingNotificationRouteState {
    var route: NotificationRoute?
    private(set) var noticeRevision = 0
    /// Increments on every accepted tap, including a second tap of the same notification.
    /// A probe or a scene wake does not.
    private(set) var presentSerial = 0
    private(set) var notice: PendingNotice?
    /// Shown when a tap arrives with no journal to open. Not a stored path.
    private(set) var surfaceLimitation: Limitation?
    @ObservationIgnored let publishedHost: PublishedNoticeHost
    @ObservationIgnored let selectionStore: NoticeSelectionStore?
    @ObservationIgnored private var bids: [String: SceneBid] = [:]
    @ObservationIgnored private var publishedSceneID: String?
    private(set) var probeEpoch = 0

    init(
        publishedHost: PublishedNoticeHost = PublishedNoticeHost(),
        selectionStore: NoticeSelectionStore? = nil
    ) {
        self.publishedHost = publishedHost
        self.selectionStore = selectionStore
    }

    func accept(
        _ intake: NoticeIntake,
        pairingGeneration: UInt64,
        paired: Bool,
        protectedAvailable: Bool = true,
        pairingFingerprint: String? = nil,
        intent: String? = nil,
        read: (String) -> SealRead = NoticeRecovery.readProductionSeal
    ) {
        let gate = NoticeRecovery.classifyPairing(
            snapshotPaired: paired,
            generation: pairingGeneration,
            fingerprint: pairingFingerprint,
            protectedAvailable: protectedAvailable
        )
        switch gate {
        case .unpaired:
            self.notice = nil
            self.surfaceLimitation = .unpaired
            self.persistSelection()
            self.presentSerial &+= 1
            self.bump()
        case .protectedUnavailable:
            guard let intent = intent ?? NoticeRecovery.makeIntent() else { return }
            var next = NoticeRecovery.accept(
                current: self.notice,
                fingerprint: intake.fingerprint,
                open: intake.open,
                heldEnvelope: intake.heldEnvelope,
                intent: intent,
                pairingGeneration: 0
            )
            next.pairingBound = false
            next.pairingFingerprint = nil
            if let title = intake.displayTitle { next.displayTitle = title }
            self.notice = next
            self.surfaceLimitation = nil
            self.persistSelection()
            self.presentSerial &+= 1
            self.bump()
        case .paired(let generation, let fingerprint):
            guard let intent = intent ?? NoticeRecovery.makeIntent() else { return }
            var next = NoticeRecovery.accept(
                current: self.notice,
                fingerprint: intake.fingerprint,
                open: intake.open,
                heldEnvelope: intake.heldEnvelope,
                intent: intent,
                pairingGeneration: generation
            )
            next.pairingBound = true
            next.pairingFingerprint = fingerprint.isEmpty ? nil : fingerprint
            if let title = intake.displayTitle { next.displayTitle = title }
            self.notice = next
            self.surfaceLimitation = nil
            self.persistSelection()
            self.presentSerial &+= 1
            self.bump()
            if next.open == nil, next.heldEnvelope != nil {
                self.retryHeldSeal(read: read)
            }
        }
    }

    /// Live delivery calls this when a stored local identifier resolves.
    /// `fingerprint` is the current pairing fingerprint. The intake carries the tap
    /// identity and `open: .notice(id:)`. No payload is read here.
    func accept(
        _ intake: NoticeIntake,
        pairingGeneration: UInt64,
        fingerprint: String
    ) {
        self.accept(
            intake,
            pairingGeneration: pairingGeneration,
            paired: true,
            pairingFingerprint: fingerprint
        )
    }

    func notePairing(generation: UInt64, paired: Bool) {
        if paired, self.surfaceLimitation == .unpaired {
            self.surfaceLimitation = nil
            self.bump()
        }
        let next = NoticeRecovery.notePairing(self.notice, generation: generation, paired: paired)
        guard next != self.notice else { return }
        self.notice = next
        if !paired { self.surfaceLimitation = nil }
        self.persistSelection()
        self.bump()
    }

    /// Called once protected data can be read. Binds a held tap, drops a confirmed unpair,
    /// and otherwise restores the last verified notice for this pairing.
    func resolveUnlock(
        gate: PairingGate,
        read: (String) -> SealRead = NoticeRecovery.readProductionSeal
    ) {
        switch gate {
        case .protectedUnavailable:
            return
        case .unpaired:
            guard self.notice != nil else {
                self.persistSelection()
                return
            }
            self.notice = nil
            self.surfaceLimitation = .unpaired
            self.persistSelection()
            self.presentSerial &+= 1
            self.bump()
        case .paired(let generation, let fingerprint):
            if var notice = self.notice {
                let pairingChanged = !fingerprint.isEmpty
                    && notice.pairingFingerprint.map { !$0.isEmpty && $0 != fingerprint } == true
                if notice.pairingBound && (notice.pairingGeneration != generation || pairingChanged) {
                    self.notice = nil
                    self.persistSelection()
                    self.bump()
                    return
                }
                let before = self.notice
                notice.pairingBound = true
                notice.pairingGeneration = generation
                notice.pairingFingerprint = fingerprint.isEmpty ? notice.pairingFingerprint : fingerprint
                self.notice = notice
                self.retryHeldSeal(read: read)
                if self.notice != before {
                    self.persistSelection()
                    self.bump()
                }
                return
            }
            self.restoreStored(pairing: fingerprint, generation: generation)
        }
    }

    func retryHeldSeal(read: (String) -> SealRead = NoticeRecovery.readProductionSeal) {
        guard let notice = self.notice, let envelope = notice.heldEnvelope, notice.open == nil else { return }
        let next = NoticeRecovery.unsealHeld(notice, read: read(envelope))
        guard next != notice else { return }
        self.notice = next
        self.persistSelection()
        self.bump()
    }

    /// Ask the probe to run again. Clears the chosen page so a failed open can be retried.
    func retryOpen() {
        guard var notice = self.notice, notice.open != nil else { return }
        notice.destination = nil
        notice.shownLimitation = nil
        notice.pageFailed = false
        self.notice = notice
        self.surfaceLimitation = nil
        self.probeEpoch &+= 1
        self.bump()
    }

    /// Probe a held tap again when the journal may have become usable.
    /// Keeps the limitation already shown, so a dismissed explanation stays dismissed
    /// until the result changes.
    func recheckHeldOpen() {
        guard var notice = self.notice, notice.open != nil else { return }
        let waiting = notice.destination == nil
            || notice.shownLimitation == .offline
            || notice.shownLimitation == .locked
            || notice.shownLimitation == .denied
        guard waiting else { return }
        if notice.destination != nil {
            notice.destination = nil
            self.notice = notice
        }
        self.probeEpoch &+= 1
        self.bump()
    }

    func noteProbe(intent: String, list: ProbeClass, ready: ProbeClass) {
        guard var notice = self.notice, notice.intent == intent, let open = notice.open else { return }
        let destination = NoticeRecovery.decide(open: open, list: list, ready: ready)
        switch destination {
        case .url(_, let limitation):
            notice.destination = destination
            notice.shownLimitation = limitation
            self.notice = notice
            self.bump()
        case .withheld(let limitation):
            notice.destination = destination
            notice.shownLimitation = limitation
            self.notice = notice
            self.bump()
        case .today:
            self.notice = nil
            self.surfaceLimitation = nil
            self.persistSelection()
            self.route = .today
            self.bump()
        }
    }

    func storeSettingsOpen(pairingGeneration: UInt64, intent: String? = nil) {
        guard let intent = intent ?? NoticeRecovery.makeIntent() else { return }
        self.notice = PendingNotice(
            intent: intent,
            fingerprint: "settings.\(intent)",
            open: .historyList,
            heldEnvelope: nil,
            destination: .url(NoticeRecovery.historyPath, limitation: nil),
            shownLimitation: nil,
            pageFailed: false,
            pairingGeneration: pairingGeneration,
            pairingBound: true,
            pairingFingerprint: nil
        )
        self.persistSelection()
        self.surfaceLimitation = nil
        self.bump()
    }

    /// A failed load of the chosen notice page. A hold that is still waiting for a probe
    /// is left alone, so a journal error during reconnect does not cancel that probe.
    @discardableResult
    func notePageFailed() -> Bool {
        guard var notice = self.notice, case .url = notice.destination else { return false }
        notice.pageFailed = true
        notice.shownLimitation = .pageFailed
        self.notice = notice
        self.bump()
        return true
    }

    /// The chosen page finished. A list or legacy open retires here, because that page
    /// will never report an item selection. A notice id stays until the selection matches.
    /// A failure flag left set would open that page again.
    @discardableResult
    func notePageLoaded() -> Bool {
        guard var notice = self.notice, case .url(_, let limitation) = notice.destination else {
            return false
        }
        if NoticeRecovery.retiresOnNavigation(notice.open) {
            self.notice = nil
            if limitation == .missingPath {
                self.surfaceLimitation = limitation
            }
            self.persistSelection()
            self.bump()
            return true
        }
        guard notice.pageFailed else { return false }
        notice.pageFailed = false
        notice.shownLimitation = limitation
        self.notice = notice
        self.bump()
        return true
    }

    func reportShell(id: String, active: Bool, key: Bool) {
        guard !id.isEmpty else { return }
        var bid = self.bids[id] ?? SceneBid(id: id, active: false, covered: false, key: false)
        let previous = bid
        bid.active = active
        bid.key = key
        guard bid != previous else { return }
        self.bids[id] = bid
        self.invalidatePublishedIfClaimChanged()
        self.bump()
    }

    func reportCovered(id: String, covered: Bool) {
        guard !id.isEmpty else { return }
        var bid = self.bids[id] ?? SceneBid(id: id, active: false, covered: false, key: false)
        guard bid.covered != covered else { return }
        bid.covered = covered
        self.bids[id] = bid
        self.invalidatePublishedIfClaimChanged()
        self.bump()
    }

    func dropScene(id: String) {
        guard !id.isEmpty, self.bids.removeValue(forKey: id) != nil else { return }
        self.invalidatePublishedIfClaimChanged()
        self.bump()
    }

    func claimingSceneID() -> String? {
        NoticeRecovery.claimingScene(Array(self.bids.values))
    }

    func notePublished(_ state: HostState, from sceneID: String) {
        let claimant = self.claimingSceneID()
        if state.visible {
            guard sceneID == claimant else { return }
            self.publishedSceneID = sceneID
        } else if let claimant, sceneID != claimant, sceneID != self.publishedSceneID {
            return
        } else if self.publishedSceneID == sceneID {
            self.publishedSceneID = nil
        }
        self.publishedHost.write(state)
    }

    private func invalidatePublishedIfClaimChanged() {
        guard let published = self.publishedSceneID else { return }
        if self.claimingSceneID() != published {
            self.publishedSceneID = nil
            self.publishedHost.write(.idle)
        }
    }

    @discardableResult
    func consume(_ selection: NoticeSelection, sceneID: String, covered: Bool) -> Bool {
        guard let notice = self.notice else { return false }
        let claimant = self.claimingSceneID() == sceneID
        guard NoticeRecovery.selectionMatches(
            pending: notice,
            selection: selection,
            claimant: claimant,
            covered: covered
        ) else { return false }
        self.notice = nil
        self.persistSelection()
        self.bump()
        return true
    }

    private func persistSelection() {
        guard let store = self.selectionStore else { return }
        if let record = NoticeRecovery.persistable(self.notice) {
            try? store.save(record)
            return
        }
        // A locked or still-sealed tap is memory only. Do not erase the last verified id
        // until this tap is verified, or the notice is cleared or superseded.
        if let notice = self.notice, notice.open == nil || !notice.pairingBound { return }
        try? store.delete()
    }

    private func restoreStored(pairing: String, generation: UInt64) {
        guard self.notice == nil, let store = self.selectionStore else { return }
        let stored: StoredNoticeSelection?
        do {
            stored = try store.load()
        } catch {
            return
        }
        guard let restored = NoticeRecovery.restore(stored, pairing: pairing, generation: generation) else {
            if stored != nil { try? store.delete() }
            return
        }
        self.notice = restored
        self.surfaceLimitation = nil
        self.bump()
    }

    func clearSurfaceLimitation() {
        guard self.surfaceLimitation != nil else { return }
        self.surfaceLimitation = nil
        self.bump()
    }

    private func bump() {
        self.noticeRevision &+= 1
    }
}
