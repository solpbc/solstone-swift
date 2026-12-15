// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust

public enum NoticeEngineError: Error, Equatable, Sendable {
    case encodeFailed
    case decodeFailed
    case bridgeError(String)
}

public enum NoticeEngine: Sendable {
    public enum Revision: String, Codable, Equatable, Sendable { case absent, older, same, newer }
    public enum Arrival: String, Codable, Equatable, Sendable { case live, catchUp = "catch_up", `repeat`, sealed }
    public enum Disposition: String, Codable, Equatable, Sendable { case event, active, resolved, withdrawn }
    public enum Effect: String, Codable, Equatable, Sendable { case ignore, reset, clear, inline, local, sealed }
    public enum ChangeOp: String, Codable, Equatable, Sendable { case upsert, cancel }

    public struct Fact: Codable, Equatable, Sendable {
        public var scopeChanged: Bool
        public var sameScope: Bool
        public var revision: Revision
        public var arrival: Arrival
        public var disposition: Disposition?
        public var alert: Bool
        public var read: Bool
        public var explicitUnread: Bool
        public var settled: Bool
        public var outstanding: Bool
        public var permission: Bool
        public var preference: Bool
        public var foreground: Bool

        enum CodingKeys: String, CodingKey {
            case scopeChanged = "scope_changed", sameScope = "same_scope", revision, arrival, disposition
            case alert, read, explicitUnread = "explicit_unread", settled, outstanding, permission, preference, foreground
        }

        public init(
            scopeChanged: Bool, sameScope: Bool, revision: Revision, arrival: Arrival,
            disposition: Disposition?, alert: Bool, read: Bool, explicitUnread: Bool,
            settled: Bool, outstanding: Bool, permission: Bool, preference: Bool, foreground: Bool
        ) {
            self.scopeChanged = scopeChanged
            self.sameScope = sameScope
            self.revision = revision
            self.arrival = arrival
            self.disposition = disposition
            self.alert = alert
            self.read = read
            self.explicitUnread = explicitUnread
            self.settled = settled
            self.outstanding = outstanding
            self.permission = permission
            self.preference = preference
            self.foreground = foreground
        }
    }

    public struct Decision: Codable, Equatable, Sendable {
        public var effect: Effect
        public var accept: Bool
        public var remember: Bool

        public init(effect: Effect, accept: Bool, remember: Bool) {
            self.effect = effect
            self.accept = accept
            self.remember = remember
        }
    }

    public struct ListMeta: Codable, Equatable, Sendable {
        public var generation: String
        public var revision: UInt64
        public var unreadTotal: UInt64

        enum CodingKeys: String, CodingKey { case generation, revision, unreadTotal = "unread_total" }

        public init(generation: String, revision: UInt64, unreadTotal: UInt64) {
            self.generation = generation
            self.revision = revision
            self.unreadTotal = unreadTotal
        }
    }

    public enum ListProbeResult: Equatable, Sendable {
        case needsReady(ListMeta), older, locked, denied, retry
    }

    public enum ProbeResult: Equatable, Sendable {
        case ready(ListMeta), apiOnly, locked, denied, retry
    }

    public enum OpenPath: Equatable, Sendable {
        case notice(id: String), historyList, legacy(path: String), rejected
    }

    public struct CollectionItem: Codable, Equatable, Sendable {
        public var id: String
        public var kind: String
        public var title: String
        public var body: String
        public var createdAt: String
        public var target: String?
        public var state: Disposition
        public var read: Bool
        public var viewedAt: String?
        public var alert: Bool
        public var feedRevision: UInt64
        public var contentRevision: UInt64?
        public var attentionRevision: UInt64?

        enum CodingKeys: String, CodingKey {
            case id, kind, title, body, createdAt = "created_at", target, state, read
            case viewedAt = "viewed_at", alert, feedRevision = "feed_revision"
            case contentRevision = "content_revision", attentionRevision = "attention_revision"
        }
    }

    public struct CollectionPage: Codable, Equatable, Sendable {
        public var generation: String
        public var revision: UInt64
        public var unreadTotal: UInt64
        public var cursor: String?
        public var items: [CollectionItem]

        enum CodingKeys: String, CodingKey {
            case generation, revision, unreadTotal = "unread_total", cursor, items
        }
    }

    public struct ChangeItem: Codable, Equatable, Sendable {
        public var id: String
        public var revision: UInt64
        public var op: ChangeOp
        public var alert: Bool
    }

    public struct ChangesBatch: Codable, Equatable, Sendable {
        public var generation: String
        public var revision: UInt64
        public var unreadTotal: UInt64
        public var reset: Bool
        public var sealedNoticeLinks: Bool
        public var items: [ChangeItem]

        enum CodingKeys: String, CodingKey {
            case generation, revision, unreadTotal = "unread_total", reset
            case sealedNoticeLinks = "sealed_notice_links", items
        }
    }

    public struct NoticeDetail: Codable, Equatable, Sendable {
        public var generation: String
        public var collectionRevision: UInt64?
        public var unreadTotal: UInt64?
        public var id: String
        public var kind: String
        public var title: String
        public var body: String
        public var createdAt: String
        public var target: String?
        public var state: Disposition
        public var read: Bool
        public var viewedAt: String?
        public var alert: Bool?
        public var contentRevision: UInt64?
        public var attentionRevision: UInt64?

        enum CodingKeys: String, CodingKey {
            case generation, collectionRevision = "collection_revision", unreadTotal = "unread_total"
            case id, kind, title, body, createdAt = "created_at", target, state, read
            case viewedAt = "viewed_at", alert, contentRevision = "content_revision", attentionRevision = "attention_revision"
        }
    }

    public struct BookEntry: Codable, Equatable, Sendable {
        public var settled: Bool
        public var outstanding: Bool
        public var revision: UInt64?
        public var osID: String?
        public var seenRead: Bool
        public var touchedSeq: UInt64

        enum CodingKeys: String, CodingKey {
            case settled, outstanding, revision, osID = "os_id", seenRead = "seen_read", touchedSeq = "touched_seq"
        }

        public init(settled: Bool, outstanding: Bool, revision: UInt64?, osID: String?, seenRead: Bool, touchedSeq: UInt64) {
            self.settled = settled
            self.outstanding = outstanding
            self.revision = revision
            self.osID = osID
            self.seenRead = seenRead
            self.touchedSeq = touchedSeq
        }
    }

    public struct NoticeBook: Codable, Equatable, Sendable {
        public static let currentVersion: UInt32 = 1

        public var version: UInt32
        public var pairingScope: String
        public var generation: String
        public var feedRevision: UInt64
        public var entries: [String: BookEntry]

        enum CodingKeys: String, CodingKey {
            case version, pairingScope = "pairing_scope", generation, feedRevision = "feed_revision", entries
        }

        public init(
            version: UInt32 = NoticeBook.currentVersion,
            pairingScope: String = "",
            generation: String = "",
            feedRevision: UInt64 = 0,
            entries: [String: BookEntry] = [:]
        ) {
            self.version = version
            self.pairingScope = pairingScope
            self.generation = generation
            self.feedRevision = feedRevision
            self.entries = entries
        }

        public static func empty(pairingScope: String = "") -> Self { Self(pairingScope: pairingScope) }
    }

    public struct Lens: Codable, Equatable, Sendable {
        public var permission: Bool
        public var preference: Bool
        public var foregroundNoticeID: String?
        public var historyVisible: Bool

        enum CodingKeys: String, CodingKey {
            case permission, preference, foregroundNoticeID = "foreground_notice_id", historyVisible = "history_visible"
        }

        public init(permission: Bool, preference: Bool, foregroundNoticeID: String? = nil, historyVisible: Bool = false) {
            self.permission = permission
            self.preference = preference
            self.foregroundNoticeID = foregroundNoticeID
            self.historyVisible = historyVisible
        }
    }

    public struct ChangeFetch: Codable, Equatable, Sendable {
        public var id: String
        public var revision: UInt64
        public var alert: Bool
    }

    public enum BookCommand: Sendable {
        case applyPairingChange(newScope: String)
        case applyLens(lens: Lens)
        case applySnapshot(page: CollectionPage, lens: Lens, maxDetailChecks: Int)
        case applyChanges(batch: ChangesBatch, lens: Lens)
        case applyDetail(detail: NoticeDetail, arrival: Arrival, changeAlert: Bool, changeRevision: UInt64, lens: Lens)
        case applyMissing(id: String, expectedGeneration: String, revision: UInt64, lens: Lens)
        case applySealed(id: String, lens: Lens)
        case markPosted(id: String, osID: String, revision: UInt64?)
        case reconcileActiveOSIDs(activeOSIDs: [String])
        case advanceCursor(revision: UInt64)
    }

    public enum BookEffect: Equatable, Sendable {
        case pairing(clearOSIDs: [String])
        case lens(clearOSIDs: [String])
        case snapshot(clearOSIDs: [String], needDetailIDs: [String], moreDetailChecksPending: Bool, advanceCursor: UInt64?)
        case changes(needResnapshot: Bool, clearOSIDs: [String], fetchDetailIDs: [String], fetchDetails: [ChangeFetch], advanceCursor: UInt64?)
        case item(effect: Effect, clearOSID: String?, shouldPost: Bool)
        case markPosted
        case reconcileActiveOSIDs
        case advanceCursor
    }

    public struct BookStepOutcome: Equatable, Sendable {
        public var book: NoticeBook
        public var effect: BookEffect
        public var dirty: Bool
    }

    // MARK: - Public Operations

    public static func decide(_ fact: Fact) -> Decision {
        (try? self.dispatch(DecideRequest(fact: fact), as: Decision.self).get())
            ?? Decision(effect: .ignore, accept: false, remember: false)
    }

    public static func classifyListProbe(status: Int?, body: Data?, bodyTruncated: Bool = false) -> ListProbeResult {
        let req = ListProbeRequest(
            status: status.flatMap { UInt16(exactly: $0) },
            body: body.flatMap { String(data: $0, encoding: .utf8) },
            bodyTruncated: bodyTruncated
        )
        guard case .success(let dto) = self.dispatch(req, as: ProbeDTO.self) else { return .retry }
        switch dto.kind {
        case "needs_ready":
            guard let generation = dto.generation, let revision = dto.revision else { return .retry }
            return .needsReady(ListMeta(generation: generation, revision: revision, unreadTotal: dto.unreadTotal ?? 0))
        case "older": return .older
        case "locked": return .locked
        case "denied": return .denied
        default: return .retry
        }
    }

    public static func classifyReadyProbe(
        listMeta: ListMeta, status: Int?, body: Data?, bodyTruncated: Bool = false
    ) -> ProbeResult {
        let req = ReadyProbeRequest(
            listMeta: listMeta,
            status: status.flatMap { UInt16(exactly: $0) },
            body: body.flatMap { String(data: $0, encoding: .utf8) },
            bodyTruncated: bodyTruncated
        )
        guard case .success(let dto) = self.dispatch(req, as: ProbeDTO.self) else { return .retry }
        switch dto.kind {
        case "ready":
            guard let generation = dto.generation, let revision = dto.revision else { return .retry }
            return .ready(ListMeta(generation: generation, revision: revision, unreadTotal: dto.unreadTotal ?? 0))
        case "api_only": return .apiOnly
        case "locked": return .locked
        case "denied": return .denied
        default: return .retry
        }
    }

    public static func parseCollection(_ data: Data) -> CollectionPage? {
        guard let body = String(data: data, encoding: .utf8) else { return nil }
        return try? self.dispatch(ParseBodyRequest(op: "parse_collection", body: body), as: CollectionPage.self).get()
    }

    public static func parseChanges(_ data: Data) -> ChangesBatch? {
        guard let body = String(data: data, encoding: .utf8) else { return nil }
        return try? self.dispatch(ParseBodyRequest(op: "parse_changes", body: body), as: ChangesBatch.self).get()
    }

    public static func parseDetail(_ data: Data, expectedID: String) -> NoticeDetail? {
        guard let body = String(data: data, encoding: .utf8) else { return nil }
        return try? self.dispatch(ParseDetailRequest(body: body, expectedID: expectedID), as: NoticeDetail.self).get()
    }

    public static func parseOpenPath(_ path: String) -> OpenPath {
        guard case .success(let dto) = self.dispatch(ParseOpenPathRequest(path: path), as: OpenPathDTO.self) else {
            return .rejected
        }
        switch dto.kind {
        case "notice": return dto.id.map(OpenPath.notice(id:)) ?? .rejected
        case "history_list": return .historyList
        case "legacy": return dto.path.map(OpenPath.legacy(path:)) ?? .rejected
        default: return .rejected
        }
    }

    public static func backoffMs(
        consecutiveErrors: UInt32, minMs: UInt64, maxMs: UInt64, seed: UInt64? = nil, jitterPct: UInt8? = nil
    ) -> UInt64 {
        let req = BackoffRequest(consecutiveErrors: consecutiveErrors, minMs: minMs, maxMs: maxMs, seed: seed, jitterPct: jitterPct)
        return (try? self.dispatch(req, as: BackoffDTO.self).get().delayMs) ?? minMs
    }

    public static func bookStep(book: NoticeBook?, command: BookCommand) -> Result<BookStepOutcome, NoticeEngineError> {
        let req = BookStepRequest(book: book, command: BookCommandPayload(command))
        return self.dispatch(req, as: BookStepDTO.self).flatMap { dto in
            guard let effect = dto.effect.toBookEffect() else { return .failure(.decodeFailed) }
            return .success(BookStepOutcome(book: dto.book, effect: effect, dirty: dto.dirty))
        }
    }

    // MARK: - FFI Dispatch

    private static func dispatch<Req: Encodable, Res: Decodable>(
        _ request: Req, as type: Res.Type
    ) -> Result<Res, NoticeEngineError> {
        guard let input = try? JSONEncoder().encode(request) else { return .failure(.encodeFailed) }
        let responseData: Data = input.withUnsafeBytes { rawBuffer in
            let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress
            let raw = solstone_notice_dispatch_json(base, rawBuffer.count)
            defer { solstone_notice_free_bytes(raw) }
            guard let ptr = raw.ptr, raw.len > 0 else { return Data() }
            return Data(bytes: ptr, count: raw.len)
        }
        guard !responseData.isEmpty else { return .failure(.decodeFailed) }
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(OkEnvelope<Res>.self, from: responseData), envelope.ok {
            return .success(envelope.result)
        }
        if let err = try? decoder.decode(ErrEnvelope.self, from: responseData) {
            return .failure(.bridgeError(err.error))
        }
        return .failure(.decodeFailed)
    }
}

// MARK: - Wire Envelopes

private struct OkEnvelope<T: Decodable>: Decodable { let ok: Bool; let result: T }
private struct ErrEnvelope: Decodable { let ok: Bool; let error: String }
private struct DecideRequest: Encodable { let op = "decide"; let fact: NoticeEngine.Fact }
private struct ParseBodyRequest: Encodable { let op: String; let body: String }
private struct ParseOpenPathRequest: Encodable { let op = "parse_open_path"; let path: String }
private struct OpenPathDTO: Decodable { let kind: String; let id: String?; let path: String? }
private struct BackoffDTO: Decodable {
    let delayMs: UInt64
    enum CodingKeys: String, CodingKey { case delayMs = "delay_ms" }
}
private struct ParseDetailRequest: Encodable {
    let op = "parse_detail"; let body: String; let expectedID: String
    enum CodingKeys: String, CodingKey { case op, body, expectedID = "expected_id" }
}
private struct ListProbeRequest: Encodable {
    let op = "list_probe"; let status: UInt16?; let body: String?; let bodyTruncated: Bool
    enum CodingKeys: String, CodingKey { case op, status, body, bodyTruncated = "body_truncated" }
}
private struct ReadyProbeRequest: Encodable {
    let op = "ready_probe"; let listMeta: NoticeEngine.ListMeta; let status: UInt16?; let body: String?; let bodyTruncated: Bool
    enum CodingKeys: String, CodingKey { case op, listMeta = "list_meta", status, body, bodyTruncated = "body_truncated" }
}
private struct ProbeDTO: Decodable {
    let kind: String; let generation: String?; let revision: UInt64?; let unreadTotal: UInt64?
    enum CodingKeys: String, CodingKey { case kind, generation, revision, unreadTotal = "unread_total" }
}
private struct BackoffRequest: Encodable {
    let op = "backoff"; let consecutiveErrors: UInt32; let minMs: UInt64; let maxMs: UInt64; let seed: UInt64?; let jitterPct: UInt8?
    enum CodingKeys: String, CodingKey {
        case op, consecutiveErrors = "consecutive_errors", minMs = "min_ms", maxMs = "max_ms", seed, jitterPct = "jitter_pct"
    }
}
private struct BookStepRequest: Encodable {
    let op = "book_step"; let book: NoticeEngine.NoticeBook?; let command: BookCommandPayload
}

private struct BookCommandPayload: Encodable {
    let command: NoticeEngine.BookCommand
    init(_ command: NoticeEngine.BookCommand) { self.command = command }

    enum CodingKeys: String, CodingKey {
        case cmd, newScope = "new_scope", lens, page, maxDetailChecks = "max_detail_checks"
        case batch, detail, arrival, changeAlert = "change_alert", changeRevision = "change_revision"
        case id, expectedGeneration = "expected_generation", revision, osID = "os_id", activeOSIDs = "active_os_ids"
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self.command {
        case .applyPairingChange(let newScope):
            try c.encode("apply_pairing_change", forKey: .cmd); try c.encode(newScope, forKey: .newScope)
        case .applyLens(let lens):
            try c.encode("apply_lens", forKey: .cmd); try c.encode(lens, forKey: .lens)
        case .applySnapshot(let page, let lens, let maxDetailChecks):
            try c.encode("apply_snapshot", forKey: .cmd); try c.encode(page, forKey: .page)
            try c.encode(lens, forKey: .lens); try c.encode(maxDetailChecks, forKey: .maxDetailChecks)
        case .applyChanges(let batch, let lens):
            try c.encode("apply_changes", forKey: .cmd); try c.encode(batch, forKey: .batch); try c.encode(lens, forKey: .lens)
        case .applyDetail(let detail, let arrival, let changeAlert, let changeRevision, let lens):
            try c.encode("apply_detail", forKey: .cmd); try c.encode(detail, forKey: .detail)
            try c.encode(arrival, forKey: .arrival); try c.encode(changeAlert, forKey: .changeAlert)
            try c.encode(changeRevision, forKey: .changeRevision); try c.encode(lens, forKey: .lens)
        case .applyMissing(let id, let expectedGeneration, let revision, let lens):
            try c.encode("apply_missing", forKey: .cmd); try c.encode(id, forKey: .id)
            try c.encode(expectedGeneration, forKey: .expectedGeneration); try c.encode(revision, forKey: .revision); try c.encode(lens, forKey: .lens)
        case .applySealed(let id, let lens):
            try c.encode("apply_sealed", forKey: .cmd); try c.encode(id, forKey: .id); try c.encode(lens, forKey: .lens)
        case .markPosted(let id, let osID, let revision):
            try c.encode("mark_posted", forKey: .cmd); try c.encode(id, forKey: .id)
            try c.encode(osID, forKey: .osID); try c.encodeIfPresent(revision, forKey: .revision)
        case .reconcileActiveOSIDs(let activeOSIDs):
            try c.encode("reconcile_active_os_ids", forKey: .cmd); try c.encode(activeOSIDs, forKey: .activeOSIDs)
        case .advanceCursor(let revision):
            try c.encode("advance_cursor", forKey: .cmd); try c.encode(revision, forKey: .revision)
        }
    }
}

private struct BookStepDTO: Decodable {
    let book: NoticeEngine.NoticeBook
    let effect: BookEffectDTO
    let dirty: Bool
}

private struct BookEffectDTO: Decodable {
    let kind: String
    let clearOSIDs: [String]?
    let needDetailIDs: [String]?
    let moreDetailChecksPending: Bool?
    let needResnapshot: Bool?
    let fetchDetailIDs: [String]?
    let fetchDetails: [NoticeEngine.ChangeFetch]?
    let advanceCursor: UInt64?
    let effect: NoticeEngine.Effect?
    let clearOSID: String?
    let shouldPost: Bool?

    enum CodingKeys: String, CodingKey {
        case kind, clearOSIDs = "clear_os_ids", needDetailIDs = "need_detail_ids"
        case moreDetailChecksPending = "more_detail_checks_pending", needResnapshot = "need_resnapshot"
        case fetchDetailIDs = "fetch_detail_ids", fetchDetails = "fetch_details", advanceCursor = "advance_cursor"
        case effect, clearOSID = "clear_os_id", shouldPost = "should_post"
    }

    func toBookEffect() -> NoticeEngine.BookEffect? {
        switch self.kind {
        case "pairing": return .pairing(clearOSIDs: self.clearOSIDs ?? [])
        case "lens": return .lens(clearOSIDs: self.clearOSIDs ?? [])
        case "snapshot":
            return .snapshot(
                clearOSIDs: self.clearOSIDs ?? [], needDetailIDs: self.needDetailIDs ?? [],
                moreDetailChecksPending: self.moreDetailChecksPending ?? false, advanceCursor: self.advanceCursor
            )
        case "changes":
            return .changes(
                needResnapshot: self.needResnapshot ?? false, clearOSIDs: self.clearOSIDs ?? [],
                fetchDetailIDs: self.fetchDetailIDs ?? [], fetchDetails: self.fetchDetails ?? [],
                advanceCursor: self.advanceCursor
            )
        case "item":
            guard let effect = self.effect else { return nil }
            return .item(effect: effect, clearOSID: self.clearOSID, shouldPost: self.shouldPost ?? false)
        case "mark_posted": return .markPosted
        case "reconcile_active_os_ids": return .reconcileActiveOSIDs
        case "advance_cursor": return .advanceCursor
        default: return nil
        }
    }
}
