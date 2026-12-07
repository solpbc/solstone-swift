// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// What happened when home asked to open a tile. Home ignores it; the tile view shows
/// every outcome itself.
nonisolated enum WebTileOpenResult: Equatable, Sendable {
    case opened
    case unsupported(reason: String)
    case unavailable(reason: String)
}

/// The one way into a pinned tile from home: `open(tileId:manifestCid:title:)`.
///
/// `tileId` is the only input the view relies on; `manifestCid` and `title` are hints.
/// Until the tile view lands this does nothing, which is harmless while tiles are dark.
@MainActor
final class WebTileOpener {
    static let shared = WebTileOpener()

    @discardableResult
    func open(tileId: String, manifestCid: String, title: String) async -> WebTileOpenResult {
        .unavailable(reason: "not_available")
    }
}
