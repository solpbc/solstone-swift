// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust

public enum PairLinkKind: Sendable, Equatable, Hashable {
    case direct
    case relay
}

public struct PairCandidate: Sendable, Equatable, Hashable {
    public let address: String
    public let port: UInt16

    public init(address: String, port: UInt16) {
        self.address = address
        self.port = port
    }
}

public enum PairURLError: Error, Equatable, Sendable {
    case wrongScheme(String?)
    case wrongHost(String?)
    case wrongPath(String)
    case missingFragment
    case invalidBase32(Crockford32Error)
    case invalidVersion(UInt8)
    case unsupportedAddrType(UInt8)
    case unsupportedCAFingerprintTag(UInt8)
    case invalidRelayOrigin
    case truncated(expected: Int, got: Int)
    case lengthMismatch(expected: Int, got: Int)
    case invalidCandidateCount(UInt8)
    case disallowedDirectAddress(String)
    case malformedOuterURL
}

private struct ParsePairLinkRequest: Encodable {
    let link: String
    let admission: String
    let normalizeZeroPort: Bool

    private enum CodingKeys: String, CodingKey {
        case link
        case admission
        case normalizeZeroPort = "normalize_zero_port"
    }
}

private struct ParsePairLinkResponse: Decodable {
    let kind: String
    let candidates: [RustEndpointAddr]?
    let nonceHex: String?
    let caFPPrefixHex: String?
    let sHex: String?
    let caFPSPKIHex: String?
    let relayOrigin: String?

    private enum CodingKeys: String, CodingKey {
        case kind, candidates
        case nonceHex = "nonce_hex"
        case caFPPrefixHex = "ca_fp_prefix_hex"
        case sHex = "s_hex"
        case caFPSPKIHex = "ca_fp_spki_hex"
        case relayOrigin = "relay_origin"
    }
}

public struct PairURL: Sendable, Equatable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    public let kind: PairLinkKind
    public let candidates: [PairCandidate]
    public let nonceBytes: [UInt8]
    public let sBytes: [UInt8]
    public let caPin: PairingCAPin
    public let relayOrigin: RelayOrigin?

    public var caFingerprintBytes: [UInt8] {
        caPin.prefixBytes
    }

    // Never leak pairing nonce or relay secret `sBytes` into logs.
    public var description: String {
        "PairURL(kind: \(kind), candidates: \(candidates.count), <redacted>)"
    }

    public var debugDescription: String { description }

    public static func parse(_ url: URL) throws -> PairURL {
        try PairURL(url: url)
    }

    public init(string: String) throws {
        guard let url = URL(string: string) else {
            throw PairURLError.malformedOuterURL
        }
        try self.init(url: url)
    }

    /// Strict native admission: accepts ONLY `https://go.solstone.app/p#<fragment>`,
    /// delegating payload decoding and admission checks to shared Rust
    /// (`spl_parse_pair_link` with `StrictNative { normalize_zero_port: false }`).
    public init(url: URL) throws {
        guard url.scheme?.lowercased() == "https" else {
            throw PairURLError.wrongScheme(url.scheme)
        }
        guard url.host?.lowercased() == "go.solstone.app" else {
            throw PairURLError.wrongHost(url.host)
        }
        guard url.path == "/p" else {
            throw PairURLError.wrongPath(url.path)
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let fragment = components.percentEncodedFragment,
              !fragment.isEmpty else {
            throw PairURLError.missingFragment
        }

        let resp: ParsePairLinkResponse
        do {
            resp = try FFIBridge.callJSON(
                ParsePairLinkRequest(
                    link: "https://go.solstone.app/p#\(fragment)",
                    admission: "strict_native",
                    normalizeZeroPort: false
                ),
                spl_parse_pair_link
            )
        } catch let error as SPLFFIError {
            throw Self.mapError(error)
        }

        switch resp.kind {
        case "direct":
            guard let rustCandidates = resp.candidates,
                  let nonceHex = resp.nonceHex,
                  let nonce = CertChain.hexDecode(nonceHex),
                  let fpHex = resp.caFPPrefixHex,
                  let fpBytes = CertChain.hexDecode(fpHex) else {
                throw PairURLError.malformedOuterURL
            }
            self.kind = .direct
            self.candidates = rustCandidates.map { PairCandidate(address: $0.host, port: $0.port) }
            self.nonceBytes = nonce
            self.sBytes = []
            self.caPin = PairingCAPin(kind: .certificateSHA256, prefixBytes: fpBytes)
            self.relayOrigin = nil

        case "relay":
            guard let sHex = resp.sHex,
                  let s = CertChain.hexDecode(sHex),
                  let spkiHex = resp.caFPSPKIHex,
                  let spkiBytes = CertChain.hexDecode(spkiHex) else {
                throw PairURLError.malformedOuterURL
            }
            let parsedOrigin: RelayOrigin
            if let custom = resp.relayOrigin {
                guard let customURL = URL(string: custom) else {
                    throw PairURLError.invalidRelayOrigin
                }
                parsedOrigin = .custom(customURL)
            } else {
                parsedOrigin = .wellKnown
            }
            self.kind = .relay
            self.candidates = []
            self.nonceBytes = []
            self.sBytes = s
            self.caPin = PairingCAPin(kind: .spkiSHA256, prefixBytes: spkiBytes)
            self.relayOrigin = parsedOrigin

        default:
            throw PairURLError.malformedOuterURL
        }
    }

    func admitDirectCandidates() throws {
        if let refused = candidates.first(where: {
            !TunnelAddressClassifier.isValidDirectDialAddressLiteral($0.address)
        }) {
            throw PairURLError.disallowedDirectAddress(refused.address)
        }
    }

    private static func mapError(_ error: SPLFFIError) -> PairURLError {
        guard let detail = error.pairLink else {
            return .malformedOuterURL
        }
        switch detail.kind {
        case "missing_fragment":
            return .missingFragment
        case "invalid_symbol":
            let ch = detail.symbol?.first ?? "?"
            return .invalidBase32(.outOfAlphabet(ch))
        case "non_zero_padding":
            return .invalidBase32(.nonCanonicalPadBits)
        case "unsupported_version":
            return .invalidVersion(detail.version ?? 0)
        case "unsupported_address_type":
            return .unsupportedAddrType(detail.addressType ?? 0)
        case "invalid_candidate_count":
            return .invalidCandidateCount(detail.count ?? 0)
        case "disallowed_direct_ipv4":
            return .disallowedDirectAddress(detail.address ?? "")
        case "unknown_ca_fp_tag":
            return .unsupportedCAFingerprintTag(detail.tag ?? 0)
        case "length_mismatch":
            return .lengthMismatch(expected: detail.expected ?? 0, got: detail.got ?? 0)
        case "truncated":
            return .truncated(expected: detail.expected ?? 0, got: detail.got ?? 0)
        case "bad_relay_origin":
            return .invalidRelayOrigin
        default:
            return .malformedOuterURL
        }
    }
}
