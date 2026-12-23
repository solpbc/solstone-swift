// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import WatchKit

/// First-use and replay guide for Watch Glow, in a system sheet: the close button, the room around
/// the clock and the Digital Crown all come from watchOS. Always on plain night with the microphone
/// OFF (paper means microphone on), and nothing moves behind the words.
struct WatchGlowGuideCard: View {
    let onConfirm: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(AppStrings.ios_glow_guide_mobile_title())
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)

                Text(AppStrings.ios_glow_guide_watch_body())
                Text(AppStrings.ios_glow_guide_watch_tap())
                Text(AppStrings.ios_glow_guide_watch_finish())
                Text(AppStrings.ios_glow_guide_watch_open_apple())

                Button {
                    WKInterfaceDevice.current().play(.click)
                    self.onConfirm()
                } label: {
                    Text(AppStrings.ios_glow_guide_mobile_cta())
                        .font(.headline)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(.white.opacity(0.92), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                .accessibilityIdentifier("watchGlow.guide.confirm")
            }
            .font(.body)
            .foregroundStyle(.white)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .presentationBackground(Color(red: 2.0 / 255.0, green: 6.0 / 255.0, blue: 14.0 / 255.0))
    }
}
