// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import Foundation
import Observation

nonisolated enum GlowStartMode: String, Codable, AppEnum, Sendable {
    case voice
    case keyboard

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(
            name: LocalizedStringResource("m696f732e696e74656e74732e676c6f776d6f6465", table: "Localizable")
        )
    }

    static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
        [
            .voice: DisplayRepresentation(
                title: LocalizedStringResource("m696f732e696e74656e74732e676c6f776d6f64652e766f696365", table: "Localizable")
            ),
            .keyboard: DisplayRepresentation(
                title: LocalizedStringResource("m696f732e696e74656e74732e676c6f776d6f64652e6b6579626f617264", table: "Localizable")
            ),
        ]
    }
}

nonisolated enum GlowShortcutError: Error, Equatable, CustomLocalizedStringResourceConvertible, Sendable {
    case journalNotConnected
    case notReady

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .journalNotConnected:
            AppStrings.ios_intents_connectajournal_resource()
        case .notReady:
            AppStrings.ios_glow_state_notready_resource()
        }
    }
}

@MainActor
protocol GlowShortcutOpening: AnyObject, Sendable {
    func requestOpen(mode: GlowStartMode) async throws
}

@MainActor
enum GlowShortcutDependencyRegistrationWitness {
    private(set) static var registrationCount = 0
    private(set) static var registeredIdentifier: ObjectIdentifier?
    private(set) static var resolvedIdentifier: ObjectIdentifier?

    static func recordRegistration(of opener: any GlowShortcutOpening) {
        self.registrationCount += 1
        self.registeredIdentifier = ObjectIdentifier(opener)
    }

    static func recordResolution(of opener: any GlowShortcutOpening) {
        self.resolvedIdentifier = ObjectIdentifier(opener)
    }
}

@MainActor
@Observable
final class PendingGlowOpenState {
    struct Request: Equatable, Identifiable, Sendable {
        let id: UUID
        let mode: GlowStartMode
        let isShortcut: Bool

        init(id: UUID = UUID(), mode: GlowStartMode, isShortcut: Bool = true) {
            self.id = id
            self.mode = mode
            self.isShortcut = isShortcut
        }
    }

    var request: Request?
    /// Tracks the single Glow full-screen cover so blocking prompts (such as the
    /// initial migration confirmation) stay suppressed while Glow is on screen.
    private(set) var presentedCoverID: UUID?
    var isCoverPresented: Bool { self.presentedCoverID != nil }

    @ObservationIgnored weak var routes: PendingNotificationRouteState?

    func markCoverPresented(_ id: UUID) {
        routes?.supersede()
        self.presentedCoverID = id
    }

    func clearCoverPresented(matching id: UUID? = nil) {
        if let id, self.presentedCoverID != id { return }
        self.presentedCoverID = nil
    }

    @discardableResult
    func enqueue(mode: GlowStartMode, isShortcut: Bool = true) -> Request {
        let next = Request(mode: mode, isShortcut: isShortcut)
        self.request = next
        return next
    }

    func clear() {
        self.request = nil
    }

    func consume(matching id: UUID? = nil) -> Request? {
        guard let request = self.request else { return nil }
        if let id, request.id != id { return nil }
        self.request = nil
        return request
    }
}

nonisolated enum GlowForegroundAction: Equatable, Sendable {
    case wait
    case drop
    case switchActiveMode
    case dismissAndDefer
    case presentNow
}

nonisolated enum GlowForegroundRouting {
    static func decide(
        isActive: Bool,
        isKeyScene: Bool,
        isCoverPresented: Bool,
        isCoverDismissing: Bool,
        deferredDismissInFlight: Bool,
        pairingBlocked: Bool,
        isGlowReady: Bool,
        hasActiveGlowController: Bool,
        hasBlockingPresentation: Bool,
        hasUnmanagedPresentedController: Bool
    ) -> GlowForegroundAction {
        if !isActive || !isKeyScene || deferredDismissInFlight || isCoverDismissing {
            return .wait
        }
        if pairingBlocked || !isGlowReady {
            return .drop
        }
        if hasActiveGlowController {
            return .switchActiveMode
        }
        if isCoverPresented {
            return .wait
        }
        if hasBlockingPresentation {
            return .dismissAndDefer
        }
        if hasUnmanagedPresentedController {
            return .wait
        }
        return .presentNow
    }
}

@MainActor
final class AppGlowShortcutOpener: GlowShortcutOpening {
    private let isEnabled: @MainActor () -> Bool
    private let isAgeBlocked: @MainActor () -> Bool
    private let isProtectedDataAvailable: @MainActor () -> Bool
    private let retrySettleIfNeeded: @MainActor () -> Void
    private let isPairedAndConfirmed: @MainActor () -> Bool
    private let preloadCachedBundle: @MainActor () async -> Bool
    private let enqueue: @MainActor (GlowStartMode) -> Void

    init(
        isEnabled: @escaping @MainActor () -> Bool,
        isAgeBlocked: @escaping @MainActor () -> Bool,
        isProtectedDataAvailable: @escaping @MainActor () -> Bool,
        retrySettleIfNeeded: @escaping @MainActor () -> Void,
        isPairedAndConfirmed: @escaping @MainActor () -> Bool,
        preloadCachedBundle: @escaping @MainActor () async -> Bool,
        enqueue: @escaping @MainActor (GlowStartMode) -> Void
    ) {
        self.isEnabled = isEnabled
        self.isAgeBlocked = isAgeBlocked
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.retrySettleIfNeeded = retrySettleIfNeeded
        self.isPairedAndConfirmed = isPairedAndConfirmed
        self.preloadCachedBundle = preloadCachedBundle
        self.enqueue = enqueue
    }

    func requestOpen(mode: GlowStartMode) async throws {
        guard self.isEnabled() else {
            throw GlowShortcutError.notReady
        }
        guard !self.isAgeBlocked() else {
            throw AppIntentError.Unrecoverable.notAllowed
        }
        if !self.isPairedAndConfirmed() {
            guard self.isProtectedDataAvailable() else {
                throw GlowShortcutError.notReady
            }
            self.retrySettleIfNeeded()
        }
        guard self.isPairedAndConfirmed() else {
            throw GlowShortcutError.journalNotConnected
        }
        guard await self.preloadCachedBundle() else {
            throw GlowShortcutError.notReady
        }
        guard !self.isAgeBlocked() else {
            throw AppIntentError.Unrecoverable.notAllowed
        }
        self.enqueue(mode)
    }
}

struct OpenGlowIntent: AppIntent {
    static var title: LocalizedStringResource {
        LocalizedStringResource("m696f732e676c6f772e686f6d652e616374696f6e2e61313179", table: "Localizable")
    }
    static var supportedModes: IntentModes { [.foreground(.immediate)] }

    @Parameter(
        title: LocalizedStringResource("m696f732e696e74656e74732e676c6f776d6f6465", table: "Localizable"),
        default: .voice
    )
    var mode: GlowStartMode

    @Dependency private var glowOpener: any GlowShortcutOpening

    init() {
        self.mode = .voice
    }

    init(mode: GlowStartMode) {
        self.mode = mode
    }

    func perform() async throws -> some IntentResult {
        try await Self.execute(mode: self.mode, opener: self.glowOpener)
        return .result()
    }

    @MainActor
    static func execute(mode: GlowStartMode, opener: any GlowShortcutOpening) async throws {
        try await opener.requestOpen(mode: mode)
    }
}

struct OpenGlowKeyboardIntent: AppIntent {
    static var title: LocalizedStringResource {
        LocalizedStringResource("m696f732e696e74656e74732e7479706561676c6f77", table: "Localizable")
    }
    static var supportedModes: IntentModes { [.foreground(.immediate)] }
    nonisolated static let targetMode: GlowStartMode = .keyboard

    @Dependency private var glowOpener: any GlowShortcutOpening

    init() {}

    func perform() async throws -> some IntentResult {
        try await Self.execute(opener: self.glowOpener)
        return .result()
    }

    @MainActor
    static func execute(opener: any GlowShortcutOpening) async throws {
        try await opener.requestOpen(mode: Self.targetMode)
    }
}
