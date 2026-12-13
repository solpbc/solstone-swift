// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Observation

@MainActor
@Observable
final class PendingNotificationRouteState {
    var route: NotificationRoute?
    private(set) var noticeRevision = 0
    private(set) var notice: PendingNotice?
    /// Shown when a tap arrives with no journal to open. Not a stored path.
    private(set) var surfaceLimitation: Limitation?
    @ObservationIgnored let publishedHost: PublishedNoticeHost
    @ObservationIgnored private var bids: [String: SceneBid] = [:]

    init(publishedHost: PublishedNoticeHost = PublishedNoticeHost()) {
        self.publishedHost = publishedHost
    }

    func accept(
        _ intake: NoticeIntake,
        pairingGeneration: UInt64,
        paired: Bool,
        intent: String? = nil,
        read: (String) -> SealRead = NoticeRecovery.readProductionSeal
    ) {
        guard paired else {
            self.surfaceLimitation = .offline
            self.bump()
            return
        }
        guard let intent = intent ?? NoticeRecovery.makeIntent() else { return }
        let next = NoticeRecovery.accept(
            current: self.notice,
            fingerprint: intake.fingerprint,
            open: intake.open,
            heldEnvelope: intake.heldEnvelope,
            intent: intent,
            pairingGeneration: pairingGeneration
        )
        self.notice = next
        self.surfaceLimitation = nil
        self.bump()
        if next.open == nil, next.heldEnvelope != nil {
            self.retryHeldSeal(read: read)
        }
    }

    func notePairing(generation: UInt64, paired: Bool) {
        let next = NoticeRecovery.notePairing(self.notice, generation: generation, paired: paired)
        guard next != self.notice else { return }
        self.notice = next
        if !paired { self.surfaceLimitation = nil }
        self.bump()
    }

    func retryHeldSeal(read: (String) -> SealRead = NoticeRecovery.readProductionSeal) {
        guard let notice = self.notice, let envelope = notice.heldEnvelope, notice.open == nil else { return }
        let next = NoticeRecovery.unsealHeld(notice, read: read(envelope))
        guard next != notice else { return }
        self.notice = next
        self.bump()
    }

    func noteProbe(intent: String, list: ProbeClass, ready: ProbeClass) {
        guard var notice = self.notice, notice.intent == intent, let open = notice.open else { return }
        let destination = NoticeRecovery.decide(open: open, list: list, ready: ready)
        notice.destination = destination
        switch destination {
        case .url(_, let limitation):
            notice.shownLimitation = limitation
        case .withheld(let limitation):
            notice.shownLimitation = limitation
        }
        self.notice = notice
        self.bump()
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
            pairingGeneration: pairingGeneration
        )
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

    /// The chosen page finished. A failure flag left set would open that page again.
    @discardableResult
    func notePageLoaded() -> Bool {
        guard var notice = self.notice, notice.pageFailed, case .url(_, let limitation) = notice.destination else {
            return false
        }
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

    func notePublished(_ state: HostState, from sceneID: String) {
        let claimant = self.claimingSceneID()
        if state.visible {
            guard sceneID == claimant else { return }
        } else if let claimant, sceneID != claimant {
            return
        }
        self.publishedHost.write(state)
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
        self.publishedHost.write(.idle)
        self.bump()
        return true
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
