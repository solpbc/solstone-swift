// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import Foundation

struct ToggleObserverCaptureIntent: AppIntent, AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource {
        LocalizedStringResource("m696f732e696e74656e74732e73746172746f7273746f70617564696f", table: "Localizable")
    }
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Dependency private var observerManager: any ObserverSessionControlling

    init() {}

    func perform() async throws -> some IntentResult {
        let mode = self.systemContext.currentMode
        try await ObserverCaptureIntentExecution.performToggle(
            controller: self.observerManager,
            isForeground: mode == .foreground,
            canContinueInForeground: mode.canContinueInForeground,
            continueInForeground: { try await self.continueInForeground(alwaysConfirm: false) }
        )
        return .result()
    }
}
