// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import SolstoneMobile

nonisolated enum NoticeLiveID {
    /// Stable non-zero pairing token derived from the persisted pairing identity.
    static func pairingToken(ownerID: UUID, credentialCID: String) -> UInt64 {
        guard !credentialCID.isEmpty else { return 0 }
        let digest = SHA256.hash(data: Data("\(ownerID.uuidString)|\(credentialCID)".utf8))
        var raw: UInt64 = 0
        for byte in digest.prefix(8) {
            raw = (raw << 8) | UInt64(byte)
        }
        return raw == 0 ? 1 : raw
    }

    /// Stable hex pairing scope for `NoticeEngine.NoticeBook`, compatible with legacy 2.0.34 migration.
    static func pairingScope(fromToken token: UInt64) -> String {
        token == 0 ? "" : String(format: "%016llx", token)
    }

    static func pairingScope(ownerID: UUID, credentialCID: String) -> String {
        self.pairingScope(fromToken: self.pairingToken(ownerID: ownerID, credentialCID: credentialCID))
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
        guard case .notice(let id) = NoticeEngine.parseOpenPath(path) else { return nil }
        return id
    }

    static func changesPath(generation: String, since: UInt64, wait: Int) -> String? {
        guard !generation.isEmpty else { return nil }
        var components = URLComponents()
        components.path = "/api/notifications/changes"
        components.queryItems = [
            URLQueryItem(name: "generation", value: generation),
            URLQueryItem(name: "since", value: String(since)),
            URLQueryItem(name: "wait", value: String(wait)),
        ]
        return components.string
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
        self.authorization != .denied
    }

    var preference: Bool {
        self.ownerEnabled
    }

    var clearsOutstanding: Bool {
        !self.ownerEnabled || self.authorization == .denied
    }

    var allowsInterrupt: Bool {
        self.ownerEnabled && self.authorization == .authorized
    }

    var allowsPolling: Bool {
        self.ownerEnabled && self.authorization != .denied
    }
}

nonisolated struct NoticeLiveHTTP: Equatable, Sendable {
    var status: Int
    var body: Data?
    var bodyTruncated: Bool = false
}

nonisolated struct NoticeLiveCall: Equatable, Sendable {
    var path: String
    var timeout: Duration
    var maxBytes: Int
}

nonisolated protocol NoticeLiveTransport: Sendable {
    func get(path: String, timeout: Duration, maxBytes: Int) async throws -> NoticeLiveHTTP
    func cancelWaiters()
}

nonisolated extension NoticeLiveTransport {
    func get(path: String, timeout: Duration) async throws -> NoticeLiveHTTP {
        try await self.get(path: path, timeout: timeout, maxBytes: 524_288)
    }
}

nonisolated protocol NoticeLiveClock: Sendable {
    func sleep(_ duration: Duration) async
}

nonisolated struct NoticeLiveOSItem: Equatable, Sendable {
    var identifier: String
    var verifiedNoticeID: String?
    var category: String
    var liveActivity: Bool
    var hasSealedEnvelope: Bool = false
    var isLocalNotice: Bool = false

    /// Whether this Notification Center entry belongs to journal notifications (and not
    /// sources, observer Live Activity re-arm, local screen alerts, or Live Activities) so
    /// unpair/opt-out can clear it.
    var isRemovableNoticeBanner: Bool {
        guard !self.liveActivity,
              self.category != NoticeLivePresenter.sourcesCategory,
              self.category != NoticeLivePresenter.observerCategory,
              self.category != NoticeLivePresenter.screencastCategory
        else { return false }
        return self.isLocalNotice
            || self.hasSealedEnvelope
            || self.verifiedNoticeID != nil
            || NoticeLiveID.isLocalIdentifier(self.identifier)
    }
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
