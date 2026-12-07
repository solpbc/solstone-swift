// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation

/// A card on home's grid: a source or a pinned tile. `import` and `add more` are not
/// cards here; they always close the grid and never move.
nonisolated enum HomeCardKey: Hashable, Sendable {
    case source(String)
    case tile(String)

    var rawValue: String {
        switch self {
        case .source(let id): "source:\(id)"
        case .tile(let id): "tile:\(id)"
        }
    }

    init?(rawValue: String) {
        if rawValue.hasPrefix("source:") {
            let id = String(rawValue.dropFirst("source:".count))
            guard !id.isEmpty else { return nil }
            self = .source(id)
        } else if rawValue.hasPrefix("tile:") {
            let id = String(rawValue.dropFirst("tile:".count))
            guard TileIdentifiers.isTileID(id) else { return nil }
            self = .tile(id)
        } else {
            return nil
        }
    }
}

nonisolated enum HomeDeckCard: Identifiable, Equatable, Sendable {
    case source(HomeDeckItem)
    case tile(TilePin)

    var key: HomeCardKey {
        switch self {
        case .source(let item): .source(item.source.id)
        case .tile(let pin): .tile(pin.tileID)
        }
    }

    var id: String { self.key.rawValue }
}

nonisolated enum HomeDeckOrder {
    /// Applies a saved ranking of card keys to what is on the grid right now.
    ///
    /// - The default is the sources in today's order, then pins in the journal's order.
    /// - Cards in the saved list sort by it.
    /// - A source not in the list keeps its default place after its nearest default neighbour.
    /// - A pin not in the list goes after every other card.
    /// - A saved key that is no longer on the grid is skipped.
    static func apply(saved: [HomeCardKey], sources: [HomeDeckItem], pins: [TilePin]) -> [HomeDeckCard] {
        let defaults: [HomeDeckCard] = sources.map(HomeDeckCard.source) + pins.map(HomeDeckCard.tile)
        let byKey = Dictionary(defaults.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<HomeCardKey>()
        var result: [HomeDeckCard] = []
        for key in saved {
            guard let card = byKey[key], seen.insert(key).inserted else { continue }
            result.append(card)
        }
        var lastPlaced: HomeCardKey?
        for card in defaults {
            guard case .source = card else { continue }
            if seen.contains(card.key) {
                lastPlaced = card.key
                continue
            }
            let index = lastPlaced.flatMap { anchor in result.firstIndex { $0.key == anchor } }.map { $0 + 1 } ?? 0
            result.insert(card, at: index)
            seen.insert(card.key)
            lastPlaced = card.key
        }
        for card in defaults where !seen.contains(card.key) {
            result.append(card)
            seen.insert(card.key)
        }
        return result
    }

    /// The visible order after moving one card a step. Nil when it can't move that way.
    static func moving(_ key: HomeCardKey, by step: Int, in cards: [HomeDeckCard]) -> [HomeCardKey]? {
        var keys = cards.map(\.key)
        guard let index = keys.firstIndex(of: key) else { return nil }
        let target = index + step
        guard keys.indices.contains(target) else { return nil }
        keys.swapAt(index, target)
        return keys
    }

    /// The visible order after dropping one card where another sits.
    static func dropping(_ key: HomeCardKey, onto target: HomeCardKey, in cards: [HomeDeckCard]) -> [HomeCardKey]? {
        var keys = cards.map(\.key)
        guard key != target, let from = keys.firstIndex(of: key), let to = keys.firstIndex(of: target) else { return nil }
        keys.remove(at: from)
        keys.insert(key, at: to)
        return keys
    }

    /// The 1-based position of a card, and how many cards can move.
    static func position(of key: HomeCardKey, in keys: [HomeCardKey]) -> (position: Int, count: Int)? {
        guard let index = keys.firstIndex(of: key) else { return nil }
        return (index + 1, keys.count)
    }
}

/// The saved order: one list of card keys per device, for the journal it is paired with.
struct HomeDeckOrderStore {
    static let key = "homeDeckOrder"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private struct Record: Codable {
        let scope: String
        let keys: [String]
    }

    /// A pairing's scope, hashed so no credential sits in preferences. Unpaired is its own scope.
    static func scope(for identity: SharedSources.Identity?) -> String {
        guard let identity else { return "this-device" }
        let digest = SHA256.hash(data: Data("\(identity.owner.uuidString)|\(identity.credential)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func load(scope: String) -> [HomeCardKey] {
        guard let data = self.defaults.data(forKey: Self.key),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.scope == scope else { return [] }
        return record.keys.compactMap(HomeCardKey.init(rawValue:))
    }

    func save(_ keys: [HomeCardKey], scope: String) {
        let record = Record(scope: scope, keys: keys.map(\.rawValue))
        self.defaults.set(try? JSONEncoder().encode(record), forKey: Self.key)
    }

#if DEBUG
    private static var didResetForUITest = false

    /// `--ui-test-reset-home-order` starts a UI-test launch from the default order.
    static func resetForUITestOnce() {
        guard !self.didResetForUITest else { return }
        self.didResetForUITest = true
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--ui-test"), arguments.contains("--ui-test-reset-home-order") else { return }
        UserDefaults.standard.removeObject(forKey: self.key)
    }
#endif
}
