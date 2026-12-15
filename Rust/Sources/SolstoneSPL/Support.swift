// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import Security

/// Supplies the client app identifier used for direct encrypted communication with the journal home server.
public struct SPLClientInfo: Sendable {
    public let userAgent: String
    /// The system the consuming app runs on, sent at pairing as the optional
    /// `platform` hint. Fixed per app and never the owner-editable device label.
    public let platform: SPLPlatform?

    public init(userAgent: String, platform: SPLPlatform? = nil) {
        self.userAgent = userAgent
        self.platform = platform
    }
}

/// The `platform` pairing hint values the Apple consuming apps send.
public enum SPLPlatform: String, Sendable, Equatable {
    case macos
    case ios
}

enum RelayWire {
    static let userAgent = "spl"
}

enum SPLLogCategory: String, Sendable, CaseIterable {
    case dial
    case mux
    case tls
    case session
    case race
    case loopback
    case pair
    case deviceToken = "device-token"
    case transport
}

/// Process-wide SPL logging subsystem configuration. First write wins.
public enum SPLLogging {
    private static let defaultSubsystem = "app.solstone.observer.spl"
    private static let stateLock = OSAllocatedUnfairLock(
        initialState: State(subsystem: defaultSubsystem, frozen: false)
    )

    public static func configure(subsystem: String) {
        stateLock.withLock { state in
            guard !state.frozen else {
                return
            }
            state.subsystem = subsystem
            state.frozen = true
        }
    }

    static func logger(for category: SPLLogCategory) -> Logger {
        let subsystem = stateLock.withLock { state in
            if !state.frozen {
                state.frozen = true
            }
            return state.subsystem
        }
        return Logger(subsystem: subsystem, category: category.rawValue)
    }

    private struct State {
        var subsystem: String
        var frozen: Bool
    }
}

public enum Crockford32Error: Error, Equatable, Sendable {
    case outOfAlphabet(Character)
    case nonCanonicalPadBits
}

public enum ResetReason: UInt8, Sendable, Equatable {
    case protocolError = 0x01
    case flowControlError = 0x02
    case streamLimitExceeded = 0x03
    case internalError = 0x04
    case cancel = 0x05
    case unspecified = 0xff

    static func normalized(fromRawByte rawByte: UInt8) -> ResetReason {
        ResetReason(rawValue: rawByte) ?? .unspecified
    }

    static func fromRust(reason: String?, code: UInt8?) -> ResetReason {
        if let code {
            return normalized(fromRawByte: code)
        }
        switch reason {
        case "protocol_error": return .protocolError
        case "flow_control_error": return .flowControlError
        case "stream_limit_exceeded": return .streamLimitExceeded
        case "internal_error": return .internalError
        case "cancel": return .cancel
        default: return .unspecified
        }
    }
}

/// One-time startup cleanup for orphaned legacy identity Keychain items written
/// by earlier app versions before shared Rust mTLS removed per-handshake
/// Keychain identity assembly.
public enum OrphanedIdentityPurge {
    // Keep this prefix stable so items written by earlier app builds are purged.
    private static let legacyIdentityKeychainLabelPrefix = "app.solstone.swift.spl.identity."

    public static func purgeOrphanedIdentities() {
        for itemClass in [kSecClassCertificate, kSecClassKey] {
            purgeOrphanedItems(itemClass: itemClass)
        }
    }

    private static func purgeOrphanedItems(itemClass: CFString) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass as String: itemClass,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ] as CFDictionary, &result)

        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return
        }

        for item in items {
            guard let label = item[kSecAttrLabel as String] as? String,
                  label.hasPrefix(legacyIdentityKeychainLabelPrefix) else {
                continue
            }
            for deleteClass in [kSecClassCertificate, kSecClassKey] {
                SecItemDelete([
                    kSecClass as String: deleteClass,
                    kSecAttrLabel as String: label,
                ] as CFDictionary)
            }
        }
    }
}
