// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SolstoneSPL
import XCTest

private final class PairingState: @unchecked Sendable {
    private let lock = NSLock()
    private var storedPairing: StoredPairing?
    private var didDelete = false

    func load() -> StoredPairing? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.storedPairing
    }

    func save(_ pairing: StoredPairing) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.storedPairing = pairing
    }

    func delete() {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.storedPairing = nil
        self.didDelete = true
    }

    func deleted() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.didDelete
    }
}

nonisolated final class AppConfigTests: XCTestCase {
    private var pairingState: PairingState!
    private var appGroupRoot: URL!

    override func setUp() {
        super.setUp()
        self.pairingState = PairingState()
        self.appGroupRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppConfigTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.appGroupRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.appGroupRoot)
        self.appGroupRoot = nil
        self.pairingState = nil
        super.tearDown()
    }

    @MainActor
    func testApplyPairingPersistsState() throws {
        let config = self.makeConfig()
        let pairing = Self.fixturePairing()

        try config.applyPairing(pairing)

        XCTAssertTrue(config.isPaired)
        XCTAssertFalse(config.journalSendConfirmed)
        XCTAssertEqual(config.homeLabel, "sol")
        XCTAssertEqual(config.clientCertFingerprintHex, String(repeating: "a", count: 64))
        XCTAssertEqual(config.deviceID, "instance-123")
        XCTAssertEqual(self.pairingState.load(), pairing)
        XCTAssertEqual(
            self.mirror().snapshot()?.pairing,
            AppGroupMirror.PairingSnapshot(journalName: nil, isPaired: true, identity: config.journalVersion.identity)
        )
    }

    @MainActor
    func testClearPairingWipesState() throws {
        let config = self.makeConfig()
        try config.applyPairing(Self.fixturePairing())

        config.clearPairing()

        XCTAssertFalse(config.isPaired)
        XCTAssertFalse(config.journalSendConfirmed)
        XCTAssertEqual(config.host, "")
        XCTAssertEqual(config.port, 22)
        XCTAssertTrue(self.pairingState.deleted())
        XCTAssertEqual(
            self.mirror().snapshot()?.pairing,
            AppGroupMirror.PairingSnapshot(journalName: nil, isPaired: false)
        )
    }

    @MainActor
    func testSeedUITestPairingProvidesStoredPairing() {
        let config = self.makeConfig()

        config.seedUITestPairing(
            journalRoot: "http://127.0.0.1:8676",
            homeLabel: "ui-test-solstone",
            endpointPort: 8676,
            relayEndpoint: "wss://127.0.0.1:8676"
        )

        XCTAssertTrue(config.isPaired)
        XCTAssertTrue(config.journalSendConfirmed)
        if let stored = self.pairingState.load() {
            XCTAssertTrue(config.confirmationStore.allowsSend(pairing: stored))
        } else {
            XCTFail("stored pairing missing")
        }
        XCTAssertEqual(config.loopbackPort, 8676)
        XCTAssertEqual(self.pairingState.load()?.homeLabel, "ui-test-solstone")
        XCTAssertEqual(self.pairingState.load()?.relayEndpoint, "wss://127.0.0.1:8676")
        XCTAssertNil(config.currentSessionKey())
        XCTAssertEqual(
            self.mirror().snapshot()?.pairing,
            AppGroupMirror.PairingSnapshot(journalName: nil, isPaired: true, identity: config.journalVersion.identity)
        )
    }

    @MainActor
    func testSeedUITestPairingRetainsAdoptionWithoutCreatingReplacementAfterNoJournalFixture() throws {
        let config = self.makeConfig()
        config.seedUITestPairing()
        let pairing = try XCTUnwrap(self.pairingState.load())
        let identity = try DevicePairingIdentity.make(for: pairing)
        XCTAssertNotNil(try config.deviceMigrationStore.loadPortable(for: identity).baseline)

        config.clearPairing()
        XCTAssertNil(self.pairingState.load())
        config.seedUITestPairing()

        XCTAssertNil(try config.deviceMigrationStore.loadPortable(for: identity).replacementOffer)
        XCTAssertEqual(try config.deviceMigrationStore.classify(pairing: pairing), .sameDevice)
        XCTAssertTrue(config.confirmationStore.allowsSend(pairing: pairing))
    }

    @MainActor
    func testSeedUITestPairingDerivesEndpointAndPreservesSessionToken() {
        let config = self.makeConfig()
        config.seedUITestPairing(
            journalRoot: "http://127.0.0.2:8765",
            deviceID: "isolated-ui-device",
            sessionKey: "isolated-ui-token"
        )

        XCTAssertEqual(config.loopbackPort, 8765)
        XCTAssertEqual(config.deviceID, "isolated-ui-device")
        XCTAssertEqual(config.journalRoot, "http://127.0.0.2:8765")
        XCTAssertEqual(
            self.pairingState.load()?.localEndpoints,
            [LocalEndpoint(host: "127.0.0.2", port: 8765, scope: "")]
        )
        XCTAssertEqual(
            self.pairingState.load()?.relayEnrollment,
            .enrolled(deviceToken: "isolated-ui-token", expiresAt: nil)
        )
    }

    @MainActor
    func testInitWithNoPairingClearsStaleMirror() {
        let mirror = self.mirror()
        if case .failure(let error) = mirror.writePairing(journalName: "stale") {
            XCTFail("unexpected mirror write failure: \(error)")
        }

        _ = self.makeConfig()

        XCTAssertEqual(mirror.snapshot()?.pairing, AppGroupMirror.PairingSnapshot(journalName: nil, isPaired: false))
    }

    @MainActor
    func testARefusedDeviceStillAsksToPairAgainAfterRelaunch() async throws {
        let config = self.makeConfig()
        try config.applyPairing(Self.fixturePairing())
        let transport = MockCFTunnelTransport()
        transport.queuedResults = [.failure(SessionError.revoked), .failure(SessionError.revoked)]
        let manager = self.makeManager(store: config.store, transport: transport)

        await manager.connect()

        XCTAssertEqual(manager.state, .error(.revoked))
        XCTAssertTrue(config.isPaired)

        let relaunched = self.makeConfig()
        XCTAssertTrue(relaunched.isPaired)
        let next = self.makeManager(store: relaunched.store, transport: transport)
        await next.connect()
        XCTAssertTrue(next.state.asksToPairAgain)

        let unpaired = await ownerUnpair(appConfig: relaunched, tunnelManager: next)
        XCTAssertTrue(unpaired)
        XCTAssertFalse(self.makeConfig().isPaired)
    }

    @MainActor private func makeManager(
        store: PairingCredentialStore,
        transport: MockCFTunnelTransport
    ) -> TunnelManager {
        TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: self.appGroupRoot.appendingPathComponent("endpoints.json")),
            store: store,
            deriveClaimedMark: { _ in nil }
        )
    }

    @MainActor private func makeConfig(confirmationStore: JournalSendConfirmationStore = JournalSendConfirmationStore.memory()) -> AppConfig {
        let pairingState = self.pairingState!
        let store = PairingCredentialStore(
            confirmationStore: confirmationStore,
            migrationStore: .memory(),
            loadPairing: { pairingState.load() },
            savePairing: { pairingState.save($0) },
            deletePairing: { pairingState.delete() }
        )
        return AppConfig(
            loadPairing: { pairingState.load() },
            savePairing: { pairingState.save($0) },
            deletePairing: { pairingState.delete() },
            confirmationStore: confirmationStore,
            store: store,
            appGroupMirror: self.mirror()
        )
    }

    @MainActor private func mirror() -> AppGroupMirror {
        let rootURL = self.appGroupRoot!
        return AppGroupMirror(rootURLProvider: { rootURL })
    }

    private static func fixturePairing() -> StoredPairing {
        StoredPairing(
            instanceID: "instance-123",
            homeLabel: "sol",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "a", count: 64))",
            clientCertPEM: "cert",
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .enrolled(deviceToken: "device-token", expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8676, scope: "")],
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
    }
}
