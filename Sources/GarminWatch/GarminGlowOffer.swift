// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneSPL

/// What a Garmin watch may offer its owner.
nonisolated struct GarminGlowOffer: Equatable, Sendable {
    let glow: Bool
    let voice: Bool
    let scene: String
    /// The same for as long as the phone has the same journal, and empty only when it has none.
    /// The watch empties its own lists when it changes.
    let mark: String
    let words: GlowTypedWordsPayload?

    static let unpaired = Self(glow: false, voice: false, scene: "stars", mark: "", words: nil)

    static func mark(of pairing: StoredPairing) -> String? {
        journalGapIdentity(for: pairing).map { String(GlowWire.digest(Data("garmin-glow/\($0)".utf8)).prefix(16)) }
    }

    /// Put together from what can be read from the first unlock after a restart on, because the watch asks
    /// while the phone is in a pocket. Nil while the phone doesn't know its journal. The watch then keeps the
    /// last offer it had.
    @MainActor static func current(
        store: PairingCredentialStore,
        allowsSend: (StoredPairing) -> Bool,
        words: (GlowOwner) async -> GlowTypedWordsPayload?,
        scene: GlowScene? = GlowPreferences.pickedScene(),
        defaults: UserDefaults = .standard
    ) async -> Self? {
        var snapshot = store.snapshot()
        if snapshot.pairing == nil, snapshot.failedDurableClear == nil {
            // The store also starts empty when the keychain couldn't be read.
            do {
                if try store.reloadPairingFromKeychain() == nil {
                    let isVacant = try store.keyedSlot.map { try $0.current().phase == .vacant } ?? true
                    return isVacant ? .unpaired : nil
                }
            } catch {
                return nil
            }
            snapshot = store.snapshot()
        }
        guard snapshot.failedDurableClear == nil, let pairing = snapshot.pairing, allowsSend(pairing),
              let mark = Self.mark(of: pairing) else { return nil }
        let support = GarminGlowSupport.load(from: defaults)
        let isKnown = GlowFeature.enabled && support?.mark == mark
        var cached: GlowTypedWordsPayload?
        if let owner = GlowOwner(snapshot: snapshot) { cached = await words(owner) }
        return Self(
            glow: isKnown && support?.glow == true,
            voice: isKnown && support?.voice == true,
            scene: (scene ?? .stars).rawValue,
            mark: mark,
            words: cached
        )
    }
}

/// What the journal last said it takes from a Garmin watch. `GlowLibrary` keeps its own record of that where it
/// can't be read while the phone is locked.
nonisolated struct GarminGlowSupport: Codable, Equatable, Sendable {
    let mark: String
    let glow: Bool
    let voice: Bool

    private static let key = "garmin.glow.support"

    static func load(from defaults: UserDefaults = .standard) -> Self? {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    static func save(_ capabilities: [String], of pairing: StoredPairing?, to defaults: UserDefaults = .standard) {
        guard let pairing, let mark = GarminGlowOffer.mark(of: pairing) else { return }
        let glow = capabilities.contains("glow") && capabilities.contains("glow_watch")
        let support = Self(mark: mark, glow: glow, voice: glow && capabilities.contains("glow_opus"))
        defaults.set(try? JSONEncoder().encode(support), forKey: Self.key)
    }

    static func withdraw(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: Self.key)
    }
}
