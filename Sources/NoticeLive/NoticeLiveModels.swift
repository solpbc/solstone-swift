// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation

nonisolated enum NoticeLiveID {
    /// Stable non-zero pairing scope derived from the persisted pairing identity.
    /// Unlike the in-process monotonic credential counter (which starts at 0 on
    /// every launch), this stays constant across restarts for the same pairing
    /// and changes on unpair or replacement.
    static func pairingToken(ownerID: UUID, credentialCID: String) -> UInt64 {
        guard !credentialCID.isEmpty else { return 0 }
        let digest = SHA256.hash(data: Data("\(ownerID.uuidString)|\(credentialCID)".utf8))
        var raw: UInt64 = 0
        for byte in digest.prefix(8) {
            raw = (raw << 8) | UInt64(byte)
        }
        return raw == 0 ? 1 : raw
    }

    static func isNotice(_ value: String) -> Bool {
        guard value.count == 32 else { return false }
        return value.allSatisfy { character in
            character.isASCII && (character.isNumber || ("a"..."f").contains(character))
        }
    }

    static func localIdentifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        }
        return "solstone.notice." + bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func isLocalIdentifier(_ value: String) -> Bool {
        guard value.hasPrefix("solstone.notice.") else { return false }
        return self.isNotice(String(value.dropFirst("solstone.notice.".count)))
    }

    /// An authenticated open path that is exactly one notice. Anything else is not a match.
    static func noticeID(fromAuthenticatedPath path: String) -> String? {
        let prefix = "/app/notifications/"
        guard path.hasPrefix(prefix) else { return nil }
        let id = String(path.dropFirst(prefix.count))
        guard self.isNotice(id) else { return nil }
        return id
    }
}

nonisolated enum NoticeLiveAuthorization: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case provisional
}

nonisolated struct NoticeLiveConsent: Equatable, Sendable {
    var ownerEnabled: Bool
    var authorization: NoticeLiveAuthorization

    var permission: Bool {
        switch self.authorization {
        case .authorized, .provisional, .notDetermined:
            true
        case .denied:
            false
        }
    }

    var preference: Bool { self.ownerEnabled }

    /// Provisional and an undecided prompt stay quiet. They do not clear a tray.
    var forcesCatchUp: Bool {
        self.authorization == .provisional || self.authorization == .notDetermined
    }

    var clearsOutstanding: Bool {
        !self.ownerEnabled || self.authorization == .denied
    }

    var allowsInterrupt: Bool {
        self.ownerEnabled && self.authorization == .authorized
    }
}

nonisolated enum NoticeLivePhase: Equatable, Sendable {
    case snapshot
    case parked
}

nonisolated enum NoticeLiveEffect: Equatable, Sendable {
    case ignore, reset, clear, inline, local, sealed
}

nonisolated struct NoticeLiveHTTP: Equatable, Sendable {
    var status: Int
    var body: Data
}

nonisolated struct NoticeLiveCall: Equatable, Sendable {
    var path: String
    var timeout: Duration
}

nonisolated protocol NoticeLiveTransport: Sendable {
    func get(path: String, timeout: Duration) async throws -> NoticeLiveHTTP
    func cancelWaiters()
}

nonisolated protocol NoticeLiveClock: Sendable {
    func sleep(_ duration: Duration) async
}

nonisolated struct NoticeLiveOSItem: Equatable, Sendable {
    var identifier: String
    var verifiedNoticeID: String?
    var category: String
    var liveActivity: Bool
}

nonisolated struct NoticeLivePost: Equatable, Sendable {
    var identifier: String
    var title: String
    var body: String
}

nonisolated protocol NoticeLivePosting: Sendable {
    func post(_ post: NoticeLivePost) async -> Bool
    func remove(_ identifiers: Set<String>) async
    func snapshot() async -> [NoticeLiveOSItem]
}

nonisolated enum NoticeLiveProbeClass: Equatable, Sendable {
    case supported
    case unsupported
    case offline
    case denied
    case locked
}

nonisolated enum NoticeLiveProbe {
    private static let lockedReasonCodes: Set<String> = [
        "locked",
        "dashboard_locked",
        "journal_locked",
        "mark_locked",
    ]

    static func classify(transportFailed: Bool, status: Int?, body: Data?) -> NoticeLiveProbeClass {
        if transportFailed || status == nil { return .offline }
        let status = status ?? 0
        if status == 404 || status == 501 { return .unsupported }
        if status == 423 { return .locked }
        if status == 401 || status == 403 {
            let parsed = self.parse(body)
            if let code = parsed.reasonCode, self.lockedReasonCodes.contains(code) { return .locked }
            return .denied
        }
        if (500...599).contains(status) { return .offline }
        let parsed = self.parse(body)
        if let code = parsed.reasonCode, self.lockedReasonCodes.contains(code) { return .locked }
        if parsed.isError { return .offline }
        if status == 200, parsed.protocolVersion == 1 { return .supported }
        if status == 200 { return .unsupported }
        if (400...499).contains(status) { return .denied }
        return .offline
    }

    private struct Parsed {
        var protocolVersion: Int?
        var reasonCode: String?
        var isError: Bool { self.reasonCode != nil && self.protocolVersion != 1 }
    }

    private static func parse(_ body: Data?) -> Parsed {
        guard let body, !body.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return Parsed(protocolVersion: nil, reasonCode: nil) }
        return Parsed(
            protocolVersion: Self.int(object["protocol_version"]),
            reasonCode: object["reason_code"] as? String
        )
    }

    static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return Int(exactly: number)
    }

    static func u64(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return UInt64(exactly: number)
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID()
        else { return nil }
        return number.boolValue
    }

    /// Boolean true only. Numeric 1, the string "true", and a missing key are false.
    static func flag(_ value: Any?) -> Bool {
        self.bool(value) ?? false
    }
}

nonisolated enum NoticeLiveState: Equatable, Sendable {
    case event, active, resolved, withdrawn
}

nonisolated struct NoticeLiveChange: Equatable, Sendable {
    enum Op: Equatable, Sendable { case upsert, cancel }
    var id: String
    var revision: UInt64
    var op: Op
    var alert: Bool
}

nonisolated struct NoticeLiveDetail: Equatable, Sendable {
    var generation: String = ""
    var id: String
    var revision: UInt64
    var state: NoticeLiveState
    var read: Bool
    var title: String
    var body: String
}

nonisolated struct NoticeLiveListRow: Equatable, Sendable {
    var id: String
    var read: Bool
    var state: NoticeLiveState
}

nonisolated struct NoticeLiveListDocument: Equatable, Sendable {
    var generation: String
    var revision: UInt64
    var links: Bool
    var rows: [NoticeLiveListRow]

    var itemIDs: [String] { self.rows.map(\.id) }
}

nonisolated struct NoticeLiveChangesDocument: Equatable, Sendable {
    var generation: String
    var revision: UInt64
    var reset: Bool
    var links: Bool
    var items: [NoticeLiveChange]
}

nonisolated enum NoticeLiveDocuments {
    static func list(_ data: Data) -> NoticeLiveListDocument? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              NoticeLiveProbe.int(object["protocol_version"]) == 1,
              let generation = object["generation"] as? String,
              NoticeLiveID.isNotice(generation),
              let revision = NoticeLiveProbe.u64(object["revision"])
        else { return nil }
        let items = object["items"] as? [[String: Any]] ?? []
        var rows: [NoticeLiveListRow] = []
        for raw in items {
            guard let id = raw["id"] as? String, NoticeLiveID.isNotice(id) else { continue }
            let state: NoticeLiveState
            if let name = raw["state"] as? String {
                guard let parsed = self.state(name) else { continue }
                state = parsed
            } else {
                state = .event
            }
            rows.append(NoticeLiveListRow(id: id, read: NoticeLiveProbe.flag(raw["read"]), state: state))
        }
        return NoticeLiveListDocument(
            generation: generation,
            revision: revision,
            links: NoticeLiveProbe.flag(object["sealed_notice_links"]),
            rows: rows
        )
    }

    static func changes(_ data: Data) -> NoticeLiveChangesDocument? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              NoticeLiveProbe.int(object["protocol_version"]) == 1,
              let generation = object["generation"] as? String,
              NoticeLiveID.isNotice(generation),
              let revision = NoticeLiveProbe.u64(object["revision"]),
              let rawItems = object["items"] as? [[String: Any]]
        else { return nil }
        var items: [NoticeLiveChange] = []
        for raw in rawItems {
            guard let id = raw["id"] as? String, NoticeLiveID.isNotice(id),
                  let itemRevision = NoticeLiveProbe.u64(raw["revision"]),
                  let opName = raw["op"] as? String
            else { return nil }
            let op: NoticeLiveChange.Op
            switch opName {
            case "upsert": op = .upsert
            case "cancel": op = .cancel
            default: return nil
            }
            items.append(NoticeLiveChange(
                id: id,
                revision: itemRevision,
                op: op,
                alert: NoticeLiveProbe.flag(raw["alert"])
            ))
        }
        let reset = NoticeLiveProbe.flag(object["reset"])
        return NoticeLiveChangesDocument(
            generation: generation,
            revision: revision,
            reset: reset,
            links: NoticeLiveProbe.flag(object["sealed_notice_links"]),
            items: items
        )
    }

    static func detail(_ data: Data) -> NoticeLiveDetail? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              NoticeLiveProbe.int(object["protocol_version"]) == 1,
              let generation = object["generation"] as? String, NoticeLiveID.isNotice(generation),
              let item = object["item"] as? [String: Any],
              let id = item["id"] as? String, NoticeLiveID.isNotice(id),
              let revision = NoticeLiveProbe.u64(item["revision"]),
              let stateName = item["state"] as? String,
              let state = self.state(stateName),
              let read = NoticeLiveProbe.bool(item["read"])
        else { return nil }
        return NoticeLiveDetail(
            generation: generation,
            id: id,
            revision: revision,
            state: state,
            read: read,
            title: item["title"] as? String ?? "",
            body: item["body"] as? String ?? ""
        )
    }

    static func changesPath(generation: String, since: UInt64, wait: Int) -> String? {
        guard NoticeLiveID.isNotice(generation) else { return nil }
        return "/api/notifications/changes?generation=\(generation)&since=\(since)&wait=\(wait)"
    }

    private static func state(_ name: String) -> NoticeLiveState? {
        switch name {
        case "event": .event
        case "active": .active
        case "resolved": .resolved
        case "withdrawn": .withdrawn
        default: nil
        }
    }
}
