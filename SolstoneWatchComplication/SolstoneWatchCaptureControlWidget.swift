// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import WidgetKit

struct WatchCaptureControlValueProvider: ControlValueProvider {
    var previewValue: WatchCaptureControlValue {
        WatchCaptureControlValue(isOn: false)
    }

    func currentValue() async throws -> WatchCaptureControlValue {
        let snapshot: WatchComplicationSnapshot?
        do {
            snapshot = loadWatchComplicationSnapshot(from: try AppGroupContainer.rootURL())
        } catch {
            snapshot = nil
        }
        return WatchCaptureControlState.value(snapshot: snapshot, now: Date())
    }
}

struct SolstoneWatchCaptureControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: watchCaptureControlKind, provider: WatchCaptureControlValueProvider()) { value in
            ControlWidgetToggle(isOn: value.isOn, action: WatchCaptureControlIntent()) {
                Label(AppStrings.ios_app_audio(), systemImage: "waveform")
            }
            .privacySensitive()
        }
        .displayName(AppStrings.ios_app_audio_resource())
        .description(AppStrings.ios_liveactivity_body6_resource())
    }
}
