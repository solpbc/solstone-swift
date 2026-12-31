// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import ActivityKit
import Foundation
import UserNotifications
import os

nonisolated struct ObserverActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        let startedAt: Date
        let mode: String
        /// We closed the card ahead of iOS's limit while audio was on. Optional, so a card an earlier version
        /// made still decodes.
        var closedWhileOn: Bool?
    }

    let sessionID: String
}

/// What the card shows, wherever it is drawn.
nonisolated enum ObserverActivityPresentation: Equatable, Sendable {
    case live
    /// We closed the card and audio went on. It can't be changed after that, so it says nothing about audio now.
    case closedWhileOn
    case ended

    init(state: ObserverActivityAttributes.ContentState, isStale: Bool) {
        if state.closedWhileOn == true {
            self = .closedWhileOn
        } else {
            self = isStale ? .ended : .live
        }
    }
}

nonisolated struct ObserverLiveActivityCutoffPolicy: Sendable {
    let maximumActivityDuration: Duration
    let warningLeadTime: Duration
    /// How long after our cutoff iOS may call a card stale. Room for our own last content to arrive first.
    var staleGrace: Duration = .seconds(300)
    let skipWarningWhenNotificationsAreUnavailable: Bool

    static let `default` = Self(
        maximumActivityDuration: .seconds(27_000),
        warningLeadTime: .seconds(900),
        skipWarningWhenNotificationsAreUnavailable: true
    )
}

/// Who ended the activity, which is what decides whether its card lingers.
///
/// 🔴 **These are two different events and one dismissal policy cannot serve both.** Treating
/// them as one shipped a real defect: an owner toggled audio off and a card stayed on their
/// Lock Screen advertising a session that was over.
///
/// - ``owner``: the owner turned capture off. They performed the action, so removing the card
///   hides nothing — leaving it is noise that contradicts what they just did.
/// - ``system``: the app ended it on its own schedule ahead of the platform's eight-hour
///   ceiling, or it failed. The owner did **not** ask, so the terminal state has to stay
///   readable. This is the case the trust canon is protecting, and it keeps `.default`.
nonisolated enum ObserverActivityEndReason: Equatable, Sendable {
    case owner
    case system

    var dismissalPolicy: ActivityUIDismissalPolicy {
        switch self {
        case .owner: .immediate
        case .system: .default
        }
    }
}

@MainActor
protocol ObserverLiveActivityPort {
    func request(
        attributes: ObserverActivityAttributes,
        content: ActivityContent<ObserverActivityAttributes.ContentState>
    ) throws -> String
    func isLive(_ id: String) -> Bool
    @discardableResult
    func end(
        sessionID: String, cardID: String?, staleDate: Date,
        reason: ObserverActivityEndReason, closedWhileOn: Bool
    ) async -> Bool
    func endAll(staleDate: Date, reason: ObserverActivityEndReason) async
}

nonisolated protocol ObserverLiveActivityWarningScheduling: Sendable {
    func isAuthorizedForAlerts() async -> Bool
    func scheduleWarning(for cardID: String) async
}

nonisolated enum ObserverLiveActivityWarningNotification {
    static let categoryIdentifier = "SOLSTONE_OBSERVER_ACTIVITY_REARM"
    static let cardKey = "observerActivityID"

    static func request(for cardID: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = AppStrings.ios_observer_title()
        content.body = AppStrings.ios_observer_body()
        content.categoryIdentifier = Self.categoryIdentifier
        content.userInfo = [Self.cardKey: cardID]
        return UNNotificationRequest(
            identifier: "observer-live-activity-warning-\(cardID)", content: content, trigger: nil
        )
    }
}

nonisolated struct SystemObserverLiveActivityPort: ObserverLiveActivityPort, Sendable {
    private typealias Card = Activity<ObserverActivityAttributes>

    func request(
        attributes: ObserverActivityAttributes,
        content: ActivityContent<ObserverActivityAttributes.ContentState>
    ) throws -> String {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            throw ObserverLiveActivityPortError.unavailable
        }
        return try Card.request(attributes: attributes, content: content).id
    }

    func isLive(_ id: String) -> Bool {
        Card.activities.contains { $0.id == id && $0.activityState == .active }
    }

    @concurrent
    nonisolated func end(
        sessionID: String, cardID: String?, staleDate: Date,
        reason: ObserverActivityEndReason, closedWhileOn: Bool
    ) async -> Bool {
        guard let activity = Card.activities.first(where: {
            $0.attributes.sessionID == sessionID && (cardID == nil || $0.id == cardID)
        }) else { return false }
        var state = activity.content.state
        state.closedWhileOn = closedWhileOn ? true : nil
        let content = ActivityContent(state: state, staleDate: staleDate)
        // A warning may already have gone out when the owner swipes. Check again at the close.
        if closedWhileOn, activity.activityState != .active { return false }
        await activity.end(content, dismissalPolicy: reason.dismissalPolicy)
        return true
    }

    @concurrent
    nonisolated func endAll(staleDate: Date, reason: ObserverActivityEndReason) async {
        for activity in Activity<ObserverActivityAttributes>.activities {
            let content = ActivityContent(state: activity.content.state, staleDate: staleDate)
            await activity.end(content, dismissalPolicy: reason.dismissalPolicy)
        }
    }
}

actor SystemObserverLiveActivityWarningScheduler: ObserverLiveActivityWarningScheduling {
    private let center = UNUserNotificationCenter.current()
    private let log = Logger(subsystem: "app.solstone.swift", category: "liveactivity")

    func isAuthorizedForAlerts() async -> Bool {
        let settings = await self.center.notificationSettings()
        return Self.allowsWarning(settings.authorizationStatus)
    }

    nonisolated static func allowsWarning(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .ephemeral, .provisional:
            true
        case .denied, .notDetermined:
            false
        @unknown default:
            false
        }
    }

    func scheduleWarning(for cardID: String) async {
        let request = ObserverLiveActivityWarningNotification.request(for: cardID)
        do {
            try await self.center.add(request)
        } catch {
            self.log.error("observer live activity warning schedule failed: \(String(describing: error), privacy: .public)")
        }
    }
}

private enum ObserverLiveActivityPortError: Error {
    case unavailable
}

@MainActor
protocol ObserverLiveActivitying: AnyObject {
    func start(mode: ObserverMode, sessionID: UUID, startedAt: Date) async
    func recover(sessionID: UUID, warningID: String?, stillActive: () -> Bool) async
    func end(sessionID: UUID, reason: ObserverActivityEndReason) async
    func endAll() async
}

@MainActor
final class ObserverLiveActivity: ObserverLiveActivitying {
    private struct Card {
        let id: String
        let state: ObserverActivityAttributes.ContentState
        let timer: Task<Void, Never>
        // A foreground event can arrive during end(). Join that same close, even if the
        // system later removes the closed card from its list.
        var cutoff: Task<Bool, Never>?
    }

    private let log = Logger(subsystem: "app.solstone.swift", category: "liveactivity")
    private let clock: any ObserverClock
    private let policy: ObserverLiveActivityCutoffPolicy
    private let port: any ObserverLiveActivityPort
    private let warningScheduler: any ObserverLiveActivityWarningScheduling
    private var sessionID: UUID?
    private var card: Card?

    init(
        clock: any ObserverClock = SystemObserverClock(),
        policy: ObserverLiveActivityCutoffPolicy = .default,
        port: any ObserverLiveActivityPort = SystemObserverLiveActivityPort(),
        warningScheduler: any ObserverLiveActivityWarningScheduling = SystemObserverLiveActivityWarningScheduler()
    ) {
        self.clock = clock
        self.policy = policy
        self.port = port
        self.warningScheduler = warningScheduler
    }

    func start(mode: ObserverMode, sessionID: UUID, startedAt: Date) async {
        self.clear()
        self.sessionID = sessionID
        await self.port.endAll(staleDate: self.clock.now(), reason: .owner)
        guard self.sessionID == sessionID else { return }
        self.install(sessionID: sessionID, state: .init(startedAt: startedAt, mode: mode.rawValue))
    }

    func recover(sessionID: UUID, warningID: String?, stillActive: () -> Bool = { true }) async {
        guard self.sessionID == sessionID, let card = self.card,
              warningID == nil || warningID == card.id else { return }

        if let cutoff = card.cutoff {
            guard await cutoff.value, self.card?.id == card.id, stillActive() else { return }
            self.install(sessionID: sessionID, state: card.state)
        } else {
            // Only an explicit tap can replace a live card. Keep its timer and Stop on failure.
            guard warningID != nil, stillActive(), self.port.isLive(card.id),
                  self.install(sessionID: sessionID, state: card.state) else { return }
            await self.port.end(sessionID: sessionID.uuidString, cardID: card.id,
                                staleDate: self.clock.now(), reason: .owner, closedWhileOn: false)
        }
    }

    func end(sessionID: UUID, reason: ObserverActivityEndReason) async {
        let cardID = self.sessionID == sessionID ? self.card?.id : nil
        if self.sessionID == sessionID { self.clear() }
        await self.port.end(sessionID: sessionID.uuidString, cardID: cardID,
                            staleDate: self.clock.now(), reason: reason, closedWhileOn: false)
    }

    func endAll() async {
        self.clear()
        await self.port.endAll(staleDate: self.clock.now(), reason: .owner)
    }

    private func clear() {
        self.card?.timer.cancel()
        self.card = nil
        self.sessionID = nil
    }

    // Activity.request is synchronous. Publish the new identity before yielding to
    // another scene, a notification response or a stop.
    @discardableResult
    private func install(sessionID: UUID, state: ObserverActivityAttributes.ContentState) -> Bool {
        let staleDate = self.clock.now().addingTimeInterval(
            Self.timeInterval(self.policy.maximumActivityDuration + self.policy.staleGrace)
        )
        do {
            let id = try self.port.request(
                attributes: ObserverActivityAttributes(sessionID: sessionID.uuidString),
                content: ActivityContent(state: state, staleDate: staleDate)
            )
            self.card?.timer.cancel()
            let timer = Task { [weak self] in
                guard let self else { return }
                await self.runCutoff(sessionID: sessionID, id: id)
            }
            self.card = Card(id: id, state: state, timer: timer)
            return true
        } catch {
            self.log.error("observer live activity start failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private func runCutoff(sessionID: UUID, id: String) async {
        do {
            try await self.clock.sleep(for: self.policy.maximumActivityDuration - self.policy.warningLeadTime)
            guard self.card?.id == id else { return }
            let authorized = self.policy.skipWarningWhenNotificationsAreUnavailable
                ? await self.warningScheduler.isAuthorizedForAlerts() : true
            guard self.card?.id == id else { return }
            if authorized && self.port.isLive(id) {
                await self.warningScheduler.scheduleWarning(for: id)
            }
            try await self.clock.sleep(for: self.policy.warningLeadTime)
        } catch {
            return
        }
        guard self.card?.id == id else { return }
        self.card?.cutoff = Task {
            guard self.card?.id == id else { return false }
            return await self.port.end(sessionID: sessionID.uuidString, cardID: id,
                                       staleDate: self.clock.now(), reason: .system, closedWhileOn: true)
        }
    }

    nonisolated static func timeInterval(_ duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
}

nonisolated func observerModeLabel(for rawMode: String) -> String {
    AppStrings.ios_app_on()
}
