// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// The drawing picked for Glow on the iPhone. The watch has no picker of its own.
nonisolated enum WatchGlowScene: String, CaseIterable, Codable, Hashable, Sendable {
    case stars
    case garden

    init(picked: String?) {
        self = picked.flatMap(Self.init(rawValue:)) ?? .stars
    }
}

nonisolated final class WatchGlowArtBundleAnchor {}

nonisolated enum WatchGlowArtBundle {
    static func resourceURL(name: String, ext: String) -> URL? {
        let bundle = Bundle(for: WatchGlowArtBundleAnchor.self)
        if let url = bundle.url(forResource: name, withExtension: ext, subdirectory: "GlowArt")
            ?? bundle.url(forResource: name, withExtension: ext) {
            return url
        }
        return Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "GlowArt")
            ?? Bundle.main.url(forResource: name, withExtension: ext)
    }
}
