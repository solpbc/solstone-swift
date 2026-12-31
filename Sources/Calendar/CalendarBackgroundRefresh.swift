// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import BackgroundTasks
import Foundation
import os

nonisolated private let calendarRefreshLog = Logger(subsystem: "app.solstone.swift", category: "calendar")

/// Tells the loopback guard which grants keep the app running. A grant is used once, and iOS can end
/// it on any thread, also while it is still waiting for its connection. It never counts after that,
/// which is why each grant's small entry is kept for as long as the app runs.
nonisolated final class GrantReasons: Sendable {
    private let loopback: LoopbackGuard
    private let reasons = OSAllocatedUnfairLock<[UUID: LoopbackGuard.Reason]>(initialState: [:])

    init(loopback: LoopbackGuard) { self.loopback = loopback }

    func begin(_ grant: UUID) { self.reason(for: grant).begin() }
    func end(_ grant: UUID) { self.reason(for: grant).end() }

    private func reason(for grant: UUID) -> LoopbackGuard.Reason {
        self.reasons.withLock { reasons in
            if let reason = reasons[grant] { return reason }
            let reason = self.loopback.reason(.backgroundGrant)
            reasons[grant] = reason
            return reason
        }
    }
}

/// Shared refcounted tunnel lease across background refresh (`calendar-refresh`), Photos
/// processing (`photos-processing`), and general sync processing (`sync-processing`).
///
/// Tracks all active grants so overlapping wakes reuse one verified tunnel epoch without
/// redundant relay probes, latch `ownsConnection` when any grant triggered a dial, and
/// disconnect the owned tunnel strictly once after the final active grant releases (and only
/// when backgrounded with no other non-refresh background sustainer active).
@MainActor
final class BackgroundTunnelGrantLedger {
    private let connectForRefresh: (@escaping @MainActor () -> Void) async -> Bool
    private let currentVerifiedEpoch: () -> UInt64?
    private let isTunnelConnected: () -> Bool
    private let syncConnectedEndpoint: () async -> Void
    private let disconnectOwnedTunnel: () async -> Void
    private let isInBackground: () -> Bool
    private let isOtherSustainerActive: () -> Bool
    nonisolated let reasons: GrantReasons

    private var activeGrants: Set<UUID> = []
    private var ownsConnection = false
    private var lastVerifiedEpoch: UInt64?
    private var disconnectTask: Task<Void, Never>?

    var isUsingTunnel: Bool { !self.activeGrants.isEmpty }

    init(
        connectForRefresh: @escaping (@escaping @MainActor () -> Void) async -> Bool,
        currentVerifiedEpoch: @escaping () -> UInt64? = { nil },
        isTunnelConnected: @escaping () -> Bool = { false },
        syncConnectedEndpoint: @escaping () async -> Void = {},
        disconnectOwnedTunnel: @escaping () async -> Void,
        isInBackground: @escaping () -> Bool = {
            ObserverBackgroundTunnelCoordinator.applicationScenePhase() == .background
        },
        isOtherSustainerActive: @escaping () -> Bool = { false },
        loopback: LoopbackGuard = .shared
    ) {
        self.connectForRefresh = connectForRefresh
        self.currentVerifiedEpoch = currentVerifiedEpoch
        self.isTunnelConnected = isTunnelConnected
        self.syncConnectedEndpoint = syncConnectedEndpoint
        self.disconnectOwnedTunnel = disconnectOwnedTunnel
        self.isInBackground = isInBackground
        self.isOtherSustainerActive = isOtherSustainerActive
        self.reasons = GrantReasons(loopback: loopback)
    }

    static func make(
        tunnel: TunnelManager,
        syncConnectedEndpoint: @escaping () async -> Void = {},
        isInBackground: @escaping @MainActor () -> Bool = {
            ObserverBackgroundTunnelCoordinator.applicationScenePhase() == .background
        },
        isOtherSustainerActive: @escaping @MainActor () -> Bool = { false }
    ) -> BackgroundTunnelGrantLedger {
        BackgroundTunnelGrantLedger(
            connectForRefresh: { [weak tunnel] onStartDial in
                guard let tunnel else { return false }
                return await tunnel.connectForSourceRefresh(onStartDial: onStartDial)
            },
            currentVerifiedEpoch: { [weak tunnel] in
                tunnel?.activeConnection?.epoch
            },
            isTunnelConnected: { [weak tunnel] in
                tunnel?.state.isConnected ?? false
            },
            syncConnectedEndpoint: syncConnectedEndpoint,
            disconnectOwnedTunnel: { [weak tunnel] in
                guard let tunnel else { return }
                tunnel.cancelConnect(reason: .calendarRefresh)
                tunnel.cancelReconnect()
                tunnel.stopNetworkMonitoring()
                await tunnel.disconnect(reason: .calendarRefresh)
            },
            isInBackground: isInBackground,
            isOtherSustainerActive: isOtherSustainerActive
        )
    }

    func acquire(grant: UUID) async -> Bool {
        guard !Task.isCancelled else { return false }
        if let pendingDisconnect = self.disconnectTask {
            await pendingDisconnect.value
            guard !Task.isCancelled else { return false }
        }
        // Fast path for overlapping grants sharing an already-verified live epoch:
        // avoids a redundant relay HTTP probe and preserves resumable capability cache.
        if !self.activeGrants.isEmpty,
           self.isTunnelConnected(),
           let epoch = self.currentVerifiedEpoch(),
           epoch == self.lastVerifiedEpoch
        {
            self.activeGrants.insert(grant)
            self.reasons.begin(grant)
            return true
        }
        self.activeGrants.insert(grant)
        self.reasons.begin(grant)
        let ok = await self.connectForRefresh {
            self.ownsConnection = true
        }
        guard ok, self.activeGrants.contains(grant), !Task.isCancelled else {
            return false
        }
        await self.syncConnectedEndpoint()
        guard self.activeGrants.contains(grant), !Task.isCancelled else {
            return false
        }
        self.lastVerifiedEpoch = self.currentVerifiedEpoch()
        return true
    }

    func release(grant: UUID) async {
        self.reasons.end(grant)
        guard self.activeGrants.remove(grant) != nil else {
            if let existing = self.disconnectTask {
                await existing.value
            }
            return
        }
        guard self.activeGrants.isEmpty else {
            return
        }
        let owned = self.ownsConnection
        self.ownsConnection = false
        self.lastVerifiedEpoch = nil
        guard owned, self.isInBackground(), !self.isOtherSustainerActive() else {
            return
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.disconnectOwnedTunnel()
        }
        self.disconnectTask = task
        await task.value
        if self.disconnectTask == task {
            self.disconnectTask = nil
        }
    }
}

/// General unattended background sync opportunity (`app.solstone.swift.sync-processing` and
/// shared `calendar-refresh` tunnel catch-up) across all enabled on-device sources.
@MainActor
final class BackgroundSyncOpportunity {
    let canSync: () -> Bool
    let isBootstrapped: () -> Bool
    let hasBacklog: () -> Bool
    let bootstrap: () async -> Void
    let drainLoop: () async -> Bool
    let ledger: BackgroundTunnelGrantLedger

    init(
        canSync: @escaping () -> Bool,
        isBootstrapped: @escaping () -> Bool,
        hasBacklog: @escaping () -> Bool,
        bootstrap: @escaping () async -> Void,
        drainLoop: @escaping () async -> Bool,
        ledger: BackgroundTunnelGrantLedger
    ) {
        self.canSync = canSync
        self.isBootstrapped = isBootstrapped
        self.hasBacklog = hasBacklog
        self.bootstrap = bootstrap
        self.drainLoop = drainLoop
        self.ledger = ledger
    }
}

/// Background refresh and processing coordinator for periodic source checks and unattended
/// all-source sync catch-up (`calendar-refresh`, `photos-processing`, `sync-processing`).
@MainActor
final class CalendarBackgroundRefresh {
    static let identifier = "app.solstone.swift.calendar-refresh"
    static let photosProcessingIdentifier = "app.solstone.swift.photos-processing"
    static let syncProcessingIdentifier = "app.solstone.swift.sync-processing"
    static let interval: TimeInterval = 60 * 60
    static let syncProcessingRetryDelay: TimeInterval = 15 * 60

    typealias Submitter = (BGTaskRequest) throws -> Void
    typealias AsyncSubmitter = (BGTaskRequest) async throws -> Void
    typealias Canceller = (String) -> Void

    private let engine: CalendarSourceEngine
    var obsidianEngine: ObsidianSourceEngine? = nil
    var screenshotsEngine: ScreenshotsSourceEngine? = nil
    var foldersEngine: FoldersEngine? = nil
    var photos: PhotosRefreshOpportunity?
    var sync: BackgroundSyncOpportunity?
    /// Runs what a new pairing still owes. The other runs bootstrap the queue, which does it there. Either way the
    /// steps can start a connection of their own, once in a pairing, and it isn't closed when the run ends.
    var finishOwedNewPairing: @MainActor () -> Void = {}
    /// Tests stand in for iOS's answer to registration; nil registers with iOS.
    private let registrationStandIn: (() -> Bool)?
    private let asyncSubmitter: AsyncSubmitter
    private let canceller: Canceller
    private let ageGate: AgeSignalGate
    /// iOS refuses, by raising, a request for a task this process never registered. A launch
    /// that skips registration (test modes do) must therefore never ask for refresh time.
    private(set) var isRegistered = false
    private(set) var photosProcessingRegistered = false
    private(set) var syncProcessingRegistered = false
    private var syncScheduleTask: Task<Void, Never>?

    var isUsingTunnel: Bool {
        (self.photos?.isUsingTunnel == true) || (self.sync?.ledger.isUsingTunnel == true)
    }

    init(
        engine: CalendarSourceEngine,
        registrationStandIn: (() -> Bool)? = nil,
        asyncSubmitter: @escaping AsyncSubmitter = { request in
            if let refresh = request as? BGAppRefreshTaskRequest {
                try await submitAppRefreshTaskRequest(
                    identifier: refresh.identifier,
                    earliestBeginDate: refresh.earliestBeginDate
                )
            } else if let processing = request as? BGProcessingTaskRequest {
                try await submitProcessingTaskRequest(
                    identifier: processing.identifier,
                    requiresNetworkConnectivity: processing.requiresNetworkConnectivity,
                    requiresExternalPower: processing.requiresExternalPower,
                    earliestBeginDate: processing.earliestBeginDate
                )
            }
        },
        canceller: @escaping Canceller = { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0) },
        ageGate: AgeSignalGate = .live
    ) {
        self.ageGate = ageGate
        self.engine = engine
        self.registrationStandIn = registrationStandIn
        self.asyncSubmitter = asyncSubmitter
        self.canceller = canceller
    }

    convenience init(
        engine: CalendarSourceEngine,
        registrationStandIn: (() -> Bool)? = nil,
        submitter: @escaping Submitter,
        canceller: @escaping Canceller = { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0) },
        ageGate: AgeSignalGate = .live
    ) {
        self.init(
            engine: engine,
            registrationStandIn: registrationStandIn,
            asyncSubmitter: { request in try submitter(request) },
            canceller: canceller,
            ageGate: ageGate
        )
    }

    func register() {
        let registered: Bool
        if let registrationStandIn {
            registered = registrationStandIn()
        } else {
            registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { [weak self] task in
                MainActor.assumeIsolated {
                    self?.run(CalendarRefreshTaskHandle(task), photosOnly: false)
                }
            }
        }
        self.isRegistered = registered
        if self.photos != nil {
            self.photosProcessingRegistered = self.registrationStandIn?() ?? BGTaskScheduler.shared.register(
                forTaskWithIdentifier: Self.photosProcessingIdentifier, using: .main
            ) { [weak self] task in
                MainActor.assumeIsolated {
                    self?.run(CalendarRefreshTaskHandle(task), photosOnly: true)
                }
            }
        }
        self.syncProcessingRegistered = self.registrationStandIn?() ?? BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.syncProcessingIdentifier, using: .main
        ) { [weak self] task in
            MainActor.assumeIsolated {
                self?.runSyncProcessing(CalendarRefreshTaskHandle(task))
            }
        }
        if !registered {
            calendarRefreshLog.error("calendar refresh registration failed")
        }
    }

    @discardableResult
    func schedule() -> Task<Void, Never> {
        Task { @MainActor in
            await self.scheduleAsync()
        }
    }

    func scheduleAsync() async {
        guard self.ageGate.allowsActivity() else { return }
        await self.schedulePhotosProcessingIfNeededAsync()
        await self.scheduleSyncProcessingIfNeededAsync(earliestBeginDate: nil)
        await self.scheduleAppRefreshOnlyAsync()
    }

    func scheduleAppRefreshOnlyAsync() async {
        let wants = self.engine.wantsBackgroundRefresh
            || self.obsidianEngine?.wantsBackgroundRefresh == true
            || self.screenshotsEngine?.wantsBackgroundRefresh == true
            || self.foldersEngine?.wantsBackgroundRefresh == true
            || self.photos?.wantsRefresh() == true
        guard wants, self.ageGate.allowsActivity(), self.isRegistered else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: Self.interval)
        do {
            try await self.asyncSubmitter(request)
        } catch {
            calendarRefreshLog.notice("calendar refresh not scheduled: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    func schedulePhotosProcessingIfNeededAsync() async {
        guard self.ageGate.allowsActivity(),
              self.photosProcessingRegistered,
              let photos = self.photos,
              photos.wantsRefresh(),
              photos.hasBacklog()
        else { return }
        let processing = BGProcessingTaskRequest(identifier: Self.photosProcessingIdentifier)
        processing.requiresNetworkConnectivity = true
        processing.earliestBeginDate = photos.nextProcessingEarliestDate()
        do {
            try await self.asyncSubmitter(processing)
        } catch {
            calendarRefreshLog.notice("photos processing not scheduled")
        }
    }

    /// FIFO-serialized scheduling for the singleton `app.solstone.swift.sync-processing` request.
    /// Re-evaluates live `canSync`/`hasBacklog`/`isBootstrapped` inside the chained step so
    /// overlapping callers never race or cancel a newer valid submission, and never cancels a
    /// pending task before cold-launch transfer bootstrap completes.
    func scheduleSyncProcessingIfNeededAsync(
        earliestBeginDate: Date? = nil,
        forceRescheduleIfUnbootstrapped: Bool = false
    ) async {
        let prior = self.syncScheduleTask
        let next = Task { @MainActor [weak self] in
            await prior?.value
            await self?.performSyncProcessingSchedule(
                earliestBeginDate: earliestBeginDate,
                forceRescheduleIfUnbootstrapped: forceRescheduleIfUnbootstrapped
            )
        }
        self.syncScheduleTask = next
        await next.value
    }

    private func performSyncProcessingSchedule(
        earliestBeginDate: Date?,
        forceRescheduleIfUnbootstrapped: Bool
    ) async {
        guard self.ageGate.allowsActivity(),
              self.syncProcessingRegistered,
              let sync = self.sync
        else { return }
        if !sync.canSync() {
            self.canceller(Self.syncProcessingIdentifier)
            return
        }
        if sync.hasBacklog() || (forceRescheduleIfUnbootstrapped && !sync.isBootstrapped()) {
            let processing = BGProcessingTaskRequest(identifier: Self.syncProcessingIdentifier)
            processing.requiresNetworkConnectivity = true
            processing.requiresExternalPower = false
            processing.earliestBeginDate = earliestBeginDate
            do {
                try await self.asyncSubmitter(processing)
            } catch {
                calendarRefreshLog.notice("sync processing not scheduled: \(String(describing: type(of: error)), privacy: .public)")
            }
        } else if sync.isBootstrapped() {
            self.canceller(Self.syncProcessingIdentifier)
        }
    }

    func runForTesting(
        photosOnly: Bool = false,
        setExpiration: ((@escaping @Sendable () -> Void) -> Void)? = nil
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let box = TestTaskCompletionBox(continuation)
            self.run(
                onComplete: { ok in box.finish(ok) },
                setExpiration: setExpiration ?? { _ in },
                photosOnly: photosOnly
            )
        }
    }

    func runSyncProcessingForTesting(
        setExpiration: ((@escaping @Sendable () -> Void) -> Void)? = nil
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let box = TestTaskCompletionBox(continuation)
            self.runSyncProcessing(
                onComplete: { ok in box.finish(ok) },
                setExpiration: setExpiration ?? { _ in }
            )
        }
    }

    private func run(_ handle: CalendarRefreshTaskHandle, photosOnly: Bool = false) {
        self.run(
            onComplete: { handle.complete(success: $0) },
            setExpiration: { handle.setExpirationHandler($0) },
            photosOnly: photosOnly
        )
    }

    private func runSyncProcessing(_ handle: CalendarRefreshTaskHandle) {
        self.runSyncProcessing(
            onComplete: { handle.complete(success: $0) },
            setExpiration: { handle.setExpirationHandler($0) }
        )
    }

    private func runSyncProcessing(
        onComplete: @escaping @MainActor (Bool) -> Void,
        setExpiration: (@escaping @Sendable () -> Void) -> Void
    ) {
        guard self.ageGate.allowsActivity(), let sync = self.sync else {
            onComplete(false)
            return
        }
        let grant = UUID()
        let expirationState = ExpirationBox()
        let work = Task { @MainActor in
            await sync.bootstrap()
            guard !expirationState.isExpired, !Task.isCancelled else { return }
            guard sync.canSync(), sync.hasBacklog() else {
                await self.scheduleSyncProcessingIfNeededAsync(earliestBeginDate: nil)
                if expirationState.claimWorkCompletion() {
                    onComplete(true)
                }
                return
            }
            var drained = false
            let acquired = await sync.ledger.acquire(grant: grant)
            if acquired, !expirationState.isExpired, !Task.isCancelled {
                drained = await sync.drainLoop()
            }
            await sync.ledger.release(grant: grant)
            guard !expirationState.isExpired else { return }
            if !drained && sync.canSync() && sync.hasBacklog() {
                await self.scheduleSyncProcessingIfNeededAsync(
                    earliestBeginDate: Date(timeIntervalSinceNow: Self.syncProcessingRetryDelay)
                )
            } else {
                await self.scheduleSyncProcessingIfNeededAsync(earliestBeginDate: nil)
            }
            if expirationState.claimWorkCompletion() {
                onComplete(drained && !Task.isCancelled)
            }
        }
        let reasons = sync.ledger.reasons
        setExpiration {
            // On this thread, before iOS gets it back.
            reasons.end(grant)
            guard expirationState.markExpired() else { return }
            work.cancel()
            Task { @MainActor in
                await sync.ledger.release(grant: grant)
                // iOS already consumed the pending `sync-processing` request when launching this
                // handler: if expiration fires during cold-wake bootstrap (before the spool is
                // loaded), fail closed by rescheduling rather than silently dropping the retry.
                if sync.canSync() && (!sync.isBootstrapped() || sync.hasBacklog()) {
                    await self.scheduleSyncProcessingIfNeededAsync(
                        earliestBeginDate: Date(timeIntervalSinceNow: Self.syncProcessingRetryDelay),
                        forceRescheduleIfUnbootstrapped: true
                    )
                }
                onComplete(false)
            }
        }
    }

    private func run(
        onComplete: @escaping @MainActor (Bool) -> Void,
        setExpiration: (@escaping @Sendable () -> Void) -> Void,
        photosOnly: Bool = false
    ) {
        // Stopped or held by the launch check: the sources read nothing and nothing is staged.
        guard self.ageGate.allowsActivity() else {
            onComplete(false)
            return
        }
        let engine = self.engine
        let obsidianEngine = self.obsidianEngine
        let screenshotsEngine = self.screenshotsEngine
        let foldersEngine = self.foldersEngine
        let photos = self.photos
        let sync = self.sync
        let photoGrant = UUID()
        let refreshGrant = UUID()
        let photoSlot = PhotoTaskSlot()
        let expirationState = ExpirationBox()

        let work = Task { @MainActor in
            if photosOnly {
                self.finishOwedNewPairing()
                let photoTask = Task { @MainActor in
                    await photos?.run(grant: photoGrant, allowLargeRescan: true) ?? true
                }
                photoSlot.task = photoTask
                let succeeded = await withTaskCancellationHandler {
                    await photoTask.value
                } onCancel: {
                    photoTask.cancel()
                }
                await photos?.end(grant: photoGrant)
                guard !expirationState.isExpired else { return }
                await self.schedulePhotosProcessingIfNeededAsync()
                if expirationState.claimWorkCompletion() {
                    onComplete(succeeded && !Task.isCancelled)
                }
                return
            }

            await self.scheduleAppRefreshOnlyAsync()
            guard !expirationState.isExpired, !Task.isCancelled else { return }

            await sync?.bootstrap()
            guard !expirationState.isExpired, !Task.isCancelled else { return }

            let wantsNonPhotoRefresh = engine.wantsBackgroundRefresh
                || obsidianEngine?.wantsBackgroundRefresh == true
                || screenshotsEngine?.wantsBackgroundRefresh == true
                || foldersEngine?.wantsBackgroundRefresh == true
            let shouldAcquireRefreshTunnel = sync?.canSync() == true
                && (wantsNonPhotoRefresh || sync?.hasBacklog() == true)
            var acquiredRefreshTunnel = false
            if shouldAcquireRefreshTunnel, let sync {
                acquiredRefreshTunnel = await sync.ledger.acquire(grant: refreshGrant)
                guard !expirationState.isExpired, !Task.isCancelled else {
                    await sync.ledger.release(grant: refreshGrant)
                    return
                }
            }

            // Photos shares the time grant alongside the other sources rather than waiting behind
            // a folder scan, and reuses the shared ledger's verified epoch when connected.
            let photoTask = Task { @MainActor in
                await photos?.run(grant: photoGrant, allowLargeRescan: false) ?? true
            }
            photoSlot.task = photoTask

            let calChecked = await engine.backgroundRefresh()
            let obsChecked = await obsidianEngine?.backgroundRefresh() ?? true
            let shotChecked = await screenshotsEngine?.backgroundRefresh() ?? true
            let foldersChecked = await foldersEngine?.backgroundRefresh() ?? true
            let photosSucceeded = await withTaskCancellationHandler {
                await photoTask.value
            } onCancel: {
                photoTask.cancel()
            }

            if acquiredRefreshTunnel, !expirationState.isExpired, !Task.isCancelled, let sync, sync.hasBacklog() {
                _ = await sync.drainLoop()
            }

            await photos?.end(grant: photoGrant)
            if shouldAcquireRefreshTunnel, let sync {
                await sync.ledger.release(grant: refreshGrant)
            }
            guard !expirationState.isExpired else { return }
            await self.schedulePhotosProcessingIfNeededAsync()
            await self.scheduleSyncProcessingIfNeededAsync(earliestBeginDate: nil)
            let checked = calChecked && obsChecked && shotChecked && foldersChecked && photosSucceeded
            if expirationState.claimWorkCompletion() {
                onComplete(checked && !Task.isCancelled)
            }
        }
        let photoReasons = photos?.reasons
        let refreshReasons = sync?.ledger.reasons
        setExpiration {
            // On this thread, before iOS gets it back.
            photoReasons?.end(photoGrant)
            refreshReasons?.end(refreshGrant)
            guard expirationState.markExpired() else { return }
            work.cancel()
            Task { @MainActor in
                photoSlot.task?.cancel()
                await photos?.end(grant: photoGrant)
                if !photosOnly, let sync {
                    await sync.ledger.release(grant: refreshGrant)
                }
                await self.schedulePhotosProcessingIfNeededAsync()
                if !photosOnly, let sync, sync.isBootstrapped(), sync.canSync(), sync.hasBacklog() {
                    await self.scheduleSyncProcessingIfNeededAsync(earliestBeginDate: nil)
                }
                onComplete(false)
            }
        }
    }
}

/// A Photos copy needs a live journal connection during the time iOS grants.
@MainActor
final class PhotosRefreshOpportunity {
    let wantsRefresh: () -> Bool
    let hasBacklog: () -> Bool
    let nextProcessingEarliestDate: () -> Date?
    private let connectWithGrant: (UUID) async -> Bool
    let deliver: (Bool) async -> Bool
    private let releaseWithGrant: (UUID) async -> Void
    /// Those of the ledger its grants come from. Nil without one.
    nonisolated let reasons: GrantReasons?
    private var activeGrant: UUID?
    private var inFlightRelease: (grant: UUID, task: Task<Void, Never>)?
    var isUsingTunnel: Bool { self.activeGrant != nil }

    init(
        wantsRefresh: @escaping () -> Bool,
        hasBacklog: @escaping () -> Bool = { false },
        nextProcessingEarliestDate: @escaping () -> Date? = { nil },
        connect: @escaping () async -> Bool,
        deliver: @escaping () async -> Bool,
        release: @escaping () async -> Void
    ) {
        self.wantsRefresh = wantsRefresh
        self.hasBacklog = hasBacklog
        self.nextProcessingEarliestDate = nextProcessingEarliestDate
        self.connectWithGrant = { _ in await connect() }
        self.deliver = { _ in await deliver() }
        self.releaseWithGrant = { _ in await release() }
        self.reasons = nil
    }

    init(
        wantsRefresh: @escaping () -> Bool,
        hasBacklog: @escaping () -> Bool = { false },
        nextProcessingEarliestDate: @escaping () -> Date? = { nil },
        connect: @escaping () async -> Bool,
        deliverWithMode: @escaping (Bool) async -> Bool,
        release: @escaping () async -> Void
    ) {
        self.wantsRefresh = wantsRefresh
        self.hasBacklog = hasBacklog
        self.nextProcessingEarliestDate = nextProcessingEarliestDate
        self.connectWithGrant = { _ in await connect() }
        self.deliver = deliverWithMode
        self.releaseWithGrant = { _ in await release() }
        self.reasons = nil
    }

    private init(
        wantsRefresh: @escaping () -> Bool,
        hasBacklog: @escaping () -> Bool,
        nextProcessingEarliestDate: @escaping () -> Date?,
        connectWithGrant: @escaping (UUID) async -> Bool,
        deliverWithMode: @escaping (Bool) async -> Bool,
        releaseWithGrant: @escaping (UUID) async -> Void,
        reasons: GrantReasons
    ) {
        self.wantsRefresh = wantsRefresh
        self.hasBacklog = hasBacklog
        self.nextProcessingEarliestDate = nextProcessingEarliestDate
        self.connectWithGrant = connectWithGrant
        self.deliver = deliverWithMode
        self.releaseWithGrant = releaseWithGrant
        self.reasons = reasons
    }

    func run(grant: UUID, allowLargeRescan: Bool = true) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard self.wantsRefresh(), self.activeGrant == nil else { return true }
        self.activeGrant = grant
        var success = false
        if await self.connectWithGrant(grant), self.activeGrant == grant, !Task.isCancelled, self.wantsRefresh() {
            success = await self.deliver(allowLargeRescan)
        }
        return success && !Task.isCancelled
    }

    func end(grant: UUID) async {
        guard self.activeGrant == grant else {
            if let existing = self.inFlightRelease, existing.grant == grant {
                await existing.task.value
            }
            return
        }
        self.activeGrant = nil
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.releaseWithGrant(grant)
        }
        self.inFlightRelease = (grant: grant, task: task)
        await task.value
        if self.inFlightRelease?.grant == grant {
            self.inFlightRelease = nil
        }
    }

    static func make(
        tunnel: TunnelManager,
        wantsRefresh: @escaping () -> Bool,
        hasBacklog: @escaping () -> Bool = { false },
        nextProcessingEarliestDate: @escaping () -> Date? = { nil },
        deliverWithMode: @escaping (Bool) async -> Bool,
        ledger: BackgroundTunnelGrantLedger? = nil,
        isInBackground: @escaping @MainActor () -> Bool = {
            ObserverBackgroundTunnelCoordinator.applicationScenePhase() == .background
        }
    ) -> PhotosRefreshOpportunity {
        let effectiveLedger = ledger ?? BackgroundTunnelGrantLedger.make(
            tunnel: tunnel,
            isInBackground: isInBackground,
            isOtherSustainerActive: { [weak tunnel] in
                tunnel?.isBackgroundAutoReconnectAllowed() ?? false
            }
        )
        return PhotosRefreshOpportunity(
            wantsRefresh: wantsRefresh,
            hasBacklog: hasBacklog,
            nextProcessingEarliestDate: nextProcessingEarliestDate,
            connectWithGrant: { grant in
                await effectiveLedger.acquire(grant: grant)
            },
            deliverWithMode: deliverWithMode,
            releaseWithGrant: { grant in
                await effectiveLedger.release(grant: grant)
            },
            reasons: effectiveLedger.reasons
        )
    }
}

/// Atomic single-owner completion state shared safely between a `@Sendable` OS expiration
/// callback and `@MainActor` work under Swift 6 strict concurrency.
private nonisolated final class ExpirationBox: Sendable {
    private struct State {
        var expired = false
        var completed = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var isExpired: Bool {
        self.lock.withLock { $0.expired }
    }

    /// Marks the task expired and returns `true` only if neither work nor an earlier expiration
    /// has already claimed completion.
    func markExpired() -> Bool {
        self.lock.withLock { state in
            guard !state.expired, !state.completed else { return false }
            state.expired = true
            state.completed = true
            return true
        }
    }

    /// Claims normal completion for `work`; returns `false` if expiration already took ownership.
    func claimWorkCompletion() -> Bool {
        self.lock.withLock { state in
            guard !state.expired, !state.completed else { return false }
            state.completed = true
            return true
        }
    }
}

@MainActor
private final class CalendarRefreshTaskHandle {
    private let task: BGTask
    private var completed = false

    init(_ task: BGTask) {
        self.task = task
    }

    func setExpirationHandler(_ handler: @escaping @Sendable () -> Void) {
        self.task.expirationHandler = handler
    }

    func complete(success: Bool) {
        guard !self.completed else { return }
        self.completed = true
        self.task.setTaskCompleted(success: success)
    }
}

@MainActor
private final class PhotoTaskSlot {
    var task: Task<Bool, Never>?
}

@MainActor
private final class TestTaskCompletionBox {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func finish(_ value: Bool) {
        guard let cont = self.continuation else { return }
        self.continuation = nil
        cont.resume(returning: value)
    }
}
