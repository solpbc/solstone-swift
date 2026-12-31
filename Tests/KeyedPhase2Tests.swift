// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#if DEBUG
import CryptoKit
import Foundation
import Security
import XCTest
import os
@testable import SolstoneSPL
@testable import solstone_swift

final class Phase2SlotItems: KeyedItems {
    struct Storage {
        var rows: [KeyedItem: Data] = [:]
        var beforeFailure: Int?
        var failsReads = false
        var readCount = 0
        var deviceWriteCount = 0
        var removeCount = 0
        var onWrite: (@Sendable (KeyedItem) -> Void)?
    }

    let gateID = UUID().uuidString
    let state = OSAllocatedUnfairLock(initialState: Storage())

    func resetCounters() {
        self.state.withLock {
            $0.readCount = 0
            $0.deviceWriteCount = 0
            $0.removeCount = 0
        }
    }

    func counts() -> (reads: Int, deviceWrites: Int, removes: Int) {
        self.state.withLock { ($0.readCount, $0.deviceWriteCount, $0.removeCount) }
    }

    func fail(after count: Int?) {
        self.state.withLock { $0.beforeFailure = count }
    }

    func read(_ item: KeyedItem) throws -> Data? {
        try self.state.withLock { s in
            s.readCount += 1
            if s.failsReads { throw KeyedStorageError.unavailable }
            return s.rows[item]
        }
    }

    func write(_ data: Data, to item: KeyedItem, creating: Bool) throws {
        let hook = try self.state.withLock { s -> (@Sendable (KeyedItem) -> Void)? in
            guard (s.rows[item] == nil) == creating else { throw KeyedStorageError.unavailable }
            if let remaining = s.beforeFailure {
                if remaining == 0 { throw KeyedStorageError.unavailable }
                s.beforeFailure = remaining - 1
            }
            if item == .device { s.deviceWriteCount += 1 }
            s.rows[item] = data
            return s.onWrite
        }
        hook?(item)
    }

    func removePortable() throws {
        try self.state.withLock { s in
            s.removeCount += 1
            if let remaining = s.beforeFailure {
                if remaining == 0 { throw KeyedStorageError.unavailable }
                s.beforeFailure = remaining - 1
            }
            s.rows[.portable] = nil
        }
    }
}

private final class Phase2RefusalStore: HandshakeRefusalStore {
    func loadRefusalRecord(credential _: String) throws -> HandshakeRefusalRecord? { nil }
    func saveRefusalRecord(_: HandshakeRefusalRecord, credential _: String) throws {}
}

private final class Phase2CustodySpy: KeyedCustody {
    struct State {
        var active = true
        var revoked = false
        var cancelCount = 0
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    func cancel() { self.state.withLock { $0.active = false; $0.cancelCount += 1 } }
    func current() -> Bool { self.state.withLock { $0.active } }
    func read() -> ConnectionProof? { nil }
    func admitted() -> Bool { self.current() }
    func revoked() { self.state.withLock { $0.active = false; $0.revoked = true } }
    func wasRevoked() -> Bool { self.state.withLock { $0.revoked } }
}

private final class Phase2MigrationControlSpy: MigrationControlExchanging {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    func postRekey(
        pairing _: StoredPairing,
        candidates _: [TransportEndpoint],
        body _: Data,
        shouldContinue _: @MainActor @Sendable () -> Bool,
        afterResponse _: @MainActor @Sendable (Data) async throws -> Void
    ) async throws {
        self.calls.withLock { $0 += 1 }
    }
}

private final class Phase2MigrationJournalSpy: DeviceMigrationJournalAccess {
    let fetchCount = OSAllocatedUnfairLock(initialState: 0)
    func fetchState(localPort _: Int) async -> DeviceMigrationJournalResult<DeviceMigrationServerSnapshot> {
        self.fetchCount.withLock { $0 += 1 }
        return .unavailable
    }
    func putDecision(localPort _: Int, exactBody _: Data) async -> DeviceMigrationJournalResult<DeviceMigrationDecisionResponse> {
        .unavailable
    }
    func fetchClients(localPort _: Int) async -> DeviceMigrationJournalResult<ReplacementClientList> {
        .unavailable
    }
}

private final class Phase2RecordingURLProtocol: URLProtocol, @unchecked Sendable {
    static let hits = OSAllocatedUnfairLock(initialState: 0)

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.hits.withLock { $0 += 1 }
        self.client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}

private final class Phase2MemoryLegacyBox: @unchecked Sendable {
    let state = OSAllocatedUnfairLock<StoredPairing?>(initialState: nil)
    init(_ pairing: StoredPairing? = nil) { self.state.withLock { $0 = pairing } }
    func load() -> StoredPairing? { self.state.withLock { $0 } }
    func save(_ pairing: StoredPairing) { self.state.withLock { $0 = pairing } }
    func delete() { self.state.withLock { $0 = nil } }
}

nonisolated final class KeyedPhase2Tests: XCTestCase {
    private static let moveKey = Data(repeating: 0x2C, count: 32)
    private static let relayOrigin = "https://link.solstone.app"
    private static let relayExpiry: UInt64 = 4_102_444_800

    private static func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("keyed-p2-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func relayBundle(_ jid: String) -> Data {
        func b64url(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "=", with: "")
        }
        let id = "00000000-0000-7000-8000-000000000000"
        let header = #"{"alg":"EdDSA","typ":"JWT","kid":"\#(id)"}"#
        let claims = #"{"ver":2,"scope":"session.dial","iss":"link.solstone.app","sub":"instance:\#(jid)","instance_id":"\#(jid)","aud":"spl-relay","iat":1,"exp":\#(Self.relayExpiry),"jti":"\#(id)"}"#
        let token = [b64url(Data(header.utf8)), b64url(Data(claims.utf8)), b64url(Data(repeating: 7, count: 64))]
            .joined(separator: ".")
        var out = Data([2])
        for field in [Self.relayOrigin, token] {
            withUnsafeBytes(of: UInt16(field.utf8.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(contentsOf: field.utf8)
        }
        withUnsafeBytes(of: Self.relayExpiry.bigEndian) { out.append(contentsOf: $0) }
        return out
    }

    private static func sampleDevice(handleByte: UInt8 = 0x15, relay: Bool = false) throws -> KeyedDevice {
        let caCert = try XCTUnwrap(CertChain.certificates(fromPEM: CertlessTrustConstants.caPEM).first)
        let leafCert = try XCTUnwrap(CertChain.certificates(fromPEM: CertlessTrustConstants.leafPEM).first)
        let caDER = SecCertificateCopyData(caCert) as Data
        let leafDER = SecCertificateCopyData(leafCert) as Data
        let jid = try CertChain.journalID(ofCAChainPEM: CertlessTrustConstants.caPEM)
        let binding = KeyedBinding(
            jid: jid,
            handle: Data(repeating: handleByte, count: 16),
            cid: Data(SHA256.hash(data: leafDER)),
            ca: caDER,
            path: relay ? .relay(Self.relayOrigin) : .direct(["10.1.1.1"], 7657)
        )
        return KeyedDevice(
            binding: binding,
            leaf: leafDER,
            spki: Data(repeating: 3, count: 32),
            privateKey: Data(repeating: 0x42, count: 64),
            deviceKey: Data(repeating: 0x58, count: 32),
            relayBundle: relay ? Self.relayBundle(jid) : nil
        )
    }

    private static func legacyPairing(instanceID: String = "00000000-0000-4000-8000-000000000001") -> StoredPairing {
        StoredPairing(
            instanceID: instanceID,
            homeLabel: "Journal",
            relayEndpoint: Self.relayOrigin,
            fingerprint: String(repeating: "a", count: 64),
            clientCertPEM: CertlessTrustConstants.leafPEM,
            clientKeyPEM: "unused-key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .unavailable,
            localEndpoints: [LocalEndpoint(host: "10.0.0.2", port: 7657, scope: "lan")],
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    static func makeConfirmedSlot(
        relay: Bool = false,
        handleByte: UInt8 = 0x15,
        confirm: Bool = true,
        now: @escaping @Sendable () -> UInt64 = { 100 }
    ) throws -> (Phase2SlotItems, KeyedPairingSlot, KeyedPairingSlot.Snapshot, KeyedDevice) {
        let items = Phase2SlotItems()
        let slot = KeyedPairingSlot(items: items, now: now)
        let device = try Self.sampleDevice(handleByte: handleByte, relay: relay)
        let staged = try slot.stage(device, moveKey: Self.moveKey, replacing: slot.current())
        let approved = try slot.change(staged, .approve)
        let final = confirm ? try slot.change(approved, .trafficOK) : approved
        return (items, slot, final, device)
    }

    /// The owner approves another pairing on a slot whose last one was forgotten.
    static func approveNext(on slot: KeyedPairingSlot) throws {
        let staged = try slot.stage(Self.sampleDevice(handleByte: 0x16), moveKey: Self.moveKey, replacing: slot.current())
        _ = try slot.change(staged, .approve)
    }

    // MARK: - 1. Frozen legacy JSON & legacy isolation

    func testFrozenLegacyStoredPairingJSONDecodesWithNilKeyedAndRoundTrips() throws {
        let literal = """
        {
          "instanceID": "11111111-2222-4333-8444-555555555555",
          "homeLabel": "Home",
          "relayEndpoint": "https://link.solstone.app",
          "fingerprint": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
          "clientCertPEM": "-----BEGIN CERTIFICATE-----\\nAA==\\n-----END CERTIFICATE-----\\n",
          "clientKeyPEM": "-----BEGIN PRIVATE KEY-----\\nBB==\\n-----END PRIVATE KEY-----\\n",
          "caChainPEM": "-----BEGIN CERTIFICATE-----\\nCC==\\n-----END CERTIFICATE-----\\n",
          "relayEnrollment": { "enrolled": { "deviceToken": "tok", "expiresAt": "2030-01-01T00:00:00Z" } },
          "localEndpoints": [{ "ip": "10.0.0.9", "port": 7657, "scope": "en0" }],
          "pairedAt": 700000000
        }
        """
        let decoded = try JSONDecoder().decode(StoredPairing.self, from: Data(literal.utf8))
        XCTAssertNil(decoded.keyed)
        XCTAssertFalse(decoded.isKeyed)
        XCTAssertEqual(decoded.instanceID, "11111111-2222-4333-8444-555555555555")
        XCTAssertEqual(decoded.localEndpoints.first?.host, "10.0.0.9")

        let encoded = try JSONEncoder().encode(decoded)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(jsonObject["keyed"])

        // Encoding a non-nil keyed projection must also omit the `keyed` field.
        let keyedPairing = StoredPairing(
            instanceID: decoded.instanceID,
            homeLabel: "",
            relayEndpoint: decoded.relayEndpoint,
            fingerprint: decoded.fingerprint,
            clientCertPEM: decoded.clientCertPEM,
            clientKeyPEM: "",
            caChainPEM: decoded.caChainPEM,
            relayEnrollment: .unavailable,
            localEndpoints: decoded.localEndpoints,
            pairedAt: decoded.pairedAt,
            keyed: KeyedPairingInfo(
                handle: Data(repeating: 9, count: 16),
                revision: UUID(),
                phase: .confirmed,
                isRelay: false
            )
        )
        let encodedKeyed = try JSONEncoder().encode(keyedPairing)
        let keyedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedKeyed) as? [String: Any])
        XCTAssertNil(keyedJSON["keyed"])
    }

    func testKeyedPairingRejectedByLegacySaveTunnelSessionAndMutators() async throws {
        let (_, slot, confirmed, _) = try Self.makeConfirmedSlot()
        let projected = try XCTUnwrap(slot.storedPairingProjection(from: confirmed))
        XCTAssertTrue(projected.isKeyed)
        XCTAssertTrue(projected.clientKeyPEM.isEmpty)
        XCTAssertEqual(projected.relayEnrollment, .unavailable)

        let keychain = SPLKeychainStore(policy: KeychainPolicy(
            service: "app.solstone.swift.test.\(UUID().uuidString)",
            accessGroup: nil,
            useDataProtectionKeychain: false,
            accessibility: .afterFirstUnlockThisDeviceOnly
        ))
        XCTAssertThrowsError(try keychain.save(projected)) { error in
            XCTAssertEqual(error as? SPLKeychainError, .encodingFailed)
        }

        let session = TunnelSession(
            pairing: projected,
            clientInfo: SPLRuntime.clientInfo,
            refusalStore: Phase2RefusalStore()
        )
        do {
            _ = try await session.connect(endpoints: [.lan(host: "10.1.1.1", port: 7657, scope: "en0")])
            XCTFail("expected TunnelSession to reject keyed pairing")
        } catch let error as SessionError {
            guard case .tlsFailed = error else {
                XCTFail("expected .tlsFailed, got \(error)")
                return
            }
        }

        let legacyBox = Phase2MemoryLegacyBox()
        let store = PairingCredentialStore(
            confirmationStore: .memory(),
            migrationStore: .memory(),
            loadPairing: { legacyBox.load() },
            savePairing: { legacyBox.save($0) },
            deletePairing: { legacyBox.delete() },
            keyedSlot: slot
        )
        XCTAssertThrowsError(try store.applyPairing(projected))
        XCTAssertThrowsError(try store.applyPairing(Self.legacyPairing()))
        XCTAssertNil(legacyBox.load())

        let snap = store.snapshot()
        XCTAssertThrowsError(try store.commitMigratedPairing(Self.legacyPairing(), finalizeMigration: {}))
        let readyOK = try await store.commitReadyAccess(
            relayOrigin: Self.relayOrigin,
            deviceToken: "tok",
            expiresAt: "2099-01-01T00:00:00Z",
            pairingGen: snap.pairingGeneration,
            mutationGen: snap.accessMutationGeneration
        )
        XCTAssertFalse(readyOK)
        let disableOK = try await store.disableRelayAccess(
            pairingGen: snap.pairingGeneration,
            mutationGen: snap.accessMutationGeneration
        )
        XCTAssertFalse(disableOK)
        let retryOK = try await store.retryDurableClear(
            pairingGen: snap.pairingGeneration,
            mutationGen: snap.accessMutationGeneration
        )
        XCTAssertFalse(retryOK)
        let replaceOK = try await store.replaceLocalEndpoints(
            [LocalEndpoint(host: "10.1.1.2", port: 7657, scope: "en0")],
            pairingGen: snap.pairingGeneration
        )
        XCTAssertFalse(replaceOK)
        let refreshOK = try await store.persistRefreshedPairing(
            projected,
            pairingGen: snap.pairingGeneration,
            mutationGen: snap.accessMutationGeneration
        )
        XCTAssertFalse(refreshOK)
    }

    func testReplacementRequiresForgettingBeforeStartingAnotherKeyedPairing() throws {
        let (_, slot, confirmed, _) = try Self.makeConfirmedSlot()
        let keyed = try XCTUnwrap(slot.storedPairingProjection(from: confirmed))
        let legacy = Self.legacyPairing()
        XCTAssertTrue(PairFlowView.requiresForgetFirst(existing: keyed, incomingKeyed: false))
        XCTAssertTrue(PairFlowView.requiresForgetFirst(existing: keyed, incomingKeyed: true))
        XCTAssertTrue(PairFlowView.requiresForgetFirst(existing: legacy, incomingKeyed: true))
        XCTAssertFalse(PairFlowView.requiresForgetFirst(existing: nil, incomingKeyed: true))
        XCTAssertFalse(PairFlowView.requiresForgetFirst(existing: legacy, incomingKeyed: false))
        XCTAssertEqual(try slot.current(), confirmed)
    }

    func testApplyPairingLegacyRejectedWhileKeyedSlotNonVacant() throws {
        let items = Phase2SlotItems()
        let slot = KeyedPairingSlot(items: items)
        _ = try slot.stage(Self.sampleDevice(), moveKey: Self.moveKey, replacing: slot.current())

        let legacyBox = Phase2MemoryLegacyBox()
        let store = PairingCredentialStore(
            confirmationStore: .memory(),
            migrationStore: .memory(),
            loadPairing: { legacyBox.load() },
            savePairing: { legacyBox.save($0) },
            deletePairing: { legacyBox.delete() },
            keyedSlot: slot
        )
        XCTAssertNil(store.snapshot().pairing)
        XCTAssertThrowsError(try store.applyPairing(Self.legacyPairing()))
        XCTAssertNil(legacyBox.load())
    }

    // MARK: - 2. JournalSendConfirmationStore.settle

    @MainActor
    func testJournalSendConfirmationSettleKeyedIgnoresLegacyFailFirstRead() throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, slot, approved, _) = try Self.makeConfirmedSlot(confirm: false)
        let projected = try XCTUnwrap(slot.storedPairingProjection(from: approved))
        let confirmation = JournalSendConfirmationStore.memory(failFirstRead: true)
        var restored: StoredPairing?
        let outcome = try confirmation.settle(
            loadPairing: { projected },
            keyedFallback: { projected }
        ) { restored = $0 }
        XCTAssertTrue(outcome.isConfirmed)
        XCTAssertFalse(outcome.isGrandfathered)
        XCTAssertTrue(confirmation.hasSettledSuccessfully)
        XCTAssertEqual(restored?.fingerprint, projected.fingerprint)

        // AppConfig.init settles a keyed pairing even when the legacy marker read fails.
        let appConfirmation = JournalSendConfirmationStore.memory(failFirstRead: true)
        let store = PairingCredentialStore(
            confirmationStore: appConfirmation,
            migrationStore: .memory(),
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {},
            keyedSlot: slot
        )
        let appConfig = AppConfig(
            confirmationStore: appConfirmation,
            store: store,
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("ep.json")),
            appGroupMirror: AppGroupMirror(rootURLProvider: { dir })
        )
        XCTAssertTrue(appConfig.journalSendConfirmed)
        XCTAssertTrue(appConfirmation.hasSettledSuccessfully)

        let unconfirmed = StoredPairing(
            instanceID: projected.instanceID,
            homeLabel: "",
            relayEndpoint: "",
            fingerprint: projected.fingerprint,
            clientCertPEM: projected.clientCertPEM,
            clientKeyPEM: "",
            caChainPEM: projected.caChainPEM,
            relayEnrollment: .unavailable,
            localEndpoints: projected.localEndpoints,
            pairedAt: projected.pairedAt,
            keyed: KeyedPairingInfo(
                handle: Data(repeating: 1, count: 16),
                revision: UUID(),
                phase: .unconfirmed,
                isRelay: false
            )
        )
        XCTAssertFalse(confirmation.allowsSend(pairing: unconfirmed))
        XCTAssertTrue(confirmation.allowsSend(pairing: projected))
        let fresh = JournalSendConfirmationStore.memory()
        let unconfirmedOutcome = try fresh.settle(loadPairing: { unconfirmed })
        XCTAssertFalse(unconfirmedOutcome.isConfirmed)
        XCTAssertFalse(unconfirmedOutcome.isGrandfathered)
    }

    // MARK: - 3. Admission reentrancy & projection refresh

    func testAdmissionLockReentrancyAndApprovedToConfirmedProjectionRefresh() throws {
        let (_, slot, approved, _) = try Self.makeConfirmedSlot(confirm: false)
        let store = PairingCredentialStore(
            confirmationStore: .memory(),
            migrationStore: .memory(),
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {},
            keyedSlot: slot
        )
        let before = store.snapshot()
        let approvedPairing = try XCTUnwrap(before.pairing)
        let ownerID = try XCTUnwrap(before.deviceOwnerID)
        XCTAssertEqual(approvedPairing.keyed?.phase, .approved)

        let observedGen: UInt64? = store.withCurrentCredentialAdmission(ownerID: ownerID, pairing: approvedPairing) {
            store.snapshot().pairingGeneration
        }
        XCTAssertEqual(observedGen, before.pairingGeneration)

        let confirmed = try slot.change(approved, .trafficOK)
        store.refreshKeyedProjection(from: confirmed)
        let after = store.snapshot()
        XCTAssertEqual(after.pairingGeneration, before.pairingGeneration)
        XCTAssertEqual(after.pairing?.keyed?.phase, .confirmed)
        XCTAssertTrue(store.owns(ownerID: ownerID, pairing: approvedPairing))
        XCTAssertEqual(store.withCurrentCredentialAdmission(ownerID: ownerID, pairing: approvedPairing) { true }, true)

        _ = try slot.change(confirmed, .remove)
        XCTAssertFalse(store.owns(ownerID: ownerID, pairing: approvedPairing))
        let denied: Bool? = store.withCurrentCredentialAdmission(ownerID: ownerID, pairing: approvedPairing) { true }
        XCTAssertNil(denied)
    }

    // MARK: - 4. removeMatchingHandle & removal

    func testRemoveMatchingHandleRetryAfterFenceAndZeroDeviceWritesOnRestored() throws {
        let (items, slot, _, device) = try Self.makeConfirmedSlot()
        XCTAssertThrowsError(try slot.removeMatchingHandle(Data(repeating: 0xFF, count: 16)))
        XCTAssertEqual(try slot.current().phase, .confirmed)

        items.fail(after: 1)
        XCTAssertThrowsError(try slot.removeMatchingHandle(device.binding.handle))
        items.fail(after: nil)

        try slot.removeMatchingHandle(device.binding.handle)
        XCTAssertEqual(try slot.current().phase, .vacant)
        XCTAssertNil(try items.read(.portable))

        let (rItems, rSlot, _, _) = try Self.makeConfirmedSlot()
        rItems.state.withLock { $0.rows[.device] = nil }
        let restored = try rSlot.current()
        XCTAssertEqual(restored.phase, .restored)
        rItems.resetCounters()
        let vacant = try rSlot.change(restored, .remove)
        XCTAssertEqual(vacant.phase, .vacant)
        XCTAssertEqual(rItems.counts().deviceWrites, 0)
        XCTAssertNil(try rItems.read(.device))
        XCTAssertNil(try rItems.read(.portable))
    }

    @MainActor
    func testOwnerUnpairOnlineOfflineMidDeleteRevokeAndTransferSpoolUntouched() async throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let spoolFile = dir.appendingPathComponent(TransferSpool.rootDirectoryName).appendingPathComponent("held.bin")
        try FileManager.default.createDirectory(at: spoolFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload = Data("held-transfer".utf8)
        try payload.write(to: spoolFile)

        enum Mode { case online, offline, midDeleteRevoke, midDeleteRevokeAndDrop }
        for mode in [Mode.online, .offline, .midDeleteRevoke, .midDeleteRevokeAndDrop] {
            let (items, slot, confirmed, _) = try Self.makeConfirmedSlot()
            let confirmation = JournalSendConfirmationStore.memory()
            let store = PairingCredentialStore(
                confirmationStore: confirmation,
                migrationStore: .memory(),
                loadPairing: { nil },
                savePairing: { _ in },
                deletePairing: {},
                keyedSlot: slot
            )
            let appConfig = AppConfig(
                confirmationStore: confirmation,
                store: store,
                endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("ep-\(UUID().uuidString).json")),
                appGroupMirror: AppGroupMirror(rootURLProvider: { dir })
            )
            let transport = MockCFTunnelTransport()
            let tunnel = TunnelManager(
                transport: transport,
                endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("tep-\(UUID().uuidString).json")),
                store: store
            )
            if mode != .offline {
                tunnel.forceConnected(port: 9091, via: .lan)
            }
            let sawDeletePath = OSAllocatedUnfairLock<String?>(initialState: nil)
            let ok = await ownerUnpair(
                appConfig: appConfig,
                tunnelManager: tunnel,
                transport: { req in
                    sawDeletePath.withLock { $0 = req.url?.path(percentEncoded: true) }
                    if mode == .midDeleteRevoke || mode == .midDeleteRevokeAndDrop {
                        _ = try slot.change(confirmed, .revoked)
                    }
                    if mode == .midDeleteRevokeAndDrop {
                        throw URLError(.networkConnectionLost)
                    }
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                }
            )
            XCTAssertTrue(ok, "mode=\(mode)")
            XCTAssertNil(store.snapshot().pairing)
            XCTAssertFalse(appConfig.isPaired)
            XCTAssertEqual(tunnel.state, .disconnected, "mode=\(mode)")
            XCTAssertEqual(try slot.current().phase, .vacant)
            XCTAssertNil(try items.read(.portable))
            if mode == .online {
                XCTAssertEqual(sawDeletePath.withLock { $0 }?.hasPrefix("/app/network/api/clients/sha256%3A"), true)
            }
        }
        XCTAssertEqual(try Data(contentsOf: spoolFile), payload)
    }

    @MainActor
    func testUnconfirmedOnReinstallOffersResumeWithoutAuthorizingWidgetsOrSending() async throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let slot = KeyedPairingSlot(items: Phase2SlotItems(), now: { 100 })
        let pending = try slot.stage(Self.sampleDevice(handleByte: 0x15, relay: false),
                                     moveKey: Self.moveKey, replacing: slot.current())
        XCTAssertEqual(pending.phase, .unconfirmed)
        let confirmation = JournalSendConfirmationStore.memory()
        let store = PairingCredentialStore(
            confirmationStore: confirmation, migrationStore: .memory(), loadPairing: { nil },
            savePairing: { _ in }, deletePairing: {}, keyedSlot: slot
        )
        let mirror = AppGroupMirror(rootURLProvider: { dir }, reloadTimelines: {})
        let config = AppConfig(
            confirmationStore: confirmation, store: store,
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("ep.json")),
            appGroupMirror: mirror
        )
        XCTAssertFalse(config.resumeKeyedMarkOnLaunch(onboardingCompleted: false))
        XCTAssertTrue(config.pendingKeyedMark)
        XCTAssertFalse(config.isPaired)
        XCTAssertFalse(config.journalSendConfirmed)
        let saved = try XCTUnwrap(mirror.snapshot())
        XCTAssertFalse(saved.pairing.isPaired)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: saved), .awaitingMarkConfirmation(count: 0))
        XCTAssertTrue(config.resumeKeyedMarkOnLaunch(onboardingCompleted: true))
        _ = try slot.change(pending, .mismatch)
        config.setPendingKeyedMark(false)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: mirror.snapshot()), .notPaired)
    }

    @MainActor
    func testShelfShowsKeyedRelayHostWithoutLegacyEnrollment() throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, slot, _, _) = try Self.makeConfirmedSlot(relay: true)
        let store = PairingCredentialStore(
            confirmationStore: .memory(), migrationStore: .memory(), loadPairing: { nil },
            savePairing: { _ in }, deletePairing: {}, keyedSlot: slot
        )
        _ = try store.load()
        let tunnel = TunnelManager(
            transport: MockCFTunnelTransport(),
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("tep.json")),
            store: store
        )
        let addresses = tunnel.pairedJournalAddresses()
        XCTAssertEqual(addresses.relayHost, "link.solstone.app")
        XCTAssertTrue(addresses.endpoints.isEmpty)
    }

    // MARK: - 5. Revocation after slot.revoked() & forceReconnect ordering

    @MainActor
    func testConnectTimeRevocationAndPostRevocationRepairOrUnpairWithoutRelaunch() async throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (items, slot, confirmed, _) = try Self.makeConfirmedSlot()
        let confirmation = JournalSendConfirmationStore.memory()
        let legacyBox = Phase2MemoryLegacyBox()
        let store = PairingCredentialStore(
            confirmationStore: confirmation,
            migrationStore: .memory(),
            loadPairing: { legacyBox.load() },
            savePairing: { legacyBox.save($0) },
            deletePairing: { legacyBox.delete() },
            keyedSlot: slot
        )
        let appConfig = AppConfig(
            confirmationStore: confirmation,
            store: store,
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("ep.json")),
            appGroupMirror: AppGroupMirror(rootURLProvider: { dir })
        )
        XCTAssertTrue(appConfig.isPaired)

        // Simulate slot.revoked() having already cleared the slot before connect_slot returns 0.
        let admission = try KeyedAdmission(slot: slot, expected: confirmed)
        admission.revoked()
        XCTAssertTrue(admission.wasRevoked())
        XCTAssertEqual(try slot.current().phase, .vacant)
        XCTAssertNil(try items.read(.portable))

        let transport = MockCFTunnelTransport()
        transport.queuedResults = [.failure(SessionError.revoked)]
        let tunnel = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("tep.json")),
            store: store
        )
        await tunnel.connect()
        XCTAssertEqual(tunnel.state, .error(.revoked))
        XCTAssertNil(store.snapshot().pairing)
        XCTAssertTrue(store.isKeyedRevoked)
        XCTAssertTrue(appConfig.isPaired)
        let mirror = AppGroupMirror(rootURLProvider: { dir }, reloadTimelines: {})
        for _ in 0..<100 where mirror.snapshot()?.pairing.isPaired != false {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(mirror.snapshot()?.pairing.isPaired, false)
        XCTAssertNil(mirror.snapshot()?.pairing.pendingKeyedMark)

        // Re-pair gate allows keyed pairing even before relaunch while appConfig.isPaired is still true.
        try await KeyedPairFlow.verifyEmptyLegacy(store: store)

        // Owner unpair resets UI state and clears isKeyedRevoked without failing on missing pairing.
        let unpaired = await ownerUnpair(appConfig: appConfig, tunnelManager: tunnel)
        XCTAssertTrue(unpaired)
        XCTAssertFalse(appConfig.isPaired)
        XCTAssertFalse(store.isKeyedRevoked)

        // Legacy pairing present still rejects verifyEmptyLegacy.
        legacyBox.save(Self.legacyPairing())
        do {
            try await KeyedPairFlow.verifyEmptyLegacy(store: store)
            XCTFail("expected verifyEmptyLegacy to throw when legacy exists")
        } catch {}
    }

    @MainActor
    func testMidSessionRevocationForceReconnectOrdering() async throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (items, slot, _, _) = try Self.makeConfirmedSlot()
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        items.state.withLock { s in
            s.onWrite = { item in
                if item == .device {
                    events.withLock { $0.append("slot-write") }
                }
            }
        }
        let store = PairingCredentialStore(
            confirmationStore: .memory(),
            migrationStore: .memory(),
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {},
            keyedSlot: slot
        )
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .success(9123)
        transport.onDisconnectAwaited = {
            events.withLock { $0.append("disconnect") }
        }
        let tunnel = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("tep.json")),
            store: store
        )
        tunnel.onStateChanged = { state in
            if case .error(.revoked) = state {
                events.withLock { $0.append("state-revoked") }
            }
        }
        await tunnel.connect()
        guard case .connected = tunnel.state else {
            XCTFail("expected connected, got \(tunnel.state)")
            return
        }
        events.withLock { $0.removeAll() }
        transport.onDisconnectCallback?(SessionError.revoked)
        for _ in 0..<100 where tunnel.state != .error(.revoked) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(tunnel.state, .error(.revoked))
        XCTAssertNil(store.snapshot().pairing)
        XCTAssertTrue(store.isKeyedRevoked)
        XCTAssertEqual(try slot.current().phase, .vacant)

        let recorded = events.withLock { $0 }
        let disconnectIdx = try XCTUnwrap(recorded.firstIndex(of: "disconnect"))
        let slotWriteIdx = try XCTUnwrap(recorded.firstIndex(of: "slot-write"))
        let revokedIdx = try XCTUnwrap(recorded.firstIndex(of: "state-revoked"))
        XCTAssertLessThan(disconnectIdx, slotWriteIdx)
        XCTAssertLessThan(slotWriteIdx, revokedIdx)
    }

    // MARK: - 6. KeyedTunnelSession & KeyedAdmission oneShot

    func testKeyedTunnelSessionLateSIDCancellationAndOneShotAdmission() async throws {
        let (items, slot, confirmed, _) = try Self.makeConfirmedSlot()
        items.resetCounters()
        let admission = try KeyedAdmission(slot: slot, expected: confirmed, oneShot: true, cacheInitialProof: true)
        let afterInitReads = items.counts().reads
        XCTAssertNotNil(admission.read())
        XCTAssertEqual(items.counts().reads, afterInitReads)
        XCTAssertNil(admission.read())
        XCTAssertEqual(items.counts().reads, afterInitReads)

        let projected = try XCTUnwrap(slot.storedPairingProjection(from: confirmed))
        XCTAssertFalse(KeyedConnection.isReservedForTesting)

        // Branch A: tryInstallSession returns false.
        do {
            let teardowns = OSAllocatedUnfairLock(initialState: 0)
            let gate = DispatchSemaphore(value: 0)
            let entered = DispatchSemaphore(value: 0)
            let session = KeyedTunnelSession(
                pairing: projected,
                makeCustody: { Phase2CustodySpy() },
                openSession: { _ in
                    entered.signal()
                    gate.wait()
                    return 900_001
                },
                applyKeepalive: { _, _, _, _ in },
                teardownSession: { _ in
                    teardowns.withLock { $0 += 1 }
                    KeyedConnection.releaseReservation()
                }
            )
            let connectTask = Task { try await session.connect(endpoints: []) }
            await withCheckedContinuation { cont in
                DispatchQueue.global().async { entered.wait(); cont.resume() }
            }
            await session.cancelHandleBoxForTesting()
            gate.signal()
            do {
                _ = try await connectTask.value
                XCTFail("expected CancellationError")
            } catch is CancellationError {}
            XCTAssertEqual(teardowns.withLock { $0 }, 1)
            XCTAssertFalse(KeyedConnection.isReservedForTesting)
            await session.disconnect()
            XCTAssertEqual(teardowns.withLock { $0 }, 1)
        }

        // Branch B: tryInstallSession returns true, then !custody.current().
        do {
            let teardowns = OSAllocatedUnfairLock(initialState: 0)
            let spy = Phase2CustodySpy()
            let session = KeyedTunnelSession(
                pairing: projected,
                makeCustody: { spy },
                openSession: { custody in
                    custody.revoked()
                    return 900_002
                },
                applyKeepalive: { _, _, _, _ in },
                teardownSession: { _ in
                    teardowns.withLock { $0 += 1 }
                    KeyedConnection.releaseReservation()
                }
            )
            do {
                _ = try await session.connect(endpoints: [])
                XCTFail("expected SessionError.revoked")
            } catch let error as SessionError {
                XCTAssertEqual(error, .revoked)
            }
            XCTAssertEqual(teardowns.withLock { $0 }, 1)
            XCTAssertFalse(KeyedConnection.isReservedForTesting)
            async let d1: Void = session.disconnect()
            async let d2: Void = session.disconnect()
            _ = await (d1, d2)
            XCTAssertEqual(teardowns.withLock { $0 }, 1)
        }
    }

    /// A PIN session that has lost its slot stops before it asks for a proof, so it can't dial
    /// again. Only then is its link gone, and only then may the next one have its place.
    func testEndingAPINSessionsLinkFirstTakesItsSlot() async throws {
        let (_, slot, confirmed, _) = try Self.makeConfirmedSlot()
        let projected = try XCTUnwrap(slot.storedPairingProjection(from: confirmed))
        let spy = Phase2CustodySpy()
        let drops = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let isLinkGone = OSAllocatedUnfairLock(initialState: false)
        let session = KeyedTunnelSession(
            pairing: projected,
            makeCustody: { spy },
            openSession: { _ in 900_004 },
            applyKeepalive: { _, _, _, _ in },
            teardownSession: { _ in KeyedConnection.releaseReservation() },
            dropLink: { sessionID in
                XCTAssertEqual(sessionID, 900_004)
                drops.withLock { $0.append(spy.current()) }
                return isLinkGone.withLock { $0 }
            }
        )
        XCTAssertTrue(session.endLink(), "it has no link yet")
        XCTAssertEqual(drops.withLock { $0 }, [])
        _ = try await session.connect(endpoints: [])
        XCTAssertTrue(KeyedConnection.isReservedForTesting)

        XCTAssertFalse(session.endLink(), "the link is still up")
        XCTAssertEqual(drops.withLock { $0 }, [false], "it was asked to reconnect with its slot still in place")
        XCTAssertTrue(KeyedConnection.isReservedForTesting, "its place was given away with the link still up")

        isLinkGone.withLock { $0 = true }
        XCTAssertTrue(session.endLink())
        XCTAssertFalse(KeyedConnection.isReservedForTesting)
        XCTAssertEqual(drops.withLock { $0 }, [false, false])
        await session.disconnect()
        XCTAssertFalse(KeyedConnection.isReservedForTesting)
    }

    func testKeyedTunnelSessionMidConnectKeepaliveConvergence() async throws {
        let (_, slot, confirmed, _) = try Self.makeConfirmedSlot()
        let projected = try XCTUnwrap(slot.storedPairingProjection(from: confirmed))
        let applied = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let firstStarted = DispatchSemaphore(value: 0)
        let firstRelease = DispatchSemaphore(value: 0)
        let session = KeyedTunnelSession(
            pairing: projected,
            policy: SessionPolicy(keepalive: KeepalivePolicy(interval: .milliseconds(500), missedLimit: 3, runsOnRelayPath: false)),
            makeCustody: { Phase2CustodySpy() },
            openSession: { _ in 900_003 },
            applyKeepalive: { _, ms, _, _ in
                let isFirst = applied.withLock { list -> Bool in
                    list.append(ms)
                    return list.count == 1
                }
                if isFirst {
                    firstStarted.signal()
                    await withCheckedContinuation { cont in
                        DispatchQueue.global().async { firstRelease.wait(); cont.resume() }
                    }
                }
            },
            teardownSession: { _ in
                KeyedConnection.releaseReservation()
            }
        )
        let connectTask = Task { try await session.connect(endpoints: []) }
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { firstStarted.wait(); cont.resume() }
        }
        let updateTask = Task { await session.setKeepaliveInterval(.seconds(15)) }
        try await Task.sleep(for: .milliseconds(20))
        firstRelease.signal()
        _ = try await connectTask.value
        await updateTask.value
        let recorded = applied.withLock { $0 }
        XCTAssertEqual(recorded.first, 500)
        XCTAssertEqual(recorded.last, 15_000)
        await session.disconnect()
        XCTAssertFalse(KeyedConnection.isReservedForTesting)
    }

    // MARK: - 7. iPhone MOVE restore, label sanitization, paste link, discard

    @MainActor
    func testMoveRestoreAdoptDoesNotFireNewPairingHooks() async throws {
        let (items, slot, _, _) = try Self.makeConfirmedSlot()
        items.state.withLock { $0.rows[.device] = nil }
        let restored = try slot.current()
        XCTAssertEqual(restored.phase, .restored)

        let leafCert = try XCTUnwrap(CertChain.certificates(fromPEM: CertlessTrustConstants.leafPEM).first)
        let leafDER = SecCertificateCopyData(leafCert) as Data
        let reply = KeyedPairingSlot.MoveReply(
            wire: Data(repeating: 4, count: 72),
            handle: Data(repeating: 0x33, count: 16),
            leaf: leafDER,
            deviceKey: Data(repeating: 10, count: 32),
            moveKey: Data(repeating: 11, count: 32)
        )
        let proving = try await KeyedConnection.runBlocking {
            try slot.runMove(restored, cancelled: { false }) { _, _, _ in reply }
        }
        XCTAssertEqual(proving.phase, .proving)
        let admission = try KeyedAdmission(slot: slot, expected: proving)
        XCTAssertTrue(admission.admitted())
        let confirmed = try XCTUnwrap(admission.confirmed())
        XCTAssertEqual(confirmed.phase, .confirmed)

        let store = PairingCredentialStore(
            confirmationStore: .memory(),
            migrationStore: .memory(),
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {},
            keyedSlot: slot
        )
        var hookCount = 0
        store.registerOnNewPairing { hookCount += 1 }
        _ = try store.adoptKeyedPairing(confirmed, isNewPairing: false)
        XCTAssertEqual(hookCount, 0)
        XCTAssertEqual(store.snapshot().pairing?.keyed?.handle, Data(repeating: 0x33, count: 16))

        _ = try store.adoptKeyedPairing(confirmed, isNewPairing: true)
        XCTAssertEqual(hookCount, 1)
    }

    func testEnrollmentLabelSanitizePasteLinkNormalizationAndDiscard() throws {
        XCTAssertEqual(KeyedEnrollmentLabel.sanitize("  Alice\u{0000}\n\t's\u{001F} iPhone  "), "Alice's iPhone")
        XCTAssertEqual(KeyedEnrollmentLabel.sanitize("\n\t\u{0000}   "), "Solstone")
        let emoji = String(repeating: "🌞", count: 80) // 4 bytes each = 320 UTF-8 bytes
        let sanitized = KeyedEnrollmentLabel.sanitize(emoji)
        XCTAssertLessThanOrEqual(sanitized.utf8.count, 256)
        XCTAssertEqual(sanitized.utf8.count, 256)
        let unaligned = "a" + emoji // 1 + 320 = 321 bytes; must truncate to 1 + 63*4 = 253 bytes
        let sanitizedUnaligned = KeyedEnrollmentLabel.sanitize(unaligned)
        XCTAssertEqual(sanitizedUnaligned.utf8.count, 253)
        XCTAssertTrue(sanitizedUnaligned.hasPrefix("a🌞"))

        XCTAssertEqual(
            String(decoding: KeyedPairFlow.normalizePastedLink("  solstone://pair#abc123  "), as: UTF8.self),
            "https://go.solstone.app/p#abc123"
        )
        XCTAssertEqual(
            String(decoding: KeyedPairFlow.normalizePastedLink("SOLSTONE://PAIR#xyz"), as: UTF8.self),
            "https://go.solstone.app/p#xyz"
        )
        XCTAssertEqual(
            String(decoding: KeyedPairFlow.normalizePastedLink("solstone://user:pass@pair#xyz"), as: UTF8.self),
            "solstone://user:pass@pair#xyz"
        )
        XCTAssertEqual(
            String(decoding: KeyedPairFlow.normalizePastedLink("solstone://pair:8080#xyz"), as: UTF8.self),
            "solstone://pair:8080#xyz"
        )
        XCTAssertEqual(
            String(decoding: KeyedPairFlow.normalizePastedLink("https://go.solstone.app/p#raw"), as: UTF8.self),
            "https://go.solstone.app/p#raw"
        )

        // Discard .incomplete
        let incItems = Phase2SlotItems()
        let incSlot = KeyedPairingSlot(items: incItems)
        _ = try incSlot.current()
        incItems.fail(after: 1)
        XCTAssertThrowsError(try incSlot.stage(Self.sampleDevice(), moveKey: Self.moveKey, replacing: incSlot.current()))
        let incomplete = try incSlot.current()
        XCTAssertEqual(incomplete.phase, .incomplete)
        incItems.fail(after: nil)
        XCTAssertEqual(try incSlot.change(incomplete, .remove).phase, .vacant)

        // Discard .needsRoute (expired relay on restore)
        let nrItems = Phase2SlotItems()
        let clock = OSAllocatedUnfairLock(initialState: Self.relayExpiry - 1)
        let nrSlot = KeyedPairingSlot(items: nrItems, now: { clock.withLock { $0 } })
        let nrApp = try nrSlot.change(try nrSlot.stage(Self.sampleDevice(relay: true), moveKey: Self.moveKey, replacing: nrSlot.current()), .approve)
        _ = try nrSlot.change(nrApp, .trafficOK)
        nrItems.state.withLock { $0.rows[.device] = nil }
        clock.withLock { $0 = Self.relayExpiry + 1 }
        let needsRoute = try nrSlot.current()
        XCTAssertEqual(needsRoute.phase, .needsRoute)
        nrItems.resetCounters()
        XCTAssertEqual(try nrSlot.change(needsRoute, .remove).phase, .vacant)
        XCTAssertEqual(nrItems.counts().deviceWrites, 0)

        // Discard .recovery (unconfirmed portable-only restore)
        let recItems = Phase2SlotItems()
        let recSlot = KeyedPairingSlot(items: recItems)
        let staged = try recSlot.stage(Self.sampleDevice(), moveKey: Self.moveKey, replacing: recSlot.current())
        _ = try recSlot.change(staged, .approve)
        recItems.state.withLock { $0.rows[.device] = nil }
        let recovery = try recSlot.current()
        XCTAssertEqual(recovery.phase, .recovery)
        recItems.resetCounters()
        XCTAssertEqual(try recSlot.change(recovery, .remove).phase, .vacant)
        XCTAssertEqual(recItems.counts().deviceWrites, 0)
    }

    // MARK: - 8. TunnelManager candidateList & DeviceMigrationOwnerModel guard

    @MainActor
    func testTunnelManagerKeyedRelayCandidatesAndSkipsLegacyHelpers() async throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, slot, _, _) = try Self.makeConfirmedSlot(relay: true)
        let confirmation = JournalSendConfirmationStore.memory()
        let store = PairingCredentialStore(
            confirmationStore: confirmation,
            migrationStore: .memory(),
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {},
            keyedSlot: slot
        )
        let cache = EndpointCache(fileURL: dir.appendingPathComponent("cache.json"))
        let seededLegacy = Self.legacyPairing()
        await cache.bootstrap(from: seededLegacy)

        Phase2RecordingURLProtocol.hits.withLock { $0 = 0 }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Phase2RecordingURLProtocol.self]
        let refresher = DeviceTokenRefresher(session: URLSession(configuration: config), clientInfo: SPLRuntime.clientInfo)
        let controlSpy = Phase2MigrationControlSpy()
        let coordinator = DeviceMigrationCoordinator(
            credentials: store,
            confirmation: confirmation,
            control: controlSpy
        )
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        transport.queuedResults = [.failure(SessionError.unreachable)]
        let tunnel = TunnelManager(
            transport: transport,
            endpointCache: cache,
            store: store,
            deviceTokenRefresher: refresher,
            migrationCoordinator: coordinator
        )
        await tunnel.connect()
        XCTAssertEqual(transport.capturedCandidates.count, 1)
        if case .relay(let url, _, let token) = transport.capturedCandidates.first {
            XCTAssertEqual(url.absoluteString, Self.relayOrigin)
            XCTAssertTrue(token.isEmpty)
        } else {
            XCTFail("expected single relay candidate, got \(transport.capturedCandidates)")
        }
        XCTAssertEqual(Phase2RecordingURLProtocol.hits.withLock { $0 }, 0)
        XCTAssertEqual(controlSpy.calls.withLock { $0 }, 0)

        let journalSpy = Phase2MigrationJournalSpy()
        let ownerModel = DeviceMigrationOwnerModel(
            credentials: store,
            confirmation: confirmation,
            client: journalSpy
        )
        ownerModel.bindActiveConnection { port, epoch in port == 7111 && epoch == 1 }
        await ownerModel.connected(localPort: 7111, connectionEpoch: 1)
        XCTAssertEqual(journalSpy.fetchCount.withLock { $0 }, 0)
        XCTAssertNil(ownerModel.migrationChoicePresentation())
    }

    // MARK: - 9. Review regression guards (discard adopted, fenced revocation retry, pending invalidation, fail-closed init, forceReconnect concurrency)

    @MainActor
    func testDiscardAdoptedApprovedSlotAllowsImmediateNewHandleAdoption() async throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (items, slot, approved, _) = try Self.makeConfirmedSlot(handleByte: 0x11, confirm: false)
        let confirmation = JournalSendConfirmationStore.memory()
        let store = PairingCredentialStore(
            confirmationStore: confirmation,
            migrationStore: .memory(),
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {},
            keyedSlot: slot
        )
        let appConfig = AppConfig(
            confirmationStore: confirmation,
            store: store,
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("ep.json")),
            appGroupMirror: AppGroupMirror(rootURLProvider: { dir })
        )
        let transport = MockCFTunnelTransport()
        let tunnel = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("tep.json")),
            store: store
        )
        XCTAssertTrue(appConfig.isPaired)
        XCTAssertEqual(store.snapshot().pairing?.keyed?.handle, Data(repeating: 0x11, count: 16))

        let vacant = try await KeyedPairFlow.discardSnapshot(approved, slot: slot, config: appConfig, tunnelManager: tunnel)
        XCTAssertEqual(vacant.phase, .vacant)
        XCTAssertNil(store.snapshot().pairing)
        XCTAssertFalse(appConfig.isPaired)
        XCTAssertNil(try items.read(.portable))

        let nextDevice = try Self.sampleDevice(handleByte: 0x22)
        let staged = try slot.stage(nextDevice, moveKey: Self.moveKey, replacing: vacant)
        let nextApproved = try slot.change(staged, .approve)
        let nextConfirmed = try slot.change(nextApproved, .trafficOK)
        let adopted = try appConfig.adoptKeyedPairing(nextConfirmed, isNewPairing: true)
        XCTAssertEqual(adopted.keyed?.handle, Data(repeating: 0x22, count: 16))
        XCTAssertTrue(appConfig.isPaired)
    }

    @MainActor
    func testRevocationRetryAfterFencedKeychainFailureZeroAndOne() async throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        for failAfter in [0, 1] {
            // Path A: TunnelManager connect() automatic retry after revokeIfCurrentGeneration failure.
            let (items, slot, _, _) = try Self.makeConfirmedSlot()
            let store = PairingCredentialStore(
                confirmationStore: .memory(),
                migrationStore: .memory(),
                loadPairing: { nil },
                savePairing: { _ in },
                deletePairing: {},
                keyedSlot: slot
            )
            let transport = MockCFTunnelTransport()
            transport.queuedResults = [.failure(SessionError.revoked)]
            let tunnel = TunnelManager(
                transport: transport,
                endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("tep-\(failAfter).json")),
                store: store
            )
            items.fail(after: failAfter)
            await tunnel.connect()
            XCTAssertEqual(tunnel.state, .error(.unreachable), "failAfter=\(failAfter)")
            XCTAssertNotNil(store.snapshot().pairing, "failAfter=\(failAfter)")
            XCTAssertTrue(store.isKeyedRevoked, "failAfter=\(failAfter)")

            // Clear transient failure; next connect() must short-circuit to revocation without dialing.
            items.fail(after: nil)
            let connectsBefore = transport.connectCallCount
            await tunnel.connect()
            XCTAssertEqual(transport.connectCallCount, connectsBefore, "failAfter=\(failAfter)")
            XCTAssertEqual(tunnel.state, .error(.revoked), "failAfter=\(failAfter)")
            XCTAssertNil(store.snapshot().pairing, "failAfter=\(failAfter)")
            XCTAssertEqual(try slot.current().phase, .vacant, "failAfter=\(failAfter)")
            XCTAssertNil(try items.read(.portable), "failAfter=\(failAfter)")

            // Path B: ownerUnpair retry after transient Keychain failure.
            let (uItems, uSlot, _, _) = try Self.makeConfirmedSlot()
            let uConf = JournalSendConfirmationStore.memory()
            let uStore = PairingCredentialStore(
                confirmationStore: uConf,
                migrationStore: .memory(),
                loadPairing: { nil },
                savePairing: { _ in },
                deletePairing: {},
                keyedSlot: uSlot
            )
            let uConfig = AppConfig(
                confirmationStore: uConf,
                store: uStore,
                endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("uep-\(failAfter).json")),
                appGroupMirror: AppGroupMirror(rootURLProvider: { dir })
            )
            let uTunnel = TunnelManager(
                transport: MockCFTunnelTransport(),
                endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("utep-\(failAfter).json")),
                store: uStore
            )
            uItems.fail(after: failAfter)
            let firstOK = await ownerUnpair(appConfig: uConfig, tunnelManager: uTunnel)
            XCTAssertFalse(firstOK, "failAfter=\(failAfter)")
            XCTAssertEqual(uStore.hasPendingKeyedInvalidation, failAfter > 0, "failAfter=\(failAfter)")

            uItems.fail(after: nil)
            let retryOK = await ownerUnpair(appConfig: uConfig, tunnelManager: uTunnel)
            XCTAssertTrue(retryOK, "failAfter=\(failAfter)")
            XCTAssertFalse(uStore.hasPendingKeyedInvalidation, "failAfter=\(failAfter)")
            XCTAssertNil(uStore.snapshot().pairing, "failAfter=\(failAfter)")
            XCTAssertEqual(try uSlot.current().phase, .vacant, "failAfter=\(failAfter)")
            XCTAssertNil(try uItems.read(.portable), "failAfter=\(failAfter)")
        }
    }

    @MainActor
    func testPairingEntryKeepsBothInvitationFamiliesAndStagesAliases() throws {
        // Direct and hosted examples from the shared conformance vectors.
        for fragment in [
            "0W0G46WYR0004AP66DJ0MG21891M8HA68X44JJJB9H6MWKS044H269154RKJGA9A5CP2TBHF60RK4CSM6MV3EE1S78XKRF9Y7W",
            "11042GJ38H2MCHT89554PK2D9S7J08924CJ2A9H750MJMASC5MQ2YC1H68SK8D9P6WW3JEHV7GYKWFRWD1T78W3K78QJYY3E5MPKJRV15SJQGRBDE1P6AEHR6GT36",
        ] {
            let canonical = "https://go.solstone.app/p#\(fragment)"
            for raw in [canonical, "solstone://pair#\(fragment)"] {
                let url = try XCTUnwrap(URL(string: raw))
                let link = try XCTUnwrap(KeyedPairFlow.invitation(from: url.absoluteString))
                XCTAssertTrue(link == Data(canonical.utf8))
                let handoff = PairingHandoffState()
                XCTAssertTrue(handoff.stageExternalLink(url))
                XCTAssertTrue(handoff.stagedDraft == raw)
                XCTAssertNil(handoff.pairURLError)
                handoff.pairingInProgress = true
                XCTAssertFalse(handoff.stageExternalLink(url))
            }
        }
        for fragment in [UniversalLinkRouterTests.canonicalBlob, UniversalLinkRouterTests.wellKnownRelayBlob] {
            let canonical = "https://go.solstone.app/p#\(fragment)"
            let url = try XCTUnwrap(URL(string: canonical))
            XCTAssertNil(KeyedPairFlow.invitation(from: canonical))
            guard case .pair = PairFlowView.classifyScannedURL(url),
                  case .pair = PairFlowView.classifyPastedLink("solstone://pair#\(fragment)") else {
                return XCTFail("legacy invitation was not routed")
            }
        }
    }

    @MainActor
    func testInterruptedOwnerRemovalRecoversBeforeAdmission() throws {
        let (items, slot, _, _) = try Self.makeConfirmedSlot()
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pushes = OSAllocatedUnfairLock(initialState: 0)
        let confirmation = JournalSendConfirmationStore.memory()
        func reopen() -> PairingCredentialStore {
            PairingCredentialStore(confirmationStore: confirmation, migrationStore: .memory(),
                                   loadPairing: { nil }, savePairing: { _ in }, deletePairing: {},
                                   deletePushKey: { pushes.withLock { $0 += 1 } },
                                   keyedSlot: KeyedPairingSlot(items: items))
        }
        let first = reopen()
        XCTAssertTrue(first.hasActiveOwner)
        _ = try first.beginPairingInvalidation()
        let second = reopen()
        XCTAssertNil(second.snapshot().pairing)
        XCTAssertThrowsError(try second.reloadPairingFromKeychain())
        items.fail(after: 0)
        let config = AppConfig(confirmationStore: confirmation, store: second,
                               endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("ep.json")),
                               appGroupMirror: AppGroupMirror(rootURLProvider: { dir }))
        XCTAssertTrue(config.pairingStorageUnavailable)
        XCTAssertFalse(config.journalSendConfirmed)
        XCTAssertFalse(second.hasActiveOwner)
        items.fail(after: nil)
        XCTAssertTrue(config.recoverKeyedRemoval())
        XCTAssertFalse(config.pairingStorageUnavailable)
        XCTAssertTrue(pushes.withLock { $0 > 0 })
        XCTAssertEqual(try slot.current().phase, .vacant)
        XCTAssertNil(try items.read(.portable))
        XCTAssertNil(try second.reloadPairingFromKeychain())
        let staged = try slot.stage(Self.sampleDevice(handleByte: 0x22), moveKey: Self.moveKey, replacing: slot.current())
        let approved = try slot.change(staged, .approve)
        let replacement = try slot.change(approved, .trafficOK)
        XCTAssertFalse(try second.recoverKeyedRemoval())
        XCTAssertEqual(try slot.current(), replacement)
    }

    func testPendingKeyedInvalidationBlocksAdoptionAndVerifyEmptyLegacyAndInitFailsClosed() async throws {
        let (_, slot, confirmed, _) = try Self.makeConfirmedSlot()
        let store = PairingCredentialStore(
            confirmationStore: .memory(),
            migrationStore: .memory(),
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {},
            keyedSlot: slot
        )
        let lease = try store.beginPairingInvalidation()
        XCTAssertTrue(store.hasPendingKeyedInvalidation)
        XCTAssertThrowsError(try store.adoptKeyedPairing(confirmed, isNewPairing: true))
        XCTAssertThrowsError(try store.adoptKeyedPairing(confirmed, isNewPairing: false))
        do {
            try await KeyedPairFlow.verifyEmptyLegacy(store: store)
            XCTFail("expected verifyEmptyLegacy to fail while invalidation is pending")
        } catch {}
        XCTAssertTrue(store.hasPendingKeyedInvalidation)
        XCTAssertTrue(try store.clearPairing(invalidation: lease))
        XCTAssertFalse(store.hasPendingKeyedInvalidation)

        // PairingCredentialStore.init must fail closed when loadPairing throws instead of loading keyedSlot.
        let (_, slot2, _, _) = try Self.makeConfirmedSlot()
        let failedInitStore = PairingCredentialStore(
            confirmationStore: .memory(),
            migrationStore: .memory(),
            loadPairing: { throw SPLKeychainError.encodingFailed },
            savePairing: { _ in },
            deletePairing: {},
            keyedSlot: slot2
        )
        XCTAssertNil(failedInitStore.snapshot().pairing)
    }

    @MainActor
    func testForceReconnectBlocksNonRevokedConcurrentCallDuringKeyedRevocation() async throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, slot, _, _) = try Self.makeConfirmedSlot()
        let store = PairingCredentialStore(
            confirmationStore: .memory(),
            migrationStore: .memory(),
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {},
            keyedSlot: slot
        )
        let disconnectEntered = DispatchSemaphore(value: 0)
        let disconnectRelease = DispatchSemaphore(value: 0)
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        transport.nextResult = .success(9124)
        transport.onDisconnectAwaited = {
            disconnectEntered.signal()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    disconnectRelease.wait()
                    cont.resume()
                }
            }
        }
        let tunnel = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: dir.appendingPathComponent("tep.json")),
            store: store
        )
        await tunnel.connect()
        guard case .connected = tunnel.state else {
            XCTFail("expected connected, got \(tunnel.state)")
            return
        }
        transport.onDisconnectCallback?(SessionError.revoked)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                disconnectEntered.wait()
                cont.resume()
            }
        }
        // Fire a concurrent retryable drop while keyed revocation is awaiting disconnect().
        transport.onDisconnectCallback?(SessionError.directKeepaliveMissed)
        await Task.yield()
        disconnectRelease.signal()
        for _ in 0..<100 where tunnel.state != .error(.revoked) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(tunnel.state, .error(.revoked))
        XCTAssertNil(tunnel.lastScheduledReconnectDelay)
        XCTAssertNil(store.snapshot().pairing)
    }
}
#endif
