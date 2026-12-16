// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import Foundation

struct WatchToggleCaptureIntent: AppIntent {
    static var title: LocalizedStringResource {
        LocalizedStringResource("m696f732e696e74656e74732e73746172746f7273746f70617564696f", table: "Localizable")
    }
    static var supportedModes: IntentModes { [.foreground(.immediate)] }

    @Dependency private var captureController: any WatchCaptureControlling

    init() {}

    func perform() async throws -> some IntentResult {
        try await WatchCaptureIntentExecution.performToggle(controller: self.captureController)
        return .result()
    }
}
