// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust

public enum RelayOrigin: Sendable, Equatable, Hashable {
    case wellKnown
    case custom(URL)

    public static let wellKnownDefault = URL(string: "https://link.solstone.app")!

    public func resolved(default origin: URL = RelayOrigin.wellKnownDefault) -> URL {
        switch self {
        case .wellKnown:
            origin
        case .custom(let url):
            url
        }
    }
}

struct RelayEndpoint: Sendable, Equatable {
    let url: URL

    init(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(),
              Self.secureSchemes.contains(scheme),
              url.host != nil else {
            throw RelayEndpointError.invalid
        }
        self.url = url
    }

    var controlScheme: String? {
        switch url.scheme?.lowercased() {
        case "https", "wss": "https"
        default: nil
        }
    }

    /// Strict canonical `https://<host>[:port]` origin for Rust FFI validation.
    func canonicalHTTPSOrigin() throws -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == "https" || rawScheme == "wss",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/",
              !host.unicodeScalars.contains(where: {
                  $0.value <= 32 || $0.value == 127 || "/\\?#@%".unicodeScalars.contains($0)
              }),
              !url.absoluteString.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }),
              components.port.map({ (1...65535).contains($0) }) ?? true else {
            throw InstanceCapabilityError.invalidOrigin
        }
        components.scheme = "https"
        components.host = host.lowercased()
        if components.port == 443 { components.port = nil }
        components.path = ""
        guard let result = components.url else {
            throw InstanceCapabilityError.invalidOrigin
        }
        return result
    }

    func controlURL(path: String) throws -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = controlScheme else {
            throw RelayEndpointError.invalid
        }
        components.scheme = scheme
        let basePath = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.percentEncodedPath = "/" + [basePath, suffix].filter { !$0.isEmpty }.joined(separator: "/")
        guard let built = components.url else {
            throw RelayEndpointError.invalid
        }
        return built
    }

    private static let secureSchemes: Set<String> = ["https", "wss"]
}

enum RelayEndpointError: Error, Equatable, Sendable {
    case invalid
}

public enum InstanceCapabilityError: Error, Equatable, Sendable {
    case invalidEnvelope
    case invalidJWT
    case unknownVersion
    case missingField
    case extraFields
    case instanceMismatch
    case originMismatch
    case expiryMismatch
    case expired
    case clockSkew
    case downgradeRejected
    case invalidOrigin
}

public struct ReadyRelayAccess: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let relayOrigin: URL
    public let instanceID: String
    public let deviceToken: String
    public let expiresAt: String
    public var description: String { "ReadyRelayAccess(<redacted>)" }
    public var debugDescription: String { description }

    public init(relayOrigin: URL, instanceID: String, deviceToken: String, expiresAt: String) {
        self.relayOrigin = relayOrigin
        self.instanceID = instanceID
        self.deviceToken = deviceToken
        self.expiresAt = expiresAt
    }
}

public enum RelayAccessStatus: Sendable, Equatable {
    case ready(ReadyRelayAccess)
    case notConfigured
}

// MARK: - DeviceTokenClaims (Rust `spl_parse_relay_token_claims` + Apple 30d grace policy)

private struct ParseRelayTokenClaimsRequest: Encodable {
    let token: String
    let nowUnix: Int64?

    private enum CodingKeys: String, CodingKey {
        case token
        case nowUnix = "now_unix"
    }
}

private struct ParseRelayTokenClaimsResponse: Decodable {
    let iat: Int64
    let exp: Int64
    let sub: String?
    let iss: String?
    let instanceID: String?
    let ver: Int?

    private enum CodingKeys: String, CodingKey {
        case iat, exp, sub, iss, ver
        case instanceID = "instance_id"
    }
}

public struct DeviceTokenClaims: Sendable, Equatable {
    public let issuedAt: Date
    public let expiresAt: Date
    public let version: Int?
    public let instanceID: String?

    public var isV2: Bool {
        version == 2
    }

    public init(issuedAt: Date, expiresAt: Date, version: Int? = nil, instanceID: String? = nil) {
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.version = version
        self.instanceID = instanceID
    }

    public static func parse(_ token: String) -> DeviceTokenClaims? {
        guard let resp: ParseRelayTokenClaimsResponse = try? FFIBridge.callJSON(
            ParseRelayTokenClaimsRequest(token: token, nowUnix: nil),
            spl_parse_relay_token_claims
        ) else {
            return nil
        }
        return DeviceTokenClaims(
            issuedAt: Date(timeIntervalSince1970: TimeInterval(resp.iat)),
            expiresAt: Date(timeIntervalSince1970: TimeInterval(resp.exp)),
            version: resp.ver,
            instanceID: resp.instanceID
        )
    }

    public static func needsRefresh(token: String?, now: Date) -> Bool {
        guard let token, let claims = Self.parse(token) else {
            return true
        }
        return claims.needsRefresh(now: now)
    }

    public func needsRefresh(now: Date) -> Bool {
        let ttl = expiresAt.timeIntervalSince(issuedAt)
        guard ttl > 0 else {
            return true
        }
        // Keep Apple's 30-day post-expiry grace cutoff so permanently expired tokens
        // stop polling `/token/refresh` indefinitely.
        let graceCutoff = expiresAt.addingTimeInterval(30.0 * 86400.0)
        guard now <= graceCutoff else {
            return false
        }
        let age = now.timeIntervalSince(issuedAt)
        return age / ttl > 0.80
    }
}

// MARK: - RelayAccessValidation (Rust `spl_validate_relay_access`)

private struct ValidateRelayAccessRequest: Encodable {
    let relayAccess: RawRelayAccessObject
    let instanceID: String
    let expectedRelayOrigin: String?
    let currentToken: String?
    let strictHTTPS: Bool
    let nowUnix: Int64

    private enum CodingKeys: String, CodingKey {
        case relayAccess = "relay_access"
        case instanceID = "instance_id"
        case expectedRelayOrigin = "expected_relay_origin"
        case currentToken = "current_token"
        case strictHTTPS = "strict_https"
        case nowUnix = "now_unix"
    }
}

private struct RawRelayAccessObject: Encodable {
    let protocolVersion: Int?
    let status: String
    let relayOrigin: String
    let instanceID: String
    let deviceToken: String
    let expiresAt: String?

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case status
        case relayOrigin = "relay_origin"
        case instanceID = "instance_id"
        case deviceToken = "device_token"
        case expiresAt = "expires_at"
    }
}

private struct ValidateRelayAccessResponse: Decodable {
    let relayOrigin: String
    let deviceToken: String
    let expiresAtUnix: Int64
    let protocolVersion: Int?

    private enum CodingKeys: String, CodingKey {
        case relayOrigin = "relay_origin"
        case deviceToken = "device_token"
        case expiresAtUnix = "expires_at_unix"
        case protocolVersion = "protocol_version"
    }
}

public enum RelayAccessValidation {
    public static func normalizedOrigin(_ url: URL) throws -> URL {
        guard url.scheme?.lowercased() == "https" else {
            throw InstanceCapabilityError.invalidOrigin
        }
        return try RelayEndpoint(url).canonicalHTTPSOrigin()
    }

    public static func decode(_ data: Data, expectedInstanceID: String, now: Date = Date()) throws -> RelayAccessStatus {
        guard data.count <= 65_536 else { throw InstanceCapabilityError.invalidEnvelope }
        let envelope: AccessEnvelope
        do {
            envelope = try JSONDecoder().decode(AccessEnvelope.self, from: data)
        } catch let error as InstanceCapabilityError {
            throw error
        } catch {
            throw InstanceCapabilityError.invalidEnvelope
        }
        guard envelope.protocolVersion == 2 else { throw InstanceCapabilityError.unknownVersion }
        if envelope.status == "not_configured" { return .notConfigured }
        guard let ready = envelope.ready,
              let rawURL = URL(string: ready.relayOrigin) else {
            throw InstanceCapabilityError.invalidEnvelope
        }
        let origin = try normalizedOrigin(rawURL)
        let req = ValidateRelayAccessRequest(
            relayAccess: RawRelayAccessObject(
                protocolVersion: ready.protocolVersion,
                status: ready.status,
                relayOrigin: ready.relayOrigin,
                instanceID: ready.instanceID,
                deviceToken: ready.deviceToken,
                expiresAt: ready.expiresAt
            ),
            instanceID: expectedInstanceID,
            expectedRelayOrigin: origin.absoluteString,
            currentToken: nil,
            strictHTTPS: true,
            nowUnix: Int64(now.timeIntervalSince1970)
        )
        do {
            let validated: ValidateRelayAccessResponse = try FFIBridge.callJSON(req, spl_validate_relay_access)
            guard let canonicalURL = URL(string: validated.relayOrigin) else {
                throw InstanceCapabilityError.invalidOrigin
            }
            return .ready(ReadyRelayAccess(
                relayOrigin: canonicalURL,
                instanceID: ready.instanceID,
                deviceToken: validated.deviceToken,
                expiresAt: ready.expiresAt
            ))
        } catch let error as SPLFFIError {
            throw mapValidationError(error)
        }
    }

    public static func validateV2Token(
        _ token: String,
        expectedInstanceID: String,
        expiresAt: String,
        now: Date = Date()
    ) throws {
        let syntheticOrigin = "https://link.solstone.app"
        let req = ValidateRelayAccessRequest(
            relayAccess: RawRelayAccessObject(
                protocolVersion: 2,
                status: "ready",
                relayOrigin: syntheticOrigin,
                instanceID: expectedInstanceID,
                deviceToken: token,
                expiresAt: expiresAt
            ),
            instanceID: expectedInstanceID,
            expectedRelayOrigin: syntheticOrigin,
            currentToken: nil,
            strictHTTPS: true,
            nowUnix: Int64(now.timeIntervalSince1970)
        )
        do {
            let _: ValidateRelayAccessResponse = try FFIBridge.callJSON(req, spl_validate_relay_access)
        } catch let error as SPLFFIError {
            throw mapValidationError(error)
        }
    }

    static func mapValidationError(_ error: SPLFFIError) -> InstanceCapabilityError {
        switch error.code {
        case "downgrade_rejected": .downgradeRejected
        case "relay_origin_mismatch": .originMismatch
        case "pair_link": .invalidOrigin
        default: .invalidJWT
        }
    }
}

private struct AccessEnvelope: Decodable {
    let protocolVersion: Int
    let status: String
    let ready: ReadyFields?

    struct ReadyFields {
        let protocolVersion: Int
        let status: String
        let relayOrigin: String
        let instanceID: String
        let deviceToken: String
        let expiresAt: String
    }

    private enum Keys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case status
        case relayOrigin = "relay_origin"
        case instanceID = "instance_id"
        case deviceToken = "device_token"
        case expiresAt = "expires_at"
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let all = try decoder.container(keyedBy: AnyKey.self)
        let keys = Set(all.allKeys.map(\.stringValue))
        protocolVersion = try c.decode(Int.self, forKey: .protocolVersion)
        status = try c.decode(String.self, forKey: .status)
        if status == "not_configured" {
            guard keys == ["protocol_version", "status"] else {
                throw InstanceCapabilityError.extraFields
            }
            ready = nil
        } else if status == "ready" {
            let allowed: Set<String> = [
                "protocol_version", "status", "relay_origin", "instance_id", "device_token", "expires_at",
            ]
            guard keys == allowed else {
                throw InstanceCapabilityError.extraFields
            }
            ready = ReadyFields(
                protocolVersion: protocolVersion,
                status: status,
                relayOrigin: try c.decode(String.self, forKey: .relayOrigin),
                instanceID: try c.decode(String.self, forKey: .instanceID),
                deviceToken: try c.decode(String.self, forKey: .deviceToken),
                expiresAt: try c.decode(String.self, forKey: .expiresAt)
            )
        } else {
            throw InstanceCapabilityError.invalidEnvelope
        }
    }
}

// MARK: - BoundedHTTPClient & Native DeviceTokenRefresher

enum BoundedHTTPError: Error, Equatable, Sendable {
    case timeout
    case bodyTooLarge
    case nonHTTPResponse
    case redirectRefused
}

enum BoundedHTTPClient {
    static let maxBodyBytes = 65_536
    static let deadlineNanoseconds: UInt64 = 15_000_000_000

    static func send(
        request: URLRequest,
        session: URLSession,
        maxBodyBytes: Int = maxBodyBytes,
        deadlineNanoseconds: UInt64 = deadlineNanoseconds
    ) async throws -> (status: Int, data: Data, headers: [String: String]) {
        try await withThrowingTaskGroup(of: (status: Int, data: Data, headers: [String: String]).self) { group in
            defer { group.cancelAll() }
            group.addTask {
                let delegate = RedirectRefusingDelegate()
                let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw BoundedHTTPError.nonHTTPResponse
                }
                if (300...399).contains(httpResponse.statusCode) {
                    throw BoundedHTTPError.redirectRefused
                }
                let contentLength = httpResponse.expectedContentLength
                if contentLength > maxBodyBytes {
                    throw BoundedHTTPError.bodyTooLarge
                }
                var data = Data()
                data.reserveCapacity(contentLength > 0 ? min(Int(contentLength), maxBodyBytes) : 4096)
                if contentLength != 0 {
                    for try await byte in bytes {
                        data.append(byte)
                        if data.count > maxBodyBytes {
                            throw BoundedHTTPError.bodyTooLarge
                        }
                    }
                }
                var headers: [String: String] = [:]
                for (key, value) in httpResponse.allHeaderFields {
                    if let k = key as? String, let v = value as? String {
                        headers[k] = v
                    }
                }
                return (status: httpResponse.statusCode, data: data, headers: headers)
            }

            group.addTask {
                try await Task.sleep(nanoseconds: deadlineNanoseconds)
                throw BoundedHTTPError.timeout
            }

            return try await group.next()!
        }
    }
}

final class RedirectRefusingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public enum DeviceTokenRefreshResult: Sendable, Equatable {
    case refreshed(StoredPairing)
    case notNeeded(StoredPairing)
    case transientFailure(StoredPairing)
    case definitiveAuthFailure
}

public struct DeviceTokenRefresher: Sendable {
    private let session: URLSession
    private let elapsedSeconds: @Sendable () -> TimeInterval

    public init(clientInfo: SPLClientInfo) {
        self.init(session: .shared, clientInfo: clientInfo)
    }

    init(
        session: URLSession,
        clientInfo: SPLClientInfo,
        elapsedSeconds: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.session = session
        self.elapsedSeconds = elapsedSeconds
    }

    public func refreshIfNeeded(pairing: StoredPairing, now: Date) async -> DeviceTokenRefreshResult {
        guard case .enrolled(let deviceToken, _) = pairing.relayEnrollment else {
            return .notNeeded(pairing)
        }
        guard DeviceTokenClaims.needsRefresh(token: deviceToken, now: now) else {
            return .notNeeded(pairing)
        }
        return await refreshNow(pairing: pairing, now: now)
    }

    public func refreshNow(pairing: StoredPairing, now: Date = Date()) async -> DeviceTokenRefreshResult {
        guard case .enrolled(let deviceToken, _) = pairing.relayEnrollment else {
            return .notNeeded(pairing)
        }
        guard let relayURL = URL(string: pairing.relayEndpoint),
              let validatedRelayEndpoint = try? RelayEndpoint(relayURL),
              let canonicalOrigin = try? validatedRelayEndpoint.canonicalHTTPSOrigin() else {
            return .transientFailure(pairing)
        }

        // Validate current token shape & paired instance via Rust before dialing.
        guard let currentClaims = DeviceTokenClaims.parse(deviceToken),
              currentClaims.instanceID == pairing.instanceID,
              currentClaims.issuedAt.timeIntervalSince1970 <= floor(now.timeIntervalSince1970) + 60,
              currentClaims.expiresAt > currentClaims.issuedAt else {
            return .transientFailure(pairing)
        }

        let started = elapsedSeconds()
        let request: URLRequest
        do {
            request = try Self.makeRefreshRequest(
                relayEndpoint: validatedRelayEndpoint,
                deviceToken: deviceToken
            )
        } catch {
            return .transientFailure(pairing)
        }

        let status: Int
        let data: Data
        do {
            (status, data, _) = try await BoundedHTTPClient.send(request: request, session: session)
        } catch {
            return .transientFailure(pairing)
        }

        switch status {
        case 200:
            let effectiveNow = now.addingTimeInterval(max(0, elapsedSeconds() - started))
            do {
                let envelope = try JSONDecoder().decode(RefreshResponseEnvelope.self, from: data)
                if envelope.protocolVersion == 2, envelope.expiresAt == nil {
                    return .transientFailure(pairing)
                }
                if let version = envelope.protocolVersion, version != 2 {
                    return .transientFailure(pairing)
                }
                let req = ValidateRelayAccessRequest(
                    relayAccess: RawRelayAccessObject(
                        protocolVersion: envelope.protocolVersion,
                        status: "ready",
                        relayOrigin: canonicalOrigin.absoluteString,
                        instanceID: pairing.instanceID,
                        deviceToken: envelope.deviceToken,
                        expiresAt: envelope.expiresAt
                    ),
                    instanceID: pairing.instanceID,
                    expectedRelayOrigin: canonicalOrigin.absoluteString,
                    currentToken: deviceToken,
                    strictHTTPS: true,
                    nowUnix: Int64(effectiveNow.timeIntervalSince1970)
                )
                let validated: ValidateRelayAccessResponse = try FFIBridge.callJSON(
                    req,
                    spl_validate_relay_access
                )
                // For legacy responses that also carry an optional expires_at, verify it matches exp.
                if envelope.protocolVersion == nil, let expiresAt = envelope.expiresAt {
                    guard Self.rfc3339Matches(expiresAt, unixSeconds: validated.expiresAtUnix) else {
                        return .transientFailure(pairing)
                    }
                }
                return .refreshed(pairing.updatingRelayEnrollment(.enrolled(
                    deviceToken: validated.deviceToken,
                    expiresAt: envelope.expiresAt
                )))
            } catch {
                return .transientFailure(pairing)
            }
        case 401:
            if Self.errorReason(from: data) == "expired" {
                return .definitiveAuthFailure
            }
            return .transientFailure(pairing)
        case 403:
            if Self.errorField(from: data) == "instance revoked" {
                return .definitiveAuthFailure
            }
            return .transientFailure(pairing)
        default:
            return .transientFailure(pairing)
        }
    }

    static func makeRefreshRequest(relayEndpoint: RelayEndpoint, deviceToken: String) throws -> URLRequest {
        var request = URLRequest(url: try relayEndpoint.controlURL(path: "token/refresh"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(RelayWire.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(RelayRefreshRequest(
            deviceToken: deviceToken,
            protocolVersion: 2
        ))
        return request
    }

    private static func errorReason(from data: Data) -> String? {
        try? JSONDecoder().decode(RelayErrorResponse.self, from: data).reason
    }

    private static func errorField(from data: Data) -> String? {
        try? JSONDecoder().decode(RelayErrorResponse.self, from: data).error
    }

    private static func rfc3339Matches(_ string: String, unixSeconds: Int64) -> Bool {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: string.uppercased()) else { return false }
        return Int64(date.timeIntervalSince1970) == unixSeconds
    }
}

private struct RefreshResponseEnvelope: Decodable {
    let protocolVersion: Int?
    let deviceToken: String
    let expiresAt: String?

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case deviceToken = "device_token"
        case expiresAt = "expires_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.protocolVersion) {
            if try c.decodeNil(forKey: .protocolVersion) {
                throw InstanceCapabilityError.invalidEnvelope
            }
            protocolVersion = try c.decode(Int.self, forKey: .protocolVersion)
        } else {
            protocolVersion = nil
        }
        deviceToken = try c.decode(String.self, forKey: .deviceToken)
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
    }
}

private struct RelayRefreshRequest: Encodable {
    let deviceToken: String
    let protocolVersion: Int

    enum CodingKeys: String, CodingKey {
        case deviceToken = "device_token"
        case protocolVersion = "protocol_version"
    }
}

private struct RelayErrorResponse: Decodable {
    let error: String?
    let reason: String?
}
