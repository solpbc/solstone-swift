// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Observation

@MainActor
@Observable
final class PendingNotificationRouteState {
    // Serialize taps at intake. SwiftUI can observe several changes in one
    // update, and an older notice may finish resolving after a newer link.
    @ObservationIgnored private weak var journal: PendingJournalOpenState?
    @ObservationIgnored private weak var social: PendingSocialJoinState?
    @ObservationIgnored private weak var glow: PendingGlowOpenState?
    @ObservationIgnored private var cancelLiveTap: (() -> Void)?
    private(set) var revision = 0

    func coordinate(journal: PendingJournalOpenState, social: PendingSocialJoinState,
                    glow: PendingGlowOpenState, cancelLiveTap: @escaping () -> Void) {
        self.journal = journal
        self.social = social
        self.glow = glow
        self.cancelLiveTap = cancelLiveTap
        journal.routes = self
        social.routes = self
        glow.routes = self
    }

    var waitingForGlow: Bool {
        glow?.isCoverPresented == true || glow?.request != nil
    }

    func acceptLiveTap(identifier: String, runtime: NoticeLiveRuntime) {
        // A readable local tap delivers synchronously here. Leave its predecessor
        // available for repeat detection, but retire it if this tap has to wait.
        self.supersede(replacingNotice: true)
        let priorSerial = self.presentSerial
        _ = runtime.retainColdTap(identifier: identifier, userInfo: [:])
        if self.presentSerial == priorSerial { self.retireNotice() }
    }

    func supersede(replacingNotice: Bool = false) {
        revision &+= 1
        journal?.clear()
        social?.pendingOpen = nil
        cancelLiveTap?()
        route = nil
        // Another notice needs the previous tap identity to recognize a repeat.
        if !replacingNotice { self.retireNotice() }
    }

    private func retireNotice() {
        let hadNotice = notice != nil || surfaceLimitation != nil
        notice = nil
        surfaceLimitation = nil
        clearPersistedSelection()
        if hadNotice { bump() }
    }

    var route: NotificationRoute?
    private(set) var noticeRevision = 0
    /// Increments on every accepted tap, including a second tap of the same notification.
    /// A probe or a scene wake does not.
    private(set) var presentSerial = 0
    private(set) var notice: PendingNotice?
    /// Shown when a tap arrives with no journal to open. Not a stored path.
    private(set) var surfaceLimitation: Limitation?
    @ObservationIgnored let selectionStore: NoticeSelectionStore?
    @ObservationIgnored private var bids: [String: SceneBid] = [:]
    /// Set when a local route or recovery dismiss tried to delete `selectionStore` while locked.
    @ObservationIgnored private var pendingSelectionClear = false
    private(set) var probeEpoch = 0

    init(selectionStore: NoticeSelectionStore? = nil) {
        self.selectionStore = selectionStore
    }

    /// Accepts an explicit local notification route (`.sources`, `.today`, `.observerActivityRearm`)
    /// and clears any restored/stale pending journal notice so it cannot hijack the local tap.
    func acceptLocalRoute(_ route: NotificationRoute) {
        if case .journal = route {
            self.route = route
            return
        }
        self.supersede()
        self.route = route
    }

    /// Retires a dismissed recovery sheet (Back / swipe-down) and deletes its persisted selection
    /// so it does not re-pop on future launches.
    func dismissRecovery() {
        var changed = false
        if self.surfaceLimitation != nil {
            self.clearSurfaceLimitation()
        }
        if self.notice?.shownLimitation != nil {
            self.notice = nil
            self.clearPersistedSelection()
            changed = true
        }
        if changed {
            self.bump()
        }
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
        self.supersede(replacingNotice: true)
        self.pendingSelectionClear = false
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
    /// flushes any deferred selection clear from a locked tap, and otherwise restores the last
    /// verified notice for this pairing unless an explicit local route is already pending.
    func resolveUnlock(
        gate: PairingGate,
        read: (String) -> SealRead = NoticeRecovery.readProductionSeal
    ) {
        switch gate {
        case .protectedUnavailable:
            return
        case .unpaired:
            self.flushPendingSelectionClear()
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
            if self.pendingSelectionClear {
                self.flushPendingSelectionClear()
                if self.notice == nil { return }
            }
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
            guard self.route == nil else { return }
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
            if limitation == .notYet || limitation == .denied {
                self.persistSelection()
            }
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
        self.supersede(replacingNotice: true)
        self.pendingSelectionClear = false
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
        self.bump()
    }

    func reportCovered(id: String, covered: Bool) {
        guard !id.isEmpty else { return }
        var bid = self.bids[id] ?? SceneBid(id: id, active: false, covered: false, key: false)
        guard bid.covered != covered else { return }
        bid.covered = covered
        self.bids[id] = bid
        self.bump()
    }

    func dropScene(id: String) {
        guard !id.isEmpty, self.bids.removeValue(forKey: id) != nil else { return }
        self.bump()
    }

    func claimingSceneID() -> String? {
        NoticeRecovery.claimingScene(Array(self.bids.values))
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

    private func clearPersistedSelection() {
        guard let store = self.selectionStore else { return }
        do {
            try store.delete()
            self.pendingSelectionClear = false
        } catch NoticeSelectionStoreError.interactionNotAllowed {
            self.pendingSelectionClear = true
        } catch {
            // Preserve the flag on transient error so unlock still tries to clear.
            self.pendingSelectionClear = true
        }
    }

    private func flushPendingSelectionClear() {
        guard self.pendingSelectionClear, let store = self.selectionStore else { return }
        if (try? store.delete()) != nil {
            self.pendingSelectionClear = false
        }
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
        self.clearPersistedSelection()
    }

    private func restoreStored(pairing: String, generation: UInt64) {
        guard self.notice == nil, self.route == nil, let store = self.selectionStore else { return }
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
