// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import Foundation

nonisolated let watchCaptureControlKind = "SolstoneWatchCaptureControl"

@MainActor
protocol WatchCaptureControlling: AnyObject, Sendable {
    var isCaptureActiveForControl: Bool { get }
    func startCaptureForControl() async -> Bool
    func stopCaptureForControl() async -> Bool
    func toggleCaptureForControl() async -> Bool
}

nonisolated struct WatchCaptureControlValue: Equatable, Sendable {
    let isOn: Bool
}

nonisolated enum WatchCaptureControlState {
    static func value(
        snapshot: WatchComplicationSnapshot?,
        now: Date,
        segmentDurationSeconds: TimeInterval = WatchCaptureTiming.segmentDurationSeconds
    ) -> WatchCaptureControlValue {
        guard let snapshot,
              snapshot.showsElapsed || snapshot.isSessionRunning,
              let lastVerifiedAudioAt = snapshot.lastVerifiedAudioAt
        else {
            return WatchCaptureControlValue(isOn: false)
        }
        let horizon = lastVerifiedAudioAt.addingTimeInterval(segmentDurationSeconds * 2)
        guard now < horizon else {
            return WatchCaptureControlValue(isOn: false)
        }
        return WatchCaptureControlValue(isOn: true)
    }
}

@MainActor
enum WatchCaptureIntentExecution {
    static func performSetValue(
        _ value: Bool,
        controller: any WatchCaptureControlling
    ) async throws {
        let succeeded: Bool
        if value {
            succeeded = await controller.startCaptureForControl()
        } else {
            succeeded = await controller.stopCaptureForControl()
        }
        guard succeeded else {
            throw AppIntentError.Unrecoverable.notAllowed
        }
    }

    static func performToggle(
        controller: any WatchCaptureControlling
    ) async throws {
        let succeeded = await controller.toggleCaptureForControl()
        guard succeeded else {
            throw AppIntentError.Unrecoverable.notAllowed
        }
    }
}

struct WatchCaptureControlIntent: AppIntent, SetValueIntent {
    static var title: LocalizedStringResource {
        LocalizedStringResource("m696f732e6170702e617564696f", table: "Localizable")
    }
    static var supportedModes: IntentModes { [.foreground(.immediate)] }

    @Parameter(title: LocalizedStringResource("m696f732e6170702e6f6e", table: "Localizable"), default: false)
    var value: Bool

    @Dependency private var captureController: any WatchCaptureControlling

    init() {
        self.value = false
    }

    init(value: Bool) {
        self.value = value
    }

    func perform() async throws -> some IntentResult {
        try await WatchCaptureIntentExecution.performSetValue(self.value, controller: self.captureController)
        return .result()
    }
}
