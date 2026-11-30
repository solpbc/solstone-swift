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
        if self.photosProcessingRegistered, self.photos?.wantsRefresh() == true, self.photos?.hasBacklog() == true {
            let processing = BGProcessingTaskRequest(identifier: Self.photosProcessingIdentifier)
            processing.requiresNetworkConnectivity = true
            do { try self.submitter(processing) } catch {
                calendarRefreshLog.notice("photos processing not scheduled")
            }
        }
        guard self.isRegistered else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: Self.interval)
        do {
            try self.submitter(request)
        } catch {
            calendarRefreshLog.notice("calendar refresh not scheduled: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    private func run(_ handle: CalendarRefreshTaskHandle, photosOnly: Bool = false) {
        // Stopped or held by the launch check: the sources read nothing and nothing is staged.
        guard self.ageGate.allowsActivity() else {
            handle.complete(success: false)
            return
        }
        self.schedule()
        let engine = self.engine
        let obsidianEngine = self.obsidianEngine
        let screenshotsEngine = self.screenshotsEngine
        let foldersEngine = self.foldersEngine
        let photos = self.photos
        let grant = UUID()
        let work = Task { @MainActor in
            // The other sources keep their existing order. Photos uses the same
            // time grant alongside them rather than waiting behind a folder scan.
            async let photoChecked = photos?.run(grant: grant) ?? true
            if photosOnly {
                let succeeded = await photoChecked
                await photos?.end(grant: grant)
                handle.complete(success: succeeded && !Task.isCancelled)
                return
            }
            let calChecked = await engine.backgroundRefresh()
            let obsChecked = await obsidianEngine?.backgroundRefresh() ?? true
            let shotChecked = await screenshotsEngine?.backgroundRefresh() ?? true
            let foldersChecked = await foldersEngine?.backgroundRefresh() ?? true
            let photosSucceeded = await photoChecked
            // Other sources can use the same connection until the whole grant ends.
            await photos?.end(grant: grant)
            let checked = calChecked && obsChecked && shotChecked && foldersChecked && photosSucceeded
            handle.complete(success: checked && !Task.isCancelled)
        }
        handle.setExpirationHandler {
            work.cancel()
            Task { @MainActor in
                await photos?.end(grant: grant)
                handle.complete(success: false)
            }
        }
    }
}

/// A Photos copy needs a live journal connection during the time iOS grants.
@MainActor
final class PhotosRefreshOpportunity {
    let wantsRefresh: () -> Bool
    let hasBacklog: () -> Bool
    let connect: () async -> Bool
    let deliver: () async -> Bool
    let release: () async -> Void
    private var activeGrant: UUID?
    var isUsingTunnel: Bool { self.activeGrant != nil }

    init(wantsRefresh: @escaping () -> Bool, hasBacklog: @escaping () -> Bool = { false }, connect: @escaping () async -> Bool,
         deliver: @escaping () async -> Bool, release: @escaping () async -> Void) {
        self.wantsRefresh = wantsRefresh
        self.hasBacklog = hasBacklog
        self.connect = connect
        self.deliver = deliver
        self.release = release
    }

    func run(grant: UUID) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard self.wantsRefresh(), self.activeGrant == nil else { return true }
        self.activeGrant = grant
        var success = false
        if await self.connect(), self.activeGrant == grant, !Task.isCancelled, self.wantsRefresh() {
            success = await self.deliver()
        }
        return success && !Task.isCancelled
    }

    func end(grant: UUID) async {
        guard self.activeGrant == grant else { return }
        self.activeGrant = nil
        await self.release()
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
