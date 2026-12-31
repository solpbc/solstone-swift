// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Security
import SolstoneMobile

/// Where a sealed alert wants to go, after the open path has been classified.
nonisolated enum NoticeOpen: Equatable, Sendable {
    case notice(id: String)
    case legacy(path: String)
    case historyList
    case missing
}

/// Result of reading one sealed envelope. The envelope string is retained only while the key is locked.
nonisolated enum SealRead: Equatable, Sendable {
    case opened(NoticeOpen)
    case keyUnavailable(envelope: String)
    case rejected
}

nonisolated enum ProbeClass: Equatable, Sendable {
    case supported
    case unsupported
    case locked
    case denied
    case offline
}

nonisolated enum Limitation: Equatable, Sendable {
    case missingPath
    case notYet
    case offline
    case locked
    case denied
    case pageFailed
    /// Confirmed absence of a pairing. Distinct from a journal that is merely unreachable.
    case unpaired
}

nonisolated enum Destination: Equatable, Sendable {
    case url(String, limitation: Limitation?)
    case today
    case withheld(Limitation)
}

nonisolated struct SceneBid: Equatable, Sendable {
    var id: String
    var active: Bool
    var covered: Bool
    var key: Bool
}

nonisolated struct HostState: Equatable, Sendable {
    var visible: Bool
    var intent: String?
    var id: String?

    static let idle = HostState(visible: false, intent: nil, id: nil)
}

nonisolated struct NoticeSelection: Equatable, Sendable {
    var v: Int
    var intent: String?
    var id: String?
}

nonisolated struct NoticeIntake: Equatable, Sendable {
    var fingerprint: String
    var open: NoticeOpen?
    var heldEnvelope: String?
    /// Alert title kept in memory for the recovery sheet. Never stored.
    var displayTitle: String? = nil
}

nonisolated struct PendingNotice: Equatable, Sendable {
    var intent: String
    var fingerprint: String
    var open: NoticeOpen?
    var heldEnvelope: String?
    var destination: Destination?
    var shownLimitation: Limitation?
    var pageFailed: Bool
    var pairingGeneration: UInt64
    /// False while the tap arrived before the keychain could show whether this device is paired.
    var pairingBound: Bool
    /// Durable pairing identity. A relaunch keeps a verified notice only for this pairing.
    var pairingFingerprint: String?
    /// Alert title kept in memory for the recovery sheet. Never stored.
    var displayTitle: String? = nil

    var noticeID: String? {
        if case .notice(let id) = self.open { return id }
        return nil
    }

    var destinationPath: String? {
        if case .url(let path, _) = self.destination { return path }
        return nil
    }
}

nonisolated enum TapDecision: Equatable, Sendable {
    case local(NotificationRoute)
    case journal(open: NoticeOpen?, heldEnvelope: String?)
    case dropped
}

/// What the pairing store can prove at the moment a tap arrives.
nonisolated enum PairingGate: Equatable, Sendable {
    case paired(generation: UInt64, fingerprint: String)
    case unpaired
    /// The snapshot is empty because protected data is locked, not because the owner unpaired.
    case protectedUnavailable
}

/// Result of a pairing reload. A skipped or failed read is not an unpair.
nonisolated enum PairingReload: Equatable, Sendable {
    case notNeeded
    case present(generation: UInt64, fingerprint: String)
    case absent
    case unavailable
}

/// The only selection kept across a relaunch: one verified notice, one intent, one pairing.
nonisolated struct StoredNoticeSelection: Equatable, Sendable {
    var id: String
    var intent: String
    var pairing: String
}

nonisolated struct ProbeSample: Equatable, Sendable {
    var transportFailed: Bool
    var status: Int?
    var body: Data?
    /// The response was larger than the probe is willing to read. That is offline, not an old server.
    var bodyTruncated: Bool = false
}

/// Decides what dismissing `NoticeRecoverySheet` does to the pending tap.
nonisolated enum NoticeRecoveryDismissPolicy: Equatable, Sendable {
    case resumeHandoff
    case preserveAndRecheck
    case preserveQuietly
    case retirePending

    static func evaluate(
        hasPendingHandoff: Bool,
        preserveAndRecheck: Bool,
        programmaticSync: Bool = false
    ) -> Self {
        if hasPendingHandoff { return .resumeHandoff }
        if programmaticSync { return .preserveQuietly }
        if preserveAndRecheck { return .preserveAndRecheck }
        return .retirePending
    }
}

nonisolated enum NoticeRecovery {
    static let sourcesCategoryIdentifier = "SOLSTONE_SOURCES"
    static let observerActivityRearmCategoryIdentifier = "SOLSTONE_OBSERVER_ACTIVITY_REARM"
    static let screencastUnconfirmedCategoryIdentifier = "SOLSTONE_SCREENCAST_UNCONFIRMED"
    static let historyPath = "/app/notifications/"

    private static let retiredChatCategories: Set<String> = [
        "SOLSTONE_SOL_CHAT_REQUEST",
        "SOLSTONE_SOL_CHAT_FOLD",
    ]

    static func isNoticeID(_ value: String) -> Bool {
        NoticeLiveID.isNotice(value)
    }

    static func makeIntent(bytes: [UInt8]? = nil) -> String? {
        let raw: [UInt8]
        if let bytes {
            raw = bytes
        } else {
            var generated = [UInt8](repeating: 0, count: 16)
            let status = SecRandomCopyBytes(kSecRandomDefault, generated.count, &generated)
            guard status == errSecSuccess else { return nil }
            raw = generated
        }
        guard raw.count == 16 else { return nil }
        return raw.map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(identifier: String, action: String, deliveredAt: TimeInterval) -> String {
        "\(identifier)\u{1f}\(action)\u{1f}\(deliveredAt)"
    }

    static func classifyOpen(_ path: String?) -> NoticeOpen {
        guard let path, !path.isEmpty else { return .missing }
        switch NoticeEngine.parseOpenPath(path) {
        case .notice(let id):
            return .notice(id: id)
        case .historyList:
            return .historyList
        case .legacy(let legacy):
            return .legacy(path: legacy)
        case .rejected:
            return .missing
        }
    }

    /// True when the tapped notification carries a concrete destination (notice detail, history list,
    /// or legacy path). False for pathless taps where offline copy must stay neutral.
    static func hasDestination(_ open: NoticeOpen?) -> Bool {
        switch open {
        case .notice, .legacy, .historyList:
            return true
        case .missing, .none:
            return false
        }
    }

    static func interpret(
        categoryId: String,
        userInfo: [AnyHashable: Any],
        readSeal: @Sendable (String) -> SealRead
    ) -> TapDecision {
        switch categoryId {
        case self.sourcesCategoryIdentifier:
            return .local(.sources)
        case self.observerActivityRearmCategoryIdentifier:
            guard let id = userInfo[ObserverLiveActivityWarningNotification.cardKey] as? String,
                  !id.isEmpty else { return .dropped }
            return .local(.observerActivityRearm(cardID: id))
        case self.screencastUnconfirmedCategoryIdentifier:
            return .local(.screencast)
        default:
            break
        }
        if self.retiredChatCategories.contains(categoryId) {
            return .local(.today)
        }
        guard let envelope = userInfo["e"] as? String, !envelope.isEmpty else {
            return .local(.today)
        }
        switch readSeal(envelope) {
        case .opened(let open):
            return .journal(open: open, heldEnvelope: nil)
        case .keyUnavailable(let held):
            return .journal(open: nil, heldEnvelope: held)
        case .rejected:
            return .dropped
        }
    }

    /// Reads the production key. A locked keychain keeps the envelope. Anything else drops it.
    static func readProductionSeal(_ envelope: String) -> SealRead {
        let keyData: Data?
        do {
            keyData = try PushKeyStore.production().load()
        } catch PushKeyStoreError.interactionNotAllowed {
            return .keyUnavailable(envelope: envelope)
        } catch {
            return .rejected
        }
        guard let keyData else { return .rejected }
        do {
            let payload = try PushEnvelope.unsealThrowing(envelopeString: envelope, keyBytes: keyData)
            return .opened(self.classifyOpen(payload.open))
        } catch {
            return .rejected
        }
    }

    static func accept(
        current: PendingNotice?,
        fingerprint: String,
        open: NoticeOpen?,
        heldEnvelope: String?,
        intent: String,
        pairingGeneration: UInt64
    ) -> PendingNotice {
        if let current, current.fingerprint == fingerprint, current.pairingGeneration == pairingGeneration {
            guard current.open == nil, let open else { return current }
            var opened = current
            opened.open = open
            opened.heldEnvelope = nil
            return opened
        }
        return PendingNotice(
            intent: intent,
            fingerprint: fingerprint,
            open: open,
            heldEnvelope: heldEnvelope,
            destination: nil,
            shownLimitation: nil,
            pageFailed: false,
            pairingGeneration: pairingGeneration,
            pairingBound: true,
            pairingFingerprint: nil
        )
    }

    static func notePairing(_ current: PendingNotice?, generation: UInt64?, paired: Bool) -> PendingNotice? {
        guard let current else { return nil }
        guard current.pairingBound else {
            guard paired, let generation else { return current }
            var bound = current
            bound.pairingGeneration = generation
            bound.pairingBound = true
            return bound
        }
        guard paired, let generation, current.pairingGeneration == generation else { return nil }
        return current
    }

    static func classifyPairing(
        snapshotPaired: Bool,
        generation: UInt64,
        fingerprint: String?,
        protectedAvailable: Bool
    ) -> PairingGate {
        if snapshotPaired {
            return .paired(generation: generation, fingerprint: fingerprint ?? "")
        }
        if !protectedAvailable { return .protectedUnavailable }
        return .unpaired
    }

    /// An empty snapshot is an unpair only when a reload returns nil. A thrown read,
    /// or a read skipped because protected data is unavailable, leaves the hold alone.
    static func classifyRefresh(
        protectedAvailable: Bool,
        snapshotPaired: Bool,
        generation: UInt64,
        fingerprint: String?,
        reload: PairingReload
    ) -> PairingGate {
        if snapshotPaired {
            return .paired(generation: generation, fingerprint: fingerprint ?? "")
        }
        if !protectedAvailable { return .protectedUnavailable }
        switch reload {
        case .absent:
            return .unpaired
        case .present(let generation, let fingerprint):
            return .paired(generation: generation, fingerprint: fingerprint)
        case .unavailable, .notNeeded:
            return .protectedUnavailable
        }
    }

    /// One pairing reload for the delegate and the shell. A nil read is a confirmed
    /// absence. The caller turns a throw into `.unavailable` and does not treat it as an unpair.
    static func reloadPairing(
        protected: Bool,
        snapshotPaired: Bool,
        read: () throws -> (generation: UInt64, fingerprint: String)?
    ) rethrows -> PairingReload {
        guard protected, !snapshotPaired else { return .notNeeded }
        guard let loaded = try read() else { return .absent }
        return .present(generation: loaded.generation, fingerprint: loaded.fingerprint)
    }

    static func unsealHeld(_ current: PendingNotice, read: SealRead) -> PendingNotice? {
        guard current.heldEnvelope != nil, current.open == nil else { return current }
        switch read {
        case .opened(let open):
            var next = current
            next.open = open
            next.heldEnvelope = nil
            return next
        case .keyUnavailable:
            return current
        case .rejected:
            return nil
        }
    }

    static func decide(open: NoticeOpen, list: ProbeClass, ready: ProbeClass) -> Destination {
        if let hold = self.hold(list, ready) { return .withheld(hold) }
        if list == .supported && ready == .supported {
            switch open {
            case .notice(let id):
                return .url("/app/notifications/\(id)", limitation: nil)
            case .legacy(let path):
                return .url(path, limitation: nil)
            case .historyList:
                return .url(self.historyPath, limitation: nil)
            case .missing:
                return .url(self.historyPath, limitation: .missingPath)
            }
        }
        switch open {
        case .legacy(let path):
            return .url(path, limitation: nil)
        case .missing:
            return .today
        case .notice, .historyList:
            return .withheld(.notYet)
        }
    }

    static func decideSettings(list: ProbeClass, ready: ProbeClass) -> Destination {
        if let hold = self.hold(list, ready) { return .withheld(hold) }
        if list == .supported && ready == .supported {
            return .url(self.historyPath, limitation: nil)
        }
        return .withheld(.notYet)
    }

    static func hold(_ list: ProbeClass, _ ready: ProbeClass) -> Limitation? {
        if list == .offline || ready == .offline { return .offline }
        if list == .locked || ready == .locked { return .locked }
        if list == .denied || ready == .denied { return .denied }
        return nil
    }

    /// An item id is on the trusted page. A cover, a list, or an idle sheet is not.
    static func watchesSelection(_ state: HostState) -> Bool {
        state.id != nil
    }

    /// A chosen page that fails to load is opened again until this many failures.
    /// A later return to the scene starts the count over. This is not a tight loop.
    static let failedNoticeOpenCap = 2

    static func retryFailedNoticeOpen(attempts: Int) -> Bool {
        attempts < self.failedNoticeOpenCap
    }

    /// Open the journal for this tap. A missing path stays on its explanation until the
    /// owner chooses history. The same tap does not open again while that journal is up,
    /// or on a probe or scene wake. Leaving the journal and tapping the notification again does.
    static func shouldPresentNotice(
        key: String,
        appliedKey: String?,
        appliedSerial: Int,
        serial: Int,
        journalShowing: Bool,
        limitation: Limitation?,
        pageFailed: Bool,
        failedAttempts: Int
    ) -> Bool {
        if limitation == .missingPath { return false }
        if pageFailed { return self.retryFailedNoticeOpen(attempts: failedAttempts) }
        if appliedKey == key && (appliedSerial == serial || journalShowing) { return false }
        return true
    }

    static func claimingScene(_ bids: [SceneBid]) -> String? {
        let eligible = bids.filter { $0.active && !$0.covered }
        let keys = eligible.filter(\.key)
        if keys.count == 1 { return keys[0].id }
        if keys.isEmpty, eligible.count == 1 { return eligible[0].id }
        return nil
    }

    /// A list, a legacy week, or a missing open never receives an item selection.
    /// A loaded page retires them. A notice id waits for that selection.
    static func retiresOnNavigation(_ open: NoticeOpen?) -> Bool {
        switch open {
        case .historyList, .legacy, .missing:
            return true
        case .notice, .none:
            return false
        }
    }

    static func persistable(_ notice: PendingNotice?) -> StoredNoticeSelection? {
        guard let notice, notice.pairingBound,
              notice.shownLimitation != .notYet,
              notice.shownLimitation != .denied,
              let id = notice.noticeID,
              self.isNoticeID(notice.intent),
              let pairing = notice.pairingFingerprint, !pairing.isEmpty
        else { return nil }
        return StoredNoticeSelection(id: id, intent: notice.intent, pairing: pairing)
    }

    static func restore(
        _ stored: StoredNoticeSelection?,
        pairing: String,
        generation: UInt64
    ) -> PendingNotice? {
        guard let stored, !pairing.isEmpty, stored.pairing == pairing,
              self.isNoticeID(stored.id), self.isNoticeID(stored.intent)
        else { return nil }
        return PendingNotice(
            intent: stored.intent,
            fingerprint: "restored.\(stored.intent)",
            open: .notice(id: stored.id),
            heldEnvelope: nil,
            destination: nil,
            shownLimitation: nil,
            pageFailed: false,
            pairingGeneration: generation,
            pairingBound: true,
            pairingFingerprint: pairing
        )
    }

    static func decodeSelection(_ data: Data) -> StoredNoticeSelection? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let allowed: Set<String> = ["id", "intent", "pairing"]
        guard Set(object.keys).isSubset(of: allowed),
              let id = object["id"] as? String,
              let intent = object["intent"] as? String,
              let pairing = object["pairing"] as? String,
              self.isNoticeID(id), self.isNoticeID(intent), !pairing.isEmpty
        else { return nil }
        return StoredNoticeSelection(id: id, intent: intent, pairing: pairing)
    }

    static func encodeSelection(_ stored: StoredNoticeSelection) -> Data? {
        guard self.isNoticeID(stored.id), self.isNoticeID(stored.intent), !stored.pairing.isEmpty else { return nil }
        let object: [String: Any] = ["id": stored.id, "intent": stored.intent, "pairing": stored.pairing]
        return try? JSONSerialization.data(withJSONObject: object)
    }

    static func hostState(
        pending: PendingNotice?,
        claimant: Bool,
        covered: Bool,
        shellPath: String,
        pageLeft: Bool = false
    ) -> HostState {
        let visible = claimant && !covered
        let attached = visible
            && !pageLeft
            && self.pageMatches(current: shellPath, destination: pending?.destinationPath)
        let intent = attached ? pending?.intent : nil
        let id = attached ? pending?.noticeID : nil
        if !visible && intent == nil && id == nil { return .idle }
        return HostState(visible: visible, intent: intent, id: id)
    }

    static func script(for state: HostState) -> String? {
        if let intent = state.intent, !self.isNoticeID(intent) { return nil }
        if let id = state.id, !self.isNoticeID(id) { return nil }
        let visible = state.visible ? "true" : "false"
        let intentLiteral = state.intent.map { "\"\($0)\"" } ?? "null"
        let idLiteral = state.id.map { "\"\($0)\"" } ?? "null"
        return "window.__solstoneNoticeHost={v:1,visible:\(visible),intent:\(intentLiteral),id:\(idLiteral)};window.dispatchEvent(new Event(\"solstone:notice-host\"));"
    }

    static func parseSelection(_ object: [String: Any]?) -> NoticeSelection? {
        guard let object,
              let number = object["v"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let version = Int(exactly: number)
        else { return nil }
        return NoticeSelection(
            v: version,
            intent: object["intent"] as? String,
            id: object["id"] as? String
        )
    }

    static func selectionMatches(
        pending: PendingNotice,
        selection: NoticeSelection,
        claimant: Bool,
        covered: Bool
    ) -> Bool {
        guard claimant, !covered, selection.v == 1, selection.intent == pending.intent else { return false }
        guard let id = pending.noticeID else { return false }
        return selection.id == id
    }

    static func pageMatches(current: String, destination: String?) -> Bool {
        guard let destination else { return false }
        return self.normalizedPath(current) == self.normalizedPath(destination)
    }

    static func normalizedPath(_ path: String) -> String {
        if path.count > 1, path.hasSuffix("/") { return String(path.dropLast()) }
        return path
    }
}

nonisolated enum HistoryLead: Equatable, Sendable {
    case unknown
    case unpaired
    case offline
    case older
    case locked
    case denied
    case ready(unread: Int?)
}

/// What the history section offers. Open only when the journal is ready.
nonisolated enum HistoryControl: Equatable, Sendable {
    case none
    case pair
    case connection
    case open
}

nonisolated enum LocalAlerts: Equatable, Sendable {
    case denied
    case on
    case off
}

nonisolated enum RecoveryAction: Equatable, Hashable, Sendable {
    case retry
    case history
    case connection
    case pair
    case back
}

nonisolated extension NoticeRecovery {
    /// What the history section can honestly say before it offers to open the page.
    static func historyLead(
        pairingKnown: Bool,
        paired: Bool,
        reachable: Bool,
        probed: Destination?,
        unread: Int?
    ) -> HistoryLead {
        guard pairingKnown else { return .unknown }
        guard paired else { return .unpaired }
        guard reachable else { return .offline }
        guard let probed else { return .unknown }
        switch probed {
        case .url:
            return .ready(unread: unread)
        case .today:
            return .older
        case .withheld(let limitation):
            switch limitation {
            case .offline: return .offline
            case .locked: return .locked
            case .denied: return .denied
            case .notYet: return .older
            case .unpaired: return .unpaired
            case .missingPath, .pageFailed: return .ready(unread: nil)
            }
        }
    }

    /// Open only when the journal is ready. A lock, an older journal, a refusal,
    /// and an unknown pairing offer no history action.
    static func historyControl(_ lead: HistoryLead) -> HistoryControl {
        switch lead {
        case .unpaired:
            return .pair
        case .offline:
            return .connection
        case .unknown, .locked, .older, .denied:
            return .none
        case .ready:
            return .open
        }
    }

    static func localAlerts(permissionDenied: Bool, ownerEnabled: Bool) -> LocalAlerts {
        if permissionDenied { return .denied }
        return ownerEnabled ? .on : .off
    }

    /// Which test notification route Settings may offer.
    /// Paired `/api/notifications/test` requires a ready notifications journal.
    /// Legacy broadcast `/api/push/test` is offered ONLY when the history list probe explicitly
    /// returned HTTP 404 or 501 (confirmed no `/api/notifications` API, with no offline/locked/denied
    /// hold) — never on malformed 200, API-only journals, uncertainty, unknown pairing, or unpaired state.
    static func testMode(
        ownerEnabled: Bool,
        permissionDenied: Bool,
        paired: Bool,
        registered: Bool,
        historyLead: HistoryLead,
        listProbe: ProbeClass?,
        readyProbe: ProbeClass?,
        listStatus: Int?
    ) -> NoticeTestMode {
        guard ownerEnabled, !permissionDenied, paired, registered else { return .none }
        if self.historyControl(historyLead) == .open {
            return .paired
        }
        guard historyLead == .older,
              let listProbe,
              let readyProbe,
              self.hold(listProbe, readyProbe) == nil,
              listProbe == .unsupported,
              listStatus == 404 || listStatus == 501
        else {
            return .none
        }
        return .legacyBroadcast
    }

    /// Working actions only. History is offered when that page can open.
    /// Back is the sheet's one dismiss control, not a second row.
    static func recoveryActions(_ limitation: Limitation) -> [RecoveryAction] {
        switch limitation {
        case .offline:
            return [.retry, .connection]
        case .locked:
            return [.retry]
        case .unpaired:
            return [.pair]
        case .missingPath:
            return [.history]
        case .notYet, .denied:
            return []
        case .pageFailed:
            return [.retry]
        }
    }

    /// An alert title safe to place inside the recovery heading. Anything else is omitted.
    static func displayTitle(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return nil }
        let rejected: Set<Unicode.Scalar> = ["\"", "\\", "\n", "\r"]
        guard trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !rejected.contains($0) }) else { return nil }
        return trimmed
    }
}

nonisolated enum NoticeTestMode: Equatable, Sendable {
    case none
    case paired
    case legacyBroadcast
}

nonisolated enum NoticeCopy {
    static func recoveryBody(_ limitation: Limitation, hasDestination: Bool = true) -> String {
        switch limitation {
        case .missingPath:
            AppStrings.ios_home_noticeunknown()
        case .notYet:
            AppStrings.ios_home_taprecoveryolder()
        case .offline:
            hasDestination
                ? AppStrings.ios_home_taprecoveryoffline()
                : AppStrings.ios_home_historyoffline()
        case .locked:
            AppStrings.ios_home_historylocked()
        case .denied:
            AppStrings.ios_home_noticedenied()
        case .pageFailed:
            AppStrings.ios_app_loadfailuremessage()
        case .unpaired:
            AppStrings.ios_home_historyunpaired()
        }
    }

    static func recoveryTitle(_ title: String) -> String? {
        guard let title = NoticeRecovery.displayTitle(title) else { return nil }
        return AppStrings.ios_home_taprecoverytitle(title)
    }

    static func recoveryAction(_ action: RecoveryAction) -> String {
        switch action {
        case .retry:
            AppStrings.ios_home_taprecoveryretry()
        case .history:
            AppStrings.ios_home_historyopen()
        case .connection:
            AppStrings.ios_home_historyconnection()
        case .pair:
            AppStrings.ios_home_historypair()
        case .back:
            AppStrings.ios_home_taprecoveryback()
        }
    }

    static func historyTitle() -> String {
        AppStrings.ios_home_notificationhistory()
    }

    static func historySubtitle(_ lead: HistoryLead) -> String? {
        switch lead {
        case .unknown:
            nil
        case .unpaired:
            AppStrings.ios_home_historyunpaired()
        case .offline:
            AppStrings.ios_home_historyoffline()
        case .older:
            AppStrings.ios_home_historyolder()
        case .locked:
            AppStrings.ios_home_historylocked()
        case .denied:
            AppStrings.ios_home_noticedenied()
        case .ready(let unread):
            if let unread, unread > 0 {
                AppStrings.ios_home_unreadcount(unread)
            } else if unread == 0 {
                AppStrings.ios_home_historyzero()
            } else {
                nil
            }
        }
    }

    static func localStatus(
        historyLead: HistoryLead,
        ownerEnabled: Bool,
        registration: PushNotificationManager.RegistrationState,
        isPad: Bool
    ) -> String {
        let open = NoticeRecovery.historyControl(historyLead) == .open
        guard ownerEnabled else {
            return open ? AppStrings.ios_home_localoff() : AppStrings.ios_app_off()
        }
        switch registration {
        case .registered:
            guard open else { return AppStrings.ios_app_on() }
            return isPad ? AppStrings.ios_home_localon_ipad() : AppStrings.ios_home_localon_iphone()
        case .registering:
            return AppStrings.ios_home_statustext2()
        case .failed:
            return AppStrings.ios_home_statustext()
        case .idle:
            switch historyLead {
            case .ready, .older, .locked, .denied: return AppStrings.ios_home_statustext2()
            case .unknown, .unpaired, .offline: return AppStrings.ios_home_statustext3()
            }
        }
    }

    static func showsLegacyPrivacyFooter(_ lead: HistoryLead) -> Bool {
        NoticeRecovery.historyControl(lead) != .open
    }

    static func testButtonLabel(_ mode: NoticeTestMode) -> String {
        switch mode {
        case .paired, .none:
            AppStrings.ios_home_localtest()
        case .legacyBroadcast:
            AppStrings.ios_home_body57()
        }
    }

    static func testSuccessMessage(_ mode: NoticeTestMode, isPad: Bool) -> String? {
        switch mode {
        case .paired:
            isPad ? AppStrings.ios_home_testrequested_ipad() : AppStrings.ios_home_testrequested_iphone()
        case .legacyBroadcast:
            AppStrings.ios_home_message3()
        case .none:
            nil
        }
    }
}

nonisolated extension NoticeRecovery {
    /// Bounded wait while a cold-launched tunnel is connecting before surfacing `.offline`.
    static let connectingGraceMilliseconds = 4_000
    /// Short launch grace while the shell kicks `tunnelManager.connect()` on frame 1.
    static let launchConnectGraceMilliseconds = 1_500

    /// Returns a bounded wait in milliseconds when no local port exists yet and the tunnel
    /// may still connect. Already-shown limitations and terminal tunnel errors do not wait.
    static func connectingGraceMilliseconds(
        tunnelConnecting: Bool,
        tunnelDisconnected: Bool,
        hasShownLimitation: Bool
    ) -> Int? {
        guard !hasShownLimitation else { return nil }
        if tunnelConnecting { return self.connectingGraceMilliseconds }
        if tunnelDisconnected { return self.launchConnectGraceMilliseconds }
        return nil
    }

    /// Key for deduplicating the recovery sheet across background rechecks while allowing
    /// a fresh repeat tap (`presentSerial` bump) to re-present a dismissed sheet.
    static func limitationKey(
        intent: String?,
        presentSerial: Int,
        limitation: Limitation
    ) -> String {
        "\(intent ?? "surface")|\(presentSerial)|\(limitation)"
    }
}
