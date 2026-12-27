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
    /// True while a stop teardown is in flight (`toggleCaptureSession` awaits stop; `startCaptureSession` awaits stop and starts anew).
    var isCaptureStopping: Bool { get }
    var currentMirrorSession: AppGroupMirror.SessionState { get }
    func currentMicrophonePermission() -> AppGroupMirror.MicrophonePermissionSnapshot
    func startCaptureSession(mode: ObserverMode) async -> Bool
    func stopCaptureSession() async -> Bool
    func toggleCaptureSession() async -> Bool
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
        let backlogKnown = priorIsFresh ? (prior?.backlogKnown ?? false) : false
        let awaitingMarkConfirmation = prior?.awaitingMarkConfirmation ?? false
        let journalGap = prior?.journalGap ?? false
        let result = mirror.updateSessionAndSources(
            pairing: pairing,
            microphonePermission: resolvedPermission,
            session: session,
            sourceStates: sourceStates,
            backlogCount: backlogCount,
            awaitingMarkConfirmation: awaitingMarkConfirmation,
            journalGap: journalGap,
            backlogKnown: backlogKnown,
            hasPendingFolderFiles: priorIsFresh && prior?.hasPendingFolderFiles == true
        )
        controls.reloadControls(ofKind: observerCaptureControlKind)
        return result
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
        if value, !controller.isCaptureActive {
            try await self.ensureStartCanProceed(
                controller: controller,
                isForeground: isForeground,
                canContinueInForeground: canContinueInForeground,
                continueInForeground: continueInForeground,
                mirror: mirror,
                controls: controls
            )
        }

        let didChangeSession: Bool
        if value {
            didChangeSession = await controller.startCaptureSession(mode: .meeting)
        } else {
            didChangeSession = await controller.stopCaptureSession()
        }

        self.syncMirror(controller: controller, mirror: mirror, controls: controls)

        guard didChangeSession else {
            throw AppIntentError.Unrecoverable.notAllowed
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
        if !controller.isCaptureActive, !controller.isCaptureStopping {
            try await self.ensureStartCanProceed(
                controller: controller,
                isForeground: isForeground,
                canContinueInForeground: canContinueInForeground,
                continueInForeground: continueInForeground,
                mirror: mirror,
                controls: controls
            )
        }

        let didComplete = await controller.toggleCaptureSession()
        self.syncMirror(controller: controller, mirror: mirror, controls: controls)

        guard didComplete else {
            throw AppIntentError.Unrecoverable.notAllowed
        }
    }

    private static func ensureStartCanProceed(
        controller: any ObserverSessionControlling,
        isForeground: Bool,
        canContinueInForeground: Bool,
        continueInForeground: () async throws -> Void,
        mirror: AppGroupMirror,
        controls: any ObserverCaptureControlReloading
    ) async throws {
        let permission = controller.currentMicrophonePermission()
        guard permission != .granted, !isForeground else { return }
        guard canContinueInForeground else {
            self.syncMirror(controller: controller, mirror: mirror, controls: controls)
            throw AppIntentError.Unrecoverable.notAllowed
        }
        do {
            try await continueInForeground()
        } catch {
            self.syncMirror(controller: controller, mirror: mirror, controls: controls)
            throw error
        }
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

struct ObserverCaptureIntent: AppIntent, SetValueIntent, AudioRecordingIntent, LiveActivityIntent {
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
