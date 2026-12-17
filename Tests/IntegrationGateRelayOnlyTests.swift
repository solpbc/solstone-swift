// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
@testable import SolstoneSPL
import os
import XCTest

// criterion 4: relay-only candidate composition and fail-closed pairing classification.
@MainActor
final class IntegrationGateRelayOnlyTests: XCTestCase {
    func testRelayOnlyPolicyRemovesBootstrapAndCachedDirectCandidatesInMemory() async throws {
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        let cache = EndpointCache(fileURL: Self.tempFileURL())
        let cachedPairing = Self.pairing(localEndpoints: [
            LocalEndpoint(host: "10.0.0.20", port: 7657, scope: "local"),
        ])
        await cache.bootstrap(from: cachedPairing)
        let pairing = Self.pairing(localEndpoints: [
            LocalEndpoint(host: "10.0.0.10", port: 7657, scope: "local"),
        ])
        let manager = TunnelManager(
            transport: transport,
            endpointCache: cache,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )

        manager.installIntegrationGateRelayOnlyCandidatePolicy()
        await manager.connect()

        XCTAssertEqual(Self.lanCount(transport.capturedCandidates), 0)
        XCTAssertEqual(Self.relayCount(transport.capturedCandidates), 1)
        let summary = try XCTUnwrap(manager.integrationGateCandidateBuildSummary)
        XCTAssertEqual(summary.originalLocalEndpointCount, 1)
        XCTAssertEqual(summary.cachedDirectCandidateCount, 1)
        XCTAssertEqual(summary.bootstrapDirectCandidateCount, 0)
        XCTAssertEqual(summary.returnedDirectCandidateCount, 0)
        XCTAssertEqual(summary.returnedRelayCandidateCount, 1)
    }

    func testRelayOnlyPolicyPreservesPairingDuringInjectedRevocation() async {
        let didDeletePairing = OSAllocatedUnfairLock(initialState: false)
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        let pairing = Self.pairing()
        await cache.bootstrap(from: pairing)
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        transport.nextResult = .failure(.revoked)
        let manager = TunnelManager(
            transport: transport,
            endpointCache: cache,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {
                didDeletePairing.withLock { $0 = true }
            }
        )

        manager.installIntegrationGateRelayOnlyCandidatePolicy()
        await manager.connect()

        XCTAssertEqual(manager.state, .error(.revoked))
        XCTAssertFalse(didDeletePairing.withLock { $0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testRelayOnlyPolicySuppressesPostConnectLanRefresh() async throws {
        IntegrationGateRelayOnlyURLProtocol.reset()
        defer { IntegrationGateRelayOnlyURLProtocol.reset() }
        let requestCount = OSAllocatedUnfairLock(initialState: 0)
        IntegrationGateRelayOnlyURLProtocol.handler = { request in
            requestCount.withLock { $0 += 1 }
            XCTAssertEqual(request.url?.path, "/app/network/local-endpoints")
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let body = Data("""
            {"v":2,"endpoints":[{"ip":"10.0.0.30","port":7657,"scope":"local"}],"ttl_s":3600,"generated_at":"2026-10-08T22:00:00Z"}
            """.utf8)
            return (response, body)
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntegrationGateRelayOnlyURLProtocol.self]
        let cache = EndpointCache(fileURL: Self.tempFileURL(), session: URLSession(configuration: configuration))
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        let pairing = Self.pairing(localEndpoints: [
            LocalEndpoint(host: "10.0.0.10", port: 7657, scope: "local"),
        ])
        let manager = TunnelManager(
            transport: transport,
            endpointCache: cache,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )

        manager.installIntegrationGateRelayOnlyCandidatePolicy()
        await manager.connect()

        try await Self.waitForNoPostConnectLanRefresh(requestCount: requestCount, cache: cache)
        let summary = try XCTUnwrap(manager.integrationGateCandidateBuildSummary)
        XCTAssertEqual(summary.returnedDirectCandidateCount, 0)
        XCTAssertEqual(requestCount.withLock { $0 }, 0)
        let cachedDirectEndpoints = await Self.cachedLanEndpoints(in: cache)
        let cachedDirectCount = cachedDirectEndpoints.count
        XCTAssertEqual(cachedDirectCount, 0)
        await manager.disconnect(reason: .backgroundDrain)
    }

    func testPostConnectLanRefreshRunsWithoutRelayOnlyPolicy() async throws {
        IntegrationGateRelayOnlyURLProtocol.reset()
        defer { IntegrationGateRelayOnlyURLProtocol.reset() }
        let requestCount = OSAllocatedUnfairLock(initialState: 0)
        let refreshedEndpoint = TransportEndpoint.lan(host: "10.0.0.30", port: 7657, scope: "local")
        IntegrationGateRelayOnlyURLProtocol.handler = { request in
            requestCount.withLock { $0 += 1 }
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/app/network/local-endpoints")
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let body = Data("""
            {"v":2,"endpoints":[{"ip":"10.0.0.30","port":7657,"scope":"local"}],"ttl_s":3600,"generated_at":"2026-10-08T22:00:00Z"}
            """.utf8)
            return (response, body)
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntegrationGateRelayOnlyURLProtocol.self]
        let cache = EndpointCache(fileURL: Self.tempFileURL(), session: URLSession(configuration: configuration))
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        let pairing = Self.pairing()
        let manager = TunnelManager(
            transport: transport,
            endpointCache: cache,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )

        await manager.connect()

        // connect() fires the refresh and returns before it completes; this poll is the URLProtocol reset barrier.
        try await Self.waitForPostConnectLanRefresh(
            requestCount: requestCount,
            cache: cache,
            expectedEndpoint: refreshedEndpoint
        )
        XCTAssertGreaterThanOrEqual(requestCount.withLock { $0 }, 1)
        let cachedEndpoints = await Self.cachedLanEndpoints(in: cache)
        XCTAssertTrue(cachedEndpoints.contains(refreshedEndpoint))
        await manager.disconnect(reason: .backgroundDrain)
    }

    func testPostConnectRefreshSavesTheJournalsAddressesOnThePairing() async throws {
        IntegrationGateRelayOnlyURLProtocol.reset()
        defer { IntegrationGateRelayOnlyURLProtocol.reset() }
        IntegrationGateRelayOnlyURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"v":2,"endpoints":[{"ip":"203.0.113.7","port":7657,"scope":"lan"},{"ip":"10.0.0.30","port":7657,"scope":"vpn"}],"ttl_s":3600,"generated_at":"2026-10-08T22:00:00Z"}"#.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntegrationGateRelayOnlyURLProtocol.self]
        let saved = OSAllocatedUnfairLock<StoredPairing?>(initialState: nil)
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        let pairing = Self.pairing(localEndpoints: [
            LocalEndpoint(host: "10.0.0.10", port: 7657, scope: "lan"),
        ])
        let manager = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: Self.tempFileURL(), session: URLSession(configuration: configuration)),
            loadPairing: { pairing },
            savePairing: { updated in saved.withLock { $0 = updated } },
            deletePairing: {}
        )

        await manager.connect()

        let expected = [
            LocalEndpoint(host: "203.0.113.7", port: 7657, scope: "lan"),
            LocalEndpoint(host: "10.0.0.30", port: 7657, scope: "vpn"),
        ]
        for _ in 0..<100 where saved.withLock({ $0 }) == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        // why: the retired 10.0.0.10 drops out; reaching the journal through the relay keeps nothing extra.
        XCTAssertEqual(saved.withLock { $0 }?.localEndpoints, expected)
        XCTAssertEqual(manager.pairedJournalAddresses().endpoints, expected)
        await manager.disconnect(reason: .backgroundDrain)
    }

    func testAnEmptyAddressListKeepsTheSavedAddresses() async throws {
        IntegrationGateRelayOnlyURLProtocol.reset()
        defer { IntegrationGateRelayOnlyURLProtocol.reset() }
        let requestCount = OSAllocatedUnfairLock(initialState: 0)
        let configuration = Self.emptyLocalEndpointsConfiguration(requestCount: requestCount)
        let saved = OSAllocatedUnfairLock(initialState: false)
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        let original = [LocalEndpoint(host: "10.0.0.10", port: 7657, scope: "lan")]
        let pairing = Self.pairing(localEndpoints: original)
        let manager = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: Self.tempFileURL(), session: URLSession(configuration: configuration)),
            loadPairing: { pairing },
            savePairing: { _ in saved.withLock { $0 = true } },
            deletePairing: {}
        )

        await manager.connect()

        for _ in 0..<100 where requestCount.withLock({ $0 }) == 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(requestCount.withLock { $0 }, 1)
        XCTAssertFalse(saved.withLock { $0 })
        XCTAssertEqual(manager.pairedJournalAddresses().endpoints, original)
        await manager.disconnect(reason: .backgroundDrain)
    }

    func testPairingValidationFailClosedCases() throws {
        let loader = IntegrationGatePairingSnapshotLoader()
        let manifest = Self.manifest()

        let store = SPLKeychainStore(
            policy: KeychainPolicy(
                service: "app.solstone.swift.tests.integration-gate.\(UUID().uuidString)",
                account: "zero-pairing",
                accessGroup: nil,
                useDataProtectionKeychain: false,
                accessibility: .afterFirstUnlock
            )
        )
        defer { try? store.delete() }
        try? store.delete()
        XCTAssertThrowsError(try loader.loadValidatedPairing(for: manifest, keychainStore: store)) { error in
            XCTAssertEqual((error as? IntegrationGateValidationError)?.reasonCode, .zeroPairing)
        }

        let original = try loader.validatedSnapshot(pairing: Self.pairing(), manifest: manifest)
        XCTAssertThrowsError(try loader.validateUnchanged(original: original, pairing: Self.pairing(relayEndpoint: "https://example.test"), manifest: manifest)) { error in
            XCTAssertEqual((error as? IntegrationGateValidationError)?.reasonCode, .changedPairing)
        }

        XCTAssertThrowsError(try loader.validatedSnapshot(pairing: Self.pairing(instanceID: "foreign"), manifest: manifest)) { error in
            XCTAssertEqual((error as? IntegrationGateValidationError)?.reasonCode, .foreignPairing)
        }
        XCTAssertThrowsError(try loader.validatedSnapshot(pairing: Self.pairing(caChainPEM: CertlessTrustFixtures.wrongCAPEM), manifest: manifest)) { error in
            XCTAssertEqual((error as? IntegrationGateValidationError)?.reasonCode, .foreignPairing)
        }
        XCTAssertThrowsError(try loader.validateUnchanged(original: original, pairing: Self.pairing(fingerprint: Self.digest("b")), manifest: manifest)) { error in
            XCTAssertEqual((error as? IntegrationGateValidationError)?.reasonCode, .changedPairing)
        }
        XCTAssertThrowsError(try loader.validatedSnapshot(pairing: Self.pairing(pairedAt: Date(timeIntervalSince1970: 0)), manifest: manifest)) { error in
            XCTAssertEqual((error as? IntegrationGateValidationError)?.reasonCode, .stalePairing)
        }
        XCTAssertThrowsError(try loader.validatedSnapshot(pairing: Self.pairing(deviceToken: ""), manifest: manifest)) { error in
            XCTAssertEqual((error as? IntegrationGateValidationError)?.reasonCode, .absentRelayEnrollment)
        }
        XCTAssertThrowsError(try loader.validatedSnapshot(pairing: Self.pairing(relayEndpoint: "https://example.test"), manifest: manifest)) { error in
            XCTAssertEqual((error as? IntegrationGateValidationError)?.reasonCode, .wrongRelayEndpoint)
        }
    }

    func testG4AndG5ActionVerdictsFailWhenLanEndpointIsSelected() async throws {
        IntegrationGateRelayOnlyURLProtocol.reset()
        defer { IntegrationGateRelayOnlyURLProtocol.reset() }
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plDirect
        let cache = EndpointCache(fileURL: Self.tempFileURL(), session: Self.emptyLocalEndpointsSession())
        let pairing = Self.pairing()
        let manager = TunnelManager(
            transport: transport,
            endpointCache: cache,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )

        manager.installIntegrationGateRelayOnlyCandidatePolicy()
        await manager.connect()

        let reconnect = await Self.actionResult(manager: manager, action: .syncReconnectWindow)
        XCTAssertEqual(reconnect.verdict, .fail)
        XCTAssertEqual(reconnect.reasonCode, .selectedLanEndpoint)

        let transfer = await Self.actionResult(manager: manager, action: .syncTransferWindow)
        XCTAssertEqual(transfer.verdict, .fail)
        XCTAssertEqual(transfer.reasonCode, .selectedLanEndpoint)
        await manager.disconnect(reason: .backgroundDrain)
    }

    func testRelayOnlyPolicyAllowsCanaryClassifierWithSeededCachedDirectCandidates() async throws {
        IntegrationGateRelayOnlyURLProtocol.reset()
        defer { IntegrationGateRelayOnlyURLProtocol.reset() }
        let configuration = Self.emptyLocalEndpointsConfiguration()
        let session = URLSession(configuration: configuration)
        let cache = EndpointCache(fileURL: Self.tempFileURL(), session: session)
        await cache.bootstrap(from: Self.pairing(localEndpoints: [
            LocalEndpoint(host: "10.0.0.20", port: 7657, scope: "local"),
            LocalEndpoint(host: "10.0.0.21", port: 7657, scope: "local"),
        ]))
        let transport = MockCFTunnelTransport()
        transport.connectionMode = .plViaSpl
        let pairing = Self.pairing(localEndpoints: [
            LocalEndpoint(host: "10.0.0.10", port: 7657, scope: "local"),
        ])
        let manager = TunnelManager(
            transport: transport,
            endpointCache: cache,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {},
            probeSession: session
        )

        manager.installIntegrationGateRelayOnlyCandidatePolicy()
        await manager.connect()

        let cachedDirectEndpoints = await Self.cachedLanEndpoints(in: cache)
        XCTAssertEqual(cachedDirectEndpoints.count, 2)
        XCTAssertTrue(cachedDirectEndpoints.contains(.lan(host: "10.0.0.20", port: 7657, scope: "local")))
        XCTAssertTrue(cachedDirectEndpoints.contains(.lan(host: "10.0.0.21", port: 7657, scope: "local")))

        let canary = await Self.actionResult(
            manager: manager,
            action: .canary,
            clock: SystemObserverClock()
        )
        XCTAssertEqual(canary.verdict, .fail)
        XCTAssertEqual(canary.reasonCode, .noActiveGeneration)
        await manager.disconnect(reason: .backgroundDrain)
    }

    private static func manifest(action: IntegrationGateAction = .canary) -> IntegrationGateManifest {
        IntegrationGateManifest(
            schemaVersion: IntegrationGateConstants.schemaVersion,
            sequence: 1,
            nonce: "synthetic-gate-nonce",
            action: action,
            createdAtUnixMillis: 1,
            expiresAtUnixMillis: 2_000,
            expectedPairing: .init(
                instanceID: "synthetic-gate-instance",
                fingerprintSHA256Hex: Self.caFingerprint,
                pairedAtNotBeforeUnixMillis: 1_000
            ),
            expectedBuild: .init(sourceCommit: "synthetic-source", splRevision: "synthetic-spl"),
            expectedContentLength: nil,
            expectedSHA256Hex: nil,
            rangeStart: nil,
            rangeLength: nil
        )
    }

    private static func pairing(
        instanceID: String = "synthetic-gate-instance",
        fingerprint: String = digest("a"),
        caChainPEM: String = CertlessTrustFixtures.caPEM,
        relayEndpoint: String = IntegrationGateConstants.relayEndpoint,
        deviceToken: String = "synthetic-device-token",
        localEndpoints: [LocalEndpoint] = [],
        pairedAt: Date = Date(timeIntervalSince1970: 2)
    ) -> StoredPairing {
        StoredPairing(
            instanceID: instanceID,
            homeLabel: "synthetic-home",
            relayEndpoint: relayEndpoint,
            fingerprint: fingerprint,
            clientCertPEM: "synthetic-cert",
            clientKeyPEM: "synthetic-key",
            caChainPEM: caChainPEM,
            relayEnrollment: .enrolled(deviceToken: deviceToken, expiresAt: nil),
            localEndpoints: localEndpoints,
            pairedAt: pairedAt
        )
    }

    private static func lanCount(_ candidates: [TransportEndpoint]) -> Int {
        candidates.filter {
            if case .lan = $0 {
                return true
            }
            return false
        }.count
    }

    private static func relayCount(_ candidates: [TransportEndpoint]) -> Int {
        candidates.filter {
            if case .relay = $0 {
                return true
            }
            return false
        }.count
    }

    private static func digest(_ character: Character) -> String {
        String(repeating: String(character), count: 64)
    }

    private static var caFingerprint: String {
        let certificate = try! XCTUnwrap(
            CertChain.certificates(fromPEM: CertlessTrustFixtures.caPEM).first
        )
        return CertChain.sha256Fingerprint(of: certificate)
    }

    private static func tempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("json")
    }

    private static func emptyLocalEndpointsConfiguration(
        requestCount: OSAllocatedUnfairLock<Int>? = nil
    ) -> URLSessionConfiguration {
        IntegrationGateRelayOnlyURLProtocol.handler = { request in
            requestCount?.withLock { $0 += 1 }
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(#"{"v":2,"endpoints":[],"ttl_s":3600,"generated_at":"2026-10-08T22:00:00Z"}"#.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntegrationGateRelayOnlyURLProtocol.self]
        return configuration
    }

    private static func emptyLocalEndpointsSession() -> URLSession {
        let configuration = Self.emptyLocalEndpointsConfiguration()
        return URLSession(configuration: configuration)
    }

    private static func actionResult(
        manager: TunnelManager,
        action: IntegrationGateAction,
        clock: any ObserverClock = MockObserverClock()
    ) async -> IntegrationGateActionRunResult {
        let httpClient = IntegrationGateHTTPClient(
            tunnelManager: manager,
            sessionConfiguration: Self.emptyLocalEndpointsConfiguration(),
            now: { clock.now() }
        )
        defer { httpClient.shutdown() }
        let sync = ConnectionSyncModel(clock: clock) {
            ConnectionSyncInputs(
                tunnelState: manager.state,
                reconnectCountdown: manager.reconnectCountdown,
                isNetworkSatisfied: manager.isNetworkSatisfied,
                confirmedTransferCount: 0,
                recentBytesPerSecond: 0,
                backlogPending: 0,
                backlogFailed: 0,
                lastHeardAt: manager.lastHeardAt
            )
        }
        let sampler = IntegrationGateSampler(
            tunnelManager: manager,
            connectionSyncModel: sync,
            httpClient: httpClient,
            clock: clock
        )
        let actions = IntegrationGateActions(
            tunnelManager: manager,
            httpClient: httpClient,
            sampler: sampler,
            clock: clock,
            writeRunning: { _ in }
        )
        return await actions.run(manifest: Self.manifest(action: action))
    }

    private static func cachedLanEndpoints(in cache: EndpointCache) async -> [TransportEndpoint] {
        await cache.endpoints().filter {
            if case .lan = $0 {
                return true
            }
            return false
        }
    }

    private static func waitForNoPostConnectLanRefresh(
        requestCount: OSAllocatedUnfairLock<Int>,
        cache: EndpointCache
    ) async throws {
        for _ in 0..<50 {
            if requestCount.withLock({ $0 }) > 0 {
                XCTFail("post-connect LAN refresh ran under relay-only policy")
                return
            }
            let cachedEndpoints = await Self.cachedLanEndpoints(in: cache)
            if cachedEndpoints.isEmpty == false {
                XCTFail("post-connect LAN refresh populated LAN endpoints under relay-only policy")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static func waitForPostConnectLanRefresh(
        requestCount: OSAllocatedUnfairLock<Int>,
        cache: EndpointCache,
        expectedEndpoint: TransportEndpoint
    ) async throws {
        for _ in 0..<50 {
            let currentRequestCount = requestCount.withLock { $0 }
            let cachedEndpoints = await Self.cachedLanEndpoints(in: cache)
            if currentRequestCount >= 1, cachedEndpoints.contains(expectedEndpoint) {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting for post-connect LAN refresh")
    }

}

private final class IntegrationGateRelayOnlyURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handlerBox = OSAllocatedUnfairLock<Handler?>(initialState: nil)

    static var handler: Handler? {
        get { self.handlerBox.withLock { $0 } }
        set { self.handlerBox.withLock { $0 = newValue } }
    }

    static func reset() {
        self.handler = nil
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "127.0.0.1"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler else {
            XCTFail("integration gate relay-only url protocol handler missing")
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
