// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import Security
import SolstoneRust

public enum PairingCAPinKind: Sendable, Equatable, Hashable {
    case certificateSHA256
    case spkiSHA256
}

public struct PairingCAPin: Sendable, Equatable, Hashable {
    public let kind: PairingCAPinKind
    public let prefixBytes: [UInt8]

    public init(kind: PairingCAPinKind, prefixBytes: [UInt8]) {
        self.kind = kind
        self.prefixBytes = prefixBytes
    }
}

public enum CertChainError: Error, Equatable, Sendable {
    case invalidPEM
    case emptyChain
    case invalidCertificate
    case invalidPublicKey
    case nonCanonicalP256SPKI
}

private struct ExtractCAJIDRequest: Encodable {
    let caPEM: String

    private enum CodingKeys: String, CodingKey {
        case caPEM = "ca_pem"
    }
}

private struct ExtractCAJIDResponse: Decodable {
    let jid: String
}

private struct CertChainFingerprintsRequest: Encodable {
    let pemChain: [String]

    private enum CodingKeys: String, CodingKey {
        case pemChain = "pem_chain"
    }
}

private struct CertChainFingerprintsResponse: Decodable {
    let fingerprints: [String]
}

private struct VerifyKeyBindingRequest: Encodable {
    let certPEM: String
    let keyPEM: String

    private enum CodingKeys: String, CodingKey {
        case certPEM = "cert_pem"
        case keyPEM = "key_pem"
    }
}

private struct VerifyKeyBindingResponse: Decodable {
    let matches: Bool
}

/// Certificate helpers backed by shared Rust (`spl_extract_ca_jid`,
/// `spl_cert_chain_fingerprints`, `spl_verify_key_binding`), retaining minimal
/// native PEM -> `SecCertificate` decoding for Apple `Security` callers.
public enum CertChain {
    public static func certificates(fromPEM pem: String) throws -> [SecCertificate] {
        let blocks = try pemBlocks(from: pem, label: "CERTIFICATE")
        guard !blocks.isEmpty else {
            throw CertChainError.emptyChain
        }

        return try blocks.map { der in
            guard let certificate = SecCertificateCreateWithData(nil, Data(der) as CFData) else {
                throw CertChainError.invalidCertificate
            }
            return certificate
        }
    }

    public static func sha256Fingerprint(of certificate: SecCertificate) -> String {
        let data = SecCertificateCopyData(certificate) as Data
        return hex(SHA256.hash(data: data))
    }

    /// Computes `sha256:<hex>` fingerprints for each certificate in `pemChain` via Rust.
    public static func fingerprints(fromPEM pemChain: [String]) throws -> [String] {
        do {
            let resp: CertChainFingerprintsResponse = try FFIBridge.callJSON(
                CertChainFingerprintsRequest(pemChain: pemChain),
                spl_cert_chain_fingerprints
            )
            return resp.fingerprints
        } catch {
            throw CertChainError.invalidCertificate
        }
    }

    /// Verifies whether a certificate PEM's public key matches a private key PEM via Rust.
    public static func verifyKeyBinding(certPEM: String, keyPEM: String) throws -> Bool {
        do {
            let resp: VerifyKeyBindingResponse = try FFIBridge.callJSON(
                VerifyKeyBindingRequest(certPEM: certPEM, keyPEM: keyPEM),
                spl_verify_key_binding
            )
            return resp.matches
        } catch {
            throw CertChainError.invalidPublicKey
        }
    }

    /// Extracts the canonical journal ID of the CA heading a stored pairing's PEM chain via Rust.
    public static func journalID(ofCAChainPEM caChainPEM: String) throws -> String {
        let pemCertificates = try splitPEMCertificates(caChainPEM)
        guard let headCA = pemCertificates.first else {
            throw CertChainError.emptyChain
        }
        do {
            let resp: ExtractCAJIDResponse = try FFIBridge.callJSON(
                ExtractCAJIDRequest(caPEM: headCA),
                spl_extract_ca_jid
            )
            return resp.jid
        } catch {
            throw CertChainError.nonCanonicalP256SPKI
        }
    }

    static func splitPEMCertificates(_ pem: String) throws -> [String] {
        let begin = "-----BEGIN CERTIFICATE-----"
        let end = "-----END CERTIFICATE-----"
        var cursor = pem.startIndex
        var blocks: [String] = []

        while let beginRange = pem.range(of: begin, range: cursor..<pem.endIndex) {
            guard let endRange = pem.range(of: end, range: beginRange.upperBound..<pem.endIndex) else {
                throw CertChainError.invalidPEM
            }
            let body = stripASCIIWhitespace(pem[beginRange.upperBound..<endRange.lowerBound])
            guard !body.isEmpty, Data(base64Encoded: body) != nil else {
                throw CertChainError.invalidPEM
            }
            blocks.append(String(pem[beginRange.lowerBound..<endRange.upperBound]) + "\n")
            cursor = endRange.upperBound
        }

        return blocks
    }

    static func pemBlocks(from pem: String, label: String) throws -> [[UInt8]] {
        let begin = "-----BEGIN \(label)-----"
        let end = "-----END \(label)-----"
        var cursor = pem.startIndex
        var blocks: [[UInt8]] = []

        while let beginRange = pem.range(of: begin, range: cursor..<pem.endIndex) {
            guard let endRange = pem.range(of: end, range: beginRange.upperBound..<pem.endIndex) else {
                throw CertChainError.invalidPEM
            }
            let body = stripASCIIWhitespace(pem[beginRange.upperBound..<endRange.lowerBound])
            guard let data = Data(base64Encoded: body) else {
                throw CertChainError.invalidPEM
            }
            blocks.append(Array(data))
            cursor = endRange.upperBound
        }

        return blocks
    }

    /// Strips RFC 7468 ASCII whitespace (` `, `\t`, `\n`, `\r`) directly over UTF-8 bytes
    /// without Unicode grapheme iteration (`Character.isWhitespace`).
    private static func stripASCIIWhitespace(_ slice: Substring) -> Data {
        var stripped = Data()
        stripped.reserveCapacity(slice.utf8.count)
        for byte in slice.utf8 where byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D {
            stripped.append(byte)
        }
        return stripped
    }

    /// Encodes DER bytes as PEM with 64-character base64 lines and a trailing newline.
    public static func encodePEM(label: String, der: Data) -> String {
        let encoded = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(encoded)\n-----END \(label)-----\n"
    }

    static func sha256DigestBytes(ofCertificatePEM pem: String) throws -> [UInt8] {
        guard let der = try pemBlocks(from: pem, label: "CERTIFICATE").first else {
            throw CertChainError.emptyChain
        }
        return Array(SHA256.hash(data: Data(der)))
    }

    static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func hexDecode(_ string: String) -> [UInt8]? {
        let bytes = Array(string.utf8)
        guard bytes.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count / 2)
        var i = 0
        while i < bytes.count {
            guard let hi = hexNibble(bytes[i]), let lo = hexNibble(bytes[i + 1]) else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}
