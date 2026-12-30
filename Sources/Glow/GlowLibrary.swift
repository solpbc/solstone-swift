// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class GlowLibrary {
    private(set) var supported = false
    private(set) var watchGlowSupported = false
    private(set) var hasObservedSupport = false
    private(set) var glowCapabilitiesLive = false
    private(set) var typedWords: GlowTypedWordsPayload?

    @ObservationIgnored var onSupportChanged: (@MainActor () -> Void)?
    @ObservationIgnored var onTypedWordsChanged: (@MainActor (GlowTypedWordsPayload) -> Void)?
    @ObservationIgnored var onTypedWordsCleared: (@MainActor () -> Void)?

    var guideKey: String {
        guard let owner else { return "glow.guide.unpaired" }
        return "glow.guide." + GlowWire.digest(Data((owner.id.uuidString + owner.identity).utf8))
    }
    var guideSeen: Bool {
        get { UserDefaults.standard.bool(forKey: self.guideKey) }
        set { UserDefaults.standard.set(newValue, forKey: self.guideKey) }
    }
    private(set) var bundle: GlowBundle?
    private(set) var revision = UUID()
    private let cache: GlowCache
    private let readCached: @Sendable (GlowOwner) async throws -> GlowBundle?
    private let clearCache: @Sendable () async throws -> Void
    private let client: AuthenticatedHomeClient
    private let statusReader: @Sendable (Int) async -> JournalStatusReport
    private let requestRunner: @Sendable (URLRequest, Duration, Int) async throws -> (Data, Int)
    private let clock: @Sendable () -> Date
    private var owner: GlowOwner?
    private var purge: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    private var bound = false
    private var generation = UUID()
#if DEBUG
    @ObservationIgnored private var debugLocked = false

    func seedUITest(bundle: GlowBundle? = nil) {
        self.debugLocked = true
        self.refresh?.cancel()
        self.refresh = nil
        self.generation = UUID()
        self.supported = true
        self.watchGlowSupported = true
        self.hasObservedSupport = true
        self.glowCapabilitiesLive = true
        do {
            self.bundle = try bundle ?? GlowBundle()
        } catch {
            preconditionFailure("Failed to load bundled Glow scenes for UI test: \(error)")
        }
        self.revision = UUID()
    }
#endif
    var isRefreshActive: Bool { self.refresh.map { !$0.isCancelled } ?? false }

    init(
        cache: GlowCache = GlowCache(),
        client: AuthenticatedHomeClient = AuthenticatedHomeClient(),
        cachedReader: (@Sendable (GlowOwner) async throws -> GlowBundle?)? = nil,
        clearCached: (@Sendable () async throws -> Void)? = nil,
        statusReader: (@Sendable (Int) async -> JournalStatusReport)? = nil,
        requestRunner: (@Sendable (URLRequest, Duration, Int) async throws -> (Data, Int))? = nil,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.cache = cache
        self.client = client
        self.readCached = cachedReader ?? { try await cache.cached(for: $0) }
        self.clearCache = clearCached ?? { try await cache.clear() }
        self.statusReader = statusReader ?? { localPort in
            await client.fetchStatusReport(localPort: localPort, strictGlow: true)
        }
        self.requestRunner = requestRunner ?? { request, timeout, maxBytes in
            try await client.tilesRequest(request, timeout: timeout, maxBytes: maxBytes)
        }
        self.clock = clock
    }

    /// The words for a Garmin watch, which asks while no window is open. `owner` is the phone's own pairing.
    func cachedWords(for owner: GlowOwner) async -> GlowTypedWordsPayload? {
        try? await self.cache.cachedTypedWords(for: owner)
    }

    func waitForRefresh() async {
        await self.refresh?.value
    }

    private func applySupportState(
        supported: Bool,
        watchGlowSupported: Bool,
        hasObservedSupport: Bool,
        glowCapabilitiesLive: Bool
    ) {
        let changed = self.supported != supported
            || self.watchGlowSupported != watchGlowSupported
            || self.hasObservedSupport != hasObservedSupport
            || self.glowCapabilitiesLive != glowCapabilitiesLive
        self.supported = supported
        self.watchGlowSupported = watchGlowSupported
        self.hasObservedSupport = hasObservedSupport
        self.glowCapabilitiesLive = glowCapabilitiesLive
        if changed {
            self.onSupportChanged?()
        }
    }

    func verifyForOpen() async -> Bool {
#if DEBUG
        if self.debugLocked { return self.supported && self.bundle != nil }
#endif
        guard self.supported, let owner else { return false }
        let revision = self.revision
        let bundle = try? await self.cache.cached(for: owner)
        guard self.owner == owner, self.revision == revision, self.supported else { return false }
        self.bundle = bundle
        return bundle != nil
    }

    private func retire() {
        self.refresh?.cancel()
        self.generation = UUID()
        self.owner = nil
        self.bundle = nil
        self.typedWords = nil
        self.revision = UUID()
        self.applySupportState(
            supported: false,
            watchGlowSupported: false,
            hasObservedSupport: false,
            glowCapabilitiesLive: false
        )
    }

    func withdrawn(ownerID: UUID) async {
#if DEBUG
        if self.debugLocked { return }
#endif
        guard let owner, owner.id == ownerID else { return }
        self.refresh?.cancel()
        self.generation = UUID()
        self.bundle = nil
        self.typedWords = nil
        self.revision = UUID()
        self.applySupportState(
            supported: false,
            watchGlowSupported: false,
            hasObservedSupport: true,
            glowCapabilitiesLive: true
        )
        self.onTypedWordsCleared?()
        GarminGlowSupport.withdraw()
        do {
            _ = try await self.cache.admit(owner, supported: false, watchSupported: false, now: self.clock())
            try await self.cache.clearTypedWords()
        } catch {
            try? await self.cache.clear()
        }
    }

    private func unlink() {
#if DEBUG
        if self.debugLocked { return }
#endif
        UserDefaults.standard.removeObject(forKey: self.guideKey)
        self.retire()
        self.onTypedWordsCleared?()
        let previous = self.purge
        let clearCache = self.clearCache
        self.purge = Task {
            await previous?.value
            try? await clearCache()
        }
    }

    private func bindStoreIfNeeded(_ store: PairingCredentialStore) {
        guard !self.bound else { return }
        self.bound = true
        store.registerOnNewPairing { [weak self] in self?.unlink() }
        store.registerOnCredentialInvalidation { [weak self] in self?.unlink() }
        store.registerOnCredentialReplacement { [weak self] in self?.unlink() }
    }

    /// Restores the verified cached bundle and typed words for a confirmed pairing without waiting
    /// on the network or cancelling an in-flight `synchronize` refresh.
    func preloadCached(config: AppConfig, enabled: Bool = GlowFeature.enabled) async -> Bool {
#if DEBUG
        if self.debugLocked { return self.bundle != nil && self.supported }
#endif
        guard enabled else { return false }
        let store = config.store
        self.bindStoreIfNeeded(store)
        while let purge = self.purge {
            await purge.value
            if self.purge == purge { break }
        }
        let snapshot = store.snapshot()
        guard let owner = GlowOwner(snapshot: snapshot) else {
            self.unlink()
            return false
        }
        guard config.journalSendConfirmed else {
            self.retire()
            return false
        }
        if self.owner != owner {
            self.retire()
            self.owner = owner
        }
        let revision = self.revision
        let pairingGeneration = snapshot.pairingGeneration
        let restoredBundle: GlowBundle?
        if let existing = self.bundle, self.supported {
            restoredBundle = existing
        } else {
            restoredBundle = try? await self.readCached(owner)
        }
        let cachedSupport = try? await self.cache.cachedSupport(for: owner)
        let restoredTypedWords: GlowTypedWordsPayload?
        if let existingWords = self.typedWords {
            restoredTypedWords = existingWords
        } else {
            restoredTypedWords = try? await self.cache.cachedTypedWords(for: owner)
        }
        let currentSnapshot = store.snapshot()
        guard self.revision == revision,
              self.owner == owner,
              config.journalSendConfirmed,
              currentSnapshot.pairingGeneration == pairingGeneration,
              GlowOwner(snapshot: currentSnapshot) == owner else {
            return false
        }
        if self.bundle == nil, let restoredBundle {
            self.bundle = restoredBundle
            let watchSupported = cachedSupport?.watchSupported ?? self.watchGlowSupported
            self.applySupportState(
                supported: true,
                watchGlowSupported: watchSupported,
                hasObservedSupport: true,
                glowCapabilitiesLive: self.glowCapabilitiesLive
            )
        }
        if self.typedWords == nil, let restoredTypedWords {
            self.typedWords = restoredTypedWords
            self.onTypedWordsChanged?(restoredTypedWords)
        }
        return self.bundle != nil && self.supported
    }

    func synchronize(
        config: AppConfig,
        tunnel: TunnelManager,
        enabled: Bool = GlowFeature.enabled,
        connectionOverride: (@MainActor () -> (port: Int, epoch: UInt64)?)? = nil
    ) {
#if DEBUG
        if self.debugLocked { return }
#endif
        guard enabled else { return }
        let store = config.store
        self.bindStoreIfNeeded(store)
        let snapshot = store.snapshot()
        guard let owner = GlowOwner(snapshot: snapshot) else {
            self.unlink()
            return
        }
        guard config.journalSendConfirmed else {
            self.retire()
            return
        }
        if owner != self.owner {
            self.retire()
            self.owner = owner
        }
        self.refresh?.cancel()
        let token = UUID()
        self.generation = token
        let readConnection: @MainActor () -> (port: Int, epoch: UInt64)? = connectionOverride ?? { [weak tunnel] in
            tunnel?.activeConnection
        }
        let connection = readConnection()
        self.refresh = Task { [weak self, weak config] in
            guard let self else { return }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.generation == token && config?.journalSendConfirmed == true &&
                    store.snapshot().pairingGeneration == snapshot.pairingGeneration &&
                    GlowOwner(snapshot: store.snapshot()) == owner && readConnection()?.epoch == connection?.epoch
            }
            await self.purge?.value
            guard current() else { return }
            if self.bundle == nil {
                let restored = try? await self.cache.cached(for: owner)
                let cachedSupport = try? await self.cache.cachedSupport(for: owner)
                guard current() else { return }
                self.bundle = restored
                if restored != nil {
                    self.applySupportState(
                        supported: true,
                        watchGlowSupported: cachedSupport?.watchSupported ?? false,
                        hasObservedSupport: true,
                        glowCapabilitiesLive: false
                    )
                }
            }
            if self.typedWords == nil {
                let restoredWords = try? await self.cache.cachedTypedWords(for: owner)
                guard current() else { return }
                if let restoredWords {
                    self.typedWords = restoredWords
                    self.onTypedWordsChanged?(restoredWords)
                }
            }
            guard let port = connection?.port, (1...65535).contains(port),
                  case let .read(_, capabilities?) = await self.statusReader(port),
                  current() else { return }
            GarminGlowSupport.save(capabilities, of: snapshot.pairing)
            let listed = capabilities.contains("glow")
            let watchListed = listed && capabilities.contains("glow_watch")
            let typedWordsListed = listed && capabilities.contains("glow_typed_words")
            self.applySupportState(
                supported: listed,
                watchGlowSupported: watchListed,
                hasObservedSupport: true,
                glowCapabilitiesLive: true
            )
            if !listed {
                self.bundle = nil
                self.typedWords = nil
                self.revision = UUID()
                try? await self.cache.clearTypedWords()
                self.onTypedWordsCleared?()
            }

            // 1. Phone Glow scene + legacy word bundle (isolated from typed words).
            var bundleWithdrawn = false
            do {
                var due = try await self.cache.admit(
                    owner,
                    supported: listed,
                    watchSupported: watchListed,
                    now: self.clock()
                )
                if listed && self.bundle == nil && current() {
                    let restored = try? await self.cache.cached(for: owner)
                    guard current() else { return }
                    self.bundle = restored
                }
                if !due, listed, current(),
                   let delay = try await self.cache.retryDelay(for: owner, now: self.clock()) {
                    try await Task.sleep(for: .seconds(delay))
                    guard current() else { return }
                    due = try await self.cache.admit(
                        owner,
                        supported: true,
                        watchSupported: watchListed,
                        now: self.clock()
                    )
                }
                if due, current(),
                   let url = URL(string: "http://127.0.0.1:\(port)/app/devices/ingest/glow/bundle") {
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                    request.setValue("3", forHTTPHeaderField: "X-Solstone-Protocol-Version")
                    let (bytes, status) = try await self.requestRunner(request, .seconds(20), GlowBundle.limit)
                    guard current() else { return }
                    if status == 404 || status == 405 {
                        bundleWithdrawn = true
                        GarminGlowSupport.withdraw()
                        self.bundle = nil
                        self.typedWords = nil
                        self.revision = UUID()
                        self.applySupportState(
                            supported: false,
                            watchGlowSupported: false,
                            hasObservedSupport: true,
                            glowCapabilitiesLive: true
                        )
                        _ = try await self.cache.admit(owner, supported: false, watchSupported: false, now: self.clock())
                        try? await self.cache.clearTypedWords()
                        self.onTypedWordsCleared?()
                    } else if status == 200 {
                        let verified = try await self.cache.install(bytes, for: owner)
                        guard current() else { return }
                        if self.bundle?.words != verified.words { self.revision = UUID() }
                        self.bundle = verified
                    }
                }
            } catch {
                // Failed bundle refreshes leave the last verified contents in place and never block typed words.
            }

            // 2. Typed glow words + confirmed contact portraits (independent due gate and error isolation).
            guard !bundleWithdrawn, listed, typedWordsListed, current() else { return }
            do {
                let (wordsDue, cachedRev) = try await self.cache.admitTypedWords(owner, now: self.clock())
                guard wordsDue, current(),
                      let url = URL(string: "http://127.0.0.1:\(port)/app/devices/ingest/glow/words")
                else { return }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                request.setValue("3", forHTTPHeaderField: "X-Solstone-Protocol-Version")
                if let cachedRev {
                    request.setValue("\"\(cachedRev)\"", forHTTPHeaderField: "If-None-Match")
                }
                let (bytes, status) = try await self.requestRunner(
                    request,
                    .seconds(20),
                    GlowTypedWordsPayload.maxHTTPBodyBytes
                )
                guard current() else { return }
                if status == 304 {
                    try await self.cache.noteTypedWordsNotModified(for: owner, now: self.clock())
                } else if status == 200 {
                    let payload = try GlowTypedWordsPayload(jsonBytes: bytes)
                    try await self.cache.installTypedWords(payload, for: owner, now: self.clock())
                    guard current() else { return }
                    self.typedWords = payload
                    self.onTypedWordsChanged?(payload)
                }
                // 404/405 (older journal) and 503/other statuses preserve last verified cached words.
            } catch {
                // Failed typed-word refreshes preserve last verified cached words and send no clear to Watch.
            }
        }
    }
}
