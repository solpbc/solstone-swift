// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import ImageIO
import Observation
import os

// MARK: - Wire models

/// One icon a tile package declares, as the journal's pin list reports it.
nonisolated struct TilePinIcon: Codable, Equatable, Sendable {
    let src: String
    let cid: String
    let contentType: String
    let sizes: String?
    let purpose: String?

    enum CodingKeys: String, CodingKey {
        case src
        case cid
        case contentType = "content_type"
        case sizes
        case purpose
    }
}

/// Where a pinned tile came from. Only the words for it are drawn; nothing else is.
nonisolated enum TilePinOrigin: Codable, Equatable, Sendable {
    case agent(label: String)
    case ownerFile
    case atprotoRecord(handleHint: String?)

    private enum CodingKeys: String, CodingKey {
        case kind
        case label
        case uri
        case handleHint = "handle_hint"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "agent":
            self = .agent(label: try container.decode(String.self, forKey: .label))
        case "owner_file":
            self = .ownerFile
        case "atproto_record":
            self = .atprotoRecord(handleHint: try container.decodeIfPresent(String.self, forKey: .handleHint))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "unknown pin origin")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .agent(let label):
            try container.encode("agent", forKey: .kind)
            try container.encode(label, forKey: .label)
        case .ownerFile:
            try container.encode("owner_file", forKey: .kind)
        case .atprotoRecord(let handleHint):
            try container.encode("atproto_record", forKey: .kind)
            try container.encodeIfPresent(handleHint, forKey: .handleHint)
        }
    }
}

/// One pinned tile: package metadata only. It carries no journal content.
nonisolated struct TilePin: Codable, Equatable, Identifiable, Sendable {
    let tileID: String
    let manifestCID: String
    let name: String
    let shortName: String?
    let themeColor: String?
    let backgroundColor: String?
    let icons: [TilePinIcon]
    let origin: TilePinOrigin
    let pinnedAtMs: Int64

    var id: String { self.tileID }

    /// The card's title: `short_name`, else `name`.
    var title: String {
        if let short = self.shortName?.trimmingCharacters(in: .whitespacesAndNewlines), !short.isEmpty {
            return short
        }
        return self.name
    }

    enum CodingKeys: String, CodingKey {
        case tileID = "tile_id"
        case manifestCID = "manifest_cid"
        case name
        case shortName = "short_name"
        case themeColor = "theme_color"
        case backgroundColor = "background_color"
        case icons
        case origin
        case pinnedAtMs = "pinned_at_ms"
    }

    init(
        tileID: String,
        manifestCID: String,
        name: String,
        shortName: String? = nil,
        themeColor: String? = nil,
        backgroundColor: String? = nil,
        icons: [TilePinIcon] = [],
        origin: TilePinOrigin,
        pinnedAtMs: Int64
    ) {
        self.tileID = tileID
        self.manifestCID = manifestCID
        self.name = name
        self.shortName = shortName
        self.themeColor = themeColor
        self.backgroundColor = backgroundColor
        self.icons = icons
        self.origin = origin
        self.pinnedAtMs = pinnedAtMs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.tileID = try container.decode(String.self, forKey: .tileID)
        self.manifestCID = try container.decode(String.self, forKey: .manifestCID)
        self.name = try container.decode(String.self, forKey: .name)
        self.shortName = try container.decodeIfPresent(String.self, forKey: .shortName)
        self.themeColor = try container.decodeIfPresent(String.self, forKey: .themeColor)
        self.backgroundColor = try container.decodeIfPresent(String.self, forKey: .backgroundColor)
        self.icons = try container.decodeIfPresent([TilePinIcon].self, forKey: .icons) ?? []
        self.origin = try container.decode(TilePinOrigin.self, forKey: .origin)
        self.pinnedAtMs = try container.decode(Int64.self, forKey: .pinnedAtMs)
    }
}

/// `GET /app/tiles/api/pins`.
nonisolated struct TilePinsSnapshot: Codable, Equatable, Sendable {
    let pinsRev: String
    let items: [TilePin]

    enum CodingKeys: String, CodingKey {
        case pinsRev = "pins_rev"
        case items
    }

    /// Valid tiles only, in the journal's order (`pinned_at_ms`, then id).
    var validItems: [TilePin] {
        self.items
            .filter { TileIdentifiers.isTileID($0.tileID) }
            .sorted { ($0.pinnedAtMs, $0.tileID) < ($1.pinnedAtMs, $1.tileID) }
    }
}

nonisolated enum TileIdentifiers {
    /// `tl_` and 24 lowercase hex digits.
    static func isTileID(_ value: String) -> Bool {
        guard value.hasPrefix("tl_") else { return false }
        let rest = value.dropFirst(3)
        return rest.count == 24 && rest.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// A base32 CIDv1 (`b` + lowercase base32), the only form the journal serves.
    static func isCID(_ value: String) -> Bool {
        guard value.count > 8, value.count <= 128, value.first == "b" else { return false }
        return value.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("2"..."7").contains($0) }
    }
}

// MARK: - Status

/// Whether the journal has tiles on, as `/api/system/status` says.
nonisolated enum TilesAvailability: Equatable, Sendable {
    /// No `tiles` capability, or no `tiles_pins_rev` field: tiles are dark.
    case off
    /// `tiles_pins_rev: null`: the registry can't be read right now. Keep what we have.
    case unreadable
    /// Tiles are on, at this pin revision.
    case on(String)
    /// The journal can't be reached. Keep what we have, drawn quieter.
    case unknown
}

/// The tiles half of a status response. Absent and `null` stay distinct.
nonisolated struct TilesStatusReading: Equatable, Sendable {
    let availability: TilesAvailability
    /// Passed through exactly as the journal sends it; home never interprets it.
    let dashboardLockRevision: String?
    /// The journal's pages can be told that nobody is looking at them.
    var pagesCanWait = false

    static func decode(_ data: Data) -> TilesStatusReading? {
        try? JSONDecoder().decode(Wire.self, from: data).reading
    }

    private struct Wire: Decodable {
        let reading: TilesStatusReading

        enum CodingKeys: String, CodingKey {
            case capabilities
            case tilesPinsRev = "tiles_pins_rev"
            case dashboardLockRevision = "dashboard_lock_revision"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let capabilities = (try? container.decodeIfPresent([String].self, forKey: .capabilities)) ?? nil
            let lock = Self.scalar(container, .dashboardLockRevision)
            let canWait = capabilities?.contains(JournalPreparation.capability) == true
            guard capabilities?.contains("tiles") == true, container.contains(.tilesPinsRev) else {
                self.reading = TilesStatusReading(availability: .off, dashboardLockRevision: lock, pagesCanWait: canWait)
                return
            }
            if try container.decodeNil(forKey: .tilesPinsRev) {
                self.reading = TilesStatusReading(availability: .unreadable, dashboardLockRevision: lock, pagesCanWait: canWait)
                return
            }
            let rev = try container.decode(String.self, forKey: .tilesPinsRev)
            self.reading = TilesStatusReading(availability: .on(rev), dashboardLockRevision: lock, pagesCanWait: canWait)
        }

        private static func scalar(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> String? {
            guard container.contains(key), (try? container.decodeNil(forKey: key)) == false else { return nil }
            if let string = try? container.decode(String.self, forKey: key) { return string }
            if let number = try? container.decode(Int64.self, forKey: key) { return String(number) }
            return nil
        }
    }
}

// MARK: - Requests

nonisolated enum TilePinsFetchResult: Equatable, Sendable {
    case loaded(TilePinsSnapshot)
    case notModified
    /// 404: the journal has no tiles routes. Tiles are dark.
    case off
    /// 403: tiles aren't available to this device right now. ⛔ Never a revoked pairing.
    case refused
    /// 503 `registry_corrupt`: keep the list we have.
    case registryCorrupt
    /// Anything else, a timeout included: keep the list we have.
    case failed
}

nonisolated enum TilePinSetResult: Equatable, Sendable {
    case done
    case off
    case refused
    case failed
}

nonisolated extension AuthenticatedHomeClient {
    static let maxTilePinsBodyBytes = 524_288
    /// The card draws an icon only up to this size.
    static let maxTileIconBytes = 262_144

    func fetchTilePins(localPort: Int, ifNoneMatch rev: String?, timeout: Duration = .seconds(5)) async -> TilePinsFetchResult {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/tiles/api/pins") else { return .failed }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let rev {
            request.setValue("\"\(rev)\"", forHTTPHeaderField: "If-None-Match")
        }
        do {
            let (data, code) = try await self.tilesRequest(request, timeout: timeout, maxBytes: Self.maxTilePinsBodyBytes)
            switch code {
            case 200:
                guard let snapshot = try? JSONDecoder().decode(TilePinsSnapshot.self, from: data) else { return .failed }
                return .loaded(snapshot)
            case 304: return .notModified
            case 404: return .off
            case 403: return .refused
            case 503:
                let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason_code"] as? String
                return reason == "registry_corrupt" ? .registryCorrupt : .failed
            default: return .failed
            }
        } catch {
            return .failed
        }
    }

    /// An icon's bytes, by CID, or nil. Over the card's cap is nil too.
    func fetchTileBlob(localPort: Int, cid: String, timeout: Duration = .seconds(5)) async -> Data? {
        guard (1...65535).contains(localPort),
              TileIdentifiers.isCID(cid),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/tiles/api/blobs/\(cid)") else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        guard let (data, code) = try? await self.tilesRequest(request, timeout: timeout, maxBytes: Self.maxTileIconBytes),
              code == 200 else { return nil }
        return data
    }

    func setTilePinned(localPort: Int, tileID: String, pinned: Bool, timeout: Duration = .seconds(5)) async -> TilePinSetResult {
        guard (1...65535).contains(localPort),
              TileIdentifiers.isTileID(tileID),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/tiles/api/tiles/\(tileID)/pin") else { return .failed }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"pinned":\#(pinned)}"#.utf8)
        guard let (_, code) = try? await self.tilesRequest(request, timeout: timeout, maxBytes: 65_536) else { return .failed }
        switch code {
        case 200: return .done
        case 404: return .off
        case 403: return .refused
        default: return .failed
        }
    }
}

// MARK: - Device storage

/// What this device keeps across a relaunch, for one pairing: the pin list and icon
/// bytes by CID. Package metadata only, in private storage excluded from backup.
nonisolated struct TilePinsRecord: Codable, Equatable, Sendable {
    let scope: String
    var pinsRev: String?
    var pins: [TilePin]
    var icons: [String: Data]
}

nonisolated struct TilePinsDiskStore: Sendable {
    let directory: URL

    static var standard: TilePinsDiskStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return TilePinsDiskStore(directory: base.appendingPathComponent("tiles", isDirectory: true))
    }

    private var file: URL { self.directory.appendingPathComponent("home-pins.json") }

    func load(scope: String) -> TilePinsRecord? {
        guard let data = try? Data(contentsOf: self.file),
              let record = try? JSONDecoder().decode(TilePinsRecord.self, from: data),
              record.scope == scope else { return nil }
        return record
    }

    func save(_ record: TilePinsRecord) {
        do {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
            var directory = self.directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            try JSONEncoder().encode(record).write(to: self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            Logger(subsystem: "app.solstone.swift", category: "tiles").error("pinned tiles not saved on this device")
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: self.file)
    }
}

// MARK: - Store

/// The tiles client: whether tiles are on, the pin list, icons, and unpin.
///
/// Home reads the pins. The tile view reads `availability`, `dashboardLockRevision`,
/// `pins` and `unpin(tileID:)` from here and runs no poller of its own.
@MainActor
@Observable
final class TilePinsStore {
    static let pollInterval: Duration = .seconds(30)

    let client: AuthenticatedHomeClient
    private let credentials: PairingCredentialStore
    private let disk: TilePinsDiskStore
    private let log = Logger(subsystem: "app.solstone.swift", category: "tiles")

    @ObservationIgnored var tileAccessLost: (() -> Void)?
    @ObservationIgnored var tileStatusUnavailable: (() -> Void)?
    private(set) var availability: TilesAvailability = .off
    private(set) var seenTilesOn = false
    private(set) var dashboardLockRevision: String?
    private var record: TilePinsRecord?
    private var identity: SharedSources.Identity?
    private var connection: SharedSources.Connection?
    private var homeVisible = false
    private var openJournals: Set<UUID> = []
    private var tileOpen = false
    /// A status read has answered for the current connection. Until then `.off` only means
    /// "not known yet", and the tile view asks once itself.
    private(set) var answered = false
    private var sceneActive = true
    private var generation = 0
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored var admitted: () -> Bool = { false }
    @ObservationIgnored private var debugLocked = false
    private var waitingLink: SharedSources.Connection?

    init(
        credentials: PairingCredentialStore,
        client: AuthenticatedHomeClient? = nil,
        disk: TilePinsDiskStore = .standard
    ) {
        self.credentials = credentials
        self.client = client ?? AuthenticatedHomeClient(pairingGeneration: { credentials.snapshot().pairingGeneration })
        self.disk = disk
        credentials.registerOnCredentialInvalidation { [weak self] in self?.forget() }
        credentials.registerOnCredentialReplacement { [weak self] in self?.forget() }
        credentials.registerOnNewPairing { [weak self] in self?.forget() }
    }

    /// The connection whose journal said its pages can wait to be looked at, while it is still
    /// the one in use. Nil until that journal has been read on it.
    var linkWhosePagesCanWait: SharedSources.Connection? {
        self.waitingLink.flatMap { self.isCurrent($0) ? $0 : nil }
    }

    // MARK: what home and the tile view read

    /// The pinned tiles to draw. Empty whenever tiles are dark.
    var pins: [TilePin] {
        guard self.isAdmitted, self.availability != .off, let record else { return [] }
        return record.pins
    }

    /// Whether home shows pinned tiles and per-device arranging.
    /// Off, unconfirmed, or unreachable with no stored pins keeps today's home unchanged.
    var tilesLit: Bool {
        guard self.isAdmitted else { return false }
        switch self.availability {
        case .off:
            return false
        case .on, .unreadable:
            return true
        case .unknown:
            return !(self.record?.pins.isEmpty ?? true)
        }
    }

    /// The journal can't be reached right now: cards stay, quieter.
    var isUnreachable: Bool {
        self.availability == .unknown
    }

    /// Whether the journal view should advertise `tile.open`. Stays true across
    /// transient offline reads after this pairing has seen tiles on, so tapping open
    /// offline reaches the offline state instead of claiming tiles are unsupported.
    var tilesAvailable: Bool {
        guard self.isAdmitted else { return false }
        switch self.availability {
        case .on, .unreadable:
            return true
        case .unknown:
            return self.seenTilesOn
        case .off:
            return false
        }
    }

    /// True when opening the journal or visiting `/app/tiles/` should re-read status.
    var needsTilesRecheck: Bool {
        switch self.availability {
        case .off, .unknown:
            return true
        case .on, .unreadable:
            return false
        }
    }

    func iconData(for pin: TilePin) -> Data? {
        guard let cid = TileIconChoice.preferredIcon(in: pin.icons)?.cid else { return nil }
        return self.record?.icons[cid]
    }

    // MARK: inputs

    func update(identity next: SharedSources.Identity?, connection link: SharedSources.Connection?) {
        guard !self.debugLocked else { return }
        let identityChanged = self.identity != next
        let linkChanged = self.connection != link
        if identityChanged || linkChanged {
            self.stopTasks()
        }
        if identityChanged {
            self.identity = next
            self.loadStored()
        }
        if linkChanged {
            self.connection = link
        }
        if link == nil, self.availability != .off {
            self.availability = .unknown
        }
        if link != nil, identityChanged || linkChanged {
            self.check()
        }
        self.schedulePolling()
    }

    func setHomeVisible(_ visible: Bool) {
        guard self.homeVisible != visible else { return }
        self.homeVisible = visible
        if visible { self.check() }
        self.schedulePolling()
    }

    /// Any open journal pane keeps status polling active even when `home` is hidden.
    func setJournalVisible(_ visible: Bool, id: UUID) {
        if visible {
            let wasEmpty = self.openJournals.isEmpty
            self.openJournals.insert(id)
            if wasEmpty || self.needsTilesRecheck {
                self.check()
            }
        } else {
            guard self.openJournals.remove(id) != nil else { return }
        }
        self.schedulePolling()
    }

    /// The tile view calls this while a tile is open, so a lock change still reaches it.
    func setTileOpen(_ open: Bool) {
        guard self.tileOpen != open else { return }
        self.tileOpen = open
        self.schedulePolling()
    }

    func setSceneActive(_ active: Bool) {
        guard self.sceneActive != active else { return }
        self.sceneActive = active
        if active { self.check() }
        self.schedulePolling()
    }

    /// The tile view's read: one status check now, waited for. No poller.
    func checkNow() async {
        // A read already under way may have started before what the caller needs to see.
        if let running = self.checkTask { await running.value }
        self.check()
        await self.checkTask?.value
    }

    /// The loopback port and pairing the tile view talks through, while they're current.
    var tileRoute: (port: Int, identity: String)? {
        guard let link = self.connection, self.isCurrent(link) else { return nil }
        return (link.port, Self.scope(for: link.identity))
    }

    /// One status read now, sharing the app's status request.
    func check() {
        guard !self.debugLocked,
              self.checkTask == nil,
              let link = self.connection,
              self.isCurrent(link) else { return }
        let gen = self.generation
        self.checkTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == gen { self.checkTask = nil } }
            await self.runCheck(link, generation: gen)
        }
    }

    func unpin(tileID: String) async -> TilePinSetResult {
        guard let link = self.connection, self.isCurrent(link), self.availability != .off else { return .failed }
        let result = await self.client.setTilePinned(localPort: link.port, tileID: tileID, pinned: false)
        guard self.isCurrent(link) else { return result }
        switch result {
        case .done:
            if var record = self.record {
                record.pins.removeAll { $0.tileID == tileID }
                record.pinsRev = nil
                self.store(record)
            }
            self.check()
        case .off:
            self.clearStored()
            self.seenTilesOn = false
            self.availability = .off
            self.tileAccessLost?()
        case .refused:
            self.tileAccessLost?()
            self.log.info("tiles refused this device for now; pairing unchanged")
        case .failed:
            break
        }
        return result
    }

    func forget() {
        guard !self.debugLocked else { return }
        self.stopTasks()
        self.identity = nil
        self.connection = nil
        self.clearStored()
        self.seenTilesOn = false
        self.availability = .off
        self.dashboardLockRevision = nil
        WebTileOpener.shared.forgetJournal()
    }

    // MARK: internals

    private var isAdmitted: Bool {
        if self.debugLocked { return true }
        return self.identity != nil && self.identity == self.currentIdentity && self.admitted()
    }

    private var currentIdentity: SharedSources.Identity? {
        let snapshot = self.credentials.snapshot()
        guard let credential = snapshot.pairingIdentity, let owner = snapshot.deviceOwnerID else { return nil }
        return SharedSources.Identity(credential: credential, owner: owner)
    }

    private var shouldPoll: Bool {
        self.connection != nil && self.sceneActive && (self.homeVisible || !self.openJournals.isEmpty || self.tileOpen) && !self.debugLocked
    }

    private func isCurrent(_ link: SharedSources.Connection) -> Bool {
        self.connection == link && link.identity == self.identity && link.identity == self.currentIdentity && self.admitted()
    }

    private static func scope(for identity: SharedSources.Identity) -> String {
        "\(identity.owner.uuidString)|\(identity.credential)"
    }

    private func loadStored() {
        guard let identity = self.identity else {
            self.record = nil
            self.seenTilesOn = false
            self.availability = .off
            return
        }
        self.record = self.disk.load(scope: Self.scope(for: identity)).map { loaded in
            var record = loaded
            record.icons = record.icons.filter { TileIconChoice.matchesCID($0.key, $0.value) }
            return record
        }
        // A stored list exists only after this journal advertised tiles to this pairing,
        // so it is drawn quieter until the journal answers.
        self.seenTilesOn = self.record != nil
        self.availability = self.record == nil ? .off : .unknown
    }

    private func store(_ record: TilePinsRecord) {
        self.record = record
        self.disk.save(record)
    }

    private func clearStored() {
        self.record = nil
        self.disk.clear()
    }

    private func stopTasks() {
        self.answered = false
        self.generation &+= 1
        self.pollTask?.cancel()
        self.pollTask = nil
        self.checkTask?.cancel()
        self.checkTask = nil
    }

    private func schedulePolling() {
        guard self.shouldPoll else {
            self.pollTask?.cancel()
            self.pollTask = nil
            return
        }
        guard self.pollTask == nil else { return }
        let gen = self.generation
        self.pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self, !Task.isCancelled, self.generation == gen, self.shouldPoll else { return }
                self.check()
            }
        }
    }

    private func runCheck(_ link: SharedSources.Connection, generation gen: Int) async {
        let response = try? await self.client.statusResponse(localPort: link.port)
        let reading = response.flatMap { data, code in code == 200 ? TilesStatusReading.decode(data) : nil }
        guard !Task.isCancelled, self.generation == gen, self.isCurrent(link) else { return }
        guard let reading else {
            if self.availability != .off { self.availability = .unknown }
            if response?.1 == 403 { self.tileAccessLost?() }
            else { self.tileStatusUnavailable?() }
            return
        }
        self.dashboardLockRevision = reading.dashboardLockRevision
        let waitingLink = reading.pagesCanWait ? link : nil
        if self.waitingLink != waitingLink { self.waitingLink = waitingLink }
        self.answered = true
        let opener = WebTileOpener.shared
        if opener.config?.tilePins === self {
            Self.notifyFlow(
                availability: reading.availability,
                lockRevision: reading.dashboardLockRevision,
                flow: opener.flow
            )
        }
        switch reading.availability {
        case .off, .unknown:
            // The first `off` clears what this device kept, so nothing stays behind.
            self.clearStored()
            self.seenTilesOn = false
            self.availability = .off
        case .unreadable:
            self.seenTilesOn = true
            self.availability = .unreadable
        case .on(let rev):
            self.seenTilesOn = true
            self.availability = .on(rev)
            await self.syncPins(link, revision: rev, generation: gen)
        }
    }

    static func notifyFlow(
        availability: TilesAvailability,
        lockRevision: String?,
        flow: WebTileOpenFlow
    ) {
        switch availability {
        case .off, .unknown:
            flow.tilesOff()
        case .on:
            flow.lockRevisionChanged(to: lockRevision)
            flow.verifyOpenTile()
        case .unreadable:
            flow.lockRevisionChanged(to: lockRevision)
        }
    }

    private func syncPins(_ link: SharedSources.Connection, revision rev: String, generation gen: Int) async {
        let identity = link.identity
        if let record = self.record, record.pinsRev == rev {
            await self.fetchMissingIcons(link, generation: gen)
            return
        }
        let result = await self.client.fetchTilePins(localPort: link.port, ifNoneMatch: self.record?.pinsRev)
        guard !Task.isCancelled, self.generation == gen, self.isCurrent(link) else { return }
        switch result {
        case .loaded(let snapshot):
            let pins = snapshot.validItems
            let keep = Set(pins.compactMap { TileIconChoice.preferredIcon(in: $0.icons)?.cid })
            let icons = (self.record?.icons ?? [:]).filter { keep.contains($0.key) }
            self.store(TilePinsRecord(scope: Self.scope(for: identity), pinsRev: snapshot.pinsRev, pins: pins, icons: icons))
            await self.fetchMissingIcons(link, generation: gen)
        case .notModified:
            break
        case .off:
            self.clearStored()
            self.seenTilesOn = false
            self.availability = .off
            self.tileAccessLost?()
        case .refused:
            self.tileAccessLost?()
            self.log.info("tiles refused this device for now; pairing unchanged")
        case .registryCorrupt, .failed:
            break
        }
    }

    private func fetchMissingIcons(_ link: SharedSources.Connection, generation gen: Int) async {
        guard let pins = self.record?.pins else { return }
        for pin in pins {
            guard let icon = TileIconChoice.preferredIcon(in: pin.icons),
                  self.record?.icons[icon.cid] == nil else { continue }
            guard let data = await self.client.fetchTileBlob(localPort: link.port, cid: icon.cid) else { continue }
            guard !Task.isCancelled, self.generation == gen, self.isCurrent(link), var record = self.record else { return }
            guard TileIconChoice.isDrawable(data), TileIconChoice.matchesCID(icon.cid, data) else {
                Logger(subsystem: "app.solstone.swift", category: "tiles").debug("A tile icon was refused: \(icon.cid, privacy: .public)")
                continue
            }
            record.icons[icon.cid] = data
            self.store(record)
        }
    }

    // MARK: tests and screenshots

    func waitForCheckForTesting() async {
        await self.checkTask?.value
    }

    var isPollingForTesting: Bool { self.pollTask != nil }

#if DEBUG
    func seedForUITest(availability: TilesAvailability, pins: [TilePin], icons: [String: Data]) {
        self.stopTasks()
        self.debugLocked = true
        self.availability = availability
        switch availability {
        case .on, .unreadable:
            self.seenTilesOn = true
        case .unknown:
            self.seenTilesOn = !pins.isEmpty
        case .off:
            self.seenTilesOn = false
        }
        self.record = TilePinsRecord(scope: "ui-test", pinsRev: nil, pins: pins, icons: icons)
    }
#endif
}

/// Which icon a card may draw, and whether its bytes are safe to draw.
nonisolated enum TileIconChoice {
    static let chipPoints = 34
    static let maxPixels = 1024
    static let drawableTypes: Set<String> = ["image/png", "image/jpeg", "image/webp"]

    /// A PNG, JPEG or WebP icon whose purpose is absent or `any`: the smallest at least
    /// twice the chip's size, else the largest.
    static func preferredIcon(in icons: [TilePinIcon]) -> TilePinIcon? {
        let usable = icons.filter {
            self.drawableTypes.contains($0.contentType.lowercased())
                && ($0.purpose == nil || $0.purpose?.split(separator: " ").contains("any") == true)
                && TileIdentifiers.isCID($0.cid)
        }
        guard !usable.isEmpty else { return nil }
        let target = self.chipPoints * 2
        let sized = usable.map { ($0, self.largestSide($0.sizes)) }
        if let fit = sized.filter({ ($0.1 ?? 0) >= target }).min(by: { ($0.1 ?? 0) < ($1.1 ?? 0) }) {
            return fit.0
        }
        return sized.max(by: { ($0.1 ?? 0) < ($1.1 ?? 0) })?.0
    }

    static func largestSide(_ sizes: String?) -> Int? {
        guard let sizes else { return nil }
        return sizes.split(separator: " ").compactMap { token -> Int? in
            let parts = token.lowercased().split(separator: "x")
            guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
            return max(w, h)
        }.max()
    }

    /// Within the byte cap and a raster the platform decoder reads at 1024 px or less.
    /// The SHA-256 digest a raw-codec CIDv1 names (`b` + lowercase base32 of `01 55 12 20` and 32
    /// digest bytes), or nil when `cid` isn't one.
    static func rawCIDDigest(_ cid: String) -> Data? {
        guard cid.first == "b" else { return nil }
        var out = Data()
        var buffer: UInt64 = 0
        var bits = 0
        for byte in cid.utf8.dropFirst() {
            let value: UInt64
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"): value = UInt64(byte - UInt8(ascii: "a"))
            case UInt8(ascii: "2")...UInt8(ascii: "7"): value = UInt64(byte - UInt8(ascii: "2") + 26)
            default: return nil
            }
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((buffer >> UInt64(bits)) & 0xFF))
                buffer &= (1 << UInt64(bits)) - 1
            }
        }
        let prefix = Data([0x01, 0x55, 0x12, 0x20])
        guard out.count == prefix.count + 32, out.prefix(prefix.count) == prefix else { return nil }
        return out.suffix(32)
    }

    /// True when `data` is the blob `cid` names. An icon that fails this is neither stored nor drawn.
    static func matchesCID(_ cid: String, _ data: Data) -> Bool {
        guard let digest = self.rawCIDDigest(cid) else { return false }
        return Data(SHA256.hash(data: data)) == digest
    }

    static func isDrawable(_ data: Data) -> Bool {
        guard data.count <= AuthenticatedHomeClient.maxTileIconBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "org.webmproject.webp"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return false }
        return width > 0 && height > 0 && width <= self.maxPixels && height <= self.maxPixels
    }
}
