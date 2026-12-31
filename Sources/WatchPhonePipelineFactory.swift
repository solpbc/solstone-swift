// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

@MainActor
struct WatchPhonePipeline {
    let watchUploaderHolder: WatchUploaderHolder
    let watchSegmentDrain: WatchSegmentDrain?
    let watchRelayReceiver: WatchRelayReceiver?
    let watchGlowInbox: WatchGlowInbox?
    let watchGlowComposer: WatchGlowSegmentComposer?
    let watchSegmentLedger: WatchSegmentLedger
    let phoneSessionHistoryStore: WatchPhoneSessionHistoryStore
    let watchLink: WatchLink
}

@MainActor
func makeWatchPhonePipeline(
    transferEngine: TransferEngine,
    transferStatusMirror: TransferStatusMirror,
    transferEnqueuer: ObserverAudioTransferEnqueuer,
    watchConnectivitySession: any WatchConnectivitySession,
    watchSourceFacts: WatchSourceFacts,
    diagnosticLog: DiagnosticLog? = nil,
    ledgerFileURL: URL? = nil,
    ledgerClock: @escaping @MainActor @Sendable () -> Date = Date.init,
    drainStagingRootURL: URL? = nil,
    receiverStagingRootURL: URL? = nil,
    watchGlowInboxRootURL: URL? = nil,
    watchGlowAgeGate: AgeSignalGate = .live
) -> WatchPhonePipeline {
    let ledger = WatchSegmentLedger(fileURL: ledgerFileURL, clock: ledgerClock)
    let phoneSessionHistoryStore = WatchPhoneSessionHistoryStore()
    let holder = WatchUploaderHolder(transferEngine: transferEngine, mirror: transferStatusMirror)

    let drain: WatchSegmentDrain?
    do {
        drain = try WatchSegmentDrain(
            stagingRootURL: drainStagingRootURL,
            ledger: ledger,
            transferEnqueuer: transferEnqueuer,
            transferEngine: transferEngine
        )
    } catch {
        Logger(subsystem: "app.solstone.swift", category: "watch-drain")
            .error("watch segment drain unavailable: \(String(describing: error), privacy: .public)")
        drain = nil
    }

    holder.removeStaging = { [weak drain, weak ledger] id in
        ledger?.recordDropped(id: id)
        drain?.removeStaged(id)
    }

    Task { [transferEngine, weak drain, weak ledger] in
        await transferEngine.registerDeliveredHook(sourceKey: ObserverAudioTransferSource.watch) { [weak drain, weak ledger] manifest, _ in
            if manifest.observerIngest?.platform == "garmin" {
                return
            }
            guard let id = manifest.observerIngest?.sessionID else {
                throw ObserverAudioTransferError.missingSessionID
            }
            await MainActor.run {
                ledger?.recordHanded(id: id)
                drain?.removeStaged(id)
            }
        }
    }

    let receiver: WatchRelayReceiver?
    do {
        receiver = try WatchRelayReceiver(
            session: watchConnectivitySession,
            ledger: ledger,
            stagingRootURL: receiverStagingRootURL,
            facts: watchSourceFacts
        )
    } catch {
        Logger(subsystem: "app.solstone.swift", category: "watch-relay")
            .error("watch relay receiver unavailable: \(String(describing: error), privacy: .public)")
        receiver = nil
    }

    receiver?.onSegmentStaged = { [weak drain] _ in
        Task { @MainActor in
            await drain?.drain()
        }
    }

    let glowInbox: WatchGlowInbox?
    let glowComposer: WatchGlowSegmentComposer?
    holder.pendingGlowPieces = nil
    do {
        let inbox = try WatchGlowInbox(
            session: watchConnectivitySession,
            rootURL: watchGlowInboxRootURL,
            ageGate: watchGlowAgeGate
        )
        let composer = WatchGlowSegmentComposer(
            rootURL: inbox.rootURL,
            transferEngine: transferEngine,
            reportPending: { [weak holder] in holder?.pendingGlowPieces = $0 }
        )
        inbox.onItemReceived = { [weak holder] sessionID in
            // Withhold success until the composer checks this arrival, even if it is only a seal.
            if holder?.pendingGlowPieces == false { holder?.pendingGlowPieces = nil }
            Task {
                await composer.compose(sessionID: sessionID)
            }
        }
        glowInbox = inbox
        glowComposer = composer
    } catch {
        Logger(subsystem: "app.solstone.swift", category: "watch-glow-inbox")
            .error("watch glow inbox unavailable: \(String(describing: error), privacy: .public)")
        glowInbox = nil
        glowComposer = nil
    }

    // Chain Watch Glow file routing strictly BEFORE `link.activate()` so buffered
    // launch-time Watch Glow files never enter `WatchRelayReceiver`.
    let previousOnReceiveFile = watchConnectivitySession.onReceiveFile
    watchConnectivitySession.onReceiveFile = { url, metadata in
        let kind = metadata[WatchGlowRelayKind.metadataKey] as? String
        if WatchGlowRelayKind.isWatchToPhoneGlowKind(kind) {
            if let glowInbox {
                Task { @MainActor in
                    await glowInbox.receiveFile(url, metadata: metadata)
                }
            } else {
                try? FileManager.default.removeItem(at: url)
            }
            return
        }
        if kind != nil {
            try? FileManager.default.removeItem(at: url)
            return
        }
        previousOnReceiveFile?(url, metadata)
    }

    let link = WatchLink(
        session: watchConnectivitySession,
        receiver: receiver,
        facts: watchSourceFacts,
        phoneSessionHistoryStore: phoneSessionHistoryStore,
        diagnosticLog: diagnosticLog
    )
    link.activate()

    return WatchPhonePipeline(
        watchUploaderHolder: holder,
        watchSegmentDrain: drain,
        watchRelayReceiver: receiver,
        watchGlowInbox: glowInbox,
        watchGlowComposer: glowComposer,
        watchSegmentLedger: ledger,
        phoneSessionHistoryStore: phoneSessionHistoryStore,
        watchLink: link
    )
}
