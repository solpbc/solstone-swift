// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Security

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
}

nonisolated enum Destination: Equatable, Sendable {
    case url(String, limitation: Limitation?)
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

nonisolated enum ForegroundPresentation: Equatable, Sendable {
    case quiet
    case banner
}

nonisolated struct ProbeSample: Equatable, Sendable {
    var transportFailed: Bool
    var status: Int?
    var body: Data?
    /// The response was larger than the probe is willing to read. That is offline, not an old server.
    var bodyTruncated: Bool = false
}

/// The last host script that was actually published. Foreground presentation reads this, not a guess.
nonisolated final class PublishedNoticeHost: @unchecked Sendable {
    private let lock = NSLock()
    private var state = HostState.idle

    func read() -> HostState {
        self.lock.withLock { self.state }
    }

    func write(_ state: HostState) {
        self.lock.withLock { self.state = state }
    }
}

nonisolated enum NoticeRecovery {
    static let sourcesCategoryIdentifier = "SOLSTONE_SOURCES"
    static let observerActivityRearmCategoryIdentifier = "SOLSTONE_OBSERVER_ACTIVITY_REARM"
    static let historyPath = "/app/notifications/"
    static let selectionReadScript = "JSON.stringify(window.__solstoneNoticeSelection||null)"

    private static let retiredChatCategories: Set<String> = [
        "SOLSTONE_SOL_CHAT_REQUEST",
        "SOLSTONE_SOL_CHAT_FOLD",
    ]

    private static let lockedReasonCodes: Set<String> = [
        "locked",
        "dashboard_locked",
        "journal_locked",
        "mark_locked",
    ]

    static func isNoticeID(_ value: String) -> Bool {
        guard value.count == 32 else { return false }
        return value.allSatisfy { character in
            character.isASCII && (character.isNumber || ("a"..."f").contains(character))
        }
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
        guard let path, !path.isEmpty, PushEnvelope.isValidOpenPath(path) else { return .missing }
        if path == "/app/notifications" || path == "/app/notifications/" { return .historyList }
        let prefix = "/app/notifications/"
        if path.hasPrefix(prefix) {
            let id = String(path.dropFirst(prefix.count))
            if self.isNoticeID(id) { return .notice(id: id) }
        }
        return .legacy(path: path)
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
            return .local(.observerActivityRearm)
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

    static func sealedNoticeID(
        userInfo: [AnyHashable: Any],
        readSeal: @Sendable (String) -> SealRead
    ) -> String? {
        guard let envelope = userInfo["e"] as? String else { return nil }
        guard case .opened(.notice(let id)) = readSeal(envelope) else { return nil }
        return id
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
            // The scene and the delegate can unseal the same tap. A later success replaces a hold.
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
            pairingGeneration: pairingGeneration
        )
    }

    static func notePairing(_ current: PendingNotice?, generation: UInt64?, paired: Bool) -> PendingNotice? {
        guard paired, let current, let generation, current.pairingGeneration == generation else { return nil }
        return current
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
        case .notice, .historyList, .missing:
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

    /// How many times the host reads the page's selection after publishing one script.
    /// The page sets its selection after layout, which is later than the script callback.
    static let selectionReadLimit = 10

    /// Keep reading while the page may still lay the selection out. Stop when it matches,
    /// the page has left, or the bound is spent.
    static func keepReadingSelection(consumed: Bool, pageMatches: Bool, reads: Int) -> Bool {
        !consumed && pageMatches && reads < self.selectionReadLimit
    }

    /// A chosen page that fails to load is opened again until this many failures.
    /// A later return to the scene starts the count over. This is not a tight loop.
    static let failedNoticeOpenCap = 2

    static func retryFailedNoticeOpen(attempts: Int) -> Bool {
        attempts < self.failedNoticeOpenCap
    }

    static func classifyProbe(_ sample: ProbeSample) -> ProbeClass {
        if sample.transportFailed || sample.status == nil { return .offline }
        let status = sample.status ?? 0
        // These statuses are decided by the status line. A long body does not change them.
        if status == 404 || status == 501 { return .unsupported }
        if status == 423 { return .locked }
        if status == 401 || status == 403 {
            let parsed = self.parseProbeBody(sample.body)
            if let code = parsed.reasonCode, self.lockedReasonCodes.contains(code) { return .locked }
            return .denied
        }
        if (500...599).contains(status) { return .offline }
        // A 200 needs the body to tell a version-1 payload from an error page.
        if sample.bodyTruncated { return .offline }
        let parsed = self.parseProbeBody(sample.body)
        if let code = parsed.reasonCode, self.lockedReasonCodes.contains(code) { return .locked }
        if parsed.isError { return .offline }
        if status == 200, parsed.protocolVersion == 1 { return .supported }
        if status == 200 { return .unsupported }
        if (400...499).contains(status) { return .denied }
        return .offline
    }

    static func claimingScene(_ bids: [SceneBid]) -> String? {
        let eligible = bids.filter { $0.active && !$0.covered }
        let keys = eligible.filter(\.key)
        if keys.count == 1 { return keys[0].id }
        if keys.isEmpty, eligible.count == 1 { return eligible[0].id }
        return nil
    }

    static func hostState(
        pending: PendingNotice?,
        claimant: Bool,
        covered: Bool,
        pageMatches: Bool
    ) -> HostState {
        guard let pending else { return .idle }
        let visible = claimant && !covered && pageMatches
        return HostState(visible: visible, intent: pending.intent, id: pending.noticeID)
    }

    static func script(for state: HostState) -> String? {
        if let intent = state.intent, !self.isNoticeID(intent) { return nil }
        if let id = state.id, !self.isNoticeID(id) { return nil }
        let visible = state.visible ? "true" : "false"
        let intentLiteral = state.intent.map { "\"\($0)\"" } ?? "null"
        let idLiteral = state.id.map { "\"\($0)\"" } ?? "null"
        return "window.__solstoneNoticeHost={v:1,visible:\(visible),intent:\(intentLiteral),id:\(idLiteral)};window.dispatchEvent(new Event(\"solstone:notice-host\"));"
    }

    static func parseSelectionJSON(_ text: String?) -> NoticeSelection? {
        guard let text, text != "null", let data = text.data(using: .utf8) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        guard let version = object["v"] as? Int else { return nil }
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
        return selection.id == pending.noticeID
    }

    static func presentation(host: HostState, incomingSealedID: String?) -> ForegroundPresentation {
        if host.visible, let incomingSealedID, host.id == incomingSealedID { return .quiet }
        return .banner
    }

    static func pageMatches(current: String, destination: String?) -> Bool {
        guard let destination else { return false }
        return self.normalizedPath(current) == self.normalizedPath(destination)
    }

    static func normalizedPath(_ path: String) -> String {
        if path.count > 1, path.hasSuffix("/") { return String(path.dropLast()) }
        return path
    }

    private struct ParsedProbe {
        var protocolVersion: Int?
        var reasonCode: String?
        var isError: Bool { self.reasonCode != nil && self.protocolVersion != 1 }
    }

    private static func parseProbeBody(_ body: Data?) -> ParsedProbe {
        guard let body, !body.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return ParsedProbe(protocolVersion: nil, reasonCode: nil) }
        let version = object["protocol_version"] as? Int
        let reason = object["reason_code"] as? String
        return ParsedProbe(protocolVersion: version, reasonCode: reason)
    }
}

nonisolated enum NoticeCopy {
    static func line(_ limitation: Limitation) -> String {
        switch limitation {
        case .missingPath:
            AppStrings.ios_home_noticeunknown()
        case .notYet:
            AppStrings.ios_home_noticenotyet()
        case .offline:
            AppStrings.ios_home_noticeoffline()
        case .locked:
            AppStrings.ios_home_noticeunlock()
        case .denied:
            AppStrings.ios_home_noticedenied()
        case .pageFailed:
            AppStrings.ios_app_loadfailuremessage()
        }
    }

    static func historyTitle() -> String {
        AppStrings.ios_home_notificationhistory()
    }
}
