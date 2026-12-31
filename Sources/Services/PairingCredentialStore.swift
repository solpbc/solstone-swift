// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneSPL
import os

private nonisolated let storeLog = Logger(subsystem: "app.solstone.swift", category: "pairing-store")

public nonisolated enum FailedDurableClearClassification: Sendable, Equatable {
    case uncommittedClear(pairingGen: UInt64, mutationGen: UInt64)
}

public nonisolated struct PairingCredentialSnapshot: Sendable, Equatable {
    public let pairing: StoredPairing?
    public let pairingIdentity: String?
    public let deviceOwnerID: UUID?
    public let pairingGeneration: UInt64
    public let accessMutationGeneration: UInt64
    public let isLiveRelayDisabled: Bool
    public let failedDurableClear: FailedDurableClearClassification?

    public init(
        pairing: StoredPairing?,
        pairingIdentity: String?,
        deviceOwnerID: UUID?,
        pairingGeneration: UInt64,
        accessMutationGeneration: UInt64,
        isLiveRelayDisabled: Bool,
        failedDurableClear: FailedDurableClearClassification?
    ) {
        self.pairing = pairing
        self.pairingIdentity = pairingIdentity
        self.deviceOwnerID = deviceOwnerID
        self.pairingGeneration = pairingGeneration
        self.accessMutationGeneration = accessMutationGeneration
        self.isLiveRelayDisabled = isLiveRelayDisabled
        self.failedDurableClear = failedDurableClear
    }
}

nonisolated final class PairingCredentialStore: @unchecked Sendable {
    private struct State {
        private(set) var pairing: StoredPairing? = nil
        private(set) var devicePairingIdentity: DevicePairingIdentity? = nil
        var pairingGeneration: UInt64 = 0
        var accessMutationGeneration: UInt64 = 0
        var liveRelayDisabled: Bool = false
        var pairingIdentity: String? = nil
        var deviceOwnerID: UUID? = nil
        var failedDurableClear: FailedDurableClearClassification? = nil
        var migrationGenerationPending = false
        var pendingKeyedInvalidation: (lease: DeviceMigrationInvalidationLease, handle: Data)? = nil
        var lastPairingWasKeyedRevoked = false
        /// The pairing whose new-pairing steps this process has run, and whether its slot says so.
        var newPairingSteps: (handle: Data, recorded: Bool)? = nil
        /// The pairing found to owe none, so the slot isn't read for it again.
        var settledPairingHandle: Data? = nil

        mutating func setPairing(_ newPairing: StoredPairing?) {
            if let newPairing {
                let identityUnchanged = self.pairing.map {
                    $0.instanceID == newPairing.instanceID && $0.caChainPEM == newPairing.caChainPEM
                } ?? false
                self.pairing = newPairing
                if !identityUnchanged {
                    self.devicePairingIdentity = try? DevicePairingIdentity.make(for: newPairing)
                }
            } else {
                self.pairing = nil
                self.devicePairingIdentity = nil
            }
        }
    }

    private let lock = NSLock()
    private var state = State()
    private let keychainQueue = DispatchQueue(label: "app.solstone.swift.pairing-store.keychain")
    /// Serializes keyed `withCurrentCredentialAdmission` against keyed invalidation/revocation.
    /// Lock order: `keychainQueue` -> `keyedAdmissionLock` -> `lock` -> `keyedSlot.stateLock`.
    private let keyedAdmissionLock = NSLock()
    let keyedSlot: KeyedPairingSlot?

    private let confirmationStore: JournalSendConfirmationStore
    let migrationStore: DeviceMigrationStore
    private let loadPairingClosure: @Sendable () throws -> StoredPairing?
    private let savePairingClosure: @Sendable (StoredPairing) throws -> Void
    private let deletePairingClosure: @Sendable () throws -> Void
    private let deletePushKeyClosure: @Sendable () throws -> Void

    init(
        confirmationStore: JournalSendConfirmationStore = SPLRuntime.confirmationStore,
        migrationStore: DeviceMigrationStore = .memory(),
        loadPairing: @escaping @Sendable () throws -> StoredPairing? = { try SPLRuntime.keychainStore.load() },
        savePairing: @escaping @Sendable (StoredPairing) throws -> Void = { try SPLRuntime.keychainStore.save($0) },
        deletePairing: @escaping @Sendable () throws -> Void = { try SPLRuntime.keychainStore.delete() },
        deletePushKey: @escaping @Sendable () throws -> Void = {},
        keyedSlot: KeyedPairingSlot? = nil
    ) {
        self.confirmationStore = confirmationStore
        self.migrationStore = migrationStore
        self.loadPairingClosure = loadPairing
        self.savePairingClosure = savePairing
        self.deletePairingClosure = deletePairing
        self.deletePushKeyClosure = deletePushKey
        self.keyedSlot = keyedSlot

        do {
            if let existing = try loadPairing() {
                self.state.setPairing(existing)
                self.state.pairingIdentity = journalVersionMetadataIdentity(for: existing)
                do {
                    self.state.deviceOwnerID = try self.recoverDeviceOwner(for: existing)
                } catch {
                    do {
                        self.state.deviceOwnerID = try migrationStore.claimExistingPairing(existing)
                    } catch {
                        storeLog.error("stored pairing has no active migration owner")
                    }
                }
            } else if let slot = keyedSlot,
                      let snapshot = try? slot.current(),
                      let projected = slot.storedPairingProjection(from: snapshot),
                      let keyed = projected.keyed {
                self.state.setPairing(projected)
                self.state.pairingIdentity = journalVersionMetadataIdentity(for: projected)
                self.state.deviceOwnerID = Self.keyedOwnerID(for: keyed.handle)
            }
        } catch {
            storeLog.error("stored pairing load failed on init")
        }
    }

    convenience init(
        store: SPLKeychainStore,
        confirmationStore: JournalSendConfirmationStore,
        migrationStore: DeviceMigrationStore = DeviceMigrationStore(),
        keyedSlot: KeyedPairingSlot? = nil
    ) {
        self.init(
            confirmationStore: confirmationStore,
            migrationStore: migrationStore,
            loadPairing: { try store.load() },
            savePairing: { try store.save($0) },
            deletePairing: { try store.delete() },
            deletePushKey: { try PushKeyStore.production().delete() },
            keyedSlot: keyedSlot
        )
    }

    private var onApplyPairingHook: (@MainActor @Sendable () -> Void)?
    private var onCredentialInvalidationHooks: [@MainActor @Sendable () -> Void] = []
    private var onCredentialReplacementHooks: [@MainActor @Sendable () -> Void] = []
    private var onNewPairingHooks: [@MainActor @Sendable () -> Void] = []

    func registerOnApplyPairing(_ hook: (@MainActor @Sendable () -> Void)?) {
        self.lock.withLock {
            self.onApplyPairingHook = hook
        }
    }

    func registerOnCredentialInvalidation(_ hook: (@MainActor @Sendable () -> Void)?) {
        self.lock.withLock {
            if let hook { self.onCredentialInvalidationHooks.append(hook) }
        }
    }

    func registerOnCredentialReplacement(_ hook: (@MainActor @Sendable () -> Void)?) {
        self.lock.withLock {
            if let hook { self.onCredentialReplacementHooks.append(hook) }
        }
    }

    /// Runs once for each pairing the owner commits through the pair flow: a first pairing, a
    /// pairing after an unpair (the same journal included) and a replacement. A relaunch, a
    /// reconnect, a migration, a recovery and a test seed commit no new pairing and never run it.
    /// An app that ends after the owner approves a pairing and before this runs, runs it on the next launch.
    /// It runs before the credential-replacement hooks, so what it saves lands before the tunnel
    /// is asked to reconnect.
    func registerOnNewPairing(_ hook: @escaping @MainActor @Sendable () -> Void) {
        self.lock.withLock {
            self.onNewPairingHooks.append(hook)
        }
    }

    private func runOnMain(_ hook: (@MainActor @Sendable () -> Void)?) {
        guard let hook else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { hook() }
        } else {
            DispatchQueue.main.sync { MainActor.assumeIsolated { hook() } }
        }
    }

    func performOnKeychainQueue<T>(_ block: () throws -> T) throws -> T {
        try self.keychainQueue.sync {
            try block()
        }
    }

    func reloadPairingFromKeychain() throws -> StoredPairing? {
        // The loadPairing closure must not hop to the main actor and must not call back onto keychainQueue.
        // Match mutations: Keychain queue before migration-store serialization.
        try self.keychainQueue.sync {
            if let loaded = try self.loadPairingClosure() {
                let ownerID = try self.recoverDeviceOwner(for: loaded)
                self.lock.withLock {
                    self.state.setPairing(loaded)
                    self.state.pairingIdentity = journalVersionMetadataIdentity(for: loaded)
                    self.state.deviceOwnerID = ownerID
                }
                return loaded
            }
            guard let slot = self.keyedSlot else { return nil }
            let snapshot = try slot.current()
            if let projected = slot.storedPairingProjection(from: snapshot),
               let keyed = projected.keyed {
                self.lock.withLock {
                    guard self.state.pendingKeyedInvalidation == nil else { return }
                    self.state.setPairing(projected)
                    self.state.pairingIdentity = journalVersionMetadataIdentity(for: projected)
                    self.state.deviceOwnerID = Self.keyedOwnerID(for: keyed.handle)
                    self.state.lastPairingWasKeyedRevoked = false
                }
                return self.lock.withLock { self.state.pairing }
            }
            self.lock.withLock {
                if self.state.pairing?.isKeyed == true, self.state.pendingKeyedInvalidation == nil {
                    self.state.setPairing(nil)
                    self.state.pairingIdentity = nil
                    self.state.deviceOwnerID = nil
                }
            }
            return nil
        }
    }

    static func keyedOwnerID(for handle: Data) -> UUID {
        let bytes = Array(handle.prefix(16))
        guard bytes.count == 16 else { return UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    var isKeyedRevoked: Bool {
        self.lock.withLock { self.state.lastPairingWasKeyedRevoked }
    }

    func recoverKeyedRemoval() throws -> Bool {
        try self.keychainQueue.sync {
            guard let slot = self.keyedSlot, self.snapshot().pairing == nil,
                  try self.loadPairingClosure() == nil else { return false }
            return try slot.finishOwnerRemoval {
                try self.confirmationStore.clearRecord()
                try self.deletePushKeyClosure()
            }
        }
    }

    var hasPendingKeyedInvalidation: Bool {
        self.lock.withLock { self.state.pendingKeyedInvalidation != nil }
    }

    func clearKeyedRevokedFlag() {
        self.lock.withLock { self.state.lastPairingWasKeyedRevoked = false }
    }

    func reloadLegacyPairingOnly() throws -> StoredPairing? {
        try self.keychainQueue.sync {
            try self.loadPairingClosure()
        }
    }

    func adoptKeyedPairing(_ snapshot: KeyedPairingSlot.Snapshot, isNewPairing: Bool) throws -> StoredPairing {
        var owesSteps = false
        let projected: StoredPairing = try self.keychainQueue.sync {
            guard let slot = self.keyedSlot else {
                throw KeyedStorageError.unavailable
            }
            guard try self.loadPairingClosure() == nil else {
                throw SPLKeychainError.encodingFailed
            }
            let current = self.lock.withLock {
                (self.state.pairing, self.state.failedDurableClear, self.state.pendingKeyedInvalidation != nil)
            }
            guard current.1 == nil, !current.2, current.0?.isKeyed != false else {
                throw SPLKeychainError.encodingFailed
            }
            guard let projected = slot.storedPairingProjection(from: snapshot),
                  let keyed = projected.keyed else {
                throw KeyedStorageError.unavailable
            }
            if let existing = current.0, isNewPairing, existing.keyed?.handle != keyed.handle {
                throw SPLKeychainError.encodingFailed
            }
            if isNewPairing {
                // A slot that doesn't say was approved before that was kept, and nothing ran for it yet.
                owesSteps = try self.owesNewPairingSteps(handle: keyed.handle, in: slot) ?? true
                if owesSteps { try self.dropPreviousPairingKeys() }
            }
            try self.keyedAdmissionLock.withLock {
                try self.lock.withLock {
                    guard self.state.pendingKeyedInvalidation == nil else {
                        throw SPLKeychainError.encodingFailed
                    }
                    self.state.setPairing(projected)
                    self.state.pairingGeneration &+= 1
                    self.state.accessMutationGeneration &+= 1
                    self.state.liveRelayDisabled = false
                    self.state.pairingIdentity = journalVersionMetadataIdentity(for: projected)
                    self.state.deviceOwnerID = Self.keyedOwnerID(for: keyed.handle)
                    self.state.failedDurableClear = nil
                    self.state.migrationGenerationPending = false
                    self.state.lastPairingWasKeyedRevoked = false
                }
            }
            return projected
        }
        // Fire hooks strictly outside keychainQueue.sync to prevent DispatchQueue.main.sync deadlock.
        if owesSteps, let handle = projected.keyed?.handle { self.runNewPairingHooks(handle: handle) }
        if isNewPairing {
            let replaceHooks = self.lock.withLock { self.onCredentialReplacementHooks }
            replaceHooks.forEach(self.runOnMain)
        }
        return projected
    }

    /// Runs the new-pairing steps that an app ending after the owner's approval left behind.
    /// Does nothing on any other launch: the slot says whether they are owed.
    func finishOwedNewPairing() throws {
        let owed: Data? = try self.keychainQueue.sync {
            let (current, settled) = self.lock.withLock {
                (self.state.pendingKeyedInvalidation == nil ? self.state.pairing?.keyed?.handle : nil,
                 self.state.settledPairingHandle)
            }
            guard let slot = self.keyedSlot, let handle = current, handle != settled else { return nil }
            guard try self.owesNewPairingSteps(handle: handle, in: slot) == true else {
                let unrecorded = self.lock.withLock { self.state.newPairingSteps?.recorded == false }
                if !unrecorded { self.lock.withLock { self.state.settledPairingHandle = handle } }
                return nil
            }
            try self.dropPreviousPairingKeys()
            return handle
        }
        guard let owed else { return }
        self.runNewPairingHooks(handle: owed)
        let replaceHooks = self.lock.withLock { self.onCredentialReplacementHooks }
        replaceHooks.forEach(self.runOnMain)
    }

    /// Runs inside `keychainQueue`. Steps this process has run are not owed again, also when the slot
    /// couldn't be told; this tells it now.
    private func owesNewPairingSteps(handle: Data, in slot: KeyedPairingSlot) throws -> Bool? {
        guard let ran = self.lock.withLock({ self.state.newPairingSteps }), ran.handle == handle else {
            return try slot.owesNewPairingSteps(handle: handle)
        }
        if !ran.recorded { self.recordNewPairingSteps(handle: handle, in: slot) }
        return false
    }

    private func dropPreviousPairingKeys() throws {
        if GlowFeature.enabled { try GlowOwner.rotate() }
        try self.deletePushKeyClosure()
    }

    /// Runs outside `keychainQueue`, like every hook.
    private func runNewPairingHooks(handle: Data) {
        self.lock.withLock { self.state.newPairingSteps = (handle, false) }
        let hooks = self.lock.withLock { self.onNewPairingHooks }
        hooks.forEach(self.runOnMain)
        guard let slot = self.keyedSlot else { return }
        self.keychainQueue.sync { self.recordNewPairingSteps(handle: handle, in: slot) }
    }

    private func recordNewPairingSteps(handle: Data, in slot: KeyedPairingSlot) {
        do {
            try slot.finishNewPairingSteps(handle: handle)
            self.lock.withLock { self.state.newPairingSteps = (handle, true) }
        } catch {
            storeLog.error("new pairing steps ran, and the slot couldn't be told")
        }
    }

    func refreshKeyedProjection(from snapshot: KeyedPairingSlot.Snapshot) {
        guard let slot = self.keyedSlot,
              let next = slot.storedPairingProjection(from: snapshot),
              let nextKeyed = next.keyed else { return }
        self.lock.withLock {
            guard let current = self.state.pairing,
                  let currentKeyed = current.keyed,
                  currentKeyed.handle == nextKeyed.handle,
                  current.fingerprint == next.fingerprint else { return }
            self.state.setPairing(next)
        }
    }

    private func isKeyedOwnerActiveLocked(ownerID: UUID, handle: Data) -> Bool {
        guard self.state.pendingKeyedInvalidation == nil,
              self.state.deviceOwnerID == ownerID,
              let currentKeyed = self.state.pairing?.keyed,
              currentKeyed.handle == handle,
              currentKeyed.phase.isConfirmedForSend else { return false }
        return self.keyedSlot?.isRevisionActive(currentKeyed.revision) == true
    }

    private func dispatchInvalidationHooksAsync() {
        let hooks = self.lock.withLock { self.onCredentialInvalidationHooks }
        guard !hooks.isEmpty else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { hooks.forEach { $0() } }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { hooks.forEach { $0() } }
            }
        }
    }

    private func recoverDeviceOwner(for pairing: StoredPairing) throws -> UUID {
        try self.migrationStore.withMigrationMutation {
            if let recovery = try self.migrationStore.recoverPairingReplacement(pairing) {
                if recovery.resetPairingState {
                    try self.confirmationStore.writeMarkerOnApplyPairing()
                    try self.deletePushKeyClosure()
                }
                try self.migrationStore.commitPairingReplacement(ownerID: recovery.ownerID)
                return recovery.ownerID
            }
            return try self.migrationStore.claimExistingPairing(pairing)
        }
    }

    func beginPairingFlow() throws -> DeviceMigrationPairingFlowLease {
        let current = self.snapshot()
        if let pairing = current.pairing {
            guard let ownerID = current.deviceOwnerID,
                  try self.migrationStore.owns(ownerID: ownerID, pairing: pairing) else {
                throw DeviceMigrationStoreError.ownershipUnavailable
            }
        }
        return try self.migrationStore.beginPairingFlowLease(
            ownerID: current.deviceOwnerID,
            credentialCID: current.pairing?.fingerprint
        )
    }

    private func performMutation(
        mayPublish: @escaping @Sendable () -> Bool,
        _ operation: @escaping @Sendable () throws -> Bool
    ) async throws -> Bool {
        let permit = PairingMutationPermit()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.keychainQueue.async {
                    guard permit.isValid, mayPublish() else {
                        continuation.resume(returning: false)
                        return
                    }
                    do {
                        continuation.resume(returning: try operation())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            permit.cancel()
        }
    }

    func snapshot() -> PairingCredentialSnapshot {
        self.lock.withLock {
            PairingCredentialSnapshot(
                pairing: self.state.pairing,
                pairingIdentity: self.state.pairingIdentity,
                deviceOwnerID: self.state.deviceOwnerID,
                pairingGeneration: self.state.pairingGeneration,
                accessMutationGeneration: self.state.accessMutationGeneration,
                isLiveRelayDisabled: self.state.liveRelayDisabled,
                failedDurableClear: self.state.failedDurableClear
            )
        }
    }

    var pairingGeneration: UInt64 {
        self.snapshot().pairingGeneration
    }

    var accessMutationGeneration: UInt64 {
        self.snapshot().accessMutationGeneration
    }

    var isLiveRelayDisabled: Bool {
        self.snapshot().isLiveRelayDisabled
    }

    var pairingIdentity: String? {
        self.snapshot().pairingIdentity
    }

    var failedDurableClear: FailedDurableClearClassification? {
        self.snapshot().failedDurableClear
    }

    private func resolvedIdentity(for pairing: StoredPairing) -> DevicePairingIdentity? {
        let cached: (matched: Bool, identity: DevicePairingIdentity?) = self.lock.withLock {
            guard let current = self.state.pairing,
                  current.instanceID == pairing.instanceID,
                  current.caChainPEM == pairing.caChainPEM
            else {
                return (false, nil)
            }
            return (true, self.state.devicePairingIdentity)
        }
        if cached.matched {
            return cached.identity
        }
        return try? DevicePairingIdentity.make(for: pairing)
    }

    var hasActiveOwner: Bool {
        let keyedCheck: Bool? = self.lock.withLock {
            guard let keyed = self.state.pairing?.keyed else { return nil }
            guard let ownerID = self.state.deviceOwnerID else { return false }
            return self.isKeyedOwnerActiveLocked(ownerID: ownerID, handle: keyed.handle)
        }
        if let keyedCheck { return keyedCheck }
        let (ownerID, pairing, identity): (UUID?, StoredPairing?, DevicePairingIdentity?) = self.lock.withLock {
            (self.state.deviceOwnerID, self.state.pairing, self.state.devicePairingIdentity)
        }
        guard let ownerID, let pairing, let identity else { return false }
        return (try? self.migrationStore.owns(
            ownerID: ownerID,
            identity: identity,
            credentialCID: pairing.fingerprint
        )) == true
    }

    func owns(ownerID: UUID, pairing: StoredPairing) -> Bool {
        if let keyed = pairing.keyed {
            return self.lock.withLock {
                self.isKeyedOwnerActiveLocked(ownerID: ownerID, handle: keyed.handle)
            }
        }
        guard let identity = self.resolvedIdentity(for: pairing) else { return false }
        return (try? self.migrationStore.owns(
            ownerID: ownerID,
            identity: identity,
            credentialCID: pairing.fingerprint
        )) == true
    }

    func withCurrentCredentialAdmission<T: Sendable>(
        ownerID: UUID,
        pairing: StoredPairing,
        operation: @Sendable () -> T?
    ) -> T? {
        if let keyed = pairing.keyed {
            return self.keyedAdmissionLock.withLock {
                let allowed = self.lock.withLock {
                    self.isKeyedOwnerActiveLocked(ownerID: ownerID, handle: keyed.handle)
                }
                guard allowed else { return nil }
                return operation()
            }
        }
        guard let identity = self.resolvedIdentity(for: pairing) else { return nil }
        return self.migrationStore.withCurrentCredentialAdmission(
            ownerID: ownerID,
            identity: identity,
            credentialCID: pairing.fingerprint,
            operation: operation
        )
    }

    private func ownsCurrentCredential(_ snapshot: PairingCredentialSnapshot, pairing: StoredPairing) -> Bool {
        guard let ownerID = snapshot.deviceOwnerID,
              snapshot.pairing?.fingerprint == pairing.fingerprint else { return false }
        return self.owns(ownerID: ownerID, pairing: pairing)
    }

    func recoverCommittedOwner(pairing: StoredPairing, ownerID: UUID) throws {
        var didAdvanceGeneration = false
        try self.keychainQueue.sync {
            let snapshot = self.snapshot()
            guard snapshot.deviceOwnerID == ownerID,
                  snapshot.pairing?.fingerprint == pairing.fingerprint else {
                throw DeviceMigrationStoreError.ownershipUnavailable
            }
            if try self.migrationStore.owns(ownerID: ownerID, pairing: pairing) {
                let shouldAdvance = self.lock.withLock { self.state.migrationGenerationPending }
                guard shouldAdvance else { return }
                self.lock.withLock {
                    self.state.pairingGeneration &+= 1
                    self.state.accessMutationGeneration &+= 1
                    self.state.liveRelayDisabled = false
                    self.state.migrationGenerationPending = false
                }
                didAdvanceGeneration = true
                return
            }
            let identity = try DevicePairingIdentity.make(for: pairing)
            let portable = try self.migrationStore.loadPortable(for: identity)
            guard let transaction = portable.transaction,
                  transaction.phase == .credentialCommitted,
                  transaction.currentCID == pairing.fingerprint,
                  transaction.pairingOwnerID == ownerID,
                  portable.baseline?.cid == pairing.fingerprint else {
                throw DeviceMigrationStoreError.ownershipUnavailable
            }
            try self.migrationStore.updateCredential(ownerID: ownerID, pairing: pairing)
            self.lock.withLock {
                self.state.setPairing(pairing)
                self.state.pairingGeneration &+= 1
                self.state.accessMutationGeneration &+= 1
                self.state.liveRelayDisabled = false
                self.state.migrationGenerationPending = false
            }
            didAdvanceGeneration = true
        }
        if didAdvanceGeneration {
            let hook = self.lock.withLock { self.onApplyPairingHook }
            self.runOnMain(hook)
        }
    }

    func load() throws -> StoredPairing? {
        self.snapshot().pairing
    }

    func applyPairing(
        _ pairing: StoredPairing,
        ifPairingFlowLease lease: DeviceMigrationPairingFlowLease? = nil,
        recordingOwnerAnswer: Bool = false,
        shouldCommit: @escaping @Sendable () -> Bool = { true }
    ) throws {
        var pairingCredentialChanged = false
        var pairingWasSaved = false
        guard !pairing.isKeyed else { throw SPLKeychainError.encodingFailed }
        do {
        try self.keychainQueue.sync {
            let commit = {
            let previous = self.lock.withLock { (self.state.pairing, self.state.deviceOwnerID) }
            if previous.0?.isKeyed == true {
                throw SPLKeychainError.encodingFailed
            }
            if let slot = self.keyedSlot, (try? slot.current().phase) != .vacant {
                throw SPLKeychainError.encodingFailed
            }
            if let lease {
                guard shouldCommit(),
                      try self.migrationStore.ownsPairingFlowLease(lease),
                      previous.1 == lease.ownerID,
                      previous.0?.fingerprint == lease.credentialCID else {
                    throw CancellationError()
                }
            }
            let previousPairing = previous.0
            let previousFingerprint = previousPairing?.fingerprint
            let newIdentity = try DevicePairingIdentity.make(for: pairing)
            let changedCredential = previousFingerprint != pairing.fingerprint
                || previousPairing.flatMap { try? DevicePairingIdentity.make(for: $0) } != newIdentity
            pairingCredentialChanged = changedCredential
            let includeFreshPairOffer = changedCredential
            let sameOwner = !changedCredential
                && previousPairing.map { (try? DevicePairingIdentity.make(for: $0)) == (try? DevicePairingIdentity.make(for: pairing)) } == true
            let ownerID: UUID
            if sameOwner, let currentOwnerID = previous.1 {
                ownerID = currentOwnerID
            } else {
                ownerID = try self.migrationStore.beginPairingReplacement(
                    from: previous.1,
                    pairing: pairing,
                    includeFreshPairOffer: includeFreshPairOffer,
                    pairingFlowLeaseID: lease?.id
                )
            }

            // why: one confirmation slot. An owner who answered yes is about to lose the prior's
            // record, so a failure before the save has to put it back.
            let priorWasConfirmed = recordingOwnerAnswer && self.confirmationStore.allowsSend(pairing: previousPairing)

            do {
                try self.confirmationStore.writeMarkerOnApplyPairing()
                if recordingOwnerAnswer {
                    try self.confirmationStore.writeRecord(for: pairing)
                }
                if GlowFeature.enabled { try GlowOwner.rotate() }
                try self.savePairingClosure(pairing)
                pairingWasSaved = true
                if changedCredential {
                    try self.migrationStore.finishFreshPairing(
                        pairing: pairing,
                        includeFreshPairOffer: includeFreshPairOffer
                    )
                }
                if changedCredential {
                    try self.deletePushKeyClosure()
                }
                try self.migrationStore.commitPairingReplacement(ownerID: ownerID)
            } catch {
                if !pairingWasSaved {
                    try? self.migrationStore.rollbackPairingReplacement(ownerID: ownerID)
                    if priorWasConfirmed, let previousPairing {
                        try? self.confirmationStore.writeRecord(for: previousPairing)
                    }
                } else {
                    let pairingOwnerID = (try? self.migrationStore.owns(ownerID: ownerID, pairing: pairing)) == true
                        ? ownerID
                        : nil
                    self.lock.withLock {
                        self.state.setPairing(pairing)
                        self.state.pairingGeneration &+= 1
                        self.state.accessMutationGeneration &+= 1
                        self.state.pairingIdentity = journalVersionMetadataIdentity(for: pairing)
                        self.state.deviceOwnerID = pairingOwnerID
                        self.state.failedDurableClear = nil
                        self.state.migrationGenerationPending = false
                    }
                }
                throw error
            }
            if self.confirmationStore.firstSettleReadFailed && !self.confirmationStore.hasSettledSuccessfully {
                self.confirmationStore.noteApplyPairingAfterFailedRead()
            }
            self.lock.withLock {
                self.state.setPairing(pairing)
                self.state.pairingGeneration &+= 1
                self.state.accessMutationGeneration &+= 1
                self.state.liveRelayDisabled = false
                self.state.pairingIdentity = journalVersionMetadataIdentity(for: pairing)
                self.state.deviceOwnerID = ownerID
                self.state.failedDurableClear = nil
                self.state.migrationGenerationPending = false
            }
            }
            if let lease {
                try self.migrationStore.withPairingFlowLease(lease, shouldCommit: shouldCommit) {
                    try commit()
                }
            } else {
                try commit()
            }
        }
        } catch {
            if lease != nil && pairingWasSaved {
                let hooks = self.lock.withLock { self.onNewPairingHooks }
                hooks.forEach(self.runOnMain)
            }
            if pairingCredentialChanged && pairingWasSaved {
                let hooks = self.lock.withLock { self.onCredentialReplacementHooks }
                hooks.forEach(self.runOnMain)
            }
            throw error
        }

        if lease != nil {
            let hooks = self.lock.withLock { self.onNewPairingHooks }
            hooks.forEach(self.runOnMain)
        }
        if pairingCredentialChanged {
            let hooks = self.lock.withLock { self.onCredentialReplacementHooks }
            hooks.forEach(self.runOnMain)
        }
        let hook = self.lock.withLock { self.onApplyPairingHook }
        self.runOnMain(hook)
    }

    /// Commits a credential already validated by the private migration control session.
    /// All migration metadata is staged before this call; the callback promotes it before
    /// the pairing generation becomes visible to ordinary connection consumers.
    func commitMigratedPairing(
        _ pairing: StoredPairing,
        finalizeMigration: () throws -> Void
    ) throws {
        try self.keychainQueue.sync {
            let current = self.lock.withLock { (self.state.pairing, self.state.deviceOwnerID) }
            guard current.0?.isKeyed != true,
                  let ownerID = current.1,
                  try self.migrationStore.owns(ownerID: ownerID) else {
                throw DeviceMigrationStoreError.ownershipUnavailable
            }
            var pairingSaved = false
            do {
                try self.migrationStore.prepareMigrationCredentialCommit(pairing: pairing, ownerID: ownerID)
                if current.0?.fingerprint != pairing.fingerprint {
                    try self.deletePushKeyClosure()
                }
                if GlowFeature.enabled { try GlowOwner.rotate() }
                try self.savePairingClosure(pairing)
                pairingSaved = true
                try finalizeMigration()
                guard try self.migrationStore.owns(ownerID: ownerID, pairing: pairing) else {
                    throw DeviceMigrationStoreError.ownershipUnavailable
                }
            } catch {
                if pairingSaved {
                    self.lock.withLock {
                        self.state.setPairing(pairing)
                        self.state.pairingIdentity = journalVersionMetadataIdentity(for: pairing)
                        self.state.deviceOwnerID = ownerID
                        self.state.migrationGenerationPending = true
                    }
                }
                throw error
            }
            self.lock.withLock {
                self.state.setPairing(pairing)
                self.state.pairingGeneration &+= 1
                self.state.accessMutationGeneration &+= 1
                self.state.liveRelayDisabled = false
                self.state.pairingIdentity = journalVersionMetadataIdentity(for: pairing)
                self.state.deviceOwnerID = ownerID
                self.state.failedDurableClear = nil
                self.state.migrationGenerationPending = false
            }
        }

        let hook = self.lock.withLock { self.onApplyPairingHook }
        if let hook {
            if Thread.isMainThread {
                MainActor.assumeIsolated { hook() }
            } else {
                DispatchQueue.main.sync { MainActor.assumeIsolated { hook() } }
            }
        }
    }

    @discardableResult
    func commitReadyAccess(
        relayOrigin: String,
        deviceToken: String,
        expiresAt: String?,
        pairingGen: UInt64,
        mutationGen: UInt64,
        mayPublish: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Bool {
        try await self.performMutation(mayPublish: mayPublish) {
            let snap = self.snapshot()
            guard snap.pairingGeneration == pairingGen,
                  snap.accessMutationGeneration == mutationGen,
                  let current = snap.pairing,
                  !current.isKeyed,
                  self.ownsCurrentCredential(snap, pairing: current),
                  Self.isUnexpired(expiresAt) else { return false }
            let updated = Self.replacingAccess(current, origin: relayOrigin,
                enrollment: .enrolled(deviceToken: deviceToken, expiresAt: expiresAt))
            do {
                try self.savePairingClosure(updated)
            } catch {
                storeLog.error("relay access persistence failed")
                return false
            }
            self.lock.withLock {
                self.state.setPairing(updated)
                self.state.accessMutationGeneration &+= 1
                self.state.liveRelayDisabled = !Self.isUnexpired(expiresAt)
                self.state.failedDurableClear = nil
            }
            return !self.isLiveRelayDisabled
        }
    }

    @discardableResult
    func disableRelayAccess(
        pairingGen: UInt64,
        mutationGen: UInt64,
        mayPublish: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Bool {
        try await self.performMutation(mayPublish: mayPublish) {
            let snap = self.snapshot()
            guard snap.pairingGeneration == pairingGen,
                  snap.accessMutationGeneration == mutationGen,
                  let current = snap.pairing,
                  !current.isKeyed,
                  self.ownsCurrentCredential(snap, pairing: current) else { return false }
            let updated = Self.replacingAccess(current, enrollment: .unavailable)
            let nextMutation = self.lock.withLock {
                self.state.liveRelayDisabled = true
                self.state.accessMutationGeneration &+= 1
                return self.state.accessMutationGeneration
            }
            do {
                try self.savePairingClosure(updated)
            } catch {
                self.lock.withLock {
                    self.state.failedDurableClear = .uncommittedClear(pairingGen: pairingGen, mutationGen: nextMutation)
                }
                throw error
            }
            self.lock.withLock {
                self.state.setPairing(updated)
                self.state.failedDurableClear = nil
            }
            return true
        }
    }

    @discardableResult
    func retryDurableClear(
        pairingGen: UInt64,
        mutationGen: UInt64,
        mayPublish: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Bool {
        try await self.performMutation(mayPublish: mayPublish) {
            let snap = self.snapshot()
            guard snap.pairingGeneration == pairingGen,
                  snap.accessMutationGeneration == mutationGen,
                  snap.failedDurableClear == .uncommittedClear(pairingGen: pairingGen, mutationGen: mutationGen),
                  let current = snap.pairing,
                  !current.isKeyed,
                  self.ownsCurrentCredential(snap, pairing: current) else { return false }
            let updated = Self.replacingAccess(current, enrollment: .unavailable)
            try self.savePairingClosure(updated)
            self.lock.withLock {
                self.state.setPairing(updated)
                self.state.failedDurableClear = nil
            }
            return true
        }
    }

    /// Saves the journal's current direct addresses on the current pairing. Not an access change:
    /// the relay enrollment and both generations stay as they are.
    @discardableResult
    func replaceLocalEndpoints(
        _ endpoints: [LocalEndpoint],
        pairingGen: UInt64,
        mayPublish: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Bool {
        try await self.performMutation(mayPublish: mayPublish) {
            let snap = self.snapshot()
            guard !endpoints.isEmpty,
                  snap.pairingGeneration == pairingGen,
                  let current = snap.pairing,
                  !current.isKeyed,
                  self.ownsCurrentCredential(snap, pairing: current) else { return false }
            let updated = Self.replacingEndpoints(current, with: endpoints)
            do {
                try self.savePairingClosure(updated)
            } catch {
                storeLog.error("journal address persistence failed")
                return false
            }
            self.lock.withLock {
                self.state.setPairing(updated)
            }
            return true
        }
    }

    @discardableResult
    func persistRefreshedPairing(
        _ updated: StoredPairing,
        pairingGen: UInt64,
        mutationGen: UInt64,
        mayPublish: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Bool {
        try await self.performMutation(mayPublish: mayPublish) {
            let snap = self.snapshot()
            guard snap.pairingGeneration == pairingGen,
                  snap.accessMutationGeneration == mutationGen,
                  !snap.isLiveRelayDisabled,
                  let current = snap.pairing,
                  !current.isKeyed,
                  current.instanceID == updated.instanceID,
                  current.clientCertPEM == updated.clientCertPEM,
                  current.clientKeyPEM == updated.clientKeyPEM,
                  current.caChainPEM == updated.caChainPEM,
                  self.ownsCurrentCredential(snap, pairing: current),
                  Self.isUnexpired(Self.expiry(of: updated.relayEnrollment)) else { return false }
            // why: `updated` was built before this mutation; keep any addresses saved since.
            let updated = Self.replacingEndpoints(updated, with: current.localEndpoints)
            do {
                try self.savePairingClosure(updated)
            } catch {
                return false
            }
            self.lock.withLock {
                self.state.setPairing(updated)
                self.state.accessMutationGeneration &+= 1
                self.state.liveRelayDisabled = !Self.isUnexpired(Self.expiry(of: updated.relayEnrollment))
                self.state.failedDurableClear = nil
            }
            return !self.isLiveRelayDisabled
        }
    }

    @discardableResult
    func revokeIfCurrentGeneration(
        pairingGen: UInt64,
        mutationGen: UInt64,
        mayPublish: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Bool {
        try await self.performMutation(mayPublish: mayPublish) {
            let snap = self.snapshot()
            guard snap.pairingGeneration == pairingGen,
                  snap.accessMutationGeneration == mutationGen,
                  let current = snap.pairing else { return false }
            if let keyed = current.keyed {
                guard let slot = self.keyedSlot else { return false }
                let expectedOwner = Self.keyedOwnerID(for: keyed.handle)
                let claimed = self.keyedAdmissionLock.withLock {
                    self.lock.withLock { () -> Bool in
                        guard self.state.pendingKeyedInvalidation == nil,
                              self.state.pairingGeneration == pairingGen,
                              self.state.accessMutationGeneration == mutationGen,
                              (self.state.deviceOwnerID == expectedOwner
                                  || (self.state.deviceOwnerID == nil && self.state.lastPairingWasKeyedRevoked)),
                              self.state.pairing?.keyed?.handle == keyed.handle else { return false }
                        self.state.deviceOwnerID = nil
                        self.state.lastPairingWasKeyedRevoked = true
                        self.state.pairingGeneration &+= 1
                        self.state.accessMutationGeneration &+= 1
                        return true
                    }
                }
                guard claimed else { return false }
                self.dispatchInvalidationHooksAsync()
                try slot.removeMatchingHandle(keyed.handle)
                try self.confirmationStore.clearRecord()
                try self.deletePushKeyClosure()
                self.publishClearedPairing()
                return true
            }
            guard self.ownsCurrentCredential(snap, pairing: current),
                  let ownerID = snap.deviceOwnerID else { return false }
            let lease = try self.migrationStore.beginInvalidation(ownerID: ownerID)
            self.lock.withLock {
                self.state.deviceOwnerID = nil
                self.state.pairingGeneration &+= 1
                self.state.accessMutationGeneration &+= 1
            }
            let hooks = self.lock.withLock { self.onCredentialInvalidationHooks }
            hooks.forEach(self.runOnMain)
            try self.deletePairingClosure()
            try self.clearOwnedState(lease)
            self.publishClearedPairing()
            return true
        }
    }

    func clearPairing() throws {
        let snapshot = self.snapshot()
        let durablePairing = try self.keychainQueue.sync { try self.loadPairingClosure() }
        let invalidation = try self.migrationStore.resumeInvalidation()
        let ownership = try self.migrationStore.ownershipRecord()
        let hasPendingKeyed = self.lock.withLock { self.state.pendingKeyedInvalidation != nil }
        if !hasPendingKeyed, snapshot.pairing == nil, durablePairing == nil, invalidation == nil,
           ownership.active == nil, ownership.pendingReplacement == nil {
            self.clearKeyedRevokedFlag()
            try self.keychainQueue.sync { try self.deletePairingClosure() }
            return
        }
        let lease = try self.beginPairingInvalidation()
        guard try self.clearPairing(invalidation: lease) else { throw DeviceMigrationStoreError.ownershipUnavailable }
    }

    func beginPairingInvalidation(
        expectedOwnerID: UUID? = nil,
        expectedPairingGeneration: UInt64? = nil
    ) throws -> DeviceMigrationInvalidationLease {
        let lease = try self.keychainQueue.sync {
            let snapshot = self.snapshot()
            if let expectedPairingGeneration {
                guard snapshot.pairingGeneration == expectedPairingGeneration else {
                    throw DeviceMigrationStoreError.ownershipUnavailable
                }
            }
            if try self.loadPairingClosure() == nil {
                let existingPending = self.lock.withLock { self.state.pendingKeyedInvalidation }
                if let existingPending {
                    guard expectedOwnerID == nil, expectedPairingGeneration == nil else {
                        throw DeviceMigrationStoreError.ownershipUnavailable
                    }
                    return existingPending.lease
                }
                if let pairing = snapshot.pairing, let keyed = pairing.keyed {
                    let ownerID = snapshot.deviceOwnerID ?? Self.keyedOwnerID(for: keyed.handle)
                    if let expectedOwnerID {
                        guard snapshot.deviceOwnerID == expectedOwnerID else {
                            throw DeviceMigrationStoreError.ownershipUnavailable
                        }
                    }
                    let identity = try DevicePairingIdentity.make(for: pairing)
                    let owner = DeviceMigrationCredentialOwner(id: ownerID, identity: identity, credentialCID: pairing.fingerprint)
                    let keyedLease = DeviceMigrationInvalidationLease(id: UUID(), owner: owner)
                    guard let slot = self.keyedSlot else { throw KeyedStorageError.unavailable }
                    try self.keyedAdmissionLock.withLock {
                        try slot.beginOwnerRemoval(handle: keyed.handle)
                        self.lock.withLock {
                            self.state.pendingKeyedInvalidation = (keyedLease, keyed.handle)
                            self.state.deviceOwnerID = nil
                            self.state.pairingGeneration &+= 1
                            self.state.accessMutationGeneration &+= 1
                        }
                    }
                    return keyedLease
                }
            }
            if let expectedOwnerID {
                guard snapshot.deviceOwnerID == expectedOwnerID,
                      let durablePairing = try self.loadPairingClosure(),
                      try self.migrationStore.owns(ownerID: expectedOwnerID, pairing: durablePairing) else {
                    throw DeviceMigrationStoreError.ownershipUnavailable
                }
            }
            if let lease = try self.migrationStore.resumeInvalidation() {
                guard expectedOwnerID == nil, expectedPairingGeneration == nil else {
                    throw DeviceMigrationStoreError.ownershipUnavailable
                }
                return lease
            }
            let durablePairing = try self.loadPairingClosure()
            let ownership = try self.migrationStore.ownershipRecord()
            let ownerID: UUID?
            if let expectedOwnerID {
                ownerID = expectedOwnerID
            } else if let snapshotOwnerID = snapshot.deviceOwnerID {
                ownerID = snapshotOwnerID
            } else if let activeOwner = ownership.active {
                if let durablePairing {
                    ownerID = (try? self.migrationStore.owns(ownerID: activeOwner.id, pairing: durablePairing)) == true
                        ? activeOwner.id
                        : nil
                } else {
                    ownerID = activeOwner.id
                }
            } else {
                ownerID = nil
            }
            guard let ownerID else {
                throw DeviceMigrationStoreError.ownershipUnavailable
            }
            let lease = try self.migrationStore.beginInvalidation(ownerID: ownerID)
            self.lock.withLock {
                self.state.deviceOwnerID = nil
                self.state.pairingGeneration &+= 1
                self.state.accessMutationGeneration &+= 1
            }
            return lease
        }
        let hooks = self.lock.withLock { self.onCredentialInvalidationHooks }
        hooks.forEach(self.runOnMain)
        return lease
    }

    @discardableResult
    func clearPairing(invalidation lease: DeviceMigrationInvalidationLease) throws -> Bool {
        try self.keychainQueue.sync {
            let pending = self.lock.withLock { self.state.pendingKeyedInvalidation }
            if let pending, pending.lease.id == lease.id {
                guard let slot = self.keyedSlot else {
                    throw KeyedStorageError.unavailable
                }
                try slot.finishOwnerRemoval(handle: pending.handle) {
                    try self.confirmationStore.clearRecord()
                    try self.deletePushKeyClosure()
                }
                self.lock.withLock {
                    self.state.pendingKeyedInvalidation = nil
                    self.state.lastPairingWasKeyedRevoked = false
                }
                self.publishClearedPairing()
                return true
            }
            guard try self.migrationStore.ownsInvalidation(lease) else { return false }
            if let pairing = try self.loadPairingClosure() {
                guard try self.durablePairingMatches(lease.owner, pairing: pairing) else { return false }
                try self.deletePairingClosure()
            }
            try self.clearOwnedState(lease)
            self.publishClearedPairing()
            return true
        }
    }

    private func durablePairingMatches(
        _ owner: DeviceMigrationCredentialOwner,
        pairing: StoredPairing
    ) throws -> Bool {
        guard try DevicePairingIdentity.make(for: pairing) == owner.identity else { return false }
        if pairing.fingerprint == owner.credentialCID { return true }

        let portable = try self.migrationStore.loadPortable(for: owner.identity)
        guard let transaction = portable.transaction,
              transaction.pairingOwnerID == owner.id,
              transaction.previousCID == owner.credentialCID,
              transaction.currentCID == pairing.fingerprint,
              transaction.phase == .credentialPrepared || transaction.phase == .credentialCommitted,
              let baseline = portable.baseline,
              baseline.identity == owner.identity,
              baseline.cid == owner.credentialCID,
              let staged = portable.stagedBaseline,
              staged.identity == owner.identity,
              staged.cid == pairing.fingerprint,
              let marker = try self.migrationStore.loadMarker() else { return false }

        let markerMatches: Bool
        switch marker.adoption {
        case .migrating(let identity), .adopted(let identity):
            markerMatches = identity == owner.identity
        case .pending, .none:
            markerMatches = false
        }
        guard markerMatches,
              baseline.deviceMarkerFingerprint == marker.fingerprint,
              staged.deviceMarkerFingerprint == marker.fingerprint else { return false }

        let pending = try self.migrationStore.loadPendingRekey(ownerID: owner.id)
        switch transaction.phase {
        case .credentialPrepared:
            guard let pending,
                  pending.pairingOwnerID == owner.id,
                  pending.previousCID == owner.credentialCID,
                  transaction.rekeyOperationID == nil || transaction.rekeyOperationID == pending.operationID else {
                return false
            }
        case .credentialCommitted:
            guard let operationID = transaction.rekeyOperationID else { return false }
            if let pending {
                guard pending.pairingOwnerID == owner.id,
                      pending.operationID == operationID,
                      pending.previousCID == owner.credentialCID else { return false }
            } else {
                guard let receipt = try self.migrationStore.loadReceipt(ownerID: owner.id),
                      receipt.operationID == operationID,
                      receipt.pairingOwnerID == owner.id,
                      receipt.previousCID == owner.credentialCID,
                      receipt.currentCID == pairing.fingerprint else { return false }
            }
        case .rekeyPending:
            return false
        }
        return true
    }

    private func clearOwnedState(_ lease: DeviceMigrationInvalidationLease) throws {
        try self.confirmationStore.clearRecord()
        try self.deletePushKeyClosure()
        try self.migrationStore.finishInvalidation(lease)
    }

    private func publishClearedPairing() {
        self.lock.withLock {
            self.state.setPairing(nil)
            self.state.pairingGeneration &+= 1
            self.state.accessMutationGeneration &+= 1
            self.state.liveRelayDisabled = false
            self.state.pairingIdentity = nil
            self.state.deviceOwnerID = nil
            self.state.failedDurableClear = nil
            self.state.migrationGenerationPending = false
        }
    }

    private static func replacingAccess(
        _ pairing: StoredPairing,
        origin: String? = nil,
        enrollment: RelayEnrollment
    ) -> StoredPairing {
        StoredPairing(
            instanceID: pairing.instanceID,
            homeLabel: pairing.homeLabel,
            relayEndpoint: origin ?? pairing.relayEndpoint,
            fingerprint: pairing.fingerprint,
            clientCertPEM: pairing.clientCertPEM,
            clientKeyPEM: pairing.clientKeyPEM,
            caChainPEM: pairing.caChainPEM,
            relayEnrollment: enrollment,
            localEndpoints: pairing.localEndpoints,
            pairedAt: pairing.pairedAt
        )
    }

    private static func replacingEndpoints(_ pairing: StoredPairing, with endpoints: [LocalEndpoint]) -> StoredPairing {
        StoredPairing(
            instanceID: pairing.instanceID,
            homeLabel: pairing.homeLabel,
            relayEndpoint: pairing.relayEndpoint,
            fingerprint: pairing.fingerprint,
            clientCertPEM: pairing.clientCertPEM,
            clientKeyPEM: pairing.clientKeyPEM,
            caChainPEM: pairing.caChainPEM,
            relayEnrollment: pairing.relayEnrollment,
            localEndpoints: endpoints,
            pairedAt: pairing.pairedAt
        )
    }

    private static func expiry(of enrollment: RelayEnrollment) -> String? {
        if case .enrolled(_, let expiresAt) = enrollment { return expiresAt }
        return nil
    }

    private static func isUnexpired(_ expiresAt: String?) -> Bool {
        guard let expiresAt else { return true }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: expiresAt) ?? ISO8601DateFormatter().date(from: expiresAt)
        return date.map { $0 > Date() } ?? false
    }
}

nonisolated final class PairingMutationPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let deadline: ContinuousClock.Instant?
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        deadline: ContinuousClock.Instant? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.deadline = deadline
        self.now = now
    }

    var isValid: Bool {
        self.lock.withLock { !self.cancelled && (self.deadline.map { self.now() < $0 } ?? true) }
    }

    func cancel() {
        self.lock.withLock { self.cancelled = true }
    }
}
