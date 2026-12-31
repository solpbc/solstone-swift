// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import SolstoneSPL
import os

private let appConfigLog = Logger(subsystem: "app.solstone.swift", category: "app-config")

@MainActor
@Observable
final class AppConfig {
    @ObservationIgnored var glowSession: GlowSession?
    @ObservationIgnored lazy var glow = GlowLibrary()
    var host: String
    var port: Int
    var journalRoot: String
    var deviceID: String
    var pairingStorageUnavailable = false
    private(set) var failedRemovalHandle: Data?
    private(set) var pendingKeyedMark = false

    func resumeKeyedMarkOnLaunch(onboardingCompleted: Bool) -> Bool {
        guard !self.isPaired else { return false }
        self.setPendingKeyedMark(true)
        return onboardingCompleted
    }

    func setPendingKeyedMark(_ pending: Bool) {
        guard !self.isPaired else { return }
        self.pendingKeyedMark = pending
        self.appGroupMirror.writeUnpaired(pendingKeyedMark: pending)
    }
    var isPaired: Bool
    var homeLabel: String
    var clientCertFingerprintHex: String
    var pairedAt: Date?
    var loopbackPort: Int?
    private var journalSendConfirmationValue: Bool
    /// Mirrors send confirmation into the Safari extension's shared store, which
    /// is what lets Safari take in pages while the app is closed. A failed write
    /// never touches the journal's own confirmation; it is retried at the next
    /// sync (each foreground).
    @ObservationIgnored var safariAuthority: ((Bool) throws -> Void)?
    /// Serialized, epoch-guarded coordinator wired only in builds carrying the Safari extension.
    @ObservationIgnored var safariAuthorityCoordinator: SafariAuthorityCoordinator?
    @ObservationIgnored private var pendingSafariAuthorityTask: Task<Bool, Never>?
    var journalSendConfirmed: Bool {
        get { self.journalSendConfirmationValue && self.store.hasActiveOwner }
        set {
            self.journalSendConfirmationValue = newValue
            let effectiveConfirmed = self.journalSendConfirmed
            if effectiveConfirmed, let coordinator = self.safariAuthorityCoordinator {
                // Bump epoch synchronously before returning so a following revocation always wins.
                self.pendingSafariAuthorityTask = coordinator.enqueuePublish(true)
            } else {
                self.publishSafariAuthority(effectiveConfirmed)
            }
        }
    }

    @discardableResult
    func syncSafariAuthority() -> Bool {
        self.publishSafariAuthority(self.journalSendConfirmed)
    }

    @discardableResult
    func syncSafariAuthorityAsync() async -> Bool {
        let effectiveConfirmed = self.journalSendConfirmed
        if let coordinator = self.safariAuthorityCoordinator {
            let task = coordinator.enqueuePublish(effectiveConfirmed)
            self.pendingSafariAuthorityTask = task
            return await task.value
        }
        return self.publishSafariAuthority(effectiveConfirmed)
    }

    func waitForPendingSafariAuthorityForTesting() async {
        _ = await self.pendingSafariAuthorityTask?.value
    }

    /// Closes Safari's intake before a pairing changes, so no page is taken in
    /// under a confirmation that is about to end.
    @discardableResult
    private func publishSafariAuthority(_ confirmed: Bool) -> Bool {
        do {
            if let coordinator = self.safariAuthorityCoordinator {
                try coordinator.publishSync(confirmed)
            } else {
                try self.safariAuthority?(confirmed)
            }
            return true
        } catch {
            appConfigLog.error("Safari authority write failed; retried on next sync")
            return false
        }
    }
    let sharedSources: SharedSources
    let sourcesCatalog: SourcesCatalogStore
    let tilePins: TilePinsStore
    let journalVersion: JournalVersionMetadata

    @ObservationIgnored let store: PairingCredentialStore
    @ObservationIgnored let confirmationStore: JournalSendConfirmationStore
    @ObservationIgnored let deviceMigrationStore: DeviceMigrationStore
    @ObservationIgnored private let endpointCache: EndpointCache
    @ObservationIgnored private let appGroupMirror: AppGroupMirror
    @ObservationIgnored private let journalMarkStore: JournalMarkStore
    @ObservationIgnored private var journalEvents: JournalEventStore?
    @ObservationIgnored private var lastKnownJournalIdentity: String?
    /// Advances when pairing moves to a different known journal, so observers can refresh for the new journal.
    var journalIdentityEpoch = 0

    init(
        loadPairing: @escaping @Sendable () throws -> StoredPairing? = { try SPLRuntime.keychainStore.load() },
        savePairing: @escaping @Sendable (StoredPairing) throws -> Void = { try SPLRuntime.keychainStore.save($0) },
        deletePairing: @escaping @Sendable () throws -> Void = { try SPLRuntime.keychainStore.delete() },
        confirmationStore: JournalSendConfirmationStore? = nil,
        store: PairingCredentialStore? = nil,
        endpointCache: EndpointCache = .shared,
        appGroupMirror: AppGroupMirror = AppGroupMirror(),
        journalMarkStore: JournalMarkStore = JournalMarkStore(),
        journalVersion: JournalVersionMetadata = JournalVersionMetadata()
    ) {
        let effectiveConfirmationStore = confirmationStore ?? SPLRuntime.confirmationStore
        let effectiveStore = store ?? PairingCredentialStore(
            confirmationStore: effectiveConfirmationStore,
            migrationStore: SPLRuntime.deviceMigrationStore,
            loadPairing: loadPairing,
            savePairing: savePairing,
            deletePairing: deletePairing
        )
        let shared = SharedSources(credentials: effectiveStore)
        self.sharedSources = shared
        self.sourcesCatalog = SourcesCatalogStore(credentials: effectiveStore, client: shared.client)
        self.tilePins = TilePinsStore(credentials: effectiveStore, client: shared.client)
        self.store = effectiveStore
        self.confirmationStore = effectiveConfirmationStore
        self.deviceMigrationStore = effectiveStore.migrationStore
        self.endpointCache = endpointCache
        self.appGroupMirror = appGroupMirror
        self.journalMarkStore = journalMarkStore
        self.journalVersion = journalVersion
        self.host = ""
        self.port = 22
        self.journalRoot = ""
        self.deviceID = ""
        self.isPaired = false
        self.homeLabel = ""
        self.clientCertFingerprintHex = ""
        self.pairedAt = nil
        self.loopbackPort = nil
        self.journalSendConfirmationValue = false

        self.sourcesCatalog.admitted = { [weak self] in self?.journalSendConfirmed == true }
        self.tilePins.admitted = { [weak self] in self?.journalSendConfirmed == true }

        self.store.registerOnApplyPairing { [weak self] in
            self?.journalSendConfirmed = false
        }

        self.store.registerOnCredentialInvalidation { [weak self] in
            guard let self, self.store.isKeyedRevoked else { return }
            self.appGroupMirror.writeUnpaired(pendingKeyedMark: false)
        }
        guard self.recoverKeyedRemoval() else {
            self.appGroupMirror.clearPairing()
            return
        }
        do {
            if let pairing = try self.store.load() {
                self.applyDerivedState(from: pairing)
            } else {
                self.journalVersion.clear()
                self.appGroupMirror.clearPairing()
            }
        } catch {
            appConfigLog.error("load stored pairing failed: \(String(describing: error), privacy: .public)")
            self.appGroupMirror.clearPairing()
        }

        do {
            let settleOutcome = try self.confirmationStore.settle(
                loadPairing: { try self.store.reloadPairingFromKeychain() },
                keyedFallback: { self.store.snapshot().pairing.flatMap { $0.isKeyed ? $0 : nil } },
                onRestoreSnapshot: { [weak self] restored in
                    self?.applyDerivedState(from: restored)
                }
            )
            self.journalSendConfirmed = settleOutcome.isConfirmed
        } catch {
            appConfigLog.error("confirmation settle failed on init: \(String(describing: error), privacy: .public)")
            self.journalSendConfirmed = false
        }
    }

    @discardableResult
    func recoverKeyedRemoval() -> Bool {
        do {
            if try self.store.recoverKeyedRemoval() { self.finishPairingClear() }
            self.pairingStorageUnavailable = false
            return true
        } catch {
            self.pairingStorageUnavailable = true
            return false
        }
    }

    func reportKeyedRemovalFailure() {
        guard let handle = self.store.snapshot().pairing?.keyed?.handle else { return }
        self.failedRemovalHandle = handle
        self.pairingStorageUnavailable = true
    }

    /// The pairing screen's own work on the keyed slot. It adopts the pairing itself, so nothing
    /// else takes an approved slot up in the middle of it.
    @ObservationIgnored private var keyedPairingWork = 0

    func beginKeyedPairingWork() { self.keyedPairingWork += 1 }
    func endKeyedPairingWork() { self.keyedPairingWork -= 1 }

    /// Runs the new-pairing steps an app ending after the owner's approval left behind. Call it once the
    /// sources have registered theirs; a try that fails is made again by `retrySettleIfNeeded`.
    func finishOwedNewPairing() {
        self.takesUpOwedNewPairing = true
        guard self.isPaired, self.keyedPairingWork == 0 else { return }
        self.glow.bindStoreIfNeeded(self.store)
        do {
            try self.store.finishOwedNewPairing()
        } catch {
            appConfigLog.error("new pairing steps still owed: \(String(describing: error), privacy: .public)")
        }
    }

    @ObservationIgnored private var takesUpOwedNewPairing = false

    @discardableResult
    func retrySettleIfNeeded() -> Bool {
        guard self.keyedPairingWork == 0 else { return false }
        defer { if self.takesUpOwedNewPairing { self.finishOwedNewPairing() } }
        guard !self.journalSendConfirmed else { return false }
        do {
            let settleOutcome = try self.confirmationStore.settle(
                loadPairing: { try self.store.reloadPairingFromKeychain() },
                keyedFallback: { self.store.snapshot().pairing.flatMap { $0.isKeyed ? $0 : nil } },
                onRestoreSnapshot: { [weak self] restored in
                    guard let self, !self.isPaired || self.deviceID != restored.instanceID
                        || self.clientCertFingerprintHex != Self.normalizedFingerprint(restored.fingerprint) else { return }
                    self.applyDerivedState(from: restored)
                }
            )
            if settleOutcome.isConfirmed {
                self.journalSendConfirmed = true
                return true
            }
            return false
        } catch {
            appConfigLog.error("confirmation retry settle failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func applyPairing(_ pairing: StoredPairing) throws {
        self.publishSafariAuthority(false)
        let newIdentity = journalVersionMetadataIdentity(for: pairing)
        let unchangedIdentity = newIdentity != nil && newIdentity == self.journalVersion.identity
        self.journalSendConfirmed = false
        do {
            try self.store.applyPairing(pairing)
        } catch {
            if self.store.snapshot().pairing?.fingerprint == pairing.fingerprint {
                if !unchangedIdentity { self.journalVersion.clear() }
                self.applyDerivedState(from: pairing)
            }
            throw error
        }
        if !unchangedIdentity {
            self.journalVersion.clear()
        }
        self.reflectCommittedPairing(pairing)
        appConfigLog.info("pairing applied for \(pairing.homeLabel, privacy: .public)")
    }

    /// Seeds `journal-identity.json` when the file is absent and reconciles stale on-disk identity
    /// while paired. No pairing stores `unknown`. A pairing whose identity cannot be computed
    /// stores nothing.
    func attachJournalEvents(_ store: JournalEventStore) {
        self.journalEvents = store
        guard !self.pairingStorageUnavailable else { return }
        let pairing: StoredPairing?
        do {
            pairing = try self.store.load()
        } catch {
            appConfigLog.error("journal identity seed failed")
            return
        }
        let stored = store.readIdentity()
        if let pairing {
            guard let computed = journalGapIdentity(for: pairing) else { return }
            let previous = self.lastKnownJournalIdentity ?? stored
            self.lastKnownJournalIdentity = computed
            if let previous, previous != "unknown", previous != computed {
                self.journalIdentityEpoch += 1
            }
            if stored == nil {
                do {
                    try store.seedIdentityIfAbsent(computed)
                } catch {
                    appConfigLog.error("journal identity seed failed")
                }
            } else if stored != computed {
                do {
                    try store.writeIdentity(computed)
                } catch {
                    appConfigLog.error("journal identity write failed")
                }
            }
        } else {
            if stored == nil {
                do {
                    try store.seedIdentityIfAbsent("unknown")
                } catch {
                    appConfigLog.error("journal identity seed failed")
                }
            }
            if self.lastKnownJournalIdentity == nil {
                self.lastKnownJournalIdentity = stored ?? "unknown"
            }
        }
    }

    func reflectCommittedPairing(_ pairing: StoredPairing) {
        guard self.store.snapshot().pairing?.fingerprint == pairing.fingerprint else { return }
        let newIdentity = journalVersionMetadataIdentity(for: pairing)
        if newIdentity != self.journalVersion.identity { self.journalVersion.clear() }
        self.journalSendConfirmed = false
        self.applyDerivedState(from: pairing)
        self.noteJournalIdentity(pairing)
        if !pairing.isKeyed {
            Task { await self.endpointCache.bootstrap(from: pairing) }
        }
    }

    func saveJournalMark(_ mark: JournalMark, journalID: String) {
        self.journalMarkStore.save(mark, journalID: journalID)
    }

    @discardableResult
    func adoptKeyedPairing(
        _ snapshot: KeyedPairingSlot.Snapshot,
        mark: JournalMark? = nil,
        isNewPairing: Bool
    ) throws -> StoredPairing {
        self.publishSafariAuthority(false)
        let pairing = try self.store.adoptKeyedPairing(snapshot, isNewPairing: isNewPairing)
        if let mark {
            self.journalMarkStore.save(mark, journalID: pairing.instanceID)
        }
        let newIdentity = journalVersionMetadataIdentity(for: pairing)
        if newIdentity != self.journalVersion.identity {
            self.journalVersion.clear()
        }
        self.applyDerivedState(from: pairing)
        self.journalSendConfirmed = self.store.hasActiveOwner && pairing.keyed?.phase.isConfirmedForSend == true
        self.noteJournalIdentity(pairing)
        appConfigLog.info("keyed pairing adopted")
        return pairing
    }

    func applyMigratedPairing(_ pairing: StoredPairing) {
        self.applyDerivedState(from: pairing)
        self.journalSendConfirmed = self.confirmationStore.allowsSend(pairing: pairing)
        self.noteJournalIdentity(pairing)
        Task { await self.endpointCache.bootstrap(from: pairing) }
        appConfigLog.info("migrated pairing applied for \(pairing.homeLabel, privacy: .public)")
    }

    /// Same journal, `unknown`, or a missing identity leaves `journalIdentityEpoch` unchanged.
    /// Switching between two distinct known journals updates memory and advances
    /// `journalIdentityEpoch` immediately, then persists `journal-identity.json` best-effort.
    /// A pairing whose identity cannot be computed changes nothing.
    private func noteJournalIdentity(_ pairing: StoredPairing) {
        guard let newIdentity = journalGapIdentity(for: pairing) else { return }
        let previous = self.lastKnownJournalIdentity ?? self.journalEvents?.readIdentity()
        self.lastKnownJournalIdentity = newIdentity
        if let previous, previous != "unknown", previous != newIdentity {
            self.journalIdentityEpoch += 1
        }
        guard let events = self.journalEvents else { return }
        do {
            try events.writeIdentity(newIdentity)
        } catch {
            appConfigLog.error("journal identity write failed")
        }
    }

    @discardableResult
    func clearPairing() -> Bool {
        do {
            self.publishSafariAuthority(false)
            if self.store.snapshot().pairing == nil && self.store.isKeyedRevoked {
                self.store.clearKeyedRevokedFlag()
                self.finishPairingClear()
                return true
            }
            if self.store.snapshot().pairing == nil {
                try self.store.clearPairing()
            } else {
                let lease = try self.store.beginPairingInvalidation()
                guard try self.store.clearPairing(invalidation: lease) else { return false }
            }
        } catch {
            appConfigLog.error("clear pairing keychain failed: \(String(describing: error), privacy: .public)")
            return false
        }

        self.finishPairingClear()
        return true
    }

    func beginPairingInvalidation(
        expectedOwnerID: UUID? = nil,
        expectedPairingGeneration: UInt64? = nil
    ) throws -> DeviceMigrationInvalidationLease {
        self.publishSafariAuthority(false)
        let lease = try self.store.beginPairingInvalidation(
            expectedOwnerID: expectedOwnerID,
            expectedPairingGeneration: expectedPairingGeneration
        )
        self.journalSendConfirmationValue = false
        return lease
    }

    @discardableResult
    func clearPairing(invalidation lease: DeviceMigrationInvalidationLease) -> Bool {
        do {
            self.publishSafariAuthority(false)
            guard try self.store.clearPairing(invalidation: lease) else { return false }
        } catch {
            self.reportKeyedRemovalFailure()
            appConfigLog.error("clear pairing cleanup failed: \(String(describing: error), privacy: .public)")
            return false
        }
        self.finishPairingClear()
        return true
    }

    @ObservationIgnored weak var exportTransferManager: JournalExportTransferManager?

    private func finishPairingClear() {
        self.exportTransferManager?.cancelForUnpair()
        self.pendingKeyedMark = false
        self.failedRemovalHandle = nil
        self.pairingStorageUnavailable = false
        self.journalSendConfirmed = false
        self.sourcesCatalog.forget()
        self.tilePins.forget()
        self.journalVersion.clear()
        Task {
            await self.endpointCache.wipe()
        }
        self.host = ""
        self.port = 22
        self.journalRoot = ""
        self.deviceID = ""
        self.isPaired = false
        self.homeLabel = ""
        self.clientCertFingerprintHex = ""
        self.pairedAt = nil
        self.loopbackPort = nil
        self.appGroupMirror.clearPairing()
        // The mark is a property of the pairing, so unpairing is the one and only event that
        // clears it. ⛔ Nothing else may — see `JournalMarkStore`.
        self.journalMarkStore.clear()
        // The in-app journal's cached pages and remembered port belong to this pairing.
        JournalWebDataStore.forgetPairing()
        appConfigLog.info("pairing cleared")
    }

    func currentSessionKey() -> String? {
        nil
    }

    /// True when a pairing is stored and the owner has not confirmed the journal's mark.
    ///
    /// Accepted window: if `settle` throws before first unlock, `journalSendConfirmed` can
    /// read false while a later `allowsSend` would be true, until `retrySettleIfNeeded` on
    /// the next foreground. `ContentView.presentHeldJournalReAskIfNeeded` and `SolstoneSwiftApp`
    /// already call `retrySettleIfNeeded` on foreground and connect. This property does not
    /// exempt that window.
    var awaitingMarkConfirmation: Bool {
        self.isPaired && !self.journalSendConfirmed
    }

#if DEBUG
    func seedUITestPairing(
        host: String = "journal.local",
        port: Int = 22,
        journalRoot: String = "http://127.0.0.1:7071",
        deviceID: String = "ui-test-device",
        sessionKey: String? = nil,
        homeLabel: String = "ui-test-solstone",
        endpointPort: Int? = nil,
        relayEndpoint: String? = nil,
        confirmsSend: Bool = true
    ) {
        let endpointPort = endpointPort ?? Self.endpointPort(from: journalRoot)
            ?? Int(ProcessInfo.processInfo.environment["MOCK_PAIRING_PORT"] ?? "")
            ?? port
        let endpointHost = URL(string: journalRoot)?.host ?? host
        let pairing = StoredPairing(
            instanceID: "ui-test-instance",
            homeLabel: homeLabel,
            relayEndpoint: relayEndpoint ?? "wss://127.0.0.1:\(endpointPort)",
            fingerprint: Self.syntheticFingerprint,
            clientCertPEM: CertlessTrustConstants.leafPEM,
            clientKeyPEM: Self.syntheticPrivateKeyPEM,
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .enrolled(deviceToken: sessionKey ?? "ui-test-device-token", expiresAt: nil),
            localEndpoints: [
                LocalEndpoint(host: endpointHost, port: endpointPort, scope: "")
            ],
            pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )

        do {
            try self.applyPairing(pairing)
            // This DEBUG fixture represents an already paired shell. A prior
            // no-journal test can leave the same journal's adoption baseline;
            // reseeding it must not become a new owner replacement ceremony.
            try self.deviceMigrationStore.finishFreshPairing(pairing: pairing, includeFreshPairOffer: false)
        } catch {
            appConfigLog.error("ui-test pairing seed save failed: \(String(describing: error), privacy: .public)")
            self.applyDerivedState(from: pairing)
        }
        self.journalRoot = journalRoot
        self.host = host
        self.port = endpointPort
        self.loopbackPort = endpointPort
        self.deviceID = deviceID

        if confirmsSend {
            do {
                try self.confirmationStore.writeRecord(for: pairing)
                self.journalSendConfirmed = true
            } catch {
                appConfigLog.error("ui-test confirmation write failed: \(String(describing: error), privacy: .public)")
            }
        } else {
            self.journalSendConfirmed = false
        }
    }
#endif

    private func applyDerivedState(from pairing: StoredPairing) {
        self.pendingKeyedMark = false
        self.journalVersion.setIdentity(journalVersionMetadataIdentity(for: pairing))
        let firstEndpoint = pairing.localEndpoints.first
        self.host = firstEndpoint?.host ?? URL(string: pairing.relayEndpoint)?.host ?? ""
        self.port = firstEndpoint?.port ?? URL(string: pairing.relayEndpoint)?.port ?? 443
        self.journalRoot = firstEndpoint.map { "http://127.0.0.1:\($0.port)" } ?? ""
        self.deviceID = pairing.instanceID
        self.isPaired = true
        self.homeLabel = pairing.homeLabel
        self.clientCertFingerprintHex = Self.normalizedFingerprint(pairing.fingerprint)
        self.pairedAt = pairing.pairedAt
        self.loopbackPort = firstEndpoint?.port
        self.appGroupMirror.writePairing(journalName: nil, identity: self.journalVersion.identity)
    }

    private static func normalizedFingerprint(_ fingerprint: String) -> String {
        let lower = fingerprint.lowercased()
        if lower.hasPrefix("sha256:") {
            return String(lower.dropFirst("sha256:".count))
        }
        return lower
    }

    func loadStoredPairing() -> StoredPairing? {
        do {
            return try self.store.load()
        } catch {
            appConfigLog.error("load stored pairing failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

#if DEBUG
    private static func endpointPort(from journalRoot: String) -> Int? {
        guard let url = URL(string: journalRoot) else { return nil }
        return url.port
    }

    private static let syntheticFingerprint = String(repeating: "a", count: 64)
    private static let syntheticPrivateKeyPEM = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgaaaaaaaaaaaaaaaaaaaa
    aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaahRANCAASaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    aaaaaaaaaaaaaaaaaaaaaaaaaaaa
    -----END PRIVATE KEY-----
    """
#endif
}
