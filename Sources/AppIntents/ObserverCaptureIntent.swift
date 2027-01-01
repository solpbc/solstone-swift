// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import Foundation
import WidgetKit
import os

@MainActor
protocol ObserverSessionControlling: AnyObject, Sendable {
    /// True when capture is starting or actively recording (`startCaptureSession` is a no-op).
    var isCaptureActive: Bool { get }
    /// True while a stop teardown is in flight (`startCaptureSession` waits for it and then starts anew).
    var isCaptureStopping: Bool { get }
    var currentMirrorSession: AppGroupMirror.SessionState { get }
    func currentMicrophonePermission() -> AppGroupMirror.MicrophonePermissionSnapshot
    func startCaptureSession(mode: ObserverMode) async -> Bool
    func stopCaptureSession() async -> Bool
}

let observerCaptureControlKind = "SolstoneObserverCaptureControl"
let openJournalControlKind = "SolstoneOpenJournalControl"

struct ObserverCaptureControlValue: Equatable, Sendable {
    let isOn: Bool
    let status: ObserverCaptureControlStatus?
}

enum ObserverCaptureControlStatus: Equatable, Sendable {
    case permissionUndetermined
    case permissionDenied

    var text: String {
        switch self {
        case .permissionUndetermined:
            AppStrings.ios_intents_text()
        case .permissionDenied:
            AppStrings.ios_intents_text2()
        }
    }
}

@MainActor
enum ObserverCaptureControlState {
    static func value(
        storedSnapshot: AppGroupMirror.Snapshot?,
        isFresh: Bool
    ) -> ObserverCaptureControlValue {
        guard isFresh, let storedSnapshot else {
            return ObserverCaptureControlValue(isOn: false, status: nil)
        }

        if case .live = storedSnapshot.session {
            return ObserverCaptureControlValue(isOn: true, status: nil)
        }

        switch storedSnapshot.microphonePermission {
        case .denied:
            return ObserverCaptureControlValue(isOn: false, status: .permissionDenied)
        case .undetermined:
            return ObserverCaptureControlValue(isOn: false, status: .permissionUndetermined)
        case .granted, .none:
            return ObserverCaptureControlValue(isOn: false, status: nil)
        }
    }
}

@MainActor
protocol ObserverCaptureControlReloading {
    func reloadControls(ofKind kind: String)
}

@MainActor
struct ObserverCaptureControlCenterReloader: ObserverCaptureControlReloading {
    func reloadControls(ofKind kind: String) {
        ControlCenter.shared.reloadControls(ofKind: kind)
    }
}

@MainActor
enum ObserverCaptureControlMirrorWriter {
    /// An app process cannot inherit a recording. Even if another writer already
    /// cleared the file, Control Center can still be showing its previous value.
    static func resetAfterExit(
        mirror: AppGroupMirror,
        controls: any ObserverCaptureControlReloading = ObserverCaptureControlCenterReloader()
    ) {
        if case .live = mirror.latestStoredSnapshot()?.snapshot.session {
            if case .failure(let error) = self.update(session: .notLive, mirror: mirror, controls: controls) {
                observerCaptureIntentLog.error("audio control reset failed: \(String(describing: error), privacy: .public)")
            }
        } else {
            controls.reloadControls(ofKind: observerCaptureControlKind)
        }
    }

    @discardableResult
    static func update(
        session: AppGroupMirror.SessionState,
        microphonePermission: AppGroupMirror.MicrophonePermissionSnapshot? = nil,
        mirror: AppGroupMirror,
        controls: any ObserverCaptureControlReloading = ObserverCaptureControlCenterReloader()
    ) -> Result<Void, AppGroupMirror.StorageError> {
        let stored = mirror.latestStoredSnapshot()
        let prior = stored?.snapshot
        let priorIsFresh = stored?.isFresh ?? false
        let pairing = prior?.pairing ?? AppGroupMirror.PairingSnapshot(journalName: nil, isPaired: false)
        let resolvedPermission = microphonePermission ?? prior?.microphonePermission ?? .undetermined
        var sourceStates = priorIsFresh ? (prior?.sourceStates ?? [:]) : [:]
        switch session {
        case .live:
            sourceStates[.observer] = .active
        case .notLive:
            sourceStates[.observer] = .off
        }
        let backlogCount = prior?.backlogCount ?? 0
        let hasCount = priorIsFresh || prior?.countedAt != nil
        let backlogKnown = hasCount && prior?.backlogKnown == true
        let awaitingMarkConfirmation = prior?.awaitingMarkConfirmation ?? false
        let result = mirror.updateSessionAndSources(
            pairing: pairing,
            microphonePermission: resolvedPermission,
            session: session,
            sourceStates: sourceStates,
            backlogCount: backlogCount,
            awaitingMarkConfirmation: awaitingMarkConfirmation,
            backlogKnown: backlogKnown,
            backlogMinimum: hasCount && prior?.backlogMinimum == true,
            hasPendingFolderFiles: hasCount && prior?.hasPendingFolderFiles == true,
            canSayCaughtUp: hasCount && prior?.canSayCaughtUp == true,
            carriedCount: prior
        )
        controls.reloadControls(ofKind: observerCaptureControlKind)
        return result
    }
}

/// What the owner reads when a start from Shortcuts or the Action button fails. Control Center shows no words
/// for an error, only its button staying off.
nonisolated enum AudioStartError: Error, Equatable, CustomLocalizedStringResourceConvertible, Sendable {
    case microphoneNotAllowed
    case appNotOpened
    case notStarted

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .microphoneNotAllowed:
            AppStrings.ios_intents_text2_resource()
        case .appNotOpened:
            AppStrings.ios_intents_text3_resource()
        case .notStarted:
            AppStrings.ios_observer_startsession_resource()
        }
    }
}

private let observerCaptureIntentLog = Logger(subsystem: "app.solstone.swift", category: "app-intents")

@MainActor
enum ObserverCaptureIntentExecution {
    static func performSetValue(
        _ value: Bool,
        controller: any ObserverSessionControlling,
        isForeground: Bool,
        canContinueInForeground: Bool,
        continueInForeground: @escaping @Sendable () async throws -> Void,
        mirror: AppGroupMirror = AppGroupMirror(),
        controls: any ObserverCaptureControlReloading = ObserverCaptureControlCenterReloader()
    ) async throws {
        if value {
            try await self.start(
                controller: controller,
                isForeground: isForeground,
                canContinueInForeground: canContinueInForeground,
                continueInForeground: continueInForeground,
                mirror: mirror,
                controls: controls
            )
        } else {
            try await self.stop(controller: controller, mirror: mirror, controls: controls)
        }
    }

    static func performToggle(
        controller: any ObserverSessionControlling,
        isForeground: Bool,
        canContinueInForeground: Bool,
        continueInForeground: @escaping @Sendable () async throws -> Void,
        mirror: AppGroupMirror = AppGroupMirror(),
        controls: any ObserverCaptureControlReloading = ObserverCaptureControlCenterReloader()
    ) async throws {
        // Decided once. Opening the app takes a moment, and audio that came on meanwhile stays on.
        if controller.isCaptureActive || controller.isCaptureStopping {
            try await self.stop(controller: controller, mirror: mirror, controls: controls)
        } else {
            try await self.start(
                controller: controller,
                isForeground: isForeground,
                canContinueInForeground: canContinueInForeground,
                continueInForeground: continueInForeground,
                mirror: mirror,
                controls: controls
            )
        }
    }

    /// iOS refuses the microphone to an app in the background, so a start opens the app first.
    private static func start(
        controller: any ObserverSessionControlling,
        isForeground: Bool,
        canContinueInForeground: Bool,
        continueInForeground: () async throws -> Void,
        mirror: AppGroupMirror,
        controls: any ObserverCaptureControlReloading
    ) async throws {
        var isInFront = isForeground
        if !isForeground, !controller.isCaptureActive {
            if canContinueInForeground {
                do {
                    try await continueInForeground()
                    isInFront = true
                } catch {
                    observerCaptureIntentLog.error("audio start could not open the app: \(String(describing: error), privacy: .public)")
                    self.syncMirror(controller: controller, mirror: mirror, controls: controls)
                    throw self.startError(controller, isInFront: false)
                }
            } else if controller.currentMicrophonePermission() != .granted {
                // iOS can only ask for the microphone in the app.
                self.syncMirror(controller: controller, mirror: mirror, controls: controls)
                throw self.startError(controller, isInFront: false)
            }
            // Otherwise the app may already be in front, and the start itself finds out.
        }

        let didStart = await controller.startCaptureSession(mode: .meeting)
        self.syncMirror(controller: controller, mirror: mirror, controls: controls)
        guard didStart else {
            throw self.startError(controller, isInFront: isInFront)
        }
    }

    private static func stop(
        controller: any ObserverSessionControlling,
        mirror: AppGroupMirror,
        controls: any ObserverCaptureControlReloading
    ) async throws {
        let didStop = await controller.stopCaptureSession()
        self.syncMirror(controller: controller, mirror: mirror, controls: controls)
        guard didStop else {
            throw AppIntentError.Unrecoverable.notAllowed
        }
    }

    private static func startError(_ controller: any ObserverSessionControlling, isInFront: Bool) -> AudioStartError {
        if controller.currentMicrophonePermission() == .denied { return .microphoneNotAllowed }
        return isInFront ? .notStarted : .appNotOpened
    }

    private static func syncMirror(
        controller: any ObserverSessionControlling,
        mirror: AppGroupMirror,
        controls: any ObserverCaptureControlReloading
    ) {
        let session = controller.currentMirrorSession
        let permission = controller.currentMicrophonePermission()
        if case .failure(let error) = ObserverCaptureControlMirrorWriter.update(
            session: session,
            microphonePermission: permission,
            mirror: mirror,
            controls: controls
        ) {
            observerCaptureIntentLog.error("capture intent app group mirror write failed: \(String(describing: error), privacy: .public)")
        }
    }
}

/// ⛔ None of the intents that start or stop audio is an `AudioRecordingIntent`. iOS ends the app when one
/// of those finishes with audio on and no Live Activity, and an owner can turn those off or swipe one away.
/// `LiveActivityIntent` is what runs them in the app.
struct ObserverCaptureIntent: AppIntent, SetValueIntent, LiveActivityIntent {
    static var title: LocalizedStringResource { LocalizedStringResource("m696f732e6170702e617564696f", table: "Localizable") }
    static var isDiscoverable: Bool { false }
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: LocalizedStringResource("m696f732e6170702e6f6e", table: "Localizable"), default: false)
    var value: Bool

    @Dependency private var observerManager: any ObserverSessionControlling

    init() {
        self.value = false
    }

    init(value: Bool) {
        self.value = value
    }

    func perform() async throws -> some IntentResult {
        let mode = self.systemContext.currentMode
        try await ObserverCaptureIntentExecution.performSetValue(
            self.value,
            controller: self.observerManager,
            isForeground: mode == .foreground,
            canContinueInForeground: mode.canContinueInForeground,
            continueInForeground: { try await self.continueInForeground(alwaysConfirm: false) }
        )
        return .result()
    }
}
