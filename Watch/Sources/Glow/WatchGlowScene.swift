// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum WatchGlowScene: String, CaseIterable, Codable, Hashable, Sendable {
    case stars
    case garden

    var next: Self {
        self == .stars ? .garden : .stars
    }
}

/// Alternates between the two built-in watch drawings (`stars` and `garden`) on each open.
/// Watch Glow has no scene picker and does not copy the phone's scene choice.
@MainActor
final class WatchGlowSceneAlternator {
    private static let storageKey = "watch.glow.lastOpenedScene"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func nextScene() -> WatchGlowScene {
        let last = self.defaults.string(forKey: Self.storageKey).flatMap(WatchGlowScene.init(rawValue:))
        let next: WatchGlowScene = last?.next ?? .stars
        self.defaults.set(next.rawValue, forKey: Self.storageKey)
        return next
    }

    func peekNextScene() -> WatchGlowScene {
        let last = self.defaults.string(forKey: Self.storageKey).flatMap(WatchGlowScene.init(rawValue:))
        return last?.next ?? .stars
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
