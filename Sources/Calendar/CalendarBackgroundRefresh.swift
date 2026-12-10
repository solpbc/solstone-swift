// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import BackgroundTasks
import Foundation
import os

nonisolated private let calendarRefreshLog = Logger(subsystem: "app.solstone.swift", category: "calendar")

/// Background refresh time for the calendar source. iOS never wakes an app when a calendar
/// changes; refresh time it grants is one more moment the source checks. Nothing is asked for
/// until the source is set up.
@MainActor
final class CalendarBackgroundRefresh {
    static let identifier = "app.solstone.swift.calendar-refresh"
    static let photosProcessingIdentifier = "app.solstone.swift.photos-processing"
    static let interval: TimeInterval = 60 * 60

    typealias Submitter = (BGTaskRequest) throws -> Void

    private let engine: CalendarSourceEngine
    var obsidianEngine: ObsidianSourceEngine? = nil
    var screenshotsEngine: ScreenshotsSourceEngine? = nil
    var foldersEngine: FoldersEngine? = nil
    var photos: PhotosRefreshOpportunity?
    /// Tests stand in for iOS's answer to registration; nil registers with iOS.
    private let registrationStandIn: (() -> Bool)?
    private let submitter: Submitter
    private let ageGate: AgeSignalGate
    /// iOS refuses, by raising, a request for a task this process never registered. A launch
    /// that skips registration (test modes do) must therefore never ask for refresh time.
    private(set) var isRegistered = false
    private var photosProcessingRegistered = false

    init(
        engine: CalendarSourceEngine,
        registrationStandIn: (() -> Bool)? = nil,
        submitter: @escaping Submitter = { try BGTaskScheduler.shared.submit($0) },
        ageGate: AgeSignalGate = .live
    ) {
        self.ageGate = ageGate
        self.engine = engine
        self.registrationStandIn = registrationStandIn
        self.submitter = submitter
    }

    func register() {
        let registered: Bool
        if let registrationStandIn {
            registered = registrationStandIn()
        } else {
            registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { [weak self] task in
                MainActor.assumeIsolated {
                    self?.run(CalendarRefreshTaskHandle(task))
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
        if !registered {
            calendarRefreshLog.error("calendar refresh registration failed")
        }
    }

    func schedule() {
        let wants = self.engine.wantsBackgroundRefresh
            || self.obsidianEngine?.wantsBackgroundRefresh == true
            || self.screenshotsEngine?.wantsBackgroundRefresh == true
            || self.foldersEngine?.wantsBackgroundRefresh == true
            || self.photos?.wantsRefresh() == true
        guard wants, self.ageGate.allowsActivity() else { return }
        self.schedulePhotosProcessingIfNeeded()
        guard self.isRegistered else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: Self.interval)
        do {
            try self.submitter(request)
        } catch {
            calendarRefreshLog.notice("calendar refresh not scheduled: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    func schedulePhotosProcessingIfNeeded() {
        guard self.ageGate.allowsActivity(),
              self.photosProcessingRegistered,
              let photos = self.photos,
              photos.wantsRefresh(),
              photos.hasBacklog()
        else { return }
        let processing = BGProcessingTaskRequest(identifier: Self.photosProcessingIdentifier)
        processing.requiresNetworkConnectivity = true
        processing.earliestBeginDate = photos.nextProcessingEarliestDate()
        do { try self.submitter(processing) } catch {
            calendarRefreshLog.notice("photos processing not scheduled")
        }
    }

    func runForTesting(photosOnly: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            let box = TestTaskCompletionBox(continuation)
            self.run(
                onComplete: { ok in box.finish(ok) },
                setExpiration: { _ in },
                photosOnly: photosOnly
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
        self.schedule()
        let engine = self.engine
        let obsidianEngine = self.obsidianEngine
        let screenshotsEngine = self.screenshotsEngine
        let foldersEngine = self.foldersEngine
        let photos = self.photos
        let grant = UUID()
        let photoSlot = PhotoTaskSlot()
        let work = Task { @MainActor in
            // The other sources keep their existing order. Photos uses the same
            // time grant alongside them rather than waiting behind a folder scan.
            let photoTask = Task { @MainActor in
                let ok = await photos?.run(grant: grant, allowLargeRescan: photosOnly) ?? true
                if !photosOnly {
                    // Submit BGProcessingTask right away if this app-refresh grant discovered
                    // a backlog or deferred a large-library recovery scan, before sibling
                    // sources can run out the OS expiration window.
                    self.schedulePhotosProcessingIfNeeded()
                }
                return ok
            }
            photoSlot.task = photoTask
            if photosOnly {
                let succeeded = await withTaskCancellationHandler {
                    await photoTask.value
                } onCancel: {
                    photoTask.cancel()
                }
                await photos?.end(grant: grant)
                onComplete(succeeded && !Task.isCancelled)
                return
            }
            let calChecked = await engine.backgroundRefresh()
            let obsChecked = await obsidianEngine?.backgroundRefresh() ?? true
            let shotChecked = await screenshotsEngine?.backgroundRefresh() ?? true
            let foldersChecked = await foldersEngine?.backgroundRefresh() ?? true
            let photosSucceeded = await withTaskCancellationHandler {
                await photoTask.value
            } onCancel: {
                photoTask.cancel()
            }
            // Other sources can use the same connection until the whole grant ends.
            await photos?.end(grant: grant)
            let checked = calChecked && obsChecked && shotChecked && foldersChecked && photosSucceeded
            onComplete(checked && !Task.isCancelled)
        }
        setExpiration {
            work.cancel()
            Task { @MainActor in
                photoSlot.task?.cancel()
                await photos?.end(grant: grant)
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
    let connect: () async -> Bool
    let deliver: (Bool) async -> Bool
    let release: () async -> Void
    private var activeGrant: UUID?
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
        self.connect = connect
        self.deliver = { _ in await deliver() }
        self.release = release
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
        self.connect = connect
        self.deliver = deliverWithMode
        self.release = release
    }

    func run(grant: UUID, allowLargeRescan: Bool = true) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard self.wantsRefresh(), self.activeGrant == nil else { return true }
        self.activeGrant = grant
        var success = false
        if await self.connect(), self.activeGrant == grant, !Task.isCancelled, self.wantsRefresh() {
            success = await self.deliver(allowLargeRescan)
        }
        return success && !Task.isCancelled
    }

    func end(grant: UUID) async {
        guard self.activeGrant == grant else { return }
        self.activeGrant = nil
        await self.release()
    }

    static func make(
        tunnel: TunnelManager,
        wantsRefresh: @escaping () -> Bool,
        hasBacklog: @escaping () -> Bool = { false },
        nextProcessingEarliestDate: @escaping () -> Date? = { nil },
        deliverWithMode: @escaping (Bool) async -> Bool,
        isInBackground: @escaping @MainActor () -> Bool = {
            ObserverBackgroundTunnelCoordinator.applicationScenePhase() == .background
        }
    ) -> PhotosRefreshOpportunity {
        var ownsConnection = false
        return PhotosRefreshOpportunity(
            wantsRefresh: wantsRefresh,
            hasBacklog: hasBacklog,
            nextProcessingEarliestDate: nextProcessingEarliestDate,
            connect: { [weak tunnel] in
                ownsConnection = false
                guard let tunnel else { return false }
                return await tunnel.connectForSourceRefresh(onStartDial: {
                    ownsConnection = true
                })
            },
            deliverWithMode: deliverWithMode,
            release: { [weak tunnel] in
                let owned = ownsConnection
                ownsConnection = false
                guard owned, let tunnel, isInBackground(),
                      !tunnel.isBackgroundAutoReconnectAllowed() else { return }
                tunnel.cancelConnect()
                tunnel.cancelReconnect()
                tunnel.stopNetworkMonitoring()
                await tunnel.disconnect()
            }
        )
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
