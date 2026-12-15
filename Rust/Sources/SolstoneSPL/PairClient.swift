// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Network
import os
import SolstoneRust

private let pairLog = SPLLogging.logger(for: .pair)

public enum PairError: Error, Equatable, Sendable {
    case csrBuildFailed
    case lanRequestFailed(underlying: (any Error & Sendable)?)
    case lanCAFingerprintMismatch
    case lanResponseInvalid(status: Int?)
    case lanClosedBeforeResponse
    case nonceExpired
    case pairingWindowClosed
    case lanCandidatesExhausted(sawCAFingerprintMismatch: Bool)
    case relayRequestFailed(underlying: (any Error & Sendable)?)
    case relayResponseInvalid(status: Int?)
    case relayInstanceMismatch
    case relayAccessInvalid
    case attestationRejected(status: Int)
    case directAddressNotLocal
    case directInstanceMismatch
    case localNetworkDenied

    var statusCode: Int? {
        switch self {
        case .lanResponseInvalid(let status),
             .relayResponseInvalid(let status):
            return status
        case .attestationRejected(let status):
            return status
        default:
            return nil
        }
    }

    public static func == (lhs: PairError, rhs: PairError) -> Bool {
        switch (lhs, rhs) {
        case (.csrBuildFailed, .csrBuildFailed),
             (.lanRequestFailed, .lanRequestFailed),
             (.lanCAFingerprintMismatch, .lanCAFingerprintMismatch),
             (.lanClosedBeforeResponse, .lanClosedBeforeResponse),
             (.nonceExpired, .nonceExpired),
             (.pairingWindowClosed, .pairingWindowClosed),
             (.relayRequestFailed, .relayRequestFailed),
             (.relayInstanceMismatch, .relayInstanceMismatch),
             (.relayAccessInvalid, .relayAccessInvalid),
             (.directAddressNotLocal, .directAddressNotLocal),
             (.directInstanceMismatch, .directInstanceMismatch),
             (.localNetworkDenied, .localNetworkDenied):
            return true
        case (.lanCandidatesExhausted(let lhsSawCA), .lanCandidatesExhausted(let rhsSawCA)):
            return lhsSawCA == rhsSawCA
        case (.lanResponseInvalid(let lhsStatus), .lanResponseInvalid(let rhsStatus)):
            return lhsStatus == rhsStatus
        case (.relayResponseInvalid(let lhsStatus), .relayResponseInvalid(let rhsStatus)):
            return lhsStatus == rhsStatus
        case (.attestationRejected(let lhsStatus), .attestationRejected(let rhsStatus)):
            return lhsStatus == rhsStatus
        default:
            return false
        }
    }
}

// MARK: - Rust FFI DTOs for `spl_pair_start` / `spl_pair_cancel`

struct PairStartDirectCandidateRequest: Encodable, Sendable {
    let host: String
    let port: UInt16
}

struct PairStartDirectParamsRequest: Encodable, Sendable {
    let candidates: [PairStartDirectCandidateRequest]
    let nonceHex: String
    let caFPPrefixHex: String

    private enum CodingKeys: String, CodingKey {
        case candidates
        case nonceHex = "nonce_hex"
        case caFPPrefixHex = "ca_fp_prefix_hex"
    }
}

struct PairStartRelayParamsRequest: Encodable, Sendable {
    let sHex: String
    let caFPSPKIHex: String
    let relayOrigin: String

    private enum CodingKeys: String, CodingKey {
        case sHex = "s_hex"
        case caFPSPKIHex = "ca_fp_spki_hex"
        case relayOrigin = "relay_origin"
    }
}

struct PairStartRequest: Encodable, Sendable {
    let opID: UInt64
    let direct: PairStartDirectParamsRequest?
    let relay: PairStartRelayParamsRequest?
    let deviceLabel: String
    let additionalFields: [String: String]
    let staggerMS: UInt64?
    let strictHTTPS: Bool
    let skipEnroll: Bool

    private enum CodingKeys: String, CodingKey {
        case opID = "op_id"
        case direct
        case relay
        case deviceLabel = "device_label"
        case additionalFields = "additional_fields"
        case staggerMS = "stagger_ms"
        case strictHTTPS = "strict_https"
        case skipEnroll = "skip_enroll"
    }
}

struct PairStartResponse: Decodable, Sendable {
    let opID: UInt64
    let kind: String
    let credential: RustCredential
    let winningEndpoint: RustEndpointAddr?
    let pairStatus: Int
    let relayAccessRejected: String?
    let enrollStatus: Int?
    let enrollError: PairEnrollErrorSummary?

    struct PairEnrollErrorSummary: Decodable, Sendable {
        let code: String
    }

    private enum CodingKeys: String, CodingKey {
        case opID = "op_id"
        case kind, credential
        case winningEndpoint = "winning_endpoint"
        case pairStatus = "pair_status"
        case relayAccessRejected = "relay_access_rejected"
        case enrollStatus = "enroll_status"
        case enrollError = "enroll_error"
    }
}

private struct PairCancelResponse: Decodable {
    let cancelled: Bool
}

private enum PairOpIDGenerator {
    // High bit set so explicit client op_ids never collide with Rust's auto counter.
    private static let state = OSAllocatedUnfairLock(initialState: UInt64(1) << 62)

    static func next() -> UInt64 {
        state.withLock { current in
            current &+= 1
            if current == 0 { current = (UInt64(1) << 62) + 1 }
            return current
        }
    }
}

private final class PairCancelBox: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var finished = false
    }

    let opID: UInt64
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let cancelFn: @Sendable (UInt64) -> Bool

    init(opID: UInt64, cancelFn: @escaping @Sendable (UInt64) -> Bool) {
        self.opID = opID
        self.cancelFn = cancelFn
    }

    var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    func markFinished() {
        state.withLock { $0.finished = true }
    }

    func cancel() {
        let shouldFire = state.withLock { s -> Bool in
            s.cancelled = true
            return !s.finished
        }
        guard shouldFire else { return }
        if !cancelFn(opID) {
            // Handle the tiny race where `onCancel` ran before `spl_pair_start`
            // registered `opID` on the worker queue.
            let delays: [DispatchTimeInterval] = [.milliseconds(20), .milliseconds(100)]
            for delay in delays {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    let stillRunning = self.state.withLock { !$0.finished }
                    if stillRunning {
                        _ = self.cancelFn(self.opID)
                    }
                }
            }
        }
    }
}

/// Runs a short bounded `NWConnection` probe on iOS after direct candidates exhaust
/// to detect Local Network privacy denial (`NWPath.unsatisfiedReason == .localNetworkDenied`).
enum LocalNetworkDeniedProbe {
    static func isDenied(host: String, port: UInt16) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "app.solstone.spl.local-network-probe", qos: .utility)

        return await withCheckedContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ denied: Bool) {
                let first = settled.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                guard first else { return }
                connection.stateUpdateHandler = nil
                connection.pathUpdateHandler = nil
                connection.cancel()
                continuation.resume(returning: denied)
            }

            connection.pathUpdateHandler = { path in
                if path.unsatisfiedReason == .localNetworkDenied {
                    finish(true)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .waiting(let error):
                    if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                        finish(true)
                    } else if case .dns(let dnsErr) = error, dnsErr == -65570 /* kDNSServiceErr_PolicyDenied */ {
                        finish(true)
                    }
                case .ready, .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(450)) {
                finish(false)
            }
        }
    }
}

/// Pairing ceremony client backed by shared Rust (`spl_pair_start` / `spl_pair_cancel`).
///
/// `pair(...)` returns a verified `StoredPairing` and NEVER writes to Keychain,
/// leaving ownership and mark confirmation (`HeldReplacement`) to `PairFlowCoordinator`.
public struct PairClient: Sendable {
    typealias StartHandler = @Sendable (PairStartRequest) throws -> PairStartResponse
    typealias CancelHandler = @Sendable (UInt64) -> Bool
    typealias LocalNetworkCheck = @Sendable (_ host: String, _ port: UInt16) async -> Bool

    private let clientInfo: SPLClientInfo
    private let startHandler: StartHandler
    private let cancelHandler: CancelHandler
    private let localNetworkCheck: LocalNetworkCheck
    private let directDialStaggerMS: UInt64

    public init(clientInfo: SPLClientInfo) {
        self.init(
            clientInfo: clientInfo,
            startHandler: { req in
                try FFIBridge.callJSON(req, spl_pair_start)
            },
            cancelHandler: { opID in
                let resp: PairCancelResponse? = try? FFIBridge.callUnit {
                    spl_pair_cancel(opID)
                }
                return resp?.cancelled ?? false
            },
            localNetworkCheck: { host, port in
                await LocalNetworkDeniedProbe.isDenied(host: host, port: port)
            },
            directDialStaggerMS: 500
        )
    }

    init(
        clientInfo: SPLClientInfo,
        startHandler: @escaping StartHandler,
        cancelHandler: @escaping CancelHandler = { _ in false },
        localNetworkCheck: @escaping LocalNetworkCheck = { _, _ in false },
        directDialStaggerMS: UInt64 = 500
    ) {
        self.clientInfo = clientInfo
        self.startHandler = startHandler
        self.cancelHandler = cancelHandler
        self.localNetworkCheck = localNetworkCheck
        self.directDialStaggerMS = directDialStaggerMS
    }

    public func pair(
        pairURL: PairURL,
        deviceLabel: String,
        relayEndpoint: URL,
        now: Date = Date(),
        orderCandidates: @Sendable ([PairCandidate]) -> [PairCandidate] = { $0 }
    ) async throws -> StoredPairing {
        guard !deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PairError.csrBuildFailed
        }
        switch pairURL.kind {
        case .direct:
            return try await pairDirect(
                pairURL: pairURL,
                deviceLabel: deviceLabel,
                relayEndpoint: relayEndpoint,
                orderCandidates: orderCandidates
            )
        case .relay:
            return try await pairViaRelay(
                pairURL: pairURL,
                deviceLabel: deviceLabel,
                defaultRelayEndpoint: relayEndpoint
            )
        }
    }

    private func pairDirect(
        pairURL: PairURL,
        deviceLabel: String,
        relayEndpoint: URL,
        orderCandidates: @Sendable ([PairCandidate]) -> [PairCandidate]
    ) async throws -> StoredPairing {
        do {
            try pairURL.admitDirectCandidates()
        } catch {
            pairLog.notice("direct pair candidates rejected reason=\("invalid_candidate", privacy: .public) count=\(pairURL.candidates.count, privacy: .public)")
            throw PairError.directAddressNotLocal
        }
        let canonical = Self.coalesceCandidates(pairURL.candidates)
        let ordered = Self.validatedOrderedCandidates(
            requested: orderCandidates(canonical),
            canonical: canonical
        )
        let opID = PairOpIDGenerator.next()
        var additional: [String: String] = [:]
        if let platform = clientInfo.platform {
            additional["platform"] = platform.rawValue
        }
        let request = PairStartRequest(
            opID: opID,
            direct: PairStartDirectParamsRequest(
                candidates: ordered.map {
                    PairStartDirectCandidateRequest(host: $0.address, port: $0.port)
                },
                nonceHex: CertChain.hex(pairURL.nonceBytes),
                caFPPrefixHex: CertChain.hex(pairURL.caFingerprintBytes)
            ),
            relay: nil,
            deviceLabel: deviceLabel,
            additionalFields: additional,
            staggerMS: directDialStaggerMS,
            strictHTTPS: true,
            skipEnroll: false
        )

        do {
            let resp = try await runCancellablePair(opID: opID, request: request)
            return try Self.makeStoredPairing(
                from: resp,
                defaultRelayEndpoint: relayEndpoint,
                isDirect: true
            )
        } catch let error as SPLFFIError {
            throw await mapDirectError(error, candidates: ordered)
        }
    }

    private func pairViaRelay(
        pairURL: PairURL,
        deviceLabel: String,
        defaultRelayEndpoint: URL
    ) async throws -> StoredPairing {
        let resolvedURL = pairURL.relayOrigin?.resolved(default: defaultRelayEndpoint) ?? defaultRelayEndpoint
        let canonicalOrigin: URL
        do {
            canonicalOrigin = try RelayEndpoint(resolvedURL).canonicalHTTPSOrigin()
        } catch {
            throw PairError.relayResponseInvalid(status: nil)
        }

        let opID = PairOpIDGenerator.next()
        var additional: [String: String] = [:]
        if let platform = clientInfo.platform {
            additional["platform"] = platform.rawValue
        }
        let request = PairStartRequest(
            opID: opID,
            direct: nil,
            relay: PairStartRelayParamsRequest(
                sHex: CertChain.hex(pairURL.sBytes),
                caFPSPKIHex: CertChain.hex(pairURL.caFingerprintBytes),
                relayOrigin: canonicalOrigin.absoluteString
            ),
            deviceLabel: deviceLabel,
            additionalFields: additional,
            staggerMS: nil,
            strictHTTPS: true,
            skipEnroll: false
        )

        do {
            let resp = try await runCancellablePair(opID: opID, request: request)
            return try Self.makeStoredPairing(
                from: resp,
                defaultRelayEndpoint: canonicalOrigin,
                isDirect: false
            )
        } catch let error as SPLFFIError {
            throw Self.mapRelayError(error)
        }
    }

    private func runCancellablePair(
        opID: UInt64,
        request: PairStartRequest
    ) async throws -> PairStartResponse {
        try Task.checkCancellation()
        let box = PairCancelBox(opID: opID, cancelFn: cancelHandler)
        let start = self.startHandler
        return try await withTaskCancellationHandler {
            try await FFIBridge.runBlocking {
                if box.isCancelled {
                    throw CancellationError()
                }
                defer { box.markFinished() }
                return try start(request)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func mapDirectError(_ error: SPLFFIError, candidates: [PairCandidate]) async -> Error {
        if error.code == "cancelled" {
            return CancellationError()
        }
        if error.code == "crypto" {
            return PairError.csrBuildFailed
        }
        if error.httpStatus == 410 {
            return PairError.nonceExpired
        }
        // Precedence: pairingWindowClosed > lanCAFingerprintMismatch > localNetworkDenied
        if error.windowClosed == true
            || error.code == "pair_window_closed"
            || error.alertCode == 116 {
            return PairError.pairingWindowClosed
        }
        if error.code == "pairing" {
            let lower = error.message.lowercased()
            if lower.contains("instance") || lower.contains("pinned") {
                return PairError.directInstanceMismatch
            }
            return PairError.lanResponseInvalid(status: error.httpStatus)
        }
        if let status = error.httpStatus {
            if (400...499).contains(status) {
                return PairError.lanResponseInvalid(status: status)
            }
            if (500...599).contains(status) {
                return PairError.lanRequestFailed(underlying: nil)
            }
            return PairError.lanResponseInvalid(status: status)
        }
        let sawCAMismatch = error.code == "unknown_journal"
            || (error.outcomes?.contains { $0.errorCode == "unknown_journal" } == true)
        if sawCAMismatch {
            return candidates.count == 1
                ? PairError.lanCAFingerprintMismatch
                : PairError.lanCandidatesExhausted(sawCAFingerprintMismatch: true)
        }
        if let localCandidate = candidates.first(where: {
            TunnelAddressClassifier.isRFC1918IPv4Literal($0.address)
                || TunnelAddressClassifier.isRFC6598IPv4Literal($0.address)
                || TunnelAddressClassifier.isIPv4LinkLocalLiteral($0.address)
        }) {
            if await localNetworkCheck(localCandidate.address, localCandidate.port) {
                return PairError.localNetworkDenied
            }
        }
        if candidates.count == 1 {
            if error.code == "http" || error.code == "json" {
                return PairError.lanResponseInvalid(status: nil)
            }
            return PairError.lanRequestFailed(underlying: error)
        }
        return PairError.lanCandidatesExhausted(sawCAFingerprintMismatch: false)
    }

    private static func mapRelayError(_ error: SPLFFIError) -> Error {
        if error.code == "cancelled" {
            return CancellationError()
        }
        if error.code == "crypto" {
            return PairError.csrBuildFailed
        }
        if error.httpStatus == 410 {
            return PairError.nonceExpired
        }
        if error.windowClosed == true
            || error.code == "pair_window_closed"
            || error.code == "relay_pair_window_closed"
            || error.relayError == "pair_window_closed"
            || error.relayError == "unauthorized"
            || error.alertCode == 116 {
            return PairError.pairingWindowClosed
        }
        if error.code == "unknown_journal" {
            return PairError.lanCAFingerprintMismatch
        }
        if error.code == "pairing" {
            let lower = error.message.lowercased()
            if lower.contains("relay bootstrap") || lower.contains("relay_access") {
                return PairError.relayAccessInvalid
            }
            if lower.contains("instance") || lower.contains("pinned") {
                return PairError.relayInstanceMismatch
            }
            return PairError.relayResponseInvalid(status: error.httpStatus)
        }
        if let status = error.httpStatus {
            if status == 401 || status == 403 || status == 409 {
                return PairError.attestationRejected(status: status)
            }
            if (400...499).contains(status) {
                return PairError.relayResponseInvalid(status: status)
            }
            if (500...599).contains(status) {
                return PairError.relayRequestFailed(underlying: nil)
            }
        }
        return PairError.relayRequestFailed(underlying: error)
    }

    private static func makeStoredPairing(
        from response: PairStartResponse,
        defaultRelayEndpoint: URL,
        isDirect: Bool
    ) throws -> StoredPairing {
        let cred = response.credential
        let fingerprint: String
        if let rustFP = try? CertChain.fingerprints(fromPEM: [cred.clientCertPEM]).first {
            fingerprint = rustFP
        } else if let cert = try? CertChain.certificates(fromPEM: cred.clientCertPEM).first {
            fingerprint = "sha256:\(CertChain.sha256Fingerprint(of: cert))"
        } else {
            throw isDirect ? PairError.lanResponseInvalid(status: nil) : PairError.relayResponseInvalid(status: nil)
        }

        var localEndpoints: [LocalEndpoint] = (cred.localEndpoints ?? []).compactMap { entry in
            guard let host = entry.resolvedHost, !host.isEmpty else { return nil }
            return LocalEndpoint(host: host, port: entry.port, scope: entry.scope ?? "")
        }
        if localEndpoints.isEmpty {
            localEndpoints = cred.endpoints.map {
                LocalEndpoint(host: $0.host, port: Int($0.port), scope: "")
            }
        }
        if let winner = response.winningEndpoint {
            let winPort = Int(winner.port)
            let existingScope = localEndpoints.first {
                $0.host == winner.host && $0.port == winPort
            }?.scope
            localEndpoints.removeAll {
                $0.host == winner.host && $0.port == winPort
            }
            localEndpoints.insert(
                LocalEndpoint(host: winner.host, port: winPort, scope: existingScope ?? ""),
                at: 0
            )
        }

        let relayEnrollment: RelayEnrollment
        let relayEndpointString: String
        if response.relayAccessRejected != nil {
            pairLog.notice("relay access rejected on direct pair; storing unavailable")
            relayEnrollment = .unavailable
            relayEndpointString = defaultRelayEndpoint.absoluteString
        } else if let token = cred.deviceToken, !token.isEmpty {
            let expiresAt = cred.deviceTokenExpiresAt.map { Self.formatRFC3339(unixSeconds: $0) }
            relayEnrollment = .enrolled(deviceToken: token, expiresAt: expiresAt)
            if let origin = cred.relayOrigin,
               let originURL = URL(string: origin),
               let canonical = try? RelayEndpoint(originURL).canonicalHTTPSOrigin() {
                relayEndpointString = canonical.absoluteString
            } else {
                relayEndpointString = defaultRelayEndpoint.absoluteString
            }
        } else {
            relayEnrollment = .unavailable
            relayEndpointString = defaultRelayEndpoint.absoluteString
        }

        return StoredPairing(
            instanceID: cred.instanceID,
            homeLabel: cred.homeLabel,
            relayEndpoint: relayEndpointString,
            fingerprint: fingerprint,
            clientCertPEM: cred.clientCertPEM,
            clientKeyPEM: cred.clientKeyPEM,
            caChainPEM: Self.joinPEMChain(cred.caChainPEM),
            relayEnrollment: relayEnrollment,
            localEndpoints: localEndpoints,
            pairedAt: Date()
        )
    }

    static func coalesceCandidates(_ candidates: [PairCandidate]) -> [PairCandidate] {
        var seen: Set<PairCandidate> = []
        var result: [PairCandidate] = []
        result.reserveCapacity(candidates.count)
        for candidate in candidates where !seen.contains(candidate) {
            seen.insert(candidate)
            result.append(candidate)
        }
        return result
    }

    static func validatedOrderedCandidates(
        requested: [PairCandidate],
        canonical: [PairCandidate]
    ) -> [PairCandidate] {
        let canonicalCounts = candidateCounts(canonical)
        let requestedCounts = candidateCounts(requested)
        guard requestedCounts == canonicalCounts else {
            pairLog.notice(
                "direct pair candidate order rejected reason=\("invalid_permutation", privacy: .public) input_count=\(canonical.count, privacy: .public) output_count=\(requested.count, privacy: .public) using=\("candidate_link_order", privacy: .public)"
            )
            return canonical
        }
        return requested
    }

    private static func candidateCounts(_ candidates: [PairCandidate]) -> [PairCandidate: Int] {
        var counts: [PairCandidate: Int] = [:]
        for candidate in candidates {
            counts[candidate, default: 0] += 1
        }
        return counts
    }

    private static func joinPEMChain(_ chain: [String]) -> String {
        chain.map { pem in
            pem.hasSuffix("\n") ? pem : "\(pem)\n"
        }.joined()
    }

    private static func formatRFC3339(unixSeconds: Int64) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unixSeconds)))
    }
}
