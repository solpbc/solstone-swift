// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Crypto
import os
import XCTest
@testable import SolstoneSPL
@testable import solstone_swift

private struct CapturedControlRequest: Sendable {
    let method: String
    let path: String
    let headers: [ControlHTTPHeader]
    let body: Data
}

private final class MigrationRequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var request: CapturedControlRequest?

    func set(_ request: CapturedControlRequest) {
        self.lock.withLock { self.request = request }
    }

    func get() -> CapturedControlRequest? {
        self.lock.withLock { self.request }
    }
}

private final class MigrationResponseCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?

    func set(_ value: Data) {
        self.lock.withLock { self.value = value }
    }

    func get() -> Data? {
        self.lock.withLock { self.value }
    }
}

private actor MigrationControlSession: TunnelSessioning, ControlRequestSending {
    nonisolated let stateUpdates = AsyncStream<SolstoneSPL.TunnelState> { $0.finish() }
    nonisolated let connectionModeUpdates = AsyncStream<ConnectionMode?> { $0.finish() }
    private(set) var connectionMode: ConnectionMode?
    private let response: Data?
    private let capture: MigrationRequestCapture
    private let repliesToClose: Bool
    private var disconnectCount = 0
    private var requestCancelled = false

    init(response: Data?, capture: MigrationRequestCapture, repliesToClose: Bool = true) {
        self.response = response
        self.capture = capture
        self.repliesToClose = repliesToClose
    }

    func connect(endpoints: [TransportEndpoint]) async throws -> ConnectedVia {
        .lanDirect(host: "192.0.2.1", port: 7657)
    }

    func disconnect() async {
        self.disconnectCount += 1
        self.connectionMode = nil
    }

    func sendControlRequest(
        method: String,
        path: String,
        headers: [ControlHTTPHeader],
        body: Data,
        maxResponseBytes: Int,
        shouldContinue: @concurrent @Sendable () async -> Bool
    ) async throws -> ControlHTTPResponse {
        self.capture.set(CapturedControlRequest(method: method, path: path, headers: headers, body: body))
        if !self.repliesToClose {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch is CancellationError {
                self.requestCancelled = true
                throw CancellationError()
            }
        }
        guard await shouldContinue() else {
            self.requestCancelled = true
            throw CancellationError()
        }
        guard let response else {
            throw ControlRequestError.invalidHTTP
        }
        guard response.count <= maxResponseBytes + 32_768 else {
            throw ControlRequestError.responseTooLarge
        }
        guard let parsed = MigrationHTTPResponseParser.parse(response, endOfStream: true) else {
            throw ControlRequestError.invalidHTTP
        }
        return ControlHTTPResponse(status: parsed.status, body: parsed.body)
    }

    func inboundActivitySnapshot() async -> UInt64 { 0 }

    func capturedRequest() -> CapturedControlRequest? { self.capture.get() }

    func disconnections() -> Int { self.disconnectCount }

    func wasRequestCancelled() -> Bool { self.requestCancelled }
}

@MainActor
final class DeviceMigrationControlTests: XCTestCase {
    func testCryptoCSRPrivatePEMUsesShippedPKCS8Import() throws {
        let material = try CryptoCSR.generate(deviceLabel: "migration-test-device")
        XCTAssertTrue(material.csrPEM.hasPrefix("-----BEGIN CERTIFICATE REQUEST-----"))
        XCTAssertTrue(material.privateKeyPEM.hasPrefix("-----BEGIN PRIVATE KEY-----"))
        let imported = try P256.Signing.PrivateKey(pemRepresentation: material.privateKeyPEM)
        XCTAssertEqual(imported.publicKey.x963Representation.count, 65)
    }

    func testIssuedCryptoCSRFixtureBindsPKCS8KeyToCertificateAndRejectsWrongKey() throws {
        let fixtureURL = try XCTUnwrap(Bundle(for: Self.self).resourceURL)
            .appendingPathComponent("issued-crypto-memory-fixture-261006.json")
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as? [String: Any])
        let responses = try XCTUnwrap(fixture["responses"] as? [String: [String: Any]])
        let operationText = try XCTUnwrap(fixture["operation_id"] as? String)
        let operationID = try XCTUnwrap(UUID(uuidString: operationText))
        let privateKeyPEM = try XCTUnwrap(fixture["private_key_pem"] as? String)
        let csrPEM = try XCTUnwrap(fixture["csr_pem"] as? String)
        XCTAssertTrue(csrPEM.hasPrefix("-----BEGIN CERTIFICATE REQUEST-----"))

        let oldPublic = try XCTUnwrap(fixture["old_pairing_public"] as? [String: Any])
        let oldPairing = StoredPairing(
            instanceID: try XCTUnwrap(oldPublic["instance_id"] as? String),
            homeLabel: try XCTUnwrap(oldPublic["home_label"] as? String),
            relayEndpoint: try XCTUnwrap(oldPublic["relay_endpoint"] as? String),
            fingerprint: try XCTUnwrap(oldPublic["fingerprint"] as? String),
            clientCertPEM: try XCTUnwrap(oldPublic["client_cert"] as? String),
            clientKeyPEM: "unused in validation",
            caChainPEM: try XCTUnwrap(oldPublic["ca_chain_pem"] as? String),
            relayEnrollment: .unavailable,
            localEndpoints: [],
            pairedAt: Date(timeIntervalSince1970: 0)
        )
        let expectedPreviousCID = try XCTUnwrap(responses["without_optional_network_metadata"]?["previous_cid"] as? String)
        let pairedAt = Date(timeIntervalSince1970: try XCTUnwrap(fixture["paired_at_epoch"] as? Double))

        for responseName in ["without_optional_network_metadata", "not_configured"] {
            let response = try XCTUnwrap(responses[responseName])
            let responseBytes = try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
            let validated = try DeviceMigrationPairingValidator.validate(
                responseData: responseBytes,
                expectedOperationID: operationID,
                expectedPreviousCID: expectedPreviousCID,
                oldPairing: oldPairing,
                privateKeyPEM: privateKeyPEM,
                relayEndpoint: oldPairing.relayEndpoint,
                pairedAt: pairedAt
            )
            XCTAssertEqual(validated.operationID, operationID)
            XCTAssertEqual(validated.pairing.fingerprint, fixture["validated_cid"] as? String)
            XCTAssertTrue(validated.sameInstanceAndCA)
        }

        let wrongKey = try CryptoCSR.generate(deviceLabel: "migration-wrong-key-twin")
        let positiveResponse = try JSONSerialization.data(
            withJSONObject: XCTUnwrap(responses["without_optional_network_metadata"]),
            options: [.sortedKeys]
        )
        XCTAssertThrowsError(try DeviceMigrationPairingValidator.validate(
            responseData: positiveResponse,
            expectedOperationID: operationID,
            expectedPreviousCID: expectedPreviousCID,
            oldPairing: oldPairing,
            privateKeyPEM: wrongKey.privateKeyPEM,
            relayEndpoint: oldPairing.relayEndpoint,
            pairedAt: pairedAt
        )) { error in
            XCTAssertEqual(error as? DeviceMigrationControlError, .keyBindingFailed)
        }
    }

    func testPinnedRekeyVectorDecodesWithoutOptionalNetworkMetadata() throws {
        let root = try XCTUnwrap(Bundle(for: Self.self).resourceURL)
        let vectorsURL = root.appendingPathComponent("v1.vectors.json")
        let vectorsData = try Data(contentsOf: vectorsURL)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: vectorsData) as? [String: Any])
        let vectors = try XCTUnwrap(object["vectors"] as? [String: Any])
        let vector = try XCTUnwrap(vectors["rekey_without_network_metadata"] as? [String: Any])
        let body = try XCTUnwrap(vector["body"] as? [String: Any])
        let pairingJSON = try XCTUnwrap(body["pairing"] as? [String: Any])
        let pairingData = try JSONSerialization.data(withJSONObject: pairingJSON)

        let pairing = try JSONDecoder().decode(MigrationPairingResponse.self, from: pairingData)
        XCTAssertEqual(pairing.instanceID, "fixture-instance")
        XCTAssertEqual(pairing.homeAttestation, "fixture-attestation")
        XCTAssertTrue(pairing.localEndpoints.isEmpty)
        XCTAssertNil(pairing.relayAccess)
    }

    func testRelayAccessUsesPinnedV2EnvelopeValidationAndRejectsFixturePlaceholder() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiresAt = "2030-01-01T00:00:00Z"
        let token = try Self.v2Token(instanceID: "relay-test-instance", issuedAt: 1_700_000_000, expiresAt: 1_893_456_000)
        let ready = try JSONSerialization.data(withJSONObject: [
            "protocol_version": 2,
            "status": "ready",
            "relay_origin": "https://relay.example.invalid",
            "instance_id": "relay-test-instance",
            "device_token": token,
            "expires_at": expiresAt,
        ], options: [.sortedKeys])
        guard case .ready(let capability) = try RelayAccessValidation.decode(
            ready,
            expectedInstanceID: "relay-test-instance",
            now: now
        ) else {
            return XCTFail("expected validated ready capability")
        }
        XCTAssertEqual(capability.relayOrigin.absoluteString, "https://relay.example.invalid")
        XCTAssertEqual(capability.instanceID, "relay-test-instance")
        XCTAssertEqual(capability.deviceToken, token)

        let notConfigured = Data(#"{"protocol_version":2,"status":"not_configured"}"#.utf8)
        XCTAssertEqual(
            try RelayAccessValidation.decode(notConfigured, expectedInstanceID: "relay-test-instance", now: now),
            .notConfigured
        )
        let extraField = Data(#"{"protocol_version":2,"status":"not_configured","device_token":null}"#.utf8)
        XCTAssertThrowsError(try RelayAccessValidation.decode(extraField, expectedInstanceID: "relay-test-instance", now: now))

        let vectorsURL = try XCTUnwrap(Bundle(for: Self.self).resourceURL).appendingPathComponent("v1.vectors.json")
        let vectorsData = try Data(contentsOf: vectorsURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: vectorsData) as? [String: Any])
        let vectors = try XCTUnwrap(root["vectors"] as? [String: Any])
        let created = try XCTUnwrap(vectors["rekey_created_201"] as? [String: Any])
        let body = try XCTUnwrap(created["body"] as? [String: Any])
        let pairing = try XCTUnwrap(body["pairing"] as? [String: Any])
        let fixtureRelayAccess = try XCTUnwrap(pairing["relay_access"] as? [String: Any])
        XCTAssertThrowsError(try RelayAccessValidation.decode(
            JSONSerialization.data(withJSONObject: fixtureRelayAccess),
            expectedInstanceID: "fixture-instance",
            now: Date(timeIntervalSince1970: 1_800_000_000)
        ))
    }

    func testMigrationHTTPParserAcceptsContentLengthAndRejectsMalformedFraming() throws {
        let body = try Self.createdMigrationResponseBody()
        let journalResponse = Data(
            "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8
        ) + body
        XCTAssertEqual(MigrationHTTPResponseParser.parse(journalResponse, endOfStream: true)?.body, body)

        let conflicting = Data(
            "HTTP/1.1 201 Created\r\nContent-Length: \(body.count)\r\nContent-Length: \(body.count)\r\n\r\n".utf8
        ) + body
        XCTAssertNil(MigrationHTTPResponseParser.parse(conflicting, endOfStream: true))
        let transferAndLength = Data(
            "HTTP/1.1 201 Created\r\nContent-Length: \(body.count)\r\nTransfer-Encoding: chunked\r\n\r\n".utf8
        ) + body
        XCTAssertNil(MigrationHTTPResponseParser.parse(transferAndLength, endOfStream: true))
        let noLength = Data("HTTP/1.1 201 Created\r\nConnection: close\r\n\r\n".utf8) + body
        XCTAssertNil(MigrationHTTPResponseParser.parse(noLength, endOfStream: true))
        XCTAssertNil(MigrationHTTPResponseParser.parse(journalResponse, endOfStream: false))
        let incomplete = Data("HTTP/1.1 201 Created\r\nContent-Length: \(body.count + 1)\r\n\r\n".utf8) + body
        XCTAssertNil(MigrationHTTPResponseParser.parse(incomplete, endOfStream: true))
        let excess = Data("HTTP/1.1 201 Created\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body + Data([0x21])
        XCTAssertNil(MigrationHTTPResponseParser.parse(excess, endOfStream: true))
        let ambiguousHTTP10 = Data("HTTP/1.0 201 Created\r\nConnection: keep-alive\r\n\r\n".utf8) + body
        XCTAssertNil(MigrationHTTPResponseParser.parse(ambiguousHTTP10, endOfStream: true))
    }

    func testPrivateMuxExchangeCarriesPersistedBodyAndFinishesBeforeDisconnect() async throws {
        let body = Data(#"{"operation_id":"123e4567-e89b-42d3-a456-426614174000"}"#.utf8)
        let expectedResponseBody = try Self.createdMigrationResponseBody()
        let response = Data(
            "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: \(expectedResponseBody.count)\r\nConnection: close\r\n\r\n".utf8
        )
            + expectedResponseBody
        let capture = MigrationRequestCapture()
        let session = MigrationControlSession(response: response, capture: capture)
        let exchange = SPLMigrationControlExchange(makeSession: { _ in session })
        let responseCapture = MigrationResponseCapture()

        try await exchange.postRekey(
            pairing: Self.pairing,
            candidates: [],
            body: body,
            shouldContinue: { true }
        ) { data in
            responseCapture.set(data)
            let disconnectCount = await session.disconnections()
            XCTAssertEqual(disconnectCount, 0)
        }

        XCTAssertEqual(responseCapture.get(), expectedResponseBody)
        let disconnectCount = await session.disconnections()
        XCTAssertEqual(disconnectCount, 1)
        let capturedRequest = await session.capturedRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/app/network/api/clients/self/rekey")
        XCTAssertEqual(request.body, body)
    }

    func testPrivateMuxExchangeRejectsIncompleteAndExcessResponses() async throws {
        let body = try Self.createdMigrationResponseBody()
        let incomplete = Data("HTTP/1.1 201 Created\r\nContent-Length: \(body.count + 1)\r\nConnection: close\r\n\r\n".utf8)
            + body
        let excess = Data("HTTP/1.1 201 Created\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
            + body + Data([0x21])

        for response in [incomplete, excess] {
            let capture = MigrationRequestCapture()
            let session = MigrationControlSession(response: response, capture: capture)
            let exchange = SPLMigrationControlExchange(makeSession: { _ in session })
            do {
                try await exchange.postRekey(
                    pairing: Self.pairing,
                    candidates: [],
                    body: Data("exact request".utf8),
                    shouldContinue: { true }
                ) { _ in }
                XCTFail("malformed response framing must be rejected")
            } catch {
                XCTAssertEqual(error as? DeviceMigrationControlError, .invalidHTTP)
            }
            let disconnectCount = await session.disconnections()
            XCTAssertEqual(disconnectCount, 1)
        }
    }

    func testCancelledPrivateMuxReadResetsStreamAndDisconnectsSession() async throws {
        let capture = MigrationRequestCapture()
        let session = MigrationControlSession(response: nil, capture: capture, repliesToClose: false)
        let exchange = SPLMigrationControlExchange(makeSession: { _ in session })
        let task = Task {
            try await exchange.postRekey(
                pairing: Self.pairing,
                candidates: [],
                body: Data("exact request".utf8),
                shouldContinue: { true }
            ) { _ in }
        }

        while (await session.capturedRequest()) == nil {
            await Task.yield()
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("cancelled Mux response wait must finish")
        } catch is CancellationError {
            // Cancellation resets the private stream and then closes its one-shot session.
        }

        let disconnectCount = await session.disconnections()
        let wasCancelled = await session.wasRequestCancelled()
        XCTAssertEqual(disconnectCount, 1)
        XCTAssertTrue(wasCancelled)
    }

    @MainActor
    func testPostRekeyWaitsForInnerTLSOrphanPurgeBarrierAndHonorsImmediateCancellationAndShouldContinue() async throws {
        let barrier = InnerTLSOrphanPurgeBarrier()
        let purgeEntered = DispatchSemaphore(value: 0)
        let purgeRelease = DispatchSemaphore(value: 0)
        barrier.start {
            purgeEntered.signal()
            purgeRelease.wait()
        }
        let entered = await TestSemaphore.wait(purgeEntered, timeout: .now() + 5)
        XCTAssertEqual(entered, .success)

        let sessionBuilds = OSAllocatedUnfairLock<Int>(initialState: 0)
        let capture = MigrationRequestCapture()
        let response = Data("HTTP/1.1 201 Created\r\nContent-Length: 2\r\n\r\n{}".utf8)
        let exchange = SPLMigrationControlExchange(
            makeSession: { _ in
                sessionBuilds.withLock { $0 += 1 }
                return MigrationControlSession(response: response, capture: capture)
            },
            orphanPurgeBarrier: barrier
        )

        // 1. Cancelling postRekey while waiting throws CancellationError immediately before purge finishes.
        let cancelledTask = Task {
            try await exchange.postRekey(
                pairing: Self.pairing,
                candidates: [.lan(host: "192.0.2.1", port: 7657, scope: "")],
                body: Data("{}".utf8),
                shouldContinue: { true },
                afterResponse: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(sessionBuilds.withLock { $0 }, 0)
        cancelledTask.cancel()
        do {
            try await cancelledTask.value
            XCTFail("cancelled postRekey waiting on barrier must throw immediately")
        } catch is CancellationError {}
        XCTAssertEqual(sessionBuilds.withLock { $0 }, 0)

        // 2. shouldContinue() returning false after purge finishes skips makeSession.
        let allowContinue = OSAllocatedUnfairLock<Bool>(initialState: true)
        let stoppedTask = Task {
            try await exchange.postRekey(
                pairing: Self.pairing,
                candidates: [.lan(host: "192.0.2.1", port: 7657, scope: "")],
                body: Data("{}".utf8),
                shouldContinue: { allowContinue.withLock { $0 } },
                afterResponse: { _ in }
            )
        }
        let succeedingTask = Task {
            try await exchange.postRekey(
                pairing: Self.pairing,
                candidates: [.lan(host: "192.0.2.1", port: 7657, scope: "")],
                body: Data("{}".utf8),
                shouldContinue: { true },
                afterResponse: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        allowContinue.withLock { $0 = false }
        purgeRelease.signal()

        do {
            try await stoppedTask.value
            XCTFail("shouldContinue() == false must throw CancellationError without calling makeSession")
        } catch is CancellationError {}
        try await succeedingTask.value
        XCTAssertEqual(sessionBuilds.withLock { $0 }, 1)
    }

    private static let pairing = StoredPairing(
        instanceID: "control-test-instance",
        homeLabel: "test",
        relayEndpoint: "https://relay.example.invalid",
        fingerprint: "sha256:" + String(repeating: "a", count: 64),
        clientCertPEM: CertlessTrustConstants.leafPEM,
        clientKeyPEM: "unused",
        caChainPEM: CertlessTrustConstants.caPEM,
        relayEnrollment: .unavailable,
        localEndpoints: [],
        pairedAt: Date(timeIntervalSince1970: 1_700_000_000)
    )

    private static func createdMigrationResponseBody() throws -> Data {
        let root = try XCTUnwrap(Bundle(for: Self.self).resourceURL)
        let vectorsData = try Data(contentsOf: root.appendingPathComponent("v1.vectors.json"))
        let vectorsObject = try XCTUnwrap(JSONSerialization.jsonObject(with: vectorsData) as? [String: Any])
        let vectors = try XCTUnwrap(vectorsObject["vectors"] as? [String: Any])
        let created = try XCTUnwrap(vectors["rekey_created_201"] as? [String: Any])
        let body = try XCTUnwrap(created["body"] as? [String: Any])
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    private static func v2Token(instanceID: String, issuedAt: Int, expiresAt: Int) throws -> String {
        let header = Data(#"{"alg":"ES256","typ":"JWT"}"#.utf8)
        let payload = try JSONSerialization.data(withJSONObject: [
            "iss": "solstone-journal",
            "sub": "instance:\(instanceID)",
            "aud": "spl-relay",
            "scope": "session.dial",
            "ver": 2,
            "instance_id": instanceID,
            "iat": issuedAt,
            "exp": expiresAt,
            "jti": "migration-test-token",
        ], options: [.sortedKeys])
        return "\(Self.base64URL(header)).\(Self.base64URL(payload)).fixture-signature"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private nonisolated enum MigrationHTTPResponseParser {
    private static let headerTerminator = Data("\r\n\r\n".utf8)
    private static let maximumBodySize = 1_048_576
    private static let maximumHeaderSize = 32_768

    static func parse(_ data: Data, endOfStream: Bool) -> (status: Int, body: Data)? {
        guard endOfStream else { return nil }
        guard let headerEnd = data.range(of: Self.headerTerminator) else {
            return nil
        }
        guard headerEnd.lowerBound <= Self.maximumHeaderSize,
              let header = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let statusParts = statusLine.split(separator: " ", omittingEmptySubsequences: true)
        guard statusParts.count >= 2,
              statusParts[0] == "HTTP/1.0" || statusParts[0] == "HTTP/1.1",
              statusParts[1].count == 3,
              let status = Int(statusParts[1]),
              (100...599).contains(status) else { return nil }

        var headers: [String: [String]] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"),
                  colon != line.startIndex else { return nil }
            let name = line[..<colon].lowercased()
            guard name.utf8.allSatisfy(Self.isHeaderNameByte) else { return nil }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name, default: []].append(value)
        }

        let bodyStart = headerEnd.upperBound
        let bodyBytes = data[bodyStart...]
        let lengths = headers["content-length"] ?? []
        let encodings = headers["transfer-encoding"] ?? []
        guard lengths.count <= 1, encodings.isEmpty else { return nil }
        if status < 200 || status == 204 || status == 304 {
            guard bodyBytes.isEmpty else { return nil }
            return (status, Data())
        }

        if let lengthText = lengths.first {
            guard !lengthText.isEmpty,
                  lengthText.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let length = Int(lengthText),
                  (0...Self.maximumBodySize).contains(length),
                  bodyBytes.count == length else { return nil }
            return (status, Data(bodyBytes))
        }
        return nil
    }

    private static func isHeaderNameByte(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
            || byte == 0x21 || byte == 0x23 || byte == 0x24 || byte == 0x25 || byte == 0x26 || byte == 0x27
            || byte == 0x2a || byte == 0x2b || byte == 0x2d || byte == 0x2e || byte == 0x5e || byte == 0x5f
            || byte == 0x60 || byte == 0x7c || byte == 0x7e
    }
}
