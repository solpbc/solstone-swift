// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import WatchKit

/// First-use and read-only replay guide card for Watch Glow.
/// Always presented on night with the microphone OFF (paper means microphone on).
struct WatchGlowGuideCard: View {
    let isReplay: Bool
    let onConfirm: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(AppStrings.ios_glow_guide_mobile_title())
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.trailing, 48)
                    .accessibilityAddTraits(.isHeader)

                Text(AppStrings.ios_glow_guide_watch_body())
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 6) {
                    Text(AppStrings.ios_glow_guide_watch_tap())
                    Text(AppStrings.ios_glow_guide_watch_finish())
                    Text(AppStrings.ios_glow_guide_watch_open_apple())
                }
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.76))
                .fixedSize(horizontal: false, vertical: true)

                Button {
                    WKInterfaceDevice.current().play(.click)
                    self.onConfirm()
                } label: {
                    Text(AppStrings.ios_glow_guide_mobile_cta())
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(.white.opacity(0.92), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                .accessibilityIdentifier("watchGlow.guide.confirm")
            }
            .padding(.horizontal, 14)
            .padding(.top, 24)
            .padding(.bottom, 22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.black.opacity(0.46))
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: AppStrings.ios_glow_close_a11y(), self.onDismiss)
    }
}
