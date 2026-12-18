// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneSPL
import os

private nonisolated let runtimeLog = Logger(subsystem: "app.solstone.swift", category: "spl-runtime")

nonisolated enum SPLRuntime {
    static let clientInfo = SPLClientInfo(userAgent: "solstone-ios/\(AppVersion.shortVersion)", platform: .ios)

    static let keychainPolicy = KeychainPolicy(
        service: "app.solstone.observer.spl",
        account: "spl-pairing-bundle",
        accessGroup: nil,
        // Preserve the vendored four-key base query by not opting into the
        // Data Protection keychain key.
        useDataProtectionKeychain: false,
        // The SPL pairing bundle is intentionally backup-migratable
        // (AfterFirstUnlock rather than a device-only keychain class) so
        // restoring to a new device preserves pairing.
        accessibility: .afterFirstUnlock
    )

    static let keychainStore = SPLKeychainStore(policy: keychainPolicy)

    // why: built from the pairing's own policy, so any launch that can read the pairing,
    // a background one included, can read the credential's refusal count and stop.
    static let refusalStore = keychainStore.refusalStore

    static let confirmationStore = JournalSendConfirmationStore.production()

    static let deviceMigrationStore = DeviceMigrationStore()

#if SOLSTONE_SPL2
    static let keyedSlot: KeyedPairingSlot? = {
        do {
            return KeyedPairingSlot(items: try PrivateKeyedItems())
        } catch {
            runtimeLog.error("failed to initialize SPL/2 private keyed items: \(String(describing: error), privacy: .public)")
            return nil
        }
    }()

    static let pairingStore = PairingCredentialStore(
        store: keychainStore,
        confirmationStore: confirmationStore,
        migrationStore: deviceMigrationStore,
        keyedSlot: keyedSlot
    )
#else
    static let pairingStore = PairingCredentialStore(
        store: keychainStore,
        confirmationStore: confirmationStore,
        migrationStore: deviceMigrationStore
    )
#endif
}
