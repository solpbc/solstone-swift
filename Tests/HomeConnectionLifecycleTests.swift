// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import XCTest
import SolstoneSPL
@testable import solstone_swift

private final class StoredHolder: @unchecked Sendable {
    var stored: StoredPairing?
    init(_ stored: StoredPairing? = nil) {
        self.stored = stored
    }
}

private final class LifecycleHandlerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    func set(_ h: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.lock()
        defer { lock.unlock() }
        handler = h
    }

    func get() -> (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? {
        lock.lock()
        defer { lock.unlock() }
        return handler
    }
}

private final class ValueBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _value = newValue
        }
    }
}

private final class AboutRequestContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(HTTPURLResponse, Data), Error>?

    var isPending: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.continuation != nil
    }

    func wait(started: AsyncStream<Void>.Continuation) async throws -> (HTTPURLResponse, Data) {
        try await withCheckedThrowingContinuation { continuation in
            self.lock.lock()
            self.continuation = continuation
            self.lock.unlock()
            started.yield(())
        }
    }

    func resume(with value: (HTTPURLResponse, Data)) {
        self.lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.lock.unlock()
        continuation?.resume(returning: value)
    }
}

private struct LifecycleDelivery: @unchecked Sendable {
    let protocolInstance: HomeConnectionLifecycleTests.MockURLProtocol

    func finish(response: HTTPURLResponse, data: Data) {
        let client = self.protocolInstance.client
        client?.urlProtocol(self.protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self.protocolInstance, didLoad: data)
        client?.urlProtocolDidFinishLoading(self.protocolInstance)
    }

    func fail(error: any Error) {
        self.protocolInstance.client?.urlProtocol(self.protocolInstance, didFailWithError: error)
    }
}

final class HomeConnectionLifecycleTests: XCTestCase {
    final class MockURLProtocol: URLProtocol, @unchecked Sendable {
        private static let box = LifecycleHandlerBox()
        private static let asyncBox = ValueBox<(@Sendable (URLRequest) async throws -> (HTTPURLResponse, Data))?>(nil)

        static var requestHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? {
            get { box.get() }
            set { box.set(newValue) }
        }

        static var asyncRequestHandler: (@Sendable (URLRequest) async throws -> (HTTPURLResponse, Data))? {
            get { asyncBox.value }
            set { asyncBox.value = newValue }
        }

        override class func canInit(with request: URLRequest) -> Bool {
            true
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            if let asyncHandler = MockURLProtocol.asyncRequestHandler {
                let request = self.request
                let delivery = LifecycleDelivery(protocolInstance: self)
                Task { [request, delivery, asyncHandler] in
                    do {
                        let (response, data) = try await asyncHandler(request)
                        delivery.finish(response: response, data: data)
                    } catch {
                        delivery.fail(error: error)
                    }
                }
                return
            }

            guard let handler = MockURLProtocol.requestHandler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }

            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private func makeTestClient() -> AuthenticatedHomeClient {
        AuthenticatedHomeClient(sessionFactory: { _ in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            config.connectionProxyDictionary = [:]
            return URLSession(
                configuration: config,
                delegate: JournalVersionRedirectDelegate(),
                delegateQueue: nil
            )
        })
    }

    private static func extractBody(from request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }

    private func makeSamplePairing(
        instanceID: String = "test-instance",
        relayEnrollment: RelayEnrollment = .unavailable
    ) -> StoredPairing {
        StoredPairing(
            instanceID: instanceID,
            homeLabel: "Alice Journal",
            relayEndpoint: "https://relay.example.com",
            fingerprint: "0123456789abcdef",
            clientCertPEM: CertlessTrustFixtures.leafPEM,
            clientKeyPEM: "KEY",
            caChainPEM: CertlessTrustFixtures.caPEM,
            relayEnrollment: relayEnrollment,
            localEndpoints: [LocalEndpoint(host: "192.168.1.100", port: 7071, scope: "local")],
            pairedAt: Date()
        )
    }

    private func makeJWT(claims: [String: Any]) -> String {
        let header = ["alg": "none", "typ": "JWT"]
        let headerData = try! JSONSerialization.data(withJSONObject: header)
        let payloadData = try! JSONSerialization.data(withJSONObject: claims)

        let headerB64 = headerData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))

        let payloadB64 = payloadData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))

        return "\(headerB64).\(payloadB64).sig"
    }

    override func tearDown() {
        MockURLProtocol.requestHandler = nil
        MockURLProtocol.asyncRequestHandler = nil
        super.tearDown()
    }

    @MainActor
    func testZeroTransferCountPublishesSnapshotAndUpdatesJournalMetadata() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let getResourceJSON = """
        {
            "protocol_version": 1,
            "revision": 1,
            "reported": {
                "name": "Old Phone",
                "platform": "ios",
                "device_type": "phone",
                "app_id": "app.solstone.swift",
                "app_version": "1.0.0"
            },
            "owner_label": null,
            "display_label": "Old Phone",
            "updated_at": null,
            "journal": {
                "name": "Home Server",
                "version": "2.5.0"
            }
        }
        """.data(using: .utf8)!

        let (putSent, putContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                if request.httpMethod == "GET" {
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (response, getResourceJSON)
                } else if request.httpMethod == "PUT" {
                    putContinuation.yield(())
                    let putResponseJSON = """
                    {
                        "protocol_version": 1,
                        "revision": 2,
                        "reported": {
                            "name": "New Phone",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.1"
                        },
                        "owner_label": null,
                        "display_label": "New Phone",
                        "updated_at": null,
                        "journal": {
                            "name": "Home Server",
                            "version": "2.5.0"
                        }
                    }
                    """.data(using: .utf8)!
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (response, putResponseJSON)
                }
            } else if path == "/app/network/api/relay/access" {
                let notConfigured = """
                {
                    "protocol_version": 2,
                    "status": "not_configured"
                }
                """.data(using: .utf8)!
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (response, notConfigured)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeTestClient()
        let snapshot = DeviceDescriptionSnapshot(
            name: "New Phone",
            platform: "ios",
            deviceType: "phone",
            appID: "app.solstone.swift",
            appVersion: "1.0.1"
        )

        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            snapshotProvider: { snapshot }
        )

        jobs.connected(localPort: 7071)

        // Wait for PUT to execute
        var iterator = putSent.makeAsyncIterator()
        _ = await iterator.next()

        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(journalVersion.name, "Home Server")
        XCTAssertEqual(journalVersion.version, "2.5.0")
        XCTAssertTrue(journalVersion.isCurrent)
        XCTAssertTrue(store.isLiveRelayDisabled)
    }

    @MainActor
    func testPendingAboutBodyDoesNotDelayClientsSelfGETOrPUT() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-about-pending")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )
        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let continuationBox = AboutRequestContinuationBox()
        let (aboutStarted, aboutStartedSignal) = AsyncStream<Void>.makeStream()
        let (clientRequests, clientRequestSignal) = AsyncStream<String>.makeStream()
        let (metadataChanges, metadataChangeSignal) = AsyncStream<Void>.makeStream()
        journalVersion.onChange = { metadataChangeSignal.yield(()) }

        MockURLProtocol.asyncRequestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/api/system/about" {
                return try await continuationBox.wait(started: aboutStartedSignal)
            }
            if path == "/app/network/api/clients/self", request.httpMethod == "GET" {
                clientRequestSignal.yield("GET")
                let json = #"{"protocol_version":1,"revision":1,"reported":{"name":"Old","platform":"ios","device_type":"phone","app_id":"app.solstone.swift","app_version":"1.0.0"},"owner_label":null,"display_label":"Old","updated_at":null,"journal":{"name":"Home","version":"3.0.0"}}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, json)
            }
            if path == "/app/network/api/clients/self", request.httpMethod == "PUT" {
                clientRequestSignal.yield("PUT")
                let json = #"{"protocol_version":1,"revision":2,"reported":{"name":"New Phone","platform":"ios","device_type":"phone","app_id":"app.solstone.swift","app_version":"1.0.0"},"owner_label":null,"display_label":"New Phone","updated_at":null,"journal":{"name":"Home","version":"3.0.0"}}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: makeTestClient(),
            deadline: .seconds(5),
            snapshotProvider: {
                DeviceDescriptionSnapshot(name: "New Phone", platform: "ios", deviceType: "phone", appID: "app.solstone.swift", appVersion: "1.0.0")
            }
        )
        jobs.connected(localPort: 7071)

        var aboutIterator = aboutStarted.makeAsyncIterator()
        _ = await aboutIterator.next()
        XCTAssertTrue(continuationBox.isPending)

        var requestIterator = clientRequests.makeAsyncIterator()
        let first = await requestIterator.next()
        let second = await requestIterator.next()
        XCTAssertEqual(Set([first, second].compactMap { $0 }), Set(["GET", "PUT"]))
        XCTAssertTrue(continuationBox.isPending)
        var metadataIterator = metadataChanges.makeAsyncIterator()
        _ = await metadataIterator.next()
        _ = await metadataIterator.next()
        XCTAssertEqual(journalVersion.version, "3.0.0")
        let versionObservedAtBeforeAbout = journalVersion.versionObservedAt
        XCTAssertTrue(continuationBox.isPending)

        let aboutValue = AboutBlock.line(
            name: "journal", version: "v3.0.0", os: "ubuntu", osVersion: "24.04", arch: "x86_64"
        )
        let aboutJSON = try JSONSerialization.data(withJSONObject: [
            "protocol_version": 1, "version": "v3.0.0", "os": "ubuntu", "os_version": "24.04",
            "arch": "x86_64", "about": aboutValue, "hostname": "not stored",
        ])
        let aboutResponse = HTTPURLResponse(url: URL(string: "http://127.0.0.1:7071/api/system/about")!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        continuationBox.resume(with: (aboutResponse, aboutJSON))

        for _ in 0..<4 where journalVersion.journalOS == nil {
            _ = await metadataIterator.next()
        }
        XCTAssertEqual(journalVersion.journalOS, "ubuntu")
        XCTAssertEqual(journalVersion.journalOSVersion, "24.04")
        XCTAssertEqual(journalVersion.journalArch, "x86_64")
        XCTAssertEqual(journalVersion.version, "3.0.0")
        XCTAssertTrue(journalVersion.isCurrent)
        XCTAssertEqual(journalVersion.versionObservedAt, versionObservedAtBeforeAbout)
        jobs.disconnected()
    }

    @MainActor
    func testAbout404AndMismatchedLineLeaveAcceptedVersionVersionOnly() async throws {
        struct Snapshot {
            let version: String?
            let isCurrent: Bool
            let journalOS: String?
            let hostFactsAcceptedAt: TimeInterval?
            let versionObservedAt: TimeInterval?
        }
        func runAboutFailure(statusCode: Int, body: Data) async throws -> Snapshot {
            let pairing = self.makeSamplePairing(instanceID: "inst-about-failure-\(statusCode)")
            let holder = StoredHolder(pairing)
            let store = PairingCredentialStore(
                loadPairing: { holder.stored },
                savePairing: { holder.stored = $0 },
                deletePairing: { holder.stored = nil }
            )
            let suite = "LifecycleTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let metadata = JournalVersionMetadata(defaults: defaults) { _ in nil }
            metadata.setIdentity(journalVersionMetadataIdentity(for: pairing))
            metadata.noteConnected(localPort: 7071)
            _ = metadata.applyValidated(name: "Home", version: "2.0.0", pairingIdentity: journalVersionMetadataIdentity(for: pairing)!)
            metadata.acceptHostFacts(
                os: "old-os", osVersion: "1", arch: "old-arch", build: "old-build",
                identity: journalVersionMetadataIdentity(for: pairing)!, activePort: 7071, version: "2.0.0",
                now: Date(timeIntervalSince1970: 10)
            )

            let (aboutStarted, aboutSignal) = AsyncStream<Void>.makeStream()
            let (metadataChanges, metadataSignal) = AsyncStream<Void>.makeStream()
            metadata.onChange = { metadataSignal.yield(()) }
            MockURLProtocol.asyncRequestHandler = { request in
                let path = request.url?.path ?? ""
                if path == "/api/system/about" {
                    aboutSignal.yield(())
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!,
                        body
                    )
                }
                if path == "/app/network/api/clients/self" {
                    let json = #"{"protocol_version":1,"revision":1,"reported":{"name":"Phone","platform":"ios","device_type":"phone","app_id":"app.solstone.swift","app_version":"1.0.0"},"owner_label":null,"display_label":"Phone","updated_at":null,"journal":{"name":"Home","version":"3.0.0"}}"#.data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let jobs = HomeAuthenticatedJobs(
                store: store,
                journalVersion: metadata,
                client: self.makeTestClient(),
                deadline: .seconds(2),
                snapshotProvider: {
                    DeviceDescriptionSnapshot(name: "Phone", platform: "ios", deviceType: "phone", appID: "app.solstone.swift", appVersion: "1.0.0")
                }
            )
            jobs.connected(localPort: 7071)
            var aboutIterator = aboutStarted.makeAsyncIterator()
            _ = await aboutIterator.next()
            var changeIterator = metadataChanges.makeAsyncIterator()
            while metadata.version != "3.0.0" {
                _ = await changeIterator.next()
            }
            try await Task.sleep(for: .milliseconds(25))
            let snapshot = Snapshot(
                version: metadata.version,
                isCurrent: metadata.isCurrent,
                journalOS: metadata.journalOS,
                hostFactsAcceptedAt: metadata.hostFactsAcceptedAt,
                versionObservedAt: metadata.versionObservedAt
            )
            jobs.disconnected()
            return snapshot
        }

        let notFound = try await runAboutFailure(statusCode: 404, body: Data())
        XCTAssertEqual(notFound.version, "3.0.0")
        XCTAssertTrue(notFound.isCurrent)
        XCTAssertNil(notFound.journalOS)
        XCTAssertNil(notFound.hostFactsAcceptedAt)
        XCTAssertNotNil(notFound.versionObservedAt)

        let mismatchedAbout = AboutBlock.line(
            name: "journal", version: "3.0.0", os: "ubuntu", osVersion: "24.04", arch: "arm64"
        )
        let mismatch = try JSONSerialization.data(withJSONObject: [
            "protocol_version": 1, "version": "3.0.0", "os": "ubuntu", "os_version": "24.04",
            "arch": "x86_64", "about": mismatchedAbout,
        ])
        let rejected = try await runAboutFailure(statusCode: 200, body: mismatch)
        XCTAssertEqual(rejected.version, "3.0.0")
        XCTAssertTrue(rejected.isCurrent)
        XCTAssertNil(rejected.journalOS)
        XCTAssertNil(rejected.hostFactsAcceptedAt)
        XCTAssertNotNil(rejected.versionObservedAt)
    }

    @MainActor
    func testConflictRetriesPUTOnceWithNewestSnapshot() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let getCounter = ValueBox<Int>(0)
        let putCounter = ValueBox<Int>(0)

        let (retryDone, retryContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                if request.httpMethod == "GET" {
                    let getCount = getCounter.value + 1
                    getCounter.value = getCount
                    let rev = getCount == 1 ? 1 : 2
                    let json = """
                    {
                        "protocol_version": 1,
                        "revision": \(rev),
                        "reported": {
                            "name": "Old Phone",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.0"
                        },
                        "owner_label": null,
                        "display_label": "Old Phone",
                        "updated_at": null,
                        "journal": { "name": "Home", "version": "2.0.0" }
                    }
                    """.data(using: .utf8)!
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (response, json)
                } else if request.httpMethod == "PUT" {
                    let putCount = putCounter.value + 1
                    putCounter.value = putCount
                    if putCount == 1 {
                        // 409 Conflict
                        let response = HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!
                        return (response, Data())
                    } else {
                        // 200 OK on retry
                        retryContinuation.yield(())
                        let json = """
                        {
                            "protocol_version": 1,
                            "revision": 3,
                            "reported": {
                                "name": "New Phone",
                                "platform": "ios",
                                "device_type": "phone",
                                "app_id": "app.solstone.swift",
                                "app_version": "1.0.1"
                            },
                            "owner_label": null,
                            "display_label": "New Phone",
                            "updated_at": null,
                            "journal": { "name": "Home", "version": "2.0.0" }
                        }
                        """.data(using: .utf8)!
                        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                        return (response, json)
                    }
                }
            } else if path == "/app/network/api/relay/access" {
                let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeTestClient()
        let snapshot = DeviceDescriptionSnapshot(
            name: "New Phone",
            platform: "ios",
            deviceType: "phone",
            appID: "app.solstone.swift",
            appVersion: "1.0.1"
        )

        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            snapshotProvider: { snapshot }
        )

        jobs.connected(localPort: 7071)

        var iterator = retryDone.makeAsyncIterator()
        _ = await iterator.next()

        XCTAssertEqual(putCounter.value, 2)
        XCTAssertEqual(getCounter.value, 2)
    }

    @MainActor
    func testConcurrentNameChangesCoalesceIntoAtMostOneWaitingTask() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let putCounter = ValueBox<Int>(0)
        let (firstPutInFlight, firstPutContinuation) = AsyncStream<Void>.makeStream()
        let (releaseFirstPut, releaseContinuation) = AsyncStream<Void>.makeStream()
        let (allPutsDone, allPutsContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                if request.httpMethod == "GET" {
                    let json = """
                    {
                        "protocol_version": 1,
                        "revision": 1,
                        "reported": {
                            "name": "Initial",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.0"
                        },
                        "owner_label": null,
                        "display_label": "Initial",
                        "updated_at": null,
                        "journal": { "name": "Home", "version": "1.0.0" }
                    }
                    """.data(using: .utf8)!
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (response, json)
                } else if request.httpMethod == "PUT" {
                    let count = putCounter.value + 1
                    putCounter.value = count
                    if count == 1 {
                        firstPutContinuation.yield(())
                        var iter = releaseFirstPut.makeAsyncIterator()
                        _ = Task { _ = await iter.next() }
                    } else if count == 2 {
                        allPutsContinuation.yield(())
                    }
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    let putResp = """
                    {
                        "protocol_version": 1,
                        "revision": \(count + 1),
                        "reported": {
                            "name": "Updated",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.0"
                        },
                        "owner_label": null,
                        "display_label": "Updated",
                        "updated_at": null,
                        "journal": { "name": "Home", "version": "1.0.0" }
                    }
                    """.data(using: .utf8)!
                    return (response, putResp)
                }
            } else if path == "/app/network/api/relay/access" {
                let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeTestClient()
        var currentName = "Name A"
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            snapshotProvider: {
                DeviceDescriptionSnapshot(
                    name: currentName,
                    platform: "ios",
                    deviceType: "phone",
                    appID: "app.solstone.swift",
                    appVersion: "1.0.0"
                )
            }
        )

        jobs.connected(localPort: 7071)

        // Wait for first PUT to be in flight
        var firstIter = firstPutInFlight.makeAsyncIterator()
        _ = await firstIter.next()

        // Multiple concurrent updates while first PUT is in flight
        currentName = "Name B"
        jobs.connected(localPort: 7071)
        currentName = "Name C"
        jobs.connected(localPort: 7071)
        currentName = "Name Final"
        jobs.connected(localPort: 7071)

        // Release first PUT
        releaseContinuation.yield(())

        // Wait for second PUT to finish
        var allIter = allPutsDone.makeAsyncIterator()
        _ = await allIter.next()

        try await Task.sleep(nanoseconds: 50_000_000)

        // Total PUTs should be exactly 2 (initial + 1 coalesced final update)
        XCTAssertEqual(putCounter.value, 2)
    }

    @MainActor
    func testSlowHomeTimesOutFreedSlotAndNextConnectionSucceeds() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let (metadataUpdated, metadataUpdatedContinuation) = AsyncStream<Void>.makeStream()
        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))
        journalVersion.onChange = {
            metadataUpdatedContinuation.yield(())
        }

        let isHanging = ValueBox<Bool>(true)

        MockURLProtocol.asyncRequestHandler = { request in
            let path = request.url?.path ?? ""
            if isHanging.value {
                try? await Task.sleep(nanoseconds: 500_000_000)
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (response, Data())
            } else {
                if path == "/app/network/api/clients/self" {
                    let json = """
                    {
                        "protocol_version": 1,
                        "revision": 1,
                        "reported": {
                            "name": "Current",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.0"
                        },
                        "owner_label": null,
                        "display_label": "Current",
                        "updated_at": null,
                        "journal": { "name": "Recovered Home", "version": "3.0.0" }
                    }
                    """.data(using: .utf8)!
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (response, json)
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
        }

        let client = makeTestClient()
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            deadline: .milliseconds(150)
        )

        // 1. First connection hangs and times out
        jobs.connected(localPort: 7071)
        try await Task.sleep(nanoseconds: 200_000_000)

        // 2. Second connection succeeds immediately
        var iter = metadataUpdated.makeAsyncIterator()
        isHanging.value = false
        jobs.connected(localPort: 7071)

        _ = await iter.next()

        XCTAssertEqual(journalVersion.name, "Recovered Home")
        XCTAssertEqual(journalVersion.version, "3.0.0")
        XCTAssertTrue(journalVersion.isCurrent)
    }

    @MainActor
    func testOlderHome404FallsBackToStatusGET() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let (statusDone, statusContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            } else if path == "/api/system/status" {
                statusContinuation.yield(())
                let json = """
                {
                    "version": {
                        "current": "2.1.0"
                    }
                }
                """.data(using: .utf8)!
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (response, json)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let client = makeTestClient()
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client
        )

        jobs.connected(localPort: 7071)

        var iter = statusDone.makeAsyncIterator()
        _ = await iter.next()
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(journalVersion.version, "2.1.0")
        XCTAssertTrue(journalVersion.isCurrent)
    }

    @MainActor
    func testUnsupported501Or400DoesNotFallBackToStatusGET() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let statusAttempted = ValueBox<Bool>(false)
        let (clientsDone, clientsContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                clientsContinuation.yield(())
                let response = HTTPURLResponse(url: request.url!, statusCode: 501, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            } else if path == "/api/system/status" {
                statusAttempted.value = true
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeTestClient()
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client
        )

        jobs.connected(localPort: 7071)

        var iter = clientsDone.makeAsyncIterator()
        _ = await iter.next()
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(statusAttempted.value)
        XCTAssertNil(journalVersion.version)
        XCTAssertFalse(journalVersion.isCurrent)
    }

    @MainActor
    func testUnchangedReportedDescriptionGETOnlyNoPUT() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))
        let metadataAccepted = self.expectation(description: "unchanged client description's journal version accepted")
        journalVersion.onChange = { [weak journalVersion] in
            if journalVersion?.version == "2.0.0" { metadataAccepted.fulfill() }
        }
        defer { journalVersion.onChange = nil }

        let putAttempted = ValueBox<Bool>(false)
        let (getDone, getContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                if request.httpMethod == "GET" {
                    let json = """
                    {
                        "protocol_version": 1,
                        "revision": 2,
                        "reported": {
                            "name": "Same Phone",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.0"
                        },
                        "owner_label": null,
                        "display_label": "Same Phone",
                        "updated_at": null,
                        "journal": { "name": "Home", "version": "2.0.0" }
                    }
                    """.data(using: .utf8)!
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    getContinuation.yield(())
                    return (response, json)
                } else if request.httpMethod == "PUT" {
                    putAttempted.value = true
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (response, Data())
                }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let client = makeTestClient()
        let snapshot = DeviceDescriptionSnapshot(
            name: "Same Phone",
            platform: "ios",
            deviceType: "phone",
            appID: "app.solstone.swift",
            appVersion: "1.0.0"
        )
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            snapshotProvider: { snapshot }
        )
        defer { jobs.disconnected() }

        jobs.connected(localPort: 7071)

        var iter = getDone.makeAsyncIterator()
        _ = await iter.next()
        await self.fulfillment(of: [metadataAccepted], timeout: 2)
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(putAttempted.value)
        XCTAssertEqual(journalVersion.version, "2.0.0")
        XCTAssertTrue(journalVersion.isCurrent)
    }

    @MainActor
    func testOwnerLabelOverridePreservedOnServer() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let capturedPutData = ValueBox<Data?>(nil)
        let (putDone, putContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                if request.httpMethod == "GET" {
                    let json = """
                    {
                        "protocol_version": 1,
                        "revision": 1,
                        "owner_label": "Mom's Phone",
                        "display_label": "Mom's Phone",
                        "updated_at": null,
                        "reported": {
                            "name": "Old Name",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.0"
                        },
                        "journal": { "name": "Home", "version": "1.0.0" }
                    }
                    """.data(using: .utf8)!
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (response, json)
                } else if request.httpMethod == "PUT" {
                    capturedPutData.value = Self.extractBody(from: request)
                    putContinuation.yield(())
                    let putResp = """
                    {
                        "protocol_version": 1,
                        "revision": 2,
                        "owner_label": "Mom's Phone",
                        "display_label": "Mom's Phone",
                        "updated_at": null,
                        "reported": {
                            "name": "New Local Name",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.0"
                        },
                        "journal": { "name": "Home", "version": "1.0.0" }
                    }
                    """.data(using: .utf8)!
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (response, putResp)
                }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let client = makeTestClient()
        let snapshot = DeviceDescriptionSnapshot(
            name: "New Local Name",
            platform: "ios",
            deviceType: "phone",
            appID: "app.solstone.swift",
            appVersion: "1.0.0"
        )
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            snapshotProvider: { snapshot }
        )

        jobs.connected(localPort: 7071)

        var iter = putDone.makeAsyncIterator()
        _ = await iter.next()

        let putData = try XCTUnwrap(capturedPutData.value)
        let putJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: putData) as? [String: Any])
        XCTAssertNil(putJSON["owner_label"])
        let reported = try XCTUnwrap(putJSON["reported"] as? [String: Any])
        XCTAssertEqual(reported["name"] as? String, "New Local Name")
    }

    @MainActor
    func testProgressionLANReadyThenRemoteNotConfiguredSettles() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let instance = "inst-1"
        let claims: [String: Any] = [
            "iss": "solstone-journal",
            "sub": "instance:\(instance)",
            "aud": "spl-relay",
            "scope": "session.dial",
            "ver": 2,
            "instance_id": instance,
            "iat": 1_700_000_000,
            "exp": 1_893_456_000,
            "jti": "jwt-1"
        ]
        let token = makeJWT(claims: claims)
        let readyJSON = """
        {
            "protocol_version": 2,
            "status": "ready",
            "instance_id": "\(instance)",
            "relay_origin": "https://relay.example.com",
            "device_token": "\(token)",
            "expires_at": "2030-01-01T00:00:00Z"
        }
        """.data(using: .utf8)!

        let notConfiguredJSON = """
        {
            "protocol_version": 2,
            "status": "not_configured"
        }
        """.data(using: .utf8)!

        let currentRelayResponse = ValueBox<Data>(readyJSON)
        let (actionDone, actionContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/relay/access" {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                actionContinuation.yield(())
                return (response, currentRelayResponse.value)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let client = makeTestClient()
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client
        )

        var iter = actionDone.makeAsyncIterator()

        // 1. LAN connection -> ready access acquired
        jobs.connected(localPort: 7071)
        _ = await iter.next()
        try await Task.sleep(nanoseconds: 50_000_000)

        if case .enrolled(let devToken, _) = try store.load()?.relayEnrollment {
            XCTAssertEqual(devToken, token)
        } else {
            XCTFail("Expected enrolled")
        }
        XCTAssertFalse(store.isLiveRelayDisabled)

        // 2. Remote connection -> not_configured disables relay
        currentRelayResponse.value = notConfiguredJSON
        jobs.connected(localPort: 7071)
        _ = await iter.next()
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(store.isLiveRelayDisabled)
        XCTAssertEqual(try store.load()?.relayEnrollment, .unavailable)
    }

    @MainActor
    func testDisconnectCancelsAndFencesLateIO() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let (canProceed, proceedContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                // Block until test triggers disconnection
                var iter = canProceed.makeAsyncIterator()
                _ = Task {
                    _ = await iter.next()
                }
                let json = """
                {
                    "protocol_version": 1,
                    "revision": 1,
                    "reported": {
                        "name": "Old Phone",
                        "platform": "ios",
                        "device_type": "phone",
                        "app_id": "app.solstone.swift",
                        "app_version": "1.0.0"
                    },
                    "owner_label": null,
                    "display_label": "Old Phone",
                    "updated_at": null,
                    "journal": { "name": "Late Journal", "version": "9.9.9" }
                }
                """.data(using: .utf8)!
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (response, json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeTestClient()
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client
        )

        jobs.connected(localPort: 7071)
        jobs.disconnected()

        proceedContinuation.yield(())
        try await Task.sleep(nanoseconds: 50_000_000)

        // Metadata was not updated because disconnection fenced it
        XCTAssertNil(journalVersion.version)
        XCTAssertNil(journalVersion.name)
        XCTAssertFalse(journalVersion.isCurrent)
    }

    @MainActor
    func testTunnelManagerForceConnectedTriggersHomeJobsPut() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let (putSent, putContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                if request.httpMethod == "GET" {
                    let json = """
                    {
                        "protocol_version": 1,
                        "revision": 1,
                        "reported": {
                            "name": "Old Phone",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.0"
                        },
                        "owner_label": null,
                        "display_label": "Old Phone",
                        "updated_at": null,
                        "journal": {
                            "name": "Home Server",
                            "version": "2.5.0"
                        }
                    }
                    """.data(using: .utf8)!
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (response, json)
                } else if request.httpMethod == "PUT" {
                    putContinuation.yield(())
                    let putResp = """
                    {
                        "protocol_version": 1,
                        "revision": 2,
                        "reported": {
                            "name": "New Local Name",
                            "platform": "ios",
                            "device_type": "phone",
                            "app_id": "app.solstone.swift",
                            "app_version": "1.0.0"
                        },
                        "owner_label": null,
                        "display_label": "New Local Name",
                        "updated_at": null,
                        "journal": {
                            "name": "Home Server",
                            "version": "2.5.0"
                        }
                    }
                    """.data(using: .utf8)!
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    return (response, putResp)
                }
            } else if path == "/app/network/api/relay/access" {
                let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let client = makeTestClient()
        let snapshot = DeviceDescriptionSnapshot(
            name: "New Local Name",
            platform: "ios",
            deviceType: "phone",
            appID: "app.solstone.swift",
            appVersion: "1.0.0"
        )
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            snapshotProvider: { snapshot }
        )

        let transport = MockCFTunnelTransport()
        let endpointCache = EndpointCache(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let tunnelManager = TunnelManager(
            transport: transport,
            endpointCache: endpointCache,
            store: store,
            activeLocalTransferCountProvider: { 0 },
            journalVersion: journalVersion,
            homeJobs: jobs
        )

        tunnelManager.forceConnected(port: 7071, via: .lan)

        var iter = putSent.makeAsyncIterator()
        _ = await iter.next()

        XCTAssertEqual(journalVersion.version, "2.5.0")
        XCTAssertEqual(journalVersion.name, "Home Server")
        XCTAssertTrue(journalVersion.isCurrent)
    }

    @MainActor
    func testTimeoutWithCancellationInsensitiveMockDoesNotPublishAndNextConnectedRunsSlot() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))
        let metadataAccepted = self.expectation(description: "reconnected journal version accepted")
        journalVersion.onChange = { [weak journalVersion] in
            if journalVersion?.version == "1.0.0" { metadataAccepted.fulfill() }
        }
        defer { journalVersion.onChange = nil }

        let (firstCallStarted, firstCallStartedContinuation) = AsyncStream<Void>.makeStream()
        let (secondCallDone, secondCallDoneContinuation) = AsyncStream<Void>.makeStream()
        let (releaseFirstCall, releaseFirstCallContinuation) = AsyncStream<Void>.makeStream()
        defer { releaseFirstCallContinuation.finish() }
        let lateResponseReturned = self.expectation(description: "cancelled request's late response returned")

        let clientsSelfCount = OSAllocatedUnfairLock(initialState: 0)
        MockURLProtocol.asyncRequestHandler = { request in
            if request.url?.path == "/app/network/api/relay/access" {
                let json = """
                {
                    "protocol_version": 1,
                    "state": "not_configured"
                }
                """.data(using: .utf8)!
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (response, json)
            }
            guard request.url?.path == "/app/network/api/clients/self", request.httpMethod == "GET" else {
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }

            let count = clientsSelfCount.withLock { count -> Int in
                let current = count
                count += 1
                return current
            }
            if count == 0 {
                firstCallStartedContinuation.yield(())
                // stopLoading deliberately does not cancel the mock's delivery task.
                // Hold this response without blocking URLProtocol's work queue.
                var release = releaseFirstCall.makeAsyncIterator()
                _ = await release.next()
                let json = """
                {
                    "protocol_version": 1,
                    "revision": 1,
                    "reported": {
                        "name": "Phone",
                        "platform": "ios",
                        "device_type": "phone",
                        "app_id": "app.solstone.swift",
                        "app_version": "1.0.0"
                    },
                    "owner_label": null,
                    "display_label": "Phone",
                    "updated_at": null,
                    "journal": { "name": "Late Server", "version": "9.9.9" }
                }
                """.data(using: .utf8)!
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                lateResponseReturned.fulfill()
                return (response, json)
            } else {
                let json = """
                {
                    "protocol_version": 1,
                    "revision": 1,
                    "reported": {
                        "name": "Phone",
                        "platform": "ios",
                        "device_type": "phone",
                        "app_id": "app.solstone.swift",
                        "app_version": "1.0.0"
                    },
                    "owner_label": null,
                    "display_label": "Phone",
                    "updated_at": null,
                    "journal": { "name": "Real Server", "version": "1.0.0" }
                }
                """.data(using: .utf8)!
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                secondCallDoneContinuation.yield(())
                return (response, json)
            }
        }

        let client = makeTestClient()
        let snapshot = DeviceDescriptionSnapshot(
            name: "Phone",
            platform: "ios",
            deviceType: "phone",
            appID: "app.solstone.swift",
            appVersion: "1.0.0"
        )
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            deadline: .milliseconds(200),
            snapshotProvider: { snapshot }
        )
        defer { jobs.disconnected() }

        var firstIter = firstCallStarted.makeAsyncIterator()
        var secondIter = secondCallDone.makeAsyncIterator()

        jobs.connected(localPort: 7071)
        _ = await firstIter.next()

        try await Task.sleep(nanoseconds: 250_000_000)

        jobs.disconnected()
        jobs.connected(localPort: 7071)
        _ = await secondIter.next()
        await self.fulfillment(of: [metadataAccepted], timeout: 2)
        releaseFirstCallContinuation.yield(())
        await self.fulfillment(of: [lateResponseReturned], timeout: 2)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(journalVersion.version, "1.0.0")
        XCTAssertEqual(journalVersion.name, "Real Server")
    }

    @MainActor
    func testGETInFlightVsDisableUnpairSameHomeApplyPairingDoesNotCommit() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let (inFlightReady, inFlightReadyContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            inFlightReadyContinuation.yield(())
            Thread.sleep(forTimeInterval: 0.2)
            let json = """
            {
                "protocol_version": 1,
                "revision": 1,
                "reported": {
                    "name": "Phone",
                    "platform": "ios",
                    "device_type": "phone",
                    "app_id": "app.solstone.swift",
                    "app_version": "1.0.0"
                },
                "owner_label": null,
                "display_label": "Phone",
                "updated_at": null,
                "journal": { "name": "Stale Server", "version": "9.0.0" }
            }
            """.data(using: .utf8)!
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (response, json)
        }

        let client = makeTestClient()
        let snapshot = DeviceDescriptionSnapshot(
            name: "Phone",
            platform: "ios",
            deviceType: "phone",
            appID: "app.solstone.swift",
            appVersion: "1.0.0"
        )
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            snapshotProvider: { snapshot }
        )

        var iter = inFlightReady.makeAsyncIterator()
        jobs.connected(localPort: 7071)
        _ = await iter.next()

        _ = try? await store.disableRelayAccess(pairingGen: 0, mutationGen: 0)
        _ = try? store.clearPairing()
        _ = try? await store.applyPairing(pairing)

        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertNil(journalVersion.version)
    }

    @MainActor
    func testBothLanesViaTunnelManagerConnectStateDidSetWithZeroTransferCount() async throws {
        let pairing = makeSamplePairing(instanceID: "inst-1")
        let holder = StoredHolder(pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.stored },
            savePairing: { holder.stored = $0 },
            deletePairing: { holder.stored = nil }
        )

        let defaultsSuite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let journalVersion = JournalVersionMetadata(defaults: defaults) { _ in nil }
        journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))

        let (metaSent, metaContinuation) = AsyncStream<Void>.makeStream()
        let (accessSent, accessContinuation) = AsyncStream<Void>.makeStream()

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/app/network/api/clients/self" {
                metaContinuation.yield(())
                let json = """
                {
                    "protocol_version": 1,
                    "revision": 1,
                    "reported": {
                        "name": "Local Phone",
                        "platform": "ios",
                        "device_type": "phone",
                        "app_id": "app.solstone.swift",
                        "app_version": "1.0.0"
                    },
                    "owner_label": null,
                    "display_label": "Local Phone",
                    "updated_at": null,
                    "journal": {
                        "name": "Live Server",
                        "version": "3.0.0"
                    }
                }
                """.data(using: .utf8)!
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (response, json)
            } else if path == "/app/network/api/relay/access" {
                accessContinuation.yield(())
                let notConfigured = """
                {
                    "protocol_version": 2,
                    "status": "not_configured"
                }
                """.data(using: .utf8)!
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (response, notConfigured)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let client = makeTestClient()
        let snapshot = DeviceDescriptionSnapshot(
            name: "Local Phone",
            platform: "ios",
            deviceType: "phone",
            appID: "app.solstone.swift",
            appVersion: "1.0.0"
        )
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: journalVersion,
            client: client,
            snapshotProvider: { snapshot }
        )

        let transport = MockCFTunnelTransport()
        let endpointCache = EndpointCache(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let tunnelManager = TunnelManager(
            transport: transport,
            endpointCache: endpointCache,
            store: store,
            activeLocalTransferCountProvider: { 0 },
            journalVersion: journalVersion,
            homeJobs: jobs
        )

        tunnelManager.forceConnected(port: 7071, via: .lan)

        var metaIter = metaSent.makeAsyncIterator()
        var accessIter = accessSent.makeAsyncIterator()

        _ = await metaIter.next()
        _ = await accessIter.next()

        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(tunnelManager.state, TunnelState.connected(localPort: 7071, via: .lan))
        XCTAssertEqual(journalVersion.version, "3.0.0")
        XCTAssertEqual(journalVersion.name, "Live Server")
        XCTAssertTrue(store.isLiveRelayDisabled)
    }
    @MainActor
    func testPortChangeRetiresBlockedOldMetadataAndRunsNewLane() async throws {
        try await checkReplacementConnection(samePort: false)
    }

    @MainActor
    func testSamePortNewPairingRetiresBlockedOldMetadataAndRunsNewLane() async throws {
        try await checkReplacementConnection(samePort: true)
    }

    @MainActor
    private func checkReplacementConnection(samePort: Bool) async throws {
        let pairing = makeSamplePairing()
        let holder = OSAllocatedUnfairLock<StoredPairing?>(initialState: pairing)
        let store = PairingCredentialStore(
            loadPairing: { holder.withLock { $0 } },
            savePairing: { value in holder.withLock { $0 = value } },
            deletePairing: { holder.withLock { $0 = nil } }
        )
        let suite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let metadata = JournalVersionMetadata(defaults: defaults) { _ in nil }
        metadata.setIdentity(journalVersionMetadataIdentity(for: pairing))
        let oldStarted = expectation(description: "old metadata GET")
        let newStarted = expectation(description: "new metadata GET")
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let count = OSAllocatedUnfairLock(initialState: 0)
        MockURLProtocol.asyncRequestHandler = { request in
            guard request.url?.path == "/app/network/api/clients/self" else {
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let ordinal = count.withLock { $0 += 1; return $0 }
            if ordinal == 1 {
                oldStarted.fulfill()
                for await _ in release.stream { break }
            } else if ordinal == 2 {
                newStarted.fulfill()
            }
            let name = ordinal == 1 ? "Old" : "New"
            let data = """
            {"protocol_version":1,"revision":0,"reported":{"name":null,"platform":null,"device_type":null,"app_id":null,"app_version":null},"owner_label":null,"display_label":"Phone","updated_at":null,"journal":{"name":"\(name)","version":"1.0"}}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let jobs = HomeAuthenticatedJobs(store: store, journalVersion: metadata, client: makeTestClient(),
            snapshotProvider: { DeviceDescriptionSnapshot(name: nil, platform: nil, deviceType: nil, appID: nil, appVersion: nil) })
        defer { jobs.disconnected() }
        jobs.connected(localPort: 7071)
        await fulfillment(of: [oldStarted], timeout: 2)
        if samePort { try store.applyPairing(pairing) }
        let newPort = samePort ? 7071 : 8082
        jobs.connected(localPort: newPort)
        await fulfillment(of: [newStarted], timeout: 2)
        try await Task.sleep(for: .milliseconds(50))
        release.continuation.yield(())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(metadata.name, "New")
        jobs.connected(localPort: newPort)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertGreaterThanOrEqual(count.withLock { $0 }, 3)
        XCTAssertEqual(metadata.name, "New")
    }

    @MainActor
    func testDeadlineRetiresClearRetryQueuedBehindActualKeychainWriter() async throws {
        let keychain = SPLKeychainStore(policy: KeychainPolicy(service: "app.solstone.swift.test.\(UUID().uuidString)",
            account: "pairing", accessGroup: nil, useDataProtectionKeychain: false, accessibility: .afterFirstUnlock))
        defer { try? keychain.delete() }
        let pairing = makeSamplePairing(relayEnrollment: .enrolled(deviceToken: "old", expiresAt: nil))
        try keychain.save(pairing)
        let count = OSAllocatedUnfairLock(initialState: 0)
        let entered = expectation(description: "owned clear retry entered Keychain save")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = PairingCredentialStore(loadPairing: { try keychain.load() }, savePairing: { value in
            let ordinal = count.withLock { $0 += 1; return $0 }
            if ordinal == 1 { throw URLError(.cannotWriteToFile) }
            if ordinal == 2 {
                entered.fulfill()
                guard release.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            }
            try keychain.save(value)
        }, deletePairing: { try keychain.delete() })
        do {
            _ = try await store.disableRelayAccess(pairingGen: 0, mutationGen: 0)
            XCTFail("first save should fail")
        } catch {}
        let retry = Task { try await store.retryDurableClear(pairingGen: 0, mutationGen: 1) }
        await fulfillment(of: [entered], timeout: 2)
        let suite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let metadata = JournalVersionMetadata(defaults: defaults) { _ in nil }
        metadata.setIdentity(journalVersionMetadataIdentity(for: pairing))
        let accessRequests = OSAllocatedUnfairLock(initialState: 0)
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("relay/access") == true { accessRequests.withLock { $0 += 1 } }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        let jobs = HomeAuthenticatedJobs(store: store, journalVersion: metadata, client: makeTestClient(), deadline: .milliseconds(100))
        defer { jobs.disconnected() }
        jobs.connected(localPort: 7071)
        try await Task.sleep(for: .milliseconds(200))
        release.signal()
        let retried = try await retry.value
        XCTAssertTrue(retried)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(count.withLock { $0 }, 2)
        XCTAssertEqual(accessRequests.withLock { $0 }, 0)
        XCTAssertEqual(try keychain.load()?.relayEnrollment, .unavailable)
    }

    private final class TestManualClock: @unchecked Sendable {
        private struct State {
            var current: ContinuousClock.Instant
            var waiters: [(id: UUID, deadline: ContinuousClock.Instant, continuation: CheckedContinuation<Void, Error>)] = []
            var cancelledIDs: Set<UUID> = []
        }

        private enum RegisterResult {
            case past
            case cancelled
            case waiting
        }

        private let state: OSAllocatedUnfairLock<State>

        init(start: ContinuousClock.Instant = ContinuousClock.now) {
            self.state = OSAllocatedUnfairLock(initialState: State(current: start))
        }

        deinit {
            self.cancelAll()
        }

        func now() -> ContinuousClock.Instant {
            self.state.withLock { $0.current }
        }

        func cancelAll() {
            let pending: [CheckedContinuation<Void, Error>] = self.state.withLock { s in
                let all = s.waiters.map(\.continuation)
                s.waiters.removeAll()
                return all
            }
            for continuation in pending {
                continuation.resume(throwing: CancellationError())
            }
        }

        func advance(by duration: Duration) {
            let ready: [CheckedContinuation<Void, Error>] = self.state.withLock { s in
                s.current = s.current.advanced(by: duration)
                let due = s.waiters.filter { $0.deadline <= s.current }.map(\.continuation)
                s.waiters.removeAll { $0.deadline <= s.current }
                return due
            }
            for continuation in ready {
                continuation.resume()
            }
        }

        func sleep(until deadline: ContinuousClock.Instant) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let outcome: RegisterResult = self.state.withLock { s in
                        if s.cancelledIDs.remove(id) != nil || Task.isCancelled {
                            return .cancelled
                        }
                        if s.current >= deadline {
                            return .past
                        }
                        s.waiters.append((id: id, deadline: deadline, continuation: continuation))
                        return .waiting
                    }
                    switch outcome {
                    case .past:
                        continuation.resume()
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    case .waiting:
                        break
                    }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Void, Error>? = self.state.withLock { s in
                    if let index = s.waiters.firstIndex(where: { $0.id == id }) {
                        return s.waiters.remove(at: index).continuation
                    }
                    s.cancelledIDs.insert(id)
                    return nil
                }
                cancelled?.resume(throwing: CancellationError())
            }
        }
    }

    @MainActor
    func testMetadataFollowUpSharesOriginalDeadline() async throws {
        let pairing = makeSamplePairing()
        let store = PairingCredentialStore(loadPairing: { pairing }, savePairing: { _ in }, deletePairing: {})
        let suite = "LifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let metadata = JournalVersionMetadata(defaults: defaults) { _ in nil }
        metadata.setIdentity(journalVersionMetadataIdentity(for: pairing))

        // The lane arms one deadline at the first connected(). An earlier test in this
        // class can leave a clients/self task for port 7071 in flight under suite load;
        // this lane uses another port so that task cannot take the first ordinal.
        // Advance the test clock by 30 s before releasing pass 1 (inside the 90 s deadline),
        // then advance to +108 s while pass 2 is in flight (past the shared 90 s deadline,
        // before a wrongly-reset 120 s deadline). The next connected() is a new lane.
        let port = 18079
        let manualClock = TestManualClock()
        let deadline: Duration = .seconds(90)
        let releaseDelay: Duration = .seconds(30)
        let pastSharedBeforeResetDelay: Duration = .seconds(78)

        let firstStarted = expectation(description: "first metadata request")
        let firstAccepted = expectation(description: "first metadata version accepted")
        let secondStarted = expectation(description: "coalesced metadata request started")
        let secondDelivered = expectation(description: "coalesced metadata response delivered")
        let thirdAccepted = expectation(description: "third metadata version accepted")
        let releaseFirst = AsyncStream<Void>.makeStream()
        let releaseSecond = AsyncStream<Void>.makeStream()
        defer {
            releaseFirst.continuation.finish()
            releaseSecond.continuation.finish()
        }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let requestPaths = OSAllocatedUnfairLock(initialState: [String]())
        let deliveredSecond = OSAllocatedUnfairLock(initialState: false)
        let acceptedFirst = OSAllocatedUnfairLock(initialState: false)
        let acceptedThird = OSAllocatedUnfairLock(initialState: false)
        metadata.onChange = {
            if metadata.version == "1.0.0" {
                let fulfill = acceptedFirst.withLock { seen -> Bool in
                    if seen { return false }
                    seen = true
                    return true
                }
                if fulfill { firstAccepted.fulfill() }
            } else if metadata.version == "3.0.0" {
                let fulfill = acceptedThird.withLock { seen -> Bool in
                    if seen { return false }
                    seen = true
                    return true
                }
                if fulfill { thirdAccepted.fulfill() }
            }
        }
        MockURLProtocol.asyncRequestHandler = { request in
            let requestPort = request.url?.port ?? 0
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            requestPaths.withLock { $0.append("\(method) \(path) :\(requestPort)") }
            guard requestPort == port, method == "GET", path.hasSuffix("clients/self") else {
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let ordinal = count.withLock { $0 += 1; return $0 }
            if ordinal == 1 {
                firstStarted.fulfill()
                for await _ in releaseFirst.stream { break }
            } else if ordinal == 2 {
                secondStarted.fulfill()
                for await _ in releaseSecond.stream { break }
                let fulfill = deliveredSecond.withLock { seen -> Bool in
                    if seen { return false }
                    seen = true
                    return true
                }
                if fulfill { secondDelivered.fulfill() }
            }
            let data = Data("""
            {"protocol_version":1,"revision":0,"reported":{"name":null,"platform":null,"device_type":null,"app_id":null,"app_version":null},"owner_label":null,"display_label":"Phone","updated_at":null,"journal":{"name":null,"version":"\(ordinal).0.0"}}
            """.utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let jobs = HomeAuthenticatedJobs(
            store: store,
            journalVersion: metadata,
            client: makeTestClient(),
            deadline: deadline,
            now: { manualClock.now() },
            sleepUntil: { try await manualClock.sleep(until: $0) },
            snapshotProvider: { DeviceDescriptionSnapshot(name: nil, platform: nil, deviceType: nil, appID: nil, appVersion: nil) }
        )
        defer {
            jobs.disconnected()
            manualClock.cancelAll()
        }
        jobs.connected(localPort: port)
        await fulfillment(of: [firstStarted], timeout: 30)
        jobs.connected(localPort: port)
        manualClock.advance(by: releaseDelay)
        releaseFirst.continuation.yield(())
        await fulfillment(of: [firstAccepted, secondStarted], timeout: 30)
        // Advance past the original 90 s deadline (+108 s total), still inside a reset deadline (+120 s).
        manualClock.advance(by: pastSharedBeforeResetDelay)
        try await Task.sleep(for: .milliseconds(50))
        releaseSecond.continuation.yield(())
        await fulfillment(of: [secondDelivered], timeout: 30)
        // The handler signals before URLSession applies the body. A reset deadline
        // accepts version 2 during this settle; the shared deadline already timed
        // the request out, so the version stays 1.0.0.
        let settleUntil = ContinuousClock.now.advanced(by: .milliseconds(500))
        while ContinuousClock.now < settleUntil, metadata.version != "2.0.0" {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(count.withLock { $0 }, 2, "\(requestPaths.withLock { $0 })")
        XCTAssertEqual(metadata.version, "1.0.0", "\(requestPaths.withLock { $0 })")
        jobs.connected(localPort: port)
        await fulfillment(of: [thirdAccepted], timeout: 30)
        XCTAssertEqual(metadata.version, "3.0.0")
    }

}
