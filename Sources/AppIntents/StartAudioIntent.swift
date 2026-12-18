// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import Foundation

struct StartAudioIntent: AppIntent, AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource {
        LocalizedStringResource("m696f732e696e74656e74732e7374617274617564696f", table: "Localizable")
    }
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
    nonisolated static let targetValue = true

    @Dependency private var observerManager: any ObserverSessionControlling

    init() {}

    func perform() async throws -> some IntentResult {
        let mode = self.systemContext.currentMode
        try await Self.execute(
            controller: self.observerManager,
            isForeground: mode == .foreground,
            canContinueInForeground: mode.canContinueInForeground,
            continueInForeground: { try await self.continueInForeground(alwaysConfirm: false) }
        )
        return .result()
    }

    @MainActor
    static func execute(
        controller: any ObserverSessionControlling,
        isForeground: Bool,
        canContinueInForeground: Bool,
        continueInForeground: @escaping @Sendable () async throws -> Void,
        mirror: AppGroupMirror = AppGroupMirror(),
        controls: any ObserverCaptureControlReloading = ObserverCaptureControlCenterReloader()
    ) async throws {
        try await ObserverCaptureIntentExecution.performSetValue(
            Self.targetValue,
            controller: controller,
            isForeground: isForeground,
            canContinueInForeground: canContinueInForeground,
            continueInForeground: continueInForeground,
            mirror: mirror,
            controls: controls
        )
    }
}

struct StopAudioIntent: AppIntent {
    static var title: LocalizedStringResource {
        LocalizedStringResource("m696f732e6c69766561637469766974792e73746f70627574746f6e7469746c65", table: "Localizable")
    }
    static var supportedModes: IntentModes { [.background] }
    nonisolated static let targetValue = false

    @Dependency private var observerManager: any ObserverSessionControlling

    init() {}

    func perform() async throws -> some IntentResult {
        let mode = self.systemContext.currentMode
        try await Self.execute(
            controller: self.observerManager,
            isForeground: mode == .foreground
        )
        return .result()
    }

    @MainActor
    static func execute(
        controller: any ObserverSessionControlling,
        isForeground: Bool,
        mirror: AppGroupMirror = AppGroupMirror(),
        controls: any ObserverCaptureControlReloading = ObserverCaptureControlCenterReloader()
    ) async throws {
        try await ObserverCaptureIntentExecution.performSetValue(
            Self.targetValue,
            controller: controller,
            isForeground: isForeground,
            canContinueInForeground: false,
            continueInForeground: {},
            mirror: mirror,
            controls: controls
        )
    }
}
