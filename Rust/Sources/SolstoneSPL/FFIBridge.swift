// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import SolstoneRust

/// Uniquely owned, non-COW heap buffer whose contents are wiped with `memset_s`
/// before deallocation so transient FFI request payloads carrying private keys,
/// device tokens, pairing secrets, or loopback capabilities leave no copies behind.
final class WipedBytes: @unchecked Sendable {
    private var storage: UnsafeMutableBufferPointer<UInt8>?
    private var isWiped = false

    var count: Int {
        storage?.count ?? 0
    }

    init(copying data: Data) {
        let len = data.count
        if len > 0 {
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: len)
            data.copyBytes(to: buffer)
            self.storage = buffer
        }
    }

    init(copying bytes: [UInt8]) {
        let len = bytes.count
        if len > 0 {
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: len)
            _ = buffer.initialize(from: bytes)
            self.storage = buffer
        }
    }

    func withUnsafePointer<R>(_ body: (UnsafePointer<UInt8>?, Int) throws -> R) rethrows -> R {
        guard let storage, let base = storage.baseAddress, !isWiped else {
            return try body(nil, 0)
        }
        return try body(UnsafePointer(base), storage.count)
    }

    /// Zeroizes the backing storage in place without deallocating it yet, so
    /// tests can inspect the wiped bytes safely without use-after-free.
    func wipeInPlace() {
        guard !isWiped, let storage, let base = storage.baseAddress else {
            isWiped = true
            return
        }
        if storage.count > 0 {
            _ = memset_s(base, storage.count, 0, storage.count)
        }
        isWiped = true
    }

    /// Reads the raw backing buffer for pre-deallocate wipe verification tests.
    func snapshotBytesForTesting() -> [UInt8] {
        guard let storage else { return [] }
        return Array(storage)
    }

    deinit {
        if let storage {
            if !isWiped, let base = storage.baseAddress, storage.count > 0 {
                _ = memset_s(base, storage.count, 0, storage.count)
            }
            storage.deallocate()
        }
    }
}

/// Structured, secret-free error decoded from an `spl_*` JSON error envelope.
struct SPLFFIError: Error, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    struct PairLinkDetail: Decodable, Sendable, Equatable {
        let kind: String
        let expected: Int?
        let got: Int?
        let address: String?
        let count: UInt8?
        let addressType: UInt8?
        let tag: UInt8?
        let version: UInt8?
        let symbol: String?

        private enum CodingKeys: String, CodingKey {
            case kind, expected, got, address, count, tag, version, symbol
            case addressType = "address_type"
        }
    }

    struct UnknownJournalDetail: Decodable, Sendable, Equatable {
        let address: String?
        let jid: String?
    }

    struct CandidateOutcome: Decodable, Sendable, Equatable {
        let ordinal: Int
        let host: String
        let port: UInt16
        let succeeded: Bool
        let errorCode: String?
        let alertCode: UInt8?
        let unknownJournalJID: String?

        private enum CodingKeys: String, CodingKey {
            case ordinal, host, port, succeeded
            case errorCode = "error_code"
            case alertCode = "alert_code"
            case unknownJournalJID = "unknown_journal_jid"
        }
    }

    let code: String
    let message: String
    let pairLink: PairLinkDetail?
    let httpStatus: Int?
    let alertCode: UInt8?
    let windowClosed: Bool?
    let relayError: String?
    let relayWSClose: UInt16?
    let relayUpgradeStatus: UInt16?
    let failure: String?
    let unknownJournal: UnknownJournalDetail?
    let peerResetReason: String?
    let peerResetCode: UInt8?
    let timedOut: Bool?
    let outcomes: [CandidateOutcome]?

    init(
        code: String,
        message: String = "",
        pairLink: PairLinkDetail? = nil,
        httpStatus: Int? = nil,
        alertCode: UInt8? = nil,
        windowClosed: Bool? = nil,
        relayError: String? = nil,
        relayWSClose: UInt16? = nil,
        relayUpgradeStatus: UInt16? = nil,
        failure: String? = nil,
        unknownJournal: UnknownJournalDetail? = nil,
        peerResetReason: String? = nil,
        peerResetCode: UInt8? = nil,
        timedOut: Bool? = nil,
        outcomes: [CandidateOutcome]? = nil
    ) {
        self.code = code
        self.message = message
        self.pairLink = pairLink
        self.httpStatus = httpStatus
        self.alertCode = alertCode
        self.windowClosed = windowClosed
        self.relayError = relayError
        self.relayWSClose = relayWSClose
        self.relayUpgradeStatus = relayUpgradeStatus
        self.failure = failure
        self.unknownJournal = unknownJournal
        self.peerResetReason = peerResetReason
        self.peerResetCode = peerResetCode
        self.timedOut = timedOut
        self.outcomes = outcomes
    }

    var description: String {
        var parts = ["code=\(code)"]
        if let httpStatus { parts.append("http=\(httpStatus)") }
        if let alertCode { parts.append("alert=\(alertCode)") }
        if let relayError { parts.append("relay=\(relayError)") }
        if let failure { parts.append("failure=\(failure)") }
        if timedOut == true { parts.append("timed_out=true") }
        return "SPLFFIError(\(parts.joined(separator: ", ")))"
    }

    var debugDescription: String { description }
}

private struct RawErrorEnvelopePayload: Decodable {
    let code: String
    let message: String
    let pairLink: SPLFFIError.PairLinkDetail?
    let httpStatus: Int?
    let alertCode: UInt8?
    let windowClosed: Bool?
    let relayError: String?
    let relayWSClose: UInt16?
    let relayUpgradeStatus: UInt16?
    let failure: String?
    let unknownJournal: SPLFFIError.UnknownJournalDetail?
    let peerResetReason: String?
    let peerResetCode: UInt8?
    let timedOut: Bool?
    let outcomes: [SPLFFIError.CandidateOutcome]?

    private enum CodingKeys: String, CodingKey {
        case code, message, failure, outcomes
        case pairLink = "pair_link"
        case httpStatus = "http_status"
        case alertCode = "alert_code"
        case windowClosed = "window_closed"
        case relayError = "relay_error"
        case relayWSClose = "relay_ws_close"
        case relayUpgradeStatus = "relay_upgrade_status"
        case unknownJournal = "unknown_journal"
        case peerResetReason = "peer_reset_reason"
        case peerResetCode = "peer_reset_code"
        case timedOut = "timed_out"
    }

    func toError() -> SPLFFIError {
        SPLFFIError(
            code: code,
            message: message,
            pairLink: pairLink,
            httpStatus: httpStatus,
            alertCode: alertCode,
            windowClosed: windowClosed,
            relayError: relayError,
            relayWSClose: relayWSClose,
            relayUpgradeStatus: relayUpgradeStatus,
            failure: failure,
            unknownJournal: unknownJournal,
            peerResetReason: peerResetReason,
            peerResetCode: peerResetCode,
            timedOut: timedOut,
            outcomes: outcomes
        )
    }
}

private struct RawEnvelope<Value: Decodable>: Decodable {
    let ok: Bool
    let value: Value?
    let error: RawErrorEnvelopePayload?
}

/// Centralized C-ABI bridge for `spl_client` FFI calls.
///
/// Every blocking FFI call dispatches onto a dedicated concurrent GCD queue so
/// Swift Concurrency's cooperative thread pool and the MainActor are never blocked.
enum FFIBridge {
    /// Dedicated concurrent queue for blocking Rust FFI operations.
    static let queue = DispatchQueue(
        label: "app.solstone.spl.ffi",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Dispatches a fire-and-forget cleanup or cancellation FFI call off the cooperative pool.
    static func dispatchAsync(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    /// Dispatches a blocking FFI closure onto the dedicated GCD queue without
    /// occupying a Swift Concurrency cooperative thread.
    static func runBlocking<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Encodes `request` into a wiped non-COW buffer, invokes `call`, decodes
    /// the returned `SplBytes` envelope synchronously via `bytesNoCopy` while
    /// Rust still owns the buffer, and ensures `spl_bytes_free` wipes & frees
    /// the response buffer before returning.
    static func callJSON<Req: Encodable, Resp: Decodable>(
        _ request: Req,
        _ call: (UnsafePointer<UInt8>?, Int) -> SplBytes
    ) throws -> Resp {
        var encoded: Data
        do {
            encoded = try JSONEncoder().encode(request)
        } catch {
            throw SPLFFIError(code: "encode_request", message: "failed to encode request")
        }
        let wiped = WipedBytes(copying: encoded)
        Self.wipeData(&encoded)
        defer { wiped.wipeInPlace() }
        let raw = wiped.withUnsafePointer { ptr, len in
            call(ptr, len)
        }
        return try decodeEnvelope(raw)
    }

    private static func wipeData(_ data: inout Data) {
        let count = data.count
        guard count > 0 else { return }
        data.withUnsafeMutableBytes { buf in
            if let base = buf.baseAddress {
                _ = memset_s(base, buf.count, 0, buf.count)
            }
        }
        data.removeAll(keepingCapacity: false)
    }

    /// Invokes a no-JSON-payload C FFI function and decodes its envelope.
    static func callUnit<Resp: Decodable>(
        _ call: () -> SplBytes
    ) throws -> Resp {
        let raw = call()
        return try decodeEnvelope(raw)
    }

    /// Invokes a no-JSON-payload C FFI function and returns `nil` immediately without
    /// instantiating `JSONDecoder` when the returned buffer matches `emptyPayload` byte-for-byte.
    static func callUnitSkippingExact<Resp: Decodable>(
        emptyPayload: StaticString,
        _ call: () -> SplBytes
    ) throws -> Resp? {
        let raw = call()
        return try decodeBufferSkippingExact(
            pointer: raw.ptr,
            length: Int(raw.len),
            emptyPayload: emptyPayload,
            free: { spl_bytes_free(raw) }
        )
    }

    /// Shared single-owner decode path for `callUnitSkippingExact`, separated so unit tests
    /// can assert exact-once buffer freeing and `JSONDecoder` bypass without calling Rust's
    /// `spl_bytes_free` on Swift-allocated memory.
    static func decodeBufferSkippingExact<Resp: Decodable>(
        pointer: UnsafeMutablePointer<UInt8>?,
        length: Int,
        emptyPayload: StaticString,
        free: () -> Void
    ) throws -> Resp? {
        defer { free() }
        guard let pointer, length > 0 else {
            throw SPLFFIError(code: "empty_response", message: "empty FFI response")
        }
        let matched = emptyPayload.withUTF8Buffer { expected -> Bool in
            guard !expected.isEmpty, length == expected.count, let base = expected.baseAddress else {
                return false
            }
            return memcmp(pointer, base, length) == 0
        }
        if matched {
            return nil
        }
        return try decodeBorrowedEnvelope(pointer: pointer, length: length)
    }

    /// Invokes a raw-bytes C FFI function (`spl_stream_write`) with a wiped buffer.
    static func callRawBytes<Resp: Decodable>(
        _ bytes: Data,
        _ call: (UnsafePointer<UInt8>?, Int) -> SplBytes
    ) throws -> Resp {
        let wiped = WipedBytes(copying: bytes)
        defer { wiped.wipeInPlace() }
        let raw = wiped.withUnsafePointer { ptr, len in
            call(ptr, len)
        }
        return try decodeEnvelope(raw)
    }

    private static func decodeEnvelope<Resp: Decodable>(_ bytes: SplBytes) throws -> Resp {
        defer { spl_bytes_free(bytes) }
        return try decodeBorrowedEnvelope(pointer: bytes.ptr, length: Int(bytes.len))
    }

    private static func decodeBorrowedEnvelope<Resp: Decodable>(
        pointer: UnsafeMutablePointer<UInt8>?,
        length: Int
    ) throws -> Resp {
        guard let pointer, length > 0 else {
            throw SPLFFIError(code: "empty_response", message: "empty FFI response")
        }
        // Non-copying view valid strictly within this lexical scope before the caller frees the buffer.
        let borrowed = Data(bytesNoCopy: pointer, count: length, deallocator: .none)
        let envelope: RawEnvelope<Resp>
        do {
            envelope = try JSONDecoder().decode(RawEnvelope<Resp>.self, from: borrowed)
        } catch {
            throw SPLFFIError(code: "decode_response", message: "malformed FFI envelope")
        }
        if envelope.ok, let value = envelope.value {
            return value
        }
        if let err = envelope.error {
            throw err.toError()
        }
        throw SPLFFIError(code: "invalid_envelope", message: "missing value and error in FFI envelope")
    }
}

// MARK: - Canonical Rust Credential & Endpoint DTOs

struct RustEndpointAddr: Codable, Sendable, Equatable {
    let host: String
    let port: UInt16
}

struct RustCredential: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let clientKeyPEM: String
    let clientCertPEM: String
    let caChainPEM: [String]
    let caFPPrefix: [UInt8]
    let instanceID: String
    let homeLabel: String
    let endpoints: [RustEndpointAddr]
    let homeAttestation: String?
    let localEndpoints: [RustLocalEndpoint]?
    let relayOrigin: String?
    let deviceToken: String?
    let deviceTokenExpiresAt: Int64?

    private enum CodingKeys: String, CodingKey {
        case clientKeyPEM = "client_key_pem"
        case clientCertPEM = "client_cert_pem"
        case caChainPEM = "ca_chain_pem"
        case caFPPrefix = "ca_fp_prefix"
        case instanceID = "instance_id"
        case homeLabel = "home_label"
        case endpoints
        case homeAttestation = "home_attestation"
        case localEndpoints = "local_endpoints"
        case relayOrigin = "relay_origin"
        case deviceToken = "device_token"
        case deviceTokenExpiresAt = "device_token_expires_at"
    }

    var description: String {
        "RustCredential(instanceID: \(instanceID), endpoints: \(endpoints.count), <redacted>)"
    }

    var debugDescription: String { description }
}

struct RustLocalEndpoint: Codable, Sendable, Equatable {
    let ip: String?
    let host: String?
    let port: Int
    let scope: String?

    var resolvedHost: String? { ip ?? host }

    init(ip: String, port: Int, scope: String) {
        self.ip = ip
        self.host = nil
        self.port = port
        self.scope = scope
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ip = try c.decodeIfPresent(String.self, forKey: .ip)
        self.host = try c.decodeIfPresent(String.self, forKey: .host)
        self.port = try c.decode(Int.self, forKey: .port)
        self.scope = try c.decodeIfPresent(String.self, forKey: .scope)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(ip ?? host, forKey: .ip)
        try c.encode(port, forKey: .port)
        try c.encode(scope ?? "", forKey: .scope)
    }

    private enum CodingKeys: String, CodingKey {
        case ip, host, port, scope
    }
}
