// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

enum SolstoneDeepLink: Equatable {
    case observerStop
    case journal
    case tile(String)

    nonisolated static func parse(_ url: URL) -> SolstoneDeepLink? {
        self.parse(url.absoluteString)
    }

    nonisolated static func parse(_ raw: String) -> SolstoneDeepLink? {
        if Self.isExactJournalRoot(raw) {
            return .journal
        }
        guard let url = URL(string: raw), url.scheme == "solstone" else { return nil }
        if url.host == "tile" {
            return WebTileLink.tileID(from: raw).map(SolstoneDeepLink.tile)
        }

        switch (url.host, url.path) {
        case ("observer", "/stop"):
            return .observerStop
        default:
            return nil
        }
    }

    private nonisolated static func isExactJournalRoot(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        let root = Array("solstone://journal".utf8)
        let rootSlash = Array("solstone://journal/".utf8)
        if bytes.count == root.count {
            return zip(bytes, root).allSatisfy { Self.asciiLower($0) == $1 }
        }
        if bytes.count == rootSlash.count {
            return zip(bytes, rootSlash).allSatisfy { Self.asciiLower($0) == $1 }
        }
        return false
    }

    private nonisolated static func asciiLower(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
}
