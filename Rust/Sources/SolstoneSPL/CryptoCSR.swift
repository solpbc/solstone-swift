// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust

public enum CryptoCSRError: Error, Equatable, Sendable {
    case invalidDeviceLabel
    case signatureFailed
    case encodingFailed
    case invalidPKCS8(reason: String)
}

private struct GenerateCSRRequest: Encodable {
    let deviceLabel: String

    private enum CodingKeys: String, CodingKey {
        case deviceLabel = "device_label"
    }
}

private struct GenerateCSRResponse: Decodable {
    let keyPEM: String
    let csrPEM: String

    private enum CodingKeys: String, CodingKey {
        case keyPEM = "key_pem"
        case csrPEM = "csr_pem"
    }
}

/// P-256 PKCS#8 keypair and PKCS#10 CSR generator backed by shared Rust (`spl_generate_csr`).
public enum CryptoCSR {
    public static func generate(deviceLabel: String) throws -> (csrPEM: String, privateKeyPEM: String) {
        guard !deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CryptoCSRError.invalidDeviceLabel
        }
        do {
            let resp: GenerateCSRResponse = try FFIBridge.callJSON(
                GenerateCSRRequest(deviceLabel: deviceLabel),
                spl_generate_csr
            )
            return (csrPEM: resp.csrPEM, privateKeyPEM: resp.keyPEM)
        } catch {
            throw CryptoCSRError.encodingFailed
        }
    }
}
