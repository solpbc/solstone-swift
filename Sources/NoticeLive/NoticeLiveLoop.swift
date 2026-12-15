// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneMobile
import os

nonisolated private let noticeLoopLog = Logger(subsystem: "app.solstone.swift", category: "notice-live")

nonisolated private enum DetailFetchResult: Sendable {
    case ready(NoticeEngine.NoticeDetail)
    case missing
    case hold
    case stale
}

nonisolated private enum LoopStepOutcome: Sendable {
    case applied
    case retry
    case resnapshot
    case stop
    case immediate
}

actor NoticeLiveLoop {
    static let probeMaxBytes = 65_536
    static let payloadMaxBytes = 524_288
    static let maxSnapshotDetailChecks = 16

    let holdTimeout: Duration
    let probeTimeout: Duration
    let backoffMinMs: UInt64
    let backoffMaxMs: UInt64
    let backoffJitterPct: UInt8

    private let transport: any NoticeLiveTransport
    private let poster: any NoticeLivePosting
    private let store: any NoticeLiveStoring
    private let clock: any NoticeLiveClock
    private let mint: @Sendable () -> String
    private let suppress: @Sendable (String) async -> Bool
    private let isConcurrentlySettled: @Sendable (String) -> Bool
    private var onScope: (@Sendable (String, String) -> Void)?
    private var onBookSync: (@Sendable (NoticeEngine.NoticeBook, Bool) -> Void)?

    private var book: NoticeEngine.NoticeBook
    private var consent: NoticeLiveConsent
    private var foregroundActive = false
    private var pairingScope = ""
    private var port: Int?
    private var ready = false
    private var needsSnapshot = true
    private var unsupported = false
    private var epoch: UInt64 = 0
    private var task: Task<Void, Never>?
    private var loadedToken: UInt64?
    private var pendingUnpairClear = false
    private var consecutiveErrors: UInt32 = 0
    private var backoffSeedCounter: UInt64 = 1

    init(
        transport: any NoticeLiveTransport,
        poster: any NoticeLivePosting,
        store: any NoticeLiveStoring,
        clock: any NoticeLiveClock,
        consent: NoticeLiveConsent,
        foregroundActive: Bool = false,
        mint: @escaping @Sendable () -> String = { NoticeLiveID.localIdentifier() },
        suppress: @escaping @Sendable (String) async -> Bool = { _ in false },
        isConcurrentlySettled: @escaping @Sendable (String) -> Bool = { _ in false },
        onScope: (@Sendable (String, String) -> Void)? = nil,
        onBookSync: (@Sendable (NoticeEngine.NoticeBook, Bool) -> Void)? = nil,
        holdTimeout: Duration = .seconds(30),
        probeTimeout: Duration = .seconds(10),
        backoffMinMs: UInt64 = 1_000,
        backoffMaxMs: UInt64 = 60_000,
        backoffJitterPct: UInt8 = 20
    ) {
        self.transport = transport
        self.poster = poster
        self.store = store
        self.clock = clock
        self.consent = consent
        self.foregroundActive = foregroundActive
        self.mint = mint
        self.suppress = suppress
        self.isConcurrentlySettled = isConcurrentlySettled
        self.onScope = onScope
        self.onBookSync = onBookSync
        self.holdTimeout = holdTimeout
        self.probeTimeout = probeTimeout
        self.backoffMinMs = backoffMinMs
        self.backoffMaxMs = backoffMaxMs
        self.backoffJitterPct = backoffJitterPct
        if case .readable(let loaded) = store.load() {
            self.book = loaded
            self.loadedToken = store.token()
        } else {
            self.book = .empty()
            self.loadedToken = nil
        }
        self.onBookSync?(self.book, self.loadedToken != nil)
    }

    func storeBecameReadable(targetScope: String = "") async {
        if !targetScope.isEmpty {
            self.pairingScope = targetScope
            self.pendingUnpairClear = false
        }
        await self.refreshFromStore(targetScope: targetScope)
        if !targetScope.isEmpty, self.loadedToken != nil, self.book.pairingScope != targetScope {
            let resetOK = await self.applyPairingReset(to: targetScope, clearOSBanners: !self.book.pairingScope.isEmpty)
            if !resetOK {
                self.onBookSync?(self.book, true)
                self.loadedToken = nil
            }
            self.needsSnapshot = true
            self.unsupported = false
        }
        self.publishScope()
    }

    func noteState(
        port: Int?,
        pairingScope: String,
        consent: NoticeLiveConsent,
        foregroundActive: Bool
    ) async {
        let previousConsent = self.consent
        let previousForeground = self.foregroundActive
        let previousPairingScope = self.pairingScope
        self.consent = consent
        self.foregroundActive = foregroundActive
        if !pairingScope.isEmpty {
            self.pairingScope = pairingScope
            self.pendingUnpairClear = false
        }
        await self.refreshFromStore(targetScope: pairingScope)

        if !pairingScope.isEmpty, self.book.pairingScope != pairingScope {
            _ = await self.applyPairingReset(to: pairingScope, clearOSBanners: !self.book.pairingScope.isEmpty)
            self.needsSnapshot = true
            self.unsupported = false
        }

        if consent.clearsOutstanding {
            await self.stopPolling()
            await self.clearForConsentWithdrawal()
            return
        }

        guard foregroundActive, consent.allowsPolling, let port, !pairingScope.isEmpty else {
            await self.stopPolling()
            return
        }

        if self.unsupported,
           self.port == port,
           previousPairingScope == pairingScope,
           previousForeground
        {
            return
        }

        let sameTarget = self.task != nil
            && self.port == port
            && previousPairingScope == pairingScope
            && previousForeground
            && previousConsent == consent
            && !self.unsupported
        if sameTarget { return }

        self.port = port
        self.needsSnapshot = true
        self.unsupported = false
        self.consecutiveErrors = 0
        self.epoch &+= 1
        self.transport.cancelWaiters()
        self.task?.cancel()
        let epoch = self.epoch
        self.task = Task { await self.run(epoch: epoch, pairingScope: pairingScope) }
    }

    func forgetJournal() async {
        await self.stopPolling()
        self.consent.ownerEnabled = false
        self.pairingScope = ""
        self.ready = false
        self.unsupported = false
        self.consecutiveErrors = 0
        self.pendingUnpairClear = true
        await self.applyPendingUnpairClearIfPossible()
        let osItems = await self.poster.snapshot()
        let osClearIDs = Set(osItems.filter(\.isRemovableNoticeBanner).map(\.identifier))
        if !osClearIDs.isEmpty { await self.poster.remove(osClearIDs) }
    }

    func stopPolling() async {
        self.needsSnapshot = true
        self.epoch &+= 1
        self.port = nil
        self.transport.cancelWaiters()
        self.task?.cancel()
        self.task = nil
    }

    func commitSealedPresentation(
        id: String,
        osIdentifier: String,
        targetScope: String,
        lens: NoticeEngine.Lens,
        shouldMarkPosted: Bool
    ) async {
        guard !targetScope.isEmpty else { return }
        await self.refreshFromStore(targetScope: targetScope)
        guard !self.consent.clearsOutstanding,
              self.pairingScope.isEmpty || self.pairingScope == targetScope
        else { return }
        if self.book.pairingScope.isEmpty {
            guard await self.applyPairingReset(to: targetScope, clearOSBanners: false),
                  self.book.pairingScope == targetScope
            else { return }
        } else if self.book.pairingScope != targetScope {
            return
        }
        var clearIDs: Set<String> = []
        var allowMarkPosted = false
        if let step = self.runBookStep(.applySealed(id: id, lens: lens)),
           case .item(let effect, let clearOSID, let shouldPost) = step.effect
        {
            if let clearOSID, clearOSID != osIdentifier {
                clearIDs.insert(clearOSID)
            }
            _ = self.commit(step)
            allowMarkPosted = shouldPost || effect == .sealed
            let alreadyAdopted = self.book.entries[id]?.outstanding == true
                && self.book.entries[id]?.osID == osIdentifier
            if shouldMarkPosted && !allowMarkPosted && !alreadyAdopted {
                clearIDs.insert(osIdentifier)
            }
        }
        if shouldMarkPosted, allowMarkPosted,
           let marked = self.runBookStep(.markPosted(id: id, osID: osIdentifier, revision: nil))
        {
            _ = self.commit(marked)
        }
        if !clearIDs.isEmpty { await self.poster.remove(clearIDs) }
    }

    func currentBook() -> NoticeEngine.NoticeBook { self.book }
    func feedRevision() -> UInt64 { self.book.feedRevision }
    func isUnsupported() -> Bool { self.unsupported }
    func isPolling() -> Bool { self.task != nil }

    // MARK: - Main Loop

    private func run(epoch: UInt64, pairingScope: String) async {
        defer { if self.epoch == epoch { self.task = nil } }
        while self.epoch == epoch, !Task.isCancelled {
            if self.needsSnapshot {
                switch await self.probeJournal(epoch: epoch) {
                case .stop: return
                case .retry: await self.sleepBackoff(epoch: epoch); continue
                case .applied, .immediate, .resnapshot: break
                }
                switch await self.catchUp(epoch: epoch, pairingScope: pairingScope) {
                case .stop: return
                case .retry: await self.sleepBackoff(epoch: epoch); continue
                case .resnapshot: continue
                case .applied, .immediate: self.consecutiveErrors = 0
                }
            }
            switch await self.pull(epoch: epoch, pairingScope: pairingScope) {
            case .stop: return
            case .retry: await self.sleepBackoff(epoch: epoch)
            case .resnapshot: self.needsSnapshot = true
            case .applied, .immediate: self.consecutiveErrors = 0
            }
        }
    }

    private func probeJournal(epoch: UInt64) async -> LoopStepOutcome {
        guard let listResponse = try? await self.transport.get(
            path: "/api/notifications?limit=1", timeout: self.probeTimeout, maxBytes: Self.probeMaxBytes
        ) else { return self.epoch == epoch ? .retry : .stop }
        guard self.epoch == epoch else { return .stop }

        let listMeta: NoticeEngine.ListMeta
        switch NoticeEngine.classifyListProbe(
            status: listResponse.status, body: listResponse.body, bodyTruncated: listResponse.bodyTruncated
        ) {
        case .older: self.unsupported = true; return .stop
        case .locked, .denied, .retry: return .retry
        case .needsReady(let meta): listMeta = meta
        }

        guard let readyResponse = try? await self.transport.get(
            path: "/app/notifications/ready.json", timeout: self.probeTimeout, maxBytes: Self.probeMaxBytes
        ) else { return self.epoch == epoch ? .retry : .stop }
        guard self.epoch == epoch else { return .stop }
        switch NoticeEngine.classifyReadyProbe(
            listMeta: listMeta, status: readyResponse.status,
            body: readyResponse.body, bodyTruncated: readyResponse.bodyTruncated
        ) {
        case .ready:
            self.ready = true
            return .applied
        case .apiOnly:
            self.ready = false
            return .applied
        case .locked, .denied, .retry:
            return .retry
        }
    }

    private func catchUp(epoch: UInt64, pairingScope: String) async -> LoopStepOutcome {
        await self.refreshFromStore(targetScope: pairingScope)
        if let blocked = await self.ensurePairingScope(pairingScope, epoch: epoch) { return blocked }
        guard let response = try? await self.transport.get(
            path: "/api/notifications?limit=50", timeout: self.probeTimeout, maxBytes: Self.payloadMaxBytes
        ) else { return self.epoch == epoch ? .retry : .stop }
        guard self.epoch == epoch else { return .stop }

        switch self.classifyPayloadStatus(response) {
        case .unsupported: self.unsupported = true; return .stop
        case .retry: return .retry
        case .ok(let body):
            guard let page = NoticeEngine.parseCollection(body) else { return .retry }
            let osItems = await self.poster.snapshot()
            guard self.epoch == epoch else { return .stop }

            var stagedBook = self.book
            var stagedDirty = false

            // Reconcile swiped-away iOS banners so dismissed notices do not trigger off-page detail GETs.
            if stagedBook.entries.values.contains(where: \.outstanding) {
                guard let reconciled = self.runBookStep(
                    on: stagedBook,
                    .reconcileActiveOSIDs(activeOSIDs: osItems.map(\.identifier))
                ) else { return .retry }
                stagedBook = reconciled.book
                stagedDirty = stagedDirty || reconciled.dirty
            }

            let osIDsByNoticeID = Self.groupOSIDsByNoticeID(osItems)
            let onPageByID = Dictionary(page.items.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            var immediateClearIDs: Set<String> = []
            var extraDetailIDs: [String] = []

            if !stagedBook.generation.isEmpty && stagedBook.generation != page.generation {
                immediateClearIDs.formUnion(osItems.filter(\.isRemovableNoticeBanner).map(\.identifier))
            } else {
                for (noticeID, matchingOSIDs) in osIDsByNoticeID {
                    guard let firstOSID = matchingOSIDs.first else { continue }
                    let onPageItem = onPageByID[noticeID]
                    let isClosedOnPage = onPageItem.map { $0.read || $0.state == .resolved || $0.state == .withdrawn } ?? false
                    if let existing = stagedBook.entries[noticeID] {
                        if existing.seenRead {
                            immediateClearIDs.formUnion(matchingOSIDs)
                        } else if !existing.outstanding {
                            if onPageItem != nil {
                                if isClosedOnPage {
                                    immediateClearIDs.formUnion(matchingOSIDs)
                                } else if !self.stageMarkPosted(on: &stagedBook, dirty: &stagedDirty, id: noticeID, osID: firstOSID) {
                                    return .retry
                                }
                            } else if (existing.revision ?? 0) >= page.revision {
                                // Delayed off-page APNs banner at or above page.revision: check detail explicitly.
                                extraDetailIDs.append(noticeID)
                            } else if !self.stageMarkPosted(on: &stagedBook, dirty: &stagedDirty, id: noticeID, osID: firstOSID) {
                                return .retry
                            }
                        }
                    } else if isClosedOnPage {
                        immediateClearIDs.formUnion(matchingOSIDs)
                    } else if !self.stageMarkPosted(on: &stagedBook, dirty: &stagedDirty, id: noticeID, osID: firstOSID) {
                        return .retry
                    }
                }
            }

            let trackedMap = Self.mapTrackedOSIDToNoticeID(stagedBook)
            let lens = self.currentLens(foregroundNoticeID: nil)
            guard let snapStep = self.runBookStep(
                on: stagedBook,
                .applySnapshot(page: page, lens: lens, maxDetailChecks: Self.maxSnapshotDetailChecks)
            ), case .snapshot(let clearOSIDs, let needDetailIDs, let morePending, let advanceCursor) = snapStep.effect else {
                return .retry
            }
            if stagedDirty || snapStep.dirty {
                guard self.persistBook(snapStep.book) else { return .retry }
            } else {
                self.adoptBook(snapStep.book)
            }
            let expandedClears = Self.expandClearOSIDs(
                clearOSIDs, trackedMap: trackedMap, osIDsByNoticeID: osIDsByNoticeID
            ).union(immediateClearIDs)
            if !expandedClears.isEmpty { await self.poster.remove(expandedClears) }
            guard self.epoch == epoch else { return .stop }

            var detailQueue = needDetailIDs
            for extra in extraDetailIDs where !detailQueue.contains(extra) { detailQueue.append(extra) }
            for id in detailQueue {
                switch await self.reconcileOffPageDetail(
                    id: id, pageRevision: page.revision, osIDsByNoticeID: osIDsByNoticeID, epoch: epoch
                ) {
                case .stop: return .stop
                case .retry: return .retry
                case .applied, .immediate, .resnapshot: break
                }
            }

            guard self.epoch == epoch else { return .stop }
            if morePending { return .resnapshot }
            guard self.advanceCursorIfNeeded(advanceCursor) else { return .retry }
            self.needsSnapshot = false
            return .applied
        }
    }

    private func reconcileOffPageDetail(
        id: String,
        pageRevision: UInt64,
        osIDsByNoticeID: [String: Set<String>],
        epoch: UInt64
    ) async -> LoopStepOutcome {
        let lens = self.currentLens(foregroundNoticeID: nil)
        switch await self.fetchDetail(id: id, epoch: epoch) {
        case .stale: return .stop
        case .hold: return .retry
        case .missing:
            return await self.applyMissingNotice(id: id, revision: pageRevision, lens: lens, osIDsByNoticeID: osIDsByNoticeID, epoch: epoch)
        case .ready(let detail):
            let trackedMap = Self.mapTrackedOSIDToNoticeID(self.book)
            guard let step = self.runBookStep(
                .applyDetail(detail: detail, arrival: .catchUp, changeAlert: false, changeRevision: pageRevision, lens: lens)
            ) else { return .retry }
            let forceClear = detail.read || detail.state == .resolved || detail.state == .withdrawn
            guard await self.commitItemAndRemove(
                step, noticeID: id, forceClearOS: forceClear, trackedMap: trackedMap, osIDsByNoticeID: osIDsByNoticeID
            ) else { return .retry }
            guard self.epoch == epoch else { return .stop }
            return .applied
        }
    }

    private func pull(epoch: UInt64, pairingScope: String) async -> LoopStepOutcome {
        guard let path = NoticeLiveID.changesPath(
            generation: self.book.generation, since: self.book.feedRevision, wait: 25
        ) else { return .resnapshot }
        guard let response = try? await self.transport.get(
            path: path, timeout: self.holdTimeout, maxBytes: Self.payloadMaxBytes
        ) else { return self.epoch == epoch ? .retry : .stop }
        guard self.epoch == epoch else { return .stop }

        switch self.classifyPayloadStatus(response) {
        case .unsupported: self.unsupported = true; return .stop
        case .retry: return .retry
        case .ok(let body):
            guard let batch = NoticeEngine.parseChanges(body) else { return .retry }
            // Fast idle path: empty parked timeout with unchanged generation & revision -> 0 Keychain/OS I/O.
            if batch.items.isEmpty, !batch.reset,
               batch.generation == self.book.generation, batch.revision <= self.book.feedRevision
            { return .immediate }

            await self.refreshFromStore(targetScope: pairingScope)
            if let blocked = await self.ensurePairingScope(pairingScope, epoch: epoch) { return blocked }
            let osItems = await self.poster.snapshot()
            guard self.epoch == epoch else { return .stop }

            var stagedBook = self.book
            var stagedDirty = false
            let osIDsByNoticeID = Self.groupOSIDsByNoticeID(osItems)
            let generationChanged = !stagedBook.generation.isEmpty && stagedBook.generation != batch.generation
            if !generationChanged {
                for (noticeID, matchingOSIDs) in osIDsByNoticeID where stagedBook.entries[noticeID] == nil {
                    if let firstOSID = matchingOSIDs.first,
                       !self.stageMarkPosted(on: &stagedBook, dirty: &stagedDirty, id: noticeID, osID: firstOSID)
                    {
                        return .retry
                    }
                }
            }

            let trackedMap = Self.mapTrackedOSIDToNoticeID(stagedBook)
            let lens = self.currentLens(foregroundNoticeID: nil)
            guard let step = self.runBookStep(on: stagedBook, .applyChanges(batch: batch, lens: lens)),
                  case .changes(let needResnapshot, let clearOSIDs, _, let fetchDetails, let advanceCursor) = step.effect
            else { return .retry }
            if stagedDirty || step.dirty {
                guard self.persistBook(step.book) else { return .retry }
            } else {
                self.adoptBook(step.book)
            }

            var toRemove = Self.expandClearOSIDs(clearOSIDs, trackedMap: trackedMap, osIDsByNoticeID: osIDsByNoticeID)
            if generationChanged {
                toRemove.formUnion(osItems.filter(\.isRemovableNoticeBanner).map(\.identifier))
            }
            for item in batch.items where item.op == .cancel && self.book.entries[item.id]?.outstanding != true {
                toRemove.formUnion(osIDsByNoticeID[item.id] ?? [])
            }
            if !toRemove.isEmpty { await self.poster.remove(toRemove) }
            guard self.epoch == epoch else { return .stop }
            if needResnapshot { return .resnapshot }

            let allowLive = self.ready && batch.sealedNoticeLinks && self.consent.allowsInterrupt
            for change in fetchDetails {
                switch await self.applyChangeDetail(
                    change: change, allowLive: allowLive, osIDsByNoticeID: osIDsByNoticeID,
                    epoch: epoch, pairingScope: pairingScope
                ) {
                case .stop: return .stop
                case .retry: return .retry
                case .applied, .immediate, .resnapshot: break
                }
            }

            guard self.epoch == epoch else { return .stop }
            guard self.advanceCursorIfNeeded(advanceCursor) else { return .retry }
            return .applied
        }
    }

    private func applyChangeDetail(
        change: NoticeEngine.ChangeFetch,
        allowLive: Bool,
        osIDsByNoticeID: [String: Set<String>],
        epoch: UInt64,
        pairingScope: String
    ) async -> LoopStepOutcome {
        let baseLens = self.currentLens(foregroundNoticeID: nil)
        switch await self.fetchDetail(id: change.id, epoch: epoch) {
        case .stale: return .stop
        case .hold: return .retry
        case .missing:
            return await self.applyMissingNotice(id: change.id, revision: change.revision, lens: baseLens, osIDsByNoticeID: osIDsByNoticeID, epoch: epoch)
        case .ready(let detail):
            let arrival: NoticeEngine.Arrival = (allowLive && !self.isConcurrentlySettled(change.id)) ? .live : .catchUp
            let trackedMap = Self.mapTrackedOSIDToNoticeID(self.book)
            guard let dryRun = self.runBookStep(
                .applyDetail(detail: detail, arrival: arrival, changeAlert: change.alert, changeRevision: change.revision, lens: baseLens)
            ), case .item(_, _, let wantsPost) = dryRun.effect else { return .retry }

            if !wantsPost {
                let forceClear = detail.read || detail.state == .resolved || detail.state == .withdrawn
                guard await self.commitItemAndRemove(
                    dryRun, noticeID: change.id, forceClearOS: forceClear, trackedMap: trackedMap, osIDsByNoticeID: osIDsByNoticeID
                ) else { return .retry }
                guard self.epoch == epoch else { return .stop }
                return .applied
            }

            // Sample foreground visibility once off the `willPresent` hot path.
            let generationBefore = self.book.generation
            let showing = await self.suppress(change.id)
            guard self.epoch == epoch, self.book.pairingScope == pairingScope, self.book.generation == generationBefore else {
                return .stop
            }

            if showing {
                let inlineLens = self.currentLens(foregroundNoticeID: change.id)
                guard let inlineStep = self.runBookStep(
                    .applyDetail(detail: detail, arrival: arrival, changeAlert: change.alert, changeRevision: change.revision, lens: inlineLens)
                ), self.commit(inlineStep) else { return .retry }
                return .applied
            }

            if self.loadedToken == nil {
                await self.refreshFromStore(targetScope: pairingScope)
                return self.epoch == epoch ? .retry : .stop
            }
            if self.consent.clearsOutstanding || self.isConcurrentlySettled(change.id) { return .applied }

            let identifier = self.mint()
            let posted = await self.poster.post(NoticeLivePost(identifier: identifier, title: detail.title, body: detail.body))
            guard posted else { return self.epoch == epoch ? .retry : .stop }
            guard self.epoch == epoch, !self.consent.clearsOutstanding, !self.isConcurrentlySettled(change.id) else {
                await self.poster.remove([identifier])
                return self.epoch == epoch ? .applied : .stop
            }
            guard let marked = self.runBookStep(.markPosted(id: change.id, osID: identifier, revision: change.revision)),
                  self.commit(marked)
            else {
                await self.poster.remove([identifier])
                return self.epoch == epoch ? .retry : .stop
            }
            var duplicateOSIDs = osIDsByNoticeID[change.id] ?? []
            duplicateOSIDs.remove(identifier)
            if !duplicateOSIDs.isEmpty { await self.poster.remove(duplicateOSIDs) }
            guard self.epoch == epoch else { return .stop }
            return .applied
        }
    }

    // MARK: - Detail, Cleanup & Book Plumbing

    private enum PayloadStatus { case ok(Data), unsupported, retry }

    private func classifyPayloadStatus(_ response: NoticeLiveHTTP) -> PayloadStatus {
        if response.status == 404 || response.status == 501 { return .unsupported }
        if response.bodyTruncated { return .retry }
        guard response.status == 200, let body = response.body else { return .retry }
        return .ok(body)
    }

    private func fetchDetail(id: String, epoch: UInt64) async -> DetailFetchResult {
        guard NoticeLiveID.isNotice(id) else { return .hold }
        guard let response = try? await self.transport.get(
            path: "/api/notifications/\(id)", timeout: self.probeTimeout, maxBytes: Self.payloadMaxBytes
        ) else { return self.epoch == epoch ? .hold : .stale }
        guard self.epoch == epoch else { return .stale }
        if response.status == 404 { return .missing }
        if response.bodyTruncated || response.status != 200 { return .hold }
        guard let body = response.body,
              let detail = NoticeEngine.parseDetail(body, expectedID: id),
              self.book.generation.isEmpty || detail.generation == self.book.generation
        else { return .hold }
        return .ready(detail)
    }

    private func applyMissingNotice(
        id: String,
        revision: UInt64,
        lens: NoticeEngine.Lens,
        osIDsByNoticeID: [String: Set<String>],
        epoch: UInt64
    ) async -> LoopStepOutcome {
        let trackedMap = Self.mapTrackedOSIDToNoticeID(self.book)
        guard let step = self.runBookStep(
            .applyMissing(id: id, expectedGeneration: self.book.generation, revision: revision, lens: lens)
        ) else { return .retry }
        guard await self.commitItemAndRemove(
            step, noticeID: id, forceClearOS: true, trackedMap: trackedMap, osIDsByNoticeID: osIDsByNoticeID
        ) else { return .retry }
        guard self.epoch == epoch else { return .stop }
        return .applied
    }

    private func commitItemAndRemove(
        _ step: NoticeEngine.BookStepOutcome,
        noticeID: String,
        forceClearOS: Bool,
        trackedMap: [String: String],
        osIDsByNoticeID: [String: Set<String>]
    ) async -> Bool {
        guard case .item(_, let clearOSID, _) = step.effect else { return false }
        guard self.commit(step) else { return false }
        var toRemove = Self.expandClearOSIDs(
            clearOSID.map { [$0] } ?? [], trackedMap: trackedMap, osIDsByNoticeID: osIDsByNoticeID
        )
        if forceClearOS { toRemove.formUnion(osIDsByNoticeID[noticeID] ?? []) }
        if !toRemove.isEmpty { await self.poster.remove(toRemove) }
        return true
    }

    private func ensurePairingScope(_ pairingScope: String, epoch: UInt64) async -> LoopStepOutcome? {
        guard self.epoch == epoch else { return .stop }
        guard self.loadedToken != nil else { return .retry }
        guard !pairingScope.isEmpty else { return .stop }
        if self.book.pairingScope != pairingScope {
            let resetOK = await self.applyPairingReset(to: pairingScope, clearOSBanners: !self.book.pairingScope.isEmpty)
            guard self.epoch == epoch else { return .stop }
            guard resetOK, self.book.pairingScope == pairingScope else { return .retry }
        }
        return nil
    }

    @discardableResult
    private func applyPairingReset(to newScope: String, clearOSBanners: Bool) async -> Bool {
        var clearIDs: Set<String> = []
        let committed: Bool
        if let outcome = self.runBookStep(.applyPairingChange(newScope: newScope)) {
            clearIDs.formUnion(outcome.clearOSIDs)
            committed = self.commit(outcome)
        } else {
            if newScope.isEmpty { self.adoptBook(.empty()) }
            committed = false
        }
        if clearOSBanners {
            let osItems = await self.poster.snapshot()
            clearIDs.formUnion(osItems.filter(\.isRemovableNoticeBanner).map(\.identifier))
        }
        if !clearIDs.isEmpty { await self.poster.remove(clearIDs) }
        return committed
    }

    private func clearForConsentWithdrawal() async {
        var clearIDs: Set<String> = []
        if let step = self.runBookStep(.applyLens(lens: self.currentLens(foregroundNoticeID: nil))) {
            clearIDs.formUnion(step.clearOSIDs)
            _ = self.commit(step)
        }
        let osItems = await self.poster.snapshot()
        clearIDs.formUnion(osItems.filter(\.isRemovableNoticeBanner).map(\.identifier))
        if !clearIDs.isEmpty { await self.poster.remove(clearIDs) }
    }

    private func currentLens(foregroundNoticeID: String?) -> NoticeEngine.Lens {
        NoticeEngine.Lens(
            permission: self.consent.permission,
            preference: self.consent.preference,
            foregroundNoticeID: foregroundNoticeID,
            historyVisible: false
        )
    }

    private func sleepBackoff(epoch: UInt64) async {
        guard self.epoch == epoch else { return }
        self.consecutiveErrors = self.consecutiveErrors &+ 1
        let seed = self.backoffSeedCounter
        self.backoffSeedCounter &+= 1
        let delayMs = NoticeEngine.backoffMs(
            consecutiveErrors: self.consecutiveErrors,
            minMs: self.backoffMinMs,
            maxMs: self.backoffMaxMs,
            seed: self.backoffJitterPct > 0 ? seed : nil,
            jitterPct: self.backoffJitterPct > 0 ? self.backoffJitterPct : nil
        )
        await self.clock.sleep(.milliseconds(Int64(delayMs)))
    }

    private func runBookStep(_ command: NoticeEngine.BookCommand) -> NoticeEngine.BookStepOutcome? {
        self.runBookStep(on: self.book, command)
    }

    private func runBookStep(
        on candidate: NoticeEngine.NoticeBook,
        _ command: NoticeEngine.BookCommand
    ) -> NoticeEngine.BookStepOutcome? {
        switch NoticeEngine.bookStep(book: candidate, command: command) {
        case .success(let outcome): return outcome
        case .failure(let error):
            noticeLoopLog.error("notice book step failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func stageMarkPosted(
        on book: inout NoticeEngine.NoticeBook,
        dirty: inout Bool,
        id: String,
        osID: String
    ) -> Bool {
        guard let marked = self.runBookStep(on: book, .markPosted(id: id, osID: osID, revision: nil)) else {
            return false
        }
        book = marked.book
        dirty = dirty || marked.dirty
        return true
    }

    private func advanceCursorIfNeeded(_ cursor: UInt64?) -> Bool {
        guard let cursor else { return true }
        guard let advanced = self.runBookStep(.advanceCursor(revision: cursor)) else { return false }
        return self.commit(advanced)
    }

    private func commit(_ step: NoticeEngine.BookStepOutcome) -> Bool {
        if step.dirty { return self.persistBook(step.book) }
        self.adoptBook(step.book)
        return true
    }

    private func applyPendingUnpairClearIfPossible() async {
        guard self.pendingUnpairClear else { return }
        var trackedClearIDs: Set<String> = []
        if let outcome = self.runBookStep(.applyPairingChange(newScope: "")) {
            trackedClearIDs.formUnion(outcome.clearOSIDs)
        }
        switch self.store.load() {
        case .unreadable:
            self.adoptBook(.empty())
        case .readable(let storedBook):
            self.loadedToken = self.store.token()
            if case .success(let outcome) = NoticeEngine.bookStep(
                book: storedBook,
                command: .applyPairingChange(newScope: "")
            ) {
                trackedClearIDs.formUnion(outcome.clearOSIDs)
            }
            if storedBook == .empty() {
                self.pendingUnpairClear = false
                self.adoptBook(.empty())
            } else if self.persistBook(.empty()) {
                self.pendingUnpairClear = false
            } else {
                self.adoptBook(.empty())
            }
        }
        if !trackedClearIDs.isEmpty { await self.poster.remove(trackedClearIDs) }
    }

    private func refreshFromStore(targetScope: String = "") async {
        if self.pendingUnpairClear {
            await self.applyPendingUnpairClearIfPossible()
            return
        }
        let token = self.store.token()
        if let loaded = self.loadedToken, loaded == token { return }
        guard case .readable(let loadedBook) = self.store.load() else { return }
        self.loadedToken = token
        let effectiveScope = !targetScope.isEmpty
            ? targetScope
            : (!self.pairingScope.isEmpty ? self.pairingScope : self.book.pairingScope)
        if !effectiveScope.isEmpty, loadedBook.pairingScope != effectiveScope {
            self.book = loadedBook
            self.needsSnapshot = true
            let resetOK = await self.applyPairingReset(to: effectiveScope, clearOSBanners: !loadedBook.pairingScope.isEmpty)
            if !resetOK {
                self.onBookSync?(loadedBook, true)
                self.loadedToken = nil
            }
            return
        }
        self.adoptBook(loadedBook)
    }

    @discardableResult
    private func persistBook(_ candidate: NoticeEngine.NoticeBook) -> Bool {
        guard self.loadedToken != nil else { return false }
        guard case .saved = self.store.save(candidate) else { return false }
        self.loadedToken = self.store.token()
        self.adoptBook(candidate)
        return true
    }

    private func adoptBook(_ next: NoticeEngine.NoticeBook) {
        self.book = next
        self.onBookSync?(next, self.loadedToken != nil)
        self.publishScope()
    }

    private func publishScope() {
        guard !self.book.pairingScope.isEmpty,
              !self.book.generation.isEmpty,
              self.pairingScope.isEmpty || self.book.pairingScope == self.pairingScope
        else { return }
        self.onScope?(self.book.pairingScope, self.book.generation)
    }

    private static func groupOSIDsByNoticeID(_ osItems: [NoticeLiveOSItem]) -> [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        for item in osItems where !item.liveActivity {
            if let id = item.verifiedNoticeID, NoticeLiveID.isNotice(id) {
                map[id, default: []].insert(item.identifier)
            }
        }
        return map
    }

    private static func mapTrackedOSIDToNoticeID(_ book: NoticeEngine.NoticeBook) -> [String: String] {
        var map: [String: String] = [:]
        for (id, entry) in book.entries {
            if let osID = entry.osID, !osID.isEmpty { map[osID] = id }
        }
        return map
    }

    private static func expandClearOSIDs(
        _ clearOSIDs: [String],
        trackedMap: [String: String],
        osIDsByNoticeID: [String: Set<String>]
    ) -> Set<String> {
        var result = Set(clearOSIDs)
        for osID in clearOSIDs {
            if let noticeID = trackedMap[osID], let extra = osIDsByNoticeID[noticeID] {
                result.formUnion(extra)
            }
        }
        return result
    }
}

nonisolated private extension NoticeEngine.BookStepOutcome {
    var clearOSIDs: [String] {
        switch self.effect {
        case .pairing(let ids), .lens(let ids), .snapshot(let ids, _, _, _), .changes(_, let ids, _, _, _):
            return ids
        case .item(_, let id, _):
            return id.map { [$0] } ?? []
        case .markPosted, .reconcileActiveOSIDs, .advanceCursor:
            return []
        }
    }
}
