// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class GlowLibrary {
    private(set) var supported = false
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
        clearCached: (@Sendable () async throws -> Void)? = nil
    ) {
        self.cache = cache
        self.client = client
        self.readCached = cachedReader ?? { try await cache.cached(for: $0) }
        self.clearCache = clearCached ?? { try await cache.clear() }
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
        self.supported = false
        self.owner = nil
        self.bundle = nil
        self.revision = UUID()
    }

    func withdrawn(ownerID: UUID) async {
#if DEBUG
        if self.debugLocked { return }
#endif
        guard let owner, owner.id == ownerID else { return }
        self.refresh?.cancel()
        self.generation = UUID()
        self.supported = false
        self.bundle = nil
        self.revision = UUID()
        do { _ = try await self.cache.admit(owner, supported: false, now: Date()) }
        catch { try? await self.cache.clear() }
    }

    private func unlink() {
#if DEBUG
        if self.debugLocked { return }
#endif
        UserDefaults.standard.removeObject(forKey: self.guideKey)
        self.retire()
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

    /// Restores the verified cached bundle for a confirmed pairing without waiting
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
        if self.bundle != nil, self.supported {
            return true
        }
        let revision = self.revision
        let pairingGeneration = snapshot.pairingGeneration
        let restored = try? await self.readCached(owner)
        let currentSnapshot = store.snapshot()
        guard self.revision == revision,
              self.owner == owner,
              config.journalSendConfirmed,
              currentSnapshot.pairingGeneration == pairingGeneration,
              GlowOwner(snapshot: currentSnapshot) == owner else {
            return false
        }
        if self.bundle == nil, let restored {
            self.bundle = restored
            self.supported = true
        }
        return self.bundle != nil && self.supported
    }

    func synchronize(config: AppConfig, tunnel: TunnelManager, enabled: Bool = GlowFeature.enabled) {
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
        let connection = tunnel.activeConnection
        self.refresh = Task { [weak self, weak config, weak tunnel] in
            guard let self else { return }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.generation == token && config?.journalSendConfirmed == true &&
                    store.snapshot().pairingGeneration == snapshot.pairingGeneration &&
                    GlowOwner(snapshot: store.snapshot()) == owner && tunnel?.activeConnection?.epoch == connection?.epoch
            }
            await self.purge?.value
            guard current() else { return }
            if self.bundle == nil {
                let restored = try? await self.cache.cached(for: owner)
                guard current() else { return }
                self.bundle = restored
                self.supported = restored != nil
            }
            guard let port = connection?.port, (1...65535).contains(port),
                  case let .read(_, capabilities?) = await self.client.fetchStatusReport(localPort: port, strictGlow: true),
                  current() else { return }
            let listed = capabilities.contains("glow")
            self.supported = listed
            if !listed {
                self.bundle = nil
                self.revision = UUID()
            }
            do {
                var due = try await self.cache.admit(owner, supported: listed, now: Date())
                if listed && self.bundle == nil && current() {
                    let restored = try? await self.cache.cached(for: owner)
                    guard current() else { return }
                    self.bundle = restored
                }
                if !due, listed, current(),
                   let delay = try await self.cache.retryDelay(for: owner, now: Date()) {
                    try await Task.sleep(for: .seconds(delay))
                    guard current() else { return }
                    due = try await self.cache.admit(owner, supported: true, now: Date())
                }
                guard due, current(),
                      let url = URL(string: "http://127.0.0.1:\(port)/app/devices/ingest/glow/bundle")
                else { return }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                request.setValue("3", forHTTPHeaderField: "X-Solstone-Protocol-Version")
                let (bytes, status) = try await self.client.tilesRequest(request, timeout: .seconds(20), maxBytes: GlowBundle.limit)
                guard current() else { return }
                if status == 404 || status == 405 {
                    self.supported = false
                    self.bundle = nil
                    self.revision = UUID()
                    _ = try await self.cache.admit(owner, supported: false, now: Date())
                    return
                }
                guard status == 200 else { return }
                let verified = try await self.cache.install(bytes, for: owner)
                guard current() else { return }
                if self.bundle?.words != verified.words { self.revision = UUID() }
                self.bundle = verified
            } catch {
                // Failed refreshes leave the last verified contents in place.
            }
        }
    }
}
