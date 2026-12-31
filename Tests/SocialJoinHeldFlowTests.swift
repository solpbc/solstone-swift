// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import Network
import os
import SolstoneSPL
import XCTest

private nonisolated final class SocialStatusHandlerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    func set(_ value: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        self.lock.withLock { self.handler = value }
    }

    func get() -> (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? {
        self.lock.withLock { self.handler }
    }
}

private nonisolated final class SocialStatusMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let box = SocialStatusHandlerBox()

    static var requestHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? {
        get { self.box.get() }
        set { self.box.set(newValue) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.requestHandler else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.badURL))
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

private nonisolated final class LoopbackSocialStatusFixture: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.solstone.swift.tests.social-status-loopback")
    private let statusLine: String
    private let headers: [(String, String)]
    private let body: Data
    private let requestedPathsLock = OSAllocatedUnfairLock<[String]>(initialState: [])
    private let startup = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: nil)

    var requestedPaths: [String] {
        self.requestedPathsLock.withLock { $0 }
    }

    init(statusLine: String, headers: [(String, String)] = [], body: Data = Data()) throws {
        self.statusLine = statusLine
        self.headers = headers
        self.body = body
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        self.listener = try NWListener(using: parameters)
        self.listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        self.listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let port = self.listener.port {
                    self.resumeStartup(returning: port.rawValue)
                }
            case .failed(let error):
                self.resumeStartup(throwing: error)
            default:
                break
            }
        }
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            self.startup.withLock { $0 = continuation }
            self.listener.start(queue: self.queue)
        }
    }

    func stop() {
        self.listener.cancel()
    }

    private func resumeStartup(returning port: UInt16) {
        let continuation = self.startup.withLock { value -> CheckedContinuation<UInt16, any Error>? in
            let current = value
            value = nil
            return current
        }
        continuation?.resume(returning: port)
    }

    private func resumeStartup(throwing error: any Error) {
        let continuation = self.startup.withLock { value -> CheckedContinuation<UInt16, any Error>? in
            let current = value
            value = nil
            return current
        }
        continuation?.resume(throwing: error)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: self.queue)
        self.receive(on: connection, accumulated: Data())
    }

    private func receive(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var requestData = accumulated
            if let data { requestData.append(data) }
            if requestData.range(of: Data("\r\n\r\n".utf8)) == nil, error == nil, !isComplete {
                self.receive(on: connection, accumulated: requestData)
                return
            }
            if let text = String(data: requestData, encoding: .utf8),
               let firstLine = text.components(separatedBy: "\r\n").first
            {
                let parts = firstLine.split(separator: " ")
                if parts.count >= 2 {
                    self.requestedPathsLock.withLock { $0.append(String(parts[1])) }
                }
            }
            var response = "HTTP/1.1 \(self.statusLine)\r\n"
            for (name, value) in self.headers {
                response += "\(name): \(value)\r\n"
            }
            response += "Content-Length: \(self.body.count)\r\n"
            response += "Connection: close\r\n\r\n"
            var raw = Data(response.utf8)
            raw.append(self.body)
            connection.send(content: raw, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

private nonisolated final class ProbeQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [SocialJoinCapabilityStatus]
    private var recordedPorts: [Int] = []

    init(_ results: [SocialJoinCapabilityStatus]) {
        self.results = results
    }

    var ports: [Int] {
        self.lock.withLock { self.recordedPorts }
    }

    func next(port: Int) -> SocialJoinCapabilityStatus {
        self.lock.withLock {
            self.recordedPorts.append(port)
            if self.results.isEmpty { return .unreachable }
            return self.results.removeFirst()
        }
    }
}

nonisolated final class SocialJoinHeldFlowTests: XCTestCase {
    private static let refA = "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared/3lbkxqpbsmt2c"
    private static let refB = "at:space/did:web:spaces.example.com%3A8443/app.solstone.memory.shared/9xyzkqpbsmt2d"
    private static let encodedRefA =
        "at%3Aspace%2Fdid%3Aplc%3Aewvi7nxzyoun6zhxrhs64oiz%2Fapp.solstone.memory.shared%2F3lbkxqpbsmt2c"
    private static let encodedRefB =
        "at%3Aspace%2Fdid%3Aweb%3Aspaces.example.com%253A8443%2Fapp.solstone.memory.shared%2F9xyzkqpbsmt2d"

    override func tearDown() {
        SocialStatusMockURLProtocol.requestHandler = nil
        super.tearDown()
    }

    private func makeMockHomeClient() -> AuthenticatedHomeClient {
        AuthenticatedHomeClient(sessionFactory: { _ in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SocialStatusMockURLProtocol.self]
            config.connectionProxyDictionary = [:]
            return URLSession(
                configuration: config,
                delegate: JournalVersionRedirectDelegate(),
                delegateQueue: nil
            )
        })
    }

    private func makeTempFileURL() throws -> (directory: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("social-join-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("SocialJoin", isDirectory: true)
            .appendingPathComponent("held-join.json")
        return (dir, file)
    }

    // MARK: - Status probe classification & HTTP transport

    func testFetchSocialStatusClassifies200JSONAndSendsExpectedHeaders() async throws {
        let client = self.makeMockHomeClient()
        let cookieValue = LoopbackCapability.process.cookieHeaderValue

        SocialStatusMockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:7071/app/experiences/api/social/status")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), cookieValue)
            XCTAssertFalse(request.httpShouldHandleCookies)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"enabled":true}"#.utf8))
        }

        let status = await client.fetchSocialStatus(localPort: 7071)
        XCTAssertEqual(status, .supported)
    }

    func testFetchSocialStatusRejectsNonJSON200ResponsesAsUnreachable() async {
        let client = self.makeMockHomeClient()
        let invalidBodies = [
            Data("<!doctype html><html><body>ok</body></html>".utf8),
            Data("[]".utf8),
            Data("\"ok\"".utf8),
            Data(),
            Data("{not-json".utf8),
        ]

        for body in invalidBodies {
            SocialStatusMockURLProtocol.requestHandler = { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, body)
            }
            let status = await client.fetchSocialStatus(localPort: 7071)
            XCTAssertEqual(status, .unreachable)
        }
    }

    func testFetchSocialStatusClassifies404And501AsNeedsUpdate() async {
        let client = self.makeMockHomeClient()
        for code in [404, 501] {
            SocialStatusMockURLProtocol.requestHandler = { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            let status = await client.fetchSocialStatus(localPort: 7071)
            XCTAssertEqual(status, .needsUpdate, "status \(code)")
        }
    }

    func testFetchSocialStatusClassifies302WithoutFollowingRedirectOverRealLoopback() async throws {
        let fixture = try LoopbackSocialStatusFixture(
            statusLine: "302 Found",
            headers: [("Location", "/init")],
            body: Data()
        )
        let port = try await fixture.start()
        defer { fixture.stop() }

        let client = AuthenticatedHomeClient()
        let status = await client.fetchSocialStatus(localPort: Int(port))
        XCTAssertEqual(status, .notReady)
        XCTAssertEqual(fixture.requestedPaths, ["/app/experiences/api/social/status"])
    }

    func testFetchSocialStatusClassifies5xxTransportErrorOversizeAndBadPortAsUnreachable() async {
        let client = self.makeMockHomeClient()

        for code in [500, 502, 503, 401, 403, 301] {
            SocialStatusMockURLProtocol.requestHandler = { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            let status = await client.fetchSocialStatus(localPort: 7071)
            XCTAssertEqual(status, .unreachable, "status \(code)")
        }

        SocialStatusMockURLProtocol.requestHandler = { _ in
            throw URLError(.cannotConnectToHost)
        }
        let transportStatus = await client.fetchSocialStatus(localPort: 7071)
        XCTAssertEqual(transportStatus, .unreachable)

        SocialStatusMockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let oversized = Data(("{\"pad\":\"" + String(repeating: "a", count: 70_000) + "\"}").utf8)
            return (response, oversized)
        }
        let oversizedStatus = await client.fetchSocialStatus(localPort: 7071)
        XCTAssertEqual(oversizedStatus, .unreachable)

        let zeroPortStatus = await client.fetchSocialStatus(localPort: 0)
        let highPortStatus = await client.fetchSocialStatus(localPort: 70_000)
        XCTAssertEqual(zeroPortStatus, .unreachable)
        XCTAssertEqual(highPortStatus, .unreachable)
    }

    // MARK: - Durable held-invite store

    func testHeldSocialJoinStorePersistsValidatesProtectsAndClearsConditionally() throws {
        let (dir, file) = try self.makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HeldSocialJoinStore(fileURL: file)
        XCTAssertNil(store.load())

        // Invalid refs are rejected without touching disk.
        XCTAssertFalse(store.save("at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared/k"))
        XCTAssertFalse(store.save(""))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        // Valid ref saves atomically with 0600 file and 0700 directory permissions.
        XCTAssertTrue(store.save(Self.refA))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(fileMode, 0o600)
        if let protection = fileAttrs[.protectionKey] as? FileProtectionType {
            XCTAssertTrue(
                protection == .completeUntilFirstUserAuthentication || protection == .none,
                "unexpected file protection: \(protection)"
            )
        }
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        // Fresh store instance reloads across restart.
        let reloaded = HeldSocialJoinStore(fileURL: file)
        XCTAssertEqual(reloaded.load()?.spaceRef, Self.refA)

        // Overwrite replaces atomically and leaves no temp residue.
        XCTAssertTrue(store.save(Self.refB))
        XCTAssertEqual(reloaded.load()?.spaceRef, Self.refB)
        let entries = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        XCTAssertEqual(entries, ["held-join.json"])

        // clearIfMatching ignores a stale ref and clears only on exact match.
        XCTAssertFalse(store.clearIfMatching(Self.refA))
        XCTAssertEqual(reloaded.load()?.spaceRef, Self.refB)
        XCTAssertTrue(store.clearIfMatching(Self.refB))
        XCTAssertNil(reloaded.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testHeldSocialJoinStoreRejectsCorruptInvalidOrSymlinkFilesOnLoad() throws {
        let (dir, file) = try self.makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)

        let store = HeldSocialJoinStore(fileURL: file)

        // Invalid space_ref on disk
        try Data(#"{"version":1,"space_ref":"not-a-valid-ref"}"#.utf8).write(to: file)
        XCTAssertNil(store.load())

        // Wrong version on disk
        try Data("{\"version\":2,\"space_ref\":\"\(Self.refA)\"}".utf8).write(to: file)
        XCTAssertNil(store.load())

        // Corrupt JSON
        try Data("{broken".utf8).write(to: file)
        XCTAssertNil(store.load())

        // Oversized file
        try Data(repeating: 0x20, count: 10_000).write(to: file)
        XCTAssertNil(store.load())

        // Symlink refused via O_NOFOLLOW
        try FileManager.default.removeItem(at: file)
        let target = dir.appendingPathComponent("real.json")
        try Data("{\"version\":1,\"space_ref\":\"\(Self.refA)\"}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertNil(store.load())
    }

    @MainActor
    func testRedactedDescriptionsNeverLeakSpaceRef() throws {
        let held = try XCTUnwrap(HeldSocialJoin(spaceRef: Self.refA))
        let parsed = try XCTUnwrap(SocialJoinLink.parse("solstone://social/join?space=" + Self.encodedRefA))
        let request = PendingSocialJoinState.OpenRequest(spaceRef: Self.refA)
        let phases: [SocialJoinGatePhase] = [
            .loadWeb(path: "/app/experiences/?join=" + Self.encodedRefA),
            .waitingForConnection(mode: .explicitJoin, spaceRef: Self.refA),
            .probingInitial(mode: .explicitJoin, spaceRef: Self.refA),
            .initialProbeUnreachable(mode: .explicitJoin, spaceRef: Self.refA),
            .heldCard(kind: .needsUpdate, spaceRef: Self.refA, isChecking: false, notice: nil),
        ]

        let rendered: [String] = [
            String(describing: held),
            String(reflecting: held),
            String(describing: parsed),
            String(reflecting: parsed),
            String(describing: request),
            String(reflecting: request),
        ] + phases.flatMap { [String(describing: $0), String(reflecting: $0)] }

        for text in rendered {
            XCTAssertFalse(text.contains(Self.refA), text)
            XCTAssertFalse(text.contains(Self.encodedRefA), text)
            XCTAssertFalse(text.contains("ewvi7nxzyoun6zhxrhs64oiz"), text)
            XCTAssertFalse(text.contains("3lbkxqpbsmt2c"), text)
        }
    }

    // MARK: - State transitions

    /// The shell lets go of the invite once the journal is open, and that must not start anything.
    @MainActor
    func testLettingGoOfASettledInviteAsksForNothing() async throws {
        let store = MemoryHeldSocialJoinStore()
        let queue = ProbeQueue([.needsUpdate, .supported])
        let state = PendingSocialJoinState(store: store, probeStatus: { port in queue.next(port: port) })
        XCTAssertTrue(state.enqueueJoin(spaceRef: Self.refA))
        let request = PendingSocialJoinState.OpenRequest(spaceRef: Self.refA)
        let model = SocialJoinGateModel(announce: { _ in })
        let openID = UUID()
        model.beginOpen(
            key: .init(openID: openID, path: "/", socialJoinRequestID: request.id), path: "/", socialJoinRequest: request,
            state: state, isPaired: true, journalSendConfirmed: true, localPort: 1, onResolvedWebNavigation: {}
        )
        await model.waitForInFlightProbeForTesting()
        let settled = SocialJoinGateModel.OpenKey(openID: openID, path: "/", socialJoinRequestID: nil)
        XCTAssertFalse(model.isOpen(for: settled), "the owner hasn't answered yet")

        model.openJournalFromCard {}
        XCTAssertTrue(model.isOpen(for: settled))
        XCTAssertFalse(model.isOpen(for: .init(openID: UUID(), path: "/", socialJoinRequestID: nil)), "another open is new")
        XCTAssertFalse(model.isOpen(for: .init(openID: openID, path: "/app/one", socialJoinRequestID: nil)))
    }

    @MainActor
    func testExplicitJoinSupportedClearsHeldInviteAndOpensJoinPath() async {
        let store = MemoryHeldSocialJoinStore()
        let queue = ProbeQueue([.supported])
        let state = PendingSocialJoinState(store: store, probeStatus: { port in queue.next(port: port) })
        XCTAssertTrue(state.enqueueJoin(spaceRef: Self.refA))
        let request = try! XCTUnwrap(state.consume(pairingPresented: false, isPaired: true, journalSendConfirmed: true))

        let gate = SocialJoinGateModel(announce: { _ in XCTFail("unexpected announcement") })
        var navCount = 0
        gate.beginOpen(
            key: .init(openID: request.id, path: "/", socialJoinRequestID: request.id),
            path: "/",
            socialJoinRequest: request,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: { navCount += 1 }
        )
        XCTAssertEqual(gate.phase, .probingInitial(mode: .explicitJoin, spaceRef: Self.refA))
        await gate.waitForInFlightProbeForTesting()

        XCTAssertEqual(gate.phase, .loadWeb(path: "/app/experiences/?join=" + Self.encodedRefA))
        XCTAssertNil(state.loadHeldSpaceRef())
        XCTAssertEqual(navCount, 1)
        XCTAssertEqual(queue.ports, [8080])
    }

    @MainActor
    func testExplicitJoinNeedsUpdateTryAgainOpenJournalAndReplayOnNextOpen() async {
        let store = MemoryHeldSocialJoinStore()
        let queue = ProbeQueue([
            .needsUpdate, // initial explicit open (404/501)
            .needsUpdate, // try again -> still needs update
            .unreachable, // try again -> transport/5xx error stays on card
            .needsUpdate, // normal open -> does not block, loads /
            .supported,   // later normal open -> journal updated, replays join
        ])
        let state = PendingSocialJoinState(store: store, probeStatus: { port in queue.next(port: port) })
        XCTAssertTrue(state.enqueueJoin(spaceRef: Self.refA))
        let request = try! XCTUnwrap(state.consume(pairingPresented: false, isPaired: true, journalSendConfirmed: true))

        var announcements: [String] = []
        let gate = SocialJoinGateModel(announce: { announcements.append($0) })
        var navCount = 0

        // 1. Initial explicit open hits 404/501 -> State A card, invite stays saved.
        gate.beginOpen(
            key: .init(openID: request.id, path: "/", socialJoinRequestID: request.id),
            path: "/",
            socialJoinRequest: request,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: { navCount += 1 }
        )
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .heldCard(kind: .needsUpdate, spaceRef: Self.refA, isChecking: false, notice: nil))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)
        XCTAssertEqual(navCount, 0)
        XCTAssertTrue(announcements.isEmpty)

        // 2. Tap try again -> still needs update, announces status line.
        gate.tryAgainFromCard(
            localPort: 8080,
            state: state,
            onRetryTunnel: {},
            onResolvedWebNavigation: { navCount += 1 }
        )
        XCTAssertEqual(gate.phase, .heldCard(kind: .needsUpdate, spaceRef: Self.refA, isChecking: true, notice: nil))
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .heldCard(kind: .needsUpdate, spaceRef: Self.refA, isChecking: false, notice: .stillNeedsUpdate))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)
        XCTAssertEqual(announcements, [AppStrings.ios_social_join_status_stillneedsupdate()])

        // 3. Tap try again -> unreachable stays on State A card with unreachable notice.
        gate.tryAgainFromCard(
            localPort: 8080,
            state: state,
            onRetryTunnel: {},
            onResolvedWebNavigation: { navCount += 1 }
        )
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .heldCard(kind: .needsUpdate, spaceRef: Self.refA, isChecking: false, notice: .unreachable))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)
        XCTAssertEqual(announcements.last, AppStrings.ios_social_join_status_unreachable())

        // 4. Tap open your journal -> opens /, keeps invite saved.
        gate.openJournalFromCard(onResolvedWebNavigation: { navCount += 1 })
        XCTAssertEqual(gate.phase, .loadWeb(path: "/"))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)
        XCTAssertEqual(navCount, 1)

        // 5. Dismiss & later normal open while still 404 -> does not block, loads /, keeps invite.
        gate.teardown()
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)
        gate.beginOpen(
            key: .init(openID: UUID(), path: "/", socialJoinRequestID: nil),
            path: "/",
            socialJoinRequest: nil,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: { navCount += 1 }
        )
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .loadWeb(path: "/"))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)

        // 6. Later normal open after journal updates (200) -> replays join and clears invite.
        gate.beginOpen(
            key: .init(openID: UUID(), path: "/", socialJoinRequestID: nil),
            path: "/",
            socialJoinRequest: nil,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: { navCount += 1 }
        )
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .loadWeb(path: "/app/experiences/?join=" + Self.encodedRefA))
        XCTAssertNil(state.loadHeldSpaceRef())
        XCTAssertEqual(navCount, 2)
    }

    @MainActor
    func testExplicitJoinNotReady302TryAgainAndDiscard() async {
        let store = MemoryHeldSocialJoinStore()
        let queue = ProbeQueue([.notReady, .notReady, .unreachable])
        let state = PendingSocialJoinState(store: store, probeStatus: { port in queue.next(port: port) })
        XCTAssertTrue(state.enqueueJoin(spaceRef: Self.refA))
        let request = try! XCTUnwrap(state.consume(pairingPresented: false, isPaired: true, journalSendConfirmed: true))

        var announcements: [String] = []
        let gate = SocialJoinGateModel(announce: { announcements.append($0) })
        var navCount = 0

        gate.beginOpen(
            key: .init(openID: request.id, path: "/", socialJoinRequestID: request.id),
            path: "/",
            socialJoinRequest: request,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: { navCount += 1 }
        )
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .heldCard(kind: .notReady, spaceRef: Self.refA, isChecking: false, notice: nil))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)

        // Try again -> still 302
        gate.tryAgainFromCard(localPort: 8080, state: state, onRetryTunnel: {}, onResolvedWebNavigation: { navCount += 1 })
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .heldCard(kind: .notReady, spaceRef: Self.refA, isChecking: false, notice: .stillNotReady))
        XCTAssertEqual(announcements, [AppStrings.ios_social_join_status_stillnotready()])

        // Try again -> unreachable stays on State B card
        gate.tryAgainFromCard(localPort: 8080, state: state, onRetryTunnel: {}, onResolvedWebNavigation: { navCount += 1 })
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .heldCard(kind: .notReady, spaceRef: Self.refA, isChecking: false, notice: .unreachable))
        XCTAssertEqual(announcements.last, AppStrings.ios_social_join_status_unreachable())

        // Discard invite -> clears disk and loads /
        gate.discardInviteFromCard(state: state, onResolvedWebNavigation: { navCount += 1 })
        XCTAssertEqual(gate.phase, .loadWeb(path: "/"))
        XCTAssertNil(state.loadHeldSpaceRef())
        XCTAssertEqual(navCount, 1)

        // Subsequent normal open performs zero probes
        let probesBefore = queue.ports.count
        gate.beginOpen(
            key: .init(openID: UUID(), path: "/", socialJoinRequestID: nil),
            path: "/",
            socialJoinRequest: nil,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: { navCount += 1 }
        )
        XCTAssertEqual(gate.phase, .loadWeb(path: "/"))
        XCTAssertEqual(queue.ports.count, probesBefore)
    }

    @MainActor
    func testNormalOpenWith302DoesNotBlockAndKeepsHeldInvite() async {
        let store = MemoryHeldSocialJoinStore(initialSpaceRef: Self.refA)
        let queue = ProbeQueue([.notReady])
        let state = PendingSocialJoinState(store: store, probeStatus: { port in queue.next(port: port) })
        let gate = SocialJoinGateModel(announce: { _ in XCTFail("unexpected announcement") })

        gate.beginOpen(
            key: .init(openID: UUID(), path: "/", socialJoinRequestID: nil),
            path: "/",
            socialJoinRequest: nil,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: {}
        )
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .loadWeb(path: "/"))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)
    }

    @MainActor
    func testInitialUnreachableUsesErrorPathAndRetryReprobesToSuccess() async {
        let store = MemoryHeldSocialJoinStore()
        let queue = ProbeQueue([.unreachable, .supported])
        let state = PendingSocialJoinState(store: store, probeStatus: { port in queue.next(port: port) })
        XCTAssertTrue(state.enqueueJoin(spaceRef: Self.refA))
        let request = try! XCTUnwrap(state.consume(pairingPresented: false, isPaired: true, journalSendConfirmed: true))

        let gate = SocialJoinGateModel(announce: { _ in XCTFail("unexpected announcement") })
        var navCount = 0
        gate.beginOpen(
            key: .init(openID: request.id, path: "/", socialJoinRequestID: request.id),
            path: "/",
            socialJoinRequest: request,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: { navCount += 1 }
        )
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .initialProbeUnreachable(mode: .explicitJoin, spaceRef: Self.refA))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)

        gate.retryInitialUnreachable(
            localPort: 8080,
            state: state,
            onRetryTunnel: { XCTFail("tunnel already connected") },
            onResolvedWebNavigation: { navCount += 1 }
        )
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .loadWeb(path: "/app/experiences/?join=" + Self.encodedRefA))
        XCTAssertNil(state.loadHeldSpaceRef())
        XCTAssertEqual(navCount, 1)
    }

    @MainActor
    func testOrdinaryOpenLinkIsolationPreservesHeldSocialInviteAndSkipsProbe() throws {
        let confirmationStore = JournalSendConfirmationStore.memory()
        let appConfig = AppConfig(
            confirmationStore: confirmationStore,
            store: PairingCredentialStore(
                confirmationStore: confirmationStore,
                loadPairing: { nil },
                savePairing: { _ in },
                deletePairing: {}
            )
        )
        let pendingJournal = PendingJournalOpenState()
        let queue = ProbeQueue([.supported])
        let pendingSocial = PendingSocialJoinState(
            store: MemoryHeldSocialJoinStore(),
            probeStatus: { port in queue.next(port: port) }
        )
        let handoff = PairingHandoffState()
        let routes = PendingNotificationRouteState()
        let glow = PendingGlowOpenState()
        routes.coordinate(journal: pendingJournal, social: pendingSocial, glow: glow, cancelLiveTap: {})

        ExternalPairLinkIntake.handle(
            url: try XCTUnwrap(URL(string: "solstone://social/join?space=" + Self.encodedRefA)),
            pairingHandoff: handoff,
            appConfig: appConfig,
            pendingJournalOpen: pendingJournal,
            pendingSocialJoin: pendingSocial
        )
        XCTAssertEqual(pendingSocial.loadHeldSpaceRef(), Self.refA)
        XCTAssertNil(pendingJournal.request)

        // Opening an ordinary solstone://open#... link leaves the held social invite untouched.
        ExternalPairLinkIntake.handle(
            url: try XCTUnwrap(URL(string: "solstone://open#AbC-_~173012")),
            pairingHandoff: handoff,
            appConfig: appConfig,
            pendingJournalOpen: pendingJournal,
            pendingSocialJoin: pendingSocial
        )
        XCTAssertEqual(pendingJournal.consume(pairingPresented: false)?.path, "/app/open/AbC-_~173012")
        XCTAssertEqual(pendingSocial.loadHeldSpaceRef(), Self.refA)
        XCTAssertNil(pendingSocial.pendingOpen)

        // Navigating to /app/open/... directly skips probing and preserves the held invite.
        let gate = SocialJoinGateModel(announce: { _ in })
        gate.beginOpen(
            key: .init(openID: UUID(), path: "/app/open/AbC-_~173012", socialJoinRequestID: nil),
            path: "/app/open/AbC-_~173012",
            socialJoinRequest: nil,
            state: pendingSocial,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: {}
        )
        XCTAssertEqual(gate.phase, .loadWeb(path: "/app/open/AbC-_~173012"))
        XCTAssertTrue(queue.ports.isEmpty)
        XCTAssertEqual(pendingSocial.loadHeldSpaceRef(), Self.refA)
    }

    @MainActor
    func testUnpairedOnboardingPairingAndMarkConfirmationHoldUntilReady() async {
        let store = MemoryHeldSocialJoinStore()
        let queue = ProbeQueue([.supported])
        let state = PendingSocialJoinState(store: store, probeStatus: { port in queue.next(port: port) })
        XCTAssertTrue(state.enqueueJoin(spaceRef: Self.refA))

        // While pairing sheet is presented, consume holds the request.
        XCTAssertNil(state.consume(pairingPresented: true, isPaired: false, journalSendConfirmed: false))
        XCTAssertNotNil(state.pendingOpen)

        // Once pairing sheet closes while still unpaired, request opens journal setup;
        // gate waits without probing until paired & confirmed.
        let request = try! XCTUnwrap(state.consume(pairingPresented: false, isPaired: false, journalSendConfirmed: false))
        let gate = SocialJoinGateModel(announce: { _ in })
        gate.beginOpen(
            key: .init(openID: request.id, path: "/", socialJoinRequestID: request.id),
            path: "/",
            socialJoinRequest: request,
            state: state,
            isPaired: false,
            journalSendConfirmed: false,
            localPort: nil,
            onResolvedWebNavigation: {}
        )
        XCTAssertEqual(gate.phase, .waitingForConnection(mode: .explicitJoin, spaceRef: Self.refA))
        XCTAssertTrue(queue.ports.isEmpty)

        // Paired but awaiting mark confirmation still does not probe.
        gate.connectionOrConfirmationChanged(
            previousPort: nil,
            isPaired: true,
            journalSendConfirmed: false,
            localPort: 8080,
            state: state,
            onResolvedWebNavigation: {}
        )
        XCTAssertEqual(gate.phase, .waitingForConnection(mode: .explicitJoin, spaceRef: Self.refA))
        XCTAssertTrue(queue.ports.isEmpty)

        // Requeue-after-auth cancels cleanly if owner backed out without confirming, keeping disk invite.
        state.requeueAfterAuth(spaceRef: Self.refA)
        XCTAssertNil(state.consume(pairingPresented: true, isPaired: true, journalSendConfirmed: false))
        XCTAssertNil(state.consume(pairingPresented: false, isPaired: true, journalSendConfirmed: false))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refA)

        // Requeue-after-auth delivers once paired & confirmed.
        state.requeueAfterAuth(spaceRef: Self.refA)
        let confirmedRequest = state.consume(pairingPresented: false, isPaired: true, journalSendConfirmed: true)
        XCTAssertEqual(confirmedRequest?.spaceRef, Self.refA)

        // Once paired, confirmed, and connected, the waiting gate probes immediately.
        gate.connectionOrConfirmationChanged(
            previousPort: nil,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            state: state,
            onResolvedWebNavigation: {}
        )
        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .loadWeb(path: "/app/experiences/?join=" + Self.encodedRefA))
        XCTAssertNil(state.loadHeldSpaceRef())
    }

    @MainActor
    func testNewerJoinOverwritesOlderInFlightProbeWithoutClearingNewerInvite() async {
        let store = MemoryHeldSocialJoinStore()
        let firstGate = OSAllocatedUnfairLock<CheckedContinuation<SocialJoinCapabilityStatus, Never>?>(initialState: nil)
        let probeCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let state = PendingSocialJoinState(store: store, probeStatus: { _ in
            let call = probeCalls.withLock { count -> Int in
                count += 1
                return count
            }
            if call == 1 {
                return await withCheckedContinuation { continuation in
                    firstGate.withLock { $0 = continuation }
                }
            }
            return .needsUpdate
        })

        XCTAssertTrue(state.enqueueJoin(spaceRef: Self.refA))
        let reqA = try! XCTUnwrap(state.consume(pairingPresented: false, isPaired: true, journalSendConfirmed: true))

        let gate = SocialJoinGateModel(announce: { _ in })
        gate.beginOpen(
            key: .init(openID: reqA.id, path: "/", socialJoinRequestID: reqA.id),
            path: "/",
            socialJoinRequest: reqA,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: {}
        )
        await Task.yield()

        // Second join arrives while first probe is still suspended.
        XCTAssertTrue(state.enqueueJoin(spaceRef: Self.refB))
        let reqB = try! XCTUnwrap(state.consume(pairingPresented: false, isPaired: true, journalSendConfirmed: true))
        gate.beginOpen(
            key: .init(openID: reqB.id, path: "/", socialJoinRequestID: reqB.id),
            path: "/",
            socialJoinRequest: reqB,
            state: state,
            isPaired: true,
            journalSendConfirmed: true,
            localPort: 8080,
            onResolvedWebNavigation: {}
        )
        // Release the stale first probe with `.supported` — it must be ignored and must not clear refB.
        firstGate.withLock { continuation -> CheckedContinuation<SocialJoinCapabilityStatus, Never>? in
            let current = continuation
            continuation = nil
            return current
        }?.resume(returning: .supported)

        await gate.waitForInFlightProbeForTesting()
        XCTAssertEqual(gate.phase, .heldCard(kind: .needsUpdate, spaceRef: Self.refB, isChecking: false, notice: nil))
        XCTAssertEqual(state.loadHeldSpaceRef(), Self.refB)
    }

    // MARK: - Privacy & catalog sanity (no hardcoded prose assertions)

    func testSocialJoinSourcesNeverLogSpaceRef() throws {
        let root = StringLiteralGrepSupport.worktreeRoot()
        let files = try StringLiteralGrepSupport.swiftFiles(
            under: root.appendingPathComponent("Sources/SocialJoin", isDirectory: true)
        ) + [
            root.appendingPathComponent("Sources/JournalLink.swift"),
            root.appendingPathComponent("Sources/Portal/InAppJournalView.swift"),
        ]
        XCTAssertFalse(files.isEmpty)

        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let textLine = String(line)
                let lower = textLine.lowercased()
                let isLogCall = lower.contains("log.")
                    || lower.contains("logger(")
                    || lower.contains("os_log(")
                    || lower.contains("print(")
                    || lower.contains("nslog(")
                if isLogCall {
                    XCTAssertFalse(
                        lower.contains("spaceref") || lower.contains("space_ref"),
                        "possible spaceRef log at \(file.lastPathComponent):\(index + 1): \(textLine)"
                    )
                }
            }
        }
    }

    func testSocialJoinCatalogKeysResolveToNonEmptyStrings() {
        let resolved = [
            AppStrings.ios_social_join_needsupdate_title(),
            AppStrings.ios_social_join_needsupdate_body(),
            AppStrings.ios_social_join_notready_title(),
            AppStrings.ios_social_join_notready_body(),
            AppStrings.ios_social_join_openjournal(),
            AppStrings.ios_social_join_discard(),
            AppStrings.ios_social_join_status_stillneedsupdate(),
            AppStrings.ios_social_join_status_stillnotready(),
            AppStrings.ios_social_join_status_unreachable(),
            AppStrings.ios_lookup_migration_unsupported_action(),
            AppStrings.ios_app_sourcestatecheckinglabel(),
        ]
        for value in resolved {
            XCTAssertFalse(value.isEmpty)
        }
    }
}
