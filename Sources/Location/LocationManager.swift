// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreFoundation
import Foundation
import Observation
import os

private let locationLog = Logger(subsystem: "app.solstone.swift", category: "location")

nonisolated struct LocationSession: Equatable, Sendable {
    let sessionID: UUID
    let startedAt: Date
    let currentSegmentIndex: Int
    let elapsed: TimeInterval
}

nonisolated enum LocationError: Equatable, Sendable {
    case unavailable(reason: String)
    case capabilityInsufficient

    var message: String {
        switch self {
        case .unavailable(let reason):
            reason
        case .capabilityInsufficient:
            LocationVocabulary.downgradeBody(tierLabel: LocationTier.defaultTier.label)
        }
    }
}

nonisolated enum LocationState: Equatable, Sendable {
    case idle
    case starting
    case active(LocationSession)
    case stopping
    case error(LocationError)
}

nonisolated enum LocationRecovery: Sendable, Equatable {
    case openSettings
    case matchToAllowed(suggestedTier: LocationTier)
}

@MainActor
@Observable
final class LocationManager {
    static let alwaysAuthorizationResolutionInterval: Duration = .seconds(10)

    var state: LocationState = .idle {
        didSet {
            if case .error(let error) = self.state, oldValue != self.state {
                locationLog.error("location: needs attention: \(String(describing: error), privacy: .public)")
            }
        }
    }
    struct IncompleteChoice: Equatable {
        let tier: LocationTier?
        let paused: Bool?

        var reason: String {
            if tier != nil { return AppStrings.ios_location_pauseunknown() }
            if paused == true { return AppStrings.ios_location_pausedlevelunknown() }
            return AppStrings.ios_location_levelunknown()
        }
    }

    private(set) var incompleteChoice: IncompleteChoice?
    private(set) var tier: LocationTier
    private(set) var sunArcPresentationCoordinate: SunArcCoordinate?

    @ObservationIgnored private let provider: any LocationProviding
    @ObservationIgnored private let mobileSegmentEngine: MobileSegmentEngine
    @ObservationIgnored private let clock: any ObserverClock
    @ObservationIgnored private let defaults: UserDefaults?
    private var paused = false
    // First setup has no saved On until activation succeeds. A returning session already needs it.
    @ObservationIgnored private var requiresSavedOn: Bool
    @ObservationIgnored private var currentSessionID: UUID?
    @ObservationIgnored private var sessionStartedAt: Date?
    @ObservationIgnored private var currentSegmentIndex = 0
    @ObservationIgnored private var hasRequestedAlwaysForCurrentStart = false
    @ObservationIgnored private var alwaysDeclineWait: Task<Void, Never>?
    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0
    @ObservationIgnored private var isRefreshingForStart = false
    /// The last start or tier restart. They run one at a time, so one that was overtaken has undone itself
    /// before the next begins.
    @ObservationIgnored private var observationWork: Task<Void, Never>?
    @ObservationIgnored private var observationWorkInFlight = 0
    @ObservationIgnored private var activatingGeneration: UInt64?
    @ObservationIgnored private var stopWork: Task<Void, Never>?
    /// The tier the provider was last started with. It can differ from `tier` while a start is in progress.
    @ObservationIgnored private var observedTier: LocationTier?
    private var lastCapability: LocationCapability
    @ObservationIgnored private let ageGate: AgeSignalGate

    private enum Key {
        static let enabled = "location.enabled"
        static let paused = "location.paused"
        static let tier = "location.tier"
    }

    init(
        provider: any LocationProviding = LiveLocationProvider(),
        mobileSegmentEngine: MobileSegmentEngine,
        clock: any ObserverClock = SystemObserverClock(),
        defaults: UserDefaults? = UserDefaults(suiteName: AppGroupContainer.identifier),
        ageGate: AgeSignalGate = .live
    ) {
        self.ageGate = ageGate
        self.provider = provider
        self.mobileSegmentEngine = mobileSegmentEngine
        self.clock = clock
        self.defaults = defaults
        let saved = SavedChoice(defaults)
        self.tier = saved.tier ?? .defaultTier
        self.requiresSavedOn = saved.enabled == true
        self.paused = saved.enabled == true && saved.paused == true
        self.incompleteChoice = saved.incomplete
        self.lastCapability = provider.currentCapability()
        self.provider.onAuthorizationChanged = { [weak self] capability in
            Task { @MainActor [weak self] in
                await self?.handleAuthorizationChanged(capability)
            }
        }
        self.provider.onFix = { [weak self] fix in
            Task { @MainActor [weak self] in
                await self?.handleFix(fix)
            }
        }
        self.provider.onVisit = { [weak self] visit in
            Task { @MainActor [weak self] in
                await self?.handleVisit(visit)
            }
        }
        self.provider.onGap = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, await !self.holdIncompleteChoice() else { return }
                self.markGap()
            }
        }
        self.mobileSegmentEngine.onLocationStartFailed = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.endAfterFailedSegment()
            }
        }
    }

    var isEnabled: Bool { SavedChoice.boolean(Key.enabled, in: defaults) == true }

    var sourceState: SourceState {
        self.sourcePresentation.state
    }

    var sourceAttention: SourceAttention? {
        self.sourcePresentation.attention
    }

    var sourceAttentionLine: String? {
        self.sourcePresentation.attentionLine
    }

    var sharingGrant: LocationCapability {
        self.lastCapability
    }

    /// True only when active continuous live location updates (`.full` with `Always` + full accuracy)
    /// hold a live location assertion on background entry. `.balanced` (`[.visits, .significantChanges]`)
    /// relies on iOS waking the app on events rather than preventing suspension, so it must not claim
    /// background tunnel sustain.
    var isSustainingBackground: Bool {
        guard case .active = self.state else { return false }
        guard self.tier.modes.contains(.liveUpdates) else { return false }
        return self.tier.isSatisfied(by: self.effectiveCapability())
    }

    var recoveryActions: [LocationRecovery] {
        self.incompleteChoice == nil ? self.recoveryActions(for: self.effectiveCapability()) : []
    }

    /// A foreground transition checks for damage without retrying an ordinary stopped session.
    @discardableResult
    func holdIncompleteChoice() async -> Bool {
        let saved = SavedChoice(self.defaults)
        guard saved.incomplete != nil || (self.requiresSavedOn && saved.enabled != true) else { return false }
        self.requiresSavedOn = saved.enabled == true
        self.incompleteChoice = saved.incomplete
        self.paused = self.incompleteChoice?.paused == true
        self.beginStop(includingIdle: true)
        await self.stopWork?.value
        return true
    }

    /// Only the recovery form can commit a level. Its selection stays local until this tap.
    func confirmRecovery(tier: LocationTier) async {
        guard self.incompleteChoice != nil else { return }
        // A tap can beat the launch task. Drain inherited modes before starting a lighter level.
        self.beginStop(includingIdle: true)
        self.persistTier(tier)
        self.persistPaused(false)
        self.incompleteChoice = nil
        await self.start(tier: tier)
    }

    func start(tier: LocationTier) async {
        guard await !self.holdIncompleteChoice() else { return }
        switch self.state {
        case .idle, .error, .stopping:
            break
        case .starting, .active:
            locationLog.info("location: start skipped while active")
            return
        }

        self.lifecycleGeneration &+= 1
        let generation = self.lifecycleGeneration
        self.clearSunArcPresentationCoordinate()
        self.persistTier(tier)
        // Own the refresh while waiting for teardown too. A launch resume must not
        // supersede this explicit start and skip its permission request.
        self.isRefreshingForStart = true
        if let stopWork {
            await stopWork.value
            guard self.lifecycleGeneration == generation else { return }
        }
        self.paused = false
        self.state = .starting
        self.hasRequestedAlwaysForCurrentStart = false
        let capability = await self.provider.refreshServicesEnabled()
        if self.lifecycleGeneration == generation {
            self.isRefreshingForStart = false
        }
        self.lastCapability = capability
        guard self.lifecycleGeneration == generation, case .starting = self.state, !self.paused,
              await !self.holdIncompleteChoice() else {
            return
        }
        await self.advanceStartFlow(with: capability)
    }

    func stop() async {
        self.beginStop(includingIdle: false)
        await self.stopWork?.value
    }

    private func beginStop(includingIdle: Bool) {
        self.lifecycleGeneration &+= 1
        self.isRefreshingForStart = false
        self.clearSunArcPresentationCoordinate()
        switch self.state {
        case .idle:
            // A resume stays idle until it succeeds, and may already be observing.
            guard includingIdle || self.observationWorkInFlight > 0 else { return }
            self.state = .stopping
        case .starting, .active, .error:
            self.state = .stopping
        case .stopping:
            return
        }

        self.cancelTasks()
        let work = Task { @MainActor in
            await self.endObservation()
            self.resetRuntime()
            self.state = .idle
            self.stopWork = nil
        }
        self.stopWork = work
    }

    /// Ends system location monitoring a session left running, whatever this process's state:
    /// iOS keeps significant-change and visit monitoring across launches, and would otherwise
    /// keep waking an app the launch check has stopped or held.
    func haltSystemMonitoring() async {
        await self.stop()
        // A start made since then owns the provider now.
        guard !self.isStartingOrActive else { return }
        await self.provider.stopObservation()
        guard !self.isStartingOrActive else { return }
        await self.provider.endBackgroundSustain()
    }

    func pause() async {
        self.lifecycleGeneration &+= 1
        self.paused = true
        self.persistPaused(true)
        if self.incompleteChoice != nil {
            self.incompleteChoice = SavedChoice(self.defaults).incomplete
            await self.haltSystemMonitoring()
        } else {
            await self.stop()
        }
    }

    func resume() async {
        guard await !self.holdIncompleteChoice() else { return }
        self.paused = false
        self.persistPaused(false)
        await self.start(tier: self.tier)
    }

    func resumeIfEnabled() async {
        guard await !self.holdIncompleteChoice(), !self.isRefreshingForStart else { return }
        switch self.state {
        case .idle, .error:
            break
        case .starting:
            guard !self.isActivating else { return }
            self.lifecycleGeneration &+= 1
            let generation = self.lifecycleGeneration
            self.isRefreshingForStart = true
            let capability = await self.provider.refreshServicesEnabled()
            if self.lifecycleGeneration == generation {
                self.isRefreshingForStart = false
            }
            self.lastCapability = capability
            guard self.lifecycleGeneration == generation, case .starting = self.state, !self.paused,
                  await !self.holdIncompleteChoice() else {
                return
            }
            await self.advanceStartFlow(with: capability)
            return
        case .active:
            return
        case .stopping:
            let generation = self.lifecycleGeneration
            await self.stopWork?.value
            guard self.lifecycleGeneration == generation else { return }
        }

        let saved = SavedChoice(self.defaults)
        guard saved.enabled == true else {
            self.paused = false
            if self.defaults?.object(forKey: Key.enabled) != nil && saved.enabled == nil {
                await self.haltSystemMonitoring()
            } else {
                self.clearSunArcPresentationCoordinate()
                self.state = .idle
            }
            return
        }

        guard let tier = saved.tier, saved.paused == false else {
            self.paused = true
            self.clearSunArcPresentationCoordinate()
            self.state = .idle
            return
        }

        guard !self.isActivating else { return }
        self.lifecycleGeneration &+= 1
        let generation = self.lifecycleGeneration
        self.requiresSavedOn = true
        self.tier = tier
        self.paused = false
        let capability = await self.provider.refreshServicesEnabled()
        self.lastCapability = capability
        guard self.lifecycleGeneration == generation, await !self.holdIncompleteChoice() else { return }
        switch self.state {
        case .idle, .error:
            break
        case .starting, .active, .stopping:
            return
        }
        guard self.tier.isSatisfied(by: capability) else {
            self.clearSunArcPresentationCoordinate()
            self.state = .error(.capabilityInsufficient)
            return
        }
        await self.activateSessionIfAllowed(capability: capability)
    }

    func isAuthorizationSufficient(for tier: LocationTier) -> Bool {
        tier.isSatisfied(by: self.effectiveCapability())
    }

    @discardableResult
    func changeTier(_ tier: LocationTier) async -> Bool {
        guard await !self.holdIncompleteChoice() else { return false }
        self.persistTier(tier)
        switch self.state {
        case .active:
            if tier.isSatisfied(by: self.effectiveCapability()) {
                await self.restartObservationForCurrentTier()
            } else {
                self.clearSunArcPresentationCoordinate()
                self.markGap()
            }
            return false
        case .error:
            if tier.isSatisfied(by: self.effectiveCapability()) {
                self.state = .starting
                await self.activateSessionIfAllowed(capability: self.effectiveCapability())
                return true
            } else {
                return false
            }
        case .idle, .starting, .stopping:
            return false
        }
    }

    func matchToAllowed() async {
        guard await !self.holdIncompleteChoice() else { return }
        guard let suggested = LocationTier.matchToAllowed(for: self.effectiveCapability()) else { return }
        let generation = self.lifecycleGeneration
        let didActivate = await self.changeTier(suggested)
        guard self.lifecycleGeneration == generation else { return }
        if didActivate {
            // activation already ran, and advanceStartFlow would start again
            return
        }
        switch self.state {
        case .idle, .error, .starting:
            await self.advanceStartFlow(with: self.provider.currentCapability())
        case .active, .stopping:
            break
        }
    }
}

private extension LocationManager {
    var sourcePresentation: (state: SourceState, attention: SourceAttention?, attentionLine: String?) {
        if let choice = self.incompleteChoice {
            return (choice.paused == true ? .paused : .needsAttention,
                    SourceAttention(message: choice.reason), AppStrings.ios_location_incomplete())
        }
        switch self.state {
        case .idle:
            if self.paused {
                return (.paused, nil, nil)
            }
            // `location.enabled` is the owner's own record that they turned location on at
            // least once. Without it, `off` would report a choice nobody made.
            return self.isEnabled ? (.off, nil, nil) : (.readyToSetUp, nil, nil)
        case .starting:
            return (.enrolling, nil, nil)
        case .active:
            let mapped = locationSourceState(effective: self.effectiveCapability(), tier: self.tier, paused: self.paused)
            return (state: mapped.0, attention: mapped.1, attentionLine: mapped.2)
        case .stopping:
            return (.active, nil, nil)
        case .error(let error):
            let mapped = locationSourceState(effective: self.effectiveCapability(), tier: self.tier, paused: self.paused)
            let attention = mapped.1 ?? SourceAttention(message: error.message)
            // ⛔ A permission the owner DECLINED outright is not a fault. Without
            // `location.enabled` there is no evidence it was ever held, so there is nothing
            // to diagnose — they were asked and said no. ⚠ The attention message rides along
            // unchanged, and the detail screen draws its reason line and its recovery from
            // the capability rather than from this word, so the way back survives.
            //
            // 🔴 `.denied` ONLY, and the narrowness is the point. The other insufficient
            // capabilities are real faults that this must not swallow:
            //   · `.restricted` / `.servicesDisabled` — the device forbids it. The owner did
            //     not decline and CANNOT set it up, so `ready to set up` would be a lie.
            //   · a partial grant (`whenInUse` under an `always` tier, reduced accuracy under
            //     full) — the owner said YES, just not enough. They chose a tier and granted
            //     against it; the gap between the two is exactly what they need told.
            if case .capabilityInsufficient = error,
               case .denied = self.effectiveCapability(),
               !self.isEnabled {
                return (state: .readyToSetUp, attention: attention, attentionLine: nil)
            }
            return (state: .needsAttention, attention: attention, attentionLine: mapped.2 ?? LocationVocabulary.locationAttentionNotRunning)
        }
    }

    struct SavedChoice {
        let enabled: Bool?
        let paused: Bool?
        let tier: LocationTier?

        init(_ defaults: UserDefaults?) {
            self.enabled = Self.boolean(Key.enabled, in: defaults)
            self.paused = Self.boolean(Key.paused, in: defaults)
            self.tier = (defaults?.object(forKey: Key.tier) as? String).flatMap(LocationTier.init(rawValue:))
        }

        var incomplete: IncompleteChoice? {
            guard enabled == true, paused == nil || tier == nil else { return nil }
            return IncompleteChoice(tier: tier, paused: paused)
        }

        // UserDefaults.bool and a bridging cast to Bool both accept non-Boolean values.
        static func boolean(_ key: String, in defaults: UserDefaults?) -> Bool? {
            guard let value = defaults?.object(forKey: key) as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            return value.boolValue
        }
    }

    func persistTier(_ tier: LocationTier) {
        self.tier = tier
        self.defaults?.set(tier.rawValue, forKey: Key.tier)
    }

    func persistEnabled(_ enabled: Bool) {
        self.persistBoolean(enabled, forKey: Key.enabled)
    }

    func persistPaused(_ paused: Bool) {
        self.persistBoolean(paused, forKey: Key.paused)
    }

    private func persistBoolean(_ value: Bool, forKey key: String) {
        guard let defaults else { return }
        // An equal 0 or 1 can survive a write as a number. Replace only malformed values.
        if defaults.object(forKey: key) != nil, SavedChoice.boolean(key, in: defaults) == nil {
            defaults.removeObject(forKey: key)
        }
        defaults.set(value, forKey: key)
    }

    func effectiveCapability() -> LocationCapability {
        self.provider.currentCapability()
    }

    func handleAuthorizationChanged(_ capability: LocationCapability) async {
        self.lastCapability = capability
        guard await !self.holdIncompleteChoice() else { return }

        if case .active = self.state, !self.tier.isSatisfied(by: self.effectiveCapability()) {
            self.markGap()
            self.clearSunArcPresentationCoordinate()
            // Deliberately asymmetric: a re-grant while active does not re-begin sustain in this pass.
            await self.provider.endBackgroundSustain()
        }

        switch self.state {
        case .starting:
            if !self.isRefreshingForStart {
                await self.advanceStartFlow(with: capability)
            }
        case .error:
            if self.tier.isSatisfied(by: capability) {
                await self.activateSessionIfAllowed(capability: capability)
            }
        case .idle, .active, .stopping:
            break
        }
    }

    func advanceStartFlow(with capability: LocationCapability) async {
        switch capability {
        case .notDetermined:
            self.provider.requestWhenInUseAuthorization()
        case .servicesDisabled, .denied, .restricted:
            self.clearSunArcPresentationCoordinate()
            self.state = .error(.capabilityInsufficient)
        case .whenInUse:
            switch self.tier.requiredAuthorization {
            case .whenInUse:
                await self.activateSessionIfAllowed(capability: capability)
            case .always:
                if self.hasRequestedAlwaysForCurrentStart {
                    self.clearSunArcPresentationCoordinate()
                    self.state = .error(.capabilityInsufficient)
                } else {
                    self.hasRequestedAlwaysForCurrentStart = true
                    self.provider.requestAlwaysAuthorization()
                    self.alwaysDeclineWait?.cancel()
                    self.alwaysDeclineWait = nil
                    // Declining the Always upgrade in-place produces no authorization callback,
                    // so this bounded wait is the resolver for a stranded .starting state.
                    self.alwaysDeclineWait = Task { [weak self] in
                        try? await self?.clock.sleep(for: Self.alwaysAuthorizationResolutionInterval)
                        guard !Task.isCancelled else { return }
                        await self?.resolveAlwaysDeclineIfStillStranded()
                    }
                }
            }
        case .always:
            await self.activateSessionIfAllowed(capability: capability)
        }
    }

    func resolveAlwaysDeclineIfStillStranded() async {
        guard case .starting = self.state else { return }
        guard !self.tier.isSatisfied(by: self.effectiveCapability()) else { return }
        self.clearSunArcPresentationCoordinate()
        self.state = .error(.capabilityInsufficient)
    }

    var isStartingOrActive: Bool {
        switch self.state {
        case .starting, .active: true
        case .idle, .stopping, .error: self.observationWorkInFlight > 0
        }
    }

    var isActivating: Bool {
        self.activatingGeneration == self.lifecycleGeneration
    }

    /// The provider goes first, so location is off at once. Background time lasts until the segment is handed over.
    func endObservation() async {
        await self.provider.stopObservation()
        await self.mobileSegmentEngine.stopLocation()
        await self.provider.endBackgroundSustain()
    }

    /// The engine accepted location but could not open a segment to keep it in.
    func endAfterFailedSegment() async {
        guard case .active = self.state else { return }
        await self.stop()
        guard case .idle = self.state, !self.paused, self.observationWorkInFlight == 0 else { return }
        self.state = .error(.unavailable(reason: LocationVocabulary.locationAttentionNotRunning))
    }

    /// Runs `work` after any earlier start or restart, unless a newer start, stop, pause or halt arrives first.
    /// If one arrives while `work` runs, whatever it began is ended and the state is left to the newer intent.
    func runObservationWork(_ work: @escaping @MainActor (_ isCurrent: @MainActor () async -> Bool) async -> Void) async {
        let generation = self.lifecycleGeneration
        let previous = self.observationWork
        let task = Task { @MainActor in
            await previous?.value
            guard self.lifecycleGeneration == generation, await !self.holdIncompleteChoice() else { return }
            await work {
                guard self.lifecycleGeneration == generation else { return false }
                return await !self.holdIncompleteChoice()
            }
            if self.lifecycleGeneration != generation {
                await self.endObservation()
            }
        }
        self.observationWork = task
        self.observationWorkInFlight += 1
        await task.value
        self.observationWorkInFlight -= 1
        if self.observationWorkInFlight == 0 {
            self.observationWork = nil
        }
    }

    func activateSessionIfAllowed(capability: LocationCapability) async {
        guard !self.isActivating else { return }
        let generation = self.lifecycleGeneration
        self.activatingGeneration = generation
        await self.runObservationWork { isCurrent in
            await self.activateSession(capability: capability, isCurrent: isCurrent)
            if self.activatingGeneration == generation {
                self.activatingGeneration = nil
            }
        }
        // The owner may have picked another tier while this one was starting.
        if self.lifecycleGeneration == generation, case .active = self.state, self.observedTier != self.tier {
            await self.changeTier(self.tier)
        }
    }

    private func activateSession(capability: LocationCapability, isCurrent: @MainActor () async -> Bool) async {
        // Stopped or held by the launch check: no session, and no system monitoring left to
        // wake the app for one. The owner's choice to have location on is kept for later.
        guard self.ageGate.allowsActivity() else {
            await self.provider.stopObservation()
            guard await isCurrent() else { return }
            self.clearSunArcPresentationCoordinate()
            self.state = .idle
            return
        }
        let tier = self.tier
        guard tier.isSatisfied(by: capability) else {
            self.clearSunArcPresentationCoordinate()
            self.state = .error(.capabilityInsufficient)
            return
        }

        do {
            if tier.requiredAuthorization == .always {
                await self.provider.beginBackgroundSustain()
                guard await isCurrent() else { return }
            }
            guard self.tier.isSatisfied(by: self.effectiveCapability()) else {
                self.clearSunArcPresentationCoordinate()
                self.state = .error(.capabilityInsufficient)
                return
            }
            self.observedTier = tier
            try await self.provider.startObservation(modes: tier.modes)
            guard await isCurrent() else { return }
        } catch {
            guard await isCurrent() else { return }
            locationLog.error("location observation failed to start: \(String(describing: error), privacy: .public)")
            self.clearSunArcPresentationCoordinate()
            self.state = .error(.unavailable(reason: LocationVocabulary.locationAttentionNotRunning))
            return
        }

        guard self.tier.isSatisfied(by: self.effectiveCapability()) else {
            await self.provider.stopObservation()
            guard await isCurrent() else { return }
            self.clearSunArcPresentationCoordinate()
            self.state = .error(.capabilityInsufficient)
            return
        }

        do {
            try await self.mobileSegmentEngine.startLocation(tier: tier, accuracy: self.currentAccuracy())
            guard await isCurrent() else { return }
            guard self.tier.isSatisfied(by: self.effectiveCapability()) else {
                await self.provider.stopObservation()
                guard await isCurrent() else { return }
                self.clearSunArcPresentationCoordinate()
                self.state = .error(.capabilityInsufficient)
                return
            }
            let sessionID = UUID()
            let startedAt = self.clock.now()
            self.currentSessionID = sessionID
            self.sessionStartedAt = startedAt
            self.currentSegmentIndex = 0
            self.state = .active(LocationSession(
                sessionID: sessionID,
                startedAt: startedAt,
                currentSegmentIndex: 0,
                elapsed: 0
            ))
            self.persistEnabled(true)
            self.persistPaused(false)
            self.requiresSavedOn = self.defaults != nil
        } catch {
            guard await isCurrent() else { return }
            locationLog.error("location segment recording failed to start: \(String(describing: error), privacy: .public)")
            await self.provider.stopObservation()
            guard await isCurrent() else { return }
            self.clearSunArcPresentationCoordinate()
            self.state = .error(.unavailable(reason: LocationVocabulary.locationAttentionNotRunning))
        }
    }

    func restartObservationForCurrentTier() async {
        await self.runObservationWork { isCurrent in
            await self.restartObservation(isCurrent: isCurrent)
        }
    }

    private func restartObservation(isCurrent: @MainActor () async -> Bool) async {
        // The provider is about to be torn down and rebuilt for the new tier, so any
        // fix presented under the old tier is stale the instant `stopObservation()`
        // runs — clear before stop/start, not only on the error path below.
        self.clearSunArcPresentationCoordinate()
        await self.provider.stopObservation()
        guard await isCurrent() else { return }
        if self.tier.requiredAuthorization == .always {
            await self.provider.beginBackgroundSustain()
        } else {
            await self.provider.endBackgroundSustain()
        }
        guard await isCurrent() else { return }
        do {
            self.observedTier = self.tier
            try await self.provider.startObservation(modes: self.tier.modes)
            guard await isCurrent() else { return }
            self.mobileSegmentEngine.updateLocation(tier: self.tier, accuracy: self.currentAccuracy())
        } catch {
            guard await isCurrent() else { return }
            locationLog.error("location observation failed to restart: \(String(describing: error), privacy: .public)")
            self.clearSunArcPresentationCoordinate()
            self.state = .error(.unavailable(reason: LocationVocabulary.locationAttentionNotRunning))
        }
    }

    func updateActiveSessionElapsed(now: Date) async {
        guard case .active(let session) = self.state else { return }
        self.state = .active(LocationSession(
            sessionID: session.sessionID,
            startedAt: session.startedAt,
            currentSegmentIndex: self.currentSegmentIndex,
            elapsed: now.timeIntervalSince(session.startedAt)
        ))
    }

    func handleFix(_ fix: LocationFix) async {
        guard case .active = self.state, await !self.holdIncompleteChoice() else { return }
        self.updateSunArcPresentationCoordinate(SunArcCoordinate(latitude: fix.lat, longitude: fix.lon))
        self.mobileSegmentEngine.recordLocationFix(fix)
    }

    func handleVisit(_ visit: LocationVisit) async {
        guard case .active = self.state, await !self.holdIncompleteChoice() else { return }
        self.mobileSegmentEngine.recordLocationVisit(visit)
    }

    func markGap() {
        if case .active = self.state {
            self.mobileSegmentEngine.recordLocationGap()
        }
    }

    func recoveryActions(for capability: LocationCapability) -> [LocationRecovery] {
        if self.paused {
            return []
        }
        if self.tier.isSatisfied(by: capability) {
            return []
        }

        switch capability {
        case .restricted:
            return []
        case .denied, .servicesDisabled:
            return [.openSettings]
        case .notDetermined, .whenInUse, .always:
            if let suggested = LocationTier.matchToAllowed(for: capability) {
                return [.openSettings, .matchToAllowed(suggestedTier: suggested)]
            }
            return [.openSettings]
        }
    }

    func currentAccuracy() -> LocationAccuracy {
        switch self.provider.currentCapability() {
        case .whenInUse(let accuracy), .always(let accuracy):
            accuracy
        case .notDetermined, .servicesDisabled, .denied, .restricted:
            .reduced
        }
    }

    func cancelTasks() {
        self.alwaysDeclineWait?.cancel()
        self.alwaysDeclineWait = nil
    }

    func updateSunArcPresentationCoordinate(_ next: SunArcCoordinate?) {
        guard SunArcCoordinate.shouldUpdatePresentation(
            from: self.sunArcPresentationCoordinate,
            to: next
        ) else { return }
        self.sunArcPresentationCoordinate = next
    }

    func clearSunArcPresentationCoordinate() {
        self.updateSunArcPresentationCoordinate(nil)
    }

    func resetRuntime() {
        self.clearSunArcPresentationCoordinate()
        self.alwaysDeclineWait?.cancel()
        self.alwaysDeclineWait = nil
        self.currentSessionID = nil
        self.sessionStartedAt = nil
        self.currentSegmentIndex = 0
        self.hasRequestedAlwaysForCurrentStart = false
    }
}
