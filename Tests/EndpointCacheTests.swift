// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SolstoneSPL
import XCTest
import os

private final class EndpointURLProtocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable {
        var responseData = Data()
        var statusCode = 200
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func configure(responseData: Data, statusCode: Int = 200) {
        state.withLock {
            $0.responseData = responseData
            $0.statusCode = statusCode
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let current = Self.state.withLock { $0 }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: current.statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: current.responseData)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Answers only after a delay, so a test can change the pairing while a refresh is awaiting.
private final class SlowEndpointURLProtocol: URLProtocol, @unchecked Sendable {
    static let body = Data(#"{"v":2,"endpoints":[{"ip":"3.19.73.183","port":7657,"scope":"lan"}],"ttl_s":3600,"generated_at":"2026-10-08T22:00:00Z"}"#.utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [self] in
            let response = HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Self.body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

nonisolated final class EndpointCacheTests: XCTestCase {
    /// Forgetting a journal must reach the copy the tunnel dials from: every owner of the cache
    /// defaults to the one shared instance, never a fresh one over the same file.
    func testEveryDefaultOwnerUsesTheSharedCache() throws {
        for relativePath in [
            "Sources/Services/AppConfig.swift",
            "Sources/Tunnel/TunnelManager.swift",
            "Sources/Pairing/PairFlowCoordinator.swift",
        ] {
            let url = StringLiteralGrepSupport.worktreeRoot().appendingPathComponent(relativePath)
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(text.contains("endpointCache: EndpointCache = .shared"), relativePath)
            XCTAssertFalse(text.contains("EndpointCache()"), relativePath)
        }
    }

    func testBootstrapWritesJSONAndReturnsEndpoints() async throws {
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)

        await cache.bootstrap(from: Self.pairing(endpoints: [
            LocalEndpoint(host: "10.0.0.2", port: 9443, scope: "wifi")
        ]))

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let endpoints = await cache.endpoints()
        XCTAssertEqual(endpoints, [.lan(host: "10.0.0.2", port: 9443, scope: "wifi")])
        let data = try Data(contentsOf: fileURL)
        XCTAssertTrue(String(data: data, encoding: .utf8)?.contains("\"host\":\"10.0.0.2\"") == true)
    }

    func testTTLEndpointsArePrunedOnRead() async throws {
        let fileURL = Self.tempFileURL()
        try Self.writeEntries(fileURL: fileURL, lastSeen: Date(timeIntervalSince1970: 0))
        let cache = EndpointCache(fileURL: fileURL, ttl: 1)

        let endpoints = await cache.endpoints()

        XCTAssertEqual(endpoints, [])
    }

    /// Every dial reads the cache; a read that prunes nothing leaves the file alone.
    func testReadingFreshEndpointsDoesNotRewriteTheFile() async throws {
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.pairing(endpoints: [
            LocalEndpoint(host: "10.0.0.2", port: 9443, scope: "wifi")
        ]))
        func identity() throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: fileURL.path)[.systemFileNumber] as? Int)
        }
        let written = try identity()
        for _ in 0..<10 {
            let endpoints = await cache.endpoints()
            XCTAssertEqual(endpoints, [.lan(host: "10.0.0.2", port: 9443, scope: "wifi")])
        }
        XCTAssertEqual(try identity(), written)
    }

    /// Forgetting a journal whose address file could not be removed must not leave those
    /// addresses for the next launch: the next read that can write replaces the file.
    func testAWipeThatCouldNotRemoveTheFileIsRepairedByALaterRead() async throws {
        let fileURL = Self.tempFileURL()
        let directory = fileURL.deletingLastPathComponent()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.pairing(endpoints: [
            LocalEndpoint(host: "10.0.0.2", port: 9443, scope: "wifi")
        ]))
        defer { chmod(directory.path, 0o755) }

        chmod(directory.path, 0o555)
        await cache.wipe()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "the remove must fail for this test")
        _ = await cache.endpoints()
        chmod(directory.path, 0o755)
        _ = await cache.endpoints()

        let relaunched = await EndpointCache(fileURL: fileURL).endpoints()
        XCTAssertEqual(relaunched, [])
    }

    func testAReadThatPrunesPersistsThePrune() async throws {
        let fileURL = Self.tempFileURL()
        try Self.writeEntries(fileURL: fileURL, lastSeen: Date(timeIntervalSince1970: 0))
        _ = await EndpointCache(fileURL: fileURL, ttl: 1).endpoints()
        let data = try Data(contentsOf: fileURL)
        XCTAssertEqual(String(data: data, encoding: .utf8), "[]")
    }

    func testRefreshReturnsTheJournalsListAndLeavesTheCacheToThePairing() async throws {
        let fileURL = Self.tempFileURL()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EndpointURLProtocol.self]
        EndpointURLProtocol.configure(responseData: """
        {"v":2,"endpoints":[{"ip":"203.0.113.7","port":7657,"scope":"lan"},{"ip":"10.0.0.3","port":7657,"scope":"vpn"}],"ttl_s":3600,"generated_at":"2026-10-08T22:00:00Z"}
        """.data(using: .utf8)!)
        let cache = EndpointCache(fileURL: fileURL, session: URLSession(configuration: config))
        await cache.bootstrap(from: Self.pairing(endpoints: [
            LocalEndpoint(host: "10.0.0.2", port: 7657, scope: "lan")
        ]))

        let fetched = try await cache.refresh(viaLoopbackPort: 54321)
        let endpoints = await cache.endpoints()

        XCTAssertEqual(fetched, [
            LocalEndpoint(host: "203.0.113.7", port: 7657, scope: "lan"),
            LocalEndpoint(host: "10.0.0.3", port: 7657, scope: "vpn"),
        ])
        XCTAssertEqual(endpoints, [.lan(host: "10.0.0.2", port: 7657, scope: "lan")])
    }

    func testRefreshIgnoresAnOlderJournalsList() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EndpointURLProtocol.self]
        EndpointURLProtocol.configure(responseData: Data(#"{"v":1,"endpoints":[{"ip":"10.0.0.3","port":7657,"scope":"lan"}],"ttl_s":3600,"generated_at":"2026-10-08T22:00:00Z"}"#.utf8))
        let cache = EndpointCache(fileURL: Self.tempFileURL(), session: URLSession(configuration: config))

        let fetched = try await cache.refresh(viaLoopbackPort: 54321)

        XCTAssertNil(fetched)
    }

    func testRefreshRejectsAnErrorStatus() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EndpointURLProtocol.self]
        EndpointURLProtocol.configure(responseData: Data(), statusCode: 404)
        let cache = EndpointCache(fileURL: Self.tempFileURL(), session: URLSession(configuration: config))

        do {
            _ = try await cache.refresh(viaLoopbackPort: 54321)
            XCTFail("a 404 is not an address list")
        } catch {}
    }

    /// Forgetting a journal while a refresh of its addresses is still out must not let that
    /// refresh write the old journal's addresses back.
    func testARefreshThatStartedBeforeAWipeDoesNotWriteBack() async throws {
        let fileURL = Self.tempFileURL()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SlowEndpointURLProtocol.self]
        let cache = EndpointCache(fileURL: fileURL, session: URLSession(configuration: config))
        await cache.bootstrap(from: Self.pairing(endpoints: []))

        let refresh = Task { try await cache.refresh(viaLoopbackPort: 54321) }
        try await Task.sleep(nanoseconds: 200_000_000)
        await cache.wipe()
        let fetched = try await refresh.value

        XCTAssertNil(fetched)

        let endpoints = await cache.endpoints()
        XCTAssertEqual(endpoints, [])
        let reopened = EndpointCache(fileURL: fileURL)
        let persisted = await reopened.endpoints()
        XCTAssertEqual(persisted, [])
    }

    func testEvictRemovesMatchingEntryAndPersists() async {
        let fileURL = Self.tempFileURL()
        let target = LocalEndpoint(host: "10.0.0.2", port: 9443, scope: "wifi")
        let survivor = LocalEndpoint(host: "10.0.0.3", port: 9443, scope: "wifi")
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.pairing(endpoints: [target, survivor]))

        await cache.evict(host: target.host, port: target.port, scope: target.scope)

        let endpoints = await cache.endpoints()
        XCTAssertFalse(endpoints.contains(.lan(host: target.host, port: target.port, scope: target.scope)))
        XCTAssertTrue(endpoints.contains(.lan(host: survivor.host, port: survivor.port, scope: survivor.scope)))

        let reloadedCache = EndpointCache(fileURL: fileURL)
        let reloadedEndpoints = await reloadedCache.endpoints()
        XCTAssertFalse(reloadedEndpoints.contains(.lan(host: target.host, port: target.port, scope: target.scope)))
        XCTAssertTrue(reloadedEndpoints.contains(.lan(host: survivor.host, port: survivor.port, scope: survivor.scope)))
    }

    func testEvictNonMatchingIdentityIsNoOp() async {
        let fileURL = Self.tempFileURL()
        let endpoint = LocalEndpoint(host: "10.0.0.2", port: 9443, scope: "wifi")
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.pairing(endpoints: [endpoint]))

        await cache.evict(host: "10.0.0.99", port: 9443, scope: "wifi")

        let endpoints = await cache.endpoints()
        XCTAssertEqual(endpoints, [.lan(host: endpoint.host, port: endpoint.port, scope: endpoint.scope)])
    }

    func testWipeDeletesFile() async {
        let fileURL = Self.tempFileURL()
        let cache = EndpointCache(fileURL: fileURL)
        await cache.bootstrap(from: Self.pairing(endpoints: [
            LocalEndpoint(host: "10.0.0.2", port: 9443, scope: "")
        ]))

        await cache.wipe()

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testMalformedJSONReturnsEmptyEndpoints() async throws {
        let fileURL = Self.tempFileURL()
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: fileURL)
        let cache = EndpointCache(fileURL: fileURL)

        let endpoints = await cache.endpoints()

        XCTAssertEqual(endpoints, [])
    }

    private static func tempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("endpoints.json")
    }

    private static func pairing(endpoints: [LocalEndpoint]) -> StoredPairing {
        StoredPairing(
            instanceID: "instance",
            homeLabel: "home",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: String(repeating: "a", count: 64),
            clientCertPEM: "cert",
            clientKeyPEM: "key",
            caChainPEM: "ca",
            relayEnrollment: .enrolled(deviceToken: "token", expiresAt: nil),
            localEndpoints: endpoints,
            pairedAt: Date()
        )
    }

    private static func writeEntries(fileURL: URL, lastSeen: Date) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encodedDate = ISO8601DateFormatter().string(from: lastSeen)
        let json = """
        [{"host":"10.0.0.2","port":9443,"scope":"","lastSeen":"\(encodedDate)"}]
        """
        try Data(json.utf8).write(to: fileURL)
    }
}
