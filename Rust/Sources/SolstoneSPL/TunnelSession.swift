// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import SolstoneRust

private let sessionLog = SPLLogging.logger(for: .session)
private let transportLog = SPLLogging.logger(for: .transport)

// MARK: - Loopback Capability, Binding, Stats & Bridge Protocol

/// What opens one loopback bridge. Each bridge gets its own, so one that got out opens nothing later.
public struct LoopbackCapability: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let cookieName = "spl_loopback"

    public static func fresh() -> LoopbackCapability { LoopbackCapability(token: randomToken()) }

    let token: String

    init(token: String) {
        self.token = token
    }

    public var cookieHeaderValue: String {
        "\(Self.cookieName)=\(token)"
    }

    public func httpCookie(host: String = "127.0.0.1") -> HTTPCookie? {
        HTTPCookie(properties: [
            .name: Self.cookieName,
            .value: token,
            .domain: host,
            .path: "/",
            .sameSitePolicy: HTTPCookieStringPolicy.sameSiteStrict.rawValue,
            HTTPCookiePropertyKey("HttpOnly"): "TRUE",
        ])
    }

    public var description: String { "LoopbackCapability(redacted)" }
    public var debugDescription: String { description }

    private static func randomToken() -> String {
        let hex: [UInt8] = Array("0123456789abcdef".utf8)
        var generator = SystemRandomNumberGenerator()
        var output: [UInt8] = []
        output.reserveCapacity(64)
        for _ in 0..<32 {
            let byte = UInt8.random(in: .min ... .max, using: &generator)
            output.append(hex[Int(byte >> 4)])
            output.append(hex[Int(byte & 0x0f)])
        }
        return String(decoding: output, as: UTF8.self)
    }
}

public enum LoopbackProxyError: Error, Sendable, Equatable {
    case listenerMissingPort
    case listenerFailed(String)
    case listenerCancelled
}

public struct LoopbackBinding: Sendable, Equatable {
    public enum Fallback: Sendable, Equatable {
        case preferredPortInUse
        case preferredPortFailed(String)
    }

    public let port: UInt16
    public let fallback: Fallback?

    public init(port: UInt16, fallback: Fallback?) {
        self.port = port
        self.fallback = fallback
    }
}

public struct LoopbackProxyStats: Sendable, Equatable {
    public var streamOpenFailures: Int
    public var idleReclaims: Int
    public var streamResets: Int
    public var streamLimitRefusals: Int
    public var capabilityRefusals: Int

    public init(
        streamOpenFailures: Int = 0,
        idleReclaims: Int = 0,
        streamResets: Int = 0,
        streamLimitRefusals: Int = 0,
        capabilityRefusals: Int = 0
    ) {
        self.streamOpenFailures = streamOpenFailures
        self.idleReclaims = idleReclaims
        self.streamResets = streamResets
        self.streamLimitRefusals = streamLimitRefusals
        self.capabilityRefusals = capabilityRefusals
    }
}

public protocol LoopbackBridging: Sendable {
    func startLoopbackBridge(
        preferredPort: UInt16?,
        capability: LoopbackCapability,
        onPeerStreamReset: (@Sendable (ResetReason) -> Void)?
    ) async throws -> LoopbackBinding

    func stopLoopbackBridge() async

    /// Ends the link for good and leaves the bridge up. What is waiting for the journal fails, and
    /// the bridge refuses everything after it. True once the link is known to be gone. The session
    /// is of no other use then, and doesn't stand in the way of the next one.
    ///
    /// It takes a few milliseconds and is done when it returns, so it fits in the last moment
    /// before iOS suspends the app.
    nonisolated func endLink() -> Bool
}

// MARK: - Headless Control Request Protocol (for `SPLMigrationControlExchange`)

public struct ControlHTTPHeader: Sendable, Equatable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct ControlHTTPResponse: Sendable, Equatable {
    public let status: Int
    public let headers: [ControlHTTPHeader]
    public let body: Data

    public init(status: Int, headers: [ControlHTTPHeader] = [], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public enum ControlRequestError: Error, Sendable, Equatable {
    case invalidHTTP
    case responseTooLarge
}

public protocol ControlRequestSending: Sendable {
    func sendControlRequest(
        method: String,
        path: String,
        headers: [ControlHTTPHeader],
        body: Data,
        maxResponseBytes: Int,
        shouldContinue: @Sendable () async -> Bool
    ) async throws -> ControlHTTPResponse
}

// MARK: - Transport Endpoints, Session State, Errors & Observability

public enum ConnectedVia: Sendable, Equatable {
    case lanDirect(host: String, port: Int)
    case relay(endpoint: URL)
}

public enum ConnectionMode: Sendable, Equatable {
    case plDirect
    case plViaSpl
}

public enum SessionError: Error, Equatable, Sendable {
    case unreachable
    case tlsFailed(String)
    case revoked
    case refused
    case certificateUnknown
    case unknownJournal
    case refusalsExhausted
    case authRefreshRequired
    case notEntitled
    case notConnected
    case directKeepaliveMissed
    case relayKeepaliveMissed
    case transportFailed(String)
    case inboundClosed(fault: String?)
}

public enum TunnelState: Sendable, Equatable {
    case disconnected
    case connecting(candidates: [ConnectedVia])
    case tlsHandshaking(via: ConnectedVia)
    case awaitingBroker(via: ConnectedVia)
    case connected(via: ConnectedVia)
    case failed(SessionError)
}

public enum TransportEndpoint: Sendable, Equatable {
    case lan(host: String, port: Int, scope: String, unpinnedInterface: Bool)
    case relay(endpoint: URL, instanceID: String, deviceToken: String)

    public static func lan(host: String, port: Int, scope: String) -> TransportEndpoint {
        .lan(host: host, port: port, scope: scope, unpinnedInterface: false)
    }

    public static func candidates(for pairing: StoredPairing) -> [TransportEndpoint] {
        let local = pairing.localEndpoints.flatMap { endpoint -> [TransportEndpoint] in
            let pinned = TransportEndpoint.lan(host: endpoint.host, port: endpoint.port, scope: endpoint.scope)
            guard TunnelAddressClassifier.isRFC1918IPv4Literal(endpoint.host) else {
                return [pinned]
            }
            return [
                pinned,
                TransportEndpoint.lan(
                    host: endpoint.host,
                    port: endpoint.port,
                    scope: endpoint.scope,
                    unpinnedInterface: true
                ),
            ]
        }

        guard case .enrolled(let deviceToken, _) = pairing.relayEnrollment else {
            transportLog.debug("relay transport unavailable; using lan candidates only")
            return local
        }

        guard !deviceToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            transportLog.debug("relay device token blank; using lan candidates only")
            return local
        }

        guard let relayEndpointURL = URL(string: pairing.relayEndpoint),
              let relayEndpoint = try? RelayEndpoint(relayEndpointURL) else {
            transportLog.error("relay endpoint invalid; using lan candidates only")
            return local
        }

        return local + [
            .relay(
                endpoint: relayEndpoint.url,
                instanceID: pairing.instanceID,
                deviceToken: deviceToken
            ),
        ]
    }

    var isDirect: Bool {
        if case .lan = self { return true }
        return false
    }

    var unpinnedInterface: Bool {
        guard case .lan(_, _, _, let unpinned) = self else { return false }
        return unpinned
    }

    public var connectedVia: ConnectedVia {
        switch self {
        case .lan(let host, let port, _, _):
            return .lanDirect(host: host, port: port)
        case .relay(let endpoint, _, _):
            return .relay(endpoint: endpoint)
        }
    }
}

public enum TunnelAttemptRoute: Sendable, Equatable {
    case directPinned
    case directUnpinned
    case relay
}

public enum TunnelAttemptFailureClass: Sendable, Equatable {
    case unreachable
    case tls
    case authRefreshRequired
    case notEntitled
    case revoked
    case refused
    case certificateUnknown
    case unknownJournal
    case refusalsExhausted
    case transport
    case other
}

public enum TunnelAttemptPhase: Sendable, Equatable {
    case started
    case waitingForBroker(elapsedMilliseconds: Int)
    case transportReady(elapsedMilliseconds: Int)
    case selected(elapsedMilliseconds: Int)
    case failed(TunnelAttemptFailureClass, elapsedMilliseconds: Int)
    case cancelled(elapsedMilliseconds: Int)
}

public struct TunnelAttemptEvent: Sendable, Equatable {
    public let route: TunnelAttemptRoute
    public let ordinal: Int
    public let phase: TunnelAttemptPhase

    public init(route: TunnelAttemptRoute, ordinal: Int, phase: TunnelAttemptPhase) {
        self.route = route
        self.ordinal = ordinal
        self.phase = phase
    }
}

public protocol TunnelAttemptObserving: Sendable {
    nonisolated var attemptUpdates: AsyncStream<TunnelAttemptEvent> { get }
}

public struct UnknownJournalSighting: Sendable, Equatable {
    public let dialled: ConnectedVia
    public let claimedJournalID: String?

    public init(dialled: ConnectedVia, claimedJournalID: String?) {
        self.dialled = dialled
        self.claimedJournalID = claimedJournalID
    }
}

public protocol TunnelSessioning: Sendable {
    nonisolated var stateUpdates: AsyncStream<TunnelState> { get }
    nonisolated var connectionModeUpdates: AsyncStream<ConnectionMode?> { get }
    var connectionMode: ConnectionMode? { get async }

    @discardableResult
    func connect(endpoints: [TransportEndpoint]) async throws -> ConnectedVia
    func disconnect() async
    func inboundActivitySnapshot() async -> UInt64
}

// MARK: - Rust FFI DTOs for Persistent Session, Bridge, Streams & Events

private struct KeepaliveFFIRequest: Encodable {
    let intervalMS: UInt64
    let deadlineMS: UInt64
    let missedLimit: UInt32
    let runOnRelay: Bool

    private enum CodingKeys: String, CodingKey {
        case intervalMS = "interval_ms"
        case deadlineMS = "deadline_ms"
        case missedLimit = "missed_limit"
        case runOnRelay = "run_on_relay"
    }
}

private struct InitialRefusalsFFIRequest: Encodable {
    let refusals: UInt32
    let lastCountedUnixMS: Int64?
    let stop: String?

    private enum CodingKeys: String, CodingKey {
        case refusals
        case lastCountedUnixMS = "last_counted_unix_ms"
        case stop
    }
}

private struct SessionCreateFFIRequest: Encodable {
    let credential: RustCredential
    let mode: String
    let maxDirectAttempts: Int
    let maxRelayAttempts: Int
    let autoRefresh: Bool
    let strictHTTPSRelay: Bool
    let noRedialOnDrop: Bool
    let keepalive: KeepaliveFFIRequest
    let initialRefusals: InitialRefusalsFFIRequest?
    let nowUnixMS: Int64
    let directVerdictTimeoutMS: UInt64
    let relayVerdictTimeoutMS: UInt64

    private enum CodingKeys: String, CodingKey {
        case credential, mode, keepalive
        case maxDirectAttempts = "max_direct_attempts"
        case maxRelayAttempts = "max_relay_attempts"
        case autoRefresh = "auto_refresh"
        case strictHTTPSRelay = "strict_https_relay"
        case noRedialOnDrop = "no_redial_on_drop"
        case initialRefusals = "initial_refusals"
        case nowUnixMS = "now_unix_ms"
        case directVerdictTimeoutMS = "direct_verdict_timeout_ms"
        case relayVerdictTimeoutMS = "relay_verdict_timeout_ms"
    }
}

private struct SessionCreateFFIResponse: Decodable {
    let sessionID: UInt64

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
    }
}

private struct SessionConnectFFIRequest: Encodable {
    let verdictTimeoutMS: UInt64?

    private enum CodingKeys: String, CodingKey {
        case verdictTimeoutMS = "verdict_timeout_ms"
    }
}

private struct SessionConnectFFIResponse: Decodable {
    let route: String
    let endpoint: String?
}

private struct StartBridgeFFIRequest: Encodable {
    let port: UInt16
    let preferredPortFallback: Bool
    let preferredPortRetryMS: UInt64
    let capabilityCookieName: String
    let upstreamCookiePrefix: String
    let observerHeaderName: String
    let protocolVersionHeaderName: String
    let endpointHosts: [String]
    let fixedCapability: String
    let disableBootstrap: Bool
    let capabilityGate: Bool
    let refusalHeaderName: String
    let streamAllResponses: Bool
    let maxRequestBodyBytes: UInt64

    private enum CodingKeys: String, CodingKey {
        case port
        case preferredPortFallback = "preferred_port_fallback"
        case preferredPortRetryMS = "preferred_port_retry_ms"
        case capabilityCookieName = "capability_cookie_name"
        case upstreamCookiePrefix = "upstream_cookie_prefix"
        case observerHeaderName = "observer_header_name"
        case protocolVersionHeaderName = "protocol_version_header_name"
        case endpointHosts = "endpoint_hosts"
        case fixedCapability = "fixed_capability"
        case disableBootstrap = "disable_bootstrap"
        case capabilityGate = "capability_gate"
        case refusalHeaderName = "refusal_header_name"
        case streamAllResponses = "stream_all_responses"
        case maxRequestBodyBytes = "max_request_body_bytes"
    }
}

private struct StartBridgeFFIResponse: Decodable {
    let port: UInt16
    let usedPreferred: Bool
    let fallbackReason: String?

    private enum CodingKeys: String, CodingKey {
        case port
        case usedPreferred = "used_preferred"
        case fallbackReason = "fallback_reason"
    }
}

private struct StreamOpenFFIRequest: Encodable {
    let method: String
    let path: String
    let headers: [[String]]
    let contentLength: UInt64
    let omitDefaultAccept: Bool

    private enum CodingKeys: String, CodingKey {
        case method, path, headers
        case contentLength = "content_length"
        case omitDefaultAccept = "omit_default_accept"
    }
}

private struct StreamOpenFFIResponse: Decodable {
    let streamHandle: UInt64
    let streamID: UInt32

    private enum CodingKeys: String, CodingKey {
        case streamHandle = "stream_handle"
        case streamID = "stream_id"
    }
}

private struct StreamWriteFFIResponse: Decodable {
    let written: Int
}

private struct StreamFinishWriteFFIResponse: Decodable {
    let finished: Bool
}

private struct StreamReadFFIResponse: Decodable {
    let kind: String
    let status: Int?
    let reason: String?
    let headers: [[String]]?
    let dataB64: String?

    private enum CodingKeys: String, CodingKey {
        case kind, status, reason, headers
        case dataB64 = "data_b64"
    }
}

private struct StreamCancelFFIResponse: Decodable {
    let cancelled: Bool
}

private struct SessionStatusFFIResponse: Decodable {
    struct Stats: Decodable {
        let streamOpenFailures: Int
        let streamResets: Int
        let streamLimitRefusals: Int
        let capabilityRefusals: Int

        private enum CodingKeys: String, CodingKey {
            case streamOpenFailures = "stream_open_failures"
            case streamResets = "stream_resets"
            case streamLimitRefusals = "stream_limit_refusals"
            case capabilityRefusals = "capability_refusals"
        }
    }

    let connected: Bool
    let route: String?
    let endpoint: String?
    let inboundActivity: UInt64
    let isPoisoned: Bool
    let lastFailure: String?
    let stats: Stats
    let bridgePort: UInt16?

    private enum CodingKeys: String, CodingKey {
        case connected, route, endpoint, stats
        case inboundActivity = "inbound_activity"
        case isPoisoned = "is_poisoned"
        case lastFailure = "last_failure"
        case bridgePort = "bridge_port"
    }
}

struct PollEventsFFIResponse: Decodable, Sendable {
    struct Event: Decodable, Sendable {
        let type: String
        let connected: Bool?
        let route: String?
        let endpoint: String?
        let terminalReason: String?
        let ordinal: Int?
        let phase: String?
        let failureClass: String?
        let alertCode: UInt8?
        let relayClose: UInt16?
        let relayStatus: UInt16?
        let address: String?
        let jid: String?
        let streamID: UInt32?
        let reason: String?
        let code: UInt8?

        private enum CodingKeys: String, CodingKey {
            case type, connected, route, endpoint, ordinal, phase, address, jid, reason, code
            case terminalReason = "terminal_reason"
            case failureClass = "failure_class"
            case alertCode = "alert_code"
            case relayClose = "relay_close"
            case relayStatus = "relay_status"
            case streamID = "stream_id"
        }
    }

    let events: [Event]
}

struct WaitEventsFFIResponse: Decodable, Sendable {
    let events: [PollEventsFFIResponse.Event]
    let closed: Bool
}

private struct AckFFIResponse: Decodable {}

private struct NoEndpointsFFIRequest: Encodable {
    let endpoints: [String] = []
}

/// Leaving both fields out clears them.
private struct NoRelayFFIRequest: Encodable {}

private struct ReconnectFFIRequest: Encodable {}

/// Shared low-level `spl_client` FFI session helpers reused by `TunnelSession` and `KeyedTunnelSession`.
enum SPLSessionFFI {
    static let maxRequestBodyBytes: UInt64 = 4 * 1024 * 1024 * 1024 // 4 GiB
    static let preferredPortRetryMS: UInt64 = 2_000

    static func durationMS(_ duration: Duration) -> UInt64 {
        let c = duration.components
        let ms = Int64(c.seconds) * 1_000 + Int64(c.attoseconds / 1_000_000_000_000_000)
        return UInt64(max(1, ms))
    }

    static func startLoopbackBridge(
        sessionID sid: UInt64,
        preferredPort: UInt16?,
        capability: LoopbackCapability
    ) async throws -> LoopbackBinding {
        let req = StartBridgeFFIRequest(
            port: preferredPort ?? 0,
            preferredPortFallback: true,
            preferredPortRetryMS: preferredPortRetryMS,
            capabilityCookieName: LoopbackCapability.cookieName,
            upstreamCookiePrefix: "",
            observerHeaderName: "",
            protocolVersionHeaderName: "",
            endpointHosts: [],
            fixedCapability: capability.token,
            disableBootstrap: true,
            capabilityGate: true,
            refusalHeaderName: "X-SPL-Loopback-Refused",
            streamAllResponses: true,
            maxRequestBodyBytes: maxRequestBodyBytes
        )
        do {
            let resp: StartBridgeFFIResponse = try await FFIBridge.runBlocking {
                try FFIBridge.callJSON(req) { ptr, len in
                    spl_session_start_bridge(sid, ptr, len)
                }
            }
            let fallback: LoopbackBinding.Fallback?
            if preferredPort != nil, !resp.usedPreferred {
                if resp.fallbackReason == "addr_in_use" {
                    fallback = .preferredPortInUse
                } else {
                    fallback = .preferredPortFailed(resp.fallbackReason ?? "bind-failed")
                }
            } else {
                fallback = nil
            }
            return LoopbackBinding(port: resp.port, fallback: fallback)
        } catch let error as SPLFFIError {
            throw LoopbackProxyError.listenerFailed(error.description)
        }
    }

    static func stopLoopbackBridge(sessionID sid: UInt64) async {
        _ = try? await FFIBridge.runBlocking {
            stopBridgeSync(sid)
        }
    }

    static func setKeepalive(
        sessionID sid: UInt64,
        intervalMS: UInt64,
        missedLimit: Int,
        runOnRelay: Bool
    ) async {
        let req = KeepaliveFFIRequest(
            intervalMS: intervalMS,
            deadlineMS: intervalMS,
            missedLimit: UInt32(max(1, missedLimit)),
            runOnRelay: runOnRelay
        )
        _ = try? await FFIBridge.runBlocking {
            try FFIBridge.callJSON(req) { ptr, len in
                spl_session_set_keepalive(sid, ptr, len)
            } as AckFFIResponse
        }
    }

    /// Leaves the session nothing to connect to.
    static func forgetRoutes(sessionID sid: UInt64) throws {
        _ = try FFIBridge.callJSON(NoEndpointsFFIRequest()) { ptr, len in
            spl_session_update_endpoints(sid, ptr, len)
        } as AckFFIResponse
        _ = try FFIBridge.callJSON(NoRelayFFIRequest()) { ptr, len in
            spl_session_update_relay(sid, ptr, len)
        } as AckFFIResponse
    }

    /// Reconnecting drops the link first. The session must have nothing left to connect to, so
    /// that this always fails. True only if the session itself says that it has no link.
    static func dropLink(sessionID sid: UInt64) -> Bool {
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        _ = try? FFIBridge.callJSON(ReconnectFFIRequest()) { ptr, len in
            spl_session_request_reconnect(sid, ptr, len)
        } as AckFFIResponse
        let status: SessionStatusFFIResponse? = try? FFIBridge.callUnit { spl_session_status(sid, nowMS) }
        return status?.connected == false
    }

    static func inboundActivitySnapshot(sessionID sid: UInt64) async -> UInt64 {
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        guard let status: SessionStatusFFIResponse = try? await FFIBridge.runBlocking({
            try FFIBridge.callUnit { spl_session_status(sid, nowMS) }
        }) else {
            return 0
        }
        return status.inboundActivity
    }

    static func waitEvents(sessionID sid: UInt64, maxEvents: Int = 256, timeoutMS: UInt64 = UInt64.max) async throws -> WaitEventsFFIResponse {
        try await FFIBridge.runBlocking {
            try FFIBridge.callUnit { spl_session_wait_events(sid, maxEvents, timeoutMS) }
        }
    }

    static func stopBridgeSync(_ sid: UInt64) {
        _ = try? FFIBridge.callUnit { spl_session_stop_bridge(sid) } as AckFFIResponse
    }

    static func shutdownSync(_ sid: UInt64) {
        _ = try? FFIBridge.callUnit { spl_session_shutdown(sid) } as AckFFIResponse
    }

    static func destroySync(_ sid: UInt64) {
        _ = try? FFIBridge.callUnit { spl_session_destroy(sid) } as AckFFIResponse
    }
}

/// Lock-protected handle registry for safe cross-thread `onCancel` shutdown
/// and stream cancellation without racing `session_create` or `session_destroy`.
final class SessionHandleBox: @unchecked Sendable {
    private struct State {
        var sessionID: UInt64?
        var activeStreamHandle: UInt64?
        var connectInFlight = false
        var deferredDestroy = false
        var onConnectAbort: (@Sendable () -> Void)?
        var cancelled = false
        var destroyed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Installs `id` only if the box is neither cancelled nor destroyed. Does not spawn
    /// a detached teardown when returning `false`, so callers owning an external
    /// reservation can shut down and destroy `id` before releasing it.
    func tryInstallSession(_ id: UInt64) -> Bool {
        state.withLock { s -> Bool in
            guard !s.cancelled, !s.destroyed else { return false }
            s.sessionID = id
            return true
        }
    }

    func installSession(_ id: UInt64) -> Bool {
        guard tryInstallSession(id) else {
            FFIBridge.dispatchAsync {
                SPLSessionFFI.shutdownSync(id)
                SPLSessionFFI.destroySync(id)
            }
            return false
        }
        return true
    }

    var currentSessionID: UInt64? {
        state.withLock { $0.destroyed ? nil : $0.sessionID }
    }

    /// Atomically transitions the box into `connectInFlight` if the session is still live.
    /// Returns `false` if already cancelled or destroyed so callers never dispatch
    /// `spl_session_connect` onto a torn-down session ID.
    func beginConnect(abort: @escaping @Sendable () -> Void) -> Bool {
        state.withLock { s in
            guard !s.cancelled, !s.destroyed, s.sessionID != nil else { return false }
            s.connectInFlight = true
            s.onConnectAbort = abort
            return true
        }
    }

    /// Marks the blocking `spl_session_connect` FFI call finished. If `disconnect()`
    /// already deferred destruction while connect was blocked, returns the session ID
    /// so the background FFI thread tears it down immediately with zero handle leaks.
    func endConnect() -> UInt64? {
        state.withLock { s in
            s.connectInFlight = false
            s.onConnectAbort = nil
            if s.deferredDestroy {
                s.destroyed = true
                let sid = s.sessionID
                s.sessionID = nil
                return sid
            }
            return nil
        }
    }

    func installStream(_ handle: UInt64) -> Bool {
        let cancelNow = state.withLock { s -> Bool in
            if s.cancelled || s.destroyed {
                return true
            }
            s.activeStreamHandle = handle
            return false
        }
        if cancelNow {
            _ = try? FFIBridge.callUnit { spl_stream_cancel(handle) } as StreamCancelFFIResponse
            return false
        }
        return true
    }

    func clearStream(_ handle: UInt64) {
        state.withLock { s in
            if s.activeStreamHandle == handle {
                s.activeStreamHandle = nil
            }
        }
    }

    func cancelInFlight() {
        let (sid, streamHandle) = state.withLock { s -> (UInt64?, UInt64?) in
            s.cancelled = true
            let stream = s.activeStreamHandle
            s.activeStreamHandle = nil
            return (s.destroyed ? nil : s.sessionID, stream)
        }
        if let streamHandle {
            FFIBridge.dispatchAsync {
                _ = try? FFIBridge.callUnit { spl_stream_cancel(streamHandle) } as StreamCancelFFIResponse
            }
        }
        if let sid {
            FFIBridge.dispatchAsync {
                _ = try? FFIBridge.callUnit { spl_session_shutdown(sid) } as AckFFIResponse
            }
        }
    }

    func takeSessionForDestroy() -> UInt64? {
        let (syncDestroySID, asyncShutdownSID, streamHandle, abort) = state.withLock {
            s -> (UInt64?, UInt64?, UInt64?, (@Sendable () -> Void)?) in
            s.destroyed = true
            s.cancelled = true
            let stream = s.activeStreamHandle
            s.activeStreamHandle = nil
            let abortClosure = s.onConnectAbort
            s.onConnectAbort = nil
            if s.connectInFlight {
                // Defer destroy until the cancelled blocking spl_session_connect unwinds on
                // FFIBridge.queue so disconnect() never blocks on Rust's carrier slot lock,
                // while immediately waking the in-flight connect continuation and signalling shutdown.
                s.deferredDestroy = true
                return (nil, s.sessionID, stream, abortClosure)
            }
            let sid = s.sessionID
            s.sessionID = nil
            return (sid, nil, stream, abortClosure)
        }
        abort?()
        if let streamHandle {
            FFIBridge.dispatchAsync {
                _ = try? FFIBridge.callUnit { spl_stream_cancel(streamHandle) } as StreamCancelFFIResponse
            }
        }
        if let asyncShutdownSID {
            FFIBridge.dispatchAsync {
                _ = try? FFIBridge.callUnit { spl_session_shutdown(asyncShutdownSID) } as AckFFIResponse
            }
        }
        return syncDestroySID
    }
}

/// Single-shot SPL/1 tunnel session backed by shared Rust `spl-client`.
///
/// Configures `spl-client` with `max_direct_attempts: 1`, `max_relay_attempts: 1`,
/// `auto_refresh: false`, `no_redial_on_drop: true`, and `strict_https_relay: true`,
/// keeping `TunnelManager` as the sole reconnect/refresh supervisor while sharing
/// one open `MuxCarrier` between `connect()` and `startLoopbackBridge()`.
public actor TunnelSession: TunnelSessioning, LoopbackBridging, ControlRequestSending, TunnelAttemptObserving {

    public nonisolated var stateUpdates: AsyncStream<TunnelState> { stateStream }
    public nonisolated var connectionModeUpdates: AsyncStream<ConnectionMode?> { connectionModeStream }
    public nonisolated var attemptUpdates: AsyncStream<TunnelAttemptEvent> { attemptUpdatesStream }
    public nonisolated var unknownJournalSightings: AsyncStream<UnknownJournalSighting> { sightingsStream }

    public private(set) var connectionMode: ConnectionMode?

    private let pairing: StoredPairing
    private let policy: SessionPolicy
    private let refusals: HandshakeRefusalLedger
    private let handleBox = SessionHandleBox()

    private let stateStream: AsyncStream<TunnelState>
    private let stateContinuation: AsyncStream<TunnelState>.Continuation
    private let connectionModeStream: AsyncStream<ConnectionMode?>
    private let connectionModeContinuation: AsyncStream<ConnectionMode?>.Continuation
    private let attemptUpdatesStream: AsyncStream<TunnelAttemptEvent>
    private let attemptUpdatesContinuation: AsyncStream<TunnelAttemptEvent>.Continuation
    private let sightingsStream: AsyncStream<UnknownJournalSighting>
    private let sightingsContinuation: AsyncStream<UnknownJournalSighting>.Continuation

    private var keepaliveInterval: Duration
    private var pushedKeepaliveMS: UInt64?
    private var keepaliveSyncInFlight = false
    private var sortedEndpoints: [TransportEndpoint] = []
    private var activeVia: ConnectedVia?
    private var onPeerStreamReset: (@Sendable (ResetReason) -> Void)?
    private var eventPumpTask: Task<Void, Never>?
    private var disconnectTask: Task<Void, Never>?
    private var emittedSightings: Set<String> = []
    private var startedAttemptOrdinals: Set<Int> = []
    private var transportReadyAttemptOrdinals: Set<Int> = []
    private var terminalAttemptOrdinals: Set<Int> = []
    private var isDisconnected = false
    private var attemptUpdatesFinished = false
    private var beforeClassifyStateDropForTesting: (@Sendable () async -> Void)?
    private(set) var emittedStateDropCountForTesting = 0

    public init(
        pairing: StoredPairing,
        clientInfo: SPLClientInfo,
        policy: SessionPolicy = SessionPolicy(),
        refusalStore: any HandshakeRefusalStore
    ) {
        self.init(
            pairing: pairing,
            policy: policy,
            refusalLedger: HandshakeRefusalLedgerRegistry.ledger(
                for: pairing.refusalCredential,
                store: refusalStore
            )
        )
    }

    init(
        pairing: StoredPairing,
        policy: SessionPolicy = SessionPolicy(),
        refusalLedger: HandshakeRefusalLedger
    ) {
        self.pairing = pairing
        self.policy = policy
        self.refusals = refusalLedger
        self.keepaliveInterval = policy.keepalive.interval

        let state = AsyncStream<TunnelState>.makeStream()
        self.stateStream = state.stream
        self.stateContinuation = state.continuation

        let mode = AsyncStream<ConnectionMode?>.makeStream()
        self.connectionModeStream = mode.stream
        self.connectionModeContinuation = mode.continuation

        let attempts = AsyncStream<TunnelAttemptEvent>.makeStream()
        self.attemptUpdatesStream = attempts.stream
        self.attemptUpdatesContinuation = attempts.continuation

        let sightings = AsyncStream<UnknownJournalSighting>.makeStream(bufferingPolicy: .bufferingNewest(32))
        self.sightingsStream = sightings.stream
        self.sightingsContinuation = sightings.continuation
    }

    deinit {
        eventPumpTask?.cancel()
        if let sid = handleBox.takeSessionForDestroy() {
            FFIBridge.dispatchAsync {
                _ = try? FFIBridge.callUnit { spl_session_shutdown(sid) } as AckFFIResponse
                _ = try? FFIBridge.callUnit { spl_session_destroy(sid) } as AckFFIResponse
            }
        }
    }

    @discardableResult
    public func connect(endpoints: [TransportEndpoint]) async throws -> ConnectedVia {
        if let stop = await refusals.stop() {
            let error = stop.sessionError
            finishAttemptUpdates()
            stateContinuation.yield(.failed(error))
            throw error
        }

        let sorted = CandidateOrdering.sorted(endpoints)
        self.sortedEndpoints = sorted
        self.startedAttemptOrdinals.removeAll()
        self.transportReadyAttemptOrdinals.removeAll()
        self.terminalAttemptOrdinals.removeAll()
        guard !sorted.isEmpty else {
            finishAttemptUpdates()
            stateContinuation.yield(.failed(.unreachable))
            throw SessionError.unreachable
        }

        stateContinuation.yield(.connecting(candidates: sorted.map(\.connectedVia)))

        let (credential, mode, directMax, relayMax) = try buildRustCredential(for: sorted)
        let refusalView = await refusals.view()
        let initialRefusals = InitialRefusalsFFIRequest(
            refusals: UInt32(max(0, refusalView.refusals)),
            lastCountedUnixMS: refusalView.lastCountedAt.map { Int64($0.timeIntervalSince1970 * 1000) },
            stop: refusalView.stop.map {
                switch $0 {
                case .accessDenied: "tls_access_denied"
                case .refusalsExhausted: "refusals_exhausted"
                }
            }
        )

        let keepaliveMS = Self.durationMS(keepaliveInterval)
        let createReq = SessionCreateFFIRequest(
            credential: credential,
            mode: mode,
            maxDirectAttempts: directMax,
            maxRelayAttempts: relayMax,
            autoRefresh: false,
            strictHTTPSRelay: true,
            noRedialOnDrop: true,
            keepalive: KeepaliveFFIRequest(
                intervalMS: keepaliveMS,
                deadlineMS: keepaliveMS,
                missedLimit: UInt32(max(1, policy.keepalive.missedLimit)),
                runOnRelay: policy.keepalive.runsOnRelayPath
            ),
            initialRefusals: initialRefusals,
            nowUnixMS: Int64(Date().timeIntervalSince1970 * 1000),
            directVerdictTimeoutMS: Self.durationMS(policy.race.directConnectTimeout),
            relayVerdictTimeoutMS: Self.durationMS(policy.race.relayOpenTimeout)
        )

        let box = self.handleBox
        let createdID: UInt64
        do {
            let resp: SessionCreateFFIResponse = try await FFIBridge.runBlocking {
                try FFIBridge.callJSON(createReq, spl_session_create)
            }
            createdID = resp.sessionID
        } catch let error as SPLFFIError {
            finishAttemptUpdates()
            let mapped = await mapConnectErrorAndRecordRefusal(error)
            stateContinuation.yield(.failed(mapped))
            throw mapped
        }

        guard box.installSession(createdID) else {
            finishAttemptUpdates()
            throw CancellationError()
        }

        // Record the initial keepalive cadence pushed by spl_session_create and serialize
        // any concurrent setKeepaliveInterval transitions so Rust always converges on the latest interval.
        self.pushedKeepaliveMS = keepaliveMS
        await syncKeepaliveIfNeeded()
        if isDisconnected {
            finishAttemptUpdates()
            throw CancellationError()
        }

        let connectReq = SessionConnectFFIRequest(verdictTimeoutMS: nil)
        do {
            let connected: SessionConnectFFIResponse = try await Self.runCancellableConnect(
                sessionID: createdID,
                request: connectReq,
                box: box
            )

            if isDisconnected {
                finishAttemptUpdates()
                throw CancellationError()
            }
            let drain = await drainEvents(sessionID: createdID, handleStateChanges: false)
            if isDisconnected {
                finishAttemptUpdates()
                throw CancellationError()
            }
            emitSelectedAttempt(route: connected.route, endpoint: connected.endpoint)
            finishAttemptUpdates()
            await refusals.accepted()
            if isDisconnected {
                throw CancellationError()
            }

            // If the carrier died between verdict PONG and drainEvents (in either event
            // ordering) or status cannot be verified (fail closed), handle the terminal drop
            // immediately instead of emitting .connected on a dead carrier.
            let postConnectStatus = await fetchSessionStatus(sessionID: createdID)
            if isDisconnected {
                throw CancellationError()
            }
            let carrierAlreadyDead = drain.postConnectDrop != nil
                || (postConnectStatus.map { !$0.connected || $0.isPoisoned } ?? true)
            if carrierAlreadyDead {
                let dropError = await classifyAndRecordStateDrop(
                    drain.postConnectDrop ?? drain.lastDropEvent,
                    sessionID: createdID,
                    prefetchedStatus: postConnectStatus
                )
                stateContinuation.yield(.failed(dropError))
                throw dropError
            }

            let via = resolveConnectedVia(route: connected.route, endpoint: connected.endpoint, sorted: sorted)
            let connMode: ConnectionMode = (connected.route == "relay") ? .plViaSpl : .plDirect
            self.activeVia = via
            self.connectionMode = connMode
            connectionModeContinuation.yield(connMode)
            stateContinuation.yield(.connected(via: via))
            startEventPump(sessionID: createdID)
            return via
        } catch is CancellationError {
            finishAttemptUpdates()
            throw CancellationError()
        } catch let error as SessionError {
            // Already mapped, recorded, and yielded on stateUpdates above (e.g. immediate post-PONG drop).
            finishAttemptUpdates()
            throw error
        } catch let error as SPLFFIError {
            await drainEvents(sessionID: createdID, handleStateChanges: false)
            finishAttemptUpdates()
            if Task.isCancelled || error.code == "cancelled" {
                throw CancellationError()
            }
            let mapped = await mapConnectErrorAndRecordRefusal(error)
            stateContinuation.yield(.failed(mapped))
            throw mapped
        } catch {
            await drainEvents(sessionID: createdID, handleStateChanges: false)
            finishAttemptUpdates()
            if Task.isCancelled { throw CancellationError() }
            let mapped = SessionError.transportFailed(String(describing: error))
            stateContinuation.yield(.failed(mapped))
            throw mapped
        }
    }

    public func startLoopbackBridge(
        preferredPort: UInt16?,
        capability: LoopbackCapability,
        onPeerStreamReset: (@Sendable (ResetReason) -> Void)? = nil
    ) async throws -> LoopbackBinding {
        guard let sid = handleBox.currentSessionID else {
            throw SessionError.notConnected
        }
        self.onPeerStreamReset = onPeerStreamReset
        return try await SPLSessionFFI.startLoopbackBridge(
            sessionID: sid,
            preferredPort: preferredPort,
            capability: capability
        )
    }

    public func stopLoopbackBridge() async {
        guard let sid = handleBox.currentSessionID else { return }
        await SPLSessionFFI.stopLoopbackBridge(sessionID: sid)
    }

    public nonisolated func endLink() -> Bool {
        guard let sid = handleBox.currentSessionID else { return true }
        // If it could still reach the journal, reconnecting would do just that.
        guard (try? SPLSessionFFI.forgetRoutes(sessionID: sid)) != nil else { return false }
        return SPLSessionFFI.dropLink(sessionID: sid)
    }

    public func setKeepaliveInterval(_ interval: Duration) async {
        keepaliveInterval = interval
        await syncKeepaliveIfNeeded()
    }

    /// Serializes `spl_session_set_keepalive` calls across actor suspension points so
    /// concurrent foreground/background transitions always converge on the latest cadence.
    private func syncKeepaliveIfNeeded() async {
        guard !keepaliveSyncInFlight else { return }
        keepaliveSyncInFlight = true
        defer { keepaliveSyncInFlight = false }

        while !isDisconnected, let sid = handleBox.currentSessionID {
            let targetMS = Self.durationMS(keepaliveInterval)
            guard pushedKeepaliveMS != targetMS else { break }
            await SPLSessionFFI.setKeepalive(
                sessionID: sid,
                intervalMS: targetMS,
                missedLimit: policy.keepalive.missedLimit,
                runOnRelay: policy.keepalive.runsOnRelayPath
            )
            pushedKeepaliveMS = targetMS
        }
    }

    public func inboundActivitySnapshot() async -> UInt64 {
        guard let sid = handleBox.currentSessionID else { return 0 }
        return await SPLSessionFFI.inboundActivitySnapshot(sessionID: sid)
    }

    public func loopbackStats() async -> LoopbackProxyStats {
        guard let sid = handleBox.currentSessionID else { return LoopbackProxyStats() }
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        guard let status: SessionStatusFFIResponse = try? await FFIBridge.runBlocking({
            try FFIBridge.callUnit { spl_session_status(sid, nowMS) }
        }) else {
            return LoopbackProxyStats()
        }
        return LoopbackProxyStats(
            streamOpenFailures: status.stats.streamOpenFailures,
            idleReclaims: 0,
            streamResets: status.stats.streamResets,
            streamLimitRefusals: status.stats.streamLimitRefusals,
            capabilityRefusals: status.stats.capabilityRefusals
        )
    }

    /// Executes a headless streaming HTTP control request directly over the
    /// session's mux carrier without opening any loopback listener.
    public func sendControlRequest(
        method: String,
        path: String,
        headers: [ControlHTTPHeader],
        body: Data,
        maxResponseBytes: Int,
        shouldContinue: @Sendable () async -> Bool
    ) async throws -> ControlHTTPResponse {
        try await Self.control(box: handleBox, method: method, path: path, headers: headers,
                               body: body, maxResponseBytes: maxResponseBytes, shouldContinue: shouldContinue)
    }

    static func control(
        box: SessionHandleBox,
        method: String,
        path: String,
        headers: [ControlHTTPHeader],
        body: Data,
        maxResponseBytes: Int,
        shouldContinue: @Sendable () async -> Bool
    ) async throws -> ControlHTTPResponse {
        guard let sid = box.currentSessionID else {
            throw SessionError.notConnected
        }
        try Task.checkCancellation()
        guard await shouldContinue() else { throw CancellationError() }

        let openReq = StreamOpenFFIRequest(
            method: method,
            path: path,
            headers: headers.map { [$0.name, $0.value] },
            contentLength: UInt64(body.count),
            omitDefaultAccept: true
        )

        return try await withTaskCancellationHandler {
            let opened: StreamOpenFFIResponse = try await FFIBridge.runBlocking {
                try FFIBridge.callJSON(openReq) { ptr, len in
                    spl_stream_open(sid, ptr, len)
                }
            }
            let handle = opened.streamHandle
            guard box.installStream(handle) else {
                throw CancellationError()
            }
            defer { box.clearStream(handle) }

            do {
                try Task.checkCancellation()
                guard await shouldContinue() else { throw CancellationError() }

                if !body.isEmpty {
                    let _: StreamWriteFFIResponse = try await FFIBridge.runBlocking {
                        try FFIBridge.callRawBytes(body) { ptr, len in
                            spl_stream_write(handle, ptr, len)
                        }
                    }
                }
                try Task.checkCancellation()
                guard await shouldContinue() else { throw CancellationError() }

                let _: StreamFinishWriteFFIResponse = try await FFIBridge.runBlocking {
                    try FFIBridge.callUnit { spl_stream_finish_write(handle) }
                }

                var finalStatus: Int?
                var finalHeaders: [ControlHTTPHeader] = []
                var expectedContentLength: Int?
                var responseBody = Data()

                while true {
                    try Task.checkCancellation()
                    guard await shouldContinue() else { throw CancellationError() }

                    let event: StreamReadFFIResponse = try await FFIBridge.runBlocking {
                        try FFIBridge.callUnit { spl_stream_read(handle) }
                    }
                    switch event.kind {
                    case "head":
                        guard let status = event.status else {
                            throw ControlRequestError.invalidHTTP
                        }
                        if (100...199).contains(status) {
                            continue
                        }
                        let rawHeaders = (event.headers ?? []).compactMap { pair -> ControlHTTPHeader? in
                            guard pair.count == 2 else { return nil }
                            return ControlHTTPHeader(name: pair[0], value: pair[1])
                        }
                        // Enforce strict HTTP/1.x framing:
                        // reject Transfer-Encoding, duplicate/missing/invalid Content-Length,
                        // and oversize declared lengths.
                        let transferEncodings = rawHeaders.filter { $0.name.lowercased() == "transfer-encoding" }
                        guard transferEncodings.isEmpty else {
                            throw ControlRequestError.invalidHTTP
                        }
                        let contentLengths = rawHeaders.filter { $0.name.lowercased() == "content-length" }
                        guard contentLengths.count <= 1 else {
                            throw ControlRequestError.invalidHTTP
                        }
                        if status == 204 || status == 304 {
                            expectedContentLength = 0
                        } else {
                            guard let rawLength = contentLengths.first?.value.trimmingCharacters(in: .whitespaces),
                                  !rawLength.isEmpty,
                                  rawLength.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                                  let length = Int(rawLength) else {
                                throw ControlRequestError.invalidHTTP
                            }
                            guard length <= maxResponseBytes else {
                                throw ControlRequestError.responseTooLarge
                            }
                            expectedContentLength = length
                        }
                        finalStatus = status
                        finalHeaders = rawHeaders

                    case "chunk":
                        guard let b64 = event.dataB64, let decoded = Data(base64Encoded: b64) else {
                            throw ControlRequestError.invalidHTTP
                        }
                        if responseBody.count + decoded.count > maxResponseBytes {
                            throw ControlRequestError.responseTooLarge
                        }
                        responseBody.append(decoded)

                    case "trailers":
                        // Chunked trailers are disallowed under strict Content-Length framing.
                        throw ControlRequestError.invalidHTTP

                    case "complete":
                        guard let status = finalStatus else {
                            throw ControlRequestError.invalidHTTP
                        }
                        if let expected = expectedContentLength, responseBody.count != expected {
                            throw ControlRequestError.invalidHTTP
                        }
                        return ControlHTTPResponse(
                            status: status,
                            headers: finalHeaders,
                            body: responseBody
                        )

                    default:
                        throw ControlRequestError.invalidHTTP
                    }
                }
            } catch let error as SPLFFIError {
                _ = try? FFIBridge.callUnit { spl_stream_cancel(handle) } as StreamCancelFFIResponse
                if Task.isCancelled || error.code == "cancelled" {
                    throw CancellationError()
                }
                if error.code == "protocol" {
                    throw ControlRequestError.invalidHTTP
                }
                throw SessionError.transportFailed(error.description)
            } catch {
                _ = try? FFIBridge.callUnit { spl_stream_cancel(handle) } as StreamCancelFFIResponse
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }
        } onCancel: {
            box.cancelInFlight()
        }
    }

    public func disconnect() async {
        if let existing = disconnectTask {
            await existing.value
            return
        }
        let task = Task {
            await self.performDisconnect()
        }
        disconnectTask = task
        await task.value
    }

    private func performDisconnect() async {
        guard !isDisconnected else { return }
        isDisconnected = true
        let pump = eventPumpTask
        eventPumpTask = nil
        onPeerStreamReset = nil

        // Preserve exact teardown order: stop_bridge -> shutdown (wakes wait_events) -> await pump -> final poll_events drain -> destroy.
        if let sid = handleBox.takeSessionForDestroy() {
            _ = try? await FFIBridge.runBlocking {
                _ = try? FFIBridge.callUnit { spl_session_stop_bridge(sid) } as AckFFIResponse
                _ = try? FFIBridge.callUnit { spl_session_shutdown(sid) } as AckFFIResponse
            }
            await pump?.value
            await drainEvents(sessionID: sid, handleStateChanges: false)
            _ = try? await FFIBridge.runBlocking {
                _ = try? FFIBridge.callUnit { spl_session_destroy(sid) } as AckFFIResponse
            }
        } else {
            pump?.cancel()
        }

        activeVia = nil
        connectionMode = nil
        connectionModeContinuation.yield(nil)
        stateContinuation.yield(.disconnected)
        stateContinuation.finish()
        connectionModeContinuation.finish()
        sightingsContinuation.finish()
        finishAttemptUpdates()
    }

    // MARK: - Event Pump & Final Drain

    /// Runs `spl_session_connect` off the cooperative pool with immediate
    /// Swift-side cancellation wake-up so a stalled TCP/TLS handshake unblocks
    /// callers in milliseconds while deferred shutdown+destroy prevents leaks.
    private static func runCancellableConnect(
        sessionID: UInt64,
        request: SessionConnectFFIRequest,
        box: SessionHandleBox
    ) async throws -> SessionConnectFFIResponse {
        try Task.checkCancellation()
        let resumeState = OSAllocatedUnfairLock<CheckedContinuation<SessionConnectFFIResponse, any Error>?>(initialState: nil)
        let settled = OSAllocatedUnfairLock(initialState: false)

        @Sendable func finish(_ result: Result<SessionConnectFFIResponse, any Error>) {
            let cont: CheckedContinuation<SessionConnectFFIResponse, any Error>? = settled.withLock { done in
                guard !done else { return nil }
                done = true
                return resumeState.withLock { c in
                    let taken = c
                    c = nil
                    return taken
                }
            }
            cont?.resume(with: result)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let alreadyCancelled = settled.withLock { done -> Bool in
                    if done || Task.isCancelled {
                        done = true
                        return true
                    }
                    resumeState.withLock { $0 = continuation }
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                guard box.beginConnect(abort: { finish(.failure(CancellationError())) }) else {
                    finish(.failure(CancellationError()))
                    return
                }
                FFIBridge.dispatchAsync {
                    let result: Result<SessionConnectFFIResponse, any Error>
                    do {
                        let resp: SessionConnectFFIResponse = try FFIBridge.callJSON(request) { ptr, len in
                            spl_session_connect(sessionID, ptr, len)
                        }
                        result = .success(resp)
                    } catch {
                        result = .failure(error)
                    }
                    if let deferredSID = box.endConnect() {
                        _ = try? FFIBridge.callUnit { spl_session_shutdown(deferredSID) } as AckFFIResponse
                        _ = try? FFIBridge.callUnit { spl_session_destroy(deferredSID) } as AckFFIResponse
                    }
                    finish(result)
                }
            }
        } onCancel: {
            box.cancelInFlight()
            finish(.failure(CancellationError()))
        }
    }

    private func startEventPump(
        sessionID: UInt64,
        nextBatch: (@Sendable () async throws -> WaitEventsFFIResponse)? = nil
    ) {
        let fetch = nextBatch ?? { try await SPLSessionFFI.waitEvents(sessionID: sessionID) }
        eventPumpTask?.cancel()
        eventPumpTask = Task { [weak self] in
            while true {
                let batch: WaitEventsFFIResponse
                do {
                    batch = try await fetch()
                } catch {
                    break
                }
                guard let self else { break }
                let keepRunning = await self.applyWaitBatch(batch, sessionID: sessionID)
                if !keepRunning {
                    break
                }
            }
        }
    }

    private struct EventDrainResult {
        var sawTerminalDrop = false
        var sawConnected = false
        var postConnectDrop: PollEventsFFIResponse.Event?
        var lastDropEvent: PollEventsFFIResponse.Event?
    }

    private func applyWaitBatch(_ batch: WaitEventsFFIResponse, sessionID: UInt64) async -> Bool {
        var sawTerminalDrop = false
        for event in batch.events {
            if await handleRustEvent(event, sessionID: sessionID, handleStateChanges: !isDisconnected) {
                sawTerminalDrop = true
            }
        }
        return Self.shouldContinueWaitPump(
            eventCount: batch.events.count,
            closed: batch.closed,
            sawTerminalDrop: sawTerminalDrop
        )
    }

    /// Continue draining while `events` is non-empty even after `closed == true`;
    /// stop once `events` is empty and `closed` is `true` or a terminal drop fired.
    nonisolated static func shouldContinueWaitPump(
        eventCount: Int,
        closed: Bool,
        sawTerminalDrop: Bool
    ) -> Bool {
        guard !sawTerminalDrop else { return false }
        return !(eventCount == 0 && closed)
    }

    /// Exact JSON envelope returned by `spl_session_poll_events` when no events are queued.
    static let emptyPollEventsPayload: StaticString = #"{"ok":true,"value":{"events":[]}}"#

    /// Live-FFI contract seam: creates a real idle Rust session, polls it once through
    /// `FFIBridge.callUnitSkippingExact` using `emptyPollEventsPayload`, and destroys it.
    func pollIdleRustSessionSkippingEmptyForTesting<Resp: Decodable>(
        as _: Resp.Type = Resp.self
    ) throws -> Resp? {
        let (credential, mode, directMax, relayMax) = try buildRustCredential(
            for: [.lan(host: "127.0.0.1", port: 1, scope: "")]
        )
        let keepaliveMS = Self.durationMS(keepaliveInterval)
        let createReq = SessionCreateFFIRequest(
            credential: credential,
            mode: mode,
            maxDirectAttempts: directMax,
            maxRelayAttempts: relayMax,
            autoRefresh: false,
            strictHTTPSRelay: true,
            noRedialOnDrop: true,
            keepalive: KeepaliveFFIRequest(
                intervalMS: keepaliveMS,
                deadlineMS: keepaliveMS,
                missedLimit: UInt32(max(1, policy.keepalive.missedLimit)),
                runOnRelay: policy.keepalive.runsOnRelayPath
            ),
            initialRefusals: InitialRefusalsFFIRequest(refusals: 0, lastCountedUnixMS: nil, stop: nil),
            nowUnixMS: Int64(Date().timeIntervalSince1970 * 1000),
            directVerdictTimeoutMS: Self.durationMS(policy.race.directConnectTimeout),
            relayVerdictTimeoutMS: Self.durationMS(policy.race.relayOpenTimeout)
        )
        let created: SessionCreateFFIResponse = try FFIBridge.callJSON(createReq, spl_session_create)
        defer {
            _ = try? FFIBridge.callUnit { spl_session_destroy(created.sessionID) } as AckFFIResponse
        }
        return try FFIBridge.callUnitSkippingExact(
            emptyPayload: Self.emptyPollEventsPayload,
            { spl_session_poll_events(created.sessionID, 256) }
        )
    }

    /// Live-FFI contract seam: checks short timeout (`closed == false`), starts the
    /// blocking wait pump (`UInt64.max`), runs two concurrent `disconnect()` calls,
    /// and verifies the pump wakes promptly and `not_found` is returned post-destroy.
    func waitEventsShutdownWakeupForTesting() async throws -> (
        timedOutClosed: Bool,
        wakeupClosed: Bool,
        postShutdownClosed: Bool,
        elapsed: Duration,
        sawFailed: Bool,
        postDestroyNotFound: Bool
    ) {
        func createIdleSession() throws -> UInt64 {
            let (credential, mode, directMax, relayMax) = try buildRustCredential(
                for: [.lan(host: "127.0.0.1", port: 1, scope: "")]
            )
            let keepaliveMS = Self.durationMS(keepaliveInterval)
            let createReq = SessionCreateFFIRequest(
                credential: credential,
                mode: mode,
                maxDirectAttempts: directMax,
                maxRelayAttempts: relayMax,
                autoRefresh: false,
                strictHTTPSRelay: true,
                noRedialOnDrop: true,
                keepalive: KeepaliveFFIRequest(
                    intervalMS: keepaliveMS,
                    deadlineMS: keepaliveMS,
                    missedLimit: UInt32(max(1, policy.keepalive.missedLimit)),
                    runOnRelay: policy.keepalive.runsOnRelayPath
                ),
                initialRefusals: InitialRefusalsFFIRequest(refusals: 0, lastCountedUnixMS: nil, stop: nil),
                nowUnixMS: Int64(Date().timeIntervalSince1970 * 1000),
                directVerdictTimeoutMS: Self.durationMS(policy.race.directConnectTimeout),
                relayVerdictTimeoutMS: Self.durationMS(policy.race.relayOpenTimeout)
            )
            let created: SessionCreateFFIResponse = try FFIBridge.callJSON(createReq, spl_session_create)
            return created.sessionID
        }

        // Direct FFI check: timeout (closed == false), UInt64.max shutdown wakeup (closed == true),
        // post-shutdown before destroy (closed == true), and post-destroy (not_found).
        let directSID = try createIdleSession()
        let timedOut: WaitEventsFFIResponse = try await FFIBridge.runBlocking {
            try FFIBridge.callUnit { spl_session_wait_events(directSID, 8, 15) }
        }
        let waiter = Task<WaitEventsFFIResponse, Error> {
            try await FFIBridge.runBlocking {
                try FFIBridge.callUnit { spl_session_wait_events(directSID, 8, UInt64.max) }
            }
        }
        try? await Task.sleep(for: .milliseconds(25))
        _ = try await FFIBridge.runBlocking { SPLSessionFFI.shutdownSync(directSID) }
        let woken = try await waiter.value
        let postShutdown: WaitEventsFFIResponse = try await FFIBridge.runBlocking {
            try FFIBridge.callUnit { spl_session_wait_events(directSID, 8, 5) }
        }
        _ = try await FFIBridge.runBlocking { SPLSessionFFI.destroySync(directSID) }

        // Pump + concurrent disconnect() wakeup check.
        let sid = try createIdleSession()
        guard handleBox.installSession(sid) else {
            throw CancellationError()
        }
        startEventPump(sessionID: sid)
        try? await Task.sleep(for: .milliseconds(30))
        let observer = Task<[TunnelState], Never> { [stateStream] in
            var states: [TunnelState] = []
            for await state in stateStream {
                states.append(state)
            }
            return states
        }
        let clock = ContinuousClock()
        let start = clock.now
        async let first: Void = disconnect()
        async let second: Void = disconnect()
        _ = await (first, second)
        let elapsed = clock.now - start
        let states = await observer.value
        let sawFailed = states.contains {
            if case .failed = $0 { return true }
            return false
        }
        let postDestroyNotFound: Bool
        do {
            let _: WaitEventsFFIResponse = try FFIBridge.callUnit { spl_session_wait_events(sid, 8, 5) }
            postDestroyNotFound = false
        } catch let err as SPLFFIError {
            postDestroyNotFound = err.code == "not_found"
        }
        return (timedOut.closed, woken.closed, postShutdown.closed, elapsed, sawFailed, postDestroyNotFound)
    }

    /// Drives the production `startEventPump` loop with synthetic batches to verify draining
    /// across >256 events while `closed == true` and stopping on the first empty closed batch.
    func drainSyntheticWaitBatchesForTesting(batchCounts: [(count: Int, closed: Bool)]) async -> (
        resetsDelivered: Int,
        batchesRead: Int
    ) {
        let resetEvent = try! JSONDecoder().decode(
            PollEventsFFIResponse.Event.self,
            from: Data(#"{"type":"peer_stream_reset","reason":"cancel","code":0}"#.utf8)
        )
        let batches = batchCounts.map { spec in
            WaitEventsFFIResponse(events: Array(repeating: resetEvent, count: spec.count), closed: spec.closed)
        }
        let cursor = OSAllocatedUnfairLock(initialState: 0)
        let delivered = OSAllocatedUnfairLock(initialState: 0)
        onPeerStreamReset = { _ in delivered.withLock { $0 += 1 } }
        startEventPump(sessionID: 0) {
            let idx = cursor.withLock { i -> Int in
                let current = i
                i += 1
                return current
            }
            guard idx < batches.count else { throw CancellationError() }
            return batches[idx]
        }
        await eventPumpTask?.value
        eventPumpTask = nil
        onPeerStreamReset = nil
        return (delivered.withLock { $0 }, min(cursor.withLock { $0 }, batches.count))
    }

    /// Deterministically suspends inside `classifyAndRecordStateDrop`, runs `disconnect()`,
    /// resumes classification, and returns the count of `.failed` yields emitted past the
    /// post-await `!isDisconnected` guard.
    func disconnectRacingStateDropForTesting() async -> Int {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        beforeClassifyStateDropForTesting = {
            entered.signal()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    release.wait()
                    cont.resume()
                }
            }
        }
        let dropEvent = try! JSONDecoder().decode(
            PollEventsFFIResponse.Event.self,
            from: Data(#"{"type":"state_changed","connected":false}"#.utf8)
        )
        let handleTask = Task {
            _ = await self.handleRustEvent(dropEvent, sessionID: 0, handleStateChanges: true)
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                entered.wait()
                cont.resume()
            }
        }
        await disconnect()
        release.signal()
        await handleTask.value
        beforeClassifyStateDropForTesting = nil
        return emittedStateDropCountForTesting
    }

    @discardableResult
    private func drainEvents(sessionID: UInt64, handleStateChanges: Bool) async -> EventDrainResult {
        var result = EventDrainResult()
        while true {
            // `spl_session_poll_events` only locks the session registry and the bounded
            // in-memory event queue (`VecDeque::drain`); it never performs I/O or awaits,
            // so polling directly on the actor avoids 600 GCD thread hops/min while idle.
            guard let polled: PollEventsFFIResponse = try? FFIBridge.callUnitSkippingExact(
                emptyPayload: Self.emptyPollEventsPayload,
                { spl_session_poll_events(sessionID, 256) }
            ) else {
                break
            }
            if polled.events.isEmpty {
                break
            }
            for event in polled.events {
                if event.type == "state_changed" {
                    if event.connected == true {
                        result.sawConnected = true
                        result.postConnectDrop = nil
                    } else if event.connected == false {
                        result.lastDropEvent = event
                        if result.sawConnected {
                            result.postConnectDrop = event
                        }
                    }
                }
                if await handleRustEvent(event, sessionID: sessionID, handleStateChanges: handleStateChanges) {
                    result.sawTerminalDrop = true
                }
            }
            if polled.events.count < 256 {
                break
            }
        }
        return result
    }

    private func fetchSessionStatus(sessionID: UInt64) async -> SessionStatusFFIResponse? {
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        return try? await FFIBridge.runBlocking {
            try FFIBridge.callUnit { spl_session_status(sessionID, nowMS) }
        }
    }

    private func classifyAndRecordStateDrop(
        _ event: PollEventsFFIResponse.Event?,
        sessionID: UInt64,
        prefetchedStatus: SessionStatusFFIResponse? = nil
    ) async -> SessionError {
        if let hook = beforeClassifyStateDropForTesting {
            await hook()
        }
        if event?.terminalReason == "tls_access_denied" {
            _ = await refusals.record(.accessDenied)
            return .revoked
        }
        if event?.terminalReason == "refusals_exhausted" {
            await refusals.recordRefusalsExhausted()
            return .refusalsExhausted
        }
        let status: SessionStatusFFIResponse?
        if let prefetchedStatus {
            status = prefetchedStatus
        } else {
            status = await fetchSessionStatus(sessionID: sessionID)
        }
        // Note: spl-rust v0.21.0 reports post-connect keepalive expiry and clean peer close
        // as generic carrier termination ("unreachable"/nil) rather than dedicated codes;
        // TunnelManager reconnects identically on .transportFailed.
        if let lastFailure = status?.lastFailure {
            switch lastFailure {
            case "tls_access_denied":
                _ = await refusals.record(.accessDenied)
                return .revoked
            case "tls_certificate_unknown":
                return .certificateUnknown
            case "tls_refused":
                let stop = await refusals.record(.refused)
                return stop?.sessionError ?? .refused
            case "refusals_exhausted":
                await refusals.recordRefusalsExhausted()
                return .refusalsExhausted
            case "unknown_journal":
                return .unknownJournal
            default:
                return .transportFailed("carrier terminated")
            }
        }
        return .transportFailed("carrier closed")
    }

    private func handleRustEvent(
        _ event: PollEventsFFIResponse.Event,
        sessionID: UInt64,
        handleStateChanges: Bool
    ) async -> Bool {
        switch event.type {
        case "attempt_event":
            emitAttemptEvent(event)
            return false

        case "unknown_journal":
            let via = resolveSightingVia(address: event.address)
            emitSighting(UnknownJournalSighting(dialled: via, claimedJournalID: event.jid))
            return false

        case "peer_stream_reset":
            let reason = ResetReason.fromRust(reason: event.reason, code: event.code)
            onPeerStreamReset?(reason)
            return false

        case "state_changed":
            // Only the post-connect event pump handles carrier-drop state transitions.
            // During connect(), connect() itself inspects post-connect drops/status on
            // the success path and owns error mapping on failure paths so
            // ConnectWindowTerminalSignal cannot race and skip Keychain refusal writes.
            guard handleStateChanges else { return false }
            guard event.connected == false else { return false }
            if isDisconnected { return true }
            let mapped = await classifyAndRecordStateDrop(event, sessionID: sessionID)
            guard !isDisconnected else { return true }
            emittedStateDropCountForTesting += 1
            stateContinuation.yield(.failed(mapped))
            return true

        default:
            return false
        }
    }

    private func attemptRoute(forOrdinal idx: Int, isRelay: Bool) -> TunnelAttemptRoute {
        if idx < sortedEndpoints.count {
            switch sortedEndpoints[idx] {
            case .relay:
                return .relay
            case .lan(_, _, _, let unpinned):
                return unpinned ? .directUnpinned : .directPinned
            }
        }
        return isRelay ? .relay : .directPinned
    }

    private func emitAttemptEvent(_ event: PollEventsFFIResponse.Event) {
        guard !attemptUpdatesFinished else { return }
        let isRelay = event.route == "relay"
        let idx = matchingSortedOrdinals(
            isRelay: isRelay,
            endpoint: event.endpoint,
            fallbackOrdinal: event.ordinal ?? 0
        ).first ?? 0
        let route = attemptRoute(forOrdinal: idx, isRelay: isRelay)
        if startedAttemptOrdinals.insert(idx).inserted {
            attemptUpdatesContinuation.yield(TunnelAttemptEvent(route: route, ordinal: idx, phase: .started))
        }
        if let failureClass = event.failureClass {
            let mapped = Self.mapFailureClass(failureClass, relayClose: event.relayClose, relayStatus: event.relayStatus)
            terminalAttemptOrdinals.insert(idx)
            attemptUpdatesContinuation.yield(TunnelAttemptEvent(route: route, ordinal: idx, phase: .failed(mapped, elapsedMilliseconds: 0)))
        } else if transportReadyAttemptOrdinals.insert(idx).inserted {
            // Do not emit .selected until connect() finishes verdict verification.
            attemptUpdatesContinuation.yield(TunnelAttemptEvent(route: route, ordinal: idx, phase: .transportReady(elapsedMilliseconds: 0)))
        }
    }

    private func emitSelectedAttempt(route: String, endpoint: String?) {
        guard !attemptUpdatesFinished else { return }
        let isRelay = route == "relay"
        let winnerIdx = matchingSortedOrdinals(
            isRelay: isRelay,
            endpoint: endpoint,
            fallbackOrdinal: 0
        ).first ?? 0
        let attemptRoute = attemptRoute(forOrdinal: winnerIdx, isRelay: isRelay)
        if startedAttemptOrdinals.insert(winnerIdx).inserted {
            attemptUpdatesContinuation.yield(TunnelAttemptEvent(route: attemptRoute, ordinal: winnerIdx, phase: .started))
        }
        if transportReadyAttemptOrdinals.insert(winnerIdx).inserted {
            attemptUpdatesContinuation.yield(TunnelAttemptEvent(route: attemptRoute, ordinal: winnerIdx, phase: .transportReady(elapsedMilliseconds: 0)))
        }
        terminalAttemptOrdinals.insert(winnerIdx)
        attemptUpdatesContinuation.yield(TunnelAttemptEvent(route: attemptRoute, ordinal: winnerIdx, phase: .selected(elapsedMilliseconds: 0)))
    }

    private func finishAttemptUpdates() {
        guard !attemptUpdatesFinished else { return }
        // Close out any started-but-unterminated attempt ordinals so TunnelManager
        // never records unfinished candidate telemetry on cancellation or race loss.
        for idx in startedAttemptOrdinals.subtracting(terminalAttemptOrdinals).sorted() {
            let isRelay: Bool
            if idx < sortedEndpoints.count, case .relay = sortedEndpoints[idx] {
                isRelay = true
            } else {
                isRelay = false
            }
            let route = attemptRoute(forOrdinal: idx, isRelay: isRelay)
            attemptUpdatesContinuation.yield(TunnelAttemptEvent(route: route, ordinal: idx, phase: .cancelled(elapsedMilliseconds: 0)))
        }
        attemptUpdatesFinished = true
        attemptUpdatesContinuation.finish()
    }

    private func matchingSortedOrdinals(isRelay: Bool, endpoint: String?, fallbackOrdinal: Int) -> [Int] {
        if isRelay {
            let indices = sortedEndpoints.enumerated().compactMap { idx, ep -> Int? in
                if case .relay = ep { return idx }
                return nil
            }
            if !indices.isEmpty { return indices }
        } else if let endpoint, let (host, port) = Self.parseHostPort(endpoint) {
            let indices = sortedEndpoints.enumerated().compactMap { idx, ep -> Int? in
                if case .lan(let h, let p, _, _) = ep, h == host && p == port { return idx }
                return nil
            }
            if !indices.isEmpty { return indices }
        }
        return [min(fallbackOrdinal, max(0, sortedEndpoints.count - 1))]
    }

    private func emitSighting(_ sighting: UnknownJournalSighting) {
        let key = "\(sighting.dialled)|\(sighting.claimedJournalID ?? "")"
        if emittedSightings.insert(key).inserted {
            sightingsContinuation.yield(sighting)
        }
    }

    // MARK: - Credential Construction & Error Mapping

    private func buildRustCredential(
        for sorted: [TransportEndpoint]
    ) throws -> (credential: RustCredential, mode: String, directMax: Int, relayMax: Int) {
        guard !pairing.isKeyed else {
            throw SessionError.tlsFailed("keyed pairing requires keyed session")
        }
        var directEndpoints: [RustEndpointAddr] = []
        var seenDirect: Set<String> = []
        var relayCandidate: (origin: String, instanceID: String, token: String)?

        for endpoint in sorted {
            switch endpoint {
            case .lan(let host, let port, _, _):
                guard let u16 = UInt16(exactly: port) else { continue }
                let key = "\(host):\(u16)"
                if seenDirect.insert(key).inserted {
                    directEndpoints.append(RustEndpointAddr(host: host, port: u16))
                }
            case .relay(let url, let instanceID, let token):
                if relayCandidate == nil,
                   let canonical = try? RelayEndpoint(url).canonicalHTTPSOrigin() {
                    relayCandidate = (canonical.absoluteString, instanceID, token)
                }
            }
        }

        let caBlocks: [String]
        let caFPPrefix: [UInt8]
        do {
            caBlocks = try CertChain.splitPEMCertificates(pairing.caChainPEM)
            guard let headCA = caBlocks.first else {
                throw SessionError.tlsFailed("empty CA chain")
            }
            caFPPrefix = try CertChain.sha256DigestBytes(ofCertificatePEM: headCA)
        } catch let err as SessionError {
            throw err
        } catch {
            throw SessionError.tlsFailed("invalid CA chain PEM")
        }

        let mode: String
        let directMax: Int
        let relayMax: Int
        switch (!directEndpoints.isEmpty, relayCandidate != nil) {
        case (true, true):
            mode = "auto"
            directMax = 1
            relayMax = 1
        case (true, false):
            mode = "direct_only"
            directMax = 1
            relayMax = 0
        case (false, true):
            mode = "relay_only"
            directMax = 0
            relayMax = 1
        case (false, false):
            throw SessionError.unreachable
        }

        let credential = RustCredential(
            clientKeyPEM: pairing.clientKeyPEM,
            clientCertPEM: pairing.clientCertPEM,
            caChainPEM: caBlocks,
            caFPPrefix: caFPPrefix,
            instanceID: relayCandidate?.instanceID ?? pairing.instanceID,
            homeLabel: pairing.homeLabel,
            endpoints: directEndpoints,
            homeAttestation: nil,
            localEndpoints: nil,
            relayOrigin: relayCandidate?.origin,
            deviceToken: relayCandidate?.token,
            deviceTokenExpiresAt: nil
        )
        return (credential, mode, directMax, relayMax)
    }

    private func mapConnectErrorAndRecordRefusal(_ error: SPLFFIError) async -> SessionError {
        if error.alertCode == 49
            || error.failure == "tls_access_denied"
            || error.code == "tls_access_denied" {
            _ = await refusals.record(.accessDenied)
            return .revoked
        }
        if error.alertCode == 46
            || error.failure == "tls_certificate_unknown"
            || error.code == "tls_certificate_unknown" {
            return .certificateUnknown
        }
        if error.failure == "refusals_exhausted" || error.code == "refusals_exhausted" {
            await refusals.recordRefusalsExhausted()
            return .refusalsExhausted
        }
        if error.failure == "tls_refused" || error.code == "tls_refused" {
            if let stop = await refusals.record(.refused) {
                return stop.sessionError
            }
            return .refused
        }
        if error.failure == "unknown_journal" || error.code == "unknown_journal" {
            if let uj = error.unknownJournal {
                let via = resolveSightingVia(address: uj.address)
                emitSighting(UnknownJournalSighting(dialled: via, claimedJournalID: uj.jid))
            }
            return .unknownJournal
        }
        if error.relayError == "unauthorized"
            || error.relayWSClose == 4401
            || error.relayUpgradeStatus == 401
            || error.code == "relay_unauthorized" {
            return .authRefreshRequired
        }
        if error.relayError == "unpaid"
            || error.relayWSClose == 4402
            || error.relayUpgradeStatus == 402
            || error.relayUpgradeStatus == 403
            || error.code == "relay_unpaid" {
            return .notEntitled
        }
        if error.code == "tls" || error.code == "crypto" {
            return .tlsFailed(error.description)
        }
        if error.code == "not_found" || error.code == "carrier_closed" {
            return .notConnected
        }
        switch error.code {
        case "no_endpoint", "unreachable", "timed_out", "io",
             "relay_home_offline", "relay_stalled", "relay_unknown_instance",
             "relay_upgrade_rejected", "relay_abnormal", "relay_overflow",
             "relay_home_listen_connection", "relay_home_configuration":
            return .unreachable
        default:
            if error.code.hasPrefix("relay_home_tunnel_http_") {
                return .unreachable
            }
            return .transportFailed(error.description)
        }
    }

    private func resolveConnectedVia(
        route: String,
        endpoint: String?,
        sorted: [TransportEndpoint]
    ) -> ConnectedVia {
        if route == "relay" {
            if let endpoint, let url = URL(string: endpoint) {
                return .relay(endpoint: url)
            }
            if let firstRelay = sorted.first(where: { if case .relay = $0 { return true }; return false }) {
                return firstRelay.connectedVia
            }
            return .relay(endpoint: URL(string: pairing.relayEndpoint) ?? RelayOrigin.wellKnownDefault)
        }
        if let endpoint, let (host, port) = Self.parseHostPort(endpoint) {
            return .lanDirect(host: host, port: port)
        }
        if let firstLAN = sorted.first(where: \.isDirect) {
            return firstLAN.connectedVia
        }
        return .lanDirect(host: "127.0.0.1", port: 0)
    }

    private func resolveSightingVia(address: String?) -> ConnectedVia {
        if let address {
            if address.hasPrefix("https://") || address.hasPrefix("wss://"),
               let url = URL(string: address) {
                return .relay(endpoint: url)
            }
            if let (host, port) = Self.parseHostPort(address) {
                return .lanDirect(host: host, port: port)
            }
        }
        return sortedEndpoints.first?.connectedVia ?? .lanDirect(host: "127.0.0.1", port: 0)
    }

    private static func parseHostPort(_ endpoint: String) -> (String, Int)? {
        if endpoint.hasPrefix("["), let close = endpoint.firstIndex(of: "]") {
            let host = String(endpoint[endpoint.index(after: endpoint.startIndex)..<close])
            let rest = endpoint[endpoint.index(after: close)...]
            if rest.hasPrefix(":"), let port = Int(rest.dropFirst()) {
                return (host, port)
            }
            return nil
        }
        guard let colon = endpoint.lastIndex(of: ":"),
              let port = Int(endpoint[endpoint.index(after: colon)...]) else {
            return nil
        }
        return (String(endpoint[..<colon]), port)
    }

    private static func mapFailureClass(
        _ raw: String,
        relayClose: UInt16?,
        relayStatus: UInt16?
    ) -> TunnelAttemptFailureClass {
        if relayClose == 4401 || relayStatus == 401 || raw == "relay_unauthorized" {
            return .authRefreshRequired
        }
        if relayClose == 4402 || relayStatus == 402 || relayStatus == 403 || raw == "relay_unpaid" {
            return .notEntitled
        }
        switch raw {
        case "tls_access_denied": return .revoked
        case "tls_certificate_unknown": return .certificateUnknown
        case "tls_refused": return .refused
        case "unknown_journal": return .unknownJournal
        case "refusals_exhausted": return .refusalsExhausted
        case "tls": return .tls
        case "io", "unreachable", "timed_out", "no_endpoint",
             "relay_home_offline", "relay_stalled", "relay_unknown_instance",
             "relay_upgrade_rejected", "relay_abnormal":
            return .unreachable
        case "mux", "http": return .transport
        default: return .other
        }
    }

    private static func durationMS(_ duration: Duration) -> UInt64 {
        let c = duration.components
        let ms = Int64(c.seconds) * 1_000 + Int64(c.attoseconds / 1_000_000_000_000_000)
        return UInt64(max(1, ms))
    }
}

enum TunnelStateLogDescription {
    static func describe(_ state: TunnelState) -> String {
        switch state {
        case .disconnected:
            return "disconnected"
        case .connecting(let candidates):
            return "connecting candidates=\(describe(candidates))"
        case .tlsHandshaking(let via):
            return "tls_handshaking via=\(describe(via))"
        case .awaitingBroker(let via):
            return "awaiting_broker via=\(describe(via))"
        case .connected(let via):
            return "connected via=\(describe(via))"
        case .failed(let error):
            return "failed error=\(describe(error))"
        }
    }

    static func describe(_ candidates: [ConnectedVia]) -> String {
        candidates.map { describe($0) }.joined(separator: ", ")
    }

    static func describe(_ via: ConnectedVia) -> String {
        switch via {
        case .lanDirect(let host, let port):
            return "lan \(host):\(port)"
        case .relay(let endpoint):
            let scheme = endpoint.scheme ?? "unknown"
            let host = endpoint.host ?? "unknown"
            let port = endpoint.port.map(String.init) ?? "default"
            return "relay \(scheme)://\(host):\(port)"
        }
    }

    static func describe(_ error: SessionError) -> String {
        switch error {
        case .unreachable: return "unreachable"
        case .tlsFailed: return "tlsFailed"
        case .revoked: return "revoked"
        case .refused: return "refused"
        case .certificateUnknown: return "certificateUnknown"
        case .unknownJournal: return "unknownJournal"
        case .refusalsExhausted: return "refusalsExhausted"
        case .authRefreshRequired: return "authRefreshRequired"
        case .notEntitled: return "notEntitled"
        case .notConnected: return "notConnected"
        case .directKeepaliveMissed: return "directKeepaliveMissed"
        case .relayKeepaliveMissed: return "relayKeepaliveMissed"
        case .transportFailed(let reason): return "transportFailed(\(reason))"
        case .inboundClosed(let fault): return "inboundClosed(fault=\(fault ?? "nil"))"
        }
    }
}
