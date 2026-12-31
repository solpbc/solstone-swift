// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Crypto
import Foundation
import Security
import SolstoneSPL
import os

private nonisolated let migrationControlLog = Logger(subsystem: "app.solstone.swift", category: "device-migration")

nonisolated enum DeviceMigrationControlError: Error, Equatable, Sendable {
    case invalidResponse
    case unexpectedStatus(Int)
    case responseTooLarge
    case invalidHTTP
    case identityChanged
    case operationChanged
    case keyBindingFailed
}

nonisolated struct MigrationRekeyRequest: Encodable, Sendable {
    let protocolVersion = 1
    let operationID: UUID
    let csr: String
    let deviceLabel: String
    let clientLabel: String
    let platform = "ios"

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case operationID = "operation_id"
        case csr
        case deviceLabel = "device_label"
        case clientLabel = "client_label"
        case platform
    }
}

nonisolated struct MigrationPairingResponse: Decodable, Sendable {
    let instanceID: String
    let homeLabel: String
    let clientCert: String
    let caChain: [String]
    let fingerprint: String
    let homeAttestation: String
    let localEndpoints: [LocalEndpoint]
    let relayAccess: MigrationRelayAccess?

    enum CodingKeys: String, CodingKey {
        case instanceID = "instance_id"
        case homeLabel = "home_label"
        case clientCert = "client_cert"
        case caChain = "ca_chain"
        case fingerprint
        case homeAttestation = "home_attestation"
        case localEndpoints = "local_endpoints"
        case relayAccess = "relay_access"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.instanceID = try container.decode(String.self, forKey: .instanceID)
        self.homeLabel = try container.decode(String.self, forKey: .homeLabel)
        self.clientCert = try container.decode(String.self, forKey: .clientCert)
        self.caChain = try container.decode([String].self, forKey: .caChain)
        self.fingerprint = try container.decode(String.self, forKey: .fingerprint)
        self.homeAttestation = try container.decode(String.self, forKey: .homeAttestation)
        self.localEndpoints = try container.decodeIfPresent([LocalEndpoint].self, forKey: .localEndpoints) ?? []
        self.relayAccess = try container.decodeIfPresent(MigrationRelayAccess.self, forKey: .relayAccess)
    }
}

nonisolated struct MigrationRelayAccess: Decodable, Encodable, Sendable {
    let protocolVersion: Int
    let status: String
    let relayOrigin: String?
    let instanceID: String?
    let deviceToken: String?
    let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case status
        case relayOrigin = "relay_origin"
        case instanceID = "instance_id"
        case deviceToken = "device_token"
        case expiresAt = "expires_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let dynamic = try decoder.container(keyedBy: MigrationDynamicCodingKey.self)
        let keys = Set(dynamic.allKeys.map(\.stringValue))
        self.protocolVersion = try container.decode(Int.self, forKey: .protocolVersion)
        self.status = try container.decode(String.self, forKey: .status)
        self.relayOrigin = try container.decodeIfPresent(String.self, forKey: .relayOrigin)
        self.instanceID = try container.decodeIfPresent(String.self, forKey: .instanceID)
        self.deviceToken = try container.decodeIfPresent(String.self, forKey: .deviceToken)
        self.expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt)
        let required: Set<String> = self.status == "not_configured"
            ? ["protocol_version", "status"]
            : ["protocol_version", "status", "relay_origin", "instance_id", "device_token", "expires_at"]
        guard keys == required else { throw DeviceMigrationControlError.invalidResponse }
    }
}

nonisolated private struct MigrationDynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

nonisolated struct MigrationRekeyResponse: Decodable, Sendable {
    let protocolVersion: Int
    let operationID: UUID
    let state: String
    let previousCID: String
    let cid: String
    let pairing: MigrationPairingResponse

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case operationID = "operation_id"
        case state
        case previousCID = "previous_cid"
        case cid
        case pairing
    }
}

nonisolated struct ValidatedMigrationPairing: Sendable, Equatable {
    let operationID: UUID
    let previousCID: String
    let pairing: StoredPairing
    let sameInstanceAndCA: Bool
}

@MainActor
protocol MigrationControlExchanging: Sendable {
    func postRekey(
        pairing: StoredPairing,
        candidates: [TransportEndpoint],
        body: Data,
        shouldContinue: @MainActor @Sendable () -> Bool,
        afterResponse: @MainActor @Sendable (Data) async throws -> Void
    ) async throws
}

/// One-shot control transport. It only opens streaming mux requests; it never creates a local port or loopback bridge.
@MainActor
final class SPLMigrationControlExchange: MigrationControlExchanging {
    typealias SessionFactory = @Sendable (StoredPairing) -> any TunnelSessioning & ControlRequestSending

    private let makeSession: SessionFactory
    private let orphanPurgeBarrier: InnerTLSOrphanPurgeBarrier

    init(
        makeSession: @escaping SessionFactory = { CFTunnelTransport.makeProductionSession(pairing: $0) },
        orphanPurgeBarrier: InnerTLSOrphanPurgeBarrier = .shared
    ) {
        self.makeSession = makeSession
        self.orphanPurgeBarrier = orphanPurgeBarrier
    }

    func postRekey(
        pairing: StoredPairing,
        candidates: [TransportEndpoint],
        body: Data,
        shouldContinue: @MainActor @Sendable () -> Bool,
        afterResponse: @MainActor @Sendable (Data) async throws -> Void
    ) async throws {
        try await self.orphanPurgeBarrier.waitIfStarted()
        try Task.checkCancellation()
        guard shouldContinue() else { throw CancellationError() }
        let session = self.makeSession(pairing)
        do {
            _ = try await session.connect(endpoints: candidates)
            guard shouldContinue() else { throw CancellationError() }
            let response: ControlHTTPResponse
            do {
                response = try await session.sendControlRequest(
                    method: "POST",
                    path: "/app/network/api/clients/self/rekey",
                    headers: [
                        ControlHTTPHeader(name: "Content-Type", value: "application/json"),
                        ControlHTTPHeader(name: "Accept", value: "application/json"),
                        ControlHTTPHeader(name: "Connection", value: "close"),
                    ],
                    body: body,
                    maxResponseBytes: 1_048_576,
                    shouldContinue: { await MainActor.run { shouldContinue() } }
                )
            } catch let controlError as ControlRequestError {
                switch controlError {
                case .invalidHTTP:
                    throw DeviceMigrationControlError.invalidHTTP
                case .responseTooLarge:
                    throw DeviceMigrationControlError.responseTooLarge
                }
            }
            guard response.status == 200 || response.status == 201 else {
                throw DeviceMigrationControlError.unexpectedStatus(response.status)
            }
            try await afterResponse(response.body)
            await session.disconnect()
        } catch {
            await session.disconnect()
            migrationControlLog.error("private migration control exchange failed: \(String(describing: error), privacy: .public)")
            throw error
        }
    }
}

nonisolated enum DeviceMigrationPairingValidator {
    static func validate(
        responseData: Data,
        expectedOperationID: UUID,
        expectedPreviousCID: String,
        oldPairing: StoredPairing,
        privateKeyPEM: String,
        relayEndpoint: String,
        pairedAt: Date = Date()
    ) throws -> ValidatedMigrationPairing {
        let response: MigrationRekeyResponse
        do {
            response = try JSONDecoder().decode(MigrationRekeyResponse.self, from: responseData)
        } catch {
            throw DeviceMigrationControlError.invalidResponse
        }
        guard response.protocolVersion == 1,
              response.operationID == expectedOperationID,
              response.state == "pending",
              response.previousCID == expectedPreviousCID,
              response.cid == response.pairing.fingerprint else {
            throw DeviceMigrationControlError.operationChanged
        }
        guard response.pairing.instanceID == oldPairing.instanceID,
              !response.pairing.homeAttestation.isEmpty,
              (try? DevicePairingIdentity.make(for: oldPairing)) == (try? Self.identity(for: response.pairing)) else {
            throw DeviceMigrationControlError.identityChanged
        }
        let validatedRelay = try Self.validateRelayAccess(
            response.pairing.relayAccess,
            instanceID: response.pairing.instanceID,
            now: pairedAt
        )
        try Self.validateKeyBinding(
            privateKeyPEM: privateKeyPEM,
            clientCertPEM: response.pairing.clientCert,
            expectedFingerprint: response.pairing.fingerprint
        )
        let pairing = StoredPairing(
            instanceID: response.pairing.instanceID,
            homeLabel: response.pairing.homeLabel,
            relayEndpoint: validatedRelay.origin ?? relayEndpoint,
            fingerprint: response.pairing.fingerprint,
            clientCertPEM: response.pairing.clientCert,
            clientKeyPEM: privateKeyPEM,
            caChainPEM: response.pairing.caChain.joined(separator: "\n"),
            relayEnrollment: validatedRelay.enrollment,
            localEndpoints: response.pairing.localEndpoints,
            pairedAt: pairedAt
        )
        return ValidatedMigrationPairing(
            operationID: response.operationID,
            previousCID: response.previousCID,
            pairing: pairing,
            sameInstanceAndCA: true
        )
    }

    private static func identity(for response: MigrationPairingResponse) throws -> DevicePairingIdentity {
        let pairing = StoredPairing(
            instanceID: response.instanceID,
            homeLabel: response.homeLabel,
            relayEndpoint: "wss://invalid.local",
            fingerprint: response.fingerprint,
            clientCertPEM: response.clientCert,
            clientKeyPEM: "unused",
            caChainPEM: response.caChain.joined(separator: "\n"),
            relayEnrollment: .unavailable,
            localEndpoints: response.localEndpoints,
            pairedAt: Date(timeIntervalSince1970: 0)
        )
        return try DevicePairingIdentity.make(for: pairing)
    }

    private static func validateRelayAccess(
        _ access: MigrationRelayAccess?,
        instanceID: String,
        now: Date
    ) throws -> (origin: String?, enrollment: RelayEnrollment) {
        guard let access else { return (nil, .unavailable) }
        // Rekey replays the original access verbatim. Validate its shape as for
        // renewal, preserving the actual expiry for the normal refresh path.
        let validationTime: Date
        if let token = access.deviceToken, let claims = DeviceTokenClaims.parse(token), claims.expiresAt <= now {
            validationTime = claims.expiresAt.addingTimeInterval(-1)
        } else {
            validationTime = now
        }
        guard let envelope = try? JSONEncoder().encode(access),
              let status = try? RelayAccessValidation.decode(
                envelope,
                expectedInstanceID: instanceID,
                now: validationTime
              ) else {
            throw DeviceMigrationControlError.invalidResponse
        }
        switch status {
        case .notConfigured:
            return (nil, .unavailable)
        case .ready(let capability):
            return (
                capability.relayOrigin.absoluteString,
                .enrolled(deviceToken: capability.deviceToken, expiresAt: capability.expiresAt)
            )
        }
    }

    private static func validateKeyBinding(
        privateKeyPEM: String,
        clientCertPEM: String,
        expectedFingerprint: String
    ) throws {
        guard (try? CertChain.verifyKeyBinding(certPEM: clientCertPEM, keyPEM: privateKeyPEM)) == true else {
            throw DeviceMigrationControlError.keyBindingFailed
        }
        guard let actualFingerprint = try? CertChain.fingerprints(fromPEM: [clientCertPEM]).first else {
            throw DeviceMigrationControlError.keyBindingFailed
        }
        let expected = expectedFingerprint.lowercased().hasPrefix("sha256:")
            ? expectedFingerprint.lowercased()
            : "sha256:\(expectedFingerprint.lowercased())"
        guard actualFingerprint.caseInsensitiveCompare(expected) == .orderedSame else {
            throw DeviceMigrationControlError.keyBindingFailed
        }
    }
}
