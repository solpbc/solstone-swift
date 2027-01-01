// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

@MainActor
final class WatchLedgerRefusalReconciler {
    private weak var ledger: WatchSegmentLedger?
    private let transferEngine: TransferEngine
    private var inFlightTask: Task<Void, Never>?
    private var needsAnotherPass = false

    init(ledger: WatchSegmentLedger, transferEngine: TransferEngine) {
        self.ledger = ledger
        self.transferEngine = transferEngine
    }

    /// Triggers a coalesced reconciliation pass on the main actor so rapid hook bursts
    /// always end by applying `TransferEngine`'s latest watch snapshots.
    func scheduleReconcile() {
        if self.inFlightTask != nil {
            self.needsAnotherPass = true
            return
        }
        self.inFlightTask = Task<Void, Never> { @MainActor [weak self] in
            await self?.runLoop()
        }
    }

    /// Runs (or joins) reconciliation and waits until the latest `TransferEngine` watch
    /// snapshots have been applied to the ledger.
    func reconcileNow() async {
        if let existing = self.inFlightTask {
            self.needsAnotherPass = true
            await existing.value
            return
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            await self?.runLoop()
        }
        self.inFlightTask = task
        await task.value
    }

    private func runLoop() async {
        defer { self.inFlightTask = nil }
        repeat {
            self.needsAnotherPass = false
            guard let ledger = self.ledger else { return }
            guard await self.transferEngine.isInitializedForLaunch else { return }
            let snapshots = await self.transferEngine.itemSnapshots(sourceKey: ObserverAudioTransferSource.watch)
            WatchSegmentDrain.reconcileLedgerRefusals(ledger: ledger, from: snapshots)
        } while self.needsAnotherPass
    }
}

@MainActor
struct WatchPhonePipeline {
    let watchUploaderHolder: WatchUploaderHolder
    let watchSegmentDrain: WatchSegmentDrain?
    let watchRelayReceiver: WatchRelayReceiver?
    let watchGlowInbox: WatchGlowInbox?
    let watchGlowComposer: WatchGlowSegmentComposer?
    let watchSegmentLedger: WatchSegmentLedger
    let watchRefusalReconciler: WatchLedgerRefusalReconciler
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

    let refusalReconciler = WatchLedgerRefusalReconciler(ledger: ledger, transferEngine: transferEngine)

    Task { [transferEngine, weak drain, weak ledger, refusalReconciler] in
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
        await transferEngine.registerAttentionHook(sourceKey: ObserverAudioTransferSource.watch) { [refusalReconciler] manifest in
            if manifest.observerIngest?.platform == "garmin" {
                return
            }
            guard manifest.observerIngest?.sessionID != nil else {
                return
            }
            await MainActor.run {
                refusalReconciler.scheduleReconcile()
            }
        }
        await transferEngine.registerRequeuedHook(sourceKey: ObserverAudioTransferSource.watch) { [refusalReconciler] manifest in
            if manifest.observerIngest?.platform == "garmin" {
                return
            }
            guard manifest.observerIngest?.sessionID != nil else {
                return
            }
            await MainActor.run {
                refusalReconciler.scheduleReconcile()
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
        watchRefusalReconciler: refusalReconciler,
        phoneSessionHistoryStore: phoneSessionHistoryStore,
        watchLink: link
    )
}
