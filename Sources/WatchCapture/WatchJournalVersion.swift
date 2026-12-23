// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation

nonisolated struct WatchJournalVersionPayload: Codable {
    static let contextKey = "journalVersion"
    static let requestKey = "journalVersionRequest"
    let revision: Int
    let identity: String?
    let version: String?
    let current: Bool
    let nonce: String?
    let versionObservedAt: TimeInterval?
    let journalOS: String?
    let journalOSVersion: String?
    let journalArch: String?
    let journalBuild: String?
    let glowSupported: Bool?
    let watchGlowSupported: Bool?
    let glowCapabilitiesLive: Bool?
    /// The drawing picked for Glow on the iPhone. Nil when the iPhone couldn't read it.
    let glowScene: String?

    init(
        revision: Int,
        identity: String?,
        version: String?,
        current: Bool,
        nonce: String?,
        versionObservedAt: TimeInterval?,
        journalOS: String?,
        journalOSVersion: String?,
        journalArch: String?,
        journalBuild: String?,
        glowSupported: Bool? = nil,
        watchGlowSupported: Bool? = nil,
        glowCapabilitiesLive: Bool? = nil,
        glowScene: String? = nil
    ) {
        self.revision = revision
        self.identity = identity
        self.version = version
        self.current = current
        self.nonce = nonce
        self.versionObservedAt = versionObservedAt
        self.journalOS = journalOS
        self.journalOSVersion = journalOSVersion
        self.journalArch = journalArch
        self.journalBuild = journalBuild
        self.glowSupported = glowSupported
        self.watchGlowSupported = watchGlowSupported
        self.glowCapabilitiesLive = glowCapabilitiesLive
        self.glowScene = glowScene
    }
}

/// Context replays and disk restores carry a value, but only a response to this
/// reachability session can establish freshness on the watch.
@MainActor
@Observable
final class WatchJournalVersionState {
    private(set) var version: String?
    private(set) var isCurrent = false
    private(set) var versionObservedAt: TimeInterval?
    private(set) var journalOS: String?
    private(set) var journalOSVersion: String?
    private(set) var journalArch: String?
    private(set) var journalBuild: String?
    private(set) var glowSupported = false
    private(set) var watchGlowSupported = false
    private(set) var glowScene: String?
    private(set) var pairingIdentity: String?
    @ObservationIgnored var onPairingIdentityChanged: (@MainActor (_ previous: String?, _ current: String?) -> Void)?
    @ObservationIgnored var onGlowSupportWithdrawn: (@MainActor () -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var identity: String?
    @ObservationIgnored private var nonce: String?
    private static let storageKey = "receivedJournalVersion"

    var displayValue: String {
        guard let version else { return "unknown" }
        return isCurrent ? version : AppStrings.ios_services_lastknown("\(version)")
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey) {
            receive(data, live: false)
        }
    }

    func disconnected() {
        nonce = nil
        isCurrent = false
    }

    func beginReachableSession() -> String {
        disconnected()
        let nonce = UUID().uuidString
        self.nonce = nonce
        return nonce
    }

    func receive(_ data: Data, live: Bool) {
        guard let payload = try? JSONDecoder().decode(WatchJournalVersionPayload.self, from: data),
              payload.revision > 0, payload.revision >= revision,
              payload.version == nil || sanitizedJournalVersion(payload.version!) != nil else { return }
        if payload.revision > revision {
            let previousIdentity = self.identity
            let identityChanged = payload.identity != previousIdentity
            let nextGlowSupported: Bool
            let nextWatchGlowSupported: Bool
            if payload.identity == nil {
                nextGlowSupported = false
                nextWatchGlowSupported = false
            } else if identityChanged {
                nextGlowSupported = payload.glowSupported ?? false
                nextWatchGlowSupported = nextGlowSupported && (payload.watchGlowSupported ?? false)
            } else {
                nextGlowSupported = payload.glowSupported ?? self.glowSupported
                nextWatchGlowSupported = nextGlowSupported
                    ? (payload.watchGlowSupported ?? self.watchGlowSupported)
                    : false
            }
            revision = payload.revision
            identity = payload.identity
            pairingIdentity = payload.identity
            version = payload.identity == nil ? nil : payload.version
            versionObservedAt = payload.versionObservedAt
            journalOS = payload.identity == nil ? nil : payload.journalOS
            journalOSVersion = payload.identity == nil ? nil : payload.journalOSVersion
            journalArch = payload.identity == nil ? nil : payload.journalArch
            journalBuild = payload.identity == nil ? nil : payload.journalBuild
            glowSupported = nextGlowSupported
            watchGlowSupported = nextWatchGlowSupported
            // The pick belongs to the iPhone, not to a journal, so it outlives a pairing change.
            glowScene = payload.glowScene ?? glowScene
            isCurrent = false
            // Persist merged glow capability values so a later payload omitting nil fields
            // never drops cached Watch Glow availability across a Watch relaunch.
            let persisted = WatchJournalVersionPayload(
                revision: payload.revision,
                identity: payload.identity,
                version: payload.version,
                current: payload.current,
                nonce: payload.nonce,
                versionObservedAt: payload.versionObservedAt,
                journalOS: payload.journalOS,
                journalOSVersion: payload.journalOSVersion,
                journalArch: payload.journalArch,
                journalBuild: payload.journalBuild,
                glowSupported: payload.identity == nil ? nil : nextGlowSupported,
                watchGlowSupported: payload.identity == nil ? nil : nextWatchGlowSupported,
                glowCapabilitiesLive: nil,
                glowScene: glowScene
            )
            let bytesToStore = (try? JSONEncoder().encode(persisted)) ?? data
            defaults.set(bytesToStore, forKey: Self.storageKey)
            if identityChanged {
                self.onPairingIdentityChanged?(previousIdentity, payload.identity)
            }
            if payload.identity != nil,
               payload.glowCapabilitiesLive == true,
               payload.glowSupported == false {
                self.onGlowSupportWithdrawn?()
            }
        }
        if live, let nonce, payload.nonce == nonce,
           payload.identity == identity, payload.version == version {
            isCurrent = payload.current && version != nil
            if payload.revision == revision,
               payload.identity != nil,
               payload.glowCapabilitiesLive == true,
               payload.glowSupported == false {
                self.glowSupported = false
                self.watchGlowSupported = false
                self.onGlowSupportWithdrawn?()
            }
        }
    }
}

nonisolated func sanitizedJournalVersion(_ value: String) -> String? {
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !value.unicodeScalars.contains(where: {
              $0.value <= 0x1F || (0x7F...0x9F).contains($0.value) || CharacterSet.newlines.contains($0)
          }) else { return nil }
    return value
}
