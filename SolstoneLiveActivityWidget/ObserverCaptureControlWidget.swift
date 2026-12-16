// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import WidgetKit

struct ObserverCaptureControlValueProvider: ControlValueProvider {
    var previewValue: ObserverCaptureControlValue {
        ObserverCaptureControlValue(isOn: false, status: nil)
    }

    func currentValue() async throws -> ObserverCaptureControlValue {
        let mirror = AppGroupMirror()
        let stored = mirror.latestStoredSnapshot()
        return ObserverCaptureControlState.value(
            storedSnapshot: stored?.snapshot,
            isFresh: stored?.isFresh ?? false
        )
    }
}

struct ObserverCaptureControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: observerCaptureControlKind, provider: ObserverCaptureControlValueProvider()) { value in
            ControlWidgetToggle(isOn: value.isOn, action: ObserverCaptureIntent()) {
                Label(AppStrings.ios_app_audio(), systemImage: "waveform")
                    .controlWidgetStatus(Text(value.status?.text ?? ""))
            }
            .privacySensitive()
        }
        .displayName(AppStrings.ios_app_audio_resource())
        .description(AppStrings.ios_liveactivity_body6_resource())
    }
}
