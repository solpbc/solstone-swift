// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import Network
import os
import Security
@testable import SolstoneSPL
@testable import solstone_swift
import WebKit
import XCTest

// MARK: - Helper Stubs

private final class LockedRefusalStore: HandshakeRefusalStore, @unchecked Sendable {
    private struct State {
        var locked = false
        var records: [String: HandshakeRefusalRecord] = [:]
        var loadAttempts = 0
        var saveAttempts = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setLocked(_ locked: Bool) {
        state.withLock { $0.locked = locked }
    }

    func seed(_ record: HandshakeRefusalRecord, credential: String) {
        state.withLock { $0.records[credential] = record }
    }

    func record(for credential: String) -> HandshakeRefusalRecord? {
        state.withLock { $0.records[credential] }
    }

    func loadRefusalRecord(credential: String) throws -> HandshakeRefusalRecord? {
        try state.withLock { s in
            s.loadAttempts += 1
            if s.locked {
                throw HandshakeRefusalStoreError.loadFailed(status: errSecInteractionNotAllowed)
            }
            return s.records[credential]
        }
    }

    func saveRefusalRecord(_ record: HandshakeRefusalRecord, credential: String) throws {
        try state.withLock { s in
            s.saveAttempts += 1
            if s.locked {
                throw HandshakeRefusalStoreError.saveFailed(status: errSecInteractionNotAllowed)
            }
            s.records[credential] = record
        }
    }
}

private final class PortRefresherURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (status: Int, headers: [String: String], body: Data)

    private struct State {
        var handler: Handler?
        var requestedURLs: [URL] = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func configure(handler: @escaping Handler) {
        state.withLock {
            $0.handler = handler
            $0.requestedURLs = []
        }
    }

    static var requestedURLs: [URL] {
        state.withLock { $0.requestedURLs }
    }

    private let stopped = OSAllocatedUnfairLock(initialState: false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.state.withLock { s -> Handler? in
            if let url = self.request.url {
                s.requestedURLs.append(url)
            }
            return s.handler
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        let result = handler(self.request)
        let response = HTTPURLResponse(
            url: self.request.url!,
            statusCode: result.status,
            httpVersion: "HTTP/1.1",
            headerFields: result.headers
        )!
        if (300...399).contains(result.status),
           let location = result.headers.first(where: { $0.key.lowercased() == "location" })?.value,
           let target = URL(string: location, relativeTo: self.request.url)?.absoluteURL {
            // Invoke URLSession's real HTTP redirection callback. When the delegate accepts
            // the redirect, URLSession calls stopLoading(); when RedirectRefusingDelegate
            // refuses (completionHandler(nil)), URLSession waits for the protocol to finish.
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(25)) {
                guard !self.stopped.withLock({ $0 }) else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !result.body.isEmpty {
            client?.urlProtocol(self, didLoad: result.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }
}

// MARK: - Live TLS 1.3 + SPL/1 Mux Loopback Test Peer

/// Minimal TLS 1.3 mTLS + SPL/1 framed multiplexer server on `127.0.0.1:0`
/// using Apple `Network.framework` (`NWListener`) and a test PKCS#12 identity
/// so `solstone-swiftTests` exercises the real Rust `spl-client` carrier,
/// loopback bridge, streaming control requests, and R1–R4 framing invariants
/// end-to-end while counting `acceptedCarriers`.
private final class LocalSPL1MuxPeer: @unchecked Sendable {
    struct Behavior: Sendable {
        var killCarrierAfterFirstResponse = false
        var dropCarrierImmediately = false
        var ignorePingsAfterFirst = false
        var dropImmediatelyAfterFirstPong = false
    }

    private struct State {
        var acceptedCarriers = 0
        var activeConnections: [NWConnection] = []
        var behavior = Behavior()
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.solstone.tests.spl1-mux-peer", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private(set) var port: UInt16 = 0

    var acceptedCarriers: Int {
        state.withLock { $0.acceptedCarriers }
    }

    func setBehavior(_ behavior: Behavior) {
        state.withLock { $0.behavior = behavior }
    }

    func killActiveCarriers() {
        let conns = state.withLock { s -> [NWConnection] in
            let copy = s.activeConnections
            s.activeConnections.removeAll()
            return copy
        }
        for c in conns {
            c.forceCancel()
        }
    }

    init(p12Data: Data, passphrase: String = "test", behavior: Behavior = Behavior()) throws {
        var items: CFArray?
        let options: [String: Any] = [kSecImportExportPassphrase as String: passphrase]
        let importStatus = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard importStatus == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            throw NSError(domain: "LocalSPL1MuxPeer", code: Int(importStatus))
        }
        let secIdentity = identityRef as! SecIdentity
        let chain = (first[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
        guard let nwIdentity = sec_identity_create_with_certificates(secIdentity, chain as CFArray) else {
            throw NSError(domain: "LocalSPL1MuxPeer", code: -2)
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, nwIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(tlsOptions.securityProtocolOptions, true)
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, _, complete in complete(true) },
            queue
        )

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        self.state.withLock { $0.behavior = behavior }

        let readySem = DispatchSemaphore(value: 0)
        let readyPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                readyPort.withLock { $0 = listener.port?.rawValue }
                readySem.signal()
            case .failed, .cancelled:
                readySem.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        listener.start(queue: queue)

        guard readySem.wait(timeout: .now() + 5) == .success,
              let boundPort = readyPort.withLock({ $0 }), boundPort != 0 else {
            listener.cancel()
            throw NSError(domain: "LocalSPL1MuxPeer", code: -3)
        }
        self.port = boundPort
    }

    func stop() {
        listener.cancel()
        killActiveCarriers()
    }

    private func handleConnection(_ connection: NWConnection) {
        let behavior = state.withLock { s -> Behavior in
            s.acceptedCarriers += 1
            s.activeConnections.append(connection)
            return s.behavior
        }
        if behavior.dropCarrierImmediately {
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(20)) {
                connection.forceCancel()
            }
            return
        }

        let ctx = ConnectionContext(connection: connection, peer: self)
        connection.stateUpdateHandler = { state in
            if case .ready = state {
                ctx.readLoop()
            }
        }
        connection.start(queue: queue)
    }

    private final class ConnectionContext: @unchecked Sendable {
        let connection: NWConnection
        weak var peer: LocalSPL1MuxPeer?
        var buffer = Data()
        var streamBuffers: [UInt32: Data] = [:]
        var pingsSeen = 0

        init(connection: NWConnection, peer: LocalSPL1MuxPeer) {
            self.connection = connection
            self.peer = peer
        }

        func readLoop() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.processFrames()
                }
                if isComplete || error != nil {
                    self.connection.cancel()
                    return
                }
                self.readLoop()
            }
        }

        private func processFrames() {
            while buffer.count >= 8 {
                let sid = (UInt32(buffer[buffer.startIndex]) << 24)
                    | (UInt32(buffer[buffer.startIndex + 1]) << 16)
                    | (UInt32(buffer[buffer.startIndex + 2]) << 8)
                    | UInt32(buffer[buffer.startIndex + 3])
                let flags = buffer[buffer.startIndex + 4]
                let len = Int(
                    (UInt32(buffer[buffer.startIndex + 5]) << 16)
                        | (UInt32(buffer[buffer.startIndex + 6]) << 8)
                        | UInt32(buffer[buffer.startIndex + 7])
                )
                guard buffer.count >= 8 + len else { break }
                let payload = Data(buffer[(buffer.startIndex + 8)..<(buffer.startIndex + 8 + len)])
                buffer.removeFirst(8 + len)
                handleFrame(streamID: sid, flags: flags, payload: payload)
            }
        }

        private func handleFrame(streamID: UInt32, flags: UInt8, payload: Data) {
            let behavior = peer?.state.withLock { $0.behavior } ?? Behavior()
            if flags & 0x20 != 0 { // PING -> PONG
                pingsSeen += 1
                if !(behavior.ignorePingsAfterFirst && pingsSeen > 1) {
                    sendFrame(streamID: 0, flags: 0x40, payload: payload)
                    if behavior.dropImmediatelyAfterFirstPong && pingsSeen == 1 {
                        peer?.queue.asyncAfter(deadline: .now() + .milliseconds(1)) {
                            self.connection.forceCancel()
                        }
                    }
                }
                return
            }
            if flags & 0x08 != 0 { // RESET
                streamBuffers.removeValue(forKey: streamID)
                return
            }
            if flags & 0x01 != 0 || flags & 0x02 != 0 {
                streamBuffers[streamID, default: Data()].append(payload)
            }
            if flags & 0x04 != 0 { // CLOSE (end of request)
                let req = streamBuffers.removeValue(forKey: streamID) ?? Data()
                respond(streamID: streamID, rawRequest: req, behavior: behavior)
            }
        }

        private func respond(streamID: UInt32, rawRequest: Data, behavior: Behavior) {
            let text = String(decoding: rawRequest, as: UTF8.self)
            let firstLine = text.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.count > 0 ? String(parts[0]) : "GET"
            let path = parts.count > 1 ? String(parts[1]) : "/"

            switch path {
            case "/stream-limit":
                sendFrame(streamID: streamID, flags: 0x08, payload: Data([0x03]))
                return

            case "/r1-reset-zero-credit":
                sendFrame(streamID: streamID, flags: 0x08, payload: Data([0x05]))
                return

            case "/r2-stall", "/control-hang":
                // Intentionally hold stream open with no response so cancellation/teardown is tested.
                return

            case "/r3-103-standalone":
                let raw = Data("HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\nContent-Length: 64\r\n\r\n".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/r3-103":
                let raw = Data("HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/page", "/page/older", "/page/refused", "/page/kept":
                let isKept = path == "/page/kept"
                if isKept, text.lowercased().contains("\r\nif-none-match: \"v1\"") {
                    sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: Data("HTTP/1.1 304 Not Modified\r\nETag: \"v1\"\r\nCache-Control: private, no-cache\r\n\r\n".utf8))
                    return
                }
                let body = "<!doctype html><title>made up</title>"
                let marker = path == "/page/older" ? "" : "; solstone-continuity=1"
                let head = "HTTP/1.1 \(path == "/page/refused" ? "500 Internal Server Error" : "200 OK")\r\nContent-Type: text/html; charset=utf-8\(marker)\r\n"
                    + "X-Solstone-Dashboard-Continuity: 1\r\nCache-Control: \(isKept ? "private, no-cache" : "no-store")\r\nETag: \"v1\"\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: Data((head + body).utf8))
                return

            case "/r3-204":
                let raw = Data("HTTP/1.1 204 No Content\r\nDate: Mon, 14 Dec 2026 00:00:00 GMT\r\nAge: 7\r\n\r\n".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/r3-304":
                let raw = Data("HTTP/1.1 304 Not Modified\r\nETag: \"v1\"\r\nDate: Mon, 14 Dec 2026 00:00:00 GMT\r\nAge: 11\r\n\r\n".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/r3-head":
                let raw = Data("HTTP/1.1 200 OK\r\nContent-Length: 12345\r\nDate: Mon, 14 Dec 2026 00:00:00 GMT\r\nAge: 42\r\n\r\n".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/r3-stray-204":
                let raw = Data("HTTP/1.1 204 No Content\r\n\r\nSTRAY_BYTES".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/control-ok":
                let body = Data(#"{"ok":true}"#.utf8)
                let raw = Data("HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/control-chunked":
                let raw = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/control-no-len":
                let raw = Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nok".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/control-mismatch":
                let raw = Data("HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\nshort".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            case "/control-oversize":
                let raw = Data("HTTP/1.1 200 OK\r\nContent-Length: 1048577\r\n\r\n".utf8)
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: raw)
                return

            default:
                // Echo observed request headers in JSON body so pass-through is asserted verbatim.
                var echoed: [String: String] = ["method": method, "path": path]
                for line in text.components(separatedBy: "\r\n").dropFirst() {
                    if line.isEmpty { break }
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        echoed[k] = v
                    }
                }
                let body = (try? JSONSerialization.data(withJSONObject: echoed, options: [.sortedKeys])) ?? Data("{}".utf8)
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Range: bytes 0-\(max(0, body.count - 1))/\(body.count)\r\nRetry-After: 5\r\nDate: Mon, 14 Dec 2026 00:00:00 GMT\r\nAge: 3\r\nContent-Length: \(body.count)\r\n\r\n"
                sendFrame(streamID: streamID, flags: 0x02 | 0x04, payload: Data(head.utf8) + body)
                if behavior.killCarrierAfterFirstResponse {
                    peer?.queue.asyncAfter(deadline: .now() + .milliseconds(30)) {
                        self.connection.forceCancel()
                    }
                }
            }
        }

        private func sendFrame(streamID: UInt32, flags: UInt8, payload: Data) {
            var frame = Data(capacity: 8 + payload.count)
            frame.append(UInt8((streamID >> 24) & 0xff))
            frame.append(UInt8((streamID >> 16) & 0xff))
            frame.append(UInt8((streamID >> 8) & 0xff))
            frame.append(UInt8(streamID & 0xff))
            frame.append(flags)
            let len = UInt32(payload.count)
            frame.append(UInt8((len >> 16) & 0xff))
            frame.append(UInt8((len >> 8) & 0xff))
            frame.append(UInt8(len & 0xff))
            frame.append(payload)
            connection.send(content: frame, completion: .idempotent)
        }
    }
}

// MARK: - Raw POSIX TCP helper for exact HTTP/1.1 loopback bridge framing checks

private func rawLoopbackExchange(port: UInt16, request: Data) throws -> Data {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { Darwin.close(fd) }

    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    try request.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var sent = 0
        while sent < raw.count {
            let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
            guard n > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            sent += n
        }
    }

    var output = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = Darwin.recv(fd, &chunk, chunk.count, 0)
        if n > 0 {
            output.append(contentsOf: chunk[0..<n])
        } else {
            break
        }
    }
    return output
}

@MainActor
private final class AnswerListener: NSObject, WKNavigationDelegate {
    var answer: JournalPreparation.Answer?
    var header: String?
    var hasFinished = false

    func webView(_: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        self.answer = .init(navigationResponse.response)
        self.header = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Solstone-Dashboard-Continuity")
        return .allow
    }

    func webView(_: WKWebView, didFinish _: WKNavigation!) { self.hasFinished = true }
    func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError _: any Error) { self.hasFinished = true }
}

// MARK: - SolstoneSPL Port Test Suite (Scope §3A)

nonisolated final class SolstoneSPLPortTests: XCTestCase {
    // MARK: Fixture Loading

    private static func loadLegacyFixtureData(_ filename: String) throws -> Data {
        let bundle = Bundle(for: SolstoneSPLPortTests.self)
        let root = try XCTUnwrap(bundle.resourceURL)
        let candidates = [
            root.appendingPathComponent(filename),
            root.appendingPathComponent("LegacyPairing").appendingPathComponent(filename),
            root.appendingPathComponent("Fixtures/LegacyPairing").appendingPathComponent(filename),
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            return try Data(contentsOf: url)
        }
        throw NSError(domain: "SolstoneSPLPortTests", code: 404, userInfo: [NSLocalizedDescriptionKey: "Missing fixture \(filename)"])
    }

    private struct MTLSFixtureMaterials: Decodable {
        struct Entry: Decodable {
            let caPEM: String
            let serverCertPEM: String
            let clientCertPEM: String?
            let clientKeyPEM: String?

            private enum CodingKeys: String, CodingKey {
                case caPEM = "ca_pem"
                case serverCertPEM = "server_cert_pem"
                case clientCertPEM = "client_cert_pem"
                case clientKeyPEM = "client_key_pem"
            }
        }
        let primary: Entry
        let wrongCA: Entry

        private enum CodingKeys: String, CodingKey {
            case primary
            case wrongCA = "wrong_ca"
        }
    }

    private static func makeLiveTestPairing(port: UInt16) throws -> (StoredPairing, Data, Data, String) {
        let matData = try loadLegacyFixtureData("test-mtls-materials.json")
        let materials = try JSONDecoder().decode(MTLSFixtureMaterials.self, from: matData)
        let primaryP12 = try loadLegacyFixtureData("test-mtls-server.p12")
        let wrongP12 = try loadLegacyFixtureData("test-wrong-ca-server.p12")
        let primaryJID = try CertChain.journalID(ofCAChainPEM: materials.primary.caPEM)
        let wrongJID = try CertChain.journalID(ofCAChainPEM: materials.wrongCA.caPEM)
        let clientCert = try XCTUnwrap(materials.primary.clientCertPEM)
        let clientKey = try XCTUnwrap(materials.primary.clientKeyPEM)
        let fp = try XCTUnwrap(try CertChain.fingerprints(fromPEM: [clientCert]).first)
        let pairing = StoredPairing(
            instanceID: primaryJID,
            homeLabel: "local-test-journal",
            relayEndpoint: "https://link.solstone.app",
            fingerprint: fp,
            clientCertPEM: clientCert,
            clientKeyPEM: clientKey,
            caChainPEM: materials.primary.caPEM,
            relayEnrollment: .unavailable,
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: Int(port), scope: "lan")],
            pairedAt: Date()
        )
        return (pairing, primaryP12, wrongP12, wrongJID)
    }

    // MARK: §3A.3 — Real 2.0.34 Golden Keychain Fixtures, Orphan Purge & Refusal Store Resilience

    func testGolden2034KeychainFixturesDecodeIdentically() throws {
        let pairingFixtureData = try Self.loadLegacyFixtureData("legacy-stored-pairing-2.0.34.json")
        let pairingFixture = try XCTUnwrap(JSONSerialization.jsonObject(with: pairingFixtureData) as? [String: String])

        let enrolledRaw = Data(try XCTUnwrap(pairingFixture["stored_pairing_enrolled"]).utf8)
        let enrolled = try SPLKeychainStore.decode(enrolledRaw)
        XCTAssertEqual(enrolled.instanceID, "4781a081-b68e-815b-87f4-979ab3970e9a")
        XCTAssertEqual(enrolled.homeLabel, "fixture-home")
        XCTAssertEqual(enrolled.relayEndpoint, "https://link.solstone.app")
        XCTAssertEqual(enrolled.localEndpoints, [LocalEndpoint(host: "192.168.4.27", port: 21002, scope: "lan")])
        XCTAssertEqual(enrolled.relayEnrollment, .enrolled(deviceToken: "eyJ_fixture_token", expiresAt: "2027-03-14T15:30:00Z"))

        let unavailableRaw = Data(try XCTUnwrap(pairingFixture["stored_pairing_unavailable"]).utf8)
        let unavailable = try SPLKeychainStore.decode(unavailableRaw)
        XCTAssertEqual(unavailable.instanceID, "af5f3132-d69a-8bfd-b7e5-51858e6f2c66")
        XCTAssertEqual(unavailable.relayEnrollment, .unavailable)

        // Legacy "host" key and legacy top-level "deviceToken" fallback must still decode.
        let legacyJSON = Data(#"""
        {
          "instanceID": "legacy-inst",
          "homeLabel": "legacy-home",
          "relayEndpoint": "https://link.solstone.app",
          "fingerprint": "sha256:0000",
          "clientCertPEM": "cert",
          "clientKeyPEM": "key",
          "caChainPEM": "ca",
          "deviceToken": "legacy-tok",
          "localEndpoints": [{"host": "10.0.0.5", "port": 7657, "scope": "lan"}],
          "pairedAt": "2026-01-01T00:00:00Z"
        }
        """#.utf8)
        let decodedLegacy = try SPLKeychainStore.decode(legacyJSON)
        XCTAssertEqual(decodedLegacy.localEndpoints, [LocalEndpoint(host: "10.0.0.5", port: 7657, scope: "lan")])
        XCTAssertEqual(decodedLegacy.relayEnrollment, .enrolled(deviceToken: "legacy-tok", expiresAt: nil))

        // Real 2.0.34 refusal records (.deferredToDate with fractional seconds).
        let refusalFixtureData = try Self.loadLegacyFixtureData("legacy-refusal-record-2.0.34.json")
        let refusalFixture = try XCTUnwrap(JSONSerialization.jsonObject(with: refusalFixtureData) as? [String: String])

        let pending = try SPLKeychainRefusalStore.decode(Data(try XCTUnwrap(refusalFixture["refusal_pending"]).utf8))
        XCTAssertEqual(pending.refusals, 3)
        XCTAssertNil(pending.stop)
        XCTAssertEqual(pending.lastCountedAt?.timeIntervalSinceReferenceDate ?? 0, 819041400.123456, accuracy: 0.000001)

        let denied = try SPLKeychainRefusalStore.decode(Data(try XCTUnwrap(refusalFixture["refusal_access_denied"]).utf8))
        XCTAssertEqual(denied.stop, .accessDenied)

        let exhausted = try SPLKeychainRefusalStore.decode(Data(try XCTUnwrap(refusalFixture["refusal_exhausted"]).utf8))
        XCTAssertEqual(exhausted.refusals, 7)
        XCTAssertEqual(exhausted.stop, .refusalsExhausted)
    }

    func testOrphanedIdentityPurgeRemovesLegacyPrefixOnly() throws {
        // Keychain identifies kSecClassCertificate items by (issuer, serial), so seed two
        // distinct certificates to verify prefix-selective deletion without errSecDuplicateItem.
        let matData = try Self.loadLegacyFixtureData("test-mtls-materials.json")
        let materials = try JSONDecoder().decode(MTLSFixtureMaterials.self, from: matData)
        let legacyCert = try XCTUnwrap(CertChain.certificates(fromPEM: materials.primary.caPEM).first)
        let unrelatedCert = try XCTUnwrap(CertChain.certificates(fromPEM: materials.wrongCA.caPEM).first)
        let legacyLabel = "app.solstone.swift.spl.identity.\(UUID().uuidString)"
        let unrelatedLabel = "app.solstone.tests.unrelated.\(UUID().uuidString)"

        defer {
            for label in [legacyLabel, unrelatedLabel] {
                SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: label] as CFDictionary)
            }
        }

        let addLegacy = SecItemAdd([
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: legacyCert,
            kSecAttrLabel as String: legacyLabel,
        ] as CFDictionary, nil)
        let addOther = SecItemAdd([
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: unrelatedCert,
            kSecAttrLabel as String: unrelatedLabel,
        ] as CFDictionary, nil)
        guard addLegacy == errSecSuccess && addOther == errSecSuccess else {
            // Simulator entitlements may vary; fail cleanly only if unexpected.
            XCTFail("failed to seed synthetic Keychain certificates: \(addLegacy), \(addOther)")
            return
        }

        OrphanedIdentityPurge.purgeOrphanedIdentities()

        let checkLegacy = SecItemCopyMatching([
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: legacyLabel,
        ] as CFDictionary, nil)
        let checkOther = SecItemCopyMatching([
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: unrelatedLabel,
        ] as CFDictionary, nil)
        XCTAssertEqual(checkLegacy, errSecItemNotFound)
        XCTAssertEqual(checkOther, errSecSuccess)
    }

    func testSequentialSessionsShareLedgerAcrossLockedKeychainAndImmediateSeventhRefusal() async throws {
        let store = LockedRefusalStore()
        let cred = "cred-\(UUID().uuidString)"
        let wallBox = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let monoBase = ContinuousClock.now
        let monoOffsetSec = OSAllocatedUnfairLock(initialState: 0)
        let clock = HandshakeRefusalLedger.Clock(
            wall: { wallBox.withLock { $0 } },
            monotonic: { monoBase.advanced(by: .seconds(monoOffsetSec.withLock { $0 })) }
        )

        // Seed 5 prior refusals in the store, then lock the store (errSecInteractionNotAllowed).
        let baseDate = Date(timeIntervalSince1970: 1_799_990_000)
        store.seed(HandshakeRefusalRecord(refusals: 5, lastCountedAt: baseDate, stop: nil), credential: cred)
        store.setLocked(true)

        let ledger1 = HandshakeRefusalLedgerRegistry.ledger(for: cred, store: store, clock: clock)
        let ledger2 = HandshakeRefusalLedgerRegistry.ledger(for: cred, store: store, clock: clock)
        XCTAssertTrue(ledger1 === ledger2, "sequential sessions on same store+credential must share one ledger")

        // Record refusal #6 while Keychain is locked -> queued in pending, never overwrites store.
        let stop6 = await ledger1.record(.refused)
        XCTAssertNil(stop6)
        // Advance >= 300 s and unlock -> refusal #7 trips .refusalsExhausted IMMEDIATELY on this attempt!
        wallBox.withLock { $0 = $0.addingTimeInterval(360) }
        monoOffsetSec.withLock { $0 += 360 }
        store.setLocked(false)
        let stop7 = await ledger2.record(.refused)
        XCTAssertEqual(stop7, .refusalsExhausted)
        XCTAssertEqual(store.record(for: cred)?.refusals, 7)
        XCTAssertEqual(store.record(for: cred)?.stop, .refusalsExhausted)

        // Separate store instance is completely isolated and never shares state.
        let storeB = LockedRefusalStore()
        storeB.setLocked(true)
        let ledgerB = HandshakeRefusalLedgerRegistry.ledger(for: cred, store: storeB, clock: clock)
        XCTAssertFalse(ledgerB === ledger1)
        let deniedStop = await ledgerB.record(.accessDenied)
        XCTAssertEqual(deniedStop, .accessDenied)

        // New TunnelSession on storeB fails fast with .revoked without dialing while Keychain is still locked!
        let pairing = StoredPairing(
            instanceID: "inst-lock",
            homeLabel: "home",
            relayEndpoint: "https://link.solstone.app",
            fingerprint: "sha256:" + String(repeating: "a", count: 64),
            clientCertPEM: CertlessTrustFixtures.leafPEM,
            clientKeyPEM: "unused",
            caChainPEM: CertlessTrustFixtures.caPEM,
            relayEnrollment: .unavailable,
            localEndpoints: [],
            pairedAt: Date()
        )
        let ledgerBForPairing = HandshakeRefusalLedgerRegistry.ledger(for: pairing.refusalCredential, store: storeB, clock: clock)
        _ = await ledgerBForPairing.record(.accessDenied)
        let session2 = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: storeB)
        do {
            _ = try await session2.connect(endpoints: [.lan(host: "127.0.0.1", port: 1, scope: "")])
            XCTFail("stopped credential must fail fast without dialing")
        } catch let error as SessionError {
            XCTAssertEqual(error, .revoked)
        }
        await session2.disconnect()

        // Unlock storeB and ensure pending accessDenied replays durably.
        storeB.setLocked(false)
        _ = await ledgerBForPairing.stop()
        XCTAssertEqual(storeB.record(for: pairing.refusalCredential)?.stop, .accessDenied)
        HandshakeRefusalLedgerRegistry.resetForTesting(store: store)
        HandshakeRefusalLedgerRegistry.resetForTesting(store: storeB)
    }

    // MARK: §3A.4 — Non-COW WipedBytes & Zero-Secret-Logging Hygiene (with Sentinel)

    func testWipedBytesZeroizesBackingStorageInPlace() {
        let secret = Data("PRIVATE_KEY_SENTINEL_1234567890".utf8)
        let wiped = WipedBytes(copying: secret)
        XCTAssertEqual(wiped.snapshotBytesForTesting(), Array(secret))
        wiped.wipeInPlace()
        let after = wiped.snapshotBytesForTesting()
        XCTAssertEqual(after.count, secret.count)
        XCTAssertTrue(after.allSatisfy { $0 == 0 }, "all bytes must be zeroized by memset_s")
    }

    func testZeroSecretLoggingAcrossSolstoneSPLDescriptionsWithSentinel() throws {
        let keySentinel = "KEY_SECRET_SENTINEL_9f8e7d"
        let tokenSentinel = "TOKEN_SECRET_SENTINEL_4a5b6c"
        let capSentinel = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        let pairURL = try PairURL.parse(URL(string: "https://go.solstone.app/p#\(UniversalLinkRouterTests.canonicalBlob)")!)
        let nonceSentinel = CertChain.hex(pairURL.nonceBytes)

        let pairing = StoredPairing(
            instanceID: "inst-1",
            homeLabel: "home",
            relayEndpoint: "https://link.solstone.app",
            fingerprint: "sha256:0000",
            clientCertPEM: "cert",
            clientKeyPEM: keySentinel,
            caChainPEM: "ca",
            relayEnrollment: .enrolled(deviceToken: tokenSentinel, expiresAt: "2030-01-01T00:00:00Z"),
            localEndpoints: [],
            pairedAt: Date()
        )
        let ready = ReadyRelayAccess(
            relayOrigin: URL(string: "https://link.solstone.app")!,
            instanceID: "inst-1",
            deviceToken: tokenSentinel,
            expiresAt: "2030-01-01T00:00:00Z"
        )
        let capability = LoopbackCapability(token: capSentinel)
        let ffiError = SPLFFIError(code: "tls", message: "contains \(keySentinel) should not leak in description")

        let outputs = [
            String(describing: pairing),
            String(reflecting: pairing),
            String(describing: pairing.relayEnrollment),
            String(describing: ready),
            String(reflecting: ready),
            String(describing: capability),
            String(reflecting: capability),
            String(describing: pairURL),
            String(reflecting: pairURL),
            String(describing: ffiError),
            String(reflecting: ffiError),
        ]
        let secrets = [keySentinel, tokenSentinel, capSentinel, nonceSentinel]

        func containsAnySecret(_ texts: [String]) -> Bool {
            texts.contains { text in secrets.contains { text.contains($0) } }
        }

        XCTAssertFalse(containsAnySecret(outputs), "no secret material may appear in SolstoneSPL descriptions")
        // Negative-control sentinel: verify our scanner detects an injected leak.
        XCTAssertTrue(containsAnySecret(outputs + ["leaked \(tokenSentinel)"]))
    }

    // MARK: §3A.5 — Strict Pairing Admission (All 5 Intake Boundaries), Precedence & Native Refresher

    @MainActor
    func testNonHTTPSRelay06LinksRejectedPreDialAcrossAllFiveNativeIntakeBoundaries() throws {
        for badOrigin in ["http://relay.example.test", "ws://relay.example.test"] {
            let originBytes = Array(badOrigin.utf8)
            var blob: [UInt8] = [0x06]
            blob.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
            blob.append(0x01)
            blob.append(contentsOf: Array(repeating: 0xab, count: 16))
            blob.append(UInt8(originBytes.count))
            blob.append(contentsOf: originBytes)
            let frag = Self.crockfordEncode(blob)
            let httpsURL = try XCTUnwrap(URL(string: "https://go.solstone.app/p#\(frag)"))
            let aliasString = "solstone://pair#\(frag)"

            // 1. UniversalLinkRouter
            XCTAssertEqual(UniversalLinkRouter.route(httpsURL), .failure(.invalidRelayOrigin))

            // 2. PairAliasNormalizer -> UniversalLinkRouter
            let canonical = try XCTUnwrap(PairAliasNormalizer.canonicalURL(from: aliasString))
            XCTAssertEqual(UniversalLinkRouter.route(canonical), .failure(.invalidRelayOrigin))

            // 3. PairFlowView.classifyPastedLink
            XCTAssertEqual(PairFlowView.classifyPastedLink(httpsURL.absoluteString), .routeFailure(.invalidRelayOrigin))
            XCTAssertEqual(PairFlowView.classifyPastedLink(aliasString), .routeFailure(.invalidRelayOrigin))

            // 4. PairFlowView.classifyScannedURL
            XCTAssertEqual(PairFlowView.classifyScannedURL(httpsURL), .routeFailure(.invalidRelayOrigin))

            // 5. ExternalPairLinkIntake / PairingHandoffState
            let handoff = PairingHandoffState()
            XCTAssertTrue(handoff.stageExternalLink(httpsURL, awaitingMarkConfirmation: false))
            XCTAssertNil(handoff.pairURL)
            XCTAssertEqual(handoff.pairURLError, .invalidRelayOrigin)
            XCTAssertTrue(PairingHandoffPresentation.shouldPresent(pairURL: handoff.pairURL, pairURLError: handoff.pairURLError))
        }
    }

    func testStrictNativePairURLNegativeTwinsAndPortZeroPreservation() throws {
        // Negative twin: PairURL.parse rejects solstone://pair#...
        let aliasURL = try XCTUnwrap(URL(string: "solstone://pair#\(UniversalLinkRouterTests.canonicalBlob)"))
        XCTAssertThrowsError(try PairURL.parse(aliasURL)) { error in
            XCTAssertEqual(error as? PairURLError, .wrongScheme("solstone"))
        }
        XCTAssertNil(UniversalLinkRouter.route(aliasURL))

        // Disallowed direct IPv4 (0.0.0.0 and 224.0.0.1) rejected at parse time.
        for badIP: [UInt8] in [[0, 0, 0, 0], [224, 0, 0, 1]] {
            var blob: [UInt8] = [0x04, 0x01] + badIP + [0x1d, 0xe9]
            blob.append(contentsOf: Array(repeating: 0x11, count: 16))
            blob.append(contentsOf: Array(repeating: 0x22, count: 16))
            let url = try XCTUnwrap(URL(string: "https://go.solstone.app/p#\(Self.crockfordEncode(blob))"))
            XCTAssertThrowsError(try PairURL.parse(url)) { error in
                guard case PairURLError.disallowedDirectAddress = error else {
                    return XCTFail("expected disallowedDirectAddress, got \(error)")
                }
            }
        }

        // Swift port-0 preservation (StrictNative { normalize_zero_port: false }).
        var portZeroBlob: [UInt8] = [0x04, 0x01, 192, 168, 1, 10, 0x00, 0x00]
        portZeroBlob.append(contentsOf: Array(repeating: 0x33, count: 16))
        portZeroBlob.append(contentsOf: Array(repeating: 0x44, count: 16))
        let portZeroURL = try XCTUnwrap(URL(string: "https://go.solstone.app/p#\(Self.crockfordEncode(portZeroBlob))"))
        let parsed = try PairURL.parse(portZeroURL)
        XCTAssertEqual(parsed.candidates, [PairCandidate(address: "192.168.1.10", port: 0)])
    }

    func testPairClientPrecedenceInvalidPermutationRelayAccessInvalidAndEnrollFallback() async throws {
        let directURL = try PairURL.parse(URL(string: "https://go.solstone.app/p#\(UniversalLinkRouterTests.canonicalBlob)")!)
        let relayURL = try PairURL.parse(URL(string: "https://go.solstone.app/p#\(UniversalLinkRouterTests.wellKnownRelayBlob)")!)
        let defaultRelay = URL(string: "https://link.solstone.app")!

        // 1. Precedence: pairingWindowClosed > lanCAFingerprintMismatch > localNetworkDenied
        // Include a matching local "io" outcome so localProbeCandidate is eligible and would fire
        // if precedence were reordered ahead of pairingWindowClosed or sawCAMismatch.
        let localDeniedURL = try PairURL.parse(URL(string: "https://go.solstone.app/p#0G0W1A0158DSX8DJRFAEBXG7308J4CT4ANK7F26YNPZEZJQYQAZ028T5CY4TQKFF")!)
        let eligibleLocalIO: [SPLFFIError.CandidateOutcome] = [
            .init(
                ordinal: 0,
                host: "192.168.1.42",
                port: 7070,
                succeeded: false,
                errorCode: "io",
                alertCode: nil,
                unknownJournalJID: nil
            )
        ]
        let precedenceProbeCalls = OSAllocatedUnfairLock(initialState: 0)
        let windowClosedClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                throw SPLFFIError(code: "unknown_journal", windowClosed: true, outcomes: eligibleLocalIO)
            },
            localNetworkCheck: { _, _ in
                precedenceProbeCalls.withLock { $0 += 1 }
                return .denied
            }
        )
        do {
            _ = try await windowClosedClient.pair(pairURL: localDeniedURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected pairingWindowClosed")
        } catch let error as PairError {
            XCTAssertEqual(error, .pairingWindowClosed)
        }
        XCTAssertEqual(precedenceProbeCalls.withLock { $0 }, 0)

        let caMismatchClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                throw SPLFFIError(code: "unknown_journal", windowClosed: false, outcomes: eligibleLocalIO)
            },
            localNetworkCheck: { _, _ in
                precedenceProbeCalls.withLock { $0 += 1 }
                return .denied
            }
        )
        do {
            _ = try await caMismatchClient.pair(pairURL: localDeniedURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected lanCAFingerprintMismatch")
        } catch let error as PairError {
            XCTAssertEqual(error, .lanCAFingerprintMismatch)
        }
        XCTAssertEqual(precedenceProbeCalls.withLock { $0 }, 0)

        let localDeniedClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                throw SPLFFIError(code: "io", windowClosed: false)
            },
            localNetworkCheck: { _, _ in .denied }
        )
        do {
            _ = try await localDeniedClient.pair(pairURL: localDeniedURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected localNetworkDenied")
        } catch let error as PairError {
            XCTAssertEqual(error, .localNetworkDenied)
        }

        // 2. Relay pair preserves PairError.relayAccessInvalid on malformed/non-HTTPS relay_access
        let badRelayAccessClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                throw SPLFFIError(code: "pairing", message: "relay bootstrap malformed")
            }
        )
        do {
            _ = try await badRelayAccessClient.pair(pairURL: relayURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected relayAccessInvalid")
        } catch let error as PairError {
            XCTAssertEqual(error, .relayAccessInvalid)
        }

        // 3. Invalid orderCandidates permutation falls back to canonical link order
        let canonical = [PairCandidate(address: "192.168.1.1", port: 7657), PairCandidate(address: "10.0.0.2", port: 7657)]
        XCTAssertEqual(
            PairClient.validatedOrderedCandidates(requested: [PairCandidate(address: "1.2.3.4", port: 7657)], canonical: canonical),
            canonical
        )

        // 4. Direct relay_access_rejected & Relay enroll_error keep signed credential with .unavailable
        let jid = try CertChain.journalID(ofCAChainPEM: CertlessTrustFixtures.caPEM)
        let directRejectedClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { req in
                PairStartResponse(
                    opID: req.opID,
                    kind: "direct",
                    credential: RustCredential(
                        clientKeyPEM: "k",
                        clientCertPEM: CertlessTrustFixtures.leafPEM,
                        caChainPEM: [CertlessTrustFixtures.caPEM],
                        caFPPrefix: [],
                        instanceID: jid,
                        homeLabel: "h",
                        endpoints: [],
                        homeAttestation: nil,
                        localEndpoints: nil,
                        relayOrigin: "http://evil.invalid",
                        deviceToken: "ignored-tok",
                        deviceTokenExpiresAt: nil
                    ),
                    winningEndpoint: RustEndpointAddr(host: "192.0.2.42", port: 7070),
                    pairStatus: 200,
                    relayAccessRejected: "non-https origin",
                    enrollStatus: nil,
                    enrollError: nil
                )
            }
        )
        let directStored = try await directRejectedClient.pair(pairURL: directURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
        XCTAssertEqual(directStored.relayEnrollment, .unavailable)
        XCTAssertEqual(directStored.relayEndpoint, defaultRelay.absoluteString)

        let relayEnrollFailedClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { req in
                PairStartResponse(
                    opID: req.opID,
                    kind: "relay",
                    credential: RustCredential(
                        clientKeyPEM: "k",
                        clientCertPEM: CertlessTrustFixtures.leafPEM,
                        caChainPEM: [CertlessTrustFixtures.caPEM],
                        caFPPrefix: [],
                        instanceID: jid,
                        homeLabel: "h",
                        endpoints: [],
                        homeAttestation: "att",
                        localEndpoints: nil,
                        relayOrigin: defaultRelay.absoluteString,
                        deviceToken: nil,
                        deviceTokenExpiresAt: nil
                    ),
                    winningEndpoint: nil,
                    pairStatus: 200,
                    relayAccessRejected: nil,
                    enrollStatus: 503,
                    enrollError: .init(code: "relay_enroll_http_503")
                )
            }
        )
        let relayStored = try await relayEnrollFailedClient.pair(pairURL: relayURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
        XCTAssertEqual(relayStored.instanceID, jid)
        XCTAssertEqual(relayStored.relayEnrollment, .unavailable)
    }

    func testNativeDeviceTokenRefresherMatrix() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let inst = "inst-refresh-test"
        let currentV2 = Self.makeV2JWT(instanceID: inst, iat: 1_799_000_000, exp: 1_893_456_000, jti: "j1")
        let nextV2 = Self.makeV2JWT(instanceID: inst, iat: 1_799_999_000, exp: 1_924_992_000, jti: "j2")
        let currentV1 = Self.makeLegacyV1JWT(instanceID: inst, iat: 1_799_000_000, exp: 1_893_456_000, jti: "l1")
        let nextV1 = Self.makeLegacyV1JWT(instanceID: inst, iat: 1_799_999_000, exp: 1_924_992_000, jti: "l2")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [PortRefresherURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let refresher = DeviceTokenRefresher(session: session, clientInfo: SPLRuntime.clientInfo)

        func makePairing(token: String) -> StoredPairing {
            StoredPairing(
                instanceID: inst,
                homeLabel: "h",
                relayEndpoint: "https://relay.example.test",
                fingerprint: "sha256:" + String(repeating: "a", count: 64),
                clientCertPEM: "c",
                clientKeyPEM: "k",
                caChainPEM: "ca",
                relayEnrollment: .enrolled(deviceToken: token, expiresAt: "2030-01-01T00:00:00Z"),
                localEndpoints: [],
                pairedAt: now
            )
        }

        // 1. 200 v2 -> .refreshed
        let v2Body = Data(#"{"protocol_version":2,"device_token":"\#(nextV2)","expires_at":"2031-01-01T00:00:00Z"}"#.utf8)
        PortRefresherURLProtocol.configure { _ in (200, ["Content-Type": "application/json"], v2Body) }
        let rV2 = await refresher.refreshNow(pairing: makePairing(token: currentV2), now: now)
        guard case .refreshed(let updatedV2) = rV2 else { return XCTFail("expected refreshed v2, got \(rV2)") }
        XCTAssertEqual(updatedV2.relayEnrollment, .enrolled(deviceToken: nextV2, expiresAt: "2031-01-01T00:00:00Z"))

        // 2. 200 legacy v1 -> .refreshed
        let v1Body = Data(#"{"device_token":"\#(nextV1)"}"#.utf8)
        PortRefresherURLProtocol.configure { _ in (200, ["Content-Type": "application/json"], v1Body) }
        let rV1 = await refresher.refreshNow(pairing: makePairing(token: currentV1), now: now)
        guard case .refreshed(let updatedV1) = rV1 else { return XCTFail("expected refreshed v1, got \(rV1)") }
        XCTAssertEqual(updatedV1.relayEnrollment, .enrolled(deviceToken: nextV1, expiresAt: nil))

        // 3. v2 -> legacy downgrade -> .transientFailure
        PortRefresherURLProtocol.configure { _ in (200, ["Content-Type": "application/json"], v1Body) }
        let rDowngrade = await refresher.refreshNow(pairing: makePairing(token: currentV2), now: now)
        guard case .transientFailure = rDowngrade else { return XCTFail("expected transientFailure on downgrade, got \(rDowngrade)") }

        // 4. 302 redirect -> .transientFailure AND 0 requests sent to redirect target
        //    First verify negative control: without RedirectRefusingDelegate, URLSession follows the 302.
        PortRefresherURLProtocol.configure { req in
            if req.url?.host == "evil.example.test" {
                return (200, ["Content-Type": "text/plain"], Data("followed".utf8))
            }
            return (302, ["Location": "https://evil.example.test/steal"], Data())
        }
        let plainReq = URLRequest(url: URL(string: "https://relay.example.test/token/refresh")!)
        let (followedData, _) = try await session.data(for: plainReq)
        XCTAssertEqual(followedData, Data("followed".utf8), "negative control must prove URLSession follows 302 without RedirectRefusingDelegate")
        XCTAssertTrue(PortRefresherURLProtocol.requestedURLs.contains { $0.host == "evil.example.test" })

        // Now verify DeviceTokenRefresher refuses the 302 via RedirectRefusingDelegate quickly (< 2s, NOT timeout) with 0 requests to evil host.
        PortRefresherURLProtocol.configure { req in
            if req.url?.host == "evil.example.test" {
                return (200, ["Content-Type": "text/plain"], Data("followed".utf8))
            }
            return (302, ["Location": "https://evil.example.test/steal"], Data())
        }
        let t302 = ContinuousClock.now
        do {
            _ = try await BoundedHTTPClient.send(request: plainReq, session: session)
            XCTFail("expected BoundedHTTPError.redirectRefused")
        } catch let err as BoundedHTTPError {
            XCTAssertEqual(err, .redirectRefused, "must fail with redirectRefused, never timeout")
        }
        XCTAssertLessThan(t302.duration(to: .now), .seconds(2))
        XCTAssertEqual(PortRefresherURLProtocol.requestedURLs.count, 1)
        XCTAssertFalse(PortRefresherURLProtocol.requestedURLs.contains { $0.host == "evil.example.test" })

        PortRefresherURLProtocol.configure { req in
            if req.url?.host == "evil.example.test" {
                return (200, ["Content-Type": "text/plain"], Data("followed".utf8))
            }
            return (302, ["Location": "https://evil.example.test/steal"], Data())
        }
        let tRefresh302 = ContinuousClock.now
        let r302 = await refresher.refreshNow(pairing: makePairing(token: currentV2), now: now)
        XCTAssertLessThan(tRefresh302.duration(to: .now), .seconds(2))
        guard case .transientFailure = r302 else { return XCTFail("expected transientFailure on 302, got \(r302)") }
        XCTAssertEqual(PortRefresherURLProtocol.requestedURLs.count, 1)
        XCTAssertFalse(PortRefresherURLProtocol.requestedURLs.contains { $0.host == "evil.example.test" })

        // 4b. Decompressed body longer than wire Content-Length header must NOT be truncated!
        PortRefresherURLProtocol.configure { _ in
            (200, ["Content-Type": "application/json", "Content-Length": "12"], v2Body)
        }
        let rDecompressed = await refresher.refreshNow(pairing: makePairing(token: currentV2), now: now)
        guard case .refreshed(let updatedDecompressed) = rDecompressed else {
            return XCTFail("expected full body read past smaller Content-Length, got \(rDecompressed)")
        }
        XCTAssertEqual(updatedDecompressed.relayEnrollment, .enrolled(deviceToken: nextV2, expiresAt: "2031-01-01T00:00:00Z"))

        // 5. > 64 KiB body -> .transientFailure
        PortRefresherURLProtocol.configure { _ in (200, ["Content-Type": "application/json"], Data(repeating: 0x20, count: 70_000)) }
        let rOversize = await refresher.refreshNow(pairing: makePairing(token: currentV2), now: now)
        guard case .transientFailure = rOversize else { return XCTFail("expected transientFailure on >64KiB") }

        // 6. WAF HTML 403, 404, 410 -> .transientFailure (preserve Keychain pairing!)
        for (status, body) in [(403, "<html>blocked</html>"), (404, "not found"), (410, #"{"error":"gone"}"#)] {
            PortRefresherURLProtocol.configure { _ in (status, [:], Data(body.utf8)) }
            let r = await refresher.refreshNow(pairing: makePairing(token: currentV2), now: now)
            guard case .transientFailure = r else { return XCTFail("expected transientFailure on HTTP \(status)") }
        }

        // 7. 401(expired) & 403(instance revoked) -> .definitiveAuthFailure
        PortRefresherURLProtocol.configure { _ in (401, [:], Data(#"{"reason":"expired"}"#.utf8)) }
        let expiredRes = await refresher.refreshNow(pairing: makePairing(token: currentV2), now: now)
        XCTAssertEqual(expiredRes, .definitiveAuthFailure)

        PortRefresherURLProtocol.configure { _ in (403, [:], Data(#"{"error":"instance revoked"}"#.utf8)) }
        let revokedRes = await refresher.refreshNow(pairing: makePairing(token: currentV2), now: now)
        XCTAssertEqual(revokedRes, .definitiveAuthFailure)
    }

    /// What waits for the journal is answered at once and so is what comes next, without another
    /// connection, and the port stays the app's.
    func testEndingTheLinkAnswersWhatWaitsAndKeepsThePort() async throws {
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let peer = try LocalSPL1MuxPeer(p12Data: primaryP12)
        defer { peer.stop() }
        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: peer.port)
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: LockedRefusalStore())
        _ = try await session.connect(endpoints: [.lan(host: "127.0.0.1", port: Int(peer.port), scope: "")])
        let cap = LoopbackCapability.process
        let port = try await session.startLoopbackBridge(preferredPort: nil, capability: cap, onPeerStreamReset: nil).port
        let save = Data("PUT /r2-stall HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: \(cap.cookieHeaderValue)\r\nContent-Length: 7\r\nConnection: close\r\n\r\nmade up".utf8)
        let ask: @Sendable () async throws -> String = {
            try await Task.detached { String(decoding: try rawLoopbackExchange(port: port, request: save), as: UTF8.self) }.value
        }
        let waiting = (0..<3).map { _ in Task { try await ask() } }
        try await Task.sleep(for: .milliseconds(300))

        let began = ContinuousClock.now
        let hasEnded = session.endLink()
        XCTAssertTrue(hasEnded)
        for save in waiting {
            let reply = try await save.value
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 502"), reply)
        }
        for _ in 0..<8 {
            let reply = try await ask()
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 502"), reply)
        }
        XCTAssertLessThan(began.duration(to: .now), .seconds(1))
        let isServed = await LoopbackPort.isServedByThisApp(Int(port))
        XCTAssertTrue(isServed)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(peer.acceptedCarriers, 1, "it dialled again")
        await session.disconnect()
    }

    /// A bridge stops and the next one has the same port. What still has the old key is turned away
    /// there, with the bridge's own word for it, and never reaches the journal.
    func testAnOldKeyOpensNothingOnTheNextBridge() async throws {
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let peer = try LocalSPL1MuxPeer(p12Data: primaryP12)
        defer { peer.stop() }
        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: peer.port)
        var port: UInt16?
        var old: LoopbackCapability?
        for _ in 1...2 {
            let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: LockedRefusalStore())
            _ = try await session.connect(endpoints: [.lan(host: "127.0.0.1", port: Int(peer.port), scope: "")])
            let key = LoopbackCapability.fresh()
            let bound = try await session.startLoopbackBridge(preferredPort: port, capability: key, onPeerStreamReset: nil).port
            if let port { XCTAssertEqual(bound, port, "this has to be about one port") }
            port = bound
            let ask: @Sendable (LoopbackCapability, String) async throws -> String = { key, method in
                let request = Data("\(method) /page HTTP/1.1\r\nHost: 127.0.0.1:\(bound)\r\nCookie: \(key.cookieHeaderValue)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                return try await Task.detached { String(decoding: try rawLoopbackExchange(port: bound, request: request), as: UTF8.self) }.value
            }
            let reply = try await ask(key, "GET")
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), reply)
            if let old {
                for method in ["GET", "PUT", "DELETE"] {
                    let refused = try await ask(old, method)
                    XCTAssertTrue(refused.hasPrefix("HTTP/1.1 403"), refused)
                    XCTAssertTrue(refused.lowercased().contains("x-spl-loopback-refused"), refused)
                }
            }
            old = key
            await session.stopLoopbackBridge()
            await session.disconnect()
        }
    }

    /// What a page is told about the journal has to come through the link, and the link passes on
    /// only what it knows. So this is asked at the web view's end of a real one.
    @MainActor
    func testAPageSaysThroughTheLinkThatItCanWait() async throws {
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let peer = try LocalSPL1MuxPeer(p12Data: primaryP12)
        defer { peer.stop() }
        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: peer.port)
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: LockedRefusalStore())
        _ = try await session.connect(endpoints: [.lan(host: "127.0.0.1", port: Int(peer.port), scope: "")])
        let cap = LoopbackCapability.process
        let port = try await session.startLoopbackBridge(preferredPort: nil, capability: cap, onPeerStreamReset: nil).port

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let cookie = try XCTUnwrap(cap.httpCookie())
        await configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        let webView = WKWebView(frame: .init(x: 0, y: 0, width: 100, height: 100), configuration: configuration)
        let listener = AnswerListener()
        webView.navigationDelegate = listener
        func answer(_ path: String) async throws -> JournalPreparation.Answer {
            listener.answer = nil
            listener.hasFinished = false
            webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))))
            let deadline = ContinuousClock.now + .seconds(10)
            while !listener.hasFinished, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let answer = try XCTUnwrap(listener.answer, path)
            print("link-marker: \(path) status=\(answer.status) page=\(answer.isPage) marker=\(answer.hasMarker) header=\(listener.header ?? "none")")
            return answer
        }

        let page = try await answer("/page")
        XCTAssertTrue(page.isAccepted)
        XCTAssertNil(listener.header, "the link passes the header on now")
        // The second time the page is WebKit's own, and the journal only says that it still stands.
        for turn in 1...2 {
            let kept = try await answer("/page/kept")
            XCTAssertTrue(kept.isAccepted, "\(turn)")
        }
        let older = try await answer("/page/older")
        XCTAssertFalse(older.isAccepted)
        XCTAssertEqual("\(older.refusal)", "older-journal")
        let refused = try await answer("/page/refused")
        XCTAssertFalse(refused.isAccepted)
        XCTAssertEqual("\(refused.refusal)", "not-answered")
        let title = try await webView.evaluateJavaScript("document.title + document.characterSet") as? String
        XCTAssertEqual(title, "made upUTF-8", "it isn't shown as an ordinary page")
        // The link's own refusal of a page without its cookie.
        await configuration.websiteDataStore.httpCookieStore.deleteCookie(cookie)
        let unknown = try await answer("/page")
        XCTAssertEqual(unknown.status, 403)
        XCTAssertFalse(unknown.isAccepted)
        await session.disconnect()
    }

    // MARK: §3A.6 & §3A.7 — Live Rust Carrier Reuse, No-Redial, Security, Headers, PeerStreamReset, R1-R4 & Control Exchange

    func testLiveRustSessionCarrierReuseSecurityHeadersR1ToR4AndNoRedialOnDrop() async throws {
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let peer = try LocalSPL1MuxPeer(p12Data: primaryP12)
        defer { peer.stop() }

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: peer.port)
        let store = LockedRefusalStore()
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)
        let resets = OSAllocatedUnfairLock(initialState: [ResetReason]())

        let via = try await session.connect(endpoints: [.lan(host: "127.0.0.1", port: Int(peer.port), scope: "")])
        XCTAssertEqual(via, .lanDirect(host: "127.0.0.1", port: Int(peer.port)))
        XCTAssertEqual(peer.acceptedCarriers, 1)

        // Dynamic keepalive adjustment (foreground 500ms -> background 18s -> foreground 500ms)
        await session.setKeepaliveInterval(.seconds(18))
        await session.setKeepaliveInterval(.milliseconds(500))

        // Attach loopback bridge reusing the already-open carrier (accepted_carriers MUST remain 1!)
        let cap = LoopbackCapability.process
        let binding = try await session.startLoopbackBridge(
            preferredPort: nil,
            capability: cap,
            onPeerStreamReset: { reason in resets.withLock { $0.append(reason) } }
        )
        XCTAssertGreaterThan(binding.port, 0)
        XCTAssertNil(binding.fallback)
        XCTAssertEqual(peer.acceptedCarriers, 1, "startLoopbackBridge must reuse connected carrier")

        // Security: wrong Host, missing cookie, wrong cookie, /_bridge/bootstrap -> 403 + X-SPL-Loopback-Refused
        let badHostRaw = try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /ok HTTP/1.1\r\nHost: evil.invalid\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        )
        let badHostText = String(decoding: badHostRaw, as: UTF8.self)
        XCTAssertTrue(badHostText.hasPrefix("HTTP/1.1 403"), badHostText)
        XCTAssertTrue(badHostText.lowercased().contains("x-spl-loopback-refused:"), badHostText)

        let missingCookieRaw = try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /ok HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nConnection: close\r\n\r\n".utf8)
        )
        let missingCookieText = String(decoding: missingCookieRaw, as: UTF8.self)
        XCTAssertTrue(missingCookieText.hasPrefix("HTTP/1.1 403"), missingCookieText)
        XCTAssertTrue(missingCookieText.lowercased().contains("x-spl-loopback-refused:"), missingCookieText)

        let wrongCookieRaw = try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /ok HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: spl_loopback=wrong-token-value\r\nConnection: close\r\n\r\n".utf8)
        )
        let wrongCookieText = String(decoding: wrongCookieRaw, as: UTF8.self)
        XCTAssertTrue(wrongCookieText.hasPrefix("HTTP/1.1 403"), wrongCookieText)
        XCTAssertTrue(wrongCookieText.lowercased().contains("x-spl-loopback-refused:"), wrongCookieText)

        let oversizeHeader = "X-Pad: " + String(repeating: "a", count: 70_000) + "\r\n"
        let oversizeHeadRaw = try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /ok HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\n\(oversizeHeader)Connection: close\r\n\r\n".utf8)
        )
        let oversizeHeadText = String(decoding: oversizeHeadRaw, as: UTF8.self)
        XCTAssertTrue(oversizeHeadText.hasPrefix("HTTP/1.1 403"), oversizeHeadText)
        XCTAssertTrue(oversizeHeadText.lowercased().contains("x-spl-loopback-refused:"), oversizeHeadText)

        let bootstrapRaw = try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /_bridge/bootstrap HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nConnection: close\r\n\r\n".utf8)
        )
        XCTAssertTrue(String(decoding: bootstrapRaw, as: UTF8.self).hasPrefix("HTTP/1.1 403"))

        // 403 upload-body drain via URLSession (sees 403, not -1005 connection lost)
        var uploadReq = URLRequest(url: URL(string: "http://127.0.0.1:\(binding.port)/ok")!)
        uploadReq.httpMethod = "POST"
        uploadReq.httpBody = Data(repeating: 0x41, count: 65_536) // missing capability cookie!
        let (_, uploadResp) = try await URLSession.shared.data(for: uploadReq)
        let uploadHTTP = try XCTUnwrap(uploadResp as? HTTPURLResponse)
        XCTAssertEqual(uploadHTTP.statusCode, 403)
        XCTAssertNotNil(uploadHTTP.value(forHTTPHeaderField: "X-SPL-Loopback-Refused"))

        // Header pass-through: X-Solstone-Protocol-Version, X-Solstone-Locale, X-Solstone-Push-Presentation + Content-Range/Retry-After
        var okReq = URLRequest(url: URL(string: "http://127.0.0.1:\(binding.port)/ok")!)
        okReq.setValue(cap.cookieHeaderValue, forHTTPHeaderField: "Cookie")
        okReq.setValue("3", forHTTPHeaderField: "X-Solstone-Protocol-Version")
        okReq.setValue("en-US", forHTTPHeaderField: "X-Solstone-Locale")
        okReq.setValue("alert", forHTTPHeaderField: "X-Solstone-Push-Presentation")
        let (okData, okResp) = try await URLSession.shared.data(for: okReq)
        let okHTTP = try XCTUnwrap(okResp as? HTTPURLResponse)
        XCTAssertEqual(okHTTP.statusCode, 200)
        XCTAssertNotNil(okHTTP.value(forHTTPHeaderField: "Content-Range"))
        XCTAssertEqual(okHTTP.value(forHTTPHeaderField: "Retry-After"), "5")
        let echoed = try XCTUnwrap(JSONSerialization.jsonObject(with: okData) as? [String: String])
        XCTAssertEqual(echoed["x-solstone-protocol-version"], "3")
        XCTAssertEqual(echoed["x-solstone-locale"], "en-US")
        XCTAssertEqual(echoed["x-solstone-push-presentation"], "alert")

        // R3/R4 raw TCP framing checks: standalone 103 (bodyless, no Content-Length),
        // interim 103+200 superseded by final 200, 204, 304, HEAD 200, Date/Age, stray bytes -> 502 + follow-on GET 200
        let r103Standalone = String(decoding: try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /r3-103-standalone HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        ), as: UTF8.self)
        XCTAssertTrue(r103Standalone.hasPrefix("HTTP/1.1 103"), r103Standalone)
        XCTAssertFalse(r103Standalone.lowercased().contains("content-length:"), r103Standalone)
        XCTAssertTrue(r103Standalone.hasSuffix("\r\n\r\n"), r103Standalone)

        let r103 = String(decoding: try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /r3-103 HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        ), as: UTF8.self)
        XCTAssertTrue(r103.hasPrefix("HTTP/1.1 200"), r103)
        XCTAssertTrue(r103.hasSuffix("\r\n\r\nok"), r103)

        let r204 = String(decoding: try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /r3-204 HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        ), as: UTF8.self)
        XCTAssertTrue(r204.hasPrefix("HTTP/1.1 204"), r204)
        XCTAssertTrue(r204.lowercased().contains("date: mon, 14 dec 2026 00:00:00 gmt"), r204)
        XCTAssertTrue(r204.lowercased().contains("age: 7"), r204)

        let r304 = String(decoding: try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /r3-304 HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        ), as: UTF8.self)
        XCTAssertTrue(r304.hasPrefix("HTTP/1.1 304"), r304)

        let rHead = String(decoding: try rawLoopbackExchange(
            port: binding.port,
            request: Data("HEAD /r3-head HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        ), as: UTF8.self)
        XCTAssertTrue(rHead.hasPrefix("HTTP/1.1 200"), rHead)
        XCTAssertTrue(rHead.lowercased().contains("content-length: 12345"), rHead)
        XCTAssertTrue(rHead.lowercased().contains("age: 42"), rHead)
        XCTAssertTrue(rHead.hasSuffix("\r\n\r\n"), rHead)

        let rStray = String(decoding: try rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /r3-stray-204 HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        ), as: UTF8.self)
        XCTAssertTrue(rStray.hasPrefix("HTTP/1.1 502"), rStray)

        // Follow-on GET 200 survives on the exact same carrier!
        let (_, followResp) = try await URLSession.shared.data(for: okReq)
        XCTAssertEqual((followResp as? HTTPURLResponse)?.statusCode, 200)

        // R1: peer reset on one stream + sibling stream survival
        _ = try? rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /r1-reset-zero-credit HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        )
        let (_, siblingResp) = try await URLSession.shared.data(for: okReq)
        XCTAssertEqual((siblingResp as? HTTPURLResponse)?.statusCode, 200)

        // PeerStreamReset (0x03 StreamLimitExceeded) -> stats + callback -> JournalLinkEventKind.streamLimitRefused
        _ = try? rawLoopbackExchange(
            port: binding.port,
            request: Data("GET /stream-limit HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        )
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if resets.withLock({ $0.contains(.streamLimitExceeded) }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(resets.withLock { $0.contains(.streamLimitExceeded) })
        let stats = await session.loopbackStats()
        XCTAssertGreaterThanOrEqual(stats.streamLimitRefusals, 1)
        XCTAssertGreaterThanOrEqual(stats.capabilityRefusals, 5)
        XCTAssertEqual(JournalLinkEventKind(peerReset: .streamLimitExceeded), .streamLimitRefused)
        XCTAssertEqual(peer.acceptedCarriers, 1)

        // stopLoopbackBridge closes ONLY the listener so re-binding with an occupied preferredPort
        // falls back cleanly (.preferredPortInUse) on the EXACT SAME carrier (acceptedCarriers == 1)!
        await session.stopLoopbackBridge()
        let blockerFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(blockerFD, 0)
        defer { Darwin.close(blockerFD) }
        var bAddr = sockaddr_in()
        bAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bAddr.sin_family = sa_family_t(AF_INET)
        bAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        bAddr.sin_port = 0
        XCTAssertEqual(withUnsafePointer(to: &bAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(blockerFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }, 0)
        XCTAssertEqual(Darwin.listen(blockerFD, 4), 0)
        var boundBlocker = sockaddr_in()
        var bLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundBlocker) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(blockerFD, $0, &bLen)
            }
        }
        let occupiedPort = UInt16(bigEndian: boundBlocker.sin_port)
        let fallbackBinding = try await session.startLoopbackBridge(
            preferredPort: occupiedPort,
            capability: cap,
            onPeerStreamReset: nil
        )
        XCTAssertNotEqual(fallbackBinding.port, occupiedPort)
        XCTAssertEqual(fallbackBinding.fallback, .preferredPortInUse)
        XCTAssertEqual(peer.acceptedCarriers, 1, "re-binding bridge after stopLoopbackBridge must reuse open carrier")

        // no_redial_on_drop: kill carrier, issue loopback request -> fails closed with 0 Rust re-dials!
        peer.killActiveCarriers()
        try await Task.sleep(for: .milliseconds(150))
        let afterKillRaw = try? rawLoopbackExchange(
            port: fallbackBinding.port,
            request: Data("GET /ok HTTP/1.1\r\nHost: 127.0.0.1:\(fallbackBinding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
        )
        if let afterKillRaw, !afterKillRaw.isEmpty {
            XCTAssertFalse(String(decoding: afterKillRaw, as: UTF8.self).hasPrefix("HTTP/1.1 200"))
        }
        XCTAssertEqual(peer.acceptedCarriers, 1, "no_redial_on_drop must perform 0 Rust-initiated re-dials")

        await session.disconnect()
    }

    func testLiveRustKeepaliveMissAndAttemptTelemetryUniqueness() async throws {
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let peer = try LocalSPL1MuxPeer(
            p12Data: primaryP12,
            behavior: LocalSPL1MuxPeer.Behavior(ignorePingsAfterFirst: true)
        )
        defer { peer.stop() }

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: peer.port)
        let store = LockedRefusalStore()
        let fastPolicy = SessionPolicy(
            race: RacePolicy(),
            keepalive: KeepalivePolicy(interval: .milliseconds(120), missedLimit: 2, runsOnRelayPath: false)
        )
        let session = TunnelSession(
            pairing: pairing,
            clientInfo: SPLRuntime.clientInfo,
            policy: fastPolicy,
            refusalStore: store
        )

        let attemptEvents = OSAllocatedUnfairLock(initialState: [TunnelAttemptEvent]())
        let attemptTask = Task {
            for await ev in session.attemptUpdates {
                attemptEvents.withLock { $0.append(ev) }
            }
        }
        let sawFailure = OSAllocatedUnfairLock(initialState: false)
        let stateTask = Task {
            for await st in session.stateUpdates {
                if case .failed = st {
                    sawFailure.withLock { $0 = true }
                    break
                }
            }
        }

        // Pass two endpoints (pinned + unpinned) for the same host to verify single .started & single .selected!
        let endpoints: [TransportEndpoint] = [
            .lan(host: "127.0.0.1", port: Int(peer.port), scope: "lan", unpinnedInterface: false),
            .lan(host: "127.0.0.1", port: Int(peer.port), scope: "lan", unpinnedInterface: true),
        ]
        _ = try await session.connect(endpoints: endpoints)
        await attemptTask.value

        let events = attemptEvents.withLock { $0 }
        let startedCount = events.filter { if case .started = $0.phase { return true }; return false }.count
        let selectedCount = events.filter { if case .selected = $0.phase { return true }; return false }.count
        XCTAssertEqual(startedCount, 1, "each dialed ordinal must emit .started once, got \(events)")
        XCTAssertEqual(selectedCount, 1, "only one winning ordinal may emit .selected, got \(events)")

        // Wait for keepalive misses to drop the carrier and emit .failed on stateUpdates.
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if sawFailure.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(sawFailure.withLock { $0 }, "post-connect keepalive expiry must emit .failed on stateUpdates")
        stateTask.cancel()
        await session.disconnect()
    }

    func testCFTunnelTransportConnectWindowPreservesVerdictAndRefusalPersistence() async throws {
        // 1. Verdict-drop peer (drops carrier right after TLS accept, before PONG) must emit
        //    .started once and .failed (never .selected!), and must not double-emit .failed.
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let dropPeer = try LocalSPL1MuxPeer(
            p12Data: primaryP12,
            behavior: LocalSPL1MuxPeer.Behavior(dropCarrierImmediately: true)
        )
        defer { dropPeer.stop() }

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: dropPeer.port)
        let store = LockedRefusalStore()
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)

        let transport = await MainActor.run {
            CFTunnelTransport(
                loadPairing: { pairing },
                makeSession: { _ in session }
            )
        }
        let observedAttempts = OSAllocatedUnfairLock(initialState: [TunnelAttemptEvent]())
        let failedStages = OSAllocatedUnfairLock(initialState: [String]())
        do {
            _ = try await transport.connect(
                candidates: [.lan(host: "127.0.0.1", port: Int(dropPeer.port), scope: "")],
                onDisconnect: { _ in },
                onStageChange: { stage in
                    switch stage {
                    case .attemptEvent(let ev):
                        observedAttempts.withLock { $0.append(ev) }
                    case .failed(let msg):
                        failedStages.withLock { $0.append(msg) }
                    default:
                        break
                    }
                }
            )
            XCTFail("expected verdict-drop peer to fail connect")
        } catch {
            // Expected failure
        }
        await transport.disconnect()

        let events = observedAttempts.withLock { $0 }
        let startedCount = events.filter { if case .started = $0.phase { return true }; return false }.count
        let selectedCount = events.filter { if case .selected = $0.phase { return true }; return false }.count
        XCTAssertLessThanOrEqual(startedCount, 1, "verdict failure must never re-emit .started")
        XCTAssertEqual(selectedCount, 0, "verdict failure must never emit .selected")
        XCTAssertLessThanOrEqual(failedStages.withLock({ $0 }).count, 1, "connect() must not double-emit .failed state")

        // 2. Durable recordRefusalsExhausted persists stop = .refusalsExhausted to Keychain store
        //    even after unlock from a locked store (never in-memory-only latch).
        let exhaustStore = LockedRefusalStore()
        exhaustStore.setLocked(true)
        let ledger = HandshakeRefusalLedgerRegistry.ledger(for: pairing.refusalCredential, store: exhaustStore)
        await ledger.recordRefusalsExhausted()
        XCTAssertNil(exhaustStore.record(for: pairing.refusalCredential))
        exhaustStore.setLocked(false)
        let persistedStop = await ledger.stop()
        XCTAssertEqual(persistedStop, .refusalsExhausted)
        XCTAssertEqual(exhaustStore.record(for: pairing.refusalCredential)?.stop, .refusalsExhausted)
        XCTAssertEqual(exhaustStore.record(for: pairing.refusalCredential)?.refusals, HandshakeRefusalPolicy.refusalLimit)
        HandshakeRefusalLedgerRegistry.resetForTesting(store: exhaustStore)
    }

    /// A pairing saved in the older format, read from the keychain by the store the app
    /// composes (keyed slot present, nothing in it), connects through the app's own routing.
    @MainActor
    func testAnOlderStoredPairingLoadsAndConnectsThroughTheAppTransport() async throws {
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let peer = try LocalSPL1MuxPeer(p12Data: primaryP12)
        defer { peer.stop() }
        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: peer.port)

        // The older bytes, written out by hand so a change to the encoder cannot hide one here.
        let stored = try JSONSerialization.data(withJSONObject: [
            "instanceID": pairing.instanceID,
            "homeLabel": pairing.homeLabel,
            "relayEndpoint": pairing.relayEndpoint,
            "fingerprint": pairing.fingerprint,
            "clientCertPEM": pairing.clientCertPEM,
            "clientKeyPEM": pairing.clientKeyPEM,
            "caChainPEM": pairing.caChainPEM,
            "relayEnrollment": ["unavailable": [String: String]()],
            "localEndpoints": [["ip": "127.0.0.1", "port": Int(peer.port), "scope": "lan"]],
            "pairedAt": "2026-01-01T00:00:00Z",
        ] as [String: Any])
        let policy = KeychainPolicy(
            service: "app.solstone.swift.test.\(UUID().uuidString)",
            account: "pairing",
            accessGroup: nil,
            useDataProtectionKeychain: false,
            accessibility: .afterFirstUnlock
        )
        let keychain = SPLKeychainStore(policy: policy)
        defer { try? keychain.delete() }
        XCTAssertEqual(SecItemAdd(policy.addAttributes(data: stored) as CFDictionary, nil), errSecSuccess)

        let store = PairingCredentialStore(
            store: keychain,
            confirmationStore: .memory(),
            migrationStore: .memory(),
            keyedSlot: KeyedPairingSlot(items: Phase2SlotItems())
        )
        let loaded = try XCTUnwrap(try store.load())
        XCTAssertFalse(loaded.isKeyed)
        XCTAssertEqual(loaded.instanceID, pairing.instanceID)

        let transport = CFTunnelTransport.makeTransport(store: store)
        let port = try await transport.connect(
            candidates: TransportEndpoint.candidates(for: loaded),
            onDisconnect: { _ in },
            onStageChange: { _ in }
        )
        // `connect` returns only once the peer has taken the client certificate and answered a ping.
        XCTAssertEqual(peer.acceptedCarriers, 1)
        XCTAssertEqual(transport.connectionMode, .plDirect)
        let isServed = await LoopbackPort.isServedByThisApp(port)
        XCTAssertTrue(isServed)
        await transport.disconnect()
    }

    func testLiveRustPostPongCarrierDropNeverStrandsSessionInConnected() async throws {
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let peer = try LocalSPL1MuxPeer(
            p12Data: primaryP12,
            behavior: LocalSPL1MuxPeer.Behavior(dropImmediatelyAfterFirstPong: true)
        )
        defer { peer.stop() }

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: peer.port)
        let store = LockedRefusalStore()
        // Run several iterations to cover both orderings (drop before drainEvents AND after drainEvents).
        for iteration in 0..<5 {
            let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)
            let sawFailed = OSAllocatedUnfairLock(initialState: false)
            let stateTask = Task {
                for await st in session.stateUpdates {
                    if case .failed = st {
                        sawFailed.withLock { $0 = true }
                        break
                    }
                }
            }

            do {
                _ = try await session.connect(endpoints: [.lan(host: "127.0.0.1", port: Int(peer.port), scope: "")])
            } catch {
                // Dropping before connect() returns throws directly after emitting .failed.
            }

            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                if sawFailed.withLock({ $0 }) { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(
                sawFailed.withLock { $0 },
                "iteration \(iteration): post-PONG carrier drop must always emit .failed and never strand in .connected"
            )
            stateTask.cancel()
            await session.disconnect()
        }
    }

    func testClosedPortRelayAndDirectErrorMapToUnreachableNeverCountedRefusal() async throws {
        // Reserve and immediately close an ephemeral TCP port so connect_tcp receives ECONNREFUSED
        // (v0.21.0 TransportError::Io -> code="io", failure="unreachable").
        let probeFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(probeFD, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr.sin_port = 0
        XCTAssertEqual(withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(probeFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }, 0)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(probeFD, $0, &len)
            }
        }
        let closedPort = Int(UInt16(bigEndian: bound.sin_port))
        Darwin.close(probeFD)

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: UInt16(closedPort))
        let store = LockedRefusalStore()
        let relaySession = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)
        do {
            _ = try await relaySession.connect(endpoints: [
                .relay(
                    endpoint: URL(string: "https://127.0.0.1:\(closedPort)")!,
                    instanceID: pairing.instanceID,
                    deviceToken: "eyJ_unused"
                ),
            ])
            XCTFail("expected closed relay port to fail with .unreachable")
        } catch let error as SessionError {
            XCTAssertEqual(error, .unreachable, "v0.21.0 closed TCP relay dial (code=io) must map to .unreachable")
        }
        await relaySession.disconnect()

        let directSession = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)
        do {
            _ = try await directSession.connect(endpoints: [
                .lan(host: "127.0.0.1", port: closedPort, scope: ""),
            ])
            XCTFail("expected closed direct port to fail with .unreachable")
        } catch let error as SessionError {
            XCTAssertEqual(error, .unreachable, "closed direct TCP dial must map to .unreachable")
        }
        XCTAssertNil(store.record(for: pairing.refusalCredential), "unreachable must never count as a refusal")
        await directSession.disconnect()
    }

    func testCFTunnelTransportDisconnectDuringBlackholeConnectUnblocksFast() async throws {
        // Bind a blackhole TCP listener that accepts and never speaks TLS.
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        var yes: Int32 = 1
        _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr.sin_port = 0
        XCTAssertEqual(withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0)
        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &addrLen)
            }
        }
        let blackholePort = Int(UInt16(bigEndian: boundAddr.sin_port))
        let acceptedFDs = OSAllocatedUnfairLock(initialState: [Int32]())
        let acceptThread = Thread {
            while true {
                let cfd = Darwin.accept(listenFD, nil, nil)
                if cfd < 0 { break }
                acceptedFDs.withLock { $0.append(cfd) }
            }
        }
        acceptThread.start()
        defer {
            Darwin.close(listenFD)
            for cfd in acceptedFDs.withLock({ $0 }) {
                Darwin.close(cfd)
            }
        }

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: UInt16(blackholePort))
        let store = LockedRefusalStore()
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)
        let transport = await MainActor.run {
            CFTunnelTransport(loadPairing: { pairing }, makeSession: { _ in session })
        }

        // Start CFTunnelTransport.connect() (which runs session.connect() inside unstructured startupTask),
        // then call transport.disconnect() as TunnelManager redrive/cancel does and assert < 1 s unblock!
        let connectTask = Task { @MainActor in
            try await transport.connect(
                candidates: [.lan(host: "127.0.0.1", port: blackholePort, scope: "")],
                onDisconnect: { _ in },
                onStageChange: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(120))
        let disconnectStart = ContinuousClock.now
        await transport.disconnect()
        do {
            _ = try await connectTask.value
            XCTFail("expected in-flight CFTunnelTransport.connect to abort on disconnect()")
        } catch {
            // Expected abort error (CancellationError or transport teardown).
        }
        let elapsed = disconnectStart.duration(to: .now)
        XCTAssertLessThan(elapsed, .seconds(1), "transport.disconnect() during blackhole connect must unblock < 1 s")
    }

    /// A loopback TCP port, bound to port 0 by the system. With `listens` false the socket is closed
    /// again, so a dial to the port is refused at once.
    private static func reserveLoopbackPort(listens: Bool) throws -> (fd: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr.sin_port = 0
        XCTAssertEqual(withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }, 0)
        if listens {
            XCTAssertEqual(Darwin.listen(fd, 4), 0)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        if !listens {
            Darwin.close(fd)
        }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }

    @MainActor
    private static func makeLiveManager(pairing: StoredPairing, connectDeadline: Duration) -> TunnelManager {
        let store = LockedRefusalStore()
        return TunnelManager(
            transport: CFTunnelTransport(
                loadPairing: { pairing },
                makeSession: { TunnelSession(pairing: $0, clientInfo: SPLRuntime.clientInfo, refusalStore: store) }
            ),
            endpointCache: EndpointCache(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                    .appendingPathComponent("endpoints.json")
            ),
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {},
            connectDeadline: connectDeadline
        )
    }

    // A dial both routes refuse at once. The report is built as soon as the transport throws, so
    // this fails if the routes' outcomes are still on their way then. Repeated, because arriving
    // late is a race.
    @MainActor
    func testLiveFastFailureReportNamesEveryRouteItDialed() async throws {
        let (_, closedPort) = try Self.reserveLoopbackPort(listens: false)
        let (base, _, _, _) = try Self.makeLiveTestPairing(port: closedPort)
        let pairing = StoredPairing(
            instanceID: base.instanceID,
            homeLabel: base.homeLabel,
            relayEndpoint: "https://127.0.0.1:\(closedPort)",
            fingerprint: base.fingerprint,
            clientCertPEM: base.clientCertPEM,
            clientKeyPEM: base.clientKeyPEM,
            caChainPEM: base.caChainPEM,
            relayEnrollment: .enrolled(
                deviceToken: Self.makeV2JWT(
                    instanceID: base.instanceID, iat: 1_767_225_600, exp: 2_082_758_400, jti: "fast-failure"
                ),
                expiresAt: nil
            ),
            localEndpoints: base.localEndpoints,
            pairedAt: base.pairedAt
        )

        for iteration in 0..<20 {
            let manager = Self.makeLiveManager(pairing: pairing, connectDeadline: .seconds(20))
            await manager.connect()
            manager.cancelReconnect()

            let report = try XCTUnwrap(manager.lastFailedAttempt, "iteration \(iteration)")
            XCTAssertEqual(report.outcome.kind, .failed, "iteration \(iteration)")
            XCTAssertEqual(report.dialedCount, 2, "iteration \(iteration)")
            XCTAssertEqual(report.reportedCount, 2, "iteration \(iteration)")
            XCTAssertEqual(report.candidates.map(\.route), [.directPinned, .relay], "iteration \(iteration)")
            for candidate in report.candidates {
                guard case .failed = candidate.phase else {
                    XCTFail("iteration \(iteration): route \(candidate.ordinal) ended in \(candidate.phase)")
                    continue
                }
            }
            await manager.disconnect(reason: .backgroundDrain)
        }
    }

    // A journal address that accepts the connection and never answers: no route reports, and the
    // watchdog is what ends the attempt.
    @MainActor
    func testLiveDeadlineReportHasTheElapsedTimeAndNoRouteHeard() async throws {
        let (listenFD, port) = try Self.reserveLoopbackPort(listens: true)
        defer { Darwin.close(listenFD) }
        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: port)
        let manager = Self.makeLiveManager(pairing: pairing, connectDeadline: .seconds(3))

        await manager.connect()
        manager.cancelReconnect()

        let report = try XCTUnwrap(manager.lastAttempt)
        XCTAssertEqual(report.outcome, .deadline)
        XCTAssertEqual(manager.lastFailedAttempt, report)
        let elapsed = report.endedAt.timeIntervalSince(report.startedAt)
        XCTAssertGreaterThanOrEqual(elapsed, 3)
        XCTAssertLessThan(elapsed, 10)
        XCTAssertEqual(report.dialedCount, 1)
        XCTAssertEqual(report.reportedCount, 0)
        XCTAssertEqual(report.candidates, [])
        await manager.disconnect(reason: .backgroundDrain)
    }

    func testLiveRustPreDestroyEventDrainDeliversUnknownJournalSighting() async throws {
        let (_, _, wrongP12, expectedWrongJID) = try Self.makeLiveTestPairing(port: 1)
        let wrongPeer = try LocalSPL1MuxPeer(p12Data: wrongP12)
        defer { wrongPeer.stop() }

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: wrongPeer.port)
        let store = LockedRefusalStore()
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)
        let receivedSightings = OSAllocatedUnfairLock(initialState: [UnknownJournalSighting]())
        let readerTask = Task {
            for await sighting in session.unknownJournalSightings {
                receivedSightings.withLock { $0.append(sighting) }
            }
        }

        do {
            _ = try await session.connect(endpoints: [.lan(host: "127.0.0.1", port: Int(wrongPeer.port), scope: "")])
            XCTFail("expected unknownJournal from wrong CA peer")
        } catch let error as SessionError {
            XCTAssertEqual(error, .unknownJournal)
        }
        await session.disconnect()
        await readerTask.value

        let sightings = receivedSightings.withLock { $0 }
        XCTAssertEqual(sightings.count, 1)
        XCTAssertEqual(sightings.first?.claimedJournalID, expectedWrongJID)
        XCTAssertEqual(store.record(for: pairing.refusalCredential), nil, "unknownJournal must never count as a refusal")
    }

    func testLiveRustHeadlessControlRequestFramingAndFastCancellation() async throws {
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let peer = try LocalSPL1MuxPeer(p12Data: primaryP12)
        defer { peer.stop() }

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: peer.port)
        let store = LockedRefusalStore()
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)
        _ = try await session.connect(endpoints: [.lan(host: "127.0.0.1", port: Int(peer.port), scope: "")])

        // Valid 201 response (0 loopback listeners opened)
        let ok = try await session.sendControlRequest(
            method: "POST",
            path: "/control-ok",
            headers: [ControlHTTPHeader(name: "Content-Type", value: "application/json")],
            body: Data("{}".utf8),
            maxResponseBytes: 1_048_576,
            shouldContinue: { true }
        )
        XCTAssertEqual(ok.status, 201)
        XCTAssertEqual(ok.body, Data(#"{"ok":true}"#.utf8))

        // Rejects Transfer-Encoding: chunked, missing Content-Length, and length mismatch as .invalidHTTP
        for path in ["/control-chunked", "/control-no-len", "/control-mismatch"] {
            do {
                _ = try await session.sendControlRequest(
                    method: "POST",
                    path: path,
                    headers: [],
                    body: Data("{}".utf8),
                    maxResponseBytes: 1_048_576,
                    shouldContinue: { true }
                )
                XCTFail("expected invalidHTTP for \(path)")
            } catch let error as ControlRequestError {
                XCTAssertEqual(error, .invalidHTTP, "failed on \(path)")
            }
        }

        // Rejects > 1 MiB as .responseTooLarge
        do {
            _ = try await session.sendControlRequest(
                method: "POST",
                path: "/control-oversize",
                headers: [],
                body: Data("{}".utf8),
                maxResponseBytes: 1_048_576,
                shouldContinue: { true }
            )
            XCTFail("expected responseTooLarge")
        } catch let error as ControlRequestError {
            XCTAssertEqual(error, .responseTooLarge)
        }

        // Fast cancellation (< 1 s) while blocked in spl_stream_read
        let start = ContinuousClock.now
        let hung = Task {
            try await session.sendControlRequest(
                method: "POST",
                path: "/control-hang",
                headers: [],
                body: Data("{}".utf8),
                maxResponseBytes: 1_048_576,
                shouldContinue: { true }
            )
        }
        try await Task.sleep(for: .milliseconds(80))
        hung.cancel()
        do {
            _ = try await hung.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        let elapsed = start.duration(to: .now)
        XCTAssertLessThan(elapsed, .seconds(1), "control request cancellation must unblock < 1s")

        await session.disconnect()
    }

    func testLiveRustR2ShutdownUnderStalledStreamCompletesPromptly() async throws {
        let (_, primaryP12, _, _) = try Self.makeLiveTestPairing(port: 1)
        let peer = try LocalSPL1MuxPeer(p12Data: primaryP12)
        defer { peer.stop() }

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: peer.port)
        let store = LockedRefusalStore()
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)
        _ = try await session.connect(endpoints: [.lan(host: "127.0.0.1", port: Int(peer.port), scope: "")])
        let cap = LoopbackCapability.process
        let binding = try await session.startLoopbackBridge(preferredPort: 0, capability: cap)

        // Open a raw TCP request to /r2-stall so the peer holds the stream open indefinitely.
        let stallDone = OSAllocatedUnfairLock(initialState: false)
        let stallTask = Task.detached {
            _ = try? rawLoopbackExchange(
                port: binding.port,
                request: Data("GET /r2-stall HTTP/1.1\r\nHost: 127.0.0.1:\(binding.port)\r\nCookie: \(cap.cookieHeaderValue)\r\nConnection: close\r\n\r\n".utf8)
            )
            stallDone.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(peer.acceptedCarriers, 1)

        // R2: disconnect() must complete promptly without hanging on the stalled stream.
        let disconnectStart = ContinuousClock.now
        await session.disconnect()
        let disconnectElapsed = disconnectStart.duration(to: .now)
        XCTAssertLessThan(disconnectElapsed, .seconds(2), "R2 shutdown under stalled stream must complete promptly")
        _ = await stallTask.value
        XCTAssertTrue(stallDone.withLock { $0 })
    }

    func testLiveRustMigrationControlCancelDuringConnectUnblocksFast() async throws {
        // Bind a plain TCP listener that accepts connections and never speaks TLS (simulates hung connect).
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        var yes: Int32 = 1
        _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0)
        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &addrLen)
            }
        }
        let blackholePort = UInt16(bigEndian: boundAddr.sin_port)
        let acceptedFDs = OSAllocatedUnfairLock(initialState: [Int32]())
        let acceptThread = Thread {
            while true {
                let cfd = Darwin.accept(listenFD, nil, nil)
                if cfd < 0 { break }
                acceptedFDs.withLock { $0.append(cfd) }
            }
        }
        acceptThread.start()
        defer {
            Darwin.close(listenFD)
            for cfd in acceptedFDs.withLock({ $0 }) {
                Darwin.close(cfd)
            }
        }

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: blackholePort)
        let store = LockedRefusalStore()
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: store)
        let afterResponseCalled = OSAllocatedUnfairLock(initialState: false)

        let exchange = await MainActor.run {
            SPLMigrationControlExchange(makeSession: { _ in session })
        }

        let start = ContinuousClock.now
        let task = Task { @MainActor in
            try await exchange.postRekey(
                pairing: pairing,
                candidates: [.lan(host: "127.0.0.1", port: Int(blackholePort), scope: "")],
                body: Data("{}".utf8),
                shouldContinue: { true },
                afterResponse: { _ in
                    afterResponseCalled.withLock { $0 = true }
                }
            )
        }
        try await Task.sleep(for: .milliseconds(120))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation during connect")
        } catch is CancellationError {}
        let elapsed = start.duration(to: .now)
        XCTAssertLessThan(elapsed, .seconds(1), "SPLMigrationControlExchange cancel during connect must unblock < 1s")
        XCTAssertFalse(afterResponseCalled.withLock { $0 }, "afterResponse must never run after cancellation")
    }

    // MARK: - FFIBridge Empty-Poll Fast Path & Live-Wire Contract

    private struct PoisonDecodable: Decodable {
        init(from decoder: Decoder) throws {
            XCTFail("JSONDecoder should have been bypassed for exact empty payload")
            throw NSError(domain: "PoisonDecodable", code: 1)
        }
    }

    private struct DecodedEventsPayload: Decodable, Equatable {
        let events: [String]
    }

    func testFFIBridgeDecodeBufferSkippingExactMatrixAndSingleFree() throws {
        let emptyLiteral = TunnelSession.emptyPollEventsPayload

        func run<T: Decodable>(
            _ bytes: [UInt8]?,
            lengthOverride: Int? = nil,
            as type: T.Type
        ) -> (result: Result<T?, Error>, freeCount: Int) {
            var freeCount = 0
            let result: Result<T?, Error>
            if var storage = bytes {
                let len = lengthOverride ?? storage.count
                result = storage.withUnsafeMutableBufferPointer { buf in
                    Result {
                        try FFIBridge.decodeBufferSkippingExact(
                            pointer: buf.baseAddress,
                            length: len,
                            emptyPayload: emptyLiteral,
                            free: { freeCount += 1 }
                        )
                    }
                }
            } else {
                result = Result {
                    try FFIBridge.decodeBufferSkippingExact(
                        pointer: nil,
                        length: lengthOverride ?? 0,
                        emptyPayload: emptyLiteral,
                        free: { freeCount += 1 }
                    )
                }
            }
            return (result, freeCount)
        }

        // (a) Exact 33-byte empty-events payload skips JSONDecoder (PoisonDecodable never called)
        let exactBytes = Array(#"{"ok":true,"value":{"events":[]}}"#.utf8)
        XCTAssertEqual(exactBytes.count, 33)
        let exact = run(exactBytes, as: PoisonDecodable.self)
        XCTAssertEqual(exact.freeCount, 1)
        XCTAssertNil(try exact.result.get())

        // (b) Spaced equivalent JSON falls through to JSONDecoder and decodes normally
        let spaced = run(Array(#"{"ok": true, "value": {"events": []}}"#.utf8), as: DecodedEventsPayload.self)
        XCTAssertEqual(spaced.freeCount, 1)
        XCTAssertEqual(try spaced.result.get(), DecodedEventsPayload(events: []))

        // (c) Non-empty events envelope decodes normally
        let nonEmpty = run(Array(#"{"ok":true,"value":{"events":["ping"]}}"#.utf8), as: DecodedEventsPayload.self)
        XCTAssertEqual(nonEmpty.freeCount, 1)
        XCTAssertEqual(try nonEmpty.result.get(), DecodedEventsPayload(events: ["ping"]))

        // (d) Same-length (33-byte) non-matching payload invokes JSONDecoder and fails on malformed/wrong shape
        let sameLen = Array(#"{"ok":true,"value":{"eventz":[]}}"#.utf8)
        XCTAssertEqual(sameLen.count, exactBytes.count)
        let sameLenRes = run(sameLen, as: DecodedEventsPayload.self)
        XCTAssertEqual(sameLenRes.freeCount, 1)
        XCTAssertThrowsError(try sameLenRes.result.get()) { err in
            XCTAssertEqual((err as? SPLFFIError)?.code, "decode_response")
        }

        // (e) Error envelope throws matching SPLFFIError and frees once
        let errEnv = run(Array(#"{"ok":false,"error":{"code":"session_closed","message":"gone"}}"#.utf8), as: DecodedEventsPayload.self)
        XCTAssertEqual(errEnv.freeCount, 1)
        XCTAssertThrowsError(try errEnv.result.get()) { err in
            XCTAssertEqual((err as? SPLFFIError)?.code, "session_closed")
        }

        // (f) Malformed JSON throws decode_response and frees once
        let malformed = run(Array("{not json".utf8), as: DecodedEventsPayload.self)
        XCTAssertEqual(malformed.freeCount, 1)
        XCTAssertThrowsError(try malformed.result.get()) { err in
            XCTAssertEqual((err as? SPLFFIError)?.code, "decode_response")
        }

        // (g) {ptr: nil, len: 0} throws empty_response and frees once
        let nilZero = run(nil, lengthOverride: 0, as: DecodedEventsPayload.self)
        XCTAssertEqual(nilZero.freeCount, 1)
        XCTAssertThrowsError(try nilZero.result.get()) { err in
            XCTAssertEqual((err as? SPLFFIError)?.code, "empty_response")
        }

        // (h) {ptr: nonNull, len: 0} throws empty_response and frees once
        let nonNullZero = run([0x7b], lengthOverride: 0, as: DecodedEventsPayload.self)
        XCTAssertEqual(nonNullZero.freeCount, 1)
        XCTAssertThrowsError(try nonNullZero.result.get()) { err in
            XCTAssertEqual((err as? SPLFFIError)?.code, "empty_response")
        }

        // (i) {ptr: nil, len: 33} skips memcmp, throws empty_response, and frees once
        let nilExactLen = run(nil, lengthOverride: 33, as: PoisonDecodable.self)
        XCTAssertEqual(nilExactLen.freeCount, 1)
        XCTAssertThrowsError(try nilExactLen.result.get()) { err in
            XCTAssertEqual((err as? SPLFFIError)?.code, "empty_response")
        }
    }

    func testLiveRustSessionPollEmptyEventsMatchesFastPathLiteral() async throws {
        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: 1)
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: LockedRefusalStore())
        let polled = try await session.pollIdleRustSessionSkippingEmptyForTesting(as: PoisonDecodable.self)
        XCTAssertNil(polled, "Live spl_session_poll_events idle wire payload must match TunnelSession.emptyPollEventsPayload")
    }

    func testLiveRustSessionWaitEventsShutdownWakeupAndMultiBatchDrainPredicate() async throws {
        XCTAssertTrue(TunnelSession.shouldContinueWaitPump(eventCount: 256, closed: true, sawTerminalDrop: false))
        XCTAssertTrue(TunnelSession.shouldContinueWaitPump(eventCount: 1, closed: true, sawTerminalDrop: false))
        XCTAssertFalse(TunnelSession.shouldContinueWaitPump(eventCount: 0, closed: true, sawTerminalDrop: false))
        XCTAssertTrue(TunnelSession.shouldContinueWaitPump(eventCount: 0, closed: false, sawTerminalDrop: false))
        XCTAssertFalse(TunnelSession.shouldContinueWaitPump(eventCount: 256, closed: false, sawTerminalDrop: true))

        let (pairing, _, _, _) = try Self.makeLiveTestPairing(port: 1)
        let session = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: LockedRefusalStore())
        let result = try await session.waitEventsShutdownWakeupForTesting()
        XCTAssertFalse(result.timedOutClosed, "short timeout on idle session must report closed == false")
        XCTAssertTrue(result.wakeupClosed, "UInt64.max wait_events must wake with closed == true on shutdown")
        XCTAssertTrue(result.postShutdownClosed, "post-shutdown wait_events before destroy must report closed == true")
        XCTAssertLessThan(result.elapsed, .seconds(1), "blocking wait_events(UInt64.max) must wake promptly on disconnect")
        XCTAssertFalse(result.sawFailed, "clean disconnect must not emit a duplicate .failed state")
        XCTAssertTrue(result.postDestroyNotFound, "post-destroy wait_events must return not_found")

        let pumpSession = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: LockedRefusalStore())
        let drained = await pumpSession.drainSyntheticWaitBatchesForTesting(batchCounts: [
            (256, true),
            (50, true),
            (0, true),
            (10, true),
        ])
        XCTAssertEqual(drained.resetsDelivered, 306, "pump must drain >256 events across closed && !events.isEmpty")
        XCTAssertEqual(drained.batchesRead, 3, "pump must stop on the first empty closed batch")

        let raceSession = TunnelSession(pairing: pairing, clientInfo: SPLRuntime.clientInfo, refusalStore: LockedRefusalStore())
        let lateDrops = await raceSession.disconnectRacingStateDropForTesting()
        XCTAssertEqual(lateDrops, 0, "disconnect() during classifyAndRecordStateDrop must suppress .failed")

        // CertChain.encodePEM round-trip with 64-char base64 lines and trailing newline.
        let caBlocks = try CertChain.pemBlocks(from: CertlessTrustFixtures.caPEM, label: "CERTIFICATE")
        let der = Data(try XCTUnwrap(caBlocks.first))
        let encoded = CertChain.encodePEM(label: "CERTIFICATE", der: der)
        XCTAssertTrue(encoded.hasPrefix("-----BEGIN CERTIFICATE-----\n"))
        XCTAssertTrue(encoded.hasSuffix("\n-----END CERTIFICATE-----\n"))
        for line in encoded.split(separator: "\n") where !line.hasPrefix("-----") {
            XCTAssertLessThanOrEqual(line.count, 64)
        }
        let decoded = try CertChain.pemBlocks(from: encoded, label: "CERTIFICATE")
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(Data(decoded[0]), der)
    }

    func testCertChainASCIIWhitespacePEMParityAndRejections() throws {
        // Multi-cert chain with CRLF, tabs, spaces, and LF matches SecCertificate & journalID.
        let caCRLF = CertlessTrustFixtures.caPEM.replacingOccurrences(of: "\n", with: "\r\n")
        let leafWithSpaces = CertlessTrustFixtures.leafPEM.replacingOccurrences(of: "\n", with: " \t\n")
        let multiPEM = caCRLF + "\r\n" + leafWithSpaces

        let splitBlocks = try CertChain.splitPEMCertificates(multiPEM)
        XCTAssertEqual(splitBlocks.count, 2)
        let certs = try CertChain.certificates(fromPEM: multiPEM)
        XCTAssertEqual(certs.count, 2)
        XCTAssertEqual(
            try CertChain.journalID(ofCAChainPEM: caCRLF),
            try CertChain.journalID(ofCAChainPEM: CertlessTrustFixtures.caPEM)
        )

        // Empty PEM body throws invalidPEM in splitPEMCertificates.
        let emptyBody = "-----BEGIN CERTIFICATE-----\n   \t\r\n-----END CERTIFICATE-----\n"
        XCTAssertThrowsError(try CertChain.splitPEMCertificates(emptyBody)) { err in
            XCTAssertEqual(err as? CertChainError, .invalidPEM)
        }

        // Non-ASCII whitespace (\u{00A0}, \u{2003}), ASCII \v / \f, and invalid base64 throw invalidPEM.
        for badChar in ["\u{00A0}", "\u{2003}", "\u{000B}", "\u{000C}", "!"] {
            let corrupted = CertlessTrustFixtures.caPEM.replacingOccurrences(
                of: "-----BEGIN CERTIFICATE-----\n",
                with: "-----BEGIN CERTIFICATE-----\n\(badChar)"
            )
            XCTAssertThrowsError(try CertChain.splitPEMCertificates(corrupted), "splitPEMCertificates must reject \(badChar.debugDescription)") { err in
                XCTAssertEqual(err as? CertChainError, .invalidPEM)
            }
            XCTAssertThrowsError(try CertChain.pemBlocks(from: corrupted, label: "CERTIFICATE"), "pemBlocks must reject \(badChar.debugDescription)") { err in
                XCTAssertEqual(err as? CertChainError, .invalidPEM)
            }
        }
    }

    // MARK: Test Helpers

    private static func crockfordEncode(_ bytes: [UInt8]) -> String {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var accumulator: UInt64 = 0
        var bitCount = 0
        var output = ""
        for byte in bytes {
            accumulator = (accumulator << 8) | UInt64(byte)
            bitCount += 8
            while bitCount >= 5 {
                bitCount -= 5
                output.append(alphabet[Int((accumulator >> UInt64(bitCount)) & 0x1f)])
                accumulator &= (1 << UInt64(bitCount)) - 1
            }
        }
        if bitCount > 0 {
            output.append(alphabet[Int((accumulator << UInt64(5 - bitCount)) & 0x1f)])
        }
        return output
    }

    private static func makeV2JWT(instanceID: String, iat: Int, exp: Int, jti: String) -> String {
        let payload: [String: Any] = [
            "iss": "solstone-journal",
            "sub": "instance:\(instanceID)",
            "aud": "spl-relay",
            "scope": "session.dial",
            "ver": 2,
            "instance_id": instanceID,
            "iat": iat,
            "exp": exp,
            "jti": jti,
        ]
        return "e30.\(base64URL(payload)).sig"
    }

    private static func makeLegacyV1JWT(instanceID: String, iat: Int, exp: Int, jti: String) -> String {
        let payload: [String: Any] = [
            "iss": "solstone-relay",
            "sub": "device:dev-1",
            "aud": "spl-relay",
            "scope": "session.dial",
            "instance_id": instanceID,
            "device_fp": "sha256:" + String(repeating: "b", count: 64),
            "iat": iat,
            "exp": exp,
            "jti": jti,
        ]
        return "e30.\(base64URL(payload)).sig"
    }

    private static func base64URL(_ obj: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func testKeyedConnectionOpenForwardsCancelAndDisposeReleasesReservation() async throws {
        let spy = KeyedCustodySpy()
        defer { spy.cancel() }
        let opening = Task { try await KeyedConnection.open(spy) }
        XCTAssertTrue(spy.waitUntilEntered())
        opening.cancel()
        do {
            _ = try await opening.value
            XCTFail("expected cancelled open to fail")
        } catch SessionError.notConnected {
        } catch is CancellationError {
        }
        XCTAssertTrue(spy.wasCancelled)
        XCTAssertEqual(try KeyedConnection.withMoveReservation { 42 }, 42)

        try KeyedConnection.reserve()
        XCTAssertThrowsError(try KeyedConnection.withMoveReservation { 1 })
        XCTAssertFalse(KeyedConnection.dispose(0))
        XCTAssertEqual(try KeyedConnection.withMoveReservation { 1 }, 1)
    }

    /// A session whose link has ended is still there while its port is kept. The next one doesn't
    /// have to wait for it, and isn't disturbed when the old one goes.
    func testAKeptSessionLetsTheNextOneConnect() throws {
        try KeyedConnection.reserve()
        KeyedConnection.releaseReservation(before: 900_101)
        XCTAssertFalse(KeyedConnection.isReservedForTesting)
        try KeyedConnection.reserve()
        // Asked again, and then disposed of.
        KeyedConnection.releaseReservation(before: 900_101)
        XCTAssertTrue(KeyedConnection.isReservedForTesting)
        _ = KeyedConnection.dispose(900_101)
        XCTAssertTrue(KeyedConnection.isReservedForTesting, "the old session freed the new one's place")
        _ = KeyedConnection.dispose(900_102)
        XCTAssertFalse(KeyedConnection.isReservedForTesting)
    }

    // MARK: - Local Network Prompt Wait & Retry

    func testLocalNetworkProbeMachineFreshAllowDenyRaceAndCeiling() {
        // Fresh active -> localNetworkDenied -> ignores stale initialProbe -> pathSatisfied -> grantedAfterWait
        var allow = LocalNetworkProbeMachine(hasPrompted: false)
        _ = allow.attachLifecycle(initiallyInactive: false)
        let s0 = allow.start()
        XCTAssertEqual(s0.armTimer?.kind, .initialProbe)
        let initialGen = s0.armTimer!.generation

        let s1 = allow.apply(.localNetworkDenied)
        XCTAssertTrue(s1.cancelTimer)
        XCTAssertEqual(s1.armTimer?.kind, .promptCeiling)
        XCTAssertNil(s1.settle)
        let ceilingGen = s1.armTimer!.generation

        // Stale timer and repeated localNetworkDenied are ignored without resetting ceiling.
        XCTAssertEqual(allow.apply(.timerFired(initialGen)), .init())
        XCTAssertEqual(allow.apply(.localNetworkDenied), .init())
        // Unpaired didBecomeActive while active does not cancel promptCeiling.
        XCTAssertEqual(allow.apply(.didBecomeActive), .init())
        XCTAssertEqual(allow.activeTimer?.generation, ceilingGen)

        let s2 = allow.apply(.pathSatisfied)
        XCTAssertTrue(s2.cancelTimer)
        XCTAssertEqual(s2.settle, .init(outcome: .grantedAfterWait, markPrompted: true))

        // Fresh active -> localNetworkDenied -> willResignActive -> didBecomeActive -> postActiveSettle -> denied
        var deny = LocalNetworkProbeMachine(hasPrompted: false)
        _ = deny.attachLifecycle(initiallyInactive: false)
        _ = deny.start()
        let d1 = deny.apply(.localNetworkDenied)
        XCTAssertEqual(d1.armTimer?.kind, .promptCeiling)
        let d2 = deny.apply(.willResignActive)
        XCTAssertTrue(d2.cancelTimer)
        XCTAssertEqual(d2.armTimer?.kind, .inactiveCeiling)
        // Repeated willResignActive while already inactive does not re-arm.
        XCTAssertEqual(deny.apply(.willResignActive), .init())
        let d3 = deny.apply(.didBecomeActive)
        XCTAssertTrue(d3.cancelTimer)
        XCTAssertEqual(d3.armTimer?.kind, .postActiveSettle)
        XCTAssertNil(d3.settle)
        let d4 = deny.apply(.timerFired(d3.armTimer!.generation))
        XCTAssertEqual(d4.settle, .init(outcome: .denied, markPrompted: true))

        // Dismissal race: pathSatisfied arrives inside postActiveSettle -> grantedAfterWait
        var race = LocalNetworkProbeMachine(hasPrompted: false)
        _ = race.attachLifecycle(initiallyInactive: false)
        _ = race.start()
        _ = race.apply(.localNetworkDenied)
        _ = race.apply(.willResignActive)
        let r3 = race.apply(.didBecomeActive)
        XCTAssertEqual(r3.armTimer?.kind, .postActiveSettle)
        let r4 = race.apply(.pathSatisfied)
        XCTAssertTrue(r4.cancelTimer)
        XCTAssertEqual(r4.settle, .init(outcome: .grantedAfterWait, markPrompted: true))

        // Fresh ceiling expires -> denied and marks prompted
        var ceiling = LocalNetworkProbeMachine(hasPrompted: false)
        _ = ceiling.attachLifecycle(initiallyInactive: false)
        _ = ceiling.start()
        let c1 = ceiling.apply(.localNetworkDenied)
        let c2 = ceiling.apply(.timerFired(c1.armTimer!.generation))
        XCTAssertEqual(c2.settle, .init(outcome: .denied, markPrompted: true))
    }

    func testLocalNetworkProbeMachinePromptedInactiveAndColdLaunch() {
        // Already prompted, active -> deactivationGrace (not promptCeiling) -> denied
        var prompted = LocalNetworkProbeMachine(hasPrompted: true)
        _ = prompted.attachLifecycle(initiallyInactive: false)
        _ = prompted.start()
        let p1 = prompted.apply(.localNetworkDenied)
        XCTAssertEqual(p1.armTimer?.kind, .deactivationGrace)
        let p2 = prompted.apply(.timerFired(p1.armTimer!.generation))
        XCTAssertEqual(p2.settle, .init(outcome: .denied, markPrompted: true))

        // Already prompted, willResignActive arrives inside deactivationGrace (iOS/iPadOS 26)
        var promptedInactive = LocalNetworkProbeMachine(hasPrompted: true)
        _ = promptedInactive.attachLifecycle(initiallyInactive: false)
        _ = promptedInactive.start()
        let pi1 = promptedInactive.apply(.localNetworkDenied)
        XCTAssertEqual(pi1.armTimer?.kind, .deactivationGrace)
        let pi2 = promptedInactive.apply(.willResignActive)
        XCTAssertTrue(pi2.cancelTimer)
        XCTAssertEqual(pi2.armTimer?.kind, .inactiveCeiling)
        let pi3 = promptedInactive.apply(.didBecomeActive)
        XCTAssertEqual(pi3.armTimer?.kind, .postActiveSettle)
        XCTAssertEqual(
            promptedInactive.apply(.timerFired(pi3.armTimer!.generation)).settle,
            .init(outcome: .denied, markPrompted: true)
        )

        // Inactive ceiling expires without returning -> denied without marking prompted
        var bg = LocalNetworkProbeMachine(hasPrompted: false)
        _ = bg.attachLifecycle(initiallyInactive: false)
        _ = bg.start()
        _ = bg.apply(.localNetworkDenied)
        let bg1 = bg.apply(.willResignActive)
        XCTAssertEqual(bg1.armTimer?.kind, .inactiveCeiling)
        XCTAssertEqual(
            bg.apply(.timerFired(bg1.armTimer!.generation)).settle,
            .init(outcome: .denied, markPrompted: false)
        )

        // Negative twin: willResignActive BEFORE sawDenied keeps initialProbe armed -> notDenied
        var preDenialBg = LocalNetworkProbeMachine(hasPrompted: false)
        _ = preDenialBg.attachLifecycle(initiallyInactive: false)
        let pre0 = preDenialBg.start()
        XCTAssertEqual(preDenialBg.apply(.willResignActive), .init())
        XCTAssertEqual(preDenialBg.activeTimer?.kind, .initialProbe)
        XCTAssertEqual(
            preDenialBg.apply(.timerFired(pre0.armTimer!.generation)).settle,
            .init(outcome: .notDenied, markPrompted: false)
        )

        // Cold launch (initiallyInactive == true, no willResignActive):
        // (a) didBecomeActive before localNetworkDenied -> arms promptCeiling
        var coldA = LocalNetworkProbeMachine(hasPrompted: false)
        _ = coldA.attachLifecycle(initiallyInactive: true)
        _ = coldA.start()
        _ = coldA.apply(.didBecomeActive)
        XCTAssertFalse(coldA.sawPromptDismissalPulse)
        XCTAssertEqual(coldA.apply(.localNetworkDenied).armTimer?.kind, .promptCeiling)

        // (b) didBecomeActive after localNetworkDenied -> arms promptCeiling (not postActiveSettle)
        var coldB = LocalNetworkProbeMachine(hasPrompted: false)
        _ = coldB.attachLifecycle(initiallyInactive: true)
        _ = coldB.start()
        XCTAssertEqual(coldB.apply(.localNetworkDenied).armTimer?.kind, .inactiveCeiling)
        XCTAssertEqual(coldB.apply(.didBecomeActive).armTimer?.kind, .promptCeiling)

        // Contrast: paired willResignActive -> didBecomeActive before localNetworkDenied -> postActiveSettle
        var fastDismiss = LocalNetworkProbeMachine(hasPrompted: false)
        _ = fastDismiss.attachLifecycle(initiallyInactive: false)
        _ = fastDismiss.start()
        _ = fastDismiss.apply(.willResignActive)
        _ = fastDismiss.apply(.didBecomeActive)
        XCTAssertTrue(fastDismiss.sawPromptDismissalPulse)
        XCTAssertEqual(fastDismiss.apply(.localNetworkDenied).armTimer?.kind, .postActiveSettle)

        // Initial pathSatisfied / terminalFailure do NOT mark prompted; post-denial terminalFailure does NOT mark prompted
        var preSat = LocalNetworkProbeMachine(hasPrompted: false)
        _ = preSat.attachLifecycle(initiallyInactive: false)
        _ = preSat.start()
        XCTAssertEqual(preSat.apply(.pathSatisfied).settle, .init(outcome: .notDenied, markPrompted: false))

        var preFail = LocalNetworkProbeMachine(hasPrompted: false)
        _ = preFail.attachLifecycle(initiallyInactive: false)
        _ = preFail.start()
        XCTAssertEqual(preFail.apply(.terminalFailure).settle, .init(outcome: .notDenied, markPrompted: false))

        var postFail = LocalNetworkProbeMachine(hasPrompted: false)
        _ = postFail.attachLifecycle(initiallyInactive: false)
        _ = postFail.start()
        _ = postFail.apply(.localNetworkDenied)
        XCTAssertEqual(postFail.apply(.terminalFailure).settle, .init(outcome: .denied, markPrompted: false))
    }

    func testLocalNetworkProbePathAndStateMappers() {
        XCTAssertEqual(
            LocalNetworkDeniedProbe.mapPath(status: .satisfied, unsatisfiedReason: .notAvailable),
            .pathSatisfied
        )
        XCTAssertEqual(
            LocalNetworkDeniedProbe.mapPath(status: .unsatisfied, unsatisfiedReason: .localNetworkDenied),
            .localNetworkDenied
        )
        XCTAssertNil(
            LocalNetworkDeniedProbe.mapPath(status: .unsatisfied, unsatisfiedReason: .notAvailable)
        )
        XCTAssertNil(
            LocalNetworkDeniedProbe.mapPath(status: .unsatisfied, unsatisfiedReason: .wifiDenied)
        )

        XCTAssertEqual(LocalNetworkDeniedProbe.mapState(.ready, currentPath: nil), .pathSatisfied)
        XCTAssertEqual(
            LocalNetworkDeniedProbe.mapState(
                .waiting(.posix(.ENETDOWN)),
                currentPath: (.unsatisfied, .localNetworkDenied)
            ),
            .localNetworkDenied
        )
        XCTAssertEqual(
            LocalNetworkDeniedProbe.mapState(.waiting(.dns(-65570)), currentPath: nil),
            .localNetworkDenied
        )
        XCTAssertNil(
            LocalNetworkDeniedProbe.mapState(
                .waiting(.posix(.ECONNREFUSED)),
                currentPath: (.unsatisfied, .notAvailable)
            )
        )
        XCTAssertEqual(
            LocalNetworkDeniedProbe.mapState(.failed(.posix(.ECONNRESET)), currentPath: nil),
            .terminalFailure
        )
        XCTAssertEqual(LocalNetworkDeniedProbe.mapState(.cancelled, currentPath: nil), .terminalFailure)
    }

    func testLocalNetworkProbeControllerLifecycleAndCancellation() async {
        // (a) Pre-cancelled before attachLifecycle and start
        let schedulerA = FakeProbeScheduler()
        let marksA = OSAllocatedUnfairLock(initialState: 0)
        let observerRemovedA = OSAllocatedUnfairLock(initialState: 0)
        let transportStartedA = OSAllocatedUnfairLock(initialState: 0)
        let controllerA = LocalNetworkProbeController(
            hasPrompted: false,
            scheduleAfter: schedulerA.schedule,
            markPrompted: { marksA.withLock { $0 += 1 } }
        )
        controllerA.cancel()
        let outcomeA = await LocalNetworkDeniedProbe.run(
            controller: controllerA,
            attachLifecycle: { c in
                c.attachLifecycle(initiallyInactive: false) { observerRemovedA.withLock { $0 += 1 } }
            },
            startTransport: { _ in transportStartedA.withLock { $0 += 1 } }
        )
        XCTAssertEqual(outcomeA, .cancelled)
        XCTAssertEqual(observerRemovedA.withLock { $0 }, 1)
        XCTAssertEqual(transportStartedA.withLock { $0 }, 0)
        XCTAssertEqual(marksA.withLock { $0 }, 0)
        XCTAssertEqual(schedulerA.scheduledDurations.count, 0)

        // (b) Cancelled between attachLifecycle and start (also verify marks == 0 and
        //     post-settlement registerCleanup returns false and runs its closure immediately).
        let schedulerB = FakeProbeScheduler()
        let marksB = OSAllocatedUnfairLock(initialState: 0)
        let observerRemovedB = OSAllocatedUnfairLock(initialState: 0)
        let transportStartedB = OSAllocatedUnfairLock(initialState: 0)
        let controllerB = LocalNetworkProbeController(
            hasPrompted: false,
            scheduleAfter: schedulerB.schedule,
            markPrompted: { marksB.withLock { $0 += 1 } }
        )
        let outcomeB = await LocalNetworkDeniedProbe.run(
            controller: controllerB,
            attachLifecycle: { c in
                c.attachLifecycle(initiallyInactive: false) { observerRemovedB.withLock { $0 += 1 } }
                c.cancel()
            },
            startTransport: { _ in transportStartedB.withLock { $0 += 1 } }
        )
        XCTAssertEqual(outcomeB, .cancelled)
        XCTAssertEqual(observerRemovedB.withLock { $0 }, 1)
        XCTAssertEqual(transportStartedB.withLock { $0 }, 0)
        XCTAssertEqual(marksB.withLock { $0 }, 0)
        let lateCleanupRan = OSAllocatedUnfairLock(initialState: 0)
        let lateRegistered = controllerB.registerCleanup { lateCleanupRan.withLock { $0 += 1 } }
        XCTAssertFalse(lateRegistered)
        XCTAssertEqual(lateCleanupRan.withLock { $0 }, 1)

        // (c) Real Task cancellation while suspended awaiting promptCeiling exercises
        //     withTaskCancellationHandler's onCancel -> cancels timer, observer, transport; does not mark.
        let timeouts = LocalNetworkProbeTimeouts(
            initialProbe: .milliseconds(111),
            deactivationGrace: .milliseconds(222),
            promptCeiling: .seconds(33),
            postActiveSettle: .milliseconds(444),
            inactiveCeiling: .seconds(555)
        )
        let schedulerC = FakeProbeScheduler()
        let marksC = OSAllocatedUnfairLock(initialState: 0)
        let cleanupsC = OSAllocatedUnfairLock(initialState: 0)
        let controllerC = LocalNetworkProbeController(
            hasPrompted: false,
            timeouts: timeouts,
            scheduleAfter: schedulerC.schedule,
            markPrompted: { marksC.withLock { $0 += 1 } }
        )
        let readySignal = OnceSignal()
        let probeTask = Task {
            await LocalNetworkDeniedProbe.run(
                controller: controllerC,
                attachLifecycle: { c in
                    c.attachLifecycle(initiallyInactive: false) { cleanupsC.withLock { $0 += 1 } }
                },
                startTransport: { c in
                    let registered = c.registerCleanup { cleanupsC.withLock { $0 += 1 } }
                    XCTAssertTrue(registered)
                    c.send(.localNetworkDenied)
                    readySignal.signal()
                }
            )
        }
        await readySignal.wait()
        probeTask.cancel()
        let outcomeC = await probeTask.value
        XCTAssertEqual(outcomeC, .cancelled)
        XCTAssertEqual(cleanupsC.withLock { $0 }, 2)
        XCTAssertEqual(marksC.withLock { $0 }, 0)
        XCTAssertEqual(schedulerC.scheduledDurations, [.milliseconds(111), .seconds(33)])
        XCTAssertEqual(schedulerC.cancelledCount, 2)

        // (d) willResignActive delivered between attachLifecycle and start is preserved;
        //     also verifies deactivationGrace duration for hasPrompted == true.
        let schedulerD = FakeProbeScheduler()
        let marksD = OSAllocatedUnfairLock(initialState: 0)
        let controllerD = LocalNetworkProbeController(
            hasPrompted: false,
            timeouts: timeouts,
            scheduleAfter: schedulerD.schedule,
            markPrompted: { marksD.withLock { $0 += 1 } }
        )
        let outcomeD = await LocalNetworkDeniedProbe.run(
            controller: controllerD,
            attachLifecycle: { c in
                c.attachLifecycle(initiallyInactive: false) {}
                c.send(.willResignActive)
            },
            startTransport: { c in
                c.send(.localNetworkDenied)
                c.send(.didBecomeActive)
                schedulerD.fireLast()
            }
        )
        XCTAssertEqual(outcomeD, .denied)
        XCTAssertEqual(marksD.withLock { $0 }, 1)
        XCTAssertEqual(schedulerD.scheduledDurations, [.milliseconds(111), .seconds(555), .milliseconds(444)])

        let schedulerE = FakeProbeScheduler()
        let controllerE = LocalNetworkProbeController(
            hasPrompted: true,
            timeouts: timeouts,
            scheduleAfter: schedulerE.schedule,
            markPrompted: {}
        )
        let outcomeE = await LocalNetworkDeniedProbe.run(
            controller: controllerE,
            attachLifecycle: { $0.attachLifecycle(initiallyInactive: false) {} },
            startTransport: { c in
                c.send(.localNetworkDenied)
                schedulerE.fireLast()
            }
        )
        XCTAssertEqual(outcomeE, .denied)
        XCTAssertEqual(schedulerE.scheduledDurations, [.milliseconds(111), .milliseconds(222)])
    }

    func testPairClientLocalNetworkRetryAllowlistPortZeroAndCancellation() async throws {
        let localURL = try PairURL.parse(URL(string: "https://go.solstone.app/p#0G0W1A0158DSX8DJRFAEBXG7308J4CT4ANK7F26YNPZEZJQYQAZ028T5CY4TQKFF")!)
        let defaultRelay = URL(string: "https://link.solstone.app")!
        let jid = try CertChain.journalID(ofCAChainPEM: CertlessTrustFixtures.caPEM)
        let makeResponse: @Sendable (UInt64) -> PairStartResponse = { opID in
            PairStartResponse(
                opID: opID,
                kind: "direct",
                credential: RustCredential(
                    clientKeyPEM: "k",
                    clientCertPEM: CertlessTrustFixtures.leafPEM,
                    caChainPEM: [CertlessTrustFixtures.caPEM],
                    caFPPrefix: [],
                    instanceID: jid,
                    homeLabel: "h",
                    endpoints: [],
                    homeAttestation: nil,
                    localEndpoints: nil,
                    relayOrigin: nil,
                    deviceToken: nil,
                    deviceTokenExpiresAt: nil
                ),
                winningEndpoint: RustEndpointAddr(host: "192.168.1.42", port: 7070),
                pairStatus: 200,
                relayAccessRejected: nil,
                enrollStatus: nil,
                enrollError: nil
            )
        }

        // 1. Retries once with a fresh opID when probe returns .grantedAfterWait.
        let retryOpIDs = OSAllocatedUnfairLock(initialState: [UInt64]())
        let retryClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { req in
                let count = retryOpIDs.withLock { ids -> Int in
                    ids.append(req.opID)
                    return ids.count
                }
                if count == 1 {
                    throw SPLFFIError(code: "io")
                }
                return makeResponse(req.opID)
            },
            localNetworkCheck: { _, _ in .grantedAfterWait }
        )
        let stored = try await retryClient.pair(pairURL: localURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
        XCTAssertEqual(stored.instanceID, jid)
        let recordedIDs = retryOpIDs.withLock { $0 }
        XCTAssertEqual(recordedIDs.count, 2)
        XCTAssertNotEqual(recordedIDs[0], recordedIDs[1])

        // 2. Does not retry a second time if attempt 2 also fails with .grantedAfterWait.
        let doubleGrantCalls = OSAllocatedUnfairLock(initialState: 0)
        let doubleGrantClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                doubleGrantCalls.withLock { $0 += 1 }
                throw SPLFFIError(code: "io")
            },
            localNetworkCheck: { _, _ in .grantedAfterWait }
        )
        do {
            _ = try await doubleGrantClient.pair(pairURL: localURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected lanRequestFailed")
        } catch PairError.lanRequestFailed {
        }
        XCTAssertEqual(doubleGrantCalls.withLock { $0 }, 2)

        // 3. If attempt 2 fails and probe returns .denied, throws .localNetworkDenied without a 3rd try.
        let grantThenDenyCalls = OSAllocatedUnfairLock(initialState: 0)
        let probeIdx = OSAllocatedUnfairLock(initialState: 0)
        let grantThenDenyClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                grantThenDenyCalls.withLock { $0 += 1 }
                throw SPLFFIError(code: "io")
            },
            localNetworkCheck: { _, _ in
                let i = probeIdx.withLock { n -> Int in n += 1; return n }
                return i == 1 ? .grantedAfterWait : .denied
            }
        )
        do {
            _ = try await grantThenDenyClient.pair(pairURL: localURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected localNetworkDenied")
        } catch let error as PairError {
            XCTAssertEqual(error, .localNetworkDenied)
        }
        XCTAssertEqual(grantThenDenyCalls.withLock { $0 }, 2)

        // 4. Probe returning .cancelled throws CancellationError without retrying.
        let cancelCalls = OSAllocatedUnfairLock(initialState: 0)
        let cancelClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                cancelCalls.withLock { $0 += 1 }
                throw SPLFFIError(code: "io")
            },
            localNetworkCheck: { _, _ in .cancelled }
        )
        do {
            _ = try await cancelClient.pair(pairURL: localURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        }
        XCTAssertEqual(cancelCalls.withLock { $0 }, 1)

        // 5. Allowlist: non-io, empty outcomes, and post-connect succeeded outcomes never probe or retry.
        let blockedErrors: [SPLFFIError] = [
            SPLFFIError(code: "http"),
            SPLFFIError(code: "json"),
            SPLFFIError(code: "mux"),
            SPLFFIError(code: "decode_response"),
            SPLFFIError(code: "empty_response"),
            SPLFFIError(code: "invalid_envelope"),
            SPLFFIError(code: "invalid_input"),
            SPLFFIError(code: "internal_panic"),
            SPLFFIError(code: "encode_request"),
            SPLFFIError(code: "tls"),
            SPLFFIError(code: "tls_refused"),
            SPLFFIError(code: "tls_access_denied"),
            SPLFFIError(code: "tls_certificate_unknown"),
            SPLFFIError(code: "io", outcomes: []),
            SPLFFIError(
                code: "io",
                outcomes: [
                    .init(
                        ordinal: 0,
                        host: "192.168.1.42",
                        port: 7070,
                        succeeded: true,
                        errorCode: nil,
                        alertCode: nil,
                        unknownJournalJID: nil
                    )
                ]
            ),
        ]
        for err in blockedErrors {
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let probes = OSAllocatedUnfairLock(initialState: 0)
            let client = PairClient(
                clientInfo: SPLRuntime.clientInfo,
                startHandler: { _ in
                    calls.withLock { $0 += 1 }
                    throw err
                },
                localNetworkCheck: { _, _ in
                    probes.withLock { $0 += 1 }
                    return .grantedAfterWait
                }
            )
            do {
                _ = try await client.pair(pairURL: localURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
                XCTFail("expected error for \(err.code)")
            } catch {
            }
            XCTAssertEqual(probes.withLock { $0 }, 0, "must not probe for \(err.code) outcomes=\(String(describing: err.outcomes))")
            XCTAssertEqual(calls.withLock { $0 }, 1, "must not retry for \(err.code)")
        }

        // 6. Multi-candidate v05 [public: tls_refused, local: io] with no succeeded -> probes local candidate.
        // v05 layout: 0x05 0x01 count port(2,BE) ip(4)*count nonce(16) ca_fp(16)
        var multiBlob: [UInt8] = [0x05, 0x01, 0x02, 0x1B, 0x9E, 192, 0, 2, 42, 192, 168, 1, 10]
        multiBlob.append(contentsOf: Array(repeating: 0x33, count: 16))
        multiBlob.append(contentsOf: Array(repeating: 0x44, count: 16))
        let multiURL = try PairURL.parse(URL(string: "https://go.solstone.app/p#\(Self.crockfordEncode(multiBlob))")!)
        let probedTarget = OSAllocatedUnfairLock(initialState: "")
        let multiClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                throw SPLFFIError(
                    code: "tls_refused",
                    outcomes: [
                        .init(ordinal: 0, host: "192.0.2.42", port: 7070, succeeded: false, errorCode: "tls_refused", alertCode: nil, unknownJournalJID: nil),
                        .init(ordinal: 1, host: "192.168.1.10", port: 7070, succeeded: false, errorCode: "io", alertCode: nil, unknownJournalJID: nil),
                    ]
                )
            },
            localNetworkCheck: { host, port in
                probedTarget.withLock { $0 = "\(host):\(port)" }
                return .denied
            }
        )
        do {
            _ = try await multiClient.pair(pairURL: multiURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected localNetworkDenied")
        } catch let error as PairError {
            XCTAssertEqual(error, .localNetworkDenied)
        }
        XCTAssertEqual(probedTarget.withLock { $0 }, "192.168.1.10:7070")

        // Multi-candidate [public: succeeded, local: io] -> must NOT probe or retry (post-TLS failure).
        let mixedSucceededCalls = OSAllocatedUnfairLock(initialState: 0)
        let mixedSucceededProbes = OSAllocatedUnfairLock(initialState: 0)
        let mixedSucceededClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                mixedSucceededCalls.withLock { $0 += 1 }
                throw SPLFFIError(
                    code: "io",
                    outcomes: [
                        .init(ordinal: 0, host: "192.0.2.42", port: 7070, succeeded: true, errorCode: nil, alertCode: nil, unknownJournalJID: nil),
                        .init(ordinal: 1, host: "192.168.1.10", port: 7070, succeeded: false, errorCode: "io", alertCode: nil, unknownJournalJID: nil),
                    ]
                )
            },
            localNetworkCheck: { _, _ in
                mixedSucceededProbes.withLock { $0 += 1 }
                return .grantedAfterWait
            }
        )
        do {
            _ = try await mixedSucceededClient.pair(pairURL: multiURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected error")
        } catch {
        }
        XCTAssertEqual(mixedSucceededProbes.withLock { $0 }, 0)
        XCTAssertEqual(mixedSucceededCalls.withLock { $0 }, 1)

        // Multi-candidate double-grant stops after 2 attempts and throws lanCandidatesExhausted.
        let multiGrantCalls = OSAllocatedUnfairLock(initialState: 0)
        let multiGrantClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                multiGrantCalls.withLock { $0 += 1 }
                throw SPLFFIError(code: "io")
            },
            localNetworkCheck: { _, _ in .grantedAfterWait }
        )
        do {
            _ = try await multiGrantClient.pair(pairURL: multiURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected lanCandidatesExhausted")
        } catch let error as PairError {
            XCTAssertEqual(error, .lanCandidatesExhausted(sawCAFingerprintMismatch: false))
        }
        XCTAssertEqual(multiGrantCalls.withLock { $0 }, 2)

        // 7. port == 0 normalizes to 7657 when probing and matches outcome with port 0.
        var portZeroBlob: [UInt8] = [0x04, 0x01, 192, 168, 1, 10, 0x00, 0x00]
        portZeroBlob.append(contentsOf: Array(repeating: 0x33, count: 16))
        portZeroBlob.append(contentsOf: Array(repeating: 0x44, count: 16))
        let portZeroURL = try PairURL.parse(URL(string: "https://go.solstone.app/p#\(Self.crockfordEncode(portZeroBlob))")!)
        let portZeroTarget = OSAllocatedUnfairLock(initialState: "")
        let portZeroClient = PairClient(
            clientInfo: SPLRuntime.clientInfo,
            startHandler: { _ in
                throw SPLFFIError(
                    code: "io",
                    outcomes: [
                        .init(ordinal: 0, host: "192.168.1.10", port: 0, succeeded: false, errorCode: "io", alertCode: nil, unknownJournalJID: nil),
                    ]
                )
            },
            localNetworkCheck: { host, port in
                portZeroTarget.withLock { $0 = "\(host):\(port)" }
                return .denied
            }
        )
        do {
            _ = try await portZeroClient.pair(pairURL: portZeroURL, deviceLabel: "iPhone", relayEndpoint: defaultRelay)
            XCTFail("expected localNetworkDenied")
        } catch let error as PairError {
            XCTAssertEqual(error, .localNetworkDenied)
        }
        XCTAssertEqual(portZeroTarget.withLock { $0 }, "192.168.1.10:7657")
    }
}

private nonisolated final class FakeProbeScheduler: @unchecked Sendable {
    private struct Entry {
        let duration: Duration
        let fire: @Sendable () -> Void
        var cancelled = false
    }

    private let entries = OSAllocatedUnfairLock(initialState: [Entry]())

    var scheduledDurations: [Duration] {
        entries.withLock { $0.map(\.duration) }
    }

    var cancelledCount: Int {
        entries.withLock { $0.filter(\.cancelled).count }
    }

    func schedule(_ duration: Duration, _ fire: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let index = entries.withLock { list -> Int in
            let idx = list.count
            list.append(Entry(duration: duration, fire: fire))
            return idx
        }
        return { [weak self] in
            self?.entries.withLock { list in
                if index < list.count {
                    list[index].cancelled = true
                }
            }
        }
    }

    func fireLast() {
        let callback = entries.withLock { list -> (@Sendable () -> Void)? in
            guard let last = list.last, !last.cancelled else { return nil }
            return last.fire
        }
        callback?()
    }
}

private nonisolated final class OnceSignal: @unchecked Sendable {
    private struct State {
        var signalled = false
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let cont = state.withLock { s -> CheckedContinuation<Void, Never>? in
            guard !s.signalled else { return nil }
            s.signalled = true
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let already = state.withLock { s -> Bool in
                if s.signalled { return true }
                s.continuation = continuation
                return false
            }
            if already {
                continuation.resume()
            }
        }
    }
}

private nonisolated final class KeyedCustodySpy: KeyedCustody, @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let flag = OSAllocatedUnfairLock(initialState: false)
    var wasCancelled: Bool { flag.withLock { $0 } }

    func waitUntilEntered() -> Bool {
        entered.wait(timeout: .now() + 5) == .success
    }
    func cancel() {
        flag.withLock { $0 = true }
        release.signal()
    }
    func current() -> Bool {
        entered.signal()
        _ = release.wait(timeout: .now() + 5)
        return false
    }
    func read() -> ConnectionProof? { nil }
    func admitted() -> Bool { false }
    func revoked() {}
}
