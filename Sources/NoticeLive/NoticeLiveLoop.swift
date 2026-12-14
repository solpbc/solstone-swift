// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated private enum NoticeLiveDetailFetch: Sendable {
    case ready(NoticeLiveDetail)
    case missing
    case hold
    case stale
}

nonisolated private enum NoticeLivePull: Sendable {
    case applied
    case retry
    case resnapshot
    case stop
    case immediate
}

actor NoticeLiveLoop {
    let holdTimeout: Duration
    let probeTimeout: Duration
    let backoff: Duration

    private let transport: any NoticeLiveTransport
    private let poster: any NoticeLivePosting
    private let store: any NoticeLiveStoring
    private let clock: any NoticeLiveClock
    private let mint: @Sendable () -> String
    private let relevant: @Sendable (String) async -> Bool
    /// Page sample for an arrival that would otherwise post. The presentation
    /// callback uses `relevant` with its own short bound.
    private let suppress: @Sendable (String) async -> Bool
    private var onScope: (@Sendable (UInt64, String) -> Void)?

    private var book: NoticeLiveBook
    private var consent: NoticeLiveConsent
    private var pairing: UInt64?
    private var port: Int?
    private var epoch: UInt64 = 0
    private var task: Task<Void, Never>?
    private var loadedToken: UInt64?
    private var holdBeforeApply = false
    private var heldCount = 0
    private var holdTarget = 0
    private var holdWaiter: CheckedContinuation<Bool, Never>?
    private var applyHold: CheckedContinuation<Void, Never>?

    init(
        transport: any NoticeLiveTransport,
        poster: any NoticeLivePosting,
        store: any NoticeLiveStoring,
        clock: any NoticeLiveClock,
        consent: NoticeLiveConsent,
        mint: @escaping @Sendable () -> String = { NoticeLiveID.localIdentifier() },
        relevant: @escaping @Sendable (String) async -> Bool = { _ in false },
        suppress: (@Sendable (String) async -> Bool)? = nil,
        onScope: (@Sendable (UInt64, String) -> Void)? = nil,
        holdTimeout: Duration = .seconds(30),
        probeTimeout: Duration = .seconds(10),
        backoff: Duration = .seconds(2)
    ) {
        self.transport = transport
        self.poster = poster
        self.store = store
        self.clock = clock
        self.consent = consent
        self.mint = mint
        self.relevant = relevant
        self.suppress = suppress ?? relevant
        self.onScope = onScope
        self.holdTimeout = holdTimeout
        self.probeTimeout = probeTimeout
        self.backoff = backoff
        if case .readable(let blob) = store.load() {
            self.book = NoticeLiveBook(blob: blob)
            self.loadedToken = store.token()
        } else {
            self.book = NoticeLiveBook(blob: .empty(pairing: 0))
            self.loadedToken = nil
        }
    }

    func storeBecameReadable() async {
        await self.refreshAndReconcile()
        self.publishScope()
    }

    func notePort(port: Int?, pairing: UInt64?, consent: NoticeLiveConsent, dropHold: Bool = false) async {
        self.consent = consent
        await self.refreshAndReconcile(targetPairing: pairing)
        if let pairing, pairing != 0 {
            if self.book.blob.pairingGeneration != 0, self.book.blob.pairingGeneration != pairing {
                var staged = self.book
                let removed = staged.reset(pairing: pairing)
                if await self.commitBook(staged) {
                    await self.poster.remove(removed)
                } else {
                    self.book = staged
                    await self.poster.remove(removed)
                }
            } else if self.book.blob.pairingGeneration == 0 {
                self.book.blob.pairingGeneration = pairing
            }
        }
        guard let port, let pairing, pairing != 0 else {
            await self.stop()
            await self.applyConsent()
            return
        }
        if self.task != nil, self.port == port, self.pairing == pairing {
            await self.applyConsent()
            return
        }
        self.port = port
        self.pairing = pairing
        self.book.needsSnapshot = true
        self.book.unsupported = false
        self.epoch &+= 1
        self.transport.cancelWaiters()
        self.task?.cancel()
        if dropHold { self.holdBeforeApply = false }
        self.releaseHold()
        let epoch = self.epoch
        self.task = Task { await self.run(epoch: epoch, pairing: pairing) }
    }

    func stop() async {
        self.book.needsSnapshot = true
        self.epoch &+= 1
        self.port = nil
        self.pairing = nil
        self.transport.cancelWaiters()
        self.task?.cancel()
        self.task = nil
        self.releaseHold()
    }

    func setHoldBeforeApply(_ hold: Bool) {
        self.holdBeforeApply = hold
        if !hold { self.releaseHold() }
    }

    /// Resumes true once `count` bodies have been held before apply, or false on timeout or loop exit.
    @discardableResult
    func waitForHold(count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        if self.heldCount >= count { return true }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            self.finishHoldWaiter(false)
            self.holdTarget = count
            self.holdWaiter = cont
            let target = count
            Task {
                try? await Task.sleep(for: timeout)
                self.timeoutHoldWaiter(target: target)
            }
        }
    }

    func pairingGeneration() -> UInt64 {
        self.book.blob.pairingGeneration
    }

    func syncedPairingGeneration() async -> UInt64 {
        await self.refreshAndReconcile()
        return self.book.blob.pairingGeneration
    }

    func presentSealed(
        id: String,
        osIdentifier: String,
        consent: NoticeLiveConsent,
        osItems: [NoticeLiveOSItem],
        authenticatedPairing: UInt64? = nil
    ) async -> NoticeLiveShown {
        await self.refreshAndReconcile()
        let current = self.book.blob.pairingGeneration
        let pairing = authenticatedPairing ?? current
        if pairing == 0 || current == 0 {
            return .banner
        }
        if pairing != current {
            return .quiet
        }
        // Unknown, including a sample that misses its bound, stays eligible.
        let showing = await self.relevant(id)
        await self.refreshAndReconcile()
        let after = self.book.blob.pairingGeneration
        if after != pairing {
            return .quiet
        }
        var staged = self.book
        let shown = staged.deliverSealed(
            id: id,
            osIdentifier: osIdentifier,
            consent: consent,
            relevant: showing,
            osItems: osItems
        )
        if await self.commitBook(staged), !shown.remove.isEmpty {
            await self.poster.remove(shown.remove)
        }
        return shown
    }

    func feedRevision() -> UInt64 { self.book.blob.feedRevision }

    func isUnsupported() -> Bool { self.book.unsupported }

    private func run(epoch: UInt64, pairing: UInt64) async {
        defer {
            if self.epoch == epoch {
                self.finishHoldWaiter(false)
            }
        }
        while self.epoch == epoch, !Task.isCancelled {
            if self.book.needsSnapshot {
                let list: NoticeLiveHTTP
                do {
                    list = try await self.transport.get(path: "/api/notifications?limit=1", timeout: self.probeTimeout)
                } catch {
                    guard self.epoch == epoch else { return }
                    await self.clock.sleep(self.backoff)
                    continue
                }
                guard self.epoch == epoch else { return }
                switch NoticeLiveProbe.classify(transportFailed: false, status: list.status, body: list.body) {
                case .unsupported:
                    self.book.unsupported = true
                    return
                case .offline, .denied, .locked:
                    await self.clock.sleep(self.backoff)
                    continue
                case .supported:
                    break
                }
                guard let listed = NoticeLiveDocuments.list(list.body) else {
                    await self.clock.sleep(self.backoff)
                    continue
                }
                do {
                    let ready = try await self.transport.get(path: "/app/notifications/ready.json", timeout: self.probeTimeout)
                    guard self.epoch == epoch else { return }
                    self.book.ready = NoticeLiveProbe.classify(transportFailed: false, status: ready.status, body: ready.body) == .supported
                } catch {
                    guard self.epoch == epoch else { return }
                    self.book.ready = false
                }
                self.book.adoptJournalIfEmpty(listed.generation)
                await self.applyConsent()
                switch await self.catchUp(epoch: epoch, pairing: pairing) {
                case .stop: return
                case .retry:
                    await self.clock.sleep(self.backoff)
                    continue
                case .resnapshot:
                    continue
                case .applied, .immediate:
                    break
                }
            }
            switch await self.pull(epoch: epoch, pairing: pairing) {
            case .stop: return
            case .retry:
                await self.clock.sleep(self.backoff)
            case .resnapshot, .applied, .immediate:
                break
            }
        }
    }

    private func pull(epoch: UInt64, pairing: UInt64) async -> NoticeLivePull {
        let generation = self.book.blob.journalGeneration
        guard let path = NoticeLiveDocuments.changesPath(generation: generation, since: self.book.blob.feedRevision, wait: 25) else {
            return .retry
        }
        let response: NoticeLiveHTTP
        do {
            response = try await self.transport.get(path: path, timeout: self.holdTimeout)
        } catch {
            return self.epoch == epoch ? .retry : .stop
        }
        guard self.epoch == epoch else { return .stop }
        await self.waitIfHolding()
        guard self.epoch == epoch else { return .stop }
        await self.refreshAndReconcile()
        switch NoticeLiveProbe.classify(transportFailed: false, status: response.status, body: response.body) {
        case .unsupported:
            self.book.unsupported = true
            return .stop
        case .offline, .denied, .locked:
            return .retry
        case .supported:
            break
        }
        guard let document = NoticeLiveDocuments.changes(response.body) else { return .retry }
        if document.reset
            || (!self.book.blob.journalGeneration.isEmpty && self.book.blob.journalGeneration != document.generation) {
            let generationChanged = !self.book.blob.journalGeneration.isEmpty
                && self.book.blob.journalGeneration != document.generation
            var staged = self.book
            var removed = staged.noteReset(pairing: pairing, generation: document.generation)
            if generationChanged {
                let osItems = await self.poster.snapshot()
                guard self.epoch == epoch else { return .stop }
                for item in osItems where item.verifiedNoticeID != nil && !item.liveActivity {
                    removed.insert(item.identifier)
                }
            }
            guard await self.commitBook(staged) else { return .retry }
            await self.poster.remove(removed)
            return .resnapshot
        }
        self.book.links = document.links
        let allowGap = !document.items.contains(where: \.alert)
        for change in document.items {
            switch await self.apply(change: change, allowGap: allowGap, epoch: epoch) {
            case .stop: return .stop
            case .retry: return .retry
            case .applied, .immediate, .resnapshot:
                break
            }
        }
        var staged = self.book
        staged.advance(to: document.revision)
        guard await self.commitBook(staged) else { return .retry }
        if document.items.isEmpty { return .immediate }
        return .applied
    }

    private func apply(change: NoticeLiveChange, allowGap: Bool, epoch: UInt64) async -> NoticeLivePull {
        let items = await self.poster.snapshot()
        guard self.epoch == epoch else { return .stop }
        if change.op == .cancel {
            var staged = self.book
            let plan = staged.planCancel(change: change, consent: self.consent, osItems: items)
            staged.commit(change: change, detail: nil, plan: plan, osIdentifier: nil)
            guard await self.commitBook(staged) else { return .retry }
            await self.poster.remove(plan.remove)
            return .applied
        }
        switch await self.fetchDetail(id: change.id, epoch: epoch) {
        case .stale:
            return .stop
        case .hold:
            return .retry
        case .missing:
            var staged = self.book
            let remove = staged.withdraw(id: change.id, osItems: items)
            guard await self.commitBook(staged) else { return .retry }
            await self.poster.remove(remove)
            return .applied
        case .ready(let detail):
            await self.refreshAndReconcile()
            var probe = self.book
            let blind = probe.planUpsert(
                change: change,
                detail: detail,
                phase: .parked,
                consent: self.consent,
                relevant: false,
                osItems: items,
                allowGap: allowGap
            )
            var showing = false
            if blind.wantsPost {
                let pairing = self.book.blob.pairingGeneration
                let journal = self.book.blob.journalGeneration
                showing = await self.suppress(change.id)
                guard self.epoch == epoch,
                      self.book.blob.pairingGeneration == pairing,
                      self.book.blob.journalGeneration == journal
                else { return .stop }
            }
            var staged = self.book
            let plan = staged.planUpsert(
                change: change,
                detail: detail,
                phase: .parked,
                consent: self.consent,
                relevant: showing,
                osItems: items,
                allowGap: allowGap
            )
            if plan.wantsPost {
                if self.loadedToken == nil {
                    await self.refreshAndReconcile()
                    return .retry
                }
                let identifier = self.mint()
                let posted = await self.poster.post(NoticeLivePost(
                    identifier: identifier, title: plan.title, body: plan.body
                ))
                if !posted { return .retry }
                guard self.epoch == epoch else {
                    await self.poster.remove([identifier])
                    return .stop
                }
                await self.refreshAndReconcile()
                let alreadySettled = self.book.blob.reference(
                    id: change.id,
                    pairing: self.book.blob.pairingGeneration,
                    journal: self.book.blob.journalGeneration
                )?.settled == true
                if self.consent.clearsOutstanding || alreadySettled {
                    await self.poster.remove([identifier])
                    return .applied
                }
                var afterPost = self.book
                afterPost.commit(change: change, detail: detail, plan: plan, osIdentifier: identifier)
                guard await self.commitBook(afterPost) else {
                    await self.poster.remove([identifier])
                    return .retry
                }
                var remove = plan.remove
                remove.remove(identifier)
                await self.poster.remove(remove)
            } else {
                staged.commit(change: change, detail: detail, plan: plan, osIdentifier: nil)
                guard await self.commitBook(staged) else { return .retry }
                await self.poster.remove(plan.remove)
            }
            return .applied
        }
    }

    /// The first collection page is the catch-up snapshot. Its collection revision is
    /// the next `since`. A row or detail content revision is not that cursor and is
    /// not compared with the stored feed revision: a read at collection 13 still
    /// removes a handle posted at 12 when the content revision is 1. Outstanding
    /// handles on the page clear only when the row is read or withdrawn. Handles
    /// absent from it are checked by id before any clear. No later page is read.
    private func catchUp(epoch: UInt64, pairing: UInt64) async -> NoticeLivePull {
        let response: NoticeLiveHTTP
        do {
            response = try await self.transport.get(path: "/api/notifications?limit=50", timeout: self.probeTimeout)
        } catch {
            return self.epoch == epoch ? .retry : .stop
        }
        guard self.epoch == epoch else { return .stop }
        switch NoticeLiveProbe.classify(transportFailed: false, status: response.status, body: response.body) {
        case .unsupported:
            self.book.unsupported = true
            return .stop
        case .offline, .denied, .locked:
            return .retry
        case .supported:
            break
        }
        guard let page = NoticeLiveDocuments.list(response.body) else { return .retry }
        if !self.book.blob.journalGeneration.isEmpty, self.book.blob.journalGeneration != page.generation {
            let osItems = await self.poster.snapshot()
            guard self.epoch == epoch else { return .stop }
            var staged = self.book
            var removed = staged.reset(pairing: pairing)
            for item in osItems where item.verifiedNoticeID != nil && !item.liveActivity {
                removed.insert(item.identifier)
            }
            staged.blob.journalGeneration = page.generation
            staged.blob.feedRevision = page.revision
            staged.knownIDs.formUnion(page.rows.map(\.id))
            staged.snapshotIDs.formUnion(page.rows.map(\.id))
            staged.needsSnapshot = false
            guard await self.commitBook(staged) else { return .retry }
            await self.poster.remove(removed)
            return .applied
        }
        self.book.adoptJournalIfEmpty(page.generation)
        switch await self.reconcile(rows: page.rows, epoch: epoch) {
        case .stop: return .stop
        case .retry: return .retry
        case .applied, .immediate, .resnapshot: break
        }
        guard self.epoch == epoch else { return .stop }
        var staged = self.book
        staged.blob.feedRevision = page.revision
        staged.knownIDs.formUnion(page.rows.map(\.id))
        staged.snapshotIDs.formUnion(page.rows.map(\.id))
        staged.needsSnapshot = false
        guard await self.commitBook(staged) else { return .retry }
        return .applied
    }

    private func reconcile(rows: [NoticeLiveListRow], epoch: UInt64) async -> NoticeLivePull {
        let onPage = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let osItems = await self.poster.snapshot()
        guard self.epoch == epoch else { return .stop }
        var seen: Set<String> = []
        var candidateIDs: [String] = []
        for ref in self.book.blob.references where !ref.osIdentifier.isEmpty {
            if seen.insert(ref.id).inserted {
                candidateIDs.append(ref.id)
            }
        }
        for item in osItems where !item.liveActivity {
            if let verifiedID = item.verifiedNoticeID, seen.insert(verifiedID).inserted {
                candidateIDs.append(verifiedID)
            }
        }
        for id in candidateIDs {
            if let row = onPage[id] {
                if row.read || row.state == .resolved || row.state == .withdrawn {
                    let result = await self.clearHandle(id: id, read: row.read, epoch: epoch)
                    if result != .applied { return result }
                }
                continue
            }
            switch await self.fetchDetail(id: id, epoch: epoch) {
            case .stale:
                return .stop
            case .hold:
                return .retry
            case .missing:
                let result = await self.clearHandle(id: id, read: false, epoch: epoch)
                if result != .applied { return result }
            case .ready(let detail):
                if detail.read || detail.state == .resolved || detail.state == .withdrawn {
                    let result = await self.clearHandle(id: id, read: detail.read, epoch: epoch)
                    if result != .applied { return result }
                }
            }
        }
        return .applied
    }

    private func clearHandle(id: String, read: Bool, epoch: UInt64) async -> NoticeLivePull {
        let items = await self.poster.snapshot()
        guard self.epoch == epoch else { return .stop }
        var staged = self.book
        let remove = staged.withdraw(id: id, osItems: items, read: read)
        guard await self.commitBook(staged) else { return .retry }
        await self.poster.remove(remove)
        return .applied
    }

    private func fetchDetail(id: String, epoch: UInt64) async -> NoticeLiveDetailFetch {
        guard NoticeLiveID.isNotice(id) else { return .hold }
        do {
            let response = try await self.transport.get(
                path: "/api/notifications/\(id)",
                timeout: self.probeTimeout
            )
            guard self.epoch == epoch else { return .stale }
            if response.status == 404 { return .missing }
            if response.status == 423 || (500...599).contains(response.status) { return .hold }
            guard NoticeLiveProbe.classify(transportFailed: false, status: response.status, body: response.body) == .supported,
                  let detail = NoticeLiveDocuments.detail(response.body),
                  detail.id == id,
                  self.book.blob.journalGeneration.isEmpty || detail.generation == self.book.blob.journalGeneration
            else { return .hold }
            return .ready(detail)
        } catch {
            return self.epoch == epoch ? .hold : .stale
        }
    }

    private func applyConsent() async {
        var staged = self.book
        let remove = staged.withdrawForConsent(self.consent)
        guard !remove.isEmpty else { return }
        guard await self.commitBook(staged) else { return }
        await self.poster.remove(remove)
    }

    private func refreshAndReconcile(targetPairing: UInt64? = nil) async {
        let token = self.store.token()
        if let loaded = self.loadedToken, loaded == token { return }
        guard case .readable(let blob) = self.store.load() else { return }
        let ready = self.book.ready
        let links = self.book.links
        let needs = self.book.needsSnapshot
        let unsupported = self.book.unsupported
        let known = self.book.knownIDs
        let snapshot = self.book.snapshotIDs
        let activePairing = (targetPairing.flatMap { $0 != 0 ? $0 : nil })
            ?? self.pairing
            ?? self.book.blob.pairingGeneration
        var loadedBook = NoticeLiveBook(blob: blob)
        loadedBook.ready = ready
        loadedBook.links = links
        loadedBook.needsSnapshot = needs
        loadedBook.unsupported = unsupported
        loadedBook.knownIDs = known.union(loadedBook.knownIDs)
        loadedBook.snapshotIDs = snapshot
        self.loadedToken = token
        if activePairing != 0 {
            if loadedBook.blob.pairingGeneration == 0 {
                loadedBook.blob.pairingGeneration = activePairing
                loadedBook.needsSnapshot = true
                self.book = loadedBook
            } else if loadedBook.blob.pairingGeneration != activePairing {
                let removed = loadedBook.reset(pairing: activePairing)
                loadedBook.needsSnapshot = true
                if await self.commitBook(loadedBook) {
                    await self.poster.remove(removed)
                } else {
                    self.book = loadedBook
                    await self.poster.remove(removed)
                }
            } else {
                self.book = loadedBook
            }
        } else {
            self.book = loadedBook
        }
    }

    @discardableResult
    private func commitBook(_ candidate: NoticeLiveBook) async -> Bool {
        guard self.loadedToken != nil else {
            await self.refreshAndReconcile()
            return false
        }
        guard case .saved(let evicted) = self.store.save(candidate.blob) else { return false }
        self.book = candidate
        if case .readable(let blob) = self.store.load() {
            self.book.blob = blob
            self.book.knownIDs.formUnion(blob.references.map(\.id))
            self.loadedToken = self.store.token()
        }
        if !evicted.isEmpty {
            await self.poster.remove(Set(evicted))
        }
        self.publishScope()
        return true
    }

    private func publishScope() {
        let pairing = self.book.blob.pairingGeneration
        let journal = self.book.blob.journalGeneration
        guard pairing != 0, NoticeLiveID.isNotice(journal) else { return }
        self.onScope?(pairing, journal)
    }

    private func waitIfHolding() async {
        guard self.holdBeforeApply else { return }
        self.heldCount += 1
        if self.heldCount >= self.holdTarget {
            self.finishHoldWaiter(true)
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.applyHold = cont
        }
    }

    private func finishHoldWaiter(_ reached: Bool) {
        let waiter = self.holdWaiter
        self.holdWaiter = nil
        waiter?.resume(returning: reached)
    }

    private func timeoutHoldWaiter(target: Int) {
        guard self.holdTarget == target else { return }
        self.finishHoldWaiter(self.heldCount >= target)
    }

    private func releaseHold() {
        self.applyHold?.resume()
        self.applyHold = nil
        self.finishHoldWaiter(false)
    }
}
