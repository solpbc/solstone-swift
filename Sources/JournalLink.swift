// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// An inbound link is only an opaque journal target, never a pairing or credential.
nonisolated enum JournalLink {
    enum Route: Equatable {
        case open(path: String)
        case invalid
    }

    static func route(_ url: URL) -> Route? {
        if let join = SocialJoinLink.route(url.absoluteString) { return join }
        let isWebLink = url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == "go.solstone.app" && url.path == "/j"
        let isAppLink = url.scheme?.lowercased() == "solstone" && url.host?.lowercased() == "open"
        guard isWebLink || isAppLink else { return nil }
        // A query on the web link carries nothing of ours (chat apps append their own),
        // so it is ignored. Some browsers hand the app link over as `solstone://open/#…`.
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil,
              isWebLink || parts.query == nil,
              isWebLink ? parts.percentEncodedPath == "/j" : ["", "/"].contains(parts.percentEncodedPath),
              let target = parts.percentEncodedFragment,
              self.isValidTarget(target)
        else { return .invalid }
        return .open(path: "/app/open/" + target)
    }

    private static func isValidTarget(_ target: String) -> Bool {
        let parts = target.split(separator: "~", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2,
              let sealed = parts.first, (1...512).contains(sealed.utf8.count),
              sealed.utf8.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte)
                      || (48...57).contains(byte) || byte == 45 || byte == 95
              })
        else { return false }
        return parts.count == 1 || (parts[1].utf8.count == 6 && parts[1].utf8.allSatisfy { (48...57).contains($0) })
    }
}

/// `solstone://social/join?space=<ref>` hands a shared space invite to the journal, which asks
/// the owner before anything joins. The ref is as private as an open target: never log it.
nonisolated enum SocialJoinLink {
    static let journalPath = "/app/experiences/"

    enum Parsed: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case join(spaceRef: String)
        case invalid

        var description: String {
            switch self {
            case .join:
                "SocialJoinLink.Parsed.join(<redacted>)"
            case .invalid:
                "SocialJoinLink.Parsed.invalid"
            }
        }

        var debugDescription: String { self.description }
    }

    /// Nil when the link is not under `solstone://social`; anything there other than one
    /// well-formed join is `.invalid`.
    static func parse(_ raw: String) -> Parsed? {
        let bytes = Array(raw.utf8)
        let scheme = Array("solstone://".utf8)
        guard bytes.count >= scheme.count,
              zip(bytes, scheme).allSatisfy({ self.lowercased($0) == $1 })
        else { return nil }
        let authorityStart = scheme.count
        let authorityEnd = bytes[authorityStart...].firstIndex(where: { [0x2F, 0x3F, 0x23].contains($0) })
            ?? bytes.endIndex
        let authority = bytes[authorityStart..<authorityEnd]
        let hostStart = authority.lastIndex(of: 0x40).map { $0 + 1 } ?? authorityStart
        let hostEnd = bytes[hostStart..<authorityEnd].firstIndex(of: 0x3A) ?? authorityEnd
        guard bytes[hostStart..<hostEnd].map(self.lowercased) == Array("social".utf8) else { return nil }

        let prefix = Array("/join?space=".utf8)
        let rest = bytes[authorityEnd...]
        guard hostStart == authorityStart, hostEnd == authorityEnd,
              rest.starts(with: prefix)
        else { return .invalid }
        let value = rest.dropFirst(prefix.count)
        guard !value.contains(0x26), !value.contains(0x23),
              let ref = String(bytes: value, encoding: .utf8)?.removingPercentEncoding,
              self.isValidSpaceRef(ref)
        else { return .invalid }
        return .join(spaceRef: ref)
    }

    static func joinPath(for spaceRef: String) -> String? {
        guard self.isValidSpaceRef(spaceRef) else { return nil }
        return self.journalPath + "?join=" + self.encodeURIComponent(spaceRef)
    }

    /// Nil when the link is not under `solstone://social`; anything there other than one
    /// well-formed join is `.invalid`.
    static func route(_ raw: String) -> JournalLink.Route? {
        switch self.parse(raw) {
        case .join(let ref):
            return .open(path: self.journalPath + "?join=" + self.encodeURIComponent(ref))
        case .invalid:
            return .invalid
        case nil:
            return nil
        }
    }

    /// `at:space/<did>/app.solstone.memory.shared/<record key>`, at most 2048 bytes.
    static func isValidSpaceRef(_ ref: String) -> Bool {
        let bytes = Array(ref.utf8)
        let prefix = Array("at:space/".utf8)
        guard bytes.count <= 2048, bytes.starts(with: prefix) else { return false }
        let parts = bytes.dropFirst(prefix.count).split(separator: 0x2F, omittingEmptySubsequences: false)
        guard parts.count == 3,
              self.isValidDID(Array(parts[0])),
              parts[1].elementsEqual("app.solstone.memory.shared".utf8)
        else { return false }
        let key = parts[2]
        return (1...512).contains(key.count)
            && !key.elementsEqual(".".utf8) && !key.elementsEqual("..".utf8)
            && key.allSatisfy { self.isAlphanumeric($0) || [0x2E, 0x5F, 0x7E, 0x3A, 0x2D].contains($0) }
    }

    private static func isValidDID(_ did: [UInt8]) -> Bool {
        let plc = Array("did:plc:".utf8)
        let web = Array("did:web:".utf8)
        if did.starts(with: plc) {
            let id = did.dropFirst(plc.count)
            return id.count == 24 && id.allSatisfy { (97...122).contains($0) || (50...55).contains($0) }
        }
        guard did.starts(with: web), did.count > web.count, did[web.count] != 0x25 else { return false }
        var index = web.count
        while index < did.count {
            let byte = did[index]
            if self.isAlphanumeric(byte) || byte == 0x2E || byte == 0x2D {
                index += 1
            } else if byte == 0x25, did[index...].starts(with: "%3A".utf8) {
                index += 3
            } else {
                return false
            }
        }
        return true
    }

    /// JavaScript `encodeURIComponent`: everything but `A-Z a-z 0-9 - _ . ! ~ * ' ( )` is escaped.
    static func encodeURIComponent(_ value: String) -> String {
        var encoded = ""
        for byte in value.utf8 {
            if self.isAlphanumeric(byte) || [0x2D, 0x5F, 0x2E, 0x21, 0x7E, 0x2A, 0x27, 0x28, 0x29].contains(byte) {
                encoded.append(Character(Unicode.Scalar(byte)))
            } else {
                encoded += String(format: "%%%02X", byte)
            }
        }
        return encoded
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
}
