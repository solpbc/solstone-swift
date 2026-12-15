// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import CryptoKit
import Foundation
import SolstoneSPL
import XCTest

private nonisolated final class TilesStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(self.request)
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        } catch {
            self.client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// A synthetic journal: what status and the tiles routes answer, and what was asked.
private nonisolated final class FakeTilesJournal: @unchecked Sendable {
    private let lock = NSLock()
    private var _status: Data
    private var _statusCode = 200
    private var _pinsCode = 200
    private var _pinsBody = Data()
    private var _pinsRev = ""
    private var _pinCode = 200
    private var _blob = TilePinsTests.iconPNG
    private var _requests: [URLRequest] = []

    init(status: String) {
        self._status = Data(status.utf8)
    }

    var requests: [URLRequest] { self.lock.withLock { self._requests } }
    func paths() -> [String] { self.requests.compactMap { $0.url?.path } }
    func setStatus(_ json: String, code: Int = 200) { self.lock.withLock { self._status = Data(json.utf8); self._statusCode = code } }
    func setPins(_ json: String, rev: String, code: Int = 200) {
        self.lock.withLock { self._pinsBody = Data(json.utf8); self._pinsRev = rev; self._pinsCode = code }
    }
    func setPinsCode(_ code: Int, body: String = "") { self.lock.withLock { self._pinsCode = code; self._pinsBody = Data(body.utf8) } }
    func setPinCode(_ code: Int) { self.lock.withLock { self._pinCode = code } }
    func setBlob(_ data: Data) { self.lock.withLock { self._blob = data } }

    func answer(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        self.lock.withLock {
            self._requests.append(request)
            let url = request.url!
            func reply(_ code: Int, _ body: Data, _ headers: [String: String] = [:]) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!, body)
            }
            switch url.path {
            case "/api/system/status":
                return reply(self._statusCode, self._status)
            case "/app/tiles/api/pins":
                if self._pinsCode == 200,
                   request.value(forHTTPHeaderField: "If-None-Match") == "\"\(self._pinsRev)\"" {
                    return reply(304, Data(), ["ETag": "\"\(self._pinsRev)\""])
                }
                return reply(self._pinsCode, self._pinsBody, ["ETag": "\"\(self._pinsRev)\""])
            case let path where path.hasPrefix("/app/tiles/api/blobs/"):
                return reply(200, self._blob)
            case let path where path.hasPrefix("/app/tiles/api/tiles/") && path.hasSuffix("/pin"):
                return reply(self._pinCode, Data(#"{"tile_id":"x","pinned":false,"pins_rev":null}"#.utf8))
            default:
                return reply(404, Data())
            }
        }
    }
}

nonisolated final class TilePinsTests: XCTestCase {
    // MARK: fixtures

    static let rev1 = String(repeating: "1", count: 64)
    static let rev2 = String(repeating: "2", count: 64)

    /// A 2×2 PNG.
    static let iconPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR4nGP43mMMRAwQCgAzBgbZYiAIigAAAABJRU5ErkJggg==")!
    /// Another 2×2 PNG, a different colour.
    static let otherPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR4nGPgOiEHRAwQCgAZ/gPBqzAfUgAAAABJRU5ErkJggg==")!
    /// The CID the journal serves `iconPNG` by.
    static let iconCID = rawCID(iconPNG)

    /// `b` + lowercase base32 of `01 55 12 20` and the SHA-256 of `data`.
    static func rawCID(_ data: Data) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var out = "b"
        var buffer = 0
        var bits = 0
        for byte in Data([0x01, 0x55, 0x12, 0x20]) + Data(SHA256.hash(data: data)) {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(alphabet[(buffer >> bits) & 31])
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    static func status(tiles: String?, lock: String? = nil) -> String {
        var fields = [#""version":{"current":"2.0.102"}"#, #""sources_rev":"abc""#]
        fields.append(tiles == nil ? #""capabilities":["shared_sources"]"# : #""capabilities":["shared_sources","tiles"]"#)
        if let tiles { fields.append(#""tiles_pins_rev":\#(tiles)"#) }
        if let lock { fields.append(#""dashboard_lock_revision":\#(lock)"#) }
        return "{" + fields.joined(separator: ",") + "}"
    }

    static let threePins = """
    {
      "pins_rev": "\(rev1)",
      "items": [
        {"tile_id":"tl_000000000000000000000002","manifest_cid":"bafyreiaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"gib the cat","theme_color":"#F2C14E","background_color":"#1F3A5F","origin":{"kind":"owner_file"},"pinned_at_ms":20,"has_pending_update":false,"has_wasm_asset":false},
        {"tile_id":"tl_000000000000000000000001","manifest_cid":"bafyreibbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","name":"who i talked with this month","icons":[{"src":"icon.png","cid":"\(iconCID)","content_type":"image/png","sizes":"128x128"}],"origin":{"kind":"agent","label":"Claude"},"pinned_at_ms":10,"has_pending_update":true,"has_wasm_asset":false},
        {"tile_id":"tl_000000000000000000000003","manifest_cid":"bafyreidddddddddddddddddddddddddddddddddddddddddddddddddddd","name":"minesweeper","short_name":"mines","origin":{"kind":"atproto_record","uri":"at://did:plc:abc/app.tile/1","handle_hint":"alice.example.com"},"pinned_at_ms":30,"has_pending_update":false,"has_wasm_asset":true}
      ]
    }
    """

    private var disk: TilePinsDiskStore!

    override func setUp() {
        super.setUp()
        self.disk = TilePinsDiskStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("tile-pins-tests-\(UUID().uuidString)", isDirectory: true))
    }

    override func tearDown() {
        TilesStubURLProtocol.handler = nil
        try? FileManager.default.removeItem(at: self.disk.directory)
        super.tearDown()
    }

    private static func client(_ journal: FakeTilesJournal) -> AuthenticatedHomeClient {
        TilesStubURLProtocol.handler = { journal.answer($0) }
        return AuthenticatedHomeClient(sessionFactory: { _ in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [TilesStubURLProtocol.self]
            return URLSession(configuration: config)
        })
    }

    @MainActor
    private func pairedConfig() throws -> (AppConfig, PairingCredentialStore, SharedSources.Identity) {
        let pairing = StoredPairing(
            instanceID: "inst-1",
            homeLabel: "home",
            relayEndpoint: "wss://127.0.0.1:8080",
            fingerprint: String(repeating: "a", count: 64),
            clientCertPEM: CertlessTrustConstants.leafPEM,
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .enrolled(deviceToken: "tok", expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8080, scope: "")],
            pairedAt: Date()
        )
        let confirmationStore = JournalSendConfirmationStore(
            loadRecord: { nil }, saveRecord: { _ in }, deleteRecord: {},
            loadMarker: { false }, saveMarker: {}, deleteMarker: {}
        )
        let credStore = PairingCredentialStore(
            confirmationStore: confirmationStore,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )
        let config = AppConfig(confirmationStore: confirmationStore, store: credStore)
        let identity = try XCTUnwrap(config.sharedSources.currentIdentity)
        return (config, credStore, identity)
    }

    @MainActor
    private func makeStore(_ journal: FakeTilesJournal) throws -> (TilePinsStore, AppConfig, PairingCredentialStore, SharedSources.Connection) {
        let (config, credStore, identity) = try self.pairedConfig()
        let store = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        store.admitted = { true }
        return (store, config, credStore, SharedSources.Connection(identity: identity, port: 8080, epoch: 1))
    }

    @MainActor
    private func connect(_ store: TilePinsStore, _ link: SharedSources.Connection) async {
        store.update(identity: link.identity, connection: link)
        await store.waitForCheckForTesting()
    }

    @MainActor
    private func recheck(_ store: TilePinsStore) async {
        store.check()
        await store.waitForCheckForTesting()
    }

    // MARK: E1 / G: the status decode keeps absent and null apart

    func testStatusDecodeKeepsAbsentNullAndValueDistinct() throws {
        // No `tiles` capability: off, however the field reads.
        XCTAssertEqual(TilesStatusReading.decode(Data(Self.status(tiles: nil).utf8))?.availability, .off)
        let notListed = #"{"capabilities":["shared_sources"],"tiles_pins_rev":"\#(Self.rev1)"}"#
        XCTAssertEqual(TilesStatusReading.decode(Data(notListed.utf8))?.availability, .off)
        // Listed but the field is absent: off.
        let absent = #"{"capabilities":["tiles"]}"#
        XCTAssertEqual(TilesStatusReading.decode(Data(absent.utf8))?.availability, .off)
        // The contract's corrupt-registry vector: listed, and null.
        XCTAssertEqual(TilesStatusReading.decode(Data(Self.status(tiles: "null").utf8))?.availability, .unreadable)
        // A value.
        XCTAssertEqual(TilesStatusReading.decode(Data(Self.status(tiles: "\"\(Self.rev1)\"").utf8))?.availability, .on(Self.rev1))
        // Unreadable status is nil, which the store maps to `unknown`.
        XCTAssertNil(TilesStatusReading.decode(Data("not json".utf8)))
    }

    func testStatusPassesTheLockRevisionThroughUntouched() {
        XCTAssertNil(TilesStatusReading.decode(Data(Self.status(tiles: "\"\(Self.rev1)\"").utf8))?.dashboardLockRevision)
        XCTAssertEqual(TilesStatusReading.decode(Data(Self.status(tiles: "\"\(Self.rev1)\"", lock: "\"r7\"").utf8))?.dashboardLockRevision, "r7")
        XCTAssertEqual(TilesStatusReading.decode(Data(Self.status(tiles: "null", lock: "12").utf8))?.dashboardLockRevision, "12")
        XCTAssertNil(TilesStatusReading.decode(Data(Self.status(tiles: "\"\(Self.rev1)\"", lock: "null").utf8))?.dashboardLockRevision)
    }

    func testContractPinsVectorAndEveryOriginDecode() throws {
        // `pins_200` from the journal's contract vectors.
        let vector = #"{"items":[],"pins_rev":"4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"}"#
        let empty = try JSONDecoder().decode(TilePinsSnapshot.self, from: Data(vector.utf8))
        XCTAssertEqual(empty.pinsRev, "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945")
        XCTAssertTrue(empty.items.isEmpty)

        let snapshot = try JSONDecoder().decode(TilePinsSnapshot.self, from: Data(Self.threePins.utf8))
        let pins = snapshot.validItems
        XCTAssertEqual(pins.map(\.tileID), ["tl_000000000000000000000001", "tl_000000000000000000000002", "tl_000000000000000000000003"])
        XCTAssertEqual(pins[0].origin, .agent(label: "Claude"))
        XCTAssertEqual(pins[1].origin, .ownerFile)
        XCTAssertEqual(pins[2].origin, .atprotoRecord(handleHint: "alice.example.com"))
        XCTAssertEqual(pins[2].title, "mines")
        XCTAssertEqual(TileIconChoice.preferredIcon(in: pins[0].icons)?.cid, Self.iconCID)
    }

    // MARK: E2: the card draws package metadata only

    @MainActor
    func testCardWordsComeFromTheOriginAndOfflineReplacesThem() {
        XCTAssertEqual(HomePinnedTileCard.originLine(.agent(label: "Claude")), AppStrings.ios_home_tile_origin_agent("Claude"))
        XCTAssertEqual(HomePinnedTileCard.originLine(.ownerFile), AppStrings.ios_home_tile_origin_file())
        XCTAssertEqual(HomePinnedTileCard.originLine(.atprotoRecord(handleHint: "alice.example.com")), AppStrings.ios_home_tile_origin_record("alice.example.com"))
        XCTAssertEqual(HomePinnedTileCard.originLine(.atprotoRecord(handleHint: nil)), AppStrings.ios_home_tile_origin_record_nohandle())
        let pin = TilePin(tileID: "tl_000000000000000000000001", manifestCID: "bafyreib", name: "a name", origin: .ownerFile, pinnedAtMs: 1)
        XCTAssertEqual(HomePinnedTileCard.spokenLabel(for: pin, offline: false),
                       AppStrings.joinedComma(["a name", AppStrings.ios_home_tile_a11y_kind(), AppStrings.ios_home_tile_origin_file()]))
        XCTAssertEqual(HomePinnedTileCard.spokenLabel(for: pin, offline: true),
                       AppStrings.joinedComma(["a name", AppStrings.ios_home_tile_a11y_kind(), AppStrings.ios_home_tile_offline()]))
    }

    func testLetterChipUsesPackageColorsOnlyAtFourAndAHalfToOne() {
        if case .neutral = TileLetterChipColors.resolve(background: "#1F3A5F", ink: "#F2C14E") { XCTFail("high-contrast pair fell back") }
        XCTAssertEqual(TileLetterChipColors.resolve(background: "#DDDDDD", ink: "#CCCCCC"), .neutral)
        XCTAssertEqual(TileLetterChipColors.resolve(background: "#000", ink: nil), .neutral)
        XCTAssertEqual(TileLetterChipColors.resolve(background: "red", ink: "#FFFFFF"), .neutral)
        XCTAssertEqual(TileLetterChipColors.contrast((0, 0, 0), (1, 1, 1)), 21, accuracy: 0.01)
    }

    func testIconChoiceIsRasterOnlyAndCapped() {
        let svg = TilePinIcon(src: "i.svg", cid: "bafkreisvgsvgsvgsvg", contentType: "image/svg+xml", sizes: "any", purpose: nil)
        let mask = TilePinIcon(src: "m.png", cid: "bafkreimaskmaskmask", contentType: "image/png", sizes: "512x512", purpose: "maskable")
        let small = TilePinIcon(src: "s.png", cid: "bafkreismallsmall", contentType: "image/png", sizes: "48x48", purpose: nil)
        let fit = TilePinIcon(src: "f.webp", cid: "bafkreifitfitfit", contentType: "image/webp", sizes: "96x96", purpose: "any")
        let big = TilePinIcon(src: "b.jpg", cid: "bafkreibigbigbig", contentType: "image/jpeg", sizes: "512x512", purpose: nil)
        XCTAssertNil(TileIconChoice.preferredIcon(in: [svg, mask]))
        XCTAssertEqual(TileIconChoice.preferredIcon(in: [svg, small, big, fit])?.cid, "bafkreifitfitfit")
        XCTAssertEqual(TileIconChoice.preferredIcon(in: [small])?.cid, "bafkreismallsmall")
        XCTAssertTrue(TileIconChoice.isDrawable(Self.iconPNG))
        XCTAssertFalse(TileIconChoice.isDrawable(Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8)))
        XCTAssertFalse(TileIconChoice.isDrawable(Data(count: AuthenticatedHomeClient.maxTileIconBytes + 1)))
    }

    // MARK: E1: each device keeps its own order

    private static func item(_ route: SourceRoute) -> HomeDeckItem {
        HomeDeckItem(route: route, source: Source(id: route.id, displayName: route.id, kind: .observer, state: .active, isJournalPaired: true, activeSubtext: "", attention: nil, pendingStatus: .nonePending))
    }

    private static func pin(_ n: Int) -> TilePin {
        TilePin(tileID: String(format: "tl_%024d", n), manifestCID: "bafyreib", name: "tile \(n)", origin: .ownerFile, pinnedAtMs: Int64(n))
    }

    func testOrderMergeDefaultsSavedRankNewPinsUnpinsAndFoldChanges() {
        let audio = Self.item(.audio), screen = Self.item(.screencast), location = Self.item(.location)
        let p1 = Self.pin(1), p2 = Self.pin(2), p3 = Self.pin(3)

        // Nothing arranged: sources in today's order, then pins in the journal's order.
        XCTAssertEqual(HomeDeckOrder.apply(saved: [], sources: [audio, screen], pins: [p1, p2]).map(\.key),
                       [.source(audio.source.id), .source(screen.source.id), .tile(p1.tileID), .tile(p2.tileID)])

        // A saved ranking sorts what is on the grid now.
        let saved: [HomeCardKey] = [.tile(p2.tileID), .source(screen.source.id), .tile(p1.tileID), .source(audio.source.id)]
        XCTAssertEqual(HomeDeckOrder.apply(saved: saved, sources: [audio, screen], pins: [p1, p2]).map(\.key), saved)

        // A new pin goes after every other card.
        XCTAssertEqual(HomeDeckOrder.apply(saved: saved, sources: [audio, screen], pins: [p1, p2, p3]).map(\.key).last, .tile(p3.tileID))

        // An unpinned tile just leaves; a key no longer on the grid is skipped.
        XCTAssertEqual(HomeDeckOrder.apply(saved: saved, sources: [audio, screen], pins: [p1]).map(\.key),
                       [.source(screen.source.id), .tile(p1.tileID), .source(audio.source.id)])

        // A source the fold promoted back keeps its default place after its default neighbour.
        XCTAssertEqual(HomeDeckOrder.apply(saved: saved, sources: [audio, location, screen], pins: [p1, p2]).map(\.key),
                       [.tile(p2.tileID), .source(screen.source.id), .tile(p1.tileID), .source(audio.source.id), .source(location.source.id)])

        // Tiles off: no tile keys reach the grid even though the saved order names them.
        XCTAssertEqual(HomeDeckOrder.apply(saved: saved, sources: [audio, screen], pins: []).map(\.key),
                       [.source(screen.source.id), .source(audio.source.id)])
    }

    func testMovesDropsAndPositions() {
        let cards = HomeDeckOrder.apply(saved: [], sources: [Self.item(.audio)], pins: [Self.pin(1), Self.pin(2)])
        let keys = cards.map(\.key)
        XCTAssertNil(HomeDeckOrder.moving(keys[0], by: -1, in: cards))
        XCTAssertNil(HomeDeckOrder.moving(keys[2], by: 1, in: cards))
        XCTAssertEqual(HomeDeckOrder.moving(keys[1], by: -1, in: cards), [keys[1], keys[0], keys[2]])
        XCTAssertEqual(HomeDeckOrder.dropping(keys[2], onto: keys[0], in: cards), [keys[2], keys[0], keys[1]])
        XCTAssertEqual(HomeDeckOrder.dropping(keys[0], onto: keys[2], in: cards), [keys[1], keys[2], keys[0]])
        XCTAssertNil(HomeDeckOrder.dropping(keys[0], onto: keys[0], in: cards))
        XCTAssertEqual(HomeDeckOrder.position(of: keys[2], in: keys)?.position, 3)
        XCTAssertEqual(HomeDeckOrder.position(of: keys[2], in: keys)?.count, 3)
        XCTAssertEqual(HomeCardKey(rawValue: "tile:tl_000000000000000000000001"), .tile("tl_000000000000000000000001"))
        XCTAssertNil(HomeCardKey(rawValue: "tile:../../etc"))
        XCTAssertEqual(HomeCardKey(rawValue: "source:audio"), .source("audio"))
    }

    @MainActor
    func testSavedOrderIsPerPairingScope() {
        let suite = "tile-order-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HomeDeckOrderStore(defaults: defaults)
        let a = SharedSources.Identity(credential: "cred-a", owner: UUID())
        let b = SharedSources.Identity(credential: "cred-b", owner: UUID())
        store.save([.source("audio"), .tile("tl_000000000000000000000001")], scope: HomeDeckOrderStore.scope(for: a))
        XCTAssertEqual(store.load(scope: HomeDeckOrderStore.scope(for: a)), [.source("audio"), .tile("tl_000000000000000000000001")])
        XCTAssertEqual(store.load(scope: HomeDeckOrderStore.scope(for: b)), [])
        XCTAssertFalse(HomeDeckOrderStore.scope(for: a).contains("cred-a"))
    }

    // MARK: the client against a synthetic journal

    @MainActor
    func testPinsSyncUsesIfNoneMatchAnd304ChangesNothing() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, _, link) = try self.makeStore(journal)

        await self.connect(store, link)
        XCTAssertEqual(store.availability, .on(Self.rev1))
        XCTAssertEqual(store.pins.count, 3)
        XCTAssertNil(journal.requests.first { $0.url?.path == "/app/tiles/api/pins" }?.value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertNotNil(store.iconData(for: store.pins[0]), "the icon is fetched once by CID")
        XCTAssertNil(store.iconData(for: store.pins[1]))

        // Same revision: no pins request at all.
        let pinsReads = journal.paths().filter { $0 == "/app/tiles/api/pins" }.count
        await self.recheck(store)
        XCTAssertEqual(journal.paths().filter { $0 == "/app/tiles/api/pins" }.count, pinsReads)
        XCTAssertEqual(journal.paths().filter { $0.hasPrefix("/app/tiles/api/blobs/") }.count, 1)

        // The revision moved but the list matches what we hold: 304 keeps it.
        journal.setStatus(Self.status(tiles: "\"\(Self.rev2)\""))
        await self.recheck(store)
        let conditional = journal.requests.last { $0.url?.path == "/app/tiles/api/pins" }
        XCTAssertEqual(conditional?.value(forHTTPHeaderField: "If-None-Match"), "\"\(Self.rev1)\"")
        XCTAssertEqual(store.pins.count, 3)
    }

    @MainActor
    func testAFailedStatusCheckCannotBeOverruledByAnOlderSuccess() async throws {
        for window in TileStatusWindow.allCases {
            for code in [0, 200, 403, 503] {
                let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\"", lock: "\"off\""))
                journal.setPins(Self.threePins, rev: Self.rev1)
                let (store, config, _, link) = try self.makeStore(journal)
                defer { withExtendedLifetime(config) {} }
                await self.connect(store, link)
                let result = await exerciseStatusPoll(window) { flow in
                    store.tileStatusUnavailable = { flow.statusUnavailable() }
                    store.tileAccessLost = { flow.tilesOff() }
                    if code == 0 { TilesStubURLProtocol.handler = { _ in throw URLError(.timedOut) } }
                    else { journal.setStatus("{", code: code) }
                    await store.checkNow()
                }
                if window.openingTile, code != 403 {
                    XCTAssertEqual(result.result, .unavailable(reason: "journal_offline"))
                }
                let notice = code != 403 && window != .dashboard && window != .active
                XCTAssertEqual(result.notices, notice ? [.offline] : [])
                XCTAssertEqual(result.visible, window == .active && code != 403)
                XCTAssertEqual(result.presentations, window.hasPriorTile ? 1 : 0)
                XCTAssertEqual(result.reads, window.renewing ? 1 : 0)
                XCTAssertEqual(result.releases, window.mintsLateID ? 1 : 0)
                XCTAssertEqual(store.pins.count, 3)
                XCTAssertTrue(store.isUnreachable)
            }
        }
    }

    @MainActor
    func testPinLossReachesAnOpeningWithoutASwiftUIView() async throws {
        for code in [403, 404] {
            for unpin in [true, false] {
                let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
                journal.setPins(Self.threePins, rev: Self.rev1)
                let (store, config, _, link) = try self.makeStore(journal)
                await self.connect(store, link)
                var losses = 0
                store.tileAccessLost = { losses += 1 }
                if unpin {
                    journal.setPinCode(code)
                    _ = await store.unpin(tileID: "tl_000000000000000000000001")
                } else {
                    journal.setStatus(Self.status(tiles: "\"\(Self.rev2)\""))
                    journal.setPinsCode(code)
                    await self.recheck(store)
                }
                XCTAssertEqual(losses, 1)
                XCTAssertTrue(config.isPaired)
            }
        }
    }

    @MainActor
    func testRefusedTilesRequestsNeverUnpair() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, config, credStore, link) = try self.makeStore(journal)
        await self.connect(store, link)
        XCTAssertEqual(store.pins.count, 3)

        // A 403 on the pin list: tiles unavailable now, list and pairing untouched.
        journal.setStatus(Self.status(tiles: "\"\(Self.rev2)\""))
        journal.setPinsCode(403)
        await self.recheck(store)
        XCTAssertEqual(store.pins.count, 3)
        XCTAssertNotNil(credStore.snapshot().pairing)
        XCTAssertTrue(config.isPaired)
        XCTAssertNotNil(config.sharedSources.currentIdentity)

        // A 403 on unpin: refused, still paired, still listed.
        journal.setPinCode(403)
        let result = await store.unpin(tileID: "tl_000000000000000000000001")
        XCTAssertEqual(result, .refused)
        XCTAssertEqual(store.pins.count, 3)
        XCTAssertNotNil(credStore.snapshot().pairing)
        XCTAssertTrue(config.isPaired)
    }

    @MainActor
    func testCorruptRegistryAndNullRevisionKeepTheLocalList() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, _, link) = try self.makeStore(journal)
        await self.connect(store, link)

        // `/pins` answers 503 registry_corrupt: keep the list.
        journal.setStatus(Self.status(tiles: "\"\(Self.rev2)\""))
        journal.setPinsCode(503, body: #"{"error":"x","reason_code":"registry_corrupt","detail":""}"#)
        await self.recheck(store)
        XCTAssertEqual(store.pins.count, 3)

        // Status says `tiles_pins_rev: null`: unreadable, keep the list.
        journal.setStatus(Self.status(tiles: "null"))
        await self.recheck(store)
        XCTAssertEqual(store.availability, .unreadable)
        XCTAssertEqual(store.pins.count, 3)
    }

    @MainActor
    func testUnpinRemovesTheCardAndRechecks() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, _, link) = try self.makeStore(journal)
        await self.connect(store, link)
        // The journal's list after the unpin, as the follow-up check reads it.
        let full = try JSONDecoder().decode(TilePinsSnapshot.self, from: Data(Self.threePins.utf8))
        let after = TilePinsSnapshot(pinsRev: Self.rev2, items: full.items.filter { $0.tileID != "tl_000000000000000000000002" })
        journal.setPins(String(decoding: try JSONEncoder().encode(after), as: UTF8.self), rev: Self.rev2)
        journal.setStatus(Self.status(tiles: "\"\(Self.rev2)\""))
        let result = await store.unpin(tileID: "tl_000000000000000000000002")
        XCTAssertEqual(result, .done)
        XCTAssertEqual(store.pins.map(\.tileID), ["tl_000000000000000000000001", "tl_000000000000000000000003"])
        await store.waitForCheckForTesting()
        XCTAssertEqual(store.availability, .on(Self.rev2))
        XCTAssertEqual(store.pins.map(\.tileID), ["tl_000000000000000000000001", "tl_000000000000000000000003"])
        let put = journal.requests.first { $0.httpMethod == "PUT" }
        XCTAssertEqual(put?.url?.path, "/app/tiles/api/tiles/tl_000000000000000000000002/pin")
    }

    // MARK: E4: offline, cards stay quieter, across a relaunch

    /// One (bytes, CID) pair computed outside every app (Python `hashlib` and `base64.b32encode`).
    func testIconCIDCheckReadsAnIndependentVector() {
        let bytes = Data("solstone tile icon cid vector 1".utf8)
        let raw = "bafkreiamwkjl4g2rn2cjsj7jc7ibor3fld6soilu2dr6su2xdgileu5mva"
        let dagCBOR = "bafyreiamwkjl4g2rn2cjsj7jc7ibor3fld6soilu2dr6su2xdgileu5mva"
        XCTAssertTrue(TileIconChoice.matchesCID(raw, bytes))
        XCTAssertEqual(Self.rawCID(bytes), raw)
        var changed = bytes
        changed[0] ^= 1
        XCTAssertFalse(TileIconChoice.matchesCID(raw, changed))
        XCTAssertFalse(TileIconChoice.matchesCID(dagCBOR, bytes))
        XCTAssertFalse(TileIconChoice.matchesCID(String(raw.dropLast(4)), bytes))
        XCTAssertFalse(TileIconChoice.matchesCID("bafkrei!!", bytes))
    }

    @MainActor
    func testAnIconWhoseBytesAreNotItsCIDIsNeitherKeptNorStored() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        // Another drawable PNG, served under the first one's CID.
        journal.setBlob(Self.otherPNG)
        XCTAssertTrue(TileIconChoice.isDrawable(Self.otherPNG))
        let (store, _, credStore, link) = try self.makeStore(journal)
        await self.connect(store, link)
        XCTAssertEqual(journal.paths().filter { $0.hasPrefix("/app/tiles/api/blobs/") }.count, 1)
        let iconPin = try XCTUnwrap(store.pins.first { !$0.icons.isEmpty })
        XCTAssertNil(store.iconData(for: iconPin))

        // Nothing was written for it either: a relaunch has no icon to draw.
        let relaunched = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        relaunched.admitted = { true }
        relaunched.update(identity: link.identity, connection: nil)
        let kept = try XCTUnwrap(relaunched.pins.first { !$0.icons.isEmpty })
        XCTAssertNil(relaunched.iconData(for: kept))
    }

    @MainActor
    func testAStoredIconWhoseBytesAreNotItsCIDIsNotRestored() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, credStore, link) = try self.makeStore(journal)
        await self.connect(store, link)
        let iconPin = try XCTUnwrap(store.pins.first { !$0.icons.isEmpty })
        XCTAssertNotNil(store.iconData(for: iconPin))

        // The kept record now holds other bytes under that CID.
        let file = self.disk.directory.appendingPathComponent("home-pins.json")
        var record = try JSONDecoder().decode(TilePinsRecord.self, from: Data(contentsOf: file))
        record.icons[Self.iconCID] = Self.otherPNG
        self.disk.save(record)

        let relaunched = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        relaunched.admitted = { true }
        relaunched.update(identity: link.identity, connection: nil)
        let kept = try XCTUnwrap(relaunched.pins.first { !$0.icons.isEmpty })
        XCTAssertNil(relaunched.iconData(for: kept))
    }

    @MainActor
    func testOfflineCardsStayQuieterAcrossARelaunch() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, credStore, link) = try self.makeStore(journal)
        await self.connect(store, link)
        XCTAssertFalse(store.isUnreachable)

        // The journal drops away: same cards, marked unreachable.
        store.update(identity: link.identity, connection: nil)
        XCTAssertTrue(store.isUnreachable)
        XCTAssertEqual(store.pins.count, 3)

        // Status times out while connected: same.
        store.update(identity: link.identity, connection: link)
        await store.waitForCheckForTesting()
        journal.setStatus("", code: 500)
        await self.recheck(store)
        XCTAssertTrue(store.isUnreachable)
        XCTAssertEqual(store.pins.count, 3)

        // A relaunch with no journal reachable: the kept list is drawn, quieter, icons included.
        let relaunched = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        relaunched.admitted = { true }
        relaunched.update(identity: link.identity, connection: nil)
        XCTAssertTrue(relaunched.isUnreachable)
        XCTAssertEqual(relaunched.pins.map(\.tileID), store.pins.map(\.tileID))
        XCTAssertNotNil(relaunched.iconData(for: relaunched.pins[0]))

        // A different pairing never sees it.
        let other = SharedSources.Identity(credential: "someone-else", owner: UUID())
        let foreign = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        foreign.admitted = { true }
        foreign.update(identity: other, connection: nil)
        XCTAssertTrue(foreign.pins.isEmpty)
    }

    // MARK: G: dark means nothing, and nothing stored is drawn

    @MainActor
    func testNoCardsWhenStatusLacksTiles() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: nil))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, _, link) = try self.makeStore(journal)
        await self.connect(store, link)
        XCTAssertEqual(store.availability, .off)
        XCTAssertTrue(store.pins.isEmpty)
        XCTAssertFalse(journal.paths().contains { $0.hasPrefix("/app/tiles/") }, "a dark journal is never asked for tiles")
        XCTAssertTrue(HomeDeckOrder.apply(saved: [.tile("tl_000000000000000000000001")], sources: [], pins: store.pins).isEmpty)
    }

    @MainActor
    func testFirstOffClearsWhatThisDeviceKept() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, credStore, link) = try self.makeStore(journal)
        await self.connect(store, link)
        XCTAssertEqual(store.pins.count, 3)

        journal.setStatus(Self.status(tiles: nil))
        await self.recheck(store)
        XCTAssertEqual(store.availability, .off)
        XCTAssertTrue(store.pins.isEmpty)

        // Offline later, after a relaunch: still nothing.
        let relaunched = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        relaunched.admitted = { true }
        relaunched.update(identity: link.identity, connection: nil)
        XCTAssertEqual(relaunched.availability, .off)
        XCTAssertTrue(relaunched.pins.isEmpty)
    }

    @MainActor
    func testUnpairClearsWhatThisDeviceKept() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, credStore, link) = try self.makeStore(journal)
        await self.connect(store, link)
        XCTAssertNotNil(self.disk.load(scope: "\(link.identity.owner.uuidString)|\(link.identity.credential)"))

        store.forget()
        XCTAssertTrue(store.pins.isEmpty)
        XCTAssertNil(self.disk.load(scope: "\(link.identity.owner.uuidString)|\(link.identity.credential)"))

        let relaunched = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        relaunched.admitted = { true }
        relaunched.update(identity: link.identity, connection: nil)
        XCTAssertTrue(relaunched.pins.isEmpty)
    }

    @MainActor
    func testUnconfirmedPairingShowsNothing() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, _, link) = try self.makeStore(journal)
        store.admitted = { false }
        await self.connect(store, link)
        XCTAssertTrue(store.pins.isEmpty)
        XCTAssertTrue(journal.requests.isEmpty)
    }

    @MainActor
    func testPollsOnlyWhileHomeOrATileIsOnScreen() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, _, link) = try self.makeStore(journal)
        await self.connect(store, link)
        XCTAssertFalse(store.isPollingForTesting)
        store.setHomeVisible(true)
        XCTAssertTrue(store.isPollingForTesting)
        store.setHomeVisible(false)
        XCTAssertFalse(store.isPollingForTesting)
        store.setTileOpen(true)
        XCTAssertTrue(store.isPollingForTesting)
        store.setSceneActive(false)
        XCTAssertFalse(store.isPollingForTesting)
        store.setSceneActive(true)
        store.update(identity: link.identity, connection: nil)
        XCTAssertFalse(store.isPollingForTesting)
    }

    @MainActor
    func testTilesLitStaysDarkWhileOffOrEmptyUnknown() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: nil))
        let (store, _, _, link) = try self.makeStore(journal)
        await self.connect(store, link)
        XCTAssertFalse(store.tilesLit)

        // Unreachable with no stored pins stays dark.
        journal.setStatus(Self.status(tiles: "\"\(Self.rev1)\""), code: 500)
        store.update(identity: link.identity, connection: nil)
        XCTAssertFalse(store.tilesLit)

        // Tiles on with empty pins lights up arranging.
        journal.setStatus(Self.status(tiles: "\"\(Self.rev1)\""), code: 200)
        journal.setPins(#"{"pins_rev":"\#(Self.rev1)","items":[]}"#, rev: Self.rev1)
        await self.connect(store, link)
        XCTAssertTrue(store.tilesLit)

        // Disconnected with empty stored pins returns to dark.
        store.update(identity: link.identity, connection: nil)
        XCTAssertEqual(store.availability, .unknown)
        XCTAssertFalse(store.tilesLit)

        // Unreadable (tiles_pins_rev: null) stays lit.
        journal.setStatus(Self.status(tiles: "null"), code: 200)
        await self.connect(store, link)
        XCTAssertEqual(store.availability, .unreadable)
        XCTAssertTrue(store.tilesLit)

        // Disconnected with stored pins stays lit so offline cards remain reachable.
        journal.setStatus(Self.status(tiles: "\"\(Self.rev2)\""), code: 200)
        journal.setPins(Self.threePins, rev: Self.rev2)
        await self.recheck(store)
        store.update(identity: link.identity, connection: nil)
        XCTAssertEqual(store.availability, .unknown)
        XCTAssertTrue(store.tilesLit)
    }

    @MainActor
    func testPollsWhileAnyJournalIsVisibleWithHomeAndTileHidden() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: "\"\(Self.rev1)\""))
        journal.setPins(Self.threePins, rev: Self.rev1)
        let (store, _, _, link) = try self.makeStore(journal)
        await self.connect(store, link)
        XCTAssertFalse(store.isPollingForTesting)

        let paneA = UUID()
        let paneB = UUID()
        store.setJournalVisible(true, id: paneA)
        XCTAssertTrue(store.isPollingForTesting)
        store.setJournalVisible(true, id: paneB)
        XCTAssertTrue(store.isPollingForTesting)

        // Closing the first pane while another journal pane remains visible keeps polling alive.
        store.setJournalVisible(false, id: paneA)
        XCTAssertTrue(store.isPollingForTesting)

        // Inactive scene or dropped connection still pauses polling while a journal is visible.
        store.setSceneActive(false)
        XCTAssertFalse(store.isPollingForTesting)
        store.setSceneActive(true)
        XCTAssertTrue(store.isPollingForTesting)
        store.update(identity: link.identity, connection: nil)
        XCTAssertFalse(store.isPollingForTesting)
        store.update(identity: link.identity, connection: link)
        await store.waitForCheckForTesting()
        XCTAssertTrue(store.isPollingForTesting)

        store.setJournalVisible(false, id: paneB)
        XCTAssertFalse(store.isPollingForTesting)
    }

    @MainActor
    func testTilesAvailableAndSeenTilesOnAcrossLifecycleAnd403() async throws {
        let journal = FakeTilesJournal(status: Self.status(tiles: nil))
        let (store, _, credStore, link) = try self.makeStore(journal)

        // Initial off: dark, needs recheck.
        await self.connect(store, link)
        XCTAssertEqual(store.availability, .off)
        XCTAssertFalse(store.seenTilesOn)
        XCTAssertFalse(store.tilesAvailable)
        XCTAssertTrue(store.needsTilesRecheck)

        // Flips on: seenTilesOn + tilesAvailable true, recheck no longer needed.
        journal.setStatus(Self.status(tiles: "\"\(Self.rev1)\""), code: 200)
        journal.setPins(Self.threePins, rev: Self.rev1)
        await self.recheck(store)
        XCTAssertEqual(store.availability, .on(Self.rev1))
        XCTAssertTrue(store.seenTilesOn)
        XCTAssertTrue(store.tilesAvailable)
        XCTAssertFalse(store.needsTilesRecheck)

        // Offline after on: availability is .unknown, but seenTilesOn keeps tilesAvailable true
        // so dashboard open reaches journal_offline instead of unsupported.
        journal.setStatus("", code: 500)
        await self.recheck(store)
        XCTAssertEqual(store.availability, .unknown)
        XCTAssertTrue(store.seenTilesOn)
        XCTAssertTrue(store.tilesAvailable)
        XCTAssertTrue(store.needsTilesRecheck)

        // Back online, then HTTP 403 on pins, unpin, and status: seenTilesOn stays true so 403
        // never masquerades as unsupported.
        journal.setStatus(Self.status(tiles: "\"\(Self.rev2)\""), code: 200)
        journal.setPinsCode(403)
        await self.recheck(store)
        XCTAssertTrue(store.seenTilesOn)
        XCTAssertTrue(store.tilesAvailable)

        journal.setPinCode(403)
        let pinResult = await store.unpin(tileID: "tl_000000000000000000000001")
        XCTAssertEqual(pinResult, .refused)
        XCTAssertTrue(store.seenTilesOn)
        XCTAssertTrue(store.tilesAvailable)

        journal.setStatus("", code: 403)
        await self.recheck(store)
        XCTAssertEqual(store.availability, .unknown)
        XCTAssertTrue(store.seenTilesOn)
        XCTAssertTrue(store.tilesAvailable)

        // Relaunch with stored pins starts .unknown with seenTilesOn true, but still fails closed
        // when the pairing is not yet admitted.
        let unconfirmed = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        unconfirmed.admitted = { false }
        unconfirmed.update(identity: link.identity, connection: nil)
        XCTAssertEqual(unconfirmed.availability, .unknown)
        XCTAssertTrue(unconfirmed.seenTilesOn)
        XCTAssertFalse(unconfirmed.tilesAvailable)

        let withStored = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        withStored.admitted = { true }
        withStored.update(identity: link.identity, connection: nil)
        XCTAssertEqual(withStored.availability, .unknown)
        XCTAssertTrue(withStored.seenTilesOn)
        XCTAssertTrue(withStored.tilesAvailable)

        // Clearing identity resets seenTilesOn in loadStored's early return.
        withStored.update(identity: nil, connection: nil)
        XCTAssertEqual(withStored.availability, .off)
        XCTAssertFalse(withStored.seenTilesOn)
        XCTAssertFalse(withStored.tilesAvailable)

        // Explicit off from journal clears seenTilesOn and stored pins.
        journal.setStatus(Self.status(tiles: nil), code: 200)
        await self.recheck(store)
        XCTAssertEqual(store.availability, .off)
        XCTAssertFalse(store.seenTilesOn)
        XCTAssertFalse(store.tilesAvailable)

        // Relaunch with no stored pins starts .off with seenTilesOn false.
        let withoutStored = TilePinsStore(credentials: credStore, client: Self.client(journal), disk: self.disk)
        withoutStored.admitted = { true }
        withoutStored.update(identity: link.identity, connection: nil)
        XCTAssertEqual(withoutStored.availability, .off)
        XCTAssertFalse(withoutStored.seenTilesOn)
        XCTAssertFalse(withoutStored.tilesAvailable)

        // forget() resets seenTilesOn.
        journal.setStatus(Self.status(tiles: "\"\(Self.rev1)\""), code: 200)
        journal.setPins(Self.threePins, rev: Self.rev1)
        await self.recheck(store)
        XCTAssertTrue(store.seenTilesOn)
        store.forget()
        XCTAssertFalse(store.seenTilesOn)
        XCTAssertFalse(store.tilesAvailable)
    }
}
